import XCTest
@testable import VerdeApp

final class StreamRevealTests: XCTestCase {
    func testRevealCurveEasesBurstsAndSnapsPastMaxBacklog() {
        let first = streamRevealStep(revealed: 0, total: 80, dtMs: 16.0)
        XCTAssertTrue((2...10).contains(first), "First frame must reveal immediately, got \(first)")

        var cur = first
        var frames = 0
        var maxStep = 0
        while cur < 80 && frames < 120 {
            let next = streamRevealStep(revealed: cur, total: 80, dtMs: 16.0)
            XCTAssertGreaterThan(next, cur)
            maxStep = max(maxStep, next - cur)
            cur = next
            frames += 1
        }
        XCTAssertEqual(cur, 80)
        XCTAssertGreaterThanOrEqual(frames, 8)
        XCTAssertLessThanOrEqual(maxStep, 16)

        // Backlog past maxBacklog snaps immediately so reconnect catch-up never lags.
        XCTAssertEqual(streamRevealStep(revealed: 100, total: 5000, dtMs: 16.0), 5000)
    }

    func testUtf16SafePrefixNeverSplitsEmoji() {
        let text = "Hi 🚀 world"
        // "Hi " = 3 UTF-16 units; 🚀 = 2 UTF-16 units (indices 3..4).
        XCTAssertEqual(utf16SafePrefix(text, utf16Length: 3), "Hi ")
        XCTAssertEqual(utf16SafePrefix(text, utf16Length: 4), "Hi 🚀")
        XCTAssertEqual(utf16SafePrefix(text, utf16Length: 99), text)
        XCTAssertEqual(utf16SafePrefix(text, utf16Length: 0), "")
    }

    func testSplitStreamingMarkdownPreservesFencesAndSplitsSettledParagraphs() {
        let single = splitStreamingMarkdown("Single paragraph")
        XCTAssertEqual(single.stable, "")
        XCTAssertEqual(single.tail, "Single paragraph")

        let two = splitStreamingMarkdown("First paragraph.\n\nSecond paragraph streaming")
        XCTAssertEqual(two.stable, "First paragraph.")
        XCTAssertEqual(two.tail, "Second paragraph streaming")

        // Blank lines inside an open code fence must not split the fence.
        let openFence = splitStreamingMarkdown("Intro\n\n```swift\nlet a = 1\n\nlet b = 2")
        XCTAssertEqual(openFence.stable, "Intro")
        XCTAssertEqual(openFence.tail, "```swift\nlet a = 1\n\nlet b = 2")

        // Closed fence moves into stable once a trailing paragraph starts.
        let closedFence = splitStreamingMarkdown("Intro\n\n```swift\nlet a = 1\n\nlet b = 2\n```\n\nSummary")
        XCTAssertEqual(closedFence.stable, "Intro\n\n```swift\nlet a = 1\n\nlet b = 2\n```")
        XCTAssertEqual(closedFence.tail, "Summary")

        // The fence is only the run at the start of the line, not every such character on it.
        let tilde = splitStreamingMarkdown("Intro\n\n~~~sh ~/run.sh\necho hi\n~~~\n\nSummary")
        XCTAssertEqual(tilde.stable, "Intro\n\n~~~sh ~/run.sh\necho hi\n~~~")
        XCTAssertEqual(tilde.tail, "Summary")
    }

    func testTranscriptTailKeyTracksStreamingMessageBehindWorkingRow() {
        let turn = ChatTurn(turn_id: "t-1", status: "running", after_seq: "1", started_at_ms: 1000, elapsed_ms: 500, stop_pending: false)
        let row1 = ChatRow(id: "turn:t-1:msg:1", role: "assistant", kind: "message", author: "Claude",
                           body: "Hello", created_at_ms: nil, delivery: "streaming", attachments: [], tool: nil, message_id: nil)
        let row2 = ChatRow(id: "turn:t-1:msg:1", role: "assistant", kind: "message", author: "Claude",
                           body: "Hello world, streaming more text", created_at_ms: nil, delivery: "streaming", attachments: [], tool: nil, message_id: nil)

        let items1: [TranscriptItem] = [.message(row1), .working(turn, waitingApproval: false)]
        let items2: [TranscriptItem] = [.message(row2), .working(turn, waitingApproval: false)]
        XCTAssertNotEqual(transcriptTailKey(items1), transcriptTailKey(items2),
                          "tailKey must change on streaming deltas even when .working is the trailing item")
    }

