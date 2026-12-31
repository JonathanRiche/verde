package dev.verdeai.app

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.verdeai.core.ChatRow
import dev.verdeai.core.CompanionEntry
import androidx.compose.ui.platform.testTag

/*
 * Dense transcript rows for the companion sheet only; the full chat screen keeps its cards.
 * User messages are compact bubbles, tool calls single muted lines that expand on tap, and the
 * working indicator a small inline row. Saved live-voice blocks ([VoiceBlock]) and "Live" notes
 * ([VoiceNote]) are shared with the full chat screen.
 */

internal val CompactTranscriptRenderers = TranscriptRenderers.Default.copy(
    message = { item, ctx -> CompactMessageRow(item.row, ctx) },
    tool = { item, _ -> CompactToolRow(item.row) },
    toolGroup = { item, ctx -> CompactToolGroupRow(item, ctx) },
    working = { item, ctx -> CompactWorkingRow(item, ctx) },
    voice = { item, ctx -> VoiceBlock(item, ctx, compact = true) },
)

/**
 * Consecutive saved live-voice lines from one speaker: the user's speech as their own right-aligned
 * bubble, the companion's as assistant text on the left, each labelled with a small mic and
 * "<speaker> · voice". Long-press copies the merged text.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun VoiceBlock(item: TranscriptItem.Voice, ctx: TranscriptContext, compact: Boolean) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    var menu by remember { mutableStateOf(false) }
    val label = "${item.speaker} · voice"
    if (item.user) {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            Column(Modifier.align(Alignment.CenterEnd).widthIn(max = maxWidth * (if (compact) .8f else .9f))
                .background(VerdeColors.UserBubble, RoundedCornerShape(if (compact) 12.dp else 10.dp))
                .longPressMenu("Copy message") { menu = true }
                .padding(horizontal = if (compact) 10.dp else 12.dp, vertical = if (compact) 8.dp else 10.dp),
                horizontalAlignment = Alignment.End, verticalArrangement = Arrangement.spacedBy(2.dp)) {
                VoiceLabel(label, user = true)
                Text(item.body, style = if (compact) MaterialTheme.typography.bodyMedium else MaterialTheme.typography.bodyLarge)
            }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                LiveOverMenu()
                DropdownMenuItem(text = { Text("Copy message") }, onClick = { menu = false; clipboard.setText(AnnotatedString(item.body)) })
            }
        }
        return
    }
    Box(Modifier.fillMaxWidth()) {
        val card = if (compact) Modifier.padding(horizontal = 2.dp, vertical = 2.dp)
            else Modifier.background(VerdeColors.Assistant, RoundedCornerShape(10.dp)).border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
        Column(Modifier.fillMaxWidth().then(card)
            .longPressMenu("Copy message") { menu = true }
            .then(if (compact) Modifier else Modifier.padding(horizontal = 12.dp, vertical = 10.dp)),
            verticalArrangement = Arrangement.spacedBy(2.dp)) {
            VoiceLabel(label, user = false)
            if (item.body.isNotEmpty()) MarkdownText(item.body, ctx.model, ctx.onCitation, onMention = ctx.onMention)
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            LiveOverMenu()
            DropdownMenuItem(text = { Text("Copy message") }, onClick = { menu = false; clipboard.setText(AnnotatedString(item.body)) })
        }
    }
}

@Composable
private fun VoiceLabel(label: String, user: Boolean) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        Icon(painterResource(R.drawable.ic_mic), contentDescription = null, tint = if (user) VerdeColors.Muted else VerdeColors.Accent,
            modifier = Modifier.size(12.dp))
        Text(label, style = MaterialTheme.typography.labelSmall, color = if (user) VerdeColors.Muted else VerdeColors.Subtle)
    }
}

/** A "Live" system line (session header, hand-off notes): one quiet muted line; long-press copies it. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun VoiceNote(row: ChatRow) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    var menu by remember { mutableStateOf(false) }
    Box(Modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth().longPressMenu("Copy message") { menu = true }
            .padding(horizontal = 2.dp, vertical = 2.dp), verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Icon(painterResource(R.drawable.ic_mic), contentDescription = "Live voice", tint = VerdeColors.Subtle,
                modifier = Modifier.padding(top = 2.dp).size(12.dp))
            Text(row.body, Modifier.weight(1f), style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            LiveOverMenu()
            DropdownMenuItem(text = { Text("Copy message") }, onClick = { menu = false; clipboard.setText(AnnotatedString(row.body)) })
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun CompactMessageRow(row: ChatRow, ctx: TranscriptContext) {
    // Attachments and parent-agent steers keep the full renderer (rare in the companion chat).
    // R6: steers and companion-sent rows also keep it (they show who they're from).
    if (row.attachments.isNotEmpty() || parentSteerBody(row.role, row.body) != null || row.sender != null ||
        row.message_id?.contains(":steer:") == true ||
        (row.role == "user" && (row.author == "Agent" || row.author.startsWith("Agent \u00b7 ")))) return MessageRow(row, ctx)
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    var menu by remember { mutableStateOf(false) }
    // As in MessageRow: the long-pressed block (Reply to just it) and the inline Select text mode.
    var block by remember { mutableStateOf<BlockQuote?>(null) }
    val pressBlock: (BlockQuote) -> Unit = remember { { block = it; menu = true } }
    var selecting by remember { mutableStateOf(false) }
    val delivery = deliveryLabel(row.delivery)
    val directory = LocalCompanionDirectory.current
    val author = remember(row, directory) { authorLabel(messageAuthor(row, directory.byId, directory.byThread), row.author.ifEmpty { "Assistant" }) }
    val user = row.role == "user"
    // Both user and companion messages render through markdown so `@`-mentions display cleanly and are tappable.
    val visible = renderedPlainText(row.body, ctx.model)
    val close = { menu = false; block = null }
    val actions: @Composable () -> Unit = {
        DropdownMenu(expanded = menu, onDismissRequest = close) {
            LiveOverMenu()
            ReactionPickerRow(row) { close() }
            ReplyMenuItems(row, visible, author, block, ctx.model) { close() }
            DropdownMenuItem(text = { Text("Copy message") }, onClick = { close(); clipboard.setText(AnnotatedString(row.body)) })
            DropdownMenuItem(text = { Text("Select text") }, onClick = { close(); selecting = true })
        }
    }
    val selectPanel: @Composable () -> Unit = {
        val reply = if (replyable(row, visible, ctx.model.latestComposer()?.can_reply == true))
            { quote: String -> selecting = false; ctx.model.composer.setReply(replyMessageId(row), quote, author) } else null
        SelectTextPanel(visible, reply) { selecting = false }
    }
    val quote: @Composable () -> Unit = {
        row.reply_to?.let { reply ->
            val devices by ctx.model.replyDevices.collectAsState()
            ReplyQuoteBlock(reply, device = ctx.model.replyDevice(reply, devices)) { ctx.model.reveal(reply.message_id) }
        }
    }
    if (user) {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            Column(Modifier.align(Alignment.CenterEnd).widthIn(max = maxWidth * .8f)
                .background(VerdeColors.UserBubble, RoundedCornerShape(12.dp))
                .longPressMenu("Copy message") { if (!selecting) menu = true }
                .padding(horizontal = 10.dp, vertical = 8.dp), horizontalAlignment = Alignment.End) {
                quote()
                if (selecting) selectPanel()
                else if (row.body.isNotEmpty()) CompositionLocalProvider(LocalBlockPress provides pressBlock, LocalFindHighlight provides LocalTranscriptFind.current.highlightFor(row)) {
                    MarkdownText(row.body, ctx.model, ctx.onCitation, onMention = ctx.onMention)
                }
                ReactionChips(row)
                delivery?.let { Text(it, style = MaterialTheme.typography.labelSmall,
                    color = if (row.delivery == "failed") MaterialTheme.colorScheme.error else VerdeColors.Subtle) }
            }
            actions()
        }
        return
    }
    // S32: replies sit in their own bubble, inset like yours (iOS: assistant fill, 12dp corners).
    Box(Modifier.fillMaxWidth().padding(end = 32.dp)) {
        Column(Modifier.background(VerdeColors.Assistant, RoundedCornerShape(12.dp))
            .longPressMenu("Copy message") { if (!selecting) menu = true }
            .padding(horizontal = 10.dp, vertical = 8.dp)) {
            quote()
            if (selecting) selectPanel()
            else if (row.body.isNotEmpty()) CompositionLocalProvider(LocalBlockPress provides pressBlock, LocalFindHighlight provides LocalTranscriptFind.current.highlightFor(row)) {
                MarkdownText(streamTail(row), ctx.model, ctx.onCitation, streaming = row.delivery == "streaming", onMention = ctx.onMention)
            }
            delivery?.let { Text(it, style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle) }
            ReactionChips(row)
        }
        actions()
    }
}

@Composable
private fun compactToolColor(row: ChatRow) = when {
    commandFailed(row) -> MaterialTheme.colorScheme.error
    commandRunning(row) -> MaterialTheme.colorScheme.primary
    else -> VerdeColors.Subtle
}

/** One muted line: status dot, tool name and the command preview; tap shows the output. */
@Composable
internal fun CompactToolRow(row: ChatRow, indent: Boolean = false) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val disclosure = rememberDisclosure("tool:" + row.id, false)
    val hit = LocalTranscriptFind.current.highlightFor(row)
    val active = (hit?.activeMatch ?: 0) > 0
    val expanded = disclosure.expanded || active
    Column(Modifier.fillMaxWidth().padding(start = if (indent) 12.dp else 0.dp)) {
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).then(disclosure.track)
            .clickable(onClickLabel = if (expanded) "Hide output" else "Show output") { disclosure.toggle() }
            .padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            StatusPip(compactToolColor(row), toolStatusLabel(row), commandRunning(row), size = 8.dp, command = true)
            val display = remember(row) { toolDisplay(row) }
            Icon(toolKindPainter(display.kind), contentDescription = null, tint = VerdeColors.Subtle, modifier = Modifier.size(14.dp))
            Text(display.title, style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted, maxLines = 1)
            Text(display.summary.orEmpty(), Modifier.weight(1f), style = MaterialTheme.typography.bodySmall.copy(fontFamily = VerdeMono),
                color = VerdeColors.Subtle, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        if (expanded) {
            val (shown, truncated) = remember(row.body, active) { if (active) row.body to false else leadingLines(row.body, COMPACT_OUTPUT_LINES) }
            Text(remember(shown, hit) { FindHighlighter(hit).apply(AnnotatedString(shown)) }, Modifier.fillMaxWidth().background(VerdeColors.Panel, RoundedCornerShape(8.dp)).padding(8.dp),
                style = MaterialTheme.typography.bodySmall.copy(fontFamily = VerdeMono), color = VerdeColors.Muted)
            Row {
                if (truncated) Text("Showing the first $COMPACT_OUTPUT_LINES lines", Modifier.weight(1f).align(Alignment.CenterVertically),
                    style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
                TextButton(onClick = { clipboard.setText(AnnotatedString(row.body)) }) { Text("Copy output", style = MaterialTheme.typography.labelSmall) }
            }
        }
    }
}

