package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.verdeai.core.ChatReply
import dev.verdeai.core.ChatReplyTo
import dev.verdeai.core.ChatRow
import kotlinx.coroutines.delay

/*
 * Reply to a message (`chat.reply_to.v1`), as on iOS: Reply in a message's long-press menu sets
 * the core's pending reply with `composer_reply`; the composer shows it as a quote chip with ✕,
 * and the sent row shows the quote from its `reply_to`. Everything comes from the owning device's
 * core projection, so it survives a fold, a restart and reopening the chat. Quoted text stays in
 * memory and the core; it is never logged.
 */

internal const val REPLY_CHIP = "reply-chip"
internal const val REPLY_CHIP_CANCEL = "reply-chip-cancel"
internal const val REPLY_QUOTE = "reply-quote"
internal const val REPLY_QUOTE_SOURCE = "reply-quote-source"
internal const val MESSAGE_REPLY = "message-reply"
internal const val MESSAGE_REPLY_BLOCK = "message-reply-block"
internal const val SELECT_TEXT = "select-text"
internal const val SELECT_TEXT_REPLY = "select-text-reply"
internal const val SELECT_TEXT_DONE = "select-text-done"
internal const val SELECT_TEXT_PANEL = "select-text-panel"
internal const val REPLY_MISSING = "Earlier message not loaded"

/** The id a reply (like a reaction) names: the stored message id, else the row id. */
internal fun replyMessageId(row: ChatRow): String = row.message_id ?: row.id

/** Reply is offered on settled messages with text when the host takes replies. */
internal fun replyable(row: ChatRow, text: String, canReply: Boolean): Boolean =
    canReply && row.delivery == "committed" && text.isNotBlank()

/** The selected passage to quote, trimmed (iOS `selectedQuote`); null when the selection is empty or blank. */
internal fun selectedQuote(text: String, selection: TextRange): String? {
    if (selection.collapsed) return null
    val start = selection.min.coerceIn(0, text.length)
    val end = selection.max.coerceIn(start, text.length)
    return text.substring(start, end).trim().ifEmpty { null }
}

/** A message's visible text: the core's markdown as plain text (no `**`, backticks or link URLs), else the source. */
internal fun renderedPlainText(text: String, model: MarkdownSource): String =
    model.cachedMarkdown(text)?.value?.let(::markdownNodesPlainText) ?: text

/** "Replying to Codex" (an unnamed author reads "Replying to a message"). */
internal fun replyChipTitle(author: String): String =
    author.trim().let { if (it.isEmpty()) "Replying to a message" else "Replying to $it" }

/** What TalkBack reads for the chip: "Replying to Codex[ on SLS]: <excerpt>", cut near 300 characters. */
internal fun replyChipDescription(reply: ChatReply, device: String? = null): String {
    val quote = reply.quote.trim()
    return replyChipTitle(reply.author) + (device?.takeIf { it.isNotBlank() }?.let { " on $it" } ?: "") + ": " +
        if (quote.length > 300) quote.take(300) + "…" else quote
}

/** The device a quote came from when it isn't this chat's own; null for the same or an unknown device. */
internal fun replyQuoteDevice(hostId: String?, ownRuntimeId: String?, devices: List<Pair<String?, String>>): String? {
    if (hostId.isNullOrEmpty() || hostId == ownRuntimeId) return null
    return devices.firstOrNull { it.first == hostId }?.second
}

/** The quote block's first line: "Codex", or "Codex · SLS" when it came from another device. */
internal fun replyQuoteHeader(author: String, device: String?): String =
    listOfNotNull(author.trim().ifEmpty { "Earlier message" }, device?.takeIf { it.isNotBlank() }).joinToString(" · ")

/** The transcript row that shows [messageId] (its message id, else its row id), or null when it isn't loaded. */
internal fun replySourceRow(messageId: String, rows: List<ChatRow>): ChatRow? =
    rows.firstOrNull { it.message_id == messageId || it.id == messageId }

/**
 * The composer's pending reply: who is quoted (and the device, when not this chat's, as on the
 * sent quote block) and up to three lines of the excerpt, with ✕ to cancel (the draft is kept).
 * A tap scrolls to the quoted message when it is loaded.
 */
@Composable
internal fun ReplyChip(reply: ChatReply, onShow: () -> Boolean, onCancel: () -> Unit, modifier: Modifier = Modifier, device: String? = null) {
    var missing by remember { mutableIntStateOf(0) }
    Row(modifier.fillMaxWidth().background(VerdeColors.PanelAlt, RoundedCornerShape(10.dp))
        .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp)),
        verticalAlignment = Alignment.CenterVertically) {
        Row(Modifier.weight(1f).height(IntrinsicSize.Min).heightIn(min = 44.dp)
            .clickable(role = Role.Button, onClickLabel = "Show the quoted message") { if (!onShow()) missing++ }
            .pointerHoverIcon(PointerIcon.Hand).testTag(REPLY_CHIP).nameOnly(replyChipDescription(reply, device))
            .padding(start = 10.dp, top = 6.dp, bottom = 6.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Box(Modifier.width(3.dp).fillMaxHeight().background(VerdeColors.Accent, RoundedCornerShape(2.dp)))
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(listOfNotNull(replyChipTitle(reply.author), device?.takeIf { it.isNotBlank() }).joinToString(" \u00b7 "), style = MaterialTheme.typography.labelMedium, fontWeight = FontWeight.SemiBold,
                    color = VerdeColors.Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(reply.quote, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Text, maxLines = 3, overflow = TextOverflow.Ellipsis)
            }
        }
        IconButton(onClick = onCancel, modifier = Modifier.pointerHoverIcon(PointerIcon.Hand).testTag(REPLY_CHIP_CANCEL).named("Cancel reply")) {
            Icon(Icons.Filled.Close, contentDescription = null, tint = VerdeColors.Muted, modifier = Modifier.size(18.dp))
        }
    }
    MissingNote(missing)
}

