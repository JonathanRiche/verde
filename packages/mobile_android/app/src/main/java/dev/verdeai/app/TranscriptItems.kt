package dev.verdeai.app

import dev.verdeai.core.*

/**
 * One visible transcript entry. Rows come from the core's thread projection; this layer only
 * groups and classifies them (desktop/web ChatPane parity) so each kind can get its own renderer.
 * D-07 (diff card) and D-09 (approval card) plug in through [TranscriptRenderers].
 */
internal sealed interface TranscriptItem {
    val key: String

    /** A user, assistant or plain system message rendered from the core's markdown AST. */
    data class Message(val row: ChatRow) : TranscriptItem { override val key get() = "r:" + row.id }
    /** A lone tool/command call. */
    data class Tool(val row: ChatRow) : TranscriptItem { override val key get() = "r:" + row.id }
    /** Consecutive tool calls (2+) or subagent calls (1+), collapsed behind a summary. */
    data class ToolGroup(val rows: List<ChatRow>, val subagent: Boolean) : TranscriptItem {
        override val key get() = toolGroupKey(subagent, rows.first())
    }
    /** Model reasoning (`think` tool rows). */
    data class Think(val row: ChatRow) : TranscriptItem { override val key get() = "r:" + row.id }
    /** "Changed files" VERDE_DIFF_V2 summary row — D-07 replaces the default renderer. */
    data class Diff(val row: ChatRow) : TranscriptItem { override val key get() = "r:" + row.id }
    /**
     * A scheduled routine run's prompt (daemon-proven: `sender.kind == "routine"`): one compact
     * event line ("Routine · name · time") that expands to the prompt, never a user bubble.
     */
    data class Routine(val row: ChatRow) : TranscriptItem { override val key get() = "r:" + row.id }
    /**
     * A `[Verde decision resolved: ...]` continuation wake row (new `system` or legacy `user`):
     * compact settled answered summary ("✓ title · Answered: choice labels"), never a user bubble.
     */
    data class DecisionResolved(val row: ChatRow, val resolved: ResolvedDecisionPrompt) : TranscriptItem {
        override val key get() = "r:" + row.id
    }
    /**
     * "Let <companion> decide", as marked by the host (`system_event`): one quiet line saying where
     * the decision stands. Never a message: nobody typed it, and there is nothing to edit or resend.
     */
    data class Delegation(val row: ChatRow, val event: ChatSystemEvent) : TranscriptItem { override val key get() = "r:" + row.id }
    /** System notices, including A-09 access-cap notices. */
    data class Notice(val row: ChatRow) : TranscriptItem { override val key get() = "r:" + row.id }
    /** The latest provider usage summary, parsed by the core. */
    data class Usage(val row: ChatRow, val usage: ChatUsage) : TranscriptItem { override val key get() = "r:" + row.id }
    /** Live "Working · m:ss" footer for the core's active turn. */
    data class Working(val turn: ChatTurn, val waitingApproval: Boolean) : TranscriptItem { override val key get() = "working" }
    /** Child chat status reports in their parent chat (orchestration): one card each; batched rows carry several. */
    data class ChildNotice(val row: ChatRow, val notifications: List<ChildNotification>) : TranscriptItem { override val key get() = "r:" + row.id }
    /**
     * Consecutive saved live-voice lines from one speaker, shown as one block: [body] is the merged
     * text (user fragments de-duplicated by [mergeSpeech]); [speaker] is "You" or the companion's name.
     */
    data class Voice(val rows: List<ChatRow>, val user: Boolean, val speaker: String, val body: String) : TranscriptItem {
        override val key get() = "v:" + rows.first().id
    }
    /**
     * U1: background commands (C10 `background_task` rows): one compact row each, or several
     * consecutive finished ones as one compact list, like the desktop.
     */
    data class Background(val rows: List<ChatRow>) : TranscriptItem { override val key get() = "bg:" + rows.first().id }
    /** A companion's exchange with another chat, folded into one line (see CrewExchange.kt). */
    data class CrewExchange(val exchange: ChatRowCrewExchange, val rows: List<ChatRow>) : TranscriptItem { override val key get() = "crew:" + exchange.id }
    /** Pending tool approval — D-09 replaces the default renderer. */
    data class Approval(val approval: ChatApproval) : TranscriptItem { override val key get() = "approval:${approval.turn_id}:${approval.call_id}" }
    /**
     * Something a screen adds among the rows (companion crew pills, "Remembered" chips, needs-you
     * cards). [content] is compared by identity, so build it once per [key] (see [CompanionInlines]).
     */
    class Extra(override val key: String, val content: @androidx.compose.runtime.Composable () -> Unit) : TranscriptItem
}

