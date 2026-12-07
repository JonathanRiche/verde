package dev.verdeai.app

import android.os.Looper
import androidx.activity.OnBackPressedDispatcher
import androidx.activity.compose.LocalOnBackPressedDispatcherOwner
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.material3.Text
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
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
 * The docked sidebar's companion row (avatar, name, talk, Live): tapping the name opens the shown
 * (active) companion's full-screen chat, the same `companion/{id}` route as Companions > name, over
 * wherever you were, without opening Moss's side pane. Runs the real [VerdeApp] over a fake core.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w882dp-h900dp")
class CompanionDockNavigationTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private val cores = CopyOnWriteArrayList<FakeCore>()
    private val core get() = cores.single()
    private lateinit var hosts: HostsModel
    private lateinit var back: OnBackPressedDispatcher

    @After fun cleanup() {
        compose.runOnUiThread { models.clear() }
        await { cores.all { it.freed } }
    }

    private fun await(condition: () -> Boolean) = compose.waitUntil(5000) { shadowOf(Looper.getMainLooper()).idle(); condition() }

    private fun exists(tag: String) = compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()

    /** The sidebar row's one tap target: the active companion's avatar and name. */
    private val dockRow = hasContentDescription("Astra, nothing needs you") and hasAnyAncestor(hasTestTag(COMPANION_DOCK))

    private fun launch() {
        val store = Store()
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(listOf(SavedHost(HOST, "Studio")), HOST))
        lateinit var browse: BrowseModel
        compose.runOnUiThread {
            val provider = ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = when (modelClass) {
                    HostsModel::class.java -> HostsModel(store, FakeSignals(), ViewCache(Store())) { saved ->
                        val fake = FakeCore(saved).also(cores::add)
                        CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), fake)
                    }
                    else -> BrowseModel(hosts, ViewCache(Store()), FakeSignals())
                } as T
            })
            hosts = provider[HostsModel::class.java]
            browse = provider[BrowseModel::class.java]
        }
        compose.setContent {
            back = LocalOnBackPressedDispatcherOwner.current!!.onBackPressedDispatcher
            VerdeApp(hosts, browse, UiClock(now = { NOW }, ticking = false))
        }
        await { compose.onAllNodes(dockRow).fetchSemanticsNodes().isNotEmpty() }
        // Somewhere to come back to: the Companions tab, from the sidebar.
        compose.onNodeWithTag(DRAWER_COMPANIONS).performClick()
        await { exists(COMPANIONS_TAB_SCREEN) }
    }

    private fun tapName() {
        compose.onNode(dockRow).performClick()
        await { exists(COMPANION_SCREEN) }
        compose.waitForIdle()
    }

    private fun pressBack() {
        compose.runOnUiThread { back.onBackPressed() }
        compose.waitForIdle()
    }

    private fun assertShownCompanionFullScreen() {
        // The shown companion (Astra, the active one, not the first in the list), in the content area.
        compose.onNode(hasText("Astra") and hasAnyAncestor(hasTestTag(COMPANION_SCREEN))).assertExists()
        assertFalse(exists(COMPANIONS_TAB_SCREEN))
        // Full screen, like Companions > Astra: never Moss's side pane or sheet beside the chat.
        assertFalse(exists(COMPANION_PANE))
        assertFalse(exists(COMPANION_SHEET))
        // Already the active companion: the screen must not switch to another one.
        assertTrue(core.events.none { it is EventCompanionSetActive })
    }

    private fun assertBackOnTheCompanionsTab() {
        await { exists(COMPANIONS_TAB_SCREEN) }
        assertFalse(exists(COMPANION_SCREEN))
    }

    @Test fun tappingTheNameOpensTheShownCompanionAndBackReturns() {
        launch()
        compose.onNode(dockRow).assert(SemanticsMatcher("click label") {
            it.config.getOrElseNullable(SemanticsActions.OnClick) { null }?.label == "Open Astra chat"
        })
        tapName()
        assertShownCompanionFullScreen()
        pressBack()
        assertBackOnTheCompanionsTab()
    }

    @Test fun repeatedTapsDoNotStackCompanionScreens() {
        launch()
        repeat(3) { tapName() }
        assertShownCompanionFullScreen()
        pressBack()
        assertBackOnTheCompanionsTab()
    }

    /** A wide (three-pane) window: still the full-screen chat, not Moss's third pane. */
    @Test @Config(qualifiers = "w1400dp-h900dp")
    fun expandedWindowOpensTheFullScreenChat() {
        launch()
        tapName()
        assertShownCompanionFullScreen()
        pressBack()
        assertBackOnTheCompanionsTab()
    }

    @OptIn(ExperimentalTestApi::class)
    @Test fun nameIsOneKeyboardTargetAndEnterOpensTheChat() {
        val taps = mutableListOf<String>()
        val talk = BubbleTalk(TalkState.Idle, 0f, false, null, start = { taps += "talk"; true }, move = {}, release = {}, cancel = {},
            stopSpeaking = {}, clearError = {})
        val live = BubbleLive(false, { 0f }) { taps += "live" }
        val state = CompanionDockState("Astra", AvatarSpec("moss"), CompanionState.Idle, 0, false, BubbleChip(null) {}, talk, live,
            opened = false, onToggle = { taps += "toggle" }, onOpenChat = { taps += "chat" })
        compose.setContent {
            VerdeTheme {
                Column(Modifier.requiredWidth(300.dp)) {
                    androidx.compose.material3.Button({}, Modifier.testTag("before")) { Text("Before") }
                    CompanionDock(state)
                }
            }
        }
        // Avatar and name are one node; the name isn't a second target.
        compose.onAllNodesWithText("Astra").assertCountEquals(0)
        compose.onNodeWithTag("before").performSemanticsAction(SemanticsActions.RequestFocus) { it() }
        compose.onRoot().performKeyInput { pressKey(Key.Tab) }
        compose.onNodeWithContentDescription("Astra, nothing needs you").assertIsFocused()
        compose.onRoot().performKeyInput { pressKey(Key.Enter) }
        // Talk and Live keep their own actions.
        compose.onNodeWithContentDescription("Talk to Astra").performClick()
        compose.onNodeWithContentDescription("Start live voice").performClick()
        assertEquals(listOf("chat", "talk", "live"), taps)
    }

    private class FakeSignals : AppSignals {
        override val foreground = kotlinx.coroutines.flow.MutableStateFlow(true)
        override val network = kotlinx.coroutines.flow.MutableStateFlow(NetworkState(true, "net-1"))
    }

    private class Store : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    /** A paired host that syncs through a timer and serves two companions; Astra (second) is active. */
    private class FakeCore(val saved: SavedHost) : CoreBridge {
        val events = CopyOnWriteArrayList<Event>()
        @Volatile var freed = false
        @Volatile private var row = HostView(saved.id, saved.label, null, null, null, "idle", Lifecycle.background, "paired", "empty",
            emptyList(), emptyList(), null, null, false, null)
        @Volatile private var synced = false
        private var sequence = 0
        override fun create(config: ByteArray) = 1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            events.add(decoded)
            val effects = mutableListOf<Effect>()
            when (decoded) {
                is EventForeground -> {
                    row = row.copy(lifecycle = Lifecycle.foreground)
                    if (row.phase != "ready") { row = row.copy(phase = "connecting", sync_state = "loading"); effects.add(EffectSetTimer("t${sequence++}", "1", "sync", 10, "test")) }
                }
                is EventTimerFired -> if (decoded.timer_id == "sync") { synced = true; row = row.copy(phase = "ready", sync_state = "ready") }
                else -> Unit
            }
            effects.add(EffectStateChanged("s${sequence++}", "1", "1", listOf("hosts", "home", "workspaces", COMPANION_SELECTOR)))
            return CoreJson.encodeToString(EffectBatch(1, "1", effects)).encodeToByteArray()
        }
        override fun query(host: Long, selector: String): ByteArray = when (selector) {
            "home" -> CoreJson.encodeToString(if (synced) HOME
                else HomeQuery(1, "1", HomeView(emptyList(), row.sync_state == "loading", false, emptyList(), null), null))
            "workspaces" -> CoreJson.encodeToString(if (synced) WORKSPACES
                else WorkspacesQuery(1, "1", WorkspacesView(emptyList(), row.sync_state == "loading", false, null, HistoryView("", emptyList(), null, false, null)), null))
            COMPANION_SELECTOR -> CoreJson.encodeToString(CompanionQuery(1, "1", CompanionView(loaded = synced, active_id = ASTRA,
                companions = if (synced) listOf(
                    CompanionEntry(JUNIPER, "Juniper", thread_id = "th_juniper", workspace_id = COMPANIONS_WS),
                    CompanionEntry(ASTRA, "Astra", thread_id = "th_astra", workspace_id = COMPANIONS_WS)) else emptyList(),
                crew = CompanionCrew()), null))
            else -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
        }.encodeToByteArray()
        override fun free(host: Long) { freed = true }
    }

    private companion object {
        const val NOW = 1_700_000_100_000L
        const val HOST = "h"
        const val JUNIPER = "cmp_juniper"
        const val ASTRA = "cmp_astra"
        const val COMPANIONS_WS = "verde-companions"
        private fun read(name: String) = CompanionDockNavigationTest::class.java.getResource("/fixtures/k09/$name")!!.readText()
        val HOME: HomeQuery = CoreJson.decodeFromString(read("home-live.json"))
        val WORKSPACES: WorkspacesQuery = CoreJson.decodeFromString(read("workspaces-live.json"))
    }
}
