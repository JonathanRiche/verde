package dev.verdeai.app

import android.net.Uri
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.background
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.material.icons.Icons
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.material.icons.filled.Menu
import androidx.compose.material.icons.outlined.Edit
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
import dev.verdeai.core.FileCitation
import dev.verdeai.core.Pane
import dev.verdeai.core.ThreadSummary

internal object Routes {
    const val HOME = "home"
    const val WORKSPACES = "workspaces"
    const val HOSTS = "hosts"
    /** R2.3: the Companions tab and one companion's full screen. */
    const val COMPANIONS = "companions"
    const val COMPANION = "companion/{id}"
    fun companion(id: String) = "companion/${Uri.encode(id)}"
    const val WORKSPACE = "workspace/{ws}"
    const val THREAD = "thread/{ws}/{thread}"
    const val TERMINAL = "terminal/{ws}/{terminal}"
    const val NEW_TERMINAL = "terminal-new/{ws}"
    /** D-12 viewer; the path is one encoded segment and 0 means "no line". */
    const val FILE = "file/{ws}/{line}/{end}/{path}"
    const val SECURITY = "settings/security"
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
    fun thread(ws: String, thread: String) = "thread/${Uri.encode(ws)}/${Uri.encode(thread)}"
    fun terminal(ws: String, terminal: String) = "terminal/${Uri.encode(ws)}/${Uri.encode(terminal)}"
    fun newTerminal(ws: String) = "terminal-new/${Uri.encode(ws)}"
    fun file(ws: String, citation: FileCitation) =
        "file/${Uri.encode(ws)}/${citation.line ?: 0UL}/${citation.end_line ?: 0UL}/${Uri.encode(citation.path)}"
}

/** One companion's full screen, over wherever you are (Back returns there); repeat opens don't stack. */
internal fun androidx.navigation.NavController.openCompanion(id: String) = navigate(Routes.companion(id)) { launchSingleTop = true }

private val TABS = listOf(Routes.COMPANIONS, Routes.HOME, Routes.WORKSPACES, Routes.HOSTS)

/**
 * K: the drawer footer destination a screen belongs to, so the footer always marks where you are:
 * Settings for settings, Workspaces for anything inside a workspace (chats, terminals, files,
 * changes), Home for history and new chat.
 */
internal fun footerTab(route: String?): String = when {
    route == null -> ""
    // One rule on both platforms: the current screen's type, never where it was opened from.
    route == Routes.HOME || route == ManageRoutes.HISTORY || route == ManageRoutes.NEW_CHAT || route == ManageRoutes.NEW_CHAT_IN -> Routes.HOME
    route == Routes.HOSTS -> Routes.HOSTS
    route == Routes.COMPANIONS || route == Routes.COMPANION -> Routes.COMPANIONS
    route == Routes.SECURITY || route.startsWith("settings/") -> Routes.SECURITY
    // Workspaces, a workspace, its chats, terminals, files, changes, patches and file viewers.
    else -> Routes.WORKSPACES
}

