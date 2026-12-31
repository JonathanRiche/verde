import Foundation
import Observation

struct BrowseState {
    var hostID: String?
    var row: HostRow?
    var home: HomeView?
    var workspaces: WorkspacesView?
    /// The core's "needs you" set; nil while only the warm-start cache is shown.
    var attention: AttentionView?
    /// Non-nil while the warm-start cache is shown instead of this session's live projection.
    var savedAtMs: Int64?
    var refreshing = false
    var hasSynced = false
    var networkAvailable = true
    var fatal = false
    var host: HostView? { row?.view }
    var hasData: Bool { home != nil || workspaces != nil }
}

/// Screen state for one host. The root model follows the selected host (the companion's host);
/// `pinned(_:)` returns a model fixed to one host, which every route uses so a chat, its Changes,
/// Files, terminals and composer always talk to the host that owns them. Projections come from
/// that host's own core (`home` / `workspaces` queries); runtime data is never merged into another
/// host's core and the daemon is never called directly. The merged chat list only reads these.
@MainActor @Observable
final class BrowseModel {
    static let refreshTimeout: TimeInterval = 15

    let hosts: HostsModel
    private let cache: ViewCache?
    private let wallClock: () -> Int64
    private let saveInterval: TimeInterval
    private static let resaveInterval: TimeInterval = 300
    /// Set for a per-host model from `pinned(_:)`; nil for the root model.
    let pinnedHost: String?
    private(set) var cached: CachedViews?
    private(set) var refreshing = false
    private var cachedFor: String?
    private var lastSave: Date?
    private var savedRevision: String?
    private var pendingSave: Task<Void, Never>?
    /// Per-host models, created on first use and kept so screens keep their identity.
    @ObservationIgnored private var children: [String: BrowseModel] = [:]
    /// The root model when this instance was created via `pinned(_:)`; forwards cross-host `pinned` lookups.
    @ObservationIgnored private weak var root: BrowseModel?

    init(hosts: HostsModel, cache: ViewCache? = nil,
         wallClock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
         saveInterval: TimeInterval = 5) {
        self.hosts = hosts
        self.cache = cache
        self.wallClock = wallClock
        self.saveInterval = saveInterval
        pinnedHost = nil
        hosts.onActiveChange = { [weak self] in self?.activeChanged() }
        hosts.onStoreChange = { [weak self] id in self?.storeChanged(id) }
        activeChanged()
    }

    /// A model fixed to `host`; the root model forwards that host's store changes to it.
    private init(pinned host: String, root: BrowseModel, hosts: HostsModel, cache: ViewCache?, wallClock: @escaping () -> Int64,
                 saveInterval: TimeInterval) {
        self.hosts = hosts
        self.cache = cache
        self.wallClock = wallClock
        self.saveInterval = saveInterval
        self.root = root
        pinnedHost = host
        activeChanged()
    }

    var hostID: String? { pinnedHost ?? hosts.active }
    var session: PairingModel? { hosts.session(hostID) }
    /// The host's name on this phone ("SLS"), shown to people as the device.
    var hostLabel: String? { hostID.flatMap { hosts.row($0)?.saved.label } }

    /// The model for one host's routes and rows. Pinned models delegate to the root so every
    /// route shares the same live-updated per-host child.
    func pinned(_ host: String) -> BrowseModel {
        if pinnedHost == host { return self }
        if let root { return root.pinned(host) }
        if let existing = children[host] { return existing }
        let child = BrowseModel(pinned: host, root: self, hosts: hosts, cache: cache, wallClock: wallClock, saveInterval: saveInterval)
        children[host] = child
        return child
    }

    /// Every companion's own chat from the core `companion` view. The
    /// sidebar and workspace lists hide them; the companion bubble and sheet open them.
    var companionThreads: Set<String> {
        // R3: every chat in the Companions workspace (archived conversations too), not only the current ones.
        let own = (session?.store.workspaces?.data?.items ?? []).filter { $0.workspace_id == companionsWorkspaceID }.flatMap(\.threads).map(\.thread_id)
        return companionThreadIDs(decodeCompanionView(session?.store.snapshots["companion"])?.list).union(own)
    }