private const val COMPACT_OUTPUT_LINES = 20

@Composable
private fun CompactToolGroupRow(item: TranscriptItem.ToolGroup, ctx: TranscriptContext) {
    val counts = remember(item.rows) { toolCounts(item.rows) }
    val disclosure = rememberGroupDisclosure(item)
    val activeHit = LocalTranscriptFind.current?.active_message_id
    val expanded = disclosure.expanded || item.rows.any { it.id == activeHit }
    val elapsed = ctx.turnStartedAt?.let { elapsedLabel(it, ctx.now) }
    val color = when { counts.failed > 0 -> MaterialTheme.colorScheme.error; counts.running > 0 -> MaterialTheme.colorScheme.primary; else -> VerdeColors.Subtle }
    Column(Modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).then(disclosure.track)
            .clickable(onClickLabel = if (expanded) "Collapse" else "Expand") { disclosure.toggle() }.padding(horizontal = 4.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            StatusPip(color, if (counts.failed > 0) "Some failed" else if (counts.running > 0) "Running" else "Completed",
                active = counts.running > 0 && counts.failed == 0, size = 8.dp, command = true)
            Text(toolGroupSummary(item.rows, item.subagent, elapsed), Modifier.weight(1f), style = MaterialTheme.typography.bodySmall,
                color = VerdeColors.Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Chevron(expanded)
        }
        if (expanded) item.rows.forEach { CompactToolRow(it, indent = true) }
    }
}

