package dev.verdeai.app

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import dev.verdeai.core.ExplorerRoot
import dev.verdeai.core.FileCitation
import dev.verdeai.core.Workspace

/** Root-relative target inside a workspace for `workspace.files.read` / `workspace.files.write`. */
internal data class WorkspaceFileTarget(
    val workspaceId: String,
    val root: String,
    val path: String,
)

/**
 * Resolves an absolute host file [absPath] to its `(workspaceId, root, relativePath)` editable
 * target on the owning host so citations, patches, and nested markdown links reuse the same
 * `workspace.files.read` / `workspace.files.write` editor pipeline as the Files tab.
 *
 * Matches strictly beneath a workspace's `path` (`root = "home"`) or loaded [explorerRoots]
 * (`verde.toml` folders), preferring the longest matching root (breaking ties in favor of
 * [preferredWorkspaceId]). Returns null when the file lies outside known editable roots.
 */
internal fun resolveWorkspaceFileTarget(
    absPath: String?,
    preferredWorkspaceId: String,
    workspaces: List<Workspace>,
    explorerRoots: List<ExplorerRoot> = emptyList(),
): WorkspaceFileTarget? {
    val normPath = absPath?.let(::normalizeAbsolutePath) ?: return null
    var bestLen = -1
    var bestPreferred = false
    var best: WorkspaceFileTarget? = null

    fun consider(wsId: String, rootId: String, rootPath: String) {
        val normRoot = normalizeAbsolutePath(rootPath) ?: return
        if (!pathWithinRoot(normPath, normRoot) || normPath == normRoot) return
        val rel = if (normRoot == "/") normPath.removePrefix("/") else normPath.removePrefix("$normRoot/")
        if (rel.isEmpty()) return
        val preferred = wsId == preferredWorkspaceId
        if (normRoot.length > bestLen || (normRoot.length == bestLen && preferred && !bestPreferred)) {
            bestLen = normRoot.length
            bestPreferred = preferred
            best = WorkspaceFileTarget(wsId, rootId, rel)
        }
    }

    if (preferredWorkspaceId.isNotEmpty()) {
        for (root in explorerRoots) {
            consider(preferredWorkspaceId, root.id, root.path)
        }
    }
    for (ws in workspaces) {
        consider(ws.workspace_id, HOME_ROOT, ws.path)
    }
    return best
}

/**
 * Resolves [absPath] to an authoritative `(workspaceId, root, relativePath)` target, lazily
 * querying `workspace.files.list` (roots only) when [absPath] lies outside workspace home roots
 * and the Files tab has not been visited yet. Preserves server-side root authorization: root IDs
 * come strictly from the host's own root listing.
 */
internal suspend fun resolveWorkspaceEditTarget(
    host: dev.verdeai.core.CoreHost,
    absPath: String?,
    preferredWorkspaceId: String,
    workspaces: List<Workspace>,
    knownRoots: List<ExplorerRoot> = emptyList(),
    loadRoots: suspend (dev.verdeai.core.CoreHost, String) -> List<ExplorerRoot> = ::loadWorkspaceRoots,
): WorkspaceFileTarget? {
    resolveWorkspaceFileTarget(absPath, preferredWorkspaceId, workspaces, knownRoots)?.let { return it }
    val normPath = absPath?.let(::normalizeAbsolutePath) ?: return null
    val candidates = LinkedHashSet<String>()
    if (preferredWorkspaceId.isNotEmpty() && preferredWorkspaceId != COMPANIONS_WORKSPACE_ID) {
        candidates += preferredWorkspaceId
    }
    // Check workspaces whose repository bindings advertise a matching root first, then remaining workspaces.
    for (ws in workspaces) {
        val matchesBinding = ws.repositories.any { repo ->
            repo.bindings.any { it.availability == "available" && pathWithinRoot(normPath, it.root_path) }
        }
        if (matchesBinding) candidates += ws.workspace_id
    }
    for (ws in workspaces) {
        if (ws.workspace_id.isNotEmpty() && ws.workspace_id != COMPANIONS_WORKSPACE_ID) {
            candidates += ws.workspace_id
        }
    }
    for (wsId in candidates) {
        val roots = loadRoots(host, wsId)
        if (roots.isEmpty()) continue
        resolveWorkspaceFileTarget(normPath, wsId, emptyList(), roots)?.let { return it }
    }
    return null
}

