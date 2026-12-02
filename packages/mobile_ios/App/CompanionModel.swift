import Foundation
import Observation

/// Companion state for the selected host: the machine's companions (v2 rows), the active
/// companion's crew and the cross-workspace "needs you" list. Conversation, composer and approvals
/// reuse the chat screens on the companion's own thread. Nothing here is logged.
@MainActor @Observable
final class CompanionModel {
    static let pollInterval: Duration = .seconds(4)

    /// The live channel: the host core's companion intents and `companion` view.
    static let liveRPC: (_ hostID: String, _ session: PairingModel) -> CompanionRPC? = { _, session in CoreCompanionRPC(session: session) }
    /// Resolves the companion channel for a host; tests substitute a scripted daemon.
    static var makeRPC = liveRPC

    let browse: BrowseModel
    /// The last list read through the RPC (or answered by a mutation).
    private(set) var snapshot: CompanionList?
    private(set) var crewLinks: [CrewLink] = []
    private(set) var notice: String?
    private(set) var saving = false
    /// Set when this host answered that it doesn't know the companion methods.
    private(set) var unsupportedHost: String?
    @ObservationIgnored private var boundHost: String?
    @ObservationIgnored private var channel: (host: String, rpc: CompanionRPC)?

    /// Scheduled tasks on this host (the sheet's "Scheduled" entry).
    let schedules: ScheduleModel

    init(browse: BrowseModel) {
        self.browse = browse
        schedules = ScheduleModel(browse: browse)
    }

    // MARK: Derived state

    private func rpc(_ hostID: String?) -> CompanionRPC? {
        guard let hostID, let session = browse.hosts.session(hostID) else { return nil }
        if let channel, channel.host == hostID { return channel.rpc }
        guard let made = Self.makeRPC(hostID, session) else { return nil }
        channel = (hostID, made)
        return made
    }

    /// The bubble and sheet appear only when this host can serve companions; older hosts (the core
    /// reports `supported: false`, or a call answered "unknown method") show no Companion.
    var available: Bool {
        guard let id = browse.hostID else { return false }
        return unsupportedHost != id && (coreView?.supported ?? true) && rpc(id) != nil
    }

    /// The core's `companion` view; the core keeps it current from the daemon's `companions` topic.
    private var coreView: CompanionViewState? {
        guard let id = browse.hostID else { return nil }
        return decodeCompanionView(browse.hosts.session(id)?.store.snapshots["companion"])
    }

    /// Live updates: whichever of the core view and the last read is newer.
    var list: CompanionList? {
        let live = coreView.flatMap { $0.loaded && $0.supported ? $0.list : nil }
        switch (live, snapshot) {
        case let (live?, read?): return live.revision >= read.revision ? live : read
        case let (live?, nil): return live
        case let (nil, read): return read
        }
    }
    var companions: [CompanionRow] { list?.companions ?? [] }
    var active: CompanionRow? { list?.active }
    /// Loaded and empty: the sheet offers to create the first companion.
    var needsFirstCompanion: Bool { list != nil && companions.isEmpty }
    /// The face for the bubble and header: the active companion, or a Cubby placeholder before the first one exists.
    var face: CompanionRow? { active ?? (needsFirstCompanion ? .placeholder : nil) }

    /// The workspace holding `thread`: the row's own `workspace_id` when the host sends it, otherwise
    /// the workspace whose threads list it (the Companions workspace).
    func workspace(of entry: CompanionRow) -> String? {
        if !entry.workspace_id.isEmpty { return entry.workspace_id }
        guard !entry.thread_id.isEmpty else { return nil }
        return browse.state.workspaces?.items.first { workspace in workspace.threads.contains { $0.thread_id == entry.thread_id } }?.workspace_id
    }

    /// The active companion's chat (the daemon creates it with the companion).
    var conversation: (workspace: String, thread: String)? {
        guard let active, !active.thread_id.isEmpty, let workspace = workspace(of: active) else { return nil }
        return (workspace, active.thread_id)
    }

    var crew: [CrewLink] { crewRows(crewLinks, home: conversation?.workspace ?? "") }

    var needsYou: [NeedsYouItem] {
        let state = browse.state
        return needsYouItems(attention: state.attention, home: state.home, workspaces: state.workspaces)
    }

    /// B1: unseen failures (the core's, C11): listed beside what needs you, never in the badge.
    var failedChats: [NeedsYouItem] { failedItems(attention: browse.state.attention, workspaces: browse.state.workspaces) }
    var failedCount: Int { Int(browse.state.attention?.failed_count ?? 0) }

    /// The sheet's activity panel: crew plus every other chat running on the machine.
    var activity: [ActivityItem] {
        let state = browse.state
        return activityItems(crew: crew, home: state.home, workspaces: state.workspaces, companion: conversation,
                             hidden: browse.companionThreads)
    }

    /// Chats running machine-wide (crew included, the companion's own turn not).
    var runningCount: Int { activity.filter { $0.attention == .running }.count }

