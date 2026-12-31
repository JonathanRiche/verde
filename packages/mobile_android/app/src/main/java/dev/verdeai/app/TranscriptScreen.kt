package dev.verdeai.app

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.focusGroup
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Menu
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.draw.clip
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.focus.focusProperties
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import dev.verdeai.core.*
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch

internal const val TRANSCRIPT_LIST = "transcript-list"
internal const val JUMP_TO_BOTTOM = "Jump to latest"
internal const val LATEST_STRIP = "latest-strip"

/** What every item renderer gets: the model (render queries, actions) and shared callbacks. */
internal class TranscriptContext(
    val model: TranscriptModel,
    val now: Long,
    val onCitation: (FileCitation) -> Unit,
    /** The core's active turn start, for running-tool timers; null when idle. */
    val turnStartedAt: Long? = null,
    /** Known chats (this workspace first), to name child chats in orchestration cards. */
    val threads: List<ThreadSummary> = emptyList(),
    /** Opens another chat in this workspace by thread id; null when navigation is unavailable. */
    val onOpenThread: ((String) -> Unit)? = null,
    /** Opens a provider subagent's read-only transcript view by ref (tool_call_id or row_id). */
    val onOpenSubagent: ((String) -> Unit)? = null,
    val git: GitChangesModel? = null,
    /** Navigates to a companion or agent chat referenced by a markdown `@`-mention. */
    val onMention: (MentionRef) -> Unit = {},
)

/**
 * Per-kind renderers. Later lanes override one entry — D-07 `diff`, D-09 `approval` — via
 * `TranscriptRenderers.Default.copy(...)` without touching grouping, paging or scrolling.
 */
internal data class TranscriptRenderers(
    val message: @Composable (TranscriptItem.Message, TranscriptContext) -> Unit = { item, ctx -> MessageRow(item.row, ctx) },
    val tool: @Composable (TranscriptItem.Tool, TranscriptContext) -> Unit = { item, ctx -> ToolRow(item.row, child = false, onOpenSubagent = ctx.onOpenSubagent) },
    val toolGroup: @Composable (TranscriptItem.ToolGroup, TranscriptContext) -> Unit = { item, ctx -> ToolGroupCard(item, ctx) },
    val think: @Composable (TranscriptItem.Think, TranscriptContext) -> Unit = { item, ctx -> ThinkCard(item.row, ctx) },
    val diff: @Composable (TranscriptItem.Diff, TranscriptContext) -> Unit = { item, ctx -> DiffCard(item.row, ctx) },
    val notice: @Composable (TranscriptItem.Notice, TranscriptContext) -> Unit = { item, ctx -> NoticeRow(item.row, ctx) },
    val routine: @Composable (TranscriptItem.Routine, TranscriptContext) -> Unit = { item, ctx -> RoutineRow(item.row, ctx.now) },
    val decisionResolved: @Composable (TranscriptItem.DecisionResolved, TranscriptContext) -> Unit = { item, _ ->
        ResolvedDecisionSummary(item.resolved.title, item.resolved.answers)
    },
    val delegation: @Composable (TranscriptItem.Delegation, TranscriptContext) -> Unit = { item, _ -> DelegationRow(item.event) },
    val usage: @Composable (TranscriptItem.Usage, TranscriptContext) -> Unit = { item, _ -> UsageCard(item.usage) },
    val working: @Composable (TranscriptItem.Working, TranscriptContext) -> Unit = { item, ctx -> WorkingRow(item, ctx) },
    val approval: @Composable (TranscriptItem.Approval, TranscriptContext) -> Unit = ApprovalRenderer,
    val childNotice: @Composable (TranscriptItem.ChildNotice, TranscriptContext) -> Unit = { item, ctx -> ChildNotificationCard(item, ctx) },
    val voice: @Composable (TranscriptItem.Voice, TranscriptContext) -> Unit = { item, ctx -> VoiceBlock(item, ctx, compact = false) },
    val background: @Composable (TranscriptItem.Background, TranscriptContext) -> Unit = { item, ctx -> BackgroundTaskCard(item, ctx) },
) {
    @Composable
    fun Render(item: TranscriptItem, ctx: TranscriptContext) = when (item) {
        is TranscriptItem.Message -> message(item, ctx)
        is TranscriptItem.Tool -> tool(item, ctx)
        is TranscriptItem.ToolGroup -> toolGroup(item, ctx)
        is TranscriptItem.Think -> think(item, ctx)
        is TranscriptItem.Diff -> diff(item, ctx)
        is TranscriptItem.Notice -> notice(item, ctx)
        is TranscriptItem.Routine -> routine(item, ctx)
        is TranscriptItem.DecisionResolved -> decisionResolved(item, ctx)
        is TranscriptItem.Delegation -> delegation(item, ctx)
        is TranscriptItem.Usage -> usage(item, ctx)
        is TranscriptItem.Working -> working(item, ctx)
        is TranscriptItem.Approval -> approval(item, ctx)
        is TranscriptItem.ChildNotice -> childNotice(item, ctx)
        is TranscriptItem.Voice -> voice(item, ctx)
        is TranscriptItem.Background -> background(item, ctx)
        is TranscriptItem.CrewExchange -> CrewExchangeRow(item, ctx, this)
        is TranscriptItem.Extra -> item.content()
    }

    companion object { val Default = TranscriptRenderers() }
}

/** Transcript-level banner: host gates first (shared with browse), then this thread's own error. */
internal fun transcriptBanner(state: TranscriptState, nowMs: Long): Banner? {
    val browse = state.browse
    if (state.fatal) return Banner("Connection unavailable. Tap Retry to reconnect.", BannerAction.Retry, error=true)
    if (needsPairing(browse)) return Banner("This phone isn't paired with ${browse.row?.saved?.label ?: "this host"}.", BannerAction.Hosts, error=true)
    val host = browseBanner(
        if (state.thread == null) browse.copy(savedAtMs=null)
        else browse.copy(home=null, workspaces=null, savedAtMs=null),
        nowMs,
    )
    if (host != null && !host.slim) return host
    // A failed approval decision also lands in the thread error; the approval card reports it.
    // S19: a failed send is reported on its message row, not as a chat that couldn't load.
    val error = state.thread?.error?.takeIf { state.thread?.page?.loading != true && it != state.thread?.approval?.error && !state.sendFailed }
    if (error != null) {
        val text = when (error.code) {
            "reply_save_failed", "turn_updates_delayed" -> error.message
            else -> "Couldn't load this chat. ${error.message}".trim()
        }
        return Banner(text, BannerAction.Retry, error = true)
    }
    return host
}

internal enum class TranscriptPlaceholder { Loading, Missing, Offline, Empty, Error }

internal fun transcriptPlaceholder(state: TranscriptState): TranscriptPlaceholder? {
    val thread = state.thread
    val host = state.browse.host
    val unreachable = host?.connection_notice == true && host.connection in setOf("failed", "reconnecting", "offline")
    val syncError = state.browse.workspaces?.error != null || state.browse.home?.error != null
    return when {
        state.openQuestions.isNotEmpty() -> null
        thread != null && thread.rows.isNotEmpty() -> null
        thread?.page?.loading == true -> TranscriptPlaceholder.Loading
        thread?.error != null -> TranscriptPlaceholder.Error
        state.turn != null -> TranscriptPlaceholder.Loading
        thread != null && !thread.page.loading -> TranscriptPlaceholder.Empty
        state.focusError == "thread_unavailable" -> TranscriptPlaceholder.Missing
        state.fatal || state.browse.row?.fatal == true || !state.browse.networkAvailable || host?.phase == "failed" || unreachable || needsPairing(state.browse) -> TranscriptPlaceholder.Offline
        syncError || (state.focusError != null && state.focusError != "unavailable") -> TranscriptPlaceholder.Error
        state.focusError == "unavailable" -> TranscriptPlaceholder.Offline
        else -> TranscriptPlaceholder.Loading
    }
}