/** One authorized `(host, workspace)` candidate whose shared root contains an absolute file path. */
internal data class FileCitationTarget(
    val hostId: String,
    val hostLabel: String,
    val workspaceId: String,
    val workspaceLabel: String?,
    val matchedRoot: String,
    val offline: Boolean = false,
)

/** Resolution of a tapped [FileCitation] across paired hosts without widening access boundaries. */
internal sealed interface FileCitationResolution {
    /** Route directly to a single authorized host and workspace (or fall back to origin). */
    data class Direct(
        val hostId: String?,
        val workspaceId: String,
        val hostLabel: String? = null,
    ) : FileCitationResolution

    /** Multiple authorized paired hosts share a matching root for this absolute path; ask the user. */
    data class Ambiguous(
        val citation: FileCitation,
        val candidates: List<FileCitationTarget>,
    ) : FileCitationResolution
}

/**
 * Lexical path-boundary check mirroring gateway `served_files.pathWithinRoot` and desktop `locate`:
 * `/w/mirage` contains `/w/mirage` and `/w/mirage/a`, never `/w/mirage-other/a`.
 */
internal fun pathWithinRoot(absPath: String, rootPath: String): Boolean {
    val normPath = normalizeAbsolutePath(absPath) ?: return false
    val normRoot = normalizeAbsolutePath(rootPath) ?: return false
    if (normRoot == "/") return normPath.startsWith("/")
    return normPath == normRoot || (normPath.startsWith(normRoot) && normPath.length > normRoot.length && normPath[normRoot.length] == '/')
}

private fun normalizeAbsolutePath(raw: String): String? {
    val trimmed = raw.trim()
    if (!trimmed.startsWith("/")) return null
    if (trimmed.any { it.code < 32 || it.code == 127 }) return null
    val segments = trimmed.split('/').filter { it.isNotEmpty() }
    if (segments.any { it == ".." || it == "." }) return null
    return if (segments.isEmpty()) "/" else "/" + segments.joinToString("/")
}

/**
 * A paired host is eligible for cross-host file citation routing only while paired and not missing
 * `repository:read` in its reported scopes. Server-side gateway authorization remains authoritative.
 */
internal fun isEligibleFileHost(device: DeviceProjection): Boolean {
    val view = device.row?.view ?: return false
    if (view.auth_state != "paired") return false
    if (view.scopes.isNotEmpty() && "repository:read" !in view.scopes) return false
    return true
}

/**
 * All valid absolute roots that [device]'s gateway serves for [workspace], mirroring
 * `served_files.collectRootsFromResponse` (`workspace.path` plus serving-runtime available bindings).
 */
private fun workspaceServedRoots(workspace: Workspace, runtimeId: String?): List<String> {
    val roots = ArrayList<String>(1 + workspace.repositories.size)
    normalizeAbsolutePath(workspace.path)?.let { roots += it }
    if (!runtimeId.isNullOrEmpty()) {
        for (repo in workspace.repositories) {
            for (binding in repo.bindings) {
                if (binding.availability == "available" && binding.runtime_id == runtimeId) {
                    normalizeAbsolutePath(binding.root_path)?.let { roots += it }
                }
            }
        }
    }
    return roots
}

/**
 * Resolves a tapped [citation] from `(originHostId, originWorkspaceId)` across authorized paired
 * devices:
 * - Relative or malformed (`..`/control-char) paths stay strictly on `(originHostId, originWorkspaceId)`.
 * - Absolute paths are matched against each eligible paired host's served workspace & repository
 *   roots using longest-prefix path-boundary matching.
 * - A single matching host opens directly on that host/workspace (fixing e.g. Moss on Lightning
 *   linking files inside `mirage` on SLS) without switching the active chat host.
 * - Multiple matching hosts stay direct when the path belongs to the originating non-companion
 *   workspace on `originHostId`; otherwise returns [FileCitationResolution.Ambiguous] so the user
 *   picks the intended machine explicitly.
 * - Zero matches fall back to `(originHostId, originWorkspaceId)` so archived workspaces on the
 *   origin host still work and out-of-workspace paths still hit the origin gateway's `No access`.
 */
