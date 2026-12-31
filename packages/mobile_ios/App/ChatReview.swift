import Foundation

/// A device-local review survives the core's normal unread acknowledgement on focus.
/// Keep only identifiers and revisions. Chat titles and content always come from live rows.
struct ChatReview: Codable, Equatable {
    static let key = "chatList.review.v1"
    private(set) var pending: [ChatListID: Int64] = [:]
    private var reviewed: [ChatListID: Int64] = [:]
    private var running: Set<ChatListID> = []
    private(set) var preferred: ChatListID?

    struct Update: Equatable {
        let id: ChatListID
        let activity: Int64
        let state: AttentionChatState
        var reviewedAt: Int64? = nil
        var humanInitiated: Bool = true
    }

    static func read(_ data: Data) -> Self {
        (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    var data: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    mutating func observe(_ updates: [Update]) {
        let observed = Set(updates.map(\.id))
        pending = pending.filter { observed.contains($0.key) || isLegacyHumanInitiated(workspace: $0.key.workspace, thread: $0.key.thread) }
        reviewed = reviewed.filter { observed.contains($0.key) || isLegacyHumanInitiated(workspace: $0.key.workspace, thread: $0.key.thread) }
        running = running.filter { observed.contains($0) || isLegacyHumanInitiated(workspace: $0.workspace, thread: $0.thread) }
        for update in updates {
            let id = update.id
            guard update.humanInitiated else {
                running.remove(id)
                pending[id] = nil
                reviewed[id] = nil
                continue
            }
            switch update.state {
            case .running:
                running.insert(id)
                pending[id] = nil
                reviewed[id] = nil
            case .needs_you, .failed:
                running.remove(id)
                pending[id] = nil
            case .idle, .unread:
                let completed = running.remove(id) != nil
                if let serverReviewed = update.reviewedAt, serverReviewed >= update.activity {
                    reviewed[id] = max(reviewed[id] ?? 0, serverReviewed)
                    pending[id] = nil
                    continue
                }
                // Never turn a cold catalog of historical idle chats into a review backlog.
                guard completed || update.state == .unread else { continue }
                if let last = reviewed[id], last >= update.activity { continue }
                pending[id] = max(pending[id] ?? 0, update.activity)
            }
        }
        if let preferred, pending[preferred] == nil { self.preferred = nil }
    }

    /// Oldest first keeps an unfinished review in place as newer results arrive.
    func precedes(_ a: ChatListID, _ b: ChatListID) -> Bool {
        (pending[a] ?? .max, a.host, a.workspace, a.thread) < (pending[b] ?? .max, b.host, b.workspace, b.thread)
    }

    mutating func prefer(_ id: ChatListID) {
        if pending[id] != nil { preferred = id }
    }

    mutating func finish(_ id: ChatListID, revision: Int64) {
        guard pending[id] == revision else { return }
        reviewed[id] = revision
        pending[id] = nil
        if preferred == id { preferred = nil }
    }

    mutating func undo(_ id: ChatListID, revision: Int64) {
        guard reviewed[id] == revision, pending[id] == nil else { return }
        reviewed[id] = nil
        pending[id] = revision
        preferred = id
    }

    mutating func retainHosts(_ hosts: Set<String>) {
        pending = pending.filter { hosts.contains($0.key.host) }
        reviewed = reviewed.filter { hosts.contains($0.key.host) }
        running = running.filter { hosts.contains($0.host) }
        if let preferred, !hosts.contains(preferred.host) { self.preferred = nil }
    }
}
