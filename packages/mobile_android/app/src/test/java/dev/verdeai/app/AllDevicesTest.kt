package dev.verdeai.app

import android.os.Looper
import androidx.activity.OnBackPressedDispatcher
import androidx.activity.compose.LocalOnBackPressedDispatcherOwner
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.requiredWidth
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.ViewModelStore
import androidx.navigation.NavHostController
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.navigation.compose.rememberNavController
import androidx.navigation.navArgument
import dev.verdeai.core.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * The one chat list across devices: All devices by default with two paired hosts, same-named
 * workspaces kept apart, a row opening on its own host, Back to the unchanged list, and each host
 * loading or failing on its own. The rules run as pure functions and through the real [VerdeApp].
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h1500dp")
class AllDevicesTest {
    @get:Rule val compose = createComposeRule()
    private val models = ViewModelStore()
    private val store = Store()
    private val cacheStore = Store()
    private val cache = ViewCache(cacheStore)
    private val cores = ConcurrentHashMap<String, FakeCore>()
    private val modes = ConcurrentHashMap<String, Mode>()
    private lateinit var hosts: HostsModel
    private lateinit var browse: BrowseModel
    private lateinit var back: OnBackPressedDispatcher

    private enum class Mode { Ok, Slow, Offline }

    @Before fun clearPrefs() {
        RuntimeEnvironment.getApplication().getSharedPreferences("verde-chat-list", 0).edit().clear().commit()
    }

    @After fun cleanup() {
        compose.runOnUiThread { models.clear() }
        await { cores.values.all { it.freed } }
    }

    private fun await(condition: () -> Boolean) = compose.waitUntil(5000) { shadowOf(Looper.getMainLooper()).idle(); condition() }
    private fun exists(matcher: SemanticsMatcher) = compose.onAllNodes(matcher, useUnmergedTree = true).fetchSemanticsNodes().isNotEmpty()
    private fun rowTag(host: String, ws: String, thread: String) = "list-row-$host/$ws/$thread"
    private fun row(host: String, thread: String) = hasTestTag(rowTag(host, WS_VERDE, thread)) or hasTestTag(rowTag(host, WS_RICHE, thread))

    private fun createModels(saved: List<SavedHost> = listOf(LIGHTNING, SLS)) {
        store.values[HostsModel.CATALOG_KEY] = CoreJson.encodeToString(HostCatalog(saved, saved.first().id))
        compose.runOnUiThread {
            val provider = ViewModelProvider(models, object : ViewModelProvider.Factory {
                @Suppress("UNCHECKED_CAST")
                override fun <T : ViewModel> create(modelClass: Class<T>): T = when (modelClass) {
                    HostsModel::class.java -> HostsModel(store, FakeSignals(), cache) { host ->
                        val fake = FakeCore(host, modes[host.id] ?: Mode.Ok).also { cores[host.id] = it }
                        CoreHost.create(Config(1, host.id, host.label, null, null, 1, "", 0uL), EffectExecutor(store, host.id), fake)
                    }
                    else -> BrowseModel(hosts, cache, FakeSignals(), wallClock = { NOW }, saveIntervalMs = 0)
                } as T
            })
            hosts = provider[HostsModel::class.java]
            browse = provider[BrowseModel::class.java]
        }
    }

    private fun launch(saved: List<SavedHost> = listOf(LIGHTNING, SLS)) {
        createModels(saved)
        compose.setContent {
            back = LocalOnBackPressedDispatcherOwner.current!!.onBackPressedDispatcher
            VerdeApp(hosts, browse, UiClock(now = { NOW }, ticking = false), cache = cache)
        }
        await { !hosts.state.value.loading }
    }

    // ---- Pure rules ----

    private fun device(id: String, label: String, items: List<Workspace>, synced: Boolean = true, cachedAt: Long? = null) =
        DeviceProjection(id, label, HostRow(SavedHost(id, label), hostView(id, label, "ready")),
            WorkspacesView(items, false, false, null, HistoryView("", emptyList(), null, false, null)), null, cachedAt, synced)

