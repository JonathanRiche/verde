import SwiftUI

/*
 * R2.3 (mockup v3 §6): the Companions tab. A card per companion (avatar with its state, name, ★,
 * a status line, "8/20 today", a needs-you badge), "+ New companion", and a full companion screen
 * with "↔ All workspaces" / "N working" pills and Chat · Needs you · Activity · Files · Routines · Memory · Skills ·
 * Crew. Built on today's companion data; lead, per-companion needs-you, the crew index,
 * activity and memory light up when the host sends them (R2.1).
 */

// MARK: - Pure helpers

/// One card's state, status line and counts.
struct CompanionCardInfo: Equatable {
    var state: CompanionAvatarState
    var status: String
    var needsYou: Int
    /// Crew chats running now.
    var working: Int
    /// Labels of the workspaces with running crew, in order.
    var workspaces: [String]
}

/// The card for `row`, from its own chat's status, its crew and what waits on the user:
/// needs you → "Approve: <chat>", running crew → "Working in a, b", its own turn → "Thinking…",
/// a finished crew chat → "Done: <chat>", else "Idle" (plus "· x only" for a limited scope).
func companionCardInfo(row: CompanionRow, crew: [CompanionCrewEntry], ownStatus: String?, needs: [NeedsYouItem],
                       connected: Bool, labels: [String: String]) -> CompanionCardInfo {
    let running = crew.filter { $0.crewAttention == .running }
    var seen = Set<String>()
    var names: [String] = []
    for entry in running {
        let label = entry.host?.placeLabel ?? labels[entry.workspace_id] ?? entry.workspace_id
        if !label.isEmpty, seen.insert(label).inserted { names.append(label) }
    }
    let ownRunning = ownStatus.map(activeTurn) ?? false
    let failed = ownStatus == "failed"
    let needsCount = max(row.needs_you ?? 0, needs.count)
    let state: CompanionAvatarState
    if !connected { state = .blocked }
    else if needsCount > 0 { state = .waiting }
    else if !running.isEmpty { state = .working }
    else if ownRunning { state = .thinking }
    else if failed { state = .blocked }
    else { state = .idle }

    let status: String
    if let first = needs.first {
        status = (first.reason == needReason(.needs_approval) ? "Approve: " : first.reason + ": ") + first.title
    } else if needsCount > 0 {
        status = needsYouCount(needsCount)
    } else if row.setupPending {
        status = companionSetupNote(name: row.name)
    } else if !names.isEmpty {
        status = "Working in " + names.joined(separator: ", ")
    } else if ownRunning {
        status = "Thinking…"
    } else if failed {
        status = "Needs a look"
    } else if let done = crew.filter({ $0.crewAttention == .done }).max(by: { $0.updated_at_ms < $1.updated_at_ms }) {
        status = "Done: " + (done.title.isEmpty ? "Untitled chat" : done.title)
    } else if row.scope == .selected {
        let only = row.scope_workspace_ids.map { labels[$0] ?? $0 }.joined(separator: ", ")
        status = only.isEmpty ? "Idle" : "Idle · \(only) only"
    } else {
        status = "Idle"
    }
    return CompanionCardInfo(state: state, status: status, needsYou: needsCount, working: running.count, workspaces: names)
}

/// "↔ All workspaces", "↔ verde" or "↔ 3 workspaces".
func companionScopePill(_ row: CompanionRow, labels: [String: String]) -> String {
    guard row.scope == .selected else { return "↔ All workspaces" }
    let ids = row.scope_workspace_ids
    if ids.count == 1 { return "↔ " + (labels[ids[0]] ?? "1 workspace") }
    return "↔ \(ids.count) workspaces"
}

/// "N working" for the pill; nil when nothing runs.
func companionWorkingPill(_ count: Int) -> String? { count > 0 ? "\(count) working" : nil }

/// One "Crew by workspace" group.
struct CompanionCrewGroup: Identifiable, Equatable {
    var label: String
    var entries: [CompanionCrewEntry]
    var id: String { label }
}

/// Crew grouped by workspace label ("Crew by workspace"), newest first inside each group.
/// Chats on another machine group under that machine.
func companionCrewByWorkspace(_ crew: [CompanionCrewEntry], labels: [String: String]) -> [CompanionCrewGroup] {
    var order: [String] = []
    var groups: [String: [CompanionCrewEntry]] = [:]
    for entry in crew.sorted(by: { $0.updated_at_ms > $1.updated_at_ms }) {
        let label = entry.host?.placeLabel ?? labels[entry.workspace_id] ?? (entry.workspace_id.isEmpty ? "Workspace" : entry.workspace_id)
        if groups[label] == nil { order.append(label) }
        groups[label, default: []].append(entry)
    }
    return order.map { CompanionCrewGroup(label: $0, entries: groups[$0] ?? []) }
}

/// Companions named "@Name" in `text` (case-insensitive, whole name).
func companionsMentioned(in text: String, companions: [CompanionRow]) -> [CompanionRow] {
    let lower = text.lowercased()
    return companions.filter { row in
        guard !row.name.isEmpty, let range = lower.range(of: "@" + row.name.lowercased()) else { return false }
        guard range.upperBound < lower.endIndex else { return true }
        let next = lower[range.upperBound]
        return !(next.isLetter || next.isNumber)
    }
}

