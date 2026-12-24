package dev.verdeai.app

import android.net.Uri
import android.content.Intent
import android.media.MediaPlayer
import android.media.MediaDataSource
import android.webkit.WebViewClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.repeatOnLifecycle
import androidx.lifecycle.withResumed
import kotlinx.coroutines.delay
import android.webkit.WebView
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import dev.verdeai.core.ExplorerRoot
import dev.verdeai.core.FileCitation

internal object ViewerPreferences {
    var htmlPreview = false
    var markdownFullWidth = false
}

internal const val FILE_LINE_TAG = "file-line"
internal const val FILE_TARGET_TAG = "file-line-target"
internal const val FILE_PROBLEM_TAG = "file-problem"
internal const val FILE_PARTIAL_TAG = "file-partial"
internal const val FILE_MARKDOWN_TAG = "file-markdown"
internal const val FILE_MARKDOWN_FRAME_TAG = "file-markdown-frame"
internal const val FILE_MODE_TOGGLE_TAG = "file-mode-toggle"
internal const val FILE_WIDTH_TOGGLE_TAG = "file-width-toggle"
internal const val FILE_IMAGE_TAG = "file-image"
internal const val FILE_PDF_TAG = "file-pdf"
internal const val FILE_SVG_TAG = "file-svg"
internal const val FILE_EDITOR_TAG = "file-editor"
internal const val FILE_EDIT_ERROR_TAG = "file-edit-error"
internal const val FILE_EDIT_SAVING_TAG = "file-edit-saving"
internal const val FILE_DOWNLOAD_TAG = "file-download"
internal const val FILE_DOWNLOAD_PROGRESS_TAG = "file-download-progress"

/**
 * D-12 entry: resolves a citation or diff path against the workspace root and opens it on the
 * host that produced it. Paths and contents stay in memory; nothing here is logged.
 */
@Composable
internal fun FileRoute(
    hosts: HostsModel,
    browse: BrowseModel,
    workspaceId: String,
    rawPath: String,
    line: Long?,
    endLine: Long?,
    onCitation: (FileCitation) -> Unit,
    onBack: () -> Unit,
    hostId: String? = null,
    devices: List<DeviceProjection> = emptyList(),
    explorerRoots: List<ExplorerRoot> = emptyList(),
    downloads: DownloadCenter? = appDownloads(),
) {
    val browseState by browse.state.collectAsState()
    val targetHostId = remember(hostId) { hostId?.takeIf { it.isNotEmpty() } ?: browse.state.value.hostId }
    val device = remember(devices, targetHostId) { devices.find { it.hostId == targetHostId } }
    val workspaces = device?.workspaces ?: browseState.workspaces?.takeIf { browseState.hostId == targetHostId }
    val root = workspaces?.items?.find { it.workspace_id == workspaceId }?.path
    val attached = rawPath.startsWith(ATTACHMENT_REFERENCE)
    val relative = !attached && !rawPath.trim().startsWith("/")
    if (relative && root == null && workspaces == null) {
        // The workspace list (and so the root to resolve against) is still loading.
        FileScaffold(basename(rawPath), null, onBack) { Centered { CircularProgressIndicator() } }
        return
    }
    val resolved = remember(rawPath, root) { resolveFilePath(rawPath, root) }
    val editTarget = remember(resolved, workspaceId, workspaces?.items, explorerRoots) {
        if (attached) null else resolveWorkspaceFileTarget(resolved, workspaceId, workspaces?.items.orEmpty(), explorerRoots)
    }
    val modelKey = "file:$targetHostId:${resolved ?: rawPath}:${editTarget?.workspaceId.orEmpty()}:${editTarget?.root.orEmpty()}:${editTarget?.path.orEmpty()}"
    val model: FileViewerModel = viewModel(key = modelKey,
        factory = viewModelFactory {
            initializer {
                FileViewerModel(
                    hosts = hosts,
                    hostId = targetHostId,
                    path = resolved,
                    reader = editTarget?.let { t -> { host -> readWorkspaceFile(host, t.workspaceId, t.root, t.path) } },
                    previewRoot = root,
                    saver = editTarget?.let { t -> { host, save -> saveWorkspaceFile(host, t.workspaceId, t.root, t.path, save) } },
                    fullReader = editTarget?.let { t -> { host -> readWorkspaceFile(host, t.workspaceId, t.root, t.path, full = true) } },
                    targetResolver = if (!attached && editTarget == null && resolved != null) {
                        { host -> resolveWorkspaceEditTarget(host, resolved, workspaceId, workspaces?.items.orEmpty(), explorerRoots) }
                    } else null,
                    downloads = downloads,
                    workspaceId = workspaceId,
                )
            }
        })
    val crossHostLabel = device?.label?.takeIf { targetHostId != null && targetHostId != browseState.hostId }
    // Relative citations inside a viewed markdown file resolve against the same workspace and host.
    FileViewerScreen(model, LineTarget.of(line, endLine), onCitation, onBack, title = basename(rawPath), hostLabel = crossHostLabel)
}

