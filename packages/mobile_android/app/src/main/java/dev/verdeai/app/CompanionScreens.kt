package dev.verdeai.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.focusable
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInParent
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Menu
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import dev.verdeai.core.*
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlin.math.roundToInt

internal const val COMPANION_SHEET = "companion-sheet"
internal const val COMPANION_PANE = "companion-pane"
internal const val COMPANION_SETTINGS = "companion-settings"

/** The sheet header's view of the companion's turn: running, waiting on approval, loaded. */
internal data class TurnFlags(val running: Boolean = false, val approval: Boolean = false, val loaded: Boolean = false)
internal const val COMPANION_NEW = "companion-new"

/** Tells [companion] whether Verde is resumed in the foreground (roster and crew polling). */
@Composable
internal fun CompanionVisibility(companion: CompanionModel) {
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    val resumed = lifecycle.isAtLeast(Lifecycle.State.RESUMED)
    DisposableEffect(companion, resumed) {
        companion.setVisible(resumed)
        onDispose { companion.setVisible(false) }
    }
}

/** What the companion shows and counts, shared by the bubble and the sheet. */
internal data class CompanionSnapshot(
    val active: CompanionEntry?,
    val needs: List<Pane>,
    val crew: List<CompanionLink>,
    val pulse: CompanionPulse,
    /** Keys of everything that needs the user; its size is the badge count. */
    val needKeys: Set<String>,
    val crewRunning: Boolean,
    val companionThread: ThreadSummary?,
    /** The activity panel: crew plus other chats running machine-wide (see [companionActivity]). */
    val activity: List<CompanionActivity> = emptyList(),
    /** A11-3: something asks for an approval or input (amber); false when the only needs are failures (red). */
    val asking: Boolean = needKeys.isNotEmpty(),
    /** A7-1: the core's unseen failures (`failed`), shown red beside the needs-you count. */
    val failedChats: List<dev.verdeai.core.AttentionChat> = emptyList(),
) {
    val failed get() = failedChats.size
    val isWorking get() = pulse.running > 0 || crewRunning
}

internal fun companionSnapshot(state: CompanionUiState, browse: BrowseState): CompanionSnapshot {
    val active = state.active
    val panes = browse.home?.items.orEmpty()
    // A5-9: the core's one needs-you set (C8); panes only for the sheet's lists.
    val needs = panes.filter { it.needs_you }
    val crew = visibleCrew(state.view?.crew?.takeIf { active != null && it.workspace_id == active.workspace_id && it.thread_id == active.thread_id })
    val thread = active?.takeIf { it.thread_id.isNotEmpty() }?.let { a ->
        browse.workspaces?.items?.find { it.workspace_id == a.workspace_id }?.threads?.find { it.thread_id == a.thread_id }
    }
    val hidden = companionThreadIds(state.companions)
    val attention = browse.attention
    val keys = attention?.needs?.map { chatKey(it.workspace_id, it.thread_id) }?.toCollection(LinkedHashSet())
        ?: bubbleNeedKeys(needs, crew, thread)
    // C11: counts and lists are the core's: the badge is `needs_you`, the running list `running`.
    val pulse = companionPulse(panes, crew, hidden, attention?.running).let { p -> if (attention != null) p.copy(needsYou = attention.needs_you.toInt()) else p }
    val asking = attention?.let { it.needs_you > 0 }
        ?: (needs.any { it.status != "failed" && it.attention_kind != "failed" } ||
            crew.any { crewStatus(it).needsYou && crewStatus(it) != ChildStatus.Failed } || thread?.status == "waiting_approval")
    return CompanionSnapshot(active, needs, crew, pulse,
        keys, crew.any { crewStatus(it).running } || (thread != null && activeTurn(thread.status)), thread,
        companionActivity(panes, crew, hidden, attention?.running), asking = asking,
        failedChats = attention?.failed.orEmpty().filter { it.thread_id !in hidden })
}

