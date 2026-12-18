import SwiftUI

/// Observe each host outside the list so pushing a chat, collapsing or folding can't lose
/// a running → idle transition. Never infer a completion from a stale offline snapshot.
struct ChatReviewObserver: View {
    let browse: BrowseModel
    @AppStorage(ChatReview.key) private var saved = Data()

    var body: some View {
        let updates = deviceSlices(browse).flatMap(reviewUpdates)
        let hosts = browse.hosts.loading ? nil : Set(browse.hosts.catalog.hosts.map(\.id))
        Color.clear
            .onChange(of: updates, initial: true) { _, updates in
                var review = ChatReview.read(saved)
                let previous = review
                review.observe(updates)
                if review != previous { saved = review.data }
            }
            .onChange(of: hosts, initial: true) { _, hosts in
                guard let hosts else { return }
                var review = ChatReview.read(saved)
                let previous = review
                review.retainHosts(hosts)
                if review != previous { saved = review.data }
            }
    }
}

func reviewUpdates(_ slice: DeviceSlice) -> [ChatReview.Update] {
    guard deviceStatus(slice.state) == .online, let attention = slice.state.attention, !attention.loading else { return [] }
    var result: [ChatReview.Update] = []
    var seen = Set<ChatListID>()
    var reviewedByID: [ChatListID: Int64] = [:]
    for workspace in slice.state.workspaces?.items ?? [] {
        for thread in workspace.threads {
            if let reviewed = thread.reviewed_at_ms {
                reviewedByID[ChatListID(host: slice.id, workspace: workspace.workspace_id, thread: thread.thread_id)] = reviewed
            }
        }
    }
    func append(_ workspace: String, _ thread: String, _ state: AttentionChatState, _ activity: Int64?) {
        guard workspace != companionsWorkspaceID, !slice.hidden.contains(thread), !thread.hasPrefix("subagent:") else { return }
        let id = ChatListID(host: slice.id, workspace: workspace, thread: thread)
        guard seen.insert(id).inserted else { return }
        result.append(.init(id: id, activity: activity ?? 0, state: state, reviewedAt: reviewedByID[id]))
    }
    for card in slice.questions where card.open { append(card.workspace_id, card.thread_id, .needs_you, nil) }
    for need in attention.needs { append(need.workspace_id, need.thread_id, .needs_you, nil) }
    for chat in attention.running + attention.failed + attention.unread_chats + attention.recent {
        append(chat.workspace_id, chat.thread_id, chat.state, chat.last_activity_at_ms)
    }
    return result
}