/** The app's downloads; null in previews and tests that run without [VerdeApplication]. */
@Composable
internal fun appDownloads(): DownloadCenter? = (LocalContext.current.applicationContext as? VerdeApplication)?.downloads

@Composable
internal fun FileViewerScreen(
    model: FileViewerModel,
    target: LineTarget?,
    onCitation: (FileCitation) -> Unit,
    onBack: () -> Unit,
    title: String = model.path?.let(::basename) ?: "File",
    hostLabel: String? = null,
) {
    val state by model.state.collectAsState()
    val media = LocalMediaPreviews.current?.previews
    val playOnOpen = remember(model) { media?.takePlay(model.path) == true }
    val transfer = model.download.collectAsState().value
    // One download per file: the banner replaces the Download buttons while it has something to say.
    val saving = transfer != null
    val download = rememberDownload(model, title)
    // A cited line is only visible in the source; a plain markdown link opens formatted.
    var formatted by remember(model) { mutableStateOf(if (model.kind == ViewerKind.Html) ViewerPreferences.htmlPreview else target == null) }
    var fullWidth by remember(model) { mutableStateOf(ViewerPreferences.markdownFullWidth) }
    val wide = LocalWindowTier.current.wide
    val toggle = when (state.content) {
        is FileContent.Html -> if (formatted) "Source" else "Preview"
        is FileContent.Markdown -> if (formatted) "Source" else "Preview"
        is FileContent.Svg -> if (formatted) "Source" else "Image"
        else -> null
    }
    val showWidthToggle = state.content is FileContent.Markdown && formatted && wide
    val lineSubtitle = target?.let { if (it.end != null && it.end > it.line) "Lines ${it.line}–${it.end}" else "Line ${it.line}" }
    val subtitle = listOfNotNull(hostLabel, lineSubtitle).joinToString(" · ").ifEmpty { null }
    // Text editing (Files tab): the editor replaces the view until Save succeeds or the edit is
    // cancelled. Leaving with a changed draft asks first; nothing typed is ever logged.
    val edit by model.edit.collectAsState()
    val editing = edit != null && state.content != null
    val dirty = editing && model.draft != edit?.original
    val saveBusy = edit?.saving == true
    var discard by remember(model) { mutableStateOf<(() -> Unit)?>(null) }
    LaunchedEffect(editing) { if (!editing) discard = null }
    val selection = LocalLineSelection.current
    val cancelEdit: () -> Unit = {
        if (!saveBusy) {
            if (dirty) discard = model::cancelEdit else model.cancelEdit()
        }
    }
    val back: () -> Unit = {
        val leave = { model.cancelEdit(); onBack() }
        if (dirty) discard = leave else leave()
    }
    // Back and Escape close the editor (the topmost layer), not the screen.
    BackHandler(enabled = editing) { cancelEdit() }
    val editKeys = Modifier.onPreviewKeyEvent { event ->
        when {
            !editing -> false
            event.key == Key.S && event.isCtrlPressed -> { if (event.type == KeyEventType.KeyDown) model.saveEdit(); true }
            event.key == Key.Escape -> { if (event.type == KeyEventType.KeyDown) cancelEdit(); true }
            else -> false
        }
    }
    val buttonModifier = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand)
    val editingSubtitle = listOfNotNull(hostLabel, "Editing").joinToString(" · ")
    FileScaffold(title, if (editing) editingSubtitle else subtitle, back, modifier = editKeys, actions = {
        if (editing) {
            TextButton(onClick = cancelEdit, enabled = !saveBusy, modifier = buttonModifier.named("Cancel editing")) { Text("Cancel") }
            if (saveBusy) CircularProgressIndicator(Modifier.padding(12.dp).size(24.dp).testTag(FILE_EDIT_SAVING_TAG).named("Saving"), strokeWidth = 2.dp)
            else TextButton(onClick = { model.saveEdit() }, enabled = dirty && state.editBase != null,
                modifier = buttonModifier.named("Save file")) { Text("Save") }
        } else {
            if (state.loadingFullForEdit) {
                CircularProgressIndicator(Modifier.padding(12.dp).size(24.dp).named("Loading full file"), strokeWidth = 2.dp)
            } else if (model.canEdit(state)) {
                TextButton(onClick = { selection?.clear(); model.startEdit() },
                    modifier = buttonModifier.named("Edit file")) { Text("Edit") }
            } else if (model.canLoadFullForEdit(state)) {
                TextButton(onClick = { selection?.clear(); model.loadFullAndStartEdit() },
                    modifier = buttonModifier.named("Load full file to edit")) { Text("Edit") }
            }
            if (showWidthToggle) TextButton(
                onClick = { fullWidth = !fullWidth; ViewerPreferences.markdownFullWidth = fullWidth },
                modifier = buttonModifier.named(if (fullWidth) "Readable width" else "Full width").testTag(FILE_WIDTH_TOGGLE_TAG),
            ) { Text(if (fullWidth) "Readable" else "Full width") }
            if (toggle != null) TextButton(onClick = { formatted = !formatted; if (model.kind == ViewerKind.Html) ViewerPreferences.htmlPreview = formatted }, modifier = buttonModifier.named(if (formatted) "Show source" else "Preview").testTag(FILE_MODE_TOGGLE_TAG)) { Text(toggle) }
            if (model.canDownload && state.problem != FileProblem.GatewayTooLarge) {
                if (!saving) IconButton(onClick = download, modifier = Modifier.named("Download file")) { Icon(DownloadIcon, contentDescription = null) }
            }
        }
    }) { Column(Modifier.fillMaxSize()) {
        // A new job takes a moment to start, so only say so when none came.
        val background = appDownloads()?.background?.collectAsState()?.value == true
        val running = transfer?.phase?.running == true
        val alone by produceState(false, background, transfer?.id, running) { value = false; if (running && !background) { if (DownloadJobs.supported) delay(3_000); value = true } }
        if (transfer != null && transfer.phase != DownloadPhase.Saved) DownloadBanner(transfer, alone, onRetry = model::retryDownload,
            onChoose = download, onCancel = model::cancelDownload)
        Box(Modifier.weight(1f).fillMaxWidth()) {
        val content = state.content
        val problem = state.problem
        when {
            content != null && editing -> edit?.let { TextEditor(model, it) }
            content != null -> Column(Modifier.fillMaxSize()) {
                state.partial?.let {
                    PartialBanner(
                        partial = it,
                        onLoadFull = if (model.canLoadFullForEdit(state) || state.loadingFullForEdit) model::loadFullAndStartEdit else null,
                        loadingFull = state.loadingFullForEdit,
                        loadFullError = state.loadFullError,
                        onDownload = if (model.canDownload) download else null,
                        saving = saving,
                    )
                }
                Box(Modifier.weight(1f).fillMaxWidth()) {
                    when (content) {
                        is FileContent.Text -> TextFile(content, target)
                        is FileContent.Markdown -> if (formatted) MarkdownFile(content, model, onCitation, fullWidth) else TextFile(content.source, target)
                        is FileContent.Image -> ImageFile(content.bitmap)
                        is FileContent.Audio -> AudioFile(content.body)
                        is FileContent.Video -> VideoFile(content.body, playOnOpen)
                        is FileContent.Html -> if (formatted) HtmlFile(content, model.path ?: "", model.previewRoot) else TextFile(content.source, target)
                        is FileContent.Unsupported -> Centered {
                            SelectionContainer(modifier = Modifier.pointerHoverIcon(PointerIcon.Text)) { Column(horizontalAlignment = Alignment.CenterHorizontally) {
                                Text("No preview for this file type", style = MaterialTheme.typography.titleMedium)
                                Text("${entrySize(content.size)} · ${content.type}", textAlign = TextAlign.Center)
                            } }
                            if (model.canDownload) Button(onClick = download, enabled = !saving, modifier = Modifier.pointerHoverIcon(PointerIcon.Hand)) { Text("Download file") }
                        }
                        is FileContent.Svg -> if (formatted) SvgFile(content.base64) else TextFile(content.source, target)
                        is FileContent.Pdf -> PdfFile(content.document)
                    }
                }
            }
            problem != null -> ProblemState(state.message ?: problemText(problem, model.limit), if (state.retryable) model::retry else null,
                if (model.canDownload && problem in DOWNLOADABLE_PROBLEMS) download else null, saving)
            else -> Centered { CircularProgressIndicator(Modifier.testTag("file-loading")) }
        }
        }
    } }
    if (edit?.conflict == true) AlertDialog(onDismissRequest = model::dismissConflict,
        title = { Text("This file changed on the computer") },
        text = { SelectionContainer(modifier = Modifier.pointerHoverIcon(PointerIcon.Text)) {
            Text("It was changed after you started editing. Reload to see the new version and discard your edits, or overwrite it with your text.")
        } },
        confirmButton = { TextButton(onClick = model::overwrite, modifier = buttonModifier.named("Overwrite")) { Text("Overwrite") } },
        dismissButton = { TextButton(onClick = model::reloadAfterConflict, modifier = buttonModifier.named("Reload")) { Text("Reload") } })
    discard?.let { leave ->
        AlertDialog(onDismissRequest = { discard = null },
            title = { Text("Discard your changes?") },
            text = { SelectionContainer(modifier = Modifier.pointerHoverIcon(PointerIcon.Text)) { Text("Your edits to $title haven't been saved.") } },
            confirmButton = { TextButton(onClick = { discard = null; leave() }, modifier = buttonModifier.named("Discard")) { Text("Discard") } },
            dismissButton = { TextButton(onClick = { discard = null }, modifier = buttonModifier.named("Keep editing")) { Text("Keep editing") } })
    }
}