internal fun toolGroupKey(subagent: Boolean, first: ChatRow) = "g:${if (subagent) "subagent" else "tool"}:" + first.id

/**
 * Where an inline item goes: right after the item showing row [afterRowId] (a tool call, or the
 * collapsed group containing it), else after the last row at or before [atMs], else at the end.
 */
internal data class InlineAt(val item: TranscriptItem, val afterRowId: String? = null, val atMs: Long? = null)

/** Inserts [extras] by time: each goes after the last row at or before its time ([at] null = the end). */
internal fun mergeInline(items: List<TranscriptItem>, extras: List<Pair<Long?, TranscriptItem>>): List<TranscriptItem> =
    mergeInlineAt(items, extras.map { (at, item) -> InlineAt(item, atMs = at) })

/**
 * R8: anchored first by the originating row (stable while it streams, groups, or reopens), then by
 * time. Extras sharing a spot keep their input (chronological) order.
 */
internal fun mergeInlineAt(items: List<TranscriptItem>, extras: List<InlineAt>): List<TranscriptItem> {
    if (extras.isEmpty()) return items
    fun time(item: TranscriptItem): Long? = when (item) {
        is TranscriptItem.Message -> item.row.created_at_ms
        is TranscriptItem.Tool -> item.row.created_at_ms
        is TranscriptItem.ToolGroup -> item.rows.lastOrNull()?.created_at_ms
        is TranscriptItem.Think -> item.row.created_at_ms
        is TranscriptItem.Diff -> item.row.created_at_ms
        is TranscriptItem.Notice -> item.row.created_at_ms
        is TranscriptItem.Delegation -> item.row.created_at_ms
        is TranscriptItem.Routine -> item.row.created_at_ms
        is TranscriptItem.DecisionResolved -> item.row.created_at_ms
        is TranscriptItem.Usage -> item.row.created_at_ms
        is TranscriptItem.ChildNotice -> item.row.created_at_ms
        is TranscriptItem.Voice -> item.rows.lastOrNull()?.created_at_ms
        is TranscriptItem.Background -> item.rows.lastOrNull()?.created_at_ms
        is TranscriptItem.CrewExchange -> item.rows.lastOrNull()?.created_at_ms
        else -> null
    }
    // Rows end before the trailing approval / working items.
    val tail = items.indexOfFirst { it is TranscriptItem.Approval || it is TranscriptItem.Working }.let { if (it < 0) items.size else it }
    val out = items.toMutableList()
    // Insert newest first at fixed indices, so earlier insertions never shift later targets.
    val placed = extras.map { e ->
        val anchored = e.afterRowId?.let { id -> items.indexOfFirst { it.showsRow(id) || (it is TranscriptItem.Message && it.row.id == id) } }
            ?.takeIf { it >= 0 }?.let { it + 1 }
        val at = e.atMs
        val index = anchored ?: if (at == null) tail else {
            var i = 0
            for (k in 0 until tail) { val t = time(items[k]); if (t != null && t <= at) i = k + 1 }
            i
        }
        index to e.item
    }
    placed.withIndex().sortedWith(compareByDescending<IndexedValue<Pair<Int, TranscriptItem>>> { it.value.first }.thenByDescending { it.index })
        .forEach { (_, p) -> out.add(p.first, p.second) }
    return out
}