    @Test fun sameNamedWorkspacesStaySeparateAndRowsKeepTheirDevice() {
        val state = DevicesState(listOf(device("lightning", "Lightning", LIGHTNING_DATA), device("sls", "SLS", SLS_DATA)), loaded = true)
        val all = mergedSections(state, ListFilter(), emptySet())
        // Both "verde" workspaces (even with the same id) give their own rows, never deduplicated.
        assertEquals(setOf("lightning/$WS_VERDE/l1", "lightning/$WS_VERDE/l2", "sls/$WS_VERDE/s1", "sls/$WS_RICHE/s2"), all.all.map { it.key }.toSet())
        assertEquals(listOf("l1"), all.needs.map { it.threadId })
        assertEquals(listOf("s1"), all.running.map { it.threadId })
        // The filter stores {host, workspace}, and its label names the device.
        val sls = ListFilter(wsHost = "sls", wsId = WS_VERDE)
        assertEquals(listOf("s1"), mergedSections(state, sls, emptySet()).all.map { it.threadId })
        assertEquals("verde · SLS", workspaceFilterLabel(state, sls))
        assertEquals(listOf("l1", "l2"), mergedSections(state, ListFilter(wsHost = "lightning", wsId = WS_VERDE), emptySet()).all.map { it.threadId })
        // The workspace menu groups each device's own workspaces.
        assertEquals(listOf(WS_VERDE, WS_RICHE), menuWorkspaces(state.devices[1], open = true).map { it.first.workspace_id }.sorted().reversed())
    }

    @Test fun workspaceCountIncludesOpenQuestionsAndDropsClearedApprovalRows() {
        val device = device("lightning", "Lightning", LIGHTNING_DATA)
        val card = ChatQuestionCard("card", WS_VERDE, "l2", "turn", "Choose a date", "open", emptyList())
        fun count(d: DeviceProjection) = menuWorkspaces(d, open = true).single { it.first.workspace_id == WS_VERDE }.second
        val withQuestion = device.copy(questions = listOf(card))
        assertEquals(2, count(withQuestion))
        assertEquals(1, count(withQuestion.copy(attention = AttentionView(emptyList(), 0, false))))
    }

    @Test fun aRemovedDeviceResetsTheFilterAndOneDeviceNeedsNoDeviceFilter() {
        val both = listOf(device("lightning", "Lightning", LIGHTNING_DATA), device("sls", "SLS", SLS_DATA))
        val chosen = ListFilter(device = "sls", wsHost = "sls", wsId = WS_RICHE)
        assertEquals(chosen, effectiveFilter(chosen, both))
        // SLS removed: back to All.
        assertEquals(ListFilter(), effectiveFilter(chosen, both.take(1)))
        // A workspace its device no longer has resets too.
        assertEquals(ListFilter(device = "sls"), effectiveFilter(chosen, listOf(both[0], device("sls", "SLS", SLS_DATA.take(1)))))
    }

    @Test fun eachDeviceHasItsOwnStatus() {
        val ok = device("lightning", "Lightning", LIGHTNING_DATA)
        val cold = DeviceProjection("sls", "SLS", HostRow(SavedHost("sls", "SLS"), hostView("sls", "SLS", "connecting")))
        val cached = device("sls", "SLS", SLS_DATA, synced = false, cachedAt = NOW - 60_000)
        val offline = cached.copy(row = HostRow(SavedHost("sls", "SLS"), hostView("sls", "SLS", "disabled", connection = "offline", notice = true)))
        assertEquals(DeviceStatus.Online, deviceStatus(ok, true))
        assertEquals(DeviceStatus.Loading, deviceStatus(cold, true))
        assertEquals(DeviceStatus.Updating, deviceStatus(cached, true))
        assertEquals(DeviceStatus.Offline, deviceStatus(offline, true))
        // An offline device's cached rows still show, marked stale; the other device's don't.
        val rows = mergedSections(DevicesState(listOf(ok, offline), loaded = true), ListFilter(), emptySet()).all
        assertTrue(rows.filter { it.hostId == "sls" }.all { it.stale } && rows.any { it.hostId == "sls" })
        assertTrue(rows.filter { it.hostId == "lightning" }.none { it.stale })
    }

    @Test fun closedSelectedWorkspaceKeepsActiveThreadsInNeedsAndRunningWithoutAttention() {
        val closedWs = Workspace(
            WS_RICHE, "richetech", "/srv/richetech", open = false, panes = emptyList(),
            threads = listOf(
                thread(WS_RICHE, "n1", "Needs approval", NOW - 10_000, state = "needs_you", status = "waiting_approval"),
                thread(WS_RICHE, "r1", "Still working", NOW - 20_000, state = "running", status = "working"),
                thread(WS_RICHE, "i1", "Finished chat", NOW - 30_000, state = "idle", status = "idle"),
            ),
        )
        val cached = device("sls", "SLS", listOf(closedWs), synced = false, cachedAt = NOW - 60_000)
        val scoped = deviceSections(cached, wsId = WS_RICHE, hidden = emptySet(), stale = true)
        assertEquals(listOf("n1"), scoped.needs.map { it.threadId })
        assertEquals(listOf("r1"), scoped.running.map { it.threadId })
        assertEquals(listOf("i1"), scoped.recent.map { it.threadId })

        val unscoped = deviceSections(cached, wsId = null, hidden = emptySet(), stale = true)
        assertTrue(unscoped.all.isEmpty())
    }

