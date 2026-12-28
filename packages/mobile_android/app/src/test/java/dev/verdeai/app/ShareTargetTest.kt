package dev.verdeai.app

import android.content.Intent
import android.net.Uri
import android.os.Looper
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.core.app.ApplicationProvider
import dev.verdeai.core.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList

@RunWith(RobolectricTestRunner::class)
class ShareTargetTest {
    @get:Rule
    val compose = createComposeRule()

    @Test
    fun extractShareIntentHandlesSingleMultipleAndClearsExtras() {
        val u1 = Uri.parse("content://example/doc1.pdf")
        val u2 = Uri.parse("content://example/img2.jpg")

        val single = Intent(Intent.ACTION_SEND).apply {
            type = "application/pdf"
            putExtra(Intent.EXTRA_STREAM, u1)
            putExtra(Intent.EXTRA_TEXT, "Please review")
        }
        val parsedSingle = extractShareIntent(single)
        assertNotNull(parsedSingle)
        assertEquals(listOf(u1), parsedSingle!!.uris)
        assertEquals("Please review", parsedSingle.text)
        assertNull("extras stripped after consumption", extractShareIntent(single))

        val multi = Intent(Intent.ACTION_SEND_MULTIPLE).apply {
            type = "*/*"
            putParcelableArrayListExtra(Intent.EXTRA_STREAM, arrayListOf(u1, u2))
        }
        val parsedMulti = extractShareIntent(multi)
        assertNotNull(parsedMulti)
        assertEquals(listOf(u1, u2), parsedMulti!!.uris)

        val view = Intent(Intent.ACTION_VIEW, Uri.parse("verde://links/open?slug=abc"))
        assertNull(extractShareIntent(view))
    }

    @Test
    fun attachmentSupportClassifiesImagesAndPdfsAndFormatsSizes() {
        assertEquals(AttachmentKind.IMAGE, AttachmentSupport.classify("image/png", "shot.png"))
        assertEquals(AttachmentKind.PDF, AttachmentSupport.classify("application/pdf", "report.pdf"))
        assertEquals(AttachmentKind.PDF, AttachmentSupport.classify("application/octet-stream", "Invoice.PDF"))
        assertEquals(AttachmentKind.IMAGE, AttachmentSupport.classify("*/*", "photo.jpg"))
        assertNull(AttachmentSupport.classify("application/zip", "archive.zip"))
        assertNull(AttachmentSupport.classify("video/mp4", "clip.mp4"))

        assertEquals("PDF", AttachmentSupport.typeBadge("application/pdf", "report.pdf"))
        assertEquals("CSV", AttachmentSupport.typeBadge("text/csv", "data.csv"))
        assertEquals("512 B", AttachmentSupport.formatFileSize(512))
        assertEquals("2 KB", AttachmentSupport.formatFileSize(2048))
        assertEquals("3.5 MB", AttachmentSupport.formatFileSize((3.5 * 1024 * 1024).toLong()))
    }

    @Test
    fun stageShareIntentAcceptsPdfAndRejectsOver25MbAndUnsupported() = runBlocking {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        val dir = File(context.cacheDir, "share-test-input").apply { deleteRecursively(); mkdirs() }
        val smallPdf = File(dir, "quarterly.pdf").apply { writeBytes("%PDF-1.4\nhello".toByteArray()) }
        val bigPdf = File(dir, "huge.pdf").apply {
            outputStream().use { out ->
                val block = ByteArray(1024 * 1024) { 0x41 }
                repeat(26) { out.write(block) }
            }
        }
        val zipFile = File(dir, "bundle.zip").apply { writeBytes("PK\u0003\u0004".toByteArray()) }

        val batch = stageShareIntent(
            context,
            RawShareIntent(
                uris = listOf(Uri.fromFile(smallPdf), Uri.fromFile(bigPdf), Uri.fromFile(zipFile)),
                mimeType = "*/*",
                text = "Check this",
            ),
        )
        try {
            assertEquals(1, batch.items.size)
            assertEquals("quarterly.pdf", batch.items[0].name)
            assertEquals("application/pdf", batch.items[0].mime)
            assertEquals(AttachmentKind.PDF, batch.items[0].kind)
            assertEquals("Check this", batch.initialText)

            assertEquals(2, batch.issues.size)
            assertTrue(batch.issues.any { it.name == "huge.pdf" && it.reason == ShareRejectReason.TOO_LARGE })
            assertTrue(batch.issues.any { it.name == "bundle.zip" && it.reason == ShareRejectReason.UNSUPPORTED_TYPE })

            val msg = formatShareIssues(batch.issues).orEmpty()
            assertTrue("expected 25 MB error, got: $msg", msg.contains("25 MB"))
            assertTrue("expected unsupported error, got: $msg", msg.contains("bundle.zip"))
        } finally {
            batch.cleanup()
            dir.deleteRecursively()
        }
    }