/** Navigation entry: one [TranscriptModel] per back-stack entry, bound to the target or selected host. */
@Composable
internal fun ThreadRoute(hosts: HostsModel, browse: BrowseModel, manage: ManageModel, workspaceId: String, threadId: String, onHosts: () -> Unit,
                         onCitation: (FileCitation) -> Unit = {}, onThreadAction: (ThreadSummary, String) -> Unit,
                         onOpenThread: ((String) -> Unit)? = null, onOpenAgent: ((ChatLinkedAgent) -> Unit)? = null,
                         onOpenSubagent: ((String) -> Unit)? = null,
                         onMention: (MentionRef) -> Unit = {},
                         hostId: String? = null, onBack: () -> Unit) {
    val browseState by browse.state.collectAsState()
    val targetHost = hostId?.takeIf { it.isNotEmpty() } ?: browseState.hostId
    LaunchedEffect(hostId) {
        if (!hostId.isNullOrEmpty() && hosts.state.value.active != hostId) {
            hosts.select(hostId)
        }
    }
    val model: TranscriptModel = viewModel(key = "transcript:${targetHost}:$workspaceId:$threadId",
        factory = viewModelFactory { initializer { TranscriptModel(hosts, browse.state, workspaceId, threadId, targetHostId = hostId?.takeIf { it.isNotEmpty() }, directRender = JniCoreBridge::renderQuery) } })
    val workspaces = if (browseState.hostId == targetHost) browseState.workspaces?.items.orEmpty() else emptyList()
    val threads = workspaces.find { it.workspace_id == workspaceId }?.threads.orEmpty()
    // Child chats may live in another workspace; this workspace's threads win the lookup.
    val knownThreads = threads + workspaces.filter { it.workspace_id != workspaceId }.flatMap { it.threads }
    val title = threads.find { it.thread_id == threadId }?.title
    val manageState by manage.state.collectAsState()
    val gitClient = LocalGitChangesClient.current
    val git = if (gitClient == null) null else viewModel<GitChangesModel>(key = "git:${targetHost}:${System.identityHashCode(gitClient)}:$workspaceId:$threadId",
        factory = viewModelFactory { initializer { GitChangesModel(GitChat(workspaceId, threadId), gitClient) } })
    val lifecycleState by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    LaunchedEffect(git, lifecycleState) { if (lifecycleState == Lifecycle.State.RESUMED) git?.focus() }
    // An "Ask agent" selection from the file or diff viewer arrives with this navigation.
    LaunchedEffect(model) { PromptHandoff.take(targetHost, workspaceId, threadId)?.let(model.composer::ask) }
    // A Changes-view Comment arrives as draft text: appended and focused, never sent.
    LaunchedEffect(model) { CommentHandoff.take(targetHost, workspaceId, threadId)?.let(model.composer::appendComment) }
    // The share sheet already added to the core's draft; it always opens the chat anew, with its own model.
    LaunchedEffect(model) { if (SharedDraftHandoff.take(targetHost, workspaceId, threadId)) model.composer.showNotice(ADDED_TO_DRAFT) }
    TranscriptScreen(model, title, onBack, onHosts, { targetHost?.let(hosts::retry); browse.refresh() }, onCitation,
        onMention = onMention,
        canEditThread = manageState.view?.can_create_threads == true, onThreadAction = onThreadAction,
        gitChanges = git, threads = knownThreads, onOpenThread = onOpenThread, onOpenAgent = onOpenAgent, onOpenSubagent = onOpenSubagent, bottomBar = { m, s -> ChatComposer(m, s) })
}

/** One flexible title slot: subtitles never cost the title its second line. */
@Composable
internal fun TranscriptTitle(title: String, provider: String?, context: String? = null) {
    val measurer = rememberTextMeasurer()
    val style = MaterialTheme.typography.bodyMedium
    val defaultScale = LocalDensity.current.fontScale == 1f
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        // Measure at the exact slot width before layout, avoiding a subtitle/height feedback frame.
        val layout = measurer.measure(AnnotatedString(title), style = style, maxLines = 2, overflow = TextOverflow.Ellipsis,
            constraints = Constraints(maxWidth = constraints.maxWidth))
        Column {
            Text(title, maxLines = 2, overflow = TextOverflow.Ellipsis, style = style)
            if (defaultScale && layout.lineCount == 1 && !layout.hasVisualOverflow && (provider != null || context != null)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    // "workspace · Device", then the provider.
                    context?.let { Text(if (provider != null) "$it \u00b7" else it, maxLines = 1, overflow = TextOverflow.Ellipsis,
                        style = MaterialTheme.typography.labelSmall, color = VerdeColors.Muted, modifier = Modifier.weight(1f, fill = false)) }
                    if (provider != null) ProviderGlyph(provider, Modifier.size(12.dp))
                    if (provider != null) Text(PROVIDERS.find { it.first == provider }?.second ?: provider.replaceFirstChar { it.uppercase() },
                        maxLines = 1, overflow = TextOverflow.Ellipsis,
                        style = MaterialTheme.typography.labelSmall, color = VerdeColors.Muted)
                }
            }
        }
    }
}

/**
 * Tells [model] whether its chat is on display. Not merely composed: a download's job keeps the core in
 * the foreground after verde is left, and a reply that comes then is unread. A Live call needs its
 * companion's chat also then ([throughCalls]).
 */
@Composable
internal fun ChatVisibility(model: TranscriptModel, throughCalls: Boolean = false) {
    val state by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    val call by LiveCalls.active.collectAsState()
    val shown = state.isAtLeast(Lifecycle.State.STARTED) || (throughCalls && call)
    DisposableEffect(model, shown) {
        model.setVisible(shown)
        onDispose { model.setVisible(false) }
    }
}

