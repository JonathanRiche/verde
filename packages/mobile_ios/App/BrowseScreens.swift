import SwiftUI
import UIKit

enum BrowseRoute: Hashable {
    case workspace(String)
    case history
    case newChat(String?)
    case addWorkspace
    case thread(workspace: String, thread: String)
    case subagent(workspace: String, thread: String, refs: [String])
    case terminal(workspace: String, terminal: String)
    /// Each push is a distinct new session request.
    case newTerminal(workspace: String, request: UUID)
    /// Workspace explorer: uncommitted changes, the file tree, one changed file's diff (repository
    /// root and repo-relative path), and a Files-tab file (root id, root-relative path, and the
    /// informational absolute path, possibly empty).
    case changes(String)
    case files(String)
    /// `chat`: the Changes chat filter, where a Comment on the diff goes first.
    case patch(workspace: String, root: String, path: String, chat: String? = nil)
    case workspaceFile(workspace: String, root: String, path: String, absolute: String)
    /// The active companion's full-size chat (on its authoritative home host), a destination like any chat.
    case companion
    /// A specific companion on `HostRoute.host` (used when opening from the unified list across hosts).
    case companionTarget(String)
    /// The unified selectable list of all accessible companions across connected daemons.
    case companionsList
    /// Everything that waits for the user on every paired host. `HostRoute.host` only names where it
    /// was opened from.
    case needsYou
}

/// The companion's full-size screen for `.companion` / `.companionTarget`, built by the root view.
private struct CompanionDestinationKey: EnvironmentKey { static let defaultValue: (@MainActor (String, String?) -> AnyView)? = nil }
private struct CompanionsListDestinationKey: EnvironmentKey { static let defaultValue: (@MainActor () -> AnyView)? = nil }

extension EnvironmentValues {
    var companionDestination: (@MainActor (String, String?) -> AnyView)? {
        get { self[CompanionDestinationKey.self] }
        set { self[CompanionDestinationKey.self] = newValue }
    }
    var companionsListDestination: (@MainActor () -> AnyView)? {
        get { self[CompanionsListDestinationKey.self] }
        set { self[CompanionsListDestinationKey.self] = newValue }
    }
}

func isCompanionRoute(_ route: BrowseRoute?) -> Bool {
    switch route {
    case .companion?, .companionTarget(_)?: return true
    default: return false
    }
}

/// Opening the companion: nothing when it is on top, back to it when it is lower in the stack,
/// else pushed on top of what is open so Back returns exactly there.
func companionPath(_ path: [HostRoute], host: String) -> [HostRoute] {
    if let index = path.firstIndex(where: { $0.route == .companion && $0.host == host }) { return Array(path.prefix(through: index)) }
    if let index = path.firstIndex(where: { $0.route == .companion }) {
        var next = Array(path.prefix(upTo: index))
        next.append(HostRoute(host: host, route: .companion))
        return next
    }
    return path + [HostRoute(host: host, route: .companion)]
}

func companionTargetPath(_ path: [HostRoute], host: String, companionID: String) -> [HostRoute] {
    let target = HostRoute(host: host, route: .companionTarget(companionID))
    if let index = path.firstIndex(of: target) { return Array(path.prefix(through: index)) }
    return path + [target]
}

/// Back to the companion that started a chat: its own screen when it is lower in the stack (the
/// previous one after opening the chat from it), else the usual way to open it.
func companionReturnPath(_ path: [HostRoute], host: String, companionID: String) -> [HostRoute] {
    path.contains(HostRoute(host: host, route: .companionTarget(companionID)))
        ? companionTargetPath(path, host: host, companionID: companionID)
        : companionPath(path, host: host)
}

/// Replaces the top companion route in place when switching from the companion header dropdown,
/// so Back still returns to the previous non-companion screen.
func switchCompanionPath(_ path: [HostRoute], host: String, companionID: String) -> [HostRoute] {
    let target = HostRoute(host: host, route: .companionTarget(companionID))
    if let last = path.last, isCompanionRoute(last.route) {
        var next = path
        next[next.count - 1] = target
        return next
    }
    return companionTargetPath(path, host: host, companionID: companionID)
}

