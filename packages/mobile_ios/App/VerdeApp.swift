import SwiftUI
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
    @State private var push: PushRegistry
    @State private var companion: CompanionModel
    /// Companion voice (speech-to-text and spoken replies), shared by the bubble and the sheet.
    @State private var companionVoice: CompanionVoice
    /// Real-time voice conversation with the Companion.
    @State private var live: LiveVoice

    init() {
        SharedFile.cleanup()
        VerdeTheme.configure()
        let hosts = HostsModel.live(deviceLabel: UIDevice.current.name)
        let push = PushRegistry.live()
        push.hosts = hosts
        hosts.onPushChange = { [weak push] id in push?.hostChanged(id) }
        AppDelegate.registry = push
        PushInbox.shared.forward = { [weak hosts] target in
            guard let host = hosts?.session(target.hostID)?.host, let workspace = target.workspaceID,
                  let thread = target.threadID, let turn = target.turnID else { return }
            Task {
                try? await host.send(.push_received(EventPushReceived(now_ms: 0, wall_time_ms: 0, workspace_id: workspace,
                    thread_id: thread, turn_id: turn, kind: target.kind)))
            }
        }
        _hosts = State(initialValue: hosts)
        let browse = BrowseModel(hosts: hosts, cache: hosts.cache)
        _browse = State(initialValue: browse)
        let companion = CompanionModel(browse: browse)
        let voice = CompanionVoice()
        _companion = State(initialValue: companion)
        _companionVoice = State(initialValue: voice)
        _live = State(initialValue: LiveVoice(companion: companion, speech: voice))
        _push = State(initialValue: push)
    }

    var body: some Scene {
        WindowGroup { RootView(hosts: hosts, browse: browse, push: push, companion: companion, companionVoice: companionVoice, live: live) }
    }
}

private struct PairingSheet: Identifiable { let id: String }

/// Owns app-wide signals: scene phase → foreground/background, NWPathMonitor →
/// network_changed, and pairing links. HostsModel fans each out to every host core.
///
/// Mobile navigation v2: one chat list (all connected devices by default) and one content stack
/// whose entries carry their host. Under 700 points the list is the stack's root; from 700 it is a
/// column beside the content, and from 1000 the companion can open as a third pane. Width changes
/// only re-place the panes, so the path, filters, drafts and scroll survive them.
struct RootView: View {
    let hosts: HostsModel
    let browse: BrowseModel
    let push: PushRegistry
    let companion: CompanionModel
    let companionVoice: CompanionVoice
    let live: LiveVoice
    @State private var inbox = PushInbox.shared
    @Environment(\.scenePhase) private var scenePhase
    /// The content stack; each entry names the host that owns it.
    @State private var path: [HostRoute] = []
    /// The list's filter, kept across launches. Empty strings mean All.
    @AppStorage("chatList.device") private var filterDevice = ""
    @AppStorage("chatList.workspaceHost") private var filterWorkspaceHost = ""
    @AppStorage("chatList.workspaceID") private var filterWorkspaceID = ""
    @State private var listQuery = ""
    @State private var listSearching = false
    /// The width the shell has; drives the layout from outside its geometry reader too.
    @State private var windowWidth: CGFloat = 0
    /// The chat's Agents panel is open beside it: the list column steps aside.
    @State private var agentsPanelVisible = false
    /// The user hid the list column (for a full-width diff or terminal).
    @AppStorage("layout.sidebar.collapsed") private var sidebarCollapsed = false
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var monitor = NetworkMonitor()
    @State private var grace = GraceBackgroundTask()
    @State private var lock = AppLock()
    @State private var appearance = AppearanceSettings.shared
    /// Settings is a sheet at every width (no second, embedded copy).
    @State private var settings = false
    /// Settings › Devices on its own ("Manage devices…").
    @State private var devicesSheet = false
    /// Names a new device before its pairing sheet.
    @State private var addingDevice = false
    /// The user opened the companion: a sheet under 1000 points, a third pane from 1000. Only
    /// explicit user actions set this, so it never opens itself and a resize keeps it as it was.
    @State private var companionSheet = false
    /// The companion's panel, draft, reading position and browser, kept when it moves between
    /// the sheet and the third pane at 1000 points.
    @State private var companionSurface = CompanionSurfaceState()
    @State private var companionDetent: PresentationDetent = .medium
    @State private var companionSettings = false
    /// The New companion sheet.
    @State private var companionCreating = false
    /// Devices was asked for from the companion sheet: shown once that sheet has closed.
    @State private var devicesAfterCompanion = false
    /// Companion settings open on the Live voice keys (a Live error's repair).
    @State private var companionSettingsLive = false
    /// The Live call bar's captions and full view, shared with the companion sheet.
    @State private var livePill = LivePillState()

