package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.input.key.*
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.LocalAccessibilityManager
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay

internal const val NEEDS_YOU_SCREEN = "needs-you-screen"
internal const val NEEDS_YOU_LIST = "needs-you-list"
internal const val NEEDS_YOU_BUTTON = "needs-you-button"
internal const val QUESTION_CUE = "question-cue"
private const val CUE_SHOWN_MS = 12_000L

/** The shell's way to the inbox, for whichever header is on screen; null where the list beside it has the button. */
internal data class NeedsYouState(val count: Int, val onOpen: () -> Unit)
internal val LocalNeedsYou = staticCompositionLocalOf<NeedsYouState?> { null }

/** Always there, so the way in never moves; the badge only when something waits. */
@Composable
internal fun NeedsYouButton(state: NeedsYouState, modifier: Modifier = Modifier) {
    IconButton(onClick = state.onOpen, modifier = modifier.size(48.dp).pointerHoverIcon(PointerIcon.Hand).testTag(NEEDS_YOU_BUTTON)
        .named(needsYouLabel(state.count))) {
        Box(Modifier.size(32.dp), contentAlignment = Alignment.Center) {
            Icon(Icons.Filled.Notifications, null, Modifier.size(22.dp), tint = if (state.count > 0) VerdeColors.Text else VerdeColors.Muted)
            if (state.count > 0) Text(badgeLabel(state.count), Modifier.align(Alignment.TopEnd).clip(CircleShape).background(VerdeColors.Warning)
                .padding(horizontal = 5.dp).clearAndSetSemantics { }, color = VerdeColors.Background, fontSize = 10.sp, lineHeight = 14.sp, maxLines = 1)
        }
    }
}

/** On a phone Needs you takes the header room Find had, so the title keeps its own; Find is then in the ⋯ menu. */
@Composable
internal fun findInMenu(): Boolean {
    val config = LocalConfiguration.current
    return LocalNeedsYou.current != null && config.screenWidthDp / config.fontScale.coerceAtLeast(1f) < 480f
}

/** What the inbox does with a card, on the computer the card came from. */
internal class NeedsYouActions(
    val onOpenQuestion: (QuestionInbox, ChatQuestionCard) -> Unit = { _, _ -> },
    val onOpenChat: (NeedsYouItem, workspaceId: String, threadId: String) -> Unit = { _, _, _ -> },
    val onOpenHost: (DeviceProjection) -> Unit = {},
    val onResolve: (NeedsYouItem.Card, CardChoice) -> Unit = { _, _ -> },
    val onOpenSignIn: (hostId: String, requestId: String) -> Unit = { _, _ -> },
    val onRetry: (DeviceProjection) -> Unit = {},
)

/** A companion card's choices, by kind. */
internal sealed interface CardChoice {
    data class Routine(val approve: Boolean) : CardChoice
    data class Access(val action: String) : CardChoice
    data class SelfChange(val approve: Boolean) : CardChoice
    data class Decision(val action: String, val snoozeMs: Long?) : CardChoice
}