/** App shell: workspace drawer over one NavHost. Every browse screen reads only the selected host's core. */
@Composable
internal fun VerdeApp(hosts: HostsModel, browse: BrowseModel, clock: UiClock = remember { UiClock() },
    lock: AppLockControls? = null, push: PushControls? = null) {
    val hostsState by hosts.state.collectAsState()
    val gitBinding: GitChangesBinding = viewModel(factory = viewModelFactory { initializer { GitChangesBinding(hosts, browse.state) } })
    val gitClient by gitBinding.client.collectAsState()
    VerdeTheme {
        AppearanceSystemBars()
        CompositionLocalProvider(LocalUiClock provides clock, LocalAppLockControls provides lock, LocalGitChangesClient provides gitClient,
            LocalPushControls provides push, LocalModalLayers provides remember { ModalLayers() }) {
            val app = @Composable { if (hostsState.loading) HostsScreen(hosts) else AdaptiveWindow { Shell(hosts, browse, hostsState) } }
            if (lock != null) AppLockGate(lock.model, lock.auth, app) else app()
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun Shell(hosts: HostsModel, browse: BrowseModel, hostsState: HostsState) {
    val nav = rememberNavController()
    val start = remember { if (hostsState.active != null) Routes.HOME else Routes.HOSTS }
    val entry by nav.currentBackStackEntryAsState()
    val route = entry?.destination?.route
    val pairing = hostsState.pairing != null && route == Routes.HOSTS
    // Terminals keep the full height and their own back bar.
    val immersive = route == Routes.TERMINAL || route == Routes.NEW_TERMINAL
    // Highlight only actual root destinations; detail routes select their own row.
    val currentTab = footerTab(route)
    val drawer = rememberDrawerState(DrawerValue.Closed)
    val scope = rememberCoroutineScope()
    val browseState by browse.state.collectAsState()
    val manage: ManageModel = viewModel(key = "manage", factory = viewModelFactory { initializer { ManageModel(hosts, browse.state) } })
    val manageState by manage.state.collectAsState()
    val companion: CompanionModel = viewModel(key = "companion", factory = viewModelFactory { initializer { CompanionModel(hosts, browse.state) } })
    var threadAction by remember { mutableStateOf<Pair<ThreadSummary, String>?>(null) }
    fun open(route: String, tab: Boolean = false) {
        // F4: a drawer jump goes on top of Home, never on a tab visited long before, so Back from
        // the chat it opened lands on Home (the navigation path), not a stale Settings or Hosts.
        if (tab) nav.tab(route) else nav.navigate(route) {
            popUpTo(nav.graph.findStartDestination().id) { saveState = false }
            launchSingleTop = true
        }
        scope.launch { drawer.close() }
    }
    // D-14: a notification opens its thread once its host is the selected one.
    LocalPushControls.current?.let { push ->
        val link by push.links.collectAsState()
        LaunchedEffect(link, hostsState.active) {
            val target = link ?: return@LaunchedEffect
            if (target.hostId != hostsState.active) return@LaunchedEffect
            // Cold start: the link can arrive before the NavHost (composed later, in Scaffold's
            // subcomposition) has set its graph; navigating then throws.
            nav.currentBackStackEntryFlow.first()
            push.consumeLink(target)
            nav.navigate(notificationRoute(target)) { launchSingleTop = true }
            drawer.close()
        }
        PushOptInPrompt(hostsState)
    }
    // Sidebar scope: null is All Workspaces. It filters the drawer only and resets per host.
    var workspaceScope by rememberSaveable(browseState.hostId) { mutableStateOf<String?>(null) }
    LaunchedEffect(browseState.hostId) { threadAction = null }
    LaunchedEffect(browseState.workspaces?.items?.map { it.workspace_id }) {
        val ids = browseState.workspaces?.items?.map { it.workspace_id } ?: return@LaunchedEffect
        if (workspaceScope != null && workspaceScope !in ids) workspaceScope = null
    }
    // Machine Companion: a draggable bubble over every main screen, opening a sheet.
    CompanionVisibility(companion)
    val companionState by companion.state.collectAsState()
    // Reset per host; survives rotation.
    var companionOpen by rememberSaveable(browseState.hostId) { mutableStateOf(false) }
    var companionSettings by rememberSaveable(browseState.hostId) { mutableStateOf(false) }
    val tier = LocalWindowTier.current
    // The user's choice, kept while the window narrows and widens again.
    var sidebarCollapsed by rememberSaveable { mutableStateOf(false) }
    var agentsPanelVisible by remember { mutableStateOf(false) }
    // The Companions row (drawer and sidebar) shows whenever its pref is on, even before the list
    // loads, and opens the companion sheet (which then explains loading or an outdated host).
    val shortcutsOn = LocalAppearanceSettings.current?.companionShortcuts ?: true
    val shortcutShown = companionShortcutVisible(shortcutsOn, browseState.hostId != null && !pairing)
    val panes = shellPanes(tier, sidebarCollapsed || agentsPanelVisible, companionOpen && (companionState.available || shortcutShown), pairing,
        LocalWindowWidthDp.current)
    // The modal drawer is unused while docked; a saved open state must not scrim the new layout.
    LaunchedEffect(tier.docked) { if (tier.docked) drawer.snapTo(DrawerValue.Closed) }
    val companionNow = companionSnapshot(companionState, browseState)
    val companionActive = companionNow.active
    val onCompanionThread = route == Routes.THREAD && companionActive != null && companionActive.thread_id.isNotEmpty() &&
        entry?.arguments?.getString("thread") == companionActive.thread_id && entry?.arguments?.getString("ws") == companionActive.workspace_id
    val drawerOpen = drawer.isOpen || drawer.targetValue == DrawerValue.Open
    val bubbleContext = LocalContext.current
    val bubblePrefs = remember(bubbleContext) { BubblePrefs.of(bubbleContext) }
    // A sheet covers what it opens; a pane has it open beside it.
    fun leaveCompanion(route: String, tab: Boolean = false) {
        if (panes.moss == MossPlacement.Sheet) companionOpen = false
        open(route, tab)
    }
    // Companion voice: one recognizer/TTS for the activity, and the companion chat's model shared
    // by the bubble's hold-to-talk and the sheet.
    val voiceContext = bubbleContext.applicationContext
    val voice: CompanionVoice = viewModel(key = "companion-voice", factory = viewModelFactory { initializer { CompanionVoice(voiceContext) } })
    val companionTranscript: TranscriptModel? = companionActive?.takeIf { companionState.available && it.thread_id.isNotEmpty() }?.let { a ->
        viewModel<TranscriptModel>(key = "companion:${browseState.hostId}:${a.workspace_id}:${a.thread_id}",
            factory = viewModelFactory { initializer { TranscriptModel(hosts, browse.state, a.workspace_id, a.thread_id) } })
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
    LaunchedEffect(voice, companionTranscript, voiceActive, liveUi.active, companionOpen) {
        voice.holdFocus(companionTranscript, voiceActive || liveUi.active, companionOpen)
    }
    // Opening another chat stops a reply being read aloud.
    val openThread = entry?.arguments?.getString("thread")
    LaunchedEffect(route, openThread) { if (route == Routes.THREAD && !onCompanionThread) voice.stopSpeaking() }
    val shellLifecycle by androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    val visibleWorkspace = entry?.arguments?.getString("ws")
    LaunchedEffect(shellLifecycle, route, hostsState.active, visibleWorkspace, openThread) {
        val host = hostsState.active
        VisibleThread.tag = if (shellLifecycle.isAtLeast(androidx.lifecycle.Lifecycle.State.RESUMED) && route == Routes.THREAD &&
            host != null && visibleWorkspace != null && openThread != null) NotificationTags.thread(host, visibleWorkspace, openThread) else null
    }
    val mic = rememberMicPermission()
    LaunchedEffect(shellLifecycle) {
        // A Live call carries on in the background like a phone call (LiveCallService); talk and read-aloud stop.
        if (!shellLifecycle.isAtLeast(androidx.lifecycle.Lifecycle.State.RESUMED)) voice.pause()
    }
    fun toggleLive() {
        if (!live.ui.value.active) {
            // The recognizer can report an error as pause stops it. Retire that notice before
            // either the permission preview or the real Connecting frame is published.
            voice.suppressed = true
            voice.clearError(); companionTranscript?.composer?.clearNotice()
        }
        when {
            live.ui.value.active -> live.stop()
            // Granting the microphone carries straight on into the call. A7-8: the call bar is set up
            // while the permission dialog is open, so "Connecting…" shows the first frame after it.
            !mic.granted() -> {
                voice.clearError(); companionTranscript?.composer?.clearNotice(); live.dismissError()
                liveStarting = true
                mic.request(onGranted = { if (liveStarting && !live.ui.value.active) { voice.pause(); live.start() } },
                    onDismiss = { liveStarting = false })
            }
            else -> { voice.clearError(); companionTranscript?.composer?.clearNotice(); voice.pause(); live.start() }
        }
    }
    val talkState by voice.talk.collectAsState()
    val talkLevel by voice.level.collectAsState()
    val talkSpeaking by voice.speaking.collectAsState()
    val talkError by voice.error.collectAsState()
    // Companion conversations stay behind the bubble: chat lists leave them out.
    val companionThreads = remember(companionState.companions) { companionThreadIds(companionState.companions) }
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
        if (liveUi.phase == LivePhase.Failed && !companionOpen) { companionSettings = false; companionOpen = true }
    }
    var liveSettings by remember { mutableStateOf(false) }
    val callBarUi: @Composable (Dp) -> Unit = { top ->
        val character = (companionActive?.avatar ?: AvatarSpec())
        LiveCallBar(permissionLiveUi(liveUi, liveStarting), { liveInput }, { liveLevel }, character, companionActive?.name?.ifBlank { null } ?: character.label, liveCaptions,
            onExpand = { liveExpanded = true; companionSettings = false; companionOpen = true },
            onSettings = { liveSettings = true; companionOpen = true },
            onCaptions = { liveCaptions = !liveCaptions }, onMute = live::toggleMute,
            onEnd = { liveStarting = false; mic.cancel(); live.stop() },
            onRetry = ::toggleLive, onClose = live::dismissError, statusBarHeight = top)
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
            ThreadActionDialog(thread, action, manage, onDismiss = { threadAction = null }, onClosed = {
                threadAction = null
                if (entry?.arguments?.getString("thread") == thread.thread_id &&
                    entry?.arguments?.getString("ws") == thread.workspace_id) open(Routes.HOME, tab = true)
            })
        }
    }
    // The Companions row (drawer and sidebar) and Home's first-companion card; the pref hides both,
    // the bubble and the sheet's own New companion stay.
    val companionShortcut = if (!shortcutShown) null else CompanionShortcut(
        count = companionState.companions.orEmpty().size, needsYou = companionNow.pulse.needsYou,
        avatar = companionActive?.avatar ?: AvatarSpec(),
        onOpen = {
            // R2.3: the row opens the Companions tab (its cards, or the create card when there are none).
            if (!companionState.available) companion.refresh()
            open(Routes.COMPANIONS, tab = true)
        }, status = companionsStatus(companionState.view))
    // "started by <Name>" / "↩ Back to <Name>": chats the active companion's crew opened.
    val originCrew = companionState.view?.crew?.links.orEmpty()
    val originIndex by companion.crewIndex.collectAsState()
    // One read once the list loads (not at startup); the core keeps it live on `companions` changes.
    LaunchedEffect(companionState.available, browseState.hostId) { if (companionState.available) companion.refreshCrewIndex() }
    val companionOrigin: (String, String) -> CompanionOrigin? = { ws, thread ->
        // The crew index knows every companion's chats; older hosts only the active one's crew.
        val starter = companionStartedChat(originIndex, ws, thread)?.let { id -> companionState.companions?.firstOrNull { it.id == id } }
            ?: companionActive?.takeIf { it.thread_id != thread && startedByCompanion(originCrew, ws, thread) }
        starter?.let { a -> CompanionOrigin(a.displayName, a.avatar) { nav.navigate(Routes.companion(a.id)) } }
    }
    val companionDirectory = remember(companionState.companions) {
        val list = companionState.companions.orEmpty()
        CompanionDirectory(byId = { id -> list.firstOrNull { it.id == id } }, byThread = { t -> list.firstOrNull { it.thread_id == t } })
    }
    val askedMap by companion.asked.collectAsState()
    val companionAskedChips: (String, String) -> List<CompanionOrigin> = { ws, thread ->
        askedFrom(askedMap, originIndex?.last_asked, ws, thread).mapNotNull { id -> companionState.companions?.firstOrNull { it.id == id } }
            .map { c -> CompanionOrigin(c.displayName, c.avatar) { nav.navigate(Routes.companion(c.id)) } }
    }
    // Sheets the Companions tab and the companion screen open over the shell.
    var companionEditing by rememberSaveable { mutableStateOf(false) }
    var companionCreating by rememberSaveable { mutableStateOf(false) }
    var companionRoutines by rememberSaveable { mutableStateOf(false) }
    val companionOnline = browseState.host?.phase == "ready" && browseState.networkAvailable
    val crewIndex by companion.crewIndex.collectAsState()
    val needsCards by companion.needsYouCards.collectAsState()
    val companionsTab: @Composable () -> Unit = {
        LaunchedEffect(companionState.available) { if (companionState.available) { companion.refreshCrewIndex(); companion.refreshNeedsYou(null) } }
        CompanionsTabScreen(companionState, companionCards(companionState, companionNow, browseState.workspaces?.items.orEmpty(), companionOnline,
            crewIndex, needsCards),
            onOpen = { id -> nav.openCompanion(id) }, onNew = { companionCreating = true }, onSettings = { companionEditing = true },
            onRetry = companion::refresh)
    }
    val companionScreen: @Composable (String) -> Unit = { id ->
        // One companion at a time: the full screen replaces the Moss pane or sheet (not a second copy beside it).
        LaunchedEffect(id) { companionOpen = false }
        CompanionScreen(id, companion, browseState, companionNow, companionTranscript, voice, onBack = { nav.popBackStack() },
            onOpenChat = { ws, chat -> nav.navigate(Routes.thread(ws, chat)) },
            onCitation = { ws, citation -> nav.navigate(Routes.file(ws, citation)) },
            onEdit = { companionEditing = true }, onRoutines = { companionRoutines = true })
    }
    val workspaceDrawer: @Composable (Boolean, Boolean, () -> Unit, (@Composable () -> Unit)?) -> Unit = { persistent, visible, onClose, dock ->
            WorkspaceDrawer(browseState, currentTab, visible = visible, onClose = onClose,
                onTab = { open(it, tab = true) },
                onThread = { ws, thread -> open(Routes.thread(ws, thread)) },
                onHistory = { open(ManageRoutes.HISTORY) },
                scope = workspaceScope, onScope = { workspaceScope = it }, onNewChat = { open(ManageRoutes.newChat(it)) },
                selectedWorkspace = entry?.arguments?.getString("ws"), selectedThread = entry?.arguments?.getString("thread"),
                selectedTerminal = entry?.arguments?.getString("terminal"),
                onTerminal = { ws, terminal -> open(Routes.terminal(ws, terminal)) },
                onNewTerminal = { open(Routes.newTerminal(it)) },
                onAddWorkspace = { open(ManageRoutes.ADD_WORKSPACE) },
                onWorkspaceSettings = { open(Routes.workspace(it)) },
                onSettings = LocalAppLockControls.current?.let { { open(Routes.SECURITY) } },
                onChanges = { open(Routes.changes(it)) }, onFiles = { open(Routes.files(it)) },
                canManageWorkspaces = manageState.view?.can_manage_workspaces == true,
                onReopen = { manage.setArchived(it, false) },
                canEditThreads = manageState.view?.can_create_threads == true,
                onThreadAction = { thread, action -> scope.launch {
                    drawer.close()
                    threadAction = thread to action
                } },
                persistent = persistent, dock = dock, companions = companionShortcut)
    }
    val companionPanel: @Composable (MossPlacement) -> Unit = { placement ->
        CompanionSheet(hosts, browse, manage, companion,
            onOpenPane = { pane ->
                val paneThread = pane.thread_id
                val terminal = pane.terminal_id
                if (pane.kind == "chat" && paneThread != null) leaveCompanion(Routes.thread(pane.workspace_id, paneThread))
                else if (pane.kind == "terminal" && terminal != null) leaveCompanion(Routes.terminal(pane.workspace_id, terminal))
            },
            onOpenChat = { ws, chat -> leaveCompanion(Routes.thread(ws, chat)) },
            onActivity = { leaveCompanion(Routes.HOME, tab = true) },
            onCitation = { ws, citation -> leaveCompanion(Routes.file(ws, citation)) },
            settingsRequested = companionSettings,
            liveSettings = liveSettings, onLiveSettingsShown = { liveSettings = false },
            transcript = companionTranscript, voice = voice,
            onHideBubble = { bubblePrefs.updateHidden(true) },
            live = live, onLive = ::toggleLive,
            liveExpanded = liveExpanded, onLiveExpanded = { liveExpanded = it },
            placement = placement,
            onDismiss = { companionOpen = false; companionSettings = false; live.dismissError() })
    }
    val workspaceNames = remember(browseState.workspaces?.items) { workspaceLabels(browseState.workspaces?.items.orEmpty()) }
    CompositionLocalProvider(LocalHiddenThreads provides companionThreads, LocalWorkspaceLabels provides workspaceNames,
        LocalCompanionDirectory provides companionDirectory) {
    // Moss on a docked window: in the sidebar, or its rail, rather than floating over the content.
    val companionUp = companionState.available && !bubblePrefs.hidden && !pairing
    // S1: the floating bubble only on the top-level lists, never over the keyboard or a dialog;
    // every other screen carries the companion in its top app bar instead.
    val topLevel = route in TABS
    val imeUp = WindowInsets.isImeVisible
    val bubbleShown = companionUp && !tier.docked && topLevel && route != Routes.COMPANIONS && !companionOpen && !onCompanionThread && !drawerOpen &&
        !hostsState.loading && !imeUp && threadAction == null
    // The open chat shows its own approval pill, so its need isn't announced again over it.
    val openChatKey = if (route == Routes.THREAD) entry?.arguments?.let { a ->
        val ws = a.getString("ws"); val th = a.getString("thread")
        if (ws != null && th != null) chatKey(ws, th) else null } else null
    val headerShown = companionUp && !tier.docked && !topLevel && route != null && !onCompanionThread && !hostsState.loading
    val dockShown = companionUp && tier.docked && panes.moss != MossPlacement.SidebarSlot
    val companionCharacter = (companionActive?.avatar ?: AvatarSpec())
    val companionName = companionActive?.name?.ifBlank { null } ?: companionCharacter.label
    val companionPoseNow = avatarStateOf(browseState.host?.phase == "ready" && browseState.networkAvailable, companionNow.asking, companionNow.isWorking)
    val bubbleLive = if (liveView?.supported == false) null else BubbleLive(liveUi.active, { maxOf(liveLevel, liveInput) }, ::toggleLive)
    val bubbleTalk = if (!voice.available || liveUi.active) null else BubbleTalk(talkState, talkLevel, talkSpeaking, talkError,
        start = {
            val model = companionTranscript
            when {
                // No conversation yet: the sheet sets one up first.
                model == null -> { companionSettings = false; companionOpen = true; false }
                !mic.granted() -> { mic.request(); false }
                else -> { voice.press(model, liveDraft = false); true }
            }
        },
        move = voice::move, release = voice::release, cancel = voice::cancel,
        stopSpeaking = voice::stopSpeaking, clearError = voice::clearError)
    val bubbleChip = rememberBubbleChip(bubbleShown || ((headerShown || dockShown) && !companionOpen), browseState.hostId, companionName, companionNow.needKeys,
        companionNow.companionThread?.takeIf { !activeTurn(it.status) }?.last_activity_at_ms,
        { companionActive?.let { companion.latestReply(it.workspace_id, it.thread_id) } }, bubbleTalk,
        quietKeys = openChatKey?.let(::setOf).orEmpty())
    val headerState = if (headerShown) CompanionDockState(companionName, companionCharacter, companionPoseNow, companionNow.pulse.needsYou,
        companionNow.isWorking, bubbleChip, bubbleTalk, bubbleLive, opened = companionOpen,
        onToggle = { companionSettings = false; companionOpen = !companionOpen }, failed = companionNow.failed) else null
    // The sidebar row opens the shown (active) companion's full-screen chat, as Companions > name does.
    val onActiveCompanionScreen = route == Routes.COMPANION && companionActive != null && entry?.arguments?.getString("id") == companionActive.id
    val dockState = if (dockShown) CompanionDockState(companionName, companionCharacter, companionPoseNow, companionNow.pulse.needsYou,
        companionNow.isWorking, bubbleChip, bubbleTalk, bubbleLive, opened = companionOpen || onActiveCompanionScreen,
        onToggle = { companionSettings = false; companionOpen = !companionOpen }, failed = companionNow.failed,
        onOpenChat = companionActive?.let { a -> {
            nav.openCompanion(a.id)
            scope.launch { drawer.close() }
            Unit
        } }) else null
    // A6-2: when no control has focus (a tap on the transcript, a closed dialog), the shell itself
    // holds it, so a stray Space or Enter does nothing instead of giving the first control (Back,
    // the drawer button) focus and pressing it. Tab still moves on to the first control.
    val shellFocus = remember { ShellFocus(scope) }
    val headerFocus = remember { androidx.compose.ui.focus.FocusRequester() }
    val contentFocus = remember { androidx.compose.ui.focus.FocusRequester() }
    val bubbleFocus = remember { androidx.compose.ui.focus.FocusRequester() }
    val agentsBackDispatcher = androidx.activity.compose.LocalOnBackPressedDispatcherOwner.current?.onBackPressedDispatcher
    val inputMode = androidx.compose.ui.platform.LocalInputModeManager.current
    val hasShellHeader = !pairing && route in TABS
    var shellHolds by remember { mutableStateOf(false) }
    var shellHasFocus by remember { mutableStateOf(false) }
    LaunchedEffect(shellFocus) { shellFocus.requestFocus() }
    // Navigation can dispose the composer's focused node while the parking target is disabled.
    // Park again on top-level destinations so Android doesn't spend the next Tab entering the view.
    LaunchedEffect(route) { if (hasShellHeader) shellFocus.requestFocus() }
    val parkTouch = remember(shellFocus) { { shellFocus.requestFocus() } }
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
                runCatching { (if (hasShellHeader) headerFocus else contentFocus).requestFocus() }
                return@onPreviewKeyEvent true
            }
            // Enter would otherwise "enter" the shell and land on its first control.
            shellHolds && event.key in setOf(Key.Enter, Key.NumPadEnter, Key.Spacebar, Key.DirectionCenter)
        }
        .focusTarget()) {
    ModalNavigationDrawer(drawerState = drawer, gesturesEnabled = !pairing && !immersive && !tier.docked,
        drawerContent = {
            if (tier.docked) Spacer(Modifier.size(0.dp))
            else workspaceDrawer(false, drawer.isOpen || drawer.targetValue == DrawerValue.Open, { scope.launch { drawer.close() } }, null)
        }) {
        AdaptiveShellFrame(panes,
            sidebar = { workspaceDrawer(true, true, { sidebarCollapsed = true }, dockState?.let { { CompanionDock(it) } }) },
            rail = { SidebarRail(onExpand = { sidebarCollapsed = false }, onNewChat = { open(ManageRoutes.newChat(null)) },
                dock = dockState?.let { { CompanionRailDock(it) } }, currentTab = currentTab, onTab = { open(it, tab = true) },
                onSettings = LocalAppLockControls.current?.let { { open(Routes.SECURITY) } }) },
            moss = { companionPanel(panes.moss) }) {
        Scaffold(
            contentWindowInsets = contentWindowInsets(tier, panes),
            // R2.3: on phones a bottom bar with the Companions tab first (hidden with the shortcuts pref).
            bottomBar = {
                if (!pairing && !tier.docked && shortcutShown && route in TABS)
                    CompanionsBottomBar(currentTab, companionNow.pulse.needsYou, companionActive?.avatar ?: AvatarSpec()) { open(it, tab = true) }
            },
            topBar = {
                if (!pairing && route in TABS) Box(Modifier.background(VerdeColors.Panel).statusBarsPadding()
                    .dismissKeyboardOnTouch(parkTouch).focusRequester(headerFocus)
                    .keyboardRegion(contentFocus, if (bubbleShown) bubbleFocus else androidx.compose.ui.focus.FocusRequester.Default)) {
                    // S28: one logo: beside the full sidebar (which carries it) the content bar has none.
                    VerdeTopBar(title = { if (panes.sidebar != SidebarMode.Full) VerdeWordmark() },
                        navigationIcon = { if (!tier.docked) IconButton(onClick = { scope.launch { drawer.open() } }, modifier = Modifier.named("Open workspace drawer")) {
                            Icon(Icons.Filled.Menu, contentDescription = null)
                        } }, actions = {
                            // A11-1: New chat as a compose button before the host pill on Home and
                            // Workspaces; the docked sidebar has its own "+".
                            if (!tier.docked && (route == Routes.HOME || route == Routes.WORKSPACES) && userWorkspaces(browseState.workspaces?.items.orEmpty()).any { it.open })
                                IconButton(onClick = { nav.navigate(ManageRoutes.newChat(null)) }, modifier = Modifier.named("New chat")) {
                                    Icon(Icons.Outlined.Edit, contentDescription = null)
                                }
                            HostSwitcher(hosts,
                                // Hosts lists the machines; after a switch, land on the new host's Home.
                                onSwitched = { if (nav.currentDestination?.route == Routes.HOSTS) nav.tab(Routes.HOME) },
                                onPairing = { nav.tab(Routes.HOSTS) })
                        })
                }
            },
        ) { padding ->
            Box(Modifier.padding(padding).consumeWindowInsets(padding)
                .then(if (hasShellHeader) Modifier.dismissKeyboardOnTouch(parkTouch) else Modifier).focusRequester(contentFocus)
                .keyboardRegion(if (hasShellHeader) headerFocus else androidx.compose.ui.focus.FocusRequester.Default)) {
                CompositionLocalProvider(LocalAgentsPanelVisible provides { agentsPanelVisible = it }, LocalWorkspaceMenu provides (if (tier.docked) null else ({ scope.launch { drawer.open() }; Unit })),
                    LocalCompanionHeader provides headerState, LocalShellFocus provides shellFocus, LocalCompanionShortcut provides companionShortcut,
                    LocalCompanionMentions provides companionState.companions.orEmpty(), LocalCompanionOrigin provides companionOrigin,
                    LocalCompanionAsk provides (if (companionState.available) companion::ask else null), LocalCompanionAsked provides companionAskedChips,
                    LocalBubbleReserve provides (if (bubbleShown) BUBBLE_RESERVE else 0.dp)) {
                    Graph(nav, start, hosts, browse, manage, companionsTab, companionScreen) { thread, action -> threadAction = thread to action }
                }
                // The overlay is the last content control, before Scaffold's header in reverse
                // search. Insets are already consumed, so its screen position stays unchanged.
                if (companionState.available) CompanionBubbleLayer(bubbleShown, bubbleChip, companionName, companionCharacter, companionPoseNow,
                    companionNow.pulse.needsYou, companionNow.isWorking, bubbleTalk, bubbleLive, failed = companionNow.failed,
                    windowPadding = padding,
                focusModifier = Modifier.focusRequester(bubbleFocus)
                        .then(if (hasShellHeader) Modifier.keyboardBridge(headerFocus) else Modifier),
                    onOpen = { companionSettings = false; companionOpen = true })
            }
        }
        }
    }
    // Last, so it floats above every screen, the drawer and the bubble.
    if (callUp) LiveShellBar(liveBar, statusTop)
    }
    }
    if (panes.moss == MossPlacement.Sheet) companionPanel(MossPlacement.Sheet)
    if (companionEditing || companionCreating) CompanionSettingsSheet(companion, manage, browseState, voice, live, companionTranscript,
        startAdding = companionCreating) { companionEditing = false; companionCreating = false }
    if (companionRoutines) companionNow.active?.let { a ->
        ScheduledSheet(companion, manage, browseState, a, onOpenChat = { ws, chat -> companionRoutines = false; open(Routes.thread(ws, chat)) },
            onDismiss = { companionRoutines = false })
    }
    }
}

