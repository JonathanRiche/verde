import SwiftUI
import UIKit

/*
 * The one chat list (mobile navigation v2). It replaces Home, Workspaces, the workspace screen's
 * chat list and the old drawer. With two or more paired devices it shows All connected devices by
 * default: each device's own projection (the workspaces it lets this phone see, its chat summaries
 * and its "needs you" set) read through that device's own core handle, merged here for display
 * only. Rows keep (device, workspace, thread) identity and are never deduplicated across devices.
 * Each device loads, fails and refreshes on its own; nothing list-wide waits for a slow one.
 * The merge rules are pure and unit tested; the view below only draws them.
 */

// MARK: - Routes

/// A route on the device that owns it. The content stack holds these, so a chat, its Changes,
/// Files, terminals and composer always talk to their own host's core, whatever the filter says.
struct HostRoute: Hashable {
    let host: String
    let route: BrowseRoute
}

// MARK: - Filter

/// A workspace on one device. Same-named workspaces on two devices are two different refs.
struct WorkspaceRef: Hashable {
    let host: String
    let workspace: String
}

/// The list's device and workspace filter; nil means All. Never navigation: Back never changes it.
struct ChatListFilter: Equatable {
    var device: String?
    var workspace: WorkspaceRef?

    /// Persisted as three strings (empty = All) in `AppStorage`.
    init(device: String? = nil, workspace: WorkspaceRef? = nil) {
        self.device = device
        self.workspace = workspace
    }

    init(stored device: String, workspaceHost: String, workspaceID: String) {
        self.device = device.isEmpty ? nil : device
        workspace = workspaceHost.isEmpty || workspaceID.isEmpty ? nil : WorkspaceRef(host: workspaceHost, workspace: workspaceID)
    }
}

/// The filter the list actually applies. With one paired device there is nothing to filter by
/// device. A device (or a workspace's device) that is no longer paired resets to All.
func effectiveChatListFilter(_ stored: ChatListFilter, paired: [String]) -> ChatListFilter {
    var filter = stored
    if paired.count <= 1 { filter.device = nil }
    if let device = filter.device, !paired.contains(device) { filter.device = nil }
    if let scope = filter.workspace {
        if !paired.contains(scope.host) { filter.workspace = nil }
        else if let device = filter.device, device != scope.host { filter.workspace = nil }
    }
    return filter
}

// MARK: - Devices

/// One paired device's input to the merged list: its own projection, live or cached.
struct DeviceSlice {
    let id: String
    /// The host's name on this phone ("SLS"). People see hosts as devices.
    let label: String
    /// Catalog position; picks the device's colour mark.
    let index: Int
    let state: BrowseState
    /// The device's companion chats, kept out of the list.
    var hidden: Set<String> = []
    var questions: [UserQuestionCard] = []

    var structured: Bool { state.host?.capabilities.contains("chat.questions.v1") == true }
    var canPin: Bool { state.host?.capabilities.contains("chat.pin.v1") == true }
    var canReview: Bool { state.host?.capabilities.contains("chat.review.v1") == true }

    /// On structured hosts the question inbox owns input requests. A stale blocked
    /// projection must never resurrect a private child wait. Approvals stay separate.
    func requiresApproval(workspace: String, thread: String, status: String) -> Bool {
        if let attention = state.attention {
            return attention.needs.contains {
                $0.workspace_id == workspace && $0.thread_id == thread && $0.kind == .needs_approval
            }
        }
        return status == "waiting_approval"
    }
}

/// How one device is doing, for its own slim status line. No status ever empties another device.
enum DeviceStatus: Equatable {
    case online
    /// Its cached rows are shown while the live projection arrives ("Updating SLS…").
    case updating
    /// Nothing cached yet: placeholder rows in its place ("Loading SLS…").
    case loading
    /// The core raised `connection_notice` for a short outage: the quiet capsule, rows unchanged.
    case reconnecting
    /// Unreachable, offline or failed: its cached rows dimmed and tagged, with Retry.
    case offline
    /// Needs the user (pair again, review identity, update) before it can list anything new.
    case needsAttention(String)
    /// Not paired, signed out or signing out: not part of the list.
    case unpaired
}

/// A device's status from its own browse state, using the same connection rules as the
/// single-host screens (`browseBanner`): nothing until `connection_notice`, then the slim capsule;
/// red only for a lasting loss, offline or a failure.
func deviceStatus(_ state: BrowseState) -> DeviceStatus {
    if state.fatal || state.row?.fatal == true { return .offline }
    guard let host = state.host, host.auth_state != "loading" else { return hasContent(state) ? .updating : .loading }
    if needsPairing(state) || host.auth_state == "signing_out" { return .unpaired }
    if host.auth_state == "repair_required" { return .needsAttention("pair again") }
    if host.trust_proposal != nil { return .needsAttention("review its identity") }
    if host.update_required { return .needsAttention("update required") }
    if !state.networkAvailable || host.phase == "failed" { return .offline }
    if host.connection_notice && host.connection != "ready" {
        return ["failed", "reconnecting", "offline"].contains(host.connection) ? .offline : .reconnecting
    }
    if !hasContent(state) { return .loading }
    if state.savedAtMs != nil { return .updating }
    return .online
}

/// The device the list is about: the active host, the device or workspace the list is filtered to,
/// or the only one shown. Its outages get the red status line with Retry.
func isProminentDevice(_ id: String, active: String?, filter: ChatListFilter, visibleCount: Int) -> Bool {
    visibleCount <= 1 || id == active || id == filter.device || id == filter.workspace?.host
}

/// Whether a device gets its own line (or the reconnect capsule) over the list. Another device's
/// outage, often a stale pairing nobody uses, stays out of the way: its rows dim, the device chip
/// carries a quiet badge and the device menu names it. Loading and needs-attention lines show for
/// every device.
func showsDeviceLine(_ status: DeviceStatus, prominent: Bool) -> Bool {
    switch status {
    case .online, .unpaired: return false
    case .offline, .reconnecting: return prominent
    case .updating, .loading, .needsAttention: return true
    }
}

/// Offline devices whose line is suppressed, for the device chip's badge.
func quietOfflineDevices(_ visible: [DeviceSlice], active: String?, filter: ChatListFilter) -> [DeviceSlice] {
    visible.filter {
        deviceStatus($0.state) == .offline && !isProminentDevice($0.id, active: active, filter: filter, visibleCount: visible.count)
    }
}

/// A device's open questions for Needs you: every paired host that can still answer them, whichever
/// one is selected. Questions from an unreachable or revoked host can't be sent, so they wait until
/// it is back. One card per id.
func deliveredQuestions(_ cards: [UserQuestionCard], state: BrowseState) -> [UserQuestionCard] {
    switch deviceStatus(state) {
    case .offline, .needsAttention, .unpaired: return []
    case .online, .updating, .loading, .reconnecting:
        var seen: Set<String> = []
        return cards.filter { seen.insert($0.id).inserted }
    }
}

/// The devices that count as paired for the device filter (in catalog order). A device whose
/// state is still loading counts, so the chip doesn't flicker at launch.
func pairedDeviceIDs(_ slices: [DeviceSlice]) -> [String] {
    slices.filter { deviceStatus($0.state) != .unpaired }.map(\.id)
}

/// Every saved device's own projection, in catalog order, read through its per-device model.
@MainActor
func deviceSlices(_ browse: BrowseModel) -> [DeviceSlice] {
    var result: [DeviceSlice] = []
    for (index, row) in browse.hosts.rows.enumerated() {
        let model = browse.pinned(row.saved.id)
        let state = model.state
        result.append(DeviceSlice(id: row.saved.id, label: row.saved.label, index: index, state: state, hidden: model.companionThreads,
                                  questions: deliveredQuestions(model.session?.questions.cards ?? [], state: state)))
    }
    return result
}