func companionsListPath(_ path: [HostRoute], host: String) -> [HostRoute] {
    if let index = path.firstIndex(where: { $0.route == .companionsList }) { return Array(path.prefix(through: index)) }
    return path + [HostRoute(host: host, route: .companionsList)]
}

/// Opening the inbox: back to it when it is lower in the stack, else on top of what is open (also
/// beside the list column), so Back returns exactly there.
func needsYouPath(_ path: [HostRoute], host: String) -> [HostRoute] {
    if let index = path.firstIndex(where: { $0.route == .needsYou }) { return Array(path.prefix(through: index)) }
    return path + [HostRoute(host: host, route: .needsYou)]
}

/// A chat opened from the inbox: back to it when it is already under the inbox, else on top.
func openedFromNeedsYou(_ path: [HostRoute], opening route: HostRoute) -> [HostRoute] {
    if let index = path.firstIndex(of: route) { return Array(path.prefix(through: index)) }
    return path + [route]
}

/// The root view's navigation: the content stack and the companion's surface state, which outlive
/// any one view of them (resizes, rotation, a chat pushed over the companion and popped).
@MainActor @Observable
final class AppNavigation {
    var path: [HostRoute] = []
    let companionSurface = CompanionSurfaceState()

    /// Every companion entry lands here: the header avatar, the Companions row, a notification,
    /// the call bar's full view.
    func openCompanion(host: String, companionID: String? = nil) {
        if let companionID {
            companionSurface.selectedTarget = CompanionIdentity(hostID: host, companionID: companionID)
        }
        let next = companionPath(path, host: host)
        if next != path { path = next }
    }

    func returnToCompanion(host: String, companionID: String) {
        companionSurface.selectedTarget = CompanionIdentity(hostID: host, companionID: companionID)
        let next = companionReturnPath(path, host: host, companionID: companionID)
        if next != path { path = next }
    }

    func openCompanionTarget(host: String, companionID: String) {
        companionSurface.selectedTarget = CompanionIdentity(hostID: host, companionID: companionID)
        let next = companionTargetPath(path, host: host, companionID: companionID)
        if next != path { path = next }
    }

    func switchCompanionTarget(host: String, companionID: String) {
        companionSurface.selectedTarget = CompanionIdentity(hostID: host, companionID: companionID)
        let next = switchCompanionPath(path, host: host, companionID: companionID)
        if next != path { path = next }
    }

    func openCompanionsList(host: String) {
        let next = companionsListPath(path, host: host)
        if next != path { path = next }
    }

    /// The inbox row to bring into view, from the new-question cue.
    var needsYouTarget: String?
    var needsYouOnTop: Bool { path.last?.route == .needsYou }

    func openNeedsYou(host: String, target: String? = nil) {
        needsYouTarget = target
        let next = needsYouPath(path, host: host)
        if next != path { path = next }
    }

    var companionOnTop: Bool { isCompanionRoute(path.last?.route) }
}

/// The workspace a screen belongs to, if any.
func routeWorkspaceID(_ route: BrowseRoute?) -> String? {
    switch route {
    case .workspace(let id)?, .changes(let id)?, .files(let id)?: return id
    case .thread(let workspace, _)?, .subagent(let workspace, _, _)?, .terminal(let workspace, _)?, .newTerminal(let workspace, _)?: return workspace
    case .patch(let workspace, _, _, _)?, .workspaceFile(let workspace, _, _, _)?: return workspace
    case .newChat(let id)?: return id
    default: return nil
    }
}

func route(_ pane: Pane) -> BrowseRoute? {
    guard openable(pane) else { return nil }
    if pane.kind == "terminal", let id = pane.terminal_id { return .terminal(workspace: pane.workspace_id, terminal: id) }
    if let id = pane.thread_id { return .thread(workspace: pane.workspace_id, thread: id) }
    return nil
}

