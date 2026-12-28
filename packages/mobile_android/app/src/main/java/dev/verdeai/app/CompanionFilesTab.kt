package dev.verdeai.app

import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.verdeai.core.CompanionEntry
import dev.verdeai.core.CompanionFilesView
import dev.verdeai.core.CompanionSharedFile
import dev.verdeai.core.FileCitation
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/*
 * Companion Files tab on Android: the files and media shared in the companion's chat, newest first,
 * in pages (`companion_files`). Rows open what the chat opens for the same thing: the file viewer or
 * player for paths and attached videos, the image viewer for attached images. Thumbnails come from
 * the chat's loaders, for rows on screen only.
 *
 * Read in this order: the pure rules, [FilesTab] (what to ask for and which state to show),
 * [SharedFilesList], [SharedFileRowView], [SharedFileThumbnail].
 */

internal const val COMPANION_FILES = "companion-files"

// ---- Pure rules (unit tested) ----

/** [wire] is the core's `shared_by`. */
internal enum class FilesFilter(val wire: String) {
    All(""), Companion("companion"), User("user");

    fun label(companionName: String) = when (this) { All -> "All"; Companion -> "From $companionName"; User -> "From you" }
    /** Title and detail of the empty list. */
    fun empty(companionName: String): Pair<String, String?> = when (this) {
        All -> "No files yet" to "Files and media shared in this chat show up here."
        Companion -> "Nothing from $companionName yet" to null
        User -> "Nothing from you yet" to null
    }
}

/** What a tap on a row opens. */
internal sealed interface SharedFileOpen {
    /** The file viewer or player on a known device. */
    data class Viewer(val target: MediaTarget) : SharedFileOpen
    /** Several other devices have the path: the chat's link rules ask which one. */
    data class Ask(val citation: FileCitation) : SharedFileOpen
    /** An image a message carries: the chat's image viewer. */
    data class Picture(val target: AttachmentTarget) : SharedFileOpen
}

/** One listed file. [open] is null when it can't be opened; [media] decides on a thumbnail. */
internal data class SharedFileRow(val file: CompanionSharedFile, val open: SharedFileOpen?, val media: MediaKind?) {
    val missing get() = file.state != "available" && file.state != "elsewhere"
}

/** The rows to show, in the host's order. Files only another machine could have are left out unless one is paired. */
internal fun sharedFileRows(files: List<CompanionSharedFile>, hostId: String, workspaceId: String, devices: List<DeviceProjection>): List<SharedFileRow> =
    files.mapNotNull { sharedFileRow(it, hostId, workspaceId, devices) }

private fun sharedFileRow(file: CompanionSharedFile, hostId: String, workspaceId: String, devices: List<DeviceProjection>): SharedFileRow? {
    val media = if (file.kind == "image" || file.mime.startsWith("image/")) MediaKind.Image else mediaKind(file.name)
    val (own, others) = devices.partition { it.hostId == hostId }
    val open: SharedFileOpen? = when {
        file.state == "elsewhere" -> elsewhere(file, hostId, workspaceId, others) ?: return null
        file.state != "available" -> null
        file.kind == "path" -> {
            // Its own host says it has the file: only the workspace it belongs to is looked up.
            val found = resolveFileCitation(FileCitation(file.path), hostId, workspaceId, own) as? FileCitationResolution.Direct
            SharedFileOpen.Viewer(MediaTarget(hostId, found?.workspaceId ?: workspaceId, file.path, own.any { it.isOnline }))
        }
        file.kind == "image" -> file.image_index?.let { SharedFileOpen.Picture(AttachmentTarget(file.workspace_id, file.local_thread_id, file.message_id, it)) }
        // As in the chat, only attached videos have a player; other attachments are just listed.
        file.kind == "attachment" -> attachedVideoPath(file.attachment_id, file.name, file.mime, file.workspace_id, file.local_thread_id)
            ?.let { SharedFileOpen.Viewer(MediaTarget(hostId, file.workspace_id, it, own.any { d -> d.isOnline })) }
        else -> null
    }
    return SharedFileRow(file, open, media)
}

private val DeviceProjection.isOnline get() = row?.view?.phase == "ready"

/** Where another paired device keeps [file]; null when none does, which hides the row. */
private fun elsewhere(file: CompanionSharedFile, hostId: String, workspaceId: String, others: List<DeviceProjection>): SharedFileOpen? {
    if (file.kind != "path") return null
    val citation = FileCitation(file.path)
    return when (val found = resolveFileCitation(citation, hostId, workspaceId, others)) {
        is FileCitationResolution.Ambiguous -> SharedFileOpen.Ask(citation)
        is FileCitationResolution.Direct -> others.find { it.hostId == found.hostId }
            ?.let { SharedFileOpen.Viewer(MediaTarget(it.hostId, found.workspaceId, file.path, it.isOnline)) }
    }
}