@OptIn(ExperimentalMaterial3Api::class, androidx.compose.ui.ExperimentalComposeUiApi::class)
@Composable
internal fun TranscriptScreen(
    model: TranscriptModel,
    title: String?,
    onBack: () -> Unit,
    onHosts: () -> Unit,
    onRetryConnection: () -> Unit,
    onCitation: (FileCitation) -> Unit = {},
    onMention: (MentionRef) -> Unit = {},
    renderers: TranscriptRenderers = TranscriptRenderers.Default,
    canEditThread: Boolean = false,
    onThreadAction: ((ThreadSummary, String) -> Unit)? = null,
    threads: List<ThreadSummary> = emptyList(),
    onOpenThread: ((String) -> Unit)? = null,
    onOpenAgent: ((ChatLinkedAgent) -> Unit)? = null,
    onOpenSubagent: ((String) -> Unit)? = null,
    gitChanges: GitChangesModel? = null,
    /** D-08 swaps in the composer; the default is the stop bar. */
    bottomBar: @Composable (TranscriptModel, TranscriptState) -> Unit = { m, s -> StopBar(m, s) },
) {
    val state by model.state.collectAsState()
    ChatVisibility(model)
    val items = remember(state.thread, state.removed) {
        val shown = state.thread?.let(::transcriptItems).orEmpty().filterNot { it is TranscriptItem.Message && it.row.id in state.removed }
        withSkillUses(shown, model.mediaOrigin.hostId, model.workspaceId, model.threadId)
    }
    // Keep the timer in view while reading earlier messages or asking a question.
    val working = items.lastOrNull() as? TranscriptItem.Working
    val feed = remember(items) { if (working == null) items else items.dropLast(1) }
    val now = rememberNow(state.turn?.started_at_ms != null)
    val context = TranscriptContext(model, now, onCitation, state.turn?.started_at_ms, threads, onOpenThread, onOpenSubagent, gitChanges, onMention)
    val openDrawer = LocalWorkspaceMenu.current
    val tier = LocalWindowTier.current
    // Kept across a fold or rotation (the activity is recreated).
    var agentsOpen by rememberSaveable(model.workspaceId, model.threadId) { mutableStateOf(false) }
    var agentsKeyboardEntered by remember(model) { mutableStateOf(false) }
    val agentsInputMode = androidx.compose.ui.platform.LocalInputModeManager.current
    // The side panel only beside a chat that keeps its minimum width; otherwise it is a sheet. A panel
    // the window can no longer fit (e.g. the companion opened beside this chat) closes, and comes back
    // when the room does.
    var paneWidthDp by remember { mutableStateOf<Float?>(null) }
    val roomy = paneWidthDp?.let(::agentsPanelFits) ?: true
    var agentsSqueezed by remember(model) { mutableStateOf(false) }
    LaunchedEffect(roomy, tier.wide) {
        if (!roomy && agentsOpen && tier.wide) { agentsOpen = false; agentsSqueezed = true }
        else if (roomy && agentsSqueezed) { agentsSqueezed = false; agentsOpen = true }
    }
    val wideAgents = tier.wide && roomy
    val setAgentsPanelVisible = LocalAgentsPanelVisible.current
    DisposableEffect(agentsOpen, wideAgents) {
        setAgentsPanelVisible(agentsOpen && wideAgents)
        onDispose { setAgentsPanelVisible(false) }
    }
    var chatMenu by remember { mutableStateOf(false) }
    val find = state.thread?.find
    var findFocus by remember(model) { mutableIntStateOf(0) }
    val openFind = { model.openFind(); findFocus += 1 }
    val covered = LocalAppLocked.current
    val jump = remember { TranscriptJump() }
    // A8-6: where Shift+Tab lands when it leaves the top of the transcript (the header's last control).
    val headerFocus = remember { androidx.compose.ui.focus.FocusRequester() }
    val headerEntry = remember { androidx.compose.ui.focus.FocusRequester() }
    val composerFocus = remember { androidx.compose.ui.focus.FocusRequester() }
    val agentsFocus = remember { androidx.compose.ui.focus.FocusRequester() }
    LaunchedEffect(agentsOpen, wideAgents) {
        agentsKeyboardEntered = false
        if (agentsOpen && wideAgents && agentsInputMode.inputMode == androidx.compose.ui.input.InputMode.Keyboard) {
            agentsFocus.requestFocus()
            agentsKeyboardEntered = true
        }
    }
    val tabletop = rememberTabletopHinge()
    val columnBounds = remember { mutableStateOf<androidx.compose.ui.geometry.Rect?>(null) }
    val transcriptDensity = LocalDensity.current
    Box(Modifier.fillMaxSize().onSizeChanged { paneWidthDp = with(transcriptDensity) { it.width.toDp().value } }.onPreviewKeyEvent { event ->
        if (!agentsOpen || !wideAgents || event.type != androidx.compose.ui.input.key.KeyEventType.KeyDown) false
        else when (event.key) {
            androidx.compose.ui.input.key.Key.Escape -> { agentsOpen = false; true }
            androidx.compose.ui.input.key.Key.Tab -> if (!agentsKeyboardEntered) {
                agentsInputMode.requestInputMode(androidx.compose.ui.input.InputMode.Keyboard)
                agentsFocus.requestFocus()
                agentsKeyboardEntered = true
                true
            } else false
            else -> false
        }
    }) {
    Column(Modifier.fillMaxSize()
        .chatFindKeys(find?.active == true, openFind, model::closeFind, enabled = !covered && !chatMenu && !agentsOpen && state.thread != null, step = model::stepFind)
        .padding(end = if (agentsOpen && wideAgents) AGENTS_PANEL_WIDTH_DP.dp else 0.dp).then(if (tabletop != null) Modifier.onGloballyPositioned { columnBounds.value = it.boundsInWindow() } else Modifier)) {
        Box(Modifier.focusRequester(headerEntry).keyboardRegion(composerFocus)) {
        VerdeTopBar(
            title = {
                TranscriptTitle(state.thread?.thread?.title ?: title ?: "Chat", state.thread?.thread?.provider, LocalChatContext.current(model.workspaceId))
            },
            showWorkspaceMenu = false,
            chat = true,
            navigationIcon = {
                // Beside a permanent sidebar neither has a job: chats are switched from the list.
                if (LocalBackVisible.current ?: !tier.docked) Row {
                    IconButton(onClick = onBack, modifier = Modifier.named("Back")) { Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = null) }
                    openDrawer?.let { open ->
                        IconButton(onClick = open, modifier = Modifier.named("Open workspace drawer")) { Icon(Icons.Filled.Menu, contentDescription = null) }
                    }
                }
            },
            actions = {
                val hasMenu = onThreadAction != null || LocalNewChat.current != null
                val findInMenu = hasMenu && findInMenu()
                if (!findInMenu) ChatFindButton(openFind, enabled = state.thread != null)
                TextButton(onClick = { agentsOpen = !agentsOpen }, modifier = Modifier.heightIn(min = 48.dp).named("Show linked agents")) { Text("Agents") }
                // Git actions never sit before ⋯: they get the row under the header.
                val onNewChat = LocalNewChat.current
                if (hasMenu) Box(Modifier.focusRequester(headerFocus)) {
                    val thread = state.thread?.thread
                    IconButton(onClick = { chatMenu = true }, enabled = thread != null || onNewChat != null, modifier = Modifier.named("Chat actions")) {
                        Icon(Icons.Filled.MoreVert, contentDescription = null, modifier = Modifier.rotate(90f))
                    }
                    DropdownMenu(expanded = chatMenu, onDismissRequest = { chatMenu = false }) {
                        LiveOverMenu()
                        if (findInMenu) DropdownMenuItem(text = { Text("Find in chat") }, enabled = thread != null, onClick = { chatMenu = false; openFind() })
                        onNewChat?.let { newChat ->
                            DropdownMenuItem(text = { Text("New chat") }, onClick = { chatMenu = false; newChat() })
                            if (onThreadAction != null) HorizontalDivider(color = VerdeColors.Border)
                        }
                        if (onThreadAction != null) listOf("Rename chat" to "rename", "Sync chat" to "sync", "Close chat" to "close").forEach { (label, action) ->
                            DropdownMenuItem(text = { Text(label) },
                                enabled = canEditThread && thread != null &&
                                    (action != "sync" || (!activeStatus(thread.status) && thread.status != "waiting_approval")),
                                onClick = { chatMenu = false; thread?.let { onThreadAction(it, action) } })
                        }
                    }
                }
            })
        }
        CoreChatFindBar(model, find, findFocus)
        gitChanges?.let { GitChangesHeader(it) }
        LocalCompanionOrigin.current(model.workspaceId, model.threadId)?.let { CompanionOriginStrip(it) }
        LocalCompanionAsked.current(model.workspaceId, model.threadId).takeIf { it.isNotEmpty() }?.let { AskedChips(it) }
        val retryAll = { onRetryConnection(); model.retry() }
        val banner = transcriptBanner(state, now)
        banner?.takeUnless { it.slim }?.let { banner ->
            BannerCard(banner, onRetry = retryAll, onHosts = onHosts)
        }
        // A-KB: a tap on the transcript (not taken by a control) or a scroll drag puts the keyboard away.
        val dismissKeyboard = rememberKeyboardDismiss()
        // A8-6: a long chat doesn't stand between the header and the composer. Tab from the header
        // skips to the composer; Shift+Tab from the composer comes back into the transcript at the
        // newest row. Inside, Tab walks every control (Copy code, tool rows, Copy output) and goes
        // on to the composer instead of wrapping back to the header.
        val newestFocus = remember { androidx.compose.ui.focus.FocusRequester() }
        val groupTab = remember { GroupTabHolder() }
        val focusManager = androidx.compose.ui.platform.LocalFocusManager.current
        val tabScope = rememberCoroutineScope()
        var transcriptFocused by remember { mutableStateOf(false) }
        Box(Modifier.weight(1f).fillMaxWidth().dismissKeyboardOnTouch(dismissKeyboard)
            .onPreviewKeyEvent { event ->
                val tab = event.key == androidx.compose.ui.input.key.Key.Tab &&
                    event.type == androidx.compose.ui.input.key.KeyEventType.KeyDown
                if (tab) {
                    // On screen older rows are above: Shift+Tab walks up to older rows (the reversed
                    // list's "next"), Tab down to newer ones; leaving the top goes to the header,
                    // leaving the bottom to the composer, never the other way round.
                    val back = event.isShiftPressed
                    // S49: inside an expanded tool group, Tab walks its children top to bottom first.
                    val inGroup = groupTab.owner?.tab(back) == true
                    if (!inGroup) focusManager.moveFocus(if (back) androidx.compose.ui.focus.FocusDirection.Next else androidx.compose.ui.focus.FocusDirection.Previous)
                    tabScope.launch {
                        withFrameNanos { }
                        withFrameNanos { }
                        if (!transcriptFocused) runCatching { (if (back) headerFocus else composerFocus).requestFocus() }
                    }
                }
                tab
            }
            .onFocusChanged { transcriptFocused = it.hasFocus }
            .focusProperties {
                @Suppress("DEPRECATION") @OptIn(androidx.compose.ui.ExperimentalComposeUiApi::class)
                // The list reverses Tab's search direction. Redirect at its boundary before
                // the search wraps back into the destination and loses the header.
                exit = { direction ->
                    when (direction) {
                        androidx.compose.ui.focus.FocusDirection.Next -> headerFocus
                        androidx.compose.ui.focus.FocusDirection.Previous -> composerFocus
                        else -> androidx.compose.ui.focus.FocusRequester.Default
                    }
                }
                @Suppress("DEPRECATION") @OptIn(androidx.compose.ui.ExperimentalComposeUiApi::class)
                enter = { direction ->
                    if (direction == androidx.compose.ui.focus.FocusDirection.Next) composerFocus
                    else androidx.compose.ui.focus.FocusRequester.Default
                }
            }.focusGroup()) {
            CompositionLocalProvider(LocalDismissKeyboard provides dismissKeyboard, LocalNewestFocus provides newestFocus, LocalGroupTab provides groupTab) {
            when (val placeholder = transcriptPlaceholder(state)) {
                null -> TranscriptList(feed, state, context, renderers, jump = jump)
                else -> Placeholder(placeholder, retryAll)
            }
            }
            banner?.takeIf { it.slim }?.let { SlimBanner(it.text, Modifier.align(Alignment.TopCenter).padding(top = 8.dp)) }
        }
        // A8-6: Shift+Tab from the composer's first control goes into the transcript at the newest
        // message (not the oldest one on screen); within the composer it moves back as usual.
        // F7: half-opened with a horizontal fold (tabletop), the transcript ends at the hinge and the
        // composer and its controls sit below it; nothing crosses the fold.
        val lower = tabletop?.let { (hingeTop, hingeBottom) ->
            val density = LocalDensity.current
            val bottom = columnBounds.value?.bottom ?: return@let null
            val parts = hingeSegments(columnBounds.value?.top ?: 0f, bottom, hingeTop, hingeBottom,
                with(density) { 8.dp.toPx() }) ?: return@let null
            with(density) { parts.gap.toDp() to parts.after.toDp() }
        }
        if (lower != null) Spacer(Modifier.height(lower.first))
        Column(if (lower != null) Modifier.fillMaxWidth().height(lower.second) else Modifier.fillMaxWidth()) {
        if (working != null) Box(Modifier.padding(horizontal = 12.dp)) { renderers.working(working, context) }
        state.thread?.orchestration?.let { AgentsWaitingBar(it, state.thread) { agentsOpen = true } }
        // U1: running background commands stay in view above the composer.
        state.thread?.background_tasks?.takeIf { it.isNotEmpty() }?.let { tasks -> RunningTasksBar(tasks) { jump.target = it } }
        state.turn?.takeIf { it.not_asking && activeTurn(it.status) }?.let { turn -> NotAskingBar { model.approvals.askAgain(turn.turn_id) } }
        Box(Modifier.fillMaxWidth().keyboardRegion(headerEntry, newestFocus)) {
            CompositionLocalProvider(LocalComposerFocus provides composerFocus) { bottomBar(model, state) }
        }
        }
    }
    if (agentsOpen) {
        val workspaceLabels = state.browse.workspaces?.items.orEmpty().associate { it.workspace_id to it.label }
        val openAgent: (ChatLinkedAgent) -> Unit = { agent ->
            agentsOpen = false
            if (onOpenAgent != null) onOpenAgent(agent) else onOpenThread?.invoke(agent.local_thread_id)
        }
        // A provider subagent opens its own read-only transcript view (falling back to scroll if unavailable).
        val showSubagent: (ChatSubagent) -> Unit = { agent ->
            agentsOpen = false
            if (onOpenSubagent != null) onOpenSubagent(subagentRef(agent)) else jump.target = agent.row_id
        }
        val provider = state.thread?.thread?.provider
        if (wideAgents) {
            androidx.activity.compose.BackHandler { agentsOpen = false }
            Surface(Modifier.align(Alignment.CenterEnd).width(AGENTS_PANEL_WIDTH_DP.dp).fillMaxHeight(), color = VerdeColors.Panel) {
                AgentsPanel(state.thread?.orchestration, { agentsOpen = false }, openAgent, workspaceLabels, entryFocus = agentsFocus,
                    provider = provider, showSubagent = showSubagent, onRetry = model::retry)
            }
        } else AgentsSheet(state.thread?.orchestration, { agentsOpen = false }, openAgent, workspaceLabels, provider, showSubagent, model::retry)
    }
    gitChanges?.let { GitChangesLayer(it) }
    }
}

