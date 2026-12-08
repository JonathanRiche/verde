package dev.verdeai.app

import android.os.Looper
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.decodeFromString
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
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Reply to a message (`chat.reply_to.v1`), as on iOS: Reply beside React in a message's menu sets
 * the core's pending reply (`composer_reply`), the composer shows it as a chip with ✕, a sent row
 * shows its quote and jumps to the source, and a refused reply (`invalid_reply`) only leaves a
 * notice. Runs the real [TranscriptModel], [ChatComposer] and [MessageRow] over a fake core.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h900dp")
class ReplyTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private val store = Store()
    private lateinit var core: ReplyCore
    private lateinit var model: TranscriptModel

    @After fun cleanup() { compose.runOnUiThread { models.clear() } }

    private fun await(condition: () -> Boolean) = compose.waitUntil(5000) { shadowOf(Looper.getMainLooper()).idle(); condition() }
    private fun exists(matcher: SemanticsMatcher) = compose.onAllNodes(matcher, useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()

    // ---- Pure rules ----

    @Test fun replyRulesMatchIos() {
        val row = ChatRow("r1", "assistant", body = "Done.", message_id = "m1")
        assertTrue(replyable(row, "Done.", canReply = true))
        assertFalse(replyable(row, "Done.", canReply = false))
        assertFalse(replyable(row.copy(delivery = "streaming"), "Done.", canReply = true))
        assertFalse(replyable(row, "  \n", canReply = true))
        assertEquals("m1", replyMessageId(row))
        assertEquals("r1", replyMessageId(row.copy(message_id = null)))
        assertEquals("Replying to Codex", replyChipTitle(" Codex "))
        assertEquals("Replying to a message", replyChipTitle(""))
        val long = ChatReply("m1", "x".repeat(400), "Codex")
        assertEquals("Replying to Codex: " + "x".repeat(300) + "…", replyChipDescription(long))
        assertEquals("Codex · SLS", replyQuoteHeader("Codex", "SLS"))
        assertEquals("Earlier message", replyQuoteHeader(" ", null))
        val devices = listOf<Pair<String?, String>>("rt-a" to "Lightning", "rt-b" to "SLS")
        assertEquals("SLS", replyQuoteDevice("rt-b", "rt-a", devices))
        assertNull(replyQuoteDevice("rt-a", "rt-a", devices))
        assertNull(replyQuoteDevice(null, "rt-a", devices))
        assertEquals("r1", replySourceRow("m1", listOf(row))?.id)
        assertNull(replySourceRow("gone", listOf(row)))
        // A refused reply reads as recoverable, never as a raw code.
        assertFalse(composerError(LocalError(code = "invalid_reply", message = ""))!!.contains("invalid_reply"))
    }

    @Test fun theIntentCarriesTheReplyAndAnEmptyIdClearsIt() {
        val set = CoreJson.parseToJsonElement(CoreJson.encodeToString(Event.serializer(), EventComposerReply(now_ms = 1, wall_time_ms = 2,
            intent_id = "i", workspace_id = WS, thread_id = THREAD, message_id = "m1", quote = "Done.", author = "Codex"))).jsonObject
        assertEquals("composer_reply", (set["type"] as JsonPrimitive).content)
        assertEquals("m1", (set["message_id"] as JsonPrimitive).content)
        assertEquals("Done.", (set["quote"] as JsonPrimitive).content)
        val clear = CoreJson.parseToJsonElement(CoreJson.encodeToString(Event.serializer(), EventComposerReply(now_ms = 1, wall_time_ms = 2,
            intent_id = "i", workspace_id = WS, thread_id = THREAD, message_id = ""))).jsonObject
        assertEquals("", (clear["message_id"] as JsonPrimitive).content)
    }

    // ---- Through the real model and composer ----

    /** [quoteHost]: the runtime id on the answer's quote; [otherDevice] adds a second paired host ("SLS", runtime `rt-sls`). */
    private fun launch(canReply: Boolean = true, quoteHost: String? = null, otherDevice: Boolean = false) {
        core = ReplyCore(canReply, SavedHost("alpha", "Studio"), "rt-alpha", quoteHost)
        val saved = listOf(SavedHost("alpha", "Studio")) + if (otherDevice) listOf(SavedHost("sls", "SLS")) else emptyList()
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(saved, "alpha"))
        compose.runOnUiThread {
            fun <T : ViewModel> factory(make: () -> T) = object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST") override fun <V : ViewModel> create(modelClass: Class<V>): V = make() as V
            }
            val hosts = ViewModelProvider(models, factory { HostsModel(store) { saved ->
                CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id),
                    if (saved.id == "alpha") core else ReplyCore(canReply, saved, "rt-sls", null))
            } })[HostsModel::class.java]
            model = ViewModelProvider(models, factory { TranscriptModel(hosts, MutableStateFlow(BrowseState(hostId = "alpha")), WS, THREAD) })[TranscriptModel::class.java]
        }
        compose.setContent {
            VerdeTheme {
                val state by model.state.collectAsState()
                val rows = state.thread?.rows.orEmpty()
                Column {
                    rows.filter { it.id in setOf(SOURCE, ANSWER) }.forEach { MessageRow(it, TranscriptContext(model, NOW, {})) }
                    ChatComposer(model, state)
                }
            }
        }
        await { model.state.value.composer != null && model.state.value.thread != null }
    }

    /** Long-presses the message row showing [text] (its menu: reactions, Reply, Copy, Select text). */
    private fun openMenuOn(text: String) {
        compose.onAllNodes(SemanticsMatcher.keyIsDefined(SemanticsActions.OnLongClick) and hasAnyDescendant(hasText(text, substring = true)))
            .onFirst().performSemanticsAction(SemanticsActions.OnLongClick)
        compose.waitForIdle()
    }

    @Test fun replyBesideReactSetsTheChipAndCancelKeepsTheDraft() {
        launch()
        compose.onNodeWithTag(COMPOSER_FIELD).performTextInput("half a thought")
        openMenuOn(SOURCE_TEXT)
        compose.onNodeWithTag(MESSAGE_REPLY).performClick()
        await { core.events.any { it is EventComposerReply && it.message_id.isNotEmpty() } }
        val sent = core.events.filterIsInstance<EventComposerReply>().last()
        assertEquals(SOURCE, sent.message_id)
        assertEquals(SOURCE_TEXT, sent.quote)
        // The draft was saved before the reply, so a send right after sees both.
        assertTrue(core.events.indexOfFirst { it is EventDraftSet } in 0 until core.events.indexOf(sent))
        await { exists(hasTestTag(REPLY_CHIP)) }
        compose.onNodeWithTag(REPLY_CHIP).assert(hasContentDescription("Replying to", substring = true))
        compose.onNodeWithTag(REPLY_CHIP).assert(hasContentDescription(SOURCE_TEXT, substring = true))
        // ✕ clears the reply (an empty message id); the draft stays.
        compose.onNodeWithTag(REPLY_CHIP_CANCEL).assertContentDescriptionEquals("Cancel reply").performClick()
        await { core.events.filterIsInstance<EventComposerReply>().last().message_id.isEmpty() }
        await { !exists(hasTestTag(REPLY_CHIP)) }
        compose.onNodeWithTag(COMPOSER_FIELD).assertTextEquals("half a thought")
    }

    @Test fun replyIsHiddenWhenTheHostDoesNotTakeReplies() {
        launch(canReply = false)
        openMenuOn(SOURCE_TEXT)
        compose.onNodeWithText("Copy message").assertExists()
        compose.onNodeWithTag(MESSAGE_REPLY).assertDoesNotExist()
    }

    @Test fun aRefusedReplyOnlyLeavesANotice() {
        launch()
        core.refuse = true
        openMenuOn(SOURCE_TEXT)
        compose.onNodeWithTag(MESSAGE_REPLY).performClick()
        await { exists(hasTestTag(COMPOSER_NOTICE)) }
        compose.onNodeWithTag(COMPOSER_NOTICE).assertTextContains("Couldn't quote that message", substring = true)
        assertFalse(exists(hasTestTag(REPLY_CHIP)))
        assertFalse(model.state.value.fatal)
        // Recoverable: the next Reply works.
        core.refuse = false
        openMenuOn(SOURCE_TEXT)
        compose.onNodeWithTag(MESSAGE_REPLY).performClick()
        await { exists(hasTestTag(REPLY_CHIP)) }
    }

    @Test fun aSentQuoteJumpsToItsSourceOrSaysItIsNotLoaded() {
        launch()
        await { exists(hasTestTag(REPLY_QUOTE)) }
        // The quoted text is selectable; the header names the author.
        compose.onNodeWithText("Can you fix the build?", substring = true, useUnmergedTree = true).assertExists()
        compose.onNodeWithTag(REPLY_QUOTE_SOURCE, useUnmergedTree = true).assertContentDescriptionEquals("Replying to You")
        compose.onNodeWithTag(REPLY_QUOTE_SOURCE, useUnmergedTree = true).performClick()
        assertEquals("rich-user", model.revealRequest)
        compose.runOnUiThread { model.revealRequest = null }
        // A source outside the loaded rows: a short note instead of a jump.
        assertFalse(model.reveal("not-loaded"))
        assertNull(model.revealRequest)
    }

    @Test fun aQuoteFromAnotherDeviceNamesItAndTheSameDeviceDoesNot() {
        // Quoted on SLS (another paired device): "You · SLS", and TalkBack says where.
        launch(quoteHost = "rt-sls", otherDevice = true)
        // The label follows the paired-host list: it appears once SLS's core reports its runtime id.
        await { exists(hasTestTag(REPLY_QUOTE_SOURCE) and hasContentDescription("Replying to You on SLS")) }
        assertEquals("You · SLS", replyQuoteHeader("You", model.replyDevice(model.state.value.thread!!.rows.first { it.reply_to != null }.reply_to!!)))
        // This chat's own device, an unknown runtime or no id at all: no device suffix.
        val quote = model.state.value.thread!!.rows.first { it.reply_to != null }.reply_to!!
        assertNull(model.replyDevice(quote.copy(host_id = "rt-alpha")))
        assertNull(model.replyDevice(quote.copy(host_id = "rt-unknown")))
        assertNull(model.replyDevice(quote.copy(host_id = null)))
    }

    @Test fun theChipSaysWhenTheQuotedMessageIsNotLoaded() {
        var cancelled = false
        compose.setContent {
            VerdeTheme { ReplyChip(ChatReply("gone", "An old answer", "Codex"), onShow = { false }, onCancel = { cancelled = true }) }
        }
        compose.onNodeWithTag(REPLY_CHIP).assertContentDescriptionEquals("Replying to Codex: An old answer").performClick()
        compose.onNodeWithText(REPLY_MISSING).assertExists()
        compose.onNodeWithTag(REPLY_CHIP_CANCEL).performClick()
        assertTrue(cancelled)
    }

    private class Store : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    /** One ready host with the d06 rich thread; its answer row quotes the user's question. */
    private class ReplyCore(private val canReply: Boolean, saved: SavedHost, runtimeId: String, private val quoteHost: String?) : CoreBridge {
        val events = CopyOnWriteArrayList<Event>()
        private val operations = ConcurrentHashMap<String, Operation>()
        @Volatile var refuse = false
        @Volatile private var reply: ChatReply? = null
        @Volatile private var draft: String? = null
        private var sequence = 0
        private val row = HostView(saved.id, saved.label, null, runtimeId, null, "ready", Lifecycle.foreground, "paired", "ready",
            emptyList(), emptyList(), null, null, false, null)
        override fun create(config: ByteArray) = 1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            events.add(decoded)
            when (decoded) {
                is EventComposerReply -> if (refuse) operations[decoded.intent_id] = Operation(decoded.intent_id, "failed", LocalError(code = "invalid_reply", message = ""))
                    else {
                        reply = if (decoded.message_id.isEmpty()) null else ChatReply(decoded.message_id, decoded.quote, decoded.author)
                        operations[decoded.intent_id] = Operation(decoded.intent_id, "pending", null)
                    }
                is EventDraftSet -> { draft = decoded.text; operations[decoded.intent_id] = Operation(decoded.intent_id, "pending", null) }
                else -> Unit
            }
            val scopes = listOf("hosts", "operations", chatSelector("thread", WS, THREAD), chatSelector("composer", WS, THREAD))
            return CoreJson.encodeToString(EffectBatch(1, "1", listOf(EffectStateChanged("s${sequence++}", "1", "1", scopes)))).encodeToByteArray()
        }
        override fun query(host: Long, selector: String): ByteArray = when {
            selector == "hosts" -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
            selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(operations.values.toList()), null))
            selector.startsWith("thread:") -> thread()
            selector.startsWith("composer:") -> composer()
            else -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
        }.encodeToByteArray()
        override fun free(host: Long) {}

        private fun thread(): String {
            val query = CoreJson.decodeFromString<ThreadQuery>(fixture("thread-rich"))
            val data = query.data!!
            val rows = data.rows.map { if (it.id == ANSWER) it.copy(reply_to = ChatReplyTo(workspace_id = WS, thread_id = THREAD,
                message_id = "rich-user", quote = "Can you fix the build? Here is the screenshot.", author = "You", host_id = quoteHost)) else it }
            return CoreJson.encodeToString(query.copy(data = data.copy(rows = rows + rows.first { it.id == ANSWER }.copy(id = SOURCE, body = SOURCE_TEXT, reply_to = null))))
        }

        private fun composer(): String {
            val base = CoreJson.parseToJsonElement(fixture("composer-idle")).jsonObject
            val data = base["data"]!!.jsonObject.let { d ->
                val text = draft ?: return@let d
                JsonObject(d + ("draft" to JsonObject(d["draft"]!!.jsonObject + ("text" to JsonPrimitive(text)))))
            }
            val withReply = JsonObject(data + mapOf("can_reply" to JsonPrimitive(canReply),
                "reply" to (reply?.let { CoreJson.encodeToJsonElement(ChatReply.serializer(), it) } ?: kotlinx.serialization.json.JsonNull)))
            return JsonObject(base + ("data" to withReply)).toString()
        }

        private fun fixture(name: String) = ReplyTest::class.java.getResource("/fixtures/d06/$name.json")!!.readText()
    }

    private companion object {
        const val NOW = 1_700_000_100_000L
        const val WS = "chat-fixture-ws"
        const val THREAD = "chat-fixture-thread"
        const val ANSWER = "rich-assistant"
        /** A second copy of the answer without a quote, the one replied to. */
        const val SOURCE = "rich-answer-source"
        const val SOURCE_TEXT = "Second answer: the build is green."
    }
}
