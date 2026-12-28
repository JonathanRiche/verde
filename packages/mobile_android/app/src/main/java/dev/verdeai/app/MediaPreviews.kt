package dev.verdeai.app

import android.content.Context
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.media.MediaMetadataRetriever
import android.net.ConnectivityManager
import android.util.LruCache
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModel
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import java.nio.ByteBuffer

/*
 * Previews of images and videos a message links to (absolute, workspace-relative and backticked
 * paths). The inline link stays; a strip of tiles under the message opens the same file viewer.
 * Bytes come from the viewer's authenticated `file_open`, so the host's access rules decide.
 * Decoded thumbnails stay in memory only. The rules match iOS (reports/media-previews/plan.md).
 */

// ---- Pure rules (unit tested) ----

internal enum class MediaKind { Image, Video }

private val PREVIEW_IMAGE_EXTS = setOf("png", "jpg", "jpeg", "webp", "gif", "bmp")
/** Containers both Android and iOS play. */
internal val VIDEO_EXTS = setOf("mp4", "m4v", "mov")
internal const val MAX_PREVIEWS_PER_MESSAGE = 12
private const val MB = 1024L * 1024

internal fun mediaKind(path: String): MediaKind? = when (fileExtension(path)) {
    in PREVIEW_IMAGE_EXTS -> MediaKind.Image
    in VIDEO_EXTS -> MediaKind.Video
    else -> null
}

/** Distinct media files a rendered message links to, in order. Fenced code carries no citations. */
internal fun mediaCitations(nodes: List<MarkdownNode>): List<FileCitation> {
    val found = LinkedHashMap<String, FileCitation>()
    fun walk(node: MarkdownNode) {
        if (found.size >= MAX_PREVIEWS_PER_MESSAGE) return
        node.citation?.let { if (mediaKind(it.path) != null) found.putIfAbsent(it.path, FileCitation(it.path)) }
        node.children.forEach(::walk)
    }
    nodes.forEach(::walk)
    return found.values.toList()
}

internal fun imagePreviewLimit(metered: Boolean) = if (metered) 4 * MB else 16 * MB
/** Bytes a poster may read; a video itself streams only once played. */
internal fun posterBudget(metered: Boolean) = if (metered) 1 * MB else 4 * MB

/** `m:ss`, or `h:mm:ss` from an hour. */
internal fun videoDuration(milliseconds: Long): String {
    val seconds = milliseconds / 1000
    val tail = (seconds % 60).toString().padStart(2, '0')
    return if (seconds < 3600) "${seconds / 60}:$tail" else "${seconds / 3600}:${((seconds / 60) % 60).toString().padStart(2, '0')}:$tail"
}

/** Tile width for the fixed 160 dp height. */
internal fun previewWidth(aspect: Float): Float = (PREVIEW_HEIGHT * aspect).coerceIn(96f, 240f)
private const val PREVIEW_HEIGHT = 160f

/** Where a link opens: a host, its workspace and the absolute path there. */
internal data class MediaTarget(val hostId: String, val workspaceId: String, val path: String, val online: Boolean)

/**
 * The file a tap on [citation] would open. When several devices share the path, the device the
 * message came from wins; without it there is no preview and the link still asks.
 */
internal fun mediaTarget(citation: FileCitation, origin: MediaOrigin, devices: List<DeviceProjection>): MediaTarget? {
    val (host, workspace) = when (val resolved = resolveFileCitation(citation, origin.hostId, origin.workspaceId, devices)) {
        is FileCitationResolution.Direct -> (resolved.hostId ?: return null) to resolved.workspaceId
        is FileCitationResolution.Ambiguous ->
            resolved.candidates.firstOrNull { it.hostId == origin.hostId }?.let { it.hostId to it.workspaceId } ?: return null
    }
    val device = devices.find { it.hostId == host } ?: return null
    val root = device.workspaces?.items?.find { it.workspace_id == workspace }?.path
    val path = resolveFilePath(citation.path, root) ?: return null
    return MediaTarget(host, workspace, path, device.row?.view?.phase == "ready")
}

/** The host and workspace a rendered message belongs to. */
internal data class MediaOrigin(val hostId: String?, val workspaceId: String)

internal const val ATTACHMENT_REFERENCE = "verde-attachment:"
private val VIDEO_MIMES = mapOf("video/mp4" to "mp4", "video/x-m4v" to "m4v", "video/quicktime" to "mov")