/**
 * The companion, opened from its bubble: compact header with switcher, what needs the user across
 * every workspace, its crew, and its conversation with the shared transcript and composer.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun CompanionSheet(
    hosts: HostsModel,
    browse: BrowseModel,
    manage: ManageModel,
    companion: CompanionModel,
    onOpenPane: (Pane) -> Unit,
    onOpenChat: (workspaceId: String, threadId: String) -> Unit,
    onActivity: () -> Unit,
    onCitation: (workspaceId: String, citation: FileCitation) -> Unit,
    onMention: (MentionRef) -> Unit = {},
    settingsRequested: Boolean = false,
    /** The companion chat's model, shared with the bubble's voice session (null before setup). */
    transcript: TranscriptModel? = null,
    voice: CompanionVoice? = null,
    onHideBubble: () -> Unit = {},
    /** Real-time voice; [onLive] starts or ends it (the shell checks the mic permission). */
    live: LiveVoice? = null,
    onLive: () -> Unit = {},
    /** Live's full view instead of the conversation (opened from the call bar); the shell owns it. */
    liveExpanded: Boolean = false,
    onLiveExpanded: (Boolean) -> Unit = {},
    /** The call bar's settings button: open the settings sheet over this one. */
    liveSettings: Boolean = false,
    onLiveSettingsShown: () -> Unit = {},
    /** Wide windows show this beside the content instead of as a sheet. */
    placement: MossPlacement = MossPlacement.Sheet,
    onDismiss: () -> Unit,
) {
    val state by companion.state.collectAsState()
    val crewIndex by companion.crewIndex.collectAsState()
    val browseState by browse.state.collectAsState()
    var settings by rememberSaveable { mutableStateOf(settingsRequested) }
    var settingsForLive by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(liveSettings) { if (liveSettings) { settingsForLive = true; settings = true; onLiveSettingsShown() } }
    var brainOnly by rememberSaveable { mutableStateOf(false) }
    var strip by rememberSaveable { mutableStateOf<StripPanel?>(null) }
    var confirmNew by rememberSaveable { mutableStateOf(false) }
    var newCompanion by rememberSaveable { mutableStateOf(false) }
    var scheduled by rememberSaveable { mutableStateOf(false) }
    val schedules by companion.schedules.collectAsState()
    DisposableEffect(companion) {
        companion.setSheetOpen(true)
        onDispose { companion.setSheetOpen(false) }
    }
    val snapshot = companionSnapshot(state, browseState)
    val active = snapshot.active
    LaunchedEffect(active?.id, active?.workspace_id, active?.thread_id) {
        val entry = active ?: return@LaunchedEffect
        if (crewIndex?.loaded != true && crewIndex?.loading != true) companion.refreshCrewIndex()
        val crewView = state.view?.crew
        if (entry.thread_id.isNotEmpty() && (crewView == null || (!crewView.loaded && !crewView.loading) ||
                crewView.workspace_id != entry.workspace_id || crewView.thread_id != entry.thread_id)) {
            companion.refreshCrew(entry.workspace_id, entry.thread_id)
        }
    }
    val workspaces = browseState.workspaces?.items.orEmpty()
    val online = browseState.host?.phase == "ready" && browseState.networkAvailable
    val thread = active?.thread_id?.takeIf { it.isNotEmpty() }
    val liveUi = live?.ui?.collectAsState()?.value
    // A8-4: one state at a time: starting Live (or its failure card) replaces a dictation notice.
    // O: also a hiccup that lands after Live started (the recognizer stopping for the call).
    val liveOn = liveUi != null && liveUi.phase != LivePhase.Off
    val composerNotice = transcript?.composer?.notice
    LaunchedEffect(liveOn, composerNotice) { if (liveOn && composerNotice != null) { voice?.clearError(); transcript?.composer?.clearNotice() } }
    val liveSupported = live?.voice?.collectAsState()?.value?.supported != false
    // Only what the header needs (turn running, approval pending), not the whole transcript: a
    // streaming reply must not recompose the sheet on every delta.
    val turnFlags = remember(transcript) {
        transcript?.state?.map { s -> TurnFlags(s.turn != null, s.thread?.approval != null, s.thread != null) }?.distinctUntilChanged()
            ?: kotlinx.coroutines.flow.flowOf(TurnFlags())
    }.collectAsState(TurnFlags())
    val flags = turnFlags.value
    val working = flags.running || snapshot.isWorking
    val pose = avatarStateOf(online, snapshot.asking || flags.approval, working)

    val inPane = placement != MossPlacement.Sheet
    // In the sidebar's slot the way back to the chat list is one tap: closing Moss restores it.
    val onChats = onDismiss.takeIf { placement == MossPlacement.SidebarSlot }
    val onClose = onDismiss.takeIf { placement == MossPlacement.ThirdPane }
    var findFocus by remember(transcript) { mutableIntStateOf(0) }
    val findFlow = remember(transcript) { transcript?.state?.map { it.thread?.find }?.distinctUntilChanged() }
    val find = findFlow?.collectAsState(initial = null)?.value
    val covered = LocalAppLocked.current
    val openFind: (() -> Unit)? = transcript?.let { chat -> { chat.openFind(); findFocus += 1 } }
    val panel: @Composable ColumnScope.() -> Unit = panel@{
            if (active == null) {
                if (inPane) CompanionPaneControls(onChats, onClose)
                Box(Modifier.weight(1f)) { CompanionPlaceholder(state, onRetry = companion::refresh) { settings = true } }
                return@panel
            }
            val activeCrew = companionCrewFor(active, state.view?.crew, crewIndex)
            val headerRing = companionAvatarRing(active.id, active.workspace_id, active.thread_id, state.view?.crew, crewIndex)
            val handoff = handoffStatus(state.view?.brain_switch)
            val shownStrip = shownPanel(strip, snapshot)
            // S32: the pills under the header carry the counts; the header doesn't repeat them.
            val pillsShown = snapshot.needKeys.isNotEmpty() || snapshot.failed > 0 || activitySummary(snapshot.activity.map { it.status }) != null
            Column(Modifier.fillMaxSize().chatFindKeys(find?.active == true, { openFind?.invoke() },
                { transcript?.closeFind() }, enabled = !inPane && !covered && transcript != null)) {
                CompanionHeader(active, state.companions, pose, handoff ?: companionHeaderSuffix(snapshot.pulse.needsYou, snapshot.pulse.running).takeIf { !pillsShown },
                    enabled = state.view?.can_edit == true && !state.saving,
                    // The status count toggles the panel it summarizes.
                    onSuffix = if (handoff == null) headerPanel(snapshot)?.let { panel -> { strip = if (shownStrip != null) null else panel } } else null,
                    suffixExpanded = shownStrip != null,
                    onNewConversation = { confirmNew = true },
                    onNewCompanion = if ((state.companions?.size ?: 0) < MAX_COMPANIONS) ({ newCompanion = true; settings = true }) else null,
                    onSwitch = companion::switchTo, onSettings = { settings = true }, onActivity = onActivity, onHideBubble = onHideBubble,
                    liveActive = liveUi?.active == true,
                    // A11-3: a voice notice goes in the same frame Live starts, before "Connecting…" shows.
                    onLive = if (live != null && liveSupported) ({ voice?.clearError(); transcript?.composer?.clearNotice(); onLive() }) else null,
                    onChats = onChats, onClose = onClose, scheduledButton = !inPane,
                    // Hosts without scheduled tasks hide the entry; the count appears once the list loads.
                    onScheduled = if (schedules.view?.supported != false) ({ scheduled = true }) else null,
                    scheduledCount = schedules.enabledCount.takeIf { schedules.loaded },
                    avatarRing = headerRing, onFind = openFind)
                // F4: Back closes an open needs-you / running list before it closes the companion.
                BackHandler(enabled = shownStrip != null) { strip = null }
                SummaryStrip(snapshot, workspaces, shownStrip, { strip = it }, onOpenPane, onOpenChat)
                // S9: a failed call explains itself here and offers its repair; it goes away with the sheet.
                if (live != null && liveUi?.phase == LivePhase.Failed) LiveFailureCard(liveUi,
                    onSettings = { live.dismissError(); settingsForLive = true; settings = true }, onRetry = onLive, onClose = live::dismissError)
                HorizontalDivider(thickness = androidx.compose.ui.unit.Dp.Hairline, color = VerdeColors.Border)
                if (transcript != null) CoreChatFindBar(transcript, find, findFocus)
                Box(Modifier.weight(1f).fillMaxWidth()) {
                    val liveName = active.name.ifBlank { "your companion" }
                    // The call bar (LiveOverModal, above) controls Live and shows a failed call's reason; its
                    // companion, dots or captions open this full view with big captions instead of the conversation.
                    val liveFull = live != null && liveUi?.active == true && liveExpanded
                    when {
                        liveFull && live != null -> LivePanel(live, liveName, onCollapse = { onLiveExpanded(false) })
                        transcript != null -> {
                            val knownThreads = remember(workspaces, active.workspace_id) {
                                workspaces.find { it.workspace_id == active.workspace_id }?.threads.orEmpty() +
                                    workspaces.filter { it.workspace_id != active.workspace_id }.flatMap { it.threads }
                            }
                            CompanionConversation(transcript, active, knownThreads, voice, onBrain = { brainOnly = true },
                                onSelection = { choice, picked -> companion.persistBrain(active, choice, transcript.composer.takeIf { picked }) },
                                onCitation = { onCitation(active.workspace_id, it) },
                                onMention = onMention,
                                onOpenThread = { childId -> onOpenChat(knownThreads.find { it.thread_id == childId }?.workspace_id ?: active.workspace_id, childId) },
                                onRetry = { browse.refresh(); companion.refresh(); transcript.retry() },
                                crew = activeCrew,
                                onOpenCrewChat = onOpenChat,
                                workspaceLabels = remember(workspaces) { workspaceLabels(workspaces) })
                        }
                        state.view?.can_edit != true -> Centered {
                            val label = browseState.row?.saved?.label ?: browseState.host?.label
                            Text(if (label != null) "Can't reach $label." else "${active.displayName} will be ready when the host is reachable.")
                            Button(onClick = { browse.refresh(); companion.refresh() }, shape = MaterialTheme.shapes.small) { Text("Retry") }
                        }
                        // The daemon creates the thread with the companion; it shows once it has synced.
                        else -> Centered { CircularProgressIndicator(); Text("Waking ${active.displayName}…") }
                    }
                }
            }
    }
    if (inPane) {
        BackHandler(onBack = onDismiss)
        val focus = remember { FocusRequester() }
        // Keyboard users land in the pane they opened, and Escape closes it.
        LaunchedEffect(focus) { focus.requestFocus() }
        Column(Modifier.fillMaxSize().testTag(COMPANION_PANE)
            .chatFindKeys(find?.active == true, { openFind?.invoke() }, { transcript?.closeFind() },
                enabled = !covered && transcript != null)
            .onKeyEvent { event ->
                val escape = event.key == Key.Escape && event.type == KeyEventType.KeyDown
                if (escape) onDismiss()
                escape
            }
            .focusRequester(focus).focusable().focusGroup(), content = panel)
    } else {
        // Opens at about 60% (iOS medium detent) with the conversation anchored to the bottom; drag
        // the handle up for the full height, down to come back (or further to dismiss).
        var tall by rememberSaveable { mutableStateOf(false) }
        val height by androidx.compose.animation.core.animateFloatAsState(if (tall) .92f else .6f, label = "Companion sheet height")
        ModalBottomSheet(onDismissRequest = onDismiss, containerColor = VerdeColors.Background,
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
            modifier = Modifier.testTag(COMPANION_SHEET),
            dragHandle = { TopModalDragHandle { CompanionSheetHandle(tall) { tall = it } } }) {
            LiveOverModal()
            // A share of the screen, not of the sheet's window: Live's bar joining the window (and
            // padding it) during "Connecting…" no longer drops the sheet to a lower height.
            val screen = androidx.compose.ui.platform.LocalConfiguration.current.screenHeightDp.dp
            // X: at full height the handle stays below the status bar and camera cutout.
            Column(Modifier.fillMaxWidth().height(minOf(screen * height, sheetMaxContentHeight())), content = panel)
        }
    }
    if (settings) CompanionSettingsSheet(companion, manage, browseState, voice, live, transcript,
        focusLive = settingsForLive, startAdding = newCompanion) { settings = false; settingsForLive = false; newCompanion = false }
    if (confirmNew && active != null) AlertDialog(onDismissRequest = { confirmNew = false },
        title = { LiveOverModal(); Text("Start a new conversation?") },
        text = { Text("${active.displayName} starts fresh. The current conversation is archived on the host.") },
        confirmButton = { TextButton(onClick = { confirmNew = false; companion.newConversation(active.id) }) { Text("New conversation") } },
        dismissButton = { TextButton(onClick = { confirmNew = false }) { Text("Cancel") } })
    if (scheduled && active != null) ScheduledSheet(companion, manage, browseState, active,
        onOpenChat = { ws, chat ->
            scheduled = false
            // The companion's own chat is already under this sheet.
            if (ws != active.workspace_id || chat != active.thread_id) onOpenChat(ws, chat)
        }, onDismiss = { scheduled = false })
    if (brainOnly && active != null) CompanionSettingsSheet(companion, manage, browseState, voice, live, transcript, startOnBrain = true) { brainOnly = false }
}