/// The device's status as its menu row reads it.
func deviceStatusLabel(_ status: DeviceStatus) -> String {
    switch status {
    case .online: return "Online"
    case .updating: return "Updating"
    case .loading: return "Loading"
    case .reconnecting: return "Reconnecting"
    case .offline: return "Offline · showing cached"
    case .needsAttention(let text): return text.prefix(1).uppercased() + text.dropFirst()
    case .unpaired: return "Not paired"
    }
}

/// A fixed colour per catalog position, so a device keeps its mark across launches.
func deviceColor(_ index: Int) -> Color {
    let palette: [UInt32] = [0x5FA8E0, 0xE0904F, 0x9F7AEA, 0x4FBF9F, 0xE06A9A, 0xC9B03C, 0x6A8CE0, 0x8FBF4F]
    return Color(hex: palette[((index % palette.count) + palette.count) % palette.count])
}

// MARK: - Merged rows

struct ChatListID: Hashable, Codable {
    let host: String
    let workspace: String
    let thread: String
}

/// One chat row: its owning device, workspace and thread, never merged with another device's.
struct ChatListEntry: Identifiable {
    let host: String
    let deviceLabel: String
    let deviceIndex: Int
    let thread: ThreadSummary
    let workspaceLabel: String
    /// A running turn's start, for its elapsed time.
    var startedAt: Int64? = nil
    /// The device is offline: the row is cached, dimmed and tagged.
    var offline = false
    var canPin = false
    var canReview = false
    var questions: [UserQuestionCard] = []
    var id: ChatListID { ChatListID(host: host, workspace: thread.workspace_id, thread: thread.thread_id) }
    var route: HostRoute { HostRoute(host: host, route: .thread(workspace: thread.workspace_id, thread: thread.thread_id)) }
}

/// A terminal row (running terminals on the merged list; every terminal in a workspace scope).
struct ChatListTerminal: Identifiable {
    let host: String
    let deviceLabel: String
    let deviceIndex: Int
    let pane: Pane
    let workspaceLabel: String
    var offline = false
    var id: String { host + "/" + pane.workspace_id + "/" + (pane.terminal_id ?? pane.id) }
    var route: HostRoute? {
        guard let terminal = pane.terminal_id else { return nil }
        return HostRoute(host: host, route: .terminal(workspace: pane.workspace_id, terminal: terminal))
    }
}

struct MergedChatList {
    var needs: [ChatListEntry] = []
    var pinned: [ChatListEntry] = []
    var running: [ChatListEntry] = []
    /// "Recent" on the merged list; "Chats" in a workspace scope.
    var recent: [ChatListEntry] = []
    /// Archived chats, in a workspace scope only.
    var archived: [ChatListEntry] = []
    /// Running terminals (merged list) or all of the workspace's terminals (scope).
    var terminals: [ChatListTerminal] = []
    var isEmpty: Bool { needs.isEmpty && pinned.isEmpty && running.isEmpty && recent.isEmpty && terminals.isEmpty }
}

/// The Done list excludes every pending result. The count opens the other reviews.
struct FinishedChats {
    let failed: [ChatListEntry]
    let settled: [ChatListEntry]
    let pending: [ChatListEntry]
    let done: [ChatListEntry]
    let preview: ChatListEntry?
    let previewRevision: Int64?

    init(_ entries: [ChatListEntry], review: ChatReview) {
        failed = entries.filter { coreChatState($0.thread.state) == .failed }
        settled = entries.filter { coreChatState($0.thread.state) != .failed }
        let isHuman: (ChatListEntry) -> Bool = {
            $0.thread.human_initiated ?? isLegacyHumanInitiated(workspace: $0.thread.workspace_id, thread: $0.thread.thread_id)
        }
        pending = settled.filter { isHuman($0) && review.pending[$0.id] != nil }.sorted { review.precedes($0.id, $1.id) }
        done = settled.filter { !(isHuman($0) && review.pending[$0.id] != nil) }
        preview = pending.first { $0.id == review.preferred } ?? pending.first
        previewRevision = preview.flatMap { review.pending[$0.id] }
    }
}

/// The core's live state per thread in one workspace (C11), from the device's attention set.
func attentionStates(_ attention: AttentionView?, workspace: String) -> [String: AttentionChatState] {
    guard let attention else { return [:] }
    var states: [String: AttentionChatState] = [:]
    for chat in attention.recent where chat.workspace_id == workspace { states[chat.thread_id] = chat.state }
    for chat in attention.running where chat.workspace_id == workspace { states[chat.thread_id] = .running }
    for chat in attention.failed where chat.workspace_id == workspace { states[chat.thread_id] = .failed }
    for need in attention.needs where need.workspace_id == workspace { states[need.thread_id] = .needs_you }
    return states
}

