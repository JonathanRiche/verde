import SwiftUI

/*
 * R9.1 standing rules and R9.3 commitments: the Rules tab on the companion screen (rules with
 * scope, flags and source; edit, delete, Add rule; open commitments with Done/Drop, resolved ones
 * collapsed) and the "📌 Rule saved" chips for `add_rule` / `update_rule` / `remove_rule` tool rows.
 *
 * The rules and commitments are read from the core's `companion_rules` / `companion_commitments`
 * selectors (generated `CompanionRulesView` / `CompanionCommitmentsView`) and written with
 * `companion_rule_upsert`, `companion_rule_delete` and `companion_commitment_update` after
 * `companion_rules_load` / `companion_commitments_load`. `companionRulesSupported` gates the tab and
 * its actions (a host that predates R9 reports `supported: false`); the chips need nothing from
 * the core and always show. Rule text is user content and is never logged.
 */

/// client_core handles the R9 rule and commitment events and selectors.
let companionRulesSupported = true

/// The daemon's limits (R9.1): text up to 500 bytes, at most 50 rules per companion.
enum CompanionRuleLimits {
    static let textBytes = 500
    static let rules = 50
}

// MARK: - Models

extension CompanionRuleScope: Identifiable {
    var id: String { rawValue }
    /// The picker's order.
    static let ordered: [CompanionRuleScope] = [.global, .workspace, .thread]
    /// Lenient read: anything unknown is `global`.
    init(wire: String) { self = CompanionRuleScope(rawValue: wire) ?? .global }
    /// The picker's label.
    var pickerLabel: String {
        switch self {
        case .global: return "Everywhere"
        case .workspace: return "Workspace"
        case .thread: return "Chat"
        }
    }
}

/// One rule as the Rules tab shows it, from client_core `CompanionRule` (daemon `Rule` wire, source flattened).
struct CompanionRuleItem: Equatable, Identifiable {
    var id = ""
    var companion_id = ""
    var scope = CompanionRuleScope.global
    var workspace_id = ""
    var thread_id = ""
    var text = ""
    var manual_only = false
    var no_watch = false
    var no_link = false
    var source_workspace_id = ""
    var source_thread_id = ""
    var source_message_id = ""
    var created_by = "user"
    var created_at_ms: Int64 = 0
    var updated_at_ms: Int64 = 0
    /// The daemon's label, for when the ids don't resolve here ("" from older daemons).
    var scope_label = ""
    /// A write the daemon hasn't confirmed yet (a new rule's id is then `pending:<intent>`).
    var pending = false

    init(id: String = "", companion_id: String = "", scope: CompanionRuleScope = .global, workspace_id: String = "",
         thread_id: String = "", text: String = "", manual_only: Bool = false, no_watch: Bool = false, no_link: Bool = false,
         source_workspace_id: String = "", source_thread_id: String = "", source_message_id: String = "",
         created_by: String = "user", created_at_ms: Int64 = 0, updated_at_ms: Int64 = 0, scope_label: String = "",
         pending: Bool = false) {
        self.id = id; self.companion_id = companion_id; self.scope = scope; self.workspace_id = workspace_id
        self.thread_id = thread_id; self.text = text; self.manual_only = manual_only; self.no_watch = no_watch
        self.no_link = no_link; self.source_workspace_id = source_workspace_id; self.source_thread_id = source_thread_id
        self.source_message_id = source_message_id; self.created_by = created_by; self.created_at_ms = created_at_ms
        self.updated_at_ms = updated_at_ms; self.scope_label = scope_label; self.pending = pending
    }

    init(_ rule: CompanionRule) {
        self.init(id: rule.id, companion_id: rule.companion_id, scope: rule.scope, workspace_id: rule.workspace_id,
                  thread_id: rule.thread_id, text: rule.text, manual_only: rule.manual_only, no_watch: rule.no_watch,
                  no_link: rule.no_link, source_workspace_id: rule.source.workspace_id, source_thread_id: rule.source.thread_id,
                  source_message_id: rule.source.message_id, created_by: rule.created_by.isEmpty ? "user" : rule.created_by,
                  created_at_ms: rule.created_at_ms, updated_at_ms: rule.updated_at_ms, scope_label: rule.scope_label,
                  pending: rule.pending || rule.id.hasPrefix("pending:"))
    }
}