/** Whether this item shows transcript row [id]: the target of a jump from the running-tasks bar or the Agents panel. */
internal fun TranscriptItem.showsRow(id: String): Boolean = when (this) {
    is TranscriptItem.Background -> rows.any { it.id == id }
    is TranscriptItem.CrewExchange -> rows.any { it.id == id }
    is TranscriptItem.ToolGroup -> rows.any { it.id == id }
    is TranscriptItem.Tool -> row.id == id
    // A reply's quote jumps to the message it quotes; resolved decisions may also anchor to
    // child notifications, routines, notices or voice rows rendered in the same turn.
    is TranscriptItem.Message -> row.id == id
    is TranscriptItem.ChildNotice -> row.id == id
    is TranscriptItem.Routine -> row.id == id
    is TranscriptItem.DecisionResolved -> row.id == id
    is TranscriptItem.Think -> row.id == id
    is TranscriptItem.Diff -> row.id == id
    is TranscriptItem.Notice -> row.id == id
    is TranscriptItem.Delegation -> row.id == id
    is TranscriptItem.Usage -> row.id == id
    is TranscriptItem.Voice -> rows.any { it.id == id }
    // The companion's live status jumps to the pending approval card by its key.
    is TranscriptItem.Approval -> key == id
    else -> false
}

internal const val DIFF_MARKER = "VERDE_DIFF_V2\n"
private const val HIDDEN_AUTHOR = "__verde_codex_background_snapshot"
private val SYNTHETIC_QUESTION_PROMPTS = setOf(
    "[Verde] A crew question is ready for your review.",
    "[Verde] The user asked you to decide.",
)

internal data class ResolvedDecisionPrompt(val title: String, val answers: List<String>)

private const val DECISION_RESOLVED_PREFIX = "[Verde decision resolved: "
private const val DECISION_RESOLVED_FOOTER = "Continue the waiting work using this decision."
private val DECISION_RESOLVED_INTROS = listOf(
    "The user answered this pending decision:",
    "The companion decided this delegated item:",
)

private fun isDecisionIdToken(token: String): Boolean =
    token.isNotEmpty() && token.none { it.isWhitespace() || it == '(' || it == ')' || it == '[' || it == ']' }

private fun stripDecisionHeaderId(inside: String): String {
    val trimmed = inside.trim()
    if (trimmed.endsWith(")")) {
        val pos = trimmed.lastIndexOf(" (")
        if (pos >= 0 && isDecisionIdToken(trimmed.substring(pos + 2, trimmed.length - 1))) {
            return trimmed.substring(0, pos).trim()
        }
    }
    return trimmed
}

private fun stripQuestionBulletPrefix(line: String): String {
    val rest = line.drop(2).trimStart()
    var cursor = 0
    while (true) {
        val open = rest.indexOf(" (", cursor)
        if (open < 0) break
        val afterOpen = open + 2
        val close = rest.indexOf("): ", afterOpen)
        if (close >= 0 && isDecisionIdToken(rest.substring(afterOpen, close))) {
            return rest.substring(close + 3).trim()
        }
        cursor = afterOpen
    }
    return rest.trim()
}

private fun cleanDecisionChoiceText(raw: String): String {
    val out = StringBuilder(raw.length)
    var i = 0
    var atSegmentStart = true
    while (i < raw.length) {
        if (atSegmentStart && raw.startsWith("Other: ", i)) {
            i += "Other: ".length
            atSegmentStart = false
            continue
        }
        if (raw[i] == ' ' && i + 1 < raw.length && raw[i + 1] == '[') {
            val close = raw.indexOf(']', i + 2)
            if (close >= 0) {
                val token = raw.substring(i + 2, close)
                val after = close + 1
                val boundary = after == raw.length || raw.startsWith(", ", after)
                if (boundary && isDecisionIdToken(token)) {
                    i = after
                    continue
                }
            }
        }
        out.append(raw[i])
        atSegmentStart = raw[i] == ' ' && i >= 1 && raw[i - 1] == ','
        i++
    }
    return out.toString().trim()
}

