import SwiftUI
import UIKit
import VerdeClient

enum ClientCore {
    // vc_version returns static storage; copy it into Swift and never free it.
    static var version: String { String(cString: vc_version()) }
}

@main
struct VerdeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var hosts: HostsModel
    @State private var browse: BrowseModel
    @State private var insights: InsightsModel
    @State private var push: PushRegistry
    @State private var companion: CompanionModel
    /// Companion voice (speech-to-text and spoken replies), shared by the bubble and the sheet.
    @State private var companionVoice: CompanionVoice
    /// Real-time voice conversation with the Companion.
    @State private var live: LiveVoice
    @State private var signIn: SignInModel

    init() {
        SharedFile.cleanup()
        VerdeTheme.configure()
        let hosts = HostsModel.live(deviceLabel: UIDevice.current.name)
        let push = PushRegistry.live()
        push.hosts = hosts
        hosts.onPushChange = { [weak push] id in push?.hostChanged(id) }
        AppDelegate.registry = push
        PushInbox.shared.forward = { [weak hosts] target in
            if target.kind == "input_needed" { hosts?.session(target.hostID)?.questionRevision += 1 }
            guard let host = hosts?.session(target.hostID)?.host, let workspace = target.workspaceID,
                  let thread = target.threadID, let turn = target.turnID else { return }
            Task {
                try? await host.send(.push_received(EventPushReceived(now_ms: 0, wall_time_ms: 0, workspace_id: workspace,
                    thread_id: thread, turn_id: turn, kind: target.kind)))
            }
        }
        _hosts = State(initialValue: hosts)
        _signIn = State(initialValue: SignInModel(hosts: hosts))
        let browse = BrowseModel(hosts: hosts, cache: hosts.cache)
        _browse = State(initialValue: browse)
        _insights = State(initialValue: InsightsModel(hosts: hosts))
        let companion = CompanionModel(browse: browse)
        let voice = CompanionVoice()
        _companion = State(initialValue: companion)
        _companionVoice = State(initialValue: voice)
        _live = State(initialValue: LiveVoice(companion: companion, speech: voice))
        _push = State(initialValue: push)
    }

    var body: some Scene {
        WindowGroup { RootView(hosts: hosts, browse: browse, push: push, companion: companion, companionVoice: companionVoice, live: live, insights: insights, signIn: signIn) }
    }
}

private struct PairingSheet: Identifiable { let id: String }

/// Says why a chat on another machine can't open here.
private struct LinkedChatAlert: ViewModifier {
    @Binding var message: String?
    func body(content: Content) -> some View {
        content.alert("Can't open this chat", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } }), presenting: message) { _ in
            Button("OK", role: .cancel) {}
        } message: { text in Text(text) }
    }
}

/// Owns app-wide signals: scene phase → foreground/background, NWPathMonitor →
/// network_changed, and pairing links. HostsModel fans each out to every host core.
///
/// Mobile navigation v2: one chat list (all connected devices by default) and one content stack
/// whose entries carry their host. Under 700 points the list is the stack's root; from 700 it is a
/// column beside the content. The companion is a full-size destination in that stack at every
/// width (pushed with Back on a phone, the detail column beside the list), never a sheet or a
/// side pane. Width changes only re-place the panes, so the path, filters, drafts and scroll
/// survive them.
struct RootView: View {
    let hosts: HostsModel
    let browse: BrowseModel
    let push: PushRegistry
    let companion: CompanionModel
    let companionVoice: CompanionVoice
    let live: LiveVoice
    /// Browser sign-ins; nil in tests that don't look at them.
    let signIn: SignInModel?
    @State private var insights: InsightsModel
    @State private var inbox = PushInbox.shared
    @Environment(\.scenePhase) private var scenePhase
    /// The content stack (each entry names the host that owns it) and the companion's surface.
    @State private var navigation: AppNavigation
    private var path: [HostRoute] {
        get { navigation.path }
        nonmutating set { navigation.path = newValue }
    }
    /// Kept across launches. No `@AppStorage` here: it would draw every screen again on changes that aren't the shell's.
    private let preferences = ShellPreferences.shared
    @State private var listQuery = ""
    @State private var listSearching = false
    /// The width the shell has; drives the layout from outside its geometry reader too.
    @State private var windowWidth: CGFloat = 0
    /// The chat's Agents panel is open beside it: the list column steps aside.
    @State private var agentsPanelVisible = false
    /// Bumped when the user explicitly taps Show sidebar while the Agents panel is open.
    @State private var agentsPanelCloseToken = 0
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var monitor = NetworkMonitor()
    @State private var grace = GraceBackgroundTask()
    @State private var lock: AppLock
    @State private var appearance = AppearanceSettings.shared
    /// Settings is a sheet at every width (no second, embedded copy).
    @State private var settings = false
    /// Settings › Devices on its own ("Manage devices…").
    @State private var devicesSheet = false
    /// Machines & Usage multi-host overview sheet.
    @State private var insightsSheet = false
    /// Names a new device before its pairing sheet.
    @State private var addingDevice = false
    @State private var openLink: PendingVerdeLink?
    @State private var pairAfterLink = false
    @State private var pendingShare: SharedShareBatch?
    /// The file a tapped download notice is about.
    @State private var downloadedFile: ViewerRequest?
    /// A tapped download notice, until nothing else covers the app.
    @State private var waitingDownload: DownloadTarget?
    @State private var lastActiveChat: LastActiveChatRecord? = LastActiveChatPrefs.load()
    private var companionSurface: CompanionSurfaceState { navigation.companionSurface }
    @State private var companionSettings = false
    /// The New companion sheet and its preferred initial Home machine.
    @State private var companionCreating = false
    @State private var companionCreateInitialHost: String?
    /// Companion settings open on the Live voice keys (a Live error's repair).
    @State private var companionSettingsLive = false
    /// The Live call bar's captions and full view, shared with the companion sheet.
    @State private var livePill = LivePillState()
    /// Why a chat on another machine can't open.
    @State private var linkedChatNotice: String?

    @MainActor
    init(hosts: HostsModel, browse: BrowseModel, push: PushRegistry, companion: CompanionModel, companionVoice: CompanionVoice,
         live: LiveVoice, insights: InsightsModel? = nil, navigation: AppNavigation? = nil, lock: AppLock? = nil, signIn: SignInModel? = nil) {
        self.hosts = hosts
        self.browse = browse
        self.push = push
        self.companion = companion
        self.companionVoice = companionVoice
        self.live = live
        self.signIn = signIn
        _insights = State(initialValue: insights ?? InsightsModel(hosts: hosts))
        _navigation = State(initialValue: navigation ?? AppNavigation())
        // Tests pass a lock over temporary storage: the simulator keychain can refuse the read,
        // and the lock then fails closed (covered, hosts in the background).
        _lock = State(initialValue: lock ?? AppLock())
    }