    // ---- The real shell ----

    @Test fun twoPairedDevicesDefaultToAllDevicesAndMergeTheirChats() {
        launch()
        await { exists(row("lightning", "l1")) && exists(row("sls", "s1")) }
        compose.onNodeWithTag(DEVICE_CHIP).assertExists().assertContentDescriptionEquals("Devices: All devices")
        compose.onNodeWithTag(WORKSPACE_CHIP).assertContentDescriptionEquals("Workspace filter: All workspaces")
        // Each row names its workspace and device.
        compose.onNode(hasTestTag(rowTag("sls", WS_VERDE, "s1"))).assert(hasContentDescription("verde", substring = true))
            .assert(hasContentDescription("SLS", substring = true))
        // No bottom bar, drawer or top-bar host pill.
        assertFalse(exists(hasContentDescription("Open workspace drawer")))
        assertFalse(exists(hasTestTag("bottom-tab-Home")))
    }

    @Test fun oneReviewStaysAboveDoneAndTheSheetSwitchesThePreview() {
        val state = DevicesState(listOf(device("lightning", "Lightning", LIGHTNING_DATA),
            device("sls", "SLS", SLS_DATA)), loaded = true)
        val activity = mergedSections(state, ListFilter(), emptySet())
        val reviews = ChatReviews(RuntimeEnvironment.getApplication())
        reviews.observe(activity.recent.map { it.copy(state = ChatState.Unread) }, setOf("lightning", "sls"))
        var opened: ListRow? = null
        compose.setContent {
            VerdeTheme {
                ChatListScreen(state, ListFilter(), {}, androidx.compose.foundation.lazy.rememberLazyListState(),
                    "", {}, false, {}, ChatListActions({ opened = it }, {}, {}, { _, _ -> }, { _, _ -> }, { _, _ -> },
                        {}, {}, {}, {}, {}, null), reviews = reviews, activity = activity)
            }
        }
        val oldest = row("sls", "s2")
        val other = row("lightning", "l2")
        compose.onNode(other).assertDoesNotExist()
        compose.onNode(oldest).performClick()
        assertEquals("s2", opened?.threadId)
        assertTrue(compose.onNode(oldest).fetchSemanticsNode().boundsInRoot.bottom <=
            compose.onNodeWithTag("done-toggle").fetchSemanticsNode().boundsInRoot.top)
        compose.onNodeWithTag("review-count").performClick()
        // The bottom sheet owns a separate window. Activate the displayed row in that window.
        compose.onNode(other).assertIsDisplayed().performSemanticsAction(SemanticsActions.OnClick) { it() }
        assertEquals("l2", opened?.threadId)
        compose.onNode(oldest).assertDoesNotExist()
        compose.onNodeWithTag("review-check-lightning/$WS_VERDE/l2").performClick()
        compose.onNode(oldest).assertExists()
        compose.onNode(other).assertDoesNotExist()
        compose.onNodeWithText("Undo").performClick()
        compose.onNode(other).assertExists()
        compose.onNodeWithTag("done-toggle").performClick()
        compose.onNode(oldest).assertDoesNotExist()
        compose.onNode(other).assertExists()
        compose.onNodeWithTag("review-check-lightning/$WS_VERDE/l2").performClick()
        compose.onNode(oldest).assertExists()
        compose.onNode(other).assertExists()
    }

    @Test fun oneDeviceHidesTheDeviceChip() {
        launch(listOf(LIGHTNING))
        await { exists(row("lightning", "l1")) }
        compose.onNodeWithTag(DEVICE_CHIP).assertDoesNotExist()
        compose.onNodeWithTag(WORKSPACE_CHIP).assertExists()
    }

    @Test fun aRowOpensOnItsOwnHostAndBackReturnsToTheSameList() {
        launch()
        await { exists(row("sls", "s1")) }
        // Choose Lightning's verde, then go back to All, so the filter is something to keep.
        compose.onNodeWithTag(DEVICE_CHIP).performClick()
        compose.onNodeWithText("All connected devices").assertExists()
        compose.onNodeWithText("Pair a device…").assertExists()
        compose.onNodeWithText("Manage devices…").performClick()
        await { exists(hasText("Devices")) }
        pressBack()
        await { exists(hasTestTag(CHAT_LIST)) }
        assertEquals("lightning", hosts.state.value.active)
        compose.onNode(hasTestTag(rowTag("sls", WS_VERDE, "s1"))).performClick()
        // The chat talks to SLS's core, not Lightning's.
        await { hosts.state.value.active == "sls" && cores.getValue("sls").focused.contains("s1") }
        assertFalse(cores.getValue("lightning").focused.contains("s1"))
        await { exists(hasText("verde · SLS", substring = true)) } // the chat header's "workspace · Device"
        pressBack()
        await { exists(hasTestTag(CHAT_LIST)) }
        // Same merged list and filter; nothing flashed away.
        assertTrue(exists(row("lightning", "l1")) && exists(row("sls", "s1")))
        compose.onNodeWithTag(DEVICE_CHIP).assertContentDescriptionEquals("Devices: All devices")
        // The list is the root: one more Back leaves the app (nothing left to intercept it).
        assertFalse(back.hasEnabledCallbacks())
    }

