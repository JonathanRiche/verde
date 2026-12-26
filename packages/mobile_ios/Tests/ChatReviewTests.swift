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
}