/// "@" candidates in a chat (mockup §5): every companion except the one whose own chat this is.
/// Out-of-scope companions are listed but greyed ("not in this workspace"); the one that started
/// the chat says so.
func companionMentionCandidates(_ companions: [CompanionRow], workspace: String, thread: String,
                                startedBy: String?) -> [ComposerCompanionMention] {
    companions.filter { $0.thread_id != thread }.map { row in
        let inScope = row.scope == .all || row.scope_workspace_ids.contains(workspace)
        let detail: String
        if row.id == startedBy { detail = "started this chat" }
        else if !inScope { detail = "not in this workspace" }
        else { detail = row.scope == .all ? "All workspaces" : "This workspace" }
        return ComposerCompanionMention(id: row.id, name: row.name, detail: detail, enabled: inScope || row.id == startedBy)
    }
}

/// The count after a section's name: needs-you cards, or crew chats running now ("Crew 3").
func companionTabCount(_ tab: CompanionMainTab, info: CompanionCardInfo) -> String {
    switch tab {
    case .needs: return info.needsYou > 0 ? " \(info.needsYou)" : ""
    case .crew: return info.working > 0 ? " \(info.working)" : ""
    default: return ""
    }
}

/// The companion screen's sections, in the mockup's order.
enum CompanionMainTab: String, CaseIterable, Identifiable {
    case chat, needs, activity, files, routines, memory, skills, rules, decisions, crew
    var id: String { rawValue }
    /// The sections this build shows (R9 Rules once client_core serves rules).
    static var shown: [CompanionMainTab] { allCases.filter { $0 != .rules || companionRulesSupported } }
    /// Always-visible tabs; the rest sit under More so the strip fits every width.
    static let primary: [CompanionMainTab] = [.chat, .needs]
    static var more: [CompanionMainTab] { shown.filter { !primary.contains($0) } }
    var label: String {
        switch self {
        case .chat: return "Chat"
        case .needs: return "Needs you"
        case .activity: return "Activity"
        case .files: return "Files"
        case .routines: return "Routines"
        case .memory: return "Memory"
        case .skills: return "Skills"
        case .rules: return "Rules"
        case .decisions: return "Decisions"
        case .crew: return "Crew"
        }
    }
}

// MARK: - Companions tab

/// The tab's root: cards, "+ New companion", and the companion screen pushed per companion.
struct CompanionsTabScreen: View {
    let model: CompanionModel
    let browse: BrowseModel
    let voice: CompanionVoice
    let live: LiveVoice
    /// Opens a chat (or another route) in the main navigation.
    let open: (BrowseRoute) -> Void
    let settings: () -> Void
    let create: () -> Void
    let onHosts: () -> Void
    /// R9.4: a companion to open (a tapped companion notification); cleared once shown.
    var request: Binding<String?> = .constant(nil)
    /// Adds Done when shown as a sheet over the companion.
    var close: (() -> Void)? = nil
    @State private var path: [String] = []
    /// Keeps the open companion when this browser moves between the sheet and the pane.
    @Environment(\.companionSurface) private var surface

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let notice = model.notice {
                    Text(notice).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
                }
                if model.needsFirstCompanion {
                    Section { CreateFirstCompanionCard(launcher: CompanionLauncher(model: model, open: create, create: create)) }
                } else if model.list == nil {
                    HStack { Spacer(); ProgressView("Loading companions…"); Spacer() }.padding(.vertical, 24)
                }
                ForEach(model.companions) { row in
                    Button {
                        Task { await model.select(row.id) }
                        path.append(row.id)
                    } label: {
                        CompanionCard(row: row, info: model.cardInfo(for: row))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("companion-card")
                }
                if !model.companions.isEmpty && model.list?.isFull != true {
                    Button(action: create) {
                        Label("New companion", systemImage: "plus").frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(VerdeTheme.accent)
                    .accessibilityIdentifier("companions-new")
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(VerdeTheme.background)
            .modifier(ReadableListWidth())
            .refreshable { await model.refresh() }
            .navigationTitle("Companions")
            .modifier(VerdeNavigation())
            .toolbar {
                if let close {
                    ToolbarItem(placement: .cancellationAction) { BarButton("Done", bold: true, action: close).keyboardShortcut(.cancelAction) }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: settings) { Image(systemName: "gearshape").frame(width: 44, height: 44).contentShape(Rectangle()) }
                        .accessibilityLabel("Companion settings")
                        .accessibilityIdentifier("companions-settings")
                }
            }
            .navigationDestination(for: String.self) { id in
                CompanionMainScreen(model: model, browse: browse, voice: voice, live: live, companionID: id,
                                    open: open, settings: settings, create: create, onHosts: onHosts,
                                    onSwitch: { targetID in path = switchedCompanionPath(path, to: targetID) })
                    .toolbarRole(.editor)
                    .minimalBackTitle()
            }
            .task { await model.loadCrewIndex() }
            .task { await model.poll() }
        }
        .onChange(of: request.wrappedValue, initial: true) { _, id in
            guard let id else { return }
            request.wrappedValue = nil
            path = [id]
            Task { await model.select(id) }
        }
        // A companion belongs to its host: after a host switch the old one's screen would read
        // "This companion was removed." (Gemini #8), so go back to the new host's cards.
        .onChange(of: browse.hostID) { _, _ in path = [] }
        .onAppear {
            guard path.isEmpty, let saved = surface?.browserPath, let last = saved.last else { return }
            path = saved
            if model.active?.id != last { Task { await model.select(last) } }
        }
        .onChange(of: path) { _, value in surface?.browserPath = value }
        // A skill chip: its companion's screen, which then takes the request.
        .modifier(CompanionSkillRequestHandler(surface: surface, hostID: browse.hostID) { request in
            if path.last != request.companionID { path = [request.companionID] }
        })
    }
}

