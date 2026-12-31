import SwiftUI

/*
 * The Decisions tab: what a companion may decide by itself ("Remember for similar decisions" on a
 * question), and the log of who decided what. Both come from the host (`companion_delegations`,
 * `companion_decision_audit`, on hosts with `companion.delegation.v1`); the core keeps them live.
 * Nothing here is logged.
 */

// MARK: - Words

enum CompanionDelegationLimits {
    static let labelBytes = 80
    static let auditPage: Int64 = 30
}

func delegationName(_ item: CompanionDelegation) -> String {
    if !item.label.isEmpty { return item.label }
    return item.decision_type.isEmpty ? "Decision" : item.decision_type.replacingOccurrences(of: "-", with: " ")
}

/// The workspace as the host names it, else as this phone knows it. The companions' own workspace is
/// no place the user knows, and a workspace on another machine can't be looked up here.
func delegationPlace(workspaceID: String, label: String, runtimeID: String, labels: [String: String]) -> String? {
    if workspaceID.isEmpty || workspaceID == companionsWorkspaceID { return nil }
    if !label.isEmpty { return label }
    return runtimeID.isEmpty ? labels[workspaceID] : nil
}

func delegationPlace(_ item: CompanionDelegation, labels: [String: String]) -> String {
    delegationPlace(workspaceID: item.workspace_id, label: item.workspace_label, runtimeID: item.runtime_id, labels: labels) ?? "A workspace"
}

func delegationErrorText(_ code: String?) -> String {
    switch code {
    case "unsupported"?, "method_not_found"?, "unknown_method"?, "forbidden"?: return "Update Verde on your computer to manage decisions."
    case "invalid_decision_type"?:
        return "That kind of decision can't be remembered. Name one specific thing, such as “button colors”. Anything about access, money, releases or deleting always comes to you."
    case "scope_required"?: return "Choose a workspace that is still open."
    case "invalid_params"?: return "Write the name on one line, up to \(CompanionDelegationLimits.labelBytes) bytes."
    case "conflict"?, "stale_revision"?: return "This changed on another device, or the same decision is already remembered. Check it and try again."
    case "not_found"?: return "That was removed on another device."
    case "busy"?: return "Still saving. Try again in a moment."
    case "offline"?, "unavailable"?, "cancelled"?: return "Connect to the host first."
    case "insufficient_scope"?, "scope_denied"?: return "This phone has limited access: it can delete a remembered decision, but not change one."
    default: return "Couldn't save that. Try again."
    }
}

/// What happened, in the log's words. A newer host's event reads as its own name.
func decisionAuditLabel(_ event: String, name: String) -> String {
    switch event {
    case "delegated_once": return "You let \(name) decide"
    case "decided_delegated": return "\(name) decided"
    case "decided_by_preference": return "\(name) decided, as remembered"
    case "decided_autonomy": return "\(name) decided within its autonomy"
    case "resolved_by_companion": return "\(name) settled it"
    case "escalated": return "\(name) asked you"
    case "escalation_refused": return "\(name) was told to decide itself"
    case "returned": return "\(name) gave it back to you"
    case "review_stalled": return "\(name) didn't review it"
    case "preference_created": return "Remembered for similar decisions"
    case "preference_changed": return "Remembered decision changed"
    case "preference_revoked": return "Remembered decision removed"
    default:
        let text = event.replacingOccurrences(of: "_", with: " ")
        return text.isEmpty ? "Decision" : text.prefix(1).uppercased() + text.dropFirst()
    }
}

/// Why it came to the user; an unknown reason reads as its own name.
func decisionReasonLabel(_ reason: String) -> String? {
    switch reason {
    case "": return nil
    case "user_fact": return "Only you know this"
    case "explicit_rule": return "A rule says to ask you"
    case "irreversible": return "It could not be undone"
    case "external_effect": return "It affects something outside Verde"
    case "required_approval": return "It needs your approval"
    case "not_permitted": return "It may not decide this"
    case "user_asked": return "You wanted to be asked"
    case "material_tradeoff": return "A real trade-off"
    case "uncertain": return "It was not sure"
    default: return reason.replacingOccurrences(of: "_", with: " ")
    }
}

/// The chat an entry came from, when it is on this host and not private.
func decisionAuditChat(_ item: CompanionDecisionAuditItem) -> BrowseRoute? {
    guard item.runtime_id.isEmpty, !item.workspace_id.isEmpty, item.workspace_id != companionsWorkspaceID,
          !item.source_thread_id.isEmpty else { return nil }
    return .thread(workspace: item.workspace_id, thread: item.source_thread_id)
}

