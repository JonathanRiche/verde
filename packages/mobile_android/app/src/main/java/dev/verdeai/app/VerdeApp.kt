package dev.verdeai.app

import android.net.Uri
import androidx.compose.animation.AnimatedContentTransitionScope
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.navigation.NamedNavArgument
import androidx.navigation.NavBackStackEntry
import androidx.navigation.NavGraphBuilder
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.background
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.material.icons.Icons
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.foundation.clickable
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.testTag
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.focus.focusTarget
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.runtime.withFrameNanos
import androidx.navigation.NavGraph.Companion.findStartDestination
import androidx.navigation.NavHostController
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.navigation.compose.rememberNavController
import androidx.navigation.navArgument
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import dev.verdeai.core.ChatLinkedAgent
import dev.verdeai.core.CompanionAvatarRing
import dev.verdeai.core.CompanionLinkHost
import dev.verdeai.core.FileCitation
import dev.verdeai.core.JniCoreBridge
import dev.verdeai.core.MentionRef
import dev.verdeai.core.MentionRefKind
import dev.verdeai.core.Pane
import dev.verdeai.core.ThreadSummary

internal object Routes {
    const val HOME = "home"
    const val WORKSPACES = "workspaces"
    const val HOSTS = "hosts"
    /** Everything that needs the user, on every paired computer. */
    const val NEEDS_YOU = "needs-you"
    const val INSIGHTS = "insights"
    /** R2.3: the Companions tab and one companion's full screen (host-qualified and legacy single-host). */
    const val COMPANIONS = "companions"
    const val COMPANION = "companion/{id}"
    const val COMPANION_ON_HOST = "companion/{host}/{id}"
    fun companion(id: String) = "companion/${Uri.encode(id)}"
    fun companion(hostId: String, id: String) = "companion/${Uri.encode(hostId)}/${Uri.encode(id)}"
    const val WORKSPACE = "workspace/{ws}"
    const val THREAD = "thread/{ws}/{thread}?host={host}"
    const val SUBAGENT = "subagent/{ws}/{thread}/{refs}?host={host}"
    const val TERMINAL = "terminal/{ws}/{terminal}"
    const val NEW_TERMINAL = "terminal-new/{ws}"
    /** D-12 viewer; the path is one encoded segment, 0 means "no line", and optional `host` pins the target device. */
    const val FILE = "file/{ws}/{line}/{end}/{path}?host={host}"
    /** A skill opened from a "Using skill" chip: the recorded use, and its host path for display. */
    const val SKILL = "skill/{ws}/{thread}/{call}/{name}?path={path}&host={host}"
    fun skill(target: SkillUseTarget) =
        "skill/${Uri.encode(target.workspaceId)}/${Uri.encode(target.threadId)}/${Uri.encode(target.toolCallId)}/${Uri.encode(target.name)}" +
            "?path=${Uri.encode(target.path)}&host=${Uri.encode(target.hostId.orEmpty())}"
    const val SECURITY = "settings/security"
    /** One computer's browser sign-ins (Devices → Browser sign-in). */
    const val BROWSER_SIGN_IN = "hosts/signin/{host}"
    fun browserSignIn(hostId: String) = "hosts/signin/${Uri.encode(hostId)}"
    const val CHANGES = "changes/{ws}"
    const val FILES = "files/{ws}"
    /** One changed file of the Changes list: repository root and repo-relative path, each one encoded segment. */
    const val PATCH = "patch/{ws}/{root}/{path}?chat={chat}"
    fun changes(ws: String) = "changes/${Uri.encode(ws)}"
    fun files(ws: String) = "files/${Uri.encode(ws)}"
    /** [chat]: the Changes chat filter, where a Comment on the diff goes first. */
    fun patch(ws: String, root: String, path: String, chat: String? = null) =
        "patch/${Uri.encode(ws)}/${Uri.encode(root)}/${Uri.encode(path)}" + (chat?.let { "?chat=${Uri.encode(it)}" }.orEmpty())
    /** A Files-tab file: root id and root-relative path; `abs` is the informational host path (may be empty). */
    const val WORKSPACE_FILE = "wfile/{ws}/{root}/{path}?abs={abs}"
    fun workspaceFile(ws: String, root: String, path: String, absolute: String) =
        "wfile/${Uri.encode(ws)}/${Uri.encode(root)}/${Uri.encode(path)}?abs=${Uri.encode(absolute)}"
    fun workspace(ws: String) = "workspace/${Uri.encode(ws)}"
    fun thread(ws: String, thread: String, host: String? = null) =
        "thread/${Uri.encode(ws)}/${Uri.encode(thread)}" + (host?.takeIf { it.isNotEmpty() }?.let { "?host=${Uri.encode(it)}" }.orEmpty())
    fun subagent(ws: String, thread: String, refs: List<String>, host: String? = null) =
        "subagent/${Uri.encode(ws)}/${Uri.encode(thread)}/${Uri.encode(encodeSubagentRefs(refs))}" +
            (host?.takeIf { it.isNotEmpty() }?.let { "?host=${Uri.encode(it)}" }.orEmpty())
    fun terminal(ws: String, terminal: String) = "terminal/${Uri.encode(ws)}/${Uri.encode(terminal)}"
    fun newTerminal(ws: String) = "terminal-new/${Uri.encode(ws)}"
    fun file(ws: String, citation: FileCitation, host: String? = null) =
        "file/${Uri.encode(ws)}/${citation.line ?: 0UL}/${citation.end_line ?: 0UL}/${Uri.encode(citation.path)}" +
            (host?.takeIf { it.isNotEmpty() }?.let { "?host=${Uri.encode(it)}" }.orEmpty())
}

/** One companion's full screen, over wherever you are (Back returns there); repeat opens don't stack. */
internal fun androidx.navigation.NavController.openCompanion(id: String) = navigate(Routes.companion(id)) { launchSingleTop = true }
internal fun androidx.navigation.NavController.openCompanion(hostId: String, id: String) =
    navigate(Routes.companion(hostId, id)) { launchSingleTop = true }
internal fun androidx.navigation.NavController.switchCompanion(hostId: String, id: String) {
    val currentRoute = currentDestination?.route
    navigate(Routes.companion(hostId, id)) {
        launchSingleTop = true
        if (currentRoute == Routes.COMPANION || currentRoute == Routes.COMPANION_ON_HOST) {
            popUpTo(currentRoute) { inclusive = true }
        }
    }
}

/**
 * Whether a detail screen shows its ‹ Back: always on one-pane windows; beside the list only when the
 * detail stack is deeper than one entry (the list itself is the way back from the first one). Null
 * outside the shell, where each screen decides.
 */
internal val LocalBackVisible = staticCompositionLocalOf<Boolean?> { null }

/** "workspace · Device" for a chat header, from the device that owns the open route. */
internal val LocalChatContext = staticCompositionLocalOf<(String) -> String?> { { null } }

/** App shell: one chat list over every paired device, and one NavHost for what it opens. */
@Composable
internal fun VerdeApp(hosts: HostsModel, browse: BrowseModel, clock: UiClock = remember { UiClock() },
    lock: AppLockControls? = null, push: PushControls? = null, cache: ViewCache? = null) {
    val hostsState by hosts.state.collectAsState()
    val gitBinding: GitChangesBinding = viewModel(factory = viewModelFactory { initializer { GitChangesBinding(hosts, browse.state) } })
    val gitClient by gitBinding.client.collectAsState()
    VerdeTheme {
        AppearanceSystemBars()
        CompositionLocalProvider(LocalUiClock provides clock, LocalAppLockControls provides lock, LocalGitChangesClient provides gitClient,
            LocalPushControls provides push, LocalModalLayers provides remember { ModalLayers() }) {
            val app = @Composable { if (hostsState.loading) HostsScreen(hosts) else AdaptiveWindow { Shell(hosts, browse, hostsState, cache) } }
            if (lock != null) AppLockGate(lock.model, lock.auth, app) else app()
        }
    }
}

/** Watches every computer's questions and shows the new ones once; [CueState] outlives the screen in [model]. */
@Composable
private fun BoxScope.QuestionCueOverlay(model: AllDevicesModel, devices: DevicesState, screen: String?, onScreen: (NeedsYouItem.Question) -> Boolean,
    topInset: Int, belowBar: Boolean, onAnswer: (NeedsYouItem.Question) -> Unit) {
    val push = LocalPushControls.current
    val pushState = push?.state?.collectAsState()?.value
    val pending by model.cue.collectAsState()
    val visible by rememberUpdatedState(onScreen)
    LaunchedEffect(devices, pushState, screen) {
        model.observeCue(devices, allowed = cueAllowed(pushState, push?.systemAllowed?.invoke() != false)) { visible(it) }
    }
    QuestionCue(pending, onAnswer = { model.clearCue(); onAnswer(it) }, onDismiss = model::clearCue,
        modifier = Modifier.align(Alignment.TopCenter).padding(top = with(LocalDensity.current) { topInset.toDp() } + (if (belowBar) 120.dp else 60.dp), start = 12.dp, end = 12.dp))
}

