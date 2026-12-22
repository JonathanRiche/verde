import XCTest
@testable import VerdeApp

/// The Skills tab: labels, limits, states, drafts and conflicts, late answers, removal and chat chips.
@MainActor
final class CompanionSkillsTests: XCTestCase {
    /// Answers skill calls from a scripted core; `hold` keeps a method's call waiting until `release`.
    @MainActor private final class Core {
        var view = CompanionSkillsView(companion_id: "m", loaded: true, supported: true)
        var calls: [(method: CompanionMethod, params: [String: JSONValue])] = []
        var codes: [CompanionMethod: String] = [:]
        /// What a successful call does to the view.
        var effect: (CompanionMethod) -> Void = { _ in }
        var hold: CompanionMethod?
        private var waiting: CheckedContinuation<Void, Never>?

        func state() -> CompanionSkillsState {
            CompanionSkillsState(companionID: "m", step: .milliseconds(5), patience: .seconds(2), perform: { method, params in
                await self.perform(method, params)
            }, read: { self.view })
        }

        private func perform(_ method: CompanionMethod, _ params: [String: JSONValue]) async -> String? {
            calls.append((method, params))
            if hold == method { await withCheckedContinuation { waiting = $0 } }
            if let code = codes[method] { return code }
            effect(method)
            return nil
        }

        var held: Bool { waiting != nil }
        func release() { hold = nil; waiting?.resume(); waiting = nil }
        func count(_ method: CompanionMethod) -> Int { calls.filter { $0.method == method }.count }
    }

    private func text(_ value: JSONValue?) -> String? {
        if case .string(let text)? = value { return text }
        return nil
    }

    private func opened(_ name: String = "triage", _ content: String = "one", _ fingerprint: String = "fp1") -> CompanionOpenedSkill {
        CompanionOpenedSkill(name: name, content: content, fingerprint: fingerprint)
    }

    /// A state with `triage` open in its editor.
    private func editing(_ core: Core) async -> CompanionSkillsState {
        core.view.opened = opened()
        let state = core.state()
        await state.select("triage")
        state.edit(opened())
        XCTAssertTrue(state.editing)
        return state
    }

    // MARK: Pure helpers

    func testLabels() {
        XCTAssertNil(companionSkillProblemText(nil))
        XCTAssertNil(companionSkillProblemText(""))
        XCTAssertEqual(companionSkillProblemText("invalid_frontmatter"), "Its header needs fixing")
        XCTAssertEqual(companionSkillProblemText("name_mismatch"), "Its name doesn't match its folder")
        XCTAssertEqual(companionSkillProblemText("too_large"), "Too large to open")
        XCTAssertEqual(companionSkillProblemText("invalid_utf8"), "Can't be read")
        XCTAssertEqual(companionSkillProblemText("something_new"), "Can't be read")
        XCTAssertEqual(companionSkillsEmptyText("Moss"), "Moss has no skills yet. Ask Moss to turn something it does well into a skill.")
        XCTAssertEqual(companionSkillRemoveText(otherFiles: 0), "This can't be undone.")
        XCTAssertEqual(companionSkillRemoveText(otherFiles: 1), "1 other file in its folder will be deleted too. This can't be undone.")
        XCTAssertEqual(companionSkillRemoveText(otherFiles: 3), "3 other files in its folder will be deleted too. This can't be undone.")
        XCTAssertEqual(companionSkillRemoveText(otherFiles: nil), "Any other files in its folder will be deleted too. This can't be undone.")
        XCTAssertEqual(companionSkillAccessibilityLabel(CompanionSkill(name: "triage", description: "Sorts bugs", problem: "too_large")),
                       "triage. Sorts bugs. Too large to open")
    }

    func testLimitCountsUTF8Bytes() {
        let emoji = String(repeating: "😀", count: 20_000)
        XCTAssertLessThan(emoji.count, companionSkillLimit)
        XCTAssertTrue(companionSkillTooLarge(emoji))
        let exact = String(repeating: "a", count: companionSkillLimit)
        XCTAssertFalse(companionSkillTooLarge(exact))
        XCTAssertTrue(companionSkillTooLarge(exact + "a"))
    }