private fun NavHostController.tab(route: String) = navigate(route) {
    // Drawer destinations always open their root, never a saved nested chat.
    popUpTo(graph.findStartDestination().id) { saveState = false }
    launchSingleTop = true
    restoreState = false
}

@Composable
private fun Graph(nav: NavHostController, start: String, hosts: HostsModel, browse: BrowseModel, manage: ManageModel,
    companionsTab: @Composable () -> Unit, companionScreen: @Composable (String) -> Unit,
    onThreadAction: (ThreadSummary, String) -> Unit) {
    val openPane: (Pane) -> Unit = { pane ->
        val thread = pane.thread_id
        val terminal = pane.terminal_id
        if (pane.kind == "chat" && thread != null) nav.navigate(Routes.thread(pane.workspace_id, thread))
        else if (pane.kind == "terminal" && terminal != null) nav.navigate(Routes.terminal(pane.workspace_id, terminal))
    }
    val openThread: (ThreadSummary) -> Unit = { nav.navigate(Routes.thread(it.workspace_id, it.thread_id)) }
    val openWorkspace: (String) -> Unit = { nav.navigate(Routes.workspace(it)) }
    val showHosts: () -> Unit = { nav.tab(Routes.HOSTS) }
    val openFile: (String, FileCitation) -> Unit = { ws, citation -> nav.navigate(Routes.file(ws, citation)) }
    val openAsked: (String, String) -> Unit = { ws, thread -> nav.navigate(Routes.thread(ws, thread)) }
    val pair: () -> Unit = {
        browse.state.value.hostId?.let { id -> if (browse.state.value.row?.view?.auth_state != "signing_out") hosts.showPairing(id) }
        nav.tab(Routes.HOSTS)
    }
    NavHost(nav, startDestination = start) {
        composable(Routes.HOME) {
            HomeScreen(browse, openPane, openThread, openWorkspace, showHosts, pair,
                // Docked windows have it in the sidebar, not floating over content.
                onNewChat = if (LocalWindowTier.current.docked) null else ({ nav.navigate(ManageRoutes.newChat(null)) }), onHistory = { nav.navigate(ManageRoutes.HISTORY) })
        }
        composable(Routes.WORKSPACES) {
            WorkspacesScreen(browse, openWorkspace, showHosts, pair, onNewChat = { nav.navigate(ManageRoutes.newChat(null)) },
                onHistory = { nav.navigate(ManageRoutes.HISTORY) }) { nav.navigate(ManageRoutes.ADD_WORKSPACE) }
        }
        composable(Routes.COMPANIONS) { companionsTab() }
        composable(Routes.COMPANION) { entry -> companionScreen(entry.arguments?.getString("id").orEmpty()) }
        composable(Routes.HOSTS) {
            val security = LocalAppLockControls.current?.let { { nav.navigate(Routes.SECURITY) } }
            HostsScreen(hosts, onUse = { nav.tab(Routes.HOME) }, onSecurity = security)
        }
        composable(Routes.SECURITY) {
            LocalAppLockControls.current?.let { SecuritySettingsScreen(it.model, it.auth, onHosts = { nav.tab(Routes.HOSTS) }) { nav.popBackStack() } }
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
        composable(Routes.THREAD) { entry ->
            val args = entry.arguments
            val ws = args?.getString("ws").orEmpty()
            ThreadRoute(hosts, browse, manage, ws, args?.getString("thread").orEmpty(), showHosts, onCitation = { openFile(ws, it) }, onThreadAction = onThreadAction,
                onOpenThread = { nav.navigate(Routes.thread(ws, it)) }, onOpenAgent = { childWs, child -> nav.navigate(Routes.thread(childWs, child)) }) { nav.popBackStack() }
        }
        composable(Routes.TERMINAL) { entry ->
            val args = entry.arguments
            val ws = args?.getString("ws").orEmpty()
            TerminalScreen(hosts, browse, ws, args?.getString("terminal").orEmpty(),
                onRelaunch = { nav.navigate(Routes.newTerminal(ws)) { popUpTo(Routes.TERMINAL) { inclusive = true } } }) { nav.popBackStack() }
        }
        composable(Routes.FILE) { entry ->
            val args = entry.arguments
            val ws = args?.getString("ws").orEmpty()
            SelectableFileRoute(hosts, browse, ws, args?.getString("path").orEmpty(),
                args?.getString("line")?.toLongOrNull()?.takeIf { it > 0 }, args?.getString("end")?.toLongOrNull()?.takeIf { it > 0 },
                onCitation = { openFile(ws, it) }, onOpenThread = openAsked) { nav.popBackStack() }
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

/** D-10 history, new chat and add-workspace routes. A created chat replaces the form in the back stack. */
private fun androidx.navigation.NavGraphBuilder.manageRoutes(nav: NavHostController, browse: BrowseModel, manage: ManageModel,
    openThread: (ThreadSummary) -> Unit, openWorkspace: (String) -> Unit) {
    composable(ManageRoutes.HISTORY) { HistoryScreen(browse, manage, openThread) { nav.popBackStack() } }
    val created: (String, String) -> Unit = { ws, thread ->
        nav.navigate(Routes.thread(ws, thread)) { popUpTo(nav.currentBackStackEntry?.destination?.id ?: 0) { inclusive = true } }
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
