package dev.verdeai.app

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.pdf.PdfRenderer
import android.os.Build
import android.os.ParcelFileDescriptor
import android.system.Os
import android.system.OsConstants
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.lifecycle.ViewModel
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.put
import java.io.Closeable
import java.util.UUID

/**
 * D-12 file viewer. Bytes come from the core's authenticated `file_open` fetch (the host's bearer and TLS pin). Bounded previews stay in memory; downloads use private temporary
 * files, and range-capable hosts supply native audio through bounded reads. PDFs are handed to [PdfRenderer] through an anonymous in-memory file (memfd).
 * The one exception is an explicit Download, which writes the original bytes only to the
 * document the user picked in the system file picker.
 */
internal enum class ViewerKind { Text, Markdown, Image, Svg, Pdf, Office, Audio, Video, Html }

private val IMAGE_EXTS = setOf("png", "jpg", "jpeg", "webp", "gif", "bmp")
private val MARKDOWN_EXTS = setOf("md", "markdown")
/** The host converts these to PDF (`/api/preview`, LibreOffice); same list as the gateway. */
private val OFFICE_EXTS = setOf("pptx", "ppt", "odp", "docx", "doc", "odt", "xlsx", "xls", "ods", "rtf")
/** The gateway refuses these inline (they'd run in its origin) and serves them only as downloads. */
private val ATTACHMENT_EXTS = setOf("html", "htm", "svg", "js", "mjs", "cjs", "wasm")

internal fun fileExtension(path: String) = path.substringAfterLast('/').let { name ->
    val dot = name.lastIndexOf('.')
    if (dot > 0) name.substring(dot + 1).lowercase() else ""
}

internal fun viewerKind(path: String): ViewerKind = when (val ext = fileExtension(path)) {
    in IMAGE_EXTS -> ViewerKind.Image
    "svg" -> ViewerKind.Svg
    "mp3", "m4a", "wav", "ogg" -> ViewerKind.Audio
    in VIDEO_EXTS -> ViewerKind.Video
    "html", "htm" -> ViewerKind.Html
    in MARKDOWN_EXTS -> ViewerKind.Markdown
    "pdf" -> ViewerKind.Pdf
    in OFFICE_EXTS -> ViewerKind.Office
    else -> ViewerKind.Text
}

/** How [path] is fetched for viewing: Office converts to PDF; script-capable types come as attachments. */
internal fun viewerFetchKind(path: String): FileKind = when {
    viewerKind(path) == ViewerKind.Office -> FileKind.preview
    // `audio` is the core's ranged media fetch; video uses the same one.
    viewerKind(path) in setOf(ViewerKind.Audio, ViewerKind.Video) -> FileKind.audio
    viewerKind(path) == ViewerKind.Html -> FileKind.html
    fileExtension(path) in ATTACHMENT_EXTS -> FileKind.download
    else -> FileKind.file
}

/** Best-effort MIME type for the save picker. */
internal fun downloadMime(path: String): String =
    android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(fileExtension(path)) ?: "application/octet-stream"

internal const val MAX_TEXT_BYTES = 2L * 1024 * 1024
internal const val MAX_IMAGE_BYTES = 16L * 1024 * 1024
/** The gateway's own ceiling (`MAX_SERVED_FILE_BYTES`). */
internal const val MAX_DOCUMENT_BYTES = 32L * 1024 * 1024
/** Raw UTF-8 chunk ceiling for multi-query Markdown rendering (keeps JSON selectors safely under the core's 64 KiB cap). */
internal const val MARKDOWN_CHUNK_BYTES = 30 * 1024
/** Largest Markdown file rendered as formatted blocks, in [MARKDOWN_CHUNK_BYTES] pieces (matches highlight ceiling). */
internal const val MAX_FILE_MARKDOWN_BYTES = 1024 * 1024

private fun utf8ByteCount(text: String): Int {
    var bytes = 0
    var i = 0
    while (i < text.length) {
        val cp = text.codePointAt(i)
        bytes += when {
            cp < 0x80 -> 1
            cp < 0x800 -> 2
            cp < 0x10000 -> 3
            else -> 4
        }
        i += Character.charCount(cp)
    }
    return bytes
}

private fun isMarkdownHeadingOrRule(line: String): Boolean {
    val trimmed = line.trimEnd('\r', '\n')
    if (trimmed.isEmpty()) return false
    var hashes = 0
    while (hashes < trimmed.length && hashes < 6 && trimmed[hashes] == '#') hashes++
    if (hashes in 1..6 && (hashes == trimmed.length || trimmed[hashes] == ' ' || trimmed[hashes] == '\t')) return true
    val stripped = trimmed.trim()
    if (stripped.length >= 3 && (stripped.all { it == '-' } || stripped.all { it == '*' } || stripped.all { it == '_' })) return true
    return false
}

/**
 * Splits a Markdown document into safe chunks each at most [maxBytes] UTF-8 bytes so files over the
 * core's 64 KiB single-query budget (e.g. a 75 KB audit) render completely without splitting inside
 * fenced code blocks, tables, lists, or paragraphs.
 */