    private var filterBinding: Binding<ChatListFilter> {
        Binding(get: { ChatListFilter(stored: preferences.filterDevice, workspaceHost: preferences.filterWorkspaceHost, workspaceID: preferences.filterWorkspaceID) },
                set: { value in
                    preferences.filterDevice = value.device ?? ""
                    preferences.filterWorkspaceHost = value.workspace?.host ?? ""
                    preferences.filterWorkspaceID = value.workspace?.workspace ?? ""
                })
    }

    private var screenActions: BrowseActions {
        BrowseActions(hosts: { devicesSheet = true }, pair: { pairDevice() })
    }

    @ViewBuilder private var shell: some View {
        GeometryReader { geometry in
            let _ = RenderProbe.hit("RootView")
            let panes = panesFor(width: geometry.size.width)
            ZStack(alignment: .leading) {
                ContentStack(browse: browse, actions: screenActions, path: $navigation.path) { stackRoot(docked: panes.tier.docked) }
                    .padding(.leading, panes.contentLeading)
                // I12-10: a hidden list column leaves the tree entirely (no disabled controls for VoiceOver).
                if panes.showsChats {
                    chatList(column: true)
                        .frame(width: panes.sidebar)
                        .overlay(alignment: .trailing) { Rectangle().fill(VerdeTheme.border).frame(width: 1) }
                        // Typing in the composer shouldn't squeeze the list beside it.
                        .ignoresSafeArea(.keyboard, edges: .bottom)
                        .transition(.move(edge: .leading))
                }
                if companion.available {
                    // Keeps the companion polled and hosts its settings; the floating bubble itself is
                    // gone (the list header's avatar is the one entry).
                    CompanionBubbleLayer(model: companion, voice: companionVoice, live: live, sheetOpen: companionOnTop, visible: false,
                                         docked: true, open: { openCompanion() }, settings: { companionSettings = true })
                        .zIndex(3)
                        .accessibleSheet(isPresented: $companionSettings) {
                            CompanionSettings(model: companion, browse: browse, focusLiveVoice: companionSettingsLive).preferredColorScheme(appearance.resolvedScheme)
                        }
                }
            }
            .animation(reducedMotion || appearance.reducedMotion ? nil : .easeOut(duration: 0.2), value: preferences.sidebarCollapsed)
            .environment(\.agentsPanelVisibility, { agentsPanelVisible = $0 })
            .environment(\.agentsPanelCloseToken, agentsPanelCloseToken)
            .environment(\.openWorkspaceDrawer, {
                if agentsPanelVisible { agentsPanelCloseToken += 1 }
                preferences.sidebarCollapsed = false
            })
            .environment(\.sidebarToggle, panes.tier.docked ? SidebarToggle(visible: panes.showsChats, toggle: {
                if panes.showsChats {
                    preferences.sidebarCollapsed = true
                } else {
                    if agentsPanelVisible { agentsPanelCloseToken += 1 }
                    preferences.sidebarCollapsed = false
                }
            }) : nil)
            .background { QuestionInboxes(hosts: hosts) }
            .background { NeedsYouRefresher(hosts: hosts) }
            .background { ChatReviewObserver(browse: browse) }
            .environment(\.openQuestionDetails, openQuestionDetails)
            .environment(\.openNewChat, openNewChatAction)
            .environment(\.openHostRoute, { route in openRoute(route) })
            .environment(\.openCompanionDirect, { hostID, companionID in
                openCompanionDirect(hostID: hostID, companionID: companionID, fromList: true)
            })
            .environment(\.openCompanionSkill, openCompanionSkill)
            .environment(\.openLinkedChat, openLinkedChat)
            .environment(\.returnToCompanion, returnToCompanion)
            .environment(\.companionLauncher, companionLauncher)
            .environment(\.companionEntry, companionEntry)
            .environment(\.companionDestination, { hostID, companionID in AnyView(companionScreen(hostID: hostID, companionID: companionID)) })
            .environment(\.companionsListDestination, { AnyView(companionsListScreen()) })
            .environment(\.needsYouDestination, { AnyView(needsYouScreen()) })
            .environment(\.needsYouLauncher, NeedsYouLauncher(browse: browse, signIn: signIn, isOpen: navigation.needsYouOnTop, open: { openNeedsYou() }))
            .environment(\.adaptive, AdaptiveContext(tier: panes.tier, slotVisible: panes.showsChats,
                                                     contentWidth: geometry.size.width - panes.contentLeading))
            .onChange(of: geometry.size.width, initial: true) { _, width in windowWidth = width }
            .onChange(of: companionSettings) { _, open in if !open { companionSettingsLive = false } }
            .onChange(of: companionOnTop) { _, open in
                // A Live error shown in the companion goes away with it.
                if !open && live.failure != nil { live.dismissFailure() }
            }
            // The active companion's chat keeps streaming beside whatever chat has focus (`chat_watch`).
            .onChange(of: companionWatchKey, initial: true) { _, _ in Task { await companion.updateWatch() } }
            // Keep the active host's CompanionModel loaded without triggering a multi-host storm.
            .task(id: "\(browse.hostID ?? ""):\(browse.state.host?.phase ?? "")") {
                guard browse.state.host?.phase == "ready" else { return }
                companion.syncFromActiveHostStoreIfNeeded()
                if companion.list == nil { await companion.refresh() }
            }
            // Read the companion roster across every ready paired host (initial connect & reconnect),
            // reusing the per-host core sessions and live `companions` subscriptions.
            .task(id: allHostsCompanionKey) {
                for row in hosts.rows {
                    guard row.view?.phase == "ready", row.view?.auth_state == "paired",
                          let session = hosts.session(row.saved.id) else { continue }
                    CompanionModel.triggerHostRefresh(session)
                }
            }
            // Keep retained sidebar companion synced across thread switches and refreshes.
            .onChange(of: sidebarCompanionDisplay.retained, initial: true) { _, next in
                companionSurface.retainedSidebarCompanion = next
            }
            .onChange(of: reconciledShortcuts, initial: true) { _, next in
                if next != CompanionShortcuts.read(preferences.shortcutData) { preferences.shortcutData = next.data }
            }
            // A removed device resets the filter to All and drops its routes (no stale screens).
            .onChange(of: hostIDs) { _, ids in hostsChanged(ids) }
            // A scoped workspace its device no longer lists resets the scope.
            .onChange(of: scopeMissing) { _, missing in
                if missing { preferences.filterWorkspaceHost = ""; preferences.filterWorkspaceID = "" }
            }
            .background(VerdeTheme.background.ignoresSafeArea())
        }
    }