/** Typing pause before the editor's text is re-highlighted. */
private const val EDIT_HIGHLIGHT_DELAY_MS = 250L

/**
 * Monospace editor with the viewer's syntax colours: they follow typing at once (edited text goes
 * plain) and the core re-highlights shortly after typing pauses. It takes focus on open so the keyboard comes up and
 * hardware shortcuts (Ctrl+S, Escape) reach the screen; Tab before it reaches Back, Cancel and Save.
 */
@Composable
private fun TextEditor(model: FileViewerModel, edit: FileEdit) {
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { runCatching { focus.requestFocus() } }
    val colors = MaterialTheme.colorScheme
    val mono = MaterialTheme.typography.bodySmall.copy(fontFamily = VerdeMono, color = colors.onSurface)
    val style = tokenStyle()
    val draft = model.draft
    LaunchedEffect(draft) {
        delay(EDIT_HIGHLIGHT_DELAY_MS)
        model.highlightDraft(draft)
    }
    val colours = remember(model.draftSpans, style) { DraftHighlight(model.draftSpans, style) }
    Column(Modifier.fillMaxSize()) {
        edit.error?.let { message ->
            SelectionContainer(modifier = Modifier.pointerHoverIcon(PointerIcon.Text)) {
                Text(message, Modifier.fillMaxWidth().background(colors.errorContainer).padding(horizontal = 12.dp, vertical = 10.dp)
                    .testTag(FILE_EDIT_ERROR_TAG), style = MaterialTheme.typography.bodyMedium, color = colors.onErrorContainer)
            }
        }
        BasicTextField(value = model.draft, onValueChange = model::updateDraft, readOnly = edit.saving, textStyle = mono,
            visualTransformation = colours,
            cursorBrush = SolidColor(colors.primary),
            modifier = Modifier.weight(1f).fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp)
                .focusRequester(focus).pointerHoverIcon(PointerIcon.Text).testTag(FILE_EDITOR_TAG))
    }
}