    @Test fun sameNamedWorkspaceFilterPicksTheRightDevice() {
        launch()
        await { exists(row("sls", "s1")) && exists(row("lightning", "l1")) }
        compose.onNodeWithTag(WORKSPACE_CHIP).performClick()
        compose.onNodeWithTag("ws-option-sls-$WS_VERDE").performClick()
        await { !exists(row("lightning", "l1")) }
        compose.onNodeWithTag(WORKSPACE_CHIP).assertContentDescriptionEquals("Workspace filter: verde · SLS")
        assertTrue(exists(row("sls", "s1")))
        assertFalse(exists(row("sls", "s2")))
        // Workspace shortcuts and the scoped New chat name the device.
        compose.onNodeWithText("Changes", useUnmergedTree = true).assertExists()
        compose.onNodeWithText("New chat in verde · SLS", useUnmergedTree = true).assertExists()
        compose.onNodeWithTag(WORKSPACE_CHIP).performClick()
        compose.onNodeWithTag("ws-option-lightning-$WS_VERDE").performClick()
        await { exists(row("lightning", "l1")) && !exists(row("sls", "s1")) }
        compose.onNodeWithTag(WORKSPACE_CHIP).assertContentDescriptionEquals("Workspace filter: verde · Lightning")
    }

    @Test fun threadToThreadNavigationAndBackRestoresEachThreadsHost() {
        val selected = mutableListOf<String>()
        lateinit var nav: NavHostController
        compose.setContent {
            val controller = rememberNavController()
            nav = controller
            val entry by controller.currentBackStackEntryAsState()
            SyncThreadHostEffect(entry, null) { selected += it }
            NavHost(controller, startDestination = Routes.HOME) {
                composable(Routes.HOME) { Box(Modifier) }
                composable(Routes.THREAD, arguments = listOf(navArgument("host") { defaultValue = "" })) { Box(Modifier) }
            }
        }
        compose.waitForIdle()
        compose.runOnIdle { nav.navigate(Routes.thread(WS_VERDE, "l1", "lightning")) }
        compose.waitForIdle()
        compose.runOnIdle { nav.navigate(Routes.thread(WS_VERDE, "s1", "sls")) }
        compose.waitForIdle()
        compose.runOnIdle { nav.popBackStack() }
        compose.waitForIdle()
        assertEquals(listOf("lightning", "sls", "lightning"), selected)
    }

    @Test fun aSlowDeviceLoadsOnItsOwnWhileTheOtherRenders() {
        modes["sls"] = Mode.Slow
        launch()
        await { exists(row("lightning", "l1")) }
        compose.onNodeWithTag(deviceLineTag("sls")).assert(hasContentDescription("Loading SLS…", substring = true) or hasText("Loading SLS…", substring = true))
        compose.onNodeWithTag(deviceLineTag("lightning")).assertDoesNotExist()
        assertFalse(exists(row("sls", "s1")))
    }

    @Test fun anOfflineDeviceShowsItsCachedRowsAndRetriesAlone() {
        modes["sls"] = Mode.Offline
        runBlocking {
            assertTrue(cache.save("sls", CachedViews(saved_at_ms = NOW - 60_000, home = HomeView(emptyList(), false, false, emptyList(), null),
                workspaces = WorkspacesView(SLS_DATA, false, false, null, HistoryView("", emptyList(), null, false, null)))))
        }
        launch()
        await { exists(row("lightning", "l1")) && exists(row("sls", "s1")) }
        compose.onNode(hasTestTag(rowTag("sls", WS_VERDE, "s1"))).assert(hasContentDescription("offline", substring = true))
        compose.onNode(hasTestTag(rowTag("lightning", WS_VERDE, "l1"))).assert(!hasContentDescription("offline", substring = true))
        // SLS isn't the selected host: no line over Lightning's working list, only a quiet chip badge.
        assertFalse(exists(hasTestTag(deviceLineTag("sls"))))
        compose.onNodeWithTag(DEVICE_CHIP_OFFLINE_BADGE, useUnmergedTree = true).assertExists()
        compose.onNodeWithTag(DEVICE_CHIP).assertContentDescriptionEquals("Devices: All devices · 1 offline")
        // Selected, it is the device the list is about: its line and Retry come back.
        compose.runOnUiThread { hosts.select("sls") }
        await { exists(hasTestTag(deviceLineTag("sls"))) }
        compose.onNodeWithText("SLS offline · showing cached", useUnmergedTree = true).assertExists()
        val before = cores.getValue("lightning").events.count { it is EventRetryConnection }
        compose.onNodeWithContentDescription("Retry SLS").performClick()
        await { cores.getValue("sls").events.any { it is EventRetryConnection } }
        assertEquals(before, cores.getValue("lightning").events.count { it is EventRetryConnection })
    }