    /// The stack's root: the chat list under 700 points, an empty "pick a chat" beside the list column.
    @ViewBuilder private func stackRoot(docked: Bool) -> some View {
        if docked {
            EmptyContent()
        } else {
            chatList(column: false).toolbar(.hidden, for: .navigationBar)
        }
    }

    private func chatList(column: Bool) -> some View {
        ChatListView(browse: browse, filter: filterBinding, query: $listQuery, searching: $listSearching, selected: path.first,
                     actions: ChatListActions(open: { openRoute($0) }, settings: { settings = true },
                                              manageDevices: { devicesSheet = true },
                                              insights: { insightsSheet = true },
                                              pair: { pairDevice() },
                                              hideList: column ? { preferences.sidebarCollapsed = true } : nil,
                                              pin: { entry, pinned in
                                                  Task {
                                                      guard let host = hosts.session(entry.host)?.host else { return }
                                                      try? await host.send(.thread_pin(EventThreadPin(
                                                          now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString,
                                                          workspace_id: entry.thread.workspace_id,
                                                          thread_id: entry.thread.thread_id,
                                                          pinned: pinned)))
                                                  }
                                              },
                                              review: { entry, reviewedAtMs in
                                                  Task {
                                                      guard let host = hosts.session(entry.host)?.host else { return }
                                                      try? await host.send(.thread_review(EventThreadReview(
                                                          now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString,
                                                          workspace_id: entry.thread.workspace_id,
                                                          thread_id: entry.thread.thread_id,
                                                          reviewed_at_ms: reviewedAtMs)))
                                                  }
                                              }))
    }

    /// Re-reads companion rosters across every paired host whenever any host connects or reconnects
    /// (excluding `browse.hostID` so switching active hosts never triggers a multi-host refresh storm).
    private var allHostsCompanionKey: String {
        let parts = hosts.rows.map { row in
            "\(row.saved.id):\(row.view?.phase ?? ""):\(row.view?.auth_state ?? ""):\(row.view?.instance_id ?? "")"
        }
        return parts.joined(separator: ",")
    }

    /// Per-host inputs for unified companion roster and sidebar retention.
    private var unifiedHostInputs: [UnifiedCompanionHostInput] { companionHostInputs(browse) }

    /// Unified live companion roster across all authorized connected Verde daemons.
    private var unifiedRoster: UnifiedCompanionRoster {
        buildUnifiedCompanionRoster(hosts: unifiedHostInputs, activeHostID: hosts.active, activeList: companion.list)
    }

    /// Resolved sidebar companion display retaining the last selected `(homeHostID, companionID)`
    /// across thread switches and transient refreshes; empty only when global roster is confirmed empty.
    private var sidebarCompanionDisplay: SidebarCompanionDisplay {
        resolveSidebarCompanionSelection(
            roster: unifiedRoster,
            hosts: unifiedHostInputs,
            hostsLoaded: !hosts.loading,
            retained: companionSurface.retainedSidebarCompanion,
            activeHostID: hosts.active,
            activeHostCompanion: companion.active
        )
    }

    private var hostIDs: [String] { hosts.catalog.hosts.map(\.id) }

    /// Starts a new chat on the filtered/scoped/active paired device so New chat stays reachable when the sidebar is collapsed.
    private var openNewChatAction: (() -> Void)? {
        let paired = pairedDeviceIDs(deviceSlices(browse))
        let stored = ChatListFilter(stored: preferences.filterDevice, workspaceHost: preferences.filterWorkspaceHost, workspaceID: preferences.filterWorkspaceID)
        let current = effectiveChatListFilter(stored, paired: paired)
        let targetHost = current.workspace?.host ?? current.device ?? hosts.active ?? paired.first
        guard let targetHost else { return nil }
        let targetWorkspace = current.workspace?.host == targetHost ? current.workspace?.workspace : nil
        return { openRoute(HostRoute(host: targetHost, route: .newChat(targetWorkspace))) }
    }

    private var scopeMissing: Bool {
        guard !preferences.filterWorkspaceHost.isEmpty, !preferences.filterWorkspaceID.isEmpty else { return false }
        let state = browse.pinned(preferences.filterWorkspaceHost).state
        guard state.hasSynced, let items = state.workspaces?.items else { return false }
        return !items.contains { $0.workspace_id == preferences.filterWorkspaceID }
    }

    private func hostsChanged(_ ids: [String]) {
        guard !hosts.loading else { return }
        if !preferences.filterDevice.isEmpty && !ids.contains(preferences.filterDevice) { preferences.filterDevice = "" }
        if !preferences.filterWorkspaceHost.isEmpty && !ids.contains(preferences.filterWorkspaceHost) { preferences.filterWorkspaceHost = ""; preferences.filterWorkspaceID = "" }
        if let gone = path.firstIndex(where: { !ids.contains($0.host) }) { path = Array(path.prefix(gone)) }
    }

    /// "Pair a device…": the slot still waiting for its pairing, else a new named device.
    private func pairDevice() {
        if let waiting = hosts.rows.first(where: { ["unpaired", "signed_out"].contains($0.view?.auth_state ?? "") }) {
            hosts.showPairing(waiting.saved.id)
        } else {
            addingDevice = true
        }
    }

    /// The companion's entry points (the first-companion button and creation).
    private var companionLauncher: CompanionLauncher? {
        let roster = unifiedRoster
        guard companion.available || roster.anySupported || !roster.entries.isEmpty else { return nil }
        return CompanionLauncher(model: companion, open: { openSidebarCompanion() }, create: { companionCreating = true })
    }

    private var reconciledShortcuts: CompanionShortcuts {
        let stored = CompanionShortcuts.read(preferences.shortcutData)
        guard !hosts.loading, !stored.ordered.isEmpty else { return stored }
        return stored.reconciled(with: unifiedHostInputs)
    }

    /// The list header's avatar (and, under 700 points, the pushed screens' bars).
    private var companionEntry: CompanionHeaderEntry? {
        let roster = unifiedRoster
        let display = sidebarCompanionDisplay
        guard companion.available || roster.anySupported || !roster.entries.isEmpty || display.selected != nil else { return nil }
        let canAdd = hosts.rows.isEmpty
            ? (companion.list?.isFull != true)
            : hosts.rows.contains { row in
                guard !isCompanionHostRevoked(row.view) else { return false }
                let view = decodeCompanionView(hosts.session(row.saved.id)?.store.snapshots["companion"])
                return view?.supported != false && view?.list.isFull != true
            }
        return CompanionHeaderEntry(model: companion, voice: companionVoice, live: live,
                                    open: { openSidebarCompanion() }, settings: { companionSettings = true },
                                    roster: roster, sidebarDisplay: display, shortcuts: .read(preferences.shortcutData),
                                    openShortcut: openShortcut, openRoster: openRoster,
                                    openCompanion: { hostID, companionID in
                                        openCompanionDirect(hostID: hostID, companionID: companionID, fromList: true)
                                    },
                                    newCompanion: {
                                        companionCreateInitialHost = display.selected?.hostID ?? hosts.active ?? hosts.rows.first?.saved.id
                                        companionCreating = true
                                    },
                                    canAddCompanion: canAdd)
    }