/**
 * Save-as for the original file, like the web viewer's Download: the system picker creates the
 * target document, then [DownloadCenter] fetches the file and copies it there. Returns the launcher.
 */
@Composable
private fun rememberDownload(model: FileViewerModel, name: String): () -> Unit {
    val context = LocalContext.current
    val saved = model.download.collectAsState().value?.takeIf { it.phase == DownloadPhase.Saved }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(saved?.id) {
        if (saved == null) return@LaunchedEffect
        // Android drops a toast from the background when verde's notifications are off.
        lifecycle.withResumed { if (model.takeDownload(saved.id)) DownloadNotices.toast(context, saved) }
    }
    LaunchedEffect(model, lifecycle) { lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) { model.watchDownload() } }
    val mime = remember(model.path) { model.path?.let(::downloadMime) ?: "application/octet-stream" }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument(mime)) { uri: Uri? ->
        if (uri != null) model.save(name, uri)
    }
    return remember(picker, name) { { picker.launch(name) } }
}

/**
 * One strip above the file: how far its download is, with Cancel, or why it stopped, with Retry.
 * [alone]: no job runs, so the download pauses when verde is left.
 */
@Composable
internal fun DownloadBanner(download: FileDownload, alone: Boolean, onRetry: () -> Unit, onChoose: () -> Unit, onCancel: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val failed = !download.phase.running
    val button = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand)
    val text = if (failed) colors.onErrorContainer else colors.onSurfaceVariant
    Column(Modifier.fillMaxWidth().background(if (failed) colors.errorContainer else colors.surfaceVariant).testTag(FILE_DOWNLOAD_TAG)) {
        Row(Modifier.fillMaxWidth().padding(start = 12.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            SelectionContainer(Modifier.weight(1f).padding(vertical = 8.dp).pointerHoverIcon(PointerIcon.Text)) {
                Column {
                    Text(downloadStatusText(download), style = MaterialTheme.typography.bodySmall, color = text,
                        // Failures are announced; the running numbers are not.
                        modifier = if (failed) Modifier.semantics { liveRegion = LiveRegionMode.Polite } else Modifier)
                    val detail = when {
                        download.phase == DownloadPhase.Failed && download.canResume && download.retryable ->
                            "${entrySize(download.received)}${download.total?.let { " of ${entrySize(it)}" }.orEmpty()} is saved. Retry continues from there."
                        !failed && download.phase != DownloadPhase.Saving && alone ->
                            "Keep verde open. If you leave, the download pauses and continues when you return."
                        else -> null
                    }
                    if (detail != null) Text(detail, style = MaterialTheme.typography.bodySmall, color = text)
                }
            }
            if (download.phase == DownloadPhase.SaveFailed) TextButton(onClick = onChoose, modifier = button.named("Choose another place")) { Text("Choose") }
            else if (failed && download.retryable) TextButton(onClick = onRetry, modifier = button.named("Retry download")) { Text("Retry") }
            if (download.phase != DownloadPhase.Saving) TextButton(onClick = onCancel,
                modifier = button.named(if (failed) "Dismiss download" else "Cancel download")) { Text(if (failed) "Dismiss" else "Cancel") }
        }
        if (!failed) {
            val spoken = "Download progress"
            val state = downloadStatusText(download)
            val fraction = download.fraction
            val bar = Modifier.fillMaxWidth().testTag(FILE_DOWNLOAD_PROGRESS_TAG).semantics { contentDescription = spoken; stateDescription = state }
            if (fraction == null || download.phase == DownloadPhase.Saving) LinearProgressIndicator(bar)
            else LinearProgressIndicator({ fraction }, bar)
        }
    }
}

