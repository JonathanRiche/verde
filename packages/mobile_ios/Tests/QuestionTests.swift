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

    // MARK: `companion.delegation.v1` fields

    private func decision(_ extra: String = "", status: String = "open") throws -> UserQuestionCard {
        let json = """
        {"id":"d","workspace_id":"ws","thread_id":"th","turn_id":"t","title":"Map size","status":"\(status)",
         "companion_name":"Moss","actions":["delegate"],"questions":[\(yesNo)]\(extra)}
        """
        return try JSONDecoder().decode(UserQuestionCard.self, from: Data(json.utf8))
    }

    func testAnOlderHostsCardHasNoneOfTheNewFields() throws {
        let card = try decision()
        XCTAssertNil(card.createdAt)
        XCTAssertNil(card.place)
        XCTAssertNil(card.remember)
        XCTAssertNil(card.rememberScope)
        XCTAssertNil(card.quiet)
        XCTAssertFalse(card.decidedByCompanion)
        XCTAssertEqual(card.asker, "Moss")
    }

    func testNewFieldsDecode() throws {
        let card = try decision(#"""
        ,"created_at_ms":1700000000000,"updated_at_ms":1700000000001,"origin":"crew","decision_type":"map-size",
        "escalation_reason":"material_tradeoff","quiet":true,"unknown_later":{"a":1},
        "source":{"workspace_id":"w2","workspace_label":"Shovel Builder","thread_id":"c","title":"Level design","runtime_id":""}
        """#)
        XCTAssertEqual(card.createdAt, 1_700_000_000_000)
        XCTAssertEqual(card.updated_at_ms, 1_700_000_000_001)
        XCTAssertEqual(card.origin, "crew")
        XCTAssertEqual(card.decision_type, "map-size")
        XCTAssertEqual(card.escalation_reason, "material_tradeoff")
        XCTAssertEqual(card.quiet, true)
        XCTAssertEqual(card.place, "Shovel Builder · Level design")
        XCTAssertNil(try decision(#","created_at_ms":0"#).createdAt, "0 is no date")
    }

    func testAnOfferForThisHostHasAnEmptyRuntimeAndIsKept() throws {
        func offer(_ runtime: String, workspace: String = "ws", type: String = "map-size", preview: String = "Moss · Shovel Builder · map size") throws -> UserQuestionCard {
            try decision(#","remember":{"companion_id":"m",\#(runtime)"workspace_id":"\#(workspace)","decision_type":"\#(type)","label":"map size","preview":"\#(preview)"}"#)
        }
        for (runtime, expected) in [(#""runtime_id":"","#, ""), ("", ""), (#""runtime_id":"rt-far","#, "rt-far")] {
            let scope = try XCTUnwrap(try offer(runtime).rememberScope)
            XCTAssertEqual(scope.runtime_id, expected)
            XCTAssertEqual(scope.workspace_id, "ws")
            XCTAssertEqual(scope.decision_type, "map-size")
        }
        XCTAssertEqual(try offer("").rememberPreview, "Moss · Shovel Builder · map size")
        // Without the scope or the words for it there is nothing to agree to.
        XCTAssertNil(try offer("", workspace: "").rememberScope)
        XCTAssertNil(try offer("", type: "").rememberScope)
        XCTAssertNil(try offer("", preview: " ").rememberScope)
    }

    func testWhoDecidedIsSaid() throws {
        let answers = #","answers":[{"id":"go","selected":["yes"]}]"#
        let companion = try decision(#","decided_by":"companion""# + answers, status: "resolved")
        XCTAssertTrue(companion.decidedByCompanion)
        XCTAssertEqual(companion.settledLine, "Map size · Moss decided: Yes")
        let user = try decision(#","decided_by":"user""# + answers, status: "resolved")
        XCTAssertEqual(user.settledLine, "Map size · Answered: Yes")
        XCTAssertEqual(try decision(answers, status: "resolved").answeredLabel, "Answered", "An older host names nobody")
        XCTAssertFalse(try decision(#","decided_by":"companion""#).decidedByCompanion, "Still open")
    }
}

// MARK: - Answering

/// A `ChatCore` whose host has structured questions: it lists `open` and answers what `reply` says.
private final class QuestionCore: HostCore {
    let base: ChatCore
    private let lock = NSLock()
    private var results: [String: Data] = [:]
    private var _open: [String]
    private var _reply: (state: String, code: String?, card: String?) = ("succeeded", nil, nil)
    private var _refuseLists = false
    var open: [String] { get { lock.withLock { _open } } set { lock.withLock { _open = newValue } } }
    var reply: (state: String, code: String?, card: String?) { get { lock.withLock { _reply } } set { lock.withLock { _reply = newValue } } }
    var refuseLists: Bool { get { lock.withLock { _refuseLists } } set { lock.withLock { _refuseLists = newValue } } }

    init(_ saved: SavedHost, open: [String]) { base = ChatCore(saved); _open = open }

    var sent: [EventQuestionAnswer] {
        base.events.all.compactMap { if case .question_answer(let event) = $0 { return event }; return nil }
    }

    func handle(_ bytes: Data) throws -> Data {
        switch try JSONDecoder().decode(Event.self, from: bytes) {
        case .question_list(let event):
            if refuseLists { base.operation(event.intent_id, "failed", LocalError(code: "remote_error", message: "")); break }
            keep(event.intent_id, #"{"data":{"items":["# + open.joined(separator: ",") + "]}}")
            base.operation(event.intent_id, "succeeded")
        case .question_answer(let event):
            let reply = reply
            if let card = reply.card { keep(event.intent_id, #"{"data":"# + card + "}") }
            base.operation(event.intent_id, reply.state, reply.code.map { LocalError(code: "remote_error", message: "", rpc_code: $0) })
        default: break
        }
        return try base.handle(bytes)
    }
    private func keep(_ intent: String, _ json: String) { lock.withLock { results["questions:" + intent] = Data(json.utf8) } }

    func query(_ selector: String) throws -> Data {
        if let result = lock.withLock({ results[selector] }) { return result }
        let data = try base.query(selector)
        guard selector == "hosts" else { return data }
        var hosts = try JSONDecoder().decode(HostsQuery.self, from: data)
        for index in (hosts.data?.items ?? []).indices {
            hosts.data?.items[index].capabilities = ["chat.questions.v1", "companion.delegation.v1"]
            hosts.data?.items[index].scopes = ["chat:read", "chat:write"]
        }
        return try encoded(hosts)
    }
    func close() { base.close() }
}

@MainActor
final class QuestionAnswerTests: XCTestCase {
    private func card(_ status: String = "open", id: String = "d", decidedBy: String? = nil) -> String {
        """
        {"id":"\(id)","workspace_id":"ws","thread_id":"th","turn_id":"t","title":"Map size","status":"\(status)","companion_name":"Moss",
         "actions":["delegate","dismiss"],"questions":[{"id":"go","question":"Big?","kind":"yes_no","options":[{"id":"yes","label":"Yes"},{"id":"no","label":"No"}]}],
         \(decidedBy.map { #""decided_by":"\#($0)","# } ?? "")
         "remember":{"companion_id":"m","runtime_id":"","workspace_id":"shovel","workspace_label":"Shovel Builder","decision_type":"map-size","preview":"Moss · Shovel Builder · map size"}}
        """
    }

    /// One ready host whose feed has read `open` once.
    private func start(_ open: [String]) async throws -> (hosts: HostsModel, session: PairingModel, core: QuestionCore, watch: Task<Void, Never>) {
        let storage = MemoryStorage()
        storage.set(HostsModel.catalogKey, try encoded(HostCatalog(hosts: [SavedHost(id: "alpha", label: "Studio")], active: "alpha")))
        var made: QuestionCore?
        let hosts = HostsModel(storage: storage, cache: nil, deviceLabel: "Test phone") { saved, store in
            let core = QuestionCore(saved, open: open)
            made = core
            return CoreHost(core: core, store: store, transport: NullTransport(), storage: HostScopedStorage(base: storage, hostID: saved.id))
        }
        hosts.foreground(true)
        hosts.network(NetworkState(available: true, id: "net-1"))
        hosts.begin()
        try await waitUntil("ready") { hosts.session("alpha")?.questionsReady == true }
        let session = try XCTUnwrap(hosts.session("alpha"))
        let watch = Task { await session.questions.watch(session) }
        try await waitUntil("first list") { session.questions.loaded }
        return (hosts, session, try XCTUnwrap(made), watch)
    }

    func testDelegatingOnceSendsNoScopeAndRememberingSendsTheOffer() async throws {
        let (hosts, session, core, watch) = try await start([card(), card(id: "e")])
        let feed = session.questions
        XCTAssertTrue(session.supportsDelegation)
        core.reply = ("succeeded", nil, card("delegated"))
        feed.submit(feed.cards[0], action: .delegate, session: session)
        try await waitUntil("delegated") { feed.cards.map(\.id) == ["e"] && feed.sending.isEmpty }
        XCTAssertEqual(core.sent.first?.action, "delegate")
        XCTAssertNil(core.sent.first?.remember, "Once, unless the user ticked the box")

        core.reply = ("succeeded", nil, card("delegated", id: "e"))
        let second = feed.cards[0]
        feed.submit(second, action: .delegate, remember: second.rememberScope, session: session)
        try await waitUntil("remembered") { feed.cards.isEmpty && feed.sending.isEmpty }
        let scope = try XCTUnwrap(core.sent.last?.remember)
        XCTAssertEqual([scope.runtime_id, scope.workspace_id, scope.decision_type], ["", "shovel", "map-size"])
        XCTAssertEqual(core.sent.count, 2)
        watch.cancel()
        await hosts.close()
    }

    func testAScopeNeverGoesWithAnotherAction() async throws {
        let (hosts, session, core, watch) = try await start([card()])
        let open = session.questions.cards[0]
        core.reply = ("succeeded", nil, card("resolved"))
        session.questions.submit(open, answers: [.init(id: "go", selected: ["yes"])], remember: open.rememberScope, session: session)
        try await waitUntil("answered") { session.questions.cards.isEmpty }
        XCTAssertNil(core.sent.first?.action)
        XCTAssertNil(core.sent.first?.remember)
        watch.cancel()
        await hosts.close()
    }

    func testAChangedScopeKeepsTheCardOpen() async throws {
        let (hosts, session, core, watch) = try await start([card()])
        let feed = session.questions, open = feed.cards[0], revision = session.questionRevision
        core.reply = ("failed", "scope_changed", nil)
        feed.submit(open, action: .delegate, remember: open.rememberScope, session: session)
        try await waitUntil("refused") { feed.failures["d"] == .scopeChanged }
        XCTAssertEqual(feed.cards, [open])
        XCTAssertTrue(feed.sending.isEmpty)
        XCTAssertNil(feed.notice)
        XCTAssertGreaterThan(session.questionRevision, revision, "The offer is read again")
        watch.cancel()
        await hosts.close()
    }

    func testAnsweredElsewhereIsSaidOnceAndNotNowIsAFailure() async throws {
        let (hosts, session, core, watch) = try await start([card()])
        let feed = session.questions, open = feed.cards[0]
        // The host refuses but still lists it: it can be tried again.
        core.reply = ("failed", "invalid_state", nil)
        feed.submit(open, action: .dismiss, session: session)
        try await waitUntil("refused") { feed.failures["d"] == .unconfirmed }
        XCTAssertEqual(feed.cards, [open])
        XCTAssertNil(feed.notice)
        // It is gone from the list: another device was first.
        core.open = []
        feed.submit(open, action: .dismiss, session: session)
        try await waitUntil("settled") { feed.notice == "Already answered: Map size" }
        XCTAssertTrue(feed.cards.isEmpty)
        XCTAssertNil(feed.failures["d"])
        watch.cancel()
        await hosts.close()
    }

    func testAFailedReadKeepsTheCardsButSendsNothing() async throws {
        let (hosts, session, core, watch) = try await start([card()])
        let feed = session.questions
        watch.cancel()
        core.refuseLists = true
        let sink = QuestionLog.sink
        QuestionLog.sink = { _ in }
        defer { QuestionLog.sink = sink; QuestionLog.reset() }
        let again = Task { await feed.watch(session) }
        try await waitUntil("stale") { feed.stale }
        XCTAssertEqual(feed.cards.map(\.id), ["d"])
        feed.submit(feed.cards[0], action: .dismiss, session: session)
        XCTAssertTrue(feed.sending.isEmpty)
        XCTAssertTrue(core.sent.isEmpty)
        again.cancel()
        core.refuseLists = false
        let fresh = Task { await feed.watch(session) }
        try await waitUntil("fresh") { !feed.stale }
        fresh.cancel()
        await hosts.close()
    }

    func testTheHostsQuestionsReachTheInbox() async throws {
        let (hosts, session, _, watch) = try await start([card()])
        let browse = BrowseModel(hosts: hosts)
        try await waitUntil("listed") { needsYouInbox(needsYouHosts(browse)).questions.count == 1 }
        let inbox = needsYouInbox(needsYouHosts(browse))
        XCTAssertEqual(inbox.questions.first?.host, "alpha")
        XCTAssertEqual(inbox.questions.first?.hostLabel, "Studio")
        XCTAssertEqual(inbox.questions.first?.reach, .live)
        XCTAssertEqual(session.questions.cards.count, 1)
        watch.cancel()
        await hosts.close()
    }
}
