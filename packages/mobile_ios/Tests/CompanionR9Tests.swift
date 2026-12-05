import XCTest
@testable import VerdeApp

/// R9: standing rules (wire, labels, drafts, chips) and commitments.
final class CompanionR9Tests: XCTestCase {
    private func tool(_ id: String, title: String, status: String = "completed", input: String = "{}", output: String = "{}",
                      error: String? = nil) -> ChatRow {
        ChatRow(id: id, role: "assistant", kind: "tool", body: "",
                tool: ChatTool(id: "c" + id, kind: "mcp", status: status, title: title, input: input, output: output, error: error))
    }

    private func str(_ value: JSONValue?) -> String? {
        if case .string(let text)? = value { return text }
        return nil
    }

    private func flag(_ value: JSONValue?) -> Bool? {
        if case .bool(let on)? = value { return on }
        return nil
    }

    private var workspaces: [Workspace] {
        let thread = ThreadSummary(workspace_id: "ws_r", thread_id: "t_1", title: "Release notes", provider: "codex", model: nil, cwd: nil,
                                   open: true, archived: false, last_activity_at_ms: 1, status: "idle", history_bucket: "Today")
        let untitled = ThreadSummary(workspace_id: "ws_r", thread_id: "t_2", title: "", provider: "codex", model: nil, cwd: nil,
                                     open: true, archived: false, last_activity_at_ms: 2, status: "idle", history_bucket: "Today")
        return [Workspace(workspace_id: "ws_r", label: "Richetech", path: "/r", open: true, panes: [], threads: [thread, untitled])]
    }

