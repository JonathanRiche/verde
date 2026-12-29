import XCTest
@testable import VerdeApp

/// D-09 / I-05 approvals over a fake core serving real core `thread:` projections recorded from the
/// core's approval harness (shared Android fixtures, d09/README.md). Receipts are synthesized.
@MainActor
final class ApprovalTests: XCTestCase {
    private var harness = ChatHarness()
    private var models: [TranscriptModel] = []

    override func tearDown() async throws {
        models.forEach { $0.stop() }
        await harness.close()
    }

    private var core: ChatCore { harness.core }

    private func open(_ thread: String = "approval-command", onDecide: ((ChatCore, String) -> Void)? = nil) async throws -> TranscriptModel {
        try await harness.launch(setup: { $0.thread = thread; $0.onDecide = onDecide },
                                 make: { ChatCore($0, directory: "d09", thread: thread) })
        let model = TranscriptModel(browse: harness.browse, workspaceID: chatWS, threadID: chatThread, unfocusDelay: 0.05,
                                    outcomeDelay: 0.3)
        models.append(model)
        model.start()
        model.setVisible(true)
        try await waitUntil("approval") { model.thread?.approval != nil }
        return model
    }

    private var decisions: [EventApprovalDecide] {
        core.events.all.compactMap { if case .approval_decide(let e) = $0 { return e }; return nil }
    }
    private func phase(_ model: TranscriptModel) -> ApprovalPhase? {
        model.thread?.approval.map { approvalPhase($0, model.approvals.local) }
    }

    func testApproveTargetsTheCurrentCallThenConfirmsAndReportsTheOutcome() async throws {
        let model = try await open()
        let approval = try XCTUnwrap(model.thread?.approval)
        XCTAssertEqual(approvalPreview(approval).command, "zig build test --summary all")
        XCTAssertTrue(model.items.contains { if case .approval = $0 { return true }; return false })
        XCTAssertEqual(phase(model), .idle)

        XCTAssertTrue(model.approvals.decide(approval, .approve))
        // In flight: both choices locked, the chosen one says so.
        XCTAssertEqual(phase(model), .sending(.approve))
        XCTAssertFalse(model.approvals.decide(approval, .deny))
        try await waitUntil("decision") { decisions.count == 1 }
        let sent = decisions[0]
        XCTAssertEqual(sent.turn_id, "fixture-turn")
        XCTAssertEqual(sent.call_id, "call-cmd")
        XCTAssertEqual(sent.decision, .approve)
        XCTAssertEqual(sent.workspace_id, chatWS)
        XCTAssertEqual(sent.thread_id, chatThread)

        // The host accepted it: confirmed, nothing left to tap twice.
        harness.deliver { core in core.operation(sent.intent_id, "succeeded"); core.thread = "approval-sent" }
        try await waitUntil("sent") { phase(model) == .sent(.approve) }
        XCTAssertFalse(phase(model)?.canDecide ?? true)

        // The tail clears it: the card leaves and the outcome is reported.
        harness.deliver { $0.thread = "approval-resolved" }
        try await waitUntil("resolved") { model.thread != nil && model.thread?.approval == nil }
        XCTAssertEqual(model.approvals.outcome?.outcome, .approved)
        XCTAssertEqual(decisions.count, 1)
    }

    func testSharedHelpersForNotificationActions() async throws {
        // I-08 path: read the open thread's approval straight from the core, then decide it.
        let fake = ChatCore(SavedHost(id: "alpha", label: "Studio"), directory: "d09", thread: "approval-command")
        fake.ensured = true
        let host = CoreHost(core: fake, store: CoreViewStore(), transport: NullTransport(), storage: MemoryStorage())
        let target = await currentApprovalTarget(host: host, workspaceID: chatWS, threadID: chatThread)
        XCTAssertEqual(target, ApprovalTarget(workspaceID: chatWS, threadID: chatThread, turnID: "fixture-turn", callID: "call-cmd"))
        let result = await decideApproval(host: host, target: try XCTUnwrap(target), decision: .deny, intentID: "intent-1")
        XCTAssertEqual(result, .sent("intent-1"))
        let event = try XCTUnwrap(fake.events.all.compactMap { if case .approval_decide(let e) = $0 { return e }; return nil }.first)
        XCTAssertEqual(event.decision, .deny)
        XCTAssertEqual(event.intent_id, "intent-1")
        // A pending decision is not re-offered as a target.
        let pending = await currentApprovalTarget(host: host, workspaceID: chatWS, threadID: chatThread)
        XCTAssertNil(pending)
        fake.thread = "approval-resolved"
        let resolved = await currentApprovalTarget(host: host, workspaceID: chatWS, threadID: chatThread)
        XCTAssertNil(resolved)
        try await host.shutdown()
    }

