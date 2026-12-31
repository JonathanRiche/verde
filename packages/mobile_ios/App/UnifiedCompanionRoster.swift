import Foundation

/*
 * Live, unified companion roster across every authorized paired Verde daemon.
 * Reuses HostsModel's per-host PairingModel/CoreHost sessions and core.changes
 * subscriptions, deduplicates repeated routes to the same canonical daemon
 * (`runtime_id`), preserves distinct companions even with identical names,
 * drops revoked hosts immediately without stale access, and drives the
 * 0 / 1 / 2+ sidebar companion entry rule.
 */

let revokedCompanionAuthStates: Set<String> = ["unpaired", "signing_out", "signed_out", "repair_required"]
private let revokedCompanionErrorCodes: Set<String> = [
    "repair_required", "runtime_changed", "access_revoked", "permission_denied", "unauthorized",
]

struct CompanionIdentity: Hashable, Sendable, Codable {
    let hostID: String
    let companionID: String
}

struct UnifiedCompanionEntry: Identifiable, Equatable {
    let hostID: String
    let canonicalHostID: String
    let hostLabel: String
    let row: CompanionRow
    let available: Bool
    let activeOnHost: Bool
    let needsYou: Int
    let workspaces: [Workspace]
    let status: DeviceStatus

    var id: String { "\(hostID):\(row.id)" }
    var identity: CompanionIdentity { CompanionIdentity(hostID: hostID, companionID: row.id) }

    static func == (lhs: UnifiedCompanionEntry, rhs: UnifiedCompanionEntry) -> Bool {
        lhs.hostID == rhs.hostID &&
            lhs.canonicalHostID == rhs.canonicalHostID &&
            lhs.hostLabel == rhs.hostLabel &&
            lhs.row == rhs.row &&
            lhs.available == rhs.available &&
            lhs.activeOnHost == rhs.activeOnHost &&
            lhs.needsYou == rhs.needsYou &&
            lhs.status == rhs.status &&
            lhs.workspaces.map(\.workspace_id) == rhs.workspaces.map(\.workspace_id)
    }
}

enum SidebarCompanionAction: Equatable {
    case directOpen(hostID: String, companionID: String)
    case openList
    case openEmptyOrCreate
    case openLoading
}

struct UnifiedCompanionHostInput {
    let hostID: String
    let label: String
    let host: HostView?
    let fatal: Bool
    let networkAvailable: Bool
    let view: CompanionViewState?
    let workspaces: [Workspace]
    let status: DeviceStatus
    /// When present, use the visible cards instead of the older aggregate that
    /// can include private blockers and decisions answered on another surface.
    var humanNeeds: [String: Int]? = nil
}

/// Every paired host's inputs for the unified roster and for finding the machine a linked chat runs on.
@MainActor
func companionHostInputs(_ browse: BrowseModel) -> [UnifiedCompanionHostInput] {
    let hosts = browse.hosts
    return hosts.rows.map { row in
        let pinned = browse.pinned(row.saved.id)
        let session = hosts.session(row.saved.id)
        let compView = decodeCompanionView(session?.store.snapshots["companion"])
        return UnifiedCompanionHostInput(
            hostID: row.saved.id,
            label: row.saved.label,
            host: row.view,
            fatal: row.fatal,
            networkAvailable: pinned.state.networkAvailable,
            view: compView,
            workspaces: pinned.state.workspaces?.items ?? [],
            status: deviceStatus(pinned.state),
            humanNeeds: session?.companionHumanNeeds
        )
    }
}

struct OfflineCompanionHost: Identifiable, Equatable {
    let hostID: String
    let label: String
    var id: String { hostID }
}

struct UnifiedCompanionRoster: Equatable {
    let entries: [UnifiedCompanionEntry]
    let anyLoading: Bool
    let anySupported: Bool
    let offlineHosts: [OfflineCompanionHost]
    let revokedHosts: Set<String>

