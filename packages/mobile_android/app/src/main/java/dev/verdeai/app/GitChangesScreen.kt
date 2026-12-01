package dev.verdeai.app

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Warning
import kotlinx.coroutines.delay
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.text.AnnotatedString
import android.content.Intent

/** Shared host-scoped core boundary; null while no host is selected. */
internal val LocalGitChangesClient = staticCompositionLocalOf<GitChangesClient?> { null }

@Composable
internal fun GitChangesDot(chat: GitChat) {
    val client = LocalGitChangesClient.current ?: return
    val snapshot by client.snapshot.collectAsState()
    val summary = snapshot.summaries[chat] ?: return
    if (summary.files > 0) Box(Modifier.size(7.dp).background(
        if (summary.attention > 0) VerdeColors.Warning else VerdeColors.Accent, CircleShape)
        .semantics { contentDescription = if (summary.attention > 0) "Uncommitted changes need attention" else "Uncommitted changes" })
}

/** A second compact header row keeps the split action usable on a narrow phone. */
@Composable
internal fun GitChangesHeader(model: GitChangesModel) {
    val state by model.state.collectAsState()
    val access = state.snapshot.access[model.chat] ?: GitAccess.Unavailable
    val summary = state.snapshot.summaries[model.chat] ?: GitSummary()
    val branches = state.snapshot.branches[model.chat].orEmpty()
    val ahead = branches.filter { it.hasRemote }.sumOf { it.ahead }
    if (access == GitAccess.Unavailable) return
    if (access == GitAccess.Remote) {
        Text(access.reason!!, Modifier.padding(horizontal = 16.dp, vertical = 6.dp), color = VerdeColors.Subtle, style = MaterialTheme.typography.bodySmall)
        return
    }
    val offer = prOffer(state, model.chat, access)
    if (summary.files == 0 && ahead == 0 && state.rejectedRoots.isEmpty() && offer == null) return
    val writable = access == GitAccess.Writable
    Column(Modifier.fillMaxWidth().background(VerdeColors.Panel).padding(horizontal = 12.dp, vertical = 4.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(if (summary.files > 0) "+${summary.additions}  −${summary.deletions}" else if (ahead > 0 || offer == null) "Unpushed commits"
                else branches.find { it.root == offer.root }?.branch?.let { "$it · pushed" } ?: "Branch pushed",
                Modifier.weight(1f), style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            GitPrimaryAction(model, state, access, summary, branches, ahead)
        }
        if (state.canRetry) TextButton(onClick = model::retry) { Text("Check again") }
        if (!writable) Text(access.reason!!, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle)
    }
}

/** Wide windows: the diff stat and Commit action sit in the chat header, so the transcript gains the row. */
@Composable
internal fun GitChangesInlineActions(model: GitChangesModel) {
    val state by model.state.collectAsState()
    val access = state.snapshot.access[model.chat] ?: GitAccess.Unavailable
    val summary = state.snapshot.summaries[model.chat] ?: GitSummary()
    val branches = state.snapshot.branches[model.chat].orEmpty()
    val ahead = branches.filter { it.hasRemote }.sumOf { it.ahead }
    if (access == GitAccess.Unavailable || access == GitAccess.Remote) return
    if (summary.files == 0 && ahead == 0 && state.rejectedRoots.isEmpty() && prOffer(state, model.chat, access) == null) return
    if (summary.files > 0) Text("+${summary.additions}  −${summary.deletions}", Modifier.padding(end = 8.dp),
        style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted, maxLines = 1)
    GitPrimaryAction(model, state, access, summary, branches, ahead)
}

/** Wide windows: what doesn't fit a header (why git is limited, a retry) keeps a row, only while it applies. */
@Composable
internal fun GitChangesInlineNotes(model: GitChangesModel) {
    val state by model.state.collectAsState()
    val access = state.snapshot.access[model.chat] ?: GitAccess.Unavailable
    val summary = state.snapshot.summaries[model.chat] ?: GitSummary()
    val ahead = state.snapshot.branches[model.chat].orEmpty().filter { it.hasRemote }.sumOf { it.ahead }
    if (access == GitAccess.Unavailable) return
    val active = summary.files > 0 || ahead > 0 || state.rejectedRoots.isNotEmpty()
    val reason = access.reason?.takeIf { access == GitAccess.Remote || (access != GitAccess.Writable && active) }
    val retry = state.canRetry && active && access != GitAccess.Remote
    if (reason == null && !retry) return
    Column(Modifier.fillMaxWidth().background(VerdeColors.Panel).padding(horizontal = 12.dp, vertical = 4.dp)) {
        if (retry) TextButton(onClick = model::retry) { Text("Check again") }
        reason?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle) }
    }
}