/**
 * The viewer path of a video the user attached: `verde-attachment:<workspace>/<chat>/<id>/<name>`.
 * The host looks it up by chat and id; the name only carries its type and title. Null when the
 * attachment isn't a playable video of a sent message, which keeps the plain file chip.
 */
internal fun attachedVideoPath(row: ChatRow, a: ChatAttachment, workspaceId: String, threadId: String): String? {
    if (row.role != "user" || row.message_id == null) return null
    val id = a.reference?.removePrefix(ATTACHMENT_REFERENCE)?.takeIf { it != a.reference } ?: return null
    return attachedVideoPath(id, a.name, a.mime, workspaceId, threadId)
}

/** The same for an attachment known by its [id], such as a companion's shared file. */
internal fun attachedVideoPath(id: String, fileName: String, mime: String, workspaceId: String, threadId: String): String? {
    if (workspaceId.isEmpty() || threadId.isEmpty() || !Regex("[0-9a-f]{32}").matches(id)) return null
    val name = fileAttachmentDisplayName(fileName, mime).replace('/', '_')
    val type = VIDEO_MIMES[mime.lowercase()]
    val titled = when {
        type == null && !mime.equals("application/octet-stream", true) -> return null
        mediaKind(name) == MediaKind.Video -> name
        type != null -> "$name.$type"
        else -> return null
    }
    return "$ATTACHMENT_REFERENCE$workspaceId/$threadId/$id/$titled"
}

// ---- Loader ----

internal sealed interface MediaPreview {
    val bitmap: Bitmap? get() = null
    data class Picture(override val bitmap: Bitmap) : MediaPreview
    /** [bitmap] is null when the poster could not be read within its budget. */
    data class Video(override val bitmap: Bitmap?, val durationMs: Long?) : MediaPreview
    /** Over the metered-data limit: loads when tapped. */
    data object TapToLoad : MediaPreview
    data object Missing : MediaPreview
}