    /// Companions currently accessible on authorized connected daemons (counts companions, not devices).
    var accessibleCount: Int { entries.filter(\.available).count }
    var totalCount: Int { entries.count }
    var totalNeedsYou: Int { entries.reduce(0) { $0 + $1.needsYou } }
    var multiHost: Bool { Set(entries.map(\.canonicalHostID)).count > 1 }

    /// Sidebar companion entry rule:
    /// - 2+ companions anywhere (including same host): one unified selectable list
    /// - exactly 1 accessible companion across hosts: open directly on its authoritative home
    /// - 1 offline known companion: open the unified list showing offline state (never wrong-host create)
    /// - 0 companions while authorized hosts are still loading: loading state
    /// - 0 companions once settled: existing empty/create flow
    var action: SidebarCompanionAction {
        if entries.count >= 2 { return .openList }
        if entries.count == 1 {
            let sole = entries[0]
            return sole.available ? .directOpen(hostID: sole.hostID, companionID: sole.row.id) : .openList
        }
        return anyLoading ? .openLoading : .openEmptyOrCreate
    }

    func find(hostID: String, companionID: String) -> UnifiedCompanionEntry? {
        entries.first { $0.hostID == hostID && $0.row.id == companionID }
    }

    func findByThread(hostID: String, workspaceID: String?, threadID: String?) -> UnifiedCompanionEntry? {
        guard let threadID, !threadID.isEmpty else { return nil }
        return entries.first { entry in
            entry.hostID == hostID && entry.row.thread_id == threadID &&
                (workspaceID == nil || entry.row.workspace_id.isEmpty || entry.row.workspace_id == workspaceID)
        }
    }

    static let empty = UnifiedCompanionRoster(entries: [], anyLoading: false, anySupported: false, offlineHosts: [], revokedHosts: [])
}

func isCompanionHostRevoked(_ host: HostView?) -> Bool {
    guard let host else { return false }
    if revokedCompanionAuthStates.contains(host.auth_state) { return true }
    if host.trust_proposal != nil { return true }
    if let code = host.error?.code, revokedCompanionErrorCodes.contains(code) { return true }
    if host.phase == "ready" && !host.scopes.isEmpty && !host.scopes.contains("chat:read") { return true }
    return false
}

func canonicalHostIDOf(_ input: UnifiedCompanionHostInput) -> String {
    if let rt = input.host?.runtime_id, !rt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return rt
    }
    return input.hostID
}

// MARK: - Chats on another machine

/// A companion host's crew and cards, which name the machine of each chat that runs elsewhere.
struct LinkedChats {
    var links: [CrewLink] = []
    var crew: [CompanionCrewEntry] = []
    var cards: [CompanionNeedsYouCard] = []
    /// This host's own workspaces: a chat listed here is local whatever the rows say.
    var workspaces: [Workspace] = []

    /// The other machine (`workspace`, `thread`) runs on; nil when it is this host's chat or unknown.
    func host(workspace: String, thread: String) -> CompanionLinkHost? {
        guard !thread.isEmpty else { return nil }
        func matches(_ rowWorkspace: String, _ rowThread: String) -> Bool {
            rowThread == thread && (rowWorkspace.isEmpty || rowWorkspace == workspace)
        }
        // A row without a machine is no proof the chat is local: older daemons only name it on links.
        let link = links.first(where: { $0.host != nil && matches($0.workspace_id, $0.local_thread_id) })?.host
        let entry = crew.first(where: { $0.host != nil && matches($0.workspace_id, $0.thread_id) })?.host
        let card = cards.first(where: { $0.host != nil && matches($0.workspace_id, $0.thread_id) })?.host
        guard let found = link ?? entry ?? card else { return nil }
        let local = workspaces.contains { item in item.threads.contains { $0.thread_id == thread } }
        return local ? nil : found
    }
}