/** The sheet's grabber: drag (or tap, or the TalkBack actions) to switch between half and full height. */
@Composable
private fun CompanionSheetHandle(tall: Boolean, onTall: (Boolean) -> Unit) {
    var drag by remember { mutableFloatStateOf(0f) }
    Box(Modifier.fillMaxWidth().height(28.dp)
        .pointerInput(tall) {
            detectVerticalDragGestures(
                onDragStart = { drag = 0f },
                onDragEnd = { if (drag < -24f) onTall(true) else if (drag > 24f && tall) onTall(false) },
            ) { change, amount -> drag += amount; if (tall || amount < 0f) change.consume() }
        }
        .clickable(onClickLabel = if (tall) "Make the companion smaller" else "Show the companion full height") { onTall(!tall) }
        .semantics { contentDescription = if (tall) "Companion, full height" else "Companion, half height" },
        contentAlignment = Alignment.Center) {
        Box(Modifier.size(width = 36.dp, height = 4.dp).background(VerdeColors.Border, RoundedCornerShape(2.dp)))
    }
}

@Composable
private fun Centered(content: @Composable ColumnScope.() -> Unit) {
    Column(Modifier.fillMaxSize().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically), content = content)
}

/** The pane's way out when there's no header yet to carry it (a sheet can be swiped away). */
@Composable
private fun CompanionPaneControls(onChats: (() -> Unit)?, onClose: (() -> Unit)?) {
    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
        onChats?.let { ChatsButton(it) }
        Spacer(Modifier.weight(1f))
        onClose?.let { CloseButton(it) }
    }
}

