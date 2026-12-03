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

    func testDecodesLeadBudgetAndNeedsYou() throws {
        let json = #"{"id":"a","name":"Juniper","lead":true,"budget":{"used":8,"limit":20,"extra_today":0,"day":"2026-12-02","paused":false},"routines_freely":true,"needs_you":2}"#
        let decoded = try JSONDecoder().decode(CompanionRow.self, from: Data(json.utf8))
        XCTAssertTrue(decoded.lead)
        XCTAssertTrue(decoded.leadKnown)
        XCTAssertEqual(decoded.budget?.text, "8/20 today")
        XCTAssertEqual(decoded.budget?.fraction ?? 0, 0.4, accuracy: 1e-4)
        XCTAssertEqual(decoded.needs_you, 2)
        XCTAssertTrue(decoded.routines_freely)
        let old = try JSONDecoder().decode(CompanionRow.self, from: Data(#"{"id":"b","name":"Otto"}"#.utf8))
        XCTAssertFalse(old.leadKnown, "hosts without R2 fields hide Make lead")
        XCTAssertNil(old.budget)
        XCTAssertNil(old.needs_you)
        XCTAssertEqual(CompanionBudget(used: 21, limit: 20, extra_today: 10).text, "21/30 today")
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
        XCTAssertEqual(CompanionMainTab.allCases.map(\.label), ["Chat", "Needs you", "Activity", "Routines", "Memory", "Crew"])
    }

    func testCrewByWorkspace() {
        let groups = companionCrewByWorkspace([crew("w1", "a", status: "running", at: 1), crew("w2", "b", status: "completed", at: 3),
                                               crew("w1", "c", status: "completed", at: 2)], labels: labels)
        XCTAssertEqual(groups.map(\.label), ["cloud", "verde"])
        XCTAssertEqual(groups[1].entries.map(\.thread_id), ["c", "a"])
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

    func testEditPatchCarriesBudgetAndRoutines() {
        var patch = CompanionPatch()
        patch.budget_limit = 5000
        patch.routines_freely = true
        let params = patch.params(id: "a")
        guard case .integer(1000)? = params["budget_limit"], case .bool(true)? = params["routines_freely"] else {
            return XCTFail("budget_limit is clamped to 1...1000 and routines_freely travels")
        }
        XCTAssertEqual(CompanionIntent.tag(.budgetExtend), "companion_budget_extend")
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

    func testRememberedChipReadsTheToolResult() {
        let remember = ChatRow(id: "r1", role: "assistant", kind: "tool", body: "",
                               tool: ChatTool(id: "c1", kind: "mcp", status: "completed", title: "verde · remember",
                                              input: #"{"thread_id":"t","text":"Prefers pnpm"}"#,
                                              output: #"{"companion_id":"a","memory_id":"0123456789abcdef","file":"memory"}"#))
        let other = ChatRow(id: "r2", role: "assistant", kind: "tool", body: "",
                            tool: ChatTool(id: "c2", kind: "shell", status: "completed", title: "ls", output: "memory_id"))
        XCTAssertEqual(rememberedEntries([remember, other]), [RememberedEntry(memoryID: "0123456789abcdef", text: "Prefers pnpm")])
    }

    func testCardActions() {
        let approval = CompanionNeedsYouCard(kind: "approval", thread_id: "t", turn_id: "u", call_id: "c")
        XCTAssertEqual(companionCardActions(approval, name: "Juniper"), ["Approve", "Deny", "Open"])
        XCTAssertEqual(companionCardActions(CompanionNeedsYouCard(kind: "workspace_request", request_id: "r"), name: "Juniper"),
                       ["Allow once", "Add to Juniper's workspaces", "Deny"])
        XCTAssertEqual(companionCardActions(CompanionNeedsYouCard(kind: "routine_proposal", schedule_id: "s"), name: "Juniper"), ["Approve", "Deny"])
        XCTAssertEqual(companionCardActions(CompanionNeedsYouCard(kind: "budget", used: 16, limit: 20), name: "Juniper"), ["Add 10"])
        XCTAssertEqual(companionCardTitle(CompanionNeedsYouCard(kind: "budget", used: 20, limit: 20, paused: true), name: "Juniper"),
                       "Juniper used 20 of 20 background turns today · routines paused")
        XCTAssertNil(CompanionNeedsYouCard(kind: "something_new").cardKind)
    }
}