@Composable
internal fun BannerCard(banner: Banner, onRetry: () -> Unit, onHosts: () -> Unit) {
    Card(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp),
        colors = CardDefaults.cardColors(containerColor =
            if (banner.error) MaterialTheme.colorScheme.errorContainer else MaterialTheme.colorScheme.secondaryContainer)) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text(banner.text)
            if (banner.busy) LinearProgressIndicator(Modifier.fillMaxWidth())
            when (banner.action) {
                BannerAction.Retry -> TextButton(onClick = onRetry, modifier = Modifier.heightIn(min = 48.dp)) { Text("Retry") }
                BannerAction.Hosts -> TextButton(onClick = onHosts, modifier = Modifier.heightIn(min = 48.dp)) { Text("Open hosts") }
                null -> Unit
            }
        }
    }
}

@Composable
private fun Placeholder(kind: TranscriptPlaceholder, onRetry: () -> Unit) {
    Column(Modifier.fillMaxSize().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically)) {
        when (kind) {
            TranscriptPlaceholder.Loading -> { CircularProgressIndicator(); Text("Loading conversation…") }
            TranscriptPlaceholder.Missing -> Text("This chat is no longer on the host.")
            TranscriptPlaceholder.Offline -> {
                Text("This conversation will load when the host is reachable.")
                Button(onClick = onRetry) { Text("Retry") }
            }
            TranscriptPlaceholder.Empty -> Text("No messages yet.")
            TranscriptPlaceholder.Error -> {
                Text("Couldn't load this conversation.")
                Button(onClick = onRetry) { Text("Retry loading") }
            }
        }
    }
}

/** How close (in items) to the oldest loaded row before the next page is requested. */
private const val PREFETCH_ITEMS = 5

