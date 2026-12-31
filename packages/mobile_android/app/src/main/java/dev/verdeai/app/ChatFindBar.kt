package dev.verdeai.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.key.*
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.dp
import dev.verdeai.core.ChatFind
import dev.verdeai.core.ChatFindMatch
import dev.verdeai.core.ChatRow

internal enum class FindKey { Open, Close, Older, Newer }

internal fun findKey(key: Key, ctrl: Boolean, shift: Boolean, active: Boolean, field: Boolean, meta: Boolean = false): FindKey? = when {
    (ctrl || meta) && key == Key.F -> FindKey.Open
    active && key == Key.Escape -> FindKey.Close
    active && !ctrl && !meta && key == Key.F3 -> if (shift) FindKey.Newer else FindKey.Older
    active && field && !ctrl && !meta && (key == Key.Enter || key == Key.NumPadEnter) -> if (shift) FindKey.Newer else FindKey.Older
    else -> null
}

internal fun Modifier.chatFindKeys(active: Boolean, open: () -> Unit, close: () -> Unit, enabled: Boolean = true, step: ((String) -> Unit)? = null) =
    onPreviewKeyEvent { event ->
        if (!enabled || event.type != KeyEventType.KeyDown) false
        else when (findKey(event.key, event.isCtrlPressed, event.isShiftPressed, active, field = false, meta = event.isMetaPressed)) {
            FindKey.Open -> { open(); true }
            FindKey.Close -> { close(); true }
            FindKey.Older -> if (step != null) { step("older"); true } else false
            FindKey.Newer -> if (step != null) { step("newer"); true } else false
            else -> false
        }
    }

@Composable
internal fun ChatFindButton(open: () -> Unit, enabled: Boolean = true) {
    IconButton(onClick = open, enabled = enabled, modifier = Modifier.size(48.dp)) {
        Icon(Icons.Filled.Search, contentDescription = "Find in chat")
    }
}

@Composable
internal fun ChatFindBar(
    find: ChatFind,
    focus: Int,
    onQuery: (String, Boolean, Boolean) -> Unit,
    onStep: (String) -> Unit,
    onClose: () -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val requester = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    var text by remember { mutableStateOf(TextFieldValue(find.query)) }
    var options by remember { mutableStateOf(false) }
    var matchCase by remember { mutableStateOf(find.case_sensitive) }
    var includeTools by remember { mutableStateOf(find.include_tools) }
    val count = if (find.loading && find.total_occurrences == 0L) "…"
        else "${find.active_occurrence_index} / ${find.total_occurrences}${if (find.capped) "+" else ""}"
    val close = { keyboard?.hide(); onClose() }
    BackHandler(onBack = close)
    LaunchedEffect(focus) {
        requester.requestFocus()
        text = text.copy(selection = TextRange(0, text.text.length))
    }
    Column(Modifier.fillMaxWidth().background(colors.surfaceContainerLow)) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            BasicTextField(
                value = text,
                onValueChange = { next ->
                    if (next.text.toByteArray().size <= 256 && '\n' !in next.text && '\r' !in next.text) {
                        val changed = text.text != next.text
                        text = next
                        if (changed) onQuery(next.text, matchCase, includeTools)
                    }
                },
                modifier = Modifier.weight(1f).heightIn(min = 48.dp).focusRequester(requester)
                    .semantics { contentDescription = "Search in chat" }
                    .onPreviewKeyEvent { event ->
                        if (event.type != KeyEventType.KeyDown) false
                        else when (findKey(event.key, event.isCtrlPressed, event.isShiftPressed, active = true, field = true, meta = event.isMetaPressed)) {
                            FindKey.Older -> { onStep("older"); true }
                            FindKey.Newer -> { onStep("newer"); true }
                            else -> false
                        }
                    },
                textStyle = TextStyle(color = colors.onSurface),
                cursorBrush = SolidColor(colors.primary),
                singleLine = true,
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
                keyboardActions = KeyboardActions(onSearch = { onStep("older") }),
                decorationBox = { inner ->
                    Box(Modifier.fillMaxWidth().padding(horizontal = 6.dp), contentAlignment = Alignment.CenterStart) {
                        if (text.text.isEmpty()) Text("Find…", color = colors.onSurfaceVariant)
                        inner()
                    }
                },
            )
            Text(count, style = MaterialTheme.typography.labelSmall, modifier = Modifier.semantics {
                if (!find.loading) liveRegion = LiveRegionMode.Polite
            })
            Box {
                IconButton(onClick = { options = true }, modifier = Modifier.size(48.dp).semantics { contentDescription = "Search options" }) {
                    Text("Aa", color = if (matchCase || includeTools) colors.primary else colors.onSurfaceVariant)
                }
                DropdownMenu(expanded = options, onDismissRequest = { options = false }) {
                    DropdownMenuItem(text = { Text("Match case") }, trailingIcon = { Checkbox(matchCase, onCheckedChange = null) },
                        modifier = Modifier.semantics { selected = matchCase }, onClick = {
                            matchCase = !matchCase
                            onQuery(text.text, matchCase, includeTools)
                        })
                    DropdownMenuItem(text = { Text("Include tool details") }, trailingIcon = { Checkbox(includeTools, onCheckedChange = null) },
                        modifier = Modifier.semantics { selected = includeTools }, onClick = {
                            includeTools = !includeTools
                            onQuery(text.text, matchCase, includeTools)
                        })
                }
            }
            FindControl("↑", "Older match", find.total_occurrences > 0) { onStep("older") }
            FindControl("↓", "Newer match", find.total_occurrences > 0) { onStep("newer") }
            FindControl("×", "Close search", true, close)
        }
        if (find.loaded_only && find.query.isNotEmpty() && !find.loading) {
            Text("Searching loaded messages only", Modifier.padding(start = 10.dp, bottom = 4.dp),
                style = MaterialTheme.typography.labelSmall, color = colors.onSurfaceVariant)
        }
    }
}

