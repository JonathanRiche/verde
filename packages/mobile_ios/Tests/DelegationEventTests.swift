import XCTest
@testable import VerdeApp

/// "Delegated to Moss · Map size": the user left a decision to a companion. One quiet line of
/// Verde's own, never the user's bubble and never the instruction the companion got.
final class DelegationEventTests: XCTestCase {
    private func event(_ state: String = "delegated", decision: String = "d", name: String = "Moss", topic: String? = "Map size") -> ChatSystemEvent {
        ChatSystemEvent(kind: "delegation", decision_id: decision, companion_id: "moss", companion_name: name, topic: topic, state: state)
    }

    private func row(_ id: String, _ event: ChatSystemEvent?, role: String = "system", author: String = "System", body: String = "") -> ChatRow {
        ChatRow(id: id, role: role, author: author, body: body, message_id: id, system_event: event)
    }

    private func items(_ rows: [ChatRow]) -> [TranscriptItem] {
        transcriptItems(ChatThreadView(
            thread: ThreadSummary(workspace_id: "w", thread_id: "t", title: "Moss", provider: "codex", model: nil, cwd: "",
                                  open: true, archived: false, last_activity_at_ms: nil, status: "idle", history_bucket: "Today"),
            rows: rows, page: ChatPage(has_older: false, cursor: nil, loading: false),
            turn: nil, approval: nil, usage: nil, stale: false, error: nil))
    }

    private func card(_ status: String, by: String? = nil, id: String = "d") -> UserQuestionCard {
        UserQuestionCard(id: id, thread_id: "t", workspace_id: "w", turn_id: "u", title: "Map size", status: status,
                         questions: [], answers: [], companion_name: "Moss", decided_by: by)
    }

    func testOneLinePerState() {
        XCTAssertEqual(delegationLine(event()), "Delegated to Moss · Map size")
        XCTAssertEqual(delegationLine(event("decided")), "Moss decided · Map size")
        XCTAssertEqual(delegationLine(event("returned")), "Moss needs your answer · Map size")
        XCTAssertEqual(delegationLine(event("closed")), "Delegation closed · Map size")
        XCTAssertEqual(delegationLine(event("later-state")), "Delegated to Moss · Map size")
    }

    func testMissingNameOrTopicAndOddWhitespace() {
        XCTAssertEqual(delegationLine(event(name: " ", topic: nil)), "Delegated to your companion")
        XCTAssertEqual(delegationLine(event("decided", name: "", topic: "")), "Your companion decided")
        XCTAssertEqual(delegationLine(event(topic: " Map\n  size ")), "Delegated to Moss · Map size")
        XCTAssertEqual(delegationLine(event(name: "Old"), name: "Moss"), "Delegated to Moss · Map size")
    }

    func testTheRowReplacesTheInstructionWhateverItsRoleOrID() {
        // The ID and the wording would hide or steer it; the core's mark comes first.
        let marked = [
            row("turn:child-event:question:delegate:d:user", event(), body: "[Verde] The user asked you to decide."),
            row("turn:x:user", event(decision: "e"), role: "user", author: "You", body: "[Verde] Decide this."),
        ]
        let out = items(marked)
        XCTAssertEqual(out.map(\.kindName), ["Delegation", "Delegation"])
        for item in out {
            guard case .delegation(_, let event) = item else { return XCTFail("a delegation") }
            XCTAssertFalse(delegationLine(event).contains("[Verde]"))
        }
    }

    func testPrivateReviewPromptsStayHidden() {
        let review = row("turn:child-event:question:review:d:user", event(), body: "[Verde] A crew question is ready for your review.")
        XCTAssertNil(delegationEvent(review))
        XCTAssertTrue(items([review]).isEmpty)
    }

    func testWordingAloneNeverMakesADelegation() {
        let quoted = row("m:user", nil, role: "user", author: "You", body: "Delegated to Moss · Map size")
        XCTAssertNil(delegationEvent(quoted))
        XCTAssertEqual(items([quoted]).map(\.kindName), ["Message"])
        var other = event()
        other.kind = "something-newer"
        XCTAssertNil(delegationEvent(row("n", other)))
    }

    func testTheCardIsNewerThanTheRow() {
        XCTAssertEqual(delegationState(event(), card: nil), "delegated")
        XCTAssertEqual(delegationState(event(), card: card("open")), "returned")
        XCTAssertEqual(delegationState(event(), card: card("snoozed")), "returned")
        XCTAssertEqual(delegationState(event(), card: card("resolved", by: "companion")), "decided")
        XCTAssertEqual(delegationState(event(), card: card("resolved", by: "user")), "closed")
        XCTAssertEqual(delegationState(event(), card: card("dismissed")), "closed")
        XCTAssertEqual(delegationState(event("decided"), card: card("open", id: "another")), "decided", "Another decision's card says nothing here")
    }

    func testOneRowPerDecision() {
        let out = items([row("one", event()), row("two", event("returned")), row("three", event(decision: "e"))])
        XCTAssertEqual(hiddenDelegations(out, answers: [:]), ["r:one"], "Only the newest line about a decision")
        // The settled card says it, so no line does; it stands where the decision was handed over.
        let settled = card("resolved", by: "companion")
        let answers = resolvedQuestionsByItem([settled], items: out)
        XCTAssertEqual(answers.values.joined().map(\.id), ["d"])
        XCTAssertEqual(hiddenDelegations(out, answers: answers), ["r:one", "r:two"])
        // Lines that name no decision can't be the same one.
        let unnamed = items([row("one", event(decision: "")), row("two", event(decision: ""))])
        XCTAssertTrue(hiddenDelegations(unnamed, answers: [:]).isEmpty)
    }

    func testFindLeavesItOut() {
        let out = items([row("one", event(), body: "[Verde] secret instruction")])
        XCTAssertEqual(out.count, 1)
        XCTAssertNil(chatFindItemID("one", in: out))
    }

    func testAnEventFromTheCoreDecodes() throws {
        let json = #"{"id":"r","role":"system","body":"","system_event":{"kind":"delegation","decision_id":"d","companion_id":"moss","companion_name":"Moss","topic":"Map size","state":"decided"}}"#
        let row = try JSONDecoder().decode(ChatRow.self, from: Data(json.utf8))
        XCTAssertEqual(delegationEvent(row).map { delegationLine($0) }, "Moss decided · Map size")
        XCTAssertNil(try JSONDecoder().decode(ChatRow.self, from: Data(#"{"id":"r","role":"user","body":"Hi"}"#.utf8)).system_event)
    }
}
