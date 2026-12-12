import XCTest
@testable import VerdeApp

/// Delivered "Needs you" notices retire when their question closes (Android `cancelClosedQuestions`).
final class QuestionNoticeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000)

    private func notice(_ identifier: String, host: String = "a", kind: String = "input_needed",
                        question: String? = "card", at date: Date? = nil) -> QuestionNotices.Delivered {
        var route = [PushUserInfo.host: host, PushUserInfo.kind: kind, PushUserInfo.workspace: "ws", PushUserInfo.thread: "th"]
        route[PushUserInfo.question] = question
        return .init(identifier: identifier, userInfo: [PushUserInfo.root: route], date: date ?? now)
    }

    func testRetiringAQuestionPreservesOtherHostsOtherQuestionsAndOtherKinds() {
        let delivered: [QuestionNotices.Delivered] = [
            notice("closed"),
            notice("other-host", host: "b"),
            notice("still-open", question: "another"),
            notice("approval", kind: "approval_needed", question: nil),
            notice("no-question", question: nil),
            notice("empty-question", question: ""),
            .init(identifier: "placeholder", userInfo: ["ciphertext": "sealed"], date: now),
        ]
        let open: Set<String> = ["another"]
        XCTAssertEqual(QuestionNotices.closed(delivered, host: "a") { !open.contains($0) }, ["closed"])
        XCTAssertEqual(QuestionNotices.closed(delivered, host: "b") { !open.contains($0) }, ["other-host"])
    }

    func testANoticeDeliveredAfterTheReadBeganStays() {
        let delivered = [notice("old", question: "one", at: now.addingTimeInterval(-1)),
                         notice("new", question: "two", at: now.addingTimeInterval(1)),
                         notice("same", question: "three", at: now)]
        XCTAssertEqual(QuestionNotices.closed(delivered, host: "a", deliveredBefore: now) { _ in true }, ["old"])
    }

    func testALocalAnswerRetiresOnlyThatQuestion() {
        let delivered = [notice("answered", question: "card"), notice("again", question: "card", at: now.addingTimeInterval(5)),
                         notice("other", question: "another")]
        XCTAssertEqual(QuestionNotices.closed(delivered, host: "a") { $0 == "card" }, ["answered", "again"])
    }
}