@Composable
private fun ChatsButton(onClick: () -> Unit) = IconButton(onClick = onClick, modifier = Modifier.named("Show chats")) { Icon(Icons.Filled.Menu, contentDescription = null) }

@Composable
private fun CloseButton(onClick: () -> Unit) = IconButton(onClick = onClick, modifier = Modifier.named("Close companion")) { Icon(Icons.Filled.Close, contentDescription = null) }

@Composable
private fun CompanionPlaceholder(state: CompanionUiState, onRetry: () -> Unit, onCreate: () -> Unit) {
    Centered {
        CompanionAvatar(AvatarSpec(), CompanionState.Idle, size = 96.dp, badges = false)
        val status = companionsStatus(state.view)
        when {
            status == CompanionsStatus.Loading -> { CircularProgressIndicator(); Text("Loading companions\u2026") }
            status != CompanionsStatus.Ready -> {
                // Content text: selectable, so it can be copied into a bug report.
                androidx.compose.foundation.text.selection.SelectionContainer {
                    Text(if (status == CompanionsStatus.Unsupported) "$COMPANIONS_UPDATE_TEXT." else companionError(state.view?.error),
                        style = MaterialTheme.typography.bodyLarge, modifier = Modifier.testTag("companions-status"))
                }
                Button(onClick = onRetry, shape = MaterialTheme.shapes.small, modifier = Modifier.testTag("companions-retry")) { Text("Retry") }
            }
            state.view?.can_edit != true -> Text("Your companions will appear when the host is reachable.")
            else -> {
                Text("Meet your first companion. It works across all your workspaces.")
                Button(onClick = onCreate, shape = MaterialTheme.shapes.small, modifier = Modifier.testTag("companion-create-first")) { Text("Create a companion") }
            }
        }
    }
}

@Composable
internal fun CompanionHeader(active: CompanionEntry, companions: List<CompanionEntry>?, pose: CompanionState, suffix: String?, enabled: Boolean,
    onSwitch: (String) -> Unit, onSettings: () -> Unit, onActivity: () -> Unit, onHideBubble: () -> Unit,
    liveActive: Boolean = false, onLive: (() -> Unit)? = null, onNewConversation: (() -> Unit)? = null, onNewCompanion: (() -> Unit)? = null,
    onSuffix: (() -> Unit)? = null, suffixExpanded: Boolean = false, onScheduled: (() -> Unit)? = null, scheduledCount: Int? = null,
    onChats: (() -> Unit)? = null, onClose: (() -> Unit)? = null, scheduledButton: Boolean = true,
    avatarRing: CompanionAvatarRing = CompanionAvatarRing.`none`, onFind: (() -> Unit)? = null) {
    val context = LocalContext.current
    val reduced = remember(context) { reducedMotion(context) }
    val look = active.avatarLook
    val name = active.displayName
    val suffixColor = when (pose) {
        CompanionState.Waiting -> VerdeColors.Warning
        CompanionState.Working -> VerdeColors.Accent
        else -> VerdeColors.Muted
    }
    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(start = if (onChats != null) 0.dp else 12.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(if (onChats != null) 4.dp else 8.dp)) {
        onChats?.let { ChatsButton(it) }
        Box(Modifier.size(36.dp), contentAlignment = Alignment.Center) {
            when (avatarRing) {
                CompanionAvatarRing.`needs_you` -> NeedsYouRing(Modifier.testTag(COMPANION_HEADER_RING_NEEDS_YOU))
                CompanionAvatarRing.`working` -> RunningRing(reduced, Modifier.testTag(COMPANION_HEADER_RING_WORKING))
                CompanionAvatarRing.`none` -> Unit
            }
            CompanionAvatar(active.avatar, pose, size = 28.dp, description = companionAvatarLabel(name, look, pose))
        }
        Column(Modifier.weight(1f).padding(vertical = 4.dp)) {
            Text(name, style = MaterialTheme.typography.titleMedium, maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (suffix != null) Text(suffix,
                Modifier.fillMaxWidth().then(if (onSuffix != null) Modifier.heightIn(min = 48.dp)
                    .clickable(onClickLabel = if (suffixExpanded) "Hide activity" else "Show activity", role = Role.Button, onClick = onSuffix)
                    .wrapContentHeight(Alignment.CenterVertically).nameOnly(suffix, selected = suffixExpanded) else Modifier),
                style = MaterialTheme.typography.bodySmall, color = suffixColor)
        }
        onFind?.let { ChatFindButton(it) }
        // Tight in a pane; the menu below always has it.
        if (scheduledButton) onScheduled?.let { ScheduledButton(scheduledCount, it) }
        onLive?.let { LiveButton(liveActive, it) }
        onNewCompanion?.let { IconButton(onClick = it, modifier = Modifier.named("New companion").testTag(COMPANION_NEW)) { Icon(Icons.Filled.Add, contentDescription = null) } }
        Box {
            var menu by remember { mutableStateOf(false) }
            IconButton(onClick = { menu = true }, modifier = Modifier.named("Companion menu")) { Icon(Icons.Filled.MoreVert, contentDescription = null) }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                LiveOverMenu()
                onNewConversation?.let { start -> DropdownMenuItem(text = { Text("New conversation") }, enabled = enabled && active.thread_id.isNotEmpty(),
                    onClick = { menu = false; start() }) }
                onScheduled?.let { open -> DropdownMenuItem(text = { Text("Scheduled tasks\u2026") }, onClick = { menu = false; open() }) }
                DropdownMenuItem(text = { Text("All activity") }, onClick = { menu = false; onActivity() })
                companions.orEmpty().filter { it.id != active.id }.forEach { entry ->
                    DropdownMenuItem(text = { Text("Switch to ${entry.displayName}") }, enabled = enabled,
                        leadingIcon = { CompanionAvatar(entry.avatar, CompanionState.Idle, size = 20.dp, badges = false) },
                        onClick = { menu = false; onSwitch(entry.id) })
                }
                DropdownMenuItem(text = { Text("Settings") }, onClick = { menu = false; onSettings() })
                DropdownMenuItem(text = { Text("Hide bubble") }, onClick = { menu = false; onHideBubble() })
            }
        }
        onClose?.let { CloseButton(it) }
    }
}