internal fun markdownChunks(text: String, maxBytes: Int = MARKDOWN_CHUNK_BYTES): List<String> {
    if (text.isEmpty() || utf8ByteCount(text) <= maxBytes) return listOf(text)
    val lines = ArrayList<String>()
    val lineBytes = ArrayList<Int>()
    var pos = 0
    while (pos < text.length) {
        val nl = text.indexOf('\n', pos)
        val end = if (nl < 0) text.length else nl + 1
        val line = text.substring(pos, end)
        lines.add(line)
        lineBytes.add(utf8ByteCount(line))
        pos = end
    }
    val out = ArrayList<String>()
    var chunkStart = 0
    var carryPrefix = ""
    while (chunkStart < lines.size) {
        var chunkBytes = utf8ByteCount(carryPrefix)
        var inFence: Char? = null
        var fenceHeader = ""
        if (carryPrefix.isNotEmpty()) {
            val t = carryPrefix.trimStart(' ', '\t', '>')
            if (t.startsWith("```") || t.startsWith("~~~")) {
                inFence = t[0]
                fenceHeader = carryPrefix
            }
        }
        var lastHeadingSplit: Int? = null
        var lastBlankSplit: Int? = null
        var lastOutsideFence: Int? = null
        var splitAt: Int? = null
        var splitInsideFence = false
        var i = chunkStart
        while (i < lines.size) {
            val line = lines[i]
            val bytes = lineBytes[i]
            val trimmed = line.trimStart(' ', '\t', '>')
            val isFenceToggle = trimmed.startsWith("```") || trimmed.startsWith("~~~")
            if (i > chunkStart && inFence == null) {
                if (isMarkdownHeadingOrRule(line)) lastHeadingSplit = i
                if (lines[i - 1].trim().isEmpty()) lastBlankSplit = i
                lastOutsideFence = i
            }
            if (chunkBytes > 0 && chunkBytes + bytes > maxBytes) {
                val safeSplit = lastHeadingSplit ?: lastBlankSplit ?: lastOutsideFence
                if (safeSplit != null && safeSplit > chunkStart) {
                    splitAt = safeSplit
                } else {
                    splitAt = i
                    splitInsideFence = inFence != null
                }
                break
            }
            if (isFenceToggle) {
                val ch = trimmed[0]
                if (inFence == null) {
                    inFence = ch
                    fenceHeader = if (line.endsWith('\n')) line else "$line\n"
                } else if (inFence == ch) {
                    inFence = null
                    fenceHeader = ""
                }
            }
            chunkBytes += bytes
            i++
        }
        val end = splitAt ?: lines.size
        val body = buildString {
            append(carryPrefix)
            for (k in chunkStart until end) append(lines[k])
            if (splitInsideFence && inFence != null) {
                if (isNotEmpty() && last() != '\n') append('\n')
                append(if (inFence == '~') "~~~" else "```")
            }
        }
        out.add(body)
        carryPrefix = if (splitInsideFence && inFence != null) fenceHeader else ""
        chunkStart = if (end > chunkStart) end else chunkStart + 1
    }
    return out
}

/** Per-kind phone limit, enforced while streaming; bigger files get the "too large" state. */
internal fun viewerLimit(kind: ViewerKind) = when (kind) {
    ViewerKind.Text, ViewerKind.Markdown, ViewerKind.Html -> MAX_TEXT_BYTES
    ViewerKind.Image -> MAX_DOCUMENT_BYTES
    ViewerKind.Svg -> MAX_IMAGE_BYTES
    ViewerKind.Pdf, ViewerKind.Office, ViewerKind.Audio, ViewerKind.Video -> MAX_DOCUMENT_BYTES
}

internal fun fileTypeLabel(path: String) = fileExtension(path).takeIf { it.isNotEmpty() }?.uppercase()?.plus(" file") ?: "Binary file"

internal fun sizeLabel(bytes: Long) = if (bytes >= 1024 * 1024) "${bytes / (1024 * 1024)} MB" else "${bytes / 1024} KB"

/**
 * Citation/diff paths are absolute or relative to the workspace root. The core and the gateway
 * re-validate the result (absolute, no `..`, inside a registered root).
 */
internal fun resolveFilePath(path: String, workspaceRoot: String?): String? {
    val value = path.trim()
    if (value.isEmpty()) return null
    if (value.startsWith("/") || value.startsWith(ATTACHMENT_REFERENCE)) return value
    val root = workspaceRoot?.takeIf { it.startsWith("/") } ?: return null
    return root.trimEnd('/') + "/" + value.removePrefix("./")
}

/** 1-based inclusive line range to reveal; [end] is null for a single line. */
internal data class LineTarget(val line: Int, val end: Int? = null) {
    val last get() = end?.coerceAtLeast(line) ?: line
    operator fun contains(n: Int) = n in line..last
    companion object {
        fun of(line: Long?, end: Long?): LineTarget? {
            val first = line?.takeIf { it in 1..Int.MAX_VALUE.toLong() }?.toInt() ?: return null
            return LineTarget(first, end?.takeIf { it >= first && it <= Int.MAX_VALUE }?.toInt())
        }
    }
}

internal enum class FileProblem {
    Offline, Connecting, Timeout, Interrupted, Busy, ServerUnavailable, Unauthorized, Identity,
    Forbidden, NotFound, TooLarge, GatewayTooLarge, Unsupported, PreviewUnavailable, Binary, Unresolved,
    PdfNeedsNewerAndroid, Unreadable, Unavailable, Failed, Storage,
}

/** Maps a `file_open` receipt error code (files.zig) onto a viewer state. */
internal fun fileProblem(code: String?): FileProblem = when (code) {
    "offline" -> FileProblem.Offline
    "connecting" -> FileProblem.Connecting
    "timeout" -> FileProblem.Timeout
    "cancelled" -> FileProblem.Interrupted
    "busy" -> FileProblem.Busy
    "server_unavailable" -> FileProblem.ServerUnavailable
    "unauthorized" -> FileProblem.Unauthorized
    "identity" -> FileProblem.Identity
    "forbidden" -> FileProblem.Forbidden
    "not_found" -> FileProblem.NotFound
    "too_large" -> FileProblem.TooLarge
    "host_file_too_large" -> FileProblem.GatewayTooLarge
    "unsupported" -> FileProblem.Unsupported
    "invalid_path" -> FileProblem.Unresolved
    "preview_unavailable" -> FileProblem.PreviewUnavailable
    "storage_unavailable" -> FileProblem.Storage
    "unavailable" -> FileProblem.Unavailable
    else -> FileProblem.Failed
}

