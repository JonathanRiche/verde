import XCTest
@testable import VerdeApp

final class CompanionDecisionTests: XCTestCase {
    func testStructuredInboxSuppressesDuplicatesAndPrivateWaitsButPreservesApprovals() {
        let decision = CompanionNeedsYouCard(kind: "decision")
        XCTAssertFalse(decision.visibleToHuman(structured: true))
        XCTAssertTrue(decision.visibleToHuman(structured: false))
        for structured in [true, false] {
            XCTAssertFalse(CompanionNeedsYouCard(kind: "blocked").visibleToHuman(structured: structured))
            XCTAssertFalse(CompanionNeedsYouCard(kind: "failed").visibleToHuman(structured: structured))
            XCTAssertFalse(CompanionNeedsYouCard(kind: "budget").visibleToHuman(structured: structured))
            XCTAssertTrue(CompanionNeedsYouCard(kind: "approval").visibleToHuman(structured: structured))
            XCTAssertTrue(CompanionNeedsYouCard(kind: "workspace_request").visibleToHuman(structured: structured))
        }
    }

    func testDecisionCardTitleAndActions() {
        let withThread = CompanionNeedsYouCard(
            kind: "decision",
            id: "dec_0011223344556677",
            companion_id: "cmp_juniper",
            title: "Cut Play internal release",
            summary: "Publish v1.4 to Play internal now?",
            workspace_id: "ws_alpha",
            thread_id: "crew_1",
            decision_id: "dec_0011223344556677",
            waiting_on: "Release chat paused",
            relevance: "Play review takes 2h"
        )
        XCTAssertEqual(withThread.cardKind, .decision)
        XCTAssertEqual(companionCardTitle(withThread, name: "Juniper"), "Decision: Cut Play internal release")
        XCTAssertEqual(companionCardActions(withThread, name: "Juniper"), ["Open", "Snooze", "Dismiss"])

        let companionOnly = CompanionNeedsYouCard(
            kind: "decision",
            id: "dec_9988776655443322",
            companion_id: "cmp_juniper",
            title: "Choose cache backend",
            summary: "Redis or SQLite?",
            decision_id: "dec_9988776655443322"
        )
        XCTAssertEqual(companionCardActions(companionOnly, name: "Juniper"), ["Snooze", "Dismiss"])
    }

    func testDecisionUpdateIntentTagAndEncoding() throws {
        XCTAssertEqual(CompanionIntent.tag(.decisionUpdate), "companion_decision_update")
        let params = Data("""
        {"id":"cmp_juniper","decision_id":"dec_0011223344556677","action":"snooze","snooze_ms":7200000}
        """.utf8)
        let (tag, fields) = try CompanionIntent.make(.decisionUpdate, intentID: "i-1", params: params)
        XCTAssertEqual(tag, "companion_decision_update")
        guard case .string(let decisionID) = fields["decision_id"] else { return XCTFail("expected string decision_id") }
        guard case .string(let action) = fields["action"] else { return XCTFail("expected string action") }
        guard case .integer(let snoozeMs) = fields["snooze_ms"] else { return XCTFail("expected integer snooze_ms") }
        XCTAssertEqual(decisionID, "dec_0011223344556677")
        XCTAssertEqual(action, "snooze")
        XCTAssertEqual(snoozeMs, 7_200_000)
    }
}