/** Material "Download" (the core icon set has none). */
private val DownloadIcon: ImageVector by lazy {
    ImageVector.Builder("Download", 24.dp, 24.dp, 24f, 24f)
        .addPath(addPathNodes("M5,20h14v-2H5V20zM19,9h-4V3H9v6H5l7,7L19,9z"), fill = SolidColor(Color.Black))
        .build()
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun FileScaffold(title: String, subtitle: String?, onBack: () -> Unit,
                         actions: @Composable RowScope.() -> Unit = {}, modifier: Modifier = Modifier, body: @Composable () -> Unit) {
    Column(modifier.fillMaxSize()) {
        VerdeTopBar(
            title = {
                Column {
                    Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    subtitle?.let { Text(it, style = MaterialTheme.typography.labelMedium) }
                }
            },
            navigationIcon = { IconButton(onClick = onBack, modifier = Modifier.named("Back")) { Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = null) } },
            actions = actions)
        Box(Modifier.weight(1f).fillMaxWidth()) { body() }
    }
}

@Composable
private fun Centered(content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxSize().padding(24.dp), verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally, content = content)
}

internal fun problemText(problem: FileProblem, limit: Long): Pair<String, String> = when (problem) {
    FileProblem.Storage -> "Couldn't save the file" to "The phone could not save this file. Check its free space and try again."
    FileProblem.GatewayTooLarge -> "Too large to open" to "This file is too large to open on your phone (over 32 MB). Open it on your computer."
    FileProblem.TooLarge -> "Too large to preview" to "This file is over the ${sizeLabel(limit)} limit for viewing on the phone. Download it or open it on your computer."
    FileProblem.Forbidden -> "No access" to "The host refused access. Check its shared workspaces and this phone's file permissions."
    FileProblem.NotFound -> "File not found" to "It may have been moved or deleted on the host."
    FileProblem.Offline -> "Can't reach the host" to "Check your connection and try again."
    FileProblem.Connecting -> "Connecting to the host" to "Wait for the connection, then try again."
    FileProblem.Timeout -> "Host took too long" to "Try again. If this keeps happening, check the host's connection."
    FileProblem.Interrupted -> "Loading interrupted" to "Return to verde and try again."
    FileProblem.Busy -> "Too many files loading" to "Wait for the other files to finish, then try again."
    FileProblem.ServerUnavailable -> "Host couldn't serve the file" to "Try again. If this keeps happening, check verde on the host."
    FileProblem.Unauthorized -> "Phone access refused" to "Reconnect to the host. If access is still refused, pair this phone again."
    FileProblem.Identity -> "Host identity not verified" to "Check the host's certificate and trust settings before reconnecting."
    FileProblem.Unsupported -> "No preview for this file type" to "This file type can't be previewed on the phone. Download it to open it in another app."
    FileProblem.PreviewUnavailable -> "No preview available" to "Office previews need LibreOffice on the host."
    FileProblem.Binary -> "No preview for this file type" to "This file isn't text or a supported image or document. Download it to open it in another app."
    FileProblem.Unresolved -> "Can't open this link" to "The path couldn't be resolved to a file in the workspace."
    FileProblem.PdfNeedsNewerAndroid -> "Needs Android 11" to "PDF viewing needs Android 11 or newer."
    FileProblem.Unreadable -> "Can't display this file" to "The file couldn't be decoded."
    FileProblem.Unavailable -> "Host not connected" to "Reconnect to the host to view files."
    FileProblem.Failed -> "Couldn't open the file" to "Something went wrong loading it."
}

