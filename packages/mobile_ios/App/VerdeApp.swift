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

enum RootTab: Hashable {
    /// R2.3: the Companions tab, first in the bottom bar.
    case companions
    case home, workspaces, hosts
    /// Settings in the content pane beside a permanent sidebar (I11-6); a sheet otherwise.
    case settings
    /// Home and Workspaces show the browse stack (chats, files, changes); the others replace it.
    var showsBrowse: Bool { self == .home || self == .workspaces }
}

private struct PairingSheet: Identifiable { let id: String }

/// Owns app-wide signals: scene phase → foreground/background, NWPathMonitor →
/// network_changed, and pairing links. HostsModel fans each out to every host core.
struct RootView: View {
    let hosts: HostsModel
    let browse: BrowseModel
    let push: PushRegistry
    let companion: CompanionModel
    let companionVoice: CompanionVoice
    let live: LiveVoice
    @State private var inbox = PushInbox.shared
    /// A notification's chat, opened once the host switch has cleared the old routes.
    @State private var routeAfterSwitch: BrowseRoute?
    /// R9.4: a tapped companion notification's companion, opened by the Companions tab.
    @State private var companionRequest: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: RootTab = .home
    @State private var path: [BrowseRoute] = []
    @State private var drawer = false
    @GestureState private var drawerSwiping = false
    /// The width the shell has; drives the layout from outside its geometry reader too.
    @State private var windowWidth: CGFloat = 0
    /// The user hid the permanent sidebar (for a full-width diff or terminal).
    @State private var agentsPanelVisible = false
    @AppStorage("layout.sidebar.collapsed") private var sidebarCollapsed = false
    /// The chat list is showing over Moss in the sidebar slot; Moss stays open behind it.
    @State private var chatsPeek = false
    /// Drawer scope (nil = All Workspaces); survives drawer open/close, resets per host.
    @State private var workspaceScope: String?
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var monitor = NetworkMonitor()
    @State private var grace = GraceBackgroundTask()
    @State private var lock = AppLock()
    @State private var appearance = AppearanceSettings.shared
    @State private var settings = false
    @State private var settingsAfterDrawer = false
    /// The user opened Moss: a sheet on narrow windows, a pane on wide ones. Only explicit user
    /// actions set this, so Moss never opens itself and a resize keeps it as it was.
    @State private var companionSheet = false
    @State private var companionDetent: PresentationDetent = .medium
    @State private var companionSettings = false
    /// The New companion sheet, from the Companions row, Home's card or their "+".
    @State private var companionCreating = false
    /// A companion entry point tapped in the phone drawer: shown once the drawer has closed.
    @State private var companionAfterDrawer: CompanionAfterDrawer?
    @AppStorage(CompanionLookPrefs.showEntryPointsKey) private var showCompanionShortcuts = CompanionLookPrefs.showEntryPointsDefault
    /// Companion settings open on the Live voice keys (a Live error's repair).
    @State private var companionSettingsLive = false
    /// The Live call bar's captions and full view, shared with the Companion sheet.
    @State private var livePill = LivePillState()
    /// The software keyboard is up: the floating bubble steps aside.
    @State private var keyboardUp = false