    /** A fold recreates the activity at another width: the filter and the open chat come back. */
    @Test @Config(qualifiers = "w1200dp-h900dp") fun foldKeepsTheFilterAndTheOpenChat() {
        createModels()
        var width by mutableIntStateOf(400)
        val tester = StateRestorationTester(compose)
        tester.setContent {
            back = LocalOnBackPressedDispatcherOwner.current!!.onBackPressedDispatcher
            Box(Modifier.requiredWidth(width.dp)) { VerdeApp(hosts, browse, UiClock(now = { NOW }, ticking = false), cache = cache) }
        }
        await { exists(hasTestTag("done-toggle")) }
        assertFalse(exists(row("sls", "s2")))
        compose.onNodeWithTag(WORKSPACE_CHIP).performClick()
        compose.onNodeWithTag("ws-option-sls-$WS_RICHE").performClick()
        await { !exists(row("lightning", "l1")) }
        compose.onNodeWithTag("done-toggle").performClick()
        compose.onNode(hasTestTag(rowTag("sls", WS_RICHE, "s2"))).performClick()
        await { cores.getValue("sls").focused.contains("s2") }
        compose.onNodeWithContentDescription("Back").assertExists()

        // Unfold: list beside the chat, same filter and chat; no ‹ for the first detail.
        width = 750
        tester.emulateSavedInstanceStateRestore()
        await { exists(hasTestTag(SHELL_SIDEBAR)) }
        compose.onNodeWithTag(WORKSPACE_CHIP).assertContentDescriptionEquals("Workspace filter: richetech · SLS")
        assertTrue(exists(hasText("Richetech manual checks")))
        compose.onNodeWithContentDescription("Back").assertDoesNotExist()

        // Fold again: the chat on top, Back to the same filtered list.
        width = 400
        tester.emulateSavedInstanceStateRestore()
        await { !exists(hasTestTag(SHELL_SIDEBAR)) }
        compose.onNodeWithContentDescription("Back").assertExists().performClick()
        await { exists(hasTestTag(CHAT_LIST)) }
        compose.onNodeWithTag(WORKSPACE_CHIP).assertContentDescriptionEquals("Workspace filter: richetech · SLS")
    }

    @Test fun pinnedSectionOrdersByPinTimeHidesWhenEmptyAndLongPressTogglesPin() {
        val ws = Workspace(
            workspace_id = WS_VERDE, label = "verde", path = "/srv/verde", open = true, panes = emptyList(),
            threads = listOf(
                ThreadSummary(WS_VERDE, "p2", "Pinned second", "codex", null, null, open = true, archived = false,
                    pinned = true, pinned_at_ms = 200L, last_activity_at_ms = NOW - 10_000, status = "running",
                    history_bucket = "Today", state = "running"),
                ThreadSummary(WS_VERDE, "p1", "Pinned first", "codex", null, null, open = true, archived = false,
                    pinned = true, pinned_at_ms = 100L, last_activity_at_ms = NOW - 60_000, status = "idle",
                    history_bucket = "Today", state = "idle"),
                ThreadSummary(WS_VERDE, "r1", "Active unpinned", "codex", null, null, open = true, archived = false,
                    last_activity_at_ms = NOW - 20_000, status = "running", history_bucket = "Today", state = "running"),
            ),
        )
        val device = DeviceProjection(
            hostId = "lightning", label = "Lightning",
            row = HostRow(SavedHost("lightning", "Lightning"), hostView("lightning", "Lightning", "ready")),
            workspaces = WorkspacesView(listOf(ws), false, false, null, HistoryView("", emptyList(), null, false, null)),
            attention = AttentionView(
                items = emptyList(),
                count = 0L,
                loading = false,
                needs = emptyList(),
                running = listOf(
                    AttentionChat(WS_VERDE, "p2", "Pinned second", "", AttentionChatState.running, "running", NOW - 10_000),
                    AttentionChat(WS_VERDE, "r1", "Active unpinned", "", AttentionChatState.running, "running", NOW - 20_000),
                ),
                unread_chats = emptyList(), failed = emptyList(), recent = emptyList(),
            ),
        )
        val sections = mergedSections(DevicesState(listOf(device), loaded = true), ListFilter(), emptySet())
        assertEquals(listOf("p1", "p2"), sections.pinned.map { it.threadId })
        assertEquals(listOf("r1"), sections.running.map { it.threadId })
        assertTrue(sections.recent.isEmpty())

        // Regular phone UI: Pinned section hidden when no pins, settled row never leaks swipe "Pin" text,
        // host without chat.pin.v1 hides Pin, and host with chat.pin.v1 dispatches EventThreadPin.
        launch()
        await { exists(row("lightning", "l1")) && exists(row("sls", "s1")) }
        compose.onNodeWithText("Pinned").assertDoesNotExist()
        compose.onNodeWithText("Pin").assertDoesNotExist()
        compose.onNode(hasTestTag(rowTag("sls", WS_VERDE, "s1"))).performTouchInput { longClick() }
        compose.onNodeWithTag("chat-action-pin-sls/$WS_VERDE/s1").assertDoesNotExist()
        compose.onNodeWithText("Copy title").performClick()
        compose.onNode(hasTestTag(rowTag("lightning", WS_VERDE, "l1"))).performTouchInput { longClick() }
        compose.onNodeWithTag("chat-action-pin-lightning/$WS_VERDE/l1").assertExists().performClick()
        await { cores.getValue("lightning").events.any { it is EventThreadPin && it.thread_id == "l1" && it.pinned } }
    }