internal fun partialText(partial: FilePartial): String =
    "Showing the first ${sizeLabel(partial.shown)}" + if (partial.total > partial.shown) " of ${sizeLabel(partial.total)}" else ""

/** One line above a cut file, with optional full-source load for editing and Download for the whole file. */
@Composable
private fun PartialBanner(
    partial: FilePartial,
    onLoadFull: (() -> Unit)?,
    loadingFull: Boolean,
    loadFullError: String?,
    onDownload: (() -> Unit)?,
    saving: Boolean,
) {
    Column(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surfaceVariant).testTag(FILE_PARTIAL_TAG)) {
        Row(Modifier.fillMaxWidth().heightIn(min = 40.dp).padding(start = 12.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(partialText(partial), Modifier.weight(1f), style = MaterialTheme.typography.bodySmall, maxLines = 1,
                overflow = TextOverflow.Ellipsis, color = MaterialTheme.colorScheme.onSurfaceVariant)
            if (onLoadFull != null) {
                TextButton(onClick = onLoadFull, enabled = !loadingFull && !saving) {
                    Text(if (loadingFull) "Loading…" else "Load full to edit")
                }
            }
            if (onDownload != null) TextButton(onClick = onDownload, enabled = !saving) { Text("Download") }
        }
        loadFullError?.let { message ->
            SelectionContainer(modifier = Modifier.pointerHoverIcon(PointerIcon.Text)) {
                Text(message, Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.errorContainer)
                    .padding(horizontal = 12.dp, vertical = 6.dp).testTag(FILE_EDIT_ERROR_TAG),
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onErrorContainer)
            }
        }
    }
}

@Composable
private fun ProblemState(message: Pair<String, String>, onRetry: (() -> Unit)?, onDownload: (() -> Unit)?, saving: Boolean) {
    val (title, detail) = message
    Centered {
        SelectionContainer(modifier = Modifier.pointerHoverIcon(PointerIcon.Text)) { Column(horizontalAlignment = Alignment.CenterHorizontally) {
            Text(title, Modifier.testTag(FILE_PROBLEM_TAG), style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center)
            Spacer(Modifier.height(8.dp))
            Text(detail, style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center, color = MaterialTheme.colorScheme.onSurfaceVariant)
        } }
        if (onRetry != null) {
            Spacer(Modifier.height(12.dp))
            Button(onClick = onRetry) { Text("Retry") }
        }
        if (onDownload != null) {
            Spacer(Modifier.height(12.dp))
            Button(onClick = onDownload, enabled = !saving) { Text("Download file") }
        }
    }
}

