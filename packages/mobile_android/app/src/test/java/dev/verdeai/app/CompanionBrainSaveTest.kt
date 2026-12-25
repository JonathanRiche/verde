package dev.verdeai.app

import android.os.Looper
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

/**
 * A model, effort or speed picked in a companion's composer is also saved as the companion's brain.
 * When that save fails the composer says so and shows what is saved, not the refused choice. Runs
 * the companion screen with the real models over a fake core.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h900dp")
class CompanionBrainSaveTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private val store = Store()
    private val core = BrainCore()
    private val browse = MutableStateFlow(BrowseState(hostId = "alpha", row = HostRow(SavedHost("alpha", "Studio"), core.row)))
    private lateinit var chat: TranscriptModel

    @After fun cleanup() { compose.runOnUiThread { models.clear() } }

    private fun <T : ViewModel> make(type: Class<T>, build: () -> T): T = ViewModelProvider(models, object : ViewModelProvider.Factory {
        @Suppress("UNCHECKED_CAST") override fun <V : ViewModel> create(modelClass: Class<V>): V = build() as V
    })[type]
    private fun await(what: String, condition: () -> Boolean) = compose.waitUntil(what, 10_000) {
        shadowOf(Looper.getMainLooper()).idle(); condition()
    }
    /** Lets everything a save could still trigger happen. */
    private fun settle() { repeat(20) { shadowOf(Looper.getMainLooper()).idle(); compose.waitForIdle(); Thread.sleep(10) } }

    private fun openCompanion() {
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(listOf(SavedHost("alpha", "Studio")), "alpha"))
        lateinit var hosts: HostsModel
        lateinit var companion: CompanionModel
        compose.runOnUiThread {
            hosts = make(HostsModel::class.java) {
                HostsModel(store) { saved ->
                    CoreHost.create(dev.verdeai.core.Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), core)
                }
            }
        }
        await("host") { hosts.currentCoreOrNull("alpha") != null }
        core.host = hosts.currentCoreOrNull("alpha")!!
        compose.runOnUiThread {
            companion = make(CompanionModel::class.java) { CompanionModel(hosts, browse) }
            chat = make(TranscriptModel::class.java) { TranscriptModel(hosts, browse, WS, THREAD) }
        }
        await("companion") { companion.state.value.companions != null }
        compose.setContent {
            val state by companion.state.collectAsState()
            val seen by browse.collectAsState()
            CompanionScreen("juniper", companion, seen, companionSnapshot(state, seen), chat, voice = null, onBack = {},
                onOpenChat = { _, _ -> }, onCitation = { _, _ -> }, onEdit = {}, onRoutines = {})
        }
        await("chat") { chat.state.value.composer != null && chat.state.value.thread != null }
        settle()
    }
    private fun pick(picker: ComposerPicker, id: String) = compose.runOnUiThread { chat.composer.select(picker, id) }
    private val shown get() = chat.composer.pendingSelection ?: chat.latestComposer()!!.selection

    private fun refusedWith(code: String, message: String) {
        openCompanion()
        core.answer = { code }
        pick(ComposerPicker.Effort, "high")
        await("refusal") { core.updates.isNotEmpty() }
        settle()
        assertEquals("the composer shows the saved effort", "medium", shown.effort)
        assertEquals("gpt-6-sol", shown.model)
        compose.onNodeWithTag(COMPOSER_NOTICE).assertTextEquals(message)
        assertEquals("nothing is sent again by itself", 1, core.updates.size)
    }

    @Test fun aChoiceTheComputerRefusesIsNotShownAsSaved() =
        refusedWith("invalid_params", "The computer didn't accept that change, so it wasn't saved.")

    @Test fun aChoiceMadeWithoutAConnectionIsNotShownAsSaved() =
        refusedWith("offline", "Couldn't reach the computer, so that change wasn't saved.")

    @Test fun aConnectionLostWhileSavingIsReported() =
        refusedWith("network", "Lost the connection while saving. Check the setting and try again.")

    @Test fun aRefusedModelBringsBackTheWholeSavedBrain() {
        openCompanion()
        core.answer = { "companion_busy" }
        pick(ComposerPicker.Model, "gpt-6-luna")
        await("refusal") { core.updates.isNotEmpty() }
        settle()
        assertEquals(ChatSelection(provider = "codex", model = "gpt-6-sol", effort = "medium", access = "full_access", speed = "off"), shown)
        compose.onNodeWithTag(COMPOSER_NOTICE).assertExists()
    }

    @Test fun aSavedChoiceStaysWithoutANotice() {
        openCompanion()
        pick(ComposerPicker.Speed, "on")
        await("save") { core.companion.speed == "on" }
        settle()
        assertEquals("on", shown.speed)
        compose.onNodeWithTag(COMPOSER_NOTICE).assertDoesNotExist()
    }

    @Test fun anOlderRefusalDoesNotUndoANewerChoice() {
        openCompanion()
        core.hold = true
        pick(ComposerPicker.Effort, "low")
        await("first save") { core.updates.size == 1 }
        pick(ComposerPicker.Effort, "high")
        await("second choice") { chat.composer.pendingSelection == null && shown.effort == "high" }
        settle()
        core.answer = { if (it.effort == "low") "invalid_params" else null }
        core.release()
        await("second save") { core.companion.effort == "high" }
        settle()
        assertEquals("high", shown.effort)
        compose.onNodeWithTag(COMPOSER_NOTICE).assertDoesNotExist()
    }

    /** Opening a companion can save too, when its chat already runs something else; nobody picked that. */
    @Test fun openingACompanionOfflineChangesAndReportsNothing() {
        core.selection = core.selection.copy(effort = "low")
        core.answer = { "offline" }
        openCompanion()
        settle()
        assertEquals("low", shown.effort)
        compose.onNodeWithTag(COMPOSER_NOTICE).assertDoesNotExist()
    }

    private class Store : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    /** One ready host with one companion; [answer] refuses an update with a code, or null saves it. */
    private class BrainCore : CoreBridge {
        private val operations = ConcurrentHashMap<String, Operation>()
        val updates = CopyOnWriteArrayList<EventCompanionUpdate>()
        @Volatile var answer: (EventCompanionUpdate) -> String? = { null }
        /** Updates wait for [release]. */
        @Volatile var hold = false
        @Volatile private var held: EventCompanionUpdate? = null
        @Volatile var selection = ChatSelection(provider = "codex", model = "gpt-6-sol", effort = "medium", access = "full_access", speed = "off")
        @Volatile var companion = CompanionEntry("juniper", "Juniper", provider = "codex", model = "gpt-6-sol", effort = "medium", speed = "off",
            thread_id = THREAD, workspace_id = WS)
        private var sequence = 0
        val row = HostView("alpha", "Studio", null, "rt-alpha", null, "ready", Lifecycle.foreground, "paired", "ready",
            emptyList(), emptyList(), null, null, false, null)
        lateinit var host: CoreHost

        fun release() {
            hold = false
            held?.let(::update)
            held = null
            runBlocking { host.send { n, w -> EventForeground(now_ms = n, wall_time_ms = w) } }
        }
        private fun update(e: EventCompanionUpdate) {
            val code = answer(e)
            if (code == null) companion = companion.copy(provider = e.provider ?: companion.provider, model = e.model ?: companion.model,
                effort = e.effort ?: companion.effort, speed = e.speed ?: companion.speed)
            operations[e.intent_id] = Operation(e.intent_id, if (code == null) "succeeded" else "failed", code?.let { LocalError(code = it, message = "") })
        }

        override fun create(config: ByteArray) = 1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            when (val e = CoreJson.decodeFromString<Event>(event.decodeToString())) {
                is EventComposerSelect -> {
                    selection = ChatSelection(provider = e.provider, model = e.model, effort = e.effort, access = e.access, speed = e.speed)
                    operations[e.intent_id] = Operation(e.intent_id, "succeeded", null)
                }
                is EventCompanionUpdate -> {
                    updates += e
                    if (hold) { held = e; operations[e.intent_id] = Operation(e.intent_id, "pending", null) } else update(e)
                }
                else -> Unit
            }
            val scopes = listOf("hosts", "operations", COMPANION_SELECTOR, chatSelector("thread", WS, THREAD), chatSelector("composer", WS, THREAD))
            return CoreJson.encodeToString(EffectBatch(1, "1", listOf(EffectStateChanged("s${sequence++}", "1", "1", scopes)))).encodeToByteArray()
        }
        override fun query(host: Long, selector: String): ByteArray = when {
            selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(operations.values.toList()), null))
            selector == COMPANION_SELECTOR -> CoreJson.encodeToString(CompanionQuery(1, "1",
                CompanionView(loaded = true, active_id = "juniper", companions = listOf(companion), crew = CompanionCrew()), null))
            selector.startsWith("thread:") -> fixture("thread-rich")
            selector.startsWith("composer:") -> {
                val base = CoreJson.parseToJsonElement(fixture("composer-idle")).jsonObject
                JsonObject(base + ("data" to JsonObject(base["data"]!!.jsonObject +
                    ("selection" to CoreJson.encodeToJsonElement(ChatSelection.serializer(), selection))))).toString()
            }
            else -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
        }.encodeToByteArray()
        override fun free(host: Long) {}
        private fun fixture(name: String) = CompanionBrainSaveTest::class.java.getResource("/fixtures/d06/$name.json")!!.readText()
    }

    private companion object {
        const val WS = "chat-fixture-ws"
        const val THREAD = "chat-fixture-thread"
    }
}
