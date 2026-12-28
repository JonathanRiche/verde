import SwiftUI
import XCTest
@testable import VerdeApp

private typealias Fg = AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute
private typealias LinkKey = AttributeScopes.FoundationAttributes.LinkAttribute

final class TailGeometryTests: XCTestCase {
    func testContentResizeIsObservedEvenWhenTheOffsetKeepsTheSameGap() {
        let before = TailGeometry(offset: 600, insetTop: 0, insetBottom: 0, content: 1200, container: 600)
        let decoded = TailGeometry(offset: 800, insetTop: 0, insetBottom: 0, content: 1400, container: 600)
        XCTAssertEqual(before.gap, decoded.gap)
        XCTAssertNotEqual(before, decoded)
    }

    func testSubpointLayoutNoiseDoesNotChangeGeometry() {
        let before = TailGeometry(offset: 600, insetTop: 0, insetBottom: 0, content: 1200, container: 600)
        let noise = TailGeometry(offset: 600.2, insetTop: 0, insetBottom: 0, content: 1200.2, container: 600)
        XCTAssertEqual(before, noise)
    }

    func testCancelledPendingAnchorDoesNotClearReplacementToken() {
        var gate = TailPendingGate()
        let first = gate.begin(contentGrew: false)
        let second = gate.begin(contentGrew: true)
        XCTAssertNotEqual(first, second)

        // When the cancelled first task wakes up, it must not clear the newer growth task.
        XCTAssertFalse(gate.complete(first, cancelled: true))
        XCTAssertTrue(gate.active)
        XCTAssertTrue(gate.isGrowth)

        // Even an uncancelled stale completion cannot clear the replacement.
        XCTAssertFalse(gate.complete(first, cancelled: false))
        XCTAssertTrue(gate.active)
        XCTAssertTrue(gate.isGrowth)

        // The replacement completes and clears the gate cleanly.
        XCTAssertTrue(gate.complete(second, cancelled: false))
        XCTAssertFalse(gate.active)
        XCTAssertFalse(gate.isGrowth)
    }
}

/// Pure transcript rules over real K-11 core render results (shared Android fixtures, d06/README.md).
final class TranscriptRulesTests: XCTestCase {
    func testSelectorsOffsetsAndLinkSafety() throws {
        XCTAssertEqual(chatSelector("thread", chatWS, chatThread), "thread:%5B%22chat-fixture-ws%22%2C%22chat-fixture-thread%22%5D")
        XCTAssertEqual(chatSelector("composer", "a b", "é"), "composer:%5B%22a%20b%22%2C%22%C3%A9%22%5D")
        // UTF-8 byte offsets → UTF-16 indices across 1-, 2-, 3- and 4-byte characters.
        XCTAssertEqual(utf8ToUtf16("aé世😀"), [0, 1, 1, 2, 2, 2, 3, 3, 3, 3, 5])
        let spans = [RenderSpan(start: 3, end: 6, kind: "keyword"), RenderSpan(start: 6, end: 99, kind: "string")]
        XCTAssertEqual(highlightRanges("aé世😀", spans).map { [$0.start, $0.end] }, [[2, 3], [3, 5]])
        let styled = highlighted("aé世😀", spans)
        XCTAssertEqual(String(styled.characters), "aé世😀")
        XCTAssertEqual(styled.runs.filter { $0[Fg.self] != nil }.count, 2)
        XCTAssertEqual(safeLinkUrl("https://x.dev")?.absoluteString, "https://x.dev")
        XCTAssertNil(safeLinkUrl("javascript:alert(1)"))
        XCTAssertNil(safeLinkUrl("/relative"))

        // Recorded core markdown → blocks: citations become private links, web links only for admitted schemes.
        let rich = try XCTUnwrap(SharedFixtures.thread("d06", "thread-rich").data)
        let assistant = try XCTUnwrap(rich.rows.first { $0.id == "rich-assistant" })
        let reply = try XCTUnwrap(RecordedRenders.result("markdown", assistant.body))
        let nodes = try XCTUnwrap(try JSONDecoder().decode(MarkdownQuery.self, from: reply).data?.nodes)
        let blocks = markdownBlocks(nodes)
        guard case .paragraph(let paragraph) = blocks[1] else { return XCTFail("paragraph") }
        let links = paragraph.runs.compactMap { $0[LinkKey.self] }
        let cited = try XCTUnwrap(links.compactMap(citation(from:)).first)
        XCTAssertEqual(cited.path, "/tmp/rich-project/src/main.zig")
        XCTAssertEqual(cited.line, 42)
        XCTAssertEqual(links.filter { $0.scheme == "https" }.map(\.absoluteString), ["https://ziglang.org/documentation/"])
    }

    @MainActor
    func testRenderUtilitiesWorkBeforeHostConnectsAndSkipNilCaching() async {
        let hosts = HostsModel(storage: MemoryStorage(), cache: nil, deviceLabel: "Test phone") { _, _ in
            fatalError("host should not be created")
        }
        let browse = BrowseModel(hosts: hosts)
        let model = TranscriptModel(browse: browse, workspaceID: "ws-offline", threadID: "t-offline")
        XCTAssertNil(model.host)

        let md = await model.markdown("Hello **offline** world")
        XCTAssertNotNil(md.value)
        XCTAssertFalse(md.value?.isEmpty ?? true)
        XCTAssertNotNil(model.cachedMarkdown("Hello **offline** world")?.value)

        let streamingMd = await model.markdownStreaming("Hello **stream")
        XCTAssertNotNil(streamingMd.value)
        XCTAssertNil(model.cachedMarkdown("Hello **stream"), "streaming renders must not populate the LRU cache")

        let spans = await model.highlight("let x = 1", language: "swift")
        XCTAssertNotNil(spans.value)
        XCTAssertNotNil(model.cachedHighlight("let x = 1", language: "swift")?.value)

        let streamingSpans = await model.highlightStreaming("let y = 2", language: "swift")
        XCTAssertNotNil(streamingSpans.value)
        XCTAssertNil(model.cachedHighlight("let y = 2", language: "swift"))

        let patch = "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-old\n+new\n"
        let diff = await model.diff(patch)
        XCTAssertNotNil(diff.value)
        XCTAssertNotNil(model.cachedDiff(patch)?.value)

        let index = await model.index("VERDE_DIFF_V2\n")
        XCTAssertNotNil(index.value)
        XCTAssertNotNil(model.cachedIndex("VERDE_DIFF_V2\n")?.value)

        let oversized = String(repeating: "a", count: TranscriptModel.maxRenderSelector + 1)
        let overResult = await model.markdown(oversized)
        XCTAssertNil(overResult.value)
        XCTAssertNil(model.cachedMarkdown(oversized), "failed or oversized nil renders must not be cached")
    }
}