/** Parses `[Verde decision resolved: <title> (<id>)]` continuation wakes (new `system` or legacy `user`). */
internal fun parseDecisionResolvedPrompt(role: String, body: String): ResolvedDecisionPrompt? {
    if (role != "user" && role != "system") return null
    val trimmed = body.trim()
    if (!trimmed.startsWith(DECISION_RESOLVED_PREFIX)) return null
    val nl = trimmed.indexOf('\n')
    val header = (if (nl >= 0) trimmed.substring(0, nl) else trimmed).trimEnd('\r', ' ')
    if (header.length <= DECISION_RESOLVED_PREFIX.length || !header.endsWith("]")) return null
    val inside = header.substring(DECISION_RESOLVED_PREFIX.length, header.length - 1)
    val title = stripDecisionHeaderId(inside).ifBlank { "Decision" }
    if (nl < 0) return ResolvedDecisionPrompt(title, emptyList())
    var rest = trimmed.substring(nl + 1).trim()
    for (intro in DECISION_RESOLVED_INTROS) {
        if (rest.startsWith(intro)) {
            rest = rest.removePrefix(intro).trim()
            break
        }
    }
    if (rest.endsWith(DECISION_RESOLVED_FOOTER)) {
        rest = rest.removeSuffix(DECISION_RESOLVED_FOOTER).trim()
    }
    if (rest.isEmpty()) return ResolvedDecisionPrompt(title, emptyList())
    val lines = rest.lines().map { it.trim() }.filter { it.isNotEmpty() }
    val answers = if (lines.any { it.startsWith("- ") }) {
        lines.filter { it.startsWith("- ") }
            .map { cleanDecisionChoiceText(stripQuestionBulletPrefix(it)) }
            .filter { it.isNotEmpty() }
    } else {
        listOfNotNull(lines.joinToString(" ").takeIf { it.isNotEmpty() })
    }
    return ResolvedDecisionPrompt(title, answers)
}

/** Synthetic companion wake prompts for crew question review/delegation never render as user bubbles. */
internal fun isSyntheticQuestionPrompt(row: ChatRow): Boolean {
    val mid = row.message_id ?: row.id
    if (mid.endsWith(":user") &&
        (mid.startsWith("turn:child-event:question:review:") || mid.startsWith("turn:child-event:question:delegate:"))) {
        return true
    }
    return (row.role == "user" || row.role == "system") && row.body.trim() in SYNTHETIC_QUESTION_PROMPTS
}

private fun shellLike(body: String): Boolean {
    val t = body.trimStart()
    if (t.trimEnd().length < 8) return false
    return listOf("/usr/bin/bash", "/bin/bash", "bash -lc", "/usr/bin/env bash", "/bin/sh -lc", "/usr/bin/sh").any { t.startsWith(it) }
}

internal fun isGitCommitRow(row: ChatRow) = row.role == "system" && row.author == "git" && row.id.startsWith("git-commit-")

internal fun isDiffRow(row: ChatRow) = row.role == "system" && row.author == "Changed files" && row.body.startsWith(DIFF_MARKER)

internal fun isThinkRow(row: ChatRow) = row.role == "system" && (row.tool?.kind == "think" ||
    (row.tool == null && row.kind == "tool" && (row.author == "Think" || row.author == "Thinking")))

internal fun isCommandRow(row: ChatRow): Boolean {
    if (row.role != "system" || isGitCommitRow(row)) return false
    if (row.tool?.kind == "subagent" || row.author == "Subagent") return true
    if (row.tool != null && row.tool.kind != "think") return true
    return row.author == "Ran command" || row.author == "Command failed" || row.author == "Command denied" || shellLike(row.body)
}

internal fun isSubagentRow(row: ChatRow): Boolean {
    if (row.tool?.kind == "subagent" || row.author == "Subagent") return true
    if (row.author == "Ran command" || row.author == "Command failed") return false
    val tool = toolField(row.body, "Tool")?.trim()?.lowercase()?.removePrefix("run ")?.trim()
    if (tool != null && tool in setOf("task", "agent", "subagent", "taskexecute", "spawnagent", "spawn_agent", "invoke_subagent")) return true
    if (toolField(row.body, "Input")?.contains("\"subagent_type\"") == true) return true
    return toolField(row.body, "Output")?.contains("<task id=\"") == true
}

/** Stable ref for opening a subagent view from a transcript row (`subagent:` query). */
internal fun subagentRef(row: ChatRow): String = row.tool?.id?.takeIf { it.isNotBlank() } ?: row.id

/** Stable ref for opening a subagent view from an Agents panel entry (`subagent:` query). */
internal fun subagentRef(agent: ChatSubagent): String = agent.tool_call_id?.takeIf { it.isNotBlank() } ?: agent.row_id