@Composable
internal fun SyncThreadHostEffect(
    entry: NavBackStackEntry?,
    switchingToCompanionHost: String?,
    onSelectHost: (String) -> Unit,
) {
    val route = entry?.destination?.route
    LaunchedEffect(entry?.id, route) {
        if (route == Routes.THREAD && switchingToCompanionHost == null) {
            val expected = entry?.arguments?.getString("host")?.takeIf { it.isNotEmpty() }
            if (expected != null) onSelectHost(expected)
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun Shell(hosts: HostsModel, browse: BrowseModel, hostsState: HostsState, cache: ViewCache?) {
    val nav = rememberNavController()
    val entry by nav.currentBackStackEntryAsState()
    val route = entry?.destination?.route
    val pairing = hostsState.pairing != null && route == Routes.HOSTS
    val scope = rememberCoroutineScope()
    val browseState by browse.state.collectAsState()
    val manage: ManageModel = viewModel(key = "manage", factory = viewModelFactory { initializer { ManageModel(hosts, browse.state) } })
    val companion: CompanionModel = viewModel(key = "companion", factory = viewModelFactory { initializer { CompanionModel(hosts, browse.state) } })
    val signIn: SignInModel = viewModel(key = "sign-in", factory = viewModelFactory { initializer { SignInModel(hosts) } })
    // The one list: every paired device's own projection, read from its own core.
    val devicesModel: AllDevicesModel = viewModel(key = "all-devices", factory = viewModelFactory { initializer { AllDevicesModel(hosts, cache) } })
    val devicesRaw by devicesModel.state.collectAsState()
    val devices = devicesRaw.copy(networkAvailable = browseState.networkAvailable)
    val context = LocalContext.current
    // Filters aren't navigation: they survive Back, folds and restarts; a removed device resets to All.
    var savedFilter by rememberSaveable(stateSaver = ListFilterSaver) { mutableStateOf(ListFilterPrefs.load(context)) }
    val filter = if (devices.loaded) effectiveFilter(savedFilter, devices.devices) else savedFilter
    LaunchedEffect(filter, devices.loaded) { if (devices.loaded && filter != savedFilter) savedFilter = filter }
    LaunchedEffect(savedFilter) { ListFilterPrefs.save(context, savedFilter) }
    // One saved scroll position and search for the list, whichever pane shows it.
    val listScroll = rememberSaveable(saver = androidx.compose.foundation.lazy.LazyListState.Saver) { androidx.compose.foundation.lazy.LazyListState() }
    var listQuery by rememberSaveable { mutableStateOf("") }
    var listSearching by rememberSaveable { mutableStateOf(false) }
    // "Which device?" for New chat/workspace/terminal under All devices, and Pair a device.
    var devicePick by remember { mutableStateOf<Pair<String, (String) -> Unit>?>(null) }
    var addingDevice by rememberSaveable { mutableStateOf(false) }
    // The device every open route belongs to. A switch made elsewhere never leaves another device's route open.
    var contentHost by rememberSaveable { mutableStateOf(hostsState.active) }
    // When opening a companion on another host over an open thread, remember the thread's host so
    // tapping the sidebar avatar opens the companion on its home without rerouting or popping the thread.
    var pendingReturnHost by rememberSaveable { mutableStateOf<String?>(null) }
    var switchingToCompanionHost by remember { mutableStateOf<String?>(null) }
    fun open(route: String, host: String? = hosts.state.value.active) {
        contentHost = host
        pendingReturnHost = null
        // The list is the root: a jump from it replaces what was open, so Back returns to the list.
        nav.navigate(route) {
            popUpTo(nav.graph.findStartDestination().id) { saveState = false }
            launchSingleTop = true
        }
    }
    fun openOn(host: String, route: String) {
        val now = hosts.state.value
        if (now.active == host && now.pairing == null) open(route, host) else hosts.select(host) { open(route, host) }
    }
    var linkedChatNotice by rememberSaveable { mutableStateOf<String?>(null) }
    /** Opens a crew or linked chat over the current screen, on the machine it runs on; Back returns here. */
    fun openLinkedChat(host: CompanionLinkHost?, ws: String, thread: String, currentHost: String) {
        when (val target = resolveLinkedChat(host, currentHost, devices)) {
            is LinkedChatTarget.Open -> nav.navigate(Routes.thread(ws, thread, target.hostId))
            is LinkedChatTarget.Unavailable -> linkedChatNotice = target.message
        }
    }
    fun pairDevice() {
        val unpaired = hostsState.rows.firstOrNull { it.view?.auth_state == "unpaired" }
        if (unpaired != null) { hosts.showPairing(unpaired.saved.id); open(Routes.HOSTS) } else addingDevice = true
    }
    LaunchedEffect(hostsState.active) {
        val active = hostsState.active
        val curRoute = nav.currentDestination?.route
        val curCompanionHost = if (curRoute == Routes.COMPANION_ON_HOST) nav.currentBackStackEntry?.arguments?.getString("host") else null
        val curThreadHost = if (curRoute == Routes.THREAD || curRoute == Routes.SUBAGENT) nav.currentBackStackEntry?.arguments?.getString("host")?.takeIf { it.isNotEmpty() } else null
        val openingCompanion = switchingToCompanionHost != null && switchingToCompanionHost == active
        val restoringThread = curThreadHost != null && curThreadHost == active
        if (!openingCompanion && !restoringThread && contentHost != active &&
            curRoute !in setOf(Routes.HOME, Routes.HOSTS, Routes.SECURITY, Routes.BROWSER_SIGN_IN, Routes.COMPANIONS, Routes.NEEDS_YOU, Routes.INSIGHTS) && curCompanionHost != active) {
            nav.popBackStack(Routes.HOME, inclusive = false)
        }
        if (openingCompanion) switchingToCompanionHost = null
        contentHost = active
    }
    // Returning Back to a host-tagged thread restores its owning host without ever rerouting it.
    SyncThreadHostEffect(entry, switchingToCompanionHost) { expected ->
        if (hosts.state.value.active != expected) {
            contentHost = expected
            hosts.select(expected)
        }
    }
    // Saved as ids, so an open Rename/Close dialog survives a fold.
    var threadActionKey by rememberSaveable { mutableStateOf<List<String>?>(null) }
    var threadActionThread by remember { mutableStateOf<ThreadSummary?>(null) }
    val threadAction: Pair<ThreadSummary, String>? = threadActionKey?.let { key ->
        val (ws, th, action) = key
        (threadActionThread?.takeIf { it.workspace_id == ws && it.thread_id == th }
            ?: browseState.workspaces?.items?.find { it.workspace_id == ws }?.threads?.find { it.thread_id == th })?.let { it to action }
    }
    fun setThreadAction(value: Pair<ThreadSummary, String>?) {
        threadActionThread = value?.first
        threadActionKey = value?.let { arrayListOf(it.first.workspace_id, it.first.thread_id, it.second) }
    }
    var actionHost by rememberSaveable { mutableStateOf(browseState.hostId) }
    LaunchedEffect(browseState.hostId) { if (actionHost != browseState.hostId) { setThreadAction(null); actionHost = browseState.hostId } }
    // D-14: a notification opens its thread once its host is the selected one, like a list row.
    val companionState by companion.state.collectAsState()
    val needsCards by companion.needsYouCards.collectAsState()
    val unifiedRoster = remember(devices, hostsState.active, companionState, needsCards) {
        buildUnifiedCompanionRoster(devices, hostsState.active, companionState, needsCards)
    }
    val quickAccess = remember(context) { CompanionQuickAccess(context) }
    LaunchedEffect(devices) { quickAccess.reconcile(devices) }
    val favorite = quickAccess.favorite?.let { unifiedRoster.find(it.hostId, it.companionId) }
    var retainedCompanion by remember { mutableStateOf<RetainedSidebarCompanion?>(null) }
    LocalPushControls.current?.let { push ->
        val link by push.links.collectAsState()
        LaunchedEffect(link, hostsState.active, companionState.hostId, companionState.view?.loaded, companionState.view?.supported, companionState.view?.error, unifiedRoster) {
            val target = link ?: return@LaunchedEffect
            val targetHost = devices.devices.find { it.hostId == target.hostId }
            if (targetHost != null && isCompanionHostRevoked(targetHost)) {
                push.consumeLink(target)
                return@LaunchedEffect
            }
            if (target.hostId != hostsState.active) return@LaunchedEffect
            // A push for a companion's own thread (without companionId) waits for that host's companion
            // roster to load so cold starts still route to the companion screen instead of a plain chat.
            val knownInRoster = unifiedRoster.findByThread(target.hostId, target.workspaceId, target.threadId)
            if (target.companionId == null && knownInRoster == null && target.workspaceId == COMPANIONS_WORKSPACE_ID &&
                (companionState.hostId != target.hostId || (companionState.view?.loaded != true && companionState.view?.supported != false && companionState.view?.error == null))) {
                return@LaunchedEffect
            }
            // Cold start: the link can arrive before the NavHost (composed later, in Scaffold's
            // subcomposition) has set its graph; navigating then throws.
            nav.currentBackStackEntryFlow.first()
            push.consumeLink(target)
            // A companion's push (or one for its own chat) opens its full-size screen directly,
            // bypassing the 2+ selectable list.
            open(notificationRouteOnHost(target, unifiedRoster, companionState.companions.orEmpty()), target.hostId)
        }
        PushOptInPrompt(hostsState)
    }
    // A download's notification opens its file's screen, where Retry and Choose are. App lock covers it.
    appDownloads()?.let { downloads ->
        val requested by downloads.requested.collectAsState()
        LaunchedEffect(requested) {
            val id = requested ?: return@LaunchedEffect
            nav.currentBackStackEntryFlow.first()
            val target = downloads.target(id)
            downloads.requestDone(id)
            val (host, file) = target ?: return@LaunchedEffect
            val open = nav.currentBackStackEntry
            val shown = when (open?.destination?.route) {
                Routes.FILE -> open.arguments?.getString("path")
                Routes.WORKSPACE_FILE -> open.arguments?.getString("abs")
                else -> null
            }
            if (shown != file.path || (open?.arguments?.getString("host")?.takeIf { it.isNotEmpty() } ?: hosts.state.value.active) != host)
                nav.navigate(Routes.file(file.workspaceId, FileCitation(file.path), host))
        }
    }
    // The companion is one destination: its full-size chat (`companion/{id}`) in the content area at
    // every width: the whole screen on a phone, the detail pane beside the list on a fold or a wide
    // window. Every entry (avatar, bubble, Companions, a notification) opens that route; nothing
    // opens it as a sheet or a side pane.
    CompanionVisibility(companion)
    val tier = LocalWindowTier.current
    // The user's choice, kept while the window narrows and widens again.
    var sidebarCollapsed by rememberSaveable { mutableStateOf(false) }
    var agentsPanelVisible by remember { mutableStateOf(false) }
    val avatarUp = browseState.hostId != null && !pairing
    val panes = shellPanes(tier, sidebarCollapsed || agentsPanelVisible, mossOpen = false, pairing, LocalWindowWidthDp.current)
    val companionNow = companionSnapshot(companionState, browseState)
    val companionActive = companionNow.active
    val onThreadRoute = route == Routes.THREAD
    val onCompanionThread = onThreadRoute && companionActive != null && companionActive.thread_id.isNotEmpty() &&
        entry?.arguments?.getString("thread") == companionActive.thread_id && entry?.arguments?.getString("ws") == companionActive.workspace_id
    // Any companion's own screen is showing; the active one's when [onActiveCompanionScreen].
    val onCompanionScreen = route == Routes.COMPANION || route == Routes.COMPANION_ON_HOST
    val routeCompanionHost = when (route) {
        Routes.COMPANION_ON_HOST -> entry?.arguments?.getString("host")
        Routes.COMPANION -> contentHost ?: hostsState.active
        else -> null
    }
    val routeCompanionId = if (onCompanionScreen) entry?.arguments?.getString("id") else null
    val onActiveCompanionScreen = onCompanionScreen && companionActive != null && routeCompanionId == companionActive.id &&
        (routeCompanionHost == null || routeCompanionHost == browseState.hostId)
    val bubbleContext = LocalContext.current
    val bubblePrefs = remember(bubbleContext) { BubblePrefs.of(bubbleContext) }
    // Companion voice: one recognizer/TTS for the activity, and the companion chat's model shared
    // by the bubble's hold-to-talk and the sheet.
    val voiceContext = bubbleContext.applicationContext
    val voice: CompanionVoice = viewModel(key = "companion-voice", factory = viewModelFactory { initializer { CompanionVoice(voiceContext) } })
    val targetCompanionHost = if (onCompanionScreen) (routeCompanionHost ?: browseState.hostId) else browseState.hostId
    val transcriptCompanion = if (onCompanionScreen && routeCompanionId != null) {
        (if (companionState.hostId == targetCompanionHost) companionState.companions?.firstOrNull { it.id == routeCompanionId } else null)
            ?: targetCompanionHost?.let { unifiedRoster.find(it, routeCompanionId)?.entry }
            ?: companionActive
    } else companionActive
    val companionTranscript: TranscriptModel? = transcriptCompanion?.takeIf {
        val hostReady = (companionState.available && companionState.hostId == targetCompanionHost) ||
            (targetCompanionHost != null && unifiedRoster.find(targetCompanionHost, it.id) != null)
        hostReady && targetCompanionHost != null && it.workspace_id.isNotEmpty() && it.thread_id.isNotEmpty()
    }?.let { a ->
        val thHost = targetCompanionHost!!
        viewModel<TranscriptModel>(key = "companion:$thHost:${a.workspace_id}:${a.thread_id}",
            factory = viewModelFactory { initializer { TranscriptModel(hosts, browse.state, a.workspace_id, a.thread_id, targetHostId = thHost, directRender = JniCoreBridge::renderQuery) } })
    }
    // Flush any unsent draft immediately when switching companions or hosts so each home stays isolated.
    DisposableEffect(companionTranscript) {
        onDispose { companionTranscript?.composer?.flushDetached() }
    }
    val sidebarDisplay = remember(unifiedRoster, devices, retainedCompanion, hostsState.active, companionActive) {
        resolveSidebarCompanionSelection(unifiedRoster, devices, retainedCompanion, hostsState.active, companionActive)
    }
    LaunchedEffect(sidebarDisplay.retained) { retainedCompanion = sidebarDisplay.retained }
    fun openCompanionTarget(hostId: String, companionId: String, replaceCurrent: Boolean = false) {
        companionTranscript?.composer?.flushNow()
        unifiedRoster.find(hostId, companionId)?.let {
            retainedCompanion = RetainedSidebarCompanion(it.hostId, it.entry.id, it)
        }
        val go = {
            contentHost = hostId
            if (replaceCurrent) nav.switchCompanion(hostId, companionId) else nav.openCompanion(hostId, companionId)
        }
        val now = hosts.state.value
        if (now.active == hostId && now.pairing == null) {
            go()
        } else {
            val curRoute = nav.currentDestination?.route
            if (curRoute != null && curRoute !in setOf(Routes.HOME, Routes.COMPANIONS, Routes.COMPANION, Routes.COMPANION_ON_HOST)) {
                val threadHost = nav.currentBackStackEntry?.arguments?.getString("host")?.takeIf { it.isNotEmpty() }
                pendingReturnHost = threadHost ?: contentHost ?: now.active
            }
            switchingToCompanionHost = hostId
            hosts.select(hostId) { go() }
        }
    }
    /**
     * Sidebar companion avatar tap:
     * - Opens the current/retained companion's chat directly (even when 2+ companions exist).
     * - Falls back to the Companions screen only when no companion is known yet (empty/create or loading).
     */
    fun openSidebarCompanion() {
        companionTranscript?.composer?.flushNow()
        val selected = sidebarDisplay.selected
        if (selected != null) {
            if (!(onCompanionScreen && routeCompanionHost == selected.hostId && routeCompanionId == selected.entry.id)) {
                openCompanionTarget(selected.hostId, selected.entry.id)
            }
            return
        }
        if (route != Routes.COMPANIONS) nav.navigate(Routes.COMPANIONS) { launchSingleTop = true }
    }
    fun openRoster() {
        if (route != Routes.COMPANIONS) nav.navigate(Routes.COMPANIONS) { launchSingleTop = true }
    }
    fun openPin(item: UnifiedCompanionEntry) {
        if (!item.available) {
            devicesModel.retry(item.hostId)
            openRoster()
        } else if (routeCompanionHost != item.hostId || routeCompanionId != item.entry.id) {
            openCompanionTarget(item.hostId, item.entry.id)
        }
    }
    /** Direct open for the active companion (Live call bar / failure recovery). */
    fun openActiveCompanion() {
        val active = companionNow.active
        val host = browseState.hostId
        if (active != null && host != null) {
            if (!onActiveCompanionScreen) openCompanionTarget(host, active.id)
        } else {
            openSidebarCompanion()
        }
    }
    LaunchedEffect(voice, companionTranscript) { voice.attach(companionTranscript) }
    // Real-time voice (phase 2): provider WebSocket from the phone, token minted by the desktop.
    val live: LiveVoice = viewModel(key = "companion-live", factory = viewModelFactory { initializer { LiveVoice(voiceContext, hosts, browse.state, companion) } })
    val liveUi by live.ui.collectAsState()
    var liveStarting by remember { mutableStateOf(false) }
    // Levels change every 20 ms in a call: only the bubble ring and the call bar read them (via
    // lambdas), so the shell itself doesn't recompose at mic rate.
    val liveLevel by live.outputLevel.collectAsState()
    val liveInput by live.inputLevel.collectAsState()
    val liveView by live.voice.collectAsState()
    // Live's full view in the companion sheet (opened from the call bar) and the bar's captions card.
    var liveExpanded by rememberSaveable { mutableStateOf(false) }
    var liveCaptions by rememberSaveable { mutableStateOf(true) }
    // Every call starts with the conversation, not the full view.
    LaunchedEffect(liveUi.active) { if (!liveUi.active) liveExpanded = false }
    SideEffect {
        live.companionTranscript = companionTranscript
        live.snapshot = { companionSnapshot(companion.state.value, browse.state.value) }
        live.workspaceLabel = { ws -> browse.state.value.workspaces?.items?.find { it.workspace_id == ws }?.label }
    }
    LaunchedEffect(liveUi.phase, liveStarting) { voice.suppressed = liveStarting || liveUi.phase != LivePhase.Off }
    val voiceActive by voice.active.collectAsState()
    LaunchedEffect(voice, companionTranscript, voiceActive, liveUi.active, onActiveCompanionScreen) {
        voice.holdFocus(companionTranscript, voiceActive || liveUi.active, onActiveCompanionScreen)
    }
    // Opening another chat stops a reply being read aloud.
    val openThread = entry?.arguments?.getString("thread")
    LaunchedEffect(route, openThread) { if (onThreadRoute && !onCompanionThread) voice.stopSpeaking() }
    val shellLifecycle by androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    val visibleWorkspace = entry?.arguments?.getString("ws")
    val visibleThreadHost = if (route == Routes.THREAD) entry?.arguments?.getString("host")?.takeIf { it.isNotEmpty() } ?: hostsState.active else hostsState.active
    val lastActivePrefs = remember(context) { LastActiveChatPrefs(context) }
    var lastActiveChat by remember(context) { mutableStateOf(lastActivePrefs.load()) }
    val openCompanionId = if (route == Routes.COMPANION || route == Routes.COMPANION_ON_HOST) entry?.arguments?.getString("id") else null
    val openCompanionHost = if (route == Routes.COMPANION_ON_HOST) entry?.arguments?.getString("host") else hostsState.active
    LaunchedEffect(shellLifecycle, route, visibleThreadHost, visibleWorkspace, openThread, openCompanionHost, openCompanionId, unifiedRoster) {
        val host = visibleThreadHost
        VisibleThread.tag = if (shellLifecycle.isAtLeast(androidx.lifecycle.Lifecycle.State.RESUMED) && onThreadRoute &&
            host != null && visibleWorkspace != null && openThread != null) NotificationTags.thread(host, visibleWorkspace, openThread) else null
        if (onThreadRoute && host != null && visibleWorkspace != null && openThread != null) {
            val rec = LastActiveChatRecord(host, visibleWorkspace, openThread, null)
            lastActiveChat = rec
            lastActivePrefs.save(rec)
        } else if (openCompanionHost != null && !openCompanionId.isNullOrEmpty()) {
            val matched = unifiedRoster.find(openCompanionHost, openCompanionId)
            val thread = matched?.entry?.thread_id?.takeIf { it.isNotEmpty() }
            if (matched != null && thread != null) {
                val rec = LastActiveChatRecord(
                    matched.hostId,
                    matched.entry.workspace_id.ifEmpty { COMPANIONS_WORKSPACE_ID },
                    thread,
                    matched.entry.id,
                )
                lastActiveChat = rec
                lastActivePrefs.save(rec)
            }
        }
    }
    val mic = rememberMicPermission()
    LaunchedEffect(shellLifecycle) {
        // A Live call carries on in the background like a phone call (LiveCallService); talk and read-aloud stop.
        if (!shellLifecycle.isAtLeast(androidx.lifecycle.Lifecycle.State.RESUMED)) voice.pause()
    }
    fun toggleLive(companionId: String? = null) {
        if (!live.ui.value.active && !liveStarting) {
            // The recognizer can report an error as pause stops it. Retire that notice before
            // either the permission preview or the real Connecting frame is published.
            voice.suppressed = true
            voice.clearError(); companionTranscript?.composer?.clearNotice()
        }
        when {
            live.ui.value.active -> { liveStarting = false; mic.cancel(); voice.cancel(); live.stop() }
            liveStarting -> { liveStarting = false; mic.cancel(); voice.cancel(); live.stop() }
            // Granting the microphone carries straight on into the call. A7-8: the call bar is set up
            // while the permission dialog is open, so "Connecting…" shows the first frame after it.
            !mic.granted() -> {
                voice.clearError(); companionTranscript?.composer?.clearNotice(); live.dismissError()
                liveStarting = true
                mic.request(
                    onGranted = { if (liveStarting && !live.ui.value.active) { liveStarting = false; voice.pause(); live.start(companionId) } },
                    onDismiss = {
                        if (liveStarting) companionTranscript?.composer?.showNotice("Allow microphone access to start live voice.")
                        liveStarting = false
                    },
                )
            }
            else -> { voice.clearError(); companionTranscript?.composer?.clearNotice(); voice.pause(); live.start(companionId) }
        }
    }
    val talkState by voice.talk.collectAsState()
    val talkLevel by voice.level.collectAsState()
    val talkSpeaking by voice.speaking.collectAsState()
    val talkError by voice.error.collectAsState()
    // Companion conversations stay behind the companion: chat lists leave them out across all hosts.
    val companionThreads = remember(companionState.companions) { companionThreadIds(companionState.companions) }
    val unifiedCompanionThreadKeys = remember(unifiedRoster) { unifiedRoster.companionThreadKeys() }
    // Observe every host even while a phone is showing a chat instead of the list.
    val reviews = remember(context) { ChatReviews(context) }
    val activity = remember(devices, companionThreads, unifiedCompanionThreadKeys) {
        mergedSections(devices, ListFilter(), companionThreads, hiddenByHost = unifiedCompanionThreadKeys)
    }
    LaunchedEffect(devices, activity) {
        if (devices.loaded) {
            val paired = pairedDevices(devices.devices)
            val live = paired.filter { it.synced && it.attention?.loading != true }.map { it.hostId }.toSet()
            reviews.observe(activity.all.filter { it.hostId in live }, paired.map { it.hostId }.toSet())
        }
    }
    // Live's call bar stays up until the call is ended (or a failed one closed), floating over the
    // top of every screen. Dialogs, sheets (the companion's too) and menus are windows over all that:
    // LiveOverModal and LiveOverMenu keep the bar on top of them.
    // S9: the call bar only during a call; a failed call's reason and repair live in the companion
    // sheet, which opens to show them and clears them when it closes.
    val callUp = liveUi.active || liveStarting
    LaunchedEffect(liveUi.active) { if (liveUi.active) liveStarting = false }
    LaunchedEffect(liveUi.phase) {
        // One message: a speech-recognition hiccup from the same attempt isn't shown beside it.
        if (liveUi.phase == LivePhase.Failed) voice.clearError()
        if (liveUi.phase == LivePhase.Failed) openActiveCompanion()
    }
    // The call bar's settings: the companion settings sheet, opened on Live.
    var liveSettings by remember { mutableStateOf(false) }
    val callBarUi: @Composable (Dp) -> Unit = { top ->
        val character = (companionActive?.avatar ?: AvatarSpec())
        LiveCallBar(permissionLiveUi(liveUi, liveStarting), { liveInput }, { liveLevel }, character, companionActive?.name?.ifBlank { null } ?: character.label, liveCaptions,
            onExpand = { liveExpanded = true; openActiveCompanion() },
            onSettings = { liveSettings = true },
            onCaptions = { liveCaptions = !liveCaptions }, onMute = live::toggleMute,
            onEnd = { liveStarting = false; mic.cancel(); voice.cancel(); live.stop() },
            onRetry = { toggleLive() }, onClose = live::dismissError, statusBarHeight = top)
    }
    val currentCallBar = rememberUpdatedState(callBarUi)
    val liveBar = remember { LiveBarHost(currentCallBar) }
    val shellView = LocalView.current
    // The screen's top inset as the docked bar pads it; not safeDrawing, whose keyboard part would
    // recompose the shell as the keyboard animates.
    val statusTop = WindowInsets.systemBars.union(WindowInsets.displayCutout).getTop(LocalDensity.current)
    SideEffect { liveBar.shellRoot = shellView; liveBar.statusTop = statusTop }
    CompositionLocalProvider(LocalLiveBar provides liveBar.takeIf { callUp }) {
    threadAction?.let { (thread, action) ->
        key(browseState.hostId, thread.workspace_id, thread.thread_id, action) {
            ThreadActionDialog(thread, action, manage, onDismiss = { setThreadAction(null) }, onClosed = {
                setThreadAction(null)
                if (entry?.arguments?.getString("thread") == thread.thread_id &&
                    entry?.arguments?.getString("ws") == thread.workspace_id) nav.popBackStack(Routes.HOME, inclusive = false)
            })
        }
    }
    // "started by <Name>" / "↩ Back to <Name>": chats the active companion's crew opened.
    val originCrew = companionState.view?.crew?.links.orEmpty()
    val originIndex by companion.crewIndex.collectAsState()
    // One read once the list loads (not at startup); the core keeps it live on `companions` changes.
    LaunchedEffect(companionState.available, browseState.hostId) { if (companionState.available) companion.refreshCrewIndex() }
    // Named by host, so Back from a chat on another machine finds it again.
    fun openCompanionHere(id: String) { browseState.hostId?.let { nav.openCompanion(it, id) } ?: nav.openCompanion(id) }
    val companionOrigin: (String, String) -> CompanionOrigin? = { ws, thread ->
        // The crew index knows every companion's chats; older hosts only the active one's crew.
        val starter = companionStartedChat(originIndex, ws, thread)?.let { id -> companionState.companions?.firstOrNull { it.id == id } }
            ?: companionActive?.takeIf { it.thread_id != thread && startedByCompanion(originCrew, ws, thread) }
        // Single top: going back and forth between a crew chat and its companion never stacks copies.
        starter?.let { a -> CompanionOrigin(a.displayName, a.avatar) { openCompanionHere(a.id) } }
            // A crew chat of a companion on another machine: only that machine knows it started this one.
            ?: visibleThreadHost?.let { remoteCrewStarter(devices.devices, it, ws, thread) }?.let { (home, a) ->
                CompanionOrigin(a.displayName, a.avatar) {
                    val from = nav.previousBackStackEntry
                    if (from?.destination?.route == Routes.COMPANION_ON_HOST && from.arguments?.getString("host") == home &&
                        from.arguments?.getString("id") == a.id) nav.popBackStack()
                    else openCompanionTarget(home, a.id)
                }
            }
    }
    val companionDirectory = remember(companionState.companions) {
        val list = companionState.companions.orEmpty()
        CompanionDirectory(byId = { id -> list.firstOrNull { it.id == id } }, byThread = { t -> list.firstOrNull { it.thread_id == t } })
    }
    val askedMap by companion.asked.collectAsState()
    val companionAskedChips: (String, String) -> List<CompanionOrigin> = { ws, thread ->
        askedFrom(askedMap, originIndex?.last_asked, ws, thread).mapNotNull { id -> companionState.companions?.firstOrNull { it.id == id } }
            .map { c -> CompanionOrigin(c.displayName, c.avatar) { openCompanionHere(c.id) } }
    }
    // Sheets the companion screen opens over the shell.
    var companionEditing by rememberSaveable { mutableStateOf(false) }
    var companionCreating by rememberSaveable { mutableStateOf(false) }
    var companionCreateInitialHost by rememberSaveable { mutableStateOf<String?>(null) }
    var companionRoutines by rememberSaveable { mutableStateOf(false) }
    val companionOnline = browseState.host?.phase == "ready" && browseState.networkAvailable
    val crewIndex by companion.crewIndex.collectAsState()
    val companionsTab: @Composable () -> Unit = {
        LaunchedEffect(companionState.available) { if (companionState.available) { companion.refreshCrewIndex(); companion.refreshNeedsYou(null) } }
        val pairedList = pairedDevices(devices.devices)
        val unifiedCards = remember(unifiedRoster, browseState.hostId, companionState, companionNow, crewIndex, needsCards) {
            unifiedCompanionCards(unifiedRoster, browseState.hostId, companionState, companionNow, crewIndex, needsCards)
        }
        val canCreateMore = pairedList.any { d -> !isCompanionHostRevoked(d) && (d.companions?.companions?.size ?: 0) < MAX_COMPANIONS }
        CompanionsTabScreen(
            state = companionState,
            cards = unifiedCards,
            onOpen = { id ->
                val host = browseState.hostId
                if (host != null) openCompanionTarget(host, id) else nav.openCompanion(id)
            },
            onNew = {
                companionCreateInitialHost = filter.wsHost ?: filter.device ?: hostsState.active
                companionCreating = true
            },
            onSettings = { companionEditing = true },
            onRetry = {
                companion.refresh()
                devices.devices.forEach { d -> if (!isCompanionHostRevoked(d)) devicesModel.retry(d.hostId) }
            },
            onBack = { nav.popBackStack() },
            roster = unifiedRoster,
            onOpenTarget = { hostId, id -> openCompanionTarget(hostId, id) },
            canCreateMore = canCreateMore,
            quickAccess = quickAccess,
        )
    }
    val mentionCatalog = remember(devices, hostsState.active, companionState) {
        buildMentionCatalog(devices, hostsState.active, companionState)
    }
    /** The other machine a chat named on [hostId]'s screens runs on, if a companion there started it. */
    fun crewHostOf(hostId: String, ws: String, thread: String): CompanionLinkHost? {
        val device = devices.devices.find { it.hostId == hostId }
        val live = companionState.takeIf { it.hostId == hostId }
        return crewChatHost(ws, thread, (live?.view ?: device?.companions)?.crew?.links.orEmpty(),
            originIndex.takeIf { live != null } ?: device?.crewIndex, needsCards.takeIf { live != null })
    }
    val openMentionTarget: (MentionRef, String?) -> Unit = open@{ mention, originHost ->
        val here = originHost?.takeIf { it.isNotEmpty() } ?: browseState.hostId ?: hostsState.active
        // A mention that names no machine can still be a crew chat on another one.
        if (mention.kind == MentionRefKind.chat && mention.host.isNullOrBlank() && here != null) {
            crewHostOf(here, mention.workspace_id, mention.thread_id)?.let { host ->
                openLinkedChat(host, mention.workspace_id, mention.thread_id, here)
                return@open
            }
        }
        val resolved = resolveMentionTarget(
            mention = mention,
            originHostId = here,
            hosts = hosts.state.value.rows,
            devices = devicesModel.state.value.devices,
            roster = unifiedRoster,
        )
        when (resolved) {
            is MentionTarget.Companion -> openCompanionTarget(resolved.hostId, resolved.companionId)
            is MentionTarget.Chat -> {
                val device = devices.devices.find { it.hostId == resolved.hostId }?.takeIf { resolved.hostId != here }
                val blocked = device?.let { resolveLinkedChat(CompanionLinkHost(canonicalHostIdOf(it), it.label), resolved.hostId, devices) }
                if (blocked is LinkedChatTarget.Unavailable) linkedChatNotice = blocked.message
                else openOn(resolved.hostId, Routes.thread(resolved.workspaceId, resolved.threadId, resolved.hostId))
            }
            null -> if (!mention.host.isNullOrBlank()) linkedChatNotice = "It runs on another machine, which isn't paired with this phone."
        }
    }
    var ambiguousFile by remember { mutableStateOf<FileCitationResolution.Ambiguous?>(null) }
    val openCitation: (String?, String, FileCitation) -> Unit = { originHost, originWs, citation ->
        when (val resolved = resolveFileCitation(citation, originHost ?: browseState.hostId, originWs, devicesModel.state.value.devices)) {
            is FileCitationResolution.Direct -> nav.navigate(Routes.file(resolved.workspaceId, citation, resolved.hostId))
            is FileCitationResolution.Ambiguous -> ambiguousFile = resolved
        }
    }
    val openSkillUse: (SkillUseTarget) -> Unit = open@{ target ->
        val owner = target.companionId
        if (owner == null) { nav.navigate(Routes.skill(target)) { launchSingleTop = true }; return@open }
        val host = target.hostId ?: browseState.hostId ?: return@open
        companion.skillRequest = SkillRequest(owner, target.name)
        if (routeCompanionHost != host || routeCompanionId != owner) openCompanionTarget(host, owner)
    }
    // Leaving the companion drops a request it hasn't taken yet.
    LaunchedEffect(route, routeCompanionId) {
        if (route != null && companion.skillRequest?.companionId != routeCompanionId) companion.skillRequest = null
    }
    val appContext = LocalContext.current.applicationContext
    val previews: MediaPreviews = viewModel(factory = viewModelFactory { initializer { MediaPreviews(hosts) { MediaPreviews.isMetered(appContext) } } })
    val mediaPreviews = remember(previews, devices.devices) {
        MediaPreviewHost(previews, devices.devices) { target, citation -> nav.navigate(Routes.file(target.workspaceId, citation, target.hostId)) }
    }
    LaunchedEffect(devices.devices) { devices.devices.forEach { if (it.view?.auth_state in HostsModel.WIPED) previews.forget(it.hostId) } }
    val companionScreen: @Composable (String?, String) -> Unit = { requestedHost, id ->
        val targetHost = requestedHost?.takeIf { it.isNotEmpty() } ?: browseState.hostId.orEmpty()
        val hostProjection = devices.devices.find { it.hostId == targetHost }
        val hostRevoked = targetHost.isNotEmpty() && ((hostProjection != null && isCompanionHostRevoked(hostProjection)) || targetHost in unifiedRoster.revokedHosts)
        val hostMissing = targetHost.isNotEmpty() && devices.loaded && hostProjection == null && hostsState.rows.none { it.saved.id == targetHost }
        LaunchedEffect(targetHost, hostRevoked, hostMissing) {
            if (targetHost.isNotEmpty() && !hostRevoked && !hostMissing && hosts.state.value.active != targetHost) {
                hosts.select(targetHost)
            }
        }
        val canCreateMore = pairedDevices(devices.devices).any { d ->
            !isCompanionHostRevoked(d) && (d.companions?.companions?.size ?: 0) < MAX_COMPANIONS
        }
        CompanionScreen(
            id = id,
            companion = companion,
            browse = browseState,
            snapshot = companionNow,
            transcript = companionTranscript,
            voice = voice,
            onBack = {
                val returnHost = pendingReturnHost ?: nav.previousBackStackEntry?.arguments?.getString("host")?.takeIf { it.isNotEmpty() }
                pendingReturnHost = null
                if (returnHost != null && returnHost != hosts.state.value.active) {
                    contentHost = returnHost
                    hosts.select(returnHost) { nav.popBackStack() }
                } else {
                    nav.popBackStack()
                }
            },
            onOpenChat = { ws, chat -> openLinkedChat(crewHostOf(targetHost, ws, chat), ws, chat, targetHost) },
            onCitation = { ws, citation -> openCitation(targetHost, ws, citation) },
            onMention = { mention -> openMentionTarget(mention, targetHost) },
            onEdit = { companionEditing = true },
            onNewCompanion = { companionCreateInitialHost = targetHost; companionCreating = true },
            onRoutines = { companionRoutines = true },
            live = live,
            liveStarting = liveStarting,
            onLive = { toggleLive(id) },
            liveExpanded = liveExpanded,
            onLiveExpanded = { liveExpanded = it },
            onLiveSettings = { liveSettings = true },
            onRetry = {
                if (targetHost.isNotEmpty()) hosts.retry(targetHost)
                browse.refresh(); companion.refresh(); companionTranscript?.retry()
            },
            onHosts = { nav.navigate(Routes.HOSTS) { launchSingleTop = true } },
            hostId = targetHost,
            hostLabelOverride = hostProjection?.label ?: hostsState.rows.find { it.saved.id == targetHost }?.saved?.label,
            hostRevoked = hostRevoked,
            hostMissing = hostMissing,
            showHostLabel = pairedDevices(devices.devices).size > 1,
            fallbackEntry = unifiedRoster.find(targetHost, id)?.entry,
            device = hostProjection,
            manage = manage,
            roster = unifiedRoster,
            onSwitchCompanion = { nextHost, nextId -> openCompanionTarget(nextHost, nextId, replaceCurrent = true) },
            canAddCompanion = canCreateMore,
        )
    }
    val workspaceNames = remember(browseState.workspaces?.items) { workspaceLabels(browseState.workspaces?.items.orEmpty()) }
    // "workspace · Device" for the open chat's header, from the device that owns it.
    val chatContext: (String) -> String? = { ws ->
        val routeOwner = when (route) {
            Routes.COMPANION_ON_HOST, Routes.THREAD -> entry?.arguments?.getString("host")?.takeIf { it.isNotEmpty() }
            else -> null
        } ?: contentHost ?: hostsState.active
        val owner = devices.devices.find { it.hostId == routeOwner }
        val name = owner?.let { workspaceLabels(it.workspaces?.items.orEmpty())[ws] } ?: workspaceNames[ws]
        listOfNotNull(name, owner?.label?.takeIf { pairedDevices(devices.devices).size > 1 }).joinToString(" · ").ifEmpty { null }
    }
    // One list behind the count, the inbox and the cue, over every computer.
    val signInState by signIn.state.collectAsState()
    var signInNow by remember { mutableLongStateOf(System.currentTimeMillis()) }
    val nextSignInExpiry = signInState.hosts.values.mapNotNull { q ->
        q.data?.takeIf { it.available && it.state == "ready" }?.requests?.minOfOrNull { it.expires_at_ms }
    }.minOrNull()
    LaunchedEffect(nextSignInExpiry) {
        signInNow = System.currentTimeMillis()
        val at = nextSignInExpiry ?: return@LaunchedEffect
        val wait = at - signInNow
        if (wait > 0) kotlinx.coroutines.delay(wait + 50L)
        signInNow = System.currentTimeMillis()
    }
    val needsItems = remember(devices, signInState.hosts, signInNow) { needsYouItems(devices, signInState.hosts, signInNow) }
    val needsCount = needsYouCount(needsItems)
    var needsFocus by rememberSaveable { mutableStateOf<String?>(null) }
    fun openNeedsYou(key: String? = null) {
        needsFocus = key
        if (route != Routes.NEEDS_YOU) nav.navigate(Routes.NEEDS_YOU) { launchSingleTop = true }
    }
    // Kept while the count stays, so the headers that show it don't recompose with the shell.
    val openNeeds by rememberUpdatedState<() -> Unit> { openNeedsYou() }
    val needsYouState = remember(needsCount) { NeedsYouState(needsCount) { openNeeds() } }
    val questionDetails: (QuestionInbox, ChatQuestionCard) -> Unit = details@{ inbox, card ->
        val device = devices.devices.find { it.inbox === inbox && card in it.questions } ?: return@details
        val host = device.hostId
        val owner = card.companionId ?: unifiedRoster.findByThread(host, card.workspace_id, card.contextThread)?.entry?.id
        inbox.context.value = card
        if (owner != null) {
            if (routeCompanionHost != host || routeCompanionId != owner) openCompanionTarget(host, owner)
        } else if (!onThreadRoute || contentHost != host || entry?.arguments?.getString("thread") != card.contextThread ||
            entry?.arguments?.getString("ws") != card.workspace_id) {
            openOn(host, Routes.thread(card.workspace_id, card.contextThread, host))
        }
    }
    CompositionLocalProvider(LocalQuestionDetails provides questionDetails, LocalHiddenThreads provides companionThreads, LocalWorkspaceLabels provides workspaceNames,
        LocalCompanionDirectory provides companionDirectory, LocalChatContext provides chatContext, LocalMediaPreviews provides mediaPreviews,
        LocalOpenSkillUse provides openSkillUse) {
    // The optional bubble floats only over the phone list, never over the keyboard or a dialog.
    val topLevel = route == Routes.HOME
    val imeUp = WindowInsets.isImeVisible
    val bubbleShown = companionState.available && !bubblePrefs.hidden && !pairing && !tier.docked && topLevel &&
        !onCompanionThread && !hostsState.loading && !imeUp && threadAction == null
    // The open chat shows its own approval pill, so its need isn't announced again over it.
    val openChatKey = if (onThreadRoute) entry?.arguments?.let { a ->
        val ws = a.getString("ws"); val th = a.getString("thread")
        if (ws != null && th != null) chatKey(ws, th) else null } else null
    // The avatar: in the list's header, and in the top bar of whatever a phone shows instead of the list.
    val favoriteOpen = favorite != null && routeCompanionHost == favorite.hostId && routeCompanionId == favorite.entry.id
    val headerShown = avatarUp && panes.sidebar == SidebarMode.Hidden && (!topLevel || tier.docked) && route != null &&
        !onCompanionThread && (!onCompanionScreen || (favorite != null && !favoriteOpen)) && !hostsState.loading
    val listAvatarShown = avatarUp && !hostsState.loading
    val selectedSidebarEntry = sidebarDisplay.selected
    val companionCharacter = selectedSidebarEntry?.entry?.avatar ?: AvatarSpec()
    val companionName = selectedSidebarEntry?.entry?.displayName ?: companionCharacter.label
    val sidebarNeedsCount = needsCount
    val sidebarOnline = selectedSidebarEntry?.available ?: (unifiedRoster.entries.any { it.available } || (browseState.host?.phase == "ready" && browseState.networkAvailable))
    val sidebarWorking = selectedSidebarEntry?.let { it.hostId == browseState.hostId && companionNow.isWorking } ?: companionNow.isWorking
    val companionPoseNow = avatarStateOf(sidebarOnline, sidebarNeedsCount > 0 || (selectedSidebarEntry?.hostId == browseState.hostId && companionNow.asking), sidebarWorking)
    val bubbleLive = if (liveView?.supported == false) null else BubbleLive(liveUi.active, { maxOf(liveLevel, liveInput) }, { toggleLive() })
    val bubbleTalk = if (!voice.available || liveUi.active) null else BubbleTalk(talkState, talkLevel, talkSpeaking, talkError,
        start = {
            val model = companionTranscript
            when {
                // No conversation yet: the companion's screen sets one up first.
                model == null -> { openActiveCompanion(); false }
                !mic.granted() -> { mic.request(); false }
                else -> { voice.press(model, liveDraft = false); true }
            }
        },
        move = voice::move, release = voice::release, cancel = voice::cancel,
        stopSpeaking = voice::stopSpeaking, clearError = voice::clearError)
    val bubbleChip = rememberBubbleChip(bubbleShown || ((headerShown || listAvatarShown) && !onActiveCompanionScreen), browseState.hostId, companionName, companionNow.needKeys,
        companionNow.companionThread?.takeIf { !activeTurn(it.status) }?.last_activity_at_ms,
        { companionActive?.let { companion.latestReply(it.workspace_id, it.thread_id) } }, bubbleTalk,
        quietKeys = openChatKey?.let(::setOf).orEmpty())
    val sidebarEntryOpened = if (selectedSidebarEntry != null) {
        onCompanionScreen && routeCompanionHost == selectedSidebarEntry.hostId && routeCompanionId == selectedSidebarEntry.entry.id
    } else {
        route == Routes.COMPANIONS
    }
    // A pinned face is never a proxy for another companion's voice, live call or notification.
    val pins = quickAccess.pins.mapNotNull { unifiedRoster.find(it.hostId, it.companionId) }
    val showPins = listAvatarShown && pins.isNotEmpty() && (tier.docked || quickAccess.showOnPhone)
    val switcherAnchor = favorite ?: selectedSidebarEntry
    val canAddFromSidebar = pairedDevices(devices.devices).any { d ->
        !isCompanionHostRevoked(d) && (d.companions?.companions?.size ?: 0) < MAX_COMPANIONS
    }
    val hostCrews = remember(devices.devices, browseState.hostId, companionState.view?.crew) {
        buildMap {
            devices.devices.forEach { d -> d.companions?.crew?.let { put(d.hostId, it) } }
            val activeHost = browseState.hostId
            val activeCrew = companionState.view?.crew
            if (activeHost != null && activeCrew != null) put(activeHost, activeCrew)
        }
    }
    val hostCrewIndices = remember(devices.devices, browseState.hostId, crewIndex) {
        buildMap {
            devices.devices.forEach { d -> d.crewIndex?.let { put(d.hostId, it) } }
            val activeHost = browseState.hostId
            if (activeHost != null && crewIndex != null) put(activeHost, crewIndex!!)
        }
    }
    val sidebarSwitcher = switcherAnchor?.let { anchor ->
        SidebarCompanionSwitcher(
            items = buildCompanionSwitcherItems(
                roster = unifiedRoster,
                currentHostId = anchor.hostId,
                currentEntry = anchor.entry,
                currentHostLabel = anchor.hostLabel,
                fallbackCompanions = companionState.companions.orEmpty(),
                currentAvailable = anchor.available,
                activeCrew = hostCrews[anchor.hostId],
                crewIndex = hostCrewIndices[anchor.hostId],
                hostCrews = hostCrews,
                hostCrewIndices = hostCrewIndices,
            ),
            canAdd = canAddFromSidebar,
            onSelect = { hostId, companionId -> openCompanionTarget(hostId, companionId) },
            onAddNew = {
                companionCreateInitialHost = anchor.hostId.ifEmpty { hostsState.active }
                companionCreating = true
            },
            onSettings = { companionEditing = true },
        )
    }
    fun avatarState(switcher: SidebarCompanionSwitcher? = null) = if (favorite != null) {
        val ownsVoice = favorite.hostId == browseState.hostId && companionActive?.id == favorite.entry.id && !onCompanionScreen
        val working = ownsVoice && companionNow.isWorking
        val ring = companionAvatarRing(
            companionId = favorite.entry.id,
            workspaceId = favorite.entry.workspace_id,
            threadId = favorite.entry.thread_id,
            crew = hostCrews[favorite.hostId],
            crewIndex = hostCrewIndices[favorite.hostId],
        )
        CompanionDockState(
            name = favorite.entry.displayName, character = favorite.entry.avatar,
            pose = avatarStateOf(favorite.available, favorite.needsYou > 0, working),
            count = favorite.needsYou, running = working, chip = BubbleChip(null) {},
            talk = bubbleTalk.takeIf { ownsVoice && favorite.available },
            live = bubbleLive.takeIf { ownsVoice && favorite.available },
            opened = favoriteOpen, onToggle = { openPin(favorite) }, favoriteHost = favorite.hostLabel,
            switcher = switcher,
            avatarRing = ring,
        )
    } else {
        val ring = selectedSidebarEntry?.let { entry ->
            companionAvatarRing(
                companionId = entry.entry.id,
                workspaceId = entry.entry.workspace_id,
                threadId = entry.entry.thread_id,
                crew = hostCrews[entry.hostId],
                crewIndex = hostCrewIndices[entry.hostId],
            )
        } ?: companionActive?.let { active ->
            companionAvatarRing(
                companionId = active.id,
                workspaceId = active.workspace_id,
                threadId = active.thread_id,
                crew = companionState.view?.crew,
                crewIndex = crewIndex,
            )
        } ?: CompanionAvatarRing.`none`
        CompanionDockState(
            name = companionName,
            character = companionCharacter,
            pose = companionPoseNow,
            count = sidebarNeedsCount,
            running = sidebarWorking,
            chip = bubbleChip,
            talk = bubbleTalk.takeIf { selectedSidebarEntry != null && selectedSidebarEntry.available },
            live = bubbleLive.takeIf { selectedSidebarEntry != null && selectedSidebarEntry.available },
            opened = sidebarEntryOpened,
            onToggle = ::openSidebarCompanion,
            failed = if (selectedSidebarEntry == null || selectedSidebarEntry.hostId == browseState.hostId) companionNow.failed else 0,
            rosterCount = if (selectedSidebarEntry != null) 1 else 0,
            switcher = switcher,
            avatarRing = ring,
        )
    }
    val headerState = if (headerShown && sidebarDisplay.showAvatar) avatarState() else null
    val listAvatar = if (listAvatarShown && !showPins && sidebarDisplay.showAvatar) avatarState(switcher = sidebarSwitcher) else null
    // ---- The list's actions, each routed to the device that owns it ----
    val paired = pairedDevices(devices.devices)
    /** Runs [action] on the device the filter names, the only device, or the one the user picks. */
    fun onDevice(title: String, action: (String) -> Unit) {
        val host = filter.wsHost ?: filter.device ?: paired.singleOrNull()?.hostId
        if (host != null) action(host) else devicePick = title to action
    }
    fun workspaceOn(host: String): String? = filter.wsId?.takeIf { filter.wsHost == host }
        ?: mostRecentOpenWorkspace(devices.devices.find { it.hostId == host }?.workspaces?.items.orEmpty())?.workspace_id
    val settings = LocalAppLockControls.current?.let { { open(Routes.SECURITY) } }
    val listActions = ChatListActions(
        onOpenChat = { row -> openOn(row.hostId, Routes.thread(row.workspaceId, row.threadId, row.hostId)) },
        onRetry = devicesModel::retry,
        onNewChat = {
            val ws = filter.wsId
            val host = filter.wsHost
            if (host != null && ws != null) openOn(host, ManageRoutes.newChat(ws))
            else onDevice("New chat on which device?") { h -> openOn(h, ManageRoutes.newChat(null)) }
        },
        onChanges = { h, ws -> openOn(h, Routes.changes(ws)) },
        onFiles = { h, ws -> openOn(h, Routes.files(ws)) },
        onWorkspace = { h, ws -> openOn(h, Routes.workspace(ws)) },
        onNewWorkspace = { onDevice("New workspace on which device?") { h -> openOn(h, ManageRoutes.ADD_WORKSPACE) } },
        onPairDevice = ::pairDevice,
        onManageDevices = { open(Routes.HOSTS) },
        onHistory = {
            val host = filter.wsHost ?: filter.device ?: hostsState.active ?: paired.firstOrNull()?.hostId
            if (host != null) openOn(host, ManageRoutes.HISTORY)
        },
        onNewTerminal = { onDevice("New terminal on which device?") { h -> workspaceOn(h)?.let { openOn(h, Routes.newTerminal(it)) } } },
        onSettings = settings,
        onInsights = { open(Routes.INSIGHTS) },
        // Every companion across connected devices, full size, from ⋯.
        onCompanions = if (quickAccess.pins.isNotEmpty() || unifiedRoster.anySupported || unifiedRoster.entries.isNotEmpty() || unifiedRoster.anyLoading || companionState.available)
            ::openRoster else null,
        onPinChat = { row, pinned -> manage.pinThread(row.hostId, row.workspaceId, row.threadId, pinned) },
        onReviewChat = { row, reviewedAtMs -> manage.reviewThread(row.hostId, row.workspaceId, row.threadId, reviewedAtMs) },
    )
    val docked = tier.docked
    val cardWork by devicesModel.cardWork.collectAsState()
    val needsInbox: @Composable () -> Unit = {
        NeedsYouScreen(devices, needsItems, NeedsYouActions(
            onOpenQuestion = questionDetails,
            onOpenChat = { item, ws, thread ->
                // A crew chat can run on another computer than the companion that shows its card.
                val on = (item as? NeedsYouItem.Card)?.card?.host
                when (val target = resolveLinkedChat(on, item.device.hostId, devices)) {
                    is LinkedChatTarget.Open -> openOn(target.hostId, Routes.thread(ws, thread, target.hostId))
                    is LinkedChatTarget.Unavailable -> linkedChatNotice = target.message
                }
            },
            onOpenHost = { device ->
                val entry = device.companions?.companions.orEmpty().let { all -> all.maxByOrNull { it.needs_you } }
                if (entry != null) openCompanionTarget(device.hostId, entry.id) else openRoster()
            },
            onResolve = devicesModel::resolveCard,
            onOpenSignIn = { hostId, requestId -> signIn.open(SignInOpen(hostId = hostId, requestId = requestId)) },
            onRetry = { devicesModel.retry(it.hostId); signIn.refresh(it.hostId) },
        ), onBack = { nav.popBackStack() }, work = cardWork, focus = needsFocus, onFocused = { needsFocus = null })
    }
    /** The card, or the chat it belongs to, is what the user is looking at. */
    val cueOnScreen: (NeedsYouItem.Question) -> Boolean = { item ->
        val card = item.card
        val host = item.device.hostId
        val a = entry?.arguments
        when (route) {
            Routes.NEEDS_YOU -> true
            Routes.THREAD -> (visibleThreadHost == host && a?.getString("thread") == card.contextThread) ||
                (visibleThreadHost == host && card.source?.let { it.runtime_id.isNullOrBlank() && it.thread_id == a?.getString("thread") } == true)
            Routes.COMPANION, Routes.COMPANION_ON_HOST -> routeCompanionHost == host && card.companionId != null && routeCompanionId == card.companionId
            // The phone's list starts with the questions themselves.
            Routes.HOME -> !docked && filter == ListFilter() && !listSearching && listScroll.firstVisibleItemIndex == 0
            else -> false
        }
    }
    val selectedKey = if (onThreadRoute && docked) entry?.arguments?.let { a ->
        val host = a.getString("host")?.takeIf { it.isNotEmpty() } ?: contentHost
        "$host/${a.getString("ws")}/${a.getString("thread")}"
    } else null
    val chatList: @Composable (Modifier, (() -> Unit)?) -> Unit = { modifier, onCollapse ->
        // Back closes the search before it leaves the list.
        androidx.activity.compose.BackHandler(enabled = listSearching) {
            listSearching = false; listQuery = ""
        }
        ChatListScreen(devices, filter, { savedFilter = it }, listScroll, listQuery, { listQuery = it }, listSearching, { listSearching = it },
            listActions, companion = listAvatar, selected = selectedKey, onCollapse = onCollapse, hidden = companionThreads,
            hiddenByHost = unifiedCompanionThreadKeys, modifier = modifier, reviews = reviews, activity = activity,
            needsYou = needsYouState,
            pinRow = if (showPins) ({ CompanionPinRow(pins, quickAccess.favorite, ::openPin, ::openRoster) }) else null)
    }
    // A6-2: when no control has focus (a tap on the transcript, a closed dialog), the shell itself
    // holds it, so a stray Space or Enter does nothing instead of giving the first control (Back,
    // the list's first chip) focus and pressing it. Tab still moves on to the first control.
    val shellFocus = remember { ShellFocus(scope) }
    val contentFocus = remember { androidx.compose.ui.focus.FocusRequester() }
    val bubbleFocus = remember { androidx.compose.ui.focus.FocusRequester() }
    val agentsBackDispatcher = androidx.activity.compose.LocalOnBackPressedDispatcherOwner.current?.onBackPressedDispatcher
    val inputMode = androidx.compose.ui.platform.LocalInputModeManager.current
    var shellHolds by remember { mutableStateOf(false) }
    var shellHasFocus by remember { mutableStateOf(false) }
    LaunchedEffect(shellFocus) { shellFocus.requestFocus() }
    // Navigation can dispose the composer's focused node while the parking target is disabled.
    // Park again on the list so Android doesn't spend the next Tab entering the view.
    LaunchedEffect(route) { if (topLevel) shellFocus.requestFocus() }
    val parkTouch = remember(shellFocus) { { shellFocus.requestFocus() } }
    // Beside the list, a detail's ‹ shows only once there is more than one entry to go back through.
    val backVisible = !docked || nav.previousBackStackEntry?.destination?.route != Routes.HOME
    Box(Modifier.fillMaxSize().focusRequester(shellFocus.requester)
        .focusProperties { canFocus = shellFocus.parked }
        .onFocusChanged { shellHolds = it.isFocused; shellHasFocus = it.hasFocus }
        .onPreviewKeyEvent { event ->
            // Touch parks focus on the shell; Escape must still close the visible agents panel.
            if (agentsPanelVisible && event.key == Key.Escape && event.type == androidx.compose.ui.input.key.KeyEventType.KeyDown) {
                agentsBackDispatcher?.onBackPressed()
                return@onPreviewKeyEvent true
            }
            // A7-3: the first Tab after a touch (the shell holds focus) goes to the first control.
            if ((shellHolds || shellFocus.pendingPark || !shellHasFocus) && event.key == Key.Tab && event.type == androidx.compose.ui.input.key.KeyEventType.KeyDown) {
                @OptIn(androidx.compose.ui.ExperimentalComposeUiApi::class)
                // Request a real region, not Enter on the parking target (which can stay empty).
                inputMode.requestInputMode(androidx.compose.ui.input.InputMode.Keyboard)
                shellFocus.release()
                runCatching { contentFocus.requestFocus() }
                return@onPreviewKeyEvent true
            }
            // Enter would otherwise "enter" the shell and land on its first control.
            shellHolds && event.key in setOf(Key.Enter, Key.NumPadEnter, Key.Spacebar, Key.DirectionCenter)
        }
        .focusTarget()) {
        val sidebarToggle = if (docked && !pairing) {
            SidebarToggleState(
                visible = panes.sidebar == SidebarMode.Full,
                onToggle = {
                    if (panes.sidebar == SidebarMode.Full) {
                        sidebarCollapsed = true
                    } else {
                        if (agentsPanelVisible) agentsBackDispatcher?.onBackPressed()
                        sidebarCollapsed = false
                    }
                },
            )
        } else null
        AdaptiveShellFrame(panes,
            sidebar = { chatList(Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Start + WindowInsetsSides.Vertical))) { sidebarCollapsed = true } },
            moss = {}) {
        Scaffold(contentWindowInsets = contentWindowInsets(tier, panes)) { padding ->
            Box(Modifier.padding(padding).consumeWindowInsets(padding)
                .then(if (topLevel) Modifier.dismissKeyboardOnTouch(parkTouch) else Modifier).focusRequester(contentFocus)) {
                CompositionLocalProvider(LocalAgentsPanelVisible provides { agentsPanelVisible = it }, LocalWorkspaceMenu provides null,
                    LocalSidebarToggle provides sidebarToggle, LocalNewChat provides listActions.onNewChat,
                    // The list beside the content has the button; anywhere else the open screen's header does.
                    LocalNeedsYou provides needsYouState.takeIf { !pairing && panes.sidebar != SidebarMode.Full },
                    LocalCompanionHeader provides headerState, LocalShellFocus provides shellFocus,
                    LocalMentionCatalog provides mentionCatalog,
                    LocalCompanionMentions provides companionState.companions.orEmpty(), LocalCompanionOrigin provides companionOrigin,
                    LocalCompanionAsk provides (if (companionState.available) companion::ask else null), LocalCompanionAsked provides companionAskedChips,
                    LocalBubbleReserve provides (if (bubbleShown) BUBBLE_RESERVE else 0.dp), LocalBackVisible provides backVisible) {
                    Graph(nav, hosts, browse, manage, signIn, devices.devices, devices.networkAvailable, companionsTab, companionScreen,
                        openCitation = openCitation,
                        openMention = openMentionTarget,
                        openAgent = { agent, host -> openLinkedChat(agent.host, agent.workspace_id, agent.local_thread_id, host) },
                        // The list is the root on one-pane windows; beside it, the empty detail.
                        needsYou = needsInbox,
                        home = { if (docked) DetailPlaceholder() else chatList(Modifier, null) },
                        onUse = { nav.popBackStack(Routes.HOME, inclusive = false) }) { thread, action -> setThreadAction(thread to action) }
                }
                // The overlay is the last content control. Insets are already consumed, so its
                // screen position stays unchanged.
                if (companionState.available) CompanionBubbleLayer(bubbleShown, bubbleChip, companionName, companionCharacter, companionPoseNow,
                    sidebarNeedsCount, companionNow.isWorking, bubbleTalk, bubbleLive, failed = companionNow.failed,
                    windowPadding = padding,
                    focusModifier = Modifier.focusRequester(bubbleFocus),
                    onOpen = ::openActiveCompanion)
            }
        }
        }
        // New questions, below the open screen's header. It is composed over the content but takes no focus.
        QuestionCueOverlay(devicesModel, devices, screen = entry?.id, onScreen = cueOnScreen, topInset = statusTop, belowBar = callUp) { openNeedsYou(it.key) }
        // Last, so it floats above every screen and the bubble.
        if (callUp) LiveShellBar(liveBar, statusTop)
    }
    }
    if (liveSettings) CompanionSettingsSheet(companion, manage, browseState, voice, live, companionTranscript, focusLive = true) { liveSettings = false }
    if (companionEditing || companionCreating) CompanionSettingsSheet(companion, manage, browseState, voice, live, companionTranscript,
        startAdding = companionCreating,
        devices = devices,
        initialCreateHostId = companionCreateInitialHost ?: hostsState.active,
        onCreatedOnHost = { createdHost, createdId ->
            companionEditing = false; companionCreating = false; companionCreateInitialHost = null
            if (!createdId.isNullOrEmpty()) {
                if (createdHost.isNotEmpty()) openCompanionTarget(createdHost, createdId) else nav.openCompanion(createdId)
            }
        }) { companionEditing = false; companionCreating = false; companionCreateInitialHost = null }
    if (companionRoutines) companionNow.active?.let { a ->
        ScheduledSheet(companion, manage, browseState, a, onOpenChat = { ws, chat -> companionRoutines = false; open(Routes.thread(ws, chat, hostsState.active)) },
            onDismiss = { companionRoutines = false })
    }
    devicePick?.let { (title, action) -> DevicePickerDialog(title, devices, onPick = { devicePick = null; action(it) }) { devicePick = null } }
    linkedChatNotice?.let { message -> LinkedChatUnavailableDialog(message) { linkedChatNotice = null } }
    ambiguousFile?.let { choice ->
        AmbiguousFileHostDialog(
            citation = choice.citation,
            candidates = choice.candidates,
            onPick = { picked ->
                ambiguousFile = null
                nav.navigate(Routes.file(picked.workspaceId, choice.citation, picked.hostId))
            },
            onDismiss = { ambiguousFile = null },
        )
    }
    hostsState.openLinkSlug?.let { slug ->
        key(slug) {
            OpenLinkSheet(slug, hostsState, manage, onDismiss = { hosts.showOpenLink(null) },
                onPair = { hosts.showOpenLink(null); pairDevice() },
                onOpened = { host, link ->
                    hosts.showOpenLink(null)
                    openOn(host, Routes.thread(link.workspace_id, link.local_thread_id, host))
                })
        }
    }
    hostsState.pendingShare?.let { batch ->
        key(batch.id) {
            ShareTargetSheet(
                batch = batch,
                hosts = hosts,
                devices = devices,
                roster = unifiedRoster,
                lastActive = lastActiveChat,
                onSent = { dest ->
                    val rec = LastActiveChatRecord(dest.hostId, dest.workspaceId, dest.threadId, dest.companionId)
                    lastActiveChat = rec
                    lastActivePrefs.save(rec)
                    hosts.showPendingShare(null)
                    if (dest.companionId != null) {
                        openCompanionTarget(dest.hostId, dest.companionId)
                    } else {
                        openOn(dest.hostId, Routes.thread(dest.workspaceId, dest.threadId, dest.hostId))
                    }
                },
                onDismiss = { hosts.showPendingShare(null) },
            )
        }
    }
    if (addingDevice) AddHostDialog(onAdd = { hosts.add(it); open(Routes.HOSTS) }, onDismiss = { addingDevice = false })
    SignInPrompts(signIn, hostsState)
    }
}

/** "Which device?" for work that has to start somewhere: New chat, New workspace, New terminal. */
@Composable
private fun DevicePickerDialog(title: String, devices: DevicesState, onPick: (String) -> Unit, onDismiss: () -> Unit) {
    AlertDialog(onDismissRequest = onDismiss, title = { LiveOverModal(); Text(title) },
        text = { Column {
            pairedDevices(devices.devices).forEach { d ->
                val status = deviceStatus(d, devices.networkAvailable)
                ListItem(headlineContent = { Text(d.label) }, supportingContent = { Text(deviceStatusLabel(status, d.hasData)) },
                    colors = ListItemDefaults.colors(containerColor = androidx.compose.ui.graphics.Color.Transparent),
                    modifier = Modifier.clickable(role = androidx.compose.ui.semantics.Role.Button) { onPick(d.hostId) }
                        .pointerHoverIcon(androidx.compose.ui.input.pointer.PointerIcon.Hand).testTag("pick-device-${d.hostId}"))
            }
        } },
        confirmButton = {}, dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } })
}