private struct OpenRouteKey: EnvironmentKey {
    static let defaultValue: (BrowseRoute) -> Void = { _ in }
}
private struct OpenHostRouteKey: EnvironmentKey {
    static let defaultValue: ((HostRoute) -> Void)? = nil
}
private struct OpenCompanionDirectKey: EnvironmentKey {
    static let defaultValue: ((_ hostID: String, _ companionID: String) -> Void)? = nil
}
private struct ReturnToCompanionKey: EnvironmentKey {
    static let defaultValue: ((_ hostID: String, _ companionID: String) -> Void)? = nil
}
/// Opens a chat a companion or parent chat links to: `route` on the link's machine, or on `hostID`
/// (the screen's host) without one. Explains why when that machine can't be reached.
typealias OpenLinkedChat = (_ link: CompanionLinkHost?, _ hostID: String, _ route: BrowseRoute) -> Void
private struct OpenLinkedChatKey: EnvironmentKey {
    static let defaultValue: OpenLinkedChat? = nil
}
private struct RouteHostKey: EnvironmentKey {
    static let defaultValue: String? = nil
}
private struct ReplaceRouteKey: EnvironmentKey {
    static let defaultValue: (BrowseRoute) -> Void = { _ in }
}

extension EnvironmentValues {
    /// Pushes onto the enclosing browse stack (context-menu "Open").
    var openRoute: (BrowseRoute) -> Void {
        get { self[OpenRouteKey.self] }
        set { self[OpenRouteKey.self] = newValue }
    }
    /// Opens a route on any paired host (cross-host chat mentions and navigation).
    var openHostRoute: ((HostRoute) -> Void)? {
        get { self[OpenHostRouteKey.self] }
        set { self[OpenHostRouteKey.self] = newValue }
    }
    /// Opens a specific companion on its authoritative paired host (cross-host companion mentions).
    var openCompanionDirect: ((_ hostID: String, _ companionID: String) -> Void)? {
        get { self[OpenCompanionDirectKey.self] }
        set { self[OpenCompanionDirectKey.self] = newValue }
    }
    /// Back from a chat to the companion on another host that started it.
    var returnToCompanion: ((_ hostID: String, _ companionID: String) -> Void)? {
        get { self[ReturnToCompanionKey.self] }
        set { self[ReturnToCompanionKey.self] = newValue }
    }
    var openLinkedChat: OpenLinkedChat? {
        get { self[OpenLinkedChatKey.self] }
        set { self[OpenLinkedChatKey.self] = newValue }
    }
    /// Replaces the current screen in the browse stack (an ended terminal's Relaunch, I14-3), so
    /// Back skips the screen it replaced.
    var replaceRoute: (BrowseRoute) -> Void {
        get { self[ReplaceRouteKey.self] }
        set { self[ReplaceRouteKey.self] = newValue }
    }
    /// The host that owns the screen on top of the content stack; its links stay on that host.
    var routeHost: String? {
        get { self[RouteHostKey.self] }
        set { self[RouteHostKey.self] = newValue }
    }
}

/// A link to a route on the current screen's host: a navigation link carrying the host, or a
/// button through `openRoute` outside a host-bound stack.
struct RouteLink<Label: View>: View {
    let route: BrowseRoute
    @ViewBuilder let label: () -> Label
    @Environment(\.routeHost) private var host
    @Environment(\.openRoute) private var openRoute
    init(value route: BrowseRoute, @ViewBuilder label: @escaping () -> Label) {
        self.route = route
        self.label = label
    }
    var body: some View {
        if let host {
            NavigationLink(value: HostRoute(host: host, route: route), label: label)
        } else {
            Button { openRoute(route) } label: { label() }
        }
    }
}

extension RouteLink where Label == Text {
    init(_ title: String, value route: BrowseRoute) {
        self.init(value: route) { Text(title) }
    }
}

private func nowMs(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) }

/// How often "12 min ago" labels refresh when no timer is running (I2-4).
let relativeTimeRefresh: TimeInterval = 30

