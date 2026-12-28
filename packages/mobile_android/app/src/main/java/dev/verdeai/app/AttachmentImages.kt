package dev.verdeai.app

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import androidx.compose.animation.core.*
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.content.FileProvider
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.decodeFromJsonElement
import java.io.File
import java.security.MessageDigest
import java.util.Base64
import java.util.UUID

/*
 * Transcript image previews. Committed images are fetched through the core (`attachment_fetch`,
 * `chat.attachment.read`), written once to the app's private cache, then released from the core;
 * later views read the cached file. Images just attached in the composer show their local bytes.
 * Bytes are never logged.
 */

// ---- Pure rules (unit tested) ----

/** The core's `attachments` key. */
internal fun attachmentKey(workspaceId: String, threadId: String, messageId: String, index: Long) = "$workspaceId|$threadId|$messageId|$index"

/** Where a fetchable attachment lives on the host: its stored message and position. */
internal data class AttachmentTarget(val workspaceId: String, val threadId: String, val messageId: String, val index: Long) {
    val key get() = attachmentKey(workspaceId, threadId, messageId, index)
}

/** Only stored image rows can be fetched: they carry a `message_id` and the image its `index`. */
internal fun attachmentTarget(workspaceId: String, threadId: String, row: ChatRow, attachment: ChatAttachment): AttachmentTarget? {
    if (!attachment.mime.startsWith("image/")) return null
    val message = row.message_id?.takeIf { it.isNotEmpty() } ?: return null
    val index = attachment.index ?: return null
    return AttachmentTarget(workspaceId, threadId, message, index)
}

/** Cache file name: SHA-256 of host + key, so IDs never become paths. */
internal fun attachmentCacheName(hostId: String, key: String): String {
    val digest = MessageDigest.getInstance("SHA-256").digest("$hostId\n$key".toByteArray())
    return digest.joinToString("") { "%02x".format(it) } + ".img"
}

internal enum class ImageStatus { Loading, Ready, Unavailable, Failed }

/** The core's item status for the UI; a missing item is still loading. */
internal fun imageStatus(item: AttachmentItem?): ImageStatus = when (item?.status) {
    "ready" -> ImageStatus.Ready
    "unavailable" -> ImageStatus.Unavailable
    "failed" -> ImageStatus.Failed
    else -> ImageStatus.Loading
}

/** Why a transcript image has no preview, which decides what the chip says and offers. */
internal enum class ImageProblem { HostTooOld, Gone, Transient }

/** RPC codes from a host whose gateway refuses `chat.attachment.read` to a paired phone (an older verde). */
private val HOST_REFUSED_CODES = setOf("forbidden", "insufficient_scope", "method_not_found", "unknown_method", "not_allowed", "unauthorized")

/** The core's settled `error_code` (attachments.zig) and status → what went wrong. */
internal fun imageProblem(status: ImageStatus, code: String?): ImageProblem = when {
    code in HOST_REFUSED_CODES -> ImageProblem.HostTooOld
    code == "not_found" || code == "unavailable" || (code == null && status == ImageStatus.Unavailable) -> ImageProblem.Gone
    else -> ImageProblem.Transient
}

/** The same strings as iOS. Transient failures add a Retry next to theirs. */
internal fun imageProblemText(problem: ImageProblem): String = when (problem) {
    ImageProblem.HostTooOld -> "Update verde on this host to see images"
    ImageProblem.Gone -> "Preview unavailable"
    ImageProblem.Transient -> "Couldn't load image"
}

/** Power-of-two downsampling so the decoded image is at most about [maxPx] on its longer side. */
internal fun sampleSize(width: Int, height: Int, maxPx: Int): Int {
    var sample = 1
    val longest = maxOf(width, height)
    while (longest / (sample * 2) >= maxPx) sample *= 2
    return sample
}

internal fun decodeImage(file: File? = null, bytes: ByteArray? = null, maxPx: Int): Bitmap? = try {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    if (file != null) BitmapFactory.decodeFile(file.path, bounds) else if (bytes != null) BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) null else {
        val options = BitmapFactory.Options().apply { inSampleSize = sampleSize(bounds.outWidth, bounds.outHeight, maxPx) }
        if (file != null) BitmapFactory.decodeFile(file.path, options) else BitmapFactory.decodeByteArray(bytes, 0, bytes!!.size, options)
    }
} catch (_: OutOfMemoryError) { null } catch (_: Exception) { null }

// ---- Loader (one per transcript model) ----