/** Human-readable title for a subagent card in the transcript. */
internal fun subagentDisplayTitle(row: ChatRow): String {
    val summary = row.tool?.summary?.trim()?.takeIf { it.isNotEmpty() }
    if (summary != null) return summary
    val title = row.tool?.title?.trim()?.takeIf { it.isNotEmpty() }
    if (title != null && title.lowercase().removePrefix("run ").trim() !in setOf("task", "agent", "subagent", "taskexecute", "spawnagent", "spawn_agent", "invoke_subagent")) {
        return title
    }
    return "Subagent"
}

/** The `Label:\n...` section of a tool body, up to the next blank line. */
internal fun toolField(body: String, label: String): String? {
    val prefix = "$label:\n"
    val start = if (body.startsWith(prefix)) prefix.length else body.indexOf("\n\n$prefix").let { if (it < 0) return null else it + 2 + prefix.length }
    val rest = body.substring(start)
    val end = rest.indexOf("\n\n")
    return (if (end >= 0) rest.substring(0, end) else rest).trim().ifEmpty { null }
}

internal fun commandFailed(row: ChatRow) = row.tool?.status == "failed" || row.author == "Command failed" || row.body.startsWith("Command failed")
/** Somebody said no when asked, so it didn't run. */
internal fun commandDenied(row: ChatRow) = row.tool?.status == "denied"
internal fun commandRunning(row: ChatRow) = row.tool?.status == "in_progress" || row.tool?.status == "pending"

/** Whitespace-collapsed one-line preview of the leading slice of a (possibly huge) tool body. */
internal fun commandPreview(body: String, max: Int = 400): String =
    body.take(max).replace(Regex("\\s+"), " ").trim()

/** First [max] lines without splitting a multi-megabyte body into lines. */
internal fun leadingLines(body: String, max: Int): Pair<String, Boolean> {
    val text = body.trim()
    if (text.isEmpty() || max <= 0) return "" to false
    var from = 0
    repeat(max) {
        val nl = text.indexOf('\n', from)
        if (nl < 0) return text to false
        from = nl + 1
    }
    return text.substring(0, from - 1) to (from < text.length)
}

internal fun countLines(body: String): Int {
    val text = body.trim()
    return if (text.isEmpty()) 0 else 1 + text.count { it == '\n' }
}

/** Host paths stay abstract on the phone; only the file name is shown. */
internal fun basename(path: String) = path.trimEnd('/').substringAfterLast('/').ifEmpty { path }

internal data class ToolCounts(val count: Int, val completed: Int, val failed: Int, val running: Int, val denied: Int = 0)

internal fun toolCounts(rows: List<ChatRow>): ToolCounts {
    var failed = 0; var running = 0; var denied = 0
    for (row in rows) if (commandFailed(row)) failed++ else if (commandRunning(row)) running++ else if (commandDenied(row)) denied++
    return ToolCounts(rows.size, rows.size - failed - running - denied, failed, running, denied)
}

internal fun toolGroupSummary(rows: List<ChatRow>, subagent: Boolean, elapsed: String?): String {
    val c = toolCounts(rows)
    val noun = if (subagent) (if (c.count == 1) "subagent" else "subagents") else (if (c.count == 1) "tool call" else "tool calls")
    return buildList {
        add("${c.count} $noun")
        if (c.failed > 0) add("${c.failed} failed")
        if (c.denied > 0) add("${c.denied} denied")
        if (c.running > 0) add("${c.running} running")
        if (c.running > 0 && elapsed != null) add(elapsed)
    }.joinToString(" · ")
}