/// Ticks every second only while a running timer is visible, else every `relativeTimeRefresh`.
private struct Clock<Content: View>: View {
    let ticking: Bool
    @ViewBuilder let content: (Int64) -> Content
    var body: some View {
        TimelineView(.periodic(from: .now, by: ticking ? 1 : relativeTimeRefresh)) { context in content(nowMs(context.date)) }
    }
}

private struct Dot: View {
    let color: Color
    let label: String
    var body: some View {
        // S32: a dot only when there is state; an idle row keeps the space but draws nothing.
        Group {
            if label != "Idle" {
                Circle().fill(color)
                    .modifier(Pulse(active: ["Working", "Running", "Active"].contains(label)))
                    .accessibilityLabel(label)
            }
        }.frame(width: 6, height: 6)
    }
}

struct AttentionBadge: View {
    let text: String
    var body: some View {
        Text(text).font(VerdeTheme.ui(11, bold: true)).padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(VerdeTheme.text)
            .background(VerdeTheme.attentionBackground, in: Capsule())
            .background(VerdeTheme.panel, in: Capsule())
    }
}

/// How a row's state reads (S7): working is accent with a spinner, waiting / needs you amber,
/// failed the error colour; idle and done show no state at all.
enum RowState: Equatable {
    case working, attention, failed

    /// The core's chat state (C11): needs you amber, running accent, failed red; unread and idle none.
    init?(_ state: AttentionChatState) {
        switch state {
        case .needs_you: self = .attention
        case .running: self = .working
        case .failed: self = .failed
        case .unread, .idle: return nil
        }
    }

    init?(status: String, attention: Bool = false) {
        if status == "failed" { self = .failed }
        else if attention || ["waiting_approval", "waiting", "blocked"].contains(status) { self = .attention }
        else if ["working", "running", "accepted"].contains(status) { self = .working }
        else { return nil }
    }

    var color: Color {
        switch self {
        case .working: return VerdeTheme.accent
        case .attention: return VerdeTheme.warning
        case .failed: return VerdeTheme.danger
        }
    }
}

/// "workspace · state · age" with only the parts that exist (no dangling separators).
func rowSubtitle(_ parts: [String?]) -> String? {
    let shown = parts.compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    return shown.isEmpty ? nil : shown.joined(separator: " · ")
}

private struct RowContent: View {
    let title: String
    let detail: String?
    let dot: Dot
    var provider: String?
    var badge: String?
    /// The state word inside `detail`, coloured; the spinner marks a working row.
    var state: RowState? = nil
    var stateText: String? = nil
    var unread = false
    /// The core's "Orchestrating: 2 chats working"; empty shows no mark.
    var orchestrating = ""
    /// Pass 16: the row's icon grows with its title at large text.
    @ScaledMetric(relativeTo: .body) private var glyphSize: CGFloat = 20
    var body: some View {
        HStack(spacing: 12) {
            if let provider { ProviderGlyph(provider: provider, size: min(glyphSize, 40)) } else { dot }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(VerdeTheme.ui(16).weight(unread ? .semibold : .regular)).lineLimit(2)
                if let detail { subtitle(detail) }
            }
            Spacer(minLength: 4)
            OrchestratingMark(label: orchestrating)
            // A running row says "Working" (in the accent) in its subtitle; no extra trailing mark.
            if state == .working && stateText == nil { ProgressView().controlSize(.mini).accessibilityHidden(true) }
            if let badge { AttentionBadge(text: badge) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue([unread ? "Unread" : nil, orchestrating.isEmpty ? nil : orchestrating].compactMap { $0 }.joined(separator: ", "))
    }

    private func subtitle(_ detail: String) -> some View {
        Text(styledSubtitle(detail)).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted).lineLimit(2)
    }

    private func styledSubtitle(_ detail: String) -> AttributedString {
        var text = AttributedString(detail)
        if let state, let stateText, let range = text.range(of: stateText) {
            text[range].foregroundColor = state.color
        }
        return text
    }
}

