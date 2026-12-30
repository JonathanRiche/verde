import SwiftUI
import UIKit

/// What the companions sheet asked for once it has closed.
private enum CompanionsFollowUp { case settings, create }

/// A transcript's reading position kept outside its view, so a new view of the same chat starts
/// where the reader was (nil position or `follow` = at the newest output).
@MainActor
final class TranscriptScrollMemory {
    var position: String?
    var follow = true
    func reset() { position = nil; follow = true }
}

/// The companion surface's state that must outlive one view of it. Its full-size screen is rebuilt
/// when the window changes size class, when a chat pushed over it is popped, and when it is closed
/// and opened again, so the open panel, the companions browser (open, its screen
/// and tab), the conversation's model (with the unsaved draft) and the reading position live
/// here, owned by the root view.
@MainActor @Observable
final class CompanionSurfaceState {
    var panel: CompanionPanel?
    var companionsOpen = false
    /// Stable host+companion identity of the currently targeted companion (prevents wrong-host fallback).
    var selectedTarget: CompanionIdentity?
    /// Last selected sidebar companion retained across thread switches and transient refreshes.
    var retainedSidebarCompanion: RetainedSidebarCompanion?
    /// A skill chip's skill, until the companion's Skills tab takes it.
    var skillRequest: CompanionSkillRequest?
    @ObservationIgnored var browserPath: [String] = []
    @ObservationIgnored var tabs: [String: CompanionMainTab] = [:]
    @ObservationIgnored let scroll = TranscriptScrollMemory()
    /// Per-(host, workspace, thread) cached TranscriptModels so unsent drafts stay isolated across
    /// companions and hosts (even with identical companion names) and survive quick switches.
    /// Observed so companion headers react immediately when a conversation mounts.
    private var conversations: [String: TranscriptModel] = [:]
    @ObservationIgnored private var activeConversationKey = ""
    /// Views showing each model; it turns invisible only when the last one goes, since the new
    /// presentation can appear before the old one disappears.
    @ObservationIgnored private var shown: [ObjectIdentifier: Int] = [:]

    /// Asks for a skill in its companion's Skills tab: where the companions browser is, or opens next.
    func requestSkill(_ request: CompanionSkillRequest) {
        browserPath = [request.companionID]
        tabs[request.companionID] = .skills
        skillRequest = request
    }

    /// Flushes any pending composer draft on the currently active companion conversation.
    func flushActiveDraft() {
        guard let current = conversations[activeConversationKey], !current.closed else { return }
        current.input.flushNow()
    }

    /// Pure read-only lookup for an already-cached conversation (safe to call from SwiftUI `body`).
    func cachedConversation(hostID: String, workspace: String, thread: String) -> TranscriptModel? {
        let key = hostID + "\n" + workspace + "\n" + thread
        guard let existing = conversations[key], !existing.closed else { return nil }
        return existing
    }

    /// The companion chat's model, kept across presentations of the same host and thread.
    /// Always binds to a host-pinned BrowseModel so switching to another host never wipes
    /// cached rows, composer state, or unsent drafts.
    func conversation(browse: BrowseModel, hostID: String? = nil, workspace: String, thread: String) -> TranscriptModel {
        let resolvedHost = hostID ?? browse.hostID ?? ""
        let key = resolvedHost + "\n" + workspace + "\n" + thread
        if activeConversationKey != key, let previous = conversations[activeConversationKey], !previous.closed {
            previous.input.flushNow()
            scroll.reset()
        }
        activeConversationKey = key
        if let existing = conversations[key], !existing.closed { return existing }
        let scopedBrowse = resolvedHost.isEmpty ? browse : browse.pinned(resolvedHost)
        let next = TranscriptModel(browse: scopedBrowse, workspaceID: workspace, threadID: thread)
        next.start()
        conversations[key] = next
        scroll.reset()
        return next
    }

    func show(_ model: TranscriptModel) {
        shown[ObjectIdentifier(model), default: 0] += 1
    }

    /// True when no presentation shows `model` any more.
    func hide(_ model: TranscriptModel) -> Bool {
        let id = ObjectIdentifier(model)
        let left = max(0, (shown[id] ?? 1) - 1)
        shown[id] = left == 0 ? nil : left
        return left == 0
    }
}

private struct CompanionSurfaceKey: EnvironmentKey { static let defaultValue: CompanionSurfaceState? = nil }
private struct TranscriptScrollMemoryKey: EnvironmentKey { static let defaultValue: TranscriptScrollMemory? = nil }

extension EnvironmentValues {
    var companionSurface: CompanionSurfaceState? {
        get { self[CompanionSurfaceKey.self] }
        set { self[CompanionSurfaceKey.self] = newValue }
    }
    var transcriptScrollMemory: TranscriptScrollMemory? {
        get { self[TranscriptScrollMemoryKey.self] }
        set { self[TranscriptScrollMemoryKey.self] = newValue }
    }
}

/// The companion's full-size screen (a content-stack destination) opened from the chat list's avatar,
/// the Companions row or a notification: a one-row header, a summary strip of
/// what needs the user and what the crew is doing (expanding to compact lists), and the companion
/// conversation with a dense transcript and single-row composer. Rows open their chat in the main
/// navigation via `open`.
struct CompanionSheet: View {
    let model: CompanionModel
    let browse: BrowseModel
    let voice: CompanionVoice
    let live: LiveVoice
    /// The call bar's state: captions and whether the sheet shows the full Live view.
    let pill: LivePillState
    let open: (BrowseRoute) -> Void
    /// Shows the chat list (all activity).
    let showHome: () -> Void
    let onHosts: () -> Void
    /// Panel, companions browser and conversation, kept across rebuilds of this screen.
    @Bindable var surface: CompanionSurfaceState
    /// Opens a row on the device that owns it (the needs list spans every paired device).
    var openOnDevice: ((HostRoute) -> Void)? = nil
    /// Explicit home host and companion identity requested by the route (prevents wrong-host fallback).
    var targetHostID: String? = nil
    var targetCompanionID: String? = nil
    var roster: UnifiedCompanionRoster? = nil
    var openUnifiedCompanions: (() -> Void)? = nil
    var onSwitchCompanion: ((_ hostID: String, _ companionID: String) -> Void)? = nil
    var onCreatedCompanion: ((_ hostID: String, _ companionID: String?) -> Void)? = nil
    @State private var settings = false
    /// Settings open on the Brain page.
    @State private var settingsBrain = false
    /// Settings open scrolled to the Live voice keys.
    @State private var settingsLive = false
    /// The brain chip's picker, on its own (I3-10).
    @State private var brainPicker = false
    /// The New companion sheet from the header.
    @State private var creating = false
    @State private var scheduled = false
    /// Settings or New companion asked for from there: shown once it has closed.
    @State private var afterCompanions: CompanionsFollowUp?
    @Environment(\.sidebarToggle) private var sidebarToggle
    @Environment(\.companionNavBarHidden) private var navBarHidden
    @Environment(\.adaptive) private var adaptive

    private var effectiveHostID: String? { targetHostID ?? browse.hostID }
    private var effectiveCompanionID: String? {
        if let targetCompanionID { return targetCompanionID }
        if let selected = surface.selectedTarget, selected.hostID == effectiveHostID { return selected.companionID }
        return nil
    }
    private var targetHostRow: HostRow? { effectiveHostID.flatMap { browse.hosts.row($0) } }
    private var targetHostRevoked: Bool {
        guard let hostID = effectiveHostID else { return false }
        if roster?.revokedHosts.contains(hostID) == true { return true }
        return isCompanionHostRevoked(targetHostRow?.view)
    }
    private var targetHostMissing: Bool {
        guard let hostID = targetHostID, !browse.hosts.loading else { return false }
        return browse.hosts.row(hostID) == nil
    }
    private var hostMatches: Bool {
        guard let targetHostID else { return true }
        return browse.hostID == targetHostID
    }
    private var resolvedEntry: CompanionRow? {
        guard !targetHostRevoked, !targetHostMissing else { return nil }
        if let wanted = effectiveCompanionID {
            if hostMatches, let live = model.companions.first(where: { $0.id == wanted }) { return live }
            if let hostID = effectiveHostID, let cached = roster?.find(hostID: hostID, companionID: wanted)?.row { return cached }
            return nil
        }
        return hostMatches ? model.active : nil
    }

