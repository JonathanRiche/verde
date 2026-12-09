import Foundation

/// One authorized `(host, workspace)` candidate whose shared root contains an absolute file path.
struct FileCitationTarget: Identifiable, Equatable {
    let hostID: String
    let hostLabel: String
    let workspaceID: String
    let workspaceLabel: String?
    let matchedRoot: String
    let offline: Bool
    var id: String { "\(hostID):\(workspaceID)" }
}

/// Resolution of a tapped `FileCitation` across paired hosts without widening access boundaries.
enum FileCitationResolution: Equatable {
    /// Route directly to a single authorized host and workspace (or fall back to origin).
    case direct(hostID: String?, workspaceID: String, hostLabel: String?)
    /// Multiple authorized paired hosts share a matching root for this absolute path; ask the user.
    case ambiguous(citation: FileCitation, candidates: [FileCitationTarget])

    static func == (lhs: FileCitationResolution, rhs: FileCitationResolution) -> Bool {
        switch (lhs, rhs) {
        case (.direct(let lh, let lw, let ll), .direct(let rh, let rw, let rl)):
            return lh == rh && lw == rw && ll == rl
        case (.ambiguous(let lc, let lcand), .ambiguous(let rc, let rcand)):
            return lc.path == rc.path && lc.line == rc.line && lc.end_line == rc.end_line && lcand == rcand
        default:
            return false
        }
    }
}

/// Sheet/dialog payload for an ambiguous cross-host file citation.
struct AmbiguousFileChoice: Identifiable {
    let id = UUID()
    let citation: FileCitation
    let candidates: [FileCitationTarget]
}

/// Resolves an absolute host file `absPath` to its `(workspaceID, root, relativePath)` editable
/// target on the owning host so citations, patches, and nested markdown links reuse the same
/// `workspace.files.read` / `workspace.files.write` editor pipeline as the Files tab.
///
/// Matches strictly beneath a workspace's `path` (`root = "home"`) or loaded `explorerRoots`
/// (`verde.toml` folders), preferring the longest matching root (breaking ties in favor of
/// `preferredWorkspaceID`). Returns nil when the file lies outside known editable roots.
func resolveWorkspaceFileTarget(
    absPath: String?,
    preferredWorkspaceID: String,
    workspaces: [Workspace],
    explorerRoots: [ExplorerRoot] = []
) -> FileEditTarget? {
    guard let absPath, let normPath = normalizeAbsolutePath(absPath) else { return nil }
    var bestLen = -1
    var bestPreferred = false
    var best: FileEditTarget?

    func consider(workspaceID: String, rootID: String, rootPath: String) {
        guard let normRoot = normalizeAbsolutePath(rootPath),
              pathWithinRoot(normPath, root: normRoot),
              normPath != normRoot else { return }
        let prefix = normRoot == "/" ? "/" : normRoot + "/"
        guard normPath.hasPrefix(prefix) else { return }
        let rel = String(normPath.dropFirst(prefix.count))
        guard !rel.isEmpty else { return }
        let preferred = workspaceID == preferredWorkspaceID
        if normRoot.count > bestLen || (normRoot.count == bestLen && preferred && !bestPreferred) {
            bestLen = normRoot.count
            bestPreferred = preferred
            best = FileEditTarget(workspaceID: workspaceID, root: rootID, path: rel)
        }
    }

    if !preferredWorkspaceID.isEmpty {
        for root in explorerRoots {
            consider(workspaceID: preferredWorkspaceID, rootID: root.id, rootPath: root.path)
        }
    }
    for ws in workspaces {
        consider(workspaceID: ws.workspace_id, rootID: homeRoot, rootPath: ws.path)
    }
    return best
}