/// One commitment as the Rules tab shows it, from client_core `CompanionCommitment`.
struct CompanionCommitmentItem: Equatable, Identifiable {
    var id = ""
    var companion_id = ""
    var text = ""
    var workspace_id = ""
    var thread_id = ""
    var status = CompanionCommitmentStatus.open
    var created_at_ms: Int64 = 0
    var updated_at_ms: Int64 = 0
    var resolved_at_ms: Int64 = 0
    var pending = false

    var isOpen: Bool { status == .open }

    init(id: String = "", companion_id: String = "", text: String = "", workspace_id: String = "", thread_id: String = "",
         status: CompanionCommitmentStatus = .open, created_at_ms: Int64 = 0, updated_at_ms: Int64 = 0, resolved_at_ms: Int64 = 0,
         pending: Bool = false) {
        self.id = id; self.companion_id = companion_id; self.text = text; self.workspace_id = workspace_id
        self.thread_id = thread_id; self.status = status; self.created_at_ms = created_at_ms; self.updated_at_ms = updated_at_ms
        self.resolved_at_ms = resolved_at_ms; self.pending = pending
    }

    init(_ item: CompanionCommitment) {
        self.init(id: item.id, companion_id: item.companion_id, text: item.text, workspace_id: item.workspace_id,
                  thread_id: item.thread_id, status: item.status, created_at_ms: item.created_at_ms,
                  updated_at_ms: item.updated_at_ms, resolved_at_ms: item.resolved_at_ms, pending: item.pending)
    }
}

// MARK: - Labels

/// "Everywhere", the workspace's label, or the chat's title (rules name scopes by id only).
func companionRuleScopeLabel(_ scope: CompanionRuleScope, workspaceID: String, threadID: String, workspaces: [Workspace]) -> String {
    switch scope {
    case .global:
        return "Everywhere"
    case .workspace:
        return workspaces.first { $0.workspace_id == workspaceID }?.label ?? "A workspace"
    case .thread:
        // Its own workspace first, then any (a thread id is unique per host).
        let ordered = workspaces.filter { $0.workspace_id == workspaceID } + workspaces.filter { $0.workspace_id != workspaceID }
        var found: ThreadSummary?
        for workspace in ordered {
            if let match = workspace.threads.first(where: { $0.thread_id == threadID }) { found = match; break }
        }
        guard let summary = found else { return "A chat" }
        return summary.title.isEmpty ? "Untitled chat" : summary.title
    }
}

/// A rule's scope label: resolved from its ids here, else the daemon's `scope_label`.
func companionRuleDisplayScope(_ rule: CompanionRuleItem, workspaces: [Workspace]) -> String {
    let resolved = companionRuleScopeLabel(rule.scope, workspaceID: rule.workspace_id, threadID: rule.thread_id, workspaces: workspaces)
    if (resolved == "A workspace" || resolved == "A chat") && !rule.scope_label.isEmpty { return rule.scope_label }
    return resolved
}

/// The flag pills a rule shows, in order: Manual only · No watch · No Crew link (only those set).
func companionRuleFlagLabels(manualOnly: Bool, noWatch: Bool, noLink: Bool) -> [String] {
    var out: [String] = []
    if manualOnly { out.append("Manual only") }
    if noWatch { out.append("No watch") }
    if noLink { out.append("No Crew link") }
    return out
}

/// Where a rule came from: "from your message · 5 min ago", "added by Juniper · …" or "added by you · …".
func companionRuleSourceLabel(_ rule: CompanionRuleItem, companionName: String, now: Int64) -> String {
    let base: String
    if !rule.source_message_id.isEmpty || !rule.source_thread_id.isEmpty { base = "from your message" }
    else if rule.created_by == "companion" { base = "added by \(companionName)" }
    else { base = "added by you" }
    return rowSubtitle([base, rule.created_at_ms > 0 ? agoLabel(rule.created_at_ms, now) : nil]) ?? base
}

