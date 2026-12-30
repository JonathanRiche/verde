package dev.verdeai.app

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import dev.verdeai.core.CoreHost
import dev.verdeai.core.EventDraftAttachmentChunk
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.util.Base64
import java.util.Locale
import java.util.UUID

/**
 * Supported non-text attachment kinds. Designed as a single extensible registry so future
 * document/data formats (e.g. text/plain, CSV, office docs) plug in by adding an entry here.
 */
internal enum class AttachmentKind(val badge: String) {
    IMAGE("IMG"),
    PDF("PDF"),
}

internal object AttachmentSupport {
    /** 25 MiB per-file ceiling shared with client_core and daemon file staging. */
    const val MAX_FILE_BYTES: Long = 25L * 1024L * 1024L
    const val MAX_ITEMS: Int = ComposerModel.MAX_IMAGES
    /** All attachments of one draft together, as client_core allows. */
    const val MAX_DRAFT_BYTES: Long = 100L * 1024L * 1024L
    /** Chunk size for `draft_attachment_chunk` (1 MiB raw -> ~1.33 MiB base64, well under 12 MiB FFI cap). */
    const val STAGE_CHUNK_BYTES: Int = 1024 * 1024
    /** Inline threshold: attachments larger than this stream via `draft_attachment_chunk`. */
    const val INLINE_THRESHOLD_BYTES: Int = 512 * 1024

    private val PDF_MIMES = setOf("application/pdf", "application/x-pdf")
    private val GENERIC_MIMES = setOf("", "*/*", "application/octet-stream")
    private val IMAGE_EXTENSIONS = setOf("jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "bmp")

    fun classify(mime: String?, name: String): AttachmentKind? {
        val cleanMime = mime?.substringBefore(';')?.trim()?.lowercase(Locale.ROOT).orEmpty()
        val ext = name.substringAfterLast('.', "").lowercase(Locale.ROOT)
        if (cleanMime.startsWith("image/")) return AttachmentKind.IMAGE
        if (cleanMime in PDF_MIMES) return AttachmentKind.PDF
        if (cleanMime in GENERIC_MIMES) {
            if (ext == "pdf") return AttachmentKind.PDF
            if (ext in IMAGE_EXTENSIONS) return AttachmentKind.IMAGE
        }
        return null
    }

    fun canonicalMime(kind: AttachmentKind, reported: String?, name: String): String = when (kind) {
        AttachmentKind.IMAGE -> "image/jpeg"
        AttachmentKind.PDF -> "application/pdf"
    }

    fun typeBadge(mime: String, name: String): String {
        val cleanMime = mime.substringBefore(';').trim().lowercase(Locale.ROOT)
        if (cleanMime in PDF_MIMES) return "PDF"
        val ext = name.substringAfterLast('.', "").trim().uppercase(Locale.ROOT)
        if (ext.isNotEmpty() && ext.length <= 6 && ext.all { it.isLetterOrDigit() }) return ext
        return cleanMime.substringAfter('/', "").uppercase(Locale.ROOT).take(6).ifEmpty { "FILE" }
    }

    fun formatFileSize(bytes: Long): String {
        if (bytes <= 0L) return ""
        return when {
            bytes < 1024L -> "$bytes B"
            bytes < 1024L * 1024L -> "${(bytes + 512L) / 1024L} KB"
            else -> String.format(Locale.US, "%.1f MB", bytes.toDouble() / (1024.0 * 1024.0))
        }
    }
}

internal enum class ShareRejectReason {
    TOO_LARGE,
    UNSUPPORTED_TYPE,
    UNREADABLE,
    TOO_MANY,
}

internal data class ShareIssue(val name: String, val reason: ShareRejectReason)

internal data class StagedShareItem(
    val id: String,
    val name: String,
    val mime: String,
    val kind: AttachmentKind,
    val byteSize: Long,
    val file: File?,
    val inlineBytes: ByteArray? = null,
) {
    fun readBytes(): ByteArray = inlineBytes ?: file?.readBytes() ?: ByteArray(0)
}

internal data class ShareBatch(
    val id: String,
    val items: List<StagedShareItem>,
    val issues: List<ShareIssue>,
    val initialText: String,
    val directory: File? = null,
) {
    fun cleanup() {
        directory?.deleteRecursively()
    }
}

internal data class RawShareIntent(
    val uris: List<Uri>,
    val mimeType: String?,
    val text: String,
)

/**
 * Extracts shared streams and optional caption text from an Android ACTION_SEND /
 * ACTION_SEND_MULTIPLE intent and strips the extras so configuration changes never replay it.
 */
internal fun extractShareIntent(incoming: Intent?): RawShareIntent? {
    if (incoming == null) return null
    val action = incoming.action
    if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return null
    val uris = LinkedHashSet<Uri>()
    if (action == Intent.ACTION_SEND) {
        parcelableExtra<Uri>(incoming, Intent.EXTRA_STREAM)?.let(uris::add)
    } else {
        parcelableArrayListExtra<Uri>(incoming, Intent.EXTRA_STREAM)?.forEach(uris::add)
    }
    incoming.clipData?.let { clip ->
        for (i in 0 until clip.itemCount) {
            clip.getItemAt(i).uri?.let(uris::add)
        }
    }
    val text = incoming.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()?.trim().orEmpty()
        .ifEmpty { incoming.getCharSequenceExtra(Intent.EXTRA_SUBJECT)?.toString()?.trim().orEmpty() }
    val mime = incoming.type
    incoming.removeExtra(Intent.EXTRA_STREAM)
    incoming.removeExtra(Intent.EXTRA_TEXT)
    incoming.removeExtra(Intent.EXTRA_SUBJECT)
    incoming.clipData = null
    if (uris.isEmpty()) return null
    return RawShareIntent(uris.toList(), mime, text)
}

@Suppress("DEPRECATION")
private inline fun <reified T> parcelableExtra(intent: Intent, name: String): T? =
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) intent.getParcelableExtra(name, T::class.java)
    else intent.getParcelableExtra(name) as? T

