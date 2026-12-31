import XCTest
@testable import VerdeApp

final class ChatReviewTests: XCTestCase {
    private let first = ChatListID(host: "one", workspace: "project", thread: "a")
    private let second = ChatListID(host: "two", workspace: "project", thread: "a")

    func testOnlyNewWorkSurvivesFocusAndReload() {
        var review = ChatReview()
        review.observe([.init(id: first, activity: 1, state: .idle)])
        XCTAssertTrue(review.pending.isEmpty)
        review.observe([.init(id: first, activity: 2, state: .running)])
        review = .read(review.data)
        review.observe([.init(id: first, activity: 3, state: .idle)])
        review.prefer(first)
        review.observe([.init(id: second, activity: 5, state: .unread)])
        review.observe([.init(id: second, activity: 5, state: .idle)])
        review = .read(review.data)
        XCTAssertEqual(review.pending, [first: 3, second: 5])
        XCTAssertEqual(review.preferred, first)
        XCTAssertEqual([second, first].sorted(by: review.precedes), [first, second])
        review.observe([.init(id: first, activity: 6, state: .running)])
        XCTAssertEqual(review.pending, [second: 5])
        XCTAssertNil(review.preferred)
        review.retainHosts([first.host])
        XCTAssertTrue(review.pending.isEmpty)
    }

    func testDismissUndoAndLateDismissal() {
        var review = ChatReview()
        let event = ChatReview.Update(id: first, activity: 10, state: .unread)
        review.observe([event])
        review.finish(first, revision: 10)
        review = .read(review.data)
        review.observe([event])
        XCTAssertTrue(review.pending.isEmpty)
        review.undo(first, revision: 10)
        XCTAssertEqual(review.pending[first], 10)
        review.observe([.init(id: first, activity: 12, state: .unread)])
        review.finish(first, revision: 10)
        XCTAssertEqual(review.pending[first], 12)
        review.finish(first, revision: 12)
        review.observe([.init(id: first, activity: 13, state: .running)])
        review.undo(first, revision: 12)
        XCTAssertTrue(review.pending.isEmpty)
    }

    func testApprovalAndFailureAreNeverCompletions() {
        var review = ChatReview()
        review.observe([.init(id: first, activity: 1, state: .running),
                        .init(id: second, activity: 2, state: .running)])
        review.observe([.init(id: first, activity: 3, state: .needs_you),
                        .init(id: second, activity: 4, state: .failed)])
        review.observe([.init(id: first, activity: 5, state: .idle),
                        .init(id: second, activity: 6, state: .idle)])
        XCTAssertTrue(review.pending.isEmpty)
    }

    func testDaemonReviewedAtClearsPendingAndReappearsOnNewerActivity() {
        var review = ChatReview()
        review.observe([.init(id: first, activity: 100, state: .unread)])
        XCTAssertEqual(review.pending[first], 100)
        // Another client acknowledges up to 100 -> clears locally.
        review.observe([.init(id: first, activity: 100, state: .unread, reviewedAt: 100)])
        XCTAssertTrue(review.pending.isEmpty)
        // Newer activity after the ack makes it show up for review again.
        review.observe([.init(id: first, activity: 200, state: .unread, reviewedAt: 100)])
        XCTAssertEqual(review.pending[first], 200)
    }

    func testAgentReviewedByClearsPendingAndPreservesAttribution() {
        let summary = ThreadSummary(
            workspace_id: "ws", thread_id: "a", title: "Crew chat", provider: "codex",
            model: nil, cwd: nil, open: true, archived: false, last_activity_at_ms: 500,
            status: "idle", history_bucket: "Today", committed: true, state: "unread",
            orchestration_subtitle: "", pinned: false, pinned_at_ms: nil,
            reviewed_at_ms: 500, reviewed_by: "Juniper"
        )
        XCTAssertEqual(summary.reviewed_by, "Juniper")
        var review = ChatReview()
        review.observe([.init(id: first, activity: 500, state: .unread, reviewedAt: summary.reviewed_at_ms)])
        XCTAssertTrue(review.pending.isEmpty)
        // Newer activity after the agent ack resurfaces it.
        review.observe([.init(id: first, activity: 600, state: .unread, reviewedAt: summary.reviewed_at_ms)])
        XCTAssertEqual(review.pending[first], 600)
    }