@Composable
private fun TextFile(content: FileContent.Text, target: LineTarget?) {
    val style = tokenStyle()
    val full = remember(content, style) { highlighted(content.text, content.spans, style) }
    val count = content.lineStarts.size
    val gutter = remember(count) { count.toString().length }
    // Open with a little context above the cited line.
    val state = rememberLazyListState(initialFirstVisibleItemIndex = target?.let { (it.line - 4).coerceIn(0, count - 1) } ?: 0)
    val mono = MaterialTheme.typography.bodySmall.copy(fontFamily = VerdeMono)
    val highlight = MaterialTheme.colorScheme.tertiaryContainer
    val selection = LocalLineSelection.current
    LazyColumn(Modifier.fillMaxSize().lineGestures(selection, state, gutter, { (it.key as? Int)?.plus(1) }) {
        fileLines(content.text, content.lineStarts, it) }, state = state) {
        items(count, key = { it }) { index ->
            val number = index + 1
            val hit = target != null && number in target
            val picked = selection?.contains(number) == true
            val text = remember(full, index) {
                val start = content.lineStarts[index]
                full.subSequence(start, lineEnd(content.text, content.lineStarts, index))
            }
            Row(Modifier.fillMaxWidth().then(if (picked) Modifier.background(SelectedLineColor) else if (hit) Modifier.background(highlight) else Modifier)
                .testTag(if (hit) FILE_TARGET_TAG else FILE_LINE_TAG)) {
                Text(number.toString().padStart(gutter), Modifier.padding(start = 8.dp, end = 8.dp),
                    style = mono, color = MaterialTheme.colorScheme.outline)
                Text(text.ifEmpty { AnnotatedString(" ") }, Modifier.weight(1f).padding(end = 8.dp), style = mono)
            }
        }
    }
}

private fun AnnotatedString.ifEmpty(other: () -> AnnotatedString) = if (isEmpty()) other() else this

@Composable
private fun MarkdownFile(content: FileContent.Markdown, model: FileViewerModel, onCitation: (FileCitation) -> Unit, fullWidth: Boolean) {
    val colors = MaterialTheme.colorScheme
    val callback by rememberUpdatedState(onCitation)
    val codeForeground = VerdeColors.Heading1
    val blocks = remember(content, colors, codeForeground) { markdownBlocks(content.nodes, MdStyle(colors.primary, colors.surfaceVariant, codeForeground), onCitation = { callback(it) }) }
    val capped = LocalWindowTier.current.wide && !fullWidth
    Box(Modifier.fillMaxSize().verticalScroll(rememberScrollState()), contentAlignment = Alignment.TopCenter) {
        Box(Modifier.then(if (capped) Modifier.widthIn(max = TRANSCRIPT_TEXT_MAX_WIDTH) else Modifier)
            .fillMaxWidth().padding(16.dp).testTag(FILE_MARKDOWN_FRAME_TAG)) {
            MarkdownBlocks(blocks, model, Modifier.testTag(FILE_MARKDOWN_TAG))
        }
    }
}

@Composable
private fun ImageFile(bitmap: ImageBitmap) {
    var scale by remember { mutableFloatStateOf(1f) }
    var offset by remember { mutableStateOf(Offset.Zero) }
    Box(Modifier.fillMaxSize().clipToBounds().pointerInput(Unit) {
        detectTransformGestures { _, pan, zoom, _ ->
            scale = (scale * zoom).coerceIn(1f, 8f)
            offset = if (scale == 1f) Offset.Zero else offset + pan
        }
    }, contentAlignment = Alignment.Center) {
        Image(bitmap, contentDescription = "Image", contentScale = ContentScale.Fit,
            modifier = Modifier.fillMaxSize().testTag(FILE_IMAGE_TAG).graphicsLayer {
                scaleX = scale; scaleY = scale; translationX = offset.x; translationY = offset.y
            })
    }
}

/**
 * SVG can carry scripts, so it is shown the way browsers show `<img>` SVG: inside a WebView with
 * JavaScript, network and file access off, as a data URI in an `<img>` (never parsed as a
 * document) under a CSP that only allows that image.
 */
@Composable
private fun SvgFile(base64: String) {
    val background = MaterialTheme.colorScheme.background
    val html = remember(base64, background) {
        val color = String.format("#%06X", background.toArgb() and 0xFFFFFF)
        "<!doctype html><html><head><meta charset=\"utf-8\">" +
            "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src data:; style-src 'unsafe-inline'\">" +
            "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1, maximum-scale=8\">" +
            "<style>html,body{margin:0;height:100%;background:$color}" +
            "body{display:flex;align-items:center;justify-content:center}" +
            // Most SVGs assume a white page (dark ink, no background): back the image like a PDF page.
            "img{max-width:100%;max-height:100%;object-fit:contain;background:#fff}</style></head>" +
            "<body><img alt=\"\" src=\"data:image/svg+xml;base64,$base64\"></body></html>"
    }
    AndroidView(
        modifier = Modifier.fillMaxSize().testTag(FILE_SVG_TAG),
        factory = { context ->
            WebView(context).apply {
                settings.javaScriptEnabled = false
                settings.allowFileAccess = false
                settings.allowContentAccess = false
                settings.blockNetworkLoads = true
                settings.builtInZoomControls = true
                settings.displayZoomControls = false
                setBackgroundColor(background.toArgb())
            }
        },
        update = { view ->
            if (view.tag != html) { view.tag = html; view.loadDataWithBaseURL(null, html, "text/html", "utf-8", null) }
        },
        onRelease = { it.destroy() },
    )
}