/// One companion card (mockup §6 "Companions tab").
struct CompanionCard: View {
    let row: CompanionRow
    let info: CompanionCardInfo
    var hostLabel: String? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            CompanionAvatar(entry: row, state: info.state, width: 46, decorative: true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.name + (row.lead ? " ★" : "")).font(VerdeTheme.ui(16, bold: true)).foregroundStyle(VerdeTheme.text).lineLimit(1)
                    if let hostLabel, !hostLabel.isEmpty {
                        Text(hostLabel)
                            .font(VerdeTheme.ui(11, bold: true))
                            .foregroundStyle(VerdeTheme.muted)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(VerdeTheme.border))
                            .lineLimit(1)
                    }
                    if info.needsYou > 0 {
                        Text("\(info.needsYou)").font(VerdeTheme.ui(11, bold: true)).foregroundStyle(VerdeTheme.background)
                            .padding(.horizontal, 7).padding(.vertical, 1).background(VerdeTheme.warning, in: Capsule())
                    }
                }
                Text(info.status).font(VerdeTheme.ui(13)).foregroundStyle(info.needsYou > 0 ? VerdeTheme.warning : VerdeTheme.muted).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(companionCardAccessibilityLabel(row, info: info, hostLabel: hostLabel))
        .accessibilityAddTraits(.isButton)
    }
}

/// Full-size unified selectable list of ALL accessible companions across connected Verde daemons.
/// Clearly names each companion's home device, handles identical companion names via stable
/// `(hostID, companionID)` identity, surfaces offline/loading devices without stale access, and
/// opens any selected companion on its authoritative home daemon.
struct UnifiedCompanionsListScreen: View {
    let roster: UnifiedCompanionRoster
    let model: CompanionModel
    let browse: BrowseModel
    let onOpen: (_ hostID: String, _ companionID: String) -> Void
    let onCreateOnHost: (_ hostID: String) -> Void
    let onSettings: () -> Void
    let onRefresh: () async -> Void
    @Environment(\.adaptive) private var adaptive
    @Environment(\.sidebarToggle) private var sidebarToggle
    @Environment(\.companionNavBarHidden) private var navBarHidden

