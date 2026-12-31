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

func isLegacyHumanInitiated(workspace: String, thread: String) -> Bool {
    guard workspace != companionsWorkspaceID else { return false }
    return !thread.hasPrefix("cli-thread-")
        && !thread.hasPrefix("remote-thread-")
        && !thread.hasPrefix("schedule-thread-")
        && !thread.hasPrefix("daemon-thread-")
        && !thread.hasPrefix("companion-thread-")
        && !thread.hasPrefix("subagent:")
}

func reviewUpdates(_ slice: DeviceSlice) -> [ChatReview.Update] {
    guard deviceStatus(slice.state) == .online, let attention = slice.state.attention, !attention.loading else { return [] }
    var result: [ChatReview.Update] = []
    var seen = Set<ChatListID>()
    var reviewedByID: [ChatListID: Int64] = [:]
    var humanByID: [ChatListID: Bool] = [:]
    for workspace in slice.state.workspaces?.items ?? [] {
        for thread in workspace.threads {
            let id = ChatListID(host: slice.id, workspace: workspace.workspace_id, thread: thread.thread_id)
            if let explicit = thread.human_initiated {
                humanByID[id] = explicit
            }
            if let reviewed = thread.reviewed_at_ms {
                reviewedByID[id] = reviewed
            }
        }
    }
    func append(_ workspace: String, _ thread: String, _ state: AttentionChatState, _ activity: Int64?, _ human: Bool? = nil) {
        guard workspace != companionsWorkspaceID, !slice.hidden.contains(thread), !thread.hasPrefix("subagent:") else { return }
        let id = ChatListID(host: slice.id, workspace: workspace, thread: thread)
        guard seen.insert(id).inserted else { return }
        let humanInitiated = humanByID[id] ?? human ?? isLegacyHumanInitiated(workspace: workspace, thread: thread)
        result.append(.init(id: id, activity: activity ?? 0, state: state, reviewedAt: reviewedByID[id], humanInitiated: humanInitiated))
    }
    for card in slice.questions where card.open { append(card.workspace_id, card.thread_id, .needs_you, nil) }
    for need in attention.needs { append(need.workspace_id, need.thread_id, .needs_you, nil) }
    for chat in attention.running + attention.failed + attention.unread_chats + attention.recent {
        append(chat.workspace_id, chat.thread_id, chat.state, chat.last_activity_at_ms, chat.human_initiated)
    }
    // Also cover older catalog threads outside MAX_RECENT so pre-upgrade
    // automated backlog entries are pruned on refresh without adding
    // archived or closed-workspace human threads to pending review.
    for workspace in slice.state.workspaces?.items ?? [] {
        for thread in workspace.threads {
            let human = thread.human_initiated ?? isLegacyHumanInitiated(workspace: workspace.workspace_id, thread: thread.thread_id)
            if (workspace.open && !thread.archived) || !human {
                let state = coreChatState(thread.state)
                append(workspace.workspace_id, thread.thread_id, state, thread.last_activity_at_ms, thread.human_initiated)
            }
        }
    }
    return result
}