    var state: BrowseState {
        let row = hostID.flatMap { hosts.row($0) }
        var state = BrowseState(hostID: hostID, row: row, refreshing: refreshing,
                                networkAvailable: hosts.networkState?.available ?? true)
        guard let store = session?.store else {
            state.fatal = hostID != nil && !hosts.loading
            return state
        }
        state.hasSynced = store.synced
        if let auth = row?.view?.auth_state, HostsModel.wiped.contains(auth) { return state }
        // The cache stays visible until this session's core has synced once; afterwards the
        // core's own (possibly stale) projection is always at least as new as the cache.
        if let cached, !store.synced {
            state.home = cached.home
            state.workspaces = cached.workspaces
            state.savedAtMs = cached.saved_at_ms
        } else {
            state.home = store.home?.data
            state.workspaces = store.workspaces?.data
            state.attention = store.attention?.data
        }
        return state
    }

    private func activeChanged() {
        pendingSave?.cancel()
        pendingSave = nil
        lastSave = nil
        savedRevision = nil
        cachedFor = hostID
        cached = nil
        guard let id = hostID, session?.store.synced != true else { return }
        cached = cache?.load(id)
    }

    private func storeChanged(_ id: String) {
        children[id]?.storeChanged(id)
        guard id == hostID, let store = session?.store else { return }
        if let auth = session?.row?.auth_state, HostsModel.wiped.contains(auth) {
            // HostsModel already cleared the file; drop the copy and any queued save.
            cached = nil
            // Signed out or forgotten: cached chat images go too (they can be fetched again).
            AttachmentImageCache.shared.clear()
            pendingSave?.cancel()
            pendingSave = nil
            savedRevision = nil
            return
        }
        if store.synced, cached != nil { cached = nil }
        scheduleSave()
    }

    /// Throttled: at most one write per `saveInterval`, always of the newest projection.
    private func scheduleSave() {
        guard cache != nil, pendingSave == nil, let id = hostID else { return }
        // The root model already saves the selected host; a pinned model saves the others, so
        // an offline device still has cached rows for the merged list.
        if pinnedHost != nil && id == hosts.active { return }
        let wait = lastSave.map { saveInterval - Date().timeIntervalSince($0) } ?? 0
        if wait <= 0 { save(id); return }
        pendingSave = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.pendingSave = nil
            if self.hostID == id { self.save(id) }
        }
    }

    private func save(_ id: String) {
        guard let cache, let session = hosts.session(id), let view = session.row,
              view.auth_state == "paired", view.sync_state == "ready",
              var home = session.store.home?.data, var workspaces = session.store.workspaces?.data,
              let homeRevision = session.store.home?.revision,
              let workspacesRevision = session.store.workspaces?.revision else { return }
        let revision = homeRevision + "/" + workspacesRevision
        // The same rows again only keep "saved data from …" honest.
        if revision == savedRevision, let lastSave, Date().timeIntervalSince(lastSave) < Self.resaveInterval { return }
        home.loading = false; home.stale = false; home.error = nil
        workspaces.loading = false; workspaces.stale = false; workspaces.error = nil
        workspaces.history.loading = false; workspaces.history.error = nil
        // A copy that is refused (too large) is as expensive to make: it waits for new rows as well.
        savedRevision = revision
        lastSave = Date()
        cache.save(id, CachedViews(saved_at_ms: wallClock(), home: home, workspaces: workspaces))
    }

    /// Pull-to-refresh / Retry: `retry_connection` skips any reconnect backoff and,
    /// when the connection is ready, re-reads the snapshot and thread catalog.
    /// Reopens a dead/fatal host session without requiring a relaunch.
    func refresh() async {
        guard !refreshing else { return }
        if state.fatal || state.row?.fatal == true || session == nil {
            if let id = hostID { hosts.retry(id) }
            return
        }
        guard let session else { return }
        refreshing = true
        defer { refreshing = false }
        await session.start()
        guard let host = session.host else {
            if let id = hostID { hosts.retry(id) }
            return
        }
        do {
            try await host.send(.retry_connection(EventRetryConnection(now_ms: 0, wall_time_ms: 0,
                intent_id: UUID().uuidString)))
        } catch CoreBridgeError.rejected {
            return
        } catch {
            if let id = hostID { hosts.retry(id) }
            return
        }
        let deadline = Date().addingTimeInterval(Self.refreshTimeout)
        while session.store.home?.data?.loading == true, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}

// MARK: - Pure presentation rules (unit tested)

enum BannerAction { case retry, hosts }

struct Banner: Equatable {
    var text: String
    var action: BannerAction?
    var error = false
    var busy = false
    /// The quiet "Reconnecting…" capsule, drawn over the top of the content so nothing shifts.
    var slim = false
}

// MARK: - C11: the core's one chat state