    func testDirectRenderQuerySupportsStreamingMarkdownWithoutHostActor() throws {
        let req = #"{"utility":"markdown","text":"Hello **world","streaming":true}"#
        let data = try NativeHostCore.renderQuery(req)
        let decoded = try JSONDecoder().decode(MarkdownQuery.self, from: data)
        XCTAssertNil(decoded.error)
        let nodes = try XCTUnwrap(decoded.data?.nodes)
        XCTAssertFalse(nodes.isEmpty)
        let blocks = markdownBlocks(nodes)
        XCTAssertEqual(blocks.count, 1)
    }

    func testStreamingDisplayHoldsPreviousCompleteFrameAcrossParagraphSplits() {
        let p1: [MdBlock] = [.paragraph(AttributedString("First paragraph."))]
        let p2: [MdBlock] = [.paragraph(AttributedString("Second paragraph."))]
        let p3: [MdBlock] = [.paragraph(AttributedString("Third paragraph."))]

        // Frame 1: single paragraph rendered.
        let split1 = splitStreamingMarkdown("First paragraph.")
        let tail1 = RenderedTailMarkdown(stablePrefix: "", text: split1.tail, result: RenderResult(p1))
        let frame1 = completeStreamingMarkdownFrame(
            split: split1, cachedStable: nil, cachedTail: nil, renderedStable: nil, renderedTail: tail1
        )
        XCTAssertEqual(frame1, StreamingMarkdownFrame(stable: [], tail: p1))

        // First paragraph split: tail ("Second paragraph.") finishes before stable ("First paragraph.").
        // Display must keep showing frame1 instead of dropping "First paragraph." and showing only p2.
        let split2 = splitStreamingMarkdown("First paragraph.\n\nSecond paragraph.")
        let tail2 = RenderedTailMarkdown(stablePrefix: split2.stable, text: split2.tail, result: RenderResult(p2))
        XCTAssertEqual(
            resolveStreamingMarkdownDisplay(
                split: split2, cachedStable: nil, cachedTail: nil,
                renderedStable: nil, renderedTail: tail2, lastComplete: frame1
            ),
            .rendered(stable: [], tail: p1)
        )

        // Once stable ("First paragraph.") finishes, both halves advance together.
        let stable2 = RenderedStableMarkdown(text: split2.stable, result: RenderResult(p1))
        let frame2 = completeStreamingMarkdownFrame(
            split: split2, cachedStable: nil, cachedTail: nil, renderedStable: stable2, renderedTail: tail2
        )
        XCTAssertEqual(frame2, StreamingMarkdownFrame(stable: p1, tail: p2))
        XCTAssertEqual(
            resolveStreamingMarkdownDisplay(
                split: split2, cachedStable: nil, cachedTail: nil,
                renderedStable: stable2, renderedTail: tail2, lastComplete: frame1
            ),
            .rendered(stable: p1, tail: p2)
        )

        // Second paragraph split: tail ("Third paragraph.") finishes before stable ("First\n\nSecond").
        // Must hold frame2 (p1 + p2), never mixing stale stable2 (p1) with new tail3 (p3) and hiding p2.
        let split3 = splitStreamingMarkdown("First paragraph.\n\nSecond paragraph.\n\nThird paragraph.")
        let tail3 = RenderedTailMarkdown(stablePrefix: split3.stable, text: split3.tail, result: RenderResult(p3))
        XCTAssertEqual(
            resolveStreamingMarkdownDisplay(
                split: split3, cachedStable: nil, cachedTail: nil,
                renderedStable: stable2, renderedTail: tail3, lastComplete: frame2
            ),
            .rendered(stable: p1, tail: p2)
        )

        // Conversely, if stable ("First\n\nSecond") finishes before tail ("Third"), must hold frame2
        // instead of duplicating p2 from stale tail2.
        let stable3 = RenderedStableMarkdown(text: split3.stable, result: RenderResult(p1 + p2))
        XCTAssertEqual(
            resolveStreamingMarkdownDisplay(
                split: split3, cachedStable: nil, cachedTail: nil,
                renderedStable: stable3, renderedTail: tail2, lastComplete: frame2
            ),
            .rendered(stable: p1, tail: p2)
        )

        // Once both halves for split3 match, display advances cleanly to p1 + p2 + p3.
        XCTAssertEqual(
            resolveStreamingMarkdownDisplay(
                split: split3, cachedStable: nil, cachedTail: nil,
                renderedStable: stable3, renderedTail: tail3, lastComplete: frame2
            ),
            .rendered(stable: p1 + p2, tail: p3)
        )

        // Token-by-token growth within the same stable prefix keeps updating without stalling.
        let split3More = splitStreamingMarkdown("First paragraph.\n\nSecond paragraph.\n\nThird paragraph. More")
        XCTAssertEqual(
            resolveStreamingMarkdownDisplay(
                split: split3More, cachedStable: nil, cachedTail: nil,
                renderedStable: stable3, renderedTail: tail3, lastComplete: frame2
            ),
            .rendered(stable: p1 + p2, tail: p3)
        )

        // Explicit nil render (e.g. oversized prefix) degrades to plain text instead of freezing stale blocks.
        let failedStable = RenderedStableMarkdown(text: split3.stable, result: RenderResult(nil))
        XCTAssertEqual(
            resolveStreamingMarkdownDisplay(
                split: split3, cachedStable: nil, cachedTail: nil,
                renderedStable: failedStable, renderedTail: tail3, lastComplete: frame2
            ),
            .plain
        )
    }