@Suppress("DEPRECATION")
private inline fun <reified T> parcelableArrayListExtra(intent: Intent, name: String): List<T>? =
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) intent.getParcelableArrayListExtra(name, T::class.java)
    else intent.getParcelableArrayListExtra(name)

internal fun formatShareIssues(issues: List<ShareIssue>): String? {
    if (issues.isEmpty()) return null
    val parts = mutableListOf<String>()
    val tooLarge = issues.filter { it.reason == ShareRejectReason.TOO_LARGE }
    val unsupported = issues.filter { it.reason == ShareRejectReason.UNSUPPORTED_TYPE }
    val unreadable = issues.filter { it.reason == ShareRejectReason.UNREADABLE }
    val tooMany = issues.filter { it.reason == ShareRejectReason.TOO_MANY }
    if (tooLarge.size == 1) parts += "${tooLarge[0].name} is over the 25 MB limit."
    else if (tooLarge.size > 1) parts += "${tooLarge.size} files are over the 25 MB limit."
    if (unsupported.size == 1) parts += "${unsupported[0].name} isn't supported yet (images and PDFs only)."
    else if (unsupported.size > 1) parts += "${unsupported.size} files aren't supported yet (images and PDFs only)."
    if (unreadable.size == 1) parts += "Couldn't read ${unreadable[0].name}."
    else if (unreadable.size > 1) parts += "Couldn't read ${unreadable.size} files."
    if (tooMany.isNotEmpty()) parts += "Up to ${AttachmentSupport.MAX_ITEMS} files can be shared at once."
    return parts.joinToString(" ")
}

private const val SHARE_CACHE_DIR = "shared"
private const val SHARE_STALE_MS = 24L * 60L * 60L * 1000L

/**
 * Copies shared content:// URIs into a private cache batch while the activity holds temporary
 * read permission, validating types (images + PDFs) and enforcing the 25 MB per-file limit.
 */