/// VoiceOver for a rule row.
func companionRuleAccessibilityLabel(_ rule: CompanionRuleItem, scopeLabel: String, source: String) -> String {
    let flags = companionRuleFlagLabels(manualOnly: rule.manual_only, noWatch: rule.no_watch, noLink: rule.no_link)
    var parts = ["Rule for \(scopeLabel)", rule.text]
    if !flags.isEmpty { parts.append(flags.joined(separator: ", ")) }
    parts.append(source)
    return parts.joined(separator: ". ")
}

/// Open commitments oldest first, then resolved ones newest first.
func companionCommitmentSplit(_ items: [CompanionCommitmentItem]) -> (open: [CompanionCommitmentItem], resolved: [CompanionCommitmentItem]) {
    let open = items.filter(\.isOpen).sorted { $0.created_at_ms < $1.created_at_ms }
    let resolved = items.filter { !$0.isOpen }.sorted {
        max($0.resolved_at_ms, $0.updated_at_ms) > max($1.resolved_at_ms, $1.updated_at_ms)
    }
    return (open, resolved)
}

/// Readable text for a failed rule or commitment write.
func companionRuleErrorText(_ code: String?) -> String {
    switch code {
    case "invalid_params"?, "invalid_rule"?, "invalid_scope"?:
        return "A rule needs text of up to \(CompanionRuleLimits.textBytes) bytes, and a workspace or chat when it isn't for everywhere."
    case "too_many_rules"?, "rule_limit"?, "limit_reached"?:
        return "A companion can keep up to \(CompanionRuleLimits.rules) rules. Delete one first."
    case "not_found"?: return "That was removed on another device."
    case "rejected"?, "unsupported"?: return "The computer can't change rules yet. Update verde on the computer."
    default: return companionErrorText(code)
    }
}

// MARK: - Drafts

/// A rule being added or edited.
struct CompanionRuleDraft: Identifiable, Equatable {
    /// The rule's id; empty for a new rule.
    var ruleID = ""
    var scope = CompanionRuleScope.global
    var workspaceID = ""
    var threadID = ""
    var text = ""
    var manualOnly = false
    var noWatch = false
    var noLink = false

    var id: String { ruleID.isEmpty ? "new" : ruleID }
    var isNew: Bool { ruleID.isEmpty }

    init() {}
    init(_ rule: CompanionRuleItem) {
        ruleID = rule.id; scope = rule.scope; workspaceID = rule.workspace_id; threadID = rule.thread_id; text = rule.text
        manualOnly = rule.manual_only; noWatch = rule.no_watch; noLink = rule.no_link
    }

    /// The text as saved: control characters (newlines included) become spaces, trimmed.
    var cleanText: String {
        let mapped = text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
        return mapped.trimmingCharacters(in: .whitespaces)
    }

    /// Why it can't be saved yet, or nil.
    var problem: String? {
        let clean = cleanText
        if clean.isEmpty { return "Write the rule." }
        if clean.utf8.count > CompanionRuleLimits.textBytes { return "Rules can be up to \(CompanionRuleLimits.textBytes) bytes." }
        if scope != .global && workspaceID.isEmpty { return "Pick a workspace." }
        if scope == .thread && threadID.isEmpty { return "Pick a chat." }
        return nil
    }

    /// `companion_rule_upsert` fields (R9.1 `companion.rule.upsert`). Ids only, never labels.
    func params(companionID: String) -> [String: JSONValue] {
        var out: [String: JSONValue] = [
            "companion_id": .string(companionID),
            "scope": .string(scope.rawValue),
            "text": .string(cleanText),
            "manual_only": .bool(manualOnly),
            "no_watch": .bool(noWatch),
            "no_link": .bool(noLink),
        ]
        if !ruleID.isEmpty { out["id"] = .string(ruleID) }
        if scope != .global { out["workspace_id"] = .string(workspaceID) }
        if scope == .thread { out["thread_id"] = .string(threadID) }
        return out
    }
}

// MARK: - Model

