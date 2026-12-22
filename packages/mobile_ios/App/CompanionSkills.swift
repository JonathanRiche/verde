import SwiftUI
import UIKit

/*
 * The companion screen's Skills tab: its private skills (SKILL.md files in its own folder), one
 * skill's whole text, an editor and removal.
 *
 * Read from the core's `companion_skills` selector and changed with `companion_skill_open`,
 * `companion_skill_write` and `companion_skill_remove`. A change on the host re-reads the list but
 * never the open skill, so the draft here only goes away when the user saves, reloads or discards
 * it. Skill text is user content and is never logged.
 */

/// The host's cap for one SKILL.md, in UTF-8 bytes.
let companionSkillLimit = 64 * 1024

// MARK: - Pure helpers

func companionSkillTooLarge(_ text: String) -> Bool { text.utf8.count > companionSkillLimit }

/// The size counter under the Skills and Memory editors. Rounds up, so any text reads at least
/// "1 of 64 KB" and the counter never shows less than is used; only an empty file reads "0 of 64 KB".
func companionEditorSizeText(_ text: String) -> String { "\((text.utf8.count + 1023) / 1024) of 64 KB" }

/// The note under a skill the host reports a `problem` for; nil when it is fine.
func companionSkillProblemText(_ problem: String?) -> String? {
    switch problem {
    case nil, ""?: return nil
    case "invalid_frontmatter"?: return "Its header needs fixing"
    case "name_mismatch"?: return "Its name doesn't match its folder"
    case "too_large"?: return "Too large to open"
    default: return "Can't be read"
    }
}

func companionSkillsEmptyText(_ name: String) -> String {
    "\(name) has no skills yet. Ask \(name) to turn something it does well into a skill."
}

/// What removing deletes besides SKILL.md; nil `otherFiles` when the list doesn't say.
func companionSkillRemoveText(otherFiles: Int64?) -> String {
    switch otherFiles {
    case nil: return "Any other files in its folder will be deleted too. This can't be undone."
    case let count? where count <= 0: return "This can't be undone."
    case 1?: return "1 other file in its folder will be deleted too. This can't be undone."
    case let count?: return "\(count) other files in its folder will be deleted too. This can't be undone."
    }
}

/// Readable text for a failed skill call.
func companionSkillErrorText(_ code: String?) -> String {
    switch code {
    case "skill_conflict"?: return "This skill changed since you opened it."
    case "skill_not_found"?: return "This companion no longer has that skill."
    case "skill_too_large"?: return "Too long: skills are capped at 64 KB."
    case "skill_content_invalid"?:
        return "Start SKILL.md with a name and a description between two --- lines. The name must match the skill."
    case "skill_name_invalid"?: return "Skill names use lowercase letters, digits and dashes."
    case "skill_symlink"?: return "This skill is behind a symbolic link, which Verde does not follow."
    case "unsupported"?: return "Skills need a newer Verde."
    case "insufficient_scope"?: return "This device isn't allowed to do that on the computer."
    case "not_found"?: return "That companion was removed on another device."
    case "busy"?: return "Still saving earlier changes. Try again in a moment."
    case "offline"?, "cancelled"?: return "Connect to the computer to use skills."
    case "timeout"?: return "The computer didn't answer in time. Try again."
    default: return "Couldn't reach the computer. Try again."
    }
}

enum CompanionSkillsPhase: Equatable { case loading, unsupported, list, error(String) }

/// What the tab shows. `view` is this companion's (nil before the core has it); `ready` is a live
/// connection, without which the host's capabilities aren't known.
func companionSkillsPhase(_ view: CompanionSkillsView?, ready: Bool, loadCode: String?) -> CompanionSkillsPhase {
    if let view {
        if ready && !view.supported { return .unsupported }
        if view.loaded { return .list }
        if !view.loading, let error = view.error { return .error(companionSkillErrorText(error.code)) }
    }
    if let loadCode { return ready && loadCode == "unsupported" ? .unsupported : .error(companionSkillErrorText(loadCode)) }
    return ready ? .loading : .error(companionSkillErrorText("offline"))
}