internal suspend fun stageShareIntent(context: Context, request: RawShareIntent): ShareBatch =
    withContext(Dispatchers.IO) {
        val root = File(context.cacheDir, SHARE_CACHE_DIR).apply { mkdirs() }
        pruneStaleShareDirs(root)
        val batchId = UUID.randomUUID().toString()
        val batchDir = File(root, batchId).apply { mkdirs() }
        val resolver = context.contentResolver
        val items = mutableListOf<StagedShareItem>()
        val issues = mutableListOf<ShareIssue>()

        val capped = request.uris.take(AttachmentSupport.MAX_ITEMS)
        if (request.uris.size > capped.size) {
            issues += ShareIssue("", ShareRejectReason.TOO_MANY)
        }

        for ((index, uri) in capped.withIndex()) {
            val rawName = queryDisplayName(resolver, uri) ?: uri.lastPathSegment?.substringAfterLast('/')
            val safeName = ImageAttachments.fileName(rawName)
            val resolvedMime = try { resolver.getType(uri) } catch (_: Exception) { null }
                ?: request.mimeType?.takeUnless { it == "*/*" }
            val kind = AttachmentSupport.classify(resolvedMime, safeName)
            if (kind == null) {
                issues += ShareIssue(safeName, ShareRejectReason.UNSUPPORTED_TYPE)
                continue
            }
            when (kind) {
                AttachmentKind.IMAGE -> {
                    val prepared = ImageAttachments.prepare(context, listOf(uri), anyFile = false)
                    val img = prepared.items.firstOrNull() as? PickedImage
                    if (img != null) {
                        val outFile = File(batchDir, "img-$index.jpg")
                        outFile.writeBytes(img.bytes)
                        items += StagedShareItem(
                            id = "img-${UUID.randomUUID()}",
                            name = img.name,
                            mime = img.mime,
                            kind = AttachmentKind.IMAGE,
                            byteSize = img.bytes.size.toLong(),
                            file = outFile,
                            inlineBytes = img.bytes,
                        )
                    } else if (prepared.tooLarge > 0) {
                        issues += ShareIssue(safeName, ShareRejectReason.TOO_LARGE)
                    } else {
                        issues += ShareIssue(safeName, ShareRejectReason.UNREADABLE)
                    }
                }
                AttachmentKind.PDF -> {
                    val stated = queryFileSize(resolver, uri)
                    if (stated != null && stated > AttachmentSupport.MAX_FILE_BYTES) {
                        issues += ShareIssue(safeName, ShareRejectReason.TOO_LARGE)
                        continue
                    }
                    val targetName = if (safeName.lowercase(Locale.ROOT).endsWith(".pdf")) safeName else "$safeName.pdf"
                    val outFile = File(batchDir, "file-$index.pdf")
                    val copied = copyUriBounded(resolver, uri, outFile, AttachmentSupport.MAX_FILE_BYTES)
                    when {
                        copied == COPY_TOO_LARGE -> {
                            outFile.delete()
                            issues += ShareIssue(targetName, ShareRejectReason.TOO_LARGE)
                        }
                        copied <= 0L -> {
                            outFile.delete()
                            issues += ShareIssue(targetName, ShareRejectReason.UNREADABLE)
                        }
                        else -> items += StagedShareItem(
                            id = "file-${UUID.randomUUID()}",
                            name = targetName,
                            mime = AttachmentSupport.canonicalMime(kind, resolvedMime, targetName),
                            kind = kind,
                            byteSize = copied,
                            file = outFile,
                        )
                    }
                }
            }
        }
        ShareBatch(batchId, items, issues, request.text, batchDir)
    }

private const val COPY_TOO_LARGE = -2L
private const val COPY_ERROR = -1L

internal fun copyUriBounded(resolver: ContentResolver, uri: Uri, dest: File, limitBytes: Long): Long {
    return try {
        val stream = resolver.openInputStream(uri) ?: return COPY_ERROR
        var total = 0L
        stream.use { input ->
            FileOutputStream(dest).use { out ->
                val buf = ByteArray(64 * 1024)
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) break
                    if (n == 0) continue
                    total += n
                    if (total > limitBytes) return COPY_TOO_LARGE
                    out.write(buf, 0, n)
                }
            }
        }
        total
    } catch (_: Exception) {
        COPY_ERROR
    }
}

private fun queryDisplayName(resolver: ContentResolver, uri: Uri): String? = try {
    resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
        if (c.moveToFirst() && !c.isNull(0)) c.getString(0) else null
    }
} catch (_: Exception) { null }

private fun queryFileSize(resolver: ContentResolver, uri: Uri): Long? = try {
    resolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use { c ->
        if (c.moveToFirst() && !c.isNull(0)) c.getLong(0).takeIf { it > 0L } else null
    }
} catch (_: Exception) { null }

private fun pruneStaleShareDirs(root: File) {
    val cutoff = System.currentTimeMillis() - SHARE_STALE_MS
    root.listFiles()?.forEach { child ->
        if (child.lastModified() < cutoff) child.deleteRecursively()
    }
}

/**
 * Streams an attachment's raw bytes into `client_core`'s out-of-state blob store using
 * `draft_attachment_chunk` so files up to 25 MB never cross JNI as one oversized JSON string.
 */
internal suspend fun stageDraftAttachmentBytes(core: CoreHost, localId: String, bytes: ByteArray) {
    val encoder = Base64.getEncoder()
    var offset = 0
    while (offset < bytes.size) {
        val end = minOf(bytes.size, offset + AttachmentSupport.STAGE_CHUNK_BYTES)
        val slice = bytes.copyOfRange(offset, end)
        val encoded = withContext(Dispatchers.Default) { encoder.encodeToString(slice) }
        stageDraftAttachmentChunk(core, localId, offset, encoded)
        offset = end
    }
}

internal suspend fun stageDraftAttachmentChunk(core: CoreHost, localId: String, offset: Int, encoded: String) {
    core.send { n, w ->
        EventDraftAttachmentChunk(now_ms = n, wall_time_ms = w, local_id = localId,
            offset = offset.toULong(), data_base64 = encoded)
    }
}