/// Merges each visible device's own sections. Needs you, Running and Recent merge by recency,
/// ties keeping catalog (device) order; Recent is capped on the merged list only. A device's rows
/// come only from its own slice, so a late or slow response can never touch another device's rows.
func mergeChatList(_ slices: [DeviceSlice], filter: ChatListFilter, recentLimit: Int, query: String = "",
                   review: ChatReview = ChatReview()) -> MergedChatList {
    var out = MergedChatList()
    for slice in slices {
        if let device = filter.device, device != slice.id { continue }
        if let scope = filter.workspace, scope.host != slice.id { continue }
        let status = deviceStatus(slice.state)
        if status == .unpaired { continue }
        let offline = status == .offline
        let all = listedWorkspaces(slice.state.workspaces?.items ?? [])
        var labels: [String: String] = [:]
        for workspace in all { labels[workspace.workspace_id] = workspaceDisplayLabel(workspace, among: all) }
        let panes = visiblePanes(slice.state.home?.items ?? [], hidden: slice.hidden)
        func entry(_ thread: ThreadSummary, running: Bool = false) -> ChatListEntry {
            let started = running ? panes.first(where: { $0.thread_id == thread.thread_id })?.started_at_ms : nil
            return ChatListEntry(host: slice.id, deviceLabel: slice.label, deviceIndex: slice.index, thread: thread,
                                 workspaceLabel: labels[thread.workspace_id] ?? thread.workspace_id, startedAt: started,
                                 offline: offline, canPin: slice.canPin, canReview: slice.canReview)
        }
        func terminal(_ pane: Pane) -> ChatListTerminal {
            ChatListTerminal(host: slice.id, deviceLabel: slice.label, deviceIndex: slice.index, pane: pane,
                             workspaceLabel: labels[pane.workspace_id] ?? pane.workspace_id, offline: offline)
        }
        var pinnedIDs: Set<ChatListID> = []
        func bucket(_ thread: ThreadSummary) {
            if thread.pinned {
                let row = entry(thread, running: coreChatState(thread.state) == .running)
                if pinnedIDs.insert(row.id).inserted { out.pinned.append(row) }
                return
            }
            switch coreChatState(thread.state) {
            case .needs_you:
                if !slice.structured || slice.requiresApproval(workspace: thread.workspace_id, thread: thread.thread_id, status: thread.status) {
                    out.needs.append(entry(thread))
                } else {
                    var idle = thread
                    idle.state = AttentionChatState.idle.rawValue
                    out.recent.append(entry(idle))
                }
            case .failed: out.recent.append(entry(thread))
            case .running: out.running.append(entry(thread, running: true))
            case .unread, .idle: out.recent.append(entry(thread))
            }
        }
        // A question may arrive before its chat is in the catalog, or belong to a
        // companion thread normally hidden here. Keep one row per host/workspace/chat.
        let forms = slice.questions.filter { $0.open && (filter.workspace == nil || $0.workspace_id == filter.workspace?.workspace) }
        let questionsByThread = Dictionary(grouping: forms, by: \.thread_id)
        let asking = questionsByThread.keys
        var shown: Set<String> = []
        for card in forms where shown.insert(card.thread_id).inserted {
            var thread = all.first { $0.workspace_id == card.workspace_id }?.threads.first { $0.thread_id == card.thread_id }
                ?? ThreadSummary(workspace_id: card.workspace_id, thread_id: card.thread_id, title: card.title, provider: "",
                                 model: nil, cwd: nil, open: true, archived: false, last_activity_at_ms: nil,
                                 status: "blocked", history_bucket: "")
            thread.state = AttentionChatState.needs_you.rawValue
            let approval = slice.requiresApproval(workspace: card.workspace_id, thread: card.thread_id, status: thread.status)
            thread.status = approval ? "waiting_approval" : "blocked"
            var row = entry(thread)
            row.questions = questionsByThread[card.thread_id] ?? []
            out.needs.append(row)
        }
        if let scope = filter.workspace {
            guard let workspace = all.first(where: { $0.workspace_id == scope.workspace }) else { continue }
            let live = attentionStates(slice.state.attention, workspace: workspace.workspace_id)
            for thread in workspaceThreads(workspace, hidden: slice.hidden) where listed(thread) && !asking.contains(thread.thread_id) {
                var current = thread
                if let state = live[thread.thread_id] { current.state = state.rawValue }
                if current.archived { out.archived.append(entry(current)) } else { bucket(current) }
            }
            for pane in visiblePanes(workspace.panes, hidden: slice.hidden) where pane.kind == "terminal" && pane.terminal_id != nil {
                out.terminals.append(terminal(pane))
            }
        } else {
            if slice.state.attention != nil {
                let sections = homeSections(slice.state, limit: 500, hidden: slice.hidden)
                for thread in sections.needs where !asking.contains(thread.thread_id) { bucket(thread) }
                for thread in sections.running where !asking.contains(thread.thread_id) {
                    if thread.pinned { bucket(thread) } else { out.running.append(entry(thread, running: true)) }
                }
                for thread in sections.recent where !asking.contains(thread.thread_id) {
                    if thread.pinned { bucket(thread) } else { out.recent.append(entry(thread)) }
                }
                // Pinned chats and pending reviews may outlive the core's capped Recent projection.
                let pending = Set(review.pending.keys.filter { $0.host == slice.id })
                let visible = Set((out.running + out.needs + out.recent + out.pinned).map(\.id))
                for workspace in all where workspace.open {
                    let live = attentionStates(slice.state.attention, workspace: workspace.workspace_id)
                    for thread in workspace.threads where !thread.archived && listed(thread) && !slice.hidden.contains(thread.thread_id) && !asking.contains(thread.thread_id) {
                        var current = thread
                        if let state = live[thread.thread_id] { current.state = state.rawValue }
                        let id = ChatListID(host: slice.id, workspace: workspace.workspace_id, thread: thread.thread_id)
                        if current.pinned {
                            if !visible.contains(id) { bucket(current) }
                        } else if pending.contains(id), !visible.contains(id) {
                            out.recent.append(entry(current))
                        }
                    }
                }
            } else {
                // A cached projection has no attention set: the catalog's own chat states (C11).
                for thread in all.filter(\.open).flatMap(\.threads)
                    where !thread.archived && listed(thread) && !asking.contains(thread.thread_id) && !slice.hidden.contains(thread.thread_id) { bucket(thread) }
            }
            for pane in panes where pane.kind == "terminal" && pane.terminal_id != nil && pane.can_stop {
                out.terminals.append(terminal(pane))
            }
        }
    }
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    func keep(_ entry: ChatListEntry) -> Bool {
        needle.isEmpty || entry.thread.title.localizedCaseInsensitiveContains(needle)
            || entry.questions.contains { $0.title.localizedCaseInsensitiveContains(needle) }
            || entry.workspaceLabel.localizedCaseInsensitiveContains(needle) || entry.deviceLabel.localizedCaseInsensitiveContains(needle)
    }
    out.needs = byRecency(out.needs.filter(keep))
    out.pinned = byPinOrder(out.pinned.filter(keep))
    out.running = byRecency(out.running.filter(keep))
    out.archived = byRecency(out.archived.filter(keep))
    let recent = byRecency(out.recent.filter(keep))
    out.recent = filter.workspace == nil ? Array(recent.prefix(max(0, recentLimit))) : recent
    out.terminals = out.terminals.filter { needle.isEmpty || $0.pane.title.localizedCaseInsensitiveContains(needle) }
    return out
}

/// Oldest pinned first (matching desktop's pin order); un-timestamped rows fall back to recency.
private func byPinOrder(_ entries: [ChatListEntry]) -> [ChatListEntry] {
    entries.enumerated().sorted { a, b in
        let l = a.element.thread.pinned_at_ms ?? .max, r = b.element.thread.pinned_at_ms ?? .max
        if l != r { return l < r }
        let al = a.element.thread.last_activity_at_ms ?? .min, ar = b.element.thread.last_activity_at_ms ?? .min
        return al != ar ? al > ar : a.offset < b.offset
    }.map(\.element)
}

/// Newest activity first; untimed rows keep their place after the timed ones (stable).
private func byRecency(_ entries: [ChatListEntry]) -> [ChatListEntry] {
    entries.enumerated().sorted { a, b in
        let l = a.element.thread.last_activity_at_ms ?? .min, r = b.element.thread.last_activity_at_ms ?? .min
        return l != r ? l > r : a.offset < b.offset
    }.map(\.element)
}

/// "verde · SLS · 5 min ago": the workspace is dropped inside a workspace scope and the device
/// when the list shows one device only.
func chatListSubtitle(workspace: String?, device: String?, state: String?, time: String?, offline: Bool) -> String {
    rowSubtitle([workspace, device, state, time, offline ? "offline" : nil]) ?? ""
}

// MARK: - Workspace menu

struct WorkspaceChoice: Identifiable {
    let ref: WorkspaceRef
    let label: String
    let needs: Int
    let open: Bool
    var id: WorkspaceRef { ref }
}

/// One device's group in the workspace menu.
struct DeviceWorkspaces: Identifiable {
    let id: String
    let label: String
    let status: DeviceStatus
    let open: [WorkspaceChoice]
    let closed: [WorkspaceChoice]
}

/// Workspaces grouped under each visible device (only the filtered one when filtering), in the
/// core's recency order, with each workspace's needs-you count.
func workspaceMenuGroups(_ slices: [DeviceSlice], device: String?) -> [DeviceWorkspaces] {
    slices.compactMap { slice in
        if let device, device != slice.id { return nil }
        let status = deviceStatus(slice.state)
        if status == .unpaired { return nil }
        let all = listedWorkspaces(slice.state.workspaces?.items ?? [])
        let ordered = switcherWorkspaces(all)
        func choice(_ workspace: Workspace) -> WorkspaceChoice {
            var threads = Set(slice.questions.filter { $0.open && $0.workspace_id == workspace.workspace_id }.map(\.thread_id))
            if let attention = slice.state.attention {
                threads.formUnion(attention.needs.filter {
                    $0.workspace_id == workspace.workspace_id && !slice.hidden.contains($0.thread_id) &&
                        (!slice.structured || $0.kind == .needs_approval)
                }.map(\.thread_id))
            } else {
                threads.formUnion(workspace.threads.filter {
                    coreChatState($0.state) == .needs_you && !slice.hidden.contains($0.thread_id) &&
                        (!slice.structured || $0.status == "waiting_approval")
                }.map(\.thread_id))
            }
            return WorkspaceChoice(ref: WorkspaceRef(host: slice.id, workspace: workspace.workspace_id),
                                   label: workspaceDisplayLabel(workspace, among: all), needs: threads.count, open: workspace.open)
        }
        return DeviceWorkspaces(id: slice.id, label: slice.label, status: status,
                                open: ordered.filter(\.open).map(choice), closed: ordered.filter { !$0.open }.map(choice))
    }
}

/// The workspace chip: "All workspaces", or the workspace with its device when the list spans
/// several ("verde · SLS"), so same-named workspaces are never confused.
func workspaceChipLabel(_ filter: ChatListFilter, slices: [DeviceSlice], multiDevice: Bool) -> String {
    guard let scope = filter.workspace, let slice = slices.first(where: { $0.id == scope.host }) else { return "All workspaces" }
    let all = listedWorkspaces(slice.state.workspaces?.items ?? [])
    let name = all.first { $0.workspace_id == scope.workspace }.map { workspaceDisplayLabel($0, among: all) } ?? "Workspace"
    return multiDevice && filter.device == nil ? name + " · " + slice.label : name
}