@Composable
private fun GitPrimaryAction(model: GitChangesModel, state: GitChangesState, access: GitAccess, summary: GitSummary, branches: List<GitBranch>, ahead: Int) {
    var menu by remember { mutableStateOf(false) }
    val writable = access == GitAccess.Writable
    val uri = LocalUriHandler.current
    val offer = prOffer(state, model.chat, access)
    // Pushed and nothing to commit: the pull request is the next step (desktop's header menu row).
    val prPrimary = writable && summary.files == 0 && ahead == 0 && offer != null
    fun pullRequest() { val o = offer ?: return; if (o.url != null) uri.openUri(o.url) else model.openPullRequest(o.root) }
    val label = if (!writable) "Changes" else if (prPrimary) (if (offer?.url != null) "Open PR" else "Create PR")
        else if (summary.files == 0) "↑$ahead Push" else state.snapshot.settings.action.label
    val color = if (summary.attention > 0) VerdeColors.Warning else VerdeColors.Accent
    Surface(shape = RoundedCornerShape(7.dp), border = BorderStroke(1.dp, color.copy(alpha = .5f)), color = color.copy(alpha = .10f)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            TextButton(onClick = {
                if (!writable) model.open(GitAction.Commit)
                else if (prPrimary) pullRequest()
                else if (summary.files == 0) model.push()
                else model.open(state.snapshot.settings.action, quick = true)
            }, enabled = !state.busy && !state.loading && state.snapshot.connected, modifier = Modifier.testTag("git-primary")) {
                Text(if (state.checking) "Checking commit…" else if (state.busy) "Working…" else label, color = color)
                if (summary.files > 0) Text((summary.files - summary.attention).coerceAtLeast(0).toString(), Modifier.padding(start = 8.dp).background(color.copy(alpha = .16f), CircleShape).padding(horizontal = 6.dp, vertical = 2.dp), color = color)
            }
            if (writable) Box {
                IconButton(onClick = { menu = true }, enabled = !state.busy && !state.loading && state.snapshot.connected, modifier = Modifier.size(44.dp).named("Git actions")) {
                    Icon(Icons.Filled.KeyboardArrowDown, null, tint = color)
                }
                DropdownMenu(menu, onDismissRequest = { menu = false }) {
                    LiveOverMenu()
                    DropdownMenuItem(text = { Text("Commit…") }, enabled = summary.files > 0, onClick = { menu = false; model.open(GitAction.Commit) })
                    DropdownMenuItem(text = { Text("Commit & push") }, enabled = summary.files > 0, onClick = { menu = false; model.open(GitAction.CommitAndPush, true) })
                    DropdownMenuItem(text = { Text("Push") }, enabled = branches.any { it.ahead > 0 && it.hasRemote }, onClick = { menu = false; model.push() })
                    if (state.rejectedRoots.isNotEmpty()) DropdownMenuItem(text = { Text("Pull & push") }, onClick = { menu = false; model.push(true) })
                    if (offer != null) DropdownMenuItem(text = { Text(if (offer.url != null) "Open pull request" else "Create pull request…") },
                        onClick = { menu = false; pullRequest() }, modifier = Modifier.testTag("git-menu-pr"))
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun GitChangesLayer(model: GitChangesModel) {
    val state by model.state.collectAsState()
    val committing by rememberUpdatedState(state.busy)
    LaunchedEffect(state.notice?.id) {
        state.notice?.takeIf { it.phase == GitResultPhase.Success }?.let { notice ->
            delay(if (notice.prRoot != null) NOTICE_PR_HOLD_MS else NOTICE_HOLD_MS)
            model.dismissNotice(notice.id)
        }
    }
    if (!state.sheet && !state.confirmingMain && !state.preparing && !state.prSheet) {
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.BottomCenter) {
            GitResultCard(state.notice, model, Modifier.imePadding().padding(12.dp))
        }
    }
    if (state.preparing || state.confirmingMain) {
        val branches = state.review?.repos.orEmpty().filter { it.branch.isDefault && it.files.any { file -> GitFileKey(it.branch.root, file.path) in state.selected } }.mapNotNull { it.branch.branch }.distinct().joinToString(", ")
        AlertDialog(onDismissRequest = model::dismiss,
            title = { LiveOverModal(); Text(if (state.confirmingMain) "Commit & push to $branches?" else "Preparing commit…") },
            text = { Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (state.loading || state.generating) LinearProgressIndicator(Modifier.fillMaxWidth())
                Text(if (state.loading) "Reviewing this chat's changes…" else "${state.fileCount} ${if (state.fileCount == 1) "file" else "files"} · ${state.message.lineSequence().firstOrNull().orEmpty().ifEmpty { "Generating a message…" }}")
                if (state.messageError) {
                    Text("Couldn't generate a message.", color = VerdeColors.Warning)
                    TextButton(onClick = model::regenerate) { Text("Regenerate message") }
                }
                if (state.canRetry) TextButton(onClick = model::retry) { Text("Check again") }
                if (state.checking && !state.confirmingMain) Text("Checking commit…", color = VerdeColors.Muted)
                state.generated?.branch?.let { Text("New branch · $it", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted) }
                GitResultCard(state.notice, model)
                if (state.confirmingMain) TextButton(onClick = { model.commit(newBranch = true) }, enabled = model.canCommit()) { Text("Create branch & continue") }
            } },
            confirmButton = { if (state.confirmingMain) TextButton(onClick = { model.commit() }, enabled = model.canCommit(), modifier = Modifier.testTag("git-confirm-main")) { Text(if (state.checking) "Checking commit…" else if (state.busy) "Committing…" else "Commit & push to $branches") } },
            dismissButton = { TextButton(onClick = model::dismiss, enabled = !state.busy) { Text("Abort") } })
    }
    if (state.sheet) {
        ModalBottomSheet(dragHandle = { TopModalDragHandle() }, onDismissRequest = model::dismiss,
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true, confirmValueChange = { !committing }),
            containerColor = VerdeColors.Panel, modifier = Modifier.testTag("git-sheet")) {
            LiveOverModal()
            GitCommitSheet(model, state)
        }
    }
    if (state.prSheet) {
        val creating = model.pullRequest?.state == "creating"
        val running by rememberUpdatedState(creating)
        ModalBottomSheet(dragHandle = { TopModalDragHandle() }, onDismissRequest = model::closePullRequest,
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true, confirmValueChange = { !running }),
            containerColor = VerdeColors.Panel, modifier = Modifier.testTag(PR_SHEET_TAG)) {
            LiveOverModal()
            GitPullRequestSheet(model, state)
        }
    }
}