@Composable
internal fun TranscriptList(items: List<TranscriptItem>, state: TranscriptState, ctx: TranscriptContext, renderers: TranscriptRenderers,
    spacing: Dp = 8.dp, contentPadding: PaddingValues = PaddingValues(horizontal = 12.dp, vertical = 8.dp), jump: TranscriptJump? = null,
    cardView: List<String> = emptyList(), find: ChatFind? = state.thread?.find) {
    // Newest first + reverseLayout: index 0 sits at the bottom, so growth of the streaming row
    // and older pages prepended at the top both leave the reading position alone.
    val reversed = remember(items, state.inbox, state.openQuestions, state.resolvedQuestions, state.recentlyResolvedQuestions) {
        val inbox = state.inbox ?: return@remember items.asReversed()
        val cards = (state.resolvedQuestions + state.recentlyResolvedQuestions + state.openQuestions).distinctBy { it.id }
        val extras = questionInlines(items, cards) { card ->
            TranscriptItem.Extra("question:${card.id}") { InboxQuestion(inbox, card) }
        }
        val shown = extras.mapTo(mutableSetOf()) { it.item.key }
        val settled = cards.filter { it.status == "resolved" && "question:${it.id}" in shown }.mapTo(mutableSetOf()) { it.id }
        // Merged first: a card may be anchored at the very row it replaces.
        settleDelegations(mergeInlineAt(items, extras), cards, settled).asReversed()
    }
    val list = rememberLazyListState()
    val scope = rememberCoroutineScope()
    val density = LocalDensity.current
    val atBottom by remember { derivedStateOf { list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset < 48 } }
    // Follow new output only while the reader is at the bottom; changed by user scrolls only.
    var follow by rememberSaveable { mutableStateOf(true) }
    LaunchedEffect(list) {
        // Updated while (and as) a scroll settles, never by an insertion shifting the anchor.
        var moving = false
        snapshotFlow { list.isScrollInProgress to atBottom }.collect { (scrolling, bottom) ->
            if (scrolling || moving) follow = bottom
            moving = scrolling
        }
    }
    val newest = reversed.firstOrNull()?.key
    val page = state.thread?.page
    val detached = page?.detached_from_tail == true
    LaunchedEffect(newest, reversed.size, detached) { if (follow && !detached && reversed.isNotEmpty()) list.scrollToItem(0) }
    // F3 / A7-5: across a fold/unfold or any resize (each recreates the activity) the reader keeps the
    // row at the top of the screen where it was, found by its key: the TOP row and its gap below the
    // viewport's top edge (the restored index anchored the bottom row, so the top drifted each cycle).
    var anchorKey by rememberSaveable { mutableStateOf<String?>(null) }
    var anchorGap by rememberSaveable { mutableIntStateOf(0) }
    val currentItems by rememberUpdatedState(reversed)
    var anchored by remember { mutableStateOf(false) }
    LaunchedEffect(list) {
        snapshotFlow { Triple(anchored && list.isScrollInProgress, list.firstVisibleItemIndex, list.firstVisibleItemScrollOffset) }.collect { (scrolling, _, _) ->
            // Only real scrolls after the restore below move the anchor; a relayout at a new width
            // shifts offsets too, and recording those made the row drift on every fold cycle.
            if (!scrolling) return@collect
            val info = list.layoutInfo
            val top = info.visibleItemsInfo.filter { it.index < currentItems.size }.maxByOrNull { it.index } ?: return@collect
            anchorKey = currentItems[top.index].key
            anchorGap = topGap(info, top)
        }
    }
    LaunchedEffect(reversed.isNotEmpty()) {
        if (anchored || reversed.isEmpty()) return@LaunchedEffect
        try {
            val key = anchorKey ?: return@LaunchedEffect
            if (follow) return@LaunchedEffect
            val index = reversed.indexOfFirst { it.key == key }
            if (index < 0) return@LaunchedEffect
            if (list.layoutInfo.visibleItemsInfo.none { it.index == index }) list.scrollToItem(index)
            // Re-applied while the new layout settles (the Latest strip and composer find their size
            // after the first frames), so the row ends exactly where it was.
            repeat(8) {
                withFrameNanos { }
                val info = list.layoutInfo
                val row = info.visibleItemsInfo.find { it.index == index } ?: return@repeat
                val delta = anchorGap - topGap(info, row)
                if (delta != 0) list.scrollBy(delta.toFloat())
                kotlinx.coroutines.delay(60)
            }
        } finally {
            anchored = true
        }
    }
    val context = state.inbox?.context?.collectAsState()?.value
    LaunchedEffect(context, state.thread?.rows?.size, state.thread?.page?.loading) {
        val card = context?.takeIf { it.belongsTo(state.workspaceId, state.threadId) } ?: return@LaunchedEffect
        val thread = state.thread ?: return@LaunchedEffect
        if (thread.page.loading && thread.rows.isEmpty()) return@LaunchedEffect
        val target = questionAnchor(card, thread.rows) ?: thread.rows.lastOrNull { it.role == "assistant" || it.role == "user" }?.id
        if (target != null) jump?.target = target
        state.inbox?.context?.compareAndSet(card, null)
    }
    // Reply: a quote's source message, through the same scroll-and-outline as a task jump.
    LaunchedEffect(ctx.model.revealRequest) {
        val id = ctx.model.revealRequest ?: return@LaunchedEffect
        jump?.target = id
        ctx.model.revealRequest = null
    }
    // U1: the running-tasks bar (and the Agents panel's subagents) scroll to a row.
    LaunchedEffect(jump?.target) {
        val id = jump?.target ?: return@LaunchedEffect
        val index = reversed.indexOfFirst { it.showsRow(id) }
        if (index >= 0) {
            follow = false
            // (a) / A7-9: outline the task for a moment so the eye finds it, as on iOS: first, so it
            // shows even when the row is already in view or the scroll is interrupted.
            jump.highlight = id
            scope.launch { kotlinx.coroutines.delay(2_500); if (jump.highlight == id) jump.highlight = null }
            // S41: the row lands clear of the Latest strip that appears once the list leaves the bottom.
            runCatching { list.showBackgroundTask(index, with(density) { 12.dp.roundToPx() }) }
        }
        jump.target = null
    }
    val findTarget = find?.active_message_id
    val findItemKey = findTarget?.let { id -> reversed.firstOrNull { it.showsRow(id) }?.key }
    LaunchedEffect(findItemKey, findTarget, find?.active_occurrence_index, find?.query) {
        val key = findItemKey ?: return@LaunchedEffect
        val index = reversed.indexOfFirst { it.key == key }
        if (index < 0) return@LaunchedEffect
        val visible = list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == index }
        val fullyVisible = visible != null &&
            visible.offset >= list.layoutInfo.viewportStartOffset &&
            visible.offset + visible.size <= list.layoutInfo.viewportEndOffset
        if (!fullyVisible) {
            follow = false
            list.scrollToItem(index)
        }
    }
    LaunchedEffect(list, detached) {
        if (!detached) return@LaunchedEffect
        snapshotFlow { list.isScrollInProgress && list.firstVisibleItemIndex <= 1 }
            .collect { if (it) ctx.model.loadNewer() }
    }
    LaunchedEffect(list, page) {
        snapshotFlow { Triple(follow, list.layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: 0, list.layoutInfo.totalItemsCount) }
            .distinctUntilChanged()
            .collect { (following, top, total) ->
                // Only auto-prefetch older pages once the reader has scrolled up away from the live tail,
                // so opening a thread with collapsed tool calls never triggers an unsolicited history fetch.
                if (!following && total > 0 && top >= total - PREFETCH_ITEMS) ctx.model.loadOlder()
            }
    }
    val visibleFind = if (LocalAppLocked.current) null else find
    val anchor = remember(list, scope) { DisclosureAnchor(list, scope) }
    val hostId = ctx.model.mediaOrigin.hostId
    val disclosures = remember(hostId, ctx.model.workspaceId, ctx.model.threadId, cardView) {
        OpenedCards.of(hostId, ctx.model.workspaceId, ctx.model.threadId, cardView)
    }
    // A2-6: "Jump to latest" takes its own strip under the transcript instead of floating over text.
    Column(Modifier.fillMaxSize()) {
    Box(Modifier.weight(1f).fillMaxWidth()) {
        CompositionLocalProvider(LocalDisclosureAnchor provides anchor, LocalDisclosureStore provides disclosures, LocalTranscriptJump provides jump,
            LocalTranscriptFind provides visibleFind) {
        LazyColumn(Modifier.fillMaxSize().testTag(TRANSCRIPT_LIST).keepTopRowOnResize(list) { atBottom }, state = list, reverseLayout = true,
            contentPadding = contentPadding, verticalArrangement = Arrangement.spacedBy(spacing, Alignment.Bottom)) {
            itemsIndexed(reversed, key = { _, it -> it.key }, contentType = { _, it -> it::class }) { index, item ->
                val newest = LocalNewestFocus.current
                CompositionLocalProvider(LocalTranscriptIndex provides index) {
                    // A8-6: the newest row takes focus when Shift+Tab comes back from the composer.
                    Box(if (index == 0 && newest != null) Modifier.focusRequester(newest) else Modifier) {
                        TranscriptItemFrame(item) {
                            // R8: rows react through this chat (`chat_react`).
                            CompositionLocalProvider(LocalReact provides ctx.model::react) { renderers.Render(item, ctx) }
                        }
                    }
                }
            }
            item(key = "page-header", contentType = "header") { PageHeader(page, ctx.model) }
        }
        }
        ApprovalBanner(reversed, list, ctx.model.approvals, Modifier.align(Alignment.TopCenter))
    }
    // S42: "Latest" is one full-width strip under the transcript (as on iOS), never a pill over it.
    if (detached || (!atBottom && reversed.isNotEmpty())) TranscriptLatestStrip(detached) {
        follow = true
        if (detached) ctx.model.jumpToLatest() else scope.launch { list.animateScrollToItem(0) }
    }
    }
}

