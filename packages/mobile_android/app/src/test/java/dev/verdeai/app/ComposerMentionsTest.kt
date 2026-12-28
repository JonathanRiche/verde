package dev.verdeai.app

import android.os.Looper
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonObject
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

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class ComposerMentionsTest {
    @get:Rule val compose = createComposeRule()

    private val models = ViewModelStore()
    private val store = TestStore()

    @After fun tearDown() { compose.runOnUiThread { models.clear() } }

    // ---- Pure trigger detection, catalog building & target resolution ----

    @Test fun detectMentionTriggerMatchesCoreRules() {
        assertEquals(ComposerToken(0, 3, "mo"), detectMentionTrigger("@mo", 3))
        assertEquals(ComposerToken(4, 8, "fix"), detectMentionTrigger("Ask @fix about it", 8))
        assertEquals(ComposerToken(4, 13, "src/m"), detectMentionTrigger("see @src/main now", 10))
        assertEquals(ComposerToken(1, 6, "moss"), detectMentionTrigger("(@moss)", 6))
        assertEquals(ComposerToken(0, 1, ""), detectMentionTrigger("@", 1))

        assertNull(detectMentionTrigger("user@example.com", 16))
        assertNull(detectMentionTrigger("@moss ", 6))
        assertNull(detectMentionTrigger("@[Moss](companion:cmp_1)", 24))
        assertNull(detectMentionTrigger("@x", 0))
    }

    @Test fun buildMentionCatalogGathersCrossHostCompanionsAndChatsWithRecency() {
        fun hostView(id: String, rt: String, label: String) = HostView(
            host_id = id, label = label, https_url = "https://$id.example", runtime_id = rt,
            instance_id = null, phase = "ready", lifecycle = Lifecycle.foreground, auth_state = "paired",
            sync_state = "ready", capabilities = emptyList(), scopes = listOf("chat:read", "chat:write"),
            retry_at_ms = null, trust_proposal = null, update_required = false, error = null,
        )
        fun thread(ws: String, tid: String, title: String, activeMs: Long?, archived: Boolean = false, committed: Boolean = true) =
            ThreadSummary(ws, tid, title, "codex", "gpt-5", null, open = true, archived = archived,
                last_activity_at_ms = activeMs, status = "idle", history_bucket = "today", committed = committed)

        val devA = DeviceProjection(
            hostId = "alpha",
            label = "Studio",
            row = HostRow(SavedHost("alpha", "Studio"), hostView("alpha", "rt-alpha", "Studio")),
            workspaces = WorkspacesView(
                items = listOf(
                    Workspace(COMPANIONS_WORKSPACE_ID, "Companions", "/cmp", open = true, panes = emptyList(),
                        threads = listOf(thread(COMPANIONS_WORKSPACE_ID, "th-moss", "Moss", 12_345L))),
                    Workspace("ws-1", "verde", "/verde", open = true, panes = emptyList(),
                        threads = listOf(
                            thread("ws-1", "th-1", "Fix pins", 9_000L),
                            thread("ws-1", "th-arch", "Old chat", 8_000L, archived = true),
                            thread("ws-1", "th-uncom", "Draft chat", 8_500L, committed = false),
                            thread("ws-1", "subagent:1", "Helper", 9_500L),
                        )),
                ),
                loading = false, stale = false, error = null,
                history = HistoryView("", emptyList(), null, false, null),
            ),
            synced = true,
            companions = CompanionView(loaded = true, can_edit = true, companions = listOf(
                CompanionEntry(id = "cmp-moss", name = "Moss", workspace_id = COMPANIONS_WORKSPACE_ID, thread_id = "th-moss"),
            ), crew = CompanionCrew()),
        )
        val devB = DeviceProjection(
            hostId = "sls",
            label = "SLS",
            row = HostRow(SavedHost("sls", "SLS"), hostView("sls", "rt-sls", "SLS")),
            workspaces = WorkspacesView(
                items = listOf(
                    Workspace("ws-2", "mirage", "/mirage", open = true, panes = emptyList(),
                        threads = listOf(thread("ws-2", "th-2", "GPU pass", 15_000L))),
                ),
                loading = false, stale = false, error = null,
                history = HistoryView("", emptyList(), null, false, null),
            ),
            synced = true,
            companions = CompanionView(loaded = true, can_edit = true, companions = listOf(
                CompanionEntry(id = "cmp-juniper", name = "Juniper", workspace_id = COMPANIONS_WORKSPACE_ID, thread_id = "th-jun", updated_at_ms = 4_000L),
            ), crew = CompanionCrew()),
        )

        val catalog = buildMentionCatalog(DevicesState(devices = listOf(devA, devB), networkAvailable = true, loaded = true), activeHostId = "alpha")
        assertTrue(catalog.showHostLabels)
        assertEquals("rt-alpha", catalog.runtimeIdFor("alpha"))
        assertEquals("rt-sls", catalog.runtimeIdFor("sls"))

        assertEquals(2, catalog.companions.size)
        val moss = catalog.companions.first { it.id == "cmp-moss" }
        assertEquals(12_345L, moss.last_active_ms)
        assertEquals("Studio", moss.host_label)
        assertEquals("rt-alpha", moss.host_runtime_id)

        val juniper = catalog.companions.first { it.id == "cmp-juniper" }
        assertEquals(4_000L, juniper.last_active_ms)
        assertEquals("SLS", juniper.host_label)

        // Archived, uncommitted, subagent, and companions workspace threads are excluded from chats.
        assertEquals(listOf("th-1", "th-2"), catalog.chats.map { it.thread_id })
        assertEquals("verde", catalog.chats[0].workspace_label)
        assertEquals("mirage", catalog.chats[1].workspace_label)
    }

    @Test fun resolveMentionHostAndTargetHandlesLocalRemoteRuntimeIdHostIdAndLabel() {
        fun hostView(id: String, rt: String, label: String) = HostView(
            host_id = id, label = label, https_url = null, runtime_id = rt,
            instance_id = null, phase = "ready", lifecycle = Lifecycle.foreground, auth_state = "paired",
            sync_state = "ready", capabilities = emptyList(), scopes = emptyList(),
            retry_at_ms = null, trust_proposal = null, update_required = false, error = null,
        )
        val rows = listOf(
            HostRow(SavedHost("alpha", "Studio"), hostView("alpha", "rt-alpha", "Studio")),
            HostRow(SavedHost("beta", "Work Mac"), hostView("beta", "rt-beta", "Work Mac")),
        )
        val roster = UnifiedCompanionRoster(entries = listOf(
            UnifiedCompanionEntry("beta", "rt-beta", "Work Mac", CompanionEntry(id = "cmp-j", name = "Juniper", workspace_id = COMPANIONS_WORKSPACE_ID, thread_id = "th-j"), true, true, 0),
        ))

        // Same host when host is null/blank.
        assertEquals("alpha", resolveMentionHostId(null, "alpha", rows))
        assertEquals("alpha", resolveMentionHostId("", "alpha", rows))
        // Remote host by runtime_id, host_id, and case-insensitive label.
        assertEquals("beta", resolveMentionHostId("rt-beta", "alpha", rows))
        assertEquals("beta", resolveMentionHostId("beta", "alpha", rows))
        assertEquals("beta", resolveMentionHostId("work mac", "alpha", rows))
        // Unknown remote host does not misroute to origin.
        assertNull(resolveMentionHostId("rt-unknown", "alpha", rows))

        // Companion target by companion_id.
        val cmpDirect = resolveMentionTarget(
            MentionRef(MentionRefKind.companion, "Moss", companion_id = "cmp-m", workspace_id = COMPANIONS_WORKSPACE_ID, thread_id = "th-m", host = null),
            originHostId = "alpha", hosts = rows, roster = roster,
        )
        assertEquals(MentionTarget.Companion("alpha", "cmp-m"), cmpDirect)

        // Companion target falling back to lookup by thread_id on remote host.
        val cmpByThread = resolveMentionTarget(
            MentionRef(MentionRefKind.companion, "Juniper", companion_id = null, workspace_id = COMPANIONS_WORKSPACE_ID, thread_id = "th-j", host = "rt-beta"),
            originHostId = "alpha", hosts = rows, roster = roster,
        )
        assertEquals(MentionTarget.Companion("beta", "cmp-j"), cmpByThread)

        // Chat target on remote host matched by label.
        val chatTarget = resolveMentionTarget(
            MentionRef(MentionRefKind.chat, "Fix pins", companion_id = null, workspace_id = "ws-2", thread_id = "th-pins", host = "WORK MAC"),
            originHostId = "alpha", hosts = rows, roster = roster,
        )
        assertEquals(MentionTarget.Chat("beta", "ws-2", "th-pins"), chatTarget)
    }

    // ---- Markdown AST mention rendering & click invocation ----

    @Test fun markdownBlocksAndMarkdownTextRenderMentionAndInvokeOnMention() {
        val ref = MentionRef(
            kind = MentionRefKind.companion,
            title = "Moss",
            companion_id = "cmp-1",
            workspace_id = COMPANIONS_WORKSPACE_ID,
            thread_id = "th-1",
            host = "rt-beta",
        )
        val nodes = listOf(
            MarkdownNode("document", 0uL, 20uL, children = listOf(
                MarkdownNode("paragraph", 0uL, 20uL, children = listOf(
                    MarkdownNode("text", 0uL, 4uL, text = "Ask "),
                    MarkdownNode("link", 4uL, 14uL, text = "@Moss", mention = ref),
                    MarkdownNode("text", 14uL, 20uL, text = " today"),
                )),
            )),
        )

        // Plain text keeps `@Moss` cleanly (no raw token syntax).
        assertEquals("Ask @Moss today", markdownNodesPlainText(nodes))

        val tapped = mutableListOf<MentionRef>()
        val blocks = markdownBlocks(nodes, MdStyle(Color.Green, Color.DarkGray, Color.White), onCitation = {}, onMention = { tapped += it })
        val paragraph = blocks.single() as MdBlock.Paragraph
        val linkRange = paragraph.text.getLinkAnnotations(0, paragraph.text.length).single()
        val clickable = linkRange.item as LinkAnnotation.Clickable
        assertEquals("mention", clickable.tag)
        clickable.linkInteractionListener?.onClick(clickable)
        assertEquals(listOf(ref), tapped)

        // Compose MarkdownText renders the mention text and wires onMention cleanly.
        val uiTapped = mutableListOf<MentionRef>()
        val source = object : MarkdownSource {
            override fun cachedMarkdown(text: String) = RenderResult(nodes)
            override suspend fun markdown(text: String) = RenderResult(nodes)
            override fun cachedHighlight(code: String, language: String): RenderResult<List<RenderSpan>>? = null
            override suspend fun highlight(code: String, language: String) = RenderResult(emptyList<RenderSpan>())
        }
        compose.setContent {
            VerdeTheme {
                MarkdownText("Ask @[Moss](companion:cmp-1) today", source, onCitation = {}, onMention = { uiTapped += it })
            }
        }
        compose.waitForIdle()
        compose.onNodeWithText("Ask @Moss today").assertIsDisplayed()
    }

    @Test fun markdownFallsBackToDirectRenderWhenCoreIsNullAndDoesNotCacheErrors() {
        lateinit var model: TranscriptModel
        var failNext = true
        val nodes = listOf(
            MarkdownNode("paragraph", 0uL, 7uL, children = listOf(MarkdownNode("text", 0uL, 7uL, text = "offline"))),
        )
        compose.runOnUiThread {
            fun <T : ViewModel> factory(make: () -> T) = object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST") override fun <V : ViewModel> create(modelClass: Class<V>): V = make() as V
            }
            val hosts = ViewModelProvider(models, factory { HostsModel(store) { error("No host is opened") } })[HostsModel::class.java]
            model = ViewModelProvider(models, factory {
                TranscriptModel(hosts, MutableStateFlow(BrowseState(hostId = null)), WS, THREAD, directRender = {
                    if (failNext) throw IllegalStateException("transient")
                    CoreJson.encodeToString(MarkdownQuery(1, "1", MarkdownView(nodes), null)).encodeToByteArray()
                })
            })[TranscriptModel::class.java]
        }

        // A transient render error must not poison the LRU cache with RenderResult(null).
        val failed = runBlocking { model.markdown("offline") }
        assertNull(failed.value)
        assertNull(model.cachedMarkdown("offline"))

        // With core == null, directRender still parses Markdown and caches the successful AST.
        failNext = false
        val rendered = runBlocking { model.markdown("offline") }
        assertEquals(nodes, rendered.value)
        assertEquals(nodes, model.cachedMarkdown("offline")?.value)
    }

    // ---- ComposerModel & ChatComposer picker, chips, and submit expansion ----

    @Test fun composerPicksMentionsRemovesChipAndExpandsOnSubmitWithoutCompanionAsk() {
        val core = MentionFakeCore()
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(listOf(SavedHost("alpha", "Studio")), "alpha"))
        lateinit var model: TranscriptModel
        compose.runOnUiThread {
            fun <T : ViewModel> factory(make: () -> T) = object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST") override fun <V : ViewModel> create(modelClass: Class<V>): V = make() as V
            }
            val hosts = ViewModelProvider(models, factory {
                HostsModel(store) { saved ->
                    CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), core)
                }
            })[HostsModel::class.java]
            model = ViewModelProvider(models, factory {
                TranscriptModel(hosts, MutableStateFlow(BrowseState(hostId = "alpha")), WS, THREAD)
            })[TranscriptModel::class.java]
        }

        val mossRef = MentionRef(MentionRefKind.companion, "Moss", companion_id = "cmp-moss", workspace_id = COMPANIONS_WORKSPACE_ID, thread_id = "th-moss", host = null)
        val chatRef = MentionRef(MentionRefKind.chat, "Fix pins", companion_id = null, workspace_id = "ws-2", thread_id = "th-pins", host = "rt-sls")
        val fakeItems = listOf(
            MentionRankedItem(
                kind = MentionKind.companion,
                title = "Moss",
                subtitle = "Studio",
                score = 1000,
                companion_id = "cmp-moss",
                workspace_id = COMPANIONS_WORKSPACE_ID,
                thread_id = "th-moss",
                placeholder = "@Moss",
                token = "@[Moss](companion:cmp-moss?workspace_id=verde-companions&local_thread_id=th-moss)",
            ),
            MentionRankedItem(
                kind = MentionKind.chat,
                title = "Fix pins",
                subtitle = "mirage \u00b7 SLS",
                score = 800,
                workspace_id = "ws-2",
                thread_id = "th-pins",
                host = "rt-sls",
                placeholder = "@Fix pins",
                token = "@[Fix pins](chat:ws-2/th-pins?host=rt-sls)",
            ),
            MentionRankedItem(
                kind = MentionKind.file,
                title = "main.zig",
                subtitle = "src",
                score = 500,
                path = "src/main.zig",
                relative_path = "src/main.zig",
                placeholder = "@src/main.zig",
                token = "@src/main.zig",
            ),
        )
        val expandCalls = mutableListOf<MentionExpandRequest>()
        val fakeEngine = object : MentionEngine {
            override suspend fun search(request: MentionSearchRequest): List<MentionRankedItem> =
                fakeItems.filter { request.query.isEmpty() || it.title.contains(request.query, ignoreCase = true) }

            override suspend fun expand(request: MentionExpandRequest): String {
                expandCalls += request
                var out = request.draft
                for (chip in request.chips) {
                    val token = when (chip.ref.kind) {
                        MentionRefKind.companion -> "@[${chip.ref.title}](companion:${chip.ref.companion_id}?workspace_id=${chip.ref.workspace_id}&local_thread_id=${chip.ref.thread_id})"
                        MentionRefKind.chat -> "@[${chip.ref.title}](chat:${chip.ref.workspace_id}/${chip.ref.thread_id}" + (chip.ref.host?.let { "?host=$it" } ?: "") + ")"
                    }
                    out = out.replace(chip.placeholder, token)
                }
                return out
            }

            override suspend fun parse(request: MentionParseRequest): List<ParsedMention> = emptyList()
        }
        model.composer.mentionEngine = fakeEngine

        var companionAskCalled = false
        compose.setContent {
            VerdeTheme {
                CompositionLocalProvider(
                    LocalCompanionAsk provides { _, _, _, _, _ -> companionAskCalled = true },
                    LocalMentionCatalog provides MentionCatalog(showHostLabels = true),
                ) {
                    val state by model.state.collectAsState()
                    Column(Modifier.fillMaxSize()) {
                        ChatComposer(model, state)
                    }
                }
            }
        }
        compose.waitUntil(5_000) {
            shadowOf(Looper.getMainLooper()).idle()
            model.state.value.composer != null && model.state.value.thread != null
        }

        // Type `@` and pick companion Moss -> inserts `@Moss `, adds chip, does NOT divert to companionAsk.
        compose.runOnUiThread { model.composer.edit(TextFieldValue("Check @", TextRange(7))) }
        compose.waitUntil(5_000) {
            shadowOf(Looper.getMainLooper()).idle()
            compose.onAllNodesWithTag(COMPOSER_SUGGESTIONS).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithContentDescription("Companion, Moss, Studio").performClick()
        compose.waitForIdle()
        assertEquals("Check @Moss ", model.composer.field.text)
        assertEquals(listOf(MentionDraftChip("@Moss", mossRef)), model.composer.draftMentions)
        compose.onNodeWithTag(COMPOSER_MENTION_CHIPS).assertIsDisplayed()

        // Pick chat Fix pins -> inserts `@Fix pins `, adds second chip.
        compose.runOnUiThread { model.composer.edit(TextFieldValue("Check @Moss and @Fix", TextRange(20))) }
        compose.waitForIdle()
        compose.onNodeWithContentDescription("Chat, Fix pins, mirage \u00b7 SLS").performClick()
        compose.waitForIdle()
        assertEquals("Check @Moss and @Fix pins ", model.composer.field.text)
        assertEquals(2, model.composer.draftMentions.size)

        // Pick file main.zig -> inserts `@src/main.zig `, does NOT add a third chip.
        compose.runOnUiThread { model.composer.edit(TextFieldValue("Check @Moss and @Fix pins in @main", TextRange(34))) }
        compose.waitForIdle()
        compose.onNodeWithContentDescription("File, main.zig, src").performClick()
        compose.waitForIdle()
        assertEquals("Check @Moss and @Fix pins in @src/main.zig ", model.composer.field.text)
        assertEquals(2, model.composer.draftMentions.size)

        // Remove the Moss chip via its chip button.
        compose.onNodeWithTag("composer-mention-chip-companion-cmp-moss").performClick()
        compose.waitForIdle()
        assertEquals(listOf(MentionDraftChip("@Fix pins", chatRef)), model.composer.draftMentions)

        // Submit expands remaining chip before EventDraftSet + EventSend, never calls companionAsk, and clears chips!
        compose.onNodeWithTag(COMPOSER_SEND).performClick()
        compose.waitUntil(5_000) {
            shadowOf(Looper.getMainLooper()).idle()
            core.sentTexts.isNotEmpty() && !model.composer.busy
        }
        assertFalse("Picking a companion mention must not divert to companionAsk", companionAskCalled)
        assertEquals(1, expandCalls.size)
        assertEquals(
            "Check @Moss and @[Fix pins](chat:ws-2/th-pins?host=rt-sls) in @src/main.zig ",
            core.sentTexts.single(),
        )
        assertTrue(model.composer.draftMentions.isEmpty())
    }

    @Test fun clearIfUnchangedKeepsDraftWhenResetReturnsNull() {
        val core = MentionFakeCore()
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(listOf(SavedHost("alpha", "Studio")), "alpha"))
        lateinit var model: TranscriptModel
        compose.runOnUiThread {
            fun <T : ViewModel> factory(make: () -> T) = object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST") override fun <V : ViewModel> create(modelClass: Class<V>): V = make() as V
            }
            val hosts = ViewModelProvider(models, factory {
                HostsModel(store) { saved ->
                    CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), core)
                }
            })[HostsModel::class.java]
            model = ViewModelProvider(models, factory {
                TranscriptModel(hosts, MutableStateFlow(BrowseState(hostId = "alpha")), WS, THREAD)
            })[TranscriptModel::class.java]
        }
        compose.waitUntil(5_000) {
            shadowOf(Looper.getMainLooper()).idle()
            model.state.value.composer != null && model.state.value.thread != null
        }

        compose.runOnUiThread { model.composer.edit(TextFieldValue("!echo hi", TextRange(8))) }
        compose.waitUntil(5_000) {
            shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMillis(100))
            model.state.value.composer?.draft?.text == "!echo hi"
        }

        // Core accepts confirmShell, then fails the draft-clearing setDraft("") so dispatch returns null.
        core.failDraftText = ""
        compose.runOnUiThread {
            model.composer.confirmShell(ChatShellConfirmation("c1", "echo hi", "/w"), accept = true)
        }
        compose.waitUntil(5_000) {
            shadowOf(Looper.getMainLooper()).idle()
            !model.composer.busy && model.state.value.fatal
        }

        assertEquals("!echo hi", model.composer.field.text)
    }

    @Test fun compactUserBubbleRendersMentionLinksViaMarkdown() {
        val ref = MentionRef(
            kind = MentionRefKind.companion,
            title = "Moss",
            companion_id = "cmp-1",
            workspace_id = COMPANIONS_WORKSPACE_ID,
            thread_id = "th-1",
            host = null,
        )
        val mentionNodes = listOf(
            MarkdownNode("document", 0uL, 20uL, children = listOf(
                MarkdownNode("paragraph", 0uL, 20uL, children = listOf(
                    MarkdownNode("text", 0uL, 4uL, text = "Hey "),
                    MarkdownNode("link", 4uL, 14uL, text = "@Moss", mention = ref),
                )),
            )),
        )
        val core = MentionFakeCore(markdownNodes = mentionNodes)
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(listOf(SavedHost("alpha", "Studio")), "alpha"))
        lateinit var model: TranscriptModel
        compose.runOnUiThread {
            fun <T : ViewModel> factory(make: () -> T) = object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST") override fun <V : ViewModel> create(modelClass: Class<V>): V = make() as V
            }
            val hosts = ViewModelProvider(models, factory {
                HostsModel(store) { saved ->
                    CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), core)
                }
            })[HostsModel::class.java]
            model = ViewModelProvider(models, factory {
                TranscriptModel(hosts, MutableStateFlow(BrowseState(hostId = "alpha")), WS, THREAD)
            })[TranscriptModel::class.java]
        }
        val row = ChatRow(id = "u1", role = "user", author = "You", body = "Hey @[Moss](companion:cmp-1)")
        var ready by mutableStateOf(false)
        compose.setContent {
            VerdeTheme {
                if (ready) {
                    val ctx = TranscriptContext(model, 1_700_000_000_000L, onCitation = {})
                    CompactTranscriptRenderers.message(TranscriptItem.Message(row), ctx)
                }
            }
        }
        compose.waitUntil(5_000) {
            shadowOf(Looper.getMainLooper()).idle()
            model.state.value.thread != null
        }
        compose.runOnUiThread { ready = true }
        compose.waitUntil(5_000) {
            shadowOf(Looper.getMainLooper()).idle()
            compose.onAllNodesWithText("Hey @Moss", useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithText("Hey @Moss", useUnmergedTree = true).assertIsDisplayed()
    }

    private class TestStore : SecureStore {
        val values = java.util.concurrent.ConcurrentHashMap<String, String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    private class MentionFakeCore(private val markdownNodes: List<MarkdownNode>? = null) : CoreBridge {
        val sentTexts = mutableListOf<String>()
        var failDraftText: String? = null
        private var draft = ""
        private var rev = 1
        private var seq = 1
        private val operations = linkedMapOf<String, Operation>()
        private val host = HostView(
            host_id = "alpha", label = "Studio", https_url = "https://alpha.example", runtime_id = "rt-alpha",
            instance_id = null, phase = "ready", lifecycle = Lifecycle.foreground, auth_state = "paired",
            sync_state = "ready", capabilities = emptyList(), scopes = listOf("chat:read", "chat:write"),
            retry_at_ms = null, trust_proposal = null, update_required = false, error = null,
        )

        override fun create(config: ByteArray): Long = 1L
        override fun free(host: Long) {}
        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString(Event.serializer(), event.decodeToString())
            when (decoded) {
                is EventDraftSet -> {
                    if (failDraftText != null && decoded.text == failDraftText) throw RuntimeException("disconnected")
                    draft = decoded.text
                    rev++
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventShellConfirm -> {
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventSend -> {
                    sentTexts += draft
                    draft = ""
                    rev++
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventMentionSearch -> {
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                else -> Unit
            }
            val scopes = listOf("hosts", "operations", chatSelector("thread", WS, THREAD), chatSelector("composer", WS, THREAD))
            return CoreJson.encodeToString(EffectBatch(1, "1", listOf(EffectStateChanged("s${seq++}", "1", "1", scopes)))).encodeToByteArray()
        }

        override fun query(host: Long, selector: String): ByteArray = when {
            selector == "hosts" -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(this.host), emptyList()), null))
            selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(operations.values.toList()), null))
            selector.startsWith("thread:") -> fixture("thread-open")
            selector.startsWith("composer:") -> {
                val base = CoreJson.parseToJsonElement(fixture("composer-idle")).jsonObject
                val data = base["data"]!!.jsonObject
                val updatedDraft = JsonObject(data["draft"]!!.jsonObject + mapOf(
                    "text" to JsonPrimitive(draft),
                    "revision" to JsonPrimitive(rev.toString()),
                ))
                JsonObject(base + ("data" to JsonObject(data + ("draft" to updatedDraft)))).toString()
            }
            selector.startsWith("{") && markdownNodes != null -> {
                CoreJson.encodeToString(MarkdownQuery(1, "1", MarkdownView(markdownNodes), null))
            }
            else -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(this.host), emptyList()), null))
        }.encodeToByteArray()

        private fun fixture(name: String) = ComposerMentionsTest::class.java.getResource("/fixtures/d06/$name.json")!!.readText()
    }

    private companion object {
        const val WS = "chat-fixture-ws"
        const val THREAD = "chat-fixture-thread"
    }
}
