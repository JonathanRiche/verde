import XCTest
@testable import VerdeApp

/// R2.3: the Companions tab's cards, pills, crew groups, @mentions and the new row fields.
final class CompanionsTabTests: XCTestCase {
    private let labels = ["w1": "verde", "w2": "cloud", "w3": "website"]

    private func row(_ id: String = "a", name: String = "Juniper") -> CompanionRow {
        CompanionRow(id: id, name: name, thread_id: "t-" + id)
    }

    private func crew(_ workspace: String, _ thread: String, status: String, title: String = "Task", at: Int64 = 0) -> CompanionCrewEntry {
        CompanionCrewEntry(companion_id: "a", workspace_id: workspace, thread_id: thread, title: title, status: status, updated_at_ms: at)
    }

    func testDecodesLeadNeedsYouAndRoutines() throws {
        let json = #"{"id":"a","name":"Juniper","lead":true,"routines_freely":true,"needs_you":2}"#
        let decoded = try JSONDecoder().decode(CompanionRow.self, from: Data(json.utf8))
        XCTAssertTrue(decoded.lead)
        XCTAssertTrue(decoded.leadKnown)
        XCTAssertEqual(decoded.needs_you, 2)
        XCTAssertTrue(decoded.routines_freely)
        let old = try JSONDecoder().decode(CompanionRow.self, from: Data(#"{"id":"b","name":"Otto"}"#.utf8))
        XCTAssertFalse(old.leadKnown, "hosts without R2 fields hide Make lead")
        XCTAssertNil(old.needs_you)
    }

    func testLeadTravelsOnlyWhenSet() {
        XCTAssertNil(CompanionPatch().params(id: "a")["lead"])
        guard case .bool(true)? = CompanionPatch(lead: true).params(id: "a")["lead"] else { return XCTFail("lead missing") }
    }

    func testStatusLines() {
        let connected = true
        let working = companionCardInfo(row: row(), crew: [crew("w1", "c1", status: "running"), crew("w2", "c2", status: "running"),
                                                           crew("w1", "c3", status: "running")],
                                        ownStatus: "idle", needs: [], connected: connected, labels: labels)
        XCTAssertEqual(working.status, "Working in verde, cloud")
        XCTAssertEqual(working.state, .working)
        XCTAssertEqual(working.working, 3)

        let needs = [NeedsYouItem(workspaceID: "w1", threadID: "c1", title: "run benchmark", workspaceLabel: "verde", reason: needReason(.needs_approval))]
        let waiting = companionCardInfo(row: row(), crew: [], ownStatus: nil, needs: needs, connected: connected, labels: labels)
        XCTAssertEqual(waiting.status, "Approve: run benchmark")
        XCTAssertEqual(waiting.state, .waiting)
        XCTAssertEqual(waiting.needsYou, 1)

        let done = companionCardInfo(row: row(), crew: [crew("w1", "c1", status: "completed", title: "weekly notes summary", at: 5)],
                                     ownStatus: "idle", needs: [], connected: connected, labels: labels)
        XCTAssertEqual(done.status, "Done: weekly notes summary")

        var limited = row()
        limited.scopeRaw = "selected"
        limited.scope_workspace_ids = ["w3"]
        XCTAssertEqual(companionCardInfo(row: limited, crew: [], ownStatus: nil, needs: [], connected: connected, labels: labels).status,
                       "Idle · website only")
        XCTAssertEqual(companionCardInfo(row: row(), crew: [], ownStatus: "running", needs: [], connected: connected, labels: labels).state, .thinking)
        XCTAssertEqual(companionCardInfo(row: row(), crew: [], ownStatus: nil, needs: [], connected: false, labels: labels).state, .blocked)
    }

    func testPills() {
        XCTAssertEqual(companionScopePill(row(), labels: labels), "↔ All workspaces")
        var limited = row()
        limited.scopeRaw = "selected"
        limited.scope_workspace_ids = ["w1"]
        XCTAssertEqual(companionScopePill(limited, labels: labels), "↔ verde")
        limited.scope_workspace_ids = ["w1", "w2", "w3"]
        XCTAssertEqual(companionScopePill(limited, labels: labels), "↔ 3 workspaces")
        XCTAssertEqual(companionWorkingPill(3), "3 working")
        XCTAssertNil(companionWorkingPill(0))
        XCTAssertEqual(CompanionMainTab.allCases.map(\.label), ["Chat", "Needs you", "Activity", "Files", "Routines", "Memory", "Skills", "Rules", "Decisions", "Crew"])
    }

    func testCrewByWorkspace() {
        let groups = companionCrewByWorkspace([crew("w1", "a", status: "running", at: 1), crew("w2", "b", status: "completed", at: 3),
                                               crew("w1", "c", status: "completed", at: 2)], labels: labels)
        XCTAssertEqual(groups.map(\.label), ["cloud", "verde"])
        XCTAssertEqual(groups[1].entries.map(\.thread_id), ["c", "a"])
    }

    func testRemoteCrewShowsItsMachineInsteadOfAWorkspace() {
        var remote = crew("w1", "far", status: "running", at: 9)
        remote.host = CompanionLinkHost(runtime_id: "rt", label: "Studio Mac")
        let local = crew("w1", "near", status: "running", at: 1)
        XCTAssertEqual(companionCrewByWorkspace([remote, local], labels: labels).map(\.label), ["Studio Mac", "verde"])
        XCTAssertEqual(companionCardInfo(row: row(), crew: [remote, local], ownStatus: nil, needs: [], connected: true, labels: labels).status,
                       "Working in Studio Mac, verde")
        let items = activityItems(crew: [CrewLink(entry: remote), CrewLink(entry: local)], home: nil, workspaces: nil, companion: nil)
        XCTAssertEqual(items.map { $0.host?.placeLabel }, ["Studio Mac", nil])
        XCTAssertEqual(CompanionLinkHost(runtime_id: "rt", label: "rt").placeLabel, "another machine", "never a bare id")
    }

    func testMentions() {
        let juniper = row("a", name: "Juniper"), otto = row("b", name: "Otto")
        XCTAssertEqual(companionsMentioned(in: "@juniper can you check CI?", companions: [juniper, otto]).map(\.id), ["a"])
        XCTAssertEqual(companionsMentioned(in: "ask @Otto and @Juniper.", companions: [juniper, otto]).map(\.id), ["a", "b"])
        XCTAssertTrue(companionsMentioned(in: "@Ottoman", companions: [otto]).isEmpty, "whole names only")

        var kai = row("c", name: "Kai")
        kai.scopeRaw = "selected"
        kai.scope_workspace_ids = ["w2"]
        let candidates = companionMentionCandidates([juniper, otto, kai], workspace: "w1", thread: "t-b", startedBy: "a")
        XCTAssertEqual(candidates.map(\.name), ["Juniper", "Kai"], "a companion's own chat doesn't offer itself")
        XCTAssertEqual(candidates[0].detail, "started this chat")
        XCTAssertEqual(candidates[1].detail, "not in this workspace")
        XCTAssertFalse(candidates[1].enabled)

        let token = ComposerToken(range: NSRange(location: 0, length: 3), query: "ju", marker: "@")
        let suggestions = composerSuggestions(token, mentions: [], slash: [],
                                              companions: [ComposerCompanionMention(id: "a", name: "Juniper", detail: "All workspaces", enabled: true)])
        XCTAssertEqual(suggestions.first?.id, "companion:a")
        XCTAssertEqual(suggestions.first?.value, "Juniper")
    }

    func testCarouselStepsWrap() {
        XCTAssertEqual(companionLookStep(.cubby, by: 1), .sprout)
        XCTAssertEqual(companionLookStep(.cubby, by: -1), .pup)
        XCTAssertEqual(companionLookStep(.pup, by: 1), .cubby)
        XCTAssertEqual(companionTabAccessibilityLabel(needsYou: 2), "Companions, 2 need you")
        XCTAssertEqual(companionTabAccessibilityLabel(needsYou: 0), "Companions")
    }

    func testEditPatchCarriesRoutinesAndBrain() {
        var patch = CompanionPatch()
        patch.routines_freely = true
        patch.effort = "high"
        patch.speed = ""
        let params = patch.params(id: "a")
        guard case .bool(true)? = params["routines_freely"], case .string("high")? = params["effort"], case .string("")? = params["speed"] else {
            return XCTFail("routines_freely, effort and speed travel")
        }
        XCTAssertNil(params["budget_limit"], "R4: no budget")
        XCTAssertEqual(CompanionIntent.tag(.crewIndexRefresh), "companion_crew_index_refresh")
        XCTAssertEqual(CompanionIntent.tag(.accessResolve), "companion_access_resolve")
        XCTAssertEqual(CompanionIntent.tag(.memoryUndo), "companion_memory_undo")
    }

    func testAskSendsFlatContext() throws {
        let event = try CompanionIntent.make(.ask, intentID: "i", params: JSONEncoder().encode(JSONValue.object([
            "id": .string("a"), "text": .string("@Juniper look"), "workspace_id": .string("w1"), "thread_id": .string("t1")])))
        XCTAssertEqual(event.0, "companion_ask")
        guard case .string("w1")? = event.1["workspace_id"], case .string("t1")? = event.1["thread_id"] else { return XCTFail("context") }
        XCTAssertEqual(companionAskedText(name: "Juniper", status: "started"), "Asked Juniper")
        XCTAssertEqual(companionAskedText(name: "Juniper", status: "queued"), "Asked Juniper · queued")
    }

    func testCrewAttentionPrefersTheDaemonsField() {
        XCTAssertEqual(CompanionCrewEntry(companion_id: "a", workspace_id: "w", thread_id: "t", status: "running", attention: "approval").crewAttention, .approval)
        XCTAssertEqual(CompanionCrewEntry(companion_id: "a", workspace_id: "w", thread_id: "t", status: "completed").crewAttention, .done)
    }

    func testCrewPillsLandAtTheirStartTime() {
        let windows = transcriptInsertWindows([10, nil, 20, 30])
        XCTAssertNil(windows[1])
        XCTAssertTrue(windows[0]?.from == nil && windows[0]?.until == 20, "the first row also takes anything earlier")
        XCTAssertTrue(windows[2]?.from == 20 && windows[2]?.until == 30)
        XCTAssertTrue(windows[3]?.from == 30 && windows[3]?.until == nil, "the last row takes anything later")
        XCTAssertTrue(transcriptWindowContains(25, from: 20, until: 30))
        XCTAssertFalse(transcriptWindowContains(30, from: 20, until: 30))
        XCTAssertTrue(transcriptWindowContains(5, from: nil, until: 20))
    }

    func testCardActions() {
        let approval = CompanionNeedsYouCard(kind: "approval", thread_id: "t", turn_id: "u", call_id: "c")
        XCTAssertEqual(companionCardActions(approval, name: "Juniper"), ["Approve", "Deny", "Open"])
        var cut = approval
        cut.cut = true
        XCTAssertEqual(companionCardActions(cut, name: "Juniper"), ["Deny", "Open"], "only the chat shows all of it")
        XCTAssertEqual(companionCardActions(CompanionNeedsYouCard(kind: "workspace_request", request_id: "r"), name: "Juniper"),
                       ["Allow once", "Add to Juniper's workspaces", "Deny"])
        XCTAssertEqual(companionCardActions(CompanionNeedsYouCard(kind: "routine_proposal", schedule_id: "s"), name: "Juniper"), ["Approve", "Deny"])
        XCTAssertNil(CompanionNeedsYouCard(kind: "budget").cardKind, "R4: budget cards are gone")
        XCTAssertNil(CompanionNeedsYouCard(kind: "something_new").cardKind)
    }

    func testComposerBrainPatchOnlySendsChanges() {
        var row = CompanionRow(id: "a", name: "Juniper", provider: "claude", model: "opus")
        row.effort = "high"
        XCTAssertTrue(companionBrainPatch(row, model: "opus", effort: "high", speed: nil).isEmpty)
        let patch = companionBrainPatch(row, model: "default", effort: "default", speed: "fast")
        XCTAssertNil(patch.model, "a default model choice never replaces the saved model")
        XCTAssertEqual(patch.effort, "", "a default effort is the harness default")
        XCTAssertEqual(patch.speed, "fast")
        XCTAssertEqual(companionBrainPatch(row, model: "sonnet", effort: nil, speed: nil).model, "sonnet")
    }

    func testDraftOmitsDefaultEffortAndSpeed() throws {
        let draft = CompanionDraft(name: "Kai", provider: "claude", model: "opus", effort: "default", speed: "fast")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
        XCTAssertNil(object["effort"])
        XCTAssertEqual(object["speed"] as? String, "fast")
    }

    func testHeaderAndTabCounts() {
        XCTAssertEqual(CompanionLookPrefs.headerScopeKey, "companions.companion_header_details")
        let info = CompanionCardInfo(state: .working, status: "", needsYou: 2, working: 3, workspaces: [])
        XCTAssertEqual(companionTabCount(.needs, info: info), " 2")
        XCTAssertEqual(companionTabCount(.crew, info: info), " 3")
        XCTAssertEqual(companionTabCount(.chat, info: info), "")
    }

    private func toolRow(_ id: String, _ title: String, input: String = "{}", status: String = "completed") -> ChatRow {
        ChatRow(id: id, role: "assistant", kind: "tool", body: "",
                tool: ChatTool(id: "c" + id, kind: "mcp", status: status, title: title, input: input, output: "{}"))
    }

    func testSelfToolChips() {
        let chips = selfToolChips([
            toolRow("1", "verde · update_soul", input: #"{"append":"Concise."}"#),
            toolRow("2", "verde · update_profile", input: #"{"name":"Otto"}"#),
            toolRow("3", "verde · update_profile", input: #"{"look":"leo"}"#),
            toolRow("4", "verde · set_autonomy", input: #"{"level":"autonomous","reason":"x"}"#),
            toolRow("5", "verde · finish_setup", input: #"{"summary":"ok"}"#),
            toolRow("6", "verde · update_user", status: "failed"),
            toolRow("7", "ls"),
        ])
        XCTAssertEqual(chips.map(\.text), ["✏️ Updated personality", "✏️ Renamed to Otto", "✏️ Changed its look",
                                            "✏️ Autonomy: Autonomous", "✓ Setup finished"])
        XCTAssertEqual(chips.map(\.memoryLink), [true, true, false, false, true])
        for status in ["running", "pending", "in_progress", "cancelled", "denied", "error", "failed"] {
            XCTAssertTrue(selfToolChips([toolRow("8", "verde · update_soul", status: status),
                                         toolRow("9", "verde · set_autonomy", input: #"{"level":"steady"}"#, status: status)]).isEmpty, status)
        }
    }

    func testSetupAndSelfChange() throws {
        let pending = try JSONDecoder().decode(CompanionRow.self, from: Data(#"{"id":"a","name":"Juniper","setup_state":"pending"}"#.utf8))
        XCTAssertTrue(pending.setupPending)
        XCTAssertEqual(companionCardInfo(row: pending, crew: [], ownStatus: nil, needs: [], connected: true, labels: [:]).status,
                       "Setting up · Juniper is getting to know you")
        XCTAssertFalse(CompanionRow(id: "b", name: "Otto").setupPending)
        let card = CompanionNeedsYouCard(kind: "self_change", title: "Autonomy to Autonomous", request_id: "r")
        XCTAssertEqual(card.cardKind, .selfChange)
        XCTAssertEqual(companionCardActions(card, name: "Juniper"), ["Approve", "Deny"])
        XCTAssertEqual(companionCardTitle(card, name: "Juniper"), "Juniper wants to change: Autonomy to Autonomous")
        XCTAssertEqual(CompanionIntent.tag(.selfChangeResolve), "companion_self_change_resolve")
    }

    func testSwitchedCompanionPathReplacesTopOfStack() {
        XCTAssertEqual(switchedCompanionPath(["cmp_a"], to: "cmp_b"), ["cmp_b"])
        XCTAssertEqual(switchedCompanionPath(["cmp_root", "cmp_a"], to: "cmp_b"), ["cmp_root", "cmp_b"])
        XCTAssertEqual(switchedCompanionPath([], to: "cmp_b"), ["cmp_b"])
    }
}