/// "verde · SLS" for a chat header: the chat's workspace and the device that owns it.
func chatPlaceLabel(workspace: String?, device: String?) -> String? { rowSubtitle([workspace, device]) }

// MARK: - View

/// In wide two-pane layouts the open chat renders the full answerable card inline; the sidebar
/// shows a compact "Needs you" jump row instead so two full copies never appear side by side.
func sidebarShowsInlineQuestionCard(docked: Bool) -> Bool { !docked }

struct ChatListActions {
    var open: (HostRoute) -> Void
    var settings: () -> Void
    var manageDevices: () -> Void
    var insights: (() -> Void)? = nil
    var pair: () -> Void
    /// Hides the list column (700 points and up); nil when the list is the stack's root.
    var hideList: (() -> Void)? = nil
    var pin: ((ChatListEntry, Bool) -> Void)? = nil
    var review: ((ChatListEntry, Int64?) -> Void)? = nil
    #if DEBUG
    /// Hosted tests cannot reliably enumerate virtual SwiftUI buttons inside List cells.
    var reviewCountAppeared: ((Int, @escaping () -> Void) -> Void)? = nil
    #endif
}

/// What a device choice is for when the list spans several devices.
private enum DevicePurpose: Identifiable {
    case newChat, newWorkspace, history, newTerminal
    var id: Int {
        switch self {
        case .newChat: return 0
        case .newWorkspace: return 1
        case .history: return 2
        case .newTerminal: return 3
        }
    }
    var title: String {
        switch self {
        case .newChat: return "New chat on which device?"
        case .newWorkspace: return "New workspace on which device?"
        case .history: return "Whose chats?"
        case .newTerminal: return "New terminal on which device?"
        }
    }
}

/// The chat list's one horizontal inset: the header's chips, the search field, the workspace
/// shortcuts and every row's content start here, so they line up in a column and full width.
let chatListInset: CGFloat = 16
/// A 44-point icon button's glyph sits about this far inside its frame; the header's trailing
/// padding takes it off so the last glyph ends on the rows' content edge.
private let iconButtonSlack: CGFloat = 12

/// "Devices: All devices" / "Devices: SLS": the device menu's label and what VoiceOver reads.
func deviceMenuTitle(_ chosen: String?) -> String { chosen ?? "All devices" }
func deviceMenuAccessibility(_ chosen: String?, quietOffline: Int = 0) -> String {
    "Devices: " + deviceMenuTitle(chosen) + (quietOffline > 0 ? " · \(quietOffline) offline" : "")
}

/// The one chat list, with its context header. The same view is the stack's root under 700
/// points and the list column beside the content from 700.
struct ChatListView: View {
    let browse: BrowseModel
    @Binding var filter: ChatListFilter
    @Binding var query: String
    @Binding var searching: Bool
    /// The route on screen beside the list (highlighted when the list is a column).
    let selected: HostRoute?
    let actions: ChatListActions
    @Environment(\.adaptive) private var adaptive
    @Environment(\.companionEntry) private var companionEntry
    @Environment(\.openQuestionDetails) private var openQuestionDetails
    @Environment(\.companionLauncher) private var launcher
    @State private var devicePurpose: DevicePurpose?
    @State private var showArchived = false
    @State private var showDone = false
    @State private var showReviews = false
    @State private var undoReview: ChatListID?
    @State private var undoEntry: ChatListEntry?
    @State private var undoRevision: Int64 = 0
    @AppStorage(ChatReview.key) private var reviewData = Data()
    @FocusState private var searchFocused: Bool

    private var slices: [DeviceSlice] { deviceSlices(browse) }

    var body: some View {
        let _ = RenderProbe.hit("ChatListView")
        let slices = self.slices
        let paired = pairedDeviceIDs(slices)
        let current = effectiveChatListFilter(filter, paired: paired)
        let multi = paired.count > 1
        let visible = slices.filter { paired.contains($0.id) && (current.device == nil || current.device == $0.id) }
        let review = ChatReview.read(reviewData)
        let merged = mergeChatList(slices, filter: current, recentLimit: .max, query: searching ? query : "", review: review)
        let finished = FinishedChats(merged.recent, review: review)
        VStack(spacing: 0) {
            header(slices: slices, paired: paired, current: current, multi: multi)
            statusLines(visible, current: current)
            if searching { searchField }
            if let scope = current.workspace, let slice = slices.first(where: { $0.id == scope.host }) {
                scopeShortcuts(scope, slice: slice)
            }
            TimelineView(.periodic(from: .now, by: relativeTimeRefresh)) { context in
                let now = Int64(context.date.timeIntervalSince1970 * 1000)
                list(merged, finished: finished, visible: visible, current: current, multi: multi, now: now, paired: paired)
            }
            newChatBar(current: current, slices: slices, paired: paired, multi: multi)
        }
        .background(VerdeTheme.background)
        .overlay(alignment: .top) { reconnectCapsule(visible, current: current) }
        // A lazy List section can lose its presentation host when SwiftUI rebuilds the rows.
        .accessibleSheet(isPresented: $showReviews) {
            reviewPicker(finished, showWorkspace: current.workspace == nil, showDevice: multi && current.device == nil)
        }
        .confirmationDialog(devicePurpose?.title ?? "", isPresented: Binding(get: { devicePurpose != nil }, set: { if !$0 { devicePurpose = nil } }),
                            titleVisibility: .visible, presenting: devicePurpose) { purpose in
            ForEach(slices.filter { paired.contains($0.id) }, id: \.id) { slice in
                Button(slice.label) { perform(purpose, host: slice.id, slices: slices) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: current) { _, _ in
            showArchived = false
            showDone = false
            showReviews = false
            undoReview = nil
        }
    }

    // MARK: Header

    private func header(slices: [DeviceSlice], paired: [String], current: ChatListFilter, multi: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: actions.hideList == nil ? 6 : 0) {
                if multi { deviceMenu(slices: slices, paired: paired, current: current).layoutPriority(1) }
                else { VerdeWordmark() }
                Spacer(minLength: 4)
                Button {
                    searching.toggle()
                    if searching { searchFocused = true } else { query = "" }
                } label: {
                    Image(systemName: "magnifyingglass").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect()
                .accessibilityLabel(searching ? "Close search" : "Search chats")
                .accessibilityIdentifier("chat-list-search")
                NeedsYouButton()
                if companionEntry?.showsDock(in: adaptive) != true { companionButton }
                moreMenu(slices: slices, paired: paired, current: current, multi: multi)
            }
            HStack(spacing: 6) {
                workspaceMenu(slices: slices, current: current, multi: multi)
                Spacer(minLength: 4)
            }
            if let companionEntry, companionEntry.showsDock(in: adaptive) {
                CompanionDock(entry: companionEntry)
            }
        }
        .padding(.leading, chatListInset).padding(.trailing, chatListInset - iconButtonSlack)
        .padding(.top, 4).padding(.bottom, 6)
        .foregroundStyle(VerdeTheme.text)
    }

    /// The single companion entry: the retained/active avatar, or a way to meet the first companion
    /// ONLY once the global roster is confirmed empty.
    @ViewBuilder private var companionButton: some View {
        if let companionEntry,
           (companionEntry.sidebarDisplay?.selected != nil ||
            (companionEntry.sidebarDisplay == nil && (!companionEntry.roster.entries.isEmpty || companionEntry.model.face != nil))) {
            CompanionHeaderButton(inList: true)
        } else if let launcher,
                  (companionEntry?.sidebarDisplay?.confirmedEmpty == true ||
                   (companionEntry?.sidebarDisplay == nil && (launcher.model.available || (companionEntry?.roster.anySupported == true)))) {
            Button(action: launcher.open) {
                Image(systemName: "person.crop.circle.badge.plus").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect()
            .accessibilityLabel("Companion")
            .accessibilityIdentifier("chat-list-companion")
        }
    }

    private func chip<ChipLabel: View>(_ accessibility: String, @ViewBuilder label: () -> ChipLabel) -> some View {
        HStack(spacing: 6) {
            label()
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(VerdeTheme.muted)
        }
        .font(VerdeTheme.ui(13, bold: true))
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(minHeight: 32)
        .background(VerdeTheme.panel, in: Capsule())
        .overlay(Capsule().stroke(VerdeTheme.border))
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityLabel(accessibility)
    }

    private func deviceMenu(slices: [DeviceSlice], paired: [String], current: ChatListFilter) -> some View {
        let chosen = slices.first { $0.id == current.device }
        // Another device's outage is a quiet dot on the chip, not a red line over the list.
        let visible = slices.filter { paired.contains($0.id) && (current.device == nil || current.device == $0.id) }
        let quiet = quietOfflineDevices(visible, active: browse.hosts.active, filter: current).count
        return Menu {
            Button { filter.device = nil } label: {
                if current.device == nil { Label("All connected devices", systemImage: "checkmark") } else { Text("All connected devices") }
            }
            Section {
                ForEach(slices.filter { paired.contains($0.id) }, id: \.id) { slice in
                    let status = deviceStatusLabel(deviceStatus(slice.state))
                    Button {
                        filter.device = slice.id
                        if let scope = filter.workspace, scope.host != slice.id { filter.workspace = nil }
                    } label: {
                        if current.device == slice.id {
                            Label { Text(slice.label); Text(status) } icon: { Image(systemName: "checkmark") }
                        } else {
                            Text(slice.label); Text(status)
                        }
                    }
                }
            }
            Section {
                if let insights = actions.insights {
                    Button(action: insights) { Label("Machines & Usage", systemImage: "gauge.with.dots.needle.33percent") }
                }
                Button(action: actions.pair) { Label("Pair a device…", systemImage: "plus") }
                    .disabled(browse.hosts.rows.count >= HostsModel.maxHosts)
                Button(action: actions.manageDevices) { Label("Manage devices…", systemImage: "desktopcomputer") }
            }
        } label: {
            // A visible label, not a bare ▾: the devices icon, "All devices" or the device's name, and
            // the chevron. A long device name truncates; "All devices" always fits.
            chip(deviceMenuAccessibility(chosen?.label, quietOffline: quiet)) {
                Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 12)).accessibilityHidden(true)
                Text(deviceMenuTitle(chosen?.label)).fixedSize(horizontal: chosen == nil, vertical: false)
                if quiet > 0 {
                    Circle().fill(VerdeTheme.subtle).frame(width: 6, height: 6).accessibilityHidden(true)
                }
            }
        }
        .hoverEffect()
        .accessibilityIdentifier("device-chip")
    }