    private var filterBinding: Binding<ChatListFilter> {
        Binding(get: { ChatListFilter(stored: filterDevice, workspaceHost: filterWorkspaceHost, workspaceID: filterWorkspaceID) },
                set: { value in
                    filterDevice = value.device ?? ""
                    filterWorkspaceHost = value.workspace?.host ?? ""
                    filterWorkspaceID = value.workspace?.workspace ?? ""
                })
    }

    private var screenActions: BrowseActions {
        BrowseActions(hosts: { devicesSheet = true }, pair: { pairDevice() })
    }

    @ViewBuilder private var shell: some View {
        GeometryReader { geometry in
            let panes = panesFor(width: geometry.size.width)
            ZStack(alignment: .leading) {
                ContentStack(browse: browse, actions: screenActions, path: $path) { stackRoot(docked: panes.tier.docked) }
                    .padding(.leading, panes.contentLeading).padding(.trailing, panes.contentTrailing)
                // I12-10: a hidden list column leaves the tree entirely (no disabled controls for VoiceOver).
                if panes.showsChats {
                    chatList(column: true)
                        .frame(width: panes.sidebar)
                        .overlay(alignment: .trailing) { Rectangle().fill(VerdeTheme.border).frame(width: 1) }
                        // Typing in the composer shouldn't squeeze the list beside it.
                        .ignoresSafeArea(.keyboard, edges: .bottom)
                        .transition(.move(edge: .leading))
                }
                if panes.mossVisible {
                    CompanionPane(name: companion.active?.name ?? "Companion", close: { companionSheet = false }) {
                        companionScreen(pane: true)
                    }
                    .frame(width: panes.mossWidth)
                    .overlay(alignment: .leading) { Rectangle().fill(VerdeTheme.border).frame(width: 1) }
                    .offset(x: panes.mossLeading)
                }
                if companion.available {
                    // Keeps the companion polled and hosts its sheets; the floating bubble itself is
                    // gone (the list header's avatar is the one entry).
                    CompanionBubbleLayer(model: companion, voice: companionVoice, live: live, sheetOpen: companionSheet, visible: false,
                                         docked: true, open: { companionSheet = true }, settings: { companionSettings = true })
                        .zIndex(3)
                        .accessibleSheet(isPresented: Binding(get: { companionSheet && !AdaptiveTier(width: windowWidth).companionPane },
                                                    // Growing past 1000 hands the companion to the pane; only a dismissal closes it.
                                                    set: { if !$0 && !AdaptiveTier(width: windowWidth).companionPane { companionSheet = false } }),
                                         onDismiss: {
                                             if devicesAfterCompanion { devicesAfterCompanion = false; devicesSheet = true }
                                         }) {
                            companionScreen(pane: false)
                            // The setup card and accessible composer cannot share a medium sheet.
                            // Keep it large while the card is visible, including after a drag down.
                            .presentationDetents(companionNeedsLargeSheet ? [.large] : [.medium, .large],
                                                 selection: $companionDetent)
                            .onChange(of: companionNeedsLargeSheet, initial: true) { _, needsLarge in
                                if needsLarge { companionDetent = .large }
                            }
                            .presentationDragIndicator(.visible)
                            .preferredColorScheme(appearance.resolvedScheme)
                        }
                        .accessibleSheet(isPresented: $companionSettings) {
                            CompanionSettings(model: companion, browse: browse, focusLiveVoice: companionSettingsLive).preferredColorScheme(appearance.resolvedScheme)
                        }
                }
            }
            .animation(reducedMotion || appearance.reducedMotion ? nil : .easeOut(duration: 0.2), value: sidebarCollapsed)
            .animation(reducedMotion || appearance.reducedMotion ? nil : .easeOut(duration: 0.2), value: companionSheet)
            .environment(\.agentsPanelVisibility, { agentsPanelVisible = $0 })
            .environment(\.openWorkspaceDrawer, { sidebarCollapsed = false })
            .environment(\.companionLauncher, companionLauncher)
            .environment(\.companionEntry, companionEntry)
            .environment(\.adaptive, AdaptiveContext(tier: panes.tier, slotVisible: panes.showsChats,
                                                     contentWidth: geometry.size.width - panes.contentLeading - panes.contentTrailing))
            .onChange(of: geometry.size.width, initial: true) { _, width in windowWidth = width }
            .onChange(of: companionSettings) { _, open in if !open { companionSettingsLive = false } }
            .onChange(of: companionSheet) { _, open in
                // A Live error shown in the companion goes away with it.
                if !open && live.failure != nil { live.dismissFailure() }
            }
            // The active companion's chat keeps streaming beside whatever chat has focus (`chat_watch`).
            .onChange(of: companionWatchKey, initial: true) { _, _ in Task { await companion.updateWatch() } }
            // The companion's own chats stay out of the list and History only once the core holds the
            // roster; read it as soon as the host is ready, not only when the companion polls.
            .task(id: rosterKey) {
                if browse.state.host?.phase == "ready" { await companion.refresh() }
            }
            // A removed device resets the filter to All and drops its routes (no stale screens).
            .onChange(of: hostIDs) { _, ids in hostsChanged(ids) }
            // A scoped workspace its device no longer lists resets the scope.
            .onChange(of: scopeMissing) { _, missing in
                if missing { filterWorkspaceHost = ""; filterWorkspaceID = "" }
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
                                              manageDevices: { devicesSheet = true }, pair: { pairDevice() },
                                              hideList: column ? { sidebarCollapsed = true } : nil))
    }