internal class AttachmentImages(
    private val scope: CoroutineScope,
    private val host: () -> CoreHost?,
    private val hostId: () -> String?,
) {
    val status = mutableStateMapOf<String, ImageStatus>()
    val files = mutableStateMapOf<String, File>()
    /** The core's error code for a failed or unavailable item; absent for local failures (timeouts, no host). */
    val errors = mutableStateMapOf<String, String>()

    private fun decode(value: JsonElement?): AttachmentsView? = value?.let {
        try { CoreJson.decodeFromJsonElement<AttachmentsQuery>(it).data } catch (_: Exception) { null }
    }

    /** Shows the cached file, or fetches it once. Repeated calls while loading or ready are no-ops. */
    fun request(target: AttachmentTarget, cacheRoot: File) {
        val key = target.key
        if (status[key] == ImageStatus.Loading || status[key] == ImageStatus.Ready) return
        val file = File(File(cacheRoot, ATTACHMENT_CACHE_DIR), attachmentCacheName(hostId().orEmpty(), key))
        status[key] = ImageStatus.Loading
        errors.remove(key)
        scope.launch {
            if (withContext(Dispatchers.IO) { file.isFile && file.length() > 0 }) {
                files[key] = file
                status[key] = ImageStatus.Ready
                return@launch
            }
            val core = host() ?: run { status[key] = ImageStatus.Failed; return@launch }
            try {
                core.send { n, w -> EventAttachmentFetch(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString(),
                    workspace_id = target.workspaceId, thread_id = target.threadId, message_id = target.messageId, index = target.index) }
            } catch (e: CancellationException) { throw e } catch (_: Exception) { status[key] = ImageStatus.Failed; return@launch }
            val item = withTimeoutOrNull(FETCH_TIMEOUT_MS) {
                flow {
                    emit(try { core.query("attachments") } catch (e: CancellationException) { throw e } catch (_: Exception) { null })
                    emitAll(core.views.map { it["attachments"] })
                }.map { value -> decode(value)?.items?.find { it.key == key } }.first { it != null && it.status != "loading" }
            }
            val outcome = imageStatus(item)
            if (outcome != ImageStatus.Ready) {
                item?.error_code?.let { errors[key] = it }
                status[key] = if (outcome == ImageStatus.Loading) ImageStatus.Failed else outcome
                return@launch
            }
            val written = withContext(Dispatchers.IO) {
                try {
                    val bytes = Base64.getDecoder().decode(item!!.data_base64.orEmpty())
                    file.parentFile?.mkdirs()
                    val partial = File(file.parentFile, file.name + ".part")
                    partial.writeBytes(bytes)
                    partial.renameTo(file)
                } catch (_: Exception) { false }
            }
            // The bytes are on disk now; the core can drop its copy.
            try {
                core.send { n, w -> EventAttachmentRelease(now_ms = n, wall_time_ms = w, intent_id = UUID.randomUUID().toString(), key = key) }
            } catch (e: CancellationException) { throw e } catch (_: Exception) { }
            if (written) { files[key] = file; status[key] = ImageStatus.Ready } else status[key] = ImageStatus.Failed
        }
    }

    companion object { const val FETCH_TIMEOUT_MS = 120_000L }
}

internal const val ATTACHMENT_CACHE_DIR = "attachments"

// ---- UI ----

/** Attachment chips of a transcript row: thumbnails once loaded, the file name always. */
@Composable
internal fun AttachmentStrip(row: ChatRow, ctx: TranscriptContext) {
    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        row.attachments.forEach { a -> AttachmentChip(row, a, ctx) }
    }
}