    /// Small files no longer read "0 of 64 KB": the counter rounds up, and only an empty file shows 0.
    func testEditorSizeRoundsUp() {
        XCTAssertEqual(companionEditorSizeText(""), "0 of 64 KB")
        XCTAssertEqual(companionEditorSizeText("a"), "1 of 64 KB")
        XCTAssertEqual(companionEditorSizeText(String(repeating: "a", count: 1024)), "1 of 64 KB")
        XCTAssertEqual(companionEditorSizeText(String(repeating: "a", count: 1025)), "2 of 64 KB")
        XCTAssertEqual(companionEditorSizeText("😀"), "1 of 64 KB")
        XCTAssertEqual(companionEditorSizeText(String(repeating: "a", count: companionSkillLimit)), "64 of 64 KB")
        XCTAssertEqual(companionEditorSizeText(String(repeating: "a", count: companionSkillLimit + 1)), "65 of 64 KB")
    }

    func testPhases() {
        let failed = LocalError(code: "failed", message: "x")
        XCTAssertEqual(companionSkillsPhase(nil, ready: true, loadCode: nil), .loading)
        XCTAssertEqual(companionSkillsPhase(nil, ready: false, loadCode: nil), .error(companionSkillErrorText("offline")))
        XCTAssertEqual(companionSkillsPhase(CompanionSkillsView(companion_id: "m"), ready: true, loadCode: nil), .unsupported)
        XCTAssertNotEqual(companionSkillsPhase(CompanionSkillsView(companion_id: "m"), ready: false, loadCode: nil), .unsupported,
                          "an offline host's capabilities aren't known")
        XCTAssertEqual(companionSkillsPhase(CompanionSkillsView(companion_id: "m", loading: true, supported: true), ready: true, loadCode: nil), .loading)
        XCTAssertEqual(companionSkillsPhase(CompanionSkillsView(companion_id: "m", supported: true, error: failed), ready: true, loadCode: nil),
                       .error(companionSkillErrorText("failed")))
        XCTAssertEqual(companionSkillsPhase(CompanionSkillsView(companion_id: "m", loaded: true, supported: true, error: failed),
                                            ready: true, loadCode: "failed"), .list, "a loaded list stays through a failed refresh")
    }

    func testNeedsOpenAsksOnce() {
        func needs(_ selected: String? = "triage", opened: String? = nil, loaded: Bool = true, ready: Bool = true, opening: Bool = false,
                   failed: Bool = false, editing: Bool = false, removing: Bool = false) -> Bool {
            companionSkillNeedsOpen(selected: selected, openedName: opened, listLoaded: loaded, ready: ready, opening: opening,
                                    failed: failed, editing: editing, removing: removing)
        }
        XCTAssertTrue(needs(), "a restored selection the core doesn't have open")
        XCTAssertTrue(needs(opened: "other"))
        XCTAssertFalse(needs(opened: "triage"))
        XCTAssertFalse(needs(nil))
        XCTAssertFalse(needs(loaded: false))
        XCTAssertFalse(needs(ready: false))
        XCTAssertFalse(needs(opening: true))
        XCTAssertFalse(needs(failed: true), "a failure waits for the user")
        XCTAssertFalse(needs(editing: true), "a draft is never touched")
        XCTAssertFalse(needs(removing: true), "removing closes it on purpose")
    }

    func testHostChange() {
        var view = CompanionSkillsView(companion_id: "m", loaded: true, supported: true,
                                       skills: [CompanionSkill(name: "triage", fingerprint: "fp1")], total: 1)
        XCTAssertEqual(companionSkillHostChange(opened(), view), .same)
        view.skills[0].fingerprint = "fp2"
        XCTAssertEqual(companionSkillHostChange(opened(), view), .changed)
        view.loading = true
        XCTAssertEqual(companionSkillHostChange(opened(), view), .same, "the list is about to be current")
        view.loading = false
        view.skills = []
        view.total = 0
        XCTAssertEqual(companionSkillHostChange(opened(), view), .removed)
        view.total = 70
        XCTAssertEqual(companionSkillHostChange(opened(), view), .same, "a cut list can't prove it is gone")
    }