extension CompanionModel {
    /// `companion_rules` for the companion whose rules were last loaded.
    var rulesState: CompanionRulesView? { companionRulesSupported ? panel("companion_rules", CompanionRulesView.self) : nil }
    /// `companion_commitments` for the companion whose commitments were last loaded.
    var commitmentsState: CompanionCommitmentsView? {
        companionRulesSupported ? panel("companion_commitments", CompanionCommitmentsView.self) : nil
    }

    /// `id`'s rules, oldest first (the daemon's order).
    func rules(for id: String) -> [CompanionRuleItem] {
        guard let state = rulesState, state.companion_id == id || state.companion_id.isEmpty else { return [] }
        return state.rules.filter { $0.companion_id.isEmpty || $0.companion_id == id }.map { CompanionRuleItem($0) }
    }

    /// `id`'s commitments, resolved ones included.
    func commitments(for id: String) -> [CompanionCommitmentItem] {
        guard let state = commitmentsState, state.companion_id == id || state.companion_id.isEmpty else { return [] }
        return state.commitments.filter { $0.companion_id.isEmpty || $0.companion_id == id }.map { CompanionCommitmentItem($0) }
    }

    /// Reads `id`'s rules and commitments (the core keeps them live from the `companions` topic).
    func loadRules(_ id: String) async {
        guard companionRulesSupported else { return }
        async let rules = performCode(.ruleList, ["companion_id": .string(id)])
        async let commitments = performCode(.commitmentList, ["companion_id": .string(id), "include_resolved": .bool(true)])
        _ = await (rules, commitments)
    }

    /// Adds or edits a rule; returns its error text.
    func saveRule(_ companionID: String, _ draft: CompanionRuleDraft) async -> String? {
        guard companionRulesSupported else { return companionRuleErrorText("unsupported") }
        if let problem = draft.problem { return problem }
        if draft.isNew && rules(for: companionID).count >= CompanionRuleLimits.rules { return companionRuleErrorText("too_many_rules") }
        let code = await performCode(.ruleUpsert, draft.params(companionID: companionID))
        if code == nil { _ = await performCode(.ruleList, ["companion_id": .string(companionID)]) }
        return code.map { companionRuleErrorText($0) }
    }

    /// Deletes a rule; returns its error text.
    func deleteRule(_ companionID: String, ruleID: String) async -> String? {
        guard companionRulesSupported else { return companionRuleErrorText("unsupported") }
        let code = await performCode(.ruleDelete, ["companion_id": .string(companionID), "id": .string(ruleID)])
        if code == nil { _ = await performCode(.ruleList, ["companion_id": .string(companionID)]) }
        return code.map { companionRuleErrorText($0) }
    }

    /// Marks a commitment `done` or `dropped`; returns its error text.
    func resolveCommitment(_ companionID: String, commitmentID: String, status: String) async -> String? {
        guard companionRulesSupported else { return companionRuleErrorText("unsupported") }
        let code = await performCode(.commitmentUpdate, ["companion_id": .string(companionID), "id": .string(commitmentID),
                                                         "status": .string(status)])
        if code == nil {
            _ = await performCode(.commitmentList, ["companion_id": .string(companionID), "include_resolved": .bool(true)])
        }
        return code.map { companionRuleErrorText($0) }
    }
}

// MARK: - Inline chips

/// What a rule tool did.
enum RuleToolAction: Equatable {
    case saved, updated, removed
    var verb: String {
        switch self {
        case .saved: return "saved"
        case .updated: return "updated"
        case .removed: return "removed"
        }
    }
}

/// An `add_rule` / `update_rule` / `remove_rule` call as a transcript chip. The scope stays as ids
/// so the label is resolved when it renders (a renamed workspace reads its new name).
struct RuleToolChip: Equatable, Identifiable {
    var id: String
    var action: RuleToolAction
    var ruleID = ""
    /// nil when the call names no scope (an update that kept it, or a removal).
    var scope: CompanionRuleScope?
    var workspaceID = ""
    var threadID = ""
    var text = ""
    /// R10: the event behind the chip, for "Show what changed".
    var change: CompanionChangeRef? = nil
}

