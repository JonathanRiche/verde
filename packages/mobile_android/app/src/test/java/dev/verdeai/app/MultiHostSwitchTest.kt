package dev.verdeai.app

import android.os.Looper
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import dev.verdeai.core.*
import kotlinx.coroutines.*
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
 * Isolated two-host ("Lightning" / "SLS") switching tests and latency measurements covering
 * warm/cold caches, rapid A-B-A switches, backoff/errored hosts (manual refresh vs automatic),
 * slow/offline/reconnect transitions, empty hosts, oversized caches, and cross-host isolation.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w750dp-h900dp")
class MultiHostSwitchTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private lateinit var hosts: HostsModel
    private lateinit var browse: BrowseModel
    private val store = DelayedStore()
    private val cacheStore = DelayedStore()
    private val cache = ViewCache(cacheStore)
    private val signals = FakeSignals()
    private val cores = ConcurrentHashMap<String, TwoHostCore>()
    private val createCounts = ConcurrentHashMap<String, Int>()

    private fun await(timeoutMs: Long = 5_000, condition: () -> Boolean) = compose.waitUntil(timeoutMs) {
        shadowOf(Looper.getMainLooper()).idle()
        condition()
    }

    private fun awaitFalseFor(durationMs: Long, condition: () -> Boolean): Boolean {
        val deadline = System.nanoTime() + durationMs * 1_000_000L
        while (System.nanoTime() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            if (condition()) return false
            Thread.sleep(10)
        }
        shadowOf(Looper.getMainLooper()).idle()
        return !condition()
    }

    /**
     * Runs [block] off the main thread and waits with the looper running. Once the shell is shown,
     * its cache loads and BrowseModel's saves resume on Main (holding ViewCache's lock), so a
     * `runBlocking` on the test's main thread could deadlock.
     */
    private fun <T> offMain(timeoutMs: Long = 10_000, block: suspend () -> T): T {
        val result = java.util.concurrent.atomic.AtomicReference<Result<T>?>(null)
        CoroutineScope(Dispatchers.IO).launch { result.set(runCatching { block() }) }
        await(timeoutMs) { result.get() != null } // fails fast (ComposeTimeoutException) instead of hanging the suite
        return result.get()!!.getOrThrow()
    }

    /** A bounded `runBlocking` for work that never needs the main looper (before the shell is shown). */
    private fun <T> runBlocking(timeout: Long, block: suspend CoroutineScope.() -> T): T =
        kotlinx.coroutines.runBlocking { withTimeout(timeout) { block() } }

    private fun pushCoreState(hostId: String) = offMain {
        hosts.core(hostId)?.send { n, w -> EventForeground(now_ms = n, wall_time_ms = w) }
    }

    private fun launch(
        initialActive: String = "lightning",
        configure: (TwoHostCore) -> Unit = {},
    ) {
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(
            HostCatalog(listOf(SavedHost("lightning", "Lightning"), SavedHost("sls", "SLS")), initialActive)
        )
        compose.runOnUiThread {
            val provider = ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = when (modelClass) {
                    HostsModel::class.java -> HostsModel(store, signals, cache) { saved ->
                        val fake = TwoHostCore(saved).also {
                            configure(it)
                            cores[saved.id] = it
                            createCounts[saved.id] = (createCounts[saved.id] ?: 0) + 1
                        }
                        CoreHost.create(
                            dev.verdeai.core.Config(1, saved.id, saved.label, null, null, 1, "", 0uL),
                            EffectExecutor(store, saved.id),
                            fake,
                        )
                    }
                    else -> BrowseModel(hosts, cache, signals, wallClock = { NOW }, saveIntervalMs = 50)
                } as T
            })
            hosts = provider[HostsModel::class.java]
            browse = provider[BrowseModel::class.java]
        }
        // The shipping shell: at 750dp the merged all-devices list sits in the sidebar.
        compose.setContent { VerdeApp(hosts, browse, UiClock(now = { NOW }, ticking = false), cache = cache) }
    }

    /** Merged-list rows that belong to [host] (`list-row-<host>/<ws>/<thread>`). */
    private fun rowsOn(host: String) = SemanticsMatcher("list rows of $host") { node ->
        node.config.getOrNull(SemanticsProperties.TestTag)?.startsWith("list-row-$host/") == true
    }
    private fun listRow(host: String, title: String) = rowsOn(host) and hasContentDescription(title, substring = true)
    private fun expandDone() {
        await { exists(hasTestTag("done-toggle")) }
        compose.onNodeWithTag("done-toggle").performClick()
    }

    private fun count(matcher: SemanticsMatcher) = compose.onAllNodes(matcher, useUnmergedTree = true).fetchSemanticsNodes().size
    private fun exists(matcher: SemanticsMatcher) = count(matcher) > 0

    /** Each host's chats only ever show under that host's rows. */
    private fun assertNoCrossHostRows() {
        assertEquals(0, count(rowsOn("sls") and hasContentDescription("Lightning Chat", substring = true)))
        assertEquals(0, count(rowsOn("lightning") and hasContentDescription("SLS Chat", substring = true)))
    }

    @After fun cleanup() {
        compose.runOnUiThread { models.clear() }
        if (::hosts.isInitialized) await { cores.values.all { it.freed } }
    }

    @Test fun measureMultiHostSwitchingAfterFix() {
        // Same apples-to-apples scenario as the baseline measurement.
        cacheStore.putDelayMs = 80
        cacheStore.getDelayMs = 120
        launch { core ->
            core.syncDelayMs = 20
            core.refreshDelayMs = 180
            core.setDataset(hostDataset(core.saved.id, version = 1))
        }
        await { browse.state.value.hostId == "lightning" && browse.state.value.hasSynced && cores["sls"]?.synced == true }
        await { runBlocking { withTimeout(BLOCK_TIMEOUT_MS) { cache.load("lightning") } } != null }

        offMain {
            val slsV1 = hostDataset("sls", version = 1)
            cache.save("sls", CachedViews(saved_at_ms = NOW - 60_000, home = slsV1.home, workspaces = slsV1.workspaces))
        }
        cores["sls"]!!.setDataset(hostDataset("sls", version = 2))

        val statesToSls = CopyOnWriteArrayList<BrowseState>()
        val recorder = CoroutineScope(Dispatchers.Main.immediate).launch {
            browse.state.collect { statesToSls.add(it) }
        }
        val tSwitchStart = System.nanoTime()
        compose.runOnUiThread { hosts.select("sls") }
        await { browse.state.value.hostId == "sls" && visibleChatTitles(browse.state.value).any { it.contains("SLS") } }
        val tWarmVisibleMs = (System.nanoTime() - tSwitchStart) / 1_000_000
        val sawBlankFlash = statesToSls.any { it.hostId == "sls" && !hasContent(it) }
        await { browse.state.value.hostId == "sls" && visibleChatTitles(browse.state.value).any { it.contains("v2") } }
        val tAutoV2Ms = (System.nanoTime() - tSwitchStart) / 1_000_000
        recorder.cancel()

        // Errored destination host: automatic switch recovers without manual refresh.
        val sls = cores["sls"]!!
        compose.runOnUiThread { hosts.select("lightning") }
        await { browse.state.value.hostId == "lightning" }
        sls.forceSyncError(LocalError(domain = "rpc", code = "catalog_changed", message = "Changed", retryable = true))
        pushCoreState("sls")
        sls.setDataset(hostDataset("sls", version = 3))

        val tAutoErrStart = System.nanoTime()
        compose.runOnUiThread { hosts.select("sls") }
        await { browse.state.value.hostId == "sls" && visibleChatTitles(browse.state.value).any { it.contains("v3") } }
        val tAutoErrMs = (System.nanoTime() - tAutoErrStart) / 1_000_000

        // Manual refresh latency for comparison.
        sls.setDataset(hostDataset("sls", version = 4))
        val tManualStart = System.nanoTime()
        compose.runOnUiThread { browse.refresh() }
        await { visibleChatTitles(browse.state.value).any { it.contains("v4") } }
        val tManualMs = (System.nanoTime() - tManualStart) / 1_000_000

        // Reconnect backoff destination host: automatic switch wakes immediately (skips 2000ms backoff).
        compose.runOnUiThread { hosts.select("lightning") }
        await { browse.state.value.hostId == "lightning" }
        sls.enterBackoff(backoffMs = 2_000, nextDataset = hostDataset("sls", version = 5))
        pushCoreState("sls")
        val tBackoffStart = System.nanoTime()
        compose.runOnUiThread { hosts.select("sls") }
        await { browse.state.value.hostId == "sls" && visibleChatTitles(browse.state.value).any { it.contains("v5") } }
        val tBackoffMs = (System.nanoTime() - tBackoffStart) / 1_000_000

        // Rapid A -> B -> A with 80ms catalog store latency.
        compose.runOnUiThread { hosts.select("lightning") }
        await { browse.state.value.hostId == "lightning" && !hosts.state.value.busy }
        store.putDelayMs = 80
        compose.runOnUiThread {
            hosts.select("sls")
            hosts.select("lightning")
        }
        await { !hosts.state.value.busy }
        val rapidFinalHost = hosts.state.value.active
        store.putDelayMs = 0

        val bigSaved = offMain { saveOversizedHost("oversized-host") }

        println(
            "METRIC_SUMMARY_AFTER " +
                "warmVisibleMs=$tWarmVisibleMs " +
                "sawBlankFlash=$sawBlankFlash " +
                "autoV2Ms=$tAutoV2Ms " +
                "autoErrMs=$tAutoErrMs " +
                "manualErrMs=$tManualMs " +
                "backoffAutoMs=$tBackoffMs " +
                "rapidFinalHost=$rapidFinalHost " +
                "oversizedCacheSaved=$bigSaved"
        )

        assertFalse("Returning host must not flash blank", sawBlankFlash)
        assertTrue("Warm switch should render promptly without waiting on slow disk cache ($tWarmVisibleMs ms)", tWarmVisibleMs < 100)
        assertTrue("Auto recovery from sync error should complete promptly ($tAutoErrMs ms)", tAutoErrMs < 1_000)
        assertTrue("Auto recovery from backoff should skip the 2000ms timer ($tBackoffMs ms)", tBackoffMs < 1_000)
        assertEquals("lightning", rapidFinalHost)
        assertTrue("Oversized host should compact into ViewCache", bigSaved)
    }

    @Test fun returningHostShowsCachedChatsAndHomeRecentWhileRefreshingAutomatically() {
        val slsCached = hostDataset("sls", version = 1)
        runBlocking(timeout = BLOCK_TIMEOUT_MS) {
            cache.save("sls", CachedViews(saved_at_ms = NOW - 120_000, home = slsCached.home, workspaces = slsCached.workspaces))
        }
        launch { core ->
            core.syncDelayMs = if (core.saved.id == "lightning") 10 else 600
            core.refreshDelayMs = 150
            core.setDataset(hostDataset(core.saved.id, version = if (core.saved.id == "sls") 2 else 1))
        }
        await { browse.state.value.hostId == "lightning" && browse.state.value.hasSynced }

        compose.runOnUiThread { hosts.select("sls") }
        // Cached SLS chat appears before live v2 finishes, and Home Recent isn't wiped by empty AttentionView.
        await { browse.state.value.hostId == "sls" && visibleChatTitles(browse.state.value) == listOf("SLS Chat v1") }
        assertNull("Cached view must not publish an empty unsynced attention overlay", browse.state.value.attention)
        expandDone()
        // The merged list shows SLS's cached row under SLS (Lightning's rows stay alongside, as designed).
        await { exists(listRow("sls", "SLS Chat v1")) }
        assertNoCrossHostRows()

        // Live sync completes automatically and updates to v2 without manual refresh.
        await { browse.state.value.hostId == "sls" && visibleChatTitles(browse.state.value) == listOf("SLS Chat v2") }
        assertTrue(browse.state.value.hasSynced)
        assertNull(browse.state.value.savedAtMs)
        await { exists(listRow("sls", "SLS Chat v2")) }
        assertEquals(0, count(listRow("sls", "SLS Chat v1")))
        assertNoCrossHostRows()
    }

    @Test fun firstVisitShowsLoadingAndFetchesAutomaticallyWithoutLeakingPreviousHost() {
        launch { core ->
            core.syncDelayMs = if (core.saved.id == "lightning") 10 else 400
            core.refreshDelayMs = 100
            core.setDataset(hostDataset(core.saved.id, version = 1))
        }
        await { browse.state.value.hostId == "lightning" && browse.state.value.hasSynced }
        expandDone()
        await { exists(listRow("lightning", "Lightning Chat v1")) }

        val observedOnSls = CopyOnWriteArrayList<BrowseState>()
        val recorder = CoroutineScope(Dispatchers.Main.immediate).launch {
            browse.state.collect { if (it.hostId == "sls") observedOnSls.add(it) }
        }
        compose.runOnUiThread { hosts.select("sls") }
        await { browse.state.value.hostId == "sls" }
        compose.waitForIdle()
        // First visit with a cold cache: until SLS has data its device line says so (never a list-wide
        // spinner), and no SLS row ever carries Lightning's chats.
        if (cores["sls"]?.synced != true && !exists(rowsOn("sls"))) assertTrue(exists(hasTestTag(deviceLineTag("sls"))))
        assertNoCrossHostRows()

        // Fetches automatically without manual refresh.
        await { browse.state.value.hostId == "sls" && visibleChatTitles(browse.state.value) == listOf("SLS Chat v1") }
        recorder.cancel()
        await { exists(listRow("sls", "SLS Chat v1")) }
        assertNoCrossHostRows()
        assertTrue(
            "Lightning chats must never appear in SLS BrowseState",
            observedOnSls.none { st -> visibleChatTitles(st).any { it.contains("Lightning") } },
        )
    }

    @Test fun rapidABASwitchBlocksDelayedResponseFromLeakingAcrossHosts() {
        launch { core ->
            core.syncDelayMs = if (core.saved.id == "lightning") 10 else 250
            core.refreshDelayMs = if (core.saved.id == "lightning") 40 else 250
            core.setDataset(hostDataset(core.saved.id, version = 1))
        }
        await { browse.state.value.hostId == "lightning" && browse.state.value.hasSynced }

        store.putDelayMs = 60
        compose.runOnUiThread {
            hosts.select("sls")
            hosts.select("lightning")
        }
        await { !hosts.state.value.busy && browse.state.value.hostId == "lightning" }
        store.putDelayMs = 0

        // Wait past SLS's delayed sync completion (250ms) and assert SLS never leaks into Lightning.
        assertTrue(
            "Delayed SLS response must not leak into Lightning",
            awaitFalseFor(400) {
                browse.state.value.hostId != "lightning" ||
                    visibleChatTitles(browse.state.value).any { it.contains("SLS") }
            },
        )
        assertEquals("lightning", hosts.state.value.active)
        assertEquals(listOf("Lightning Chat v1"), visibleChatTitles(browse.state.value))
    }

    @Test fun offlineAndEmptyStatesRemainAccurateAcrossSwitches() {
        val slsCached = hostDataset("sls", version = 1)
        runBlocking(timeout = BLOCK_TIMEOUT_MS) {
            cache.save("sls", CachedViews(saved_at_ms = NOW - 180_000, home = slsCached.home, workspaces = slsCached.workspaces))
        }
        launch { core ->
            core.syncDelayMs = 10
            core.refreshDelayMs = 50
            if (core.saved.id == "lightning") core.setDataset(hostDataset("lightning", version = 1, empty = true))
            else core.setDataset(hostDataset("sls", version = 2))
        }
        // Connected empty host (0 workspaces) renders accurate empty state rather than infinite spinner.
        await { browse.state.value.hostId == "lightning" && browse.state.value.hasSynced }
        expandDone()
        // In the merged list an empty, synced host adds no rows and no loading line.
        await { exists(listRow("sls", "SLS Chat")) }
        assertFalse(exists(rowsOn("lightning")))
        assertFalse(exists(hasTestTag(deviceLineTag("lightning"))))

        // Go offline: returning host with cache shows its cached chats + offline banner.
        signals.network.value = NetworkState(false, "")
        await { !browse.state.value.networkAvailable }
        compose.runOnUiThread { hosts.select("sls") }
        await { browse.state.value.hostId == "sls" && hasContent(browse.state.value) }
        compose.waitForIdle()
        val offlineBanner = browseBanner(browse.state.value, NOW)
        assertNotNull(offlineBanner)
        assertTrue(offlineBanner!!.text.contains("offline", ignoreCase = true))
    }

    @Test fun offlineColdFirstVisitShowsOfflineEmptyStateAndRecoversOnReconnect() {
        signals.network.value = NetworkState(false, "")
        launch { core ->
            core.syncDelayMs = 20
            core.refreshDelayMs = 40
            core.setDataset(hostDataset(core.saved.id, version = 1))
        }
        await { browse.state.value.hostId == "lightning" && !browse.state.value.networkAvailable }
        compose.runOnUiThread { hosts.select("sls") }
        await { browse.state.value.hostId == "sls" && browse.state.value.host?.connection == "offline" }
        compose.waitForIdle()
        assertFalse("Offline cold host must not spin", showSpinner(browse.state.value))
        assertFalse(hasContent(browse.state.value))
        await { exists(hasTestTag(deviceLineTag("sls")) and hasAnyDescendant(hasText("SLS offline", substring = true))) }
        assertFalse(exists(rowsOn("sls")))

        // Network returns: cold SLS reconnects and fetches automatically without manual refresh.
        signals.network.value = NetworkState(true, "net-2")
        await { browse.state.value.hostId == "sls" && visibleChatTitles(browse.state.value) == listOf("SLS Chat v1") }
    }

    @Test fun listSearchSpansDevicesAndSurvivesAHostSwitch() {
        launch { core ->
            core.syncDelayMs = 10
            core.refreshDelayMs = 40
            core.setDataset(hostDataset(core.saved.id, version = 1))
        }
        await { browse.state.value.hostId == "lightning" && browse.state.value.hasSynced && cores["sls"]?.synced == true }
        expandDone()
        await { exists(listRow("lightning", "Lightning Chat v1")) && exists(listRow("sls", "SLS Chat v1")) }

        // One search over every device's chats.
        compose.onNodeWithContentDescription("Search chats").performClick()
        compose.onNodeWithTag("list-search").performTextInput("SLS Chat")
        await { !exists(rowsOn("lightning")) }
        assertTrue(exists(listRow("sls", "SLS Chat v1")))

        // Switching the active host doesn't reset or leak the list: same search, same rows.
        compose.runOnUiThread { hosts.select("sls") }
        await { browse.state.value.hostId == "sls" && browse.state.value.hasSynced }
        compose.waitForIdle()
        assertTrue(exists(listRow("sls", "SLS Chat v1")))
        assertFalse(exists(rowsOn("lightning")))
        assertNoCrossHostRows()
    }

    @Test fun transientConnectionFailureRecoversOnHostSwitchAndForegroundWithoutForceClose() {
        launch { core ->
            core.syncDelayMs = 15
            core.refreshDelayMs = 40
            core.setDataset(hostDataset(core.saved.id, version = 1))
        }
        await { browse.state.value.hostId == "lightning" && browse.state.value.hasSynced && cores["sls"]?.synced == true }

        // Confirm initial SLS access works.
        compose.runOnUiThread { hosts.select("sls") }
        await { browse.state.value.hostId == "sls" && visibleChatTitles(browse.state.value) == listOf("SLS Chat v1") }

        // 1) Switch to Lightning while SLS suffers a transient connection failure ("Connection failed").
        compose.runOnUiThread { hosts.select("lightning") }
        await { browse.state.value.hostId == "lightning" }
        val sls = cores["sls"]!!
        sls.enterFailed(
            error = LocalError(domain = "auth", code = "tls_rejected", message = "Connection failed", retryable = false),
            nextDataset = hostDataset("sls", version = 2),
        )
        pushCoreState("sls")

        // Switching back to SLS while the app stays open recovers automatically and loads SLS chats.
        compose.runOnUiThread { hosts.select("sls") }
        await { browse.state.value.hostId == "sls" && visibleChatTitles(browse.state.value) == listOf("SLS Chat v2") }
        // Wait for ready (not a sample): auto-wake may send one redundant retry off a mid-recovery snapshot.
        await { browse.state.value.host?.connection == "ready" }
        assertNull(browse.state.value.host?.error)
        expandDone()
        await { exists(listRow("sls", "SLS Chat v2")) }
        assertNoCrossHostRows()

        // 2) While already viewing SLS, a transient failure surfaces "Connection failed",
        //    and background -> foreground recovers automatically without force-closing the app.
        sls.enterFailed(
            error = LocalError(domain = "auth", code = "cancelled", message = "Connection failed", retryable = false),
            nextDataset = hostDataset("sls", version = 3),
        )
        pushCoreState("sls")
        await { browse.state.value.hostId == "sls" && browse.state.value.host?.connection == "failed" }
        val failedBanner = browseBanner(browse.state.value, NOW)
        assertNotNull(failedBanner)
        assertEquals(BannerAction.Retry, failedBanner!!.action)
        assertTrue(failedBanner.text.contains("Can't reach SLS", ignoreCase = true))

        signals.foreground.value = false
        await { browse.state.value.host?.lifecycle == Lifecycle.background }
        signals.foreground.value = true
        await { browse.state.value.hostId == "sls" && visibleChatTitles(browse.state.value) == listOf("SLS Chat v3") }
        // Wait for ready (not a sample): auto-wake may send one redundant retry off a mid-recovery snapshot.
        await { browse.state.value.host?.connection == "ready" }
        assertNull(browse.state.value.host?.error)
    }

    @Test fun genuineOfflineAndUnreachableRemainAccurateAndTerminalAuthStaysBlocked() {
        launch { core ->
            core.syncDelayMs = 15
            core.refreshDelayMs = 40
            core.setDataset(hostDataset(core.saved.id, version = 1))
        }
        await { browse.state.value.hostId == "lightning" && browse.state.value.hasSynced && cores["sls"]?.synced == true }

        // 1) Genuinely unreachable host stays failed (never falsely ready), then recovers once reachable.
        val sls = cores["sls"]!!
        sls.enterFailed(
            error = LocalError(domain = "auth", code = "tls_rejected", message = "Connection failed", retryable = false),
            nextDataset = hostDataset("sls", version = 2),
            unreachable = true,
        )
        pushCoreState("sls")
        compose.runOnUiThread { hosts.select("sls") }
        await { browse.state.value.hostId == "sls" && sls.events.any { it is EventRetryConnection } }
        await { browse.state.value.host?.connection == "failed" && browse.state.value.host?.phase == "failed" }
        val unreachableBanner = browseBanner(browse.state.value, NOW)
        assertNotNull(unreachableBanner)
        assertEquals(BannerAction.Retry, unreachableBanner!!.action)
        assertTrue(unreachableBanner.text.contains("Can't reach SLS", ignoreCase = true))

        // Host becomes reachable again -> foreground recovery loads fresh SLS chats.
        sls.unreachable = false
        signals.foreground.value = false
        await { browse.state.value.host?.lifecycle == Lifecycle.background }
        signals.foreground.value = true
        await { browse.state.value.hostId == "sls" && visibleChatTitles(browse.state.value) == listOf("SLS Chat v2") }
        // Recovered to ready. BrowseModel's auto-wake may still send one redundant retry_connection off
        // a snapshot taken mid-recovery (briefly "resuming"), so wait for ready rather than sample it.
        await { browse.state.value.host?.connection == "ready" }
        assertEquals(listOf("SLS Chat v2"), visibleChatTitles(browse.state.value))

        // 2) Genuine device offline reports offline accurately until connectivity returns.
        signals.network.value = NetworkState(false, "")
        await { !browse.state.value.networkAvailable && browse.state.value.host?.connection == "offline" }
        assertTrue(browseBanner(browse.state.value, NOW)?.text?.contains("offline", ignoreCase = true) == true)
        signals.network.value = NetworkState(true, "net-2")
        await { browse.state.value.networkAvailable && browse.state.value.host?.connection == "ready" }

        // 3) Terminal repair_required must NOT auto-retry on host switch or foreground resume.
        compose.runOnUiThread { hosts.select("lightning") }
        await { browse.state.value.hostId == "lightning" }
        val retriesBefore = sls.events.count { it is EventRetryConnection }
        sls.enterFailed(
            error = LocalError(domain = "auth", code = "repair_required", message = "Pair again", retryable = false),
            authState = "repair_required",
        )
        pushCoreState("sls")
        compose.runOnUiThread { hosts.select("sls") }
        await { browse.state.value.hostId == "sls" && browse.state.value.host?.auth_state == "repair_required" }
        assertTrue(
            "Terminal repair_required must not trigger automatic retry_connection",
            awaitFalseFor(150) { sls.events.count { it is EventRetryConnection } > retriesBefore },
        )
        val repairBanner = browseBanner(browse.state.value, NOW)
        assertNotNull(repairBanner)
        assertEquals(BannerAction.Hosts, repairBanner!!.action)
        assertTrue(repairBanner.text.contains("Pair again", ignoreCase = true))
    }

    @Test fun deadCoreSessionReopensViaRetryAndMultiHostForegroundWithoutRelaunch() {
        launch { core ->
            core.syncDelayMs = 15
            core.refreshDelayMs = 30
            core.setDataset(hostDataset(core.saved.id, version = 1))
        }
        await { browse.state.value.hostId == "lightning" && browse.state.value.hasSynced && cores["sls"]?.synced == true }
        assertEquals(1, createCounts["lightning"])
        assertEquals(1, createCounts["sls"])

        // 1) Simulate fatal CoreHost failure on Lightning (matches 15:19 Fold "Lightning offline" + "Connection unavailable").
        val deadLightning = cores["lightning"]!!
        deadLightning.failNextHandle = true
        runCatching { pushCoreState("lightning") }
        await { hosts.state.value.rows.find { it.saved.id == "lightning" }?.fatal == true }
        assertTrue(browse.state.value.fatal || browse.state.value.row?.fatal == true)
        val fatalBanner = browseBanner(browse.state.value, NOW)
        assertNotNull(fatalBanner)
        assertEquals(BannerAction.Retry, fatalBanner!!.action)

        // Manual retry reopens a fresh CoreHost, clears fatal, and reconnects without relaunch.
        compose.runOnUiThread { hosts.retry("lightning") }
        await { (createCounts["lightning"] ?: 0) >= 2 }
        await { hosts.state.value.rows.find { it.saved.id == "lightning" }?.fatal == false }
        await { browse.state.value.hostId == "lightning" && browse.state.value.host?.connection == "ready" && visibleChatTitles(browse.state.value).any { it.contains("Lightning") } }
        assertTrue("Old dead CoreHost must be freed on reopen", deadLightning.freed)

        // 2) Both Lightning (active) and SLS (non-active) fail transiently -> foreground resume recovers BOTH hosts.
        cores["lightning"]!!.enterFailed(
            error = LocalError(domain = "auth", code = "cancelled", message = "Connection failed", retryable = false),
            nextDataset = hostDataset("lightning", version = 2),
        )
        cores["sls"]!!.enterFailed(
            error = LocalError(domain = "auth", code = "cancelled", message = "Connection failed", retryable = false),
            nextDataset = hostDataset("sls", version = 2),
        )
        pushCoreState("lightning")
        pushCoreState("sls")
        await { hosts.state.value.rows.find { it.saved.id == "sls" }?.view?.connection == "failed" }

        signals.foreground.value = false
        await { hosts.state.value.rows.find { it.saved.id == "lightning" }?.view?.lifecycle == Lifecycle.background }
        signals.foreground.value = true
        await { hosts.state.value.rows.find { it.saved.id == "lightning" }?.view?.connection == "ready" }
        await { hosts.state.value.rows.find { it.saved.id == "sls" }?.view?.connection == "ready" }
        expandDone()
        await { exists(listRow("sls", "SLS Chat v2")) && exists(listRow("lightning", "Lightning Chat v2")) }
    }

    @Test fun openLinkWaitsForConfirmationAndOpensTheChatOnThePickedHost() {
        launch { core ->
            core.syncDelayMs = 15
            core.setDataset(hostDataset(core.saved.id, version = 1))
            core.enableThread = true
        }
        await { browse.state.value.hasSynced && cores["sls"]?.synced == true }
        compose.runOnUiThread { hosts.showOpenLink("k7m2q9xw4t") }
        await { exists(hasText("Open on Lightning")) }
        compose.onNodeWithText("Computer · Lightning").performSemanticsAction(SemanticsActions.OnClick) { it() }
        await { exists(hasText("SLS")) }
        compose.onNodeWithText("SLS").performSemanticsAction(SemanticsActions.OnClick) { it() }
        assertTrue(cores.values.all { core -> core.events.none { it is EventLinksOpen } })
        compose.onNodeWithText("Open on SLS").performSemanticsAction(SemanticsActions.OnClick) { it() }
        await { exists(hasText("SLS transcript body", substring = true)) }
        assertEquals("sls", hosts.state.value.active)
        assertNull(hosts.state.value.openLinkSlug)
        assertTrue(cores["lightning"]!!.events.none { it is EventLinksOpen })
        val events = cores["sls"]!!.events
        assertEquals("k7m2q9xw4t", events.filterIsInstance<EventLinksOpen>().single().slug)
        assertTrue(events.filterIsInstance<EventFocus>().any { it.workspace_id == "sls-ws" && it.thread_id == "sls-thread-1" })
    }

    @Test fun remoteSlsThreadRecoversTranscriptAndComposerAfterHostSwitchAndInitialFocusFailure() {
        launch { core ->
            core.syncDelayMs = 15
            core.refreshDelayMs = 30
            core.setDataset(hostDataset(core.saved.id, version = 1))
            if (core.saved.id == "sls") {
                core.enableThread = true
                core.failFirstFocus = true
            }
        }
        await { browse.state.value.hostId == "lightning" && browse.state.value.hasSynced && cores["sls"]?.synced == true }

        expandDone()
        // Open SLS thread directly from All-devices list while active host is Lightning.
        // First focus fails transiently (reproducing stalled "Loading conversation…" / "Loading…");
        // refreshing/re-syncing SLS recovers BOTH transcript rows and composer on target host SLS without duplicate sends.
        compose.onNode(listRow("sls", "SLS Chat v1"), useUnmergedTree = true).performClick()
        await { hosts.state.value.active == "sls" }
        await { cores["sls"]!!.focusCount >= 1 }
        // Trigger a sync ready edge on SLS after the first focus failure.
        val sls = cores["sls"]!!
        sls.failFirstFocus = false
        compose.runOnUiThread { hosts.retry("sls") }
        await { exists(hasText("SLS transcript body", substring = true)) }
        // Composer is hydrated (not stuck on "Loading…").
        assertFalse(exists(hasText("Loading conversation…", substring = true)))
        assertFalse(exists(hasText("Loading…", substring = true)))
    }

    @Test fun oversizedHostCacheCompactsAndPreservesOpenChats() = runBlocking(timeout = BLOCK_TIMEOUT_MS) {
        assertTrue(saveOversizedHost("busy-host"))
        val loaded = cache.load("busy-host")
        assertNotNull(loaded)
        assertTrue("Open workspaces and panes must be preserved after compaction",
            loaded!!.workspaces.items.any { it.open && it.panes.isNotEmpty() && it.threads.isNotEmpty() })
        assertTrue(CoreJson.encodeToString(loaded).length <= ViewCache.MAX_BYTES)
    }

    private suspend fun saveOversizedHost(hostId: String): Boolean {
        val bigWorkspaces = List(40) { w ->
            val wid = "w-$w"
            val threads = List(50) { t ->
                ThreadSummary(
                    workspace_id = wid, thread_id = "t-$w-$t",
                    title = "Long chat title number $t in workspace $w with extra description text",
                    provider = "claude", model = "claude-opus-4-6", cwd = "/home/user/projects/workspace-$w",
                    open = t < 5, archived = t >= 10, last_activity_at_ms = NOW - (w * 100L + t) * 1000L,
                    status = "idle", history_bucket = "Today",
                )
            }
            val panes = threads.take(5).map {
                Pane(id = "$wid:chat:${it.thread_id}", workspace_id = wid, kind = "chat", title = it.title, thread_id = it.thread_id)
            }
            Workspace(wid, "Workspace $w", "/home/user/projects/workspace-$w", open = w < 10, panes = panes, threads = threads)
        }
        val views = CachedViews(
            saved_at_ms = NOW,
            home = HomeView(emptyList(), false, false, emptyList(), null),
            workspaces = WorkspacesView(
                items = bigWorkspaces, loading = false, stale = false, error = null,
                history = HistoryView("", bigWorkspaces.flatMap { it.threads }.take(200), null, false, null),
            ),
        )
        return cache.save(hostId, views)
    }

    private fun visibleChatTitles(state: BrowseState): List<String> {
        val all = userWorkspaces(state.workspaces?.items.orEmpty())
        val (active, open) = drawerItems(all, scope = null)
        return (active + open).map { it.title }
    }

    private data class HostDataset(
        val home: HomeView,
        val workspaces: WorkspacesView,
        val attention: AttentionView,
    )

    private fun hostDataset(hostId: String, version: Int, empty: Boolean = false): HostDataset {
        if (empty) {
            return HostDataset(
                home = HomeView(emptyList(), false, false, emptyList(), null),
                workspaces = WorkspacesView(emptyList(), false, false, null, HistoryView("", emptyList(), null, false, null)),
                attention = AttentionView(emptyList(), 0, false),
            )
        }
        val tag = if (hostId == "lightning") "Lightning" else "SLS"
        val wsId = "$hostId-ws"
        val threadId = "$hostId-thread-1"
        val title = "$tag Chat v$version"
        val pane = Pane(
            id = "$wsId:chat:$threadId", workspace_id = wsId, kind = "chat", title = title,
            thread_id = threadId, status = "idle", state = "idle",
        )
        val thread = ThreadSummary(
            workspace_id = wsId, thread_id = threadId, title = title, provider = "claude",
            model = "claude", cwd = "/$hostId", open = true, archived = false,
            last_activity_at_ms = NOW - 10_000 + version * 1_000L, status = "idle",
            history_bucket = "Today", state = "idle",
        )
        val ws = Workspace(wsId, "$tag Workspace", "/$hostId", open = true, panes = listOf(pane), threads = listOf(thread))
        return HostDataset(
            home = HomeView(emptyList(), false, false, emptyList(), null),
            workspaces = WorkspacesView(listOf(ws), false, false, null, HistoryView("", listOf(thread), null, false, null)),
            attention = AttentionView(
                items = emptyList(), count = 0, loading = false,
                recent = listOf(AttentionChat(wsId, threadId, title, "", AttentionChatState.idle, "idle", thread.last_activity_at_ms)),
            ),
        )
    }

    private class FakeSignals : AppSignals {
        override val foreground = MutableStateFlow(true)
        override val network = MutableStateFlow(NetworkState(true, "net-1"))
    }

    private class DelayedStore : SecureStore {
        val values = ConcurrentHashMap<String, String>()
        @Volatile var getDelayMs: Long = 0
        @Volatile var putDelayMs: Long = 0
        override suspend fun get(key: String): String? {
            if (getDelayMs > 0) withContext(Dispatchers.IO) { delay(getDelayMs) }
            return values[key]
        }
        override suspend fun put(key: String, value: String) {
            if (putDelayMs > 0) withContext(Dispatchers.IO) { delay(putDelayMs) }
            values[key] = value
        }
        override suspend fun delete(key: String) { values.remove(key) }
    }

    private class TwoHostCore(val saved: SavedHost) : CoreBridge {
        val events = CopyOnWriteArrayList<Event>()
        @Volatile var freed = false
        @Volatile var syncDelayMs: Long? = 10
        @Volatile var refreshDelayMs: Long = 100
        @Volatile var synced = false
        @Volatile private var dataset: HostDataset = HostDataset(
            HomeView(emptyList(), false, false, emptyList(), null),
            WorkspacesView(emptyList(), false, false, null, HistoryView("", emptyList(), null, false, null)),
            AttentionView(emptyList(), 0, false),
        )
        @Volatile private var pendingDataset: HostDataset? = null
        @Volatile private var row = HostView(
            saved.id, saved.label, null, null, null, "idle", Lifecycle.background,
            "paired", "empty", emptyList(), emptyList(), null, null, false, null,
            connection = "resuming", connection_notice = false,
        )
        @Volatile private var syncError: LocalError? = null
        @Volatile private var loading = false
        @Volatile private var inBackoff = false
        @Volatile var unreachable = false
        @Volatile var failNextHandle = false
        @Volatile var enableThread = false
        @Volatile var failFirstFocus = false
        @Volatile var focusCount = 0
        @Volatile private var linkJob: ManageJob? = null
        @Volatile private var focusedKey: Pair<String, String>? = null
        @Volatile private var operations = mutableListOf<Operation>()
        private var network = true
        private var sequence = 0

        fun setDataset(value: HostDataset) {
            if (synced) pendingDataset = value else dataset = value
        }

        fun forceSyncError(err: LocalError) {
            syncError = err
            loading = false
            row = row.copy(phase = "ready", sync_state = "stale", connection = "ready")
        }

        fun enterFailed(
            error: LocalError,
            authState: String = "paired",
            nextDataset: HostDataset? = null,
            unreachable: Boolean = false,
        ) {
            if (nextDataset != null) pendingDataset = nextDataset
            this.unreachable = unreachable
            inBackoff = false
            loading = false
            syncError = null
            row = row.copy(
                auth_state = authState,
                phase = "failed",
                sync_state = if (synced) "stale" else "empty",
                connection = "failed",
                connection_notice = true,
                retry_at_ms = null,
                error = error,
            )
        }

        fun enterBackoff(backoffMs: Long, nextDataset: HostDataset) {
            pendingDataset = nextDataset
            inBackoff = true
            loading = false
            row = row.copy(
                phase = "reconnecting",
                sync_state = "stale",
                connection = "resuming",
                retry_at_ms = NOW + backoffMs,
            )
        }

        override fun create(config: ByteArray) = 1L

        override fun handle(host: Long, event: ByteArray): ByteArray {
            if (failNextHandle) {
                failNextHandle = false
                throw CoreFailure(7)
            }
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            events.add(decoded)
            val effects = mutableListOf<Effect>()
            val changed = mutableListOf("hosts", "home", "workspaces", "attention")
            fun timer(id: String, delay: Long) {
                effects.add(EffectSetTimer("t${sequence++}", "1", id, delay, "test"))
            }
            fun connect() {
                val delay = syncDelayMs
                if (row.auth_state != "paired" || row.lifecycle != Lifecycle.foreground || !network || delay == null) return
                loading = true
                syncError = null
                row = row.copy(phase = "connecting", sync_state = if (synced) "stale" else "loading", connection = "resuming")
                timer("sync", delay)
            }
            when (decoded) {
                is EventForeground -> {
                    val wasBackground = row.lifecycle != Lifecycle.foreground
                    val failedRecoverable = row.phase == "failed" && row.auth_state == "paired" &&
                        row.error?.code != "repair_required"
                    row = row.copy(lifecycle = Lifecycle.foreground)
                    if (wasBackground && failedRecoverable && network) {
                        loading = true
                        syncError = null
                        row = row.copy(phase = "connecting", sync_state = if (synced) "stale" else "loading", connection = "resuming", retry_at_ms = null, error = null)
                        timer("refresh", refreshDelayMs)
                    } else if (!synced && !inBackoff && syncError == null && row.phase != "failed") connect()
                    // Like the real core (link.zig): background closed a healthy host's connection, so
                    // foreground reopens it. Without this, a host whose automatic retry finished
                    // before the background event stayed offline for good.
                    else if (wasBackground && synced && row.phase == "disabled") connect()
                }
                is EventBackground -> row = row.copy(lifecycle = Lifecycle.background, phase = if (row.phase == "failed") "failed" else "disabled", connection = if (row.phase == "failed") "failed" else "offline")
                is EventNetworkChanged -> {
                    network = decoded.available
                    if (network) connect()
                    else row = row.copy(phase = "disabled", sync_state = if (synced) "stale" else "empty", connection = "offline", connection_notice = true)
                }
                is EventTimerFired -> when (decoded.timer_id) {
                    "sync" -> if (row.phase == "connecting") {
                        pendingDataset?.let { dataset = it; pendingDataset = null }
                        synced = true
                        loading = false
                        syncError = null
                        row = row.copy(phase = "ready", sync_state = "ready", connection = "ready", connection_notice = false, error = null)
                    }
                    "refresh" -> if (loading) {
                        loading = false
                        inBackoff = false
                        if (unreachable) {
                            row = row.copy(
                                phase = "failed",
                                sync_state = if (synced) "stale" else "empty",
                                connection = "failed",
                                connection_notice = true,
                                retry_at_ms = null,
                                error = LocalError(domain = "auth", code = "tls_rejected", message = "Connection failed", retryable = false),
                            )
                        } else {
                            pendingDataset?.let { dataset = it; pendingDataset = null }
                            synced = true
                            syncError = null
                            row = row.copy(phase = "ready", sync_state = "ready", connection = "ready", connection_notice = false, retry_at_ms = null, error = null)
                        }
                    }
                }
                is EventRetryConnection -> {
                    if (row.auth_state == "paired" && network && row.lifecycle == Lifecycle.foreground) {
                        inBackoff = false
                        loading = true
                        syncError = null
                        row = row.copy(phase = "connecting", sync_state = "loading", connection = "resuming", retry_at_ms = null, error = null)
                        timer("refresh", refreshDelayMs)
                    }
                }
                is EventLinksOpen -> {
                    val result = OpenedLink("${saved.id}-ws", "${saved.id}-thread-1", "/data/link", "https://${decoded.slug}.verdeai.link/", 6)
                    linkJob = ManageJob(decoded.intent_id, "links_open", "succeeded", opened_link = result)
                    changed.add("manage")
                }
                is EventFocus -> {
                    val wsId = decoded.workspace_id
                    val thId = decoded.thread_id
                    if (enableThread && wsId != null && thId != null) {
                        focusCount++
                        if (failFirstFocus) {
                            operations.add(Operation(decoded.intent_id, "failed", LocalError(domain = "chat", code = "unavailable", message = "Temporarily unavailable", retryable = true)))
                            changed.add("operations")
                        } else {
                            focusedKey = wsId to thId
                            operations.add(Operation(decoded.intent_id, "succeeded", null))
                            changed.add("operations")
                            changed.add(chatSelector("thread", wsId, thId))
                            changed.add(chatSelector("composer", wsId, thId))
                        }
                    } else if (wsId == null && thId == null) {
                        focusedKey = null
                    }
                }
                else -> Unit
            }
            effects.add(EffectStateChanged("s${sequence++}", "1", "${sequence}", changed))
            return CoreJson.encodeToString(EffectBatch(1, "$sequence", effects)).encodeToByteArray()
        }

        override fun query(host: Long, selector: String): ByteArray = when {
            selector == "home" -> CoreJson.encodeToString(
                if (synced) HomeQuery(1, "$sequence", dataset.home.copy(loading = loading, stale = row.sync_state == "stale", error = syncError), null)
                else HomeQuery(1, "$sequence", HomeView(emptyList(), loading, false, emptyList(), syncError), null)
            )
            selector == "workspaces" -> CoreJson.encodeToString(
                if (synced) WorkspacesQuery(1, "$sequence", dataset.workspaces.copy(loading = loading, stale = row.sync_state == "stale", error = syncError), null)
                else WorkspacesQuery(1, "$sequence", WorkspacesView(emptyList(), loading, false, syncError, HistoryView("", emptyList(), null, loading, syncError)), null)
            )
            selector == "attention" -> CoreJson.encodeToString(
                if (synced) AttentionQuery(1, "$sequence", dataset.attention.copy(loading = loading), null)
                else AttentionQuery(1, "$sequence", AttentionView(emptyList(), 0, loading), null)
            )
            selector == "manage" && linkJob != null -> CoreJson.encodeToString(
                ManageQuery(1, "$sequence", ManageView(listOfNotNull(linkJob), ManageDirectory(),
                    ManageNewChat(selection = ChatSelection(), catalogs = ChatCatalogs()), true, true), null)
            )
            selector == "operations" -> CoreJson.encodeToString(
                OperationsQuery(1, "$sequence", OperationsView(operations.toList()), null)
            )
            selector.startsWith("thread:") && focusedKey != null -> {
                val (wsId, thId) = focusedKey!!
                val summary = dataset.workspaces.items.find { it.workspace_id == wsId }?.threads?.find { it.thread_id == thId }
                    ?: ThreadSummary(workspace_id = wsId, thread_id = thId, title = "SLS Chat", provider = "claude", model = "claude", cwd = "/sls", open = true, archived = false, last_activity_at_ms = NOW, status = "idle", history_bucket = "Today", state = "idle")
                CoreJson.encodeToString(
                    ThreadQuery(
                        1,
                        "$sequence",
                        ChatThreadView(
                            thread = summary,
                            rows = listOf(
                                ChatRow(
                                    id = "m-1",
                                    role = "assistant",
                                    author = "Claude",
                                    body = "SLS transcript body",
                                    created_at_ms = NOW,
                                    delivery = "committed",
                                    message_id = "m-1",
                                )
                            ),
                            page = ChatPage(false, null, false),
                            turn = null,
                            approval = null,
                            usage = null,
                            stale = false,
                            error = null,
                        ),
                        null,
                    )
                )
            }
            selector.startsWith("composer:") && focusedKey != null -> {
                CoreJson.encodeToString(
                    ComposerQuery(
                        1,
                        "$sequence",
                        ChatComposerView(
                            draft = ChatDraft(revision = "1", text = "", attachments = emptyList(), persisted = true),
                            selection = ChatSelection(provider = "claude", model = "claude", effort = "", access = "", speed = ""),
                            catalogs = ChatCatalogs(),
                            mentions = emptyList(),
                            provider_ready = true,
                            can_send = true,
                            can_stop = false,
                            send_operation = null,
                            followup = null,
                            shell_confirmation = null,
                            error = null,
                        ),
                        null,
                    )
                )
            }
            else -> CoreJson.encodeToString(HostsQuery(1, "$sequence", HostsView(listOf(row), emptyList()), null))
        }.encodeToByteArray()

        override fun free(host: Long) { freed = true }
    }

    companion object {
        const val NOW = 1_700_000_100_000L
        /** Any blocking step fails after this instead of hanging the suite. */
        const val BLOCK_TIMEOUT_MS = 10_000L
    }
}