/// The shape the core accepts; the host also refuses broad and protected kinds.
func validDecisionType(_ type: String) -> Bool {
    guard (3...48).contains(type.utf8.count) else { return false }
    return type.split(separator: "-", omittingEmptySubsequences: false).allSatisfy { part in
        !part.isEmpty && part.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x7a) }
    }
}

// MARK: - Edits

/// A remembered decision being edited: its name, kind and workspace.
struct CompanionDelegationDraft: Identifiable, Equatable {
    let item: String
    let companionID: String
    let runtimeID: String
    let revision: Int64
    let enabled: Bool
    var label: String
    var decisionType: String
    var workspaceID: String
    var id: String { item }

    init(_ item: CompanionDelegation) {
        self.item = item.id
        companionID = item.companion_id
        runtimeID = item.runtime_id
        revision = item.revision
        enabled = item.enabled
        label = delegationName(item)
        decisionType = item.decision_type
        workspaceID = item.workspace_id
    }

    var cleanLabel: String { label.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces) }

    var problem: String? {
        if cleanLabel.isEmpty { return "Give it a name." }
        if cleanLabel.utf8.count > CompanionDelegationLimits.labelBytes { return "Use a shorter name." }
        if !validDecisionType(decisionType) { return "Use 3–48 lowercase letters, digits and dashes for the kind, such as button-colors." }
        return workspaceID.isEmpty ? "Choose a workspace." : nil
    }

    /// The whole row with the revision it was read at, so an edit made elsewhere is refused, not overwritten.
    func params(enabled next: Bool? = nil) -> [String: JSONValue] {
        ["id": .string(item), "companion_id": .string(companionID), "runtime_id": .string(runtimeID),
         "workspace_id": .string(workspaceID), "decision_type": .string(decisionType), "label": .string(cleanLabel),
         "enabled": .bool(next ?? enabled), "revision": .integer(revision)]
    }
}

/// The next page of the log follows the last entry shown; anything else would leave a gap.
func decisionAuditParams(companionID: String, after last: CompanionDecisionAuditItem? = nil) -> [String: JSONValue] {
    var out: [String: JSONValue] = ["companion_id": .string(companionID), "limit": .integer(CompanionDelegationLimits.auditPage)]
    if let last {
        out["before_ms"] = .integer(last.created_at_ms)
        out["before_id"] = .string(last.id)
    }
    return out
}

extension CompanionModel {
    /// The remembered decisions last read, when they are `id`'s.
    func delegations(for id: String) -> CompanionDelegationsView? {
        panel("companion_delegations", CompanionDelegationsView.self).flatMap { $0.companion_id == id ? $0 : nil }
    }

    func decisionAudit(for id: String) -> CompanionDecisionAuditView? {
        panel("companion_decision_audit", CompanionDecisionAuditView.self).flatMap { $0.companion_id == id ? $0 : nil }
    }

    /// Reads both lists; the core re-reads them when companions change.
    func loadDecisions(_ id: String) async {
        guard browse.session?.supportsDelegation == true else { return }
        async let remembered = performCode(.delegationList, ["companion_id": .string(id)])
        async let audit = performCode(.decisionAudit, decisionAuditParams(companionID: id))
        _ = await (remembered, audit)
    }

    func loadMoreDecisions(_ id: String) async {
        guard let last = decisionAudit(for: id)?.items.last else { return }
        _ = await performCode(.decisionAudit, decisionAuditParams(companionID: id, after: last))
    }

    /// Saves an edited or switched preference; returns the failure code.
    func saveDelegation(_ draft: CompanionDelegationDraft, enabled: Bool? = nil) async -> String? {
        await performCode(.delegationUpsert, draft.params(enabled: enabled))
    }

    func deleteDelegation(_ item: CompanionDelegation) async -> String? {
        await performCode(.delegationDelete, ["companion_id": .string(item.companion_id), "id": .string(item.id)])
    }
}

// MARK: - Tab

struct CompanionDecisionsPanel: View {
    let model: CompanionModel
    let row: CompanionRow
    let open: (BrowseRoute) -> Void
    @State private var editing: CompanionDelegationDraft?
    @State private var deleting: CompanionDelegation?
    @State private var working: String?
    @State private var error: String?
    /// The host said this phone may only take preferences away.
    @State private var deleteOnly = false

    private var session: PairingModel? { model.browse.session }
    /// Known only once the host answers.
    private var ready: Bool { session?.row?.phase == "ready" }

