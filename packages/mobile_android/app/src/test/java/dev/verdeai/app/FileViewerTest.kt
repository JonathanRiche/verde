package dev.verdeai.app

import android.os.Looper
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.unit.dp
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.test.*
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.*
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.time.Duration
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.atomic.AtomicInteger

/**
 * D-12 viewer over a fake core: `file_open` settles a receipt and the body lands in the executor's
 * in-memory [FileSink], exactly where the real `file_fetch` puts it (covered in CoreHostTest).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[35], qualifiers="w411dp-h900dp")
class FileViewerTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private val store = Store()
    private val signals = FakeSignals()
    private val sink = FileSink()
    private val cores = CopyOnWriteArrayList<FileCore>()
    /** Host-side files and failure codes by path, shared with the fake core. */
    private val files = ConcurrentHashMap<String, ByteArray>()
    private val failures = ConcurrentHashMap<String, String>()
    private val core get() = cores.single()
    private lateinit var hosts: HostsModel
    private val citations = CopyOnWriteArrayList<FileCitation>()
    private var current by mutableStateOf<Pair<FileViewerModel, LineTarget?>?>(null)
    private val backs = AtomicInteger()
    private var backDispatcher: androidx.activity.OnBackPressedDispatcher? = null

    private fun pump() = shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(20))
    private fun await(condition: () -> Boolean) = compose.waitUntil(5000) { pump(); condition() }
    private fun exists(text: String, substring: Boolean = false) =
        compose.onAllNodesWithText(text, substring=substring, useUnmergedTree=true).fetchSemanticsNodes().isNotEmpty()

    private fun start(adaptive: Boolean = false) {
        ViewerPreferences.htmlPreview = false
        ViewerPreferences.markdownFullWidth = false
        store.values[HostsModel.CATALOG_KEY]=CoreJson.encodeToString(HostCatalog(listOf(SavedHost("alpha","Studio")), "alpha"))
        compose.runOnUiThread {
            hosts=ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = HostsModel(store, signals) { saved ->
                    val fake=FileCore(saved, sink, files, failures).also(cores::add)
                    CoreHost.create(dev.verdeai.core.Config(1,saved.id,saved.label,null,null,1,"",0uL), EffectExecutor(store,saved.id,files=sink), fake)
                } as T
            })[HostsModel::class.java]
        }
        compose.setContent {
            MaterialTheme {
                val content: @Composable () -> Unit = {
                    backDispatcher = androidx.activity.compose.LocalOnBackPressedDispatcherOwner.current?.onBackPressedDispatcher
                    current?.let { (model, target) -> FileViewerScreen(model, target, onCitation={ citations.add(it) }, onBack={ backs.incrementAndGet() }) }
                }
                if (adaptive) AdaptiveWindow { content() } else content()
            }
        }
    }

    private fun open(path: String?, target: LineTarget? = null, decoders: FileDecoders = FakeDecoders,
                     owner: ViewModelStore = models, waitMs: Long = FileViewerModel.WAIT_MS): FileViewerModel {
        lateinit var model: FileViewerModel
        compose.runOnUiThread {
            model=ViewModelProvider(owner, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = FileViewerModel(hosts, "alpha", path, decoders, waitMs) as T
            })["file-${opened++}", FileViewerModel::class.java]
            current=model to target
        }
        return model
    }
    private var opened=0

    /** Files-tab file served by the `workspace.files.read` reader; [hostFile] is what the host holds now. */
    @Volatile private var hostFile=ExplorerFileView()
    private val reads=AtomicInteger()

    private fun openWorkspace(path: String, view: ExplorerFileView = editableView(path, "val x = 1\n")): FileViewerModel {
        hostFile=view
        lateinit var model: FileViewerModel
        compose.runOnUiThread {
            model=ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = FileViewerModel(hosts, "alpha", "/w/$path", FakeDecoders,
                    reader = { reads.incrementAndGet(); readOutcome(hostFile) },
                    saver = { host, save -> saveWorkspaceFile(host, "ws", "home", path, save) }) as T
            })["file-${opened++}", FileViewerModel::class.java]
            current=model to null
        }
        return model
    }

    private fun editableView(path: String, text: String, canEdit: Boolean = true, truncated: Boolean = false) =
        ExplorerFileView("ws", "home", path, result=ExplorerReadResult("home", path, size=text.encodeToByteArray().size.toULong(),
            kind=if (path.endsWith(".md")) "markdown" else "text", encoding="utf8", content=text, truncated=truncated,
            sha256=if (truncated) null else sha256(text)), can_edit=canEdit && !truncated)

    private fun saves() = core.events.filterIsInstance<EventWorkspaceFileSave>()
    private fun editButton() = compose.onAllNodesWithContentDescription("Edit file").fetchSemanticsNodes().isNotEmpty()
    private fun editing() = compose.onAllNodesWithTag(FILE_EDITOR_TAG).fetchSemanticsNodes().isNotEmpty()
    private fun startEditing(model: FileViewerModel, text: String) {
        await { editButton() }
        compose.onNodeWithContentDescription("Edit file").performClick()
        await { editing() }
        compose.onNodeWithContentDescription("Save file").assertIsNotEnabled()
        compose.onNodeWithTag(FILE_EDITOR_TAG).performTextReplacement(text)
        await { model.draft == text }
        compose.onNodeWithContentDescription("Save file").assertIsEnabled()
    }

    @Test fun readOutcomeMarksOnlyCompleteEditableText() {
        val text="# Title\n"
        val editable=readOutcome(editableView("a.md", text)) as EditableBytes
        assertEquals(sha256(text), editable.base.sha256)
        assertFalse(editable.base.bom)
        assertEquals(text, editable.bytes.decodeToString())
        assertTrue(readOutcome(editableView("a.txt", "\uFEFFhi")).let { it is EditableBytes && it.base.bom })
        assertTrue(readOutcome(editableView("a.txt", "x", canEdit=false)) is ByteArray)
        assertTrue(readOutcome(editableView("a.txt", "x", truncated=true)) is PartialBytes)
        // Images come through the native `file_open` path and are never editable.
        assertNull(readOutcome(editableView("a.png", "x")))
    }

    @Test fun editIsOfferedOnlyForCompleteEditableText() {
        start()
        val model=openWorkspace("src/a.kt")
        await { exists("val x = 1") }
        await { editButton() }
        assertTrue(model.canEdit())

        val readOnly=openWorkspace("src/b.kt", editableView("src/b.kt", "val y = 2\n", canEdit=false))
        await { exists("val y = 2") }
        assertFalse(editButton())
        assertFalse(readOnly.canEdit())

        val cut=openWorkspace("src/c.kt", editableView("src/c.kt", "val z = 3\n", truncated=true))
        await { exists("val z = 3") && compose.onAllNodesWithTag(FILE_PARTIAL_TAG).fetchSemanticsNodes().isNotEmpty() }
        assertFalse(editButton())
        assertFalse(cut.canEdit())

        files["/w/pic.png"]=byteArrayOf(1, 2, 3)
        val image=openWorkspace("pic.png", editableView("pic.png", "x"))
        await { compose.onAllNodesWithTag(FILE_IMAGE_TAG).fetchSemanticsNodes().isNotEmpty() }
        assertFalse(editButton())
        assertFalse(image.canEdit())
    }

    @OptIn(ExperimentalTestApi::class)
    @Test fun savingSendsTheReadHashAndShowsTheSavedText() {
        start()
        val model=openWorkspace("src/a.kt")
        await { exists("val x = 1") }
        startEditing(model, "val x = 2\n")
        compose.onNodeWithContentDescription("Save file").performClick()
        await { !editing() && exists("val x = 2") }
        val first=saves().single()
        assertEquals("ws", first.workspace_id)
        assertEquals("home", first.root)
        assertEquals("src/a.kt", first.path)
        assertEquals("val x = 2\n", first.content)
        assertEquals(sha256("val x = 1\n"), first.base_sha256)
        assertFalse(first.overwrite)
        assertEquals(sha256("val x = 2\n"), model.state.value.editBase?.sha256)
        assertEquals(1, reads.get())

        // The saved version is the base of the next edit; Ctrl+S saves from the keyboard.
        startEditing(model, "val x = 3\n")
        compose.onNodeWithTag(FILE_EDITOR_TAG).performKeyInput { withKeyDown(Key.CtrlLeft) { pressKey(Key.S) } }
        await { !editing() && exists("val x = 3") }
        assertEquals(sha256("val x = 2\n"), saves().last().base_sha256)
        assertEquals(1, reads.get())
    }

    @Test fun savingShowsProgressUntilTheHostAnswers() {
        start()
        val model=openWorkspace("notes.md", editableView("notes.md", "# Guide\n\nSee main.\n"))
        await { editButton() }
        startEditing(model, "# Guide\n\nSee main.\nMore.\n")
        core.holdSaves=true
        compose.onNodeWithContentDescription("Save file").performClick()
        await { compose.onAllNodesWithTag(FILE_EDIT_SAVING_TAG).fetchSemanticsNodes().isNotEmpty() }
        assertTrue(model.edit.value?.saving == true)
        core.releaseSaves()
        compose.runOnIdle { signals.network.value=NetworkState(true, "net-2") }
        await { !editing() }
        assertTrue(model.state.value.content is FileContent.Markdown)
    }

    @Test fun conflictReloadDiscardsMyEdits() {
        start()
        val model=openWorkspace("src/a.kt")
        await { exists("val x = 1") }
        startEditing(model, "mine\n")
        core.saveFailures.add("conflict")
        hostFile=editableView("src/a.kt", "theirs\n")
        compose.onNodeWithContentDescription("Save file").performClick()
        await { exists("This file changed on the computer") }
        compose.onNodeWithContentDescription("Reload").performClick()
        await { !editing() && exists("theirs") }
        assertFalse(exists("This file changed on the computer"))
        assertEquals(2, reads.get())
        assertEquals(sha256("theirs\n"), model.state.value.editBase?.sha256)
        assertEquals(1, saves().size)
    }

    @Test fun conflictOverwriteSavesMyText() {
        start()
        val model=openWorkspace("src/a.kt")
        await { exists("val x = 1") }
        startEditing(model, "mine\n")
        core.saveFailures.add("conflict")
        compose.onNodeWithContentDescription("Save file").performClick()
        await { exists("This file changed on the computer") }
        compose.onNodeWithContentDescription("Overwrite").performClick()
        await { !editing() && exists("mine") }
        val last=saves().last()
        assertEquals(2, saves().size)
        assertTrue(last.overwrite)
        assertEquals("mine\n", last.content)
        assertEquals(sha256("mine\n"), model.state.value.editBase?.sha256)
        assertEquals(1, reads.get())
    }

    @OptIn(ExperimentalTestApi::class)
    @Test fun unsavedChangesAskBeforeLeaving() {
        start()
        val model=openWorkspace("src/a.kt")
        await { exists("val x = 1") }
        // An unchanged draft closes without asking.
        compose.onNodeWithContentDescription("Edit file").performClick()
        await { editing() }
        compose.onNodeWithContentDescription("Cancel editing").performClick()
        await { !editing() }
        assertFalse(exists("Discard your changes?"))

        startEditing(model, "changed\n")
        compose.onNodeWithContentDescription("Back").performClick()
        await { exists("Discard your changes?") }
        compose.onNodeWithContentDescription("Keep editing").performClick()
        await { !exists("Discard your changes?") }
        assertTrue(editing())
        assertEquals("changed\n", model.draft)

        // System back and Escape close the editor, asking first.
        compose.runOnUiThread { backDispatcher!!.onBackPressed() }
        await { exists("Discard your changes?") }
        compose.onNodeWithContentDescription("Keep editing").performClick()
        await { !exists("Discard your changes?") }
        compose.onNodeWithTag(FILE_EDITOR_TAG).performKeyInput { pressKey(Key.Escape) }
        await { exists("Discard your changes?") }
        compose.onNodeWithContentDescription("Discard").performClick()
        await { !editing() && exists("val x = 1") }
        assertEquals(0, backs.get())

        startEditing(model, "changed again\n")
        compose.onNodeWithContentDescription("Back").performClick()
        await { exists("Discard your changes?") }
        compose.onNodeWithContentDescription("Discard").performClick()
        await { backs.get() == 1 }
        assertNull(model.edit.value)
        assertTrue(saves().isEmpty())
    }

    @Test fun failedSavesKeepTheDraftAndScopeDenialHidesEdit() {
        start()
        val model=openWorkspace("src/a.kt")
        await { exists("val x = 1") }
        startEditing(model, "draft\n")
        core.saveFailures.add("offline")
        compose.onNodeWithContentDescription("Save file").performClick()
        await { exists("Wait for the host connection, then try again.") }
        assertEquals("draft\n", model.draft)
        compose.onNodeWithContentDescription("Save file").assertIsEnabled()

        core.saveFailures.add("scope_denied")
        compose.onNodeWithContentDescription("Save file").performClick()
        await { exists("This device can't edit files. Pair it with chat access to edit.") }
        assertEquals("draft\n", model.draft)
        compose.onNodeWithContentDescription("Save file").assertIsNotEnabled()
        compose.onNodeWithContentDescription("Cancel editing").performClick()
        await { exists("Discard your changes?") }
        compose.onNodeWithContentDescription("Discard").performClick()
        await { !editing() && exists("val x = 1") }
        assertFalse(editButton())
        assertFalse(model.canEdit())
        assertEquals(2, saves().size)
    }

    @After fun cleanup() {
        compose.runOnUiThread { models.clear() }
        await { cores.all { it.freed } }
    }

    @Test fun signingOutDropsTheOpenDocument() {
        start()
        files["/home/u/notes.txt"]="secret notes\n".encodeToByteArray()
        val model=open("/home/u/notes.txt")
        await { exists("secret notes") }
        core.auth="signed_out"
        compose.runOnIdle { signals.network.value=NetworkState(true, "net-2") }
        await { model.state.value.content == null && model.state.value.problem == FileProblem.Unavailable }
        await { !exists("secret notes") }
        assertEquals(0, sink.size())
    }

    @Test fun fileErrorsKeepTimeoutAndServerFailuresDistinctFromNetwork() {
        val mapping = mapOf("offline" to FileProblem.Offline, "connecting" to FileProblem.Connecting, "timeout" to FileProblem.Timeout,
            "cancelled" to FileProblem.Interrupted, "busy" to FileProblem.Busy,
            "server_unavailable" to FileProblem.ServerUnavailable, "forbidden" to FileProblem.Forbidden,
            "host_file_too_large" to FileProblem.GatewayTooLarge, "too_large" to FileProblem.TooLarge,
            "unsupported" to FileProblem.Unsupported)
        for ((code, problem) in mapping) {
            assertEquals(problem, fileProblem(code))
            if (code != "offline") assertNotEquals("Can't reach the host", problemText(problem, MAX_DOCUMENT_BYTES).first)
        }
        for ((code, problem) in mapping.filterKeys { it !in setOf("too_large", "unsupported") }) {
            assertEquals(problem, (readFailure(code, true) as FileViewState).problem)
        }
        assertEquals(ViewerKind.Audio, viewerKind("a.M4A"))
        assertEquals(ViewerKind.Html, viewerKind("a.HTML"))
        assertEquals(FileKind.audio, viewerFetchKind("a.mp3"))
        assertTrue(isolatedHtml("<script>1</script>").contains("default-src 'none'"))
        assertTrue(isolatedHtml("<script>1</script>").contains("<script>1</script>"))
    }

    @Test fun previewRangesDoNotSkipTheReturnedSliceTwice() {
        for (start in listOf(7L, 35_000_000L, 5_000_000_000L)) {
            WebViewRangeStream("xyz".byteInputStream(), start).use { stream ->
                assertEquals(0, stream.available())
                assertEquals(start, stream.skip(start))
                assertEquals("xyz", stream.readBytes().decodeToString())
            }
        }
        // Also works when a future WebView consumes a partial body directly.
        WebViewRangeStream("xyz".byteInputStream(), 7).use { assertEquals("xyz", it.readBytes().decodeToString()) }
    }

    @Test fun previewAssetsStayInsideTheWorkspace() {
        val location = PreviewLocation("/w/story/index.html", "/w")
        assertEquals("/w/story/img/a b.png", location.resolve(android.net.Uri.parse("https://$PREVIEW_HOST/w/story/img/a%20b.png")))
        assertEquals("/w/font.ttf", location.resolve(android.net.Uri.parse("https://$PREVIEW_HOST/w/story/../font.ttf")))
        for (url in listOf("https://$PREVIEW_HOST/w/../../secret", "https://$PREVIEW_HOST/w2/x", "https://other/w/x", "file:///w/x", "https://$PREVIEW_HOST/w/%2e%2e/secret", "https://$PREVIEW_HOST:8443/w/x")) {
            assertNull(url, location.resolve(android.net.Uri.parse(url)))
        }
        assertEquals("text/css", previewMime("style.css", "application/octet-stream"))
        assertEquals("text/javascript", previewMime("script.js", null))
        assertEquals("audio/mpeg", previewMime("audio.mp3", null))
        assertFalse(isolatedHtml("<body/>").contains("Linked files aren't loaded"))
    }

    @Test fun pathsKindsAndLinesAreParsedConservatively() {
        assertEquals(ViewerKind.Markdown, viewerKind("/a/README.MD"))
        assertEquals(ViewerKind.Image, viewerKind("/a/b.JPeG"))
        assertEquals(ViewerKind.Pdf, viewerKind("/a/b.pdf"))
        assertEquals(ViewerKind.Office, viewerKind("/a/b.docx"))
        assertEquals(ViewerKind.Text, viewerKind("/a/Makefile"))
        assertEquals(ViewerKind.Text, viewerKind("/a/.env"))
        assertEquals(ViewerKind.Svg, viewerKind("/a/b.SVG"))
        assertEquals(FileKind.download, viewerFetchKind("/a/b.svg"))
        assertEquals(FileKind.html, viewerFetchKind("/a/index.htm"))
        assertEquals(FileKind.preview, viewerFetchKind("/a/b.docx"))
        assertEquals(FileKind.file, viewerFetchKind("/a/b.ts"))
        // The core owns the language map; the app sends every extension, lowercased.
        assertEquals("zig", diffLanguage("/w/src/provider_usage.zig"))
        assertEquals("py", diffLanguage("/w/Tool.PY"))
        assertEquals("ts", diffLanguage("web/src/greet.ts"))
        assertNull(diffLanguage("/w/Makefile"))
        assertNull(diffLanguage("/w/.gitignore"))
        assertNull(diffLanguage("/w/dir.d/notes."))
        assertEquals(MAX_TEXT_BYTES, viewerLimit(ViewerKind.Markdown))
        assertEquals(MAX_DOCUMENT_BYTES, viewerLimit(ViewerKind.Office))

        assertEquals("/w/src/a.ts", resolveFilePath("src/a.ts", "/w/"))
        assertEquals("/w/src/a.ts", resolveFilePath("./src/a.ts", "/w"))
        assertEquals("/abs/a.ts", resolveFilePath("/abs/a.ts", null))
        assertNull(resolveFilePath("src/a.ts", null))
        assertNull(resolveFilePath("src/a.ts", "relative-root"))
        assertNull(resolveFilePath("  ", "/w"))

        assertEquals(LineTarget(10, 20), LineTarget.of(10, 20))
        assertEquals(LineTarget(10, null), LineTarget.of(10, 5))
        assertNull(LineTarget.of(0, null))
        assertNull(LineTarget.of(null, 4))
        assertTrue(12 in LineTarget(10, 20) && 21 !in LineTarget(10, 20) && 10 in LineTarget(10))

        val text="a\r\nbb\n\nlast"
        val starts=lineStarts(text)
        assertArrayEquals(intArrayOf(0, 3, 6, 7), starts)
        assertEquals(listOf("a", "bb", "", "last"), starts.indices.map { text.substring(starts[it], lineEnd(text, starts, it)) })
        assertArrayEquals(intArrayOf(0), lineStarts(""))
        assertEquals("x", decodeText(byteArrayOf(0xEF.toByte(), 0xBB.toByte(), 0xBF.toByte(), 'x'.code.toByte())))
        assertNull(decodeText(byteArrayOf('a'.code.toByte(), 0)))
        assertNull(decodeText(byteArrayOf(0xFF.toByte(), 0xFE.toByte())))

        // The route keeps the whole path in one segment; D-06 ranges survive the trip.
        assertEquals("file/ws%201/10/12/%2Fw%2Fa%20b.md", Routes.file("ws 1", FileCitation("/w/a b.md", 10uL, 12uL)))
        assertEquals("file/ws/0/0/src%2Fa.ts", Routes.file("ws", FileCitation("src/a.ts")))
    }

    // Robolectric can't create Compose's color-space bitmaps; a plain Bitmap is enough here.
    private companion object {
        fun bitmap(w: Int, h: Int) = android.graphics.Bitmap.createBitmap(w, h, android.graphics.Bitmap.Config.ARGB_8888).asImageBitmap()
        fun sha256(text: String) = java.security.MessageDigest.getInstance("SHA-256").digest(text.encodeToByteArray()).joinToString("") { "%02x".format(it) }
        /** The core's user-readable save failures (workspace_explorer.zig). */
        val SAVE_MESSAGES = mapOf("conflict" to "This file changed on the computer.",
            "offline" to "Wait for the host connection, then try again.",
            "scope_denied" to "This device can't edit files. Pair it with chat access to edit.")
    }

    private object FakeDecoders : FileDecoders {
        override fun image(bytes: ByteArray): ImageBitmap? = bitmap(4, 3)
        override fun pdf(bytes: ByteArray): PdfDocument? = FakePdf()
    }

    private class FakePdf : PdfDocument {
        @Volatile var closed=false
        override val pageCount=2
        override fun aspect(index: Int)=0.75f
        override suspend fun render(index: Int, widthPx: Int): ImageBitmap? = if (closed) null else bitmap(8, 8)
        override fun close() { closed=true }
    }

    private class FakeSignals : AppSignals {
        override val foreground=MutableStateFlow(true)
        override val network=MutableStateFlow(NetworkState(true, "net-1"))
    }

    private fun buildLargeAuditMarkdown(): String = buildString {
        append("# Desktop UX Audit\n\n")
        for (section in 1..45) {
            append("## Section $section Finding\n\n")
            append("- Observed evidence in `/home/volt/development/verde_workspace/verde/packages/desktop/src/ui/sidebar.zig` with **bold** and `inline code`.\n")
            append("- Repeated detail line for section $section: " + "audit finding context with clear rationale. ".repeat(32) + "\n\n")
            if (section == 20) {
                append("```zig\nconst marker = \"inside fence\";\n// ## Not a heading\n```\n\n")
            }
        }
        append("## Final Conclusion\n\nEnd of audit.\n")
    }

    @Test fun markdownChunksKeepSmallDocsSingleAndSplitLargeAuditSafely() {
        val small = "# Small\n\nHello.\n"
        assertEquals(listOf(small), markdownChunks(small))

        val audit = buildLargeAuditMarkdown()
        assertTrue("Audit should exceed 64 KiB (actual=${audit.encodeToByteArray().size})", audit.encodeToByteArray().size > 70 * 1024)
        val chunks = markdownChunks(audit)
        assertTrue("Expected >= 3 chunks, got ${chunks.size}", chunks.size >= 3)
        chunks.forEach { chunk ->
            assertTrue("Chunk exceeded 30 KiB: ${chunk.encodeToByteArray().size}", chunk.encodeToByteArray().size <= MARKDOWN_CHUNK_BYTES)
        }
        assertEquals(audit, chunks.joinToString(""))
        // Never splits inside the normal fenced code block.
        assertTrue(chunks.any { it.contains("```zig\nconst marker = \"inside fence\";\n// ## Not a heading\n```") })
    }

    @Test @Config(qualifiers = "w882dp-h900dp")
    fun largeAuditMarkdownOpensRenderedWithPreviewSourceAndWidthToggleOnFoldAcrossRoutes() {
        val audit = buildLargeAuditMarkdown()
        val small = "# Small Guide\n\nShort summary.\n"
        val citationPath = "/home/volt/development/verde_workspace/verde/tmp/desktop-ux-review/desktop-ux-audit.md"
        files[citationPath] = audit.encodeToByteArray()
        files["/w/small.md"] = small.encodeToByteArray()
        start(adaptive = true)

        // 1. Companion/chat citation route (~75 KB audit): renders Preview by default (not raw line-numbered text), with Source & Width toggles.
        val auditModel = open(citationPath)
        await { auditModel.state.value.content is FileContent.Markdown }
        assertTrue(core.markdownQueries.size >= 3)
        assertTrue(core.markdownQueries.all { it.encodeToByteArray().size <= 64 * 1024 })
        compose.onNodeWithTag(FILE_MARKDOWN_TAG).assertExists()
        compose.onAllNodesWithTag(FILE_LINE_TAG).assertCountEquals(0)
        compose.onNodeWithTag(FILE_MODE_TOGGLE_TAG).assert(hasText("Source")).assertContentDescriptionEquals("Show source")
        compose.onNodeWithTag(FILE_WIDTH_TOGGLE_TAG).assert(hasText("Full width")).assertContentDescriptionEquals("Full width")

        // Readable default caps width at <= 720dp on 882dp Fold; tapping Full width expands beyond 720dp and back.
        val readableWidth = compose.onNodeWithTag(FILE_MARKDOWN_FRAME_TAG).getUnclippedBoundsInRoot().let { it.right - it.left }
        assertTrue("Expected readable width <= 722dp, got $readableWidth", readableWidth <= TRANSCRIPT_TEXT_MAX_WIDTH + 2.dp)
        compose.onNodeWithTag(FILE_WIDTH_TOGGLE_TAG).performClick()
        compose.waitForIdle()
        compose.onNodeWithTag(FILE_WIDTH_TOGGLE_TAG).assert(hasText("Readable")).assertContentDescriptionEquals("Readable width")
        val fullWidth = compose.onNodeWithTag(FILE_MARKDOWN_FRAME_TAG).getUnclippedBoundsInRoot().let { it.right - it.left }
        assertTrue("Expected full width > readable width ($fullWidth vs $readableWidth)", fullWidth > readableWidth + 80.dp)
        compose.onNodeWithTag(FILE_WIDTH_TOGGLE_TAG).performClick()
        compose.waitForIdle()
        compose.onNodeWithTag(FILE_WIDTH_TOGGLE_TAG).assert(hasText("Full width"))

        // Switching to Source shows line-numbered Markdown and hides width toggle; Preview returns to rendered Markdown.
        compose.onNodeWithTag(FILE_MODE_TOGGLE_TAG).performClick()
        compose.waitForIdle()
        compose.onAllNodesWithTag(FILE_LINE_TAG).fetchSemanticsNodes().let { assertTrue(it.isNotEmpty()) }
        compose.onNodeWithTag(FILE_MODE_TOGGLE_TAG).assert(hasText("Preview")).assertContentDescriptionEquals("Preview")
        compose.onNodeWithTag(FILE_WIDTH_TOGGLE_TAG).assertDoesNotExist()
        compose.onNodeWithTag(FILE_MODE_TOGGLE_TAG).performClick()
        compose.waitForIdle()
        compose.onNodeWithTag(FILE_MARKDOWN_TAG).assertExists()
        compose.onNodeWithTag(FILE_WIDTH_TOGGLE_TAG).assertExists()

        // 2. Files-tab route on the same ~75 KB audit: renders Preview consistently + keeps Edit + Width + Source.
        val wsAudit = openWorkspace("tmp/desktop-ux-review/desktop-ux-audit.md",
            editableView("tmp/desktop-ux-review/desktop-ux-audit.md", audit))
        await { wsAudit.state.value.content is FileContent.Markdown }
        compose.onNodeWithTag(FILE_MARKDOWN_TAG).assertExists()
        compose.onNodeWithTag(FILE_MODE_TOGGLE_TAG).assert(hasText("Source"))
        compose.onNodeWithTag(FILE_WIDTH_TOGGLE_TAG).assertExists()
        assertTrue(editButton())

        // 3. Small Markdown citation: renders in 1 query with the same Preview/Source + Width controls.
        val beforeSmall = core.markdownQueries.size
        val smallModel = open("/w/small.md")
        await { smallModel.state.value.content is FileContent.Markdown }
        assertEquals(1, core.markdownQueries.size - beforeSmall)
        compose.onNodeWithTag(FILE_MARKDOWN_TAG).assertExists()
        compose.onNodeWithTag(FILE_MODE_TOGGLE_TAG).assert(hasText("Source"))
    }

    @Test @Config(qualifiers = "w360dp-h780dp")
    fun largeAuditMarkdownOnPhoneOpensRenderedWithSourceToggleAndNoWidthToggle() {
        val audit = buildLargeAuditMarkdown()
        val citationPath = "/home/volt/development/verde_workspace/verde/tmp/desktop-ux-review/desktop-ux-audit.md"
        files[citationPath] = audit.encodeToByteArray()
        start(adaptive = true)

        val model = open(citationPath)
        await { model.state.value.content is FileContent.Markdown }
        compose.onNodeWithTag(FILE_MARKDOWN_TAG).assertExists()
        compose.onNodeWithTag(FILE_MODE_TOGGLE_TAG).assert(hasText("Source"))
        compose.onNodeWithTag(FILE_WIDTH_TOGGLE_TAG).assertDoesNotExist()
    }

    private class Store : SecureStore {
        val values=ConcurrentHashMap<String,String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) { values[key]=value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    /** Settles `file_open` at once: a failure code, or success with the body in the sink. */
    private class FileCore(val saved: SavedHost, val sink: FileSink, val files: Map<String, ByteArray>,
                           val failures: Map<String, String>) : CoreBridge {
        val events=CopyOnWriteArrayList<Event>()
        val highlightLanguages=CopyOnWriteArrayList<String>()
        val markdownQueries=CopyOnWriteArrayList<String>()
        private val operations=ConcurrentHashMap<String, Operation>()
        @Volatile var auth="paired"
        @Volatile var lifecycle=Lifecycle.foreground
        @Volatile var freed=false
        private var sequence=0
        /** Failure codes for the next `workspace_file_save` intents, in order. */
        val saveFailures=ConcurrentLinkedQueue<String>()
        /** Leaves saves pending until [releaseSaves]. */
        @Volatile var holdSaves=false
        private val heldSaves=CopyOnWriteArrayList<EventWorkspaceFileSave>()
        @Volatile private var saveView: ExplorerSaveView?=null
        fun releaseSaves() { holdSaves=false; heldSaves.forEach(::settleSave); heldSaves.clear() }
        private fun settleSave(save: EventWorkspaceFileSave) {
            val failure=saveFailures.poll()
            operations[save.intent_id]=if (failure != null) Operation(save.intent_id, "failed",
                LocalError(domain="workspace", code=failure, message=SAVE_MESSAGES[failure].orEmpty(), retryable=failure == "offline"))
            else {
                saveView=ExplorerSaveView(save.workspace_id, save.root, save.path, result=ExplorerWriteResult(save.root, save.path,
                    save.content.encodeToByteArray().size.toULong(), sha256(save.content)))
                Operation(save.intent_id, "succeeded", null)
            }
        }
        override fun create(config: ByteArray)=1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded=CoreJson.decodeFromString<Event>(event.decodeToString())
            events.add(decoded)
            if (decoded is EventBackground) lifecycle=Lifecycle.background
            if (decoded is EventForeground) lifecycle=Lifecycle.foreground
            if (decoded is EventWorkspaceFileSave) {
                if (holdSaves) { heldSaves.add(decoded); operations[decoded.intent_id]=Operation(decoded.intent_id, "pending", null) }
                else settleSave(decoded)
            }
            if (decoded is EventFileOpen) {
                val failure=if (lifecycle != Lifecycle.foreground) "cancelled" else failures[decoded.path]
                val body=files[decoded.path]
                operations[decoded.intent_id]=when {
                    failure != null -> Operation(decoded.intent_id, "failed",
                        LocalError(domain="file", code=failure, message="", retryable=failure in setOf("offline", "timeout", "cancelled", "busy", "server_unavailable", "unauthorized")))
                    body == null -> Operation(decoded.intent_id, "failed", LocalError(domain="file", code="not_found", message=""))
                    else -> { sink.put(decoded.intent_id, FileBody(body, null)); Operation(decoded.intent_id, "succeeded", null) }
                }
            }
            val effects=listOf<Effect>(EffectStateChanged("s${sequence++}","1","1",listOf("hosts","operations","home","workspaces")))
            return CoreJson.encodeToString(EffectBatch(1,"1",effects)).encodeToByteArray()
        }
        override fun query(host: Long, selector: String): ByteArray = when {
            selector == "hosts" -> CoreJson.encodeToString(HostsQuery(1,"1",HostsView(listOf(HostView(saved.id,saved.label,null,null,null,
                "ready",lifecycle,auth,"ready",emptyList(),emptyList(),null,null,false,null)),operations.values.toList()),null))
            selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1,"1",OperationsView(operations.values.toList()),null))
            selector == "workspace_file_save" -> CoreJson.encodeToString(ExplorerSaveQuery(1,"1",saveView,null))
            selector.startsWith("{") -> utility(Json.parseToJsonElement(selector).jsonObject)
            else -> """{"api_version":1,"revision":"1","data":null,"error":{"domain":"input","code":"not_found","message":""}}"""
        }.encodeToByteArray()
        private fun utility(q: JsonObject): String {
            val text=q["text"]!!.jsonPrimitive.content
            val bytes=text.encodeToByteArray().size
            val data=when (q["utility"]!!.jsonPrimitive.content) {
                "highlight" -> {
                    highlightLanguages.add(q["language"]!!.jsonPrimitive.content)
                    """{"spans":[{"start":0,"end":5,"kind":"keyword"}]}"""
                }
                // Enforce the core's real 64 KiB single-query cap and return heading nodes from each chunk.
                else -> {
                    markdownQueries.add(text)
                    if (bytes > 64 * 1024) return """{"api_version":1,"revision":"1","data":null,"error":{"domain":"render","code":"resource_limit","message":"Rendering budget exceeded."}}"""
                    val heading = text.lineSequence().firstOrNull { it.startsWith("#") }?.trimStart('#', ' ')?.replace("\"", "\\\"") ?: "Guide"
                    """{"nodes":[{"kind":"document","start":0,"end":$bytes,"children":[
                        {"kind":"heading","start":0,"end":7,"level":1,"children":[{"kind":"text","start":2,"end":7,"text":"$heading","children":[]}]},
                        {"kind":"paragraph","start":9,"end":18,"children":[{"kind":"text","start":9,"end":18,"text":"See main.","children":[]}]}]}]}"""
                }
            }
            return """{"api_version":1,"revision":"1","data":$data,"error":null}"""
        }
        override fun free(host: Long) { freed=true }
    }
}