@MainActor
func decodeCompanionPanel<T: Decodable>(_ session: PairingModel?, _ selector: String, _ type: T.Type) -> T? {
    guard let data = session?.store.snapshots[selector] else { return nil }
    return (try? JSONDecoder().decode(CompanionPanelQuery<T>.self, from: data))?.data
}

/// `canonicalHostIDOf` for a saved host.
@MainActor
func canonicalHostID(_ browse: BrowseModel, _ hostID: String) -> String {
    browse.hosts.row(hostID)?.view?.runtime_id?.nonEmpty ?? hostID
}

/// `LinkedChats` as `hostID`'s core has them now.
@MainActor
func linkedChats(_ browse: BrowseModel, hostID: String?) -> LinkedChats {
    guard let session = browse.hosts.session(hostID) else { return LinkedChats() }
    return LinkedChats(
        links: decodeCompanionView(session.store.snapshots["companion"])?.crew.links ?? [],
        crew: decodeCompanionPanel(session, "companion_crew_index", CompanionCrewIndexView.self)?.crew ?? [],
        cards: decodeCompanionPanel(session, "companion_needs_you", CompanionNeedsYouView.self)?.cards ?? [],
        workspaces: session.store.workspaces?.data?.items ?? []
    )
}

enum LinkedChatTarget: Equatable {
    /// The saved host to open the chat on.
    case open(String)
    case unavailable(String)
}

/// Where a linked chat opens: `currentHostID` for a local one, else the paired host with the link's
/// `runtime_id` (a saved host's id can differ), preferring an online route. A host that is still
/// connecting opens normally; otherwise the message says why it can't.
func resolveLinkedChat(host: CompanionLinkHost?, currentHostID: String, hosts: [UnifiedCompanionHostInput]) -> LinkedChatTarget {
    guard let host, !host.runtime_id.isEmpty else { return .open(currentHostID) }
    let matches = hosts.filter { canonicalHostIDOf($0) == host.runtime_id }
    if matches.contains(where: { $0.hostID == currentHostID }) { return .open(currentHostID) }
    let saved = matches.map(\.label).first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    let label = host.machine ?? saved ?? host.placeLabel
    if matches.isEmpty { return .unavailable("It runs on \(label), which isn't paired with this phone.") }
    let allowed = matches.filter { !isCompanionHostRevoked($0.host) }
    if allowed.isEmpty { return .unavailable("It runs on \(label), which this phone no longer has access to.") }
    let reachable = allowed.filter { $0.status != .offline }
    guard let target = reachable.first(where: isHostOnlineForCompanions) ?? reachable.first else {
        return .unavailable("It runs on \(label), which is offline right now.")
    }
    return .open(target.hostID)
}

/// What one paired host knows of the chats its companions started.
struct CrewChatSource {
    let hostID: String
    let view: CompanionViewState?
    let crew: [CompanionCrewEntry]
}

struct CrewChatOwner: Equatable {
    let hostID: String
    let row: CompanionRow
}

/// The companion on another host that started this chat on the machine `runtimeID`; the first source wins.
func crewChatOwner(workspace: String, thread: String, runtimeID: String, sources: [CrewChatSource]) -> CrewChatOwner? {
    func matches(_ host: CompanionLinkHost?, _ rowWorkspace: String, _ rowThread: String) -> Bool {
        host?.runtime_id == runtimeID && rowThread == thread && (rowWorkspace.isEmpty || rowWorkspace == workspace)
    }
    for source in sources {
        guard let view = source.view else { continue }
        let companions = view.list.companions
        if let entry = source.crew.first(where: { matches($0.host, $0.workspace_id, $0.thread_id) }),
           let row = companions.first(where: { $0.id == entry.companion_id }) {
            return CrewChatOwner(hostID: source.hostID, row: row)
        }
        if view.crew.links.contains(where: { matches($0.host, $0.workspace_id, $0.local_thread_id) }),
           let row = companions.first(where: { $0.thread_id == view.crew.thread_id }) {
            return CrewChatOwner(hostID: source.hostID, row: row)
        }
    }
    return nil
}

