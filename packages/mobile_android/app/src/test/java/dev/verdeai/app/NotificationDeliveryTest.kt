package dev.verdeai.app

import android.Manifest
import android.content.ComponentName
import android.content.Intent
import android.os.Looper
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.test.core.app.ApplicationProvider
import dev.verdeai.core.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * R9.4 delivery, end to end below FCM: the notification [PushNotifier] builds, its real
 * PendingIntent extras launched into the real [NotificationActionActivity] trampoline, the
 * process queue ([PushCenter.actions]), MainActivity's consumer ([NotificationActionsModel]) and
 * [VerdeApp]'s navigation over a fake core (the real core is JNI). MainActivity itself is not
 * launched: its factory hard-wires the JNI core; the test composes the same models it does.
 *
 * Foreground and background taps are the same system notification and the same trampoline (the app
 * posts every push through [PushNotifier.show], with no in-app banner), so "warm" covers both.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h1500dp")
class NotificationDeliveryTest {
    @get:Rule val compose = createComposeRule()
    private val app: VerdeApplication = ApplicationProvider.getApplicationContext()
    private val models = ViewModelStore()
    private val store = Store()
    private val cores = CopyOnWriteArrayList<FakeCore>()
    private val core get() = cores.single()
    private lateinit var hosts: HostsModel