/// The chip's line: "📌 Rule saved · Richetech — manual checks only".
func ruleChipText(_ chip: RuleToolChip, scopeLabel: String?) -> String {
    var line = "📌 Rule \(chip.action.verb)"
    if let scopeLabel, !scopeLabel.isEmpty { line += " · " + scopeLabel }
    if !chip.text.isEmpty { line += " — " + chip.text }
    return line
}

/// The chip's scope label against the current workspaces.
func ruleChipScopeLabel(_ chip: RuleToolChip, workspaces: [Workspace]) -> String? {
    chip.scope.map { companionRuleScopeLabel($0, workspaceID: chip.workspaceID, threadID: chip.threadID, workspaces: workspaces) }
}

private func jsonObject(_ text: String?) -> [String: Any]? {
    guard let text, let data = text.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    // An MCP result wraps its JSON text in `content: [{type: "text", text}]`.
    if let content = object["content"] as? [[String: Any]] {
        for part in content {
            if let text = part["text"] as? String, let inner: [String: Any] = jsonObject(text) { return inner }
        }
    }
    return object
}

/// The rule tool chips among `rows` (finished, successful calls only).
func ruleToolChips(_ rows: [ChatRow]) -> [RuleToolChip] {
    rows.compactMap { (row: ChatRow) -> RuleToolChip? in
        guard let tool = row.tool, tool.error?.isEmpty ?? true else { return nil }
        let status = tool.status.lowercased()
        guard !["failed", "error", "running", "pending", "in_progress", "cancelled"].contains(status) else { return nil }
        let name = [tool.title ?? "", tool.kind, tool.summary ?? ""].joined(separator: " ").lowercased()
        let action: RuleToolAction
        if name.contains("remove_rule") { action = .removed }
        else if name.contains("update_rule") { action = .updated }
        else if name.contains("add_rule") { action = .saved }
        else { return nil }
        let input = jsonObject(tool.input) ?? [:]
        let output = jsonObject(tool.output) ?? [:]
        // The result's `rule` (or `removed`) is the stored record; the call's input is the fallback.
        let stored = (output["rule"] as? [String: Any]) ?? (output["removed"] as? [String: Any]) ?? [:]
        func field(_ key: String) -> String {
            for source in [stored, input] { if let value = source[key] as? String, !value.isEmpty { return value } }
            return ""
        }
        let scope = field("scope")
        var chip = RuleToolChip(id: row.id, action: action, ruleID: field("id"),
                                scope: scope.isEmpty ? nil : CompanionRuleScope(wire: scope),
                                workspaceID: field("workspace_id"), threadID: field("thread_id"), text: field("text"))
        chip.change = companionChangeRef(row, title: ruleChipText(chip, scopeLabel: nil))
        return chip
    }
}

/// One rule chip; opens the Rules tab when it is reachable.
struct RuleToolChipView: View {
    let chip: RuleToolChip
    let scopeLabel: String?
    let openRules: (() -> Void)?
    /// R10: set in the companion's own thread; the chip then opens "what changed" (Rules moves into it).
    var change: CompanionChangeContext? = nil

    var body: some View {
        let text = ruleChipText(chip, scopeLabel: scopeLabel)
        let spoken = text.replacingOccurrences(of: "📌 ", with: "").replacingOccurrences(of: " · ", with: ", ")
            .replacingOccurrences(of: " — ", with: ": ")
        if let change, let ref = chip.change {
            CompanionChangeChipButton(ref: ref.titled(text.replacingOccurrences(of: "📌 ", with: "")), context: change, spoken: spoken,
                                      actionLabel: openRules == nil ? nil : "Open Rules", action: openRules,
                                      identifier: "companion-rule-chip") {
                CompanionChangeChipLabel(text: text, lineLimit: 2)
            }
        } else {
            plain(text: text, spoken: spoken)
        }
    }

    @ViewBuilder private func plain(text: String, spoken: String) -> some View {
        let label = Text(text).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).lineLimit(2)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(VerdeTheme.accent.opacity(0.08), in: Capsule())
        if let openRules {
            Button(action: openRules) { label.frame(minHeight: 44).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken)
                .accessibilityHint("Opens Rules.")
                .accessibilityIdentifier("companion-rule-chip")
        } else {
            label.accessibilityLabel(spoken).accessibilityIdentifier("companion-rule-chip")
        }
    }
}