/// `crewChatOwner` over every paired host but the open chat's own, the main one first.
@MainActor
func remoteCrewChatOwner(_ browse: BrowseModel, workspace: String, thread: String) -> CrewChatOwner? {
    guard let here = browse.hostID else { return nil }
    let runtimeID = canonicalHostID(browse, here)
    let others = browse.hosts.rows.filter { $0.saved.id != here && !isCompanionHostRevoked($0.view) }
    let main = browse.hosts.active
    let ordered = others.filter { $0.saved.id == main } + others.filter { $0.saved.id != main }
    let machine = Data(runtimeID.utf8)
    let sources = ordered.compactMap { row -> CrewChatSource? in
        let session = browse.hosts.session(row.saved.id)
        let snapshots = session?.store.snapshots
        // Most hosts started nothing here; don't decode their views on every render.
        guard ["companion", "companion_crew_index"].contains(where: { snapshots?[$0]?.range(of: machine) != nil }) else { return nil }
        return CrewChatSource(
            hostID: row.saved.id,
            view: decodeCompanionView(snapshots?["companion"]),
            crew: decodeCompanionPanel(session, "companion_crew_index", CompanionCrewIndexView.self)?.crew ?? []
        )
    }
    return crewChatOwner(workspace: workspace, thread: thread, runtimeID: runtimeID, sources: sources)
}

func isHostOnlineForCompanions(_ input: UnifiedCompanionHostInput) -> Bool {
    guard let host = input.host, input.networkAvailable, !input.fatal else { return false }
    if isCompanionHostRevoked(host) { return false }
    if host.phase != "ready" { return false }
    if host.connection_notice && ["failed", "reconnecting", "offline"].contains(host.connection) { return false }
    return true
}

extension CompanionShortcuts {
    /// Keep offline and refreshing hosts. Only a confirmed removal clears a shortcut.
    func reconciled(with hosts: [UnifiedCompanionHostInput]) -> Self {
        func keep(_ id: CompanionIdentity) -> Bool {
            guard let input = hosts.first(where: { $0.hostID == id.hostID }) else { return false }
            if let auth = input.host?.auth_state, revokedCompanionAuthStates.contains(auth) { return false }
            guard input.status == .online, isHostOnlineForCompanions(input), let view = input.view,
                  view.loaded, !view.loading, !view.saving, view.errorCode == nil else { return true }
            return view.list.companions.contains { $0.id == id.companionID }
        }
        var next = self
        if let favorite, !keep(favorite) { next.favorite = nil }
        next.pins = pins.filter(keep)
        return next
    }
}