    private func openRoster() {
        guard let anchor = hosts.active ?? hosts.rows.first?.saved.id else { return }
        companionSurface.flushActiveDraft()
        navigation.openCompanionsList(host: anchor)
    }

    private func openShortcut(_ id: CompanionIdentity) {
        // Re-resolve at tap time. An offline favorite can never fall through to another host.
        guard let target = unifiedRoster.find(hostID: id.hostID, companionID: id.companionID),
              target.available else {
            hosts.retry(id.hostID)
            openRoster()
            return
        }
        companionSurface.panel = nil
        openCompanionDirect(hostID: target.hostID, companionID: target.row.id, fromList: true)
    }

    /// Sidebar companion avatar tap:
    /// - Opens the current/retained companion's chat directly (even when 2+ companions exist).
    /// - Falls back to create/loading only when no companion is known yet.
    private func openSidebarCompanion() {
        companionSurface.flushActiveDraft()
        let display = sidebarCompanionDisplay
        if let selected = display.selected {
            openCompanionDirect(hostID: selected.hostID, companionID: selected.row.id)
            return
        }
        switch display.action {
        case .directOpen(let hostID, let companionID):
            openCompanionDirect(hostID: hostID, companionID: companionID)
        case .openList:
            openRoster()
        case .openEmptyOrCreate:
            companionCreateInitialHost = hosts.active ?? hosts.rows.first?.saved.id
            companionCreating = true
        case .openLoading:
            guard let host = hosts.active ?? hosts.rows.first?.saved.id else { return }
            companionSurface.selectedTarget = nil
            navigation.openCompanion(host: host)
        }
    }

    /// Opens a known companion directly on its authoritative home daemon.
    private func openCompanionDirect(hostID: String, companionID: String, fromList: Bool = false) {
        companionSurface.flushActiveDraft()
        if let found = unifiedRoster.find(hostID: hostID, companionID: companionID) {
            companionSurface.retainedSidebarCompanion = RetainedSidebarCompanion(hostID: found.hostID, companionID: found.row.id, entry: found)
        }
        if hosts.active != hostID { _ = hosts.select(hostID) }
        if fromList {
            navigation.openCompanionTarget(host: hostID, companionID: companionID)
        } else {
            navigation.openCompanion(host: hostID, companionID: companionID)
        }
    }

    /// A chip's skill in its companion's Skills tab, which lives in the companions browser over the
    /// companion's own screen.
    private func openCompanionSkill(_ request: CompanionSkillRequest) {
        guard let row = hosts.row(request.hostID), !isCompanionHostRevoked(row.view) else { return }
        companionSurface.requestSkill(request)
        // Tapped in the browser: it goes there itself.
        if companionOnTop && companionSurface.companionsOpen && hosts.active == request.hostID { return }
        companionSurface.panel = nil
        openCompanionDirect(hostID: request.hostID, companionID: request.companionID, fromList: true)
        // The sheet is presented by the companion's screen that was just pushed. Presented in the
        // same update as that push, it leaves the stacks stuck mid-slide and the Skills tab never
        // opens, so it waits for the push to land. Gone back by then, it doesn't open.
        presentWhenPushLands(Date().addingTimeInterval(2))
    }

    /// Opens the Companions sheet once the stack shows every screen on the path and nothing slides;
    /// the push may only start a turn or two later. Past `deadline` it opens anyway.
    private func presentWhenPushLands(_ deadline: Date) {
        whenStackIsFree {
            guard companionOnTop else { return }
            if NavigationSlide.shows(screens: path.count) || Date() >= deadline {
                companionSurface.companionsOpen = true
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { presentWhenPushLands(deadline) }
            }
        }
    }

    /// Switches to another companion in place from the companion chat header dropdown.
    private func switchCompanionDirect(hostID: String, companionID: String) {
        companionSurface.flushActiveDraft()
        if let found = unifiedRoster.find(hostID: hostID, companionID: companionID) {
            companionSurface.retainedSidebarCompanion = RetainedSidebarCompanion(hostID: found.hostID, companionID: found.row.id, entry: found)
        }
        if hosts.active != hostID { _ = hosts.select(hostID) }
        navigation.switchCompanionTarget(host: hostID, companionID: companionID)
    }

    /// Use the owner from the host's human-facing projection, even on another device.
    private func openQuestionDetails(hostID: String, card: UserQuestionCard) {
        guard let session = hosts.session(hostID), !isCompanionHostRevoked(session.row) else { return }
        session.questionContext = QuestionContext(card)
        companionSurface.panel = nil
        if let owner = card.companionID {
            openCompanionDirect(hostID: hostID, companionID: owner, fromList: true)
        } else {
            let target = HostRoute(host: hostID, route: .thread(workspace: card.workspace_id, thread: card.contextThread))
            if navigation.needsYouOnTop { push(target) } else if path.last != target { openRoute(target) }
        }
    }

    /// The inbox over what is open, from its button or (with the card to show) from the cue.
    private func openNeedsYou(target: String? = nil) {
        guard let host = hosts.active ?? hosts.rows.first?.saved.id else { return }
        companionSurface.flushActiveDraft()
        companionSurface.companionsOpen = false
        navigation.openNeedsYou(host: host, target: target)
    }

    private func needsYouScreen() -> some View {
        NeedsYouScreen(browse: browse, navigation: navigation, signIn: signIn, open: { push($0) })
    }

    /// On top of what is open, so Back returns there; a chat already under the inbox isn't opened twice.
    private func push(_ route: HostRoute) {
        path = navigation.needsYouOnTop ? openedFromNeedsYou(path, opening: route) : path + [route]
    }

    /// Opens the active companion (used by Live call bar).
    private func openCompanion() {
        guard let host = hosts.active else { return }
        navigation.openCompanion(host: host, companionID: companion.active?.id)
    }

    /// The companion's screen is open (on top) or under a chat it opened.
    private var companionOnTop: Bool { isCompanionRoute(path.last?.route) }

    private func panesFor(width: CGFloat) -> AdaptivePanes {
        AdaptivePanes(width: width, sidebarCollapsed: preferences.sidebarCollapsed || agentsPanelVisible,
                      sidebarWidth: adaptiveSidebarWidth(dynamicTypeSize, window: width))
    }
    private var currentPanes: AdaptivePanes { panesFor(width: windowWidth) }