    private var threadSummary: ThreadSummary? {
        guard let conversation else { return nil }
        return browse.state.workspaces?.items.first { $0.workspace_id == conversation.workspace }?
            .threads.first { $0.thread_id == conversation.thread }
    }
    private var threadStatus: String? { threadSummary?.status }

    /// A companion turn is running in its chat (live transcript saves wait for it).
    var conversationBusy: Bool { threadStatus.map(activeTurn) ?? false }

    /// The brain's name as the open conversation's composer resolves it; nil until it has loaded.
    var resolvedBrainName: String?
    /// One name for the brain on the chip, in settings and in Conversations (I6-6).
    var brainName: String {
        if let resolvedBrainName { return resolvedBrainName }
        let provider = threadSummary?.provider ?? active?.provider ?? ""
        return companionBrainName(provider: provider, models: [], model: threadSummary?.model ?? active?.model)
    }
    /// Every badge (bubble, header avatar, docked row, sheet) is the core's one "needs you" count (C8).
    var badgeCount: Int { needsYouBadge(attention: browse.state.attention, items: needsYou) }

    var accessibilityStatus: String {
        bubbleAccessibilityValue(count: badgeCount, failed: failedCount, status: presence.status)
    }

    /// Changes when the companion finishes a turn (its chat went quiet with newer activity); the
    /// bubble pops "<Name> replied" for a change it hasn't seen.
    var replyKey: String? {
        guard let summary = threadSummary, !activeTurn(summary.status), let at = summary.last_activity_at_ms else { return nil }
        return summary.thread_id + "@" + String(at)
    }

    var presence: CompanionPresence {
        let status = threadStatus
        let host = browse.state.host
        return companionPresence(needsYou: badgeCount,
                                 crewRunning: runningCount,
                                 working: status.map(activeTurn) ?? false, failed: status == "failed",
                                 connected: browse.state.networkAvailable && host?.phase == "ready")
    }

    // MARK: Effects

    private func resetIfHostChanged() {
        guard boundHost != browse.hostID else { return }
        boundHost = browse.hostID
        snapshot = nil
        crewLinks = []
        notice = nil
    }

    private func failed(_ error: Error, host: String) {
        guard browse.hostID == host else { return }
        switch error as? CompanionRPCError {
        case .unsupported?: unsupportedHost = host
        case let error?: notice = companionErrorText(error.code)
        case nil: notice = companionErrorText(nil)
        }
    }

    /// Keeps a mutation's answer unless something newer already arrived.
    private func adopt(revision: Int64, _ change: (inout CompanionList) -> Void) {
        var next = list ?? CompanionList()
        change(&next)
        next.revision = max(next.revision, revision)
        snapshot = CompanionList(revision: next.revision, active_id: next.active_id, companions: next.companions)
    }

    /// One list + crew read. Cheap; called by `poll` while the screen is visible.
    func refresh() async {
        resetIfHostChanged()
        guard let host = browse.hostID, let rpc = rpc(host), unsupportedHost != host,
              browse.state.host?.phase == "ready" else { return }
        let client = CompanionClient(rpc: rpc)
        do {
            let next = try await client.list()
            guard browse.hostID == host else { return }
            // A mutation that landed while this read was in flight is newer; keep it.
            if !saving, next.revision >= (snapshot?.revision ?? 0) { snapshot = next }
            notice = nil
            if let conversation {
                let links = try await client.crew(workspace: conversation.workspace, thread: conversation.thread)
                if browse.hostID == host { crewLinks = links }
            } else {
                crewLinks = []
            }
        } catch { failed(error, host: host) }
    }