    @ViewBuilder private var shell: some View {
        let actions = BrowseActions(hosts: { tab = .hosts }, pair: {
            tab = .hosts
            hosts.showPairing(hosts.active)
        })
        GeometryReader { geometry in
            let panes = panesFor(width: geometry.size.width)
            ZStack(alignment: .leading) {
                Group {
                    if tab == .hosts { HostsScreen(model: hosts) { tab = .home; path = [] } }
                    else if tab == .companions { companionsTab }
                    else if tab == .settings { AppSettings(lock: lock, browse: browse, push: push, embedded: true) }
                    else {
                        BrowseStack(model: browse, actions: actions, path: $path) {
                            if tab == .home { HomeScreen(model: browse, actions: actions) }
                            else { WorkspacesScreen(model: browse, actions: actions) }
                        }
                    }
                }.allowsHitTesting(!drawer).accessibilityHidden(drawer)
                .environment(\.companionEntry, companionEntry(dockShown: (panes.tier.docked && panes.showsChats) || panes.mossVisible))
                .environment(\.companionBubbleShown, floatingBubble(docked: panes.tier.docked))
                .padding(.leading, panes.contentLeading).padding(.trailing, panes.contentTrailing)
                // I12-10: a hidden sidebar leaves the tree entirely (no disabled controls for VoiceOver).
                if panes.tier.docked && panes.showsChats {
                    workspaceDrawer(permanent: true, width: panes.sidebar)
                        .frame(width: panes.sidebar)
                        .overlay(alignment: .trailing) { Rectangle().fill(VerdeTheme.border).frame(width: 1) }
                        // Typing in the composer shouldn't squeeze the list beside it.
                        .ignoresSafeArea(.keyboard, edges: .bottom)
                        .transition(.move(edge: .leading))
                }
                if panes.mossOverlay {
                    // I12-1: too narrow to sit beside the content, Moss owns the screen: a scrim, then Moss.
                    Color.black.opacity(0.4).ignoresSafeArea().onTapGesture { companionSheet = false }
                        .accessibilityLabel("Close companion").accessibilityAddTraits(.isButton)
                }
                if panes.mossMounted {
                    CompanionPane(name: companion.active?.name ?? "Companion", inSlot: panes.mossInSlot,
                                  showChats: { chatsPeek = true }, close: { companionSheet = false }) {
                        companionScreen(docked: true)
                    }
                    .frame(width: panes.mossWidth)
                    .overlay(alignment: .leading) { Rectangle().fill(VerdeTheme.border).frame(width: 1) }
                    .offset(x: panes.mossLeading)
                    .adaptivePaneHidden(!panes.mossVisible)
                }
                if companion.available {
                    CompanionBubbleLayer(model: companion, voice: companionVoice, live: live, sheetOpen: companionSheet, visible: floatingBubble(docked: panes.tier.docked),
                                         docked: panes.tier.docked, open: { companionSheet = true }, settings: { companionSettings = true })
                        .zIndex(3)
                        .accessibleSheet(isPresented: Binding(get: { companionSheet && !AdaptiveTier(width: windowWidth).docked },
                                                    // Growing past the threshold hands Moss to the pane; only a dismissal closes it.
                                                    set: { if !$0 && !AdaptiveTier(width: windowWidth).docked { companionSheet = false } })) {
                            companionScreen(docked: false)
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
            .animation(reducedMotion || appearance.reducedMotion ? nil : .easeOut(duration: 0.2), value: drawer)
            .animation(reducedMotion || appearance.reducedMotion ? nil : .easeOut(duration: 0.2), value: sidebarCollapsed)
            .animation(reducedMotion || appearance.reducedMotion ? nil : .easeOut(duration: 0.2), value: chatsPeek)
            .animation(reducedMotion || appearance.reducedMotion ? nil : .easeOut(duration: 0.2), value: companionSheet)
            .environment(\.agentsPanelVisibility, { agentsPanelVisible = $0 })
            .environment(\.openWorkspaceDrawer, {
                if currentPanes.tier.docked {
                    sidebarCollapsed = false
                    // The sidebar wins when both can't fit beside the chat: Moss closes.
                    if currentPanes.sidebarYieldsToMoss { companionSheet = false }
                } else { drawer = true }
            })
            .environment(\.companionLauncher, companionLauncher)
            .environment(\.adaptive, AdaptiveContext(tier: panes.tier, slotVisible: panes.contentLeading > 0,
                                                     contentWidth: geometry.size.width - panes.contentLeading - panes.contentTrailing))
            .onChange(of: geometry.size.width, initial: true) { _, width in windowWidth = width }
            .onChange(of: panes.tier.docked) { _, docked in if docked { drawer = false } }
            .onChange(of: companionSettings) { _, open in if !open { companionSettingsLive = false } }
            .onChange(of: companionSheet) { _, open in
                if !open { chatsPeek = false }
                // A Live error shown in the Companion goes away with it.
                if !open && live.failure != nil { live.dismissFailure() }
            }
            .onChange(of: browse.hostID) { workspaceScope = nil }
            // The active companion's chat keeps streaming beside whatever chat has focus (`chat_watch`).
            .onChange(of: companionWatchKey, initial: true) { _, _ in Task { await companion.updateWatch() } }
            // The tab went away (shortcuts off, or a host without companions): back to Home.
            .onChange(of: companionTabShown) { _, shown in if !shown && tab == .companions { tab = .home } }
            // The companion's own chats stay out of Home, the drawer and History only once the core
            // holds the roster; read it as soon as the host is ready, not only when the bubble polls
            // (a hidden bubble never polls, and the first poll can come seconds after launch).
            .task(id: rosterKey) {
                if browse.state.host?.phase == "ready" { await companion.refresh() }
            }
            .onChange(of: browse.state.workspaces?.items.map(\.workspace_id)) { _, ids in
                if let scope = workspaceScope, let ids, !ids.contains(scope) { workspaceScope = nil }
            }
            .background(VerdeTheme.background.ignoresSafeArea())
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
        }
    }

    /// Re-reads the companion roster when the host or its phase changes (kept out of the body so the
    /// type checker stays fast on CI).
    private var rosterKey: String {
        let host: String = browse.hostID ?? ""
        let phase: String = browse.state.host?.phase ?? ""
        return host + "/" + phase
    }

    /// The floating bubble: only on the top-level lists, never over the keyboard.
    private func floatingBubble(docked: Bool) -> Bool {
        companion.available && bubbleVisible && !docked && !keyboardUp && floatingBubbleAllowed(tab: tab, pathDepth: path.count)
    }

    /// Pushed screens dock the companion in their top bar (wide windows dock it in the sidebar).
    /// I12-11: one companion entry per layout: the sidebar's dock while it shows, else the header avatar.
    /// The Companions row, Home's create card and their "+": open the sheet (or pane), or New companion.
    /// From the phone drawer they wait for it to close, as Settings does.
    private var companionLauncher: CompanionLauncher? {
        guard companion.available else { return nil }
        return CompanionLauncher(model: companion, open: {
            if drawer { companionAfterDrawer = .open; drawer = false } else { companionSheet = true; chatsPeek = false }
        }, create: {
            if drawer { companionAfterDrawer = .create; drawer = false } else { companionCreating = true }
        })
    }

    private func companionEntry(dockShown: Bool) -> CompanionHeaderEntry? {
        guard companion.available, !dockShown else { return nil }
        return CompanionHeaderEntry(model: companion, voice: companionVoice, live: live,
                              open: { companionSheet = true }, settings: { companionSettings = true })
    }

    private func panesFor(width: CGFloat) -> AdaptivePanes {
        AdaptivePanes(width: width, sidebarCollapsed: sidebarCollapsed || agentsPanelVisible, mossOpen: companionSheet && companion.available, chatsPeek: chatsPeek,
                      sidebarWidth: adaptiveSidebarWidth(dynamicTypeSize, window: width),
                      // Moss's header and chips need more room at the accessibility sizes.
                      mossPaneWidth: dynamicTypeSize.isAccessibilitySize ? 400 : AdaptivePanes.mossPaneWidth)
    }
    private var currentPanes: AdaptivePanes { panesFor(width: windowWidth) }

    private var companionNeedsLargeSheet: Bool {
        dynamicTypeSize >= .xxLarge && !live.active && live.failure != nil && live.failureNeedsSetup
    }

    /// The overlay drawer on narrow windows, the permanent sidebar on wide ones.
    /// R2.3: the Companions tab (cards and the full companion screen). Chats open in the browse stack.
    private var companionsTab: some View {
        CompanionsTabScreen(model: companion, browse: browse, voice: companionVoice, live: live, open: { route in
            tab = .home
            openRoute(route)
        }, settings: { companionSettings = true }, create: { companionCreating = true }, onHosts: { tab = .hosts },
        request: $companionRequest)
    }

    /// Changes when the companion chat to keep live changes (kept out of the body for the type checker).
    private var companionWatchKey: String {
        guard let target = companion.watchTarget else { return "" }
        return [target.host, target.workspace, target.thread].joined(separator: "/")
    }

    /// The tab shows while the host serves companions and "Show Companions shortcuts" is on.
    private var companionTabShown: Bool {
        companionEntryVisibility(showShortcuts: showCompanionShortcuts, available: companion.available,
                                 companionCount: companion.list?.companions.count).tab
    }

    private func workspaceDrawer(permanent: Bool, width: CGFloat) -> some View {
        WorkspaceDrawer(browse: browse, selected: path.last, tab: tab, scope: $workspaceScope, close: {
            drawer = false
            if permanent { if chatsPeek { chatsPeek = false } else { sidebarCollapsed = true } }
        }, open: { route in
            if !tab.showsBrowse { tab = .home }
            openRoute(route)
            drawer = false
        }, root: { next in tab = next; path = []; drawer = false }, settings: {
            // I11-6: beside a permanent sidebar Settings opens in the content pane like the other tabs.
            if permanent { tab = .settings; path = [] } else { settingsAfterDrawer = true }
            drawer = false
        },
        permanent: permanent, dock: permanent && companion.available ? AnyView(companionDock) : nil, width: width)
        .environment(\.companionLauncher, companionLauncher)
    }

    /// Keep the custom drawer in a native modal layer, so UIKit navigation wrappers
    /// behind it are excluded from accessibility along with the SwiftUI content.
    private var phoneDrawer: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Color.black.opacity(0.5).ignoresSafeArea()
                    .onTapGesture { drawer = false }
                    .accessibilityLabel("Close workspace drawer").accessibilityAddTraits(.isButton)
                workspaceDrawer(permanent: false, width: min(380, geometry.size.width * 0.92))
                    .frame(width: min(380, geometry.size.width * 0.92))
                    // Cancel button tracking once a horizontal drag is underway, so releasing
                    // a swipe over a chat cannot also activate its row. Vertical drags scroll.
                    .disabled(drawerSwiping)
                    .simultaneousGesture(DragGesture(minimumDistance: 20).updating($drawerSwiping) { gesture, swiping, _ in
                        swiping = gesture.translation.width < -20 && abs(gesture.translation.width) > abs(gesture.translation.height) * 1.5
                    }.onEnded { gesture in
                        if gesture.translation.width < -60 && abs(gesture.translation.width) > abs(gesture.translation.height) * 1.5 {
                            drawer = false
                        }
                    })
            }
        }
        .presentationBackground(.clear)
        .preferredColorScheme(appearance.resolvedScheme)
    }