    /// Changes when the companion chat to keep live changes (kept out of the body for the type checker).
    private var companionWatchKey: String {
        guard let target = companion.watchTarget else { return "" }
        return [target.host, target.workspace, target.thread].joined(separator: "/")
    }

    /// The unified selectable list of ALL companions across connected Verde daemons.
    private func companionsListScreen() -> some View {
        UnifiedCompanionsListScreen(
            roster: unifiedRoster,
            model: companion,
            browse: browse,
            onOpen: { hostID, companionID in
                openCompanionDirect(hostID: hostID, companionID: companionID, fromList: true)
            },
            onCreateOnHost: { hostID in
                companionCreateInitialHost = hostID.isEmpty ? hosts.active : hostID
                companionCreating = true
            },
            onSettings: { companionSettings = true },
            onRefresh: {
                await companion.refresh()
                for row in hosts.rows {
                    if let session = hosts.session(row.saved.id) { CompanionModel.triggerHostRefresh(session) }
                }
            }
        )
    }

    /// The companion's full-size screen. A chat it opens is pushed over it (its own routes run on
    /// the selected companion's home host; the needs list's rows on the device that owns them).
    private func companionScreen(hostID: String, companionID: String?) -> some View {
        CompanionSheet(model: companion, browse: browse, voice: companionVoice, live: live, pill: livePill, open: { route in
            openFromCompanion(route, hostID: hostID)
        }, showHome: {
            path = []
        }, onHosts: {
            devicesSheet = true
        }, surface: companionSurface, openOnDevice: { route in
            path.append(route)
        }, targetHostID: hostID, targetCompanionID: companionID, roster: unifiedRoster, openUnifiedCompanions: {
            navigation.openCompanionsList(host: hostID)
        }, onSwitchCompanion: { nextHostID, nextCompanionID in
            switchCompanionDirect(hostID: nextHostID, companionID: nextCompanionID)
        }, onCreatedCompanion: { createdHostID, createdID in
            if let createdID, !createdID.isEmpty {
                openCompanionDirect(hostID: createdHostID, companionID: createdID)
            }
        })
    }

    /// A chat a companion's screen opens runs on the companion's host unless its crew names another machine.
    private func openFromCompanion(_ route: BrowseRoute, hostID: String) {
        var link: CompanionLinkHost?
        if case .thread(let workspace, let thread) = route {
            link = linkedChats(browse, hostID: hostID).host(workspace: workspace, thread: thread)
        }
        openLinkedChat(link, hostID, route)
    }

    /// Pushed over what is open, so Back returns to the companion or parent chat on its own host.
    private func openLinkedChat(_ link: CompanionLinkHost?, _ hostID: String, _ route: BrowseRoute) {
        if companionSurface.companionsOpen { companionSurface.companionsOpen = false }
        guard let link else {
            push(HostRoute(host: hostID, route: route))
            return
        }
        switch resolveLinkedChat(host: link, currentHostID: hostID, hosts: unifiedHostInputs) {
        case .open(let target):
            push(HostRoute(host: target, route: route))
        case .unavailable(let message):
            Task { @MainActor in
                // The sheet the chat was tapped in may still be closing, and SwiftUI drops an alert shown over that.
                for _ in 0..<40 where NavigationSlide.presenting() { try? await Task.sleep(for: .milliseconds(50)) }
                linkedChatNotice = message
            }
        }
    }

    /// From a chat on another machine back to the companion that started it, on the companion's own host.
    private func returnToCompanion(hostID: String, companionID: String) {
        companionSurface.flushActiveDraft()
        if let found = unifiedRoster.find(hostID: hostID, companionID: companionID) {
            companionSurface.retainedSidebarCompanion = RetainedSidebarCompanion(hostID: found.hostID, companionID: found.row.id, entry: found)
        }
        if hosts.active != hostID { _ = hosts.select(hostID) }
        navigation.returnToCompanion(host: hostID, companionID: companionID)
    }

