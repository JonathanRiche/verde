package dev.verdeai.app

import android.os.Looper
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.lifecycle.ViewModelStoreOwner
import androidx.lifecycle.viewmodel.compose.LocalViewModelStoreOwner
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
import java.security.MessageDigest
import java.time.Duration
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Unit + Fold-width Compose UI verification for cross-host file citation routing, access
 * boundaries, ambiguous-path selection, universal Edit (open -> edit -> save -> reopen,
 * extensionless files, conflicts, unsaved changes, read-only & truncated guards), and
 * README/manifest/DOCX/ZIP preview & download.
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

    private object NoTargets : DownloadTargets {
        override fun keep(uri: android.net.Uri) = Unit
        override fun open(uri: android.net.Uri) = error("not used")
        override fun size(uri: android.net.Uri): Long? = null
        override fun sync(output: java.io.OutputStream) = Unit
        override fun release(uri: android.net.Uri) = Unit
        override fun delete(uri: android.net.Uri) = Unit
    }

    private fun pump() = shadowOf(Looper.getMainLooper()).idle()
    private fun await(condition: () -> Boolean) = compose.waitUntil(10_000) { pump(); condition() }
    private fun sha256(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    private fun hostProjection(
        hostId: String,
        label: String,
        runtimeId: String,
        workspaces: List<Workspace>,
        authState: String = "paired",
        phase: String = "ready",
        scopes: List<String> = listOf("chat:read", "repository:read", "chat:write"),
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
            capabilities = listOf("workspace.files.write.v1"),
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

    @Test fun resolveWorkspaceFileTargetHandlesHomeNestedExtraFoldersAndExtensionlessFiles() {
        val slsWorkspaces = slsDevice.workspaces!!.items
        assertEquals(
            WorkspaceFileTarget("b9fb95249045d321", HOME_ROOT, "bi-platform/report-bundles/2026-fall/README.md"),
            resolveWorkspaceFileTarget(
                "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/README.md",
                "b9fb95249045d321",
                slsWorkspaces,
            ),
        )
        // Extensionless and dotfile paths resolve cleanly under home root.
        assertEquals(
            WorkspaceFileTarget("b9fb95249045d321", HOME_ROOT, "Makefile"),
            resolveWorkspaceFileTarget("/home/rtg/development/clients/mirage/Makefile", "b9fb95249045d321", slsWorkspaces),
        )
        assertEquals(
            WorkspaceFileTarget("b9fb95249045d321", HOME_ROOT, ".env"),
            resolveWorkspaceFileTarget("/home/rtg/development/clients/mirage/.env", "b9fb95249045d321", slsWorkspaces),
        )
        // Extra verde.toml explorer root resolves to its folder root id.
        val extraRoots = listOf(
            ExplorerRoot("home", "mirage", "/home/rtg/development/clients/mirage", true),
            ExplorerRoot("shared-docs", "shared-docs", "/srv/shared-docs", false),
        )
        assertEquals(
            WorkspaceFileTarget("b9fb95249045d321", "shared-docs", "notes/guide.md"),
            resolveWorkspaceFileTarget("/srv/shared-docs/notes/guide.md", "b9fb95249045d321", slsWorkspaces, extraRoots),
        )
        // Out-of-workspace, sibling prefix, traversal, and root dir itself never return a target.
        assertNull(resolveWorkspaceFileTarget("/home/rtg/development/clients/mirage-other/README.md", "b9fb95249045d321", slsWorkspaces))
        assertNull(resolveWorkspaceFileTarget("/home/rtg/development/clients/mirage", "b9fb95249045d321", slsWorkspaces))
        assertNull(resolveWorkspaceFileTarget("/etc/passwd", "b9fb95249045d321", slsWorkspaces))
        assertNull(resolveWorkspaceFileTarget("/home/rtg/development/clients/mirage/../secret", "b9fb95249045d321", slsWorkspaces))
    }

    @Test fun preservesAccessBoundariesScopesRevocationSiblingPrefixAndRelativePaths() {
        val base = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/README.md"

        assertFalse(pathWithinRoot("/home/rtg/development/clients/mirage-other/README.md", "/home/rtg/development/clients/mirage"))
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation("/home/rtg/development/clients/mirage-other/README.md"), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, slsDevice)),
        )
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation("/etc/passwd"), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, slsDevice)),
        )
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation("/home/rtg/development/clients/mirage/../../.ssh/id_rsa"), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, slsDevice)),
        )
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation("README.md"), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, slsDevice)),
        )

        val noRepoReadSls = hostProjection("sls", "SLS", "rt-sls", slsDevice.workspaces!!.items, scopes = listOf("chat:read"))
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation(base), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, noRepoReadSls)),
        )

        val revokedSls = hostProjection("sls", "SLS", "rt-sls", slsDevice.workspaces!!.items, authState = "revoked")
        assertEquals(
            FileCitationResolution.Direct("lightning", COMPANIONS_WORKSPACE_ID, null),
            resolveFileCitation(FileCitation(base), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, revokedSls)),
        )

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

        val companionRes = resolveFileCitation(FileCitation(sharedPath), "lightning", COMPANIONS_WORKSPACE_ID, listOf(lightningDevice, sls, mac))
        assertTrue(companionRes is FileCitationResolution.Ambiguous)
        val candidates = (companionRes as FileCitationResolution.Ambiguous).candidates
        assertEquals(listOf("sls", "mac"), candidates.map { it.hostId })

        val projectRes = resolveFileCitation(FileCitation(sharedPath), "sls", "ws-sls", listOf(lightningDevice, sls, mac))
        assertEquals(FileCitationResolution.Direct("sls", "ws-sls", null), projectRes)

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

    private fun setupTwoHosts(
        lightningFiles: MutableMap<String, MockFile> = ConcurrentHashMap(),
        slsFiles: MutableMap<String, MockFile> = ConcurrentHashMap(),
        slsCanEdit: Boolean = true,
        lightningCanEdit: Boolean = true,
        slsExtraRoots: Map<String, List<ExplorerRoot>> = emptyMap(),
    ): Pair<HostsModel, BrowseModel> {
        val sinks = ConcurrentHashMap<String, FileSink>()
        val lightningSink = FileSink().also { sinks["lightning"] = it }
        val slsSink = FileSink().also { sinks["sls"] = it }
        cores["lightning"] = MockHostCore(
            saved = SavedHost("lightning", "Lightning"),
            sink = lightningSink,
            workspaceRoots = mapOf(
                COMPANIONS_WORKSPACE_ID to "/home/volt/.local/share/verde/Native/companions",
                "dd1e48af92e33f49" to "/home/volt/development/verde_workspace",
            ),
            files = lightningFiles,
            canEdit = lightningCanEdit,
        )
        cores["sls"] = MockHostCore(
            saved = SavedHost("sls", "SLS"),
            sink = slsSink,
            workspaceRoots = mapOf(
                "b9fb95249045d321" to "/home/rtg/development/clients/mirage",
                "baaa819e66d8f3be" to "/home/rtg/development/verde",
            ),
            extraRoots = slsExtraRoots,
            files = slsFiles,
            canEdit = slsCanEdit,
        )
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
        return hosts to browse
    }

    @Test fun crossHostCitationOpenEditSaveReopenAndSameHostExtensionlessMakefileWorkEndToEnd() {
        val readmePath = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/README.md"
        val makefilePath = "/home/volt/development/verde_workspace/Makefile"
        val slsFiles = ConcurrentHashMap<String, MockFile>().apply {
            put(readmePath, MockFile("# Mirage Fall 2026\n\nInitial guide.".encodeToByteArray()))
        }
        val lightningFiles = ConcurrentHashMap<String, MockFile>().apply {
            put(makefilePath, MockFile("build:\n\tzig build\n".encodeToByteArray()))
        }
        val (hosts, browse) = setupTwoHosts(lightningFiles = lightningFiles, slsFiles = slsFiles)
        val slsCore = cores["sls"]!!
        val lightningCore = cores["lightning"]!!

        var openRoute by mutableStateOf<Triple<String, String, String>?>(Triple("sls", "b9fb95249045d321", readmePath))
        var viewerStore by mutableStateOf(ViewModelStore())

        compose.setContent {
            VerdeTheme {
                val active = openRoute
                if (active != null) {
                    val owner = object : ViewModelStoreOwner { override val viewModelStore = viewerStore }
                    CompositionLocalProvider(LocalViewModelStoreOwner provides owner) {
                        FileRoute(
                            hosts = hosts,
                            browse = browse,
                            workspaceId = active.second,
                            rawPath = active.third,
                            line = null,
                            endLine = null,
                            onCitation = {},
                            onBack = { openRoute = null },
                            hostId = active.first,
                            devices = listOf(lightningDevice, slsDevice),
                        )
                    }
                }
            }
        }

        // 1. Cross-host README.md opens from SLS with visible Edit button; zero calls hit Lightning.
        await { compose.onAllNodesWithText("Initial guide.", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("README.md").assertIsDisplayed()
        compose.onNodeWithText("SLS").assertIsDisplayed()
        compose.onNodeWithContentDescription("Edit file").assertIsDisplayed()
        assertEquals(0, lightningCore.workspaceReads.size)
        assertEquals(0, lightningCore.fileOpens.size)

        // 2. Tap Edit -> dirty cancel asks before discarding -> Keep editing -> Save writes to SLS.
        compose.onNodeWithContentDescription("Edit file").performClick()
        await { compose.onAllNodesWithTag(FILE_EDITOR_TAG).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("SLS · Editing").assertIsDisplayed()
        compose.onNodeWithContentDescription("Save file").assertIsNotEnabled()
        compose.onNodeWithTag(FILE_EDITOR_TAG).performTextReplacement("# Mirage Fall 2026\n\nUpdated guide from Fold.")
        compose.onNodeWithContentDescription("Save file").assertIsEnabled()

        // Cancel with unsaved edits prompts before discarding; Keep editing preserves draft.
        compose.onNodeWithContentDescription("Cancel editing").performClick()
        compose.onNodeWithText("Discard your changes?").assertIsDisplayed()
        compose.onNodeWithText("Keep editing").performClick()
        compose.onNodeWithTag(FILE_EDITOR_TAG).assertIsDisplayed()

        // Save persists to SLS with exact workspace/root/relative path and initial SHA-256.
        compose.onNodeWithContentDescription("Save file").performClick()
        await {
            compose.onAllNodesWithTag(FILE_EDITOR_TAG).fetchSemanticsNodes().isEmpty() &&
                compose.onAllNodesWithText("Updated guide from Fold.", substring = true).fetchSemanticsNodes().isNotEmpty()
        }
        assertEquals(1, slsCore.workspaceSaves.size)
        assertEquals("b9fb95249045d321", slsCore.workspaceSaves[0].workspace_id)
        assertEquals(HOME_ROOT, slsCore.workspaceSaves[0].root)
        assertEquals("bi-platform/report-bundles/2026-fall/README.md", slsCore.workspaceSaves[0].path)
        assertEquals(0, lightningCore.workspaceSaves.size)

        // 3. Reopen the same cross-host file -> reads updated content from SLS and still offers Edit.
        compose.runOnUiThread { viewerStore.clear(); viewerStore = ViewModelStore() }
        await { compose.onAllNodesWithText("Updated guide from Fold.", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Edit file").assertIsDisplayed()

        // 4. Concurrent edit conflict on SLS -> prompts Reload / Overwrite / Keep Editing -> Overwrite persists.
        compose.onNodeWithContentDescription("Edit file").performClick()
        await { compose.onAllNodesWithTag(FILE_EDITOR_TAG).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag(FILE_EDITOR_TAG).performTextReplacement("# Mirage Fall 2026\n\nResolved conflict edit.")
        // Simulate another editor modifying the file on SLS concurrently.
        slsFiles[readmePath] = MockFile("# Mirage Fall 2026\n\nExternal edit on SLS.".encodeToByteArray())
        compose.onNodeWithContentDescription("Save file").performClick()
        await { compose.onAllNodesWithText("This file changed on the computer").fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Overwrite").performClick()
        await {
            compose.onAllNodesWithTag(FILE_EDITOR_TAG).fetchSemanticsNodes().isEmpty() &&
                compose.onAllNodesWithText("Resolved conflict edit.", substring = true).fetchSemanticsNodes().isNotEmpty()
        }
        assertEquals("# Mirage Fall 2026\n\nResolved conflict edit.", slsFiles[readmePath]!!.bytes.decodeToString())

        // 5. Same-host extensionless Makefile opens, edits, saves, and reopens cleanly on Lightning.
        compose.runOnUiThread {
            viewerStore.clear()
            viewerStore = ViewModelStore()
            openRoute = Triple("lightning", "dd1e48af92e33f49", makefilePath)
        }
        await { compose.onAllNodesWithText("zig build", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Edit file").assertIsDisplayed().performClick()
        await { compose.onAllNodesWithTag(FILE_EDITOR_TAG).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithTag(FILE_EDITOR_TAG).performTextReplacement("build:\n\tzig build --release=safe\n")
        compose.onNodeWithContentDescription("Save file").performClick()
        await {
            compose.onAllNodesWithTag(FILE_EDITOR_TAG).fetchSemanticsNodes().isEmpty() &&
                compose.onAllNodesWithText("zig build --release=safe", substring = true).fetchSemanticsNodes().isNotEmpty()
        }
        assertEquals(1, lightningCore.workspaceSaves.size)
        assertEquals("Makefile", lightningCore.workspaceSaves[0].path)
        assertEquals("build:\n\tzig build --release=safe\n", lightningFiles[makefilePath]!!.bytes.decodeToString())
    }

    @Test fun readOnlyTruncatedAndNonTextFilesNeverOfferEditWhilePreviewAndDownloadStillWork() {
        val base = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall"
        val readmePath = "$base/README.md"
        val manifestPath = "$base/manifest.json"
        val bigLogPath = "$base/huge.log"
        val docxPath = "$base/Fall-2026-Report-Bundle-Guide.docx"
        val zipPath = "$base/mirage_bundled_reports_fall_2026.zip"

        val slsFiles = ConcurrentHashMap<String, MockFile>().apply {
            put(readmePath, MockFile("# Read only guide\n\nBody.".encodeToByteArray()))
            put(manifestPath, MockFile("""{"territories":11,"pdfs":46}""".encodeToByteArray()))
            put(bigLogPath, MockFile("first lines\n".encodeToByteArray(), truncated = true, totalSize = 900_000L))
            put(docxPath, MockFile("PK\u0003\u0004docx-original".encodeToByteArray(), previewBytes = "%PDF-1.4 fake-docx-preview".encodeToByteArray(), kind = "external"))
            put(zipPath, MockFile(ByteArray(1024) { 0x5A }, reportedPreviewSize = 25_335_946L, totalSize = 25_335_946L, kind = "external"))
        }
        val (hosts, browse) = setupTwoHosts(slsFiles = slsFiles, slsCanEdit = false)
        val slsCore = cores["sls"]!!

        // 1. Read-only device (can_edit = false): README.md renders, Edit is hidden.
        var activePath by mutableStateOf(readmePath)
        var viewerStore by mutableStateOf(ViewModelStore())
        compose.setContent {
            VerdeTheme {
                val owner = object : ViewModelStoreOwner { override val viewModelStore = viewerStore }
                CompositionLocalProvider(LocalViewModelStoreOwner provides owner) {
                    FileRoute(
                        hosts = hosts,
                        browse = browse,
                        workspaceId = "b9fb95249045d321",
                        rawPath = activePath,
                        line = null,
                        endLine = null,
                        onCitation = {},
                        onBack = {},
                        hostId = "sls",
                        devices = listOf(lightningDevice, slsDevice),
                    )
                }
            }
        }
        await { compose.onAllNodesWithText("Read only guide", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onAllNodesWithContentDescription("Edit file").assertCountEquals(0)

        // 2. Truncated file (> 512 KiB): shows partial banner and hides Edit even when host permits writes.
        slsCore.canEdit = true
        compose.runOnUiThread { viewerStore.clear(); viewerStore = ViewModelStore(); activePath = bigLogPath }
        await { compose.onAllNodesWithText("first lines", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithText("Showing the first", substring = true).assertIsDisplayed()
        compose.onAllNodesWithContentDescription("Edit file").assertCountEquals(0)

        // 3. manifest.json with write permission shows Edit and previews JSON.
        compose.runOnUiThread { viewerStore.clear(); viewerStore = ViewModelStore(); activePath = manifestPath }
        await { compose.onAllNodesWithText("\"pdfs\":46", substring = true).fetchSemanticsNodes().isNotEmpty() }
        compose.onNodeWithContentDescription("Edit file").assertIsDisplayed()

        // 4. DOCX previews as PDF (via /api/preview fallback when workspace.files.read returns external), offers the original .docx for download (DownloadCenterTest), and never offers text Edit.
        val downloads = DownloadCenter(DownloadStore(java.nio.file.Files.createTempDirectory("downloads").toFile()), NoTargets, kotlinx.coroutines.MainScope())
        val docxModel = FileViewerModel(
            hosts, "sls", docxPath, decoders = TestDecoders,
            reader = { host -> readWorkspaceFile(host, "b9fb95249045d321", HOME_ROOT, "bi-platform/report-bundles/2026-fall/Fall-2026-Report-Bundle-Guide.docx") },
            saver = { host, save -> saveWorkspaceFile(host, "b9fb95249045d321", HOME_ROOT, "bi-platform/report-bundles/2026-fall/Fall-2026-Report-Bundle-Guide.docx", save) },
            downloads = downloads,
        )
        await { docxModel.state.value.content is FileContent.Pdf }
        assertFalse(docxModel.canEdit())
        assertTrue(docxModel.canDownload)

        // 5. 25.3 MB ZIP shows Unsupported (no text Edit) and offers Download.
        val zipModel = FileViewerModel(
            hosts, "sls", zipPath, decoders = TestDecoders,
            reader = { host -> readWorkspaceFile(host, "b9fb95249045d321", HOME_ROOT, "bi-platform/report-bundles/2026-fall/mirage_bundled_reports_fall_2026.zip") },
            saver = { host, save -> saveWorkspaceFile(host, "b9fb95249045d321", HOME_ROOT, "bi-platform/report-bundles/2026-fall/mirage_bundled_reports_fall_2026.zip", save) },
            downloads = downloads,
        )
        await { zipModel.state.value.content is FileContent.Unsupported }
        assertFalse(zipModel.canEdit())
        assertTrue(zipModel.canDownload)

        // 6. Unauthorized path stays on Lightning and returns Forbidden ("No access") without Edit.
        val forbiddenModel = FileViewerModel(hosts, "lightning", "/etc/passwd", decoders = TestDecoders)
        await { forbiddenModel.state.value.problem == FileProblem.Forbidden }
        assertFalse(forbiddenModel.canEdit())
    }

    @Test fun htmlAndSvgCitationsOpenEditSaveReopenWithPreviewAndOlderHostFallback() {
        val htmlPath = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/report.html"
        val svgPath = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/diagram.svg"
        val legacySvgPath = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/legacy.svg"
        val initialHtml = "<!doctype html><html><body><h1>Initial</h1></body></html>"
        val initialSvg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 10 10\"><circle r=\"4\"/></svg>"
        val slsFiles = ConcurrentHashMap<String, MockFile>().apply {
            put(htmlPath, MockFile(initialHtml.encodeToByteArray()))
            put(svgPath, MockFile(initialSvg.encodeToByteArray()))
            put(legacySvgPath, MockFile(initialSvg.encodeToByteArray(), kind = "external"))
        }
        val (hosts, browse) = setupTwoHosts(slsFiles = slsFiles)
        val slsCore = cores["sls"]!!
        val slsWorkspaces = slsDevice.workspaces!!.items

        // 1. HTML opens via workspace.files.read + keeps preview access, edits, saves, and reopens.
        val htmlTarget = resolveWorkspaceFileTarget(htmlPath, "b9fb95249045d321", slsWorkspaces)!!
        val htmlModel = FileViewerModel(
            hosts = hosts,
            hostId = "sls",
            path = htmlPath,
            reader = { host -> readWorkspaceFile(host, htmlTarget.workspaceId, htmlTarget.root, htmlTarget.path) },
            fullReader = { host -> readWorkspaceFile(host, htmlTarget.workspaceId, htmlTarget.root, htmlTarget.path, full = true) },
            saver = { host, save -> saveWorkspaceFile(host, htmlTarget.workspaceId, htmlTarget.root, htmlTarget.path, save) },
            decoders = TestDecoders,
        )
        await { !htmlModel.state.value.loading }
        val loadedHtml = htmlModel.state.value.content as FileContent.Html
        assertEquals(initialHtml, loadedHtml.source.text)
        assertTrue(htmlModel.canEdit())
        htmlModel.startEdit()
        val updatedHtml = "<!doctype html><html><body><h1>Updated</h1></body></html>"
        htmlModel.updateDraft(updatedHtml)
        htmlModel.saveEdit()
        await { htmlModel.edit.value == null }
        assertEquals(updatedHtml, (htmlModel.state.value.content as FileContent.Html).source.text)
        assertEquals(updatedHtml, slsFiles[htmlPath]!!.bytes.decodeToString())

        // 2. SVG opens via workspace.files.read as writable text, edits, refreshes SVG preview base64, and saves.
        val svgTarget = resolveWorkspaceFileTarget(svgPath, "b9fb95249045d321", slsWorkspaces)!!
        val svgModel = FileViewerModel(
            hosts = hosts,
            hostId = "sls",
            path = svgPath,
            reader = { host -> readWorkspaceFile(host, svgTarget.workspaceId, svgTarget.root, svgTarget.path) },
            fullReader = { host -> readWorkspaceFile(host, svgTarget.workspaceId, svgTarget.root, svgTarget.path, full = true) },
            saver = { host, save -> saveWorkspaceFile(host, svgTarget.workspaceId, svgTarget.root, svgTarget.path, save) },
            decoders = TestDecoders,
        )
        await { !svgModel.state.value.loading }
        val loadedSvg = svgModel.state.value.content as FileContent.Svg
        assertEquals(initialSvg, loadedSvg.source.text)
        assertTrue(svgModel.canEdit())
        svgModel.startEdit()
        val updatedSvg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 20 20\"><rect width=\"10\" height=\"10\"/></svg>"
        svgModel.updateDraft(updatedSvg)
        svgModel.saveEdit()
        await { svgModel.edit.value == null }
        val savedSvg = svgModel.state.value.content as FileContent.Svg
        assertEquals(updatedSvg, savedSvg.source.text)
        assertNotEquals(loadedSvg.base64, savedSvg.base64)
        assertEquals(updatedSvg, slsFiles[svgPath]!!.bytes.decodeToString())

        // 3. Older host returning kind="external" for SVG falls back cleanly to read-only /api/file preview.
        val legacyTarget = resolveWorkspaceFileTarget(legacySvgPath, "b9fb95249045d321", slsWorkspaces)!!
        val legacySvgModel = FileViewerModel(
            hosts = hosts,
            hostId = "sls",
            path = legacySvgPath,
            reader = { host -> readWorkspaceFile(host, legacyTarget.workspaceId, legacyTarget.root, legacyTarget.path) },
            saver = { host, save -> saveWorkspaceFile(host, legacyTarget.workspaceId, legacyTarget.root, legacyTarget.path, save) },
            decoders = TestDecoders,
        )
        await { !legacySvgModel.state.value.loading }
        assertTrue(legacySvgModel.state.value.content is FileContent.Svg)
        assertFalse(legacySvgModel.canEdit())
        assertTrue(slsCore.fileOpens.any { it.path == legacySvgPath })
        assertTrue(browse.state.value.hostId == "lightning")
    }

    @Test fun secondaryWorkspaceRootResolvesLazilyWithoutVisitingFilesTabAndSavesToAuthoritativeRoot() {
        val secondaryPath = "/srv/shared-docs/notes/runbook.html"
        val slsFiles = ConcurrentHashMap<String, MockFile>().apply {
            put(secondaryPath, MockFile("<html><body>Runbook v1</body></html>".encodeToByteArray()))
        }
        val extraRoots = mapOf(
            "b9fb95249045d321" to listOf(
                ExplorerRoot("home", "mirage", "/home/rtg/development/clients/mirage", true),
                ExplorerRoot("shared-docs", "shared-docs", "/srv/shared-docs", false),
            ),
        )
        val (hosts, _) = setupTwoHosts(slsFiles = slsFiles, slsExtraRoots = extraRoots)
        val slsCore = cores["sls"]!!
        val slsWorkspaces = slsDevice.workspaces!!.items

        // Before Files tab is ever visited, synchronous resolution cannot see /srv/shared-docs.
        assertNull(resolveWorkspaceFileTarget(secondaryPath, "b9fb95249045d321", slsWorkspaces))

        val model = FileViewerModel(
            hosts = hosts,
            hostId = "sls",
            path = secondaryPath,
            targetResolver = { host -> resolveWorkspaceEditTarget(host, secondaryPath, "b9fb95249045d321", slsWorkspaces) },
            decoders = TestDecoders,
        )
        await { !model.state.value.loading }
        assertTrue("Expected lazy workspace.files.list root query", slsCore.filesLists.isNotEmpty())
        assertEquals("<html><body>Runbook v1</body></html>", (model.state.value.content as FileContent.Html).source.text)
        assertTrue(model.canEdit())

        model.startEdit()
        model.updateDraft("<html><body>Runbook v2</body></html>")
        model.saveEdit()
        await { model.edit.value == null }

        assertEquals(1, slsCore.workspaceSaves.size)
        assertEquals("shared-docs", slsCore.workspaceSaves.single().root)
        assertEquals("notes/runbook.html", slsCore.workspaceSaves.single().path)
        assertEquals("<html><body>Runbook v2</body></html>", slsFiles[secondaryPath]!!.bytes.decodeToString())
    }

    @Test fun truncatedPreviewAbovePreviewCapUpgradesSafelyToFullSourceAndNeverSavesTruncatedBuffer() {
        val largePath = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/large.md"
        val hugePath = "/home/rtg/development/clients/mirage/bi-platform/report-bundles/2026-fall/huge.log"
        val previewPrefix = "# Large Report\n" + "a".repeat(200)
        val fullSource = "# Large Report\n" + "a".repeat(200) + "\n## Tail Section\nComplete ending.\n"
        val slsFiles = ConcurrentHashMap<String, MockFile>().apply {
            put(
                largePath,
                MockFile(
                    bytes = previewPrefix.encodeToByteArray(),
                    truncated = true,
                    totalSize = 700_000L,
                    canLoadFull = true,
                    fullBytes = fullSource.encodeToByteArray(),
                ),
            )
            put(
                hugePath,
                MockFile(
                    bytes = "truncated-over-2mb\n".encodeToByteArray(),
                    truncated = true,
                    totalSize = 3_500_000L,
                    canLoadFull = false,
                ),
            )
        }
        val (hosts, _) = setupTwoHosts(slsFiles = slsFiles)
        val slsCore = cores["sls"]!!
        val slsWorkspaces = slsDevice.workspaces!!.items
        val largeTarget = resolveWorkspaceFileTarget(largePath, "b9fb95249045d321", slsWorkspaces)!!

        val model = FileViewerModel(
            hosts = hosts,
            hostId = "sls",
            path = largePath,
            reader = { host -> readWorkspaceFile(host, largeTarget.workspaceId, largeTarget.root, largeTarget.path) },
            fullReader = { host -> readWorkspaceFile(host, largeTarget.workspaceId, largeTarget.root, largeTarget.path, full = true) },
            saver = { host, save -> saveWorkspaceFile(host, largeTarget.workspaceId, largeTarget.root, largeTarget.path, save) },
            decoders = TestDecoders,
        )
        await { !model.state.value.loading }
        assertNotNull(model.state.value.partial)
        assertFalse("Must never open editor directly on truncated buffer", model.canEdit())
        assertTrue("Files within 2 MiB edit cap should offer Load full to edit", model.canLoadFullForEdit())
        model.startEdit()
        assertNull("startEdit must ignore truncated preview", model.edit.value)

        // Upgrade via full=true read -> enters edit mode with full source, never truncated prefix.
        model.loadFullAndStartEdit()
        await { model.edit.value != null }
        assertNull(model.state.value.partial)
        assertEquals(fullSource, model.draft)
        assertTrue(slsCore.workspaceReads.any { it.full && it.path == largeTarget.path })

        val updated = fullSource + "Edited cleanly.\n"
        model.updateDraft(updated)
        model.saveEdit()
        await { model.edit.value == null }
        assertEquals(updated, slsFiles[largePath]!!.bytes.decodeToString())

        // Files above 2 MiB (canLoadFull = false) stay read-only and never offer full-source editing.
        val hugeTarget = resolveWorkspaceFileTarget(hugePath, "b9fb95249045d321", slsWorkspaces)!!
        val hugeModel = FileViewerModel(
            hosts = hosts,
            hostId = "sls",
            path = hugePath,
            reader = { host -> readWorkspaceFile(host, hugeTarget.workspaceId, hugeTarget.root, hugeTarget.path) },
            fullReader = { host -> readWorkspaceFile(host, hugeTarget.workspaceId, hugeTarget.root, hugeTarget.path, full = true) },
            saver = { host, save -> saveWorkspaceFile(host, hugeTarget.workspaceId, hugeTarget.root, hugeTarget.path, save) },
            decoders = TestDecoders,
        )
        await { !hugeModel.state.value.loading }
        assertNotNull(hugeModel.state.value.partial)
        assertFalse(hugeModel.canEdit())
        assertFalse(hugeModel.canLoadFullForEdit())
        hugeModel.loadFullAndStartEdit()
        assertNull(hugeModel.edit.value)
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
        val truncated: Boolean = false,
        val totalSize: Long? = null,
        val kind: String? = null,
        val canLoadFull: Boolean = false,
        val fullBytes: ByteArray? = null,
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

    private inner class MockHostCore(
        private val saved: SavedHost,
        private val sink: FileSink,
        private val workspaceRoots: Map<String, String>,
        private val extraRoots: Map<String, List<ExplorerRoot>> = emptyMap(),
        private val files: MutableMap<String, MockFile> = ConcurrentHashMap(),
        @Volatile var canEdit: Boolean = true,
    ) : CoreBridge {
        val fileOpens = CopyOnWriteArrayList<EventFileOpen>()
        val filesLists = CopyOnWriteArrayList<EventWorkspaceFilesList>()
        val workspaceReads = CopyOnWriteArrayList<EventWorkspaceFileRead>()
        val workspaceSaves = CopyOnWriteArrayList<EventWorkspaceFileSave>()
        private val operations = ConcurrentHashMap<String, Operation>()
        private val loadedRoots = ConcurrentHashMap<String, List<ExplorerRoot>>()
        @Volatile private var lastReadView: ExplorerFileView? = null
        @Volatile private var lastSaveView: ExplorerSaveView? = null
        private var seq = 0
        private val row = HostView(
            saved.id, saved.label, "https://${saved.id}.example", "rt-${saved.id}", null, "ready",
            Lifecycle.foreground, "paired", "ready", listOf("workspace.files.write.v1"), listOf("chat:read", "repository:read", "chat:write"),
            null, null, false, null,
        )

        override fun create(config: ByteArray) = 1L

        private fun resolveWsAbs(wsId: String, root: String, relPath: String): String? {
            val base = if (root == HOME_ROOT) {
                workspaceRoots[wsId]
            } else {
                extraRoots[wsId]?.firstOrNull { it.id == root }?.path
            } ?: return null
            return base.trimEnd('/') + "/" + relPath
        }

        private fun allAllowedRoots(): List<String> =
            workspaceRoots.values.toList() + extraRoots.values.flatten().map { it.path }

        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            when (decoded) {
                is EventFileOpen -> {
                    fileOpens += decoded
                    val allowed = allAllowedRoots().any { pathWithinRoot(decoded.path, it) }
                    val file = files[decoded.path]
                    operations[decoded.intent_id] = when {
                        !allowed -> Operation(decoded.intent_id, "failed", LocalError("file", "forbidden", "This file is outside the host's workspaces."))
                        file == null -> Operation(decoded.intent_id, "failed", LocalError("file", "not_found", "File not found."))
                        decoded.kind != FileKind.download && (file.reportedPreviewSize ?: file.bytes.size.toLong()) > decoded.max_bytes.toLong() ->
                            Operation(decoded.intent_id, "failed", LocalError("file", "too_large", "Too large to preview."))
                        else -> {
                            val payload = if (decoded.kind == FileKind.preview) (file.previewBytes ?: file.bytes) else file.bytes
                            sink.put(decoded.intent_id, FileBody(payload, null))
                            Operation(decoded.intent_id, "succeeded", null)
                        }
                    }
                }
                is EventWorkspaceFilesList -> {
                    filesLists += decoded
                    val roots = extraRoots[decoded.workspace_id]
                        ?: workspaceRoots[decoded.workspace_id]?.let { listOf(ExplorerRoot("home", decoded.workspace_id, it, true)) }
                        ?: emptyList()
                    loadedRoots[decoded.workspace_id] = roots
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventWorkspaceFileRead -> {
                    workspaceReads += decoded
                    val abs = resolveWsAbs(decoded.workspace_id, decoded.root, decoded.path)
                    val file = abs?.let { files[it] }
                    if (abs == null) {
                        operations[decoded.intent_id] = Operation(decoded.intent_id, "failed", LocalError("explorer", "resource_not_found", "Workspace not found."))
                    } else if (file == null) {
                        operations[decoded.intent_id] = Operation(decoded.intent_id, "failed", LocalError("explorer", "not_found", "File not found."))
                    } else {
                        val kind = file.kind ?: if (fileExtension(decoded.path) in setOf("md", "markdown")) "markdown" else "text"
                        val servedFull = decoded.full && file.fullBytes != null
                        val servedBytes = if (servedFull) file.fullBytes!! else file.bytes
                        val truncated = if (servedFull) false else file.truncated
                        val text = if (kind == "external" || kind == "binary") "" else servedBytes.decodeToString()
                        val size = (if (servedFull) servedBytes.size.toLong() else (file.totalSize ?: servedBytes.size.toLong())).toULong()
                        val hash = if (!truncated && (kind == "text" || kind == "markdown")) sha256(servedBytes) else null
                        val editable = canEdit && !truncated && hash != null
                        val loadableFull = canEdit && truncated && file.canLoadFull
                        lastReadView = ExplorerFileView(
                            workspace_id = decoded.workspace_id,
                            root = decoded.root,
                            path = decoded.path,
                            supported = true,
                            loading = false,
                            result = ExplorerReadResult(
                                root = decoded.root,
                                path = decoded.path,
                                size = size,
                                kind = kind,
                                encoding = if (kind == "external" || kind == "binary") "none" else "utf8",
                                content = text,
                                truncated = truncated,
                                sha256 = hash,
                            ),
                            can_edit = editable,
                            can_load_full = loadableFull,
                            error = null,
                        )
                        operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                    }
                }
                is EventWorkspacePreviewClose -> {
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventWorkspaceFileSave -> {
                    workspaceSaves += decoded
                    val abs = resolveWsAbs(decoded.workspace_id, decoded.root, decoded.path)
                    val existing = abs?.let { files[it] }
                    val authoritativeBytes = existing?.fullBytes ?: existing?.bytes
                    when {
                        !canEdit -> operations[decoded.intent_id] = Operation(decoded.intent_id, "failed", LocalError("explorer", "scope_denied", "No write access."))
                        abs == null || existing == null || authoritativeBytes == null -> operations[decoded.intent_id] = Operation(decoded.intent_id, "failed", LocalError("explorer", "not_found", "File not found."))
                        !decoded.overwrite && decoded.base_sha256 != sha256(authoritativeBytes) ->
                            operations[decoded.intent_id] = Operation(decoded.intent_id, "failed", LocalError("explorer", "conflict", "Changed on host."))
                        else -> {
                            val nextBytes = decoded.content.encodeToByteArray()
                            val nextHash = sha256(nextBytes)
                            files[abs] = existing.copy(bytes = nextBytes, truncated = false, totalSize = nextBytes.size.toLong(), canLoadFull = false, fullBytes = null)
                            lastSaveView = ExplorerSaveView(
                                workspace_id = decoded.workspace_id,
                                root = decoded.root,
                                path = decoded.path,
                                result = ExplorerWriteResult(decoded.root, decoded.path, nextBytes.size.toULong(), nextHash),
                            )
                            operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                        }
                    }
                }
                else -> Unit
            }
            val effects = listOf<Effect>(EffectStateChanged("s${seq++}", "1", "1", listOf("hosts", "operations")))
            return CoreJson.encodeToString(EffectBatch(1, "1", effects)).encodeToByteArray()
        }

        override fun query(host: Long, selector: String): ByteArray = when {
            selector == "hosts" -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
            selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(operations.values.toList()), null))
            selector == "workspace_file" -> CoreJson.encodeToString(ExplorerFileQuery(1, "1", lastReadView, null))
            selector == "workspace_file_save" -> CoreJson.encodeToString(ExplorerSaveQuery(1, "1", lastSaveView, null))
            selector.startsWith("workspace_files:") -> {
                val wsId = selector.removePrefix("workspace_files:")
                val roots = loadedRoots[wsId]
                val view = roots?.let { ExplorerFilesView(wsId, true, false, true, it, emptyList(), null) }
                CoreJson.encodeToString(ExplorerFilesQuery(1, "1", view, null))
            }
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