private val CHAT_ROUTES = setOf(Routes.THREAD, Routes.COMPANION, Routes.COMPANION_ON_HOST)

private fun AnimatedContentTransitionScope<NavBackStackEntry>.betweenChats() =
    initialState.destination.route in CHAT_ROUTES && targetState.destination.route in CHAT_ROUTES

/**
 * A chat's or companion's destination. Opening one from the other, the new screen fades in over the old
 * one; going back, the leaving screen fades out over it. The screen underneath doesn't fade (a plain
 * crossfade shows both half-transparent). Null: the default everywhere else.
 */
private fun NavGraphBuilder.chatComposable(route: String, arguments: List<NamedNavArgument> = emptyList(),
    content: @Composable (NavBackStackEntry) -> Unit) = composable(route, arguments,
    // Not None: an exit with nothing to animate would drop the old screen before the new one covers it.
    exitTransition = { if (betweenChats()) fadeOut(tween(CHAT_FADE_MS), targetAlpha = .99f) else null },
    enterTransition = { if (betweenChats()) fadeIn(tween(CHAT_FADE_MS)) else null },
    popEnterTransition = { if (betweenChats()) EnterTransition.None else null },
    popExitTransition = { if (betweenChats()) fadeOut(tween(CHAT_FADE_MS)) else null }) { content(it) }