    /// Replaces the content beside the list column without a push animation; pushes otherwise.
    private func openRoute(_ route: HostRoute) {
        if route.route == .needsYou { openNeedsYou(); return }
        guard currentPanes.tier.docked else {
            path = adaptivePath(path, opening: route, docked: false)
            return
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { path = adaptivePath(path, opening: route, docked: true) }
    }

    private var styled: some View {
        shell
        .preferredColorScheme(appearance.scheme)
        .tint(VerdeTheme.accent)
        .foregroundStyle(VerdeTheme.text)
        .font(VerdeTheme.ui())
        .scrollContentBackground(.hidden)
        // S32: grouped section headers keep their sentence case (the default uppercases them).
        .headerProminence(.increased)
        .environment(\.defaultMinListRowHeight, 44)
        .background(SecurityShield(lock: lock, covered: lock.covered).frame(width: 0, height: 0))
        // Below the lock's shield (its own window) and any sheet.
        .overlay(alignment: .top) {
            NeedsYouCueLayer(browse: browse, covered: lock.covered, enabled: push.authorization != .denied,
                             inboxOpen: navigation.needsYouOnTop, visibleThreads: visibleThreads, answer: { openNeedsYou(target: $0) })
        }
        .background(LiveCallBar(live: live, companion: companion, pill: livePill, companionOnTop: companionOnTop,
                                call: live.active || (live.failure != nil && !companionOnTop), covered: lock.covered,
                                prepare: prepareLiveTarget, present: presentLiveTarget).frame(width: 0, height: 0))
        .accessibleSheet(isPresented: $settings) {
            AppSettings(lock: lock, browse: browse, push: push, insights: insights, onOpenChats: { hostID in
                settings = false
                openChatsForHost(hostID)
            })
        }
        .accessibleSheet(isPresented: $devicesSheet) {
            HostsScreen(model: hosts, onDone: { devicesSheet = false }).preferredColorScheme(appearance.resolvedScheme)
        }
        .accessibleSheet(isPresented: $insightsSheet) {
            InsightsScreen(
                model: insights,
                hosts: hosts,
                onOpenChats: { hostID in
                    insightsSheet = false
                    openChatsForHost(hostID)
                },
                onDone: { insightsSheet = false }
            ).preferredColorScheme(appearance.resolvedScheme)
        }
        .accessibleSheet(isPresented: $companionCreating) {
            CompanionCreateSheet(
                model: companion,
                browse: browse,
                initialHostID: companionCreateInitialHost ?? hosts.active,
                onCreatedHost: { createdHostID, createdID in
                    companionCreateInitialHost = nil
                    if let createdID, !createdID.isEmpty {
                        openCompanionDirect(hostID: createdHostID, companionID: createdID)
                    }
                }
            ).preferredColorScheme(appearance.resolvedScheme)
        }
        .modifier(AddHostAlert(model: hosts, isPresented: $addingDevice))
        .modifier(LinkedChatAlert(message: $linkedChatNotice))
    }

    private var themeRefreshKey: String {
        [browse.hostID ?? "", appearance.mode.rawValue, browse.state.host?.auth_state ?? "", String(!lock.inactive), String(lock.locked)].joined(separator: "/")
    }
    private var lifecycleContent: some View {
        styled
        .task(id: themeRefreshKey) {
            if !lock.inactive && lock.loaded && !lock.locked { await appearance.refresh(browse) }
        }
        .onChange(of: lock.locked) { _, _ in hostsForeground(!lock.inactive && lock.loaded && !lock.locked) }
        // The shield owns another UIWindow; UIKit notifications keep its lifecycle
        // independent of the covered SwiftUI view's scene environment.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            lock.phase(.background)
            hostsForeground(false, background: true)
            companionVoice.cancel()
            companionVoice.stopSpeaking()
            // A Live call carries on in the background like a phone call (background audio); iOS shows
            // its microphone indicator, which returns to verde. Closing verde ends it.
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in live.end() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            lock.phase(.active)
            grace.end()
            hostsForeground(lock.loaded && !lock.locked)
            Task { await push.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in lock.inactive = true }
        // The companion and its Live call belong to the main host. Routes carry their own host, so
        // switching it leaves the open chat and the list's filter alone.
        .onChange(of: hosts.active) { _, _ in
            live.end()
            // The main device's companions are a different set.
            companionSurface.browserPath = []
            companionSurface.panel = nil
        }
        .onChange(of: live.active) { _, active in
            if !active { livePill.expanded = false }
            hostsForeground(scenePhase == .active && lock.loaded && !lock.locked, background: scenePhase == .background)
        }
        .onChange(of: inbox.pending, initial: true) { _, _ in openNotification() }
        .onChange(of: hosts.loading) { _, _ in openNotification(); openDownload() }
        .onChange(of: inbox.download, initial: true) { _, _ in openDownload() }
        .onChange(of: visibleThreads, initial: true) { _, keys in
            VisibleThread.shared.set(keys)
            recordLastActiveFromRoute()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // `.inactive` (app switcher, system sheets) keeps the current state.
            lock.phase(phase)
            if phase == .active { grace.end() }
            if phase != .inactive { hostsForeground(phase == .active && lock.loaded && !lock.locked, background: phase == .background) }
        }
    }

    /// Host connections follow the app's foreground, except that a Live call keeps them up in the
    /// background so the companion's tools and transcript saving keep working, as a call app's would.
    /// Entering the background (without a call) keeps the app running through the core's 30 s grace
    /// so a quick return resumes the held connection; the task ends on return or when it runs out.
    private func hostsForeground(_ front: Bool, background: Bool = false) {
        let up = front || live.active
        hosts.foreground(up)
        if up { grace.end() } else if background { grace.begin(hosts) }
    }

    /// Focuses the chat list on one paired host (used from Machine drilldown "Open chats").
    private func openChatsForHost(_ hostID: String) {
        if hosts.active != hostID { _ = hosts.select(hostID) }
        preferences.filterDevice = hostID
        if preferences.filterWorkspaceHost != hostID {
            preferences.filterWorkspaceHost = ""
            preferences.filterWorkspaceID = ""
        }
        path = []
    }

    /// The chats on screen (`host/workspace/thread`) for foreground notification suppression.
    private var visibleThreads: [String] {
        var keys: [String] = []
        guard !settings, !devicesSheet, !insightsSheet, let top = path.last else { return keys }
        // The companion's screen shows its own chat.
        if isCompanionRoute(top.route) {
            if let key = companion.visibleKey() { keys.append(key) }
            return keys
        }
        switch top.route {
        case .thread(let workspace, let thread), .subagent(let workspace, let thread, _):
            keys.append([top.host, workspace, thread].joined(separator: "/"))
        default:
            break
        }
        return keys
    }

    /// The call bar's full view or voice settings: closes the app's own sheets over where it opens
    /// (the bar then waits for them to go) and reports what it opens over.
    private func prepareLiveTarget(_ target: LiveBarTarget) -> LiveBarBase {
        if target == .fullView { livePill.expanded = true }
        if companionOnTop {
            // The companion's screen is part of the app's main content, so everything over the app closes.
            settings = false
            devicesSheet = false
            insightsSheet = false
            companionSettings = false
            if hosts.pairing != nil { hosts.showPairing(nil) }
            livePill.closeSheetChildren()
            return .companionScreen
        }
        if target == .voiceSettings && companionSettings { return .handled }
        settings = false
        devicesSheet = false
        insightsSheet = false
        companionSettings = false
        if hosts.pairing != nil { hosts.showPairing(nil) }
        return .app
    }

    private func presentLiveTarget(_ target: LiveBarTarget, over base: LiveBarBase) {
        switch (target, base) {
        case (.fullView, .app): openCompanion()
        case (.voiceSettings, .app): companionSettingsLive = true; companionSettings = true
        case (.voiceSettings, .companionScreen): livePill.openVoiceSettings()
        default: break
        }
    }

    /// A tapped notification or action opens its chat on the host that sent it (the route carries
    /// the host, so nothing switches), handing any approval or reply to the chat screen. Back then
    /// returns to the list with its filters unchanged.
    private func openNotification() {
        guard !hosts.loading, inbox.pending != nil, let target = inbox.take(), let hostRow = hosts.row(target.hostID) else { return }
        if let request = target.signInRequestID {
            signIn?.open(.request(host: target.hostID, id: request))
            return
        }
        if isCompanionHostRevoked(hostRow.view) { return }
        settings = false
        devicesSheet = false
        insightsSheet = false
        companionSettings = false
        let roster = unifiedRoster
        // R9.4: shown as a companion (its own turn, or a crew chat reporting to it), so the tap
        // opens that companion directly (bypassing the 2+ list), never the crew child thread or a wrong host.
        let companionID = target.opensCompanion
            ?? (target.action == .open ? roster.findByThread(hostID: target.hostID, workspaceID: target.workspaceID, threadID: target.threadID)?.row.id : nil)
            ?? (target.action == .open && target.hostID == hosts.active
                ? companion.companions.first(where: { $0.workspace_id == target.workspaceID && $0.thread_id == target.threadID })?.id : nil)
        if let companionID {
            companionSurface.flushActiveDraft()
            companionSurface.selectedTarget = CompanionIdentity(hostID: target.hostID, companionID: companionID)
            if hosts.active != target.hostID { _ = hosts.select(target.hostID) }
            Task { await companion.select(companionID) }
            // Match regular chat notifications (below) and Android: a notification replaces the detail so Back returns to the list.
            let route = HostRoute(host: target.hostID, route: .companion)
            openWhenStackIsFree([route])
            return
        }
        guard let workspace = target.workspaceID, let thread = target.threadID else { return }
        switch target.action {
        case .approve: ApprovalHandoff.put(host: target.hostID, workspace: workspace, thread: thread, .init(decision: .approve, turnID: target.turnID, callID: target.callID))
        case .deny: ApprovalHandoff.put(host: target.hostID, workspace: workspace, thread: thread, .init(decision: .deny, turnID: target.turnID, callID: target.callID))
        case .reply(let text): PromptHandoff.put(host: target.hostID, workspace: workspace, thread: thread, text: text)
        case .answer(let answer):
            let session = hosts.session(target.hostID)
            session?.questionAction = answer
            session?.questionRevision += 1
        case .open, .question: break
        }
        let route = HostRoute(host: target.hostID, route: .thread(workspace: workspace, thread: thread))
        openWhenStackIsFree([route], handoff: true)
    }

    /// A tapped download notice leads to the file's own screen, where a finished download is shared or
    /// saved and a stopped one goes on.
    private func openDownload() {
        guard !hosts.loading, inbox.download != nil, let target = inbox.takeDownload(), downloadPath(target) != nil else { return }
        settings = false
        devicesSheet = false
        insightsSheet = false
        companionSettings = false
        companionCreating = false
        hosts.showPairing(nil)
        waitingDownload = target
    }

    /// The file to open for a notice; nil when its download is gone or its screen is already open.
    private func downloadPath(_ target: DownloadTarget) -> String? {
        guard hosts.row(target.hostID) != nil,
              let path = hosts.downloads.path(target, view: hosts.session(target.hostID)?.store.downloads),
              !hosts.downloads.isOpen(target.hostID, path) else { return nil }
        return path
    }

    /// SwiftUI drops a sheet shown while another one is up or closing. The app's own sheets were just
    /// closed; one inside a chat may hold unsaved work, so the file opens once the user has closed it.
    private func showWaitingDownload() async {
        guard let target = waitingDownload else { return }
        while NavigationSlide.presenting() || NavigationSlide.running() != nil {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        }
        waitingDownload = nil
        // Much may have happened meanwhile.
        guard let path = downloadPath(target) else { return }
        downloadedFile = ViewerRequest(citation: FileCitation(path: path), hostID: target.hostID)
    }

    /// Shows a notification's route. SwiftUI drops a path change made in the same frame as another
    /// one (a Back or close just made), leaving the stack out of step with `path`, so the change waits
    /// for the next main-queue turn and, while a push or pop is sliding, for that slide to end. With
    /// `handoff`, a chat already on top takes the approval or reply instead of being pushed again.
    private func openWhenStackIsFree(_ target: [HostRoute], handoff: Bool = false) {
        whenStackIsFree {
            if handoff, let route = target.last, navigation.path.last == route {
                NotificationCenter.default.post(name: .verdeChatHandoff, object: nil)
            } else if navigation.path != target {
                navigation.path = target
            }
        }
    }

    /// Runs `action` on the next main-queue turn and, while a push or pop is sliding, once that
    /// slide ends: SwiftUI drops (or wedges) a path change or presentation made mid-slide.
    private func whenStackIsFree(_ action: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            if let slide = NavigationSlide.running(),
               slide.animate(alongsideTransition: nil, completion: { _ in MainActor.assumeIsolated { whenStackIsFree(action) } }) {
                return
            }
            action()
        }
    }