    /// The next request is already on screen when the answer to the earlier one is refused.
    func testARefusedAnswerIsSaidAndNeverReachesTheNextRequest() async throws {
        let model = try await open()
        let first = try XCTUnwrap(model.thread?.approval)
        XCTAssertTrue(model.approvals.decide(first, .approve))
        try await waitUntil("decision") { decisions.count == 1 }
        harness.deliver { $0.thread = "approval-request" }
        try await waitUntil("next request") { model.thread?.approval?.call_id == "call-next" }
        XCTAssertNil(model.approvals.outcome, "its receipt says what became of the answer")
        XCTAssertEqual(phase(model), .idle)
        let id = decisions[0].intent_id
        harness.deliver { $0.operation(id, "failed", LocalError(code: "remote_error", message: "", rpc_code: "not_found")) }
        try await waitUntil("notice") { model.approvals.outcome?.outcome == .refused }
        XCTAssertEqual(ApprovalOutcome.refused.text, "Your answer had no effect. That request is no longer waiting.")
        XCTAssertEqual(phase(model), .idle, "the next request still waits for its own answer")
        XCTAssertEqual(decisions.count, 1)
    }

    func testAnAnswerThatCameTooLateIsNotReportedAsApproved() async throws {
        let model = try await open()
        XCTAssertTrue(model.approvals.decide(try XCTUnwrap(model.thread?.approval), .approve))
        try await waitUntil("decision") { decisions.count == 1 }
        harness.deliver { $0.thread = "approval-resolved" }
        try await waitUntil("gone") { model.thread != nil && model.thread?.approval == nil }
        XCTAssertNil(model.approvals.outcome)
        let id = decisions[0].intent_id
        harness.deliver { $0.operation(id, "failed", LocalError(code: "stale_approval", message: "")) }
        try await waitUntil("notice") { model.approvals.outcome?.outcome == .refused }
    }

    /// A notification or the voice names its request. Another one, or none, is not answered.
    func testAnAnswerForAnotherRequestSendsNothing() async throws {
        let model = try await open("approval-request")
        for call in ["call-cmd", nil] {
            let sent = await model.decideFromNotification(.init(decision: .approve, turnID: "fixture-turn", callID: call), wait: .seconds(2))
            XCTAssertFalse(sent)
            XCTAssertEqual(model.approvals.outcome?.outcome, .refused)
        }
        XCTAssertEqual(decisions.count, 0)
        let sent = await model.decideFromNotification(.init(decision: .deny, turnID: "fixture-turn", callID: "call-next"), wait: .seconds(2))
        XCTAssertTrue(sent)
        try await waitUntil("decision") { decisions.count == 1 }
        XCTAssertEqual(decisions[0].call_id, "call-next")
    }