    /// Re-reads the companion roster when the host or its phase changes (kept out of the body so the
    /// type checker stays fast on CI).
    private var rosterKey: String {
        let host: String = browse.hostID ?? ""
        let phase: String = browse.state.host?.phase ?? ""
        return host + "/" + phase
    }

    private var hostIDs: [String] { hosts.catalog.hosts.map(\.id) }

    private var scopeMissing: Bool {
        guard !filterWorkspaceHost.isEmpty, !filterWorkspaceID.isEmpty else { return false }
        let state = browse.pinned(filterWorkspaceHost).state
        guard state.hasSynced, let items = state.workspaces?.items else { return false }
        return !items.contains { $0.workspace_id == filterWorkspaceID }
    }

    private func hostsChanged(_ ids: [String]) {
        guard !hosts.loading else { return }
        if !filterDevice.isEmpty && !ids.contains(filterDevice) { filterDevice = "" }
        if !filterWorkspaceHost.isEmpty && !ids.contains(filterWorkspaceHost) { filterWorkspaceHost = ""; filterWorkspaceID = "" }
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
        guard companion.available else { return nil }
        return CompanionLauncher(model: companion, open: { openCompanion() }, create: { companionCreating = true })
    }

    /// The list header's avatar (and, under 700 points, the pushed screens' bars).
    private var companionEntry: CompanionHeaderEntry? {
        guard companion.available else { return nil }
        return CompanionHeaderEntry(model: companion, voice: companionVoice, live: live,
                                    open: { openCompanion() }, settings: { companionSettings = true })
    }