/** Loads, bounds and remembers previews for every chat; dropped with the app's process. */
internal class MediaPreviews(private val hosts: HostsModel, private val metered: () -> Boolean) : ViewModel() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val cache = object : LruCache<String, MediaPreview>(CACHE_BYTES) {
        override fun sizeOf(key: String, value: MediaPreview) = 256 + (value.bitmap?.allocationByteCount ?: 0)
    }
    private val misses = LruCache<String, Long>(256)
    private val loading = HashMap<String, Deferred<MediaPreview>>()
    private val slots = HashMap<String, Semaphore>()
    /** The path whose tile was just tapped to play; the viewer takes it once. */
    private var playRequest: String? = null

    fun requestPlay(path: String) { playRequest = path }
    fun takePlay(path: String?): Boolean = (path != null && playRequest == path).also { if (it) playRequest = null }

    fun cached(target: MediaTarget, message: Int): MediaPreview? = cache[key(target, message)]

    suspend fun load(target: MediaTarget, message: Int, force: Boolean = false): MediaPreview {
        val key = key(target, message)
        cache[key]?.let { if (!force || it != MediaPreview.TapToLoad) return it }
        misses[key]?.let { if (System.currentTimeMillis() - it < MISS_MS) return MediaPreview.Missing }
        val job = loading.getOrPut(key) {
            scope.async(start = CoroutineStart.LAZY) {
                try { slots.getOrPut(target.hostId) { Semaphore(2) }.withPermit { fetch(target, key, force) } }
                finally { loading.remove(key) }
            }
        }
        return job.await()
    }

    private suspend fun fetch(target: MediaTarget, key: String, force: Boolean): MediaPreview {
        val host = hosts.currentCoreOrNull(target.hostId) ?: return MediaPreview.Missing
        val onMetered = metered() && !force
        val video = mediaKind(target.path) == MediaKind.Video
        val body = try {
            fetchFile(host, target.path, if (video) FileKind.audio else FileKind.file, imagePreviewLimit(onMetered), FETCH_MS)
        } catch (e: CancellationException) { throw e } catch (_: Exception) { return MediaPreview.Missing }
        val preview = when {
            body is FileBody && video -> poster(body, posterBudget(onMetered))
            body is FileBody -> withContext(Dispatchers.IO) { body.use { thumbnail(it.bytes) } }?.let { MediaPreview.Picture(it) } ?: MediaPreview.Missing
            body is FileViewState && body.problem == FileProblem.TooLarge && onMetered -> MediaPreview.TapToLoad
            // Offline, busy or timed out: try again the next time the tile appears.
            body is FileViewState && body.retryable -> return MediaPreview.Missing
            else -> MediaPreview.Missing
        }
        if (preview == MediaPreview.Missing) misses.put(key, System.currentTimeMillis()) else cache.put(key, preview)
        return preview
    }

    /** First frame and duration through budgeted ranged reads. A host without ranges gives a plain tile. */
    private suspend fun poster(body: FileBody, budget: Long): MediaPreview = coroutineScope {
        val source = body.audioSource as? RangeAudioSource
        source?.budget = budget
        val watchdog = launch { delay(FETCH_MS); body.close() }
        try {
            withContext(Dispatchers.IO) {
                val retriever = MediaMetadataRetriever()
                try {
                    if (source != null) retriever.setDataSource(source)
                    else body.file?.let { retriever.setDataSource(it.path) } ?: return@withContext MediaPreview.Video(null, null)
                    val duration = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()?.takeIf { it > 0 }
                    val frame = try {
                        retriever.getScaledFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, THUMBNAIL_EDGE, THUMBNAIL_EDGE)
                    } catch (_: Exception) { null }
                    MediaPreview.Video(frame, duration)
                } catch (_: Exception) { MediaPreview.Video(null, null) }
                finally { runCatching { retriever.release() } }
            }
        } finally { watchdog.cancel(); body.close() }
    }

    /** A signed-out device's thumbnails go with it. */
    fun forget(hostId: String) {
        for (key in cache.snapshot().keys) if (key.startsWith("$hostId\n")) cache.remove(key)
        for (key in misses.snapshot().keys) if (key.startsWith("$hostId\n")) misses.remove(key)
    }

    override fun onCleared() { scope.cancel(); cache.evictAll() }

    private fun key(target: MediaTarget, message: Int) = "${target.hostId}\n${target.path}\n$message"

    companion object {
        private const val CACHE_BYTES = 24 * 1024 * 1024
        private const val MISS_MS = 60_000L
        private const val FETCH_MS = 30_000L
        private const val THUMBNAIL_EDGE = 480

        /** Decodes at about [THUMBNAIL_EDGE], turned the way the camera held it. */
        internal fun thumbnail(bytes: ByteArray): Bitmap? = try {
            ImageDecoder.decodeBitmap(ImageDecoder.createSource(ByteBuffer.wrap(bytes))) { decoder, info, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                decoder.setTargetSampleSize(sampleSize(info.size.width, info.size.height, THUMBNAIL_EDGE))
            }
        } catch (_: Exception) { null } catch (_: OutOfMemoryError) { null }

        fun isMetered(context: Context): Boolean =
            context.getSystemService(ConnectivityManager::class.java)?.isActiveNetworkMetered != false
    }
}

// ---- UI ----

/** What a message needs to preview its files; absent outside the app shell (no previews). */
internal class MediaPreviewHost(
    val previews: MediaPreviews,
    val devices: List<DeviceProjection>,
    val open: (MediaTarget, FileCitation) -> Unit,
)
internal val LocalMediaPreviews = staticCompositionLocalOf<MediaPreviewHost?> { null }

internal const val MEDIA_STRIP_TAG = "media-preview-strip"

@Composable
internal fun MediaPreviewStrip(citations: List<FileCitation>, origin: MediaOrigin, message: Int) {
    val host = LocalMediaPreviews.current ?: return
    val targets = remember(citations, origin, host.devices) {
        citations.mapNotNull { c -> mediaTarget(c, origin, host.devices)?.let { c to it } }.distinctBy { (_, t) -> t.hostId to t.path }
    }
    // Files that turned out not to exist or not to be readable: only their inline link remains.
    val missing = remember(message) { mutableStateMapOf<String, Boolean>() }
    val shown = targets.filter { (_, t) -> missing[t.path] != true && (t.online || host.previews.cached(t, message) != null) }
    if (shown.isEmpty()) return
    LazyRow(Modifier.padding(top = 6.dp).testTag(MEDIA_STRIP_TAG), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        items(shown, key = { (_, t) -> t.hostId + "\n" + t.path }) { (citation, target) ->
            MediaTile(target, message, host, onMissing = { missing[target.path] = true }) { host.open(target, citation) }
        }
    }
}

