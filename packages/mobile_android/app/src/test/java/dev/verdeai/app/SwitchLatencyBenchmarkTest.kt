package dev.verdeai.app

import android.os.Looper
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.coroutines.flow.MutableStateFlow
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
 * Disposable-fixture latency benchmark for companion & cross-host switching under realistic
 * simulated WAN RTT (150 ms per network round-trip) and encrypted store write delay (60 ms).
 * Distinguishes simulated benchmark timings from physical device measurements.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w882dp-h900dp")
class SwitchLatencyBenchmarkTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private val cores = ConcurrentHashMap<String, DelayedCompanionCore>()
    private lateinit var hosts: HostsModel
    private lateinit var browse: BrowseModel
    private val signals = BenchSignals()
    private val store = DelayedCatalogStore(putDelayMs = 60)

    @After fun cleanup() {
        compose.runOnUiThread { models.clear() }
        await { cores.values.all { it.freed } }
        compose.waitForIdle()
    }

    private fun await(timeoutMs: Long = 10_000, condition: () -> Boolean) = compose.waitUntil(timeoutMs) {
        shadowOf(Looper.getMainLooper()).idle()
        condition()
    }

    private fun exists(tag: String) = compose.onAllNodesWithTag(tag).fetchSemanticsNodes().isNotEmpty()
    private fun hasTextVisible(text: String) =
        compose.onAllNodes(hasText(text, substring = true)).fetchSemanticsNodes().isNotEmpty()

    private fun launch() {
        val savedHosts = listOf(SavedHost("lightning", "Lightning"), SavedHost("richetech", "Richetech"))
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(savedHosts, "lightning"))
        val byHost = mapOf(
            "lightning" to listOf(
                CompanionEntry("cmp_juniper", "Juniper", thread_id = "th_juniper", workspace_id = COMPANIONS_WS, provider = "codex", model = "gpt-5"),
                CompanionEntry("cmp_moss", "Moss", thread_id = "th_moss", workspace_id = COMPANIONS_WS, provider = "codex", model = "gpt-5"),
            ),
            "richetech" to listOf(
                CompanionEntry("cmp_nova", "Nova", thread_id = "th_nova", workspace_id = COMPANIONS_WS, provider = "codex", model = "gpt-5"),
            ),
        )
        compose.runOnUiThread {
            val provider = ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = when (modelClass) {
                    HostsModel::class.java -> HostsModel(store, signals, ViewCache(DelayedCatalogStore(0))) { saved ->
                        val initial = byHost[saved.id].orEmpty()
                        val fake = DelayedCompanionCore(
                            saved = saved,
                            initialCompanions = initial,
                            activeCompanionId = initial.firstOrNull()?.id.orEmpty(),
                            rttMs = 150L,
                        ).also { cores[saved.id] = it }
                        CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), fake)
                    }
                    else -> BrowseModel(hosts, ViewCache(DelayedCatalogStore(0)), signals)
                } as T
            })
            hosts = provider[HostsModel::class.java]
            browse = provider[BrowseModel::class.java]
        }
        compose.setContent { VerdeApp(hosts, browse, UiClock(now = { NOW }, ticking = false)) }
        await {
            cores["lightning"]?.synced == true &&
                cores["richetech"]?.synced == true &&
                browse.state.value.hasSynced &&
                compose.onAllNodes(hasTestTag(COMPANION_HEADER)).fetchSemanticsNodes().isNotEmpty()
        }
        // Let AllDevicesModel ingest both hosts' companion views before opening the unified picker.
        compose.waitForIdle()
    }

    private fun openCompanionsList() {
        compose.onNodeWithTag(LIST_MORE).performClick()
        compose.onNodeWithText("Companions").performClick()
        await {
            exists("companion-card-lightning-cmp_juniper") &&
                exists("companion-card-lightning-cmp_moss") &&
                exists("companion-card-richetech-cmp_nova")
        }
    }

    private fun measureTapToUsableConversation(
        hostId: String,
        companionId: String,
        expectedBody: String,
    ): SwitchMeasurement {
        val core = cores[hostId]!!
        val eventsBefore = core.events.size
        var sawSpinner = false
        val t0 = System.nanoTime()
        compose.onNodeWithTag("companion-card-$hostId-$companionId").performClick()
        try {
            await {
                if (hasTextVisible("Loading the conversation") || hasTextVisible("Loading…")) sawSpinner = true
                exists(COMPANION_SCREEN) && hasTextVisible(expectedBody)
            }
        } catch (e: Throwable) {
            throw AssertionError("Timeout for $hostId/$companionId active=${core.activeIdNow} loaded=${core.loadedThreadsNow} events=${core.events.map { it::class.simpleName }}", e)
        }
        val elapsedMs = (System.nanoTime() - t0) / 1_000_000
        compose.waitForIdle()
        val intents = core.events.size - eventsBefore
        return SwitchMeasurement(elapsedMs, sawSpinner, intents)
    }

    private data class SwitchMeasurement(val ms: Long, val sawSpinner: Boolean, val intents: Int)

    @Test fun benchmarkCompanionSwitchingColdAndRepeatSameAndCrossHost() {
        launch()

        // Warm Juniper first so repeat switch has cached state.
        openCompanionsList()
        val warmJuniper = measureTapToUsableConversation("lightning", "cmp_juniper", "Hello from Juniper")

        // 1) Same-host cold: Juniper -> Moss (Lightning)
        openCompanionsList()
        val sameHostCold = measureTapToUsableConversation("lightning", "cmp_moss", "Hello from Moss")

        // 2) Same-host repeat: Moss -> Juniper (Lightning, cached!)
        openCompanionsList()
        val sameHostRepeat = measureTapToUsableConversation("lightning", "cmp_juniper", "Hello from Juniper")

        // 3) Cross-host cold: Lightning Juniper -> Richetech Nova
        openCompanionsList()
        val crossHostCold = measureTapToUsableConversation("richetech", "cmp_nova", "Hello from Nova")

        // 4) Cross-host repeat: Richetech Nova -> Lightning Juniper (cached!)
        openCompanionsList()
        val crossHostRepeat = measureTapToUsableConversation("lightning", "cmp_juniper", "Hello from Juniper")

        println(
            "SWITCH_BENCHMARK " +
                "warmJuniperMs=${warmJuniper.ms} " +
                "sameHostColdMs=${sameHostCold.ms} sameHostColdSpinner=${sameHostCold.sawSpinner} sameHostColdIntents=${sameHostCold.intents} " +
                "sameHostRepeatMs=${sameHostRepeat.ms} sameHostRepeatSpinner=${sameHostRepeat.sawSpinner} sameHostRepeatIntents=${sameHostRepeat.intents} " +
                "crossHostColdMs=${crossHostCold.ms} crossHostColdSpinner=${crossHostCold.sawSpinner} crossHostColdIntents=${crossHostCold.intents} " +
                "crossHostRepeatMs=${crossHostRepeat.ms} crossHostRepeatSpinner=${crossHostRepeat.sawSpinner} crossHostRepeatIntents=${crossHostRepeat.intents}"
        )

        assertFalse("Repeat same-host switch must not flash a loading spinner", sameHostRepeat.sawSpinner)
        assertFalse("Repeat cross-host switch must not flash a loading spinner", crossHostRepeat.sawSpinner)
        assertTrue("Repeat same-host switch should render cached conversation promptly (${sameHostRepeat.ms} ms)", sameHostRepeat.ms < 150)
        assertTrue("Repeat cross-host switch should render cached conversation promptly (${crossHostRepeat.ms} ms)", crossHostRepeat.ms < 150)
        assertTrue("Cold same-host switch must not stall behind a serial set_active RTT (${sameHostCold.ms} ms)", sameHostCold.ms < 320)
        assertTrue("Cold cross-host switch must not stall behind serial store + retry_sync RTTs (${crossHostCold.ms} ms)", crossHostCold.ms < 320)
    }

    private class BenchSignals : AppSignals {
        override val foreground = MutableStateFlow(true)
        override val network = MutableStateFlow(NetworkState(true, "net-1"))
    }

    private class DelayedCatalogStore(private val putDelayMs: Long) : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        override suspend fun get(key: String): String? = values[key]
        override suspend fun put(key: String, value: String) {
            if (putDelayMs > 0) Thread.sleep(putDelayMs)
            values[key] = value
        }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    /**
     * Simulates real client_core behavior under [rttMs] network latency:
     * - EventCompanionSetActive takes 1 RTT before active_id flips.
     * - EventFocus takes 1 RTT on cold thread load (cached rows stay available immediately on repeat).
     * - EventRetryConnection simulates client_core's sync_state="loading" snapshot reload for 1 RTT.
     */
    private class DelayedCompanionCore(
        private val saved: SavedHost,
        initialCompanions: List<CompanionEntry>,
        activeCompanionId: String,
        private val rttMs: Long,
    ) : CoreBridge {
        val events = CopyOnWriteArrayList<Event>()
        @Volatile var freed = false
        @Volatile var synced = false
        @Volatile private var activeId = activeCompanionId
        val activeIdNow: String get() = activeId
        private val companions = CopyOnWriteArrayList(initialCompanions)
        private val loadedThreads = ConcurrentHashMap.newKeySet<String>()
        val loadedThreadsNow: Set<String> get() = loadedThreads.toSet()
        private val pendingTimers = ConcurrentHashMap<String, () -> Unit>()
        private val operations = ConcurrentHashMap<String, Operation>()
        private var seq = 0
        @Volatile private var row = HostView(
            saved.id, saved.label, null, "rt_${saved.id}", "inst_${saved.id}",
            "idle", Lifecycle.background, "paired", "empty",
            emptyList(), emptyList(), null, null, false, null,
        )

        override fun create(config: ByteArray) = 1L

        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            events.add(decoded)
            val effects = mutableListOf<Effect>()
            fun schedule(name: String, delayMs: Long, block: () -> Unit) {
                val id = "$name-${seq++}"
                pendingTimers[id] = block
                effects.add(EffectSetTimer("e${seq++}", "1", id, delayMs, name))
            }
            when (decoded) {
                is EventForeground -> {
                    row = row.copy(lifecycle = Lifecycle.foreground)
                    if (!synced) {
                        row = row.copy(phase = "connecting", sync_state = "loading")
                        schedule("init_sync", 20L) {
                            synced = true
                            row = row.copy(phase = "ready", sync_state = "ready", connection = "ready", connection_notice = false)
                        }
                    }
                }
                is EventRetryConnection -> {
                    // Mirrors fixed client_core host.zig:849: background refresh on an already-synced
                    // host keeps sync_state="ready" so TranscriptModel.settling never stalls EventFocus.
                    row = row.copy(sync_state = if (synced) "ready" else "loading")
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "pending", null)
                    schedule("retry_sync", rttMs) {
                        synced = true
                        row = row.copy(phase = "ready", sync_state = "ready", connection = "ready", connection_notice = false)
                        operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                    }
                }
                is EventCompanionSetActive -> {
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "pending", null)
                    schedule("set_active", rttMs) {
                        activeId = decoded.id
                        operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                    }
                }
                is EventFocus -> {
                    val th = decoded.thread_id
                    if (th != null) {
                        if (th in loadedThreads) {
                            operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                        } else {
                            operations[decoded.intent_id] = Operation(decoded.intent_id, "pending", null)
                            schedule("focus_page", rttMs) {
                                loadedThreads.add(th)
                                operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                            }
                        }
                    }
                }
                is EventCompanionUpdate -> {
                    operations[decoded.intent_id] = Operation(decoded.intent_id, "succeeded", null)
                }
                is EventTimerFired -> {
                    pendingTimers.remove(decoded.timer_id)?.invoke()
                }
                else -> Unit
            }
            val threadScopes = companions.flatMap {
                listOf(chatSelector("thread", it.workspace_id, it.thread_id), chatSelector("composer", it.workspace_id, it.thread_id))
            }
            effects.add(EffectStateChanged("s${seq++}", "1", "1", listOf("hosts", "home", "workspaces", COMPANION_SELECTOR, "operations") + threadScopes))
            return CoreJson.encodeToString(EffectBatch(1, "1", effects)).encodeToByteArray()
        }

        override fun query(host: Long, selector: String): ByteArray = when {
            selector.startsWith("thread_live:") -> threadQuery(selector.replaceFirst("thread_live:", "thread:"))
            selector.startsWith("thread:") -> threadQuery(selector)
            selector.startsWith("composer:") -> composerQuery(selector)
            selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1, "1", OperationsView(operations.values.toList()), null))
            selector == "home" -> CoreJson.encodeToString(HomeQuery(1, "1", HomeView(emptyList(), row.sync_state == "loading", false, emptyList(), null), null))
            selector == "workspaces" -> CoreJson.encodeToString(workspacesQuery())
            selector == COMPANION_SELECTOR -> CoreJson.encodeToString(CompanionQuery(1, "1", CompanionView(
                loaded = synced, active_id = activeId, can_edit = true,
                companions = if (synced) companions.toList() else emptyList(),
                crew = CompanionCrew(),
            ), null))
            else -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
        }.encodeToByteArray()

        private fun workspacesQuery(): WorkspacesQuery {
            val summaries = companions.map {
                ThreadSummary(it.workspace_id, it.thread_id, it.name, "codex", "gpt-5", "/ws", true, false, NOW, "idle", "Today")
            }
            return WorkspacesQuery(1, "1", WorkspacesView(
                items = if (synced) listOf(Workspace(COMPANIONS_WS, "Companions", "/ws", true, emptyList(), summaries)) else emptyList(),
                loading = row.sync_state == "loading", stale = false, error = null,
                history = HistoryView("", emptyList(), null, false, null),
            ), null)
        }

        private fun threadQuery(selector: String): String {
            val comp = companions.firstOrNull { selector == chatSelector("thread", it.workspace_id, it.thread_id) }
                ?: return CoreJson.encodeToString(ThreadQuery(1, "1", null, null))
            val loaded = comp.thread_id in loadedThreads
            val base = CoreJson.decodeFromString<ThreadQuery>(BASE_THREAD)
            val data = base.data!!
            val rows = if (loaded) listOf(
                ChatRow(id = "r-${comp.id}", kind = "message", role = "assistant", author = comp.name, body = "Hello from ${comp.name}", delivery = "sent", message_id = "m-${comp.id}")
            ) else emptyList()
            return CoreJson.encodeToString(base.copy(data = data.copy(
                thread = data.thread.copy(workspace_id = comp.workspace_id, thread_id = comp.thread_id, title = comp.name),
                rows = rows,
                page = data.page.copy(has_older = false, cursor = null, loading = !loaded),
                turn = null, approval = null, error = null,
            )))
        }

        private fun composerQuery(selector: String): String = BASE_COMPOSER

        override fun free(host: Long) { freed = true }
    }

    companion object {
        private const val COMPANIONS_WS = "verde-companions"
        private const val NOW = 1_796_777_000_000L
        private fun fixture(name: String) = SwitchLatencyBenchmarkTest::class.java.getResource("/fixtures/d06/$name.json")!!.readText()
        private val BASE_THREAD: String = fixture("thread-rich")
        private val BASE_COMPOSER: String = fixture("composer-idle")
    }
}