/// Whether the selected skill must be asked for again: the core has none open for it (a relaunch or
/// a reconnect). Never after a failure (the user retries), during a removal or over an edit.
func companionSkillNeedsOpen(selected: String?, openedName: String?, listLoaded: Bool, ready: Bool, opening: Bool,
                             failed: Bool, editing: Bool, removing: Bool) -> Bool {
    guard let selected, listLoaded, ready, !opening, !failed, !editing, !removing else { return false }
    return openedName != selected
}

enum CompanionSkillHostChange: Equatable { case same, changed, removed }

/// How the open skill differs from the host's current list.
func companionSkillHostChange(_ opened: CompanionOpenedSkill, _ view: CompanionSkillsView) -> CompanionSkillHostChange {
    guard view.loaded, !view.loading, view.error == nil, !opened.loading, !opened.fingerprint.isEmpty else { return .same }
    guard let listed = view.skills.first(where: { $0.name == opened.name }) else {
        // The list stops at 64 skills; a longer one can't prove it is gone.
        return view.total <= Int64(view.skills.count) ? .removed : .same
    }
    guard let fingerprint = listed.fingerprint, !fingerprint.isEmpty else { return .same }
    return fingerprint == opened.fingerprint ? .same : .changed
}

/// After removing `name`, whether another (older) copy took its place. `removed` is the row that was
/// removed, so a list that hasn't caught up yet doesn't count.
func companionSkillOlderCopy(of name: String, removed: CompanionSkill?, in skills: [CompanionSkill]) -> Bool {
    guard let listed = skills.first(where: { $0.name == name }) else { return false }
    guard let removed else { return true }
    return listed.path != removed.path || listed.legacy != removed.legacy
}

func companionSkillAccessibilityLabel(_ skill: CompanionSkill) -> String {
    [skill.name, skill.description, companionSkillProblemText(skill.problem) ?? ""].filter { !$0.isEmpty }.joined(separator: ". ")
}

/// A SKILL.md being edited, and the version the edit started from.
struct CompanionSkillDraft: Equatable {
    var name = ""
    var text = ""
    var original = ""
    var fingerprint = ""

    init() {}
    init(_ opened: CompanionOpenedSkill) {
        name = opened.name; text = opened.content; original = opened.content; fingerprint = opened.fingerprint
    }

    /// Byte for byte: Swift's `==` calls differently composed letters equal.
    var dirty: Bool { !text.utf8.elementsEqual(original.utf8) }
    var tooLarge: Bool { companionSkillTooLarge(text) }

    /// `companion_skill_write` fields; the fingerprint always goes along.
    func params(companionID: String) -> [String: JSONValue] {
        ["id": .string(companionID), "name": .string(name), "content": .string(text), "expected_fingerprint": .string(fingerprint)]
    }
}

// MARK: - State

/// One companion's Skills tab: which skill is open, the draft and the calls in flight. Each host and
/// companion has its own, so a late answer can't reach another companion's screen.
@MainActor @Observable
final class CompanionSkillsState {
    enum Busy: Equatable { case saving, reloading }
    /// Sends one call; returns its failure code, nil on success.
    typealias Perform = @MainActor (CompanionMethod, [String: JSONValue]) async -> String?
    /// The core's `companion_skills` view as it is now.
    typealias Read = @MainActor () async -> CompanionSkillsView?

    let companionID: String
    @ObservationIgnored private let perform: Perform
    @ObservationIgnored private let read: Read
    @ObservationIgnored private let step: Duration
    @ObservationIgnored private let patience: Duration

    /// Why the last list request failed.
    private(set) var loadCode: String?
    private(set) var selected: String?
    private(set) var opening = false
    private(set) var openError: String?
    /// The editor is up. `draft` keeps its last text while the sheet slides away.
    private(set) var editing = false
    private(set) var draft = CompanionSkillDraft()
    private(set) var busy: Busy?
    private(set) var editError: String?
    private(set) var conflict = false
    /// A skill asked for by a chip while other text was unsaved; opens once that is settled.
    private(set) var requested: String?
    private(set) var removing: String?
    private(set) var removeError: String?
    /// Shown above the list until dismissed.
    private(set) var notice: String?
    /// Changes when another skill (or the list) is shown; an answer for an earlier visit doesn't touch the screen.
    @ObservationIgnored private var visit = 0