@Composable
private fun PdfFile(document: PdfDocument) {
    BoxWithConstraints(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surfaceVariant)) {
        val widthPx = with(LocalDensity.current) { (maxWidth - 16.dp).roundToPx() }
        LazyColumn(Modifier.fillMaxSize().testTag(FILE_PDF_TAG), contentPadding = PaddingValues(8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)) {
            items(document.pageCount, key = { it }) { index ->
                // Pages render lazily as they scroll in and are dropped when they leave.
                val page by produceState<ImageBitmap?>(null, document, index, widthPx) { value = document.render(index, widthPx) }
                Box(Modifier.fillMaxWidth().aspectRatio(document.aspect(index).coerceIn(0.1f, 10f))
                    .background(androidx.compose.ui.graphics.Color.White), contentAlignment = Alignment.Center) {
                    page?.let { Image(it, contentDescription = "Page ${index + 1}", Modifier.fillMaxSize(), contentScale = ContentScale.Fit) }
                        ?: CircularProgressIndicator(Modifier.size(24.dp))
                }
            }
        }
    }
}

/** Native decoder, with a seekable memory source; disposal stops playback when leaving the file. */
@Composable
private fun AudioFile(body: dev.verdeai.core.FileBody) {
    val player = remember(body) { MediaPlayer() }
    var ready by remember(body) { mutableStateOf(false) }
    var failed by remember(body) { mutableStateOf(false) }
    var playing by remember(body) { mutableStateOf(false) }
    var position by remember(body) { mutableFloatStateOf(0f) }
    var duration by remember(body) { mutableFloatStateOf(1f) }
    DisposableEffect(player) {
        player.setOnPreparedListener { duration = it.duration.toFloat().coerceAtLeast(1f); ready = true }
        player.setOnCompletionListener { playing = false; position = duration }
        player.setOnErrorListener { _, _, _ -> failed = true; playing = false; true }
        try {
            if (body.audioSource != null) { player.setDataSource(body.audioSource) }
            else if (body.file != null) {
                body.file.inputStream().use { player.setDataSource(it.fd) }
            } else player.setDataSource(object : MediaDataSource() {
                private val bytes = body.bytes
                override fun getSize() = bytes.size.toLong()
                override fun readAt(offset: Long, buffer: ByteArray, start: Int, size: Int): Int {
                    if (offset >= bytes.size) return -1
                    val count = minOf(size, bytes.size - offset.toInt())
                    bytes.copyInto(buffer, start, offset.toInt(), offset.toInt() + count)
                    return count
                }
                override fun close() {}
            })
            player.prepareAsync()
        } catch (_: Exception) { failed = true }
        onDispose { player.release() }
    }
    LaunchedEffect(player, playing) {
        while (playing) { position = player.currentPosition.toFloat(); delay(250) }
    }
    Centered {
        if (failed) SelectionContainer(modifier = Modifier.pointerHoverIcon(PointerIcon.Text)) { Text("Can't play this audio file. Download it to open it in another app.") }
        else {
            Button(enabled = ready, onClick = {
                if (playing) player.pause() else { if (position >= duration) player.seekTo(0); player.start() }
                playing = !playing
            }, modifier = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand)) { Text(if (playing) "Pause" else "Play") }
            Slider(value = position.coerceIn(0f, duration), onValueChange = { position = it; player.seekTo(it.toInt()) },
                valueRange = 0f..duration, enabled = ready, modifier = Modifier.named("Playback position").pointerHoverIcon(PointerIcon.Hand))
            SelectionContainer(modifier = Modifier.pointerHoverIcon(PointerIcon.Text)) { Text("${audioTime(position.toLong())} / ${audioTime(duration.toLong())}") }
        }
    }
}

private fun audioTime(milliseconds: Long): String = "${milliseconds / 60000}:" + ((milliseconds / 1000) % 60).toString().padStart(2, '0')