@Composable
private fun PageHeader(page: ChatPage?, model: TranscriptModel) {
    Box(Modifier.fillMaxWidth().padding(8.dp), contentAlignment = Alignment.Center) {
        when {
            page == null -> Unit
            page.loading -> Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
                CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp)
                Text("Loading earlier messages…", style = MaterialTheme.typography.bodySmall)
            }
            page.has_older -> TextButton(onClick = { model.loadOlder(force = true) }) { Text("Load earlier messages") }
            else -> Text("Start of conversation", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.outline)
        }
    }
}

/** A negative logical offset insets a row from the physical bottom in this reversed list. The strip/bar are outside it. */
internal suspend fun LazyListState.showBackgroundTask(index: Int, bottomGap: Int) {
    animateScrollToItem(index, -bottomGap)
}

/** A8-6: focus for the newest transcript row (Shift+Tab from the composer lands there). */
internal val LocalNewestFocus = staticCompositionLocalOf<androidx.compose.ui.focus.FocusRequester?> { null }

// ---- Default renderers ----

@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun MessageRow(row: ChatRow, ctx: TranscriptContext) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    var menu by remember { mutableStateOf(false) }
    // The block a long-press landed on (Reply to just that block); cleared when the menu closes.
    var block by remember { mutableStateOf<BlockQuote?>(null) }
    val pressBlock: (BlockQuote) -> Unit = remember { { block = it; menu = true } }
    var selecting by remember { mutableStateOf(false) }
    // A6-2: closing a menu or the Select text dialog returns focus here, not to the header's Back.
    val rowFocus = remember { androidx.compose.ui.focus.FocusRequester() }
    var refocus by remember { mutableIntStateOf(0) }
    val dismissKeyboard = LocalDismissKeyboard.current
    // Steers from an orchestrating parent agent show only its words, labelled with who sent them (R6).
    val steer = remember(row.role, row.body) { parentSteerBody(row.role, row.body) }
    val directory = LocalCompanionDirectory.current
    val author = remember(row, directory) { messageAuthor(row, directory.byId, directory.byThread) }
    val mine = author is MessageAuthor.Human
    val agent = author is MessageAuthor.Companion || author is MessageAuthor.Agent
    val body = steer ?: row.body
    val colors = MaterialTheme.colorScheme
    // A7-4: Tab goes from the card to its own controls (Copy code, links) before the next row, and
    // the card's focus stop has a name.
    val who = authorLabel(author, row.author.ifEmpty { "Assistant" })
    val replyAuthor = who.removeSuffix(" \u00b7 steered")
    Box(Modifier.fillMaxWidth().then(rememberGroupTab(expanded = true)), contentAlignment = if (mine) Alignment.CenterEnd else Alignment.CenterStart) {
        Column(
            Modifier.fillMaxWidth()
                .background(when { agent -> VerdeColors.Panel; mine -> VerdeColors.UserBubble; else -> VerdeColors.Assistant }, RoundedCornerShape(10.dp))
                .border(1.dp, if (mine) VerdeColors.UserBubble else VerdeColors.Border, RoundedCornerShape(10.dp))
                // S29: a message is focusable and long-pressable, not an unnamed tap target (the
                // transcript already puts the keyboard away on a tap).
                .focusRequester(rowFocus)
                .semantics { contentDescription = "$who message" }
                .focusable()
                // While selecting text, a held press belongs to the selection, not the menu.
                .longPressMenu("Message actions") { if (!selecting) menu = true }
                .padding(horizontal = 12.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                when (author) {
                    is MessageAuthor.Companion -> author.avatar?.let { CompanionAvatar(it, CompanionState.Idle, size = 18.dp, badges = false, still = true) }
                    is MessageAuthor.Human -> Unit
                    else -> ProviderGlyph(row.author, Modifier.size(16.dp))
                }
                Text(who, style = MaterialTheme.typography.labelMedium, color = if (agent) colors.primary else colors.onSurfaceVariant)
                deliveryLabel(row.delivery)?.let {
                    Text(it, style = MaterialTheme.typography.labelSmall, color = if (row.delivery == "failed") colors.error else colors.outline)
                }
            }
            row.reply_to?.let { reply ->
                val devices by ctx.model.replyDevices.collectAsState()
                ReplyQuoteBlock(reply, device = ctx.model.replyDevice(reply, devices)) { ctx.model.reveal(reply.message_id) }
            }
            if (row.attachments.isNotEmpty()) AttachmentStrip(row, ctx)
            if (mine && row.delivery == "failed") FailedSend(row, ctx.model)
            if (body.isNotEmpty() && selecting) {
                val text = renderedPlainText(body, ctx.model)
                val reply = if (replyable(row, text, ctx.model.latestComposer()?.can_reply == true))
                    { quote: String -> selecting = false; ctx.model.composer.setReply(replyMessageId(row), quote, replyAuthor) } else null
                SelectTextPanel(text, reply) {
                    selecting = false
                    refocus++
                }
            } else if (body.isNotEmpty()) {
                // A2-11: prompts and replies share the core's markdown AST (desktop
                // transcriptBodyUsesMarkdown), so `code` and **bold** in a prompt render. It is safe
                // by construction: only http(s)/mailto links are tappable and remote images never load.
                CompositionLocalProvider(LocalBlockPress provides pressBlock) {
                    CompositionLocalProvider(LocalFindHighlight provides LocalTranscriptFind.current.highlightFor(row)) {
                        MarkdownText(streamTail(row.copy(body = body)), ctx.model, ctx.onCitation, streaming = row.delivery == "streaming", onMention = ctx.onMention)
                    }
                }
            }
            ReactionChips(row)
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false; block = null }) {
            LiveOverMenu()
            ReactionPickerRow(row) { menu = false; block = null }
            // Reply sits beside React: quotes this message's visible text (or the long-pressed block) in the composer's chip.
            ReplyMenuItems(row, renderedPlainText(body, ctx.model), replyAuthor, block, ctx.model) { menu = false; block = null }
            DropdownMenuItem(text = { Text("Copy message") }, onClick = { menu = false; block = null; clipboard.setText(AnnotatedString(body)) })
            DropdownMenuItem(text = { Text("Select text") }, onClick = { menu = false; block = null; selecting = true })
        }
        LaunchedEffect(refocus) {
            if (refocus == 0) return@LaunchedEffect
            withFrameNanos { }
            runCatching { rowFocus.requestFocus() }
        }
    }
}

internal fun deliveryLabel(delivery: String) = when (delivery) {
    "optimistic" -> "Sending…"
    "streaming" -> "Streaming"
    "failed" -> "Not sent"
    else -> null
}