    @Test
    fun buildShareDestinationsListsCompanionsAndRecentChatsAcrossHostsAndDefaultsToLastActive() {
        fun mkHostView(id: String, label: String, runtimeId: String) = HostView(
            host_id = id,
            label = label,
            https_url = "https://$id.local",
            runtime_id = runtimeId,
            instance_id = "inst-$id",
            phase = "ready",
            lifecycle = Lifecycle.foreground,
            auth_state = "paired",
            sync_state = "ready",
            capabilities = emptyList(),
            scopes = listOf("chat:read", "chat:write"),
            retry_at_ms = null,
            trust_proposal = null,
            update_required = false,
            error = null,
            connection = "ready",
            connection_notice = false,
        )
        val hostA = HostRow(saved = SavedHost("host-a", "Lightning"), view = mkHostView("host-a", "Lightning", "rt-a"))
        val hostB = HostRow(saved = SavedHost("host-b", "Studio"), view = mkHostView("host-b", "Studio", "rt-b"))
        val juniper = CompanionEntry(
            id = "comp-juniper",
            name = "Juniper",
            look = CompanionLook.cubby,
            workspace_id = COMPANIONS_WORKSPACE_ID,
            thread_id = "th-juniper",
        )
        val chatOld = ThreadSummary(
            workspace_id = "ws-verde",
            thread_id = "th-old",
            title = "Older thread",
            provider = "codex",
            model = null,
            cwd = null,
            open = true,
            archived = false,
            last_activity_at_ms = 1_000L,
            status = "idle",
            history_bucket = "Today",
        )
        val chatNewest = ThreadSummary(
            workspace_id = "ws-cloud",
            thread_id = "th-newest",
            title = "Newest thread",
            provider = "claude",
            model = null,
            cwd = null,
            open = true,
            archived = false,
            last_activity_at_ms = 9_000L,
            status = "idle",
            history_bucket = "Today",
        )
        val deviceA = DeviceProjection(
            hostId = "host-a",
            label = "Lightning",
            row = hostA,
            workspaces = WorkspacesView(
                items = listOf(Workspace(workspace_id = "ws-verde", label = "verde", path = "/repo/verde", open = true, panes = emptyList(), threads = listOf(chatOld))),
                loading = false,
                stale = false,
                error = null,
                history = HistoryView(query = "", items = listOf(chatOld), next_cursor = null, loading = false, error = null),
            ),
            companions = CompanionView(loaded = true, supported = true, companions = listOf(juniper), crew = CompanionCrew()),
        )
        val deviceB = DeviceProjection(
            hostId = "host-b",
            label = "Studio",
            row = hostB,
            workspaces = WorkspacesView(
                items = listOf(Workspace(workspace_id = "ws-cloud", label = "cloud", path = "/repo/cloud", open = true, panes = emptyList(), threads = listOf(chatNewest))),
                loading = false,
                stale = false,
                error = null,
                history = HistoryView(query = "", items = listOf(chatNewest), next_cursor = null, loading = false, error = null),
            ),
        )
        val devices = DevicesState(devices = listOf(deviceA, deviceB), networkAvailable = true, loaded = true)
        val roster = buildUnifiedCompanionRoster(devices, "host-a", CompanionUiState(), null)

        // Without a saved last-active record, defaults to the most recently active chat across hosts.
        val fallback = buildShareDestinations(devices, roster, lastActive = null)
        assertEquals(1, fallback.companions.size)
        assertEquals("Juniper", fallback.companions[0].title)
        assertEquals(2, fallback.recentChats.size)
        assertEquals("th-newest", fallback.defaultDestination?.threadId)
        assertEquals("host-b", fallback.defaultDestination?.hostId)

        // With a saved last-active record pointing to the older chat, that chat becomes the default.
        val pinnedChat = buildShareDestinations(
            devices,
            roster,
            lastActive = LastActiveChatRecord("host-a", "ws-verde", "th-old"),
        )
        assertEquals("th-old", pinnedChat.defaultDestination?.threadId)
        assertTrue(pinnedChat.defaultDestination?.isLastActive == true)

        // With a saved last-active record pointing to a companion, the companion becomes the default.
        val pinnedCompanion = buildShareDestinations(
            devices,
            roster,
            lastActive = LastActiveChatRecord("host-a", COMPANIONS_WORKSPACE_ID, "th-juniper", "comp-juniper"),
        )
        assertEquals("comp-juniper", pinnedCompanion.defaultDestination?.companionId)
        assertTrue(pinnedCompanion.defaultDestination?.isLastActive == true)
    }