/** Who shared it; null when the host doesn't say. */
internal fun sharedFileSender(file: CompanionSharedFile, companionName: String): String? = when (file.shared_by) {
    "companion" -> companionName
    "user" -> "You"
    else -> file.sender_name.ifBlank { null }
}

/** The second line: "Hazel · PNG · 120 KB · 2 h ago · Earlier conversation", without what isn't known. */
internal fun sharedFileDetail(row: SharedFileRow, companionName: String, nowMs: Long): String {
    val file = row.file
    val who = sharedFileSender(file, companionName)
    if (row.missing) return listOfNotNull(who, "No longer available").joinToString(" · ")
    return listOfNotNull(
        who,
        AttachmentSupport.typeBadge(file.mime, file.name).takeIf { it != "FILE" },
        file.size?.let(AttachmentSupport::formatFileSize)?.ifEmpty { null },
        file.shared_at_ms?.let { agoLabel(it, nowMs) },
        "Earlier conversation".takeIf { file.earlier },
    ).joinToString(" · ")
}

/** What a screen reader says: "Image x.png, from Hazel, 2 hours ago". */
internal fun sharedFileLabel(row: SharedFileRow, companionName: String, nowMs: Long): String {
    val file = row.file
    val type = when (row.media) { MediaKind.Image -> "Image"; MediaKind.Video -> "Video"; null -> "File" }
    val who = sharedFileSender(file, companionName)?.let { if (it == "You") "from you" else "from $it" }
    val rest = if (row.missing) listOf("no longer available")
        else listOf(file.shared_at_ms?.let { spokenAgo(it, nowMs) }, "earlier conversation".takeIf { file.earlier })
    return (listOf("$type ${file.name}", who) + rest).filterNotNull().joinToString(", ")
}

/** [agoLabel] in whole words. */
internal fun spokenAgo(thenMs: Long, nowMs: Long): String {
    val minutes = (nowMs - thenMs).coerceAtLeast(0) / 60_000
    fun count(n: Long, unit: String) = "$n $unit${if (n == 1L) "" else "s"} ago"
    return when {
        minutes < 1 -> "just now"
        minutes < 60 -> count(minutes, "minute")
        minutes < 24 * 60 -> count(minutes / 60, "hour")
        else -> count(minutes / (24 * 60), "day")
    }
}

/** Readable text for a failed read; the same wording as iOS. */
internal fun filesErrorText(code: String?): String = when (code) {
    "unsupported" -> FILES_UNSUPPORTED
    "insufficient_scope" -> "This device isn't allowed to do that on the computer."
    "not_found" -> "That companion was removed on another device."
    "offline", "cancelled" -> "Connect to the computer to see shared files."
    "timeout" -> "The computer didn't answer in time. Try again."
    else -> "Couldn't reach the computer. Try again."
}

internal const val FILES_UNSUPPORTED = "Update Verde on this machine to see shared files."

/** The next page is due: the last rows are on screen, or there is nothing to scroll (a page can hold only hidden rows). */
internal fun isNearFilesEnd(lastVisible: Int, shown: Int): Boolean = lastVisible >= shown - FILES_AHEAD
private const val FILES_AHEAD = 6

// ---- Screen ----