func buildUnifiedCompanionRoster(
    hosts: [UnifiedCompanionHostInput],
    activeHostID: String?,
    activeList: CompanionList? = nil
) -> UnifiedCompanionRoster {
    var revoked = Set<String>()
    var candidates: [UnifiedCompanionHostInput] = []
    for input in hosts {
        if isCompanionHostRevoked(input.host) {
            revoked.insert(input.hostID)
        } else {
            candidates.append(input)
        }
    }

    func effectiveList(_ input: UnifiedCompanionHostInput) -> (loaded: Bool, supported: Bool, list: CompanionList?, hasError: Bool) {
        if let view = input.view {
            if !view.supported { return (view.loaded, false, nil, view.errorCode != nil) }
            if view.loaded {
                if input.hostID == activeHostID, let activeList, activeList.revision > view.list.revision {
                    return (true, true, activeList, false)
                }
                return (true, true, view.list, false)
            }
            if input.hostID == activeHostID, let activeList {
                return (true, true, activeList, false)
            }
            return (false, true, nil, view.errorCode != nil)
        }
        if input.hostID == activeHostID, let activeList {
            return (true, true, activeList, false)
        }
        return (false, true, nil, false)
    }

    func routeRank(_ input: UnifiedCompanionHostInput) -> Int {
        var score = 0
        if isHostOnlineForCompanions(input) { score += 8 }
        let eff = effectiveList(input)
        if eff.loaded { score += 4 }
        if eff.supported { score += 2 }
        if input.hostID == activeHostID { score += 1 }
        return score
    }

    // Deduplicate repeated routes to the same canonical daemon (`runtime_id`), preserving order.
    var order: [String] = []
    var chosenByCanonical: [String: UnifiedCompanionHostInput] = [:]
    for input in candidates {
        let canonical = canonicalHostIDOf(input)
        if let prev = chosenByCanonical[canonical] {
            if routeRank(input) > routeRank(prev) {
                chosenByCanonical[canonical] = input
            }
        } else {
            order.append(canonical)
            chosenByCanonical[canonical] = input
        }
    }

    var entries: [UnifiedCompanionEntry] = []
    var seen = Set<CompanionIdentity>()
    var offlineHosts: [OfflineCompanionHost] = []
    var anyLoading = false
    var anySupported = false

    for canonical in order {
        guard let input = chosenByCanonical[canonical] else { continue }
        let online = isHostOnlineForCompanions(input)
        let eff = effectiveList(input)
        let hostLabel = input.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (input.host?.label.isEmpty == false ? input.host!.label : input.hostID)
            : input.label

        if !eff.supported { continue }
        anySupported = true

        guard eff.loaded, let list = eff.list else {
            if input.status == .offline || (!online && input.host?.phase == "failed") {
                offlineHosts.append(OfflineCompanionHost(hostID: input.hostID, label: hostLabel))
            } else if !eff.hasError {
                anyLoading = true
            }
            continue
        }

        if !online && list.companions.isEmpty {
            offlineHosts.append(OfflineCompanionHost(hostID: input.hostID, label: hostLabel))
            continue
        }

        for raw in list.companions {
            let dedupeKey = CompanionIdentity(hostID: canonical, companionID: raw.id)
            guard seen.insert(dedupeKey).inserted else { continue }
            var row = raw
            if let counts = input.humanNeeds { row.needs_you = counts[row.id] ?? 0 }
            else if row.questions_open != nil { row.needs_you = row.reportedNeeds }
            row.questions_open = nil
            if row.workspace_id.isEmpty, !row.thread_id.isEmpty,
               let ws = input.workspaces.first(where: { $0.threads.contains(where: { $0.thread_id == row.thread_id }) })?.workspace_id {
                row.workspace_id = ws
            }
            entries.append(UnifiedCompanionEntry(
                hostID: input.hostID,
                canonicalHostID: canonical,
                hostLabel: hostLabel,
                row: row,
                available: online,
                activeOnHost: row.id == list.active_id,
                needsYou: max(0, row.needs_you ?? 0),
                workspaces: input.workspaces,
                status: input.status
            ))
        }
    }

    return UnifiedCompanionRoster(
        entries: entries,
        anyLoading: anyLoading,
        anySupported: anySupported,
        offlineHosts: offlineHosts,
        revokedHosts: revoked
    )
}

/// Parses `verde://open?host_id=...&companion_id=...&workspace_id=...&thread_id=...` deep links.
struct VerdeDeepLink: Equatable {
    let hostID: String
    let companionID: String?
    let workspaceID: String?
    let threadID: String?
}