    func testRuleViewMapsFromCore() throws {
        // client_core's `companion_rules` view (generated `CompanionRulesView`).
        let json = #"""
        {"companion_id":"cmp_1","loaded":true,"supported":true,"busy_ids":["pending:i1"],"rules":[
         {"id":"rule_0123456789abcdef","companion_id":"cmp_1","scope":"workspace","workspace_id":"ws_r","text":"manual checks only, no watch or crew link",
          "manual_only":true,"no_watch":false,"no_link":true,"source":{"workspace_id":"verde-companions","thread_id":"t_c","message_id":"m_1"},
          "created_by":"companion","created_at_ms":1000,"updated_at_ms":2000,"scope_label":"Richetech"},
         {"id":"pending:i1","scope":"workspace","workspace_id":"ws_gone","text":"x","scope_label":"Old space","created_by":""}]}
        """#
        let view = try JSONDecoder().decode(CompanionRulesView.self, from: Data(json.utf8))
        XCTAssertTrue(view.supported)
        XCTAssertEqual(view.busy_ids, ["pending:i1"])
        let rules = view.rules.map { CompanionRuleItem($0) }
        XCTAssertEqual(rules[0].scope, .workspace)
        XCTAssertTrue(rules[0].manual_only)
        XCTAssertFalse(rules[0].no_watch, "stored flags stay as set")
        XCTAssertTrue(rules[0].no_link)
        XCTAssertEqual(rules[0].source_thread_id, "t_c")
        XCTAssertEqual(rules[0].source_message_id, "m_1")
        XCTAssertEqual(rules[0].created_by, "companion")
        XCTAssertTrue(rules[1].pending, "a provisional id is pending")
        XCTAssertEqual(rules[1].created_by, "user", "an omitted creator reads as the user")
        XCTAssertEqual(companionRuleDisplayScope(rules[1], workspaces: workspaces), "Old space",
                       "the daemon's label when the id doesn't resolve here")
        XCTAssertEqual(companionRuleDisplayScope(rules[0], workspaces: workspaces), "Richetech")
        XCTAssertEqual(CompanionRuleScope(wire: "elsewhere"), .global, "unknown scope reads as global")
        XCTAssertEqual(CompanionRuleScope.ordered.map(\.pickerLabel), ["Everywhere", "Workspace", "Chat"])

        let old = try JSONDecoder().decode(CompanionRulesView.self, from: Data(#"{"supported":false}"#.utf8))
        XCTAssertFalse(old.supported, "a host before R9 hides the section")
        XCTAssertTrue(old.rules.isEmpty)
    }

    func testScopeAndFlagLabels() {
        XCTAssertEqual(companionRuleScopeLabel(.global, workspaceID: "", threadID: "", workspaces: workspaces), "Everywhere")
        XCTAssertEqual(companionRuleScopeLabel(.workspace, workspaceID: "ws_r", threadID: "", workspaces: workspaces), "Richetech")
        XCTAssertEqual(companionRuleScopeLabel(.workspace, workspaceID: "gone", threadID: "", workspaces: workspaces), "A workspace")
        XCTAssertEqual(companionRuleScopeLabel(.thread, workspaceID: "ws_r", threadID: "t_1", workspaces: workspaces), "Release notes")
        XCTAssertEqual(companionRuleScopeLabel(.thread, workspaceID: "other", threadID: "t_1", workspaces: workspaces), "Release notes",
                       "a thread id is found in any workspace")
        XCTAssertEqual(companionRuleScopeLabel(.thread, workspaceID: "ws_r", threadID: "t_2", workspaces: workspaces), "Untitled chat")
        XCTAssertEqual(companionRuleScopeLabel(.thread, workspaceID: "ws_r", threadID: "nope", workspaces: workspaces), "A chat")
        XCTAssertEqual(companionRuleFlagLabels(manualOnly: true, noWatch: true, noLink: true), ["Manual only", "No watch", "No Crew link"])
        XCTAssertEqual(companionRuleFlagLabels(manualOnly: false, noWatch: false, noLink: true), ["No Crew link"])
    }

    func testSourceLabel() {
        let now: Int64 = 10 * 60_000
        var rule = CompanionRuleItem(id: "rule_1", text: "x", source_thread_id: "t", created_by: "companion", created_at_ms: 5 * 60_000)
        XCTAssertEqual(companionRuleSourceLabel(rule, companionName: "Juniper", now: now), "from your message · 5 min ago")
        rule.source_thread_id = ""
        XCTAssertEqual(companionRuleSourceLabel(rule, companionName: "Juniper", now: now), "added by Juniper · 5 min ago")
        rule.created_by = "user"
        rule.created_at_ms = 0
        XCTAssertEqual(companionRuleSourceLabel(rule, companionName: "Juniper", now: now), "added by you")
        XCTAssertEqual(companionRuleAccessibilityLabel(CompanionRuleItem(text: "no links", no_link: true), scopeLabel: "Richetech",
                                                       source: "added by you"),
                       "Rule for Richetech. no links. No Crew link. added by you")
    }

    func testDraftValidationAndParams() {
        var draft = CompanionRuleDraft()
        XCTAssertTrue(draft.isNew)
        XCTAssertEqual(draft.problem, "Write the rule.")
        draft.text = "  manual checks\nonly  "
        XCTAssertEqual(draft.cleanText, "manual checks only", "control characters become spaces")
        XCTAssertNil(draft.problem)
        draft.scope = .workspace
        XCTAssertEqual(draft.problem, "Pick a workspace.")
        draft.workspaceID = "ws_r"
        draft.scope = .thread
        XCTAssertEqual(draft.problem, "Pick a chat.")
        draft.threadID = "t_1"
        XCTAssertNil(draft.problem)
        draft.text = String(repeating: "é", count: 251)
        XCTAssertNotNil(draft.problem, "502 bytes is over the limit")
        draft.text = "manual only"
        draft.manualOnly = true

        let params = draft.params(companionID: "cmp_1")
        XCTAssertEqual(str(params["companion_id"]), "cmp_1")
        XCTAssertEqual(str(params["scope"]), "thread")
        XCTAssertEqual(str(params["workspace_id"]), "ws_r")
        XCTAssertEqual(str(params["thread_id"]), "t_1")
        XCTAssertEqual(flag(params["manual_only"]), true)
        XCTAssertEqual(flag(params["no_watch"]), false, "manual only implies no watch on the daemon; the stored flag stays")
        XCTAssertNil(params["id"], "a new rule has no id")

        let edited = CompanionRuleDraft(CompanionRuleItem(id: "rule_9", scope: .global, workspace_id: "stale", text: "x"))
        XCTAssertFalse(edited.isNew)
        let editParams = edited.params(companionID: "cmp_1")
        XCTAssertEqual(str(editParams["id"]), "rule_9")
        XCTAssertNil(editParams["workspace_id"], "global rules send no workspace")
    }

    func testRuleIntentTags() throws {
        XCTAssertEqual(CompanionIntent.tag(.ruleList), "companion_rules_load")
        XCTAssertEqual(CompanionIntent.tag(.ruleUpsert), "companion_rule_upsert")
        XCTAssertEqual(CompanionIntent.tag(.ruleDelete), "companion_rule_delete")
        XCTAssertEqual(CompanionIntent.tag(.commitmentList), "companion_commitments_load")
        XCTAssertEqual(CompanionIntent.tag(.commitmentUpdate), "companion_commitment_update")
        let params = try JSONEncoder().encode(JSONValue.object(["companion_id": .string("cmp_1"), "id": .string("rule_1")]))
        let event = try CompanionIntent.make(.ruleDelete, intentID: "i1", params: params)
        XCTAssertEqual(event.0, "companion_rule_delete")
        XCTAssertEqual(str(event.1["id"]), "rule_1")
        XCTAssertEqual(str(event.1["companion_id"]), "cmp_1")
        XCTAssertEqual(str(event.1["intent_id"]), "i1")
    }

    func testRuleChips() {
        let added = tool("1", title: "verde · add_rule",
                         input: #"{"caller_token":"secret","text":"manual checks only","scope":"workspace","workspace_id":"ws_r","manual_only":true}"#,
                         output: #"{"rule":{"id":"rule_1","scope":"workspace","workspace_id":"ws_r","text":"manual checks only"}}"#)
        let updated = tool("2", title: "update_rule", input: #"{"id":"rule_1","text":"no crew link"}"#,
                           output: #"{"content":[{"type":"text","text":"{\"rule\":{\"id\":\"rule_1\",\"scope\":\"global\",\"text\":\"no crew link\"}}"}]}"#)
        let removed = tool("3", title: "remove_rule", input: #"{"id":"rule_1"}"#, output: #"{"deleted":true}"#)
        let failed = tool("4", title: "add_rule", input: #"{"text":"x","scope":"global"}"#, error: "rule_limit")
        let running = tool("5", title: "add_rule", status: "running", input: #"{"text":"x","scope":"global"}"#)
        let chips = ruleToolChips([added, updated, removed, failed, running, tool("6", title: "update_user")])
        XCTAssertEqual(chips.map(\.action), [.saved, .updated, .removed], "failed and running calls get no chip")
        XCTAssertEqual(ruleChipText(chips[0], scopeLabel: ruleChipScopeLabel(chips[0], workspaces: workspaces)),
                       "📌 Rule saved · Richetech — manual checks only")
        XCTAssertEqual(ruleChipText(chips[1], scopeLabel: ruleChipScopeLabel(chips[1], workspaces: workspaces)),
                       "📌 Rule updated · Everywhere — no crew link", "an MCP-wrapped result is read")
        XCTAssertEqual(ruleChipText(chips[2], scopeLabel: ruleChipScopeLabel(chips[2], workspaces: workspaces)), "📌 Rule removed")
        XCTAssertTrue(selfToolChips([added, updated, removed]).isEmpty, "rule tools aren't self tool chips")

        // The chip cache carries rule chips for the item that holds the tool row (R8 anchoring).
        let group = TranscriptItem.toolGroup([tool("a", title: "ls"), added], subagent: false)
        XCTAssertEqual(CompanionChipCache().chips(transcriptItemRows(group)).rules.map(\.id), ["1"])
    }

    func testCommitmentsSplit() throws {
        let json = #"{"companion_id":"cmp_1","loaded":true,"include_resolved":true,"commitments":[{"id":"cmt_b","text":"Android release update","status":"open","created_at_ms":20},{"id":"cmt_a","text":"older","status":"open","created_at_ms":10},{"id":"cmt_c","text":"done one","status":"done","resolved_at_ms":30},{"id":"cmt_d","text":"dropped one","status":"dropped","resolved_at_ms":40}]}"#
        let view = try JSONDecoder().decode(CompanionCommitmentsView.self, from: Data(json.utf8))
        let split = companionCommitmentSplit(view.commitments.map { CompanionCommitmentItem($0) })
        XCTAssertEqual(split.open.map(\.id), ["cmt_a", "cmt_b"], "open, oldest first")
        XCTAssertEqual(split.resolved.map(\.id), ["cmt_d", "cmt_c"], "resolved, newest first")
        XCTAssertEqual(split.resolved.first?.status, .dropped)
    }

    func testRuleEventsMatchGeneratedModels() throws {
        // The raw intent fields decode as the generated events (same names and types).
        let draft = CompanionRuleDraft(CompanionRuleItem(id: "rule_1", scope: .thread, workspace_id: "ws_r", thread_id: "t_1",
                                                         text: "no watch", no_watch: true))
        let made = try CompanionIntent.make(.ruleUpsert, intentID: "i1",
                                            params: JSONEncoder().encode(JSONValue.object(draft.params(companionID: "cmp_1"))))
        var fields = made.1
        fields["type"] = .string(made.0)
        fields["now_ms"] = .integer(0)
        fields["wall_time_ms"] = .integer(0)
        let event = try JSONDecoder().decode(Event.self, from: JSONEncoder().encode(JSONValue.object(fields)))
        guard case .companion_rule_upsert(let upsert) = event else { return XCTFail("not an upsert") }
        XCTAssertEqual(upsert.companion_id, "cmp_1")
        XCTAssertEqual(upsert.id, "rule_1")
        XCTAssertEqual(upsert.scope, "thread")
        XCTAssertEqual(upsert.thread_id, "t_1")
        XCTAssertEqual(upsert.no_watch, true)
        XCTAssertEqual(upsert.manual_only, false)
    }

    func testRuleErrors() {
        XCTAssertTrue(companionRuleErrorText("too_many_rules").contains("50"))
        XCTAssertTrue(companionRuleErrorText("invalid_params").contains("500"))
        XCTAssertEqual(companionRuleErrorText("offline"), companionErrorText("offline"))
    }

    func testRulesTabFollowsTheFlag() {
        XCTAssertEqual(CompanionMainTab.shown.contains(.rules), companionRulesSupported)
        XCTAssertEqual(CompanionMainTab.rules.label, "Rules")
    }
}