    private func recordLastActiveFromRoute() {
        guard let top = path.last else { return }
        if isCompanionRoute(top.route) {
            let targetID = companionSurface.selectedTarget?.companionID
                ?? companion.active?.id
            if let compID = targetID,
               let entry = unifiedRoster.find(hostID: top.host, companionID: compID),
               !entry.row.thread_id.isEmpty {
                let wsID = entry.row.workspace_id.isEmpty ? companionsWorkspaceID : entry.row.workspace_id
                let rec = LastActiveChatRecord(hostID: top.host, workspaceID: wsID, threadID: entry.row.thread_id, companionID: compID)
                lastActiveChat = rec
                LastActiveChatPrefs.save(rec)
            }
            return
        }
        if case .thread(let workspace, let thread) = top.route {
            let rec = LastActiveChatRecord(hostID: top.host, workspaceID: workspace, threadID: thread, companionID: nil)
            lastActiveChat = rec
            LastActiveChatPrefs.save(rec)
        }
    }

    /// Deep link (`verde://open?host_id=...&companion_id=...`) targeting a known companion opens directly
    /// on its authoritative home host without falling back to another host on revocation or unknown host.
    func openDeepLink(_ url: URL) -> Bool {
        // A browser's sign-in code only shows its request, over whatever is open.
        if let signIn, isSignInLink(url.absoluteString) {
            signIn.open(.link(url.absoluteString))
            return true
        }
        if let shareID = SharedShareQueue.parseShareURL(url) {
            if let batch = SharedShareQueue.loadBatch(id: shareID) {
                settings = false
                devicesSheet = false
                insightsSheet = false
                companionSettings = false
                companionCreating = false
                hosts.showPairing(nil)
                pendingShare?.cleanup()
                pendingShare = batch
            }
            return true
        }
        if isVerdeLink(url) {
            if let slug = verdeLinkSlug(url) {
                settings = false
                devicesSheet = false
                insightsSheet = false
                companionSettings = false
                companionCreating = false
                hosts.showPairing(nil)
                openLink = PendingVerdeLink(id: slug)
            }
            return true
        }
        guard let deep = parseVerdeOpenURL(url) else { return false }
        guard let hostRow = hosts.row(deep.hostID), !isCompanionHostRevoked(hostRow.view) else { return true }
        let roster = unifiedRoster
        let compID = deep.companionID
            ?? roster.findByThread(hostID: deep.hostID, workspaceID: deep.workspaceID, threadID: deep.threadID)?.row.id
        if let compID {
            companionSurface.flushActiveDraft()
            companionSurface.selectedTarget = CompanionIdentity(hostID: deep.hostID, companionID: compID)
            if hosts.active != deep.hostID { _ = hosts.select(deep.hostID) }
            Task { await companion.select(compID) }
            navigation.path = [HostRoute(host: deep.hostID, route: .companion)]
            return true
        }
        if let ws = deep.workspaceID, let th = deep.threadID {
            navigation.path = [HostRoute(host: deep.hostID, route: .thread(workspace: ws, thread: th))]
            return true
        }
        return false
    }