internal sealed interface FileContent {
    /** [lineStarts] are UTF-16 offsets of each displayed line; [spans] are K-11 byte ranges. */
    class Text(val text: String, val lineStarts: IntArray, val spans: List<RenderSpan>) : FileContent
    class Markdown(val source: Text, val nodes: List<MarkdownNode>) : FileContent
    class Image(val bitmap: ImageBitmap) : FileContent
    class Audio(val body: FileBody) : FileContent
    class Video(val body: FileBody) : FileContent
    class Html(val source: Text, val access: PreviewAccess? = null) : FileContent
    class Unsupported(val size: Long, val type: String) : FileContent
    /** Rendered by a sandboxed WebView (no scripts, network or file access); [source] is the XML. */
    class Svg(val source: Text, val base64: String) : FileContent
    class Pdf(val document: PdfDocument) : FileContent
}

/** Problems where the file exists on the host but the phone can't preview it: offer a download. */
internal val DOWNLOADABLE_PROBLEMS = setOf(FileProblem.TooLarge, FileProblem.Unsupported, FileProblem.PreviewUnavailable,
    FileProblem.Binary, FileProblem.PdfNeedsNewerAndroid, FileProblem.Unreadable)

internal sealed interface DownloadStatus {
    data object Idle : DownloadStatus
    data object Saving : DownloadStatus
    data object Saved : DownloadStatus
    data class Failed(val problem: FileProblem) : DownloadStatus
}

internal data class FileViewState(
    val loading: Boolean = true,
    val content: FileContent? = null,
    val problem: FileProblem? = null,
    val retryable: Boolean = false,
    /** Set when the host sent only the file's first bytes. */
    val partial: FilePartial? = null,
    /** Set when this complete text may be edited and saved back (`can_edit`). */
    val editBase: EditBase? = null,
    /** True when a truncated preview can be upgraded to a complete full-source read for editing. */
    val canLoadFullForEdit: Boolean = false,
    /** True while loading the complete source before opening the editor. */
    val loadingFullForEdit: Boolean = false,
    /** Inline error if upgrading a truncated preview to full source failed (never opens truncated editor). */
    val loadFullError: String? = null,
    /** Title and detail shown instead of [problem]'s own text. */
    val message: Pair<String, String>? = null,
)

/**
 * The text editor over a Files-tab file. The draft itself lives in [FileViewerModel.draft];
 * [original] is the text editing started from (dirty = the draft differs).
 */
internal data class FileEdit(
    val original: String,
    val saving: Boolean = false,
    /** A failed save's user-readable message; the draft is kept. */
    val error: String? = null,
    /** The host refused the save because the file changed since it was read. */
    val conflict: Boolean = false,
)

/** A cut read: [shown] leading bytes of a [total]-byte file (0 when unknown). */
internal data class FilePartial(val shown: Long, val total: Long)

/** A rendered page source; implemented over [PdfRenderer], faked in tests. */
internal interface PdfDocument : Closeable {
    val pageCount: Int
    /** Page aspect ratio (width / height). */
    fun aspect(index: Int): Float
    suspend fun render(index: Int, widthPx: Int): ImageBitmap?
}

/** Platform decoders, replaceable in Robolectric tests (PdfRenderer and memfd need a device). */
internal interface FileDecoders {
    fun image(bytes: ByteArray): ImageBitmap?
    /** Null when the document can't be opened; throws [PdfUnsupported] below Android 11. */
    fun pdf(bytes: ByteArray): PdfDocument?
}

internal class PdfUnsupported : Exception()

internal object AndroidFileDecoders : FileDecoders {
    /** Longest decoded image edge; larger images are subsampled to bound memory. */
    private const val MAX_EDGE = 4096

    override fun image(bytes: ByteArray): ImageBitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
        var sample = 1
        while (maxOf(bounds.outWidth, bounds.outHeight) / sample > MAX_EDGE) sample *= 2
        val options = BitmapFactory.Options().apply { inSampleSize = sample }
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)?.asImageBitmap()
    }

    override fun pdf(bytes: ByteArray): PdfDocument? {
        // An anonymous memory file: PdfRenderer needs a seekable descriptor, and the document
        // must never touch storage. Android 10 has no memfd API, so PDFs need Android 11+.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) throw PdfUnsupported()
        val fd = Os.memfd_create("verde-document", OsConstants.MFD_CLOEXEC)
        val pfd = try {
            var offset = 0
            while (offset < bytes.size) offset += Os.write(fd, bytes, offset, bytes.size - offset)
            Os.lseek(fd, 0, OsConstants.SEEK_SET)
            ParcelFileDescriptor.dup(fd)
        } finally { Os.close(fd) }
        return try { RendererDocument(PdfRenderer(pfd)) } catch (_: Exception) { pfd.close(); null }
    }
}