/// Resolves `absPath` to an authoritative `(workspaceID, root, relativePath)` target, lazily
/// querying `workspace.files.list` (roots only) when `absPath` lies outside workspace home roots
/// and the Files tab has not been visited yet. Root IDs come strictly from the host's root listing.
func resolveWorkspaceEditTarget(
    host: CoreHost,
    absPath: String?,
    preferredWorkspaceID: String,
    workspaces: [Workspace],
    knownRoots: [ExplorerRoot] = [],
    loadRoots: ((CoreHost, String) async throws -> [ExplorerRoot])? = nil
) async -> FileEditTarget? {
    if let direct = resolveWorkspaceFileTarget(
        absPath: absPath,
        preferredWorkspaceID: preferredWorkspaceID,
        workspaces: workspaces,
        explorerRoots: knownRoots
    ) {
        return direct
    }
    guard let absPath, let normPath = normalizeAbsolutePath(absPath) else { return nil }
    var candidates: [String] = []
    func appendCandidate(_ id: String) {
        guard !id.isEmpty, id != companionsWorkspaceID, !candidates.contains(id) else { return }
        candidates.append(id)
    }
    appendCandidate(preferredWorkspaceID)
    for ws in workspaces {
        let matchesBinding = ws.repositories.contains { repo in
            repo.bindings.contains { $0.availability == "available" && pathWithinRoot(normPath, root: $0.root_path) }
        }
        if matchesBinding { appendCandidate(ws.workspace_id) }
    }
    for ws in workspaces {
        appendCandidate(ws.workspace_id)
    }
    for wsID in candidates {
        let roots: [ExplorerRoot]
        if let loadRoots {
            roots = (try? await loadRoots(host, wsID)) ?? []
        } else {
            roots = (try? await host.loadWorkspaceRoots(workspaceID: wsID)) ?? []
        }
        guard !roots.isEmpty else { continue }
        if let matched = resolveWorkspaceFileTarget(
            absPath: normPath,
            preferredWorkspaceID: wsID,
            workspaces: [],
            explorerRoots: roots
        ) {
            return matched
        }
    }
    return nil
}

/// Lexical path-boundary check mirroring gateway `served_files.pathWithinRoot` and desktop `locate`:
/// `/w/mirage` contains `/w/mirage` and `/w/mirage/a`, never `/w/mirage-other/a`.
func pathWithinRoot(_ absPath: String, root: String) -> Bool {
    guard let normPath = normalizeAbsolutePath(absPath),
          let normRoot = normalizeAbsolutePath(root) else { return false }
    if normRoot == "/" { return normPath.hasPrefix("/") }
    if normPath == normRoot { return true }
    return normPath.hasPrefix(normRoot + "/")
}

private func normalizeAbsolutePath(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("/"),
          !trimmed.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return nil }
    let segments = trimmed.split(separator: "/", omittingEmptySubsequences: true)
    if segments.contains(where: { $0 == ".." || $0 == "." }) { return nil }
    return segments.isEmpty ? "/" : "/" + segments.joined(separator: "/")
}

/// A paired host is eligible for cross-host file citation routing only while paired and not missing
/// `repository:read` in its reported scopes. Server-side gateway authorization remains authoritative.
func isEligibleFileHost(_ slice: DeviceSlice) -> Bool {
    guard let view = slice.state.host, view.auth_state == "paired" else { return false }
    if !view.scopes.isEmpty && !view.scopes.contains("repository:read") { return false }
    return true
}

/// All valid absolute roots that `slice`'s gateway serves for `workspace`, mirroring
/// `served_files.collectRootsFromResponse` (`workspace.path` plus serving-runtime available bindings).
private func workspaceServedRoots(_ workspace: Workspace, runtimeID: String?) -> [String] {
    var roots: [String] = []
    if let root = normalizeAbsolutePath(workspace.path) { roots.append(root) }
    if let runtimeID, !runtimeID.isEmpty {
        for repo in workspace.repositories {
            for binding in repo.bindings where binding.availability == "available" && binding.runtime_id == runtimeID {
                if let root = normalizeAbsolutePath(binding.root_path) { roots.append(root) }
            }
        }
    }
    return roots
}

