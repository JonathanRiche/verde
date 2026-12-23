import Foundation

/*
 * Shared `@`-mention bridge to `client_core` (`mention_search`, `mention_expand`,
 * `mention_parse`) plus cross-host candidate snapshotting, trigger detection, and
 * mention target resolution across all paired hosts.
 */

// MARK: - Equatable conformances for generated CoreModels mention types

extension MentionRef: Equatable {
    static func == (lhs: MentionRef, rhs: MentionRef) -> Bool {
        lhs.kind == rhs.kind &&
            lhs.title == rhs.title &&
            lhs.companion_id == rhs.companion_id &&
            lhs.workspace_id == rhs.workspace_id &&
            lhs.thread_id == rhs.thread_id &&
            lhs.host == rhs.host
    }
}

extension MentionDraftChip: Equatable {
    static func == (lhs: MentionDraftChip, rhs: MentionDraftChip) -> Bool {
        lhs.placeholder == rhs.placeholder && lhs.ref == rhs.ref
    }
}

extension MentionRankedItem: Equatable {
    static func == (lhs: MentionRankedItem, rhs: MentionRankedItem) -> Bool {
        lhs.kind == rhs.kind &&
            lhs.title == rhs.title &&
            lhs.subtitle == rhs.subtitle &&
            lhs.score == rhs.score &&
            lhs.companion_id == rhs.companion_id &&
            lhs.workspace_id == rhs.workspace_id &&
            lhs.thread_id == rhs.thread_id &&
            lhs.host == rhs.host &&
            lhs.host_id == rhs.host_id &&
            lhs.host_label == rhs.host_label &&
            lhs.look == rhs.look &&
            lhs.online == rhs.online &&
            lhs.path == rhs.path &&
            lhs.relative_path == rhs.relative_path &&
            lhs.placeholder == rhs.placeholder &&
            lhs.token == rhs.token
    }
}

extension ParsedMention: Equatable {
    static func == (lhs: ParsedMention, rhs: ParsedMention) -> Bool {
        lhs.start == rhs.start && lhs.end == rhs.end && lhs.ref == rhs.ref
    }
}

// MARK: - Trigger detection (matches `client_core` `mentions.detectTrigger`)

private func isMentionWhitespace(_ unit: unichar) -> Bool {
    switch unit {
    case 0x20, 0x09, 0x0A, 0x0D:
        return true
    default:
        guard let scalar = UnicodeScalar(unit) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }
}

private func isMentionOpeningBoundary(_ unit: unichar) -> Bool {
    switch unit {
    case 0x28, 0x5B, 0x7B, 0x22, 0x27, 0x2C, 0x3A: // ( [ { " ' , :
        return true
    default:
        return false
    }
}

/// Detects an active `@query` token ending at `caretUTF16` (UTF-16 offset matching `UITextView`).
/// Mirrors `client_core`'s `detectTrigger`: triggers at start of text or after whitespace /
/// opening punctuation, and ignores email addresses (`user@email.com`) and formatted `@[Title](...)` tokens.
func detectMentionTrigger(_ text: String, caretUTF16: Int) -> ComposerToken? {
    let value = text as NSString
    guard caretUTF16 > 0, caretUTF16 <= value.length else { return nil }
    guard !isMentionWhitespace(value.character(at: caretUTF16 - 1)) else { return nil }

    var start = caretUTF16
    while start > 0 && !isMentionWhitespace(value.character(at: start - 1)) {
        start -= 1
    }

    var at = start
    while at < caretUTF16 && value.character(at: at) != 0x40 { // '@'
        guard isMentionOpeningBoundary(value.character(at: at)) else { return nil }
        at += 1
    }
    guard at < caretUTF16, value.character(at: at) == 0x40 else { return nil }

    if at > 0 {
        let prev = value.character(at: at - 1)
        guard isMentionWhitespace(prev) || isMentionOpeningBoundary(prev) else { return nil }
    }

    let queryStart = at + 1
    let query = value.substring(with: NSRange(location: queryStart, length: caretUTF16 - queryStart))
    if query.hasPrefix("[") { return nil }

    return ComposerToken(
        range: NSRange(location: at, length: caretUTF16 - at),
        query: query,
        marker: "@"
    )
}

// MARK: - Core utility envelopes & wrappers

private struct MentionSearchEnvelope: Encodable {
    let utility = "mention_search"
    let query: String
    let active_host_id: String?
    let active_host_runtime_id: String?
    let active_workspace_id: String?
    let active_thread_id: String?
    let show_host_labels: Bool
    let limit: Int64
    let companions: [MentionCompanionCandidate]
    let chats: [MentionChatCandidate]
    let files: [MentionFileCandidate]