/** PdfRenderer allows one open page at a time and is not thread-safe: all use is serialized. */
private class RendererDocument(private val renderer: PdfRenderer) : PdfDocument {
    private val lock = Mutex()
    private var closed = false
    private val aspects = FloatArray(renderer.pageCount) { i ->
        renderer.openPage(i).use { page -> if (page.height > 0) page.width.toFloat() / page.height else 1f }
    }
    override val pageCount = renderer.pageCount
    override fun aspect(index: Int) = aspects.getOrElse(index) { 1f }
    override suspend fun render(index: Int, widthPx: Int): ImageBitmap? = lock.withLock {
        withContext(Dispatchers.IO) {
            if (closed || index !in 0 until pageCount) return@withContext null
            renderer.openPage(index).use { page ->
                val width = widthPx.coerceIn(1, 2048)
                val height = (width / aspect(index)).toInt().coerceIn(1, 4096)
                val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                bitmap.eraseColor(android.graphics.Color.WHITE)
                page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                bitmap.asImageBitmap()
            }
        }
    }
    override fun close() {
        // Waits for an in-flight page render; the renderer owns and closes the memfd.
        runBlocking { lock.withLock { if (!closed) { closed = true; renderer.close() } } }
    }
}

/** Splits [text] into display lines (a final newline does not start an empty last line). */
internal fun lineStarts(text: String): IntArray {
    val starts = ArrayList<Int>()
    starts.add(0)
    for (i in text.indices) if (text[i] == '\n' && i + 1 < text.length) starts.add(i + 1)
    return starts.toIntArray()
}

/** End (exclusive, without the line break) of display line [index]. */
internal fun lineEnd(text: String, starts: IntArray, index: Int): Int {
    var end = if (index + 1 < starts.size) starts[index + 1] else text.length
    if (end > starts[index] && text[end - 1] == '\n') end--
    if (end > starts[index] && text[end - 1] == '\r') end--
    return end
}

/** UTF-8 text, or null for binary content (a NUL byte, as the web viewer checks). */
internal fun decodeText(bytes: ByteArray): String? {
    if (bytes.any { it == 0.toByte() }) return null
    return try { bytes.decodeToString(throwOnInvalidSequence = true).removePrefix("﻿") } catch (_: java.nio.charset.CharacterCodingException) { null }
}

/**
 * One viewer screen for one file of the host [hostId] (the host the citation came from). [path]
 * is already resolved (absolute) or null when the link could not be resolved. Retry spends a new
 * intent.
 */