    var body: some View {
        lifecycleContent
        .task {
            lock.load()
            lock.phase(UIApplication.shared.applicationState == .active ? .active : .inactive)
            hosts.foreground(!lock.inactive && lock.loaded && !lock.locked)
            // Prefer the first path so new cores get start → network → foreground.
            monitor.start { state in
                hosts.network(state)
                hosts.begin()
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            hosts.begin()
        }
        .onOpenURL { url in
            if !openDeepLink(url) { hosts.open(url: url) }
        }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            if let url = activity.webpageURL, !openDeepLink(url) { hosts.open(url: url) }
        }
        // Settings, Devices and Machines & Usage show pairing over themselves.
        .accessibleSheet(item: Binding(get: { settings || devicesSheet || insightsSheet ? nil : hosts.pairing.map(PairingSheet.init) },
                             set: { hosts.showPairing($0?.id) })) { sheet in
            if let session = hosts.session(sheet.id) {
                PairingView(model: session) { hosts.showPairing(nil) }
            }
        }
        .task(id: waitingDownload) { await showWaitingDownload() }
        .accessibleSheet(item: $downloadedFile) { request in
            FileViewer(browse: request.hostID.map { browse.pinned($0) } ?? browse, workspaceID: "", citation: request.citation)
                .preferredColorScheme(appearance.resolvedScheme)
        }
        .accessibleSheet(item: $openLink, onDismiss: {
            if pairAfterLink { pairAfterLink = false; pairDevice() }
        }) { link in
            OpenLinkSheet(slug: link.id, hosts: hosts, browse: browse, pair: {
                pairAfterLink = true
                openLink = nil
            }, opened: { host, result in
                openLink = nil
                navigation.path = [HostRoute(host: host, route: .thread(workspace: result.workspace_id, thread: result.local_thread_id))]
            })
            .preferredColorScheme(appearance.resolvedScheme)
        }
        .accessibleSheet(item: $pendingShare, onDismiss: {
            pendingShare?.cleanup()
            pendingShare = nil
        }) { batch in
            ShareTargetSheet(
                batch: batch,
                hosts: hosts,
                browse: browse,
                roster: unifiedRoster,
                lastActive: lastActiveChat,
                onSent: { dest in
                    let before = navigation.path
                    let rec = LastActiveChatRecord(hostID: dest.hostID, workspaceID: dest.workspaceID, threadID: dest.threadID, companionID: dest.companionID)
                    lastActiveChat = rec
                    LastActiveChatPrefs.save(rec)
                    batch.cleanup()
                    pendingShare = nil
                    if let compID = dest.companionID {
                        companionSurface.flushActiveDraft()
                        companionSurface.selectedTarget = CompanionIdentity(hostID: dest.hostID, companionID: compID)
                        if hosts.active != dest.hostID { _ = hosts.select(dest.hostID) }
                        Task { await companion.select(compID) }
                        navigation.path = [HostRoute(host: dest.hostID, route: .companion)]
                    } else {
                        if hosts.active != dest.hostID { _ = hosts.select(dest.hostID) }
                        navigation.path = [HostRoute(host: dest.hostID, route: .thread(workspace: dest.workspaceID, thread: dest.threadID))]
                    }
                    // A chat already on screen stays there: it takes what the share left for it now.
                    if navigation.path == before { NotificationCenter.default.post(name: .verdeChatHandoff, object: nil) }
                },
                onDismiss: {
                    batch.cleanup()
                    pendingShare = nil
                }
            )
            .preferredColorScheme(appearance.resolvedScheme)
        }
        .modifier(SignInPrompts(model: signIn, hosts: hosts, lock: lock))
        .environment(signIn)
        .presentationAccessibilityRoot(covered: lock.covered)
        .environment(\.chatFindCovered, lock.covered)
    }
}

/// The background task that covers the core's background grace (`background` holds a ready host
/// connection for up to 30 s). Without it iOS suspends the app within seconds and the held socket
/// dies with it. Ends on return to the foreground, after 30 s, or when iOS says time is up; the
/// last two first send every host `background` with `grace_ms: 0` so the core closes the
/// connection before the app is suspended. Always ends the task.
@MainActor
final class GraceBackgroundTask {
    private var task: UIBackgroundTaskIdentifier = .invalid
    private var timeout: Task<Void, Never>?
    private var generation = 0

    func begin(_ hosts: HostsModel) {
        guard task == .invalid else { return }
        generation += 1
        let current = generation
        task = UIApplication.shared.beginBackgroundTask(withName: "verde-grace") { [weak self] in
            // Called on the main thread shortly before iOS suspends the app.
            MainActor.assumeIsolated { self?.expire(hosts, current) }
        }
        guard task != .invalid else {
            // No background time: close now rather than leave a socket iOS is about to freeze.
            Task { await hosts.endGrace() }
            return
        }
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            self?.expire(hosts, current)
        }
    }

    /// Back in the foreground: the core resumes the held connection on `foreground`.
    func end() {
        generation += 1
        finish()
    }

    private func expire(_ hosts: HostsModel, _ expected: Int) {
        guard expected == generation, task != .invalid else { return }
        timeout?.cancel()
        timeout = nil
        Task { [weak self] in
            await hosts.endGrace()
            guard let self, expected == self.generation else { return }
            self.finish()
        }
    }

    private func finish() {
        timeout?.cancel()
        timeout = nil
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

/// A push or pop sliding in one of the app's navigation stacks, in any visible window.
@MainActor enum NavigationSlide {
    static func running() -> UIViewControllerTransitionCoordinator? {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows where !window.isHidden {
                if let slide = running(in: window.rootViewController) { return slide }
            }
        }
        return nil
    }

    /// A sheet or another modal is over the app, or still closing.
    static func presenting() -> Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            .contains { !$0.isHidden && $0.rootViewController?.presentedViewController != nil }
    }

    /// The deepest navigation stack holds `screens` pushed screens over its root.
    static func shows(screens: Int) -> Bool {
        var deepest = 0
        func visit(_ controller: UIViewController?) {
            guard let controller else { return }
            if let stack = controller as? UINavigationController { deepest = max(deepest, stack.viewControllers.count) }
            controller.children.forEach(visit)
            visit(controller.presentedViewController)
        }
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows where !window.isHidden { visit(window.rootViewController) }
        }
        return deepest == screens + 1
    }

    private static func running(in controller: UIViewController?) -> UIViewControllerTransitionCoordinator? {
        guard let controller else { return nil }
        if let stack = controller as? UINavigationController, let slide = stack.transitionCoordinator { return slide }
        for child in controller.children {
            if let slide = running(in: child) { return slide }
        }
        return running(in: controller.presentedViewController)
    }
}