    init(_ request: MentionSearchRequest) {
        query = request.query
        active_host_id = request.active_host_id
        active_host_runtime_id = request.active_host_runtime_id
        active_workspace_id = request.active_workspace_id
        active_thread_id = request.active_thread_id
        show_host_labels = request.show_host_labels
        limit = request.limit
        companions = request.companions
        chats = request.chats
        files = request.files
    }
}

private struct MentionExpandEnvelope: Encodable {
    let utility = "mention_expand"
    let draft: String
    let chips: [MentionDraftChip]
}

private struct MentionParseEnvelope: Encodable {
    let utility = "mention_parse"
    let text: String
}

enum ComposerMentions {
    private static func encodeEnvelope<T: Encodable>(_ value: T) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Runs `client_core`'s stateless `mention_search` utility via `vc_render_query`.
    static func search(_ request: MentionSearchRequest) -> [MentionRankedItem] {
        guard let selector = encodeEnvelope(MentionSearchEnvelope(request)),
              let data = try? NativeHostCore.renderQuery(selector),
              let decoded = try? JSONDecoder().decode(MentionSearchQuery.self, from: data) else {
            return []
        }
        return decoded.data?.items ?? []
    }

    /// Expands draft `@Title` placeholders + `chips` into canonical `@[Title](...)` tokens via `client_core`.
    static func expand(draft: String, chips: [MentionDraftChip]) -> String {
        guard !chips.isEmpty else { return draft }
        guard let selector = encodeEnvelope(MentionExpandEnvelope(draft: draft, chips: chips)),
              let data = try? NativeHostCore.renderQuery(selector),
              let decoded = try? JSONDecoder().decode(MentionExpandQuery.self, from: data),
              let text = decoded.data?.text else {
            return draft
        }
        return text
    }

    /// Parses canonical `@[Title](companion:...)` / `@[Title](chat:...)` mentions in `text` via `client_core`.
    static func parse(_ text: String) -> [ParsedMention] {
        guard text.contains("@[") else { return [] }
        guard let selector = encodeEnvelope(MentionParseEnvelope(text: text)),
              let data = try? NativeHostCore.renderQuery(selector),
              let decoded = try? JSONDecoder().decode(MentionParseQuery.self, from: data) else {
            return []
        }
        return decoded.data?.mentions ?? []
    }