/** Every open need on every paired computer. Opening it, or a card in it, answers nothing. */
@Composable
internal fun NeedsYouScreen(state: DevicesState, items: List<NeedsYouItem>, actions: NeedsYouActions, onBack: () -> Unit,
    work: Map<String, CardWork> = emptyMap(), focus: String? = null, onFocused: () -> Unit = {}) {
    val signIns = items.filterIsInstance<NeedsYouItem.SignIn>()
    val now = rememberListNow(signIns.isNotEmpty())
    val list = rememberLazyListState()
    val multi = pairedDevices(state.devices).map(::canonicalHostIdOf).distinct().size > 1
    val approvals = items.filter { it.approval }
    val others = items.filter { !it.approval && it !is NeedsYouItem.SignIn }
    LaunchedEffect(focus, items) {
        val key = focus ?: return@LaunchedEffect
        val at = others.indexOfFirst { it.key == key }
        if (at < 0) { if (items.isNotEmpty()) onFocused(); return@LaunchedEffect }
        // Section headers sit before the rows; one header comes with each group shown.
        val before = (if (signIns.isEmpty()) 0 else signIns.size + 1) + (if (approvals.isEmpty()) 0 else approvals.size + 1)
        list.scrollToItem(at + before + 1)
        onFocused()
    }
    Column(Modifier.fillMaxSize().background(VerdeColors.Background).testTag(NEEDS_YOU_SCREEN)) {
        // The button would only lead back here.
        CompositionLocalProvider(LocalNeedsYou provides null) {
            VerdeTopBar(title = { Text("Needs you") }, navigationIcon = {
                IconButton(onClick = onBack, modifier = Modifier.named("Back")) { Icon(Icons.AutoMirrored.Filled.ArrowBack, null) }
            })
        }
        AnsweredElsewhere(state)
        if (items.isEmpty()) {
            val loading = needsYouLoading(state)
            SelectionContainer {
                Text(if (loading.isEmpty()) "Nothing needs you right now." else "Checking ${loading.joinToString(", ") { it.label }}…",
                    Modifier.padding(24.dp).semantics { liveRegion = LiveRegionMode.Polite }, color = VerdeColors.Muted, style = MaterialTheme.typography.bodyLarge)
            }
            return@Column
        }
        LazyColumn(Modifier.fillMaxSize().testTag(NEEDS_YOU_LIST), state = list, contentPadding = PaddingValues(bottom = 24.dp),
            horizontalAlignment = Alignment.CenterHorizontally) {
            fun group(title: String, rows: List<NeedsYouItem>) {
                if (rows.isEmpty()) return
                item(key = "group:$title") { VerdeSection(title, Modifier.widthIn(max = TRANSCRIPT_TEXT_MAX_WIDTH).fillMaxWidth(), inset = 12.dp) }
                items(rows, key = { it.key }) { item ->
                    Box(Modifier.widthIn(max = TRANSCRIPT_TEXT_MAX_WIDTH).fillMaxWidth().padding(horizontal = 12.dp, vertical = 5.dp).testTag("needs-item-${item.key}")) {
                        NeedsYouRow(item, item.device.label.takeIf { multi }, now, actions, work[item.key])
                    }
                }
            }
            group("Browser sign-in", signIns)
            group("Approvals", approvals)
            group("Questions", others)
        }
    }
}

/** "Already answered", once the computer has confirmed the card is gone. */
@Composable
private fun AnsweredElsewhere(state: DevicesState) {
    needsYouDevices(state).mapNotNull { it.inbox }.distinct().forEach { inbox -> key(inbox) {
        val card by inbox.answeredElsewhere.collectAsState()
        card?.let { answered ->
            Row(Modifier.fillMaxWidth().background(VerdeColors.PanelAlt).padding(start = 16.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                SelectionContainer(Modifier.weight(1f)) {
                    Text("Already answered: ${answered.title.ifBlank { "this question" }}", Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                        style = MaterialTheme.typography.bodyMedium)
                }
                TextButton(onClick = inbox::clearAnsweredElsewhere) { Text("Dismiss") }
            }
        }
    } }
}

@Composable
private fun NeedsYouRow(item: NeedsYouItem, hostLabel: String?, now: Long, actions: NeedsYouActions, work: CardWork?) {
    val device = item.device
    when (item) {
        is NeedsYouItem.Question -> device.inbox?.let { inbox ->
            CompositionLocalProvider(LocalQuestionDetails provides actions.onOpenQuestion) {
                InboxQuestion(inbox, item.card, place = questionPlace(item.card, hostLabel, now) ?: "", stale = item.stale)
            }
        }
        is NeedsYouItem.Card -> Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            val meta = listOfNotNull(item.entry.displayName, item.atMs?.let { agoLabel(it, now) }, hostLabel?.let { "on $it" }).joinToString(" · ")
            Text(meta, style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted)
            val labels = workspaceLabels(device.workspaces?.items.orEmpty())
            val chosen: (CardChoice) -> Unit = { actions.onResolve(item, it) }
            NeedsCard(item.card, item.entry, label = { ws -> labels[ws] ?: item.card.workspace_label.ifBlank { "Workspace" } },
                enabled = !item.stale && work?.busy != true && device.companions?.can_edit == true,
                onOpenChat = { ws, thread -> actions.onOpenChat(item, ws, thread) },
                onRoutine = { chosen(CardChoice.Routine(it)) }, onAccess = { chosen(CardChoice.Access(it)) },
                onSelfChange = { chosen(CardChoice.SelfChange(it)) }, onDecision = { action, snooze -> chosen(CardChoice.Decision(action, snooze)) })
            work?.error?.let { SelectionContainer { Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall) } }
            if (item.stale) StaleNote()
        }
        is NeedsYouItem.SignIn -> {
            val locked = LocalAppLocked.current
            val title = if (locked) "Browser sign-in" else "${item.request.browser.ifBlank { "Browser" }} wants to sign in"
            val place = if (hostLabel != null) item.computer.ifBlank { hostLabel } else null
            val detail = if (locked) "Unlock Verde to review"
            else listOfNotNull("Browser sign-in", "Expires in ${signInTimeLeft(item.request.expires_at_ms, now)}",
                place?.let { "on $it" }).joinToString(" · ")
            PlainNeed(title, detail, if (locked) null else "Review", stale = false) {
                actions.onOpenSignIn(item.device.hostId, item.request.request_id)
            }
        }
        is NeedsYouItem.Approval -> PlainNeed(item.need.title.ifBlank { "Chat" },
            listOfNotNull("Waiting for approval", workspaceLabels(device.workspaces?.items.orEmpty())[item.need.workspace_id], hostLabel?.let { "on $it" }).joinToString(" · "),
            "Open chat", item.stale) { actions.onOpenChat(item, item.need.workspace_id, item.need.thread_id) }
        is NeedsYouItem.Unlisted -> PlainNeed("${needsLabel(item.count)} on ${device.label}",
            when {
                item.stale -> "Can’t reach ${device.label} right now."
                item.loading -> "Loading…"
                device.view.supportsQuestions() -> "Couldn’t load the list."
                else -> "Update Verde on ${device.label} to answer from here."
            }, if (device.view.supportsQuestions() && !item.stale) (if (item.loading) null else "Retry") else "Open on host", stale = false) {
            if (device.view.supportsQuestions() && !item.stale) actions.onRetry(device) else actions.onOpenHost(device)
        }
    }
}