/** Streaming bodies re-render per delta; only a bounded tail is sent for markdown until commit. */
internal fun streamTail(row: ChatRow, max: Int = 16_000): String {
    if (row.delivery != "streaming" || row.body.length <= max) return row.body
    val cut = row.body.indexOf('\n', row.body.length - max)
    return if (cut >= 0) row.body.substring(cut + 1) else row.body.takeLast(max)
}

@Composable
internal fun ThinkCard(row: ChatRow, ctx: TranscriptContext) {
    val hit = LocalTranscriptFind.current.highlightFor(row)
    val disclosure = rememberDisclosure("think:" + row.id, false)
    val expanded = disclosure.expanded || (hit?.activeMatch ?: 0) > 0
    val colors = MaterialTheme.colorScheme
    Column(Modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).then(disclosure.track)
            .clickable(role = androidx.compose.ui.semantics.Role.Button, onClickLabel = if (expanded) "Collapse" else "Expand") { disclosure.toggle() }
            .nameOnly(if (commandRunning(row)) "Thinking…" else "Thought", state = if (expanded) "Expanded" else "Collapsed")
            .padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Icon(toolKindPainter(ToolKind.Think), contentDescription = null, tint = colors.outline, modifier = Modifier.size(16.dp))
            Text(if (commandRunning(row)) "Thinking…" else "Thought", style = MaterialTheme.typography.labelMedium, color = colors.outline)
            Chevron(expanded)
        }
        if (expanded && row.body.isNotEmpty()) {
            CompositionLocalProvider(LocalFindHighlight provides hit) {
                MarkdownText(streamTail(row), ctx.model, ctx.onCitation, Modifier.padding(start = 12.dp, top = 4.dp), streaming = row.delivery == "streaming", onMention = ctx.onMention, previews = false)
            }
        }
    }
}

@Composable
internal fun NoticeRow(row: ChatRow, ctx: TranscriptContext) {
    if (isGitCommitRow(row)) {
        GitCommitNotice(row.body, ctx.git)
        return
    }
    if (isVoiceAuthor(row.author)) {
        VoiceNote(row)
        return
    }
    val colors = MaterialTheme.colorScheme
    Column(Modifier.fillMaxWidth().background(colors.secondaryContainer.copy(alpha = 0.6f), RoundedCornerShape(10.dp))
        .padding(horizontal = 12.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        if (row.author.isNotEmpty()) Text(row.author, style = MaterialTheme.typography.labelSmall, color = colors.onSecondaryContainer)
        CompositionLocalProvider(LocalFindHighlight provides LocalTranscriptFind.current.highlightFor(row)) {
            MarkdownText(row.body, ctx.model, ctx.onCitation, onMention = ctx.onMention, previews = false)
        }
    }
}

/** "Delegated to Moss · Shovel size": a quiet line at the start edge, with nothing to act on. */
@Composable
internal fun DelegationRow(event: ChatSystemEvent) {
    val label = delegationLabel(event)
    androidx.compose.foundation.text.selection.SelectionContainer {
        Text(label, Modifier.padding(horizontal = 2.dp, vertical = 4.dp).testTag("delegation-row").semantics { contentDescription = label },
            style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted)
    }
}

/** When a routine ran: the time today, else the date and time. Null when the (live) row has no time yet. */
internal fun routineTimeLabel(atMs: Long?, nowMs: Long): String? {
    if (atMs == null) return null
    val day = java.text.SimpleDateFormat("yyyyMMdd", java.util.Locale.ROOT)
    val date = java.util.Date(atMs)
    val format = if (day.format(date) == day.format(java.util.Date(nowMs))) java.text.DateFormat.getTimeInstance(java.text.DateFormat.SHORT)
        else java.text.DateFormat.getDateTimeInstance(java.text.DateFormat.MEDIUM, java.text.DateFormat.SHORT)
    return format.format(date)
}

/**
 * A scheduled routine run (both transcripts): one compact muted line (clock icon, "Routine · name",
 * the time, chevron) that is chrome; a tap shows the prompt as selectable text with Copy. No
 * reactions. The expansion is keyed by row id so it survives recomposition and scrolling.
 */
@Composable
internal fun RoutineRow(row: ChatRow, now: Long) {
    val colors = MaterialTheme.colorScheme
    val disclosure = rememberDisclosure("routine:" + row.id, false)
    val hit = LocalTranscriptFind.current.highlightFor(row)
    val expanded = disclosure.expanded || (hit?.activeMatch ?: 0) > 0
    val label = routineLabel(row)
    val time = routineTimeLabel(row.created_at_ms, now)
    val prompt = row.body.trim()
    Column(Modifier.fillMaxWidth().testTag("routine-row")) {
        Row(Modifier.fillMaxWidth().heightIn(min = 40.dp).clip(RoundedCornerShape(10.dp)).background(VerdeColors.PanelAlt).then(disclosure.track)
            .clickable(enabled = prompt.isNotEmpty(), role = androidx.compose.ui.semantics.Role.Button,
                onClickLabel = if (expanded) "Hide prompt" else "Show prompt") { disclosure.toggle() }
            .nameOnly(listOfNotNull(label, time).joinToString(", "),
                state = if (prompt.isEmpty()) null else if (expanded) "Expanded" else "Collapsed")
            .padding(horizontal = 10.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Icon(androidx.compose.ui.res.painterResource(R.drawable.ic_schedule), contentDescription = null, tint = VerdeColors.Subtle,
                modifier = Modifier.size(14.dp))
            Text(label, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted,
                maxLines = 1, overflow = TextOverflow.Ellipsis)
            time?.let { Text("\u00b7 $it", style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle, maxLines = 1) }
            Spacer(Modifier.weight(1f))
            if (prompt.isNotEmpty()) Chevron(expanded)
        }
        if (expanded && prompt.isNotEmpty()) Row(Modifier.fillMaxWidth().padding(start = 12.dp, end = 4.dp, top = 2.dp),
            verticalAlignment = Alignment.Top) {
            androidx.compose.foundation.text.selection.SelectionContainer(Modifier.weight(1f).padding(top = 8.dp)) {
                Text(remember(prompt, hit) { FindHighlighter(hit).apply(AnnotatedString(prompt)) }, Modifier.testTag("routine-prompt"), style = MaterialTheme.typography.bodySmall, color = colors.onSurface)
            }
            CopyIconButton("Copy prompt") { prompt }
        }
    }
}

@Composable
internal fun childStatusColor(status: ChildStatus): Color = when (status) {
    ChildStatus.Running, ChildStatus.Completed -> MaterialTheme.colorScheme.primary
    ChildStatus.WaitingApproval, ChildStatus.Blocked, ChildStatus.Lost, ChildStatus.Unreachable -> VerdeColors.Warning
    ChildStatus.Failed, ChildStatus.AccessRevoked -> MaterialTheme.colorScheme.error
    ChildStatus.Idle, ChildStatus.Aborted, ChildStatus.Interrupted -> MaterialTheme.colorScheme.outline
}

/**
 * Child results in their orchestrating parent: compact rows (status dot, child title, status,
 * chevron, one-line summary) that expand to the full reply. A batched delivery stacks its rows in
 * one container with thin dividers.
 */
@Composable
internal fun ChildNotificationCard(item: TranscriptItem.ChildNotice, ctx: TranscriptContext) {
    Column(Modifier.fillMaxWidth()
        .background(VerdeColors.Panel, RoundedCornerShape(10.dp))
        .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))) {
        item.notifications.forEachIndexed { index, notification ->
            if (index > 0) HorizontalDivider(thickness = 1.dp, color = VerdeColors.Border)
            ChildResultRow(notification, "${item.key}:child:$index", ctx)
        }
    }
}