    func testOnlyHumanInitiatedChatsEnterPendingAndExistingAutomatedBacklogClearsOnRefresh() {
        let human = ChatListID(host: "one", workspace: "project", thread: "web-thread-human")
        let agent = ChatListID(host: "one", workspace: "project", thread: "cli-thread-agent")
        let scheduled = ChatListID(host: "one", workspace: "project", thread: "schedule-thread-1")
        let mixed = ChatListID(host: "one", workspace: "project", thread: "chat-human-with-agent-reply")

        // Seed pre-upgrade pending backlog containing both human and automated chats.
        var review = ChatReview()
        review.observe([
            .init(id: human, activity: 100, state: .unread, humanInitiated: true),
            .init(id: agent, activity: 110, state: .unread, humanInitiated: true),
            .init(id: scheduled, activity: 120, state: .unread, humanInitiated: true),
            .init(id: mixed, activity: 130, state: .unread, humanInitiated: true),
        ])
        review.prefer(agent)
        XCTAssertEqual(review.pending.count, 4)

        // Refresh with durable origin clears automated chats and preferred pointer while keeping human chats.
        review.observe([
            .init(id: human, activity: 100, state: .idle, humanInitiated: true),
            .init(id: agent, activity: 110, state: .idle, humanInitiated: false),
            .init(id: scheduled, activity: 120, state: .idle, humanInitiated: false),
            .init(id: mixed, activity: 130, state: .idle, humanInitiated: true),
        ])
        XCTAssertEqual(review.pending, [human: 100, mixed: 130])
        XCTAssertNil(review.preferred)

        // Running -> idle on an automated chat never re-enters pending, even after reload.
        review = .read(review.data)
        review.observe([.init(id: agent, activity: 200, state: .running, humanInitiated: false)])
        review.observe([.init(id: agent, activity: 210, state: .idle, humanInitiated: false)])
        XCTAssertEqual(review.pending, [human: 100, mixed: 130])

        // Legacy fallback excludes automated thread IDs and keeps human ones.
        XCTAssertTrue(isLegacyHumanInitiated(workspace: "project", thread: "chat-1"))
        XCTAssertTrue(isLegacyHumanInitiated(workspace: "project", thread: "web-thread-1"))
        XCTAssertFalse(isLegacyHumanInitiated(workspace: "project", thread: "cli-thread-1"))
        XCTAssertFalse(isLegacyHumanInitiated(workspace: "project", thread: "remote-thread-1"))
        XCTAssertFalse(isLegacyHumanInitiated(workspace: "project", thread: "schedule-thread-1"))
        XCTAssertFalse(isLegacyHumanInitiated(workspace: "project", thread: "daemon-thread-1"))
        XCTAssertFalse(isLegacyHumanInitiated(workspace: companionsWorkspaceID, thread: "companion-thread-1"))

        // Pre-upgrade cached ThreadSummary JSON without human_initiated decodes as nil
        // so legacy thread-id fallback applies on cold start.
        let legacyJSON = """
        {"workspace_id":"project","thread_id":"cli-thread-cached","title":"Cached","provider":"codex",
         "model":null,"cwd":null,"open":true,"archived":false,"last_activity_at_ms":100,
         "status":"idle","history_bucket":"Today","committed":true}
        """.data(using: .utf8)!
        let decoded = try? JSONDecoder().decode(ThreadSummary.self, from: legacyJSON)
        XCTAssertNotNil(decoded)
        XCTAssertNil(decoded?.human_initiated)
    }
}
