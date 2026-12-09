package dev.verdeai.app

import android.os.Looper
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.io.ByteArrayOutputStream
import java.time.Duration
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Unit + Fold-width Compose UI verification for cross-host file citation routing, access
 * boundaries, ambiguous-path host selection, and preview/download across README/manifest/DOCX/ZIP.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w882dp-h900dp")
class FileCitationRoutingTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private val store = MemoryStore()
    private val cores = ConcurrentHashMap<String, MockHostCore>()

    @After fun cleanup() {
        compose.runOnUiThread { models.clear() }
        compose.waitForIdle()
    }

    private fun pump() = shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(20))
    private fun await(condition: () -> Boolean) = compose.waitUntil(5_000) { pump(); condition() }

    private fun hostProjection(
        hostId: String,
        label: String,
        runtimeId: String,
        workspaces: List<Workspace>,
        authState: String = "paired",
        phase: String = "ready",
        scopes: List<String> = listOf("chat:read", "repository:read"),
    ): DeviceProjection {
        val view = HostView(
            host_id = hostId,
            label = label,
            https_url = "https://$hostId.example",
            runtime_id = runtimeId,
            instance_id = "inst-$hostId",
            phase = phase,
            lifecycle = Lifecycle.foreground,
            auth_state = authState,
            sync_state = if (phase == "ready") "ready" else "loading",
            capabilities = emptyList(),
            scopes = scopes,
            retry_at_ms = null,
            trust_proposal = null,
            update_required = false,
            error = null,
        )
        return DeviceProjection(
            hostId = hostId,
            label = label,
            row = HostRow(SavedHost(hostId, label), view),
            workspaces = WorkspacesView(workspaces, false, false, null, HistoryView("", emptyList(), null, false, null)),
            synced = true,
        )
    }

    private fun ws(id: String, label: String, path: String, bindings: List<RepositoryBinding> = emptyList()) = Workspace(
        workspace_id = id,
        label = label,
        path = path,
        open = true,
        panes = emptyList(),
        threads = emptyList(),
        repositories = if (bindings.isEmpty()) emptyList() else listOf(Repository("primary", "Primary", null, null, bindings)),
    )

    private val lightningDevice get() = hostProjection(
        hostId = "lightning",
        label = "Lightning",
        runtimeId = "rt-lightning",
        workspaces = listOf(
            ws(COMPANIONS_WORKSPACE_ID, "Companions", "/home/volt/.local/share/verde/Native/companions"),
            ws("dd1e48af92e33f49", "verde_workspace", "/home/volt/development/verde_workspace"),
        ),
    )

    private val slsDevice get() = hostProjection(
        hostId = "sls",
        label = "SLS",
        runtimeId = "rt-sls",
        workspaces = listOf(
            ws(
                "b9fb95249045d321",
                "mirage",
                "/home/rtg/development/clients/mirage",
                bindings = listOf(RepositoryBinding("rt-sls", "/home/rtg/development/clients/mirage", "available")),
            ),
            ws("baaa819e66d8f3be", "verde", "/home/rtg/development/verde"),
        ),
    )

    @Test fun mossOnLightningResolvesAllMirageBundleCitationsDirectlyToSls() {
        val base = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall"
        val paths = listOf(
            "$base/README.md",
            "$base/manifest.json",
            "$base/Fall-2026-Report-Bundle-Guide.docx",
            "$base/mirage_bundled_reports_fall_2026.zip",
        )
        for (path in paths) {
            val res = resolveFileCitation(FileCitation(path), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, slsDevice))
            assertEquals(FileCitationResolution.Direct("sls", "b9fb95249045d321", "SLS"), res)
        }
    }

    @Test fun preservesAccessBoundariesScopesRevocationSiblingPrefixAndRelativePaths() {
        val base = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/README.md"

        // Sibling directory sharing a prefix must never match `/home/rtg/development/clients/mirage`.
        assertFalse(pathWithinRoot("/home/rtg/development/clients/mirage-other/README.md", "/home/rtg/development/clients/mirage"))
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation("/home/rtg/development/clients/mirage-other/README.md"), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, slsDevice)),
        )

        // Out-of-workspace path and path traversal stay on origin (gateway rejects with No access / invalid_path).
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation("/etc/passwd"), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, slsDevice)),
        )
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation("/home/rtg/development/clients/mirage/../../.ssh/id_rsa"), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, slsDevice)),
        )

        // Relative paths never cross hosts.
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation("README.md"), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, slsDevice)),
        )

        // Host lacking repository:read scope is never routed to.
        val noRepoReadSls = hostProjection(
            "sls", "SLS", "rt-sls", slsDevice.workspaces!!.items, scopes = listOf("chat:read"),
        )
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation(base), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, noRepoReadSls)),
        )

        // Revoked / unpaired host is never routed to.
        val revokedSls = hostProjection(
            "sls", "SLS", "rt-sls", slsDevice.workspaces!!.items, authState = "revoked",
        )
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation(base), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, revokedSls)),
        )

        // Foreign-runtime or unavailable repository bindings are ignored (mirrors gateway served_files.zig).
        val foreignBindingHost = hostProjection(
            "other",
            "Other",
            "rt-other",
            listOf(
                ws(
                    "ws-other",
                    "mirage-proxy",
                    "/home/other/local",
                    bindings = listOf(
                        RepositoryBinding("rt-sls", "/home/rtg/development/clients/mirage", "available"),
                        RepositoryBinding("rt-other", "/home/rtg/development/clients/mirage", "unavailable"),
                    ),
                ),
            ),
        )
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation(base), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, foreignBindingHost)),
        )

        // Nested workspaces on the same host pick the longest root without ambiguity.
        val nestedSls = hostProjection(
            "sls",
            "SLS",
            "rt-sls",
            listOf(
                ws("b9fb95249045d321", "mirage", "/home/rtg/development/clients/mirage"),
                ws("382cddf88ec72c98", "ad_assets", "/home/rtg/development/clients/mirage/ad_assets"),
            ),
        )
        assertEquals(
            FileCitationResolution.Direct("sls", "382cddf88ec72c98", "SLS"),
            resolveFileCitation(
                FileCitation("/home/rtg/development/clients/mirage/ad_assets/banner.png"),
                "lightning",
                COMPANIONS_WORKSPACE_ID,
                listOf(lightningDevice, nestedSls),
            ),
        )
    }

    @Test fun ambiguousPathsPromptInCompanionChatAndStayDirectInsideOwnProjectWorkspace() {
        val sharedPath = "/home/shared/mirage/report/README.md"
        val sls = hostProjection("sls", "SLS", "rt-sls", listOf(ws("ws-sls", "mirage", "/home/shared/mirage")))
        val mac = hostProjection("mac", "Mac Studio", "rt-mac", listOf(ws("ws-mac", "mirage-mac", "/home/shared/mirage")))

        // From Moss on Lightning, two matching paired hosts produce Ambiguous.
        val companionRes = resolveFileCitation(FileCitation(sharedPath), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, sls, mac))
        assertTrue(companionRes is FileCitationResolution.Ambiguous)
        val candidates = (companionRes as FileCitationResolution.Ambiguous).candidates
        assertEquals(listOf("sls", "mac"), candidates.map { it.hostId })

        // From inside SLS's own mirage workspace, the same path stays direct to SLS.
        val projectRes = resolveFileCitation(FileCitation(sharedPath), "sls", "ws-sls", listOf(lightningDevice, sls, mac))
        assertEquals(FileCitationResolution.Direct("sls", "ws-sls", null), projectRes)

        // Dialog UI renders both matching devices and picks the selected host.
        var picked: FileCitationTarget? = null
        compose.setContent {
            VerdeTheme {
                AmbiguousFileHostDialog(
                    citation = FileCitation(sharedPath),
                    candidates = candidates,
                    onPick = { picked = it },
                    onDismiss = {},
                )
            }
        }
        compose.onNodeWithText("Choose device for README.md").assertIsDisplayed()
        compose.onNodeWithText("SLS").assertIsDisplayed()
        compose.onNodeWithText("Mac Studio").assertIsDisplayed()
        compose.onNodeWithTag("pick-file-host-mac").performClick()
        assertEquals("mac", picked?.hostId)
        assertEquals("ws-mac", picked?.workspaceId)
    }

    @Test fun crossHostViewerPreviewsReadmeManifestDocxAndDownloadsDocxAnd25MbZipFromSlsWithoutTouchingLightning() {
        val base = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall"
        val readmePath = "$base/README.md"
        val manifestPath = "$base/manifest.json"
        val docxPath = "$base/Fall-2026-Report-Bundle-Guide.docx"
        val zipPath = "$base/mirage_bundled_reports_fall_2026.zip"

        val sinks = ConcurrentHashMap<String, FileSink>()
        val lightningSink = FileSink().also { sinks["lightning"] = it }
        val slsSink = FileSink().also { sinks["sls"] = it }
        val lightningCore = MockHostCore(SavedHost("lightning", "Lightning"), lightningSink, allowedRoot = "/home/volt")
        val slsCore = MockHostCore(
            SavedHost("sls", "SLS"),
            slsSink,
            allowedRoot = "/home/rtg/development/clients/mirage",
            files = mapOf(
                readmePath to MockFile("# Mirage Fall 2026\n\nAll 46 PDFs verified.".encodeToByteArray()),
                manifestPath to MockFile("""{"territories":11,"pdfs":46}""".encodeToByteArray()),
                docxPath to MockFile(
                    bytes = "PK\u0003\u0004docx-original".encodeToByteArray(),
                    previewBytes = "%PDF-1.4 fake-docx-preview".encodeToByteArray(),
                ),
                zipPath to MockFile(bytes = ByteArray(1024) { 0x5A }, reportedPreviewSize = 25_335_946L),
            ),
        )
        cores["lightning"] = lightningCore
        cores["sls"] = slsCore
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(
            HostCatalog(listOf(SavedHost("lightning", "Lightning"), SavedHost("sls", "SLS")), "lightning"),
        )
        lateinit var hosts: HostsModel
        lateinit var browse: BrowseModel
        compose.runOnUiThread {
            val provider = ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = when (modelClass) {
                    HostsModel::class.java -> HostsModel(store) { saved ->
                        CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id, files = sinks[saved.id]!!), cores[saved.id]!!)
                    }
                    else -> BrowseModel(hosts)
                } as T
            })
            hosts = provider[HostsModel::class.java]
            browse = provider[BrowseModel::class.java]
        }
        await { browse.state.value.hostId == "lightning" }

        // 1. README.md routed from Lightning's Moss to SLS renders formatted markdown with "SLS" subtitle, never hitting Lightning.
        compose.setContent {
            VerdeTheme {
                FileRoute(
                    hosts = hosts,
                    browse = browse,
                    workspaceId = "b9fb95249045d321",
                    rawPath = readmePath,
                    line = null,
                    endLine = null,
                    onCitation = {},
                    onBack = {},
                    hostId = "sls",
                    devices = listOf(lightningDevice, slsDevice),
                )
            }
        }
        await { compose.onAllNodesWithText("Mirage Fall 2026", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("README.md").assertIsDisplayed()
        compose.onNodeWithText("SLS").assertIsDisplayed()
        assertEquals(0, lightningCore.fileOpens.size)
        assertEquals(listOf(readmePath to FileKind.file), slsCore.fileOpens.map { it.path to it.kind })

        // 2. manifest.json previews JSON directly from SLS.
        val manifestModel = FileViewerModel(hosts, "sls", manifestPath, decoders = TestDecoders)
        await { manifestModel.state.value.content is FileContent.Text }
        val manifestContent = manifestModel.state.value.content as FileContent.Text
        assertTrue(manifestContent.text.contains("\"pdfs\":46"))

        // 3. Fall-2026-Report-Bundle-Guide.docx previews via FileKind.preview (PDF) and downloads original bytes via FileKind.download.
        val docxModel = FileViewerModel(hosts, "sls", docxPath, decoders = TestDecoders)
        await { docxModel.state.value.content is FileContent.Pdf }
        val downloadedDocx = ByteArrayOutputStream()
        docxModel.save(write = { it.copyTo(downloadedDocx) }, discard = {})
        await { docxModel.download.value == DownloadStatus.Saved }
        assertEquals("PK\u0003\u0004docx-original", downloadedDocx.toString(Charsets.UTF_8.name()))

        // 4. 25.3 MB ZIP fails preview immediately with TooLarge (authorized & existing on SLS), then downloads cleanly via FileKind.download.
        val zipModel = FileViewerModel(hosts, "sls", zipPath, decoders = TestDecoders)
        await { zipModel.state.value.problem == FileProblem.TooLarge }
        val downloadedZip = ByteArrayOutputStream()
        zipModel.save(write = { it.copyTo(downloadedZip) }, discard = {})
        await { zipModel.download.value == DownloadStatus.Saved }
        assertEquals(1024, downloadedZip.size())
        assertTrue(slsCore.fileOpens.any { it.path == zipPath && it.kind == FileKind.download })

        // 5. Unauthorized path falls back to Lightning and displays Forbidden ("No access").
        val forbiddenModel = FileViewerModel(hosts, "lightning", "/etc/passwd", decoders = TestDecoders)
        await { forbiddenModel.state.value.problem == FileProblem.Forbidden }
        assertEquals(listOf("/etc/passwd"), lightningCore.fileOpens.map { it.path })
    }

    private class MemoryStore : SecureStore {
        val values = mutableMapOf<String, String>()
        override suspend fun get(key: String) = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    private data class MockFile(
        val bytes: ByteArray,
        val previewBytes: ByteArray? = null,
        val reportedPreviewSize: Long? = null,
    )

    private object TestDecoders : FileDecoders {
        override fun image(bytes: ByteArray) = null
        override fun pdf(bytes: ByteArray) = object : PdfDocument {
            override val pageCount = 1
            override fun aspect(index: Int) = 0.75f
            override suspend fun render(index: Int, widthPx: Int) = null
            override fun close() {}
        }
    }

    private class MockHostCore(
        private val saved: SavedHost,
        private val sink: FileSink,
        private val allowedRoot: String,
        private val files: Map<String, MockFile> = emptyMap(),
    ) : CoreBridge {
        val fileOpens = CopyOnWriteArrayList<EventFileOpen>()
        private val operations = ConcurrentHashMap<String, Operation>()
        private var seq = 0
        private val row = HostView(
            saved.id, saved.label, "https://${saved.id}.example", "rt-${saved.id}", null, "ready",
            Lifecycle.foreground, "paired", "ready", emptyList(), listOf("chat:read", "repository:read"),
            null, null, false, null,
        )

        override fun create(config: ByteArray) = 1L

        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            if (decoded is EventFileOpen) {
                fileOpens += decoded
                val file = files[decoded.path]
                operations[decoded.intent_id] = when {
                    !pathWithinRoot(decoded.path, allowedRoot) ->
                        Operation(decoded.intent_id, "failed", LocalError("file", "forbidden", "This file is outside the host's workspaces."))
                    file == null ->
                        Operation(decoded.intent_id, "failed", LocalError("file", "not_found", "File not found."))
                    decoded.kind != FileKind.download && (file.reportedPreviewSize ?: file.bytes.size.toLong()) > decoded.max_bytes.toLong() ->
                        Operation(decoded.intent_id, "failed", LocalError("file", "too_large", "Too large to preview."))
                    else -> {
                        val payload = if (decoded.kind == FileKind.preview) (file.previewBytes ?: file.bytes) else file.bytes
                        sink.put(decoded.intent_id, FileBody(payload, null))
                        Operation(decoded.intent_id, "succeeded", null)
                    }
                }
            }
            val effects = listOf<Effect>(EffectStateChanged("s${seq++}", "1", "1", listOf("hosts", "operations")))
            return CoreJson.encodeToString(EffectBatch(1, "1", effects)).encodeToByteArray()
        }

        override fun query(host: Long, selector: String): ByteArray = when {
            selector == "hosts" -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
            selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(operations.values.toList()), null))
            selector.startsWith("{") -> {
                val q = CoreJson.parseToJsonElement(selector).jsonObject
                if ((q["utility"] as JsonPrimitive).content == "markdown") {
                    val text = (q["text"] as JsonPrimitive).content
                    val blocks = text.lines().filter { it.isNotBlank() }.map { line ->
                        if (line.startsWith("# ")) MarkdownNode("heading", 0uL, 0uL, null, 1, null, null, null, listOf(MarkdownNode("text", 0uL, 0uL, line.removePrefix("# "), null, null, null, null, emptyList())))
                        else MarkdownNode("paragraph", 0uL, 0uL, null, null, null, null, null, listOf(MarkdownNode("text", 0uL, 0uL, line, null, null, null, null, emptyList())))
                    }
                    CoreJson.encodeToString(MarkdownQuery(1, "1", MarkdownView(listOf(MarkdownNode("document", 0uL, 0uL, null, null, null, null, null, blocks))), null))
                } else {
                    """{"api_version":1,"revision":"1","data":{"spans":[]},"error":null}"""
                }
            }
            else -> """{"api_version":1,"revision":"1","data":null,"error":null}"""
        }.encodeToByteArray()

        override fun free(host: Long) {}
    }
}