    @Test fun wideSidebarShowsCompactQuestionRowWhileNarrowPhoneShowsInlineCard() {
        val card = CoreJson.decodeFromString<ChatQuestionCard>("""{
            "id":"q-1","workspace_id":"$WS_VERDE","thread_id":"l1","turn_id":"turn-1","status":"open",
            "title":"Which mobile chat feature is missing?","companion_id":"cmp-1","companion_name":"Juniper",
            "questions":[{"id":"p-1","kind":"single_choice","question":"Pick one","allow_other":true,
                "options":[{"id":"a","label":"Pin chats","recommended":true}]}]
        }""")
        val scope = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.Main.immediate)
        val inbox = QuestionInbox(scope)
        inbox.seed(listOf(card))
        val device = DeviceProjection(
            hostId = "lightning",
            label = "Lightning",
            row = HostRow(SavedHost("lightning", "Lightning"), hostView("lightning", "Lightning", "ready")),
            workspaces = WorkspacesView(LIGHTNING_DATA, false, false, null, HistoryView("", emptyList(), null, false, null)),
            questions = listOf(card),
            inbox = inbox,
        )
        val state = DevicesState(listOf(device), loaded = true)
        val actions = ChatListActions(
            onOpenChat = {}, onRetry = {}, onNewChat = {}, onChanges = { _, _ -> }, onFiles = { _, _ -> },
            onWorkspace = { _, _ -> }, onNewWorkspace = {}, onPairDevice = {}, onManageDevices = {},
            onHistory = {}, onNewTerminal = {}, onSettings = null,
        )
        var docked by androidx.compose.runtime.mutableStateOf(true)
        var openedCardId: String? = null
        compose.setContent {
            VerdeTheme {
                androidx.compose.runtime.CompositionLocalProvider(LocalQuestionDetails provides { _, c -> openedCardId = c.id }) {
                    ChatListScreen(
                        state = state,
                        filter = ListFilter(),
                        onFilter = {},
                        listState = androidx.compose.foundation.lazy.rememberLazyListState(),
                        query = "",
                        onQuery = {},
                        searching = false,
                        onSearching = {},
                        actions = actions,
                        onCollapse = if (docked) ({}) else null,
                        reviews = ChatReviews(RuntimeEnvironment.getApplication()),
                        activity = ListSections(),
                    )
                }
            }
        }
        // Wide docked sidebar: compact Needs you row jumps to the card; no inline Submit button.
        compose.onNodeWithTag("compact-question-lightning:q-1").assertExists().performClick()
        assertEquals("q-1", openedCardId)
        compose.onNodeWithText("Submit").assertDoesNotExist()

