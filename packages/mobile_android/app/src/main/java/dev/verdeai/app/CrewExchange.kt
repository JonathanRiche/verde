package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.verdeai.core.*

/*
 * A companion's exchange with another chat (a crew or another companion), folded into one line. The
 * background service decides which rows belong to it (`ChatRow.crew_exchange`); this only groups
 * the marked ones and never looks at wording.
 */

/** Set inside an opened exchange: its crew result cards start open, so one tap shows the full text. */
internal val LocalInCrewExchange = staticCompositionLocalOf { false }

/**
 * [transcriptItems] for a page with marked rows: each exchange becomes one item where its first
 * loaded row is, and every other row stays where it was.
 */
internal fun foldCrewExchanges(view: ChatThreadView): List<TranscriptItem> {
    val groups = view.rows.filter { it.crew_exchange != null }.groupBy { it.crew_exchange!!.id }
    val lastUsage = if (view.usage != null) view.rows.lastOrNull { it.role == "system" && it.author == "Usage" } else null
    val out = ArrayList<TranscriptItem>()
    val plain = ArrayList<ChatRow>()
    fun flush() {
        if (plain.isEmpty()) return
        out += transcriptItems(view.copy(rows = plain.toList(), turn = null, approval = null, usage = view.usage?.takeIf { lastUsage in plain }))
        plain.clear()
    }
    val placed = HashSet<String>()
    for (row in view.rows) {
        val exchange = row.crew_exchange
        if (exchange == null) { plain += row; continue }
        if (!placed.add(exchange.id)) continue
        flush()
        out += TranscriptItem.CrewExchange(exchange, groups.getValue(exchange.id))
    }
    flush()
    // The approval and the working footer stay at the end, outside every fold.
    return out + transcriptItems(view.copy(rows = emptyList(), usage = null))
}

/** The other chat's name; the service leaves it empty when it doesn't know it. */
internal fun crewExchangeName(exchange: ChatRowCrewExchange) = exchange.name.trim().ifEmpty { "another chat" }

/** The companion's answer to the other chat, if one with text is loaded. */
internal fun crewExchangeReply(rows: List<ChatRow>): ChatRow? =
    rows.lastOrNull { it.role == "assistant" && stripAssistantQuietMarker(it.body, streaming = it.delivery == "streaming").isNotBlank() }

/** Who the line is from and to: the companion's answer, or only what the other chat sent. */
internal fun crewExchangeEnds(item: TranscriptItem.CrewExchange, companion: String): Pair<String, String> {
    val other = crewExchangeName(item.exchange)
    return if (crewExchangeReply(item.rows) != null) companion to other else other to companion
}

internal fun crewExchangeTime(rows: List<ChatRow>): Long? =
    (crewExchangeReply(rows) ?: rows.firstOrNull { it.role == "user" } ?: rows.firstOrNull())?.created_at_ms

/** A page around the opened rows; only its rows matter to [transcriptItems]. */
private fun crewExchangePage(rows: List<ChatRow>) = ChatThreadView(
    thread = ThreadSummary("", "", "", "", null, null, open = true, archived = false, last_activity_at_ms = null, status = "idle", history_bucket = ""),
    rows = rows, page = ChatPage(has_older = false, cursor = null, loading = false), turn = null, approval = null, usage = null, stale = false, error = null)

/** The opened exchange, in order. Every message names its author, also in the companion's compact chat. */
internal fun crewExchangeItems(item: TranscriptItem.CrewExchange, companion: ChatSender?): List<TranscriptItem> {
    val out = ArrayList<TranscriptItem>()
    val run = ArrayList<ChatRow>()
    fun flush() {
        if (run.isNotEmpty()) out += transcriptItems(crewExchangePage(run.toList()))
        run.clear()
    }
    for (row in item.rows) {
        val plain = row.copy(crew_exchange = null)
        val notices = childNotifications(row.role, row.body)
        when {
            // All of them: the plain transcript leaves out blockers meant for the companion.
            notices != null -> { flush(); out += TranscriptItem.ChildNotice(plain, notices) }
            row.role == "assistant" && row.sender == null && companion != null -> run += plain.copy(sender = companion)
            // The service proved an agent sent it, so it never reads as "You". It names the chat in
            // the exchange and not in the author, which may be older or only what the sender claimed.
            row.role == "user" && messageAuthor(row, { null }, { null }).let { it is MessageAuthor.Human || it is MessageAuthor.Agent } ->
                run += plain.copy(author = item.exchange.name.trim().let { if (it.isEmpty()) "Agent" else "Agent \u00b7 $it" })
            else -> run += plain
        }
    }
    flush()
    return out
}

/** One line in the crew cards' look, "Juniper → Connections crew" and the time; a tap shows the whole exchange. */
@Composable
internal fun CrewExchangeRow(item: TranscriptItem.CrewExchange, ctx: TranscriptContext, renderers: TranscriptRenderers) {
    val companion = LocalCompanionDirectory.current.byThread(ctx.model.threadId)
    val (from, to) = crewExchangeEnds(item, companion?.displayName ?: "Companion")
    val time = routineTimeLabel(crewExchangeTime(item.rows), ctx.now)
    // Keyed by the turn: it stays open while the turn finishes and when older rows of it load.
    val disclosure = rememberDisclosure(item.key, false)
    val active = LocalTranscriptFind.current?.active_message_id
    val expanded = disclosure.expanded || item.rows.any { it.id == active }
    val shape = RoundedCornerShape(10.dp)
    Column(Modifier.fillMaxWidth().testTag("crew-exchange").clip(shape).background(VerdeColors.Panel).border(1.dp, VerdeColors.Border, shape)
        .then(rememberGroupTab(expanded))) {
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).then(disclosure.track)
            .clickable(role = Role.Button, onClickLabel = if (expanded) "Collapse" else "Expand") { disclosure.toggle() }
            .nameOnly(listOfNotNull("$from to $to", time).joinToString(", "), state = if (expanded) "Expanded" else "Collapsed")
            .padding(start = 12.dp, end = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("$from \u2192 $to", Modifier.weight(1f), style = MaterialTheme.typography.labelLarge, color = VerdeColors.Muted,
                maxLines = 1, overflow = TextOverflow.Ellipsis)
            time?.let { Text(it, style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle, maxLines = 1) }
            Chevron(expanded)
        }
        if (expanded) {
            val children = remember(item, companion) {
                crewExchangeItems(item, companion?.let { ChatSender("companion", it.id, it.displayName) })
            }
            // Tab walks everything in here as one group, so the messages don't start their own.
            CompositionLocalProvider(LocalInCrewExchange provides true, LocalGroupTab provides null) {
                Column(Modifier.fillMaxWidth().padding(start = 8.dp, end = 8.dp, bottom = 8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    children.forEach { child -> key(child.key) { renderers.Render(child, ctx) } }
                }
            }
        }
    }
}