    private func workspaceMenu(slices: [DeviceSlice], current: ChatListFilter, multi: Bool) -> some View {
        let groups = workspaceMenuGroups(slices, device: current.device)
        let closed = groups.filter { !$0.closed.isEmpty }
        return Menu {
            Button { filter.workspace = nil } label: {
                if current.workspace == nil { Label("All workspaces", systemImage: "checkmark") } else { Text("All workspaces") }
            }
            ForEach(groups) { group in
                Section(multi ? group.label + (group.status == .online ? "" : " · " + deviceStatusLabel(group.status)) : "Workspaces") {
                    ForEach(group.open) { item in workspaceButton(item, current: current) }
                }
            }
            if !closed.isEmpty {
                Menu {
                    ForEach(closed) { group in
                        Section(multi ? group.label : "Closed") {
                            ForEach(group.closed) { item in
                                Button { reopen(item.ref) } label: { Text(item.label) }
                            }
                        }
                    }
                } label: { Label("Closed workspaces", systemImage: "archivebox") }
            }
            Button { chooseDevice(.newWorkspace, current: current, slices: slices) } label: {
                Label("New workspace…", systemImage: "folder.badge.plus")
            }
        } label: {
            chip("Workspace filter: " + workspaceChipLabel(current, slices: slices, multiDevice: multi)) {
                Image(systemName: "square.grid.2x2").font(.system(size: 12))
                Text(workspaceChipLabel(current, slices: slices, multiDevice: multi))
            }
        }
        .hoverEffect()
        .accessibilityIdentifier("workspace-chip")
    }

    private func workspaceButton(_ item: WorkspaceChoice, current: ChatListFilter) -> some View {
        let count = item.needs > 0 ? needsYouCount(item.needs) : ""
        return Button { filter.workspace = item.ref } label: {
            if current.workspace == item.ref {
                Label { Text(item.label); Text(count) } icon: { Image(systemName: "checkmark") }
            } else {
                Text(item.label); Text(count)
            }
        }
    }

    private func moreMenu(slices: [DeviceSlice], paired: [String], current: ChatListFilter, multi: Bool) -> some View {
        Menu {
            if let companionEntry {
                Button(action: companionEntry.openRoster) { Label("Companions", systemImage: "person.2") }
            }
            if let insights = actions.insights {
                Button(action: insights) { Label("Machines & Usage", systemImage: "gauge.with.dots.needle.33percent") }
            }
            Button { chooseDevice(.history, current: current, slices: slices) } label: { Label("All chats", systemImage: "clock") }
            Button { chooseDevice(.newTerminal, current: current, slices: slices) } label: { Label("New terminal", systemImage: "terminal") }
            if !multi {
                // One paired device hides the device chip; pairing stays one menu away.
                Button(action: actions.pair) { Label("Pair a device…", systemImage: "plus") }
                    .disabled(browse.hosts.rows.count >= HostsModel.maxHosts)
                Button(action: actions.manageDevices) { Label("Devices…", systemImage: "desktopcomputer") }
            }
            Button(action: actions.settings) { Label("Settings", systemImage: "gearshape") }
            if let hide = actions.hideList {
                Divider()
                Button(action: hide) { Label("Hide sidebar", systemImage: "sidebar.left") }
                    .accessibilityIdentifier("sidebar-hide-menu")
            }
        } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .hoverEffect()
        .accessibilityLabel("More")
        .accessibilityIdentifier("chat-list-more")
    }

    // MARK: Device status