    var body: some View {
        framed
            .accessibleSheet(isPresented: $settings) { CompanionSettings(model: model, browse: browse, startAtBrain: settingsBrain, focusLiveVoice: settingsLive) }
            .accessibleSheet(isPresented: $brainPicker) { CompanionBrainSheet(model: model, browse: browse) }
            .accessibleSheet(isPresented: $creating) {
                CompanionCreateSheet(model: model, browse: browse, initialHostID: effectiveHostID, onCreatedHost: onCreatedCompanion)
            }
            .accessibleSheet(isPresented: $scheduled) {
                ScheduledScreen(model: model.schedules, companion: model, browse: browse, openChat: { workspace, thread in
                    scheduled = false
                    // The companion's own chat is already this screen.
                    if let chat = model.conversation, chat.workspace == workspace, chat.thread == thread { return }
                    open(.thread(workspace: workspace, thread: thread))
                })
            }
            .accessibleSheet(isPresented: $surface.companionsOpen, onDismiss: {
                surface.skillRequest = nil
                switch afterCompanions {
                case .settings?: settingsBrain = false; settingsLive = false; settings = true
                case .create?: creating = true
                case nil: break
                }
                afterCompanions = nil
            }) {
                CompanionsTabScreen(model: model, browse: browse, voice: voice, live: live, open: { route in
                    surface.companionsOpen = false
                    open(route)
                }, settings: { afterCompanions = .settings; surface.companionsOpen = false },
                create: { afterCompanions = .create; surface.companionsOpen = false },
                onHosts: { surface.companionsOpen = false; onHosts() }, close: { surface.companionsOpen = false })
                // A sheet has no list column beside it.
                .environment(\.adaptive, AdaptiveContext())
                .environment(\.companionSurface, surface)
            }
            // The header's count of enabled tasks; the Scheduled screen keeps it fresh while open.
            .task(id: browse.hostID) { await model.schedules.refresh() }
            // R2: the crew index and the active companion's panels (live afterwards).
            .task(id: (browse.hostID ?? "") + "/" + (resolvedEntry?.id ?? model.active?.id ?? "")) {
                let id = resolvedEntry?.id ?? model.active?.id
                async let crew: Void = model.loadCrewIndex()
                async let panels: Void = { if let id { await model.loadPanels(id) } }()
                _ = await (crew, panels)
            }
            // The call bar opens the full view or voice settings over this sheet's own sheets.
            .onChange(of: pill.sheetRequest) { _, request in
                guard let request else { return }
                scheduled = false
                creating = false
                if request.voiceSettings { settingsBrain = false; settingsLive = true; settings = true } else { settings = false }
            }
    }