internal enum class StripPanel { Needs, Failed, Crew }

/** The panel the header's status count stands for: needs first, then running; null when idle. */
internal fun headerPanel(snapshot: CompanionSnapshot): StripPanel? = when {
    snapshot.needKeys.isNotEmpty() -> StripPanel.Needs
    snapshot.pulse.running > 0 -> StripPanel.Crew
    else -> null
}

/** [open] while its pill still exists; a panel whose pill went away reads as closed. */
internal fun shownPanel(open: StripPanel?, snapshot: CompanionSnapshot): StripPanel? = when (open) {
    StripPanel.Needs -> open.takeIf { snapshot.needKeys.isNotEmpty() }
    StripPanel.Failed -> open.takeIf { snapshot.failed > 0 }
    StripPanel.Crew -> open.takeIf { snapshot.activity.isNotEmpty() }
    null -> null
}

/** One line of the summary strip's expanded list. */
private data class StripRow(val key: String, val title: String, val where: String?, val tone: StripTone, val open: () -> Unit)
private enum class StripTone { Attention, Failed, Running, Quiet }

/**
 * Two small pills under the header ("3 need you", "2 running · 1 done"); tapping one (or the
 * header's status count) expands a compact, scrollable list in the layout (never over the
 * conversation). Collapsed by default. The activity pill covers the crew and every other chat
 * running on the machine, so any count the header shows has a pill to expand.
 */
@Composable
private fun SummaryStrip(snapshot: CompanionSnapshot, workspaces: List<Workspace>, open: StripPanel?, onToggle: (StripPanel?) -> Unit,
    onOpenPane: (Pane) -> Unit, onOpenChat: (String, String) -> Unit) {
    val needsCount = snapshot.pulse.needsYou
    val failedCount = snapshot.failed
    val crewLabel = activitySummary(snapshot.activity.map { it.status })
    if (needsCount == 0 && failedCount == 0 && crewLabel == null) return
    fun label(ws: String) = workspaces.find { it.workspace_id == ws }?.label
    Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp), horizontalArrangement = Arrangement.spacedBy(6.dp),
        verticalAlignment = Alignment.CenterVertically) {
        if (needsCount > 0) StripPill(needsLabel(needsCount), VerdeColors.Warning, open == StripPanel.Needs, warning = true) {
            onToggle(if (open == StripPanel.Needs) null else StripPanel.Needs)
        }
        // A7-1: unseen failures get their own red pill next to the needs-you one.
        if (failedCount > 0) StripPill("$failedCount failed", VerdeColors.Danger, open == StripPanel.Failed, warning = true) {
            onToggle(if (open == StripPanel.Failed) null else StripPanel.Failed)
        }
        if (crewLabel != null) StripPill(crewLabel, if (snapshot.activity.any { it.status.running }) VerdeColors.Accent else VerdeColors.Subtle,
            open == StripPanel.Crew) {
            onToggle(if (open == StripPanel.Crew) null else StripPanel.Crew)
        }
    }
    val rows: List<StripRow> = when (open) {
        StripPanel.Needs -> snapshot.needs.map { pane ->
            StripRow("p:" + pane.id, pane.title.ifBlank { "Chat" }, label(pane.workspace_id),
                if (pane.status == "failed" || pane.attention_kind == "failed") StripTone.Failed else StripTone.Attention) { onOpenPane(pane) }
        } + snapshot.crew.filter { crewStatus(it).needsYou && snapshot.needs.none { p -> p.thread_id == it.local_thread_id && p.workspace_id == it.workspace_id } }
            .map { link -> StripRow("l:" + link.link_id, childTitle(link.local_thread_id, link.title), label(link.workspace_id),
                if (crewStatus(link) == ChildStatus.Failed) StripTone.Failed else StripTone.Attention) { onOpenChat(link.workspace_id, link.local_thread_id) } } +
            // The companion's own pending approval counts too (see [bubbleNeedKeys]).
            listOfNotNull(snapshot.companionThread?.takeIf { t -> t.status == "waiting_approval" &&
                snapshot.needs.none { p -> p.thread_id == t.thread_id && p.workspace_id == t.workspace_id } }?.let { t ->
                StripRow("c:" + t.thread_id, t.title.ifBlank { snapshot.active?.name ?: "Companion" }, label(t.workspace_id), StripTone.Attention) {
                    onOpenChat(t.workspace_id, t.thread_id)
                } })
        StripPanel.Failed -> snapshot.failedChats.map { chat ->
            StripRow("f:${chat.workspace_id}:${chat.thread_id}", chat.title.ifBlank { "Chat" }, label(chat.workspace_id), StripTone.Failed) {
                onOpenChat(chat.workspace_id, chat.thread_id)
            }
        }
        StripPanel.Crew -> snapshot.activity.map { item ->
            val status = item.status
            StripRow(item.key, item.title, label(item.workspaceId), when {
                status == ChildStatus.Failed -> StripTone.Failed
                status.needsYou -> StripTone.Attention
                status.running -> StripTone.Running
                else -> StripTone.Quiet
            }) { onOpenChat(item.workspaceId, item.threadId) }
        }
        null -> emptyList()
    }
    if (rows.isNotEmpty()) Column(Modifier.fillMaxWidth().heightIn(max = 196.dp).verticalScroll(rememberScrollState())) {
        rows.forEach { row -> key(row.key) { StripItem(row) } }
    }
}