    func testOlderCopy() {
        let removed = CompanionSkill(name: "triage", path: "skills/triage/SKILL.md")
        let older = CompanionSkill(name: "triage", path: ".agents/skills/triage/SKILL.md", legacy: true)
        XCTAssertTrue(companionSkillOlderCopy(of: "triage", removed: removed, in: [older]))
        XCTAssertFalse(companionSkillOlderCopy(of: "triage", removed: removed, in: [removed]), "a list that hasn't caught up")
        XCTAssertFalse(companionSkillOlderCopy(of: "triage", removed: removed, in: []))
    }

    func testTabSitsAfterMemory() throws {
        let more = CompanionMainTab.more
        let memory = try XCTUnwrap(more.firstIndex(of: .memory))
        XCTAssertEqual(more[memory + 1], .skills)
        XCTAssertEqual(CompanionMainTab.skills.label, "Skills")
    }

    func testIntents() throws {
        XCTAssertEqual(CompanionIntent.tag(.skillsRefresh), "companion_skills_refresh")
        XCTAssertEqual(CompanionIntent.tag(.skillOpen), "companion_skill_open")
        XCTAssertEqual(CompanionIntent.tag(.skillRemove), "companion_skill_remove")
        let params = CompanionSkillDraft(opened()).params(companionID: "m")
        let event = try CompanionIntent.make(.skillWrite, intentID: "i", params: JSONEncoder().encode(JSONValue.object(params)))
        XCTAssertEqual(event.0, "companion_skill_write")
        XCTAssertEqual(text(event.1["id"]), "m")
        XCTAssertEqual(text(event.1["name"]), "triage")
        XCTAssertEqual(text(event.1["content"]), "one")
        XCTAssertEqual(text(event.1["expected_fingerprint"]), "fp1")
    }

    // MARK: Editing

    func testSaveSendsTheFingerprintTheEditStartedFrom() async {
        let core = Core()
        let state = await editing(core)
        XCTAssertFalse(state.canSave, "nothing changed yet")
        state.setText("mine")
        // A background change of the open skill never reaches the draft.
        core.view.opened = opened("triage", "theirs", "fp2")
        await state.save()
        XCTAssertEqual(text(core.calls.last?.params["content"]), "mine")
        XCTAssertEqual(text(core.calls.last?.params["expected_fingerprint"]), "fp1")
        XCTAssertFalse(state.editing)
    }

    func testTooLongIsKeptAndNotSent() async {
        let core = Core()
        let state = await editing(core)
        let long = String(repeating: "é", count: companionSkillLimit / 2 + 1)
        state.setText(long)
        XCTAssertFalse(state.canSave)
        await state.save()
        XCTAssertEqual(core.count(.skillWrite), 0)
        XCTAssertEqual(state.draft.text, long)
    }

    func testConflictKeepsTheDraftUntilReload() async {
        let core = Core()
        let state = await editing(core)
        state.setText("mine")
        core.codes[.skillWrite] = "skill_conflict"
        await state.save()
        XCTAssertTrue(state.conflict)
        XCTAssertTrue(state.editing)
        XCTAssertEqual(state.draft.text, "mine")

        core.codes[.skillOpen] = "offline"
        await state.reload()
        XCTAssertEqual(state.draft.text, "mine", "a failed reload keeps the draft")
        XCTAssertTrue(state.conflict)

        core.codes = [:]
        let theirs = opened("triage", "theirs", "fp2")
        core.effect = { method in if method == .skillOpen { core.view.opened = theirs } }
        await state.reload()
        XCTAssertFalse(state.conflict)
        XCTAssertEqual(state.draft.text, "theirs")
        state.setText("theirs and mine")
        await state.save()
        XCTAssertEqual(text(core.calls.last?.params["expected_fingerprint"]), "fp2")
    }