/// A chat's state as the core classified it (C11); a chat it hasn't classified yet reads idle.
/// Every surface uses this, never its own reading of the turn status (S39).
func coreChatState(_ raw: String?) -> AttentionChatState { raw.flatMap(AttentionChatState.init(rawValue:)) ?? .idle }

extension AttentionChatState {
    /// Listed above Recent on Home and under Active in the drawer.
    var isActive: Bool { self == .needs_you || self == .running || self == .failed }

    /// The words a row shows for the state; nil for unread and idle (a neutral dot or nothing).
    /// `status` only picks the wording of "needs you" (approval or input), never the state.
    func label(status: String = "") -> String? {
        switch self {
        case .needs_you: return status == "blocked" ? "Needs input" : status == "waiting_approval" ? "Needs approval" : "Needs you"
        case .running: return "Working"
        case .failed: return "Failed"
        case .unread, .idle: return nil
        }
    }
}

func statusLabel(_ status: String) -> String {
    switch status {
    case "waiting_approval": return "Needs approval"
    case "waiting": return "Waiting"
    case "working", "running", "accepted": return "Working"
    case "idle": return "Idle"
    case "exited": return "Exited"
    case "unavailable": return "Unavailable"
    case "completed": return "Done"
    case "failed": return "Failed"
    case "aborted", "cancelled": return "Stopped"
    default: return capitalized(status)
    }
}

/// K-17 attention reason shown as a badge; nil when the core reports none.
func attentionLabel(_ kind: String?) -> String? {
    guard let kind else { return nil }
    switch kind {
    case "unread": return "Unread"
    case "needs_approval": return "Needs approval"
    case "blocked": return "Blocked"
    case "failed": return "Failed"
    default: return capitalized(kind)
    }
}

private func capitalized(_ value: String) -> String {
    let spaced = value.replacingOccurrences(of: "_", with: " ")
    return spaced.prefix(1).uppercased() + spaced.dropFirst()
}

func paneLabel(_ pane: Pane) -> String {
    pane.kind == "terminal" && pane.status == "working" ? "Running" : statusLabel(pane.status)
}

func elapsedLabel(_ startMs: Int64, _ nowMs: Int64) -> String {
    let total = max(0, nowMs - startMs) / 1000
    let h = total / 3600, m = (total % 3600) / 60, s = total % 60
    return h > 0 ? String(format: "%ld:%02ld:%02ld", Int(h), Int(m), Int(s)) : String(format: "%ld:%02ld", Int(m), Int(s))
}

func agoLabel(_ thenMs: Int64, _ nowMs: Int64) -> String {
    let minutes = max(0, nowMs - thenMs) / 60_000
    if minutes < 1 { return "just now" }
    if minutes < 60 { return "\(minutes) min ago" }
    if minutes < 24 * 60 { return "\(minutes / 60) h ago" }
    return "\(minutes / (24 * 60)) d ago"
}

func paneLine(_ pane: Pane, _ nowMs: Int64) -> String {
    let kind = pane.kind == "terminal" ? "Terminal" : pane.kind == "browser" ? "Browser" : "Chat"
    let timer = pane.can_stop ? pane.started_at_ms.map { " · " + elapsedLabel($0, nowMs) } ?? "" : ""
    return "\(kind) · \(paneLabel(pane))\(timer)"
}

func isSubagent(_ thread: ThreadSummary) -> Bool { thread.thread_id.hasPrefix("subagent:") }

/// Chat lists match the desktop sidebar: a draft that never sent a message stays hidden unless a turn is live.
func listed(_ thread: ThreadSummary) -> Bool { !isSubagent(thread) && (thread.committed || activeTurn(thread.status)) }