private const val CHAT_FADE_MS = 300

/**
 * The shell's header state follows the screen on top. The one leaving keeps what it showed ([live]
 * false), or its companion and Back would vanish the moment the other opens, mid-fade.
 */
@Composable
internal fun HeldChatHeader(live: Boolean, content: @Composable () -> Unit) {
    val companion = LocalCompanionHeader.current
    val backVisible = LocalBackVisible.current
    val held = remember { arrayOf<Any?>(companion, backVisible) }
    if (live) { held[0] = companion; held[1] = backVisible }
    CompositionLocalProvider(LocalCompanionHeader provides held[0] as CompanionDockState?, LocalBackVisible provides held[1] as Boolean?, content = content)
}

@Composable
private fun Graph(nav: NavHostController, hosts: HostsModel, browse: BrowseModel, manage: ManageModel, signIn: SignInModel,
    devices: List<DeviceProjection>,
    networkAvailable: Boolean,
    companionsTab: @Composable () -> Unit, companionScreen: @Composable (String?, String) -> Unit,
    openCitation: (String?, String, FileCitation) -> Unit,
    openMention: (MentionRef, String?) -> Unit,
    openAgent: (agent: ChatLinkedAgent, currentHost: String) -> Unit,
    needsYou: @Composable () -> Unit,
    home: @Composable () -> Unit, onUse: () -> Unit,
    onThreadAction: (ThreadSummary, String) -> Unit) {
    val openPane: (Pane) -> Unit = { pane ->
        val thread = pane.thread_id
        val terminal = pane.terminal_id
        if (pane.kind == "chat" && thread != null) nav.navigate(Routes.thread(pane.workspace_id, thread, browse.state.value.hostId))
        else if (pane.kind == "terminal" && terminal != null) nav.navigate(Routes.terminal(pane.workspace_id, terminal))
    }
    val openThread: (ThreadSummary) -> Unit = { nav.navigate(Routes.thread(it.workspace_id, it.thread_id, browse.state.value.hostId)) }
    val openWorkspace: (String) -> Unit = { nav.navigate(Routes.workspace(it)) }
    val showHosts: () -> Unit = { nav.navigate(Routes.HOSTS) { launchSingleTop = true } }
    val openFile: (String, FileCitation) -> Unit = { ws, citation -> openCitation(null, ws, citation) }
    val openAsked: (String, String) -> Unit = { ws, thread -> nav.navigate(Routes.thread(ws, thread, browse.state.value.hostId)) }
    val pair: () -> Unit = {
        browse.state.value.hostId?.let { id -> if (browse.state.value.row?.view?.auth_state != "signing_out") hosts.showPairing(id) }
        showHosts()
    }
    val back: () -> Unit = { nav.popBackStack() }
    // Between a chat and a companion the screen on top fades over the other, which stays as it was:
    // the companion's icon, in the same place in both, then never dims or blinks. System animations
    // off (animator scale 0) makes this instant, like every other screen change.
    val onTop by nav.currentBackStackEntryAsState()
    val chatScreen: @Composable (NavBackStackEntry, @Composable () -> Unit) -> Unit = { entry, screen ->
        HeldChatHeader(live = onTop?.id == entry.id) { Box(Modifier.fillMaxSize().background(VerdeColors.Background)) { screen() } }
    }
    NavHost(nav, startDestination = Routes.HOME) {
        composable(Routes.HOME) { home() }
        // Older saved stacks may still name these; they open the same list's pieces.
        composable(Routes.WORKSPACES) {
            Column(Modifier.fillMaxSize()) {
                VerdeTopBar(title = { Text("Workspaces") }, navigationIcon = { BackButton(back) })
                WorkspacesScreen(browse, openWorkspace, showHosts, pair, onHistory = { nav.navigate(ManageRoutes.HISTORY) }) { nav.navigate(ManageRoutes.ADD_WORKSPACE) }
            }
        }
        composable(Routes.COMPANIONS) { companionsTab() }
        composable(Routes.NEEDS_YOU) { needsYou() }
        chatComposable(Routes.COMPANION) { entry -> chatScreen(entry) { companionScreen(null, entry.arguments?.getString("id").orEmpty()) } }
        chatComposable(Routes.COMPANION_ON_HOST) { entry ->
            chatScreen(entry) { companionScreen(entry.arguments?.getString("host"), entry.arguments?.getString("id").orEmpty()) }
        }
        composable(Routes.HOSTS) {
            val security = LocalAppLockControls.current?.let { { nav.navigate(Routes.SECURITY) { launchSingleTop = true } } }
            val signIns by signIn.state.collectAsState()
            HostsScreen(hosts, onUse = onUse, onSecurity = security, onBack = back, signIns = signIns,
                onBrowserSignIn = { nav.navigate(Routes.browserSignIn(it)) { launchSingleTop = true } })
        }
        composable(Routes.BROWSER_SIGN_IN) { entry ->
            val id = entry.arguments?.getString("host").orEmpty()
            val signIns by signIn.state.collectAsState()
            val saved by hosts.state.collectAsState()
            BrowserSignInScreen(saved.rows.find { it.saved.id == id }?.saved?.label.orEmpty(), signIns.view(id), signIns.notices[id],
                onRequest = { signIn.open(SignInOpen(hostId = id, requestId = it)) }, onRemove = { signIn.revoke(id, it) },
                onLink = { signIn.open(SignInOpen(link = it)) }, onRetry = { signIn.refresh(id) }, onBack = back)
        }
        composable(Routes.SECURITY) {
            LocalAppLockControls.current?.let {
                SecuritySettingsScreen(
                    it.model,
                    it.auth,
                    onHosts = showHosts,
                    onInsights = { nav.navigate(Routes.INSIGHTS) { launchSingleTop = true } },
                    onBack = back,
                )
            }
        }
        composable(Routes.INSIGHTS) {
            InsightsRoute(
                hosts = hosts,
                networkAvailable = networkAvailable,
                onOpenChats = { hostId ->
                    hosts.select(hostId) { nav.popBackStack(Routes.HOME, inclusive = false) }
                },
                onManageDevices = showHosts,
                onBack = back,
            )
        }
        composable(Routes.WORKSPACE) { entry ->
            val ws = entry.arguments?.getString("ws").orEmpty()
            WorkspaceScreen(browse, ws, openPane, openThread, showHosts, pair, onNewTerminal = { nav.navigate(Routes.newTerminal(ws)) },
                actions = { workspace ->
                    val state by browse.state.collectAsState()
                    WorkspaceActions(state, manage, workspace, onNewChat = { nav.navigate(ManageRoutes.newChat(workspace.workspace_id)) },
                        extraRows = {
                            ActionRow(painterResource(R.drawable.ic_changes), "Changes") { nav.navigate(Routes.changes(workspace.workspace_id)) }
                            ActionRow(painterResource(R.drawable.ic_folder), "Files") { nav.navigate(Routes.files(workspace.workspace_id)) }
                        })
                }) { nav.popBackStack() }
        }
        manageRoutes(nav, browse, manage, openThread, openWorkspace)
        chatComposable(Routes.THREAD, arguments = listOf(navArgument("host") { defaultValue = "" })) { entry -> chatScreen(entry) {
            val args = entry.arguments
            val ws = args?.getString("ws").orEmpty()
            val threadId = args?.getString("thread").orEmpty()
            val expectedHost = args?.getString("host").orEmpty()
            ThreadRoute(hosts, browse, manage, ws, threadId, showHosts,
                onCitation = { openCitation(expectedHost.takeIf { h -> h.isNotEmpty() }, ws, it) }, onThreadAction = onThreadAction,
                onOpenThread = { nav.navigate(Routes.thread(ws, it, expectedHost)) }, onOpenAgent = { openAgent(it, expectedHost.ifEmpty { browse.state.value.hostId.orEmpty() }) },
                onOpenSubagent = { ref -> nav.navigate(Routes.subagent(ws, threadId, listOf(ref), expectedHost)) },
                onMention = { openMention(it, expectedHost.takeIf { h -> h.isNotEmpty() }) },
                hostId = expectedHost.takeIf { it.isNotEmpty() }) { nav.popBackStack() }
        } }
        composable(Routes.SUBAGENT, arguments = listOf(navArgument("host") { defaultValue = "" })) { entry ->
            val args = entry.arguments
            val ws = args?.getString("ws").orEmpty()
            val threadId = args?.getString("thread").orEmpty()
            val refs = decodeSubagentRefs(args?.getString("refs").orEmpty())
            val expectedHost = args?.getString("host").orEmpty()
            SubagentRoute(hosts, browse, ws, threadId, refs, hostId = expectedHost.takeIf { it.isNotEmpty() },
                onCitation = { openCitation(expectedHost.takeIf { h -> h.isNotEmpty() }, ws, it) },
                onMention = { openMention(it, expectedHost.takeIf { h -> h.isNotEmpty() }) },
                onOpenSubagent = { nestedRefs -> nav.navigate(Routes.subagent(ws, threadId, nestedRefs, expectedHost)) }) { nav.popBackStack() }
        }
        composable(Routes.TERMINAL) { entry ->
            val args = entry.arguments
            val ws = args?.getString("ws").orEmpty()
            TerminalScreen(hosts, browse, ws, args?.getString("terminal").orEmpty(),
                onRelaunch = { nav.navigate(Routes.newTerminal(ws)) { popUpTo(Routes.TERMINAL) { inclusive = true } } }) { nav.popBackStack() }
        }
        composable(Routes.FILE, arguments = listOf(navArgument("host") { defaultValue = "" })) { entry ->
            val args = entry.arguments
            val ws = args?.getString("ws").orEmpty()
            val targetHost = args?.getString("host")?.takeIf { it.isNotEmpty() }
            SelectableFileRoute(hosts, browse, ws, args?.getString("path").orEmpty(),
                args?.getString("line")?.toLongOrNull()?.takeIf { it > 0 }, args?.getString("end")?.toLongOrNull()?.takeIf { it > 0 },
                hostId = targetHost, devices = devices,
                onCitation = { openCitation(targetHost, ws, it) },
                onOpenThread = { childWs, child -> nav.navigate(Routes.thread(childWs, child, targetHost)) }) { nav.popBackStack() }
        }
        composable(Routes.SKILL, arguments = listOf("path", "host").map { navArgument(it) { defaultValue = "" } }) { entry ->
            val args = entry.arguments
            val target = SkillUseTarget(args?.getString("host")?.takeIf { it.isNotEmpty() }, args?.getString("ws").orEmpty(), args?.getString("thread").orEmpty(),
                args?.getString("call").orEmpty(), args?.getString("name").orEmpty(), args?.getString("path").orEmpty())
            SkillRoute(hosts, browse, target, onCitation = { openCitation(target.hostId, target.workspaceId, it) },
                onOpenThread = { ws, chat -> nav.navigate(Routes.thread(ws, chat, target.hostId)) }) { nav.popBackStack() }
        }
        composable(Routes.CHANGES) { entry ->
            val ws = entry.arguments?.getString("ws").orEmpty()
            ChangesRoute(hosts, browse, ws, onOpenPatch = { root, path, chat -> nav.navigate(Routes.patch(ws, root, path, chat)) }) { nav.popBackStack() }
        }
        composable(Routes.FILES) { entry ->
            val ws = entry.arguments?.getString("ws").orEmpty()
            FilesRoute(hosts, browse, ws, onOpenFile = { root, path ->
                nav.navigate(Routes.workspaceFile(ws, root.id, path, root.absolute(path).orEmpty()))
            }) { nav.popBackStack() }
        }
        composable(Routes.WORKSPACE_FILE, arguments = listOf(navArgument("abs") { defaultValue = "" })) { entry ->
            val args = entry.arguments
            val ws = args?.getString("ws").orEmpty()
            WorkspaceFileRoute(hosts, browse, ws, args?.getString("root").orEmpty(), args?.getString("path").orEmpty(), args?.getString("abs").orEmpty(),
                onCitation = { openFile(ws, it) }, onOpenThread = openAsked) { nav.popBackStack() }
        }
        composable(Routes.PATCH, arguments = listOf(navArgument("chat") { nullable = true; defaultValue = null })) { entry ->
            val args = entry.arguments
            val ws = args?.getString("ws").orEmpty()
            PatchRoute(hosts, browse, ws, args?.getString("root").orEmpty(), args?.getString("path").orEmpty(),
                onOpenFile = { openFile(ws, it) }, onOpenThread = openAsked, filterThreadId = args?.getString("chat")?.takeIf { it.isNotEmpty() }) { nav.popBackStack() }
        }
        composable(Routes.NEW_TERMINAL) { entry ->
            val ws = entry.arguments?.getString("ws").orEmpty()
            TerminalScreen(hosts, browse, ws, null,
                onRelaunch = { nav.navigate(Routes.newTerminal(ws)) { popUpTo(Routes.NEW_TERMINAL) { inclusive = true } } }) { nav.popBackStack() }
        }
    }
}

