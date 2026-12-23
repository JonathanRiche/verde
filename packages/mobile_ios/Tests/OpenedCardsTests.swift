import SwiftUI
import XCTest
@testable import VerdeApp

/// Tool cards start collapsed in every chat, and a card the user opens stays open in that chat only.
@MainActor
final class OpenedCardsTests: XCTestCase {
    override func setUp() async throws { OpenedCards.clear() }
    override func tearDown() async throws { OpenedCards.clear() }

    private func tool(_ id: String, failed: Bool = false) -> ChatRow {
        ChatRow(id: id, role: "system", kind: "tool", author: failed ? "Command failed" : "Ran command", body: "output",
                tool: ChatTool(id: "c" + id, kind: "execute", status: failed ? "failed" : "completed", title: "Run", summary: "make"))
    }

    /// A visit to a chat: like the app, each one has its own model.
    private func visit(_ harness: ChatHarness, _ thread: String, view: [String] = []) -> TranscriptModel {
        TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: thread, cardView: view)
    }

    func testEveryChatOpensCollapsedFailuresIncluded() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let rows = [tool("1"), tool("2", failed: true)]
        XCTAssertTrue(commandFailed(rows[1]))
        for thread in ["a", "b", "a"] {
            let cards = visit(harness, thread).disclosure
            XCTAssertFalse(cards.flag(cards.groupKey(rows, subagent: false)))
            for row in rows { XCTAssertFalse(cards.flag("\(row.id):tool")) }
        }
    }

    func testAnOpenedCardSurvivesAReturnAndTouchesNothingElse() async throws {
        let harness = ChatHarness()
        try await harness.launch()
        let rows = [tool("1"), tool("2", failed: true)]
        let first = visit(harness, "a")
        let key = first.disclosure.groupKey(rows, subagent: false)
        first.disclosure.toggle(key)
        XCTAssertFalse(first.disclosure.flag("2:tool"))
        // Another chat, a subagent's view of this chat, and another device keep their own.
        XCTAssertFalse(visit(harness, "b").disclosure.flag(key))
        XCTAssertFalse(visit(harness, "a", view: ["call-1"]).disclosure.flag(key))
        XCTAssertFalse(OpenedCards.of(host: "beta", workspace: chatWS, thread: "a").flag(key))
        // A new visit finds that one card open; closing it sticks as well.
        let back = visit(harness, "a")
        XCTAssertTrue(back.disclosure.flag(back.disclosure.groupKey(rows, subagent: false)))
        XCTAssertFalse(back.disclosure.flag("2:tool"))
        back.disclosure.toggle(key)
        XCTAssertFalse(visit(harness, "a").disclosure.flag(key))
    }

    func testAnOpenedGroupStaysOpenWhenOlderHistoryExtendsIt() {
        let cards = OpenedCards.of(host: "alpha", workspace: chatWS, thread: "a")
        let rows = [tool("1"), tool("2")]
        cards.toggle(cards.groupKey(rows, subagent: false))
        let longer = [tool("0")] + rows
        XCTAssertTrue(cards.flag(cards.groupKey(longer, subagent: false)))
        XCTAssertFalse(cards.flag("0:tool"))
        cards.toggle(cards.groupKey(longer, subagent: false))
        XCTAssertFalse(cards.flag(cards.groupKey(longer, subagent: false)))
    }

    /// The cards draw at their collapsed height until their own state says otherwise.
    func testAFailedGroupDrawsCollapsedUntilItIsOpened() {
        let cards = OpenedCards.of(host: "alpha", workspace: chatWS, thread: "a")
        let rows = [tool("1"), tool("2", failed: true)]
        func height() -> CGFloat {
            UIHostingController(rootView: ToolGroupCard(rows: rows, subagent: false, turnStartedAt: nil, disclosure: cards).frame(width: 390))
                .sizeThatFits(in: CGSize(width: 390, height: 2_000)).height
        }
        let closed = height()
        cards.toggle(cards.groupKey(rows, subagent: false))
        XCTAssertGreaterThan(height(), closed + 60)
    }
}