@Composable
internal fun FilesTab(
    companion: CompanionModel,
    entry: CompanionEntry,
    hostId: String,
    online: Boolean,
    devices: List<DeviceProjection>,
    /** The chat's link handler, for a path several other devices have. */
    onCitation: (FileCitation) -> Unit,
) {
    val view by companion.files.collectAsState()
    var filter by rememberSaveable(entry.id) { mutableStateOf(FilesFilter.All) }
    val mine = view?.takeIf { it.companion_id == entry.id && it.shared_by == filter.wire }

    // Read when the tab opens. Coming back from an opened file restores this screen with [asked] set,
    // so the pages already loaded and the place in the list stay. Repeats only until the core shows
    // the read (its session may still be starting); the core merges repeated asks.
    val wanted = "${entry.id}/${filter.wire}"
    var asked by rememberSaveable { mutableStateOf<String?>(null) }
    /** The last ask was for a later page, so an error belongs at the end of the list. */
    var askedMore by remember(wanted) { mutableStateOf(false) }
    val refresh = { asked = wanted; askedMore = false; companion.refreshFiles(entry.id, filter.wire) }
    val unread = mine == null || (!mine.loaded && !mine.loading && mine.error == null)
    val wantsFirst = online && view?.supported != false && (asked != wanted || unread)
    LaunchedEffect(wanted, wantsFirst) { while (wantsFirst) { refresh(); delay(ASK_AGAIN_MS) } }

    val rows = remember(mine?.files, hostId, entry.workspace_id, devices) { sharedFileRows(mine?.files.orEmpty(), hostId, entry.workspace_id, devices) }
    val list = rememberSaveable(wanted, saver = LazyListState.Saver) { LazyListState() }
    val lastVisible by remember(list) { derivedStateOf { list.layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: -1 } }
    // Compared with this composition's rows, so a page that just arrived counts before it is laid out.
    val wantsMore = online && mine != null && mine.loaded && mine.has_more && !mine.loading && !mine.loading_more && mine.error == null &&
        isNearFilesEnd(lastVisible, rows.size)
    val more = { askedMore = true; companion.moreFiles(entry.id) }
    LaunchedEffect(wanted, wantsMore) { while (wantsMore) { more(); delay(ASK_AGAIN_MS) } }

    if (view?.supported == false) return FilesNote(FILES_UNSUPPORTED)
    Column(Modifier.fillMaxSize()) {
        FilesFilterChips(entry.displayName, filter) { filter = it }
        when {
            mine != null && mine.loaded && rows.isEmpty() && !mine.has_more && mine.error == null -> {
                val (title, detail) = filter.empty(entry.displayName)
                FilesNote(title, detail)
            }
            mine != null && mine.loaded && (rows.isNotEmpty() || mine.error == null) ->
                if (rows.isEmpty()) FilesSpinner() else SharedFilesList(companion, entry.displayName, mine, rows, list, askedMore, onCitation) { if (askedMore) more() else refresh() }
            mine?.error != null -> FilesError(mine.error.code) { if (mine.loaded && askedMore) more() else refresh() }
            !online -> FilesNote(filesErrorText("offline"))
            else -> FilesSpinner()
        }
    }
}

private const val ASK_AGAIN_MS = 2_000L

@Composable
private fun FilesFilterChips(companionName: String, selected: FilesFilter, onPick: (FilesFilter) -> Unit) {
    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp, vertical = 4.dp).selectableGroup().testTag("files-filters"),
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        FilesFilter.entries.forEach { filter ->
            FilterChip(selected = filter == selected, onClick = { onPick(filter) },
                label = { Text(filter.label(companionName), maxLines = 1, overflow = TextOverflow.Ellipsis) },
                modifier = Modifier.pointerHoverIcon(PointerIcon.Hand).testTag("files-filter-${filter.name}"))
        }
    }
}

@Composable
private fun SharedFilesList(companion: CompanionModel, companionName: String, view: CompanionFilesView, rows: List<SharedFileRow>, list: LazyListState,
    askedMore: Boolean, onCitation: (FileCitation) -> Unit, onRetry: () -> Unit) {
    val now = rememberListNow(false)
    LazyColumn(Modifier.fillMaxSize().testTag(COMPANION_FILES), state = list) {
        val error = view.error
        if (error != null && !askedMore) item(key = "error") { FilesError(error.code, onRetry) }
        items(rows, key = { "file:${it.file.key}" }) { row -> SharedFileRowView(row, companion.sharedImages, companionName, now, onCitation) }
        if (error != null && askedMore) item(key = "more-error") { FilesError(error.code, onRetry) }
        if (view.loading_more) item(key = "more") { FilesSpinner() }
    }
}