/** An attached video's tile, or [chip] until its host (which may be older) proves it can play it. */
@Composable
internal fun AttachedVideo(row: ChatRow, a: ChatAttachment, ctx: TranscriptContext, chip: @Composable () -> Unit) {
    val host = LocalMediaPreviews.current
    val model = ctx.model
    val origin = model.mediaOrigin
    val path = remember(row.role, row.message_id, a, model.workspaceId, model.threadId) { attachedVideoPath(row, a, model.workspaceId, model.threadId) }
    val device = host?.devices?.find { it.hostId == origin?.hostId }
    if (host == null || path == null || device == null) return chip()
    val target = MediaTarget(device.hostId, model.workspaceId, path, device.row?.view?.phase == "ready")
    var ready by remember(target.hostId, path) { mutableStateOf(host.previews.cached(target, 0) != null) }
    LaunchedEffect(target.hostId, path, target.online) {
        if (!ready && target.online) ready = host.previews.load(target, 0) is MediaPreview.Video
    }
    if (ready) MediaTile(target, 0, host, onMissing = { ready = false }) { host.open(target, FileCitation(path)) } else chip()
}

@Composable
private fun MediaTile(target: MediaTarget, message: Int, host: MediaPreviewHost, onMissing: () -> Unit, onOpen: () -> Unit) {
    val previews = host.previews
    var preview by remember(target.path, message) { mutableStateOf(previews.cached(target, message)) }
    var force by remember(target.path, message) { mutableStateOf(false) }
    LaunchedEffect(target.hostId, target.path, message, target.online, force) {
        if (preview != null && !(force && preview == MediaPreview.TapToLoad)) return@LaunchedEffect
        if (!target.online) return@LaunchedEffect
        if (force) preview = null
        val next = previews.load(target, message, force)
        if (next == MediaPreview.Missing) onMissing() else preview = next
    }
    val name = basename(target.path)
    val video = mediaKind(target.path) == MediaKind.Video
    val duration = (preview as? MediaPreview.Video)?.durationMs?.let(::videoDuration)
    val tapToLoad = preview == MediaPreview.TapToLoad
    val label = when {
        tapToLoad -> "Load image $name"
        video -> "Play video $name" + (duration?.let { ", $it" } ?: "")
        else -> "Image $name"
    }
    val tap = {
        if (tapToLoad) force = true else {
            if (video) previews.requestPlay(target.path)
            onOpen()
        }
    }
    Surface(color = VerdeColors.PanelAlt, shape = RoundedCornerShape(10.dp),
        modifier = Modifier.clip(RoundedCornerShape(10.dp)).pointerHoverIcon(PointerIcon.Hand).clickable(role = Role.Button, onClick = tap)
            .clearAndSetSemantics { contentDescription = label; role = Role.Button; onClick { tap(); true } }) {
        val bitmap = preview?.bitmap
        val width = previewWidth(bitmap?.let { it.width.toFloat() / it.height.coerceAtLeast(1) } ?: (if (video) 1.5f else 0.8f)).dp
        Column(Modifier.padding(6.dp).width(width), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Box(Modifier.fillMaxWidth().height(PREVIEW_HEIGHT.dp).clip(RoundedCornerShape(8.dp)).background(if (video) Color.Black else VerdeColors.PanelMuted),
                contentAlignment = Alignment.Center) {
                if (bitmap != null) Image(bitmap.asImageBitmap(), contentDescription = null, contentScale = ContentScale.Fit, modifier = Modifier.fillMaxSize())
                if (tapToLoad) Text("Tap to load", style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
                if (video) {
                    Box(Modifier.size(44.dp).background(Color.Black.copy(alpha = .6f), CircleShape), contentAlignment = Alignment.Center) {
                        Icon(Icons.Filled.PlayArrow, contentDescription = null, tint = Color.White, modifier = Modifier.size(28.dp))
                    }
                    if (duration != null) Text(duration, Modifier.align(Alignment.BottomEnd).padding(6.dp)
                        .background(Color.Black.copy(alpha = .7f), RoundedCornerShape(4.dp)).padding(horizontal = 5.dp, vertical = 1.dp),
                        style = MaterialTheme.typography.labelSmall, color = Color.White)
                }
            }
            Text(name, style = MaterialTheme.typography.labelMedium, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
        }
    }
}