@Composable
private fun FindControl(symbol: String, label: String, enabled: Boolean, action: () -> Unit) {
    IconButton(onClick = action, enabled = enabled, modifier = Modifier.size(48.dp).semantics { contentDescription = label }) {
        Text(symbol, Modifier.clearAndSetSemantics { })
    }
}

@Composable
internal fun CoreChatFindBar(model: TranscriptModel, find: ChatFind?, focus: Int) {
    val covered = LocalAppLocked.current
    ClearChatFindOnLock(find?.active == true, model::closeFind)
    DisposableEffect(model) { onDispose { model.closeFind() } }
    if (!covered && find?.active == true) ChatFindBar(find, focus, model::queryFind, model::stepFind, model::closeFind)
}

internal data class FindHighlight(val query: String, val caseSensitive: Boolean, val activeMatch: Int, val preceding: Int = 0) {
    val scanLimit get() = maxOf(64, activeMatch)
    fun after(text: String) = copy(preceding = preceding + findRanges(text, query, caseSensitive, scanLimit - preceding).size)
    fun containsActive(text: String): Boolean = activeMatch > preceding && activeMatch <= after(text).preceding
}

internal fun ChatFind?.highlightFor(row: ChatRow): FindHighlight? {
    return findHighlight(row.id)
}

internal fun ChatFind?.findHighlight(id: String): FindHighlight? {
    val view = this ?: return null
    if (view.query.isEmpty() || view.matches.none { it.message_id == id }) return null
    return FindHighlight(view.query, view.case_sensitive, if (id == view.active_message_id) view.active_match_in_message.toInt() else 0)
}

internal val LocalFindHighlight = compositionLocalOf<FindHighlight?> { null }
internal val LocalTranscriptFind = compositionLocalOf<ChatFind?> { null }

internal fun findRanges(text: String, query: String, caseSensitive: Boolean, limit: Int): List<IntRange> {
    if (query.isEmpty() || limit <= 0) return emptyList()
    fun Char.fold() = if (this in 'A'..'Z') lowercaseChar() else this
    fun String.asciiFold() = buildString(length) { this@asciiFold.forEach { append(it.fold()) } }
    val source = if (caseSensitive) text else text.asciiFold()
    val needle = if (caseSensitive) query else query.asciiFold()
    val ranges = ArrayList<IntRange>()
    var from = 0
    while (ranges.size < limit) {
        val at = source.indexOf(needle, from)
        if (at < 0) break
        from = at + needle.length
        ranges.add(at until from)
    }
    return ranges
}