internal fun resolveFileCitation(
    citation: FileCitation,
    originHostId: String?,
    originWorkspaceId: String,
    devices: List<DeviceProjection>,
): FileCitationResolution {
    val normalized = normalizeAbsolutePath(citation.path)
        ?: return FileCitationResolution.Direct(originHostId, originWorkspaceId)

    val matches = ArrayList<Pair<Int, FileCitationTarget>>()
    devices.forEachIndexed { index, device ->
        if (!isEligibleFileHost(device)) return@forEachIndexed
        val workspaces = device.workspaces?.items.orEmpty()
        if (workspaces.isEmpty()) return@forEachIndexed
        val runtimeId = device.row?.view?.runtime_id
        var best: FileCitationTarget? = null
        for (ws in workspaces) {
            for (root in workspaceServedRoots(ws, runtimeId)) {
                if (!pathWithinRoot(normalized, root)) continue
                val current = best
                val better = current == null ||
                    root.length > current.matchedRoot.length ||
                    (root.length == current.matchedRoot.length && device.hostId == originHostId && ws.workspace_id == originWorkspaceId)
                if (better) {
                    best = FileCitationTarget(
                        hostId = device.hostId,
                        hostLabel = device.label,
                        workspaceId = ws.workspace_id,
                        workspaceLabel = ws.label.ifBlank { null },
                        matchedRoot = root,
                        offline = device.row?.view?.phase != "ready",
                    )
                }
            }
        }
        if (best != null) matches += index to best
    }

    if (matches.isEmpty()) {
        return FileCitationResolution.Direct(originHostId, originWorkspaceId)
    }
    if (matches.size == 1) {
        val target = matches[0].second
        return FileCitationResolution.Direct(
            hostId = target.hostId,
            workspaceId = target.workspaceId,
            hostLabel = target.hostLabel.takeIf { target.hostId != originHostId },
        )
    }

    // In a regular project chat, a path inside that chat's own workspace on the originating host
    // is unambiguous even if another paired machine uses the same local path.
    if (originHostId != null && originWorkspaceId.isNotEmpty() && originWorkspaceId != COMPANIONS_WORKSPACE_ID) {
        val originMatch = matches.firstOrNull { (_, t) -> t.hostId == originHostId && t.workspaceId == originWorkspaceId }?.second
        if (originMatch != null) {
            return FileCitationResolution.Direct(originMatch.hostId, originMatch.workspaceId)
        }
    }

    val ordered = matches.sortedWith(
        compareByDescending<Pair<Int, FileCitationTarget>> { it.second.hostId == originHostId }
            .thenBy { it.second.offline }
            .thenByDescending { it.second.matchedRoot.length }
            .thenBy { it.first },
    ).map { it.second }
    return FileCitationResolution.Ambiguous(citation, ordered)
}

internal const val AMBIGUOUS_FILE_HOST_DIALOG_TAG = "ambiguous-file-host-dialog"

/** Host chooser shown when an absolute cited path matches shared workspaces on multiple paired hosts. */
@Composable
internal fun AmbiguousFileHostDialog(
    citation: FileCitation,
    candidates: List<FileCitationTarget>,
    onPick: (FileCitationTarget) -> Unit,
    onDismiss: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        modifier = Modifier.testTag(AMBIGUOUS_FILE_HOST_DIALOG_TAG),
        title = { LiveOverModal(); Text("Choose device for ${basename(citation.path)}") },
        text = {
            Column {
                candidates.forEach { target ->
                    val detail = listOfNotNull(
                        target.workspaceLabel,
                        if (target.offline) "Offline" else null,
                    ).joinToString(" · ")
                    ListItem(
                        headlineContent = { Text(target.hostLabel) },
                        supportingContent = detail.takeIf { it.isNotEmpty() }?.let { { Text(it) } },
                        colors = ListItemDefaults.colors(containerColor = Color.Transparent),
                        modifier = Modifier
                            .clickable(role = Role.Button) { onPick(target) }
                            .pointerHoverIcon(PointerIcon.Hand)
                            .testTag("pick-file-host-${target.hostId}"),
                    )
                }
            }
        },
        confirmButton = {},
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}
