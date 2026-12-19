import Foundation

/// Persists only the IDs of the last opened chat or companion so incoming shares default to the
/// user's last active conversation across launches (never stores message text or titles).
struct LastActiveChatRecord: Codable, Equatable {
    let hostID: String
    let workspaceID: String
    let threadID: String
    let companionID: String?
}

enum LastActiveChatPrefs {
    private static let key = "lastActiveChat.v1"

    static func load(defaults: UserDefaults = .standard) -> LastActiveChatRecord? {
        guard let data = defaults.data(forKey: key),
              let rec = try? JSONDecoder().decode(LastActiveChatRecord.self, from: data),
              !rec.hostID.isEmpty, !rec.workspaceID.isEmpty, !rec.threadID.isEmpty else {
            return nil
        }
        return rec
    }

    static func save(_ record: LastActiveChatRecord, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: key)
        }
    }
}

struct ShareDestination: Identifiable, Equatable {
    let hostID: String
    let hostLabel: String
    let workspaceID: String
    let threadID: String
    let title: String
    let subtitle: String
    let companionID: String?
    let companion: CompanionRow?
    let available: Bool
    let lastActivityMs: Int64?
    let isLastActive: Bool

    var id: String { "\(hostID)|\(workspaceID)|\(threadID)" }
}

struct ShareDestinationList: Equatable {
    let companions: [ShareDestination]
    let recentChats: [ShareDestination]
    let defaultDestination: ShareDestination?

    var isEmpty: Bool { companions.isEmpty && recentChats.isEmpty }
}

/// Builds the destination picker across all paired hosts (Companions + Recent chats) and selects
/// the user's last active chat as the default, falling back to the most recently active chat.
func buildShareDestinations(
    slices: [DeviceSlice],
    roster: UnifiedCompanionRoster,
    lastActive: LastActiveChatRecord?
) -> ShareDestinationList {
    let companions: [ShareDestination] = roster.entries.compactMap { entry in
        guard !entry.row.thread_id.isEmpty else { return nil }
        let wsID = entry.row.workspace_id.isEmpty ? companionsWorkspaceID : entry.row.workspace_id
        let matchesLast = lastActive.map { last in
            (last.companionID != nil && last.hostID == entry.hostID && last.companionID == entry.row.id) ||
            (last.hostID == entry.hostID && last.workspaceID == wsID && last.threadID == entry.row.thread_id)
        } ?? false
        let name = entry.row.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return ShareDestination(
            hostID: entry.hostID,
            hostLabel: entry.hostLabel,
            workspaceID: wsID,
            threadID: entry.row.thread_id,
            title: name.isEmpty ? "Companion" : name,
            subtitle: entry.available ? entry.hostLabel : "\(entry.hostLabel) · Offline",
            companionID: entry.row.id,
            companion: entry.row,
            available: entry.available,
            lastActivityMs: nil,
            isLastActive: matchesLast
        )
    }

    let hostOnline: [String: Bool] = Dictionary(uniqueKeysWithValues: slices.map { slice in
        let status = deviceStatus(slice.state)
        let ok: Bool
        switch status {
        case .online, .updating, .loading: ok = true
        case .reconnecting, .offline, .unpaired, .needsAttention: ok = false
        }
        return (slice.id, ok)
    })

    let merged = mergeChatList(slices, filter: ChatListFilter(), recentLimit: 30)
    var seen = Set<String>()
    var rawEntries: [ChatListEntry] = []
    rawEntries.append(contentsOf: merged.needs)
    rawEntries.append(contentsOf: merged.running)
    rawEntries.append(contentsOf: merged.pinned)
    rawEntries.append(contentsOf: merged.recent)

    var uniqueEntries: [ChatListEntry] = []
    for entry in rawEntries {
        let key = "\(entry.host)|\(entry.thread.workspace_id)|\(entry.thread.thread_id)"
        if seen.insert(key).inserted {
            uniqueEntries.append(entry)
        }
    }
    uniqueEntries.sort { lhs, rhs in
        let l = lhs.thread.last_activity_at_ms ?? Int64.min
        let r = rhs.thread.last_activity_at_ms ?? Int64.min
        if l != r { return l > r }
        if lhs.deviceLabel != rhs.deviceLabel { return lhs.deviceLabel < rhs.deviceLabel }
        return lhs.thread.thread_id < rhs.thread.thread_id
    }
    let combinedEntries = Array(uniqueEntries.prefix(30))

    let recentChats: [ShareDestination] = combinedEntries.map { entry in
        let wsID = entry.thread.workspace_id
        let matchesLast = lastActive.map { last in
            last.hostID == entry.host &&
            last.workspaceID == wsID &&
            last.threadID == entry.thread.thread_id
        } ?? false
        let online = hostOnline[entry.host] ?? true
        let ws = entry.workspaceLabel.isEmpty ? wsID : entry.workspaceLabel
        let baseSub = ws.isEmpty ? entry.deviceLabel : "\(ws) · \(entry.deviceLabel)"
        return ShareDestination(
            hostID: entry.host,
            hostLabel: entry.deviceLabel,
            workspaceID: wsID,
            threadID: entry.thread.thread_id,
            title: entry.thread.title.isEmpty ? "Untitled chat" : entry.thread.title,
            subtitle: online ? baseSub : "\(baseSub) · Offline",
            companionID: nil,
            companion: nil,
            available: online,
            lastActivityMs: entry.thread.last_activity_at_ms,
            isLastActive: matchesLast
        )
    }

    let defaultDest = companions.first(where: \.isLastActive)
        ?? recentChats.first(where: \.isLastActive)
        ?? recentChats.first(where: \.available)
        ?? companions.first(where: \.available)
        ?? recentChats.first
        ?? companions.first

    return ShareDestinationList(
        companions: companions,
        recentChats: recentChats,
        defaultDestination: defaultDest
    )
}