    @Test
    fun lastActiveChatPrefsRoundTrips() {
        val context = ApplicationProvider.getApplicationContext<android.content.Context>()
        val prefs = LastActiveChatPrefs(context)
        val rec = LastActiveChatRecord("host-a", "ws-1", "th-42", "comp-1")
        prefs.save(rec)
        assertEquals(rec, prefs.load())
    }

    @Test
    fun fileAttachmentChipRendersBadgeFilenameAndSize() {
        compose.setContent {
            VerdeTheme {
                FileAttachmentChip(
                    ChatAttachment(
                        local_id = "file-1",
                        name = "Architecture Spec.pdf",
                        mime = "application/pdf",
                        byte_size = (2L * 1024L * 1024L).toString(),
                    ),
                )
            }
        }
        compose.onNodeWithTag(FILE_ATTACHMENT_CHIP_TAG).assertIsDisplayed()
        compose.onNodeWithText("PDF").assertIsDisplayed()
        compose.onNodeWithText("Architecture Spec.pdf").assertIsDisplayed()
        compose.onNodeWithText("PDF · 2.0 MB").assertIsDisplayed()
    }

    // ---- Sending ----

    private val chat = ShareDestination("alpha", "Studio", WS, THREAD, "Chat", "")

    /** Runs [body] with one ready host over [ShareCore]. */
    private fun sharing(body: suspend CoroutineScope.(ShareCore, HostsModel) -> Unit) {
        SharedDraftHandoff.clear()
        val store = object : SecureStore {
            override suspend fun get(key: String): String? = if (key == HostsModel.CATALOG_KEY)
                CoreJson.encodeToString(HostCatalog(listOf(SavedHost("alpha", "Studio")), "alpha")) else null
            override suspend fun put(key: String, value: String) {}
            override suspend fun delete(key: String) {}
        }
        val core = ShareCore()
        val models = ViewModelStore()
        val hosts = ViewModelProvider(models, object : ViewModelProvider.Factory {
            @Suppress("UNCHECKED_CAST")
            override fun <T : ViewModel> create(modelClass: Class<T>): T = HostsModel(store) { saved ->
                CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), core)
            } as T
        })[HostsModel::class.java]
        try {
            compose.waitUntil(5000) { shadowOf(Looper.getMainLooper()).idle(); hosts.currentCoreOrNull("alpha") != null }
            runBlocking { body(core, hosts) }
        } finally {
            models.clear()
        }
    }

    private fun shared(vararg sizes: Int) = sizes.mapIndexed { i, size ->
        StagedShareItem("shared-$i", "$i.pdf", "application/pdf", AttachmentKind.PDF, size.toLong(), null, ByteArray(size) { 0x25 })
    }
    private fun mine(count: Int) = List(count) { ChatAttachment("mine-$it", "mine-$it.pdf", "application/pdf", "3") }
    private fun toldChat() = SharedDraftHandoff.take("alpha", WS, THREAD)

    /**
     * A chat keeps its last turn after the reply ended: sharing there sends a message, and only a
     * reply still going (one waiting for approval too) gets a queued follow-up.
     */
    @Test
    fun sharingQueuesAFollowupOnlyWhileTheChatIsReplying() = sharing { core, hosts ->
        val statuses = listOf(
            null to false, "completed" to false, "failed" to false, "aborted" to false, "interrupted" to false,
            "working" to true, "waiting" to true, "accepted" to true, "running" to true, "waiting_approval" to true,
        )
        for ((status, queued) in statuses) {
            core.turnStatus = status
            core.submitted.clear()
            assertNull("$status", sendSharedBatch(hosts, chat, "Look at this", shared(3)))
            val sent = core.submitted.single()
            assertEquals("$status", queued, sent is EventFollowupSubmit && sent.kind == EventFollowupSubmitKind.queue)
            assertEquals("$status", "Look at this", core.drafts.last().text)
            assertFalse("$status", toldChat())
        }
    }

    @Test
    fun sharedTextGoesBelowTheDraft() {
        assertEquals("Mine\n\nShared", sharedDraftText("Mine", "Shared"))
        assertEquals("Mine\n\nShared", sharedDraftText("Mine\n", "Shared"))
        assertEquals("Mine\n", sharedDraftText("Mine\n", ""))
        assertEquals("Shared", sharedDraftText(" \n", "Shared"))
        assertEquals("", sharedDraftText("", ""))
    }

    @Test
    fun sharingIntoAChatWithADraftAddsToItAndSendsNothing() {
        for (status in listOf(null, "running")) sharing { core, hosts ->
            core.turnStatus = status
            core.draft = ChatDraft("7", "My unsent words", emptyList(), true)
            assertNull(sendSharedBatch(hosts, chat, "Look at this", shared(3)))
            assertTrue(core.submitted.isEmpty())
            val draft = core.drafts.single()
            assertEquals("My unsent words\n\nLook at this", draft.text)
            assertEquals(listOf("shared-0"), draft.attachments.map { it.local_id })
            assertTrue(toldChat())
        }
    }

    /** The draft's own files go back by reference: the core keeps their bytes. */
    @Test
    fun sharingKeepsTheDraftsAttachments() = sharing { core, hosts ->
        core.draft = ChatDraft("7", "", mine(2), true)
        assertNull(sendSharedBatch(hosts, chat, "", shared(3)))
        assertTrue(core.submitted.isEmpty())
        val draft = core.drafts.single()
        assertEquals("", draft.text)
        assertEquals(listOf("mine-0", "mine-1", "shared-0"), draft.attachments.map { it.local_id })
        assertEquals(listOf(true, true, false), draft.attachments.map { it.bytes_base64.isEmpty() })
        assertTrue(toldChat())
    }

    @Test
    fun aReplyQuoteAloneIsADraftToo() = sharing { core, hosts ->
        core.reply = ChatReply("m1", "Done.")
        assertNull(sendSharedBatch(hosts, chat, "Look at this", shared(3)))
        assertTrue(core.submitted.isEmpty())
        assertEquals("Look at this", core.drafts.single().text)
        assertTrue(toldChat())
    }

    @Test
    fun aShareThatDoesNotFitLeavesTheDraftAlone() = sharing { core, hosts ->
        core.draft = ChatDraft("7", "Mine", mine(15), true)
        val error = sendSharedBatch(hosts, chat, "Look at this", shared(3, 3))
        assertTrue("$error", error.orEmpty().contains("15 of the 16"))
        assertTrue(core.submitted.isEmpty())
        assertTrue(core.drafts.isEmpty())
        assertFalse(toldChat())
    }

    /** The core itself may refuse, for the draft or for a file's bytes: an error, and nothing changed. */
    @Test
    fun aRefusedShareLeavesTheDraftAlone() = sharing { core, hosts ->
        val before = ChatDraft("7", "Mine", mine(1), true)
        core.draft = before
        core.refuse = true
        assertNotNull(sendSharedBatch(hosts, chat, "Look at this", shared(AttachmentSupport.INLINE_THRESHOLD_BYTES + 1)))
        assertTrue(sendSharedBatch(hosts, chat, "Look at this", shared(3)).orEmpty().contains("nothing was added"))
        assertEquals(before, core.draft)
        assertTrue(core.submitted.isEmpty())
        assertFalse(toldChat())
    }

    /** A share that couldn't be sent stays behind as the draft; trying again sends it, not a second copy. */
    @Test
    fun tryingAgainAfterAFailedSendStillSends() = sharing { core, hosts ->
        val leftover = mutableMapOf<String, String>()
        core.failSends = true
        assertNotNull(sendSharedBatch(hosts, chat, "Look at this", shared(3), leftover))
        core.failSends = false
        assertNull(sendSharedBatch(hosts, chat, "Look at this", shared(3), leftover))
        assertEquals(2, core.submitted.size)
        assertEquals(listOf("Look at this", "Look at this"), core.drafts.map { it.text })
        assertEquals(listOf("shared-0"), core.drafts.last().attachments.map { it.local_id })
    }

    /** Until the host answers, the draft is the message on its way: sharing waits for it. */
    @Test
    fun sharingWaitsForAMessageOnItsWay() = sharing { core, hosts ->
        core.draft = ChatDraft("7", "On its way", emptyList(), true)
        core.sending = true
        val share = async { sendSharedBatch(hosts, chat, "Look at this", shared(3)) }
        delay(300)
        assertTrue(core.drafts.isEmpty())
        core.draft = ChatDraft("8", "", emptyList(), true)
        core.sending = false
        assertNull(share.await())
        assertEquals("Look at this", core.drafts.single().text)
        assertEquals(1, core.submitted.size)
    }

    /** One ready host with the d06 chat, whose turn has [turnStatus]. Drafts are kept and cleared by a send like the core's. */
    private class ShareCore : CoreBridge {
        @Volatile var turnStatus: String? = null
        @Volatile var draft = ChatDraft("0", "", emptyList(), true)
        @Volatile var reply: ChatReply? = null
        /** An earlier message still waits for the host's answer. */
        @Volatile var sending = false
        @Volatile var failSends = false
        /** No room for more: a draft or a file's bytes are refused as a whole. */
        @Volatile var refuse = false
        val drafts = CopyOnWriteArrayList<EventDraftSet>()
        val submitted = CopyOnWriteArrayList<Event>()
        private val operations = CopyOnWriteArrayList<Operation>()
        private var sequence = 0
        private val row = HostView("alpha", "Studio", null, "rt-alpha", null, "ready", Lifecycle.foreground, "paired", "ready",
            emptyList(), emptyList(), null, null, false, null)

        private fun submit(event: Event, id: String) {
            submitted += event
            if (failSends) { operations += Operation(id, "failed", LocalError(code = "offline", message = "")); return }
            draft = ChatDraft(draft.revision + "'", "", emptyList(), true)
            reply = null
            operations += Operation(id, "succeeded", null)
        }

        override fun create(config: ByteArray) = 1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            when (val e = CoreJson.decodeFromString<Event>(event.decodeToString())) {
                is EventDraftAttachmentChunk -> if (refuse && e.data_base64.isNotEmpty()) throw CoreFailure(5)
                is EventDraftSet -> {
                    if (refuse) throw CoreFailure(5)
                    drafts += e
                    draft = ChatDraft(e.intent_id, e.text, e.attachments.map { ChatAttachment(it.local_id, it.name, it.mime, it.byte_size) }, true)
                    operations += Operation(e.intent_id, "succeeded", null)
                }
                is EventSend -> submit(e, e.intent_id)
                is EventFollowupSubmit -> submit(e, e.intent_id)
                else -> Unit
            }
            return CoreJson.encodeToString(EffectBatch(1, "1", listOf(
                EffectStateChanged("s${sequence++}", "1", "1", listOf("hosts", "operations"))))).encodeToByteArray()
        }
        override fun query(host: Long, selector: String): ByteArray = when {
            selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(operations.toList()), null))
            selector.startsWith("composer:") -> composer()
            selector.startsWith("thread:") -> thread()
            else -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
        }.encodeToByteArray()
        override fun free(host: Long) {}

        private fun composer(): String {
            val query = CoreJson.decodeFromString<ComposerQuery>(fixture("composer-idle"))
            return CoreJson.encodeToString(query.copy(data = query.data!!.copy(draft = draft, reply = reply,
                send_operation = if (sending) Operation("earlier", "pending", null) else null)))
        }
        private fun thread(): String {
            val query = CoreJson.decodeFromString<ThreadQuery>(fixture("thread-running"))
            val data = query.data!!
            return CoreJson.encodeToString(query.copy(data = data.copy(turn = turnStatus?.let { data.turn!!.copy(status = it) })))
        }
        private fun fixture(name: String) = ShareTargetTest::class.java.getResource("/fixtures/d06/$name.json")!!.readText()
    }

    private companion object {
        const val WS = "chat-fixture-ws"
        const val THREAD = "chat-fixture-thread"
    }
}
