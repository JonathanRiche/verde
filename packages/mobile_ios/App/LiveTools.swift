import Foundation

/*
 * Pure helpers for the tools a live voice session can call on the phone: ask_companion,
 * companion_status and decide_approval. `LiveVoice` runs them against the existing models.
 */

enum LiveToolName {
    static let stopCompanion = "stop_companion"
    static let askCompanion = "ask_companion"
    static let companionStatus = "companion_status"
    static let decideApproval = "decide_approval"
}

/// A tool call's arguments object (empty when missing or not an object).
func toolArguments(_ raw: String) -> [String: Any] { (jsonObject(raw) as? [String: Any]) ?? [:] }

func stringArgument(_ value: Any?) -> String? {
    let text: String?
    if let value = value as? String { text = value } else if let value = value as? NSNumber { text = value.stringValue } else { text = nil }
    let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return trimmed.isEmpty ? nil : trimmed
}

/// Models send booleans in several shapes: true/false, 1/0, or words.
func boolArgument(_ value: Any?) -> Bool? {
    if let value = value as? Bool { return value }
    if let value = value as? NSNumber { return value.boolValue }
    guard let word = (value as? String)?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
    if ["true", "yes", "approve", "approved", "allow", "1"].contains(word) { return true }
    if ["false", "no", "deny", "denied", "reject", "0"].contains(word) { return false }
    return nil
}

enum ApprovalMatch: Equatable {
    case found(NeedsYouItem)
    case ambiguous
    case notFound
}

/// Picks the pending approval the user named. An exact (case-insensitive) title wins; otherwise the
/// name must appear in exactly one title or "title workspace" string. With a single pending approval
/// an empty name picks it.
func matchApproval(_ query: String, _ pending: [NeedsYouItem]) -> ApprovalMatch {
    let approvals = pending.filter { $0.reason == "Needs approval" }
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if needle.isEmpty { return approvals.count == 1 ? .found(approvals[0]) : approvals.isEmpty ? .notFound : .ambiguous }
    let exact = approvals.filter { $0.title.lowercased() == needle }
    if exact.count == 1 { return .found(exact[0]) }
    if exact.count > 1 { return .ambiguous }
    let partial = approvals.filter { item in
        let haystack = (item.title + " " + (item.workspaceLabel ?? "")).lowercased()
        return haystack.contains(needle)
    }
    if partial.count == 1 { return .found(partial[0]) }
    return partial.isEmpty ? .notFound : .ambiguous
}

/// `companion_status`: what needs the user and what the crew is doing.
func companionStatusJSON(name: String, status: String, needsYou: [NeedsYouItem], crew: [CrewLink], workspaceLabels: [String: String],
                         hostID: String = "", companionID: String = "", home: String = "", parent: String = "") -> String {
    let needs: [[String: Any]] = needsYou.filter { item in
        !crew.contains { $0.host == nil && $0.workspace_id == item.workspaceID && $0.local_thread_id == item.threadID }
    }.map { item -> [String: Any] in
        ["chat": item.title, "workspace": item.workspaceLabel ?? "", "reason": item.reason,
         "workspace_id": item.workspaceID, "thread_id": item.threadID]
    }
    let members: [[String: Any]] = crew.map { link -> [String: Any] in
        var row: [String: Any] = ["chat": link.displayTitle, "workspace": workspaceLabels[link.workspace_id] ?? "", "status": ["idle", "running", "waiting_approval", "blocked", "failed", "aborted", "interrupted", "completed"].contains(link.status) ? link.attention.label : link.status,
         "status_code": link.status, "status_freshness": link.host == nil ? "current_linked_turn" : "last_known_remote",
         "summary": link.detail ?? "", "link_id": link.link_id, "workspace_id": link.workspace_id,
         "thread_id": link.local_thread_id, "updated_at_ms": link.updated_at_ms]
        if let turn = link.turn_id { row["turn_id"] = turn }
        if let remote = link.host { row["runtime_id"] = remote.runtime_id; row["host"] = remote.label }
        return row
    }
    return jsonString(["companion": name, "status": status, "needs_you": needs, "crew": members,
                       "host_id": hostID, "companion_id": companionID, "home_workspace_id": home, "parent_thread_id": parent,
                       "freshness": "fresh", "status_freshness": "cached_presence; use crew for current linked chats", "needs_you_freshness": "cached_attention; crew status is authoritative for linked chats",
                       "scope": "linked crew and attention only; not all open or finished chats"])
}

/// The companion's finished reply for the live model: plain text, bounded context for a short spoken summary.
func companionUpdateText(_ body: String, limit: Int = 16000) -> String {
    let plain = speechLines(body).joined(separator: " ")
    let clipped = plain.count > limit ? String(plain.prefix(limit)) + "…" : plain
    return "companion_update: " + (clipped.isEmpty ? "(no text reply)" : clipped)
}

func toolError(_ code: String) -> String { jsonString(["error": code]) }