    /// The avatar opens the companion; beside the content (1000 points and up) it toggles the pane.
    private func openCompanion() {
        if currentPanes.tier.companionPane { companionSheet.toggle() } else { companionSheet = true }
    }

    private func panesFor(width: CGFloat) -> AdaptivePanes {
        AdaptivePanes(width: width, sidebarCollapsed: sidebarCollapsed || agentsPanelVisible, mossOpen: companionSheet && companion.available,
                      sidebarWidth: adaptiveSidebarWidth(dynamicTypeSize, window: width),
                      // The companion's header and chips need more room at the accessibility sizes.
                      mossPaneWidth: dynamicTypeSize.isAccessibilitySize ? 400 : AdaptivePanes.mossPaneWidth)
    }
    private var currentPanes: AdaptivePanes { panesFor(width: windowWidth) }

    private var companionNeedsLargeSheet: Bool {
        dynamicTypeSize >= .xxLarge && !live.active && live.failure != nil && live.failureNeedsSetup
    }

    /// Changes when the companion chat to keep live changes (kept out of the body for the type checker).
    private var companionWatchKey: String {
        guard let target = companion.watchTarget else { return "" }
        return [target.host, target.workspace, target.thread].joined(separator: "/")
    }

    /// The companion runs on the main (selected) host; its routes open there.
    private func openCompanionRoute(_ route: BrowseRoute, pane: Bool) {
        guard let host = hosts.active else { return }
        if !pane { companionSheet = false }
        openRoute(HostRoute(host: host, route: route))
    }

    /// In a sheet, opening a chat closes the companion so the chat can be seen; as a pane it stays.
    private func companionScreen(pane: Bool) -> some View {
        CompanionSheet(model: companion, browse: browse, voice: companionVoice, live: live, pill: livePill, open: { route in
            openCompanionRoute(route, pane: pane)
        }, showHome: {
            if !pane { companionSheet = false }
            path = []
        }, onHosts: {
            if pane { devicesSheet = true } else { devicesAfterCompanion = true; companionSheet = false }
        }, surface: companionSurface, openOnDevice: { route in
            if !pane { companionSheet = false }
            openRoute(route)
        })
    }