    var body: some View {
        List {
            if ready && session?.supportsDelegation != true {
                note("Remembered decisions need a newer Verde on your computer. Update it to manage them here. You can still let \(row.name) decide one question at a time.")
                    .accessibilityIdentifier("companion-decisions-unsupported")
            } else {
                if let error { Text(error).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning).textSelection(.enabled) }
                remembered
                log
            }
        }
        .scrollContentBackground(.hidden)
        .task(id: row.id + (ready ? "/ready" : "")) { await model.loadDecisions(row.id) }
        .refreshable { await model.loadDecisions(row.id) }
        .accessibilityIdentifier("companion-decisions")
        .accessibleSheet(item: $editing) { draft in
            CompanionDelegationEditor(model: model, initial: draft, limited: { deleteOnly = true })
        }
        .confirmationDialog("Forget this decision?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { item in
            Button("Delete", role: .destructive) { run(item.id) { await model.deleteDelegation(item) } }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("\(row.name) will ask you about \(delegationName(item)) in \(delegationPlace(item, labels: model.workspaceLabels)) again.")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
    }

    private func run(_ id: String, _ action: @escaping () async -> String?) {
        Task {
            working = id
            let code = await action()
            working = nil
            if code == "insufficient_scope" { deleteOnly = true }
            error = code.map { delegationErrorText($0) }
        }
    }

    @ViewBuilder private var remembered: some View {
        let view = model.delegations(for: row.id)
        Section {
            if view?.loaded != true {
                if let failure = view?.error { note("Couldn't load these. " + delegationErrorText(failure.rpc_code ?? failure.code)) }
                else { note(ready ? "Loading…" : "Connect to the host to see what \(row.name) may decide.") }
            } else if view?.items.isEmpty != false {
                note("Nothing yet. When \(row.name) asks you something, choose “Let \(row.name) decide”, then “Remember for similar decisions”.")
            }
            ForEach(view?.loaded == true ? view?.items ?? [] : [], id: \.id) { item in
                delegationRow(item, busy: working == item.id || item.pending || view?.busy_ids.contains(item.id) == true)
            }
        } header: { SectionTitle("Remembered") } footer: {
            if deleteOnly { Text(delegationErrorText("insufficient_scope")).textSelection(.enabled) }
        }
    }

    private func delegationRow(_ item: CompanionDelegation, busy: Bool) -> some View {
        let name = delegationName(item)
        let place = delegationPlace(item, labels: model.workspaceLabels)
        let canEdit = model.canEdit && !busy && !deleteOnly
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(VerdeTheme.ui(14, bold: true)).textSelection(.enabled)
                    Text(rowSubtitle([place, item.enabled ? nil : "Off, asks you", item.pending ? "Saving…" : nil]) ?? place)
                        .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Toggle("Let it decide: \(name)", isOn: Binding(get: { item.enabled }, set: { on in
                    run(item.id) { await model.saveDelegation(CompanionDelegationDraft(item), enabled: on) }
                }))
                .labelsHidden()
                .tint(VerdeTheme.accent)
                .disabled(!canEdit)
                .accessibilityIdentifier("companion-delegation-toggle")
            }
            HStack(spacing: 16) {
                Button { error = nil; editing = CompanionDelegationDraft(item) } label: { Text("Edit").frame(minWidth: 44, minHeight: 44) }
                    .disabled(!canEdit)
                    .accessibilityLabel("Edit \(name)")
                    .accessibilityIdentifier("companion-delegation-edit")
                Button(role: .destructive) { error = nil; deleting = item } label: { Text("Delete").frame(minWidth: 44, minHeight: 44) }
                    .disabled(!model.canEdit || busy)
                    .accessibilityLabel("Delete \(name)")
                    .accessibilityIdentifier("companion-delegation-delete")
                Spacer(minLength: 0)
            }
            .buttonStyle(.borderless)
            .font(VerdeTheme.ui(14))
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion-delegation-row")
    }

    @ViewBuilder private var log: some View {
        let view = model.decisionAudit(for: row.id)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        Section {
            if view?.loaded != true {
                if let failure = view?.error { note("Couldn't load the log. " + delegationErrorText(failure.rpc_code ?? failure.code)) }
                else if ready { note("Loading…") }
            } else if view?.items.isEmpty != false {
                note("No decisions yet.")
            }
            ForEach(view?.loaded == true ? view?.items ?? [] : [], id: \.id) { item in auditRow(item, now: now) }
            if view?.loaded == true, view?.has_more == true {
                Button(view?.loading == true ? "Loading…" : "Show older") { Task { await model.loadMoreDecisions(row.id) } }
                    .disabled(view?.loading == true)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("companion-decisions-more")
            }
        } header: { SectionTitle("Decision log") }
    }

    private func auditRow(_ item: CompanionDecisionAuditItem, now: Int64) -> some View {
        let kind = item.decision_type.replacingOccurrences(of: "-", with: " ")
        let title = item.title.isEmpty ? (kind.isEmpty ? "Decision" : kind) : item.title
        let place = delegationPlace(workspaceID: item.workspace_id, label: item.workspace_label, runtimeID: item.runtime_id, labels: model.workspaceLabels)
        let detail = rowSubtitle([decisionAuditLabel(item.event, name: row.name), decisionReasonLabel(item.reason), place,
                                  item.created_at_ms > 0 ? agoLabel(item.created_at_ms, now) : nil])
        return VStack(alignment: .leading, spacing: 2) {
            Text(title).font(VerdeTheme.ui(14))
            if !item.summary.isEmpty { Text(item.summary).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted) }
            if let detail { Text(detail).font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.subtle) }
            if let chat = decisionAuditChat(item) {
                Button { open(chat) } label: { Text("Open chat").font(VerdeTheme.ui(13)).frame(minHeight: 44) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Open the chat about \(title)")
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion-decision-row")
    }
}