    @MainActor
    func testSettledRenderQueuedBehindStreamingRenderRunsNonStreamingAndCaches() async {
        let hosts = HostsModel(storage: MemoryStorage(), cache: nil, deviceLabel: "Test phone") { _, _ in
            fatalError("host should not be created")
        }
        let browse = BrowseModel(hosts: hosts)
        let model = TranscriptModel(browse: browse, workspaceID: "ws-md", threadID: "t-md")
        let scheduler = MarkdownTailScheduler()

        var firstReached = false
        var startedFirst: CheckedContinuation<Void, Never>?
        var releaseFirst: CheckedContinuation<Void, Never>?
        var renderedModes: [(body: String, isStreaming: Bool)] = []
        var delivered: [(body: String, isStreaming: Bool, hasValue: Bool)] = []

        let render: @MainActor (TailRenderRequest) async -> RenderResult<[MdBlock]> = { req in
            renderedModes.append((req.body, req.isStreaming))
            if req.isStreaming {
                firstReached = true
                startedFirst?.resume()
                startedFirst = nil
                await withCheckedContinuation { continuation in
                    releaseFirst = continuation
                }
                return await model.markdownStreaming(req.body)
            }
            return await model.markdown(req.body)
        }
        let deliver: @MainActor (TailRenderRequest, RenderResult<[MdBlock]>) -> Void = { req, result in
            delivered.append((req.body, req.isStreaming, result.value != nil))
        }

        scheduler.schedule(TailRenderRequest(body: "Hello **wor", isStreaming: true, stablePrefix: ""),
                           render: render, deliver: deliver)
        if !firstReached {
            await withCheckedContinuation { continuation in
                if firstReached {
                    continuation.resume()
                } else {
                    startedFirst = continuation
                }
            }
        }

        // Turn finishes while the streaming parse is still running.
        scheduler.schedule(TailRenderRequest(body: "Hello **world**", isStreaming: false, stablePrefix: ""),
                           render: render, deliver: deliver)

        releaseFirst?.resume()
        releaseFirst = nil
        await scheduler.waitForIdle()

        XCTAssertEqual(renderedModes.count, 2)
        XCTAssertEqual(renderedModes[0].body, "Hello **wor")
        XCTAssertTrue(renderedModes[0].isStreaming)
        XCTAssertEqual(renderedModes[1].body, "Hello **world**")
        XCTAssertFalse(renderedModes[1].isStreaming, "settled render queued behind streaming must run non-streaming")

        XCTAssertEqual(delivered.count, 2)
        XCTAssertTrue(delivered[1].hasValue)
        XCTAssertNil(model.cachedMarkdown("Hello **wor"), "streaming prefix must not enter the cache")
        XCTAssertNotNil(model.cachedMarkdown("Hello **world**")?.value, "settled message must populate the cache")
    }
}