// MARK: - Rules tab

/// Rules (scope, text, flags, source; edit, delete, Add rule) and commitments (Done/Drop, resolved collapsed).
struct CompanionRulesPanel: View {
    let model: CompanionModel
    let row: CompanionRow
    let open: (BrowseRoute) -> Void
    @State private var editing: CompanionRuleDraft?
    @State private var deleting: CompanionRuleItem?
    @State private var showResolved = false
    @State private var working: String?
    @State private var error: String?

    var body: some View {
        let workspaces = model.browse.state.workspaces?.items ?? []
        let rules = model.rules(for: row.id)
        let rulesLoaded = model.rulesState?.companion_id == row.id && model.rulesState?.loaded == true
        let split = companionCommitmentSplit(model.commitments(for: row.id))
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let unsupported = model.rulesState?.supported == false
        return List {
            if let error {
                Text(error).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
            }
            if unsupported {
                Text("Rules need a newer verde on the computer.").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
            } else {
            Section {
                if rules.isEmpty {
                    Text(rulesLoaded ? "No rules yet. Tell \(row.name) a lasting rule in chat, or add one here." : "Loading…")
                        .font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                }
                ForEach(rules) { rule in
                    ruleRow(rule, workspaces: workspaces, now: now)
                }
                Button { editing = CompanionRuleDraft() } label: { Label("Add rule", systemImage: "plus").frame(minHeight: 44) }
                    .disabled(rules.count >= CompanionRuleLimits.rules)
                    .keyboardShortcut("n", modifiers: .command)
                    .accessibilityHint("Adds a standing rule for \(row.name).")
                    .accessibilityIdentifier("companion-rule-add")
            } header: { SectionTitle("Rules") } footer: {
                Text("\(row.name) follows these in every chat they apply to.")
            }
            Section {
                if split.open.isEmpty {
                    Text("Nothing promised right now.").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                }
                ForEach(split.open) { item in commitmentRow(item, workspaces: workspaces, now: now) }
                if !split.resolved.isEmpty {
                    DisclosureGroup(isExpanded: $showResolved) {
                        ForEach(split.resolved) { item in resolvedRow(item, now: now) }
                    } label: {
                        Text("Resolved · \(split.resolved.count)").font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                    }
                    .accessibilityIdentifier("companion-commitments-resolved")
                }
            } header: { SectionTitle("Commitments") }
            }
        }
        .scrollContentBackground(.hidden)
        .task(id: row.id) { await model.loadRules(row.id) }
        .refreshable { await model.loadRules(row.id) }
        .accessibleSheet(item: $editing) { draft in
            CompanionRuleEditor(model: model, row: row, initial: draft)
        }
        .confirmationDialog("Delete this rule?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { rule in
            Button("Delete rule", role: .destructive) {
                Task {
                    working = rule.id
                    error = await model.deleteRule(row.id, ruleID: rule.id)
                    working = nil
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { rule in Text("\(row.name) stops following: \(rule.text)") }
    }

    private func ruleRow(_ rule: CompanionRuleItem, workspaces: [Workspace], now: Int64) -> some View {
        let scope = companionRuleDisplayScope(rule, workspaces: workspaces)
        let busy = working == rule.id || rule.pending || (model.rulesState?.busy_ids.contains(rule.id) ?? false)
        let flags = companionRuleFlagLabels(manualOnly: rule.manual_only, noWatch: rule.no_watch, noLink: rule.no_link)
        let source = companionRuleSourceLabel(rule, companionName: row.name, now: now)
        let canOpenSource = !rule.source_workspace_id.isEmpty && !rule.source_thread_id.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: rule.scope == .global ? "globe" : rule.scope == .workspace ? "folder" : "bubble.left")
                    .font(.system(size: 11)).foregroundStyle(VerdeTheme.accent).accessibilityHidden(true)
                Text(scope).font(VerdeTheme.ui(12, bold: true)).foregroundStyle(VerdeTheme.accent).lineLimit(1)
                    .accessibilityLabel("Applies to \(scope)")
                Spacer(minLength: 4)
                Button { editing = CompanionRuleDraft(rule) } label: {
                    Image(systemName: "pencil").frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .disabled(busy)
                .accessibilityLabel("Edit rule")
                .accessibilityValue(rule.text)
                .accessibilityIdentifier("companion-rule-edit")
                Button(role: .destructive) { deleting = rule } label: {
                    Image(systemName: "trash").frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .disabled(busy)
                .accessibilityLabel("Delete rule")
                .accessibilityValue(rule.text)
                .accessibilityIdentifier("companion-rule-delete")
            }
            Text(rule.text).font(VerdeTheme.ui(14)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !flags.isEmpty {
                HStack(spacing: 6) {
                    ForEach(flags, id: \.self) { flag in
                        Text(flag).font(VerdeTheme.ui(11, bold: true)).foregroundStyle(VerdeTheme.warning)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(VerdeTheme.warning.opacity(0.12), in: Capsule())
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(flags.joined(separator: ", "))
            }
            if canOpenSource {
                Button { open(.thread(workspace: rule.source_workspace_id, thread: rule.source_thread_id)) } label: {
                    Text(source).font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.subtle).underline().frame(minHeight: 32)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(source)
                .accessibilityHint("Opens the chat it came from.")
            } else {
                Text(source).font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.subtle)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(companionRuleAccessibilityLabel(rule, scopeLabel: scope, source: source))
        .accessibilityIdentifier("companion-rule-row")
    }

    private func commitmentRow(_ item: CompanionCommitmentItem, workspaces: [Workspace], now: Int64) -> some View {
        let place: String? = item.workspace_id.isEmpty ? nil
            : companionRuleScopeLabel(item.thread_id.isEmpty ? .workspace : .thread, workspaceID: item.workspace_id,
                                      threadID: item.thread_id, workspaces: workspaces)
        let detail = rowSubtitle([place, item.created_at_ms > 0 ? "promised " + agoLabel(item.created_at_ms, now) : nil])
        return VStack(alignment: .leading, spacing: 4) {
            Text(item.text).font(VerdeTheme.ui(14)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            if let detail { Text(detail).font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.subtle) }
            HStack(spacing: 8) {
                Button { resolve(item, "done") } label: { Label("Done", systemImage: "checkmark").frame(minHeight: 44) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Mark done")
                    .accessibilityValue(item.text)
                    .accessibilityIdentifier("companion-commitment-done")
                Button { resolve(item, "dropped") } label: { Label("Drop", systemImage: "xmark").frame(minHeight: 44) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(VerdeTheme.muted)
                    .accessibilityLabel("Drop")
                    .accessibilityValue(item.text)
                    .accessibilityHint("\(row.name) won't follow up on this.")
                    .accessibilityIdentifier("companion-commitment-drop")
                Spacer(minLength: 0)
            }
            .disabled(working == item.id || item.pending || (model.commitmentsState?.busy_ids.contains(item.id) ?? false))
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("companion-commitment-row")
    }

    private func resolvedRow(_ item: CompanionCommitmentItem, now: Int64) -> some View {
        let when = max(item.resolved_at_ms, item.updated_at_ms)
        let status = item.status == .done ? "Done" : "Dropped"
        return VStack(alignment: .leading, spacing: 2) {
            Text(item.text).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
            Text(rowSubtitle([status, when > 0 ? agoLabel(when, now) : nil]) ?? status)
                .font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.subtle)
        }
        .accessibilityElement(children: .combine)
    }

    private func resolve(_ item: CompanionCommitmentItem, _ status: String) {
        Task {
            working = item.id
            error = await model.resolveCommitment(row.id, commitmentID: item.id, status: status)
            working = nil
        }
    }
}

// MARK: - Edit sheet

/// Add or edit a rule: text, where it applies and its limits.
struct CompanionRuleEditor: View {
    let model: CompanionModel
    let row: CompanionRow
    let initial: CompanionRuleDraft
    @State private var draft = CompanionRuleDraft()
    @State private var saving = false
    @State private var error: String?
    @FocusState private var textFocused: Bool
    @Environment(\.dismiss) private var dismiss

    private var workspaces: [Workspace] {
        workspacesBesideCompanionRow(model.browse.state.workspaces?.items ?? [], rowShown: true)
    }

    private var threads: [ThreadSummary] {
        let all = (model.browse.state.workspaces?.items ?? []).first { $0.workspace_id == draft.workspaceID }?.threads ?? []
        return all.filter { !$0.archived || $0.thread_id == draft.threadID }
            .sorted { ($0.last_activity_at_ms ?? 0) > ($1.last_activity_at_ms ?? 0) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("For example: manual checks only, no Crew links", text: $draft.text, axis: .vertical)
                        .font(VerdeTheme.ui(15))
                        .lineLimit(2...8)
                        .focused($textFocused)
                        .accessibilityLabel("Rule")
                        .accessibilityIdentifier("companion-rule-text")
                } header: { SectionTitle("Rule") } footer: {
                    Text("\(draft.cleanText.utf8.count) of \(CompanionRuleLimits.textBytes) bytes")
                        .foregroundStyle(draft.cleanText.utf8.count > CompanionRuleLimits.textBytes ? VerdeTheme.warning : VerdeTheme.subtle)
                }
                Section {
                    Picker("Applies to", selection: $draft.scope) {
                        ForEach(CompanionRuleScope.ordered) { scope in Text(scope.pickerLabel).tag(scope) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("companion-rule-scope")
                    if draft.scope != .global {
                        Picker("Workspace", selection: $draft.workspaceID) {
                            Text("Choose…").tag("")
                            ForEach(workspaces, id: \.workspace_id) { workspace in Text(workspace.label).tag(workspace.workspace_id) }
                        }
                        .accessibilityIdentifier("companion-rule-workspace")
                    }
                    if draft.scope == .thread && !draft.workspaceID.isEmpty {
                        Picker("Chat", selection: $draft.threadID) {
                            Text("Choose…").tag("")
                            ForEach(threads, id: \.thread_id) { thread in
                                Text(thread.title.isEmpty ? "Untitled chat" : thread.title).tag(thread.thread_id)
                            }
                        }
                        .accessibilityIdentifier("companion-rule-thread")
                    }
                } header: { SectionTitle("Applies to") }
                Section {
                    Toggle("Manual only", isOn: $draft.manualOnly)
                        .accessibilityHint("No routines or schedules, no watching and no Crew links where this applies.")
                    Toggle("No watch", isOn: draft.manualOnly ? Binding.constant(true) : $draft.noWatch)
                        .disabled(draft.manualOnly)
                        .accessibilityHint("\(row.name) won't watch or tail chats where this applies.")
                    Toggle("No Crew link", isOn: draft.manualOnly ? Binding.constant(true) : $draft.noLink)
                        .disabled(draft.manualOnly)
                        .accessibilityHint("Chats \(row.name) starts or messages here aren't linked to its Crew.")
                } header: { SectionTitle("Limits") } footer: {
                    Text(draft.manualOnly ? "Manual only also means no watching and no Crew links."
                                          : "\(row.name) checks these before it acts.")
                }
                if let error {
                    Text(error).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
                }
            }
            .scrollContentBackground(.hidden)
            .background(VerdeTheme.background)
            .navigationTitle(initial.isNew ? "New rule" : "Edit rule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { BarButton("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .confirmationAction) {
                    BarButton("Save", bold: true) { Task { await save() } }
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(saving || draft.problem != nil || (!initial.isNew && draft == initial))
                        .accessibilityHint(draft.problem ?? "")
                }
            }
            .onAppear {
                draft = initial
                if initial.isNew { textFocused = true }
            }
            .onChange(of: draft.workspaceID) { _, _ in
                if !threads.contains(where: { $0.thread_id == draft.threadID }) { draft.threadID = "" }
            }
        }
        .presentationDetents([.large])
        .tint(VerdeTheme.accent)
    }

    private func save() async {
        saving = true
        defer { saving = false }
        error = await model.saveRule(row.id, draft)
        if error == nil { dismiss() }
    }
}