internal class FileViewerModel(
    private val hosts: HostsModel,
    private val hostId: String?,
    val path: String?,
    private val decoders: FileDecoders = AndroidFileDecoders,
    private val waitMs: Long = WAIT_MS,
    /** Alternate source (`workspace.files.read`): bytes, a failed state, or null for the `/api/file` fetch. */
    private val reader: (suspend (CoreHost) -> Any?)? = null,
    val previewRoot: String? = null,
    /** Saves edited text (`workspace.files.write`); null means the file is read-only here unless [targetResolver] resolves one. */
    private val saver: (suspend (CoreHost, FileSave) -> SaveOutcome)? = null,
    /** Full-source reader (`workspace.files.read` with `full = true`) for files above the 512 KiB preview cap. */
    private val fullReader: (suspend (CoreHost) -> Any?)? = null,
    /** Lazy resolver for authorized secondary workspace roots when Files has not been visited yet. */
    private val targetResolver: (suspend (CoreHost) -> WorkspaceFileTarget?)? = null,
    /** False when [path] is only a name, not a file the host would serve (a skill). */
    downloadable: Boolean = true,
) : ViewModel(), HighlightSource {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mutableState = MutableStateFlow(FileViewState(loading = path != null,
        problem = if (path == null) FileProblem.Unresolved else null))
    val state = mutableState.asStateFlow()
    val kind = path?.let(::viewerKind) ?: ViewerKind.Text
    val limit = viewerLimit(kind)
    val canDownload = path != null && downloadable
    private var core: CoreHost? = null
    private var job: Job? = null
    private var fullLoadJob: Job? = null
    private var resolvedTarget: WorkspaceFileTarget? = null
    private val highlights = RenderCache(64).highlight
    private val highlightLock = Any()
    private val mutableDownload = MutableStateFlow<DownloadStatus>(DownloadStatus.Idle)
    val download = mutableDownload.asStateFlow()
    private val mutableEdit = MutableStateFlow<FileEdit?>(null)
    /** Non-null while the text editor is open. */
    val edit = mutableEdit.asStateFlow()
    /** The editor's text. Snapshot state, so the field never lags behind typing. Never logged. */
    var draft by mutableStateOf("")
        private set
    /** Syntax colours for the editor; the field shifts them onto newer typing until [highlightDraft] catches up. */
    var draftSpans by mutableStateOf(DraftSpans.Empty)
        private set
    private var saveJob: Job? = null
    /** Set after `scope_denied` / `unsupported`: this device can't save here, so Edit stays hidden. */
    private var editBlocked = false

    init {
        if (path != null) scope.launch { observe(hostId) }
    }

    private suspend fun observe(id: String?) = coroutineScope {
        if (id == null) { replace(FileViewState(loading = false, problem = FileProblem.Unavailable)); return@coroutineScope }
        val host = try { hosts.core(id) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
        if (host == null) { replace(FileViewState(loading = false, problem = FileProblem.Unavailable)); return@coroutineScope }
        core = host
        // Signing out wipes the host: drop the document with it.
        launch {
            host.hosts.map { q -> q?.data?.items?.firstOrNull()?.auth_state }.distinctUntilChanged().collect { auth ->
                if (auth in HostsModel.WIPED) {
                    job?.cancel()
                    dropEdit()
                    replace(FileViewState(loading = false, problem = FileProblem.Unavailable, retryable = true))
                }
            }
        }
        load(host)
    }

    fun retry() {
        val host = core ?: return
        if (state.value.loading || state.value.problem == FileProblem.GatewayTooLarge) return
        load(host)
    }

    /**
     * Fetches the original file (never the Office preview) and hands it to [write], which targets
     * the document the user just picked. [discard] removes that document if nothing was saved.
     */
    fun save(write: (java.io.InputStream) -> Unit, discard: () -> Unit) {
        val target = path ?: return
        if (state.value.problem == FileProblem.GatewayTooLarge) return
        if (download.value == DownloadStatus.Saving) return
        val host = core ?: run { discard(); mutableDownload.value = DownloadStatus.Failed(FileProblem.Unavailable); return }
        mutableDownload.value = DownloadStatus.Saving
        scope.launch {
            val next = try {
                when (val bytes = fetchBytes(host, target, FileKind.download, MAX_DOCUMENT_BYTES)) {
                    is FileBody -> { withContext(Dispatchers.IO) { bytes.use { it.openStream().use(write) } }; DownloadStatus.Saved }
                    else -> DownloadStatus.Failed((bytes as FileViewState).problem ?: FileProblem.Failed)
                }
            } catch (e: CancellationException) { withContext(NonCancellable + Dispatchers.IO) { runCatching(discard) }; throw e }
                catch (_: Exception) { DownloadStatus.Failed(FileProblem.Failed) }
            if (next is DownloadStatus.Failed) withContext(Dispatchers.IO) { runCatching(discard) }
            if (next is DownloadStatus.Failed && next.problem == FileProblem.GatewayTooLarge) replace(FileViewState(loading = false, problem = FileProblem.GatewayTooLarge))
            mutableDownload.value = next
        }
    }

    /** Clears a reported save result. */
    fun downloadShown() { if (download.value != DownloadStatus.Saving) mutableDownload.value = DownloadStatus.Idle }

    private fun activeReader(): (suspend (CoreHost) -> Any?)? =
        reader ?: resolvedTarget?.let { t -> { host -> readWorkspaceFile(host, t.workspaceId, t.root, t.path) } }

    private fun activeFullReader(): (suspend (CoreHost) -> Any?)? =
        fullReader ?: resolvedTarget?.let { t -> { host -> readWorkspaceFile(host, t.workspaceId, t.root, t.path, full = true) } }

    private fun activeSaver(): (suspend (CoreHost, FileSave) -> SaveOutcome)? =
        saver ?: resolvedTarget?.let { t -> { host, save -> saveWorkspaceFile(host, t.workspaceId, t.root, t.path, save) } }

    /** Edit is offered for complete Text/Markdown/HTML/SVG/code the host said this device may save. */
    fun canEdit(s: FileViewState = state.value) = activeSaver() != null && s.editBase != null && !s.loading && s.partial == null &&
        s.problem == null && editableText(s.content) != null

    /** Truncated preview that may be safely upgraded to a complete full-source read before opening the editor. */
    fun canLoadFullForEdit(s: FileViewState = state.value) = activeSaver() != null && activeFullReader() != null &&
        !editBlocked && !s.loading && !s.loadingFullForEdit && s.partial != null && s.canLoadFullForEdit &&
        s.problem == null && editableText(s.content) != null

    fun startEdit() {
        val s = state.value
        if (!canEdit(s) || edit.value != null) return
        val text = editableText(s.content) ?: return
        draft = text
        // The viewer's colours were computed for this exact text, so editing opens already colored.
        val source = editableSource(s.content)
        draftSpans = source?.let { DraftSpans(text, editSpans(text, it.spans)) } ?: DraftSpans.Empty
        mutableEdit.value = FileEdit(original = text)
    }

    /**
     * Loads the complete non-truncated file source (`workspace.files.read` with `full = true`)
     * before entering edit mode. Never opens the editor on a truncated buffer or saves partial text.
     */
    fun loadFullAndStartEdit() {
        val s = state.value
        val host = core ?: return
        val loadFull = activeFullReader() ?: return
        if (!canLoadFullForEdit(s) || edit.value != null) return
        fullLoadJob?.cancel()
        mutableState.update { it.copy(loadingFullForEdit = true, loadFullError = null) }
        fullLoadJob = scope.launch {
            val outcome = try { loadFull(host) }
                catch (e: CancellationException) { throw e }
                catch (_: Exception) { null }
            if (outcome !is EditableBytes) {
                val message = when (outcome) {
                    is PartialBytes -> "This file is too large to edit here."
                    is FileViewState -> outcome.problem?.let { problemText(it, limit).second } ?: "Couldn't load the full file to edit."
                    is FileContent.Unsupported -> "Only plain text files can be edited."
                    else -> "Couldn't load the full file to edit."
                }
                mutableState.update { it.copy(loadingFullForEdit = false, loadFullError = message) }
                return@launch
            }
            val existingPreview = (state.value.content as? FileContent.Html)?.access
            val decoded = try { withContext(Dispatchers.Default) { decode(host, outcome.bytes) } }
                catch (e: CancellationException) { throw e }
                catch (_: Exception) { null }
            val nextContent = when (decoded) {
                is FileContent.Html -> FileContent.Html(decoded.source, existingPreview)
                is FileContent -> decoded
                else -> null
            }
            if (nextContent == null || editableText(nextContent) == null) {
                mutableState.update { it.copy(loadingFullForEdit = false, loadFullError = "Only plain text files can be edited.") }
                return@launch
            }
            // Keep existingPreview alive when upgrading HTML to full source; only close replaced non-HTML content.
            if (existingPreview != null && nextContent is FileContent.Html) {
                mutableState.value = FileViewState(
                    loading = false,
                    content = nextContent,
                    partial = null,
                    editBase = outcome.base,
                    canLoadFullForEdit = false,
                )
            } else {
                replace(
                    FileViewState(
                        loading = false,
                        content = nextContent,
                        partial = null,
                        editBase = outcome.base,
                        canLoadFullForEdit = false,
                    ),
                )
            }
            startEdit()
        }
    }

    /** Re-highlights [text] (the draft when it was typed) and keeps the result if it is still current. */
    suspend fun highlightDraft(text: String) {
        val language = path?.let(::editorHighlightLanguage) ?: return
        if (edit.value == null || draftSpans.text == text) return
        val spans = highlightFile(text, language) ?: return
        if (edit.value != null && draft == text) draftSpans = DraftSpans(text, editSpans(text, spans))
    }

    fun updateDraft(text: String) {
        val e = edit.value ?: return
        if (!e.saving) draft = text
    }

    /** Leaves the editor without saving (the screen confirms first when the draft changed). */
    fun cancelEdit() = dropEdit()

    /**
     * Sends the whole draft with the read's hash, or with [overwrite] over whatever the file holds
     * now. On success the viewer shows exactly the text that was saved and keeps the new hash.
     */
    fun saveEdit(overwrite: Boolean = false) {
        val e = edit.value ?: return
        // Belt-and-suspenders guard: never allow saving over a truncated preview.
        if (state.value.partial != null) return
        val base = state.value.editBase ?: return
        val host = core ?: return
        val write = activeSaver() ?: return
        if (e.saving || (!overwrite && draft == e.original)) return
        val text = draft
        mutableEdit.value = e.copy(saving = true, error = null, conflict = false)
        saveJob = scope.launch {
            val content = (if (base.bom) "\uFEFF" else "") + text
            when (val outcome = write(host, FileSave(content, if (overwrite) null else base.sha256, overwrite))) {
                is SaveOutcome.Saved -> {
                    val existingPreview = (state.value.content as? FileContent.Html)?.access
                    val shown = try { withContext(Dispatchers.Default) { decode(host, text.encodeToByteArray()) } }
                        catch (c: CancellationException) { throw c } catch (_: Exception) { null }
                    val updatedContent = when (shown) {
                        is FileContent.Html -> FileContent.Html(shown.source, existingPreview)
                        is FileContent -> shown
                        else -> FileContent.Text(text, lineStarts(text), emptyList())
                    }
                    if (existingPreview != null && updatedContent is FileContent.Html) {
                        // Preserve the live HTML PreviewAccess session across saves so toggling back to Preview works.
                        mutableState.value = state.value.copy(
                            content = updatedContent,
                            partial = null,
                            editBase = base.copy(sha256 = outcome.sha256),
                            canLoadFullForEdit = false,
                        )
                    } else {
                        replace(state.value.copy(
                            content = updatedContent,
                            partial = null,
                            editBase = base.copy(sha256 = outcome.sha256),
                            canLoadFullForEdit = false,
                        ))
                    }
                    saveJob = null
                    dropEdit()
                }
                is SaveOutcome.Failed -> {
                    if (outcome.code in EDIT_BLOCKING_CODES) {
                        editBlocked = true
                        mutableState.update { it.copy(editBase = null, canLoadFullForEdit = false) }
                    }
                    val conflict = outcome.code == "conflict"
                    mutableEdit.update { it?.copy(saving = false, conflict = conflict, error = if (conflict) null else outcome.message) }
                }
            }
        }
    }

    /** Conflict: keep my text and save it over the host's newer version. */
    fun overwrite() {
        if (edit.value?.conflict == true) saveEdit(overwrite = true)
    }

    /** Conflict: discard my edits and show the host's current version. */
    fun reloadAfterConflict() {
        val host = core ?: return
        load(host)
    }

    /** Conflict dialog dismissed: keep editing (a later Save asks again). */
    fun dismissConflict() = mutableEdit.update { it?.copy(conflict = false) }

    private fun dropEdit() {
        saveJob?.cancel()
        saveJob = null
        mutableEdit.value = null
        draft = ""
        draftSpans = DraftSpans.Empty
    }

    private fun editableSource(content: FileContent?): FileContent.Text? = when (content) {
        is FileContent.Text -> content
        is FileContent.Markdown -> content.source
        is FileContent.Html -> content.source
        is FileContent.Svg -> content.source
        else -> null
    }

    private fun editableText(content: FileContent?) = editableSource(content)?.text

    private fun editorHighlightLanguage(path: String): String? =
        if (fileExtension(path) == "svg") "xml" else diffLanguage(path)

    private fun load(host: CoreHost) {
        val target = path ?: return
        job?.cancel()
        fullLoadJob?.cancel()
        dropEdit()
        replace(FileViewState(loading = true))
        job = scope.launch {
            val next = try { fetch(host, target) }
                catch (e: CancellationException) { throw e }
                catch (_: CoreInputRejected) { FileViewState(loading = false, problem = FileProblem.Failed, retryable = true) }
                catch (_: Exception) { FileViewState(loading = false, problem = FileProblem.Failed, retryable = true) }
            replace(next)
        }
    }

    /** Returns the body as a [ByteArray], or a failed [FileViewState]. */
    private suspend fun fetchBytes(host: CoreHost, target: String, fetchKind: FileKind, maxBytes: Long): Any =
        fetchFile(host, target, fetchKind, maxBytes, if (fetchKind in setOf(FileKind.download, FileKind.audio)) maxOf(waitMs, 650_000L) else waitMs)

    private suspend fun fetch(host: CoreHost, target: String): FileViewState {
        var partial: FilePartial? = null
        var canLoadFull = false
        var preview: PreviewAccess? = null
        var editBase: EditBase? = null
        if (reader == null && saver == null && resolvedTarget == null && targetResolver != null) {
            resolvedTarget = try { targetResolver.invoke(host) }
                catch (e: CancellationException) { throw e }
                catch (_: Exception) { null }
        }
        val effectiveReader = activeReader()
        val effectiveSaver = activeSaver()
        val body: Any = if (kind == ViewerKind.Html && effectiveReader != null) {
            val rpcResult = effectiveReader.invoke(host)
            // Keep previewAccess alive so HTML Preview mode resolves relative CSS/JS/images.
            val httpResult = try { fetchBytes(host, target, FileKind.html, limit) }
                catch (e: CancellationException) { throw e }
                catch (_: Exception) { null }
            if (httpResult is FileBody) {
                preview = httpResult.takePreviewAccess()
                if (rpcResult == null) httpResult else { httpResult.close(); rpcResult }
            } else {
                rpcResult ?: httpResult ?: FileViewState(loading = false, problem = FileProblem.Failed, retryable = true)
            }
        } else {
            val rpcResult = if (kind in setOf(ViewerKind.Audio, ViewerKind.Video, ViewerKind.Image)) null else effectiveReader?.invoke(host)
            // SVGs above the 2 MiB edit ceiling still render full vector preview via /api/file up to 16 MiB (read-only).
            if (kind == ViewerKind.Svg && rpcResult is PartialBytes && !rpcResult.canLoadFull) {
                fetchBytes(host, target, viewerFetchKind(target), limit)
            } else {
                rpcResult ?: fetchBytes(host, target, viewerFetchKind(target), limit)
            }
        }
        val bytes = when (body) {
            is FileBody -> {
                if (kind == ViewerKind.Video) return FileViewState(loading = false, content = FileContent.Video(body))
                if (kind == ViewerKind.Audio) return FileViewState(loading = false, content = FileContent.Audio(body))
                if (kind == ViewerKind.Html && preview == null) preview = body.takePreviewAccess()
                body.use { it.bytes }
            }
            is ByteArray -> body
            is PartialBytes -> body.bytes.also { partial = body.partial; canLoadFull = body.canLoadFull }
            is EditableBytes -> body.bytes.also { if (effectiveSaver != null && !editBlocked) editBase = body.base }
            is FileContent.Unsupported -> { preview?.close(); return FileViewState(loading = false, content = body) }
            else -> { preview?.close(); return body as FileViewState }
        }
        val content = try { withContext(Dispatchers.Default) { decode(host, bytes) } }
            catch (e: CancellationException) { preview?.close(); throw e }
            catch (_: PdfUnsupported) { preview?.close(); return FileViewState(loading = false, problem = FileProblem.PdfNeedsNewerAndroid) }
            catch (_: OutOfMemoryError) { preview?.close(); return FileViewState(loading = false, problem = FileProblem.TooLarge) }
            catch (_: Exception) { preview?.close(); return FileViewState(loading = false, problem = FileProblem.Unreadable) }
        if (content !is FileContent.Html) preview?.close()
        val editableKind = content is FileContent.Text || content is FileContent.Markdown || content is FileContent.Html || content is FileContent.Svg
        return if (content is FileContent) FileViewState(
            loading = false,
            content = if (content is FileContent.Html) FileContent.Html(content.source, preview) else content,
            partial = partial,
            editBase = editBase?.takeIf { editableKind },
            canLoadFullForEdit = canLoadFull && editableKind && effectiveSaver != null && !editBlocked,
        ) else FileViewState(loading = false, problem = content as FileProblem)
    }

    /** Returns a [FileContent] or a [FileProblem]. */
    private suspend fun decode(host: CoreHost, bytes: ByteArray): Any = when (kind) {
        ViewerKind.Image -> decoders.image(bytes)?.let { FileContent.Image(it) } ?: FileProblem.Unreadable
        ViewerKind.Svg -> decodeText(bytes)?.takeIf { it.isNotBlank() }?.let { text ->
            val spans = highlightFile(text, "xml").orEmpty()
            FileContent.Svg(FileContent.Text(text, lineStarts(text), spans),
                java.util.Base64.getEncoder().encodeToString(bytes))
        } ?: FileProblem.Unreadable
        ViewerKind.Pdf, ViewerKind.Office ->
            (if (bytes.isEmpty()) null else decoders.pdf(bytes))?.let { FileContent.Pdf(it) } ?: FileProblem.Unreadable
        ViewerKind.Audio -> FileContent.Audio(FileBody(bytes, null))
        ViewerKind.Video -> FileProblem.Unreadable
        ViewerKind.Text, ViewerKind.Markdown, ViewerKind.Html -> {
            val text = decodeText(bytes)
            if (text == null) FileContent.Unsupported(bytes.size.toLong(), path?.let(::fileTypeLabel) ?: "Binary file")
            else {
                val language = path?.let(::diffLanguage)
                val spans = if (language != null) highlightFile(text, language).orEmpty() else emptyList()
                val plain = FileContent.Text(text, lineStarts(text), spans)
                val nodes = if (kind == ViewerKind.Markdown) markdown(host, text) else null
                if (kind == ViewerKind.Html) FileContent.Html(plain) else if (nodes != null) FileContent.Markdown(plain, nodes) else plain
            }
        }
    }

    private suspend fun markdown(host: CoreHost, text: String): List<MarkdownNode>? {
        if (utf8ByteCount(text) > MAX_FILE_MARKDOWN_BYTES) return null
        val out = ArrayList<MarkdownNode>()
        for (chunk in markdownChunks(text)) {
            val nodes = markdownChunk(host, chunk) ?: return null
            out.addAll(nodes)
        }
        return out
    }

    private suspend fun markdownChunk(host: CoreHost, text: String): List<MarkdownNode>? {
        val selector = buildJsonObject { put("utility", "markdown"); put("text", text) }.toString()
        if (utf8ByteCount(selector) > TranscriptModel.MAX_RENDER_SELECTOR) {
            val mid = text.indexOf('\n', text.length / 2).takeIf { it in 1 until text.length - 1 }
                ?: text.lastIndexOf('\n', text.length / 2).takeIf { it in 1 until text.length - 1 }
                ?: return null
            val first = markdownChunk(host, text.substring(0, mid + 1)) ?: return null
            val second = markdownChunk(host, text.substring(mid + 1)) ?: return null
            return first + second
        }
        return try { CoreJson.decodeFromJsonElement<MarkdownQuery>(host.query(selector)).data?.nodes }
            catch (e: CancellationException) { throw e } catch (_: Exception) { null }
    }

    /**
     * Highlights a whole file in [highlightChunks] pieces, so files over the core's per-call budget
     * are colored too; editing re-highlights only the changed pieces (the rest hit the cache).
     * Null when no piece could be highlighted.
     */
    private suspend fun highlightFile(text: String, language: String): List<RenderSpan>? {
        if (text.length > MAX_FILE_HIGHLIGHT_CHARS) return null
        var any = false
        val out = ArrayList<RenderSpan>()
        for (chunk in highlightChunks(text)) {
            val spans = highlight(chunk.text, language).value ?: continue
            any = true
            spans.mapTo(out) { RenderSpan(it.start + chunk.base, it.end + chunk.base, it.kind) }
        }
        return if (any) out else null
    }

    override fun cachedHighlight(code: String, language: String) = synchronized(highlightLock) { highlights[language + "\u0000" + code] }
    override suspend fun highlight(code: String, language: String): RenderResult<List<RenderSpan>> {
        cachedHighlight(code, language)?.let { return it }
        val selector = buildJsonObject { put("utility", "highlight"); put("text", code); put("language", language) }.toString()
        val host = core
        // Over the core's 64 KiB utility budget the file shows as plain text.
        val result: RenderResult<List<RenderSpan>> = if (host == null || selector.length > TranscriptModel.MAX_RENDER_SELECTOR) RenderResult(null) else try {
            RenderResult(CoreJson.decodeFromJsonElement<HighlightQuery>(host.query(selector)).data?.spans)
        } catch (e: CancellationException) { throw e } catch (_: Exception) { RenderResult<List<RenderSpan>>(null) }
        return result.also { synchronized(highlightLock) { highlights[language + "\u0000" + code] = it } }
    }

    /** Swaps state and releases a replaced PDF renderer. */
    private fun replace(next: FileViewState) {
        val old = mutableState.value.content
        mutableState.value = next
        if (old is FileContent.Html && old !== next.content) old.access?.close()
        if (old is FileContent.Audio && old !== next.content) old.body.close()
        if (old is FileContent.Video && old !== next.content) old.body.close()
        if (old is FileContent.Pdf && old !== next.content) closeDocument(old.document)
    }

    override fun onCleared() {
        scope.cancel()
        (mutableState.value.content as? FileContent.Html)?.access?.close()
        (mutableState.value.content as? FileContent.Audio)?.body?.close()
        (mutableState.value.content as? FileContent.Video)?.body?.close()
        (mutableState.value.content as? FileContent.Pdf)?.let { closeDocument(it.document) }
        mutableState.value = FileViewState(loading = false)
    }

    private fun closeDocument(document: PdfDocument) {
        closer.launch { try { document.close() } catch (_: Exception) { } }
    }

    companion object {
        /** Office previews convert on the host; the core's own timeout is 120 s. */
        const val WAIT_MS = 150_000L
        private val closer = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    }
}

/** Fetches [target] through the core: its [FileBody], or a failed [FileViewState]. Shared by the viewer and chat previews. */
internal suspend fun fetchFile(host: CoreHost, target: String, fetchKind: FileKind, maxBytes: Long, waitMs: Long): Any {
    return withTimeoutOrNull(waitMs) {
        // The document picker backgrounds the process. Its result can be delivered before
        // ON_START reaches the core; sending now would be rejected as cancelled. Wait for
        // the core's projection, then let it refresh the bearer before emitting the GET.
        val ready = host.hosts.map { q -> q?.data?.items?.firstOrNull() }.first {
            it?.lifecycle == Lifecycle.foreground || it?.auth_state in HostsModel.WIPED
        }
        if (ready?.auth_state in HostsModel.WIPED) {
            return@withTimeoutOrNull FileViewState(loading = false, problem = FileProblem.Unavailable, retryable = true)
        }
        val intent = UUID.randomUUID().toString()
        try {
        host.send { n, w -> EventFileOpen(now_ms = n, wall_time_ms = w, intent_id = intent, path = target,
            kind = fetchKind, max_bytes = maxBytes) }
        val op = host.operations.map { q -> q?.data?.items?.find { it.intent_id == intent } }
            .first { it != null && it.state != "pending" }!!
        if (op.state != "succeeded") {
            FileViewState(loading = false, problem = fileProblem(op.error?.code), retryable = op.error?.retryable == true)
        } else host.takeFile(intent) ?: FileViewState(loading = false, problem = FileProblem.Failed, retryable = true)
        } finally { host.discardFile(intent) }
    } ?: FileViewState(loading = false, problem = FileProblem.Timeout, retryable = true)
}