    @ViewBuilder private func statusLines(_ visible: [DeviceSlice], current: ChatListFilter) -> some View {
        ForEach(visible.filter {
            showsDeviceLine(deviceStatus($0.state), prominent: isProminentDevice($0.id, active: browse.hosts.active, filter: current,
                                                                                 visibleCount: visible.count))
        }, id: \.id) { slice in
            let status = deviceStatus(slice.state)
            switch status {
            case .updating, .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text((status == .updating ? "Updating " : "Loading ") + slice.label + "…")
                    Spacer(minLength: 0)
                }
                .font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
                .padding(.horizontal, 16).frame(minHeight: 24)
                .accessibilityElement(children: .combine)
            case .offline:
                HStack(spacing: 8) {
                    Circle().fill(VerdeTheme.danger).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(slice.label + " offline · " + (hasContent(slice.state) ? "showing cached" : "nothing cached")).lineLimit(1)
                    Spacer(minLength: 0)
                    Button("Retry") { Task { await browse.pinned(slice.id).refresh() } }
                        .font(VerdeTheme.ui(12, bold: true)).frame(minHeight: 32).hoverEffect()
                        .disabled(browse.pinned(slice.id).refreshing)
                }
                .font(VerdeTheme.ui(12))
                .padding(.horizontal, 16).padding(.vertical, 2)
                .background(VerdeTheme.danger.opacity(0.12))
                .accessibilityElement(children: .combine)
                .accessibilityAction(named: "Retry") { Task { await browse.pinned(slice.id).refresh() } }
            case .needsAttention(let text):
                HStack(spacing: 8) {
                    Circle().fill(VerdeTheme.warning).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(slice.label + ": " + text).lineLimit(1)
                    Spacer(minLength: 0)
                    Button("Fix", action: actions.manageDevices).font(VerdeTheme.ui(12, bold: true)).frame(minHeight: 32).hoverEffect()
                }
                .font(VerdeTheme.ui(12))
                .padding(.horizontal, 16).padding(.vertical, 2)
                .background(VerdeTheme.danger.opacity(0.12))
                .accessibilityElement(children: .combine)
            case .online, .reconnecting, .unpaired:
                EmptyView()
            }
        }
    }

    /// The quiet "Reconnecting…" capsule over the top of the list (never a row), per device.
    @ViewBuilder private func reconnectCapsule(_ visible: [DeviceSlice], current: ChatListFilter) -> some View {
        let names = visible.filter {
            deviceStatus($0.state) == .reconnecting
                && isProminentDevice($0.id, active: browse.hosts.active, filter: current, visibleCount: visible.count)
        }.map(\.label)
        if !names.isEmpty {
            SlimBanner(text: "Reconnecting to " + names.joined(separator: ", ") + "…").padding(.top, 52)
        }
    }

    // MARK: Search

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(VerdeTheme.subtle).accessibilityHidden(true)
            TextField("Search chats", text: $query)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .accessibilityIdentifier("chat-list-search-field")
            Button {
                query = ""
                searching = false
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(VerdeTheme.subtle).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect()
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close search")
        }
        .padding(.leading, 12)
        .frame(minHeight: 44)
        .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, chatListInset).padding(.bottom, 6)
    }

    // MARK: Workspace scope

    private func scopeShortcuts(_ scope: WorkspaceRef, slice: DeviceSlice) -> some View {
        let workspace = slice.state.workspaces?.items.first { $0.workspace_id == scope.workspace }
        let terminals = visiblePanes(workspace?.panes ?? [], hidden: slice.hidden).filter { $0.kind == "terminal" && $0.terminal_id != nil }
        let writable = canWrite(slice.state.host) && workspace?.path.isEmpty == false
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                shortcut("Changes", icon: "plusminus") { actions.open(HostRoute(host: scope.host, route: .changes(scope.workspace))) }
                shortcut("Files", icon: "folder") { actions.open(HostRoute(host: scope.host, route: .files(scope.workspace))) }
                Menu {
                    ForEach(terminals, id: \.id) { pane in
                        if let id = pane.terminal_id {
                            Button(pane.title.isEmpty ? "Terminal" : pane.title) {
                                actions.open(HostRoute(host: scope.host, route: .terminal(workspace: scope.workspace, terminal: id)))
                            }
                        }
                    }
                    if writable {
                        Button { actions.open(HostRoute(host: scope.host, route: .newTerminal(workspace: scope.workspace, request: UUID()))) } label: {
                            Label("New terminal", systemImage: "plus")
                        }
                    }
                    if terminals.isEmpty && !writable { Text("No terminals") }
                } label: { shortcutLabel("Terminals" + (terminals.isEmpty ? "" : " \(terminals.count)"), icon: "terminal") }
                .hoverEffect()
                shortcut("Workspace", icon: "gearshape") { actions.open(HostRoute(host: scope.host, route: .workspace(scope.workspace))) }
            }
            .padding(.horizontal, chatListInset)
        }
        .padding(.bottom, 4)
    }

    private func shortcut(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { shortcutLabel(title, icon: icon) }.buttonStyle(.plain).hoverEffect()
    }

    private func shortcutLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold))
            Text(title).font(VerdeTheme.ui(13))
        }
        .foregroundStyle(VerdeTheme.text)
        .padding(.horizontal, 10).frame(minHeight: 32)
        .background(VerdeTheme.alternate, in: Capsule())
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    // MARK: List

    private func list(_ merged: MergedChatList, finished: FinishedChats, visible: [DeviceSlice], current: ChatListFilter, multi: Bool, now: Int64,
                      paired: [String]) -> some View {
        let showDevice = multi && current.device == nil
        let showWorkspace = current.workspace == nil
        let placeholders = visible.filter { deviceStatus($0.state) == .loading }
        return List {
            if paired.isEmpty {
                Section {
                    Text(browse.hosts.loading ? "Loading devices…" : "Pair this \(localDeviceModel) with a computer running verde to see its chats.")
                        .foregroundStyle(VerdeTheme.muted)
                    if !browse.hosts.loading { Button("Pair a device", action: actions.pair).modifier(PrimaryRow()).accessibilityIdentifier("pairHost") }
                }
            }
            if !merged.needs.isEmpty {
                TitledSection("Needs you") {
                    ForEach(merged.needs) { entry in
                        if entry.questions.isEmpty || entry.thread.status == "waiting_approval" {
                            row(entry, showWorkspace: showWorkspace, showDevice: showDevice, now: now)
                        }
                        if let session = browse.hosts.session(entry.host) {
                            ForEach(entry.questions) { card in
                                if sidebarShowsInlineQuestionCard(docked: adaptive.tier.docked) {
                                    let source = chatPlaceLabel(workspace: card.companionID == nil ? entry.workspaceLabel : nil,
                                                                device: showDevice ? entry.deviceLabel : nil)
                                    QuestionCardView(card: card, session: session, feed: session.questions, source: source) {
                                        openQuestionDetails(entry.host, card)
                                    }
                                    .buttonStyle(.borderless)
                                } else {
                                    compactQuestionRow(entry: entry, card: card, showWorkspace: showWorkspace, showDevice: showDevice)
                                }
                            }
                        }
                    }
                }
            }
            if !merged.pinned.isEmpty {
                TitledSection("Pinned") {
                    ForEach(merged.pinned) { row($0, showWorkspace: showWorkspace, showDevice: showDevice, now: now) }
                }
            }
            if !merged.running.isEmpty || (!merged.terminals.isEmpty && current.workspace == nil) {
                TitledSection("Active") {
                    ForEach(merged.running) { row($0, showWorkspace: showWorkspace, showDevice: showDevice, now: now) }
                    if current.workspace == nil {
                        ForEach(merged.terminals) { terminalRow($0, showWorkspace: showWorkspace, showDevice: showDevice) }
                    }
                }
            }
            if !merged.recent.isEmpty {
                finishedSections(finished, showWorkspace: showWorkspace, showDevice: showDevice, now: now)
            }
            ForEach(placeholders, id: \.id) { slice in
                Section {
                    ForEach(0..<2, id: \.self) { _ in placeholderRow(slice, showDevice: showDevice) }
                }
            }
            if current.workspace != nil && !merged.archived.isEmpty {
                Section {
                    Button { showArchived.toggle() } label: {
                        HStack {
                            Text("Archived (\(merged.archived.count))").foregroundStyle(VerdeTheme.muted)
                            Spacer()
                            Image(systemName: showArchived ? "chevron.down" : "chevron.right").font(.caption).foregroundStyle(VerdeTheme.subtle)
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect()
                    .accessibilityValue(showArchived ? "expanded" : "collapsed")
                    if showArchived {
                        ForEach(merged.archived) { row($0, showWorkspace: false, showDevice: false, now: now) }
                    }
                }
            }
            if !paired.isEmpty && merged.isEmpty && placeholders.isEmpty {
                Section {
                    Text(searching && !query.isEmpty ? "No chats match." : current.workspace == nil ? "Nothing is running or waiting on you." : "No chats in this workspace yet.")
                        .foregroundStyle(VerdeTheme.muted)
                    if searching && !query.isEmpty {
                        Button("Search all chat history") { chooseDevice(.history, current: current, slices: visible) }
                    }
                }
            }
        }
        .listStyle(.plain)
        // Rows start on the header's inset (not the system margin, which differs by device).
        .contentMargins(.horizontal, chatListInset, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 44)
        .refreshable { await refresh(visible) }
    }

    @ViewBuilder private func finishedSections(_ finished: FinishedChats, showWorkspace: Bool, showDevice: Bool, now: Int64) -> some View {
        if !finished.failed.isEmpty {
            TitledSection("Failed") {
                ForEach(finished.failed) { row($0, showWorkspace: showWorkspace, showDevice: showDevice, now: now) }
            }
        }
        if searching {
            if !finished.settled.isEmpty {
                TitledSection("Chats") {
                    ForEach(finished.settled) { row($0, showWorkspace: showWorkspace, showDevice: showDevice, now: now) }
                }
            }
        } else if !finished.settled.isEmpty {
            Section {
                if let preview = finished.preview, let revision = finished.previewRevision {
                    HStack(spacing: 4) {
                        row(preview, showWorkspace: showWorkspace, showDevice: showDevice, now: now)
                        Button {
                            var latest = ChatReview.read(reviewData)
                            latest.finish(preview.id, revision: revision)
                            reviewData = latest.data
                            undoReview = preview.id
                            undoEntry = preview
                            undoRevision = revision
                            if preview.canReview { actions.review?(preview, max(revision, now)) }
                        } label: {
                            Image(systemName: "checkmark").frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .hoverEffect()
                        .accessibilityLabel("Mark \(preview.thread.title) reviewed")
                        .accessibilityIdentifier("review-check")
                    }
                    .listRowBackground(VerdeTheme.accent.opacity(0.09))
                }
                doneHeader(finished.pending.count)
                if showDone {
                    if finished.done.isEmpty {
                        Text("No reviewed chats yet.").foregroundStyle(VerdeTheme.muted).textSelection(.enabled)
                    }
                    ForEach(finished.done) {
                        row($0, showWorkspace: showWorkspace, showDevice: showDevice, now: now)
                    }
                }
            }
        }
    }

    private func reviewPicker(_ finished: FinishedChats, showWorkspace: Bool, showDevice: Bool) -> some View {
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        return NavigationStack {
            List(finished.pending) { item in
                ChatListRow(entry: item, now: now, showWorkspace: showWorkspace, showDevice: showDevice,
                            selected: item.id == finished.preview?.id) {
                    var latest = ChatReview.read(reviewData)
                    latest.prefer(item.id)
                    reviewData = latest.data
                    showReviews = false
                    actions.open(item.route)
                }
            }
            .navigationTitle("To review")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { showReviews = false }.keyboardShortcut(.cancelAction)
                }
            }
        }
    }

    private func doneHeader(_ count: Int) -> some View {
        HStack(spacing: 6) {
            Button { showDone.toggle() } label: {
                HStack {
                    Image(systemName: showDone ? "chevron.down" : "chevron.right").font(.caption)
                    Text("Done")
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            .foregroundStyle(VerdeTheme.muted)
            .accessibilityValue(showDone ? "expanded" : "collapsed")
            if let id = undoReview {
                Button("Undo") {
                    var latest = ChatReview.read(reviewData)
                    latest.undo(id, revision: undoRevision)
                    reviewData = latest.data
                    if let entry = undoEntry, entry.canReview { actions.review?(entry, nil) }
                    undoReview = nil
                    undoEntry = nil
                }
                .frame(minWidth: 44, minHeight: 44)
                .task(id: id) {
                    try? await Task.sleep(for: .seconds(5))
                    if !Task.isCancelled { undoReview = nil }
                }
            }
            if count > 0 {
                let openReviews = { showReviews = true }
                Button(action: openReviews) {
                    Text("\(count) to review").font(VerdeTheme.ui(13, bold: true))
                        .padding(.horizontal, 10).frame(minHeight: 32)
                        .background(VerdeTheme.accent.opacity(0.14), in: Capsule())
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityHint("Shows pending reviews on this device.")
                .accessibilityIdentifier("review-count")
                #if DEBUG
                .onAppear { actions.reviewCountAppeared?(count, openReviews) }
                #endif
            }
        }
        .buttonStyle(.borderless)
        .tint(VerdeTheme.accent)
        .listRowBackground(Color.clear)
    }

    private func compactQuestionRow(entry: ChatListEntry, card: UserQuestionCard, showWorkspace: Bool, showDevice: Bool) -> some View {
        let heading = card.title.isEmpty ? (card.ask?.isEmpty == false ? card.ask! : "Question") : card.title
        let owner = card.companionName?.isEmpty == false ? card.companionName : (showWorkspace ? entry.workspaceLabel : nil)
        let detail = chatListSubtitle(workspace: owner, device: showDevice ? entry.deviceLabel : nil,
                                      state: "Needs you", time: nil, offline: entry.offline)
        let isSelected = selected == entry.route
        return Button { openQuestionDetails(entry.host, card) } label: {
            HStack(spacing: 12) {
                Circle().fill(VerdeTheme.warning).frame(width: 8, height: 8).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(heading).font(VerdeTheme.ui(15, bold: true)).lineLimit(2)
                    HStack(spacing: 5) {
                        if showDevice { DeviceMark(index: entry.deviceIndex) }
                        Text(styledQuestionSubtitle(detail)).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                StatusPip(active: false, attention: true, failed: false)
            }
            .padding(.vertical, 2)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .listRowBackground(isSelected ? VerdeTheme.accent.opacity(0.19) : Color.clear)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("compact-question-row")
    }

    private func styledQuestionSubtitle(_ detail: String) -> AttributedString {
        var text = AttributedString(detail)
        if let range = text.range(of: "Needs you") { text[range].foregroundColor = VerdeTheme.warning }
        return text
    }

    private func row(_ entry: ChatListEntry, showWorkspace: Bool, showDevice: Bool, now: Int64) -> some View {
        ChatListRow(entry: entry, now: now, showWorkspace: showWorkspace, showDevice: showDevice,
                    selected: adaptive.tier.docked && selected == entry.route,
                    onPin: actions.pin.map { fn in { next in fn(entry, next) } }) {
            var latest = ChatReview.read(reviewData)
            if latest.pending[entry.id] != nil {
                latest.prefer(entry.id)
                reviewData = latest.data
            }
            actions.open(entry.route)
        }
    }

    private func terminalRow(_ terminal: ChatListTerminal, showWorkspace: Bool, showDevice: Bool) -> some View {
        Button { if let route = terminal.route { actions.open(route) } } label: {
            HStack(spacing: 12) {
                if let provider = terminal.pane.provider { ProviderGlyph(provider: provider, size: 20) }
                else { Image(systemName: "terminal").frame(width: 20).accessibilityHidden(true) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(terminal.pane.title.isEmpty ? "Terminal" : terminal.pane.title).font(VerdeTheme.ui(16)).lineLimit(2)
                    HStack(spacing: 5) {
                        if showDevice { DeviceMark(index: terminal.deviceIndex) }
                        Text(chatListSubtitle(workspace: showWorkspace ? terminal.workspaceLabel : nil, device: showDevice ? terminal.deviceLabel : nil,
                                              state: "Terminal · " + paneLabel(terminal.pane), time: nil, offline: terminal.offline))
                            .font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                StatusPip(active: terminal.pane.status == "working", attention: terminal.pane.status == "waiting")
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .opacity(terminal.offline ? 0.55 : 1)
        .listRowBackground(adaptive.tier.docked && selected == terminal.route ? VerdeTheme.accent.opacity(0.19) : Color.clear)
        .accessibilityElement(children: .combine)
    }

    private func placeholderRow(_ slice: DeviceSlice, showDevice: Bool) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 4).fill(VerdeTheme.alternate).frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 3).fill(VerdeTheme.alternate).frame(width: 180, height: 12)
                RoundedRectangle(cornerRadius: 3).fill(VerdeTheme.alternate).frame(width: 100, height: 10)
            }
            Spacer(minLength: 4)
            if showDevice {
                HStack(spacing: 4) {
                    DeviceMark(index: slice.index)
                    Text(slice.label).font(VerdeTheme.ui(11)).foregroundStyle(VerdeTheme.muted)
                }
            }
        }
        .frame(minHeight: 44)
        .listRowBackground(Color.clear)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading \(slice.label)")
    }

    // MARK: New chat

    private func newChatBar(current: ChatListFilter, slices: [DeviceSlice], paired: [String], multi: Bool) -> some View {
        let label = current.workspace == nil ? "New chat" : "New chat in " + workspaceChipLabel(current, slices: slices, multiDevice: true)
        return VStack(spacing: 0) {
            Divider().overlay(VerdeTheme.border)
            Button { chooseDevice(.newChat, current: current, slices: slices) } label: {
                Label(label, systemImage: "square.and.pencil")
                    .font(VerdeTheme.ui(15, bold: true)).lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(VerdeTheme.accent)
            .hoverEffect()
            .disabled(paired.isEmpty)
            .keyboardShortcut("n", modifiers: .command)
            .accessibilityIdentifier("chat-list-new-chat")
            .padding(.horizontal, chatListInset).padding(.vertical, 4)
        }
    }

    // MARK: Actions

    /// Runs `purpose` on the scoped or filtered device, the only paired one, or asks which.
    private func chooseDevice(_ purpose: DevicePurpose, current: ChatListFilter, slices: [DeviceSlice]) {
        let paired = pairedDeviceIDs(self.slices)
        if let scope = current.workspace { perform(purpose, host: scope.host, slices: slices); return }
        if let device = current.device { perform(purpose, host: device, slices: slices); return }
        if paired.count == 1, let only = paired.first { perform(purpose, host: only, slices: slices); return }
        if paired.isEmpty { return }
        devicePurpose = purpose
    }

    private func perform(_ purpose: DevicePurpose, host: String, slices: [DeviceSlice]) {
        devicePurpose = nil
        let scope = filter.workspace?.host == host ? filter.workspace?.workspace : nil
        switch purpose {
        case .newChat: actions.open(HostRoute(host: host, route: .newChat(scope)))
        case .newWorkspace: actions.open(HostRoute(host: host, route: .addWorkspace))
        case .history: actions.open(HostRoute(host: host, route: .history))
        case .newTerminal:
            let items = browse.pinned(host).state.workspaces?.items ?? []
            let target = scope ?? mostRecentOpenWorkspace(listedWorkspaces(items))?.workspace_id
            if let target { actions.open(HostRoute(host: host, route: .newTerminal(workspace: target, request: UUID()))) }
            else { actions.open(HostRoute(host: host, route: .addWorkspace)) }
        }
    }

    /// Reopens a closed workspace on its own device, then scopes the list to it.
    private func reopen(_ ref: WorkspaceRef) {
        let model = browse.pinned(ref.host)
        Task {
            let manage = ManageModel(browse: model)
            await manage.start()
            if await manage.workspace("reopen", id: ref.workspace) != nil { filter.workspace = ref }
        }
    }

    private func refresh(_ visible: [DeviceSlice]) async {
        let models = visible.map { browse.pinned($0.id) }
        for model in models { model.session?.questionRevision += 1 }
        await withTaskGroup(of: Void.self) { group in
            for model in models { group.addTask { await model.refresh() } }
        }
    }
}

/// A device's colour square beside its name.
struct DeviceMark: View {
    let index: Int
    var body: some View {
        RoundedRectangle(cornerRadius: 2).fill(deviceColor(index)).frame(width: 7, height: 7).accessibilityHidden(true)
    }
}

/// What VoiceOver adds after a chat row's text: the marks that are drawn, not written.
func chatRowAccessibilityValue(_ thread: ThreadSummary) -> String {
    let parts: [String?] = [thread.pinned ? "Pinned" : nil, coreChatState(thread.state) == .unread ? "Unread" : nil,
                            thread.orchestrating_label.isEmpty ? nil : thread.orchestrating_label]
    return parts.compactMap { $0 }.joined(separator: ", ")
}

/// One chat: title, then "workspace · device · state or time" with the device's colour mark.
private struct ChatListRow: View {
    let entry: ChatListEntry
    let now: Int64
    let showWorkspace: Bool
    let showDevice: Bool
    let selected: Bool
    var onPin: ((Bool) -> Void)? = nil
    let open: () -> Void

    var body: some View {
        let core = coreChatState(entry.thread.state)
        let state = RowState(core)
        let reviewedHint: String? = (state == nil && entry.thread.reviewed_at_ms != nil)
            ? entry.thread.reviewed_by.flatMap { $0.isEmpty ? nil : "Marked done by \($0)" }
            : nil
        let stateText: String? = entry.thread.orchestration_subtitle.isEmpty ? (reviewedHint ?? core.label(status: entry.thread.status)) : entry.thread.orchestration_subtitle
        // A live state replaces the age (I6-9); a running turn shows its elapsed time.
        let age: String? = state == nil ? entry.thread.last_activity_at_ms.map { agoLabel($0, now) } : nil
        let elapsed: String? = core == .running ? entry.startedAt.map { elapsedLabel($0, now) } : nil
        let detail = chatListSubtitle(workspace: showWorkspace ? entry.workspaceLabel : nil, device: showDevice ? entry.deviceLabel : nil,
                                      state: stateText, time: elapsed ?? age, offline: entry.offline)
        Button(action: open) {
            HStack(spacing: 12) {
                ProviderGlyph(provider: entry.thread.provider, size: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.thread.title.isEmpty ? "New chat" : entry.thread.title)
                        .font(VerdeTheme.ui(16).weight(core == .unread ? .semibold : .regular)).lineLimit(2)
                    HStack(spacing: 5) {
                        if showDevice { DeviceMark(index: entry.deviceIndex) }
                        Text(styled(detail, state: state, stateText: stateText)).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                OrchestratingMark(label: entry.thread.orchestrating_label)
                if entry.thread.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VerdeTheme.muted)
                        .accessibilityHidden(true)
                        .accessibilityIdentifier("pin-indicator")
                }
                if let state {
                    StatusPip(active: state == .working, attention: state == .attention, failed: state == .failed)
                }
            }
            .padding(.vertical, 2)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .opacity(entry.offline ? 0.55 : 1)
        .listRowBackground(selected ? VerdeTheme.accent.opacity(0.19) : Color.clear)
        .contextMenu {
            Button(action: open) { Label("Open", systemImage: "arrow.forward") }
            if let onPin, entry.canPin {
                Button { onPin(!entry.thread.pinned) } label: {
                    Label(entry.thread.pinned ? "Unpin" : "Pin", systemImage: entry.thread.pinned ? "pin.slash" : "pin")
                }
                .disabled(entry.offline)
            }
            // Copied text goes to the pasteboard only; it is never logged.
            Button { UIPasteboard.general.string = entry.thread.title } label: { Label("Copy title", systemImage: "doc.on.doc") }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if let onPin, entry.canPin, !entry.offline {
                Button { onPin(!entry.thread.pinned) } label: {
                    Label(entry.thread.pinned ? "Unpin" : "Pin", systemImage: entry.thread.pinned ? "pin.slash.fill" : "pin.fill")
                }
                .tint(VerdeTheme.accent)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityValue(chatRowAccessibilityValue(entry.thread))
        .accessibilityIdentifier("chat-row")
    }

    private func styled(_ detail: String, state: RowState?, stateText: String?) -> AttributedString {
        var text = AttributedString(detail)
        if let state, let stateText, let range = text.range(of: stateText) { text[range].foregroundColor = state.color }
        return text
    }
}

/// The content pane before anything is opened beside the list column (700 points and up).
struct EmptyContent: View {
    @Environment(\.adaptive) private var adaptive
    @Environment(\.openNewChat) private var openNewChat
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 32)).foregroundStyle(VerdeTheme.subtle)
                .accessibilityHidden(true)
            Text(adaptive.slotVisible ? "Pick a chat from the list." : "Show the sidebar to pick a chat.")
                .font(VerdeTheme.ui(15)).foregroundStyle(VerdeTheme.muted)
            if !adaptive.slotVisible, let openNewChat {
                Button(action: openNewChat) {
                    Label("New chat", systemImage: "square.and.pencil")
                        .font(VerdeTheme.ui(15, bold: true))
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                }
                .buttonStyle(TonalButtonStyle(fullWidth: false))
                .hoverEffect()
                .accessibilityIdentifier("empty-new-chat")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VerdeTheme.background)
        .modifier(NeedsYouToolbarModifier())
        .modifier(VerdeNavigation())
    }
}