    private var companionDock: some View {
        CompanionDock(model: companion, voice: companionVoice, live: live, open: companionSheet, toggle: {
            // The row opens the shown (active) companion's full-screen chat, as Companions > name does,
            // through the same request a companion notification uses (no stacked screens).
            if let id = companion.active?.id {
                companionSheet = false
                companionSettings = false
                drawer = false
                tab = .companions
                companionRequest = id
                return
            }
            // No companion yet: Moss explains loading or offers to create one.
            if companionSheet && AdaptiveTier(width: windowWidth).docked { companionSheet = false }
            else { companionSheet = true; chatsPeek = false }
        }, reveal: {
            companionSheet = true
            chatsPeek = false
        }, settings: { companionSettings = true })
    }

    /// In a sheet, opening a chat closes Moss so the chat can be seen; beside the chat Moss stays.
    private func companionScreen(docked: Bool) -> some View {
        CompanionSheet(model: companion, browse: browse, voice: companionVoice, live: live, pill: livePill, open: { route in
            if !docked { companionSheet = false }
            if !tab.showsBrowse { tab = .home }
            drawer = false
            openRoute(route)
        }, showHome: {
            if !docked { companionSheet = false }
            drawer = false
            tab = .home
            path = []
        }, onHosts: {
            if !docked { companionSheet = false }
            tab = .hosts
        })
    }