    init(companionID: String, step: Duration = .milliseconds(150), patience: Duration = .seconds(20),
         perform: @escaping Perform, read: @escaping Read) {
        self.companionID = companionID
        self.step = step
        self.patience = patience
        self.perform = perform
        self.read = read
    }

    private var id: JSONValue { .string(companionID) }
    /// Text typed but not saved.
    var unsaved: Bool { editing && draft.dirty }
    var canSave: Bool { editing && busy == nil && draft.dirty && !draft.tooLarge }

    // MARK: List and open skill

    func load() async {
        loadCode = nil
        // A new connection (or visit) may try a failed open again.
        openError = nil
        let code = await perform(.skillsRefresh, ["id": id])
        guard !Task.isCancelled else { return }
        loadCode = code
    }

    func select(_ name: String) async {
        guard !editing else { return }
        show(name)
        await open()
    }

    /// A chip's skill. Unsaved text of another skill is never dropped for it: the editor comes back
    /// and asks. The skill already being edited just keeps its text.
    func request(_ name: String) async {
        if editing {
            if draft.name == name { requested = nil; return }
            if busy != nil || unsaved { requested = name; return }
            editing = false
        }
        requested = nil
        await select(name)
    }

    /// The editor must ask whether its text may go for the requested skill.
    var requestAsks: Bool { requested != nil && editing && busy == nil }
    /// The editor has closed (saved or discarded), so the requested skill can open.
    var requestReady: Bool { requested != nil && !editing }

    /// Keep Editing: the requested skill isn't opened.
    func keepEditing() { requested = nil }

    func openRequested() async {
        guard requestReady, let name = requested else { return }
        requested = nil
        await select(name)
    }

    func close() {
        guard !editing else { return }
        show(nil)
    }

    private func show(_ name: String?) {
        visit += 1
        selected = name
        opening = false
        openError = nil
        removeError = nil
        notice = nil
    }

    /// Reads the selected skill (again).
    func open() async {
        guard let name = selected, !opening, !editing else { return }
        let sent = visit
        opening = true
        openError = nil
        let code = await perform(.skillOpen, ["id": id, "name": .string(name)])
        let opened = code == nil ? await settledSkill(name) : nil
        guard visit == sent else { return }
        opening = false
        if let code { openError = companionSkillErrorText(code) }
        else if opened == nil { openError = companionSkillErrorText(nil) }
    }

    func dismissNotice() { notice = nil }

    // MARK: Editing

    func edit(_ opened: CompanionOpenedSkill) {
        guard !editing, !opening, removing == nil, opened.name == selected, !opened.loading, opened.error == nil,
              !opened.fingerprint.isEmpty else { return }
        draft = CompanionSkillDraft(opened)
        busy = nil
        editError = nil
        conflict = false
        editing = true
    }

    /// Typed text. Refused during a save or reload, which would otherwise lose it.
    func setText(_ text: String) {
        guard editing, busy == nil else { return }
        draft.text = text
        if !conflict { editError = nil }
    }

    /// Closes the editor and drops the draft (the user chose to).
    func discard() {
        guard busy == nil else { return }
        editing = false
    }

    /// The sheet went away without Cancel or Save: unsaved text stays and the editor comes back.
    func sheetDismissed() {
        if !unsaved { discard() }
    }

    func save() async {
        guard canSave else { return }
        busy = .saving
        editError = nil
        let code = await perform(.skillWrite, draft.params(companionID: companionID))
        busy = nil
        guard let code else {
            conflict = false
            editing = false
            return
        }
        conflict = code == "skill_conflict"
        editError = companionSkillErrorText(code)
    }

    /// Replaces the draft with the host's current text.
    func reload() async {
        guard editing, busy == nil else { return }
        busy = .reloading
        editError = nil
        let code = await perform(.skillOpen, ["id": id, "name": .string(draft.name)])
        let opened = code == nil ? await settledSkill(draft.name) : nil
        busy = nil
        guard let opened, opened.error == nil, !opened.fingerprint.isEmpty else {
            editError = companionSkillErrorText(code ?? opened?.error?.code)
            return
        }
        draft = CompanionSkillDraft(opened)
        conflict = false
    }

    // MARK: Removing