/** Pure projection from the core's thread view to renderable items (oldest first). */
internal fun transcriptItems(view: ChatThreadView): List<TranscriptItem> {
    if (view.rows.any { it.crew_exchange != null }) return foldCrewExchanges(view)
    val out = ArrayList<TranscriptItem>(view.rows.size + 2)
    val lastUsage = if (view.usage != null) view.rows.indexOfLast { it.role == "system" && it.author == "Usage" } else -1
    var run = ArrayList<ChatRow>()
    var runSubagent = false
    fun flush() {
        when {
            run.isEmpty() -> Unit
            runSubagent -> out.add(TranscriptItem.ToolGroup(run, true))
            run.size >= 2 -> out.add(TranscriptItem.ToolGroup(run, false))
            else -> out.add(TranscriptItem.Tool(run.single()))
        }
        run = ArrayList(); runSubagent = false
    }
    var tasks = ArrayList<ChatRow>()
    fun flushTasks() {
        if (tasks.isEmpty()) return
        out.addAll(backgroundItems(tasks))
        tasks = ArrayList()
    }
    view.rows.forEachIndexed { index, row ->
        if (row.author == HIDDEN_AUTHOR) return@forEachIndexed
        // Before every rule that reads text or IDs: the host marked this row, whatever it says.
        delegationEvent(row)?.let {
            flush()
            flushTasks()
            out.add(TranscriptItem.Delegation(row, it))
            return@forEachIndexed
        }
        if (isSyntheticQuestionPrompt(row)) {
            flush()
            return@forEachIndexed
        }
        if (isBackgroundRow(row)) {
            flush()
            tasks.add(row)
            return@forEachIndexed
        }
        flushTasks()
        childNotifications(row.role, row.body)?.let {
            flush()
            // A child blocker is for the orchestrator. Only its explicit human question is shown.
            val visible = it.filterNot { notice -> notice.status == ChildStatus.Blocked }
            if (visible.isNotEmpty()) out.add(TranscriptItem.ChildNotice(row, visible))
            return@forEachIndexed
        }
        parseDecisionResolvedPrompt(row.role, row.body)?.let {
            flush()
            out.add(TranscriptItem.DecisionResolved(row, it))
            return@forEachIndexed
        }
        if (row.role == "assistant") {
            val streaming = row.delivery == "streaming"
            val cleaned = stripAssistantQuietMarker(row.body, streaming = streaming)
            if (cleaned.isEmpty() && row.body.trim().isNotEmpty()) {
                flush()
                return@forEachIndexed
            }
            if (cleaned != row.body) {
                flush()
                out.add(TranscriptItem.Message(row.copy(body = cleaned)))
                return@forEachIndexed
            }
        }
        if (isCommandRow(row) && !isDiffRow(row)) {
            val subagent = isSubagentRow(row)
            if (run.isNotEmpty() && subagent != runSubagent) flush()
            runSubagent = subagent
            run.add(row)
            return@forEachIndexed
        }
        flush()
        out.add(when {
            isDiffRow(row) -> TranscriptItem.Diff(row)
            isThinkRow(row) -> TranscriptItem.Think(row)
            index == lastUsage -> TranscriptItem.Usage(row, view.usage!!)
            // Provenance comes only from the core's sender, never from the body's markup.
            isRoutineRow(row) -> TranscriptItem.Routine(row)
            // R6: a steer stored as "system" is still a message (from an agent), not a notice.
            row.role == "system" && parentSteerBody(row.role, row.body) == null -> TranscriptItem.Notice(row)
            else -> TranscriptItem.Message(row)
        })
    }
    flush()
    flushTasks()
    groupVoice(settleDelegations(out)).let { out.clear(); out.addAll(it) }
    view.approval?.let { out.add(TranscriptItem.Approval(it)) }
    view.turn?.takeIf { activeTurn(it.status) }?.let { out.add(TranscriptItem.Working(it, it.status == "waiting_approval" || view.approval != null)) }
    return out
}

/** The host's mark on a "let my companion decide" row. Text that only looks like one stays a message. */
internal fun delegationEvent(row: ChatRow): ChatSystemEvent? = row.system_event?.takeIf { it.kind == "delegation" }

/** "Delegated to Moss · Shovel size"; [state] is where the decision stands now. */
internal fun delegationLabel(event: ChatSystemEvent, state: String = event.state): String {
    val name = event.companion_name.trim().ifEmpty { null }
    val line = when (state) {
        "delegated" -> "Delegated to ${name ?: "your companion"}"
        "decided" -> "${name ?: "Your companion"} decided"
        "returned" -> "${name ?: "Your companion"} needs your answer"
        else -> "Delegation closed"
    }
    return listOfNotNull(line, event.topic?.replace('\n', ' ')?.trim()?.takeIf { it.isNotEmpty() }).joinToString(" · ")
}

/**
 * One row per decision: a delegation row goes when its settled card shows in the transcript
 * ([anchored]), and only the newest of several rows about the same decision stays. What the cards
 * say wins over a row that was read earlier.
 */