@Composable
private fun BackButton(onBack: () -> Unit) {
    IconButton(onClick = onBack, modifier = Modifier.named("Back")) {
        Icon(androidx.compose.material.icons.Icons.AutoMirrored.Filled.ArrowBack, contentDescription = null)
    }
}

/** D-10 history, new chat and add-workspace routes. A created chat replaces the form in the back stack. */
private fun androidx.navigation.NavGraphBuilder.manageRoutes(nav: NavHostController, browse: BrowseModel, manage: ManageModel,
    openThread: (ThreadSummary) -> Unit, openWorkspace: (String) -> Unit) {
    composable(ManageRoutes.HISTORY) { HistoryScreen(browse, manage, openThread) { nav.popBackStack() } }
    val created: (String, String) -> Unit = { ws, thread ->
        nav.navigate(Routes.thread(ws, thread, browse.state.value.hostId)) { popUpTo(nav.currentBackStackEntry?.destination?.id ?: 0) { inclusive = true } }
    }
    val addWorkspace = { nav.navigate(ManageRoutes.ADD_WORKSPACE) }
    composable(ManageRoutes.NEW_CHAT) { NewChatScreen(browse, manage, null, created, addWorkspace) { nav.popBackStack() } }
    composable(ManageRoutes.NEW_CHAT_IN) { entry ->
        NewChatScreen(browse, manage, entry.arguments?.getString("ws"), created, addWorkspace) { nav.popBackStack() }
    }
    composable(ManageRoutes.ADD_WORKSPACE) {
        AddWorkspaceScreen(browse, manage, onCreated = { ws ->
            nav.navigate(Routes.workspace(ws)) { popUpTo(ManageRoutes.ADD_WORKSPACE) { inclusive = true } }
        }) { nav.popBackStack() }
    }
}