    @Before fun setUp() { shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS) }

    @After fun cleanup() {
        compose.runOnUiThread { models.clear() }
        await { cores.all { it.freed } }
    }

    private fun await(condition: () -> Boolean) = compose.waitUntil(5000) { shadowOf(Looper.getMainLooper()).idle(); condition() }

    private fun push(ws: String, thread: String, title: String) = PushNotification(api_version = 1, opened = true,
        update_required = false, error = null, host_id = HOST, workspace_id = ws, thread_id = thread, turn_id = "tu",
        kind = "completed", attention = null, channel = "completed", title = title, body = "Done.", deep_link = "verde://thread",
        actions = listOf("open"), dedupe_key = "d-$thread", duplicate = false)

    private fun juniperOwnTurn() = push(COMPANIONS_WS, JUNIPER_THREAD, "Juniper").also {
        recordPushCompanion(it, """{"companion":{"id":"$JUNIPER","name":"Juniper","crew":false,
            "workspace_id":"$COMPANIONS_WS","thread_id":"$JUNIPER_THREAD"},"target":"companion"}""")
    }

    private fun crewChildCompletion() = push("ws", CHILD, "Juniper · Astra review of companion memory map").also {
        recordPushCompanion(it, """{"companion":{"id":"$JUNIPER","name":"Juniper","crew":true,
            "workspace_id":"$COMPANIONS_WS","thread_id":"$JUNIPER_THREAD"},"target":"companion"}""")
    }

    private fun ordinary() = push("ws", PLAIN, "Fix CI")

    /** Posts [model] through the production notifier and returns its content tap's Intent (what the system fires). */
    private fun postAndTapIntent(model: PushNotification): Intent {
        app.push.notifier.show(model, hideContent = false)
        val posted = shadowOf(app.getSystemService(android.app.NotificationManager::class.java)).allNotifications.last()
        return shadowOf(posted.contentIntent).savedIntent
    }

    /** Fires the tap into the real trampoline; it must queue the action and bring MainActivity forward. */
    private fun tap(intent: Intent) {
        assertEquals(ComponentName(app, NotificationActionActivity::class.java), intent.component)
        val trampoline = Robolectric.buildActivity(NotificationActionActivity::class.java, intent).create().get()
        val next = shadowOf(app).nextStartedActivity ?: shadowOf(trampoline).nextStartedActivity
        assertEquals(ComponentName(app, MainActivity::class.java), next.component)
        assertTrue(next.flags and Intent.FLAG_ACTIVITY_SINGLE_TOP != 0)
        assertTrue(next.flags and Intent.FLAG_ACTIVITY_CLEAR_TOP != 0)
        assertTrue(trampoline.isFinishing)
    }

    /** MainActivity's wiring: hosts, browse, the queue consumer and its links feeding VerdeApp. */
    private fun launchApp() {
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(listOf(SavedHost(HOST, "Studio")), HOST))
        lateinit var browse: BrowseModel
        lateinit var actions: NotificationActionsModel
        compose.runOnUiThread {
            val provider = ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = when (modelClass) {
                    HostsModel::class.java -> HostsModel(store, FakeSignals(), ViewCache(Store())) { saved ->
                        val fake = FakeCore(saved).also(cores::add)
                        CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), fake)
                    }
                    BrowseModel::class.java -> BrowseModel(hosts, ViewCache(Store()), FakeSignals())
                    else -> NotificationActionsModel(hosts, app.push, null) {}
                } as T
            })
            hosts = provider[HostsModel::class.java]
            browse = provider[BrowseModel::class.java]
            actions = provider[NotificationActionsModel::class.java]
        }
        val controls = PushControls(MutableStateFlow(PushUiState()), {}, {}, { true }, actions.links, actions::consumeLink)
        compose.setContent { VerdeApp(hosts, browse, UiClock(now = { NOW }, ticking = false), push = controls) }
        await { !hosts.state.value.loading && cores.isNotEmpty() }
    }

    private fun focused() = core.events.filterIsInstance<EventFocus>().mapNotNull { it.thread_id }

    private fun assertCompanionChat() {
        await { compose.onAllNodesWithTag(COMPANION_SCREEN).fetchSemanticsNodes().isNotEmpty() }
        compose.waitForIdle()
        compose.onNodeWithTag(COMPANION_SCREEN).assertExists()
        // Never the crew child (or any regular thread screen) on the way.
        assertFalse("child thread was opened: ${focused()}", CHILD in focused())
        assertFalse(PLAIN in focused())
    }

    private fun assertThread(thread: String) {
        await { thread in focused() }
        compose.waitForIdle()
        compose.onNodeWithTag(COMPANION_SCREEN).assertDoesNotExist()
        assertEquals(listOf(thread), focused().distinct())
    }

    // Cold start: the tap lands in the trampoline before MainActivity (and its consumer) exist.

    @Test fun coldStartCompanionsOwnTurnOpensItsChat() {
        tap(postAndTapIntent(juniperOwnTurn()))
        launchApp()
        assertCompanionChat()
    }

    @Test fun coldStartCrewChildCompletionOpensTheCompanionNotTheChild() {
        tap(postAndTapIntent(crewChildCompletion()))
        launchApp()
        assertCompanionChat()
    }

    @Test fun coldStartOrdinaryPushOpensItsThread() {
        tap(postAndTapIntent(ordinary()))
        launchApp()
        assertThread(PLAIN)
    }

    // Warm: MainActivity is up on Home (foreground, or resumed from the background); the trampoline
    // brings it forward (singleTop + SINGLE_TOP|CLEAR_TOP → onNewIntent) and the live consumer routes.

    private fun launchWarm() {
        launchApp()
        await { hosts.state.value.active == HOST && core.events.any { it is EventForeground } }
        compose.waitForIdle()
        compose.onNodeWithTag(COMPANION_SCREEN).assertDoesNotExist()
    }

    @Test fun warmCompanionsOwnTurnOpensItsChat() {
        launchWarm()
        tap(postAndTapIntent(juniperOwnTurn()))
        assertCompanionChat()
    }

    @Test fun warmCrewChildCompletionOpensTheCompanionNotTheChild() {
        launchWarm()
        tap(postAndTapIntent(crewChildCompletion()))
        assertCompanionChat()
    }

    @Test fun warmOrdinaryPushOpensItsThread() {
        launchWarm()
        tap(postAndTapIntent(ordinary()))
        assertThread(PLAIN)
    }

    /** The trampoline's MainActivity intent reaches the running activity as onNewIntent, not a new task. */
    @Test fun mainActivityIsSingleTopSoAWarmTapIsOnNewIntent() {
        val info = app.packageManager.getActivityInfo(ComponentName(app, MainActivity::class.java), 0)
        assertEquals(android.content.pm.ActivityInfo.LAUNCH_SINGLE_TOP, info.launchMode)
    }

    private class FakeSignals : AppSignals {
        override val foreground = MutableStateFlow(true)
        override val network = MutableStateFlow(NetworkState(true, "net-1"))
    }

    private class Store : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) { values[key] = value }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    /** A paired host that syncs through a timer, serves the K-09 home/workspaces and one companion, Juniper. */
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
            COMPANION_SELECTOR -> CoreJson.encodeToString(CompanionQuery(1, "1", CompanionView(loaded = synced, active_id = JUNIPER,
                companions = if (synced) listOf(CompanionEntry(JUNIPER, "Juniper", thread_id = JUNIPER_THREAD, workspace_id = COMPANIONS_WS)) else emptyList(),
                crew = CompanionCrew()), null))
            else -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
        }.encodeToByteArray()
        override fun free(host: Long) { freed = true }
    }

    private companion object {
        const val NOW = 1_700_000_100_000L
        const val HOST = "h"
        const val JUNIPER = "cmp_juniper"
        const val COMPANIONS_WS = "verde-companions"
        const val JUNIPER_THREAD = "th_juniper"
        const val CHILD = "astra-child"
        const val PLAIN = "plain"
        private fun read(name: String) = NotificationDeliveryTest::class.java.getResource("/fixtures/k09/$name")!!.readText()
        val HOME: HomeQuery = CoreJson.decodeFromString(read("home-live.json"))
        val WORKSPACES: WorkspacesQuery = CoreJson.decodeFromString(read("workspaces-live.json"))
    }
}