    /// Removes canonical `@[Title](...)` spans from `text` so legacy plain `@Name` matching never
    /// fires for picker-inserted or canonical mention tokens.
    static func stripCanonicalMentions(from text: String) -> String {
        let parsed = parse(text)
        guard !parsed.isEmpty else { return text }
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var cursor = 0
        for mention in parsed.sorted(by: { $0.start < $1.start }) {
            let start = max(cursor, min(Int(mention.start), bytes.count))
            let end = max(start, min(Int(mention.end), bytes.count))
            if start > cursor {
                out.append(contentsOf: bytes[cursor..<start])
            }
            cursor = end
        }
        if cursor < bytes.count {
            out.append(contentsOf: bytes[cursor..<bytes.count])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Builds a `MentionRef` from a ranked companion or chat item (returns `nil` for files).
    static func ref(from item: MentionRankedItem) -> MentionRef? {
        switch item.kind {
        case .companion:
            let workspaceID = (item.workspace_id?.isEmpty == false ? item.workspace_id! : companionsWorkspaceID)
            return MentionRef(
                kind: .companion,
                title: item.title,
                companion_id: item.companion_id,
                workspace_id: workspaceID,
                thread_id: item.thread_id ?? "",
                host: item.host
            )
        case .chat:
            guard let workspaceID = item.workspace_id, !workspaceID.isEmpty,
                  let threadID = item.thread_id, !threadID.isEmpty else { return nil }
            return MentionRef(
                kind: .chat,
                title: item.title,
                companion_id: nil,
                workspace_id: workspaceID,
                thread_id: threadID,
                host: item.host
            )
        case .file:
            return nil
        }
    }

    static func iconName(for kind: MentionKind) -> String {
        switch kind {
        case .companion: return "sparkles"
        case .chat: return "bubble.left.and.bubble.right"
        case .file: return "doc.text"
        }
    }

    static func iconName(for kind: MentionRefKind) -> String {
        switch kind {
        case .companion: return "sparkles"
        case .chat: return "bubble.left.and.bubble.right"
        }
    }

    /// Builds a cross-host `MentionSearchRequest` spanning ALL paired hosts' companions and chats
    /// plus the active chat's workspace files.
    @MainActor
    static func buildRequest(
        query: String,
        browse: BrowseModel,
        workspaceID: String?,
        threadID: String?,
        files: [ChatMention],
        roster: UnifiedCompanionRoster?,
        fallbackCompanions: [CompanionRow] = [],
        limit: Int64 = 16
    ) -> MentionSearchRequest {
        let activeHostID = browse.hostID
        let activeRuntimeID = activeHostID.flatMap { browse.hosts.row($0)?.view?.runtime_id }

        let dedupedHosts = deduplicatedPairedHosts(browse.hosts.rows, activeHostID: activeHostID)
        let companions = collectCompanions(
            browse: browse,
            hosts: dedupedHosts,
            roster: roster,
            fallbackCompanions: fallbackCompanions
        )
        let chats = collectChats(browse: browse, hosts: dedupedHosts)
        let fileCandidates = files.map { item in
            MentionFileCandidate(
                path: item.path,
                relative_path: item.path,
                file_name: item.label.isEmpty ? (item.path as NSString).lastPathComponent : item.label,
                score: 0
            )
        }

        let showHostLabels = dedupedHosts.count > 1 || (roster?.multiHost == true)
        return MentionSearchRequest(
            query: query,
            active_host_id: activeHostID,
            active_host_runtime_id: activeRuntimeID,
            active_workspace_id: workspaceID,
            active_thread_id: threadID,
            show_host_labels: showHostLabels,
            limit: limit,
            companions: companions,
            chats: chats,
            files: fileCandidates
        )
    }

    @MainActor
    static func search(
        query: String,
        browse: BrowseModel,
        workspaceID: String?,
        threadID: String?,
        files: [ChatMention],
        roster: UnifiedCompanionRoster?,
        fallbackCompanions: [CompanionRow] = [],
        limit: Int64 = 16
    ) -> [MentionRankedItem] {
        let request = buildRequest(
            query: query,
            browse: browse,
            workspaceID: workspaceID,
            threadID: threadID,
            files: files,
            roster: roster,
            fallbackCompanions: fallbackCompanions,
            limit: limit
        )
        return search(request)
    }

    // MARK: - Candidate collection helpers

    private static func canonicalHostKey(_ row: HostRow) -> String {
        if let rt = row.view?.runtime_id?.trimmingCharacters(in: .whitespacesAndNewlines), !rt.isEmpty {
            return rt
        }
        return row.saved.id
    }

    private static func hostPriority(_ row: HostRow, activeHostID: String?) -> Int {
        var score = 0
        if row.saved.id == activeHostID { score += 4 }
        if row.view?.phase == "ready" && !row.fatal { score += 2 }
        if row.view?.auth_state == "paired" { score += 1 }
        return score
    }

    private static func deduplicatedPairedHosts(_ rows: [HostRow], activeHostID: String?) -> [HostRow] {
        var chosen: [String: HostRow] = [:]
        var order: [String] = []
        for row in rows {
            if isCompanionHostRevoked(row.view) { continue }
            let key = canonicalHostKey(row)
            if let existing = chosen[key] {
                if hostPriority(row, activeHostID: activeHostID) > hostPriority(existing, activeHostID: activeHostID) {
                    chosen[key] = row
                }
            } else {
                order.append(key)
                chosen[key] = row
            }
        }
        return order.compactMap { chosen[$0] }
    }

    @MainActor
    private static func collectCompanions(
        browse: BrowseModel,
        hosts: [HostRow],
        roster: UnifiedCompanionRoster?,
        fallbackCompanions: [CompanionRow]
    ) -> [MentionCompanionCandidate] {
        var out: [MentionCompanionCandidate] = []
        var seen = Set<String>()

        func appendCandidate(
            hostID: String,
            runtimeID: String?,
            hostLabel: String,
            row: CompanionRow,
            online: Bool,
            workspaces: [Workspace]
        ) {
            let hostKey = (runtimeID?.isEmpty == false ? runtimeID! : hostID)
            let dedupeKey = "\(hostKey)::\(row.id)"
            guard seen.insert(dedupeKey).inserted else { return }
            let workspaceID = row.workspace_id.isEmpty ? companionsWorkspaceID : row.workspace_id
            let threadActivity = companionThreadActivityMs(threadID: row.thread_id, workspaces: workspaces)
            let lastActive = max(row.updated_at_ms, threadActivity)
            out.append(MentionCompanionCandidate(
                id: row.id,
                title: row.name,
                workspace_id: workspaceID,
                thread_id: row.thread_id,
                host_id: hostID,
                host_runtime_id: runtimeID,
                host_label: hostLabel,
                look: row.lookRaw,
                last_active_ms: lastActive,
                online: online
            ))
        }

        if let roster, !roster.entries.isEmpty {
            for entry in roster.entries {
                let hostRow = browse.hosts.row(entry.hostID)
                let runtimeID = hostRow?.view?.runtime_id
                appendCandidate(
                    hostID: entry.hostID,
                    runtimeID: runtimeID,
                    hostLabel: entry.hostLabel,
                    row: entry.row,
                    online: entry.available,
                    workspaces: entry.workspaces
                )
            }
        }

        // Also scan every paired host's store snapshot (covers tests and screens before unified roster is supplied).
        for row in hosts {
            let session = browse.hosts.session(row.saved.id)
            let workspaces = browse.pinned(row.saved.id).state.workspaces?.items ?? session?.store.workspaces?.data?.items ?? []
            let online = row.view?.phase == "ready" && !row.fatal && (browse.hosts.networkState?.available ?? true)
            if let snapshot = decodeCompanionView(session?.store.snapshots["companion"]) {
                for companion in snapshot.list.companions {
                    appendCandidate(
                        hostID: row.saved.id,
                        runtimeID: row.view?.runtime_id,
                        hostLabel: row.saved.label,
                        row: companion,
                        online: online,
                        workspaces: workspaces
                    )
                }
            }
        }

        if !fallbackCompanions.isEmpty, let activeHostID = browse.hosts.active {
            let hostRow = browse.hosts.row(activeHostID)
            let workspaces = browse.pinned(activeHostID).state.workspaces?.items ?? []
            let online = hostRow?.view?.phase == "ready" && hostRow?.fatal != true
            for companion in fallbackCompanions {
                appendCandidate(
                    hostID: activeHostID,
                    runtimeID: hostRow?.view?.runtime_id,
                    hostLabel: hostRow?.saved.label ?? "",
                    row: companion,
                    online: online,
                    workspaces: workspaces
                )
            }
        }

        return out
    }

    private static func companionThreadActivityMs(threadID: String, workspaces: [Workspace]) -> Int64 {
        guard !threadID.isEmpty else { return 0 }
        for workspace in workspaces {
            if let thread = workspace.threads.first(where: { $0.thread_id == threadID }) {
                return thread.last_activity_at_ms ?? 0
            }
        }
        return 0
    }

    @MainActor
    private static func collectChats(browse: BrowseModel, hosts: [HostRow]) -> [MentionChatCandidate] {
        var out: [MentionChatCandidate] = []
        for row in hosts {
            let pinned = browse.pinned(row.saved.id)
            let workspaces = pinned.state.workspaces?.items ?? browse.hosts.session(row.saved.id)?.store.workspaces?.data?.items ?? []
            for workspace in workspaces {
                if workspace.workspace_id == companionsWorkspaceID { continue }
                for thread in workspace.threads {
                    let wsID = thread.workspace_id.isEmpty ? workspace.workspace_id : thread.workspace_id
                    out.append(MentionChatCandidate(
                        workspace_id: wsID,
                        workspace_label: workspace.label,
                        thread_id: thread.thread_id,
                        title: thread.title,
                        host_id: row.saved.id,
                        host_runtime_id: row.view?.runtime_id,
                        host_label: row.saved.label,
                        last_active_ms: thread.last_activity_at_ms ?? 0,
                        archived: thread.archived,
                        committed: thread.committed
                    ))
                }
            }
        }
        return out
    }
}

// MARK: - Mention target resolution (tap navigation)

struct MentionHostTarget: Equatable {
    let hostID: String
    let runtimeID: String?
    let label: String
}

/// Resolves a mention's target `hostID` across paired hosts:
/// - Empty / `nil` `mentionHost` -> `currentHostID`.
/// - Otherwise matches by exact `runtimeID`, exact `hostID`, case-insensitive `label`, or case-insensitive `hostID`.
func resolveMentionHost(_ mentionHost: String?, currentHostID: String?, hosts: [MentionHostTarget]) -> String? {
    let trimmed = mentionHost?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if trimmed.isEmpty { return currentHostID }
    if let match = hosts.first(where: { $0.runtimeID == trimmed }) { return match.hostID }
    if let match = hosts.first(where: { $0.hostID == trimmed }) { return match.hostID }
    if let match = hosts.first(where: { $0.label.caseInsensitiveCompare(trimmed) == .orderedSame }) { return match.hostID }
    if let match = hosts.first(where: { $0.hostID.caseInsensitiveCompare(trimmed) == .orderedSame }) { return match.hostID }
    return nil
}

@MainActor
func resolveMentionTargetHost(_ mention: MentionRef, browse: BrowseModel, routeHost: String?) -> String? {
    let targets = browse.hosts.rows.map { row in
        MentionHostTarget(hostID: row.saved.id, runtimeID: row.view?.runtime_id, label: row.saved.label)
    }
    return resolveMentionHost(mention.host, currentHostID: routeHost ?? browse.hostID, hosts: targets)
}

@MainActor
func resolveMentionCompanionID(
    _ mention: MentionRef,
    targetHost: String,
    browse: BrowseModel,
    roster: UnifiedCompanionRoster?
) -> String? {
    let workspace = mention.workspace_id.isEmpty ? nil : mention.workspace_id
    let snapshot = decodeCompanionView(browse.hosts.session(targetHost)?.store.snapshots["companion"])
    if let cid = mention.companion_id, !cid.isEmpty {
        if let found = roster?.find(hostID: targetHost, companionID: cid) {
            return found.row.id
        }
        if let found = snapshot?.list.companions.first(where: { $0.id == cid }) {
            return found.id
        }
    }
    if !mention.thread_id.isEmpty {
        if let found = roster?.findByThread(hostID: targetHost, workspaceID: workspace, threadID: mention.thread_id) {
            return found.row.id
        }
        if let found = snapshot?.list.companions.first(where: { $0.thread_id == mention.thread_id }) {
            return found.id
        }
    }
    if let cid = mention.companion_id, !cid.isEmpty {
        return cid
    }
    return nil
}

/// The other machine a mention points to, or nil for the current host: its explicit host (paired or
/// not), else the one a companion's crew list names for that chat.
@MainActor
private func mentionLinkHost(_ ref: MentionRef, targetHost: String?, currentHost: String, browse: BrowseModel) -> CompanionLinkHost? {
    let known = ref.kind == .chat
        ? linkedChats(browse, hostID: currentHost).host(workspace: ref.workspace_id, thread: ref.thread_id) : nil
    let explicit = ref.host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if explicit.isEmpty { return known }
    if targetHost == currentHost { return nil }
    let paired = targetHost.map { canonicalHostID(browse, $0) }
    return CompanionLinkHost(runtime_id: paired ?? explicit, label: known?.label ?? "")
}

/// Routes a tapped `verde-mention:` target across all paired hosts (companion or agent chat).
@MainActor
func openMentionNavigation(
    _ ref: MentionRef,
    browse: BrowseModel,
    routeHost: String?,
    roster: UnifiedCompanionRoster?,
    openCompanionDirect: ((_ hostID: String, _ companionID: String) -> Void)?,
    openHostRoute: ((HostRoute) -> Void)?,
    openLinkedChat: OpenLinkedChat? = nil,
    openRoute: (BrowseRoute) -> Void
) {
    let resolvedHost = resolveMentionTargetHost(ref, browse: browse, routeHost: routeHost)
    // A chat on another machine, and any mention of a host that isn't paired, opens (or says why not)
    // like a crew chat does.
    if ref.kind == .chat || resolvedHost == nil, let openLinkedChat, let currentHost = routeHost ?? browse.hostID,
       let link = mentionLinkHost(ref, targetHost: resolvedHost, currentHost: currentHost, browse: browse) {
        guard ref.kind != .chat || (!ref.workspace_id.isEmpty && !ref.thread_id.isEmpty) else { return }
        openLinkedChat(link, currentHost, .thread(workspace: ref.workspace_id, thread: ref.thread_id))
        return
    }
    guard let targetHost = resolvedHost else { return }
    func openChat(workspaceID: String, threadID: String) {
        let route = HostRoute(host: targetHost, route: .thread(workspace: workspaceID, thread: threadID))
        if let openHostRoute {
            openHostRoute(route)
        } else if targetHost == (routeHost ?? browse.hostID) {
            openRoute(.thread(workspace: workspaceID, thread: threadID))
        }
    }
    switch ref.kind {
    case .companion:
        if let companionID = resolveMentionCompanionID(ref, targetHost: targetHost, browse: browse, roster: roster),
           let openCompanionDirect {
            openCompanionDirect(targetHost, companionID)
        } else if !ref.thread_id.isEmpty {
            let ws = ref.workspace_id.isEmpty ? companionsWorkspaceID : ref.workspace_id
            openChat(workspaceID: ws, threadID: ref.thread_id)
        }
    case .chat:
        guard !ref.workspace_id.isEmpty, !ref.thread_id.isEmpty else { return }
        openChat(workspaceID: ref.workspace_id, threadID: ref.thread_id)
    }
}