@Composable
private fun CompactWorkingRow(item: TranscriptItem.Working, ctx: TranscriptContext) {
    val elapsed = item.turn.started_at_ms?.let { elapsedLabel(it, ctx.now) }
    Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp, vertical = 2.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        StatusPip(active = true, size = 8.dp, command = true)
        Text(workingLabel(item, elapsed), style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.primary)
    }
}


// ---- R8: compact live status while a companion turn runs ----

internal data class LiveTurn(val items: List<TranscriptItem>, val hidden: List<TranscriptItem>)

/**
 * While a turn runs (a Working item), the current turn's tool rows (after the last message you
 * sent, or the routine run that started it) leave the list and live under the status row instead. Finished turns are untouched.
 */
internal fun liveTurnSplit(items: List<TranscriptItem>): LiveTurn {
    if (items.none { it is TranscriptItem.Working }) return LiveTurn(items, emptyList())
    // A scheduled routine run or resolved-decision wake starts its turn like a message you sent.
    val lastUser = items.indexOfLast {
        (it is TranscriptItem.Message && it.row.role == "user") || it is TranscriptItem.Routine || it is TranscriptItem.DecisionResolved ||
            it is TranscriptItem.Delegation ||
            it is TranscriptItem.CrewExchange
    }
    val hidden = items.withIndex().filter { (i, it) -> i > lastUser && (it is TranscriptItem.Tool || it is TranscriptItem.ToolGroup) }
    if (hidden.isEmpty()) return LiveTurn(items, emptyList())
    val drop = hidden.map { it.index }.toSet()
    return LiveTurn(items.filterIndexed { i, _ -> i !in drop }, hidden.map { it.value })
}