    func testEditorIsReadOnlyWhileSavingAndReloading() async throws {
        let core = Core()
        let state = await editing(core)
        state.setText("mine")
        core.codes[.skillWrite] = "skill_conflict"
        for method in [CompanionMethod.skillWrite, .skillOpen] {
            core.hold = method
            let call = Task { if method == .skillWrite { await state.save() } else { await state.reload() } }
            try await waitUntil("call sent") { core.held }
            state.setText("typed too late")
            state.discard()
            XCTAssertEqual(state.draft.text, "mine")
            XCTAssertTrue(state.editing)
            core.release()
            await call.value
        }
    }

    func testSwipingTheSheetAwayKeepsUnsavedText() async {
        let core = Core()
        let state = await editing(core)
        state.setText("mine")
        state.sheetDismissed()
        XCTAssertTrue(state.editing)
        XCTAssertEqual(state.draft.text, "mine")
        await state.select("other")
        state.close()
        XCTAssertEqual(state.selected, "triage", "nothing navigates away from a draft")
        state.discard()
        XCTAssertFalse(state.editing)

        state.edit(opened())
        state.sheetDismissed()
        XCTAssertFalse(state.editing, "an untouched edit just closes")
    }

    // MARK: Opening

    func testOpenWaitsForTheTextAndReportsFailure() async throws {
        let core = Core()
        core.view.opened = CompanionOpenedSkill(name: "triage", loading: true)
        let state = core.state()
        let call = Task { await state.select("triage") }
        try await waitUntil("open sent") { core.count(.skillOpen) == 1 }
        XCTAssertTrue(state.opening)
        core.view.opened = opened()
        await call.value
        XCTAssertFalse(state.opening)
        XCTAssertNil(state.openError)

        core.view.opened = nil
        await state.open()
        XCTAssertNotNil(state.openError, "the core has nothing open: an error, not a loop")
        await state.load()
        XCTAssertNil(state.openError, "a new visit may try again")
    }

    func testLateOpenDoesNotTouchAnotherSkill() async throws {
        let core = Core()
        core.hold = .skillOpen
        core.codes[.skillOpen] = "skill_not_found"
        let state = core.state()
        let call = Task { await state.select("triage") }
        try await waitUntil("open sent") { core.held }
        state.close()
        core.release()
        await call.value
        XCTAssertNil(state.selected)
        XCTAssertNil(state.openError)
    }

    // MARK: Removing

    func testRemoveClosesAndNamesAnOlderCopy() async {
        let core = Core()
        let row = CompanionSkill(name: "triage", path: "skills/triage/SKILL.md")
        core.view.skills = [row]
        core.view.opened = opened()
        let state = core.state()
        await state.select("triage")
        core.effect = { method in
            guard method == .skillRemove else { return }
            core.view.opened = nil
            core.view.skills = [CompanionSkill(name: "triage", path: ".agents/skills/triage/SKILL.md", legacy: true)]
        }
        await state.remove("triage", listed: row)
        XCTAssertNil(state.selected)
        XCTAssertEqual(state.notice, "An older copy of triage is now in use.")
    }

    func testLateRemoveLeavesAnotherSkillOpen() async throws {
        for code in [nil, "failed"] as [String?] {
            let core = Core()
            core.view.opened = opened()
            let state = core.state()
            await state.select("triage")
            core.hold = .skillRemove
            core.codes[.skillRemove] = code
            let call = Task { await state.remove("triage", listed: nil) }
            try await waitUntil("remove sent") { core.held }
            core.view.opened = opened("other")
            await state.select("other")
            core.release()
            await call.value
            XCTAssertEqual(state.selected, "other")
            XCTAssertNil(state.removeError)
            XCTAssertNil(state.removing)
            XCTAssertEqual(state.notice != nil, code != nil, "a failure is still told, on the list")
        }
    }

    // MARK: A skill chip's request

    func testAChipOpensItsSkill() async {
        let core = Core()
        core.view.opened = opened()
        let state = core.state()
        await state.request("triage")
        XCTAssertEqual(state.selected, "triage")
        XCTAssertNil(state.requested)
        XCTAssertNil(state.openError)
        XCTAssertEqual(core.count(.skillOpen), 1)
    }

