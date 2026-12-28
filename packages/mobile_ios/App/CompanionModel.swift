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
    /// Names the companion, since another one can be open by now.
    /// Kept here because the first companion's create form is replaced by its chat before the user can read it.
    var scopeWarning: String?
    private(set) var saving = false
    /// Set when this host answered that it doesn't know the companion methods.
    private(set) var unsupportedHost: String?
    @ObservationIgnored private var boundHost: String?
    /// The Skills tab's state per host and companion. It outlives the screen, so a draft survives a rebuilt view.
    @ObservationIgnored var skillsStates: [String: CompanionSkillsState] = [:]
    /// The Files tab's state per host and companion, and the last `companion_files` snapshot decoded.
    @ObservationIgnored var filesStates: [String: CompanionFilesState] = [:]
    @ObservationIgnored var filesDecoded: (data: Data, view: CompanionFilesView?)?
    @ObservationIgnored private var channel: (host: String, sessionID: ObjectIdentifier, rpc: CompanionRPC)?

    /// Scheduled tasks on this host (the sheet's "Scheduled" entry).
    let schedules: ScheduleModel

    init(browse: BrowseModel) {
        self.browse = browse
        schedules = ScheduleModel(browse: browse)
    }

    // MARK: Derived state

    private func rpc(_ hostID: String?) -> CompanionRPC? {
        guard let hostID, let session = browse.hosts.session(hostID) else { return nil }
        let sessionID = ObjectIdentifier(session)
        if let channel, channel.host == hostID && channel.sessionID == sessionID { return channel.rpc }
        guard let made = Self.makeRPC(hostID, session) else { return nil }
        channel = (hostID, sessionID, made)
        return made
    }

    /// The bubble and sheet appear only when this host can serve companions; older hosts (the core
    /// reports `supported: false`, or a call answered "unknown method") show no Companion.
    var available: Bool {
        guard let id = browse.hostID else { return false }
        return unsupportedHost != id && (coreView?.supported ?? true) && rpc(id) != nil
    }

    /// The core's `companion` view for `hostID` (defaults to the active host).
    private func coreView(for hostID: String?) -> CompanionViewState? {
        guard let id = hostID ?? browse.hostID else { return nil }
        return decodeCompanionView(browse.hosts.session(id)?.store.snapshots["companion"])
    }

    /// The core's `companion` view; the core keeps it current from the daemon's `companions` topic.
    private var coreView: CompanionViewState? { coreView(for: browse.hostID) }

    /// This device may change companions right now (connected, and not read-only).
    var canEdit: Bool { coreView?.can_edit ?? false }

    /// Live updates: whichever of the core view and the last read is newer.
    /// Never returns a snapshot captured for a previous host after switching hosts.
    var list: CompanionList? {
        let live = coreView.flatMap { $0.loaded && $0.supported ? $0.list : nil }
        let read = boundHost == browse.hostID ? snapshot : nil
        switch (live, read) {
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

    var crew: [CrewLink] {
        let home = conversation?.workspace ?? ""
        if let view = coreView, view.crew.loaded {
            if let conversation {
                if view.crew.thread_id == conversation.thread &&
                    (view.crew.workspace_id.isEmpty || view.crew.workspace_id == conversation.workspace) {
                    return crewRows(view.crew.links, home: home)
                }
            } else if !view.crew.links.isEmpty {
                return crewRows(view.crew.links, home: view.crew.workspace_id)
            }
        }
        return crewRows(crewLinks, home: home)
    }

    /// The active companion's crew summary directly from `client_core` (`companion.crew.summary`,
    /// falling back to `companion_crew_index.summaries`), updated via the change journal with zero polling.
    var activeCrewSummary: CompanionCrewSummary {
        if let view = coreView, view.crew.loaded {
            if let conversation {
                if view.crew.thread_id == conversation.thread &&
                    (view.crew.workspace_id.isEmpty || view.crew.workspace_id == conversation.workspace) {
                    return view.crew.summary
                }
            } else {
                return view.crew.summary
            }
        }
        if let id = active?.id {
            return crewSummary(for: id)
        }
        return CompanionCrewSummary()
    }

    /// Crew summary for any companion on `hostID` (defaults to the active host), reading from
    /// `client_core`'s `companion` and `companion_crew_index` views with zero polling.
    func crewSummary(for companionID: String, hostID: String? = nil) -> CompanionCrewSummary {
        guard !companionID.isEmpty else { return CompanionCrewSummary() }
        return resolveCompanionCrewSummary(
            companionID: companionID,
            companionView: coreView(for: hostID),
            crewIndexView: crewIndexView(for: hostID)
        )
    }

    /// Crew summary for a specific companion conversation, preferring the live `companion.crew.summary`
    /// when it matches the conversation thread and falling back to `companion_crew_index.summaries`.
    func crewSummary(for workspaceID: String, threadID: String, companionID: String? = nil, hostID: String? = nil) -> CompanionCrewSummary {
        let resolvedHost = hostID ?? browse.hostID
        if let view = coreView(for: resolvedHost), view.crew.loaded,
           view.crew.thread_id == threadID,
           view.crew.workspace_id.isEmpty || view.crew.workspace_id == workspaceID {
            return view.crew.summary
        }
        if let companionID, !companionID.isEmpty {
            return crewSummary(for: companionID, hostID: resolvedHost)
        }
        return CompanionCrewSummary()
    }

    /// Live crew links for a specific companion conversation from `client_core` (`companion.crew.links`
    /// and `companion_crew_index.crew`) with zero polling.
    func resolvedCrewLinks(for workspaceID: String, threadID: String, companionID: String? = nil, hostID: String? = nil) -> [CrewLink] {
        let resolvedHost = hostID ?? browse.hostID
        if let view = coreView(for: resolvedHost), view.crew.loaded,
           view.crew.thread_id == threadID,
           view.crew.workspace_id.isEmpty || view.crew.workspace_id == workspaceID {
            return crewRows(view.crew.links, home: workspaceID)
        }
        if let companionID, !companionID.isEmpty,
           let index = crewIndexView(for: resolvedHost) {
            let entries = index.crew.filter { $0.companion_id == companionID }
            if !entries.isEmpty {
                return crewRows(entries.map { CrewLink(entry: $0, parentWorkspaceID: workspaceID) }, home: workspaceID)
            }
        }
        if resolvedHost == browse.hostID,
           let conversation, conversation.workspace == workspaceID && conversation.thread == threadID {
            return crewRows(crewLinks, home: workspaceID)
        }
        return []
    }

    var needsYou: [NeedsYouItem] {
        let state = browse.state
        let items = needsYouItems(attention: state.attention, home: state.home, workspaces: state.workspaces)
        if browse.session?.supportsQuestions == true { return items.filter { $0.reason == needReason(.needs_approval) } }
        return items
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
    /// Use each device's own inbox and count approvals separately from questions.
    var badgeCount: Int {
        var total = 0
        for host in browse.hosts.rows where browse.pinnedHost == nil || browse.pinnedHost == host.saved.id {
            let state = browse.pinned(host.saved.id).state
            guard deviceStatus(state) != .unpaired, let session = browse.hosts.session(host.saved.id) else { continue }
            if session.supportsQuestions {
                total += session.questions.cards.count
                total += state.attention?.needs.filter { $0.kind == .needs_approval }.count ?? 0
            } else {
                total += Int(state.attention?.needs_you ?? 0)
            }
        }
        return total
    }

    /// Needs-you rows across every paired device, or nil with one device (the main one's own list).
    var needsAcrossDevices: [ChatListEntry]? {
        guard browse.pinnedHost == nil, browse.hosts.rows.count > 1 else { return nil }
        let slices = deviceSlices(browse)
        return pairedDeviceIDs(slices).count > 1 ? companionNeedsAcross(slices) : nil
    }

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

    /// Seeds `snapshot` synchronously from the active host's already-synced core view so switching
    /// back to a loaded host has zero blank/loading frame and needs no redundant `companion.list` RPC.
    func syncFromActiveHostStoreIfNeeded() {
        resetIfHostChanged()
        guard snapshot == nil, let host = browse.hostID,
              let view = decodeCompanionView(browse.hosts.session(host)?.store.snapshots["companion"]),
              view.loaded else { return }
        snapshot = view.list
        notice = nil
    }

    private func failed(_ error: Error, host: String) {
        guard browse.hostID == host else { return }
        switch error as? CompanionRPCError {
        case .unsupported?: if unsupportedHost != host { unsupportedHost = host }
        case let error?:
            let text = companionErrorText(error.code)
            if notice != text { notice = text }
        case nil:
            let text = companionErrorText(nil)
            if notice != text { notice = text }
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
            // A mutation that landed while this read was in flight is newer; keep it. Every poll
            // writes only what changed (never through `inout`, which always writes back): an
            // @Observable write re-renders the open conversation even when the value is equal,
            // which made companion chats stream choppily.
            if !saving, next.revision >= (snapshot?.revision ?? 0), snapshot != next { snapshot = next }
            if notice != nil { notice = nil }
            if let conversation {
                let links = try await client.crew(workspace: conversation.workspace, thread: conversation.thread)
                if browse.hostID == host, crewLinks != links { crewLinks = links }
            } else {
                if !crewLinks.isEmpty { crewLinks = [] }
            }
        } catch { failed(error, host: host) }
    }

    /// A voice call outlives foreground polling. Read its exact companion's crew for every tool call.
    func liveStatus(companionID: String?, hostID: String? = nil, target: LiveVoiceCompanion? = nil) async -> String {
        resetIfHostChanged()
        guard let host = browse.hostID, browse.state.host?.phase == "ready", let rpc = rpc(host),
              let row = list?.companions.first(where: { $0.id == (companionID ?? active?.id) }),
              let home = workspace(of: row), !home.isEmpty, !row.thread_id.isEmpty else { return toolError("status_unavailable") }
        if let hostID, hostID != host { return toolError("scope_changed") }
        if let target, target.id != row.id || target.workspace_id != home || target.thread_id != row.thread_id { return toolError("scope_changed") }
        do {
            let links = try await CompanionClient(rpc: rpc).crew(workspace: home, thread: row.thread_id, fresh: true)
            guard browse.hostID == host,
                  list?.companions.contains(where: { $0.id == row.id && $0.workspace_id == row.workspace_id && $0.thread_id == row.thread_id }) == true
            else { return toolError("scope_changed") }
            let labels = Dictionary((browse.state.workspaces?.items ?? []).map { ($0.workspace_id, $0.label) }, uniquingKeysWith: { a, _ in a })
            return companionStatusJSON(name: row.name, status: presence.status, needsYou: needsYou,
                                       crew: links.filter { !$0.hidden }, workspaceLabels: labels, hostID: host,
                                       companionID: row.id, home: home, parent: row.thread_id)
        } catch { return toolError("status_unavailable") }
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
        await attempt(body).map { companionErrorText($0.code) }
    }

    /// Runs one mutation; returns why it failed (nil on success).
    private func attempt(_ body: (CompanionClient) async throws -> Void) async -> CompanionRPCError? {
        resetIfHostChanged()
        guard !saving, let host = browse.hostID, let rpc = rpc(host) else { return CompanionRPCError.invalidResponse }
        saving = true
        defer { saving = false }
        do {
            try await body(CompanionClient(rpc: rpc))
            guard browse.hostID == host else { return nil }
            notice = nil
            return nil
        } catch {
            if case .unsupported? = error as? CompanionRPCError { failed(error, host: host) }
            return (error as? CompanionRPCError) ?? CompanionRPCError.invalidResponse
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

    /// Creates a companion strictly on `hostID` (never silently falling back to another host).
    /// Applies optional selected-workspace scope on that same daemon and returns `(createdID, error)`.
    func create(_ draft: CompanionDraft, onHost hostID: String, scope: CompanionScope = .all,
                scopeWorkspaceIDs: [String] = []) async -> (id: String?, error: String?) {
        if draft.name.isEmpty { return (nil, companionErrorText("invalid_name")) }
        if draft.provider.isEmpty || draft.model.isEmpty { return (nil, companionErrorText("missing_brain")) }
        guard let session = browse.hosts.session(hostID),
              let targetRPC = (hostID == browse.hostID ? rpc(hostID) : Self.makeRPC(hostID, session)) else {
            return (nil, "The selected home machine is unavailable.")
        }
        let targetList = (hostID == browse.hostID ? list : decodeCompanionView(session.store.snapshots["companion"])?.list)
        if targetList?.nameTaken(draft.name) == true { return (nil, companionErrorText("duplicate_name")) }
        if targetList?.isFull == true { return (nil, companionErrorText("too_many_companions")) }
        guard !saving else { return (nil, companionErrorText(nil)) }
        saving = true
        defer { saving = false }
        let client = CompanionClient(rpc: targetRPC)
        do {
            let reply = try await client.create(draft)
            let createdID = reply.companion?.id
            if hostID == browse.hostID {
                adopt(revision: reply.revision) { list in
                    if let row = reply.companion, !list.companions.contains(where: { $0.id == row.id }) { list.companions.append(row) }
                }
            }
            if scope == .selected {
                var patch = CompanionPatch()
                patch.scope = .selected
                patch.scope_workspace_ids = scopeWorkspaceIDs
                var limited = false
                if let createdID { limited = (try? await client.update(createdID, patch)) != nil }
                if !limited {
                    CompanionModel.triggerHostRefresh(session)
                    return (createdID, companionScopeNotSet)
                }
            }
            if let createdID {
                let active = try await client.setActive(createdID)
                if hostID == browse.hostID {
                    adopt(revision: active.revision) { $0.active_id = active.activeID }
                }
            }
            if hostID == browse.hostID { crewLinks = [] }
            CompanionModel.triggerHostRefresh(session)
            return (createdID, nil)
        } catch {
            return (nil, companionErrorText((error as? CompanionRPCError)?.code))
        }
    }

    /// Saves changed fields of one companion. Returns an error text.
    func update(_ id: String, _ patch: CompanionPatch) async -> String? {
        guard !patch.isEmpty else { return nil }
        if let name = patch.name, cleanCompanionName(name).isEmpty { return companionErrorText("invalid_name") }
        if let name = patch.name, list?.nameTaken(cleanCompanionName(name), except: id) == true { return companionErrorText("duplicate_name") }
        return await write(id, patch).map { companionErrorText($0.code) }
    }

    private func write(_ id: String, _ patch: CompanionPatch) async -> CompanionRPCError? {
        await attempt { client in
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

    @ObservationIgnored private var selectingID: String?

    func select(_ id: String) async {
        resetIfHostChanged()
        guard id != active?.id, selectingID != id else { return }
        guard let host = browse.hostID, let rpc = rpc(host) else { return }
        selectingID = id
        defer { if selectingID == id { selectingID = nil } }
        crewLinks = []
        // Adopt the new active_id directly from `companion.set_active` without blocking on a
        // serial `refresh()` round-trip; the core already tracks live roster updates.
        do {
            let reply = try await CompanionClient(rpc: rpc).setActive(id)
            guard browse.hostID == host else { return }
            adopt(revision: reply.revision) { $0.active_id = reply.activeID }
            notice = nil
        } catch {
            if case .unsupported? = error as? CompanionRPCError { failed(error, host: host) }
            notice = companionErrorText((error as? CompanionRPCError)?.code)
        }
    }

    /// Triggers a non-blocking `companion_refresh` intent on any connected host's core
    /// so all-devices discovery keeps every paired host's companion roster live.
    static func triggerHostRefresh(_ session: PairingModel) {
        guard let host = session.host else { return }
        let view = decodeCompanionView(session.store.snapshots["companion"])
        guard view?.supported != false, view?.loading != true else { return }
        let intentID = UUID().uuidString
        Task {
            try? await host.send(.companion_refresh(EventCompanionRefresh(now_ms: 0, wall_time_ms: 0, intent_id: intentID)))
        }
    }

    /// Reads the crew index on every other connected host that hasn't yet, so a chat a companion
    /// started from there can name it. The cores keep it live afterwards.
    static func loadOtherCrewIndexes(_ browse: BrowseModel) {
        for row in browse.hosts.rows where row.saved.id != browse.hostID && row.view?.phase == "ready" && !isCompanionHostRevoked(row.view) {
            guard let session = browse.hosts.session(row.saved.id), let host = session.host,
                  decodeCompanionView(session.store.snapshots["companion"])?.supported == true else { continue }
            let index = decodeCompanionPanel(session, "companion_crew_index", CompanionCrewIndexView.self)
            guard index?.loaded != true, index?.loading != true else { continue }
            let intentID = UUID().uuidString
            Task {
                try? await host.send(.companion_crew_index_refresh(EventCompanionCrewIndexRefresh(now_ms: 0, wall_time_ms: 0, intent_id: intentID)))
            }
        }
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

    /// The chat of companion `id` (nil: the active one) on `host`, never another companion's. Reads
    /// the list once when it isn't there; nil while there is none or another host is selected.
    func chat(of id: String?, host: String?) async -> (workspace: String, thread: String)? {
        func known() -> (workspace: String, thread: String)? {
            guard let host, browse.hostID == host else { return nil }
            guard let row = id.map({ id in companions.first { $0.id == id } }) ?? active,
                  !row.thread_id.isEmpty, let workspace = workspace(of: row) else { return nil }
            return (workspace, row.thread_id)
        }
        if let chat = known() { return chat }
        guard let host, browse.hostID == host else { return nil }
        await refresh()
        return known()
    }

    // MARK: Every companion (R2 Companions tab)

    // MARK: R2 panels (their own selectors; the core keeps them live once read)

    func panel<T: Decodable>(_ selector: String, _ type: T.Type) -> T? {
        guard let id = browse.hostID, let data = browse.hosts.session(id)?.store.snapshots[selector] else { return nil }
        return (try? JSONDecoder().decode(CompanionPanelQuery<T>.self, from: data))?.data
    }
    /// `companion_crew_index`: every companion's crew, plus the last ask from this device.
    var crewIndexView: CompanionCrewIndexView? { crewIndexView(for: browse.hostID) }

    /// `companion_crew_index` for `hostID` (defaults to the active host).
    func crewIndexView(for hostID: String?) -> CompanionCrewIndexView? {
        guard let id = hostID ?? browse.hostID,
              let data = browse.hosts.session(id)?.store.snapshots["companion_crew_index"] else { return nil }
        return (try? JSONDecoder().decode(CompanionPanelQuery<CompanionCrewIndexView>.self, from: data))?.data
    }
    /// `companion_activity` for the companion whose panels were last loaded.
    var activityView: CompanionActivityView? { panel("companion_activity", CompanionActivityView.self) }
    /// `companion_memory` for the companion whose panels were last loaded.
    var memoryView: CompanionMemoryView? { panel("companion_memory", CompanionMemoryView.self) }
    /// `companion_needs_you` cards (one companion's, or everyone's).
    var needsYouView: CompanionNeedsYouView? { panel("companion_needs_you", CompanionNeedsYouView.self) }

    /// The crew index across companions; empty until it loads.
    var crewIndex: [CompanionCrewEntry] { crewIndexView?.crew ?? [] }

    /// Needs-you cards for `id` from the loaded panel.
    func needsYouCards(for id: String) -> [CompanionNeedsYouCard] {
        let panel = needsYouView
        let structured = browse.session?.supportsQuestions == true
        return (panel?.cards ?? []).filter {
            $0.visibleToHuman(structured: structured) &&
                ($0.companion_id == id || ($0.companion_id.isEmpty && panel?.companion_id == id))
        }
    }

    func questions(for id: String) -> [UserQuestionCard] {
        browse.session?.questions.cards.filter { $0.open && $0.companionID == id } ?? []
    }

    @ObservationIgnored private var crewIndexRequested: String?

    /// Reads the crew index once per host; the core keeps it live from the `companions` topic.
    func loadCrewIndex(force: Bool = false) async {
        guard let host = browse.hostID, force || crewIndexRequested != host || crewIndexView?.loaded != true else { return }
        crewIndexRequested = host
        _ = await perform(.crewIndexRefresh, [:])
    }

    /// Reads one companion's Activity, Memory and Needs-you panels, skipping any already loaded
    /// for `id` (the core keeps loaded panels live on `companions` changes).
    func loadPanels(_ id: String, force: Bool = false) async {
        let needActivity = force || activityView?.companion_id != id || activityView?.loaded != true
        let needMemory = force || memoryView?.companion_id != id || memoryView?.loaded != true
        let needNeeds = force || needsYouView?.companion_id != id || needsYouView?.loaded != true
        async let activity: String? = needActivity ? perform(.activityRefresh, ["id": .string(id)]) : nil
        async let memory: String? = needMemory ? perform(.memoryRefresh, ["id": .string(id)]) : nil
        async let needs: String? = needNeeds ? perform(.needsYouRefresh, ["id": .string(id)]) : nil
        _ = await (activity, memory, needs)
    }

    /// The next page of activity (older than the oldest shown).
    func loadMoreActivity(_ id: String) async {
        guard let oldest = activityView?.events.last?.ts_ms else { return }
        _ = await perform(.activityRefresh, ["id": .string(id), "before_ms": .integer(oldest)])
    }

    /// One R2 call; returns its error text. Doesn't block other saves (the core has its own write limit).
    @discardableResult
    func perform(_ method: CompanionMethod, _ params: [String: JSONValue]) async -> String? {
        await performCode(method, params).map { companionErrorText($0) }
    }

    /// One call; returns its failure code (`offline`, `unsupported`, the daemon's code, else `failed`), nil on success.
    @discardableResult
    func performCode(_ method: CompanionMethod, _ params: [String: JSONValue]) async -> String? {
        guard let host = browse.hostID, let rpc = rpc(host) else { return "offline" }
        do {
            try await CompanionClient(rpc: rpc).perform(method, params)
            return nil
        } catch {
            if case .unsupported? = error as? CompanionRPCError { return "unsupported" }
            return (error as? CompanionRPCError)?.code ?? "failed"
        }
    }

    /// Saves `text` over `file` as it was opened; returns the failure code (`memory_conflict` when it changed since).
    func writeMemory(_ id: String, _ file: CompanionMemoryFile, text: String) async -> String? {
        await performCode(.memoryWrite, file.params(companionID: id, text: text))
    }

    /// Undoes a "Remembered" entry.
    func undoMemory(_ id: String, memoryID: String) async -> String? {
        await perform(.memoryUndo, ["id": .string(id), "memory_id": .string(memoryID)])
    }

    /// Approves or denies a proposed routine.
    func resolveRoutine(_ id: String, scheduleID: String, approve: Bool) async -> String? {
        let error = await perform(.routineResolve, ["id": .string(id), "schedule_id": .string(scheduleID), "approve": .bool(approve)])
        if error == nil { await schedules.refresh() }
        return error
    }

    /// Allow once / Add to its workspaces / Deny on a workspace request.
    func resolveAccess(_ id: String, requestID: String, action: CompanionAccessAction) async -> String? {
        await perform(.accessResolve, ["id": .string(id), "request_id": .string(requestID), "action": .string(action.rawValue)])
    }

    /// R5: Approve / Deny on a `self_change` card (the companion raising its own autonomy).
    func resolveSelfChange(_ id: String, requestID: String, approve: Bool) async -> String? {
        await perform(.selfChangeResolve, ["id": .string(id), "request_id": .string(requestID), "approve": .bool(approve)])
    }

    /// Snooze, unsnooze, dismiss, or retire a pending user decision card.
    func updateDecision(_ id: String, decisionID: String, action: String, snoozeMs: Int64? = nil) async -> String? {
        var params: [String: JSONValue] = [
            "id": .string(id),
            "decision_id": .string(decisionID),
            "action": .string(action),
        ]
        if let snoozeMs { params["snooze_ms"] = .integer(snoozeMs) }
        return await perform(.decisionUpdate, params)
    }

    /// Approve / Deny on an approval card (`chat.turn.approve` with the card's turn and call), sent to
    /// the machine the chat runs on: the companion's host, or the paired host a crew chat elsewhere names.
    func decide(_ card: CompanionNeedsYouCard, _ decision: ApprovalDecision) async -> String? {
        guard let companionHost = browse.hostID else { return companionErrorText("offline") }
        let hostID: String
        switch resolveLinkedChat(host: card.host, currentHostID: companionHost, hosts: companionHostInputs(browse)) {
        case .open(let target): hostID = target
        case .unavailable(let reason): return reason
        }
        guard let session = browse.hosts.session(hostID) else { return companionErrorText("offline") }
        await session.start()
        guard let host = await session.host else { return companionErrorText("offline") }
        let target = ApprovalTarget(workspaceID: card.workspace_id, threadID: card.thread_id, turnID: card.turn_id, callID: card.call_id)
        switch await decideApproval(host: host, target: target, decision: decision) {
        case .sent(let id):
            let op = await settledOperation(host: host, intentID: id)
            _ = await perform(.needsYouRefresh, ["id": .string(card.companion_id)])
            guard let op else { return approvalUnconfirmed }
            if op.state == "succeeded" { return nil }
            if staleApprovalError(op.error) { return approvalGone }
            return op.error?.delivery == "uncertain" ? approvalUnconfirmed : "Couldn't send your answer. Open the chat and try there."
        case .rejected, .failed: return companionErrorText(nil)
        }
    }

    /// R2 "Asked <Name>": the last ask sent from this chat, if any.
    func lastAsked(workspace: String, thread: String) -> (row: CompanionRow, status: String)? {
        guard let asked = crewIndexView?.last_asked, asked.workspace_id == workspace, asked.thread_id == thread,
              let row = companions.first(where: { $0.id == asked.companion_id }) else { return nil }
        return (row, asked.status)
    }

    /// Chats `row` started. Without the R2 index only the active companion's crew is known.
    func crewEntries(for row: CompanionRow) -> [CompanionCrewEntry] {
        let indexed = crewIndex.filter { $0.companion_id == row.id }
        if !indexed.isEmpty || row.id != active?.id { return indexed }
        return crew.map { link in
            CompanionCrewEntry(companion_id: row.id, workspace_id: link.workspace_id, thread_id: link.local_thread_id,
                               title: link.displayTitle, provider: link.provider, status: link.status,
                               status_label: link.status_label, needs_you: link.needs_you,
                               started_at_ms: link.started_at_ms, updated_at_ms: link.updated_at_ms, host: link.host)
        }
    }

    /// Workspace labels by id.
    var workspaceLabels: [String: String] {
        Dictionary((browse.state.workspaces?.items ?? []).map { ($0.workspace_id, $0.label) }, uniquingKeysWith: { a, _ in a })
    }

    private func threadStatus(_ thread: String) -> String? {
        guard !thread.isEmpty else { return nil }
        for workspace in browse.state.workspaces?.items ?? [] {
            if let summary = workspace.threads.first(where: { $0.thread_id == thread }) { return summary.status }
        }
        return nil
    }

    /// What waits on the user from `row`: its own chat and its crew's.
    func needsYou(for row: CompanionRow) -> [NeedsYouItem] {
        var threads = Set(crewEntries(for: row).map(\.thread_id))
        if !row.thread_id.isEmpty { threads.insert(row.thread_id) }
        return needsYou.filter { threads.contains($0.threadID) && $0.reason == needReason(.needs_approval) }
    }

    /// A card's state, status line and counts.
    func cardInfo(for row: CompanionRow) -> CompanionCardInfo {
        var current = row
        let waiting = needsYou(for: row)
        if browse.session?.supportsQuestions == true {
            let cards = needsYouCards(for: row.id)
            let approvals = max(waiting.count, cards.filter { $0.cardKind == .approval }.count)
            current.needs_you = questions(for: row.id).count + approvals + cards.filter { $0.cardKind != .approval }.count
        }
        return companionCardInfo(row: current, crew: crewEntries(for: row), ownStatus: threadStatus(row.thread_id), needs: waiting,
                          connected: browse.state.networkAvailable && browse.state.host?.phase == "ready", labels: workspaceLabels)
    }

    /// The companion that started this host's `thread` (its crew), if any, from the crew index.
    func startedBy(workspace: String, thread: String) -> CompanionRow? {
        if let entry = crewIndex.first(where: { $0.host == nil && $0.thread_id == thread && ($0.workspace_id.isEmpty || $0.workspace_id == workspace) }) {
            return companions.first { $0.id == entry.companion_id }
        }
        guard let active, crew.contains(where: { $0.host == nil && $0.local_thread_id == thread }) else { return nil }
        return active
    }

    /// R2: make or remove the lead companion (★).
    func setLead(_ id: String, _ lead: Bool) async -> String? { await update(id, CompanionPatch(lead: lead)) }

    /// R2 @mention: every companion named "@Name" in `text` gets the message on its own thread,
    /// with this chat as context. Never from a companion's own chat to itself.
    func askMentioned(_ text: String, workspace: String, thread: String) async {
        let targets = companionsMentioned(in: text, companions: companions).filter { $0.thread_id != thread }
        guard !targets.isEmpty, let host = browse.hostID, let rpc = rpc(host) else { return }
        let client = CompanionClient(rpc: rpc)
        for row in targets {
            do { try await client.ask(row.id, text: text, workspace: workspace, thread: thread) }
            catch { notice = "Couldn't ask \(row.name). Update verde on the computer to ask companions from chats." }
        }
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
    /// R3: `effort`/`speed` (when given) go with it; a default choice is saved as "" (the harness default).
    func saveBrain(provider: String, model modelID: String, effort: String? = nil, speed: String? = nil) async {
        // R1: an update may change the brain but never clear it.
        guard let id = active?.id, !provider.isEmpty, !modelID.isEmpty else { return }
        var patch = CompanionPatch(provider: provider, model: modelID)
        if let effort { patch.effort = isDefaultChoice(effort) ? "" : effort }
        if let speed { patch.speed = isDefaultChoice(speed) ? "" : speed }
        if let error = await update(id, patch) { notice = error }
    }

    /// The newest composer save per companion: a failure an even newer choice replaced stays quiet.
    @ObservationIgnored private var composerSaves: [String: Int] = [:]
    @ObservationIgnored private var composerSave: Task<Void, Never>?

    /// R3: the companion composer's model, effort or speed changed; the companion's brain follows, so
    /// new conversations and routines use it too. A failed save is reported in that composer, which
    /// then shows what is saved.
    func saveComposerBrain(_ row: CompanionRow, _ selection: ChatSelection, input: ComposerModel) {
        let id = row.id
        let turn = (composerSaves[id] ?? 0) + 1
        composerSaves[id] = turn
        let host = browse.hostID, before = composerSave
        composerSave = Task {
            await before?.value
            // Another companion change is still being written; this one waits instead of being dropped.
            while saving { try? await Task.sleep(for: .milliseconds(50)) }
            let here = browse.hostID == host
            let current = here ? companions.first { $0.id == id } : nil
            let patch = companionBrainPatch(current ?? row, model: selection.model, effort: selection.effort, speed: selection.speed)
            guard !patch.isEmpty else { return }
            let failure: CompanionRPCError?
            if current == nil { failure = .remote(code: here ? "not_found" : "offline") } else { failure = await write(id, patch) }
            guard let error = failure, composerSaves[id] == turn else { return }
            let saved = (browse.hostID == host ? companions.first { $0.id == id } : nil) ?? row
            input.selectionRefused(selection, saved: companionSavedSelection(saved),
                                   why: companionBrainErrorText(error == .unsupported ? "unsupported" : error.code))
        }
    }

    /// R3: the Brain page's model, effort and speed become the companion's brain.
    /// Only changed fields are sent; a "default" model choice never replaces the saved model.
    func saveBrainSettings(model modelID: String?, effort: String?, speed: String?) async {
        guard let active else { return }
        let patch = companionBrainPatch(active, model: modelID, effort: effort, speed: speed)
        guard !patch.isEmpty else { return }
        if let error = await update(active.id, patch) { notice = error }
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

    // MARK: Live tail of the active companion's chat (`chat_watch`)

    /// The thread the core is asked to keep tailing beside the focused chat.
    @ObservationIgnored private(set) var watched: CompanionWatchTarget?

    /// What should be watched now: the active companion's chat while this host serves companions.
    var watchTarget: CompanionWatchTarget? {
        guard available, let host = browse.hostID, let conversation else { return nil }
        return CompanionWatchTarget(host: host, workspace: conversation.workspace, thread: conversation.thread)
    }

    /// Sends `chat_watch` for the active companion's chat whenever it changes (another companion, a new
    /// conversation, another host), and `on:false` when there is none. Cheap when nothing changed.
    func updateWatch() async {
        let next = watchTarget
        let steps = companionWatchSteps(current: watched, next: next)
        guard !steps.isEmpty else { return }
        watched = next
        ChatWatchClaim.watched = next.map { $0.workspace + "/" + $0.thread }
        for step in steps {
            guard let session = browse.hosts.session(step.target.host) else { continue }
            guard let host = await session.host else { continue }
            try? await host.send(.chat_watch(EventChatWatch(now_ms: 0, wall_time_ms: 0, intent_id: UUID().uuidString,
                                                            workspace_id: step.target.workspace, thread_id: step.target.thread,
                                                            on: step.on)))
        }
    }

    /// `host/workspace/thread` of the companion chat while it is on screen (notification suppression).
    func visibleKey() -> String? {
        guard let host = browse.hostID, let conversation else { return nil }
        return [host, conversation.workspace, conversation.thread].joined(separator: "/")
    }
}

/// Resolves one companion's crew summary from `client_core`'s `companion` and `companion_crew_index`
/// snapshots. Prefers the auto-refreshed `companion.crew.summary` when it matches that companion's
/// thread, falling back to `companion_crew_index.summaries` for every companion on the host.
func resolveCompanionCrewSummary(
    companionID: String,
    companionView: CompanionViewState?,
    crewIndexView: CompanionCrewIndexView?
) -> CompanionCrewSummary {
    guard !companionID.isEmpty else { return CompanionCrewSummary() }
    if let view = companionView, view.crew.loaded {
        let active = view.list.active
        let row = view.list.companions.first(where: { $0.id == companionID })
        let matchesActive = active?.id == companionID && (view.crew.thread_id.isEmpty || view.crew.thread_id == active?.thread_id)
        let matchesThread = row.map { !$0.thread_id.isEmpty && view.crew.thread_id == $0.thread_id } ?? false
        if matchesActive || matchesThread {
            return view.crew.summary
        }
    }
    if let match = crewIndexView?.summaries.first(where: { $0.companion_id == companionID }) {
        return match.summary
    }
    return CompanionCrewSummary()
}

/// A chat the core is asked to keep tailing (`chat_watch`).
struct CompanionWatchTarget: Equatable {
    var host: String
    var workspace: String
    var thread: String
}

/// The `chat_watch` events that move the watch from `current` to `next`. Watching another thread on
/// the same host replaces the old one in the core; another host's core is told to stop separately.
func companionWatchSteps(current: CompanionWatchTarget?, next: CompanionWatchTarget?) -> [(target: CompanionWatchTarget, on: Bool)] {
    guard current != next else { return [] }
    var steps: [(target: CompanionWatchTarget, on: Bool)] = []
    if let current, next == nil || next?.host != current.host { steps.append((current, false)) }
    if let next { steps.append((next, true)) }
    return steps
}

/// The thread being watched as `workspace/thread`: its transcript keeps streaming without the
/// core's focus, so it never needs to take focus back from another screen.
enum ChatWatchClaim {
    static var watched: String?
}

extension PairingModel {
    var companionHumanNeeds: [String: Int]? {
        guard supportsQuestions else { return nil }
        var counts: [String: Int] = [:]
        for card in questions.cards {
            if let owner = card.companionID { counts[owner, default: 0] += 1 }
        }
        if let bytes = store.snapshots["companion_needs_you"],
           let panel = (try? JSONDecoder().decode(CompanionPanelQuery<CompanionNeedsYouView>.self, from: bytes))?.data {
            for card in panel.cards where card.visibleToHuman(structured: true) {
                let owner = card.companion_id.isEmpty ? (panel.companion_id ?? "") : card.companion_id
                counts[owner, default: 0] += 1
            }
        }
        return counts
    }
}
