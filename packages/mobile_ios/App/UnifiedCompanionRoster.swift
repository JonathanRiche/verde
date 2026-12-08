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

struct CompanionIdentity: Hashable, Sendable {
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

func isHostOnlineForCompanions(_ input: UnifiedCompanionHostInput) -> Bool {
    guard let host = input.host, input.networkAvailable, !input.fatal else { return false }
    if isCompanionHostRevoked(host) { return false }
    if host.phase != "ready" { return false }
    if host.connection_notice && ["failed", "reconnecting", "offline"].contains(host.connection) { return false }
    return true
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
