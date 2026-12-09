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
}
