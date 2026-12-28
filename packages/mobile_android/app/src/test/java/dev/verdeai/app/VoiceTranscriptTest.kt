package dev.verdeai.app

import android.app.Application
import android.os.Looper
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.core.app.ApplicationProvider
import dev.verdeai.core.*
import java.time.Duration
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * What the user said to a companion stays until the host took it, and goes out once: spoken messages
 * ([CompanionVoice]) and the text of a Live call ([LiveVoice]). Runs the real models over a fake core
 * that treats drafts like the real one: a send keeps the draft until the host accepted it, and a
 * draft rewritten meanwhile isn't cleared.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class VoiceTranscriptTest {
    private val context = ApplicationProvider.getApplicationContext<Application>()
    private val models = ViewModelStore()
    private val store = Store()
    private val core = VoiceCore()
    private val browse = MutableStateFlow(BrowseState(hostId = "alpha"))
    private lateinit var hosts: HostsModel
    private lateinit var chat: TranscriptModel
    private lateinit var voice: CompanionVoice

    @After fun cleanup() { models.clear() }

    private fun <T : ViewModel> make(type: Class<T>, build: () -> T): T = ViewModelProvider(models, object : ViewModelProvider.Factory {
        @Suppress("UNCHECKED_CAST") override fun <V : ViewModel> create(modelClass: Class<V>): V = build() as V
    })[type]

    /** Runs the main looper (its clock too) until [condition] holds. */
    private fun await(what: String, condition: () -> Boolean) {
        val end = System.nanoTime() + 10_000_000_000
        while (!condition()) {
            if (System.nanoTime() > end) fail("deadline: $what")
            settle(20)
        }
    }
    private fun settle(ms: Long = 3_000) { shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(ms)); Thread.sleep(5) }

    private fun openHost() {
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(listOf(SavedHost("alpha", "Studio")), "alpha"))
        hosts = make(HostsModel::class.java) {
            HostsModel(store) { saved ->
                CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), core)
            }
        }
        await("host") { hosts.currentCoreOrNull("alpha") != null }
        core.host = hosts.currentCoreOrNull("alpha")!!
    }

    private fun openChat(loaded: Boolean = true) {
        core.missing = !loaded
        openHost()
        chat = make(TranscriptModel::class.java) { TranscriptModel(hosts, browse, WS, THREAD) }
        voice = make(CompanionVoice::class.java) { CompanionVoice(context) }
        if (loaded) await("chat") { chat.state.value.composer != null && chat.state.value.thread != null }
    }

    /** What the speech recognizer reports. */
    private fun hear(event: TalkEvent) {
        CompanionVoice::class.java.getDeclaredMethod("onRecognizer", TalkEvent::class.java).apply { isAccessible = true }.invoke(voice, event)
    }
    private fun say(text: String, liveDraft: Boolean = false) {
        voice.press(chat, liveDraft)
        hear(TalkEvent.Partial(text))
        voice.release()
        hear(TalkEvent.Final(text))
    }

    // ---- Spoken messages ----

    @Test fun aSecondMessageWaitsForTheFirstAndNeitherIsSentTwice() {
        openChat()
        say("first")
        await("first send") { core.sent.size == 1 }
        say("second")
        settle()
        core.accept()
        await("second send") { core.sent.size == 2 }
        core.accept()
        await("the sent text to leave the field") { chat.composer.field.text.isEmpty() }
        settle()
        assertEquals(listOf("first", "second"), core.sent.toList())
        assertEquals("", chat.composer.field.text)
    }

    @Test fun talkingWhileATypedMessageIsGoingOutDoesNotSendItAgain() {
        openChat()
        chat.composer.edit(TextFieldValue("typed", TextRange(5)))
        chat.composer.submit()
        await("typed send") { core.sent.size == 1 }
        say("spoken", liveDraft = true)
        settle()
        core.accept()
        await("spoken send") { core.sent.size == 2 }
        core.accept()
        settle()
        assertEquals(listOf("typed", "spoken"), core.sent.toList())
    }

    @Test fun sendTappedWhileListeningSendsOnce() {
        openChat()
        voice.press(chat, liveDraft = true)
        hear(TalkEvent.Partial("run the"))
        settle(50)
        chat.composer.submit()
        hear(TalkEvent.Final("run the tests"))
        voice.release()
        await("send") { core.sent.isNotEmpty() }
        core.accept()
        settle()
        assertEquals(listOf("run the tests"), core.sent.toList())
        assertEquals(TalkState.Idle, voice.talk.value)
    }

    @Test fun leavingRightAfterReleasingStillSends() {
        openChat()
        voice.press(chat, liveDraft = false)
        hear(TalkEvent.Partial("check the build"))
        voice.release()
        voice.pause()
        await("send") { core.sent.isNotEmpty() }
        core.accept()
        settle()
        assertEquals(listOf("check the build"), core.sent.toList())
    }

    @Test fun leavingWhileListeningKeepsTheWordsAsADraft() {
        for (liveDraft in listOf(false, true)) {
            models.clear()
            core.reset()
            openChat()
            voice.press(chat, liveDraft)
            hear(TalkEvent.Partial("check the build"))
            voice.pause()
            await("draft") { core.draft == "check the build" }
            settle()
            assertEquals("check the build", chat.composer.field.text)
            assertEquals("nothing is sent that the user didn't send", emptyList<String>(), core.sent.toList())
        }
    }

    @Test fun cancellingStillDropsTheWords() {
        openChat()
        voice.press(chat, liveDraft = true)
        hear(TalkEvent.Partial("never mind"))
        voice.cancel()
        settle()
        assertEquals("", chat.composer.field.text)
        assertEquals(emptyList<String>(), core.sent.toList())
    }

    @Test fun aRefusedSendKeepsTheTranscriptInTheDraft() {
        openChat()
        core.refuseSend = true
        say("check the build")
        settle(20_000)
        await("the refusal") { chat.composer.notice != null }
        assertEquals("check the build", chat.composer.field.text)
        core.refuseSend = false
        chat.composer.submit()
        await("retry") { core.sent.isNotEmpty() }
        core.accept()
        settle()
        assertEquals(listOf("check the build"), core.sent.toList())
    }

    @Test fun aChatThatNeverLoadsKeepsTheTranscriptInTheDraft() {
        openChat(loaded = false)
        say("check the build")
        settle(20_000)
        assertEquals("check the build", chat.composer.field.text)
        assertEquals(emptyList<String>(), core.sent.toList())
    }

    @Test fun stoppedUtteranceCallbackDoesNotEndNewerSpeech() {
        val tracker = UtteranceTracker()
        val (firstId, firstStarted) = tracker.next()
        assertTrue(firstStarted)
        assertTrue(tracker.isSpeaking)

        // Interrupting playback clears active utterances; starting a new reply gets a fresh id.
        assertTrue(tracker.clear())
        assertFalse(tracker.isSpeaking)
        val (secondId, secondStarted) = tracker.next()
        assertTrue(secondStarted)
        assertNotEquals(firstId, secondId)

        // A delayed onDone/onError for the stopped utterance must not end the new one.
        assertFalse(tracker.finish(firstId))
        assertTrue(tracker.isSpeaking)

        // Duplicate callbacks for one utterance must not clear another queued utterance.
        val (thirdId, thirdStarted) = tracker.next()
        assertFalse(thirdStarted)
        assertFalse(tracker.finish(secondId))
        assertFalse(tracker.finish(secondId))
        assertTrue(tracker.isSpeaking)
        assertTrue(tracker.finish(thirdId))
        assertFalse(tracker.isSpeaking)
    }

    // ---- The text of a Live call ----

    /** A call that heard "check the build" and has ended. */
    private fun endedCall(live: LiveVoice) {
        live.start("juniper")
        val record = LiveVoice::class.java.getDeclaredField("transcript").apply { isAccessible = true }.get(live) as LiveTranscript
        record.userFinal("check the build", 1)
        live.stop()
        settle(200)
    }

    private fun liveOn(vararg companions: CompanionEntry): LiveVoice {
        core.companions = companions.toList()
        openHost()
        browse.value = BrowseState(hostId = "alpha", row = HostRow(SavedHost("alpha", "Studio"), core.row))
        val companion = make(CompanionModel::class.java) { CompanionModel(hosts, browse) }
        await("companions") { companion.state.value.companions != null }
        return make(LiveVoice::class.java) { LiveVoice(context, hosts, browse, companion) }
    }
    private fun companion(id: String, thread: String) = CompanionEntry(id = id, name = id, thread_id = thread, workspace_id = WS)

    @Test fun aCallIsSavedOnceItsCompanionHasAConversation() {
        val live = liveOn(companion("juniper", ""))
        endedCall(live)
        settle()
        assertEquals(emptyList<String>(), core.saved.toList())
        core.companions = listOf(companion("juniper", "t-juniper"))
        core.changed()
        await("save") { core.saved.isNotEmpty() }
        settle(120_000)
        assertEquals(listOf("t-juniper: check the build"), core.saved.toList())
    }

    @Test fun aRefusedSaveIsTriedAgainAndEndsWithOneCopy() {
        val live = liveOn(companion("juniper", "t-juniper"))
        core.refuseSaves = 1
        endedCall(live)
        await("save") { core.saved.isNotEmpty() }
        settle(120_000)
        assertEquals(listOf("t-juniper: check the build"), core.saved.toList())
        assertEquals("the retry reuses the lines' keys", 1, core.saveKeys.toSet().size)
    }

    @Test fun aWaitingCallGoesToTheCompanionItWasWith() {
        val live = liveOn(companion("juniper", ""), companion("moss", "t-moss"))
        endedCall(live)
        core.active = "moss"
        core.changed()
        settle(120_000)
        assertEquals("never into another companion's chat", emptyList<String>(), core.saved.toList())
        core.companions = listOf(companion("juniper", "t-juniper"), companion("moss", "t-moss"))
        core.changed()
        await("save") { core.saved.isNotEmpty() }
        assertEquals(listOf("t-juniper: check the build"), core.saved.toList())
    }

    private class Store : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    /** One ready host. Sends stay pending until [accept], like a turn the host hasn't confirmed. */
    private class VoiceCore : CoreBridge {
        private val operations = ConcurrentHashMap<String, Operation>()
        /** Texts the host was asked to run, in order. */
        val sent = CopyOnWriteArrayList<String>()
        /** Live lines the host stored, as `thread: body`, and every key it was offered. */
        val saved = CopyOnWriteArrayList<String>()
        val saveKeys = CopyOnWriteArrayList<String>()
        @Volatile var draft = ""
        @Volatile private var revision = 0
        /** The unconfirmed send: its intent and the draft revision it took. */
        @Volatile private var pending: Pair<String, Int>? = null
        @Volatile private var lastSend: String? = null
        @Volatile var refuseSend = false
        @Volatile var refuseSaves = 0
        @Volatile var missing = false
        @Volatile var companions = emptyList<CompanionEntry>()
        @Volatile var active = "juniper"
        private var sequence = 0
        val row = HostView("alpha", "Studio", null, "rt-alpha", null, "ready", Lifecycle.foreground, "paired", "ready",
            emptyList(), emptyList(), null, null, false, null)

        fun reset() { operations.clear(); sent.clear(); draft = ""; revision = 0; pending = null; lastSend = null }

        fun accept() {
            val (id, taken) = pending ?: return
            pending = null
            if (taken == revision) { draft = ""; revision++ }
            done(id, "succeeded")
            changed()
        }
        /** Announces what a host event changed. */
        fun changed() { kotlinx.coroutines.runBlocking { host.send { n, w -> EventForeground(now_ms = n, wall_time_ms = w) } } }
        lateinit var host: CoreHost
        private fun done(id: String, state: String, code: String? = null) {
            operations[id] = Operation(id, state, code?.let { LocalError(code = it, message = "") })
        }

        override fun create(config: ByteArray) = 1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            when (val e = CoreJson.decodeFromString<Event>(event.decodeToString())) {
                is EventDraftSet -> { draft = e.text; revision++; done(e.intent_id, "succeeded") }
                is EventSend -> when {
                    refuseSend || pending != null || e.draft_revision != revision.toString() || draft.isEmpty() -> done(e.intent_id, "failed", "draft_unavailable")
                    else -> { sent += draft; pending = e.intent_id to revision; lastSend = e.intent_id; done(e.intent_id, "pending") }
                }
                is EventCompanionTranscriptSave -> {
                    saveKeys += e.messages.filter { it.role == "user" }.map { it.key }
                    if (refuseSaves > 0) { refuseSaves--; done(e.intent_id, "failed", "offline") }
                    else { saved += e.messages.filter { it.role == "user" }.map { e.thread_id + ": " + it.body }; done(e.intent_id, "succeeded") }
                }
                else -> Unit
            }
            val scopes = listOf("hosts", "operations", COMPANION_SELECTOR, chatSelector("thread", WS, THREAD), chatSelector("composer", WS, THREAD))
            return CoreJson.encodeToString(EffectBatch(1, "1", listOf(EffectStateChanged("s${sequence++}", "1", "1", scopes)))).encodeToByteArray()
        }
        override fun query(host: Long, selector: String): ByteArray = when {
            selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(operations.values.toList()), null))
            selector == COMPANION_SELECTOR -> CoreJson.encodeToString(CompanionQuery(1, "1",
                CompanionView(loaded = true, active_id = active, companions = companions, crew = CompanionCrew()), null))
            missing && (selector.startsWith("thread:") || selector.startsWith("composer:")) ->
                """{"api_version":1,"revision":"1","data":null,"error":{"domain":"input","code":"not_found","message":""}}"""
            selector.startsWith("thread:") -> fixture("thread-rich")
            selector.startsWith("composer:") -> composer()
            else -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
        }.encodeToByteArray()
        override fun free(host: Long) {}

        private fun composer(): String {
            val base = CoreJson.parseToJsonElement(fixture("composer-idle")).jsonObject
            val data = base["data"]!!.jsonObject
            val op = lastSend?.let { operations[it] }
            return JsonObject(base + ("data" to JsonObject(data + mapOf(
                "draft" to JsonObject(data["draft"]!!.jsonObject + mapOf("text" to JsonPrimitive(draft), "revision" to JsonPrimitive(revision.toString()))),
                "can_send" to JsonPrimitive(pending == null),
                "send_operation" to (op?.let { CoreJson.encodeToJsonElement(Operation.serializer(), it) } ?: JsonNull),
            )))).toString()
        }
        private fun fixture(name: String) = VoiceTranscriptTest::class.java.getResource("/fixtures/d06/$name.json")!!.readText()
    }

    private companion object {
        const val WS = "chat-fixture-ws"
        const val THREAD = "chat-fixture-thread"
    }
}