/**
 * The quote above a sent message: who wrote it (and the device, when not this chat's) and the
 * excerpt as selectable text. The header scrolls to the source.
 */
@Composable
internal fun ReplyQuoteBlock(reply: ChatReplyTo, device: String?, onShow: () -> Boolean) {
    var missing by remember { mutableIntStateOf(0) }
    val header = replyQuoteHeader(reply.author, device)
    Column(Modifier.fillMaxWidth().background(VerdeColors.PanelAlt.copy(alpha = .7f), RoundedCornerShape(6.dp)).testTag(REPLY_QUOTE)) {
        Row(Modifier.height(IntrinsicSize.Min)) {
            Box(Modifier.width(3.dp).fillMaxHeight().background(VerdeColors.Accent, RoundedCornerShape(2.dp)))
            Column(Modifier.weight(1f).padding(start = 8.dp, end = 8.dp, bottom = 6.dp)) {
                Text("↩ $header", Modifier.fillMaxWidth().heightIn(min = 32.dp)
                    .clickable(role = Role.Button, onClickLabel = "Show the quoted message") { if (!onShow()) missing++ }
                    .pointerHoverIcon(PointerIcon.Hand).testTag(REPLY_QUOTE_SOURCE)
                    .nameOnly(replyChipTitle(reply.author) + (device?.let { " on $it" } ?: ""))
                    .padding(top = 8.dp),
                    style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold, color = VerdeColors.Muted,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                SelectionContainer {
                    Text(reply.quote, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Text.copy(alpha = .85f),
                        maxLines = 6, overflow = TextOverflow.Ellipsis)
                }
            }
        }
    }
    MissingNote(missing)
}

/**
 * A message menu's Reply items, beside React: "Reply" quotes the whole message's visible text;
 * after a long-press on one block, "Reply to this paragraph" (list item, quote, code block, …)
 * quotes only that block. Hidden when the message can't be quoted.
 */
@Composable
internal fun ReplyMenuItems(row: ChatRow, text: String, author: String, block: BlockQuote?, model: TranscriptModel, close: () -> Unit) {
    if (!replyable(row, text, model.latestComposer()?.can_reply == true)) return
    DropdownMenuItem(text = { Text("Reply") }, modifier = Modifier.testTag(MESSAGE_REPLY),
        onClick = { close(); model.composer.setReply(replyMessageId(row), text.trim(), author) })
    block?.takeIf { it.text.isNotBlank() }?.let { picked ->
        DropdownMenuItem(text = { Text("Reply to this ${picked.kind}") }, modifier = Modifier.testTag(MESSAGE_REPLY_BLOCK),
            onClick = { close(); model.composer.setReply(replyMessageId(row), picked.text, author) })
    }
}

/**
 * Select text, in place of the message's body: its visible text (no markdown marks) in a
 * read-only field whose selection is readable, so Reply quotes exactly the chosen passage
 * (trimmed). The field keeps the system Copy and Select all, drag handles and keyboard selection
 * (Shift+arrows); Esc or Done leaves the mode. [onReply] null hides Reply. Inline rather than a
 * dialog so selection, Reply and the transcript stay in one window.
 */
@Composable
internal fun SelectTextPanel(text: String, onReply: ((String) -> Unit)?, onDone: () -> Unit) {
    var value by remember(text) { mutableStateOf(TextFieldValue(text)) }
    val quote = selectedQuote(value.text, value.selection)
    Column(Modifier.fillMaxWidth().testTag(SELECT_TEXT_PANEL), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(if (onReply == null) "Select text to copy" else "Select a passage, then Reply",
            style = MaterialTheme.typography.labelSmall, color = VerdeColors.Muted)
        BasicTextField(value, onValueChange = { value = it.copy(text = text) }, readOnly = true,
            textStyle = MaterialTheme.typography.bodyMedium.copy(color = MaterialTheme.colorScheme.onSurface),
            cursorBrush = SolidColor(MaterialTheme.colorScheme.primary),
            modifier = Modifier.fillMaxWidth().testTag(SELECT_TEXT)
                .onPreviewKeyEvent { if (it.type == KeyEventType.KeyUp && it.key == Key.Escape) { onDone(); true } else false }
                .semantics { contentDescription = "Message text" })
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            if (onReply != null) TextButton(onClick = { quote?.let(onReply) }, enabled = quote != null,
                modifier = Modifier.pointerHoverIcon(PointerIcon.Hand).testTag(SELECT_TEXT_REPLY)) { Text("Reply") }
            TextButton(onClick = onDone, modifier = Modifier.pointerHoverIcon(PointerIcon.Hand).testTag(SELECT_TEXT_DONE)) { Text("Done") }
        }
    }
}

/** "Earlier message not loaded" for a few seconds after a tap whose source isn't in the loaded rows (announced). */
@Composable
private fun MissingNote(trigger: Int) {
    var shown by remember { mutableIntStateOf(0) }
    LaunchedEffect(trigger) {
        if (trigger == 0) return@LaunchedEffect
        shown = trigger
        delay(3_000)
        if (shown == trigger) shown = 0
    }
    if (shown != 0) Text(REPLY_MISSING, Modifier.padding(start = 10.dp, top = 2.dp).semantics { liveRegion = LiveRegionMode.Polite },
        style = MaterialTheme.typography.labelSmall, color = VerdeColors.Warning)
}
