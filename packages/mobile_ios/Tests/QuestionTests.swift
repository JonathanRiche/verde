import XCTest
@testable import VerdeApp

final class QuestionTests: XCTestCase {
    private let choice = #"{"id":"color","question":"Which color?","kind":"single","options":[{"id":"r","label":"Red","recommended":true},{"id":"b","label":"Blue","description":"Cool"}],"allow_other":true}"#
    private let yesNo = #"{"id":"go","question":"Continue?","kind":"yes_no","options":[{"id":"yes","label":"Yes"},{"id":"no","label":"No"}],"default":["no"]}"#

    private func decode(_ prompts: String, answers: String? = nil) throws -> UserQuestionCard {
        let json = """
        {"id":"card","workspace_id":"ws","thread_id":"th","turn_id":"turn","title":"Setup",
         "status":"\(answers == nil ? "open" : "resolved")","questions":[\(prompts)],"answers":\(answers ?? "null")}
        """
        return try JSONDecoder().decode(UserQuestionCard.self, from: Data(json.utf8))
    }

    func testExplicitDefaultAndExclusiveOther() throws {
        let card = try decode(choice + "," + yesNo)
        var draft = QuestionDraft(card)
        XCTAssertEqual(draft.fields["go"]?.selected, ["no"])
        XCTAssertNil(draft.answers(for: card), "Recommended alone must not preselect")
        draft.fields["color"]?.choose("r", multiple: false)
        draft.fields["color"]?.chooseOther(multiple: false)
        XCTAssertNil(draft.answers(for: card))
        draft.fields["color"]?.text = " Green "
        XCTAssertEqual(draft.answers(for: card)?.first, .init(id: "color", selected: [], other: "Green"))
        draft.fields["color"]?.choose("b", multiple: false)
        XCTAssertEqual(draft.answers(for: card)?.first, .init(id: "color", selected: ["b"]))
    }

    func testMultiTextAndSummary() throws {
        let prompts = choice.replacingOccurrences(of: "single", with: "multi") +
            #",{"id":"why","question":"Why?","kind":"text","options":[]}"#
        let card = try decode(prompts)
        var draft = QuestionDraft(card)
        for id in ["r", "b", "r"] { draft.fields["color"]?.choose(id, multiple: true) }
        draft.fields["color"]?.chooseOther(multiple: true)
        draft.fields["color"]?.text = "Green"
        draft.fields["why"]?.text = " "
        XCTAssertNil(draft.answers(for: card))
        draft.fields["why"]?.text = String(repeating: "é", count: 801)
        XCTAssertNil(draft.answers(for: card))
        draft.fields["why"]?.text = "Calm"
        let answers = try XCTUnwrap(draft.answers(for: card))
        XCTAssertEqual(answers, [.init(id: "color", selected: ["b"], other: "Green"), .init(id: "why", selected: [], text: "Calm")])
        let resolved = try decode(prompts, answers: String(decoding: JSONEncoder().encode(answers), as: UTF8.self))
        XCTAssertNil(draft.answers(for: resolved))
        XCTAssertEqual(resolved.questions.map { resolved.summary(for: $0) }, ["Blue, Green", "Calm"])
    }

    func testQuickActionRequiresExactOpenCardAndTurn() throws {
        let action = QuickAnswer(workspace: "ws", thread: "th", turn: "turn", cardID: "card",
                                 promptID: "go", optionID: "yes", expires: .now.advanced(by: .seconds(10)))
        let card = try decode(yesNo)
        XCTAssertEqual(action.answer(for: card), .init(id: "go", selected: ["yes"]))
        XCTAssertNil(action.answer(for: try decode(choice)))
        XCTAssertNil(action.answer(for: try decode(yesNo + "," + choice)))
        XCTAssertNil(action.answer(for: try decode(yesNo, answers: "[]")))
        for wrong in ["workspace", "thread", "turn", "card", "expired"] {
            let stale = QuickAnswer(workspace: wrong == "workspace" ? "other" : "ws",
                                    thread: wrong == "thread" ? "other" : "th", turn: wrong == "turn" ? "other" : "turn",
                                    cardID: wrong == "card" ? "other" : "card", promptID: "go", optionID: "yes",
                                    expires: wrong == "expired" ? .now : action.expires)
            XCTAssertNil(stale.answer(for: card))
        }
    }
}