/** One child's result: collapsed to a summary line unless the human must act on it. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ChildResultRow(notification: ChildNotification, key: String, ctx: TranscriptContext) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val child = ctx.threads.find { it.thread_id == notification.childId }
    val title = notification.title?.trim()?.takeIf { it.isNotEmpty() && it != notification.childId }
        ?: childTitle(notification.childId, child?.title)
    var menu by remember { mutableStateOf(false) }
    // Keyed per message and child index, so the choice survives scrolling for the screen session.
    val disclosure = rememberDisclosure(key, notification.status.expandedByDefault || LocalInCrewExchange.current)
    val expanded = disclosure.expanded
    val summary = remember(notification.reply) { childReplySummary(notification.reply) }
    val colors = MaterialTheme.colorScheme
    val statusColor = childStatusColor(notification.status)
    val open = if (notification.hostLabel == null || child != null) ctx.onOpenThread?.let { { it(notification.childId) } } else null
    val hasReply = notification.reply.trim().isNotEmpty()
    Box(Modifier.fillMaxWidth()) {
        Column(Modifier.fillMaxWidth().then(disclosure.track)
            .combinedClickable(onClickLabel = if (expanded) "Collapse" else "Expand", onClick = { disclosure.toggle() },
                onLongClickLabel = "Copy reply", onLongClick = { menu = true })
            .padding(start = 12.dp, end = 8.dp, top = 8.dp, bottom = if (expanded) 4.dp else 8.dp)) {
            Row(Modifier.fillMaxWidth().heightIn(min = 28.dp), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                StatusPip(statusColor, size = 8.dp, active = notification.status == ChildStatus.Running)
                Text(title, Modifier.weight(1f), style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                notification.hostLabel?.takeIf { it.isNotBlank() }?.let { host ->
                    Text(host, style = MaterialTheme.typography.labelSmall, color = colors.onSurfaceVariant, maxLines = 1)
                }
                Text(notification.status.label, style = MaterialTheme.typography.labelMedium, color = statusColor, maxLines = 1)
                if (hasReply || open != null) {
                    Icon(Icons.Filled.KeyboardArrowDown, contentDescription = null, tint = colors.onSurfaceVariant,
                        modifier = Modifier.size(20.dp).rotate(if (expanded) 180f else 0f))
                }
            }
            if (!expanded) {
                if (summary.isNotEmpty() || notification.hostLabel == null) {
                    Text(summary.ifEmpty { "No reply" }, Modifier.padding(start = 16.dp, end = 4.dp),
                        style = MaterialTheme.typography.bodySmall,
                        color = if (summary.isEmpty()) colors.outline else colors.onSurfaceVariant,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            } else {
                Column(Modifier.fillMaxWidth().padding(top = 4.dp, end = 4.dp)) {
                    val text = notification.reply.trim()
                    if (text.isNotEmpty()) MarkdownText(text, ctx.model, ctx.onCitation, onMention = ctx.onMention)
                    else if (notification.hostLabel == null) Text("No reply", style = MaterialTheme.typography.bodySmall, color = colors.outline)
                }
                if (open != null) TextButton(onClick = open, Modifier.align(Alignment.End), contentPadding = PaddingValues(horizontal = 8.dp)) {
                    Text("Open chat", style = MaterialTheme.typography.labelMedium)
                }
            }
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            LiveOverMenu()
            DropdownMenuItem(text = { Text("Copy reply") }, onClick = { menu = false; clipboard.setText(AnnotatedString(notification.reply.trim())) })
        }
    }
}

@Composable
internal fun UsageCard(usage: ChatUsage) {
    val colors = MaterialTheme.colorScheme
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("${usage.provider.replaceFirstChar { it.uppercase() }} usage", style = MaterialTheme.typography.titleSmall)
            usage.limits.forEach { limit ->
                Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Row {
                        Text(limit.label, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall)
                        Text("${limit.percent_left}% left", style = MaterialTheme.typography.bodySmall)
                    }
                    LinearProgressIndicator(progress = { limit.percent_left.coerceIn(0, 100) / 100f }, Modifier.fillMaxWidth()
                        .semantics { contentDescription = "${limit.label} ${limit.percent_left}% left" })
                    if (limit.reset.isNotEmpty()) Text(limit.reset, style = MaterialTheme.typography.labelSmall, color = colors.outline)
                }
            }
            (usage.stats + usage.recent).forEach { stat ->
                Row {
                    Text(stat.label, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall)
                    Text(stat.value, style = MaterialTheme.typography.bodySmall)
                }
            }
        }
    }
}

@Composable
internal fun WorkingRow(item: TranscriptItem.Working, ctx: TranscriptContext) {
    val elapsed = item.turn.started_at_ms?.let { elapsedLabel(it, ctx.now) }
    Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        // S13: waiting on the user is amber (dot and text); working is the accent.
        val tint = if (item.waitingApproval && !item.turn.stop_pending) MaterialTheme.colorScheme.tertiary else MaterialTheme.colorScheme.primary
        StatusPip(tint, active = true, size = 8.dp, command = true)
        Text(workingLabel(item, elapsed), style = MaterialTheme.typography.labelMedium, color = tint, maxLines = 1,
            overflow = TextOverflow.Ellipsis, modifier = Modifier.testTag(WORKING_ROW_TEXT))
    }
}

internal const val STOP_BAR = "stop-bar"
internal const val WORKING_ROW_TEXT = "working-row-text"

/** Default bottom slot until D-08's composer: a Stop button bound to the core's active turn. */
@Composable
internal fun StopBar(model: TranscriptModel, state: TranscriptState) {
    if (state.turn == null) return
    Surface(tonalElevation = 3.dp) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp).testTag(STOP_BAR), verticalAlignment = Alignment.CenterVertically) {
            Text(if (state.stopping) "Stopping the current turn…" else "The agent is working.", Modifier.weight(1f),
                style = MaterialTheme.typography.bodyMedium)
            if (state.stopping) OutlinedButton(onClick = {}, enabled = false) { Text("Stopping…") }
            else Button(onClick = model::stop, enabled = state.canStop,
                colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error)) { Text("Stop") }
        }
    }
}

/** S19: a message that didn't send says why and offers Retry and Remove (48dp each) on its own row. */
@Composable
private fun FailedSend(row: ChatRow, model: TranscriptModel) {
    val state by model.state.collectAsState()
    val reason = composerError(state.thread?.error) ?: "This message wasn't sent."
    Column(Modifier.fillMaxWidth().padding(top = 2.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(reason, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error,
            modifier = Modifier.semantics { liveRegion = androidx.compose.ui.semantics.LiveRegionMode.Polite })
        Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            TextButton(onClick = { model.composer.resend(row.body) }, modifier = Modifier.heightIn(min = 48.dp)) { Text("Retry") }
            TextButton(onClick = { model.removeFailed(row.id) }, modifier = Modifier.heightIn(min = 48.dp)) { Text("Remove") }
        }
    }
}

/**
 * S20 / A6-1: when a reversed list's viewport changes height (keyboard, attachment strip, composer
 * growth, the Latest strip) the reading position holds: at the bottom it stays at the bottom (the
 * reversed list anchors there by itself); scrolled up, the top row stays put instead of sliding
 * under the header. The size is only recorded during layout; the correction runs afterwards, from
 * a coroutine, because scrolling inside a measure/layout callback crashes Compose.
 */
/** The gap in px between the viewport's top edge and [item]'s top edge (either layout direction). */
internal fun topGap(info: androidx.compose.foundation.lazy.LazyListLayoutInfo, item: androidx.compose.foundation.lazy.LazyListItemInfo): Int =
    if (info.reverseLayout) info.viewportEndOffset - (item.offset + item.size) else item.offset - info.viewportStartOffset

@Composable
internal fun Modifier.keepTopRowOnResize(list: LazyListState, atBottom: () -> Boolean): Modifier {
    val viewport = remember { mutableIntStateOf(-1) }
    val bottom by rememberUpdatedState(atBottom)
    LaunchedEffect(list) {
        var last = -1
        snapshotFlow { viewport.intValue }.collect { height ->
            val before = last
            last = height
            // Outside layout: a raw delta neither takes the scroll lock nor cancels the user's drag.
            if (before > 0 && height > 0 && before != height && !bottom()) list.dispatchRawDelta((before - height).toFloat())
        }
    }
    return this.onSizeChanged { viewport.intValue = it.height }
}