@Composable
private fun StripPill(text: String, color: androidx.compose.ui.graphics.Color, selected: Boolean, warning: Boolean = false, onClick: () -> Unit) {
    // S32: the iOS capsule: a tinted fill, a warning sign (needs you) or a dot (activity), bold text
    // and a chevron; the clickable node carries its name and selection.
    Box(Modifier.minimumInteractiveComponentSize().clip(CircleShape).background(color.copy(alpha = .14f), CircleShape)
        .clickable(role = Role.Button, onClick = onClick).nameOnly("$text. ${if (selected) "Collapse" else "Show"} list", selected = selected)) {
        Row(Modifier.padding(horizontal = 10.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(5.dp)) {
            if (warning) Icon(Icons.Filled.Warning, contentDescription = null, tint = color, modifier = Modifier.size(12.dp))
            else Box(Modifier.size(7.dp).background(color, CircleShape))
            Text(text, style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.SemiBold), maxLines = 1)
            Icon(if (selected) Icons.Filled.KeyboardArrowUp else Icons.Filled.KeyboardArrowDown, contentDescription = null,
                tint = VerdeColors.Subtle, modifier = Modifier.size(14.dp))
        }
    }
}

@Composable
private fun StripItem(row: StripRow) {
    val color = when (row.tone) {
        StripTone.Attention -> VerdeColors.Warning
        StripTone.Failed -> MaterialTheme.colorScheme.error
        StripTone.Running -> VerdeColors.Accent
        StripTone.Quiet -> VerdeColors.Subtle
    }
    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(onClickLabel = "Open chat", onClick = row.open).nameOnly(listOfNotNull(row.title, row.where).joinToString(", ")).padding(horizontal = 16.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        StatusPip(color, null, active = row.tone == StripTone.Running, size = 7.dp)
        Text(row.title, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
        row.where?.let { Text(it, style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle, maxLines = 1,
            overflow = TextOverflow.Ellipsis, modifier = Modifier.widthIn(max = 120.dp)) }
    }
}

@Composable
internal fun CompanionConversation(model: TranscriptModel, active: CompanionEntry, threads: List<ThreadSummary>,
    voice: CompanionVoice?, onBrain: () -> Unit, onCitation: (FileCitation) -> Unit, onOpenThread: (String) -> Unit,
    onMention: (MentionRef) -> Unit = {},
    /** R2: crew pills, Remembered chips and needs-you cards among the rows (the full companion screen). */
    inline: (List<TranscriptItem>) -> List<TranscriptItem> = { it },
    /** R3: the composer's model/effort/speed; the companion's brain follows. `picked` is false for what the chat opened with. */
    onSelection: ((selection: ChatSelection, picked: Boolean) -> Unit)? = null,
    onRetry: () -> Unit = model::retry,
    onHosts: () -> Unit = {},
    crew: CompanionCrew? = null,
    onOpenCrewChat: ((workspaceId: String, threadId: String) -> Unit)? = null,
    workspaceLabels: Map<String, String> = emptyMap()) {
    ChatVisibility(model, throughCalls = true)
    // The share sheet added to this chat's unsent draft: say so, also when the conversation was on screen already.
    val shared by SharedDraftHandoff.waiting.collectAsState()
    LaunchedEffect(model, shared) {
        if (SharedDraftHandoff.take(model.mediaOrigin.hostId, model.workspaceId, model.threadId)) model.composer.showNotice(ADDED_TO_DRAFT)
    }
    // Collected here, not by the screen around it: each streamed delta recomposes only the conversation.
    val state by model.state.collectAsState()
    val rows = remember(state.thread) {
        withSkillUses(state.thread?.let(::transcriptItems).orEmpty(), model.mediaOrigin.hostId, model.workspaceId, model.threadId)
    }
    val merged = remember(rows, inline) { inline(rows) }
    // R8: while a turn runs, its tool rows fold into one compact live status (expandable).
    val live = remember(merged) { liveTurnSplit(merged) }
    val now = rememberNow(state.turn?.started_at_ms != null)
    val context = TranscriptContext(model, now, onCitation, state.turn?.started_at_ms, threads, onOpenThread, onMention = onMention)
    val jump = remember { TranscriptJump() }
    val items = (if (state.thread?.find?.active == true) merged else live.items).map { item ->
        if (item !is TranscriptItem.Working) item
        else TranscriptItem.Extra("live-status") {
            CompanionLiveStatus(active, liveStatusLabel(item, live.hidden + merged.filterIsInstance<TranscriptItem.CrewExchange>()), live.hidden, context,
                onNeedsYou = merged.firstOrNull { it is TranscriptItem.Approval }?.let { approval -> { jump.target = approval.key } })
        }
    }
    val name = active.name.ifBlank { "your companion" }
    val banner = transcriptBanner(state, now)
    val hostLabel = state.browse.row?.saved?.label ?: state.browse.host?.label
    Column(Modifier.fillMaxSize()) {
        banner?.takeUnless { it.slim }?.let { card ->
            BannerCard(card, onRetry = { if (state.thread?.error != null) model.retry() else onRetry() }, onHosts = onHosts)
        }
        Box(Modifier.weight(1f).fillMaxWidth().liveBarAnchor().clipToBounds().topEdgeFade(VerdeColors.Background, bottom = true)) {
            when (transcriptPlaceholder(state)) {
                null -> TranscriptList(items, state, context, CompactTranscriptRenderers, spacing = 4.dp,
                    contentPadding = PaddingValues(horizontal = 10.dp, vertical = 6.dp), jump = jump)
                TranscriptPlaceholder.Empty -> Suggestions(active.name) { model.composer.ask(it) }
                TranscriptPlaceholder.Loading -> Centered { CircularProgressIndicator() }
                TranscriptPlaceholder.Missing -> Centered { Text("${active.displayName}'s conversation is no longer on the host.") }
                TranscriptPlaceholder.Offline -> Centered {
                    Text(if (!state.browse.networkAvailable) "You're offline. ${active.displayName} will load when you're back online."
                        else if (hostLabel != null) "Can't reach $hostLabel. ${active.displayName} will load when it's reachable."
                        else "This conversation will load when the host is reachable.")
                    Button(onClick = onRetry, shape = MaterialTheme.shapes.small) { Text("Retry") }
                }
                TranscriptPlaceholder.Error -> Centered {
                    Text("Couldn't load this conversation.")
                    Button(onClick = onRetry, shape = MaterialTheme.shapes.small) { Text("Retry loading") }
                }
            }
            banner?.takeIf { it.slim }?.let { SlimBanner(it.text, Modifier.align(Alignment.TopCenter).padding(top = 8.dp)) }
        }
        val mic: (@Composable () -> Unit)? = if (voice != null && voice.available) ({ MicButton(voice, model, name) }) else null
        // R3: the same model + effort chip and menu as any chat (effort, speed, access where offered).
        val selection = state.composer?.selection
        val opened = remember(model) { booleanArrayOf(false) }
        LaunchedEffect(selection?.provider, selection?.model, selection?.effort, selection?.speed) {
            if (selection != null) { onSelection?.invoke(selection, opened[0]); opened[0] = true }
        }
        if (crew != null && crew.summary.active_count > 0L) {
            CompanionCrewStrip(
                crew = crew,
                onOpenChat = { ws, threadId ->
                    if (onOpenCrewChat != null) onOpenCrewChat(ws, threadId)
                    else onOpenThread(threadId)
                },
                workspaceLabels = workspaceLabels,
            )
        }
        ChatComposer(model, state, compact = true, inlineAction = mic, onBrain = null, placeholderText = "Message $name\u2026")
    }
}

/**
 * The composer's mic: tap to start and again to send, or hold and release; live words go in the
 * draft. While listening a cancel button sits beside it; while a reply is read aloud a tap stops it.
 */
@Composable
private fun MicButton(voice: CompanionVoice, model: TranscriptModel, name: String) {
    val talk by voice.talk.collectAsState()
    val level by voice.level.collectAsState()
    val speaking by voice.speaking.collectAsState()
    val error by voice.error.collectAsState()
    val mic = rememberMicPermission()
    val haptics = LocalHapticFeedback.current
    val currentTalk by rememberUpdatedState(talk)
    val currentSpeaking by rememberUpdatedState(speaking)
    val listening = talk !is TalkState.Idle
    // Recognition problems surface where the user is looking: the composer's notice line.
    var voiceNotice by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(error) {
        error?.let {
            if (!voice.suppressed) { model.composer.showNotice(it); voiceNotice = it }
            voice.clearError()
        }
    }
    // A8-4: a recognition hiccup clears on the next press and when the sheet closes.
    LaunchedEffect(talk) { if (talk !is TalkState.Idle) voiceNotice?.let { model.composer.clearNotice(it); voiceNotice = null } }
    val noticeNow by rememberUpdatedState(voiceNotice)
    DisposableEffect(model) { onDispose { noticeNow?.let { model.composer.clearNotice(it) } } }
    if (talk is TalkState.Listening) IconButton(onClick = voice::cancel, modifier = Modifier.named("Cancel recording")) {
        Icon(Icons.Filled.Close, contentDescription = null, tint = VerdeColors.Muted)
    }
    val ring = (2f + 4f * level.coerceIn(0f, 1f)).dp
    Box(Modifier.size(48.dp)
        .pointerInput(model) {
            awaitEachGesture {
                val down = awaitFirstDown()
                val wasIdle = currentTalk is TalkState.Idle
                if (wasIdle && currentSpeaking) { waitForUpOrCancellation(); voice.stopSpeaking(); return@awaitEachGesture }
                if (wasIdle) {
                    if (!mic.granted()) { mic.request(); waitForUpOrCancellation(); return@awaitEachGesture }
                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                    voice.press(model, liveDraft = true)
                }
                val up = waitForUpOrCancellation()
                when {
                    !wasIdle -> if (up != null) voice.release()
                    up == null -> voice.cancel()
                    up.uptimeMillis - down.uptimeMillis >= HOLD_TO_TALK_MS -> voice.release()
                    // A quick tap keeps listening until the next tap.
                    else -> Unit
                }
            }
        }
        .semantics {
            role = Role.Button
            contentDescription = if (speaking && !listening) "Stop reading the reply aloud" else micLabel(talk, name)
            onClick(label = when { listening -> "Stop and send"; speaking -> "Stop speaking"; else -> "Talk" }) {
                when {
                    listening -> voice.release()
                    speaking -> voice.stopSpeaking()
                    mic.granted() -> voice.press(model, liveDraft = true)
                    else -> mic.request()
                }
                true
            }
        }, contentAlignment = Alignment.Center) {
        Box(Modifier.size(36.dp)
            .background(if (listening) VerdeColors.Accent else VerdeColors.PanelAlt, CircleShape)
            .then(if (listening) Modifier.border(ring, VerdeColors.AccentWash, CircleShape) else Modifier),
            contentAlignment = Alignment.Center) {
            Icon(painterResource(if (speaking && !listening) R.drawable.ic_waveform else R.drawable.ic_mic), contentDescription = null,
                tint = if (listening) VerdeColors.Background else if (speaking) VerdeColors.Accent else VerdeColors.Text, modifier = Modifier.size(18.dp))
        }
    }
}

/** A press longer than this on the mic is hold-to-talk (release sends); shorter is tap-to-toggle. */
internal const val HOLD_TO_TALK_MS = 400L

/** Device-local voice settings: when to read replies aloud, speed, voice and recognizer. */
@Composable
internal fun VoiceSettings(voice: CompanionVoice) {
    val prefs = voice.prefs
    val context = LocalContext.current
    val policy = effectiveReadAloud(prefs.readAloud, talkBackOn(context))
    VerdeSection("Voice on this phone")
    Column(Modifier.padding(horizontal = 16.dp).selectableGroup()) {
        Text("Read replies aloud", style = MaterialTheme.typography.titleSmall)
        ReadAloud.entries.forEach { option ->
            Row(Modifier.fillMaxWidth().selectable(selected = policy == option, role = Role.RadioButton) { prefs.chooseReadAloud(option) }
                .nameOnly(option.label).heightIn(min = 48.dp).padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                RadioButton(selected = policy == option, onClick = null)
                Text(option.label, Modifier.padding(start = 12.dp))
            }
        }
    }
    Column(Modifier.padding(horizontal = 16.dp)) {
        Text("Speaking rate: ${"%.1f".format(prefs.rate)}\u00d7", style = MaterialTheme.typography.titleSmall)
        Slider(value = prefs.rate, onValueChange = { prefs.chooseRate((it * 10).roundToInt() / 10f) },
            valueRange = VoicePrefs.MIN_RATE..VoicePrefs.MAX_RATE, modifier = Modifier.semantics { contentDescription = "Speaking rate" })
    }
    // Text-to-speech starts asynchronously; poll briefly for its voice list.
    val voices by produceState(emptyList<android.speech.tts.Voice>(), voice) {
        repeat(6) {
            value = voice.voices()
            if (value.isNotEmpty()) return@produceState
            kotlinx.coroutines.delay(500)
        }
    }
    if (voices.isNotEmpty()) {
        val choices = listOf(ChatChoice("", "System default")) + voices.map { ChatChoice(it.name, voiceLabel(it.name, it.locale)) }
        Picker("Voice", choices.find { it.id == prefs.voiceName.orEmpty() }?.label ?: "System default", choices, enabled = true) {
            prefs.chooseVoice(it.ifEmpty { null })
        }
    }
    Row(Modifier.fillMaxWidth().toggleable(prefs.preferOnDevice, role = Role.Switch) { prefs.choosePreferOnDevice(it) }
        .nameOnly("Prefer on-device recognition, Keep speech on this phone when it supports your language.")
        .padding(horizontal = 16.dp, vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f).padding(end = 16.dp)) {
            Text("Prefer on-device recognition", style = MaterialTheme.typography.bodyLarge)
            Text("Keep speech on this phone when it supports your language.", style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Switch(checked = prefs.preferOnDevice, onCheckedChange = null)
    }
}

/** "English (United States) · en-us-x-sfg-local" style label for a TTS voice. */
internal fun voiceLabel(name: String, locale: java.util.Locale): String = "${locale.displayName} \u00b7 $name"

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Suggestions(name: String, onPick: (String) -> Unit) {
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp, Alignment.Bottom)) {
        Text("Ask ${name.ifBlank { "your companion" }} to dispatch and watch work across every workspace.",
            style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Muted)
        COMPANION_SUGGESTIONS.forEach { text ->
            OutlinedCard(onClick = { onPick(text) }, modifier = Modifier.fillMaxWidth()) {
                Text(text, Modifier.padding(12.dp), style = MaterialTheme.typography.bodyMedium)
            }
        }
    }
}

