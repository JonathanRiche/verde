import UserNotifications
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

    /// A notice that names nothing (app lock) still carries its question, so it retires the same way.
    func testAHiddenNoticeRetiresWithItsQuestion() throws {
        let model = try JSONDecoder().decode(PushModel.self, from: Data(#"""
        {"opened":true,"update_required":false,"host_id":"a","workspace_id":"ws","thread_id":"th","turn_id":"t","kind":"input_needed",
         "channel":"input","title":"Moss","body":"Which map size?","deep_link":"verde://open","actions":["reply"],"question_id":"card"}
        """#.utf8))
        let content = UNMutableNotificationContent()
        PushContentBuilder.apply(model, to: content, hidden: true)
        let delivered = QuestionNotices.Delivered(identifier: "hidden", userInfo: content.userInfo, date: now)
        XCTAssertEqual(QuestionNotices.closed([delivered], host: "a") { $0 == "card" }, ["hidden"])
        XCTAssertEqual(QuestionNotices.closed([delivered], host: "b") { $0 == "card" }, [])
    }

    /// An open app shows its own cue for a question, so the system adds no second banner.
    func testAQuestionHasOneAnnouncementWhileTheAppIsOpen() {
        let question = PushTarget.parse(notice("n").userInfo, action: UNNotificationDefaultActionIdentifier)
        XCTAssertEqual(question?.action, .question)
        XCTAssertEqual(presentationOptions(for: question, visible: []), [.list, .sound])
        XCTAssertEqual(presentationOptions(for: question, visible: ["a/ws/th"]), [])
        let done = PushTarget.parse(notice("n", kind: "completed", question: nil).userInfo, action: UNNotificationDefaultActionIdentifier)
        XCTAssertEqual(presentationOptions(for: done, visible: []), [.banner, .list, .sound])
    }

    /// With app lock on the cue may be behind the lock: the generic notice shows, a naming one never.
    func testWithAppLockOnlyAGenericNoticeShows() {
        let question = PushTarget.parse(notice("n").userInfo, action: UNNotificationDefaultActionIdentifier)
        XCTAssertEqual(presentationOptions(for: question, visible: [], hidden: true, title: "Verde needs you"), [.banner, .list, .sound])
        XCTAssertEqual(presentationOptions(for: question, visible: [], hidden: true, title: "Moss"), [])
        XCTAssertEqual(presentationOptions(for: nil, visible: [], hidden: true, title: "Download finished"), [.banner, .list, .sound])
        XCTAssertEqual(PushPrivacy.revealing([("old", "Moss", notice("old").userInfo), ("generic", "Verde needs you", notice("generic").userInfo),
                                              ("download", "Saved", [:])]), ["old"])
    }
}
