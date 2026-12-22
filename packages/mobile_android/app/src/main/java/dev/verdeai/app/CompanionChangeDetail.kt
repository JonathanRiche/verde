package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.key.*
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import dev.verdeai.core.ChatRow
import dev.verdeai.core.CoreJson
import dev.verdeai.core.CompanionChange
import dev.verdeai.core.CompanionChangeView
import java.text.DateFormat
import java.util.Date

/*
 * R10 change-chip detail: tapping a self-change chip ("Updated personality", "Remembered …",
 * "📌 Rule saved …") opens a dismissible sheet with that event's exact change, recorded by the
 * daemon when the tool ran: added lines in green with "+", removed in red with "−", or field
 * before → after. The sheet floats over the transcript, so its scroll position never moves.
 * Chips from before change history get the honest "Details weren't recorded" text, plus the tool
 * call's own input labelled "Requested change".
 */

internal const val CHANGE_SHEET = "change-detail-sheet"
internal const val LEGACY_CHANGE_TEXT = "Details weren't recorded for this change (it happened before Verde kept change history)."

/** What a tapped chip needs to load its change: the result's `change_id`, else its tool call. */
internal data class ChangeRef(
    val companionId: String,
    val changeId: String?,
    val toolCallId: String?,
    val workspaceId: String,
    val threadId: String,
    /** The chip's own text, the sheet's title. */
    val title: String,
    val atMs: Long?,
    /** The call's input (e.g. the `append` text), shown for legacy chips only. */
    val requested: String?,
) {
    /** The core's cache key (`companion_change:<key>`). */
    val key: String get() = changeId?.takeIf { it.isNotEmpty() } ?: toolCallId?.takeIf { it.isNotEmpty() }?.let { "tool:$it" } ?: ""
}

private val CHANGE_ID = Regex("\"change_id\"\\s*:\\s*\"(chg_[0-9a-f]{16})\"")

/** The daemon's `change_id` in a tool result (also inside MCP text content, where quotes are escaped). */
internal fun changeIdIn(output: String?): String? {
    val text = output ?: return null
    return CHANGE_ID.find(text)?.groupValues?.get(1) ?: CHANGE_ID.find(text.replace("\\\"", "\""))?.groupValues?.get(1)
}