/// Resolves a tapped `citation` from `(originHostID, originWorkspaceID)` across authorized paired
/// devices (exact parity with Android `resolveFileCitation`):
/// - Relative or malformed (`..`/control-char) paths stay strictly on `(originHostID, originWorkspaceID)`.
/// - Absolute paths are matched against each eligible paired host's served workspace & repository
///   roots using longest-prefix path-boundary matching.
/// - A single matching host opens directly on that host/workspace (fixing e.g. Moss on Lightning
///   linking files inside `mirage` on SLS) without switching the active chat host.
/// - Multiple matching hosts stay direct when the path belongs to the originating non-companion
///   workspace on `originHostID`; otherwise returns `.ambiguous` so the user picks the machine.
/// - Zero matches fall back to `(originHostID, originWorkspaceID)` so archived workspaces on the
///   origin host still work and out-of-workspace paths still hit the origin gateway's `No access`.
func resolveFileCitation(
    _ citation: FileCitation,
    originHostID: String?,
    originWorkspaceID: String,
    slices: [DeviceSlice]
) -> FileCitationResolution {
    guard let normalized = normalizeAbsolutePath(citation.path) else {
        return .direct(hostID: originHostID, workspaceID: originWorkspaceID, hostLabel: nil)
    }

    var matches: [(Int, FileCitationTarget)] = []
    for (index, slice) in slices.enumerated() {
        guard isEligibleFileHost(slice), let workspaces = slice.state.workspaces?.items, !workspaces.isEmpty else { continue }
        let runtimeID = slice.state.host?.runtime_id
        var best: FileCitationTarget?
        for ws in workspaces {
            for root in workspaceServedRoots(ws, runtimeID: runtimeID) {
                guard pathWithinRoot(normalized, root: root) else { continue }
                let better = best == nil ||
                    root.count > best!.matchedRoot.count ||
                    (root.count == best!.matchedRoot.count && slice.id == originHostID && ws.workspace_id == originWorkspaceID)
                if better {
                    let trimmedLabel = ws.label.trimmingCharacters(in: .whitespacesAndNewlines)
                    best = FileCitationTarget(
                        hostID: slice.id,
                        hostLabel: slice.label,
                        workspaceID: ws.workspace_id,
                        workspaceLabel: trimmedLabel.isEmpty ? nil : trimmedLabel,
                        matchedRoot: root,
                        offline: slice.state.host?.phase != "ready"
                    )
                }
            }
        }
        if let best { matches.append((index, best)) }
    }

    if matches.isEmpty {
        return .direct(hostID: originHostID, workspaceID: originWorkspaceID, hostLabel: nil)
    }
    if matches.count == 1 {
        let target = matches[0].1
        return .direct(
            hostID: target.hostID,
            workspaceID: target.workspaceID,
            hostLabel: target.hostID != originHostID ? target.hostLabel : nil
        )
    }

    if let originHostID, !originWorkspaceID.isEmpty, originWorkspaceID != companionsWorkspaceID,
       let originMatch = matches.first(where: { $0.1.hostID == originHostID && $0.1.workspaceID == originWorkspaceID })?.1 {
        return .direct(hostID: originMatch.hostID, workspaceID: originMatch.workspaceID, hostLabel: nil)
    }

    let ordered = matches.sorted { lhs, rhs in
        let lOrigin = lhs.1.hostID == originHostID
        let rOrigin = rhs.1.hostID == originHostID
        if lOrigin != rOrigin { return lOrigin }
        if lhs.1.offline != rhs.1.offline { return !lhs.1.offline }
        if lhs.1.matchedRoot.count != rhs.1.matchedRoot.count { return lhs.1.matchedRoot.count > rhs.1.matchedRoot.count }
        return lhs.0 < rhs.0
    }.map(\.1)
    return .ambiguous(citation: citation, candidates: ordered)
}