internal class FindHighlighter(private val spec: FindHighlight?) {
    private var count = spec?.preceding ?: 0
    fun apply(text: AnnotatedString): AnnotatedString {
        val find = spec ?: return text
        val ranges = findRanges(text.text, find.query, find.caseSensitive, find.scanLimit - count)
        val passiveLimit = if (find.activeMatch > 64) 63 else 64
        if (ranges.isEmpty()) return text
        val builder = AnnotatedString.Builder(text)
        for (range in ranges) {
            count++
            if (count > passiveLimit && count != find.activeMatch) continue
            builder.addStyle(
                if (count == find.activeMatch) SpanStyle(background = Color(0xFFFFC15C), color = Color(0xFF231808))
                else SpanStyle(background = Color(0x45FFC15C)),
                range.first, range.last + 1,
            )
        }
        return builder.toAnnotatedString()
    }
}

@Composable
internal fun findText(text: String): AnnotatedString {
    val spec = LocalFindHighlight.current
    return remember(text, spec) { FindHighlighter(spec).apply(AnnotatedString(text)) }
}

/** Provider subagents expose a projected transcript rather than a separate daemon thread. */
internal class LocalChatFind {
    var active by mutableStateOf(false)
        private set
    private var query by mutableStateOf("")
    private var caseSensitive by mutableStateOf(false)
    private var includeTools by mutableStateOf(false)
    private var selection by mutableStateOf<Pair<String, Int>?>(null)

    fun open() { active = true }
    fun close() { active = false; update("", false, false) }
    fun update(text: String, matchCase: Boolean, tools: Boolean) {
        query = text.trim(' ', '\t', '\r', '\n')
        caseSensitive = matchCase
        includeTools = tools
        selection = null
    }
    fun step(direction: String, rows: List<ChatRow>) {
        val view = view(rows) ?: return
        val total = view.total_occurrences.toInt()
        if (total == 0) return
        var next = Math.floorMod(view.active_occurrence_index.toInt() - 1 + if (direction == "older") -1 else 1, total) + 1
        for (hit in view.matches) {
            if (next <= hit.match_count) { selection = hit.message_id to next; return }
            next -= hit.match_count.toInt()
        }
    }
    fun view(rows: List<ChatRow>): ChatFind? {
        if (!active) return null
        val hits = rows.mapNotNull { row ->
            val body = localSearchBody(row, includeTools) ?: return@mapNotNull null
            val count = findRanges(body, query, caseSensitive, 256).size.toLong()
            if (count == 0L) null else ChatFindMatch(row.id, count)
        }
        val hit = hits.firstOrNull { it.message_id == selection?.first } ?: hits.lastOrNull()
        val occurrence = if (hit == null) 0L else if (hit.message_id == selection?.first)
            minOf(selection?.second?.toLong() ?: hit.match_count, hit.match_count) else hit.match_count
        return ChatFind(true, query, caseSensitive, includeTools, false, true, false, hits.sumOf { it.match_count },
            hits.takeWhile { it != hit }.sumOf { it.match_count } + occurrence, hit?.message_id, occurrence, hits)
    }
}

private fun localSearchBody(row: ChatRow, tools: Boolean): String? {
    if (row.author.startsWith("__verde_")) return null
    // Verde's own line about a delegated decision, not something anyone said.
    if (delegationEvent(row) != null) return null
    if (row.role == "assistant" && isSuppressedQuietAssistant(row.body, row.delivery == "streaming")) return null
    if (row.role == "system" && row.author in listOf(
            "Background command", "Backgrounded command", "Background task completed", "Background task failed", "Background task stopped",
        )) return null
    if (row.id.endsWith(":user") && (row.id.startsWith("turn:child-event:question:review:") ||
            row.id.startsWith("turn:child-event:question:delegate:"))) return null
    if (row.role != "assistant" && row.role != "user" && !(tools && row.role == "system")) return null
    if (row.role != "assistant" && row.body.trim() in listOf(
            "[Verde] A crew question is ready for your review.", "[Verde] The user asked you to decide.",
        )) return null
    val rawBody = if (row.role == "assistant") stripTrailingQuietMarkers(row.body) else row.body
    if (rawBody.startsWith("VERDE_DIFF_V2\n")) {
        return extractDiffV2Text(rawBody.removePrefix("VERDE_DIFF_V2\n"))
    }
    if (rawBody.startsWith("EDITORTS_DIFF_V1\n")) {
        return extractDiffV1Text(rawBody.removePrefix("EDITORTS_DIFF_V1\n"))
    }
    val decision = rawBody.trim()
    if (decision.startsWith("[Verde decision resolved: ")) {
        return decision.substringAfter('\n', "").trim()
            .removePrefix("The user answered this pending decision:")
            .removePrefix("The companion decided this delegated item:")
            .removeSuffix("Continue the waiting work using this decision.").trim()
    }
    return rawBody.substringBefore("\nTranscript:\n")
}