/// Opens through the enclosing NavigationStack; the context menu offers Open and Copy.
private struct MenuRow: View {
    let content: RowContent
    let destination: BrowseRoute?
    let copies: [(String, String)]
    @Environment(\.openRoute) private var openRoute
    var body: some View {
        Group {
            if let destination { RouteLink(value: destination) { content } } else { content }
        }
        .contextMenu {
            if let destination { Button { openRoute(destination) } label: { Label("Open", systemImage: "arrow.forward") } }
            ForEach(copies.indices, id: \.self) { index in
                // Copied text goes to the pasteboard only; it is never logged.
                Button { UIPasteboard.general.string = copies[index].1 } label: { Label(copies[index].0, systemImage: "doc.on.doc") }
            }
        }
    }
}

private struct PaneItem: View {
    let browse: BrowseModel
    let pane: Pane
    let now: Int64
    var body: some View {
        // S39: a chat pane reads the core's state; a terminal its own process status.
        let chat = pane.kind != "terminal"
        let state = coreChatState(pane.state)
        let rowState = chat ? RowState(state) : RowState(status: pane.status)
        let label = chat ? (state.label(status: pane.status) ?? "Idle") : paneLabel(pane)
        let timer = pane.can_stop ? pane.started_at_ms.map { elapsedLabel($0, now) } : nil
        let detail = rowSubtitle([pane.kind == "terminal" ? "Terminal" : "Chat", rowState == nil && chat ? nil : label, timer])
        MenuRow(content: RowContent(title: pane.title, detail: detail,
                                    dot: Dot(color: rowState?.color ?? VerdeTheme.subtle, label: rowState == nil ? "Idle" : label),
                                    provider: pane.kind == "terminal" ? pane.provider : nil,
                                    state: rowState, stateText: label, unread: chat && state == .unread,
                                    orchestrating: pane.orchestrating_label),
                destination: route(pane), copies: [("Copy title", pane.title)])
            .overlay(alignment: .topTrailing) { if let thread = pane.thread_id { GitThreadDot(browse: browse, workspace: pane.workspace_id, thread: thread).padding(8) } }
    }
}

private struct ThreadItem: View {
    let browse: BrowseModel
    let thread: ThreadSummary
    let now: Int64
    var workspaceLabel: String?
    /// A finished chat not yet read: a semibold title, separate from the state slot.
    var unread = false
    /// A running turn's start, for its elapsed time.
    var startedAt: Int64? = nil
    var body: some View {
        // S39: the core's state (C11), never the app's reading of the turn status.
        let core = coreChatState(thread.state)
        let state = RowState(core)
        let stateText = thread.orchestration_subtitle.isEmpty ? core.label(status: thread.status) : thread.orchestration_subtitle
        // A live state replaces the age: "Needs approval · 11 h ago" read as stale (I6-9).
        let age = state == nil ? thread.last_activity_at_ms.map { agoLabel($0, now) } : nil
        let elapsed = core == .running ? startedAt.map { elapsedLabel($0, now) } : nil
        let detail = rowSubtitle([workspaceLabel, stateText, elapsed ?? age])
        MenuRow(content: RowContent(title: thread.title, detail: detail,
                                    dot: Dot(color: state?.color ?? VerdeTheme.subtle, label: stateText ?? "Idle"), provider: thread.provider,
                                    state: state, stateText: stateText, unread: unread || core == .unread,
                                    orchestrating: thread.orchestrating_label),
                destination: .thread(workspace: thread.workspace_id, thread: thread.thread_id),
                copies: [("Copy title", thread.title)])
            .overlay(alignment: .topTrailing) { GitThreadDot(browse: browse, workspace: thread.workspace_id, thread: thread.thread_id).padding(8) }
    }
}

func hostDotColor(_ row: HostRow) -> Color {
    let status = hostStatus(row)
    if status == "Connected" { return VerdeTheme.accent }
    if row.fatal || row.view?.auth_state == "repair_required" || status.hasPrefix("Unreachable") { return VerdeTheme.danger }
    return VerdeTheme.subtle
}

