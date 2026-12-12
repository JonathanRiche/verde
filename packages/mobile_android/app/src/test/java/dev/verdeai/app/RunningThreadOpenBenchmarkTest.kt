package dev.verdeai.app

import android.os.Looper
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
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
import java.util.concurrent.atomic.AtomicInteger

/**
 * Comparable disposable-fixture benchmark reproducing the ~19:46 Android Fold split-pane scenario:
 * opening an existing RUNNING thread ('Package Mirage Fall 2026 BI PDFs by territory (visible pages only)')
 * in `mirage · SLS` from `All devices / All workspaces` with 24 collapsed tool calls.
 *
 * Explicitly simulated WAN RTT (150 ms per RPC), multi-page live tail (3 pages x 150 ms), and
 * encrypted catalog store write delay (60 ms); distinct from physical device measurements.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w882dp-h900dp")
class RunningThreadOpenBenchmarkTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private val cores = ConcurrentHashMap<String, RunningThreadCore>()
    private lateinit var hosts: HostsModel
    private lateinit var browse: BrowseModel
    private val signals = BenchSignals()
    private val store = DelayedStore(putDelayMs = 60)

    @After fun cleanup() {
        compose.runOnUiThread { models.clear() }
        await { cores.values.all { it.freed } }
        compose.waitForIdle()
    }

    private fun await(timeoutMs: Long = 10_000, condition: () -> Boolean) = compose.waitUntil(timeoutMs) {
        shadowOf(Looper.getMainLooper()).idle()
        condition()
    }

    private fun hasTextVisible(text: String) =
        compose.onAllNodes(hasText(text, substring = true)).fetchSemanticsNodes().isNotEmpty()

    private fun hasDescVisible(text: String) =
        compose.onAllNodes(hasContentDescription(text, substring = true)).fetchSemanticsNodes().isNotEmpty()

    private fun listRow(host: String, ws: String, thread: String) = hasTestTag("list-row-$host/$ws/$thread")

    private fun launch() {
        val savedHosts = listOf(SavedHost("lightning", "Lightning"), SavedHost("mirage", "mirage"))
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(savedHosts, "lightning"))
        compose.runOnUiThread {
            val provider = ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = when (modelClass) {
                    HostsModel::class.java -> HostsModel(store, signals, ViewCache(DelayedStore(0))) { saved ->
                        val fake = RunningThreadCore(saved = saved, rttMs = 150L).also { cores[saved.id] = it }
                        CoreHost.create(Config(1, saved.id, saved.label, null, null, 1, "", 0uL), EffectExecutor(store, saved.id), fake)
                    }
                    else -> BrowseModel(hosts, ViewCache(DelayedStore(0)), signals)
                } as T
            })
            hosts = provider[HostsModel::class.java]
            browse = provider[BrowseModel::class.java]
        }
        compose.setContent { VerdeApp(hosts, browse, UiClock(now = { NOW }, ticking = false)) }
        try {
            await(5_000) {
                cores["lightning"]?.synced == true &&
                    cores["mirage"]?.synced == true &&
                    browse.state.value.hasSynced &&
                    compose.onAllNodes(listRow("mirage", MIRAGE_WS, MIRAGE_THREAD), useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()
            }
        } catch (e: Throwable) {
            throw AssertionError(
                "launch timeout: lSynced=${cores["lightning"]?.synced} mSynced=${cores["mirage"]?.synced} " +
                    "browseHasSynced=${browse.state.value.hasSynced} browseHost=${browse.state.value.hostId} " +
                    "hostsState=${hosts.state.value.rows.map { "${it.saved.id}:${it.view?.phase}/${it.view?.sync_state}/fatal=${it.fatal}" }} " +
                    "rows=${compose.onAllNodes(hasTestTag("list-row-mirage/$MIRAGE_WS/$MIRAGE_THREAD"), useUnmergedTree = true).fetchSemanticsNodes().size}",
                e,
            )
        }
        compose.waitForIdle()
    }

    @Test fun benchmarkExistingRunningThreadWith24CollapsedToolsColdAndWarm() {
        launch()
        val mirage = cores["mirage"]!!

        compose.onNodeWithTag("done-toggle").performClick()
        // Open a Lightning thread first so the Fold split pane is actively showing Lightning
        // while the sidebar stays on All devices / All workspaces.
        compose.onNode(listRow("lightning", "ws_lightning", LIGHTNING_THREAD), useUnmergedTree = true).performClick()
        await { hasTextVisible("Lightning baseline reply") }
        compose.waitForIdle()

        // --- 1) Cold cross-host tap: Lightning -> mirage · SLS running thread (history + 24 collapsed tools) ---
        val retryBeforeCold = mirage.retryConnectionCount.get()
        val loadOlderBeforeCold = mirage.loadOlderCount.get()
        val pageFetchesBeforeCold = mirage.pageFetchCount.get()
        val tailFetchesBeforeCold = mirage.tailFetchCount.get()
        val tCold = System.nanoTime()
        compose.onNode(listRow("mirage", MIRAGE_WS, MIRAGE_THREAD), useUnmergedTree = true).performClick()
        var coldFirstHistoryMs = -1L
        var coldRetryDuringFirstHistory = -1
        var sawLoadingCold = false
        await {
            if (hasTextVisible("Loading conversation")) sawLoadingCold = true
            if (coldFirstHistoryMs < 0 && hasTextVisible("Earlier SLS territory brief")) {
                coldFirstHistoryMs = (System.nanoTime() - tCold) / 1_000_000
                coldRetryDuringFirstHistory = mirage.retryConnectionCount.get() - retryBeforeCold
            }
            hasDescVisible("24 tool calls")
        }
        val coldLiveToolsMs = (System.nanoTime() - tCold) / 1_000_000
        // Let any unsolicited follow-up effects (loadOlder, returningRefresh) land.
        Thread.sleep(100)
        shadowOf(Looper.getMainLooper()).idle()
        compose.waitForIdle()
        val coldRetryCount = mirage.retryConnectionCount.get() - retryBeforeCold
        val coldLoadOlderCount = mirage.loadOlderCount.get() - loadOlderBeforeCold
        val coldPageFetches = mirage.pageFetchCount.get() - pageFetchesBeforeCold
        val coldTailFetches = mirage.tailFetchCount.get() - tailFetchesBeforeCold

        // --- 2) Cold tap: Turn #1 running thread (0 committed messages, 24 running tool calls) ---
        var turn1SawEmpty = false
        val tTurn1 = System.nanoTime()
        compose.onNode(listRow("mirage", MIRAGE_WS, TURN1_THREAD), useUnmergedTree = true).performClick()
        await {
            if (hasTextVisible("No messages yet")) turn1SawEmpty = true
            hasDescVisible("24 tool calls") && hasTextVisible("Package Turn 1 territory PDFs")
        }
        val turn1LiveToolsMs = (System.nanoTime() - tTurn1) / 1_000_000
        compose.waitForIdle()

        // --- 3) Warm reopen: switch to Lightning, then tap BACK to mirage · SLS running thread ---
        compose.onNode(listRow("lightning", "ws_lightning", LIGHTNING_THREAD), useUnmergedTree = true).performClick()
        await { hasTextVisible("Lightning baseline reply") }
        compose.waitForIdle()

        val retryBeforeWarm = mirage.retryConnectionCount.get()
        val pageFetchesBeforeWarm = mirage.pageFetchCount.get()
        val tWarm = System.nanoTime()
        compose.onNode(listRow("mirage", MIRAGE_WS, MIRAGE_THREAD), useUnmergedTree = true).performClick()
        var warmFirstHistoryMs = -1L
        var warmRetryDuringFirstHistory = -1
        var warmSawLoading = false
        await {
            if (hasTextVisible("Loading conversation")) warmSawLoading = true
            if (warmFirstHistoryMs < 0 && hasTextVisible("Earlier SLS territory brief")) {
                warmFirstHistoryMs = (System.nanoTime() - tWarm) / 1_000_000
                warmRetryDuringFirstHistory = mirage.retryConnectionCount.get() - retryBeforeWarm
            }
            warmFirstHistoryMs >= 0 && mirage.pageFetchCount.get() > pageFetchesBeforeWarm
        }
        val warmRefreshMs = (System.nanoTime() - tWarm) / 1_000_000
        compose.waitForIdle()
        val warmRetryCount = mirage.retryConnectionCount.get() - retryBeforeWarm

        println(
            "RUNNING_THREAD_BENCHMARK " +
                "coldFirstHistoryMs=$coldFirstHistoryMs coldLiveToolsMs=$coldLiveToolsMs coldLoading=$sawLoadingCold " +
                "coldRetryDuringHistory=$coldRetryDuringFirstHistory coldRetryTotal=$coldRetryCount coldLoadOlder=$coldLoadOlderCount coldPages=$coldPageFetches coldTails=$coldTailFetches " +
                "turn1LiveToolsMs=$turn1LiveToolsMs turn1SawEmpty=$turn1SawEmpty " +
                "warmFirstHistoryMs=$warmFirstHistoryMs warmRefreshMs=$warmRefreshMs warmLoading=$warmSawLoading warmRetryDuringHistory=$warmRetryDuringFirstHistory warmRetryTotal=$warmRetryCount"
        )

        assertEquals("Opening a thread with 24 collapsed tool calls must not fire unsolicited loadOlder before scroll", 0, coldLoadOlderCount)
        assertFalse("Turn #1 running thread must not flash 'No messages yet.' while live tail is loading", turn1SawEmpty)
        assertFalse("Warm reopen must render cached history immediately without flashing loading spinner", warmSawLoading)
        assertEquals("Healthy returning host refresh must yield until initial thread history loads", 0, coldRetryDuringFirstHistory)
        assertEquals("Warm cross-host reopen must not race a background catalog refresh before cached history renders", 0, warmRetryDuringFirstHistory)
    }

    @Test fun benchmarkLightningLargeStreamingThreadVsMirageCrossHostWarmReopen() {
        launch()
        val lightning = cores["lightning"]!!
        val mirage = cores["mirage"]!!

        // Start on Mirage running thread so we first test cold cross-host open into Lightning's
        // large running streaming thread (40-msg / ~258 KB tail with 32 collapsed tool calls +
        // 24 live streaming tool calls + 243-thread Lightning catalog).
        compose.onNode(listRow("mirage", MIRAGE_WS, MIRAGE_THREAD), useUnmergedTree = true).performClick()
        await { hasTextVisible("Earlier SLS territory brief") && hasDescVisible("24 tool calls") }
        compose.waitForIdle()

        // --- 1) Cold cross-host open: Mirage running -> Lightning large running streaming thread ---
        val lRetryBeforeCold = lightning.retryConnectionCount.get()
        val lLoadOlderBeforeCold = lightning.loadOlderCount.get()
        val tLightningCold = System.nanoTime()
        compose.onNode(listRow("lightning", "ws_lightning", LIGHTNING_RUNNING_THREAD), useUnmergedTree = true).performClick()
        var lightningColdHistoryMs = -1L
        var lightningColdRetryDuringHistory = -1
        await {
            if (lightningColdHistoryMs < 0 && hasTextVisible("Checkpoint summary 7")) {
                lightningColdHistoryMs = (System.nanoTime() - tLightningCold) / 1_000_000
                lightningColdRetryDuringHistory = lightning.retryConnectionCount.get() - lRetryBeforeCold
            }
            hasTextVisible("Lightning live streaming progress")
        }
        val lightningColdLiveMs = (System.nanoTime() - tLightningCold) / 1_000_000
        Thread.sleep(100)
        shadowOf(Looper.getMainLooper()).idle()
        compose.waitForIdle()
        val lightningColdLoadOlder = lightning.loadOlderCount.get() - lLoadOlderBeforeCold

        // --- 2) Cross-host warm reopen: Lightning running -> Mirage running (warm) -> Lightning running (warm) ---
        val tMirageWarm = System.nanoTime()
        var mirageWarmLoading = false
        compose.onNode(listRow("mirage", MIRAGE_WS, MIRAGE_THREAD), useUnmergedTree = true).performClick()
        await {
            if (hasTextVisible("Loading conversation")) mirageWarmLoading = true
            hasTextVisible("Earlier SLS territory brief") && hasDescVisible("24 tool calls")
        }
        val mirageWarmMs = (System.nanoTime() - tMirageWarm) / 1_000_000
        compose.waitForIdle()

        val lPageBeforeWarm = lightning.pageFetchCount.get()
        val lRetryBeforeWarm = lightning.retryConnectionCount.get()
        val tLightningWarm = System.nanoTime()
        var lightningWarmLoading = false
        var lightningWarmFirstMs = -1L
        var lightningWarmRetryDuringFirst = -1
        compose.onNode(listRow("lightning", "ws_lightning", LIGHTNING_RUNNING_THREAD), useUnmergedTree = true).performClick()
        await {
            if (hasTextVisible("Loading conversation")) lightningWarmLoading = true
            if (lightningWarmFirstMs < 0 && hasTextVisible("Lightning live streaming progress")) {
                lightningWarmFirstMs = (System.nanoTime() - tLightningWarm) / 1_000_000
                lightningWarmRetryDuringFirst = lightning.retryConnectionCount.get() - lRetryBeforeWarm
            }
            lightningWarmFirstMs >= 0 && lightning.pageFetchCount.get() > lPageBeforeWarm
        }
        val lightningWarmRefreshMs = (System.nanoTime() - tLightningWarm) / 1_000_000
        compose.waitForIdle()

        println(
            "LIGHTNING_VS_MIRAGE_BENCHMARK " +
                "lightningColdHistoryMs=$lightningColdHistoryMs lightningColdLiveMs=$lightningColdLiveMs " +
                "lightningColdLoadOlder=$lightningColdLoadOlder lightningColdRetryDuringHistory=$lightningColdRetryDuringHistory " +
                "mirageWarmMs=$mirageWarmMs mirageWarmLoading=$mirageWarmLoading " +
                "lightningWarmFirstMs=$lightningWarmFirstMs lightningWarmRefreshMs=$lightningWarmRefreshMs " +
                "lightningWarmLoading=$lightningWarmLoading lightningWarmRetryDuringFirst=$lightningWarmRetryDuringFirst"
        )

        assertEquals("Lightning 32-collapsed-tool tail must not fire unsolicited loadOlder on open", 0, lightningColdLoadOlder)
        assertEquals("Lightning returning refresh must yield until initial history loads", 0, lightningColdRetryDuringHistory)
        assertFalse("Warm reopen to Mirage running thread must not flash loading spinner", mirageWarmLoading)
        assertFalse("Warm reopen to Lightning large running thread must not flash loading spinner", lightningWarmLoading)
        assertEquals("Warm reopen to Lightning must not race returningRefresh before cached history renders", 0, lightningWarmRetryDuringFirst)
    }

    private class BenchSignals : AppSignals {
        override val foreground = MutableStateFlow(true)
        override val network = MutableStateFlow(NetworkState(true, "wifi"))
    }

    private class DelayedStore(private val putDelayMs: Long) : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        override suspend fun get(key: String) = values[key]
        override suspend fun put(key: String, value: String) {
            if (putDelayMs > 0) Thread.sleep(putDelayMs)
            values[key] = value
        }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    private class RunningThreadCore(
        private val saved: SavedHost,
        private val rttMs: Long,
    ) : CoreBridge {
        @Volatile var freed = false
        @Volatile var synced = false
        val retryConnectionCount = AtomicInteger(0)
        val loadOlderCount = AtomicInteger(0)
        val pageFetchCount = AtomicInteger(0)
        val tailFetchCount = AtomicInteger(0)

        private var rev = 1L
        private val timerSeq = AtomicInteger(0)
        private val pendingTimers = ConcurrentHashMap<String, () -> List<Effect>>()
        private val historyLoaded = ConcurrentHashMap<String, Boolean>()
        private val tailPagesLoaded = ConcurrentHashMap<String, Int>()
        private val loadingPage = ConcurrentHashMap<String, Boolean>()
        private val operations = ConcurrentHashMap<String, Operation>()

        @Volatile private var row = HostView(
            saved.id, saved.label, null, "rt_${saved.id}", "inst_${saved.id}",
            "idle", Lifecycle.background, "paired", "empty",
            emptyList(), emptyList(), null, null, false, null,
        )

        private fun nextRev() = (++rev).toString()
        private fun timer(delayMs: Long, purpose: String, action: () -> List<Effect>): EffectSetTimer {
            val id = "t-${saved.id}-${timerSeq.incrementAndGet()}"
            pendingTimers[id] = action
            return EffectSetTimer(id, "1", id, delayMs, purpose)
        }

        override fun create(config: ByteArray): Long = 1L
        override fun free(host: Long) { freed = true }

        override fun handle(host: Long, event: ByteArray): ByteArray {
            val e = CoreJson.decodeFromString<Event>(event.decodeToString())
            val effects = mutableListOf<Effect>()
            when (e) {
                is EventStart, is EventForeground -> {
                    row = row.copy(lifecycle = Lifecycle.foreground)
                    if (!synced) {
                        row = row.copy(phase = "connecting", sync_state = "loading")
                        effects += EffectStateChanged("s-${nextRev()}", "1", rev.toString(), listOf("hosts", "home", "workspaces", "attention", COMPANION_SELECTOR))
                        effects += timer(20L, "init_sync") {
                            synced = true
                            row = row.copy(phase = "ready", sync_state = "ready", connection = "ready", connection_notice = false)
                            listOf(EffectStateChanged("s-${nextRev()}", "1", rev.toString(), listOf("hosts", "home", "workspaces", "attention", COMPANION_SELECTOR)))
                        }
                    }
                }
                is EventRetryConnection -> {
                    retryConnectionCount.incrementAndGet()
                    operations[e.intent_id] = Operation(e.intent_id, "pending", null)
                    effects += timer(400L, "sync_refresh") {
                        operations[e.intent_id] = Operation(e.intent_id, "succeeded", null)
                        listOf(EffectStateChanged("s-${nextRev()}", "1", rev.toString(), listOf("hosts", "home", "workspaces", "attention", "operations")))
                    }
                }
                is EventThreadLoadOlder -> {
                    loadOlderCount.incrementAndGet()
                    val th = e.thread_id
                    effects += timer(rttMs, "load_older") {
                        listOf(EffectStateChanged("s-${nextRev()}", "1", rev.toString(), listOf(chatSelector("thread", e.workspace_id, th))))
                    }
                }
                is EventFocus -> {
                    val ws = e.workspace_id
                    val th = e.thread_id
                    if (ws != null && th != null) {
                        val threadSel = chatSelector("thread", ws, th)
                        val compSel = chatSelector("composer", ws, th)
                        loadingPage[th] = true
                        operations[e.intent_id] = Operation(e.intent_id, "pending", null)
                        effects += EffectStateChanged("s-${nextRev()}", "1", rev.toString(), listOf(threadSel, compSel, "operations"))
                        // 1) chat.message.list (1 RTT)
                        effects += timer(rttMs, "page:$th") {
                            loadingPage[th] = false
                            historyLoaded[th] = true
                            pageFetchCount.incrementAndGet()
                            operations[e.intent_id] = Operation(e.intent_id, "succeeded", null)
                            listOf(EffectStateChanged("s-${nextRev()}", "1", rev.toString(), listOf(threadSel, compSel, "operations")))
                        }
                        // 2) For running threads on either host (Mirage or Lightning), chain 3 chat.turn.tail pages
                        // (8 tools/page = 24 tools total) with a 2x RTT first page mirroring a ~1 MiB event batch.
                        val isRunningThread = (saved.id == "mirage" && (th == MIRAGE_THREAD || th == TURN1_THREAD)) ||
                            (saved.id == "lightning" && th == LIGHTNING_RUNNING_THREAD)
                        if (isRunningThread && (tailPagesLoaded[th] ?: 0) < 3) {
                            fun scheduleTail(pageNum: Int): EffectSetTimer = timer(if (pageNum == 1) rttMs * 2 else rttMs, "tail:$th:$pageNum") {
                                tailFetchCount.incrementAndGet()
                                tailPagesLoaded[th] = pageNum
                                val out = mutableListOf<Effect>(
                                    EffectStateChanged("s-${nextRev()}", "1", rev.toString(), listOf(threadSel, compSel))
                                )
                                if (pageNum < 3) out += scheduleTail(pageNum + 1)
                                out
                            }
                            effects += scheduleTail((tailPagesLoaded[th] ?: 0) + 1)
                        }
                    }
                }
                is EventTimerFired -> {
                    pendingTimers.remove(e.timer_id)?.invoke()?.let(effects::addAll)
                }
                else -> {}
            }
            return CoreJson.encodeToString(EffectBatch(1, rev.toString(), effects)).encodeToByteArray()
        }

        private fun workspacesView(): WorkspacesView {
            val items = if (!synced) emptyList() else if (saved.id == "lightning") {
                listOf(
                    Workspace(
                        workspace_id = "ws_lightning",
                        label = "verde_workspace",
                        path = "/home/volt/verde",
                        open = true,
                        panes = emptyList(),
                        threads = listOf(
                            ThreadSummary("ws_lightning", LIGHTNING_RUNNING_THREAD, LIGHTNING_RUNNING_TITLE, "antigravity", "gemini-2.5-pro", "/home/volt/verde", true, false, NOW - 500, "running", "Today"),
                            ThreadSummary("ws_lightning", LIGHTNING_THREAD, LIGHTNING_TITLE, "codex", "gpt-5", "/home/volt/verde", true, false, NOW - 5_000, "idle", "Today"),
                        ) + (1..241).map { idx ->
                            ThreadSummary("ws_lightning", "th_l_hist_$idx", "Lightning archived task $idx", "codex", "gpt-5", "/home/volt/verde", true, false, NOW - (idx + 10) * 60_000L, "idle", "Older")
                        },
                    ),
                )
            } else {
                listOf(
                    Workspace(
                        workspace_id = MIRAGE_WS,
                        label = "SLS",
                        path = "/srv/mirage/SLS",
                        open = true,
                        panes = emptyList(),
                        threads = listOf(
                            ThreadSummary(MIRAGE_WS, MIRAGE_THREAD, MIRAGE_TITLE, "claude", "claude-opus-4-6", "/srv/mirage/SLS", true, false, NOW - 1_000, "running", "Today"),
                            ThreadSummary(MIRAGE_WS, TURN1_THREAD, TURN1_TITLE, "claude", "claude-opus-4-6", "/srv/mirage/SLS", true, false, NOW - 2_000, "running", "Today"),
                        ),
                    ),
                )
            }
            return WorkspacesView(
                items = items,
                loading = row.sync_state == "loading",
                stale = false,
                error = null,
                history = HistoryView("", emptyList(), null, false, null),
            )
        }

        private fun buildToolRows(prefix: String, count: Int): List<ChatRow> = (1..count).map { idx ->
            ChatRow(
                id = "$prefix-tool-$idx",
                role = "system",
                author = "Bash",
                kind = "tool",
                body = "Tool:\nbash\n\nOutput:\nPackaged territory $idx PDF pages",
                delivery = "streaming",
                tool = ChatTool(
                    id = "$prefix-call-$idx",
                    kind = "execute",
                    status = if (idx == count && count == 24) "in_progress" else "completed",
                    title = "Package territory $idx PDF",
                    summary = "python3 package_pdfs.py --territory t$idx",
                    input = "{\"cmd\":\"python3 package_pdfs.py --territory t$idx\"}",
                    output = "Packaged territory $idx PDF pages",
                ),
            )
        }

        private fun threadViewFor(ws: String, th: String): ThreadQuery {
            val base = CoreJson.decodeFromString<ThreadQuery>(BASE_THREAD)
            val data = base.data!!
            val isRunning = (saved.id == "mirage" && (th == MIRAGE_THREAD || th == TURN1_THREAD)) ||
                (saved.id == "lightning" && th == LIGHTNING_RUNNING_THREAD)
            val rows = mutableListOf<ChatRow>()
            if (historyLoaded[th] == true) {
                if (th == LIGHTNING_THREAD) {
                    rows += ChatRow(id = "l-1", kind = "message", role = "user", author = "You", body = "Check Lightning status", delivery = "sent", message_id = "m-l1")
                    rows += ChatRow(id = "l-2", kind = "message", role = "assistant", author = "Codex", body = "Lightning baseline reply", delivery = "sent", message_id = "m-l2")
                } else if (th == LIGHTNING_RUNNING_THREAD) {
                    // Mirror our real Lightning thread 252 last-40 page: 32 tool calls + 7 assistant + 1 user (~258 KB).
                    rows += ChatRow(id = "lr-u1", kind = "message", role = "user", author = "You", body = "Lightning 258KB tail anchor", delivery = "committed", message_id = "m-lr-u1")
                    val filler = "Diagnostic output line for Lightning thread 252 verification.\n".repeat(115) // ~6.9 KB
                    for (idx in 1..32) {
                        rows += ChatRow(
                            id = "lr-hist-tool-$idx",
                            kind = "tool",
                            role = "system",
                            author = "Run command",
                            body = "Tool:\nrun_command\n\nOutput:\n$filler",
                            delivery = "committed",
                            message_id = "m-lr-t$idx",
                            tool = ChatTool("hist-call-$idx", "execute", "completed", title = "Inspect step $idx", output = filler),
                        )
                    }
                    for (idx in 1..7) {
                        rows += ChatRow(id = "lr-a$idx", kind = "message", role = "assistant", author = "Antigravity", body = "Checkpoint summary $idx: verified latency and transport behavior.", delivery = "committed", message_id = "m-lr-a$idx")
                    }
                } else if (th == MIRAGE_THREAD) {
                    rows += ChatRow(id = "m-h1", kind = "message", role = "user", author = "You", body = "Earlier SLS territory brief", delivery = "sent", message_id = "m-h1")
                    rows += ChatRow(id = "m-h2", kind = "message", role = "assistant", author = "Claude", body = "Ready to package Fall 2026 BI PDFs.", delivery = "sent", message_id = "m-h2")
                }
                // TURN1_THREAD intentionally has 0 committed history rows in chat.message.list!
            }
            val loadedTailPages = tailPagesLoaded[th] ?: 0
            if (isRunning && loadedTailPages > 0) {
                rows += ChatRow(
                    id = "$th-user",
                    kind = "message",
                    role = "user",
                    author = "You",
                    body = when (th) {
                        TURN1_THREAD -> "Package Turn 1 territory PDFs"
                        LIGHTNING_RUNNING_THREAD -> LIGHTNING_RUNNING_TITLE
                        else -> MIRAGE_TITLE
                    },
                    delivery = "streaming",
                )
                rows += buildToolRows(th, loadedTailPages * 8)
                if (th == LIGHTNING_RUNNING_THREAD && loadedTailPages >= 3) {
                    rows += ChatRow(
                        id = "$th-assistant-live",
                        kind = "message",
                        role = "assistant",
                        author = "Antigravity",
                        body = "Lightning live streaming progress after 24 tool calls.",
                        delivery = "streaming",
                    )
                }
            }
            val title = when (th) {
                LIGHTNING_THREAD -> LIGHTNING_TITLE
                LIGHTNING_RUNNING_THREAD -> LIGHTNING_RUNNING_TITLE
                MIRAGE_THREAD -> MIRAGE_TITLE
                else -> TURN1_TITLE
            }
            val hasOlder = (th == MIRAGE_THREAD || th == LIGHTNING_RUNNING_THREAD) && historyLoaded[th] == true
            return base.copy(
                revision = rev.toString(),
                data = data.copy(
                    thread = data.thread.copy(
                        workspace_id = ws,
                        thread_id = th,
                        title = title,
                        status = if (isRunning) "running" else "idle",
                        provider = if (saved.id == "mirage") "claude" else if (th == LIGHTNING_RUNNING_THREAD) "antigravity" else "codex",
                    ),
                    rows = rows,
                    page = data.page.copy(
                        has_older = hasOlder,
                        cursor = if (hasOlder) "cur-older-1" else null,
                        loading = loadingPage[th] == true,
                    ),
                    turn = if (isRunning) ChatTurn(turn_id = "turn-$th", status = "running", after_seq = "0", stop_pending = false, started_at_ms = NOW - 30_000L, elapsed_ms = 30_000L) else null,
                    approval = null,
                    error = null,
                ),
            )
        }

        override fun query(host: Long, selector: String): ByteArray {
            val r = rev.toString()
            return when {
                selector == "hosts" -> CoreJson.encodeToString(HostsQuery(1, r, HostsView(listOf(row), emptyList()), null))
                selector == "home" -> CoreJson.encodeToString(HomeQuery(1, r, HomeView(emptyList(), row.sync_state == "loading", false, emptyList(), null), null))
                selector == "workspaces" -> CoreJson.encodeToString(WorkspacesQuery(1, r, workspacesView(), null))
                selector == "attention" -> {
                    val view = if (!synced) AttentionView(emptyList(), 0, true)
                    else if (saved.id == "lightning") AttentionView(
                        items = emptyList(),
                        count = 0,
                        loading = false,
                        running = listOf(AttentionChat("ws_lightning", LIGHTNING_RUNNING_THREAD, LIGHTNING_RUNNING_TITLE, "", AttentionChatState.running, "running", NOW - 500)),
                        running_count = 1,
                        recent = listOf(AttentionChat("ws_lightning", LIGHTNING_THREAD, LIGHTNING_TITLE, "", AttentionChatState.idle, "idle", NOW - 5_000)),
                    ) else AttentionView(
                        items = emptyList(),
                        count = 0,
                        loading = false,
                        running = listOf(
                            AttentionChat(MIRAGE_WS, MIRAGE_THREAD, MIRAGE_TITLE, "", AttentionChatState.running, "running", NOW - 1_000),
                            AttentionChat(MIRAGE_WS, TURN1_THREAD, TURN1_TITLE, "", AttentionChatState.running, "running", NOW - 2_000),
                        ),
                        running_count = 2,
                    )
                    CoreJson.encodeToString(AttentionQuery(1, r, view, null))
                }
                selector == "operations" -> CoreJson.encodeToString(OperationsQuery(1, r, OperationsView(operations.values.toList()), null))
                selector == COMPANION_SELECTOR -> CoreJson.encodeToString(CompanionQuery(1, r, CompanionView(loaded = synced, supported = false, crew = CompanionCrew()), null))
                selector.startsWith("thread:") || selector.startsWith("thread_live:") -> {
                    val live = selector.startsWith("thread_live:")
                    val (ws, th) = decodeIdentity(selector)
                    val encoded = CoreJson.encodeToString(threadViewFor(ws, th))
                    if (!live) encoded
                    else encoded.replaceFirst("\"rows\":", "\"live_from\":0,\"prefix_digest\":\"0000000000000000\",\"rows\":")
                }
                selector.startsWith("composer:") -> BASE_COMPOSER
                else -> """{"api_version":1,"revision":"$r","data":null,"error":null}"""
            }.encodeToByteArray()
        }

        private fun decodeIdentity(selector: String): Pair<String, String> {
            val suffix = selector.substringAfter(':')
            val raw = java.net.URLDecoder.decode(suffix, "UTF-8")
            val arr = CoreJson.decodeFromString<List<String>>(raw)
            return arr[0] to arr[1]
        }
    }

    companion object {
        private const val NOW = 1_796_777_160_000L
        private const val LIGHTNING_THREAD = "th_lightning_1"
        private const val LIGHTNING_TITLE = "Lightning verification thread"
        private const val LIGHTNING_RUNNING_THREAD = "th_lightning_streaming"
        private const val LIGHTNING_RUNNING_TITLE = "Fix slow companion switching and delayed first replies"
        private const val MIRAGE_WS = "ws_sls"
        private const val MIRAGE_THREAD = "th_mirage_bi_pdfs"
        private const val MIRAGE_TITLE = "Package Mirage Fall 2026 BI PDFs by territory (visible pages only)"
        private const val TURN1_THREAD = "th_mirage_turn1"
        private const val TURN1_TITLE = "Mirage Turn 1 BI PDFs"
        private fun fixture(name: String) = RunningThreadOpenBenchmarkTest::class.java.getResource("/fixtures/d06/$name.json")!!.readText()
        private val BASE_THREAD: String = fixture("thread-rich")
        private val BASE_COMPOSER: String = fixture("composer-idle")
    }
}