    func testRequestPartsAndTheRealText() async throws {
        let model = try await open("approval-request")
        let approval = try XCTUnwrap(model.thread?.approval)
        let request = try XCTUnwrap(approval.request)
        // The command that will run, not the one its own text spells.
        XCTAssertEqual(request.text, #"echo "{ \"command\": \"ls\" }" ‹U+202E›txt"#)
        XCTAssertEqual(request.says, "List files")
        XCTAssertEqual(request.speaker, "Claude")
        XCTAssertEqual(request.warnings.count, 1)
        // Marked: Copy asks the computer, and says so when it can't have the text.
        let missing = await model.approvals.realText(approval)
        XCTAssertNil(missing)
        harness.core.approvalText = "echo \u{202E}txt"
        let real = await model.approvals.realText(approval)
        XCTAssertEqual(real, "echo \u{202E}txt")
        var exact = approval
        exact.request?.exact = true
        let shown = await model.approvals.realText(exact)
        XCTAssertEqual(shown, request.text)
        exact.request = nil
        let old = await model.approvals.realText(exact)
        XCTAssertEqual(old, approval.body)
    }

    func testCutTextSaysHowMuchIsHidden() {
        XCTAssertNil(hiddenLines(all: 0, one: 0, two: 0, limit: 6))
        XCTAssertEqual(hiddenLines(all: 100, one: 20, two: 40, limit: 6), 0)
        XCTAssertEqual(hiddenLines(all: 400, one: 20, two: 40, limit: 6), 14)
        XCTAssertNil(moreLinesLabel("make", hidden: 0, limit: 6, opened: false))
        XCTAssertEqual(moreLinesLabel("make", hidden: 14, limit: 6, opened: false), "14 more lines · Show all")
        XCTAssertEqual(moreLinesLabel("make", hidden: 1, limit: 6, opened: false), "1 more line · Show all")
        XCTAssertEqual(moreLinesLabel("make", hidden: 14, limit: 6, opened: true), "Show less")
        // Not measured yet: a long text is taken for cut.
        XCTAssertEqual(moreLinesLabel(String(repeating: "x", count: 500), hidden: nil, limit: 6, opened: false), "Show all")
        XCTAssertNil(moreLinesLabel("make", hidden: nil, limit: 6, opened: false))
        // Tinting changes no character.
        let change = "--- a\n+++ a\n-one\n+two\n\n x"
        XCTAssertEqual(String(approvalChangeText(change).characters), change)
    }

    func testPhaseRules() throws {
        func approval(_ name: String) throws -> ChatApproval { try XCTUnwrap(SharedFixtures.thread("d09", name).data?.approval) }
        let idle = try approval("approval-command"), pending = try approval("approval-pending")
        let stale = try approval("approval-stale"), failed = try approval("approval-failed")
        XCTAssertEqual(idle.resolution, "idle")
        XCTAssertEqual(pending.resolution, "pending")
        XCTAssertEqual(stale.resolution, "failed")
        XCTAssertTrue(staleApprovalError(stale.error))
        XCTAssertEqual(failed.resolution, "failed")
        XCTAssertFalse(staleApprovalError(failed.error))
        XCTAssertEqual(failed.error?.delivery, "uncertain")
        XCTAssertNil(SharedFixtures.thread("d09", "approval-resolved").data?.approval)

        let sending = LocalDecision(key: idle.key, decision: .approve, state: .sending)
        var sent = sending; sent.state = .sent
        var staleLocal = sending; staleLocal.state = .stale
        var other = sending; other.key = "other"
        XCTAssertEqual(approvalPhase(idle, nil), .idle)
        XCTAssertEqual(approvalPhase(idle, sending), .sending(.approve))
        XCTAssertEqual(approvalPhase(pending, sending), .sending(.approve))
        XCTAssertEqual(approvalPhase(pending, nil), .sending(nil))
        XCTAssertEqual(approvalPhase(pending, sent), .sent(.approve))
        XCTAssertEqual(approvalPhase(stale, sending), .stale)
        XCTAssertEqual(approvalPhase(idle, staleLocal), .stale)
        XCTAssertEqual(approvalPhase(failed, sending), .failed(.approve, uncertain: true))
        // A decision for another call never leaks onto this card.
        XCTAssertEqual(approvalPhase(idle, other), .idle)
        XCTAssertTrue(ApprovalPhase.idle.canDecide)
        XCTAssertTrue(ApprovalPhase.failed(nil, uncertain: false).canDecide)
        XCTAssertFalse(ApprovalPhase.sending(nil).canDecide)
        XCTAssertFalse(ApprovalPhase.stale.canDecide)
        // Haptics and announcements follow phase edges only.
        XCTAssertEqual(tapFeedback(.approve), .confirm)
        XCTAssertEqual(tapFeedback(.deny), .reject)
        XCTAssertNil(phaseFeedback(from: .idle, to: .sending(.approve)))
        XCTAssertEqual(phaseFeedback(from: .sending(.approve), to: .sent(.approve)), .confirm)
        XCTAssertNil(phaseFeedback(from: .sent(.approve), to: .sent(.approve)))
        XCTAssertNil(phaseAnnouncement(from: .sending(.deny), to: .idle))
        XCTAssertEqual(tapFeedback(.approveRest), .confirm)
        let tooEarly = LocalDecision(key: idle.key, decision: .approveRest, state: .failed,
            error: LocalError(code: "remote_error", message: "Wait a moment before allowing the rest of this turn.", rpc_code: "too_early"))
        let earlyPhase = approvalPhase(idle, tooEarly)
        XCTAssertTrue(earlyPhase.canDecide)
        XCTAssertEqual(phaseText(earlyPhase), "Wait a moment before allowing the rest of this turn.")
    }

    func testApproveRestAndAskAgainSendDedicatedEvents() async throws {
        let fake = ChatCore(SavedHost(id: "alpha", label: "Studio"), directory: "d09", thread: "approval-command")
        fake.ensured = true
        let host = CoreHost(core: fake, store: CoreViewStore(), transport: NullTransport(), storage: MemoryStorage())
        let target = ApprovalTarget(workspaceID: chatWS, threadID: chatThread, turnID: "fixture-turn", callID: "call-cmd")
        let restResult = await decideApproval(host: host, target: target, decision: .approveRest, intentID: "intent-rest")
        XCTAssertEqual(restResult, .sent("intent-rest"))
        let decideEvent = try XCTUnwrap(fake.events.all.compactMap { if case .approval_decide(let e) = $0 { return e }; return nil }.first)
        XCTAssertEqual(decideEvent.decision, .approve_rest)
        XCTAssertEqual(decideEvent.call_id, "call-cmd")

        let askResult = await askAgainTurn(host: host, workspaceID: chatWS, threadID: chatThread, turnID: "fixture-turn", intentID: "intent-ask")
        XCTAssertEqual(askResult, .sent("intent-ask"))
        let askEvent = try XCTUnwrap(fake.events.all.compactMap { if case .turn_ask_again(let e) = $0 { return e }; return nil }.first)
        XCTAssertEqual(askEvent.turn_id, "fixture-turn")
        XCTAssertEqual(askEvent.workspace_id, chatWS)
        XCTAssertEqual(askEvent.thread_id, chatThread)
        try await host.shutdown()
    }
}