struct BrowseActions {
    var hosts: () -> Void
    var pair: () -> Void
}

/// Host status, banner and pull-to-refresh shared by the browse screens.
private struct BrowseFrame<Content: View>: View {
    let title: String
    let model: BrowseModel
    let actions: BrowseActions
    var ticking = false
    var large = true
    /// Home's "New chat" button already keeps the bottom band; it sits beside the bubble.
    var reservesBubble = true
    /// Home and Workspaces (the stack's root), as opposed to a pushed workspace screen.
    var isRoot = true
    @ViewBuilder let content: (BrowseState, Int64) -> Content

    var body: some View {
        let state = model.state
        Clock(ticking: ticking) { now in
            let shown = browseBanner(state, now)
            List {
                if large, let row = state.row {
                    let status = hostStatus(row)
                    HStack(spacing: 8) {
                        Dot(color: hostDotColor(row), label: status)
                        Text("\(row.saved.label) · \(status)") .font(VerdeTheme.ui(14))
                    }.listRowSeparator(.hidden)
                }
                if let banner = shown, !banner.slim {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(banner.text).accessibilityIdentifier("browseBanner")
                            if banner.busy { ProgressView().progressViewStyle(.linear) }
                            switch banner.action {
                            case .some(.retry): Button("Retry") { Task { await model.refresh() } }.disabled(state.refreshing)
                            case .some(.hosts): Button("Open devices", action: actions.hosts)
                            case nil: EmptyView()
                            }
                        }
                    }.listRowBackground(banner.error ? Color.red.opacity(0.12) : Color.secondary.opacity(0.12))
                }
                if gateOpen(state) {
                    content(state, now)
                } else {
                    Gate(state: state, pair: actions.pair)
                }
            }
            .refreshable { await model.refresh() }
            .modifier(BubbleReserve(enabled: reservesBubble))
            .modifier(ReadableListWidth())
            // The quiet reconnect capsule floats over the content (no layout shift), never a row.
            .overlay(alignment: .top) {
                if let banner = shown, banner.slim { SlimBanner(text: banner.text).padding(.top, 8) }
            }
        }
        .navigationTitle(title)
        // The screen belongs to one host (its route carries it); the chat list's chips filter, and
        // nothing here switches hosts.
        .navigationBarTitleDisplayMode(.inline)
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(VerdeTheme.background)
    }
}

/// The slim, non-error "Reconnecting…" capsule shown over the top of the browse screens and the
/// transcript once the core raises `connection_notice`. Announced to VoiceOver when it appears.
struct SlimBanner: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color(uiColor: .secondarySystemBackground)))
            .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("slimBanner")
            .onAppear {
                guard UIAccessibility.isVoiceOverRunning else { return }
                UIAccessibility.post(notification: .announcement, argument: text)
            }
    }
}

private func gateOpen(_ state: BrowseState) -> Bool {
    state.hostID != nil && !needsPairing(state) && hasContent(state)
}

/// Shared host-level gates shown instead of screen content.
private struct Gate: View {
    let state: BrowseState
    let pair: () -> Void
    var body: some View {
        if state.hostID == nil {
            Text("No host selected.")
            Button("Choose a host", action: pair).modifier(PrimaryRow())
        } else if needsPairing(state) {
            Text("This \(localDeviceModel) isn't paired with \(state.row?.saved.label ?? "this host") yet.")
            Button("Pair with this host", action: pair).modifier(PrimaryRow()).accessibilityIdentifier("pairHost")
        } else if showSpinner(state) {
            HStack { Spacer(); ProgressView("Loading workspaces…"); Spacer() }.padding(.vertical, 24)
        } else {
            Text("No data yet. Pull down to retry when the host is reachable.")
        }
    }
}