    /// Removes `name`; `listed` is its row, for telling an older copy from a list that lags.
    func remove(_ name: String, listed: CompanionSkill?) async {
        guard removing == nil, !editing, selected == name else { return }
        let sent = visit
        removing = name
        removeError = nil
        let code = await perform(.skillRemove, ["id": id, "name": .string(name)])
        removing = nil
        if let code {
            let text = companionSkillErrorText(code)
            if visit == sent { removeError = text } else { notice = "Couldn't remove \(name). \(text)" }
            return
        }
        if visit == sent { show(nil) }
        if let view = await settledList(), companionSkillOlderCopy(of: name, removed: listed, in: view.skills) {
            notice = "An older copy of \(name) is now in use."
        }
    }

    // MARK: Waiting for the core

    /// The open skill once its read has finished; nil when the core has another one open or none.
    private func settledSkill(_ name: String) async -> CompanionOpenedSkill? {
        let view = await settled { $0.opened?.loading == true }
        guard let opened = view?.opened, opened.name == name, !opened.loading else { return nil }
        return opened
    }

    /// The list once its re-read has finished; nil when that failed.
    private func settledList() async -> CompanionSkillsView? {
        guard let view = await settled({ $0.loading }), !view.loading, view.error == nil else { return nil }
        return view
    }

    private func settled(_ loading: (CompanionSkillsView) -> Bool) async -> CompanionSkillsView? {
        let deadline = ContinuousClock.now.advanced(by: patience)
        while true {
            guard let view = await read(), view.companion_id == companionID else { return nil }
            if !loading(view) || Task.isCancelled || ContinuousClock.now >= deadline { return view }
            try? await Task.sleep(for: step)
        }
    }
}

extension CompanionModel {
    /// `companion_skills` for the companion whose skills were last loaded.
    var skillsView: CompanionSkillsView? { panel("companion_skills", CompanionSkillsView.self) }

    /// The Skills tab's state for `id` on the current host. Its calls fail once another host is selected.
    func skillsState(for id: String) -> CompanionSkillsState {
        let hostID = browse.hostID
        let key = (hostID ?? "") + "\n" + id
        if let state = skillsStates[key] { return state }
        let state = CompanionSkillsState(companionID: id, perform: { [weak self] method, params in
            guard let self, self.browse.hostID == hostID else { return "offline" }
            return await self.performCode(method, params)
        }, read: { [weak self] in
            guard let self, self.browse.hostID == hostID else { return nil }
            return await self.currentSkillsView()
        })
        skillsStates[key] = state
        return state
    }

    /// Asked of the core itself: a receipt can arrive before the published snapshot has caught up.
    private func currentSkillsView() async -> CompanionSkillsView? {
        guard let id = browse.hostID, let host = browse.hosts.session(id)?.host,
              let data = try? await host.query("companion_skills"),
              let query = try? JSONDecoder().decode(CompanionSkillsQuery.self, from: data) else { return skillsView }
        return query.data
    }
}

// MARK: - Skills tab

/// The list, or the open skill.
struct CompanionSkillsPanel: View {
    let model: CompanionModel
    let row: CompanionRow
    let state: CompanionSkillsState
    @State private var confirmRemove = false