internal fun settleDelegations(items: List<TranscriptItem>, cards: List<ChatQuestionCard> = emptyList(), anchored: Set<String> = emptySet()): List<TranscriptItem> {
    if (items.none { it is TranscriptItem.Delegation }) return items
    val newest = items.withIndex().filter { (_, item) -> item is TranscriptItem.Delegation && item.event.decision_id.isNotBlank() }
        .associate { (index, item) -> (item as TranscriptItem.Delegation).event.decision_id to index }
    val byId = cards.associateBy { it.id }
    return items.mapIndexedNotNull { index, item ->
        if (item !is TranscriptItem.Delegation) return@mapIndexedNotNull item
        val id = item.event.decision_id
        if (id.isBlank()) return@mapIndexedNotNull item
        if (id in anchored || newest[id] != index) return@mapIndexedNotNull null
        val card = byId[id] ?: return@mapIndexedNotNull item
        val state = when {
            card.status == "open" -> "returned"
            card.status == "resolved" && card.decided_by != null -> if (card.decidedByCompanion) "decided" else "closed"
            else -> item.event.state
        }
        if (state == item.event.state) item else item.copy(event = item.event.copy(state = state))
    }
}

/** A scheduled routine run's prompt row, as marked by the daemon (the core already stripped the envelope). */
internal fun isRoutineRow(row: ChatRow) = row.sender?.kind == "routine"

/** "Routine · Morning check", or just "Routine" once the schedule was deleted. */
internal fun routineLabel(row: ChatRow): String =
    row.sender?.name?.trim()?.takeIf { it.isNotEmpty() }?.let { "Routine \u00b7 $it" } ?: "Routine"

/** A C10 background command row (the core strips its task ID / log / PID / stop lines). */
internal fun isBackgroundRow(row: ChatRow) = row.kind == "background_task" && row.background != null

internal fun backgroundRunning(row: ChatRow) = row.background?.status == "running"

/** Consecutive background rows: a running task stands alone; finished ones next to each other share one list. */
internal fun backgroundItems(rows: List<ChatRow>): List<TranscriptItem.Background> {
    val out = ArrayList<TranscriptItem.Background>()
    var done = ArrayList<ChatRow>()
    fun flush() { if (done.isNotEmpty()) { out.add(TranscriptItem.Background(done)); done = ArrayList() } }
    for (row in rows) {
        if (backgroundRunning(row)) { flush(); out.add(TranscriptItem.Background(listOf(row))) } else done.add(row)
    }
    flush()
    return out
}

/** A user or companion line saved by a live voice session ("Live" hand-off notes stay notices). */
internal fun isVoiceSpeech(row: ChatRow) = (row.role == "user" || row.role == "assistant") && isVoiceAuthor(row.author)

/** "Moss (voice)" → "Moss". */
internal fun voiceSpeaker(author: String) = author.removeSuffix(" (voice)").trim().ifEmpty { "Companion" }

/**
 * Merges runs of consecutive voice messages from the same speaker into [TranscriptItem.Voice]
 * blocks. User runs are joined by [mergeSpeech], which also folds already-saved fragments and
 * superseding snapshots; companion runs are joined as paragraphs. Everything else is untouched.
 */
internal fun groupVoice(items: List<TranscriptItem>): List<TranscriptItem> {
    val out = ArrayList<TranscriptItem>(items.size)
    var run = ArrayList<ChatRow>()
    fun flush() {
        if (run.isEmpty()) return
        val user = run.first().role == "user"
        val body = if (user) mergeSpeech(run.map { it.body }) else run.map { it.body.trim() }.filter { it.isNotEmpty() }.joinToString("\n\n")
        out.add(TranscriptItem.Voice(run, user, if (user) "You" else voiceSpeaker(run.first().author), body))
        run = ArrayList()
    }
    for (item in items) {
        val row = (item as? TranscriptItem.Message)?.row
        if (row == null || !isVoiceSpeech(row)) { flush(); out.add(item); continue }
        val first = run.firstOrNull()
        if (first != null && (first.role != row.role || first.author != row.author)) flush()
        run.add(row)
    }
    flush()
    return out
}

internal fun workingLabel(item: TranscriptItem.Working, elapsed: String?): String {
    val verb = when {
        item.turn.stop_pending -> "Stopping"
        item.waitingApproval -> "Waiting for approval"
        else -> "Working"
    }
    return if (elapsed != null) "$verb · $elapsed" else verb
}