@Composable
private fun AttachmentChip(row: ChatRow, a: ChatAttachment, ctx: TranscriptContext) {
    val context = LocalContext.current
    val model = ctx.model
    val image = a.mime.startsWith("image/")
    if (!image) {
        AttachedVideo(row, a, ctx) { FileAttachmentChip(a) }
        return
    }
    // Just attached in the composer: the phone already has the bytes.
    val local = model.composer.previewFor(a.local_id)
    val target = if (local == null) attachmentTarget(model.workspaceId, model.threadId, row, a) else null
    val images = model.images
    if (target != null) LaunchedEffect(target.key) { images.request(target, context.cacheDir) }
    val status = when {
        local != null -> ImageStatus.Ready
        target != null -> images.status[target.key] ?: ImageStatus.Loading
        else -> ImageStatus.Unavailable
    }
    val file = target?.let { images.files[it.key] }
    val label = "Image · " + attachmentDisplayName(a.name)
    var viewing by remember { mutableStateOf(false) }
    Surface(color = VerdeColors.PanelAlt, shape = RoundedCornerShape(10.dp)) {
        Column(Modifier.padding(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            when {
                status == ImageStatus.Ready && (local != null || file != null) -> {
                    val bitmap by produceState<Bitmap?>(null, file, local) {
                        value = withContext(Dispatchers.IO) { decodeImage(file, local, THUMBNAIL_PX) }
                    }
                    bitmap?.let { b ->
                        Image(b.asImageBitmap(), contentDescription = label, contentScale = ContentScale.Fit,
                            modifier = Modifier.widthIn(min = 96.dp, max = 160.dp).heightIn(max = 160.dp)
                                .aspectRatio(b.width.toFloat() / b.height.coerceAtLeast(1), matchHeightConstraintsFirst = b.height > b.width)
                                .clip(RoundedCornerShape(8.dp)).clickable(onClickLabel = "View image") { viewing = true })
                    } ?: ImagePlaceholder()
                }
                status == ImageStatus.Loading -> ImagePlaceholder()
                else -> ImageMissing()
            }
            Text(label, style = MaterialTheme.typography.labelMedium)
            if (status == ImageStatus.Unavailable || status == ImageStatus.Failed) {
                // Why there's no preview: an older host refusing the read, an image that's gone, or a
                // hiccup worth retrying.
                val problem = imageProblem(status, target?.let { images.errors[it.key] })
                val retry = target?.takeIf { problem == ImageProblem.Transient }
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(imageProblemText(problem), Modifier.widthIn(max = 160.dp), style = MaterialTheme.typography.labelSmall,
                        color = VerdeColors.Subtle)
                    if (retry != null) NamedButton("Retry", { images.request(retry, context.cacheDir) }, padding = PaddingValues(horizontal = 8.dp))
                }
            }
        }
    }
    if (viewing) ImageViewer(file, local, a.mime, label) { viewing = false }
}

internal const val FILE_ATTACHMENT_CHIP_TAG = "file-attachment-chip"

/** Shared compact badge for non-image file types (PDF, etc.) across transcript and composer chips. */
@Composable
internal fun FileTypeBadge(badge: String) {
    val isPdf = badge.equals("PDF", ignoreCase = true)
    val bg = if (isPdf) VerdeColors.DangerPanel else VerdeColors.PanelMuted
    val fg = if (isPdf) VerdeColors.Danger else VerdeColors.AccentHi
    Surface(color = bg, shape = RoundedCornerShape(6.dp)) {
        Text(
            badge,
            style = MaterialTheme.typography.labelSmall,
            color = fg,
            fontWeight = FontWeight.Bold,
            modifier = Modifier.padding(horizontal = 6.dp, vertical = 4.dp),
        )
    }
}

