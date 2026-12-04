import XCTest
@testable import VerdeApp

/// R6: steers unwrap whatever their role, fenced steers are always an agent's, and companion
/// senders show as the companion.
final class SteerAttributionTests: XCTestCase {
    private let fenced = "<verde_parent_message from_thread=\"cmp-thread\">\nplease rebase\n</verde_parent_message>\n(Steering from the Verde agent orchestrating you, not the human user.)"
    private let roster = [(id: "cmp_1", name: "Juniper", thread: "cmp-thread")]

    private func view(_ rows: [ChatRow]) -> ChatThreadView {
        ChatThreadView(thread: ThreadSummary(workspace_id: "w", thread_id: "t", title: "T", provider: "codex", model: nil, cwd: "",
                                             open: true, archived: false, last_activity_at_ms: nil, status: "idle", history_bucket: "Today"),
                       rows: rows, page: ChatPage(has_older: false, cursor: nil, loading: false), turn: nil, approval: nil, usage: nil,
                       stale: false, error: nil)
    }

    func testSystemSteersUnwrapAndNeverShowTheFence() {
        XCTAssertEqual(parentSteerBody(role: "system", body: fenced), "please rebase")
        XCTAssertEqual(orchestrationDisplayBody(role: "system", body: fenced), "please rebase")
        XCTAssertEqual(steerFromThread(fenced), "cmp-thread")
        XCTAssertNil(steerFromThread("hello"))
    }

    func testSteersAreMessagesNotNotices() {
        let steer = ChatRow(id: "turn:t1:steer:s1", role: "system", body: fenced)
        let humanSteer = ChatRow(id: "turn:t1:steer:s2", role: "system", body: "also check the docs")
        let notice = ChatRow(id: "n1", role: "system", body: "Access changed")
        let kinds = transcriptItems(view([steer, humanSteer, notice])).map(\.kindName)
        XCTAssertEqual(kinds, ["Message", "Message", "Notice"])
        XCTAssertTrue(isSteerRow(humanSteer))
        XCTAssertFalse(isSteerRow(notice))
    }

    func testFencedWithACompanionSenderIsThatCompanion() {
        let who = rowAttribution(role: "system", body: fenced, rowID: "turn:t:steer:1", messageID: nil, senderKind: "companion",
                                 senderID: "cmp_1", senderName: "Old name", companions: roster)
        XCTAssertEqual(who, RowAttribution(speaker: .companion(id: "cmp_1", name: "Juniper"), steered: true, shown: "please rebase"),
                       "the roster's current name wins over the stored one")
    }

    func testFencedWithoutASenderIsAnAgentNeverYou() {
        let unknown = fenced.replacingOccurrences(of: "cmp-thread", with: "cli-thread-9")
        XCTAssertEqual(rowAttribution(role: "user", body: unknown, rowID: "r", messageID: nil, senderKind: nil, senderID: nil,
                                      senderName: nil, companions: roster).speaker, .agent)
        // `from_thread` resolves to a known companion thread.
        XCTAssertEqual(rowAttribution(role: "system", body: fenced, rowID: "r", messageID: nil, senderKind: nil, senderID: nil,
                                      senderName: nil, companions: roster).speaker, .companion(id: "cmp_1", name: "Juniper"))
    }

    func testOnlyUnfencedHumanSteersAreYou() {
        let human = rowAttribution(role: "system", body: "also check the docs", rowID: "turn:t:steer:2", messageID: nil,
                                   senderKind: nil, senderID: nil, senderName: nil, companions: roster)
        XCTAssertEqual(human, RowAttribution(speaker: .you, steered: true, shown: "also check the docs"))
        let plain = rowAttribution(role: "user", body: "hi", rowID: "m", messageID: nil, senderKind: nil, senderID: nil, senderName: nil,
                                   companions: roster)
        XCTAssertEqual(plain, RowAttribution(speaker: .you, steered: false, shown: "hi"))
    }

    func testCompanionSenderOnAPlainUserRow() {
        let sent = rowAttribution(role: "user", body: "Run the tests", rowID: "m", messageID: nil, senderKind: "companion",
                                  senderID: "cmp_gone", senderName: "Otto", companions: roster)
        XCTAssertEqual(sent.speaker, .companion(id: "cmp_gone", name: "Otto"), "an unknown id falls back to the stored name")
        XCTAssertFalse(sent.steered)
        let assistant = rowAttribution(role: "assistant", body: "Done", rowID: "a", messageID: nil, senderKind: nil, senderID: nil,
                                       senderName: nil, companions: roster)
        XCTAssertEqual(assistant.speaker, .assistant)
    }
}