func parseVerdeOpenURL(_ url: URL) -> VerdeDeepLink? {
    guard url.scheme?.lowercased() == "verde",
          url.host?.lowercased() == "open",
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let items = components.queryItems else { return nil }
    func value(_ name: String) -> String? {
        items.first(where: { $0.name == name })?.value?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }
    guard let hostID = value("host_id") ?? value("host") else { return nil }
    return VerdeDeepLink(
        hostID: hostID,
        companionID: value("companion_id") ?? value("companion"),
        workspaceID: value("workspace_id") ?? value("workspace"),
        threadID: value("thread_id") ?? value("thread")
    )
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// Last selected sidebar companion anchored by stable `(hostID, companionID)` identity.
struct RetainedSidebarCompanion: Equatable {
    let hostID: String
    let companionID: String
    let entry: UnifiedCompanionEntry
}

/// Resolved sidebar companion avatar presentation and tap action.
/// - Retains the last selected `(homeHostID, companionID)` across thread switches and refreshes.
/// - Shows empty/create state ONLY when the global roster is confirmed empty.
/// - Opens the picker ONLY when > 1 companions exist globally.
struct SidebarCompanionDisplay: Equatable {
    let selected: UnifiedCompanionEntry?
    let retained: RetainedSidebarCompanion?
    let action: SidebarCompanionAction
    let confirmedEmpty: Bool
    let showPicker: Bool
    let showAvatar: Bool
}

func resolveSidebarCompanionSelection(
    roster: UnifiedCompanionRoster,
    hosts: [UnifiedCompanionHostInput],
    hostsLoaded: Bool,
    retained: RetainedSidebarCompanion?,
    activeHostID: String?,
    activeHostCompanion: CompanionRow? = nil
) -> SidebarCompanionDisplay {
    let validRetained: RetainedSidebarCompanion? = retained.flatMap { prev in
        if let live = roster.find(hostID: prev.hostID, companionID: prev.companionID) {
            return RetainedSidebarCompanion(hostID: live.hostID, companionID: live.row.id, entry: live)
        }
        let revoked = roster.revokedHosts.contains(prev.hostID)
        let hostInput = hosts.first { $0.hostID == prev.hostID }
        let removedHost = hostsLoaded && hostInput == nil
        let confirmedGone = hostInput?.view.map { v in
            v.loaded && !v.list.companions.contains(where: { $0.id == prev.companionID })
        } ?? false
        return (revoked || removedHost || confirmedGone) ? nil : prev
    }

    let selected: UnifiedCompanionEntry?
    if roster.entries.count == 1 {
        selected = roster.entries[0]
    } else if let validRetained {
        selected = validRetained.entry
    } else if !roster.entries.isEmpty {
        selected = roster.entries.first(where: { $0.hostID == activeHostID && activeHostCompanion != nil && $0.row.id == activeHostCompanion?.id })
            ?? roster.entries.first(where: { $0.row.lead })
            ?? roster.entries.first
    } else {
        selected = nil
    }

    let nextRetained = selected.map { RetainedSidebarCompanion(hostID: $0.hostID, companionID: $0.row.id, entry: $0) } ?? validRetained
    let anyAuthorizedHostLoaded = hosts.contains { input in
        !isCompanionHostRevoked(input.host) && input.view?.loaded == true && input.view?.supported == true
    }
    let confirmedEmpty = selected == nil &&
        roster.entries.isEmpty &&
        !roster.anyLoading &&
        roster.offlineHosts.isEmpty &&
        hostsLoaded &&
        (anyAuthorizedHostLoaded || hosts.allSatisfy { isCompanionHostRevoked($0.host) })

    let showPicker = roster.entries.count > 1
    let action: SidebarCompanionAction
    if showPicker {
        action = .openList
    } else if let selected {
        action = selected.available ? .directOpen(hostID: selected.hostID, companionID: selected.row.id) : .openList
    } else if confirmedEmpty {
        action = .openEmptyOrCreate
    } else {
        action = .openLoading
    }

    return SidebarCompanionDisplay(
        selected: selected,
        retained: nextRetained,
        action: action,
        confirmedEmpty: confirmedEmpty,
        showPicker: showPicker,
        showAvatar: selected != nil || confirmedEmpty
    )
}

/// One eligible or pinned Home machine destination for the New companion flow.
struct CreateCompanionHome: Identifiable, Equatable {
    let hostID: String
    let canonicalHostID: String
    let label: String
    let available: Bool
    let unavailableReason: String?
    let list: CompanionList
    let workspaces: [Workspace]

    var id: String { hostID }
    var canCreate: Bool { available && unavailableReason == nil }

    static func == (lhs: CreateCompanionHome, rhs: CreateCompanionHome) -> Bool {
        lhs.hostID == rhs.hostID &&
            lhs.canonicalHostID == rhs.canonicalHostID &&
            lhs.label == rhs.label &&
            lhs.available == rhs.available &&
            lhs.unavailableReason == rhs.unavailableReason &&
            lhs.list == rhs.list &&
            lhs.workspaces.map(\.workspace_id) == rhs.workspaces.map(\.workspace_id)
    }
}

/// Sources actual paired daemon hosts with stable identity and permission to create a companion,
/// deduplicating repeated routes to the same canonical `runtime_id`.
func buildCreateCompanionHomes(
    hosts: [UnifiedCompanionHostInput],
    activeHostID: String?,
    activeList: CompanionList? = nil
) -> [CreateCompanionHome] {
    func effectiveList(_ input: UnifiedCompanionHostInput) -> (loaded: Bool, supported: Bool, list: CompanionList) {
        if let view = input.view {
            if !view.supported { return (view.loaded, false, CompanionList()) }
            if view.loaded {
                if input.hostID == activeHostID, let activeList, activeList.revision > view.list.revision {
                    return (true, true, activeList)
                }
                return (true, true, view.list)
            }
        }
        if input.hostID == activeHostID, let activeList {
            return (true, true, activeList)
        }
        return (false, true, CompanionList())
    }

    func hasCreatePermission(_ input: UnifiedCompanionHostInput) -> Bool {
        guard let host = input.host else { return true }
        if host.phase == "ready" && !host.scopes.isEmpty && !host.scopes.contains("chat:write") { return false }
        return true
    }

    func routeRank(_ input: UnifiedCompanionHostInput) -> Int {
        var score = 0
        if isHostOnlineForCompanions(input) { score += 8 }
        let eff = effectiveList(input)
        if eff.loaded { score += 4 }
        if eff.supported { score += 2 }
        if input.hostID == activeHostID { score += 1 }
        return score
    }

    var order: [String] = []
    var chosenByCanonical: [String: UnifiedCompanionHostInput] = [:]
    for input in hosts {
        if input.status == .unpaired { continue }
        if isCompanionHostRevoked(input.host) { continue }
        if !hasCreatePermission(input) { continue }
        let eff = effectiveList(input)
        if !eff.supported { continue }
        let canonical = canonicalHostIDOf(input)
        if let prev = chosenByCanonical[canonical] {
            if routeRank(input) > routeRank(prev) { chosenByCanonical[canonical] = input }
        } else {
            order.append(canonical)
            chosenByCanonical[canonical] = input
        }
    }

    return order.compactMap { canonical in
        guard let input = chosenByCanonical[canonical] else { return nil }
        let online = isHostOnlineForCompanions(input)
        let eff = effectiveList(input)
        let label = input.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (input.host?.label.isEmpty == false ? input.host!.label : input.hostID)
            : input.label
        let reason: String?
        if !online {
            reason = "\(label) is offline. Reconnect to create a companion here."
        } else if !eff.loaded {
            reason = "Connecting to \(label)…"
        } else if eff.list.isFull {
            reason = "\(label) already has \(CompanionList.maxCompanions) companions."
        } else {
            reason = nil
        }
        return CreateCompanionHome(
            hostID: input.hostID,
            canonicalHostID: canonical,
            label: label,
            available: online && reason == nil,
            unavailableReason: reason,
            list: eff.list,
            workspaces: input.workspaces
        )
    }
}

/// Keeps the selected Home machine destination pinned by stable `hostID` during refreshes or
/// disconnects so creation never silently falls back to another host.
func resolveSelectedCreateHome(
    homes: [CreateCompanionHome],
    selectedHostID: String?,
    selectedHostLabel: String? = nil,
    fallbackHostID: String? = nil
) -> CreateCompanionHome? {
    if let selectedHostID, !selectedHostID.isEmpty {
        if let match = homes.first(where: { $0.hostID == selectedHostID }) { return match }
        let label = selectedHostLabel?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? selectedHostID
        return CreateCompanionHome(
            hostID: selectedHostID,
            canonicalHostID: selectedHostID,
            label: label,
            available: false,
            unavailableReason: "\(label) is unavailable. Reconnect or choose another home machine.",
            list: CompanionList(),
            workspaces: []
        )
    }
    if let fallbackHostID, !fallbackHostID.isEmpty, let preferred = homes.first(where: { $0.hostID == fallbackHostID && $0.canCreate }) {
        return preferred
    }
    return homes.first(where: { $0.canCreate }) ?? homes.first
}

/// One row in the companion chat header switcher dropdown.
struct CompanionSwitcherItem: Identifiable, Equatable {
    let hostID: String
    let companionID: String
    let row: CompanionRow
    let hostLabel: String
    let available: Bool
    let isCurrent: Bool
    let avatarState: CompanionAvatarState

    var id: String { "\(hostID):\(companionID)" }
    var identity: CompanionIdentity { CompanionIdentity(hostID: hostID, companionID: companionID) }

    var subtitle: String {
        let trimmed = hostLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && !available { return "\(trimmed) · Offline" }
        if !trimmed.isEmpty { return trimmed }
        return available ? "" : "Offline"
    }
}

/// Builds the companion switcher dropdown items across all paired hosts, always marking the current
/// companion and ensuring the current companion is listed even when the unified roster is empty or
/// still loading.
func buildCompanionSwitcherItems(
    roster: UnifiedCompanionRoster?,
    currentHostID: String,
    currentEntry: CompanionRow,
    currentHostLabel: String?,
    fallbackCompanions: [CompanionRow] = [],
    currentAvailable: Bool = true
) -> [CompanionSwitcherItem] {
    let rosterEntries = roster?.entries ?? []
    if !rosterEntries.isEmpty {
        var items = rosterEntries.map { item -> CompanionSwitcherItem in
            let current = item.row.id == currentEntry.id &&
                (currentHostID.isEmpty || item.hostID == currentHostID)
            let state: CompanionAvatarState
            if !item.available {
                state = .blocked
            } else if item.needsYou > 0 {
                state = .waiting
            } else {
                state = .idle
            }
            return CompanionSwitcherItem(
                hostID: item.hostID,
                companionID: item.row.id,
                row: item.row,
                hostLabel: item.hostLabel,
                available: item.available,
                isCurrent: current,
                avatarState: state
            )
        }
        if !items.contains(where: \.isCurrent) {
            items.insert(
                CompanionSwitcherItem(
                    hostID: currentHostID,
                    companionID: currentEntry.id,
                    row: currentEntry,
                    hostLabel: currentHostLabel ?? "",
                    available: currentAvailable,
                    isCurrent: true,
                    avatarState: currentAvailable ? .idle : .blocked
                ),
                at: 0
            )
        }
        return items
    }
    let localList: [CompanionRow]
    if fallbackCompanions.contains(where: { $0.id == currentEntry.id }) {
        localList = fallbackCompanions
    } else {
        localList = [currentEntry] + fallbackCompanions.filter { $0.id != currentEntry.id }
    }
    let label = currentHostLabel ?? ""
    return localList.map { row in
        CompanionSwitcherItem(
            hostID: currentHostID,
            companionID: row.id,
            row: row,
            hostLabel: label,
            available: currentAvailable,
            isCurrent: row.id == currentEntry.id,
            avatarState: currentAvailable ? .idle : .blocked
        )
    }
}