/** The requested text from a self tool's input: `append`, `body`, `text`, or the changed fields. */
internal fun requestedChange(row: ChatRow): String? {
    val input = try { CoreJson.parseToJsonElement(row.tool?.input.orEmpty()) as? kotlinx.serialization.json.JsonObject } catch (_: Exception) { null } ?: return null
    fun str(key: String) = (input[key] as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content?.trim()?.takeIf { it.isNotEmpty() }
    str("append")?.let { return it }
    str("body")?.let { return it }
    str("text")?.let { return it }
    val parts = listOf("name", "look", "shape", "color", "orders", "level", "scope").mapNotNull { k -> str(k)?.let { "$k: $it" } }
    return parts.joinToString("\n").ifEmpty { null }
}

/** A chip's [ChangeRef] from its tool row on the companion's thread. */
internal fun changeRefFor(row: ChatRow, companionId: String, workspaceId: String, threadId: String, title: String): ChangeRef =
    ChangeRef(companionId, changeIdIn(row.tool?.output), row.tool?.id?.takeIf { it.isNotEmpty() }, workspaceId, threadId, title,
        row.created_at_ms, requestedChange(row))

/** One rendered line of the detail: [sign] is "+", "−", " " or "…". */
internal data class ChangeLine(val sign: String, val text: String, val kind: String)

internal fun changeLines(change: CompanionChange): List<ChangeLine> {
    if (change.hunks.isNotEmpty()) return change.hunks.map { h ->
        when {
            h.gap -> ChangeLine("…", "", "gap")
            h.kind == "add" -> ChangeLine("+", h.text, "add")
            h.kind == "remove" -> ChangeLine("−", h.text, "remove")
            else -> ChangeLine(" ", h.text, "context")
        }
    }
    // Fields: a replace is a remove + add pair.
    return change.fields.flatMap { f ->
        listOfNotNull(f.before?.let { ChangeLine("−", "${f.name}: $it", "remove") }, f.after?.let { ChangeLine("+", "${f.name}: $it", "add") })
    }
}

/** Plain text of the detail for Copy: "+ line" / "− line". */
internal fun changeCopyText(change: CompanionChange): String =
    changeLines(change).joinToString("\n") { if (it.kind == "gap") "…" else "${it.sign} ${it.text}" }

/** The sheet's explanation for a state without detail; null when there is detail to show. */
internal fun changeStateText(view: CompanionChangeView?): String? = when (view?.state) {
    null, "loading" -> "Loading…"
    "legacy" -> LEGACY_CHANGE_TEXT
    "unavailable" -> when (view.reason) {
        "redacted" -> "This change involved something that was forgotten, so its details are no longer shown."
        "expired" -> "This change is too old; its details are no longer kept."
        else -> "This change's details are no longer available."
    }
    "error" -> "Couldn't load what changed. Try again."
    else -> if (view.change == null) "This change's details are no longer available." else null
}

/** The change detail sheet: Back, Escape, Close or tapping outside dismiss it. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChangeDetailSheet(ref: ChangeRef, view: CompanionChangeView?, onDismiss: () -> Unit, onRetry: () -> Unit, extra: (@Composable () -> Unit)? = null) {
    ModalBottomSheet(dragHandle = { TopModalDragHandle() }, onDismissRequest = onDismiss, containerColor = VerdeColors.Panel,
        modifier = Modifier.testTag(CHANGE_SHEET)) {
        LiveOverModal()
        ChangeDetailBody(ref, view, onDismiss, onRetry, extra)
    }
}

@Composable
internal fun ChangeDetailBody(ref: ChangeRef, view: CompanionChangeView?, onDismiss: () -> Unit, onRetry: () -> Unit, extra: (@Composable () -> Unit)? = null) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val focus = remember { FocusRequester() }
    var menu by remember { mutableStateOf(false) }
    val change = view?.change?.takeIf { view.state == "ready" || view.state == "error" }
    val lines = remember(change) { change?.let(::changeLines).orEmpty() }
    LaunchedEffect(Unit) { try { focus.requestFocus() } catch (_: IllegalStateException) { } }
    Column(Modifier.fillMaxWidth().testTag("change-detail")
        .onPreviewKeyEvent { e -> if (e.type == KeyEventType.KeyDown && e.key == Key.Escape) { onDismiss(); true } else false }
        .verticalScroll(rememberScrollState()).padding(horizontal = 16.dp).padding(bottom = 24.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(ref.title, style = MaterialTheme.typography.titleMedium, modifier = Modifier.semantics { heading() })
                val at = change?.created_at_ms?.takeIf { it > 0 } ?: ref.atMs
                val sub = listOfNotNull(change?.summary?.takeIf { it.isNotEmpty() }, at?.let { DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date(it)) })
                if (sub.isNotEmpty()) Text(sub.joinToString(" · "), style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
            }
            NamedButton("Close", onClick = onDismiss, modifier = Modifier.focusRequester(focus).testTag("change-close"))
        }
        if (change?.pending == true) Text("Waiting for your approval", style = MaterialTheme.typography.labelMedium, color = VerdeColors.Warning)
        changeStateText(view)?.let { note ->
            Text(note, Modifier.testTag("change-state").focusable(), color = VerdeColors.Muted, style = MaterialTheme.typography.bodyMedium)
            if (view?.state == "loading" || view == null) LinearProgressIndicator(Modifier.fillMaxWidth())
            if (view?.state == "error") NamedButton("Retry", onClick = onRetry, modifier = Modifier.testTag("change-retry"))
        }
        if (view?.state == "legacy" && !ref.requested.isNullOrBlank()) {
            Text("Requested change", style = MaterialTheme.typography.labelLarge, modifier = Modifier.semantics { heading() })
            Box(Modifier.fillMaxWidth().background(VerdeColors.PanelAlt, RoundedCornerShape(8.dp)).padding(10.dp)
                .longPressMenu("Copy requested change") { clipboard.setText(AnnotatedString(ref.requested)) }) {
                SelectionContainer { Text(ref.requested, Modifier.testTag("change-requested"), style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace) }
            }
        }
        if (lines.isNotEmpty()) {
            Box {
                Column(Modifier.fillMaxWidth().background(VerdeColors.Assistant, RoundedCornerShape(8.dp)).padding(vertical = 6.dp)
                    .longPressMenu("Copy change") { menu = true }.testTag("change-lines")) {
                    SelectionContainer {
                        Column {
                            lines.forEach { line -> ChangeLineRow(line) }
                        }
                    }
                }
                DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                    DropdownMenuItem(text = { Text("Copy") }, onClick = { menu = false; change?.let { clipboard.setText(AnnotatedString(changeCopyText(it))) } })
                }
            }
            if (change?.truncated == true) Text("Showing the first part of this change.", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
        }
        extra?.invoke()
    }
}

@Composable
private fun ChangeLineRow(line: ChangeLine) {
    val (color, wash) = when (line.kind) {
        "add" -> VerdeColors.DiffAdd to VerdeColors.DiffAdd.copy(alpha = .12f)
        "remove" -> VerdeColors.Danger to VerdeColors.Danger.copy(alpha = .12f)
        else -> VerdeColors.Muted to androidx.compose.ui.graphics.Color.Transparent
    }
    val spoken = when (line.kind) { "add" -> "Added: "; "remove" -> "Removed: "; "gap" -> "Unchanged lines skipped"; else -> "Unchanged: " }
    Row(Modifier.fillMaxWidth().background(wash).padding(horizontal = 8.dp, vertical = 1.dp).testTag("change-line-${line.kind}")
        .semantics(mergeDescendants = true) { contentDescription = if (line.kind == "gap") spoken else spoken + line.text }) {
        Text(line.sign, Modifier.width(16.dp), color = color, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
        Text(line.text, color = if (line.kind == "context" || line.kind == "gap") VerdeColors.Muted else VerdeColors.Text,
            fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
    }
}

/** A tappable chip named [text] (button role, Enter/Space, "Show what changed"). */
internal fun Modifier.changeChip(text: String, actionLabel: String = "Show what changed", onShow: () -> Unit): Modifier =
    this.onPreviewKeyEvent { e ->
        if (e.type == KeyEventType.KeyUp && (e.key == Key.Spacebar || e.key == Key.Enter || e.key == Key.NumPadEnter)) { onShow(); true }
        else e.key == Key.Spacebar || e.key == Key.Enter || e.key == Key.NumPadEnter
    }.clickable(role = Role.Button, onClickLabel = actionLabel, onClick = onShow).nameOnly(text)