    private var eligibleCreateHosts: [HostRow] {
        browse.hosts.rows.filter { row in
            guard !isCompanionHostRevoked(row.view) else { return false }
            let view = decodeCompanionView(browse.hosts.session(row.saved.id)?.store.snapshots["companion"])
            return view?.supported != false && (view?.list.isFull != true)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if navBarHidden {
                HStack(spacing: 8) {
                    if let sidebarToggle { SidebarToggleButton(state: sidebarToggle) }
                    Text("Companions").font(VerdeTheme.ui(20, bold: true)).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if !adaptive.slotVisible { NeedsYouButton() }
                    Button(action: onSettings) {
                        Image(systemName: "gearshape").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Companion settings")
                    .accessibilityIdentifier("companions-settings")
                }
                .padding(.leading, sidebarToggle != nil ? 4 : 16).padding(.trailing, 8).padding(.vertical, 4)
            }
            List {
                if !roster.entries.isEmpty {
                    CompanionQuickAccess(roster: roster)
                }
                if roster.entries.isEmpty && roster.anyLoading {
                    HStack { Spacer(); ProgressView("Loading companions…"); Spacer() }.padding(.vertical, 24)
                        .listRowBackground(VerdeTheme.background)
                } else if roster.entries.isEmpty {
                    Section {
                        CreateFirstCompanionCard(launcher: CompanionLauncher(model: model, open: startCreate, create: startCreate))
                    }
                    .listRowBackground(VerdeTheme.panel)
                } else {
                    ForEach(roster.entries) { entry in
                        Button {
                            onOpen(entry.hostID, entry.row.id)
                        } label: {
                            CompanionCard(row: entry.row, info: cardInfo(for: entry), hostLabel: entry.hostLabel)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("companion-card-\(entry.hostID)-\(entry.row.id)")
                        .accessibilityHint("Opens \(entry.row.name) on \(entry.hostLabel).")
                    }
                    if !eligibleCreateHosts.isEmpty {
                        Button(action: startCreate) {
                            Label("New companion", systemImage: "plus")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .foregroundStyle(VerdeTheme.accent)
                        .accessibilityIdentifier("companions-new")
                    }
                }
                if !roster.offlineHosts.isEmpty {
                    let names = roster.offlineHosts.map(\.label).joined(separator: ", ")
                    Text("Offline: \(names)")
                        .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
                        .accessibilityIdentifier("companions-offline-note")
                }
                if roster.anyLoading && !roster.entries.isEmpty {
                    Text("Syncing other connected devices…")
                        .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
                        .accessibilityIdentifier("companions-loading-note")
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(VerdeTheme.background)
            .modifier(ReadableListWidth())
            .refreshable { await onRefresh() }
        }
        .background(VerdeTheme.background)
        .navigationTitle("Companions")
        .toolbar {
            if !navBarHidden {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onSettings) {
                        Image(systemName: "gearshape").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Companion settings")
                    .accessibilityIdentifier("companions-settings")
                }
            }
        }
        .accessibilityIdentifier("unified-companions-list")
    }

    private func startCreate() {
        let target = browse.hostID ?? eligibleCreateHosts.first?.saved.id ?? ""
        onCreateOnHost(target)
    }

    private func cardInfo(for entry: UnifiedCompanionEntry) -> CompanionCardInfo {
        if entry.hostID == browse.hostID {
            let base = model.cardInfo(for: entry.row)
            if !entry.available {
                return CompanionCardInfo(state: .blocked, status: "Offline · \(base.status)", needsYou: base.needsYou, working: 0, workspaces: [])
            }
            return base
        }
        let scope = entry.row.scope == .selected
            ? (entry.row.scope_workspace_ids.count == 1 ? "1 workspace" : "\(entry.row.scope_workspace_ids.count) workspaces")
            : "All workspaces"
        let baseStatus = entry.row.setupPending
            ? "Setting up · \(entry.row.name) is getting to know you"
            : (entry.needsYou > 0 ? "\(entry.needsYou) needs you" : "Idle · \(scope)")
        let state: CompanionAvatarState = !entry.available ? .blocked : (entry.needsYou > 0 ? .waiting : .idle)
        return CompanionCardInfo(
            state: state,
            status: entry.available ? baseStatus : "Offline · \(baseStatus)",
            needsYou: entry.needsYou,
            working: 0,
            workspaces: []
        )
    }
}

/// "Juniper, Lightning, lead, Working in verde and cloud, 2 need you".
func companionCardAccessibilityLabel(_ row: CompanionRow, info: CompanionCardInfo, hostLabel: String? = nil) -> String {
    var parts = [row.name]
    if let hostLabel, !hostLabel.isEmpty { parts.append(hostLabel) }
    if row.lead { parts.append("lead") }
    parts.append(info.status)
    if info.needsYou > 0 { parts.append(needsYouCount(info.needsYou)) }
    return parts.joined(separator: ", ")
}

// MARK: - Companion screen

/// Replaces the currently shown companion at the top of the navigation path.
func switchedCompanionPath(_ path: [String], to companionID: String) -> [String] {
    guard !path.isEmpty else { return [companionID] }
    var next = path
    next[next.count - 1] = companionID
    return next
}

/// The full companion view: pills, the six sections and the conversation with its composer.
struct CompanionMainScreen: View {
    let model: CompanionModel
    let browse: BrowseModel
    let voice: CompanionVoice
    let live: LiveVoice
    let companionID: String
    let open: (BrowseRoute) -> Void
    let settings: () -> Void
    var create: (() -> Void)? = nil
    let onHosts: () -> Void
    var onSwitch: ((String) -> Void)? = nil
    @State private var tab = CompanionMainTab.chat
    /// Keeps the tab when the companion moves between its sheet and pane.
    @Environment(\.companionSurface) private var surface
    @State private var scopeSheet = false
    @State private var brainSheet = false
    @State private var routinesSheet = false
    @State private var selectedRoutineID: String?
    @State private var creating = false
    @State private var confirmDelete = false
    @State private var switcherOpen = false
    @State private var error: String?
    @State private var editingMemory: CompanionMemoryFile?
    /// R4 "Show workspace scope in companion header" (default off).
    @AppStorage(CompanionLookPrefs.headerScopeKey) private var showScopeInHeader = false
    @Environment(\.dismiss) private var dismiss

    private var row: CompanionRow? { model.companions.first { $0.id == companionID } }

    /// A skill chip's skill, in the Skills tab. The tab asks before it replaces unsaved text.
    private func openSkill(_ request: CompanionSkillRequest) {
        surface?.skillRequest = nil
        surface?.tabs[companionID] = .skills
        tab = .skills
        let skills = model.skillsState(for: companionID)
        Task { await skills.request(request.name) }
    }

    var body: some View {
        Group {
            if let row {
                content(row)
            } else {
                Text("This companion was removed.").foregroundStyle(VerdeTheme.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(VerdeTheme.background)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if let saved = surface?.tabs[companionID] { tab = saved } }
        .onChange(of: tab) { _, value in surface?.tabs[companionID] = value }
        .modifier(CompanionSkillRequestHandler(surface: surface, hostID: browse.hostID, companionID: companionID, handle: openSkill))
        .toolbar {
            if let row {
                ToolbarItem(placement: .principal) {
                    let online = browse.state.host?.phase == "ready" && browse.state.networkAvailable
                    let switcherItems = buildCompanionSwitcherItems(
                        roster: nil,
                        currentHostID: browse.hostID ?? "",
                        currentEntry: row,
                        currentHostLabel: browse.hostLabel,
                        fallbackCompanions: model.companions,
                        currentAvailable: online
                    )
                    Button {
                        switcherOpen = true
                    } label: {
                        HStack(spacing: 6) {
                            CompanionRingedAvatar(
                                entry: row,
                                state: model.cardInfo(for: row).state,
                                size: 26,
                                ring: online ? model.crewSummary(for: row.id).avatar_ring : .none,
                                badges: false,
                                decorative: true
                            )
                            Text(row.name + (row.lead ? " ★" : "")).font(VerdeTheme.ui(16, bold: true)).foregroundStyle(VerdeTheme.text).lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(VerdeTheme.muted)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(row.name). Switch companion")
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("companion-switcher-trigger")
                    .popover(isPresented: $switcherOpen, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                        CompanionSwitcherPopover(
                            items: switcherItems,
                            canAdd: model.list?.isFull != true,
                            onSelect: { item in
                                switcherOpen = false
                                guard !item.isCurrent else { return }
                                surface?.flushActiveDraft()
                                if let onSwitch {
                                    onSwitch(item.companionID)
                                } else if let surface {
                                    surface.browserPath = switchedCompanionPath(surface.browserPath, to: item.companionID)
                                }
                                Task { await model.select(item.companionID) }
                            },
                            onAddNew: {
                                switcherOpen = false
                                if let create { create() } else { creating = true }
                            }
                        )
                        .presentationCompactAdaptation(.popover)
                    }
                }
                if tab == .chat, let conversation = model.conversation,
                   let chat = surface?.cachedConversation(hostID: browse.hostID ?? "", workspace: conversation.workspace, thread: conversation.thread) {
                    ToolbarItem(placement: .topBarTrailing) {
                        ChatFindButton { chat.openFind() }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    let online = browse.state.host?.phase == "ready" && browse.state.networkAvailable
                    let liveState = companionLiveButtonState(phase: live.phase, liveSupported: live.supported, online: online, isActive: model.active?.id == row.id)
                    CompanionLiveButton(state: liveState, companionName: row.name, hostLabel: browse.hostLabel) {
                        live.toggle(companionID: row.id)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) { menu(row) }
            }
        }
        .task(id: companionID) {
            selectedRoutineID = nil
            async let activate: Void = model.select(companionID)
            async let crew: Void = model.loadCrewIndex()
            async let panels: Void = model.loadPanels(companionID)
            _ = await (activate, crew, panels)
        }
        .accessibleSheet(isPresented: $scopeSheet) { if let row { CompanionScopeSheet(model: model, row: row) } }
        .accessibleSheet(isPresented: $brainSheet) { CompanionBrainSheet(model: model, browse: browse) }
        .accessibleSheet(isPresented: $routinesSheet) {
            ScheduledScreen(model: model.schedules, companion: model, browse: browse) { workspace, thread in
                routinesSheet = false
                open(.thread(workspace: workspace, thread: thread))
            }
        }
        .accessibleSheet(isPresented: $creating) { CompanionCreateSheet(model: model, browse: browse) }
        .confirmationDialog("Delete \(row?.name ?? "this companion")?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task {
                    if let failure = await model.delete(companionID) { error = failure } else { dismiss() }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Its chat and memory are deleted on the computer too. Chats it started in your workspaces stay.") }
    }

    private func menu(_ row: CompanionRow) -> some View {
        Menu {
            Button(action: settings) { Label("Edit…", systemImage: "slider.horizontal.3") }
            Button { if let create { create() } else { creating = true } } label: { Label("New companion", systemImage: "plus") }
                .disabled(model.list?.isFull == true)
                .accessibilityIdentifier("companion-new-companion")
            Button { brainSheet = true } label: { Label("Brain…", systemImage: "cpu") }
            Button { scopeSheet = true } label: {
                Label("Works across: " + companionScopePill(row, labels: model.workspaceLabels).replacingOccurrences(of: "↔ ", with: "") + "…",
                      systemImage: "arrow.left.and.right")
            }
            if row.leadKnown {
                Button { Task { error = await model.setLead(row.id, !row.lead) } } label: {
                    Label(row.lead ? "Remove lead" : "Make lead", systemImage: row.lead ? "star.slash" : "star")
                }
            }
            Button(role: .destructive) { confirmDelete = true } label: { Label("Delete…", systemImage: "trash") }
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44)
        }
        .accessibilityLabel("\(row.name) options")
        .accessibilityIdentifier("companion-main-menu")
    }

    private func content(_ row: CompanionRow) -> some View {
        let info = model.cardInfo(for: row)
        let labels = model.workspaceLabels
        return VStack(spacing: 0) {
            // R5: first-run onboarding is still going.
            if row.setupPending { CompanionSetupNote(name: row.name).padding(.horizontal, 14).padding(.top, 6) }
            // R3/R4: the header is avatar, name and ★; the scope pill only with the header setting on.
            if showScopeInHeader {
                HStack(spacing: 8) {
                    pill(companionScopePill(row, labels: labels), color: VerdeTheme.accent) { scopeSheet = true }
                        .accessibilityHint("Choose which workspaces \(row.name) works across.")
                        .accessibilityIdentifier("companion-scope-pill")
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.top, 6)
            }
            if let message = error ?? model.notice {
                Text(message).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.top, 4)
            }
            tabStrip(row, info: info)
            Divider().overlay(VerdeTheme.border)
            switch tab {
            case .chat: chat(row)
            case .needs: needs(row)
            case .activity: activity(row)
            case .files: CompanionFilesPanel(model: model, row: row, state: model.filesState(for: row.id)).id(row.id)
            case .routines: routines(row)
            case .memory: memory(row)
            case .skills: CompanionSkillsPanel(model: model, row: row, state: model.skillsState(for: row.id)).id(row.id)
            case .rules: CompanionRulesPanel(model: model, row: row, open: open)
            case .decisions: CompanionDecisionsPanel(model: model, row: row, open: open).id(row.id)
            case .crew: crew(row)
            }
        }
    }

    private func pill(_ text: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(VerdeTheme.ui(12, bold: true)).lineLimit(1)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(color.opacity(0.14), in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Chat · Needs you · More (Activity, Files, Routines, Memory, Skills, Rules, Decisions, Crew, Settings): three tabs that
    /// fit every width, so nothing clips or hides off the edge.
    private func tabStrip(_ row: CompanionRow, info: CompanionCardInfo) -> some View {
        let moreSelected = CompanionMainTab.more.contains(tab)
        return HStack(spacing: 4) {
            ForEach(CompanionMainTab.primary) { item in
                let count = companionTabCount(item, info: info)
                Button { tab = item } label: { tabLabel(item.label + count, selected: tab == item) }
                    .buttonStyle(.plain)
                    .hoverEffect()
                    .accessibilityLabel(item.label + (count.isEmpty ? "" : "," + count))
                    .accessibilityAddTraits(tab == item ? [.isButton, .isSelected] : .isButton)
            }
            Menu {
                ForEach(CompanionMainTab.more) { item in
                    let count = companionTabCount(item, info: info)
                    Button { tab = item } label: {
                        if tab == item { Label(item.label + count, systemImage: "checkmark") } else { Text(item.label + count) }
                    }
                }
                Divider()
                Button(action: settings) { Label("Settings", systemImage: "slider.horizontal.3") }
            } label: {
                tabLabel((moreSelected ? tab.label : "More") + " ▾", selected: moreSelected)
            }
            .hoverEffect()
            .accessibilityLabel(moreSelected ? "More, " + tab.label : "More")
            .accessibilityAddTraits(moreSelected ? .isSelected : [])
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sections")
        .accessibilityIdentifier("companion-main-tabs")
    }

    private func tabLabel(_ text: String, selected: Bool) -> some View {
        Text(text).font(VerdeTheme.ui(13, bold: selected)).lineLimit(1)
            .foregroundStyle(selected ? VerdeTheme.text : VerdeTheme.muted)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(selected ? VerdeTheme.mutedPanel : Color.clear, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }

    // MARK: Sections

    @ViewBuilder private func chat(_ row: CompanionRow) -> some View {
        // Crew pills, crew approval cards and Remembered chips sit among the messages (R2).
        if let conversation = model.conversation {
            let summary = model.crewSummary(for: conversation.workspace, threadID: conversation.thread, companionID: row.id)
            let links = model.resolvedCrewLinks(for: conversation.workspace, threadID: conversation.thread, companionID: row.id)
            CompanionConversation(browse: browse, voice: voice, name: row.name, workspaceID: conversation.workspace,
                                  threadID: conversation.thread,
                                  starterKey: CompanionVoice.starterKey(host: browse.hostID, companion: row.id), onHosts: onHosts,
                                  openBrain: { brainSheet = true }, brainResolved: { model.resolvedBrainName = $0 },
                                  selectionChanged: { model.saveComposerBrain(row, $0, input: $1) },
                                  crewSummary: summary, crewLinks: links, openCrew: open)
                .id(conversation.workspace + "/" + conversation.thread)
                .environment(\.companionTranscriptExtras, companionTranscriptExtras(model: model, row: row, open: open, report: { error = $0 },
                                                                                   openMemory: { tab = .memory },
                                                                                   openRules: companionRulesSupported ? { tab = .rules } : nil,
                                                                                   openSkills: { tab = .skills }))
                .environment(\.companionLiveStatus, CompanionLiveStatus(appearance: row.appearance, name: row.name))
        } else {
            CompanionStarter(busy: model.saving, name: row.name, voice: voice, browse: browse,
                             activeThreadID: row.thread_id.isEmpty ? nil : row.thread_id,
                             draftKey: CompanionVoice.starterKey(host: browse.hostID, companion: row.id),
                             ensure: { [host = browse.hostID] in await model.chat(of: row.id, host: host) != nil })
        }
    }

    private func chatRow(title: String, detail: String, color: Color, route: BrowseRoute) -> some View {
        Button { open(route) } label: {
            HStack(spacing: 8) {
                Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(title).font(VerdeTheme.ui(14)).lineLimit(1)
                Spacer(minLength: 6)
                Text(detail).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.subtle).lineLimit(1)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(detail)")
        .accessibilityHint("Opens this chat.")
    }

    /// Approvals, workspace requests and routine proposals, each with its actions.
    private func needs(_ row: CompanionRow) -> some View {
        let cards = model.needsYouCards(for: row.id)
        let questions = model.questions(for: row.id)
        let loaded = model.needsYouView?.loaded == true
        let chats = model.needsYou(for: row)
        return List {
            if questions.isEmpty && cards.isEmpty && (loaded || chats.isEmpty) {
                Text(model.needsYouView?.loading == true ? "Loading…" : "Nothing from \(row.name) needs you.").foregroundStyle(VerdeTheme.muted)
            }
            if let session = browse.session {
                ForEach(questions) { card in
                    QuestionCardView(card: card, session: session, feed: session.questions) {
                        session.questionContext = QuestionContext(card)
                        tab = .chat
                    }
                    .buttonStyle(.borderless)
                    .listRowSeparator(.hidden)
                }
            }
            ForEach(cards, id: \.cardKey) { card in
                CompanionNeedsYouCardView(card: card, name: row.name, model: model, open: open, report: { error = $0 })
                    .listRowSeparator(.hidden)
            }
            // Before the cards load (or on an older host), the chats that wait on the user.
            if !loaded {
                ForEach(chats) { item in
                    chatRow(title: item.title, detail: item.workspaceLabel ?? item.reason, color: VerdeTheme.warning,
                            route: .thread(workspace: item.workspaceID, thread: item.threadID))
                }
            }
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
        .refreshable {
            browse.session?.questionRevision += 1
            _ = await model.perform(.needsYouRefresh, [:])
        }
    }

    /// The activity log, newest first, with older pages on demand.
    private func activity(_ row: CompanionRow) -> some View {
        let view = model.activityView?.companion_id == row.id ? model.activityView : nil
        let events = view?.events ?? []
        let labels = model.workspaceLabels
        let linked = linkedChats(browse, hostID: browse.hostID)
        return List {
            if events.isEmpty {
                Text(view?.loading == true || view == nil ? "Loading…" : "No activity yet.").foregroundStyle(VerdeTheme.muted)
            }
            ForEach(Array(events.enumerated()), id: \.offset) { _, event in
                let place = linked.host(workspace: event.workspace_id, thread: event.thread_id)?.placeLabel ?? labels[event.workspace_id]
                CompanionActivityRow(event: event, workspace: place) {
                    open(.thread(workspace: event.workspace_id, thread: event.thread_id))
                }
            }
            if view?.has_more == true {
                Button("Load older") { Task { await model.loadMoreActivity(row.id) } }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("companion-activity-more")
            }
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
        .refreshable { _ = await model.perform(.activityRefresh, ["id": .string(row.id)]) }
    }

    /// Proposed routines to approve, then this companion's routines; tapping a row opens RoutineDetailView,
    /// while the trailing switch toggles enabled independently.
    @ViewBuilder
    private func routines(_ row: CompanionRow) -> some View {
        let view = model.schedules.view
        let all = view?.schedules ?? []
        let mine = companionRoutines(all, companionThreadID: row.thread_id)
        let proposals = model.needsYouCards(for: row.id).filter { $0.cardKind == .routineProposal }
        let nowMs = model.schedules.hostNow()
        let canEdit = view?.can_edit ?? false
        let companionChat: (workspace: String, thread: String)? =
            (!row.workspace_id.isEmpty && !row.thread_id.isEmpty) ? (row.workspace_id, row.thread_id) : nil

        if let selectedID = selectedRoutineID, let selected = all.first(where: { $0.id == selectedID }) {
            RoutineDetailView(
                entry: selected,
                companionName: row.name,
                companionChat: companionChat,
                model: model.schedules,
                companion: model,
                browse: browse,
                activity: model.activityView?.companion_id == row.id ? (model.activityView?.events ?? []) : [],
                onBack: { selectedRoutineID = nil },
                onOpenChat: { workspace, thread in open(.thread(workspace: workspace, thread: thread)) }
            )
            .task(id: selectedID) {
                model.schedules.notice = nil
                if model.activityView?.companion_id != row.id || model.activityView?.loaded != true {
                    _ = await model.perform(.activityRefresh, ["id": .string(row.id)])
                }
            }
        } else {
            List {
                if !proposals.isEmpty {
                    Section {
                        ForEach(proposals, id: \.cardKey) { card in
                            CompanionNeedsYouCardView(card: card, name: row.name, model: model, open: open, report: { error = $0 })
                        }
                    } header: { SectionTitle("Proposed") }
                }
                Section {
                    if view?.supported == false {
                        Text("Routines need a newer verde on your computer.")
                            .font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                    } else if view == nil || view?.loaded != true {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                    } else if mine.isEmpty {
                        Text("No routines yet. Ask \(row.name) to do something on a schedule, or add one.")
                            .font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                    } else {
                        ForEach(mine, id: \.id) { entry in
                            let title = scheduleTitle(entry)
                            let subtitle = scheduleRepeatText(entry) + " · " + scheduleNextText(enabled: entry.enabled, nextMs: entry.next_run_ms, nowMs: nowMs)
                            let busy = model.schedules.busy(entry.id)
                            HStack(spacing: 10) {
                                Button { selectedRoutineID = entry.id } label: {
                                    HStack(spacing: 8) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(title)
                                                .font(VerdeTheme.ui(15, bold: true))
                                                .foregroundStyle(entry.enabled ? VerdeTheme.text : VerdeTheme.muted)
                                                .lineLimit(1)
                                            Text(subtitle)
                                                .font(VerdeTheme.ui(12))
                                                .foregroundStyle(VerdeTheme.subtle)
                                                .lineLimit(1)
                                        }
                                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(VerdeTheme.subtle)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("\(title), \(subtitle)")
                                .accessibilityHint("Opens routine details.")
                                .accessibilityIdentifier("companion-routine-row-\(entry.id)")

                                Toggle("Enabled", isOn: Binding(
                                    get: { entry.enabled },
                                    set: { on in Task { await model.schedules.setEnabled(entry.id, on) } }
                                ))
                                .labelsHidden()
                                .disabled(!canEdit || busy)
                                .accessibilityLabel("\(title) enabled")
                                .accessibilityIdentifier("companion-routine-switch-\(entry.id)")
                            }
                        }
                    }
                    Button { routinesSheet = true } label: { Label("Manage routines…", systemImage: "clock") }
                        .accessibilityIdentifier("companion-routines-open")
                } header: { SectionTitle("Routines") } footer: {
                    Text(row.routines_freely || row.autonomy == .autonomous
                         ? "\(row.name) may create routines freely."
                         : "\(row.name) proposes routines; they start once you approve them.")
                }
            }
            .scrollContentBackground(.hidden)
            .refreshable { await model.schedules.refresh(wait: true) }
            .task { await model.schedules.poll() }
        }
    }

    /// SOUL, USER, MEMORY, topics and the journal; the first four open an editor.
    private func memory(_ row: CompanionRow) -> some View {
        let view = model.memoryView?.companion_id == row.id ? model.memoryView : nil
        return List {
            if let view, view.loaded {
                Section {
                    memoryFile(row, title: "Soul", file: "soul", body: view.soul)
                    memoryFile(row, title: "About you", file: "user", body: view.user)
                    memoryFile(row, title: "Memory", file: "memory", body: view.memory)
                } header: { SectionTitle("Files") }
                if !view.topics.isEmpty {
                    Section {
                        ForEach(view.topics, id: \.name) { topic in
                            memoryFile(row, title: topic.name, file: "topics/" + topic.name, body: topic.body)
                        }
                    } header: { SectionTitle("Topics") }
                }
                Section {
                    if view.journal.isEmpty { Text("No journal entries yet.").foregroundStyle(VerdeTheme.muted) }
                    ForEach(view.journal, id: \.date) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.date).font(VerdeTheme.ui(12, bold: true)).foregroundStyle(VerdeTheme.muted)
                            Text(entry.body).font(VerdeTheme.ui(13)).textSelection(.enabled)
                        }
                        .padding(.vertical, 4)
                    }
                } header: { SectionTitle("Journal") }
            } else if let error = view?.error {
                Text(error.message).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
            } else {
                Text("Loading…").foregroundStyle(VerdeTheme.muted)
            }
        }
        .scrollContentBackground(.hidden)
        .refreshable { _ = await model.perform(.memoryRefresh, ["id": .string(row.id)]) }
        .accessibleSheet(item: $editingMemory) { file in
            CompanionMemoryEditor(model: model, companionID: row.id, file: file)
        }
    }

    private func memoryFile(_ row: CompanionRow, title: String, file: String, body: String) -> some View {
        Button {
            let shown = CompanionMemoryFile(file: file, title: title, body: body)
            editingMemory = model.memoryView.map { shown.current(in: $0) } ?? shown
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).font(VerdeTheme.ui(14, bold: true))
                    Spacer()
                    Text("Edit").font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.accent)
                }
                Text(body.isEmpty ? "Empty" : body).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).lineLimit(4)
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title). \(body.isEmpty ? "Empty" : String(body.prefix(200)))")
        .accessibilityHint("Opens it to read and edit.")
    }

    /// "Crew by workspace", from the crew index.
    private func crew(_ row: CompanionRow) -> some View {
        let groups = companionCrewByWorkspace(model.crewEntries(for: row), labels: model.workspaceLabels)
        return List {
            if groups.isEmpty { Text("\(row.name) hasn't started any chats yet.").foregroundStyle(VerdeTheme.muted) }
            ForEach(groups) { group in
                Section {
                    ForEach(group.entries) { entry in
                        chatRow(title: entry.title.isEmpty ? "Untitled chat" : entry.title, detail: entry.crewAttention.label,
                                color: crewColor(entry.crewAttention), route: .thread(workspace: entry.workspace_id, thread: entry.thread_id))
                    }
                } header: { SectionTitle(group.label) }
            }
        }
        .listStyle(.plain).scrollContentBackground(.hidden)
        .refreshable { await model.loadCrewIndex(force: true) }
    }
}

/// A crew chat as a pill: workspace chip, title, status dot.
struct CrewPill: View {
    let entry: CompanionCrewEntry
    let workspace: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let workspace {
                    Text(workspace).font(VerdeTheme.ui(11, bold: true)).foregroundStyle(VerdeTheme.muted)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(VerdeTheme.mutedPanel, in: Capsule())
                }
                Text(entry.title.isEmpty ? "Untitled chat" : entry.title).font(VerdeTheme.ui(12)).lineLimit(1)
                Circle().fill(crewColor(entry.crewAttention)).frame(width: 7, height: 7)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(VerdeTheme.panel, in: Capsule())
            .overlay(Capsule().stroke(VerdeTheme.border))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(rowSubtitle([workspace, entry.title.isEmpty ? "Untitled chat" : entry.title, entry.crewAttention.label]) ?? "Crew chat")
        .accessibilityHint("Opens this chat.")
    }
}

/// "↔ Works across": All workspaces or Only selected…, saved on Done.
struct CompanionScopeSheet: View {
    let model: CompanionModel
    let row: CompanionRow
    @State private var scope = CompanionScope.all
    @State private var selected = Set<String>()
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var workspaces: [Workspace] {
        workspacesBesideCompanionRow(model.browse.state.workspaces?.items ?? [], rowShown: true)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    CompanionScopeEditor(scope: $scope, selected: $selected, workspaces: workspaces)
                } footer: {
                    Text(scope == .all ? "Every workspace, including ones you add later." : "Pick at least one workspace.")
                }
                if let error { Text(error).foregroundStyle(VerdeTheme.warning).textSelection(.enabled) }
            }
            .scrollContentBackground(.hidden)
            .background(VerdeTheme.background)
            .navigationTitle("Works across")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { BarButton("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .confirmationAction) {
                    BarButton("Done", bold: true) { Task { await save() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.saving || (scope == .selected && selected.isEmpty))
                }
            }
            .onAppear {
                scope = row.scope
                selected = Set(row.scope_workspace_ids)
            }
        }
        .presentationDetents([.medium, .large])
        .tint(VerdeTheme.accent)
    }

    private func save() async {
        var patch = CompanionPatch()
        if scope != row.scope || (scope == .selected && selected != Set(row.scope_workspace_ids)) {
            patch.scope = scope
            patch.scope_workspace_ids = scope == .selected ? selected.sorted() : []
        }
        error = await model.update(row.id, patch)
        if error == nil { dismiss() }
    }
}