/// Home's sections straight from the core's attention view (C11, S39): Needs you (needs, then the
/// unseen failures listed beside them), Running, and Recent (idle and unread, newest first). Rows
/// carry the catalog's thread (provider, activity, state) when it is known.
func homeSections(_ state: BrowseState, limit: Int, hidden: Set<String>) -> (needs: [ThreadSummary], running: [ThreadSummary], recent: [ThreadSummary]) {
    let catalog = Dictionary((state.workspaces?.items ?? []).flatMap(\.threads).map { ($0.workspace_id + "/" + $0.thread_id, $0) },
                             uniquingKeysWith: { a, _ in a })
    func thread(_ workspace: String, _ id: String, _ title: String, _ chatState: AttentionChatState, _ status: String, _ activity: Int64?, _ human: Bool? = nil) -> ThreadSummary? {
        guard !hidden.contains(id) else { return nil }
        if var known = catalog[workspace + "/" + id] {
            known.state = chatState.rawValue
            if known.human_initiated == nil { known.human_initiated = human }
            return known
        }
        var made = ThreadSummary(workspace_id: workspace, thread_id: id, title: title, provider: "", model: nil, cwd: nil,
                                 open: true, archived: false, last_activity_at_ms: activity, status: status, history_bucket: "")
        made.state = chatState.rawValue
        made.human_initiated = human
        return made
    }
    guard let attention = state.attention else { return ([], [], []) }
    let needs = attention.needs.compactMap { thread($0.workspace_id, $0.thread_id, $0.title, .needs_you, $0.kind == .blocked ? "blocked" : "waiting_approval", nil) }
        + attention.failed.compactMap { thread($0.workspace_id, $0.thread_id, $0.title, .failed, $0.status, $0.last_activity_at_ms, $0.human_initiated) }
    let running = attention.running.compactMap { thread($0.workspace_id, $0.thread_id, $0.title, .running, $0.status, $0.last_activity_at_ms, $0.human_initiated) }
    let recent = attention.recent.compactMap { thread($0.workspace_id, $0.thread_id, $0.title, $0.state, $0.status, $0.last_activity_at_ms, $0.human_initiated) }
    return (needs, running, Array(recent.prefix(max(0, limit))))
}

/// History is independently filtered and paged; Home uses the live workspace catalog.
func recentThreads(_ workspaces: WorkspacesView?, limit: Int = 8, hidden: Set<String> = []) -> [ThreadSummary] {
    // Only open workspaces: a closed workspace's chats aren't "recent" (S14).
    Array((workspaces?.items ?? []).filter(\.open).flatMap(\.threads)
        .filter { !$0.archived && listed($0) && !hidden.contains($0.thread_id) }
        .sorted {
            let a = $0.last_activity_at_ms ?? 0, b = $1.last_activity_at_ms ?? 0
            if a != b { return a > b }
            if $0.workspace_id != $1.workspace_id { return $0.workspace_id < $1.workspace_id }
            return $0.thread_id < $1.thread_id
        }.prefix(max(0, limit)))
}

/// `hidden` drops companion chats (`BrowseModel.companionThreads`) from the lists.
func workspaceThreads(_ workspace: Workspace, hidden: Set<String> = []) -> [ThreadSummary] {
    workspace.threads.filter { !isSubagent($0) && !hidden.contains($0.thread_id) }.sorted {
        let a = $0.last_activity_at_ms ?? 0, b = $1.last_activity_at_ms ?? 0
        return a != b ? a > b : $0.thread_id < $1.thread_id
    }
}

/// Panes minus companion chats (`hidden` thread ids).
func visiblePanes(_ panes: [Pane], hidden: Set<String>) -> [Pane] {
    hidden.isEmpty ? panes : panes.filter { pane in pane.thread_id.map { !hidden.contains($0) } ?? true }
}

func openable(_ pane: Pane) -> Bool {
    switch pane.kind {
    case "chat": return pane.thread_id != nil
    case "terminal": return pane.terminal_id != nil
    default: return false
    }
}

/// Counts shown on a workspace row: "N chats · N terminals · N active · closed" plus a K-17 badge.
func workspaceSummary(_ workspace: Workspace, hidden: Set<String> = []) -> (summary: String, active: Int, badge: String?) {
    let chats = workspace.threads.filter { listed($0) && !$0.archived && !hidden.contains($0.thread_id) }.count
    let panes = visiblePanes(workspace.panes, hidden: hidden)
    let terminals = panes.filter { $0.kind == "terminal" && $0.terminal_id != nil }.count
    // S39: chats by the core's state (C11), terminals by a running process.
    let active = panes.filter { $0.kind == "terminal" ? $0.can_stop : coreChatState($0.state).isActive }.count
    let flagged = panes.filter { $0.kind != "terminal" && coreChatState($0.state) == .needs_you }.count
    var parts = ["\(chats) chat\(chats == 1 ? "" : "s")"]
    if terminals > 0 { parts.append("\(terminals) terminal\(terminals == 1 ? "" : "s")") }
    if active > 0 { parts.append("\(active) active") }
    if !workspace.open { parts.append("closed") }
    let badge = flagged > 0 ? needsYouCount(flagged) : nil
    return (parts.joined(separator: " · "), active, badge)
}

/// Cached views, or a live projection backed by at least one snapshot.
func hasContent(_ state: BrowseState) -> Bool {
    state.hasData && (state.savedAtMs != nil || state.hasSynced || ["ready", "stale"].contains(state.host?.sync_state ?? "")
        || state.workspaces?.items.isEmpty == false || state.home?.items.isEmpty == false)
}