    /// The screen, its bar and styling; `body` adds the sheets. Split so each type-checks quickly.
    private var framed: some View {
        mainBody
            .toolbar { leadingBar }
            .alert("Workspace choice not saved", isPresented: Binding(get: { model.scopeWarning != nil }, set: { if !$0 { model.scopeWarning = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(model.scopeWarning ?? "")
            }
            .task(id: "\(targetHostID ?? "")/\(effectiveCompanionID ?? "")/\(browse.hostID ?? "")/\(model.active?.id ?? "")") {
                guard !targetHostRevoked, !targetHostMissing else { return }
                if let targetHostID, browse.hostID != targetHostID {
                    _ = browse.hosts.select(targetHostID)
                    return
                }
                if let wanted = effectiveCompanionID, model.companions.contains(where: { $0.id == wanted }), model.active?.id != wanted {
                    await model.select(wanted)
                }
            }
            .background(VerdeTheme.background)
            .tint(VerdeTheme.accent)
            .foregroundStyle(VerdeTheme.text)
            .font(VerdeTheme.ui())
    }

    /// Back, the docked sidebar toggle, then the avatar and name; typed apart from `body` to keep its
    /// type-checking quick.
    @ToolbarContentBuilder
    private var leadingBar: some ToolbarContent {
        if !navBarHidden {
            ChatLeadingToolbar(toggle: adaptive.tier.docked ? sidebarToggle : nil, face: barIdentity)
        }
    }

    private var barIdentity: CompanionIdentityButton? {
        resolvedEntry.map { identityButton($0, maxWidth: barIdentityWidth) }
    }

    @ViewBuilder
    private var mainBody: some View {
        if targetHostRevoked || targetHostMissing {
            unavailableHostBody
        } else if let active = resolvedEntry {
            content(active)
        } else if hostMatches, effectiveCompanionID != nil, model.list != nil {
            removedCompanionBody
        } else if hostMatches, effectiveCompanionID == nil, model.needsFirstCompanion {
            firstCompanionBody
        } else {
            loadingCompanionBody
        }
    }

    private var unavailableHostBody: some View {
        let label = targetHostRow?.saved.label ?? effectiveHostID ?? "this device"
        return VStack(spacing: 0) {
            if navBarHidden, let sidebarToggle {
                HStack { SidebarToggleButton(state: sidebarToggle); Spacer() }
                    .padding(.leading, 4).padding(.top, 6)
            }
            VStack(spacing: 12) {
                Text(targetHostRevoked
                     ? "Access to \(label) was revoked. Re-pair to continue."
                     : "\(label) is no longer connected.")
                    .foregroundStyle(VerdeTheme.warning).multilineTextAlignment(.center).textSelection(.enabled)
                Button("Manage devices", action: onHosts).buttonStyle(.borderedProminent)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityIdentifier("companion-host-unavailable")
    }

    private var removedCompanionBody: some View {
        VStack(spacing: 0) {
            if navBarHidden, let sidebarToggle {
                HStack { SidebarToggleButton(state: sidebarToggle); Spacer() }
                    .padding(.leading, 4).padding(.top, 6)
            }
            VStack(spacing: 12) {
                Text("This companion was removed.").foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
                if let openUnifiedCompanions {
                    Button("All companions", action: openUnifiedCompanions).buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var firstCompanionBody: some View {
        // After the v2 reset (or on a new machine) there is no companion yet: meet the first one here.
        VStack(spacing: 0) {
            ZStack(alignment: .leading) {
                if navBarHidden, let sidebarToggle { SidebarToggleButton(state: sidebarToggle).padding(.leading, 4) }
                Text("Meet your companion").font(VerdeTheme.ui(17, bold: true)).accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity)
            }
            .padding(.top, 10)
            CompanionCreateView(model: model, browse: browse, firstRun: true, initialHostID: effectiveHostID, onCreatedHost: onCreatedCompanion)
        }
    }

    private var loadingCompanionBody: some View {
        let hostFatal = hostMatches && (browse.state.fatal || browse.state.row?.fatal == true)
        return VStack(spacing: 0) {
            if navBarHidden, let sidebarToggle {
                HStack { SidebarToggleButton(state: sidebarToggle); Spacer() }
                    .padding(.leading, 4).padding(.top, 6)
            }
            VStack(spacing: 12) {
                if hostFatal {
                    Text("Connection unavailable. Tap Retry to reconnect.")
                        .foregroundStyle(VerdeTheme.warning).multilineTextAlignment(.center).textSelection(.enabled)
                    Button("Retry") {
                        if let id = effectiveHostID { browse.hosts.retry(id) }
                        Task { await browse.refresh(); await model.refresh() }
                    }.buttonStyle(.borderedProminent)
                } else if hostMatches, let notice = model.notice {
                    Text(notice).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
                    Button("Retry") {
                        if let id = effectiveHostID { browse.hosts.retry(id) }
                        Task { await browse.refresh(); await model.refresh() }
                    }.buttonStyle(.bordered)
                } else {
                    ProgressView("Loading your companion…")
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var canAddCompanion: Bool {
        let rows = browse.hosts.rows
        if rows.isEmpty { return model.list?.isFull != true }
        return rows.contains { row in
            guard !isCompanionHostRevoked(row.view) else { return false }
            let view = decodeCompanionView(browse.hosts.session(row.saved.id)?.store.snapshots["companion"])
            return view?.supported != false && view?.list.isFull != true
        }
    }

    private func startCreating() {
        if targetCompanionID == nil { surface.selectedTarget = nil }
        creating = true
    }

    private func selectCompanion(_ otherID: String) {
        surface.flushActiveDraft()
        if let hostID = effectiveHostID {
            surface.selectedTarget = CompanionIdentity(hostID: hostID, companionID: otherID)
        }
        Task { await model.select(otherID) }
    }

    private func switchCompanion(_ nextHostID: String, _ nextCompanionID: String) {
        if let onSwitchCompanion {
            onSwitchCompanion(nextHostID, nextCompanionID)
            return
        }
        surface.flushActiveDraft()
        if !nextHostID.isEmpty, browse.hostID != nextHostID {
            _ = browse.hosts.select(nextHostID)
        }
        surface.selectedTarget = CompanionIdentity(hostID: nextHostID.isEmpty ? effectiveHostID ?? "" : nextHostID, companionID: nextCompanionID)
        Task { await model.select(nextCompanionID) }
    }

    /// The avatar and name, in the navigation bar after Back or, with that bar hidden, in the header row.
    private func identityButton(_ active: CompanionRow, maxWidth: CGFloat? = nil) -> CompanionIdentityButton {
        CompanionIdentityButton(model: model, browse: browse, entry: active,
                                homeHostLabel: browse.hosts.rows.count > 1 ? targetHostRow?.saved.label : nil,
                                currentHostID: effectiveHostID ?? "", currentHostLabel: targetHostRow?.saved.label ?? browse.hostLabel,
                                roster: roster, canAddCompanion: canAddCompanion, maxWidth: maxWidth,
                                newCompanion: startCreating, selectCompanion: selectCompanion, switchCompanion: switchCompanion)
    }

    /// What the bar has left after Back, the sidebar toggle and its margins.
    private var barIdentityWidth: CGFloat? {
        adaptive.contentWidth > 0 ? max(120, adaptive.contentWidth - (adaptive.tier.docked ? 150 : 100)) : nil
    }

    private func content(_ active: CompanionRow) -> some View {
        let target = conversationFor(active)
        let chat = target.flatMap { surface.cachedConversation(hostID: effectiveHostID ?? browse.hostID ?? "", workspace: $0.workspace, thread: $0.thread) }
        return VStack(spacing: 0) {
            CompanionHeader(model: model, browse: browse, live: live, entry: active, hostMatches: hostMatches, canAddCompanion: canAddCompanion,
                            identity: navBarHidden ? identityButton(active) : nil,
                            panel: $surface.panel, showHome: showHome,
                            newCompanion: startCreating, selectCompanion: selectCompanion,
                            showScheduled: { scheduled = true }, allCompanions: openUnifiedCompanions ?? { surface.companionsOpen = true },
                            find: chat.map { model in { model.openFind() } }) {
                settingsBrain = false; settingsLive = false; settings = true
            }
            if active.setupPending {
                CompanionSetupNote(name: active.name).padding(.horizontal, 16).padding(.bottom, 4)
            }
            if let handoff = model.brainSwitchText {
                HStack(spacing: 8) {
                    if model.brainSwitch?.inProgress == true { ProgressView().controlSize(.small) }
                    Text(handoff).font(VerdeTheme.ui(12))
                        .foregroundStyle(model.brainSwitch?.status == "failed" ? VerdeTheme.warning : VerdeTheme.accent)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 4)
                .accessibilityElement(children: .combine)
            }
            if let notice = model.notice {
                Text(notice).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 4)
            }
            // The app-wide Live pill owns Connecting and Cancel; do not duplicate it here.
            if !live.active, live.failure != nil, live.failureNeedsSetup {
                LiveSetupCard(setup: { live.dismissFailure(); settingsBrain = false; settingsLive = true; settings = true },
                              close: { live.dismissFailure() })
                    .padding(.horizontal, 12).padding(.bottom, 6)
            } else if !live.active, let failure = live.failure {
                LiveFailureCard(message: failure, needsSetup: live.failureNeedsSetup,
                                retry: { Task { await live.start() } },
                                setup: { live.dismissFailure(); settingsBrain = false; settingsLive = true; settings = true },
                                close: { live.dismissFailure() })
                    .padding(.horizontal, 12).padding(.bottom, 6)
            }
            CompanionSummary(model: model, open: open, expanded: $surface.panel, openOnDevice: openOnDevice)
            // The pinned block ends in a hairline; the transcript fades below this boundary.
            Divider().overlay(VerdeTheme.border).accessibilityHidden(true)
            // The call bar over the app opens the full view here.
            if live.active && pill.expanded {
                LiveVoiceFullView(live: live, name: active.name) { pill.expanded = false }
            } else {
                conversationArea(active)
                    .environment(pill)
                    .onDisappear { pill.transcriptFrame = nil }
            }
        }
    }

    @ViewBuilder
    private func conversationArea(_ active: CompanionRow) -> some View {
        if let conversation = conversationFor(active) {
            conversationView(active, workspace: conversation.workspace, thread: conversation.thread)
        } else {
            starterView(active)
        }
    }

    private func conversationView(_ active: CompanionRow, workspace: String, thread: String) -> some View {
        let hostPrefix = effectiveHostID ?? browse.hostID ?? ""
        let scopedBrowse = hostPrefix.isEmpty ? browse : browse.pinned(hostPrefix)
        let viewID = "\(hostPrefix)/\(workspace)/\(thread)"
        let extras = companionTranscriptExtras(model: model, row: active, open: open)
        let liveStatus = CompanionLiveStatus(appearance: active.appearance, name: active.name)
        let summary = model.crewSummary(for: workspace, threadID: thread, companionID: active.id, hostID: hostPrefix.isEmpty ? nil : hostPrefix)
        let links = model.resolvedCrewLinks(for: workspace, threadID: thread, companionID: active.id, hostID: hostPrefix.isEmpty ? nil : hostPrefix)
        return CompanionConversation(
            browse: scopedBrowse, voice: voice, name: active.name, workspaceID: workspace,
            threadID: thread, starterKey: CompanionVoice.starterKey(host: hostPrefix, companion: active.id), onHosts: onHosts,
            openBrain: { brainPicker = true }, surface: surface, brainResolved: { model.resolvedBrainName = $0 },
            selectionChanged: { model.saveComposerBrain(active, $0, input: $1) },
            hostID: hostPrefix.isEmpty ? nil : hostPrefix,
            crewSummary: summary,
            crewLinks: links,
            openCrew: open
        )
        .id(viewID)
        // R2: crew pills, crew approval cards and Remembered chips among the messages.
        .environment(\.companionTranscriptExtras, extras)
        .environment(\.companionLiveStatus, liveStatus)
    }

    private func starterView(_ active: CompanionRow) -> some View {
        let hostPrefix = effectiveHostID ?? browse.hostID ?? ""
        let scopedBrowse = hostPrefix.isEmpty ? browse : browse.pinned(hostPrefix)
        return CompanionStarter(busy: model.saving, name: active.name, voice: voice, browse: scopedBrowse,
                                activeThreadID: active.thread_id.isEmpty ? nil : active.thread_id,
                                draftKey: CompanionVoice.starterKey(host: hostPrefix, companion: active.id),
                                ensure: { await model.chat(of: active.id, host: hostPrefix) != nil })
    }

    private func conversationFor(_ entry: CompanionRow) -> (workspace: String, thread: String)? {
        guard !entry.thread_id.isEmpty, let ws = model.workspace(of: entry) else { return nil }
        return (ws, entry.thread_id)
    }
}

func summaryColor(_ tone: SummaryTone) -> Color {
    switch tone {
    case .attention: return VerdeTheme.warning
    case .busy: return VerdeTheme.accent
    case .failure: return VerdeTheme.danger
    case .quiet: return VerdeTheme.subtle
    }
}

/// Dropdown popover listing every companion across paired hosts plus "Add new companion".
struct CompanionSwitcherPopover: View {
    let items: [CompanionSwitcherItem]
    let canAdd: Bool
    let onSelect: (CompanionSwitcherItem) -> Void
    let onAddNew: () -> Void
    var onSettings: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(items) { item in
                        Button {
                            onSelect(item)
                        } label: {
                            HStack(spacing: 10) {
                                CompanionAvatar(entry: item.row, state: item.avatarState, width: 26, badges: false, decorative: true)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.row.name + (item.row.lead ? " ★" : ""))
                                        .font(VerdeTheme.ui(15, bold: item.isCurrent))
                                        .foregroundStyle(VerdeTheme.text)
                                        .lineLimit(1)
                                    if !item.subtitle.isEmpty {
                                        Text(item.subtitle)
                                            .font(VerdeTheme.ui(12))
                                            .foregroundStyle(VerdeTheme.muted)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 8)
                                if item.isCurrent {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(VerdeTheme.accent)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .frame(minHeight: 48, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("companion-switcher-item-\(item.hostID)-\(item.companionID)")
                        .accessibilityLabel(switcherRowAccessibilityLabel(item))
                        .accessibilityAddTraits(item.isCurrent ? .isSelected : [])
                    }
                }
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: items.count <= 6)
            Divider().overlay(VerdeTheme.border)
            if let onSettings {
                Button(action: onSettings) {
                    HStack(spacing: 10) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 26)
                        Text("Companion settings")
                            .font(VerdeTheme.ui(15))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(VerdeTheme.text)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 48, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("companion-switcher-settings")
            }
            Button(action: onAddNew) {
                HStack(spacing: 10) {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 26)
                    Text("Add new companion")
                        .font(VerdeTheme.ui(15, bold: true))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(canAdd ? VerdeTheme.accent : VerdeTheme.muted)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(minHeight: 48, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canAdd)
            .accessibilityIdentifier("companion-switcher-add")
        }
        .frame(minWidth: 230, idealWidth: 260)
        .background(VerdeTheme.panel)
        .accessibilityIdentifier("companion-switcher-menu")
    }

    private func switcherRowAccessibilityLabel(_ item: CompanionSwitcherItem) -> String {
        var parts = [item.row.name]
        if !item.subtitle.isEmpty { parts.append(item.subtitle) }
        if item.isCurrent { parts.append("Current") }
        return parts.joined(separator: ", ")
    }
}

/// The status in the companion's header row, also read out with its name.
@MainActor private func companionHeaderSuffix(_ model: CompanionModel) -> (text: String, tone: SummaryTone) {
    let presence = model.presence
    let running = model.runningCount
    let working = (presence.state == .working || presence.state == .thinking) && running == 0
    return companionStatusSuffix(needsYou: model.badgeCount, crewRunning: running, working: working,
                                 failed: presence.failure, connected: presence.connected, failedChats: model.failedCount)
}

/// The companion's avatar and name, opening the switcher. It sits in the navigation bar right after
/// Back, its face where a chat's bar has the companion, or in the header row when that bar is hidden.
struct CompanionIdentityButton: View {
    let model: CompanionModel
    let browse: BrowseModel
    let entry: CompanionRow
    var homeHostLabel: String? = nil
    var currentHostID: String = ""
    var currentHostLabel: String? = nil
    var roster: UnifiedCompanionRoster? = nil
    var canAddCompanion: Bool = true
    /// Keeps a long name inside the bar; nil lets the row around it decide.
    var maxWidth: CGFloat? = nil
    let newCompanion: () -> Void
    let selectCompanion: (String) -> Void
    var switchCompanion: ((_ hostID: String, _ companionID: String) -> Void)? = nil
    @State private var switcherOpen = false

    var body: some View {
        let presence = model.presence
        let online = browse.state.host?.phase == "ready" && browse.state.networkAvailable
        let status = companionHeaderSuffix(model).text
        let crewRing: CompanionAvatarRing = online
            ? model.crewSummary(for: entry.id, hostID: currentHostID.isEmpty ? nil : currentHostID).avatar_ring
            : .none
        Button {
            switcherOpen = true
        } label: {
            HStack(spacing: 4) {
                CompanionBarFace(entry: entry, state: presence.state, ring: crewRing)
                    .frame(width: CompanionBarFace.slot, height: CompanionBarFace.slot)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(entry.name + (entry.lead ? " ★" : "")).font(VerdeTheme.ui(16, bold: true))
                            .foregroundStyle(VerdeTheme.text)
                            .lineLimit(1).minimumScaleFactor(0.7).layoutPriority(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(VerdeTheme.muted)
                            .accessibilityHidden(true)
                    }
                    if let homeHostLabel, !homeHostLabel.isEmpty {
                        Text(homeHostLabel).font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.muted).lineLimit(1)
                            .accessibilityIdentifier("companion-home-host")
                    }
                }
            }
            .frame(maxWidth: maxWidth, alignment: .leading)
            .frame(minHeight: CompanionBarFace.slot)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(homeHostLabel.map { "\(entry.name), \($0), \(status)" } ?? "\(entry.name), \(status)")
        .accessibilityHint("Switch companion or add a new one.")
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("companion-switcher-trigger")
        .popover(isPresented: $switcherOpen, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
            CompanionSwitcherPopover(
                items: buildCompanionSwitcherItems(
                    roster: roster,
                    currentHostID: currentHostID,
                    currentEntry: entry,
                    currentHostLabel: currentHostLabel ?? homeHostLabel,
                    fallbackCompanions: model.companions,
                    currentAvailable: online
                ),
                canAdd: canAddCompanion,
                onSelect: { item in
                    switcherOpen = false
                    guard !item.isCurrent else { return }
                    if let switchCompanion {
                        switchCompanion(item.hostID, item.companionID)
                    } else {
                        selectCompanion(item.companionID)
                    }
                },
                onAddNew: {
                    switcherOpen = false
                    newCompanion()
                }
            )
            .presentationCompactAdaptation(.popover)
        }
    }
}

/// The header row: status suffix, scheduled tasks, Live pill and a menu; with the navigation bar hidden
/// also the sidebar toggle and the avatar + name.
private struct CompanionHeader: View {
    let model: CompanionModel
    let browse: BrowseModel
    let live: LiveVoice
    let entry: CompanionRow
    /// False while the phone switches computers: the old one's companion can have the same id.
    let hostMatches: Bool
    /// Some paired computer has room for another companion.
    let canAddCompanion: Bool
    /// The avatar and name; nil while the navigation bar above holds them, right after Back.
    var identity: CompanionIdentityButton? = nil
    @Binding var panel: CompanionPanel?
    let showHome: () -> Void
    let newCompanion: () -> Void
    var selectCompanion: ((String) -> Void)? = nil
    let showScheduled: () -> Void
    var allCompanions: (() -> Void)? = nil
    var find: (() -> Void)? = nil
    let openSettings: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.sidebarToggle) private var sidebarToggle
    @Environment(\.companionNavBarHidden) private var navBarHidden
    @Environment(\.companionEntry) private var shortcuts
    @Environment(\.adaptive) private var adaptive

    /// Give the status its own line at accessibility sizes, before it can truncate beside controls.
    private var nameLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
    }

    var body: some View {
        let presence = model.presence
        // Counts match the strip's capsules (needs list, machine-wide activity), so every count
        // in the header has a panel to open.
        // One "needs you" count everywhere (C8), the same as the bubble's badge.
        let needs = model.badgeCount
        let running = model.runningCount
        let working = (presence.state == .working || presence.state == .thinking) && running == 0
        let connected = presence.connected
        let online = browse.state.host?.phase == "ready" && browse.state.networkAvailable
        let liveState = companionLiveButtonState(phase: live.phase, liveSupported: live.supported, online: online, isActive: hostMatches && model.active?.id == entry.id)
        let suffix = companionHeaderSuffix(model)
        let target = companionHeaderPanel(needsYou: needs, running: running, working: working,
                                          failed: presence.failure, connected: connected, failedChats: model.failedCount)
        let companions = model.companions
        let separator = identity == nil || dynamicTypeSize.isAccessibilitySize ? "" : " · "
        let showHeaderToggle = navBarHidden && sidebarToggle != nil
        HStack(spacing: 8) {
            if showHeaderToggle, let sidebarToggle { SidebarToggleButton(state: sidebarToggle) }
            nameLayout {
                if let identity { identity }
                if let target {
                    let isOpen = panel == target
                    Button {
                        withAnimation(AppearanceSettings.shared.reducedMotion ? nil : .easeOut(duration: 0.15)) { panel = isOpen ? nil : target }
                    } label: {
                        HStack(spacing: 3) {
                            Text(separator + suffix.text)
                                .font(VerdeTheme.ui(12)).foregroundStyle(summaryColor(suffix.tone))
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                                .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.6)
                                .multilineTextAlignment(.leading)
                            Image(systemName: isOpen ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold))
                                .foregroundStyle(VerdeTheme.subtle)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(suffix.text)
                    .accessibilityHint(isOpen ? "Hides the list." : "Shows the list.")
                    .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
                    .accessibilityIdentifier("companion-header-status")
                } else {
                    Text(separator + suffix.text)
                        .font(VerdeTheme.ui(12)).foregroundStyle(summaryColor(suffix.tone))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.6)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let find { ChatFindButton(open: find) }
            if !adaptive.slotVisible, !live.active, let shortcuts, let favorite = shortcuts.favorite,
               favorite.hostID != browse.hostID || favorite.row.id != entry.id {
                CompanionShortcutButton(entry: shortcuts, target: favorite)
            } else if model.schedules.supported {
                let scheduledCount = model.schedules.enabledCount
                Button(action: showScheduled) {
                    HStack(spacing: 2) {
                        Image(systemName: "clock").font(.system(size: 16, weight: .semibold))
                        if scheduledCount > 0 {
                            Text("\(scheduledCount)").font(VerdeTheme.ui(12, bold: true)).monospacedDigit()
                        }
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(scheduledCount > 0 ? "Scheduled tasks, \(scheduledCount) on" : "Scheduled tasks")
                .accessibilityHint("Shows prompts \(entry.name) runs later or on repeat.")
                .accessibilityIdentifier("companion-scheduled")
            }
            CompanionLiveButton(state: liveState, companionName: entry.name, hostLabel: browse.hostLabel) {
                live.toggle(companionID: entry.id)
            }
            Menu {
                Button(action: newCompanion) { Label("New companion", systemImage: "plus") }
                    .disabled(!canAddCompanion)
                    .accessibilityIdentifier("companion-new-companion")
                Button(action: showScheduled) { Label("Scheduled tasks…", systemImage: "clock") }
                Button(action: showHome) { Label("All activity", systemImage: "list.bullet.rectangle") }
                if companions.count > 1 {
                    Menu {
                        ForEach(companions) { other in
                            Button {
                                if let selectCompanion { selectCompanion(other.id) }
                                else { Task { await model.select(other.id) } }
                            } label: {
                                if other.id == entry.id { Label(other.name, systemImage: "checkmark") } else { Text(other.name) }
                            }
                        }
                    } label: { Label("Switch companion", systemImage: "person.2") }
                    .disabled(model.saving)
                }
                Button(action: openSettings) { Label("Settings", systemImage: "slider.horizontal.3") }
                if let allCompanions {
                    // Each companion's own screen: Chat · Needs you · More (Activity, Routines,
                    // Memory, Rules, Crew).
                    Button(action: allCompanions) { Label("Companions…", systemImage: "person.2.crop.square.stack") }
                        .accessibilityIdentifier("companion-all")
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Companion options")
            .accessibilityIdentifier("companion-settings")
        }
        .padding(.leading, showHeaderToggle ? 4 : 14).padding(.trailing, 4).padding(.top, identity == nil ? 0 : 10)
        .frame(minHeight: 44)
    }
}

/// Two capsules ("3 need you", "2 running · 1 done"), each expanding to a compact list. The
/// activity capsule lists the companion's crew plus every other chat running on the machine.
private struct CompanionSummary: View {
    let model: CompanionModel
    let open: (BrowseRoute) -> Void
    @Binding var expanded: CompanionPanel?
    var openOnDevice: ((HostRoute) -> Void)? = nil

    @Environment(\.openQuestionDetails) private var openQuestionDetails

    /// The needs list: every paired device's rows, tagged "workspace · Device", or the main
    /// device's own with one device.
    private func needsRows() -> [SummaryRow] {
        if let across = model.needsAcrossDevices, openOnDevice != nil {
            return across.filter { $0.questions.isEmpty || $0.thread.status == "waiting_approval" }.map { entry in
                SummaryRow(id: entry.host + "/" + entry.thread.workspace_id + "/" + entry.thread.thread_id, color: VerdeTheme.warning,
                           title: entry.thread.title.isEmpty ? "Untitled chat" : entry.thread.title,
                           detail: chatPlaceLabel(workspace: entry.workspaceLabel, device: entry.deviceLabel) ?? entry.deviceLabel,
                           label: entry.offline ? "Needs you, offline" : "Needs you",
                           route: .thread(workspace: entry.thread.workspace_id, thread: entry.thread.thread_id), host: entry.host)
            }
        }
        return model.needsYou.map { item in
            SummaryRow(id: item.id, color: VerdeTheme.warning, title: item.title,
                       detail: item.workspaceLabel ?? item.reason, label: item.reason,
                       route: .thread(workspace: item.workspaceID, thread: item.threadID))
        }
    }

    var body: some View {
        let needs = needsRows()
        let activity = model.activity
        let needsText = needsSummary(model.badgeCount)
        let failed = model.failedChats
        let failedText = failedSummary(failed.count)
        let activityText = activitySummary(activity)
        Group {
            if needsText != nil || failedText != nil || activityText != nil {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        if let needsText {
                            capsule(.needs, icon: "exclamationmark.triangle.fill", text: needsText, color: VerdeTheme.warning)
                        }
                        // B1: unseen failures get their own red pill beside "needs you".
                        if let failedText {
                            capsule(.failed, icon: "xmark.octagon.fill", text: failedText, color: VerdeTheme.danger)
                        }
                        if let activityText {
                            capsule(.activity, icon: "circle.fill", text: activityText,
                                    color: activity.contains { $0.attention == .running } ? VerdeTheme.accent : VerdeTheme.subtle)
                        }
                        Spacer(minLength: 0)
                    }
                    if expanded == .needs && needsText != nil {
                        list(needs, includeQuestions: true)
                    } else if expanded == .failed && !failed.isEmpty {
                        list(failed.map { item in
                            SummaryRow(id: item.id, color: VerdeTheme.danger, title: item.title,
                                       detail: item.workspaceLabel ?? item.reason, label: item.reason,
                                       route: .thread(workspace: item.workspaceID, thread: item.threadID))
                        })
                    } else if expanded == .activity && !activity.isEmpty {
                        let labels = Dictionary((model.browse.state.workspaces?.items ?? []).map { ($0.workspace_id, $0.label) },
                                                uniquingKeysWith: { a, _ in a })
                        list(activity.map { item in
                            SummaryRow(id: item.id, color: crewColor(item.attention), title: item.title,
                                       detail: item.host?.placeLabel ?? labels[item.workspaceID] ?? item.attention.label, label: item.attention.label,
                                       route: .thread(workspace: item.workspaceID, thread: item.threadID))
                        })
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 6)
            }
        }
        // Outside the `if` so a panel whose capsule vanished closes even while the strip is gone.
        .onChange(of: needsText == nil) { _, hidden in if hidden && expanded == .needs { expanded = nil } }
        .onChange(of: failedText == nil) { _, hidden in if hidden && expanded == .failed { expanded = nil } }
        .onChange(of: activityText == nil) { _, hidden in if hidden && expanded == .activity { expanded = nil } }
    }

    private func capsule(_ section: CompanionPanel, icon: String, text: String, color: Color) -> some View {
        let isOpen = expanded == section
        return Button {
            withAnimation(AppearanceSettings.shared.reducedMotion ? nil : .easeOut(duration: 0.15)) { expanded = isOpen ? nil : section }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: section == .activity ? 7 : 10)).foregroundStyle(color)
                Text(text).font(VerdeTheme.ui(12, bold: true)).lineLimit(1)
                Image(systemName: isOpen ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(VerdeTheme.subtle)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(color.opacity(0.14), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(text)
        .accessibilityHint(isOpen ? "Hides the list." : "Shows the list.")
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
    }

    /// About four rows tall, then scrolls.
    private func list(_ rows: [SummaryRow], includeQuestions: Bool = false) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if includeQuestions {
                    ForEach(model.browse.hosts.rows, id: \.saved.id) { host in
                        if let session = model.browse.hosts.session(host.saved.id),
                           model.browse.pinnedHost == nil || model.browse.pinnedHost == host.saved.id {
                            ForEach(session.questions.cards) { card in
                                QuestionCardView(card: card, session: session, feed: session.questions, source: host.saved.label) {
                                    openQuestionDetails(host.saved.id, card)
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
                ForEach(rows) { row in
                    Button {
                        if let host = row.host, let openOnDevice { openOnDevice(HostRoute(host: host, route: row.route)) } else { open(row.route) }
                    } label: {
                        HStack(spacing: 8) {
                            Circle().fill(row.color).frame(width: 6, height: 6)
                            Text(row.title).font(VerdeTheme.ui(14)).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 6)
                            Text(row.detail).font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.subtle).lineLimit(1)
                                .layoutPriority(-1)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(row.title), \(row.label)\(row.detail == row.label ? "" : ", " + row.detail)")
                    .accessibilityHint("Opens this chat.")
                }
            }
        }
        .frame(maxHeight: includeQuestions ? 300 : 180)
        .scrollBounceBehavior(.basedOnSize)
    }
}

private struct SummaryRow: Identifiable {
    let id: String
    let color: Color
    let title: String
    let detail: String
    let label: String
    let route: BrowseRoute
    /// The owning device when the row comes from another device's list.
    var host: String? = nil
}

func crewColor(_ attention: CrewAttention) -> Color {
    switch attention {
    case .approval, .blocked: return VerdeTheme.warning
    case .failed: return VerdeTheme.danger
    case .running: return VerdeTheme.accent
    case .done, .idle: return VerdeTheme.subtle
    }
}

private struct SuggestionList: View {
    let enabled: Bool
    let pick: (String) -> Void
    var body: some View {
        VStack(spacing: 6) {
            ForEach(companionSuggestions, id: \.self) { suggestion in
                Button { pick(suggestion) } label: {
                    Text(suggestion).font(VerdeTheme.ui(14)).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.horizontal, 12)
                        .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
            }
        }
    }
}

/// Before the companion's chat exists: suggestions and the same single-row composer shape.
/// Sending waits for the chat in the companion's home workspace, which then takes the message. Until
/// then typed and spoken words stay in `voice.starters`, also while this screen is closed.
struct CompanionStarter: View {
    let busy: Bool
    let name: String
    let voice: CompanionVoice
    var browse: BrowseModel? = nil
    var activeThreadID: String? = nil
    /// This companion's draft in `voice.starters`.
    let draftKey: String
    /// True once this companion has a chat to send to.
    let ensure: @MainActor () async -> Bool
    @Environment(\.companionEntry) private var companionEntry
    @State private var draftMentions: [MentionDraftChip] = []
    @State private var draftMentionSubtitles: [String] = []

    private var text: String {
        get { voice.starters[draftKey]?.text ?? "" }
        nonmutating set { voice.starters[draftKey, default: StarterDraft()].text = newValue }
    }
    private var sending: Bool { voice.starters[draftKey]?.prompt != nil }

    private func send(_ prompt: String, spoken: Bool = false) {
        Task {
            await voice.sendStarter(draftKey, prompt: prompt, spoken: spoken, ensure: ensure)
            // Something said while that was refused joins the draft.
            takeHeld()
        }
    }

    /// Words from this screen's mic, or handed over by the bubble.
    private func takeHeld() {
        if let words = voice.takeHeld(into: draftKey) { send(words, spoken: true) }
    }

    private var mentionToken: ComposerToken? {
        guard !voice.listening else { return nil }
        return detectMentionTrigger(text, caretUTF16: (text as NSString).length)
    }

    private var mentionItems: [ComposerSuggestion] {
        guard let browse, let token = mentionToken else { return [] }
        let ranked = ComposerMentions.search(
            query: token.query,
            browse: browse,
            workspaceID: companionsWorkspaceID,
            threadID: activeThreadID,
            files: [],
            roster: companionEntry?.roster
        )
        return mentionSuggestions(from: ranked)
    }

    private var canSendStarter: Bool {
        !busy && !sending && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draftMentions.isEmpty)
    }

    private func acceptStarterMention(_ suggestion: ComposerSuggestion, token: ComposerToken) {
        if let ranked = suggestion.mentionItem, let ref = ComposerMentions.ref(from: ranked) {
            let placeholder = ranked.placeholder.isEmpty ? ("@" + ranked.title) : ranked.placeholder
            let replacement = placeholder + " "
            text = (text as NSString).replacingCharacters(in: token.range, with: replacement)
            draftMentions.append(MentionDraftChip(placeholder: placeholder, ref: ref))
            draftMentionSubtitles.append(ranked.subtitle)
        } else {
            let replacement = "@" + suggestion.value.trimmingCharacters(in: CharacterSet(charactersIn: "@")) + " "
            text = (text as NSString).replacingCharacters(in: token.range, with: replacement)
        }
    }

    private func removeStarterMention(at index: Int) {
        guard draftMentions.indices.contains(index) else { return }
        draftMentions.remove(at: index)
        if draftMentionSubtitles.indices.contains(index) { draftMentionSubtitles.remove(at: index) }
    }

    private func starterSubtitle(at index: Int) -> String? {
        if draftMentionSubtitles.indices.contains(index), !draftMentionSubtitles[index].isEmpty {
            return draftMentionSubtitles[index]
        }
        guard draftMentions.indices.contains(index) else { return nil }
        let host = draftMentions[index].ref.host
        return host?.isEmpty == false ? host : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Ask \(name) to run or check anything across your workspaces.")
                        .font(VerdeTheme.ui(14)).foregroundStyle(VerdeTheme.muted)
                    // A suggestion is a whole message; it never replaces one the user started.
                    SuggestionList(enabled: !busy && text.isEmpty) { send($0) }
                }.padding(14)
            }
            .liveTranscriptAnchor()
            if let notice = voice.notice, !voice.listening {
                Text(notice).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.warning)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14)
            }
            VStack(spacing: 4) {
                if let token = mentionToken {
                    let items = mentionItems
                    if !items.isEmpty {
                        ComposerSuggestionList(items: items, files: true, maximumHeight: 180) { suggestion in
                            acceptStarterMention(suggestion, token: token)
                        }
                    }
                }
                if !draftMentions.isEmpty {
                    DraftMentionChipsStrip(
                        chips: draftMentions,
                        subtitleForIndex: starterSubtitle(at:),
                        disabled: busy || sending,
                        remove: removeStarterMention(at:)
                    )
                }
                Group {
                    if voice.listening {
                        HStack(spacing: 8) {
                            LevelMeter(level: voice.level)
                            Text(voice.partial.isEmpty ? "Listening…" : voice.partial).font(VerdeTheme.ui(15)).lineLimit(6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        TextField("Message \(name)…", text: Binding(get: { text }, set: { text = $0 }), axis: .vertical)
                            .disabled(sending)
                            .lineLimit(1...6)
                            .font(VerdeTheme.ui(15))
                            .accessibilityIdentifier("companion-starter-input")
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 18))
                HStack(spacing: 2) {
                    Spacer(minLength: 4)
                    CompanionMicButton(voice: voice, name: name) { voice.hold($0); takeHeld() }.disabled(busy || sending)
                    Button {
                        let expanded = ComposerMentions.expand(draft: text, chips: draftMentions)
                        let prompt = expanded.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !prompt.isEmpty else { return }
                        send(prompt)
                    } label: {
                        Group {
                            if busy || sending { ProgressView() }
                            else {
                                Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(VerdeTheme.background)
                                    .frame(width: 32, height: 32).background(VerdeTheme.accent, in: Circle())
                            }
                        }
                        .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSendStarter)
                    .accessibilityLabel("Send")
                }
            }
            .padding(.horizontal, 8).padding(.top, 6).padding(.bottom, 2)
            .background(VerdeTheme.panel)
            .overlay(alignment: .top) { Divider().overlay(VerdeTheme.border) }
        }
        .onChange(of: voice.pendingPrompt, initial: true) { _, _ in takeHeld() }
    }
}

/// The companion's chat: the regular transcript (dense) and the single-row composer with the mic.
struct CompanionConversation: View {
    let browse: BrowseModel
    let voice: CompanionVoice
    let name: String
    let workspaceID: String
    let threadID: String
    /// This companion's first message in `voice.starters`, from before the chat existed.
    let starterKey: String
    let onHosts: () -> Void
    /// The composer's brain label opens Settings → Brain.
    let openBrain: () -> Void
    /// Keeps the model (and the unsaved draft) and the reading position across rebuilds of the screen.
    var surface: CompanionSurfaceState? = nil
    /// Reports the brain's resolved name so settings and Conversations use the same one.
    var brainResolved: (String?) -> Void = { _ in }
    /// R3: the composer's model, effort or speed changed; the companion's brain follows.
    var selectionChanged: (ChatSelection, ComposerModel) -> Void = { _, _ in }
    /// Explicit home host so cached companion TranscriptModels stay pinned across host switches.
    var hostID: String? = nil
    /// Active crew summary & links for the crew strip above the composer (from `client_core`, zero polling).
    var crewSummary: CompanionCrewSummary = CompanionCrewSummary()
    var crewLinks: [CrewLink] = []
    /// Opens a crew chat from the crew strip.
    var openCrew: ((BrowseRoute) -> Void)? = nil
    @State private var model: TranscriptModel?
    @AppStorage(CompanionVoiceStore.readAloudKey) private var readAloud = ""

    private var activeModel: TranscriptModel? {
        if let model, !model.closed { return model }
        let resolvedHost = hostID ?? browse.hostID ?? ""
        return surface?.cachedConversation(hostID: resolvedHost, workspace: workspaceID, thread: threadID)
    }

    var body: some View {
        let _ = RenderProbe.hit("CompanionConversation")
        let crewAccessory: AnyView? = (shouldShowCompanionCrewStrip(crewSummary) && openCrew != nil)
            ? AnyView(CompanionCrewBar(summary: crewSummary, links: crewLinks) { link in
                guard !link.local_thread_id.isEmpty else { return }
                let targetWorkspace = link.workspace_id.isEmpty ? workspaceID : link.workspace_id
                openCrew?(.thread(workspace: targetWorkspace, thread: link.local_thread_id))
            })
            : nil
        VStack(spacing: 0) {
            if let model = activeModel {
                TranscriptBody(model: model, browse: browse, onHosts: onHosts, accessory: crewAccessory, compactComposer: composer(model))
                    .environment(\.compactChat, true)
                    .environment(\.companionSpeaker, name)
                    .environment(\.transcriptScrollMemory, surface?.scroll)
                    .overlay(alignment: .top) {
                        if let thread = model.thread, thread.rows.isEmpty, !thread.page.loading, thread.error == nil {
                            SuggestionList(enabled: true) { model.input.ask($0) }.padding(14)
                        }
                    }
                    // Reads new replies aloud per the read-aloud setting, sentence by sentence.
                    .onChange(of: readKey(model), initial: true) { _, _ in
                        voice.observe(rows: model.thread?.rows ?? [], turnActive: model.state.turn != nil,
                                      policy: effectiveReadAloud(stored: readAloud, voiceOverRunning: UIAccessibility.isVoiceOverRunning))
                    }
                    .onChange(of: voice.starters[starterKey], initial: true) { _, _ in takeStarter() }
                    .onChange(of: voice.pendingPrompt, initial: true) { _, _ in takeVoicePrompt() }
            } else {
                Spacer()
            }
        }
        .onAppear {
            if model == nil || model?.closed == true {
                if let surface {
                    model = surface.conversation(browse: browse, hostID: hostID, workspace: workspaceID, thread: threadID)
                } else {
                    let scoped = (hostID ?? browse.hostID).map { browse.pinned($0) } ?? browse
                    let next = TranscriptModel(browse: scoped, workspaceID: workspaceID, threadID: threadID)
                    model = next
                    next.start()
                }
            }
            if let model { surface?.show(model) }
            model?.setVisible(true)
            takeStarter()
            takeVoicePrompt()
            takeSharedDraft()
        }
        // Shared into while this conversation is already on screen.
        .onReceive(NotificationCenter.default.publisher(for: .verdeChatHandoff)) { _ in takeSharedDraft() }
        .onDisappear {
            // A rebuilt screen shares the model (and may appear first): only the last one to go hides it.
            if let model, let surface, !surface.hide(model) { return }
            model?.setVisible(false)
            // Leaving the companion stops listening and speaking (what was heard so far stays as a
            // draft, never sent by itself); a mic notice ("No microphone
            // is available.") goes with the screen (I6-4).
            if let heard = voice.interrupt() { model?.input.ask(heard, send: false) }
            voice.leave()
            voice.notice = nil
        }
        .onChange(of: model.flatMap(brainName), initial: true) { _, name in brainResolved(name) }
        // R3: a change made in the composer persists to the companion (not the first read).
        .onChange(of: model.flatMap(selectionKey)) { old, new in
            // A harness change is a brain switch (Settings › Brain), never a quiet model save.
            guard let old, let new, old.components(separatedBy: "|").first == new.components(separatedBy: "|").first,
                  let input = model?.input, let selection = input.displayedSelection else { return }
            selectionChanged(selection, input)
        }
        // The next message (typed or spoken) retires an old mic notice.
        .onChange(of: model?.thread?.rows.last?.id) { _, _ in if !voice.listening { voice.notice = nil } }
    }

    /// The live transcript replaces the field while listening; the mic sits next to send.
    private func composer(_ model: TranscriptModel) -> CompactComposer {
        CompactComposer(placeholder: "Message \(name)…",
                        transcript: voice.listening ? voice.partial : nil,
                        level: voice.level,
                        notice: voice.listening ? nil : voice.notice,
                        trailing: AnyView(CompanionMicButton(voice: voice, name: name) { sendVoice($0, model) }))
    }

    /// The composer's model, effort and speed, to notice changes. A picked Default effort ("") isn't the
    /// same as none picked (nil): both show Auto, but only the pick is saved.
    private func selectionKey(_ model: TranscriptModel) -> String? {
        guard let selection = model.input.displayedSelection else { return nil }
        return [selection.provider ?? "", selection.model ?? "", selection.effort.map { "picked " + $0 } ?? "", selection.speed ?? ""].joined(separator: "|")
    }

    private func brainName(_ model: TranscriptModel) -> String? {
        guard let view = model.input.view else { return nil }
        let selection = model.input.displayedSelection
        return companionBrainName(provider: selection?.provider ?? model.thread?.thread.provider ?? "", models: view.catalogs.models,
                                  model: selection?.model, defaultLabel: view.catalogs.default_model_label)
    }

    /// The share sheet added to this chat's unsent draft: say so.
    private func takeSharedDraft() {
        guard let model, SharedDraftHandoff.take(host: hostID ?? browse.hostID, workspace: workspaceID, thread: threadID) else { return }
        model.input.notice = ComposerModel.addedToDraft
    }

    /// The first message from before this chat existed: sent if the user had asked to, else a draft.
    private func takeStarter() {
        guard let model, let first = voice.starters.removeValue(forKey: starterKey) else { return }
        if let prompt = first.prompt {
            if first.spoken { sendVoice(prompt, model) } else { model.input.ask(prompt) }
        } else if !first.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            model.input.ask(first.text, send: false)
        }
    }

    /// A transcript handed over from the bubble goes out as a voice turn.
    private func takeVoicePrompt() {
        guard let model, let prompt = voice.pendingPrompt else { return }
        voice.pendingPrompt = nil
        sendVoice(prompt, model)
    }

    private func sendVoice(_ text: String, _ model: TranscriptModel) {
        voice.noteVoiceSend()
        model.input.ask(text, voice: true)
    }

    private func readKey(_ model: TranscriptModel) -> String {
        let last = model.thread?.rows.last { $0.role == "assistant" && $0.kind == "message" }
        return (last?.id ?? "") + "#" + String(last?.body.utf16.count ?? 0) + "#" + String(model.state.turn != nil)
    }
}

// MARK: - Settings

enum CompanionSettingsPage: Hashable { case brain }

/// Scroll target of the Live voice section in Companion settings.
let liveVoiceAnchor = "companion-live-voice"

struct CompanionSettings: View {
    let model: CompanionModel
    let browse: BrowseModel
    /// Opens straight on Brain (from the sheet composer's brain label).
    var startAtBrain = false
    /// Opens scrolled to the Live voice keys, which flash briefly (from a Live error's repair).
    var focusLiveVoice = false
    @State private var liveHighlight = false
    @State private var liveRevealed = false
    @Environment(\.dismiss) private var dismiss
    @State private var path: [CompanionSettingsPage]
    @State private var editingID = ""
    @State private var name = ""
    @State private var appearance = CompanionAppearance()
    @State private var autonomy = CompanionAutonomy.steady
    @State private var scope = CompanionScope.all
    @State private var scopeIDs = Set<String>()
    @State private var orders = ""
    /// R2: "may create routines freely".
    @State private var routinesFreely = false
    @State private var error: String?
    @State private var appearanceSheet = false
    @State private var creating = false
    @State private var deleting: CompanionRow?
    @AppStorage(CompanionLookPrefs.matchThemeKey) private var matchTheme = true

    init(model: CompanionModel, browse: BrowseModel, startAtBrain: Bool = false, focusLiveVoice: Bool = false) {
        self.model = model
        self.browse = browse
        self.startAtBrain = startAtBrain
        self.focusLiveVoice = focusLiveVoice
        // Open on Brain from the first frame. Pushing it from `onAppear` was dropped on first show
        // and re-pushed every time the root reappeared, so Back from Brain did nothing.
        _path = State(initialValue: startAtBrain ? [.brain] : [])
    }

    /// The pending edits for the companion being edited, as a field-level patch.
    private var patch: CompanionPatch {
        guard let active = model.active, active.id == editingID else { return CompanionPatch() }
        var out = CompanionPatch()
        let cleaned = cleanCompanionName(name)
        if !cleaned.isEmpty && cleaned != active.name { out.name = cleaned }
        if appearance.look != active.look || (appearance.look == .cubby && appearance.shape != active.shape) || appearance.color != active.color {
            out.setAppearance(appearance)
        }
        if autonomy != active.autonomy { out.autonomy = autonomy }
        if scope != active.scope || (scope == .selected && scopeIDs != Set(active.scope_workspace_ids)) {
            out.scope = scope
            out.scope_workspace_ids = scope == .selected ? scopeIDs.sorted() : []
        }
        if orders != active.orders { out.orders = orders }
        if routinesFreely != active.routines_freely { out.routines_freely = routinesFreely }
        return out
    }

    /// Workspaces a companion can be scoped to (not the Companions workspace itself).
    private var scopeWorkspaces: [Workspace] {
        let own = Set(model.companions.compactMap { model.workspace(of: $0) })
        return (browse.state.workspaces?.items ?? []).filter { !own.contains($0.workspace_id) }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { proxy in settingsForm.task { await revealLiveVoice(proxy) } }
            .scrollContentBackground(.hidden)
            .background(VerdeTheme.background)
            .navigationTitle("Companion")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { BarButton("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                ToolbarItem(placement: .confirmationAction) {
                    BarButton("Done", bold: true) { Task { if await save() { dismiss() } } }
                        .disabled(model.saving || (scope == .selected && scopeIDs.isEmpty))
                }
            }
            .navigationDestination(for: CompanionSettingsPage.self) { page in
                switch page {
                case .brain: CompanionBrainScreen(model: model, browse: browse)
                }
            }
            .onAppear { load() }
            .onChange(of: model.active?.id) { _, _ in load() }
            .onChange(of: name) { _, value in let clipped = utf8Prefix(value, CompanionRow.nameLimit); if clipped != value { name = clipped } }
            .onChange(of: orders) { _, value in let clipped = utf8Prefix(value, CompanionRow.ordersLimit); if clipped != value { orders = clipped } }
            .accessibleSheet(isPresented: $appearanceSheet) {
                CompanionAppearanceSheet(initial: appearance) { appearance = $0 }
            }
            .accessibleSheet(isPresented: $creating) {
                CompanionCreateSheet(model: model, browse: browse, initialHostID: browse.hostID)
            }
            .confirmationDialog("Delete \(deleting?.name ?? "this companion")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { row in
                Button("Delete \(row.name)", role: .destructive) { Task { await delete(row) } }
                Button("Cancel", role: .cancel) { deleting = nil }
            } message: { _ in
                Text("Its chat and memory are deleted on the computer too. Chats it started in your workspaces stay.")
            }
        }
        .tint(VerdeTheme.accent)
    }

    private var settingsForm: some View {
        Form {
            if let message = error ?? model.notice { Text(message).foregroundStyle(VerdeTheme.warning).textSelection(.enabled) }
            if model.active != nil {
                identity
                TitledSection("How independent?") { CompanionAutonomyPicker(autonomy: $autonomy) }
                Section {
                    CompanionScopeEditor(scope: $scope, selected: $scopeIDs, workspaces: scopeWorkspaces)
                } header: { SectionTitle("Works across") } footer: {
                    Text(scope == .all ? "Every workspace, including ones you add later." : "Pick at least one workspace.")
                }
                Section {
                    TextEditor(text: $orders).frame(minHeight: 120).font(VerdeTheme.ui(14))
                        .accessibilityIdentifier("companion-orders")
                } header: { SectionTitle("Standing orders") } footer: {
                    Text("Sent with every turn, e.g. \u{201C}Always run the tests before calling work done.\u{201D}")
                }
                brain
                Section {
                    Toggle("May create routines freely", isOn: $routinesFreely)
                        .accessibilityIdentifier("companion-routines-freely")
                } header: { SectionTitle("Routines") } footer: {
                    Text("When on, routines \(name.isEmpty ? "your companion" : name) proposes start without asking. When off, they wait for your approval in Needs you.")
                }
            }
            CompanionVoiceSettings()
            LiveVoiceSettings(browse: browse, highlighted: liveHighlight).id(liveVoiceAnchor)
            companionList
        }
        // S32 / I14-6: sentence-case headers in sheets too (the root setting stops at a sheet).
        .headerProminence(.increased)
    }

    /// Scrolls to Live voice and flashes it once when opened for a Live error's repair (I2-7).
    private func revealLiveVoice(_ proxy: ScrollViewProxy) async {
        guard focusLiveVoice, !liveRevealed else { return }
        liveRevealed = true
        try? await Task.sleep(for: .milliseconds(400))
        withAnimation { proxy.scrollTo(liveVoiceAnchor, anchor: .top) }
        liveHighlight = true
        try? await Task.sleep(for: .seconds(1.6))
        withAnimation(.easeOut(duration: 0.4)) { liveHighlight = false }
    }

    private var identity: some View {
        TitledSection("Identity") {
            TextField("Name", text: $name).accessibilityIdentifier("companion-name")
            Button { appearanceSheet = true } label: {
                HStack(spacing: 12) {
                    CompanionAvatar(appearance: appearance, width: 34, badges: false, decorative: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Appearance").foregroundStyle(VerdeTheme.text)
                        Text(companionAppearanceCaption(appearance, matchTheme: matchTheme))
                            .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted).lineLimit(2)
                    }
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(VerdeTheme.subtle)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Appearance, \(companionAppearanceCaption(appearance, matchTheme: matchTheme))")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("companion-appearance")
        }
    }

    /// Brain: provider, model, effort and speed on their own page.
    private var brain: some View {
        Section {
            NavigationLink(value: CompanionSettingsPage.brain) {
                LabeledContent("Brain", value: model.brainName)
            }
            .accessibilityIdentifier("companion-brain")
        } header: { SectionTitle("Brain") } footer: {
            Text("Choose the provider and model that do \(name.isEmpty ? "your companion" : name)'s work.")
        }
    }

    private var companionList: some View {
        Section {
            let rows = model.companions
            ForEach(rows) { row in
                Button { Task { await switchTo(row.id) } } label: {
                    HStack(spacing: 10) {
                        CompanionAvatar(entry: row, width: 26, badges: false, decorative: true)
                        Text(row.name)
                        Spacer()
                        if row.id == model.active?.id { Image(systemName: "checkmark").foregroundStyle(VerdeTheme.accent) }
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.saving)
                .accessibilityLabel(row.name)
                .accessibilityAddTraits(row.id == model.active?.id ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction(named: "Delete") { deleting = row }
                .swipeActions {
                    Button(role: .destructive) { deleting = row } label: { Label("Delete", systemImage: "trash") }
                }
                .contextMenu {
                    Button(role: .destructive) { deleting = row } label: { Label("Delete \(row.name)…", systemImage: "trash") }
                }
            }
            if rows.count < CompanionList.maxCompanions {
                Button { creating = true } label: {
                    Label("New companion", systemImage: "plus")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }
                .disabled(model.saving)
                .accessibilityIdentifier("companion-add")
            }
        } header: { SectionTitle("Companions") } footer: {
            Text("Each companion has its own chat, memory and crew, and lives in the Companions workspace. Swipe or touch and hold to delete one.")
        }
    }

    private func load() {
        guard let active = model.active else { return }
        editingID = active.id
        name = active.name
        appearance = active.appearance
        autonomy = active.autonomy
        scope = active.scope
        scopeIDs = Set(active.scope_workspace_ids)
        orders = active.orders
        routinesFreely = active.routines_freely
        error = nil
    }

    /// Saves pending edits for the companion being edited (the brain saves on its own page).
    private func save() async -> Bool {
        let change = patch
        guard !change.isEmpty else { return true }
        error = await model.update(editingID, change)
        return error == nil
    }

    private func switchTo(_ id: String) async {
        guard id != model.active?.id, await save() else { return }
        await model.select(id)
        load()
    }

    private func delete(_ row: CompanionRow) async {
        deleting = nil
        error = await model.delete(row.id)
        load()
    }
}

/// A Live call that couldn't start, inside the Companion sheet (S9): why, and the one action
/// that helps: Companion settings for a missing or rejected key, otherwise Try again.
private struct LiveFailureCard: View {
    let message: String
    let needsSetup: Bool
    let retry: () -> Void
    let setup: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(VerdeTheme.warning).accessibilityHidden(true)
                Text(message).font(VerdeTheme.ui(13)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(VerdeTheme.muted).minTarget() }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss")
            }
            Button(needsSetup ? "Open Companion settings" : "Try again", action: needsSetup ? setup : retry)
                .buttonStyle(TonalButtonStyle(fullWidth: false))
        }
        .padding(10)
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.warning.opacity(0.6)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live-failure")
    }
}

/// The composer's brain chip: the Brain page alone, with Done (I3-10).
struct CompanionBrainSheet: View {
    let model: CompanionModel
    let browse: BrowseModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            CompanionBrainScreen(model: model, browse: browse)
                .toolbar { ToolbarItem(placement: .confirmationAction) { BarButton("Done", bold: true) { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .tint(VerdeTheme.accent)
    }
}