/** "Needs you" (approval or input), "Working…" (a tool is running), else "Thinking…". */
internal fun liveStatusLabel(working: TranscriptItem.Working, hidden: List<TranscriptItem>): String {
    if (working.waitingApproval && !working.turn.stop_pending) return "Needs you"
    if (working.turn.stop_pending) return "Stopping\u2026"
    val rows = hidden.flatMap { when (it) { is TranscriptItem.Tool -> listOf(it.row); is TranscriptItem.ToolGroup -> it.rows
        is TranscriptItem.CrewExchange -> it.rows; else -> emptyList() } }
    return if (rows.any { it.tool?.status in setOf("running", "pending", "in_progress") }) "Working\u2026" else "Thinking\u2026"
}

@Composable
internal fun CompanionLiveStatus(active: CompanionEntry, label: String, hidden: List<TranscriptItem>, ctx: TranscriptContext, onNeedsYou: (() -> Unit)?) {
    var open by rememberSaveable { mutableStateOf(false) }
    val needs = label == "Needs you"
    val state = when { needs -> CompanionState.Waiting; label.startsWith("Working") -> CompanionState.Working; else -> CompanionState.Thinking }
    Column(Modifier.fillMaxWidth().testTag("companion-live-status")) {
        Row(Modifier.fillMaxWidth().heightIn(min = 40.dp).background(if (needs) VerdeColors.WarningPanel else VerdeColors.PanelAlt, RoundedCornerShape(12.dp))
            .clickable(enabled = (needs && onNeedsYou != null) || hidden.isNotEmpty(), role = androidx.compose.ui.semantics.Role.Button,
                onClickLabel = if (needs) "Show the approval" else if (open) "Hide details" else "Show details") {
                if (needs && onNeedsYou != null) onNeedsYou() else open = !open
            }
            .nameOnly("${active.displayName}: $label" + if (hidden.isNotEmpty()) ", ${hidden.sumOf { if (it is TranscriptItem.ToolGroup) it.rows.size else 1 }} tool calls" else "")
            .padding(horizontal = 10.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            // badges off: the label says it; the avatar moves with the state (Working bobs, Thinking tilts).
            CompanionAvatar(active.avatar, state, size = 24.dp, badges = false)
            Text(label, Modifier.weight(1f), style = MaterialTheme.typography.labelLarge,
                color = if (needs) VerdeColors.Warning else VerdeColors.Accent, maxLines = 1)
            if (hidden.isNotEmpty() && !needs) Text(if (open) "Hide" else "Details", style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
        }
        if (open && hidden.isNotEmpty()) Column(Modifier.fillMaxWidth().padding(start = 8.dp, top = 2.dp)) {
            hidden.forEach { item -> CompactTranscriptRenderers.Render(item, ctx) }
        }
    }
}