    /// Replaces the content beside the list column without a push animation; pushes otherwise.
    private func openRoute(_ route: HostRoute) {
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
        .background(LiveCallBar(live: live, companion: companion, pill: livePill, call: live.active || (live.failure != nil && !companionSheet), covered: lock.covered,
                                prepare: prepareLiveTarget, present: presentLiveTarget).frame(width: 0, height: 0))
        .accessibleSheet(isPresented: $settings) { AppSettings(lock: lock, browse: browse, push: push) }
        .accessibleSheet(isPresented: $devicesSheet) {
            HostsScreen(model: hosts, onDone: { devicesSheet = false }).preferredColorScheme(appearance.resolvedScheme)
        }
        .accessibleSheet(isPresented: $companionCreating) {
            CompanionCreateSheet(model: companion, browse: browse).preferredColorScheme(appearance.resolvedScheme)
        }
        .modifier(AddHostAlert(model: hosts, isPresented: $addingDevice))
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
        .onChange(of: hosts.loading) { _, _ in openNotification() }
        .onChange(of: visibleThreads, initial: true) { _, keys in VisibleThread.shared.set(keys) }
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

    /// The chats on screen (`host/workspace/thread`) for foreground notification suppression.
    private var visibleThreads: [String] {
        let panes = currentPanes
        var keys: [String] = []
        // The companion sheet shows the companion's own chat, over the main one; its pane sits beside it.
        if companionSheet {
            if let key = companion.visibleKey() { keys.append(key) }
            if !panes.tier.companionPane { return keys }
        }
        guard !settings, !devicesSheet, let top = path.last, case .thread(let workspace, let thread) = top.route else { return keys }
        keys.append([top.host, workspace, thread].joined(separator: "/"))
        return keys
    }

    /// The call bar's full view or voice settings: closes the app's own sheets over where it opens
    /// (the bar then waits for them to go) and reports what it opens over.
    private func prepareLiveTarget(_ target: LiveBarTarget) -> LiveBarBase {
        if target == .fullView { livePill.expanded = true }
        if companionSheet && currentPanes.mossVisible {
            // The pane is part of the app's main content, so everything over the app closes.
            settings = false
            devicesSheet = false
            companionSettings = false
            if hosts.pairing != nil { hosts.showPairing(nil) }
            livePill.closeSheetChildren()
            return .companionPane
        }
        if companionSheet {
            livePill.closeSheetChildren()
            return .companionSheet
        }
        if target == .voiceSettings && companionSettings { return .handled }
        settings = false
        devicesSheet = false
        companionSettings = false
        if hosts.pairing != nil { hosts.showPairing(nil) }
        return .app
    }

    private func presentLiveTarget(_ target: LiveBarTarget, over base: LiveBarBase) {
        switch (target, base) {
        case (.fullView, .app): companionSheet = true
        case (.voiceSettings, .app): companionSettingsLive = true; companionSettings = true
        case (.voiceSettings, .companionSheet), (.voiceSettings, .companionPane): livePill.openVoiceSettings()
        default: break
        }
    }

    /// A tapped notification or action opens its chat on the host that sent it (the route carries
    /// the host, so nothing switches), handing any approval or reply to the chat screen. Back then
    /// returns to the list with its filters unchanged.
    private func openNotification() {
        guard !hosts.loading, inbox.pending != nil, let target = inbox.take(), hosts.row(target.hostID) != nil else { return }
        settings = false
        devicesSheet = false
        companionSettings = false
        // R9.4: shown as a companion (its own turn, or a crew chat reporting to it), so the tap
        // opens that companion, never the crew child thread. Companions run on the main host.
        if let companionID = target.opensCompanion {
            if hosts.active != target.hostID { _ = hosts.select(target.hostID) }
            Task { await companion.select(companionID) }
            companionSheet = true
            return
        }
        guard let workspace = target.workspaceID, let thread = target.threadID else { return }
        switch target.action {
        case .approve: ApprovalHandoff.put(host: target.hostID, workspace: workspace, thread: thread, .init(decision: .approve, turnID: target.turnID))
        case .deny: ApprovalHandoff.put(host: target.hostID, workspace: workspace, thread: thread, .init(decision: .deny, turnID: target.turnID))
        case .reply(let text): PromptHandoff.put(host: target.hostID, workspace: workspace, thread: thread, text: text)
        case .open: break
        }
        // The companion beside the chat doesn't cover it, so it stays as the user left it.
        if !currentPanes.tier.companionPane { companionSheet = false }
        let route = HostRoute(host: target.hostID, route: .thread(workspace: workspace, thread: thread))
        if path.last == route {
            NotificationCenter.default.post(name: .verdeChatHandoff, object: nil)
        } else {
            path = [route]
        }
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
        .onOpenURL { url in hosts.open(url: url) }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            if let url = activity.webpageURL { hosts.open(url: url) }
        }
        // Settings and Devices show the pairing sheet over themselves.
        .accessibleSheet(item: Binding(get: { settings || devicesSheet ? nil : hosts.pairing.map(PairingSheet.init) },
                             set: { hosts.showPairing($0?.id) })) { sheet in
            if let session = hosts.session(sheet.id) {
                PairingView(model: session) { hosts.showPairing(nil) }
            }
        }
        .presentationAccessibilityRoot(covered: lock.covered)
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