    var body: some View {
        let shared = model.skillsView
        let view = shared?.companion_id == row.id ? shared : nil
        let ready = model.browse.state.host?.phase == "ready"
        let phase = companionSkillsPhase(view, ready: ready, loadCode: state.loadCode)
        let needsOpen = companionSkillNeedsOpen(selected: state.selected, openedName: view?.opened?.name,
                                                listLoaded: phase == .list, ready: ready, opening: state.opening,
                                                failed: state.openError != nil, editing: state.editing,
                                                removing: state.removing != nil)
        let listed = view?.skills.first { $0.name == state.selected }
        ZStack {
            if phase == .list, let view, let name = state.selected {
                detail(name, view: view, ready: ready)
            } else {
                list(phase, view: view)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: ready) { if ready { await state.load() } }
        .onChange(of: needsOpen, initial: true) { _, needed in if needed { Task { await state.open() } } }
        .onChange(of: state.requestReady, initial: true) { _, open in if open { Task { await state.openRequested() } } }
        .onChange(of: state.notice) { _, text in announceSkillMessage(text) }
        .onChange(of: state.removeError) { _, text in announceSkillMessage(text) }
        .onChange(of: state.selected) { _, _ in confirmRemove = false }
        .confirmationDialog("Remove \(state.selected ?? "this skill")?", isPresented: $confirmRemove, titleVisibility: .visible,
                            presenting: state.selected) { name in
            Button("Remove skill", role: .destructive) { Task { await state.remove(name, listed: listed) } }
            Button("Keep it", role: .cancel) {}
        } message: { _ in Text(companionSkillRemoveText(otherFiles: listed?.other_files)) }
        .accessibleSheet(isPresented: Binding(get: { state.editing }, set: { if !$0 { state.sheetDismissed() } })) {
            CompanionSkillEditor(state: state)
        }
    }

    // MARK: List

    private func list(_ phase: CompanionSkillsPhase, view: CompanionSkillsView?) -> some View {
        List {
            if let notice = state.notice {
                HStack(alignment: .top, spacing: 8) {
                    Text(notice).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    Button { state.dismissNotice() } label: { Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle()) }
                        .buttonStyle(.borderless)
                        .foregroundStyle(VerdeTheme.muted)
                        .accessibilityLabel("Dismiss")
                }
                .accessibilityIdentifier("companion-skills-notice")
            }
            switch phase {
            case .loading:
                Text("Loading…").foregroundStyle(VerdeTheme.muted)
            case .unsupported:
                Text("Skills need a newer Verde.").foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
                    .accessibilityIdentifier("companion-skills-unsupported")
            case .error(let text):
                Text(text).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
                Button("Try again") { Task { await state.load() } }
                    .foregroundStyle(VerdeTheme.accent).frame(minHeight: 44)
            case .list:
                skills(view)
            }
        }
        .scrollContentBackground(.hidden)
        .refreshable { await state.load() }
        .accessibilityIdentifier("companion-skills")
    }

    @ViewBuilder private func skills(_ view: CompanionSkillsView?) -> some View {
        let skills = view?.skills ?? []
        let total = view?.total ?? 0
        if let error = view?.error {
            Text(companionSkillErrorText(error.code)).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
        }
        if skills.isEmpty {
            Text(companionSkillsEmptyText(row.name)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
        }
        ForEach(skills, id: \.name) { skill in skillRow(skill) }
        if total > Int64(skills.count) {
            Text("Showing \(skills.count) of \(total) skills.").font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle)
        }
    }

    private func skillRow(_ skill: CompanionSkill) -> some View {
        Button { Task { await state.select(skill.name) } } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(skill.name).font(VerdeTheme.ui(14, bold: true)).foregroundStyle(VerdeTheme.text)
                    if !skill.description.isEmpty {
                        Text(skill.description).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).lineLimit(3)
                    }
                    if let problem = companionSkillProblemText(skill.problem) {
                        Text(problem).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(VerdeTheme.subtle)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(companionSkillAccessibilityLabel(skill))
        .accessibilityHint("Opens the skill.")
        .accessibilityIdentifier("companion-skill-row")
    }

    // MARK: Open skill