/** X: a sheet tall enough to reach the top keeps its handle clear of the status bar and cutout. */
internal val SheetTopInsets: WindowInsets
    @Composable get() = WindowInsets.statusBars.union(WindowInsets.displayCutout).only(WindowInsetsSides.Top)

/** X: the tallest a sheet's content may be so the whole sheet (handle and nav bar inset included) clears the top inset. */
@Composable
internal fun sheetMaxContentHeight(): androidx.compose.ui.unit.Dp {
    val density = LocalDensity.current
    val screen = androidx.compose.ui.platform.LocalConfiguration.current.screenHeightDp.dp
    val top = with(density) { SheetTopInsets.getTop(this).toDp() }
    val bottom = with(density) { WindowInsets.navigationBars.getBottom(this).toDp() }
    return screen - top - bottom - 56.dp
}

/**
 * S27: the companion's brain as one label everywhere (composer chip, settings, Conversations):
 * "Codex · GPT-6.1 Sol", resolved from the live composer when the conversation is loaded.
 */
internal fun companionBrainLabel(active: CompanionEntry, state: TranscriptState?): String {
    state?.composer?.let { v ->
        val provider = state.thread?.thread?.provider?.takeIf { it.isNotEmpty() } ?: v.selection.provider ?: active.provider.ifEmpty { null }
        return compactSettingsLabel(v.catalogs, v.selection, provider)
    }
    return brainLabel(providerName(active.provider), active.model.ifEmpty { null }, null)
}

internal fun providerName(id: String): String? = id.takeIf { it.isNotEmpty() }?.let { p -> PROVIDERS.find { it.first == p }?.second ?: p }