/** Transcript file chip for non-image attachments (PDFs and future document/file types). */
@Composable
internal fun FileAttachmentChip(a: ChatAttachment) {
    val name = fileAttachmentDisplayName(a.name, a.mime)
    val badge = AttachmentSupport.typeBadge(a.mime, name)
    val size = a.byte_size.toLongOrNull()?.let(AttachmentSupport::formatFileSize).orEmpty()
    val meta = listOf(badge, size).filter { it.isNotEmpty() }.joinToString(" · ")
    Surface(
        color = VerdeColors.PanelAlt,
        shape = RoundedCornerShape(10.dp),
        modifier = Modifier
            .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
            .semantics { contentDescription = "$name, $meta" }
            .testTag(FILE_ATTACHMENT_CHIP_TAG),
    ) {
        Row(
            Modifier.padding(horizontal = 10.dp, vertical = 8.dp).widthIn(max = 240.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            FileTypeBadge(badge)
            SelectionContainer {
                Column(verticalArrangement = Arrangement.spacedBy(1.dp)) {
                    Text(
                        name,
                        style = MaterialTheme.typography.labelMedium,
                        color = VerdeColors.Text,
                        maxLines = 1,
                        overflow = TextOverflow.MiddleEllipsis,
                    )
                    if (meta.isNotEmpty()) {
                        Text(
                            meta,
                            style = MaterialTheme.typography.labelSmall,
                            color = VerdeColors.Subtle,
                            maxLines = 1,
                        )
                    }
                }
            }
        }
    }
}

internal fun fileAttachmentDisplayName(name: String, mime: String): String {
    val base = basename(name.trim())
    if (base.isEmpty() || base.startsWith("verde-attachment:") || name.startsWith("verde-attachment:")) {
        return if (mime.equals("application/pdf", ignoreCase = true)) "Document.pdf" else "Attached file"
    }
    return base
}

private const val THUMBNAIL_PX = 480
private const val VIEWER_PX = 2048

/** The placeholder for an image without a preview: the same box with an image glyph, no shimmer. */
@Composable
private fun ImageMissing() {
    Box(Modifier.size(width = 128.dp, height = 96.dp).clip(RoundedCornerShape(8.dp)).background(VerdeColors.PanelMuted),
        contentAlignment = Alignment.Center) {
        Icon(painterResource(R.drawable.composer_attach), contentDescription = null, tint = VerdeColors.Muted, modifier = Modifier.size(24.dp))
    }
}

/** A soft shimmer while the image loads (static when the UI clock doesn't tick, e.g. in tests). */
@Composable
private fun ImagePlaceholder() {
    val ticking = LocalUiClock.current.ticking
    val alpha = if (!ticking) .5f else rememberInfiniteTransition(label = "Image loading")
        .animateFloat(.3f, .7f, infiniteRepeatable(tween(800), RepeatMode.Reverse), label = "Shimmer").value
    Box(Modifier.size(width = 128.dp, height = 96.dp).clip(RoundedCornerShape(8.dp)).alpha(alpha)
        .background(VerdeColors.PanelMuted).semantics { contentDescription = "Loading image" })
}

/** Full-screen image: pinch to zoom, drag to pan, swipe down (unzoomed) to close, share the cached file. */
@Composable
internal fun ImageViewer(file: File?, local: ByteArray?, mime: String, label: String, onDismiss: () -> Unit) {
    val context = LocalContext.current
    val bitmap by produceState<Bitmap?>(null, file, local) { value = withContext(Dispatchers.IO) { decodeImage(file, local, VIEWER_PX) } }
    var scale by remember { mutableFloatStateOf(1f) }
    var offsetX by remember { mutableFloatStateOf(0f) }
    var offsetY by remember { mutableFloatStateOf(0f) }
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        LiveOverModal()
        Box(Modifier.fillMaxSize().background(Color.Black)) {
            bitmap?.let { b ->
                Image(b.asImageBitmap(), contentDescription = label, contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize()
                        .pointerInput(Unit) {
                            detectTransformGestures { _, pan, zoom, _ ->
                                scale = (scale * zoom).coerceIn(1f, 6f)
                                if (scale > 1f) { offsetX += pan.x; offsetY += pan.y }
                                else {
                                    offsetX = 0f
                                    offsetY = (offsetY + pan.y).coerceAtLeast(0f)
                                    if (offsetY > size.height * .2f) onDismiss()
                                }
                            }
                        }
                        .graphicsLayer(scaleX = scale, scaleY = scale, translationX = offsetX, translationY = offsetY))
            } ?: CircularProgressIndicator(Modifier.align(Alignment.Center))
            Row(Modifier.align(Alignment.TopEnd).statusBarsPadding().padding(8.dp)) {
                if (file != null) IconButton(onClick = { shareImage(context, file, mime) }, modifier = Modifier.named("Share image")) {
                    Icon(Icons.Filled.Share, contentDescription = null, tint = Color.White)
                }
                IconButton(onClick = onDismiss, modifier = Modifier.named("Close image")) { Icon(Icons.Filled.Close, contentDescription = null, tint = Color.White) }
            }
        }
    }
}

private fun shareImage(context: Context, file: File, mime: String) {
    try {
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.files", file)
        val send = Intent(Intent.ACTION_SEND).setType(mime.ifEmpty { "image/*" }).putExtra(Intent.EXTRA_STREAM, uri)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        context.startActivity(Intent.createChooser(send, "Share image").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    } catch (_: Exception) { }
}

/**
 * A6-3: what an attachment is called on screen: its file name, or "Photo" when the name is only an
 * internal reference ("verde-attachment:<id>") or a photo picker's numeric id ("1000000025.jpg").
 */
internal fun attachmentDisplayName(name: String): String {
    val base = basename(name.trim())
    if (base.isEmpty() || base.startsWith("verde-attachment:") || name.startsWith("verde-attachment:")) return "Photo"
    if (Regex("^\\d+(\\.(jpe?g|png|gif|webp|heic|heif))?$", RegexOption.IGNORE_CASE).matches(base)) return "Photo"
    return base
}