struct WorkspaceScreen: View {
    let model: BrowseModel
    let workspaceID: String
    let actions: BrowseActions
    @State private var showArchived = false
    @Environment(\.openRoute) private var openRoute
    var body: some View {
        let workspace = model.state.workspaces?.items.first { $0.workspace_id == workspaceID }
        let hidden = model.companionThreads
        BrowseFrame(title: chatPlaceLabel(workspace: workspace?.label ?? "Workspace", device: model.hostLabel) ?? "Workspace", model: model, actions: actions,
                    ticking: workspace?.panes.contains { $0.can_stop && $0.started_at_ms != nil } ?? false,
                    large: false, isRoot: false) { _, now in
            if let workspace {
                ManageContainer(browse: model) { manage in WorkspaceActions(workspace: workspace, manage: manage) }
                // S49: no raw path on the screen; Copy path stays in the workspace's menu.
                ExplorerLinks(onChanges: { openRoute(.changes(workspaceID)) }, onFiles: { openRoute(.files(workspaceID)) })
                TitledSection("Panes") {
                    let panes = visiblePanes(workspace.panes, hidden: hidden)
                    if panes.isEmpty { Text("No open panes.") }
                    ForEach(panes, id: \.id) { PaneItem(browse: model, pane: $0, now: now) }
                    if canWrite(model.state.host) && !workspace.path.isEmpty {
                        RouteLink(value: BrowseRoute.newTerminal(workspace: workspaceID, request: UUID())) {
                            Label("New terminal", systemImage: "plus.rectangle.on.rectangle")
                        }
                    }
                }
                let threads = workspaceThreads(workspace, hidden: hidden).filter(listed)
                let current = threads.filter { !$0.archived }
                let archived = threads.filter(\.archived)
                TitledSection("Chats") {
                    if current.isEmpty { Text("No chats in this workspace yet.") }
                    ForEach(current, id: \.thread_id) { ThreadItem(browse: model, thread: $0, now: now) }
                    if !archived.isEmpty {
                        Button(showArchived ? "Hide archived (\(archived.count))" : "Show archived (\(archived.count))") {
                            showArchived.toggle()
                        }
                        if showArchived { ForEach(archived, id: \.thread_id) { ThreadItem(browse: model, thread: $0, now: now) } }
                    }
                }
            } else {
                Text("This workspace is no longer on the host.")
            }
        }
    }
}

/// A list section under a sentence-case `SectionTitle` (S7).
struct TitledSection<Content: View>: View {
    let title: String
    let content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }
    var body: some View { Section { content } header: { SectionTitle(title) } }
}

private func isThreadRoute(_ route: BrowseRoute) -> Bool {
    switch route {
    case .thread, .subagent, .companion, .companionTarget, .companionsList, .needsYou: return true
    default: return false
    }
}

/// Chats and the companion's own screen put the sidebar toggle and the companion in one leading group.
private func placesOwnLeadingBar(_ route: BrowseRoute) -> Bool {
    switch route {
    case .thread, .companion, .companionTarget: return true
    default: return false
    }
}

/// Screens without the companion in their bar that don't place the "Needs you" button themselves.
private func needsNeedsYouToolbar(_ route: BrowseRoute) -> Bool {
    switch route {
    case .subagent, .companionsList: return true
    default: return false
    }
}

private struct OptionalCompanionToolbar: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.modifier(CompanionToolbar()) } else { content }
    }
}

/// The content stack. Every entry carries the host that owns it, so each screen talks to that
/// host's core (`BrowseModel.pinned`) whatever the list's filter or the selected host is; a host
/// switch can no longer leave a stale route on another host's projections. Under 700 points the
/// root is the chat list; from 700 the list is a column and the root is an empty "pick a chat".
struct ContentStack<Root: View>: View {
    let browse: BrowseModel
    let actions: BrowseActions
    @Binding var path: [HostRoute]
    @ViewBuilder let root: () -> Root
    @Environment(\.adaptive) private var adaptive
    @Environment(\.companionLauncher) private var launcher
    @Environment(\.companionDestination) private var companionDestination
    @Environment(\.companionsListDestination) private var companionsListDestination
    @Environment(\.needsYouDestination) private var needsYouDestination
    var body: some View {
        NavigationStack(path: $path) {
            root().minimalBackTitle().navigationDestination(for: HostRoute.self) { item in
                destination(item)
            }
        }
    }