@Composable
private fun StaleNote() = SelectionContainer {
    Text("This may be out of date. You can answer once this host responds.", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
}

@Composable
private fun PlainNeed(title: String, detail: String, action: String?, stale: Boolean, onOpen: () -> Unit) {
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(VerdeColors.PanelAlt)
        .border(1.dp, VerdeColors.Warning.copy(alpha = .5f), RoundedCornerShape(12.dp)).padding(start = 12.dp, end = 6.dp, top = 6.dp, bottom = 6.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            SelectionContainer { Column {
                Text(title, style = MaterialTheme.typography.titleSmall)
                Text(detail, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
            } }
            if (stale) StaleNote()
        }
        if (action != null) TextButton(onClick = onOpen, modifier = Modifier.pointerHoverIcon(PointerIcon.Hand)) { Text(action) }
    }
}

/**
 * New questions, announced over whatever is open. It never takes focus and goes by itself; Dismiss
 * hides only this. While the app is locked it isn't composed at all, and what it holds waits.
 */
@Composable
internal fun QuestionCue(cue: List<NeedsYouItem.Question>, onAnswer: (NeedsYouItem.Question) -> Unit, onDismiss: () -> Unit, modifier: Modifier = Modifier) {
    val text = cueText(cue, LocalAppLocked.current) ?: return
    val access = LocalAccessibilityManager.current
    val dismiss by rememberUpdatedState(onDismiss)
    LaunchedEffect(cue.map { it.key }) {
        delay(access?.calculateRecommendedTimeoutMillis(CUE_SHOWN_MS, containsText = true, containsControls = true) ?: CUE_SHOWN_MS)
        dismiss()
    }
    val shape = RoundedCornerShape(12.dp)
    Row(modifier.widthIn(max = 480.dp).fillMaxWidth().shadow(8.dp, shape).background(VerdeColors.PanelAlt, shape).border(1.dp, VerdeColors.Warning, shape)
        .onPreviewKeyEvent { e -> if (e.type == KeyEventType.KeyDown && e.key == Key.Escape) { onDismiss(); true } else false }
        .padding(start = 14.dp, end = 4.dp, top = 4.dp, bottom = 4.dp).testTag(QUESTION_CUE), verticalAlignment = Alignment.CenterVertically) {
        SelectionContainer(Modifier.weight(1f)) {
            Text(text, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Text,
                maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
        TextButton(onClick = { onAnswer(cue.first()) }, modifier = Modifier.pointerHoverIcon(PointerIcon.Hand)) { Text("Answer") }
        TextButton(onClick = onDismiss, modifier = Modifier.pointerHoverIcon(PointerIcon.Hand)) { Text("Dismiss", color = VerdeColors.Muted) }
    }
}
