import Foundation

/*
 * Workspace helpers left from the old workspace drawer, which the one chat list (ChatList.swift)
 * replaced in mobile navigation v2.
 */

/// Switcher order: the core's recency rank (focus/activity newest first, closed untimed last).
func switcherWorkspaces(_ items: [Workspace]) -> [Workspace] {
    dedupedWorkspaces(items).enumerated().sorted { ($0.element.recency_rank, $0.offset) < ($1.element.recency_rank, $1.offset) }.map(\.element)
}

/// Target for new chats/terminals when no workspace is chosen.
func mostRecentOpenWorkspace(_ items: [Workspace]) -> Workspace? {
    switcherWorkspaces(items).first(where: \.open)
}

/// Case-insensitive subsequence match, matching the desktop/web switcher.
func fuzzyMatches(_ query: String, _ value: String) -> Bool {
    let q = Array(query.trimmingCharacters(in: .whitespaces).lowercased())
    if q.isEmpty { return true }
    var i = 0
    for c in value.lowercased() where i < q.count && c == q[i] { i += 1 }
    return i == q.count
}

/// Active = what the chat list shows above Recent (S39): a chat the core classes needs you,
/// running or failed (C11); a terminal running a process.
func drawerRowActive(thread: ThreadSummary?, pane: Pane?) -> Bool {
    if let thread { return coreChatState(thread.state ?? pane?.state).isActive }
    return pane?.can_stop == true
}