@Composable
private fun SharedFileRowView(row: SharedFileRow, images: AttachmentImages, companionName: String, nowMs: Long, onCitation: (FileCitation) -> Unit) {
    val previews = LocalMediaPreviews.current
    val cacheDir = LocalContext.current.cacheDir
    val picture = (row.open as? SharedFileOpen.Picture)?.target
    var viewing by remember(row.file.key) { mutableStateOf(false) }
    val status = picture?.let { images.status[it.key] }
    // Asked for by a tap and refused: say why on the row instead of showing an empty viewer.
    val problem = picture?.takeIf { viewing && (status == ImageStatus.Failed || status == ImageStatus.Unavailable) }
        ?.let { imageProblemText(imageProblem(status!!, images.errors[it.key])) }
    val tap: (() -> Unit)? = when (val open = row.open) {
        null -> null
        is SharedFileOpen.Ask -> ({ onCitation(open.citation) })
        is SharedFileOpen.Picture -> ({ images.request(open.target, cacheDir); viewing = true })
        is SharedFileOpen.Viewer -> ({
            val citation = FileCitation(open.target.path)
            if (previews == null) onCitation(citation) else {
                if (row.media == MediaKind.Video) previews.previews.requestPlay(open.target.path)
                previews.open(open.target, citation)
            }
        })
    }
    val label = sharedFileLabel(row, companionName, nowMs) + (problem?.let { ", $it" } ?: "")
    Row(
        // The tag comes first: [nameOnly] clears what follows it.
        Modifier.fillMaxWidth().testTag("shared-file-${row.file.key}")
            .then(if (tap != null) Modifier.pointerHoverIcon(PointerIcon.Hand).clickable(onClickLabel = "Open", role = Role.Button, onClick = tap) else Modifier)
            .nameOnly(label)
            .alpha(if (row.missing) .55f else 1f)
            .padding(horizontal = 16.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        SharedFileThumbnail(row, images)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(row.file.name, style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
            Text(problem ?: sharedFileDetail(row, companionName, nowMs), style = MaterialTheme.typography.labelMedium, color = VerdeColors.Subtle,
                maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
    }
    if (picture != null && viewing && problem == null) ImageViewer(images.files[picture.key], null, row.file.mime, "Image ${row.file.name}") { viewing = false }
}

/** 56 dp: the picture or poster once it is there, else an icon. Asks only for a row that stays on screen a moment. */
@Composable
private fun SharedFileThumbnail(row: SharedFileRow, images: AttachmentImages) {
    val bitmap = when (val open = row.open) {
        is SharedFileOpen.Picture -> pictureThumbnail(open.target, images)
        is SharedFileOpen.Viewer -> if (row.media != null) fileThumbnail(open.target, row.file) else null
        else -> null
    }
    val video = row.media == MediaKind.Video && !row.missing
    Box(Modifier.size(56.dp).clip(RoundedCornerShape(8.dp)).background(if (video) Color.Black else VerdeColors.PanelMuted), contentAlignment = Alignment.Center) {
        if (bitmap != null) Image(bitmap.asImageBitmap(), contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
        else if (!video) Icon(painterResource(if (row.media == MediaKind.Image) R.drawable.composer_attach else R.drawable.ic_tool_file),
            contentDescription = null, tint = VerdeColors.Muted, modifier = Modifier.size(24.dp))
        if (video) Box(Modifier.size(24.dp).background(Color.Black.copy(alpha = .6f), CircleShape), contentAlignment = Alignment.Center) {
            Icon(Icons.Filled.PlayArrow, contentDescription = null, tint = Color.White, modifier = Modifier.size(16.dp))
        }
    }
}

/** A linked file's or attached video's preview, from the loader behind the chat's tiles (metered limits included). */
@Composable
private fun fileThumbnail(target: MediaTarget, file: CompanionSharedFile): Bitmap? {
    val previews = LocalMediaPreviews.current?.previews ?: return null
    val share = file.message_id.hashCode()
    var preview by remember(target.hostId, target.path, share) { mutableStateOf(previews.cached(target, share)) }
    LaunchedEffect(target.hostId, target.path, share, target.online) {
        if (preview != null || !target.online) return@LaunchedEffect
        delay(SETTLE_MS)
        preview = previews.load(target, share)
    }
    return preview?.bitmap
}

/** An attached image's preview, from the loader and disk cache behind the chat's images. */
@Composable
private fun pictureThumbnail(target: AttachmentTarget, images: AttachmentImages): Bitmap? {
    val cacheDir = LocalContext.current.cacheDir
    LaunchedEffect(target.key) {
        if (images.status[target.key] != null) return@LaunchedEffect
        delay(SETTLE_MS)
        images.request(target, cacheDir)
    }
    val file = images.files[target.key]
    val bitmap by produceState<Bitmap?>(null, file) { value = file?.let { withContext(Dispatchers.IO) { decodeImage(it, null, THUMBNAIL_EDGE_PX) } } }
    return bitmap
}

/** Rows flung past are never fetched. */
private const val SETTLE_MS = 150L
private const val THUMBNAIL_EDGE_PX = 200

// ---- States ----

@Composable
private fun FilesSpinner() {
    Box(Modifier.fillMaxWidth().padding(24.dp).testTag("files-loading"), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
}

@Composable
private fun FilesError(code: String?, onRetry: () -> Unit) {
    Column {
        FilesNote(filesErrorText(code))
        TextButton(onClick = onRetry, modifier = Modifier.padding(horizontal = 12.dp).pointerHoverIcon(PointerIcon.Hand).testTag("files-retry")) { Text("Retry") }
    }
}

@Composable
private fun FilesNote(text: String, detail: String? = null) {
    SelectionContainer(Modifier.fillMaxWidth().padding(24.dp)) {
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(text, color = if (detail == null) VerdeColors.Muted else VerdeColors.Text, style = MaterialTheme.typography.bodyMedium)
            if (detail != null) Text(detail, color = VerdeColors.Muted, style = MaterialTheme.typography.bodyMedium)
        }
    }
}