    /// Replaces the content beside a permanent sidebar without a push animation; pushes otherwise.
    private func openRoute(_ route: BrowseRoute) {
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
        .accessibleFullScreenCover(isPresented: $drawer, onDismiss: {
            if settingsAfterDrawer { settingsAfterDrawer = false; settings = true }
            switch companionAfterDrawer {
            case .open?: companionSheet = true; chatsPeek = false
            case .create?: companionCreating = true
            case nil: break
            }
            companionAfterDrawer = nil
        }) { phoneDrawer }
        .accessibleSheet(isPresented: $settings) { AppSettings(lock: lock, browse: browse, push: push) }
        .accessibleSheet(isPresented: $companionCreating) {
            CompanionCreateSheet(model: companion, browse: browse).preferredColorScheme(appearance.resolvedScheme)
        }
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
        .onChange(of: hosts.active) { _, _ in
            live.end()
            // Routes belong to the previous host's projections.
            path = routeAfterSwitch.map { [$0] } ?? []
            routeAfterSwitch = nil
            drawer = false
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
        // The Companion sheet shows the companion's own chat, over the main one; its pane sits beside it.
        if companionSheet {
            if !panes.tier.docked || panes.mossVisible, let key = companion.visibleKey() { keys.append(key) }
            if !panes.tier.docked { return keys }
        }
        guard tab.showsBrowse, !drawer, !settings, let host = hosts.active,
              case .thread(let workspace, let thread)? = path.last else { return keys }
        keys.append([host, workspace, thread].joined(separator: "/"))
        return keys
    }

    /// The bubble stays out of the drawer and off the companion's own chat screen.
    private var bubbleVisible: Bool {
        guard !drawer, !settings, !companionSettings else { return false }
        if let conversation = companion.conversation, tab.showsBrowse,
           case .thread(let workspace, let thread)? = path.last,
           workspace == conversation.workspace, thread == conversation.thread { return false }
        return true
    }

    /// The call bar's full view or voice settings: closes the app's own sheets over where it opens
    /// (the bar then waits for them to go) and reports what it opens over.
    private func prepareLiveTarget(_ target: LiveBarTarget) -> LiveBarBase {
        if target == .fullView { livePill.expanded = true }
        drawer = false
        if companionSheet && currentPanes.tier.docked {
            // The pane is part of the app's main content, so everything over the app closes.
            chatsPeek = false
            settings = false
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

    /// A tapped notification or action: switch to its host and open the chat, handing any
    /// approval or reply to the chat screen.
    private func openNotification() {
        guard !hosts.loading, inbox.pending != nil, let target = inbox.take(), hosts.row(target.hostID) != nil else { return }
        // R9.4: shown as a companion (its own turn, or a crew chat reporting to it), so the tap
        // opens that companion's chat in the Companions tab, never the crew child thread.
        if let companionID = target.opensCompanion {
            settings = false
            drawer = false
            if !currentPanes.tier.docked { companionSheet = false }
            companionSettings = false
            tab = .companions
            companionRequest = companionID
            if hosts.active != target.hostID { routeAfterSwitch = nil; _ = hosts.select(target.hostID) }
            return
        }
        var route: BrowseRoute?
        if let workspace = target.workspaceID, let thread = target.threadID {
            route = .thread(workspace: workspace, thread: thread)
            switch target.action {
            case .approve: ApprovalHandoff.put(host: target.hostID, workspace: workspace, thread: thread, .init(decision: .approve, turnID: target.turnID))
            case .deny: ApprovalHandoff.put(host: target.hostID, workspace: workspace, thread: thread, .init(decision: .deny, turnID: target.turnID))
            case .reply(let text): PromptHandoff.put(host: target.hostID, workspace: workspace, thread: thread, text: text)
            case .open: break
            }
        }
        settings = false
        drawer = false
        // Moss beside the chat doesn't cover it, so it stays as the user left it.
        if !currentPanes.tier.docked { companionSheet = false }
        companionSettings = false
        if !tab.showsBrowse { tab = .home }
        if hosts.active != target.hostID {
            routeAfterSwitch = route
            if !hosts.select(target.hostID) { routeAfterSwitch = nil }
        } else if let route {
            if path.last != route { path = [route] }
            NotificationCenter.default.post(name: .verdeChatHandoff, object: nil)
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
        .accessibleSheet(item: Binding(get: { hosts.pairing.map(PairingSheet.init) },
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

/// What a companion entry point tapped in the phone drawer opens once the drawer is gone.
enum CompanionAfterDrawer: Equatable { case open, create }