    /// Refreshes every `interval` until cancelled (sheet state changed or the scene went inactive).
    func poll(every interval: Duration = CompanionModel.pollInterval) async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: interval)
        }
    }

    /// Runs one mutation; returns its error text (nil on success).
    private func mutate(_ body: (CompanionClient) async throws -> Void) async -> String? {
        resetIfHostChanged()
        guard !saving, let host = browse.hostID, let rpc = rpc(host) else { return companionErrorText(nil) }
        saving = true
        defer { saving = false }
        do {
            try await body(CompanionClient(rpc: rpc))
            guard browse.hostID == host else { return nil }
            notice = nil
            return nil
        } catch {
            if case .unsupported? = error as? CompanionRPCError { failed(error, host: host) }
            return companionErrorText((error as? CompanionRPCError)?.code)
        }
    }

    /// Creates a companion (scope `all`) and makes it the active one. Returns an error text.
    func create(_ draft: CompanionDraft) async -> String? {
        if draft.name.isEmpty { return companionErrorText("invalid_name") }
        // R1: a companion always has an explicit harness and model.
        if draft.provider.isEmpty || draft.model.isEmpty { return companionErrorText("missing_brain") }
        if list?.nameTaken(draft.name) == true { return companionErrorText("duplicate_name") }
        if list?.isFull == true { return companionErrorText("too_many_companions") }
        var made: CompanionRow?
        let error = await mutate { client in
            let reply = try await client.create(draft)
            made = reply.companion
            adopt(revision: reply.revision) { list in
                if let row = reply.companion, !list.companions.contains(where: { $0.id == row.id }) { list.companions.append(row) }
            }
            if let id = reply.companion?.id {
                let active = try await client.setActive(id)
                adopt(revision: active.revision) { $0.active_id = active.activeID }
            }
        }
        if error == nil, made == nil { await refresh() }
        crewLinks = []
        return error
    }

    /// Saves changed fields of one companion. Returns an error text.
    func update(_ id: String, _ patch: CompanionPatch) async -> String? {
        guard !patch.isEmpty else { return nil }
        if let name = patch.name, cleanCompanionName(name).isEmpty { return companionErrorText("invalid_name") }
        if let name = patch.name, list?.nameTaken(cleanCompanionName(name), except: id) == true { return companionErrorText("duplicate_name") }
        return await mutate { client in
            let reply = try await client.update(id, patch)
            adopt(revision: reply.revision) { list in
                if let row = reply.companion, let index = list.companions.firstIndex(where: { $0.id == id }) { list.companions[index] = row }
            }
        }
    }

    /// Deletes a companion with its thread and memory. Returns an error text.
    func delete(_ id: String) async -> String? {
        let error = await mutate { client in
            let revision = try await client.delete(id)
            adopt(revision: revision) { list in
                list.companions.removeAll { $0.id == id }
                if list.active_id == id { list.active_id = list.companions.first?.id ?? "" }
            }
        }
        if error == nil { crewLinks = [] }
        return error
    }

    /// "New conversation": the daemon archives the active companion's thread and gives it a fresh
    /// one with the same brain. Returns an error text.
    func newConversation() async -> String? {
        guard let id = active?.id else { return companionErrorText("not_found") }
        if conversationBusy { return companionErrorText("companion_busy") }
        let error = await mutate { client in
            let reply = try await client.newConversation(id)
            adopt(revision: reply.revision) { list in
                if let row = reply.companion, let index = list.companions.firstIndex(where: { $0.id == id }) { list.companions[index] = row }
            }
        }
        crewLinks = []
        resolvedBrainName = nil
        if error == nil { await refresh() }
        return error
    }

    func select(_ id: String) async {
        guard id != active?.id else { return }
        crewLinks = []
        if let error = await mutate({ client in
            let reply = try await client.setActive(id)
            adopt(revision: reply.revision) { $0.active_id = reply.activeID }
        }) { notice = error }
        await refresh()
    }

    /// The active companion's chat. The daemon creates it with the companion; this only waits for
    /// the workspace list to show where it lives.
    func ensureConversation() async -> (workspace: String, thread: String)? {
        if let conversation { return conversation }
        await refresh()
        if let conversation { return conversation }
        notice = active == nil ? "Create a companion first." : "Your companion's chat isn't ready yet. Try again in a moment."
        return nil
    }

    // MARK: Brain switch

    /// The brain switch this phone asked for (its failures are shown; others' are not).
    @ObservationIgnored private var switchIntent: String?

    /// The host's latest brain switch.
    var brainSwitch: BrainSwitchState? { coreView?.brain_switch }

    /// "Handing off to Codex…" while a switch runs; this phone's failure afterwards.
    var brainSwitchText: String? {
        guard let state = brainSwitch else { return nil }
        if state.status == "failed" && state.intent_id != switchIntent { return nil }
        return brainSwitchStatusText(state, name: active?.name ?? "Your companion")
    }

    /// Saves the companion's brain without touching its chat (no chat traffic yet).
    func saveBrain(provider: String, model modelID: String) async {
        // R1: an update may change the brain but never clear it.
        guard let id = active?.id, !provider.isEmpty, !modelID.isEmpty else { return }
        if let error = await update(id, CompanionPatch(provider: provider, model: modelID)) { notice = error }
    }

    /// Switches the active companion's provider on the same conversation. Returns an error message.
    func switchBrain(provider: String, model modelID: String?, brief: Bool) async -> String? {
        let name = active?.name ?? "Your companion"
        guard let host = browse.hostID, let rpc = rpc(host), let id = active?.id else { return brainSwitchErrorText(nil, name: name) }
        if conversationBusy { return brainSwitchErrorText("companion_busy", name: name) }
        do {
            let state = try await CompanionClient(rpc: rpc).switchBrain(companionID: id, provider: provider, model: modelID, brief: brief)
            guard browse.hostID == host else { return nil }
            switchIntent = state?.intent_id
            if state?.status == "failed" { return brainSwitchErrorText(state?.error_code, name: name) }
            await refresh()
            return nil
        } catch CompanionRPCError.remote(let code) {
            return brainSwitchErrorText(code, name: name)
        } catch {
            failed(error, host: host)
            return brainSwitchErrorText(nil, name: name)
        }
    }

    /// `host/workspace/thread` of the companion chat while it is on screen (notification suppression).
    func visibleKey() -> String? {
        guard let host = browse.hostID, let conversation else { return nil }
        return [host, conversation.workspace, conversation.thread].joined(separator: "/")
    }
}