    func testAChipNeverDropsUnsavedText() async {
        let core = Core()
        let state = await editing(core)
        state.setText("mine")
        // The skill being edited: its text just stays.
        await state.request("triage")
        XCTAssertNil(state.requested)
        XCTAssertTrue(state.unsaved)
        // Another one: the editor asks, and Keep Editing drops only the request.
        await state.request("other")
        XCTAssertTrue(state.requestAsks)
        XCTAssertFalse(state.requestReady)
        XCTAssertEqual(state.selected, "triage")
        state.keepEditing()
        XCTAssertFalse(state.requestAsks)
        XCTAssertEqual(state.draft.text, "mine")
        // Discard opens it.
        await state.request("other")
        state.discard()
        XCTAssertTrue(state.requestReady)
        core.view.opened = opened("other")
        await state.openRequested()
        XCTAssertEqual(state.selected, "other")
        XCTAssertNil(state.requested)
        XCTAssertFalse(state.editing)
    }

    func testAChipReplacesAnUntouchedEditor() async {
        let core = Core()
        let state = await editing(core)
        core.view.opened = opened("other")
        await state.request("other")
        XCTAssertFalse(state.editing)
        XCTAssertEqual(state.selected, "other")
    }

    func testAChipWaitsForASave() async throws {
        for code in [nil, "skill_conflict"] as [String?] {
            let core = Core()
            let state = await editing(core)
            state.setText("mine")
            core.hold = .skillWrite
            core.codes[.skillWrite] = code
            let save = Task { await state.save() }
            try await waitUntil("save sent") { core.held }
            await state.request("other")
            XCTAssertFalse(state.requestAsks, "nothing to ask while it saves")
            XCTAssertFalse(state.requestReady)
            core.release()
            await save.value
            XCTAssertEqual(state.requestReady, code == nil, "saved: the skill can open")
            XCTAssertEqual(state.requestAsks, code != nil, "not saved: the text is still there, so ask")
            XCTAssertEqual(state.draft.text, "mine")
        }
    }

    // MARK: Chat chips

    func testSkillToolChips() {
        func row(_ id: String, _ title: String, input: String = "{}", status: String = "completed", output: String = "{}") -> ChatRow {
            ChatRow(id: id, role: "assistant", kind: "tool", body: "",
                    tool: ChatTool(id: "c" + id, kind: "mcp", status: status, title: title, input: input, output: output))
        }
        let chips = selfToolChips([
            row("1", "verde · create_skill", input: #"{"name":"triage"}"#),
            row("2", "mcp__verde__update_skill"),
            row("3", "verde · remove_skill", input: #"{"name":"triage"}"#),
            row("4", "verde · create_skill", status: "failed"),
            row("5", "verde · create_skill", status: "running"),
            row("6", "verde · update_soul"),
            // A refused call finishes without failing, but it changed nothing.
            row("7", "verde · create_skill", output: #"{"ok":false,"error":{"code":"skill_exists"}}"#),
            row("8", "verde · update_soul", output: #"{"content":[{"type":"text","text":"{\"ok\":false}"}]}"#),
            // Codex rows carry the input as plain text; the result names the skill.
            row("9", "verde.update_skill", input: "verde.update_skill\nname: \"triage\"",
                output: #"{"ok": true, "result": {"companion_id": "cmp_1", "name": "triage"}}"#),
        ])
        XCTAssertEqual(chips.map(\.text), ["🧩 Created skill: triage", "🧩 Updated a skill", "🧩 Removed skill: triage", "✏️ Updated personality",
                                          "🧩 Updated skill: triage"])
        XCTAssertEqual(chips.map(\.skillsLink), [true, true, true, false, true])
        XCTAssertEqual(chips.map(\.memoryLink), [false, false, false, true, false])
        XCTAssertEqual(chips[0].spoken, "Created skill: triage")
        XCTAssertEqual(chips[0].change?.title, "Created skill: triage")
    }
}