func showSpinner(_ state: BrowseState) -> Bool {
    guard let host = state.host else { return !state.fatal }
    return state.networkAvailable && !state.fatal && state.row?.fatal != true && host.phase != "failed"
        && host.error == nil && host.trust_proposal == nil && !host.update_required
}

func needsPairing(_ state: BrowseState) -> Bool {
    ["unpaired", "signed_out", "signing_out"].contains(state.host?.auth_state ?? "")
}

/// Connection status for the browse screens. A reconnect stays silent until the core raises
/// `connection_notice` (about 2 s into a foreground outage), so a quick return from another app
/// shows nothing. Then a slim "Reconnecting…" capsule appears; red banners are kept for failures
/// that need the user and for a lasting loss (the core's `reconnecting`, after about 15 s).
func browseBanner(_ state: BrowseState, _ nowMs: Int64) -> Banner? {
    let saved = state.savedAtMs.map { " Showing saved data from \(agoLabel($0, nowMs))." } ?? ""
    let scopes = state.home?.incomplete_scopes.isEmpty == false ? Banner(text: "Some host data is still loading.") : nil
    if state.fatal || state.row?.fatal == true { return Banner(text: "Connection unavailable. Tap Retry to reconnect.", action: .retry, error: true) }
    guard let host = state.host, host.auth_state != "loading" else { return nil }
    if needsPairing(state) { return nil }
    if host.auth_state == "repair_required" {
        return Banner(text: "Pair again — device authorization needs renewal.", action: .hosts, error: true)
    }
    if host.trust_proposal != nil { return Banner(text: "Review this host's identity before connecting.", action: .hosts, error: true) }
    if host.update_required { return Banner(text: "Update required — update verde on this device or host.", error: true) }
    if state.home?.error != nil || state.workspaces?.error != nil {
        return Banner(text: "Couldn't load the latest data. Pull down to retry.\(saved)", action: .retry, error: true)
    }
    if !host.connection_notice || host.connection == "ready" { return scopes }
    if host.connection == "failed" || host.connection == "reconnecting" {
        return Banner(text: "Can't reach \(host.label). Is Tailscale on?\(saved)", action: .retry, error: true)
    }
    if !state.networkAvailable || host.connection == "offline" { return Banner(text: "You're offline.\(saved)", error: true) }
    return Banner(text: "Reconnecting…", slim: true)
}

/// One row per folder (S21): the same folder closed several times shows once, open first.
func dedupedWorkspaces(_ list: [Workspace]) -> [Workspace] {
    var seen = Set<String>()
    let list = listedWorkspaces(list)
    let ordered = list.filter(\.open) + list.filter { !$0.open }
    let kept = Set(ordered.filter { seen.insert($0.path.isEmpty ? $0.workspace_id : $0.path).inserted }.map(\.workspace_id))
    return list.filter { kept.contains($0.workspace_id) }
}

/// A workspace's name, told apart from others with the same name by its parent folder
/// ("scripts · demo"), so identical rows never appear (S14).
func workspaceDisplayLabel(_ workspace: Workspace, among all: [Workspace]) -> String {
    let twins = all.filter { $0.label == workspace.label && $0.workspace_id != workspace.workspace_id }
    guard !twins.isEmpty else { return workspace.label }
    // S34: the label and one distinguishing parent folder ("scripts · demo"), never a raw path: the
    // nearest parent if no twin shares it, else the nearest ancestor no twin has anywhere above it,
    // else the nearest parent numbered among the twins that share it ("scripts · demo 2").
    func parents(_ path: String) -> [String] {
        (path as NSString).deletingLastPathComponent.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    let mine = parents(workspace.path)
    if let nearest = mine.last, twins.allSatisfy({ parents($0.path).last != nearest }) {
        return workspace.label + " · " + nearest
    }
    let others = Set(twins.flatMap { parents($0.path) })
    if let unique = mine.reversed().first(where: { !others.contains($0) }) {
        return workspace.label + " · " + unique
    }
    if let nearest = mine.last {
        let sharing = all.filter { $0.label == workspace.label && parents($0.path).last == nearest }
        let index = (sharing.firstIndex { $0.workspace_id == workspace.workspace_id } ?? 0) + 1
        return workspace.label + " · " + nearest + (index > 1 ? " \(index)" : "")
    }
    let index = (all.filter { $0.label == workspace.label }.firstIndex { $0.workspace_id == workspace.workspace_id } ?? 0) + 1
    return workspace.label + " · \(index)"
}