    private func destination(_ item: HostRoute) -> some View {
        let model = browse.pinned(item.host)
        let route = item.route
        // Beside the list column the first screen has no Back: the list is the way back.
        let firstBesideList = adaptive.tier.docked && path.first == item && path.count == 1
        return Group { switch route {
        case .history: ManageContainer(browse: model) { manage in HistoryScreen(browse: model, manage: manage) }
        case .newChat(let id): ManageContainer(browse: model) { manage in NewChatScreen(browse: model, manage: manage, initialWorkspace: id) }
        case .addWorkspace: ManageContainer(browse: model) { manage in AddWorkspaceScreen(manage: manage) }
        case .workspace(let id): WorkspaceScreen(model: model, workspaceID: id, actions: actions)
        case .thread(let workspace, let thread):
            TranscriptScreen(browse: model, workspaceID: workspace, threadID: thread, onHosts: actions.hosts)
        case .subagent(let workspace, let thread, let refs):
            SubagentScreen(browse: model, workspaceID: workspace, threadID: thread, refs: refs, onHosts: actions.hosts)
        case .terminal(let workspace, let terminal):
            TerminalScreen(browse: model, workspaceID: workspace, terminalID: terminal)
        case .newTerminal(let workspace, _): TerminalScreen(browse: model, workspaceID: workspace, terminalID: nil)
        case .changes(let workspace): ChangesRoute(browse: model, workspaceID: workspace)
        case .files(let workspace): FilesRoute(browse: model, workspaceID: workspace)
        case .patch(let workspace, let root, let path, let chat): PatchRoute(browse: model, workspaceID: workspace, root: root, path: path, filterThreadID: chat)
        case .workspaceFile(let workspace, let root, let path, let absolute):
            WorkspaceFileRoute(browse: model, workspaceID: workspace, root: root, path: path, absolute: absolute)
        case .companion:
            // Its own header carries the name and controls; the bar only holds Back (and sidebar toggle when pushed).
            (companionDestination?(item.host, nil) ?? AnyView(EmptyContent()))
                .environment(\.companionNavBarHidden, firstBesideList)
                .toolbar(firstBesideList ? .hidden : .visible, for: .navigationBar)
        case .companionTarget(let companionID):
            (companionDestination?(item.host, companionID) ?? AnyView(EmptyContent()))
                .environment(\.companionNavBarHidden, firstBesideList)
                .toolbar(firstBesideList ? .hidden : .visible, for: .navigationBar)
        case .companionsList:
            (companionsListDestination?() ?? AnyView(EmptyContent()))
                .environment(\.companionNavBarHidden, firstBesideList)
                .toolbar(firstBesideList ? .hidden : .visible, for: .navigationBar)
        case .needsYou: needsYouDestination?() ?? AnyView(EmptyContent())
        } }
        // The chat and companion screens place the companion themselves (or don't need it).
        .modifier(OptionalCompanionToolbar(enabled: !isThreadRoute(route)))
        .modifier(NeedsYouToolbarModifier(enabled: needsNeedsYouToolbar(route)))
        // The list replaces the route in place; a different route is a different screen.
        .id(item)
        .modifier(VerdeNavigation(placesToggle: !placesOwnLeadingBar(route)))
        .toolbarRole(.editor)
        .minimalBackTitle()
        .navigationBarBackButtonHidden(firstBesideList)
        .environment(\.routeHost, item.host)
        // Host-local companion attribution ("started by", legacy ask) belongs to the active host;
        // cross-host `@`-mentions read all paired hosts directly via `ComposerMentions` & `companionEntry`.
        .environment(\.companionLauncher, item.host == browse.hosts.active ? launcher : nil)
        .environment(\.openRoute, { next in path.append(HostRoute(host: item.host, route: next)) })
        .environment(\.replaceRoute, { next in
            var updated = path
            if !updated.isEmpty { updated.removeLast() }
            updated.append(HostRoute(host: item.host, route: next))
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { path = updated }
        })
    }
}