/** The header's pull request action, for devices that can create one. */
private fun prOffer(state: GitChangesState, chat: GitChat, access: GitAccess): GitPrOffer? =
    state.snapshot.prOffers[chat]?.takeIf { access == GitAccess.Writable && state.snapshot.pullRequest?.supported != false }

/**
 * Create pull request (desktop's commit-dialog variant): prepare → branch → base, repository and
 * commits → one editable field (first line title, rest body) filled from the commits, then the
 * model's text unless edited → Create / Create draft → the PR's link with Copy, Share and Open.
 * An open PR is shown instead; the host's one-line errors are shown verbatim.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun GitPullRequestSheet(model: GitChangesModel, state: GitChangesState) {
    val view = model.pullRequest
    val phase = view?.state ?: "preparing"
    val prepared = view?.prepared
    val result = view?.result
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val uri = LocalUriHandler.current
    val context = LocalContext.current
    var copied by remember(result?.pull_request?.url) { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(horizontal = 16.dp).padding(bottom = 16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text("Create pull request", style = MaterialTheme.typography.titleLarge, modifier = Modifier.semantics { heading() })
        Text(if (phase == "created") "Select the link to copy it, or open it in your browser."
            else "Opens a pull request on GitHub with the GitHub CLI. The first line is the title; leave the box blank to use the suggested text.",
            color = VerdeColors.Muted, style = MaterialTheme.typography.bodySmall)
        // Summary card: branch → base, repository and commits; the outcome; or progress / the reason.
        Surface(color = VerdeColors.PanelAlt, border = BorderStroke(1.dp, VerdeColors.Border), shape = RoundedCornerShape(10.dp), modifier = Modifier.fillMaxWidth()) {
            Column(Modifier.padding(12.dp).semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }, verticalArrangement = Arrangement.spacedBy(4.dp)) {
                when {
                    phase == "preparing" -> Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                        Text(view?.error?.message ?: "Checking the branch and GitHub…", color = VerdeColors.Subtle, style = MaterialTheme.typography.bodyMedium)
                    }
                    phase == "failed" -> SelectionContainer { Text(view?.error?.message ?: "Couldn't prepare a pull request.", color = VerdeColors.Warning,
                        style = MaterialTheme.typography.bodyMedium, modifier = Modifier.testTag(PR_ERROR_TAG)) }
                    phase == "created" && result != null -> {
                        Text(view?.headline.orEmpty(), style = MaterialTheme.typography.titleSmall)
                        if (result.pull_request.title.isNotEmpty()) Text(result.pull_request.title, color = VerdeColors.Muted, style = MaterialTheme.typography.bodySmall)
                        prepared?.let { Text("${it.branch} → ${it.base} · ${it.repository}", color = VerdeColors.Subtle, style = MaterialTheme.typography.bodySmall) }
                    }
                    prepared != null -> {
                        Text("${prepared.branch} → ${prepared.base}", style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text("${prepared.repository} · ${prepared.commits} commit${if (prepared.commits == 1L) "" else "s"} ahead",
                            color = VerdeColors.Muted, style = MaterialTheme.typography.bodySmall)
                        prSubjectLines(prepared.subjects).forEach { Text(it, color = VerdeColors.Subtle, style = MaterialTheme.typography.bodySmall, maxLines = 1, overflow = TextOverflow.Ellipsis) }
                    }
                }
            }
        }
        if (phase == "created" && result != null) {
            Text("Link", style = MaterialTheme.typography.labelLarge)
            SelectionContainer {
                Text(result.pull_request.url, Modifier.fillMaxWidth().background(VerdeColors.Background, RoundedCornerShape(7.dp)).padding(10.dp).testTag(PR_URL_TAG),
                    fontFamily = VerdeMono, style = MaterialTheme.typography.bodySmall)
            }
            if (copied) Text("Copied pull request link.", color = VerdeColors.Muted, style = MaterialTheme.typography.bodySmall,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                TextButton(onClick = model::closePullRequest) { Text("Done") }
                TextButton(onClick = { clipboard.setText(AnnotatedString(result.pull_request.url)); copied = true }, modifier = Modifier.testTag("pr-copy")) { Text("Copy link") }
                TextButton(onClick = {
                    val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, result.pull_request.url)
                    context.startActivity(Intent.createChooser(send, "Share pull request").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                }, modifier = Modifier.testTag("pr-share")) { Text("Share") }
                Button(onClick = { uri.openUri(result.pull_request.url) }, shape = RoundedCornerShape(7.dp), modifier = Modifier.testTag("pr-open")) { Text("Open in browser") }
            }
            return@Column
        }
        if (phase == "ready" || phase == "creating") {
            val writing = view?.message_state == "writing"
            val locked = phase == "creating" || view?.pending_draft != null
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Title and description", Modifier.weight(1f), style = MaterialTheme.typography.labelLarge)
                Text(view?.source_label.orEmpty(), style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false))
                IconButton(onClick = model::prRegenerate, enabled = !locked && !writing, modifier = Modifier.named("Write title and description again")) { Icon(Icons.Filled.Refresh, null) }
            }
            OutlinedTextField(state.prDraft.text, onValueChange = model::prEdit, modifier = Modifier.fillMaxWidth().testTag(PR_TEXT_TAG),
                enabled = !locked, minLines = 4, maxLines = 10, placeholder = { Text("Title on the first line, then a description") })
        }
        view?.error?.takeIf { phase == "ready" || phase == "creating" }?.let {
            SelectionContainer { Text(it.message, Modifier.semantics { liveRegion = LiveRegionMode.Polite }.testTag(PR_ERROR_TAG), color = VerdeColors.Warning, style = MaterialTheme.typography.bodySmall) }
        }
        FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            val creating = phase == "creating"
            TextButton(onClick = model::closePullRequest, enabled = !creating) { Text("Cancel") }
            when (phase) {
                "failed" -> Button(onClick = model::prRetry, shape = RoundedCornerShape(7.dp)) { Text("Retry") }
                "ready", "creating" -> {
                    val pending = view?.pending_draft
                    val making = view?.creating_draft
                    TextButton(onClick = { model.prCreate(true) }, enabled = view?.can_create == true, modifier = Modifier.testTag("pr-create-draft")) {
                        Text(if (making == true) "Creating draft…" else if (pending == true) "Writing…" else "Create draft")
                    }
                    Button(onClick = { model.prCreate(false) }, enabled = view?.can_create == true, shape = RoundedCornerShape(7.dp), modifier = Modifier.testTag("pr-create")) {
                        Text(if (making == false) "Creating…" else if (pending == false) "Writing…" else "Create pull request")
                    }
                }
            }
        }
    }
}

internal const val PR_SHEET_TAG = "pr-sheet"
internal const val PR_TEXT_TAG = "pr-text"
internal const val PR_URL_TAG = "pr-url"
internal const val PR_ERROR_TAG = "pr-error"

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun GitCommitSheet(model: GitChangesModel, state: GitChangesState) {
    val writable = state.snapshot.access[model.chat] == GitAccess.Writable
    Column(Modifier.fillMaxWidth().fillMaxHeight(.92f).imePadding().padding(horizontal = 16.dp)) {
        Text("Commit changes", style = MaterialTheme.typography.titleLarge)
        Text("Review this chat's changes before saving a commit.", color = VerdeColors.Muted, style = MaterialTheme.typography.bodySmall)
        if (!writable) Text((state.snapshot.access[model.chat] ?: GitAccess.ReadOnly).reason.orEmpty(), color = VerdeColors.Warning, style = MaterialTheme.typography.bodySmall)
        if (state.loading) LinearProgressIndicator(Modifier.fillMaxWidth().padding(vertical = 12.dp))
        if (state.review?.turnRunning == true) Text("Frozen snapshot — this chat is still working. Later changes are not included.",
            Modifier.padding(vertical = 8.dp), color = VerdeColors.Warning, style = MaterialTheme.typography.bodySmall)
        LazyColumn(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            state.review?.repos.orEmpty().forEach { repo ->
                item(key = "branch:${repo.branch.root}") { GitBranchCard(repo.branch) }
                items(repo.files, key = { "file:${repo.branch.root.length}:${repo.branch.root}${it.path}" }) { file -> GitFileRow(model, state, repo, file, writable) }
            }
            if (state.review != null && state.review.repos.all { it.files.isEmpty() }) item { Text("No uncommitted changes for this chat.", Modifier.padding(vertical = 16.dp), color = VerdeColors.Muted) }
        }
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text("${state.fileCount} files · +${state.totals.first} −${state.totals.second}", Modifier.weight(1f), style = MaterialTheme.typography.labelMedium)
            TextButton(onClick = { model.edit(!state.editing) }, enabled = !state.busy, modifier = Modifier.testTag("git-edit")) { Text(if (state.editing) "Hide diffs" else "Show diffs") }
        }
        if (writable) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("COMMIT MESSAGE", Modifier.weight(1f), style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
                if (state.generating) Text("Generating…", style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
                IconButton(onClick = model::regenerate, enabled = !state.busy && !state.generating && state.fileCount > 0, modifier = Modifier.named("Regenerate commit message")) { Icon(Icons.Filled.Refresh, null) }
            }
            OutlinedTextField(state.typedMessage, onValueChange = model::message, modifier = Modifier.fillMaxWidth().testTag("git-message"),
                enabled = !state.busy, minLines = 2, maxLines = 4,
                placeholder = { Text(state.generated?.message ?: if (state.generating) "Generating a commit message…" else "Describe these changes") })
            state.generated?.let { Text("${it.provider} · ${it.model}", style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle) }
            if (state.messageError) Text("Couldn't generate a message. Write one or regenerate.", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Warning)
        }
        if (state.canRetry) TextButton(onClick = model::retry) { Text("Check again") }
        if (state.notice == null) state.error?.let { Text(it, Modifier.padding(vertical = 6.dp).semantics { liveRegion = LiveRegionMode.Polite }, color = VerdeColors.Warning, style = MaterialTheme.typography.bodySmall) }
        if (state.review == null && !state.loading) TextButton(onClick = { model.open(state.action) }) { Text("Refresh review") }
        val alternate = if (state.action == GitAction.Commit) GitAction.CommitAndPush else GitAction.Commit
        fun label(action: GitAction, newBranch: Boolean = false): String {
            val active = state.busy && state.submittingAction == action && state.submittingNewBranch == newBranch
            return when {
                active && state.checking -> "Checking commit…"
                active && state.generating -> "Writing message…"
                active -> "Committing…"
                newBranch -> "New branch"
                else -> action.label
            }
        }
        FlowRow(Modifier.fillMaxWidth().padding(bottom = 16.dp), horizontalArrangement = Arrangement.End) {
            TextButton(onClick = model::dismiss, enabled = !state.busy) { Text("Cancel") }
            if (writable) {
                TextButton(onClick = { model.commit(newBranch = true) }, enabled = model.canCommit(), modifier = Modifier.testTag("git-new-branch")) { Text(label(state.action, true)) }
                if (alternate == GitAction.Commit || state.review?.repos.orEmpty().any { it.branch.hasRemote }) {
                    TextButton(onClick = { model.commit(action = alternate) }, enabled = model.canCommit(), modifier = Modifier.testTag("git-alternate")) { Text(label(alternate)) }
                }
                Button(onClick = { model.commit() }, enabled = model.canCommit(), shape = RoundedCornerShape(7.dp), modifier = Modifier.testTag("git-submit")) { Text(label(state.action)) }
            }
        }
        GitResultCard(state.notice, model, Modifier.padding(bottom = 12.dp))
    }
}

@Composable
private fun GitBranchCard(branch: GitBranch) {
    val color = if (branch.defaultOrMain) VerdeColors.Warning else VerdeColors.Muted
    Surface(color = color.copy(alpha = .07f), border = BorderStroke(1.dp, color.copy(alpha = .25f)), shape = RoundedCornerShape(10.dp), modifier = Modifier.fillMaxWidth().padding(top = 10.dp, bottom = 4.dp)) {
        Column(Modifier.padding(12.dp)) {
            Text("BRANCH · ${branch.name}", style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
            Text(branch.branch ?: "Detached HEAD", style = MaterialTheme.typography.titleSmall, color = color)
            if (branch.defaultOrMain) Text("Default branch", style = MaterialTheme.typography.bodySmall, color = color)
        }
    }
}

@Composable
private fun GitFileRow(model: GitChangesModel, state: GitChangesState, repo: GitRepo, file: GitFile, writable: Boolean) {
    val key = GitFileKey(repo.branch.root, file.path)
    val expanded = key in state.expanded
    val selected = state.selected.containsKey(key)
    Column(Modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth().heightIn(min = 44.dp).alpha(if (selected) 1f else .72f).clickable(enabled = writable && !state.busy) { model.toggleFile(repo.branch.root, file) }.testTag("git-file:${file.path}"), verticalAlignment = Alignment.CenterVertically) {
            TriStateCheckbox(if (!selected) ToggleableState.Off else if (state.selected[key] != null) ToggleableState.Indeterminate else ToggleableState.On, onClick = { model.toggleFile(repo.branch.root, file) }, enabled = writable && !state.busy,
                modifier = Modifier.semantics { contentDescription = "Include ${file.path}" })
            IconButton(onClick = { model.expand(key) }, enabled = !state.busy,
                modifier = Modifier.size(40.dp).semantics { contentDescription = "${if (expanded) "Hide" else "Show"} diff for ${file.path}" }) {
                Text(if (expanded) "▾" else "▸")
            }
            Column(Modifier.weight(1f).padding(vertical = 8.dp)) {
                Text(file.path, style = MaterialTheme.typography.bodySmall, maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (file.ownership != GitOwnership.Mine) Text(file.ownership.label, color = VerdeColors.Warning, style = MaterialTheme.typography.labelSmall)
            }
            Text("+${file.additions}", color = VerdeColors.DiffAdd, style = MaterialTheme.typography.labelMedium)
            Text(" −${file.deletions}", color = VerdeColors.Danger, style = MaterialTheme.typography.labelMedium)
        }
        if (expanded) {
            if (file.otherThreads.isNotEmpty()) Text("Also changed by ${file.otherThreads.joinToString(", ")}", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle)
            if (file.binary || file.previewTruncated) Text(if (file.binary) "Binary file — can only be committed whole." else "Preview truncated — can only be committed whole.", color = VerdeColors.Muted, style = MaterialTheme.typography.bodySmall)
            file.hunks.forEach { hunk ->
                Row(verticalAlignment = Alignment.Top) {
                    if (writable && file.canSelectHunks) Checkbox(selected && (state.selected[key] == null || hunk.index in state.selected[key].orEmpty()),
                        onCheckedChange = { model.toggleHunk(repo.branch.root, file, hunk.index) }, enabled = !state.busy,
                        modifier = Modifier.semantics { contentDescription = "Include hunk ${hunk.index + 1} of ${file.path}" })
                    val palette = VerdeColors
                    Text(remember(hunk.text, palette) { buildAnnotatedString {
                        hunk.text.lineSequence().forEach { line ->
                            val color = when { line.startsWith("+") -> palette.DiffAdd; line.startsWith("-") -> palette.Danger; line.startsWith("@@") -> palette.Subtle; else -> palette.Text }
                            withStyle(SpanStyle(color = color)) { append(line); append('\n') }
                        }
                    } }, Modifier.weight(1f).background(VerdeColors.Background, RoundedCornerShape(7.dp)).horizontalScroll(rememberScrollState()).padding(8.dp),
                        fontFamily = VerdeMono, style = MaterialTheme.typography.bodySmall)
                }
            }
        }
        HorizontalDivider(color = VerdeColors.Border.copy(alpha = .5f))
    }
}

@Composable
internal fun GitCommitSettingsSection(settings: GitSettings) {
    VerdeSection("Commit messages")
    Column(Modifier.fillMaxWidth().padding(bottom = 12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        val provider = when (settings.provider.lowercase()) { "codex" -> "Codex"; "claude" -> "Claude"; "cursor" -> "Cursor"; "opencode" -> "OpenCode"; else -> "Auto" }
        // S32 / S35: label and value rows like iOS's; an unset model reads what it runs.
        @Composable fun valueRow(label: String, value: String) = Row(Modifier.fillMaxWidth().heightIn(min = 32.dp)
            .semantics(mergeDescendants = true) {}, verticalAlignment = Alignment.CenterVertically) {
            Text(label, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
            Text(value, style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Muted)
        }
        valueRow("Provider", provider)
        valueRow("Model", settings.model?.takeIf { it.isNotBlank() } ?: "Auto (provider\u2019s fast model)")
        valueRow("Default action", settings.action.label)
        Text("Change on your computer", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle)
    }
}

@Composable
internal fun GitResultCard(notice: GitNotice?, model: GitChangesModel, modifier: Modifier = Modifier) {
    if (notice == null) return
    val color = when (notice.phase) {
        GitResultPhase.Running -> VerdeColors.Muted
        GitResultPhase.Success -> VerdeColors.Accent
        GitResultPhase.Failure -> VerdeColors.Warning
    }
    Surface(modifier.fillMaxWidth().testTag("git-result").semantics { liveRegion = LiveRegionMode.Polite },
        color = VerdeColors.Panel, shape = RoundedCornerShape(10.dp), border = BorderStroke(1.dp, color.copy(alpha = .4f))) {
        Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (notice.phase == GitResultPhase.Running) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
            else Icon(if (notice.phase == GitResultPhase.Success) Icons.Filled.Check else Icons.Filled.Warning, null, tint = color, modifier = Modifier.size(20.dp))
            Column(Modifier.weight(1f)) {
                Text(notice.text, style = MaterialTheme.typography.labelLarge)
                if (notice.detail.isNotBlank()) Text(notice.detail, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted, maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (notice.rejectedRoots.isNotEmpty()) TextButton(onClick = { model.push(true) }) { Text("Pull & push") }
                else notice.prRoot?.let { root -> TextButton(onClick = { model.openPullRequest(root) }, modifier = Modifier.testTag("git-result-pr")) { Text("Create PR") } }
            }
            if (notice.phase != GitResultPhase.Running) IconButton(onClick = { model.dismissNotice(notice.id) }, modifier = Modifier.size(44.dp).named("Dismiss Git result")) { Icon(Icons.Filled.Close, null) }
        }
    }
}