        // Narrow phone layout: full inline answerable card is shown as before.
        compose.runOnUiThread { docked = false }
        compose.waitForIdle()
        compose.onNodeWithTag("compact-question-lightning:q-1").assertDoesNotExist()
        compose.onNodeWithText("Submit").assertExists()
    }

    @Test fun daemonReviewedAtClearsPendingReviewAndReappearsOnNewActivity() {
        val base = ListRow("lightning", "Lightning", WS_VERDE, "t1", "Chat", "codex", "idle", ChatState.Unread, 100L, "verde", canReview = true)
        val pending = reviewTransition(null, base)
        assertEquals(ReviewStamp(100L, ReviewStamp.Phase.Pending), pending)

        // Daemon ack from another client clears the pending review immediately.
        val acked = reviewTransition(pending, base.copy(reviewedAtMs = 100L))
        assertEquals(ReviewStamp(100L, ReviewStamp.Phase.Reviewed), acked)

        // New activity after the ack brings it back to Pending.
        val newer = reviewTransition(acked, base.copy(lastActivityMs = 200L, reviewedAtMs = 100L))
        assertEquals(ReviewStamp(200L, ReviewStamp.Phase.Pending), newer)
    }

    @Test fun chatListReviewBadgeAndSheetAgreeAndExcludeAutomatedBacklogWhilePreservingDoneHistory() {
        val humanRow = ListRow("lightning", "Lightning", WS_VERDE, "web-thread-human", "Human debug", "codex", "idle",
            ChatState.Unread, NOW - 10_000, "verde", humanInitiated = true)
        val agentRow = ListRow("lightning", "Lightning", WS_VERDE, "cli-thread-agent", "Companion crew task", "codex", "idle",
            ChatState.Unread, NOW - 5_000, "verde", humanInitiated = false)
        val pinnedAgent = ListRow("lightning", "Lightning", WS_VERDE, "cli-thread-pinned", "Pinned crew", "codex", "idle",
            ChatState.Idle, NOW - 4_000, "verde", pinned = true, humanInitiated = false)
        val activeAgent = ListRow("lightning", "Lightning", WS_VERDE, "cli-thread-active", "Active crew", "codex", "running",
            ChatState.Running, NOW - 2_000, "verde", humanInitiated = false)

        val ctx = RuntimeEnvironment.getApplication()
        ctx.getSharedPreferences("verde-chat-list", android.content.Context.MODE_PRIVATE).edit()
            .putString("reviews", """{"${humanRow.reviewKey}":{"at":${humanRow.lastActivityMs},"phase":"Pending"},"${agentRow.reviewKey}":{"at":${agentRow.lastActivityMs},"phase":"Pending"}}""")
            .apply()
        val reviews = ChatReviews(ctx)
        reviews.observe(listOf(humanRow, agentRow, pinnedAgent, activeAgent), setOf("lightning"))

        val device = DeviceProjection(
            hostId = "lightning",
            label = "Lightning",
            row = HostRow(SavedHost("lightning", "Lightning"), hostView("lightning", "Lightning", "ready")),
            workspaces = WorkspacesView(LIGHTNING_DATA, false, false, null, HistoryView("", emptyList(), null, false, null)),
        )
        val state = DevicesState(listOf(device), loaded = true)
        val actions = ChatListActions(
            onOpenChat = {}, onRetry = {}, onNewChat = {}, onChanges = { _, _ -> }, onFiles = { _, _ -> },
            onWorkspace = { _, _ -> }, onNewWorkspace = {}, onPairDevice = {}, onManageDevices = {},
            onHistory = {}, onNewTerminal = {}, onSettings = null,
        )
        val sections = ListSections(
            pinned = listOf(pinnedAgent),
            running = listOf(activeAgent),
            recent = listOf(humanRow, agentRow),
        )
        compose.setContent {
            VerdeTheme {
                ChatListScreen(
                    state = state,
                    filter = ListFilter(),
                    onFilter = {},
                    listState = androidx.compose.foundation.lazy.rememberLazyListState(),
                    query = "",
                    onQuery = {},
                    searching = false,
                    onSearching = {},
                    actions = actions,
                    reviews = reviews,
                    activity = sections,
                )
            }
        }
        // Badge counts only the 1 human-initiated chat; Active and Pinned automated chats stay visible.
        compose.onNodeWithTag("review-count").assertExists()
        compose.onNodeWithText("1 to review").assertExists()
        compose.onNodeWithText("Active crew", useUnmergedTree = true).assertExists()
        compose.onNodeWithText("Pinned crew", useUnmergedTree = true).assertExists()
        // Expand Done: automated settled chat is preserved in Done history.
        compose.onNodeWithTag("done-toggle").performClick()
        compose.onNodeWithText("Companion crew task", useUnmergedTree = true).assertExists()
        // Open To review sheet: shows only the human chat, not the automated chat.
        assertEquals(
            listOf("web-thread-human"),
            reviews.pendingRows(listOf(humanRow, agentRow, pinnedAgent, activeAgent)).map { it.threadId },
        )
        compose.onNodeWithTag("review-count").performClick()
        compose.onNodeWithText("To review").assertExists()
    }

    private fun pressBack() {
        compose.runOnUiThread { back.onBackPressed() }
        compose.waitForIdle()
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

    /** One host: syncs after a timer (Ok), never (Slow), or stays offline with a raised notice (Offline). */
    private class FakeCore(val saved: SavedHost, val mode: Mode) : CoreBridge {
        val events = CopyOnWriteArrayList<Event>()
        val focused get() = events.filterIsInstance<EventFocus>().mapNotNull { it.thread_id }
        @Volatile var freed = false
        @Volatile private var row = hostView(
            saved.id,
            saved.label,
            "idle",
            capabilities = if (saved.id == "lightning") listOf("chat.pin.v1") else emptyList(),
        ).copy(lifecycle = Lifecycle.background, sync_state = "empty")
        @Volatile private var synced = false
        private var sequence = 0
        private val data = if (saved.id == "sls") SLS_DATA else LIGHTNING_DATA
        override fun create(config: ByteArray) = 1L
        override fun handle(host: Long, event: ByteArray): ByteArray {
            val decoded = CoreJson.decodeFromString<Event>(event.decodeToString())
            events.add(decoded)
            val effects = mutableListOf<Effect>()
            when (decoded) {
                is EventForeground -> {
                    row = row.copy(lifecycle = Lifecycle.foreground)
                    when (mode) {
                        Mode.Ok -> if (row.phase != "ready") { row = row.copy(phase = "connecting", sync_state = "loading"); effects.add(EffectSetTimer("t${sequence++}", "1", "sync", 10, "test")) }
                        Mode.Slow -> row = row.copy(phase = "connecting", sync_state = "loading")
                        Mode.Offline -> row = row.copy(phase = "disabled", connection = "offline", connection_notice = true)
                    }
                }
                is EventTimerFired -> if (decoded.timer_id == "sync") { synced = true; row = row.copy(phase = "ready", sync_state = "ready") }
                else -> Unit
            }
            effects.add(EffectStateChanged("s${sequence++}", "1", "1", listOf("hosts", "home", "workspaces")))
            return CoreJson.encodeToString(EffectBatch(1, "1", effects)).encodeToByteArray()
        }
        override fun query(host: Long, selector: String): ByteArray = when (selector) {
            "home" -> CoreJson.encodeToString(HomeQuery(1, "1", HomeView(emptyList(), !synced, false, emptyList(), null), null))
            "workspaces" -> CoreJson.encodeToString(WorkspacesQuery(1, "1", WorkspacesView(if (synced) data else emptyList(), !synced, false, null,
                HistoryView("", emptyList(), null, false, null)), null))
            "attention" -> CoreJson.encodeToString(AttentionQuery(1, "1", null, null))
            else -> CoreJson.encodeToString(HostsQuery(1, "1", HostsView(listOf(row), emptyList()), null))
        }.encodeToByteArray()
        override fun free(host: Long) { freed = true }
    }

    private companion object {
        const val NOW = 1_700_000_100_000L
        const val WS_VERDE = "verde"
        const val WS_RICHE = "riche"
        val LIGHTNING = SavedHost("lightning", "Lightning")
        val SLS = SavedHost("sls", "SLS")

        fun hostView(id: String, label: String, phase: String, connection: String = "ready", notice: Boolean = false,
                     capabilities: List<String> = emptyList()) =
            HostView(id, label, null, null, null, phase, Lifecycle.foreground, "paired", if (phase == "ready") "ready" else "loading",
                capabilities, emptyList(), null, null, false, null, connection = connection, connection_notice = notice)

        fun thread(ws: String, id: String, title: String, at: Long, state: String? = null, status: String = "idle") =
            ThreadSummary(ws, id, title, "codex", null, null, open = true, archived = false, last_activity_at_ms = at, status = status,
                history_bucket = "Today", state = state)

        fun workspace(id: String, label: String, path: String, threads: List<ThreadSummary>) =
            Workspace(id, label, path, open = true, panes = emptyList(), threads = threads)

        // The same workspace id and name on both machines: still two workspaces.
        val LIGHTNING_DATA = listOf(workspace(WS_VERDE, "verde", "/home/u/verde", listOf(
            thread(WS_VERDE, "l1", "Fix stuck mobile steers", NOW - 120_000, state = "needs_you", status = "waiting_approval"),
            thread(WS_VERDE, "l2", "Headless bug triage", NOW - 3_600_000))))
        val SLS_DATA = listOf(
            workspace(WS_VERDE, "verde", "/srv/verde", listOf(thread(WS_VERDE, "s1", "Two-machine E2E test", NOW - 60_000, state = "running", status = "working"))),
            workspace(WS_RICHE, "richetech", "/srv/richetech", listOf(thread(WS_RICHE, "s2", "Richetech manual checks", NOW - 7_200_000))))
    }
}
