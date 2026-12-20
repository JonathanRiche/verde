import SwiftUI
import UIKit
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

    func testCompanionDecisionAndActions() throws {
        let json = """
        {"id":"decision","workspace_id":"home","thread_id":"owner","turn_id":"t",
         "title":"Release","ask":"Ship today?","why":"The build passed.","status":"open",
         "companion_id":"juniper","companion_name":" Juniper ","companion_thread_id":"owner","context_message_id":"m",
         "actions":["delegate","dismiss","snooze","delegate","unknown"],
         "questions":[{"id":"answer","kind":"text","question":"Ship today?","options":[]}]}
        """
        let card = try JSONDecoder().decode(UserQuestionCard.self, from: Data(json.utf8))
        XCTAssertEqual(card.request, "Ship today?")
        XCTAssertEqual(card.explanation, "The build passed.")
        XCTAssertEqual(card.supportedActions, [.snooze, .dismiss, .delegate])
        XCTAssertEqual(card.supportedActions.map { $0.label(companion: card.companionName) },
                       ["Snooze", "Dismiss", "Let Juniper decide"])
        let context = try XCTUnwrap(QuestionContext(card))
        XCTAssertEqual(context.thread, "owner")
        XCTAssertEqual(context.workspace, "home")
        XCTAssertEqual(context.message, "m")
        var draft = QuestionDraft(card)
        draft.fields["answer"]?.text = "Ship it"
        XCTAssertEqual(draft.answers(for: card), [.init(id: "answer", selected: [], text: "Ship it")])
        for action in card.supportedActions {
            let reply = json.replacingOccurrences(of: "open", with: action.status)
            let closed = try JSONDecoder().decode(UserQuestionCard.self, from: Data(reply.utf8))
            XCTAssertTrue(card.accepts(closed, action: action))
            XCTAssertFalse(card.accepts(closed, action: nil))
            XCTAssertTrue(closed.supportedActions.isEmpty)
            XCTAssertNil(draft.answers(for: closed))
            let unrelated = try JSONDecoder().decode(UserQuestionCard.self, from: Data(reply.replacingOccurrences(of: "home", with: "elsewhere").utf8))
            XCTAssertFalse(card.accepts(unrelated, action: action))
        }
    }

    func testDetailsPreferOwnerAndLegacyQuestionsOfferNoActions() throws {
        var card = try decode(yesNo)
        XCTAssertTrue(card.supportedActions.isEmpty)
        XCTAssertNil(QuestionContext(card))
        card.companion_thread_id = "owner"
        card.context_message_id = "context"
        XCTAssertEqual(QuestionContext(card)?.thread, "owner")
    }

    func testAnswersStayWithLoadedSourcesAcrossPagingAndNewReplies() throws {
        let history = (1...4).map { index in
            UserQuestionCard(id: "old" + String(index), thread_id: "th", workspace_id: "ws",
                             turn_id: "new", title: "Decision", status: "resolved", questions: [], answers: [],
                             context_message_id: "source" + String(index))
        }
        let prompt = TranscriptItem.message(ChatRow(id: "new", role: "user", body: "Hello", message_id: "new:user"))
        let reply = TranscriptItem.message(ChatRow(id: "reply", role: "assistant", body: "Hi", message_id: "turn:new:msg:1"))
        let source = TranscriptItem.message(ChatRow(id: "original", role: "assistant", body: "Question", message_id: "source2"))
        XCTAssertTrue(resolvedQuestionsByItem(history, items: [prompt, reply]).isEmpty)
        var items = [source, prompt, reply]
        for index in 1...3 {
            items.append(.message(ChatRow(id: "prompt-\(index)", role: "user", body: "Ordinary message", message_id: "next-\(index):user")))
            items.append(.message(ChatRow(id: "reply-\(index)", role: "assistant", body: "Juniper reply", message_id: "turn:next-\(index):msg:1")))
            XCTAssertEqual(resolvedQuestionsByItem(history, items: items), [source.id: [history[1]]])
            XCTAssertTrue(resolvedQuestionsByItem(history, items: Array(items.dropFirst())).isEmpty)
        }
        XCTAssertTrue(resolvedQuestionsByItem(history, items: [source], hidden: [source.id]).isEmpty)
        let open = try decode(yesNo)
        let answered = try decode(yesNo, answers: "[]")
        let ask = ChatRow(id: "ask", role: "system", body: "",
                          tool: ChatTool(id: "1", kind: "tool", status: "done", title: "ask_user"), message_id: "turn:turn:msg:1")
        let group = TranscriptItem.toolGroup([ask], subagent: false)
        let user = TranscriptItem.message(ChatRow(id: "user", role: "user", body: "Question", message_id: "turn:user"))
        XCTAssertEqual(resolvedQuestionsByItem([open, answered], items: [user, group, reply]), [group.id: [answered]])
        XCTAssertEqual(resolvedQuestionsByItem([answered], items: [user, reply]), [user.id: [answered]])

        // Resolved decisions created from a remote/local child notification turn anchor to childNotification.
        let childRow = ChatRow(id: "child-1", role: "user",
                               body: "[Verde remote child update]\nChat \"Test\" on richetech blocked: Sent privately for review.",
                               message_id: "turn:remote-child-event:r1:comp:2:user")
        let childItem = TranscriptItem.childNotification(childRow, [
            ChildNotification(childID: "r1", status: .blocked, reply: "Sent privately for review.", title: "Test", hostLabel: "richetech")
        ])
        let childResolved = UserQuestionCard(id: "dec-child", thread_id: "th", workspace_id: "ws", turn_id: "r1",
                                             title: "Approve login", status: "resolved", questions: [], answers: [],
                                             context_message_id: childRow.message_id)
        let childAnchored = resolvedQuestionsByItem([childResolved], items: [childItem, prompt, reply])
        XCTAssertEqual(childAnchored, [childItem.id: [childResolved]])

        // When a blocked child-event :user row is hidden from the transcript, the resolved decision
        // anchors to that turn's record_decision toolGroup and stays anchored across later turns.
        let blockedTurn = "turn:child-event:cli-turn-1:comp-1:2"
        let think = TranscriptItem.think(ChatRow(id: "think-1", role: "system", body: "Checking", message_id: "\(blockedTurn):msg:1"))
        let recordCall = ChatRow(id: "rec-1", role: "system", body: "",
                                 tool: ChatTool(id: "2", kind: "tool", status: "done", title: "MCP Tool record_decision"),
                                 message_id: "\(blockedTurn):msg:2")
        let recordGroup = TranscriptItem.toolGroup([recordCall], subagent: false)
        let blockedResolved = UserQuestionCard(id: "dec-blocked", thread_id: "th", workspace_id: "ws", turn_id: "dec-blocked",
                                               title: "Confirm host", status: "resolved", questions: [], answers: [],
                                               context_message_id: "\(blockedTurn):user")
        XCTAssertEqual(resolvedQuestionsByItem([blockedResolved], items: [think, recordGroup]), [recordGroup.id: [blockedResolved]])
        let laterPrompt = TranscriptItem.message(ChatRow(id: "later-u", role: "user", body: "Follow-up", message_id: "later:user"))
        let laterReply = TranscriptItem.message(ChatRow(id: "later-a", role: "assistant", body: "Done", message_id: "turn:later:msg:1"))
        XCTAssertEqual(
            resolvedQuestionsByItem([blockedResolved], items: [think, recordGroup, prompt, reply, laterPrompt, laterReply]),
            [recordGroup.id: [blockedResolved]]
        )

        // Off-page resolved cards never pin to the live tail; only open cards appear at the tail.
        let offPageResolved = UserQuestionCard(id: "dec-recent", thread_id: "th", workspace_id: "ws", turn_id: "old",
                                               title: "Off-page", status: "resolved", questions: [], answers: [],
                                               context_message_id: "missing")
        XCTAssertTrue(resolvedQuestionsByItem([offPageResolved], items: [prompt, reply, laterPrompt, laterReply]).isEmpty)
        XCTAssertEqual([open, childResolved, offPageResolved, history[0]].filter(\.open).map(\.id), [open.id])

        // Synthetic crew question review/delegate prompts never render as user bubbles (legacy user or new system),
        // and escalated answered cards anchor inline after the review turn's answer_question tool row.
        let reviewTurn = "turn:child-event:question:review:dec-crew-1"
        let synthLegacy = ChatRow(id: "synth-1", role: "user", author: "You",
                                  body: "[Verde] A crew question is ready for your review.",
                                  message_id: "\(reviewTurn):user")
        let synthSystem = ChatRow(id: "synth-2", role: "system", author: "System",
                                  body: "[Verde] The user asked you to decide.",
                                  message_id: "turn:child-event:question:delegate:dec-crew-1:user")
        let reviewThink = ChatRow(id: "r-think", role: "system", author: "Think", body: "Reviewing",
                                  message_id: "\(reviewTurn):msg:1")
        let reviewAnswer = ChatRow(id: "r-ans", role: "system", author: "Ran command", body: "",
                                   tool: ChatTool(id: "3", kind: "tool", status: "done", title: "MCP Tool answer_question"),
                                   message_id: "\(reviewTurn):msg:2")
        let view = ChatThreadView(
            thread: ThreadSummary(workspace_id: "ws", thread_id: "owner", title: "Moss", provider: "codex", model: nil, cwd: "",
                                  open: true, archived: false, last_activity_at_ms: nil, status: "idle", history_bucket: "Today"),
            rows: [synthLegacy, reviewThink, reviewAnswer, synthSystem,
                   ChatRow(id: "new", role: "user", body: "Hello", message_id: "new:user"),
                   ChatRow(id: "reply", role: "assistant", body: "Hi", message_id: "turn:new:msg:1")],
            page: ChatPage(has_older: false, cursor: nil, loading: false),
            turn: nil, approval: nil, usage: nil, stale: false, error: nil
        )
        let rendered = transcriptItems(view)
        XCTAssertFalse(rendered.contains { $0.id == "r:synth-1" || $0.id == "r:synth-2" })
        let escalatedWithCtx = UserQuestionCard(id: "dec-crew-1", thread_id: "owner", workspace_id: "ws",
                                                turn_id: "child-turn-99", title: "Pick App Store name",
                                                status: "resolved", questions: [], answers: [],
                                                companion_thread_id: "owner",
                                                context_message_id: "\(reviewTurn):user")
        let escalatedLegacy = UserQuestionCard(id: "dec-crew-1", thread_id: "owner", workspace_id: "ws",
                                               turn_id: "child-turn-99", title: "Pick App Store name",
                                               status: "resolved", questions: [], answers: [],
                                               companion_thread_id: "owner",
                                               context_message_id: nil)
        XCTAssertEqual(resolvedQuestionsByItem([escalatedWithCtx], items: rendered), ["r:r-ans": [escalatedWithCtx]])
        XCTAssertEqual(resolvedQuestionsByItem([escalatedLegacy], items: rendered), ["r:r-ans": [escalatedLegacy]])
    }

    func testDecisionResolvedWakeRowsParseCleanlyForLegacyUserAndSystemRoles() throws {
        let multiBody = """
        [Verde decision resolved: Mid-task replies: three calls before building (dec_3ef3aa7fa6e3fabc)]
        The user answered this pending decision:
        - While a task runs, what does plain Enter do? (enter): Keep steering as today; answer is a modifier [steer]
        - Which providers first? (providers): All providers at once [all]
        - When a message changes scope ("drop the migration")? (scope): Acknowledge and steer the running task, showing what changed [steer]

        Continue the waiting work using this decision.
        """
        let legacyRow = ChatRow(id: "wake-1", role: "user", author: "You", body: multiBody, message_id: "turn:decision:dec_3ef3aa7fa6e3fabc:user")
        let systemRow = ChatRow(id: "wake-2", role: "system", author: "System", body: multiBody, message_id: "turn:decision:dec_3ef3aa7fa6e3fabc:user")
        let view = ChatThreadView(
            thread: ThreadSummary(workspace_id: "ws", thread_id: "owner", title: "Juniper", provider: "claude", model: nil, cwd: "",
                                  open: true, archived: false, last_activity_at_ms: nil, status: "idle", history_bucket: "Today"),
            rows: [legacyRow, systemRow],
            page: ChatPage(has_older: false, cursor: nil, loading: false),
            turn: nil, approval: nil, usage: nil, stale: false, error: nil
        )
        let items = transcriptItems(view)
        XCTAssertEqual(items.count, 2)
        for item in items {
            guard case .decisionResolved(_, let resolved) = item else {
                return XCTFail("expected .decisionResolved, got \(item.kindName)")
            }
            XCTAssertEqual(resolved.title, "Mid-task replies: three calls before building")
            XCTAssertEqual(resolved.answers, [
                "Keep steering as today; answer is a modifier",
                "All providers at once",
                "Acknowledge and steer the running task, showing what changed",
            ])
        }

        let singleBody = """
        [Verde decision resolved: Re-enable Sigil Host in Mac Privacy settings (one last time) (dec_641e71c6b8cb4114)]
        The user answered this pending decision:
        - Have you switched Sigil Host on under both Screen Recording and Accessibility? (granted): Done, verify now [done]

        Continue the waiting work using this decision.
        """
        XCTAssertEqual(
            parseDecisionResolvedPrompt(role: "system", body: singleBody),
            ResolvedDecisionPrompt(title: "Re-enable Sigil Host in Mac Privacy settings (one last time)", answers: ["Done, verify now"])
        )

        let proseBody = """
        [Verde decision resolved: Re-grant Sigil Host permissions on Mac Mini (dec_b19809f7296656b0)]
        The user answered this pending decision:
        ok I did both

        Continue the waiting work using this decision.
        """
        XCTAssertEqual(
            parseDecisionResolvedPrompt(role: "user", body: proseBody),
            ResolvedDecisionPrompt(title: "Re-grant Sigil Host permissions on Mac Mini", answers: ["ok I did both"])
        )
        XCTAssertNil(parseDecisionResolvedPrompt(role: "assistant", body: proseBody))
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

    /// Mirrors Android's `FlowRow`: the three actions share one row on an iPhone 16 and only an
    /// overflowing action wraps; large Dynamic Type still wraps instead of clipping.
    @MainActor func testActionsStayInOneRowWhileTheyFit() {
        func height(_ width: CGFloat, _ size: DynamicTypeSize = .large) -> CGFloat {
            let row = QuestionActionRow(actions: UserQuestionCard.Action.allCases, companion: "Juniper") { _ in }
                .dynamicTypeSize(size)
            return UIHostingController(rootView: row)
                .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        }
        let line = height(2000)
        XCTAssertGreaterThanOrEqual(line, 44)
        // iPhone 16: 393 points less plain-list margins (2 x 20) and the card's padding (2 x 12).
        XCTAssertEqual(height(329), line, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(height(120), 3 * line - 0.5)
        XCTAssertGreaterThan(height(329, .accessibility3), line)
    }
}