    @ViewBuilder private func detail(_ name: String, view: CompanionSkillsView, ready: Bool) -> some View {
        let opened = view.opened?.name == name ? view.opened : nil
        let loading = state.opening || opened?.loading == true
        let failure: String? = state.openError ?? opened?.error.map { companionSkillErrorText($0.code) }
            ?? (ready || opened != nil ? nil : companionSkillErrorText("offline"))
        let error: String? = loading ? nil : failure
        let listed = view.skills.contains { $0.name == name }
        // Before the first answer there is no fingerprint, and so no text to show.
        let content: String? = opened.flatMap { $0.fingerprint.isEmpty ? nil : $0.content }
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    backButton
                    Spacer(minLength: 0)
                    actions(name, opened: opened, loading: loading, failed: error != nil, listed: listed)
                }
                VStack(alignment: .leading, spacing: 0) {
                    backButton
                    HStack(spacing: 8) { actions(name, opened: opened, loading: loading, failed: error != nil, listed: listed) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            Text(name).font(VerdeTheme.ui(16, bold: true)).foregroundStyle(VerdeTheme.text).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.bottom, 8)
                .accessibilityAddTraits(.isHeader)
            if let removeError = state.removeError {
                note(removeError, color: VerdeTheme.danger)
            }
            if let error {
                note(error, color: VerdeTheme.warning, action: "Try again") { Task { await state.open() } }
            } else if !loading, state.removing == nil, let opened {
                switch companionSkillHostChange(opened, view) {
                case .same: EmptyView()
                case .changed:
                    note("This skill changed since you opened it.", color: VerdeTheme.warning, action: "Reload") { Task { await state.open() } }
                case .removed:
                    note("\(row.name) no longer has this skill. Copy the text if you want to keep it.", color: VerdeTheme.warning)
                }
            }
            Divider().overlay(VerdeTheme.border)
            if let content, !content.isEmpty {
                CompanionSkillText(text: content, label: "\(name), SKILL.md", identifier: "companion-skill-text",
                                   onCancel: { state.close() })
            } else {
                Text(content != nil ? "Empty." : error == nil ? "Loading…" : "")
                    .font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(16)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion-skill-detail")
    }

    private var backButton: some View {
        Button { state.close() } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold)).accessibilityHidden(true)
                Text("Skills").font(VerdeTheme.ui(15, bold: true))
            }
            .foregroundStyle(VerdeTheme.accent)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("[", modifiers: .command)
        .accessibilityLabel("Back to skills")
        .accessibilityIdentifier("companion-skill-back")
    }

    /// Edit and Remove; neither is there for a read-only device.
    @ViewBuilder private func actions(_ name: String, opened: CompanionOpenedSkill?, loading: Bool, failed: Bool, listed: Bool) -> some View {
        if loading || state.removing == name {
            ProgressView().frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel(state.removing == name ? "Removing" : "Loading")
        }
        if model.canEdit {
            if let opened, !loading, !failed {
                Button { state.edit(opened) } label: { actionLabel("Edit", color: VerdeTheme.accent) }
                    .buttonStyle(.plain)
                    .disabled(state.removing != nil)
                    .keyboardShortcut("e", modifiers: .command)
                    .accessibilityLabel("Edit \(name)")
                    .accessibilityIdentifier("companion-skill-edit")
            }
            // One that didn't open and isn't on the list (a chip's skill, since removed) has nothing to remove.
            if listed || !failed {
                Button { confirmRemove = true } label: { actionLabel("Remove", color: VerdeTheme.danger) }
                    .buttonStyle(.plain)
                    .disabled(state.removing != nil)
                    .accessibilityLabel("Remove \(name)")
                    .accessibilityHint("Asks before deleting it.")
                    .accessibilityIdentifier("companion-skill-remove")
            }
        }
    }

    private func actionLabel(_ text: String, color: Color) -> some View {
        Text(text).font(VerdeTheme.ui(15, bold: true)).foregroundStyle(color)
            .padding(.horizontal, 6)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }

    private func note(_ text: String, color: Color, action: String? = nil, perform: @escaping () -> Void = {}) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(text).font(VerdeTheme.ui(13)).foregroundStyle(color).textSelection(.enabled)
            if let action {
                Button(action: perform) {
                    Text(action).font(VerdeTheme.ui(13, bold: true)).frame(minWidth: 44, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(VerdeTheme.accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.bottom, 8)
    }
}

/// Reads a new message out; it appears away from the VoiceOver cursor.
@MainActor private func announceSkillMessage(_ text: String?) {
    guard let text, UIAccessibility.isVoiceOverRunning else { return }
    UIAccessibility.post(notification: .announcement, argument: text)
}

// MARK: - Editor

/// Edits one SKILL.md. Unsaved text only goes away through Save, Reload or a confirmed Cancel.
struct CompanionSkillEditor: View {
    let state: CompanionSkillsState
    @State private var confirmDiscard = false

    var body: some View {
        let draft = state.draft
        NavigationStack {
            VStack(spacing: 0) {
                messages(draft)
                CompanionSkillText(text: draft.text, edit: { state.setText($0) }, locked: state.busy != nil,
                                   label: "\(draft.name), SKILL.md", identifier: "companion-skill-editor",
                                   onSave: save, onCancel: cancel)
                    .opacity(state.busy == nil ? 1 : 0.6)
                Text(companionEditorSizeText(draft.text)).font(VerdeTheme.ui(11))
                    .foregroundStyle(draft.tooLarge ? VerdeTheme.danger : VerdeTheme.subtle)
                    .frame(maxWidth: .infinity, alignment: .trailing).padding(8)
            }
            .background(VerdeTheme.background)
            .navigationTitle(draft.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    BarButton("Cancel", action: cancel).keyboardShortcut(.cancelAction).disabled(state.busy != nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: save) {
                        if state.busy == .saving { ProgressView() }
                        else { Text("Save").bold().frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
                    }
                    .disabled(!state.canSave)
                    .keyboardShortcut("s", modifiers: .command)
                    .accessibilityLabel(state.busy == .saving ? "Saving" : "Save")
                    .accessibilityIdentifier("companion-skill-save")
                }
            }
            .alert("Discard your changes?", isPresented: $confirmDiscard) {
                Button("Discard", role: .destructive) { state.discard() }
                Button("Keep Editing", role: .cancel) { state.keepEditing() }
            }
        }
        .tint(VerdeTheme.accent)
        // Swiping the sheet down must not drop unsaved text.
        .interactiveDismissDisabled(state.busy != nil || state.unsaved)
        .onChange(of: state.requestAsks, initial: true) { _, asks in if asks { confirmDiscard = true } }
        .onChange(of: state.editError) { _, text in announceSkillMessage(text) }
        .onChange(of: draft.tooLarge) { _, over in if over { announceSkillMessage(companionSkillErrorText("skill_too_large")) } }
    }

    @ViewBuilder private func messages(_ draft: CompanionSkillDraft) -> some View {
        if draft.tooLarge || state.editError != nil || state.conflict {
            VStack(alignment: .leading, spacing: 8) {
                if draft.tooLarge {
                    Text(companionSkillErrorText("skill_too_large")).foregroundStyle(VerdeTheme.danger)
                }
                if let error = state.editError {
                    Text(error + " Your text is still here.").foregroundStyle(VerdeTheme.warning)
                        .accessibilityIdentifier("companion-skill-error")
                }
                if state.conflict {
                    Button { Task { await state.reload() } } label: {
                        Text(state.busy == .reloading ? "Reloading…" : "Reload, drop my draft")
                    }
                    .buttonStyle(TonalButtonStyle(fullWidth: false))
                    .disabled(state.busy != nil)
                    .accessibilityHint("Shows the newer version and drops your changes.")
                    .accessibilityIdentifier("companion-skill-reload")
                }
            }
            .font(VerdeTheme.ui(13))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    private func save() { Task { await state.save() } }

    private func cancel() {
        guard state.busy == nil else { return }
        if state.unsaved { confirmDiscard = true } else { state.discard() }
    }
}

/// A SKILL.md as plain text, exactly as stored: selectable, and editable with `edit`. iOS's own
/// changes (autocorrection, capitals, smart quotes, dashes and spaces) are off.
struct CompanionSkillText: UIViewRepresentable {
    let text: String
    /// Takes the typed text; nil shows the text for reading only.
    var edit: ((String) -> Void)? = nil
    /// Stays selectable but can't change (a save or reload is running).
    var locked = false
    let label: String
    let identifier: String
    var onSave: () -> Void = {}
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> EditorTextView {
        let view = EditorTextView()
        view.delegate = context.coordinator
        let font = UIFont(name: "JetBrainsMonoNF-Regular", size: 13) ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: font)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = UIColor(VerdeTheme.background)
        view.textColor = UIColor(VerdeTheme.text)
        view.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.inlinePredictionType = .no
        view.allowsEditingTextAttributes = false
        view.dataDetectorTypes = []
        view.isEditable = edit != nil
        view.isSelectable = true
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.accessibilityLabel = label
        view.accessibilityIdentifier = identifier
        view.text = text
        view.onSave = onSave
        view.onCancel = onCancel
        return view
    }

    func updateUIView(_ view: EditorTextView, context: Context) {
        context.coordinator.parent = self
        view.accessibilityLabel = label
        view.onSave = onSave
        view.onCancel = onCancel
        // Only an outside change (a reload, another skill) replaces the text, keeping the caret otherwise.
        if (view.text ?? "") != text { view.text = text }
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var parent: CompanionSkillText
        init(_ parent: CompanionSkillText) { self.parent = parent }
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool { !parent.locked }
        func textViewDidChange(_ textView: UITextView) {
            // Undo doesn't ask first.
            if parent.locked { textView.text = parent.text } else { parent.edit?(textView.text ?? "") }
        }
    }
}