private val TRAILING_QUIET_MARKERS = setOf("<no_reply/>", "<no_reply />", "[no_reply]", "<silent/>", "<silent />")

private fun stripTrailingQuietMarkers(body: String): String {
    val lines = body.split('\n')
    var end = lines.size
    while (end > 0) {
        val trimmed = lines[end - 1].trim()
        if (trimmed.isEmpty() || trimmed.lowercase() in TRAILING_QUIET_MARKERS) {
            end--
            continue
        }
        break
    }
    return lines.subList(0, end).joinToString("\n")
}

private fun extractDiffV2Text(rest: String): String {
    val bytes = rest.toByteArray(Charsets.UTF_8)
    val out = StringBuilder()
    var offset = 0
    while (offset < bytes.size) {
        var nl = offset
        while (nl < bytes.size && bytes[nl] != '\n'.code.toByte()) nl++
        if (nl >= bytes.size) break
        val header = bytes.copyOfRange(offset, nl).toString(Charsets.UTF_8)
        offset = nl + 1
        if (!header.startsWith("FILE\t")) break
        val cols = header.removePrefix("FILE\t").split('\t')
        if (cols.size != 4) break
        val pathLen = cols[0].toIntOrNull()?.takeIf { it >= 0 } ?: break
        val patchLen = cols[3].toIntOrNull()?.takeIf { it >= 0 } ?: break
        if (pathLen > bytes.size - offset || patchLen > bytes.size - offset - pathLen) break
        if (out.isNotEmpty()) out.append('\n')
        out.append(bytes.copyOfRange(offset, offset + pathLen).toString(Charsets.UTF_8))
        offset += pathLen
        if (patchLen > 0) {
            out.append('\n')
            out.append(bytes.copyOfRange(offset, offset + patchLen).toString(Charsets.UTF_8))
            offset += patchLen
        }
    }
    return out.toString()
}

private fun extractDiffV1Text(rest: String): String {
    val bytes = rest.toByteArray(Charsets.UTF_8)
    val out = StringBuilder()
    var offset = 0
    while (offset < bytes.size) {
        var nl = offset
        while (nl < bytes.size && bytes[nl] != '\n'.code.toByte()) nl++
        if (nl >= bytes.size) break
        val header = bytes.copyOfRange(offset, nl).toString(Charsets.UTF_8)
        offset = nl + 1
        if (!header.startsWith("FILE\t")) continue
        val cols = header.removePrefix("FILE\t").split('\t')
        val path = cols.getOrNull(0).orEmpty()
        val patchLen = cols.getOrNull(3)?.toIntOrNull()?.takeIf { it >= 0 } ?: break
        if (patchLen > bytes.size - offset) break
        if (out.isNotEmpty()) out.append('\n')
        out.append(path)
        if (patchLen > 0) {
            out.append('\n')
            out.append(bytes.copyOfRange(offset, offset + patchLen).toString(Charsets.UTF_8))
            offset += patchLen
        }
        if (offset < bytes.size && bytes[offset] == '\n'.code.toByte()) offset++
    }
    return out.toString()
}

@Composable
internal fun ClearChatFindOnLock(active: Boolean, close: () -> Unit) {
    val covered = LocalAppLocked.current
    val keyboard = LocalSoftwareKeyboardController.current
    LaunchedEffect(covered, active) {
        if (covered && active) {
            keyboard?.hide()
            close()
        }
    }
}

@Composable
internal fun TranscriptLatestStrip(detached: Boolean, jump: () -> Unit) {
    val label = if (detached) "Viewing earlier messages · Jump to latest" else "Latest"
    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).background(VerdeColors.AccentWash)
        .clickable(role = Role.Button, onClick = jump)
        .testTag(LATEST_STRIP).nameOnly(if (detached) label else JUMP_TO_BOTTOM),
        horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
        Icon(Icons.Filled.KeyboardArrowDown, contentDescription = null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(20.dp))
        Spacer(Modifier.width(4.dp))
        Text(label,
            style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
    }
}