// MARK: - Edit sheet

struct CompanionDelegationEditor: View {
    let model: CompanionModel
    let initial: CompanionDelegationDraft
    /// Told when the host only lets this phone delete.
    let limited: () -> Void
    @State private var draft: CompanionDelegationDraft
    @State private var saving = false
    @State private var error: String?
    @FocusState private var nameFocused: Bool
    @Environment(\.dismiss) private var dismiss

    init(model: CompanionModel, initial: CompanionDelegationDraft, limited: @escaping () -> Void) {
        self.model = model
        self.initial = initial
        self.limited = limited
        _draft = State(initialValue: initial)
    }

    private var workspaces: [Workspace] {
        let items = model.browse.state.workspaces?.items ?? []
        let listed = listedWorkspaces(items)
        // The one it has now stays a choice even when the lists leave it out.
        if listed.contains(where: { $0.workspace_id == initial.workspaceID }) { return listed }
        return items.filter { $0.workspace_id == initial.workspaceID && $0.workspace_id != companionsWorkspaceID } + listed
    }

    var body: some View {
        // Only this host's workspaces are known here; a preference for another machine keeps its own.
        let choices = workspaces
        let movable = initial.runtimeID.isEmpty
        return NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $draft.label)
                        .focused($nameFocused)
                        .accessibilityLabel("Name")
                        .accessibilityIdentifier("companion-delegation-label")
                } header: { SectionTitle("Name") }
                Section {
                    TextField("button-colors", text: $draft.decisionType)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Kind of decision")
                        .accessibilityIdentifier("companion-delegation-type")
                } header: { SectionTitle("Kind of decision") } footer: {
                    Text("Only questions of this kind go to the companion.")
                }
                if movable {
                    Section {
                        Picker("Workspace", selection: $draft.workspaceID) {
                            if !choices.contains(where: { $0.workspace_id == initial.workspaceID }) {
                                Text("A workspace").tag(initial.workspaceID)
                            }
                            ForEach(choices, id: \.workspace_id) { workspace in Text(workspace.label).tag(workspace.workspace_id) }
                        }
                        .accessibilityIdentifier("companion-delegation-workspace")
                    } header: { SectionTitle("Applies in") }
                }
                if let message = error ?? (draft == initial ? nil : draft.problem) {
                    Text(message).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
                }
            }
            .scrollContentBackground(.hidden)
            .background(VerdeTheme.background)
            .navigationTitle("Edit remembered decision")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { BarButton("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .confirmationAction) {
                    BarButton("Save", bold: true) { Task { await save() } }
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(saving || draft == initial || draft.problem != nil)
                        .accessibilityHint(draft.problem ?? "")
                }
            }
            .onAppear { nameFocused = true }
        }
        .presentationDetents([.medium, .large])
        .tint(VerdeTheme.accent)
    }

    private func save() async {
        saving = true
        let code = await model.saveDelegation(draft)
        saving = false
        if code == "insufficient_scope" { limited() }
        error = code.map { delegationErrorText($0) }
        if code == nil { dismiss() }
    }
}
