package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.*
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.verdeai.core.*

private const val MAX_INPUT_BYTES = 1600

internal data class QuestionDraft(
    val selected: List<String> = emptyList(),
    val input: String = "",
) {
    val tooLong get() = input.trim().toByteArray().size > MAX_INPUT_BYTES

    fun choose(question: ChatQuestion, option: String): QuestionDraft {
        if (question.kind != "multi") return QuestionDraft(listOf(option))
        return copy(selected = if (option in selected) selected - option else selected + option)
    }

    fun edit(question: ChatQuestion, value: String) =
        copy(input = value, selected = if (question.kind == "multi" || value.isBlank()) selected else emptyList())

    fun answer(question: ChatQuestion): QuestionResponse? {
        val value = input.trim().ifEmpty { null }
        if (value != null && (tooLong || value.contains(0.toChar()))) return null
        if (question.kind == "text") return QuestionResponse(question.id, emptyList(), text = value ?: return null)
        if (question.kind !in setOf("single", "yes_no", "multi")) return null
        if (value != null && !question.allow_other) return null
        if (selected.any { id -> question.options.none { it.id == id } }) return null
        val count = selected.size + if (value != null) 1 else 0
        if (count == 0 || (question.kind != "multi" && count != 1)) return null
        return QuestionResponse(question.id, selected, other = value)
    }
}

internal fun ChatQuestionCard.summary(): String = questions.mapNotNull { q ->
    val answer = answers.orEmpty().find { it.id == q.id } ?: return@mapNotNull null
    val labels = answer.selected.map { id -> q.options.find { it.id == id }?.label ?: id }
    (labels + listOfNotNull(answer.other, answer.text)).joinToString(", ")
}.joinToString(" · ").replace('\n', ' ')

@Composable
private fun ResolvedQuestion(card: ChatQuestionCard) {
    SelectionContainer {
        Text("✓ ${card.title} · ${card.summary().ifBlank { "Resolved" }}", Modifier.padding(vertical = 6.dp),
            style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
internal fun QuestionCard(
    card: ChatQuestionCard,
    drafts: Map<String, QuestionDraft>,
    sending: Boolean,
    failed: Boolean,
    edit: (String, QuestionDraft) -> Unit,
    writable: Boolean = true,
    submit: (List<QuestionResponse>) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val shape = RoundedCornerShape(10.dp)
    if (card.status != "open") return ResolvedQuestion(card)
    fun draft(q: ChatQuestion) = drafts[q.id] ?: QuestionDraft(q.default)
    val answers = card.questions.mapNotNull { draft(it).answer(it) }
    val enabled = writable && !sending
    val ready = enabled && answers.isNotEmpty() && answers.size == card.questions.size
    Column(Modifier.fillMaxWidth().border(1.dp, colors.tertiary, shape)
        .background(VerdeColors.Assistant, shape).padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        SelectionContainer {
            Text(card.title.ifBlank { "Needs your input" }, Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                style = MaterialTheme.typography.titleMedium)
        }
        for ((index, q) in card.questions.withIndex()) {
            if (index > 0) HorizontalDivider(color = VerdeColors.Border)
            val current = draft(q)
            val multi = q.kind == "multi"
            SelectionContainer {
                Column {
                    Text(q.question, style = MaterialTheme.typography.bodyLarge)
                    if (multi) Text("Select all that apply", style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted)
                }
            }
            if (q.kind != "text") {
                fun choose(id: String) = edit(q.id, current.choose(q, id))
                Column((if (multi) Modifier else Modifier.selectableGroup()).onPreviewKeyEvent { event ->
                    if (!enabled || event.type != KeyEventType.KeyDown || event.isCtrlPressed || event.isAltPressed)
                        return@onPreviewKeyEvent false
                    val digit = event.nativeKeyEvent.unicodeChar - '0'.code
                    val number = if (digit == 0) 9 else digit - 1
                    when {
                        number in q.options.indices -> choose(q.options[number].id)
                        event.key == Key.Enter && ready -> submit(answers)
                        else -> return@onPreviewKeyEvent false
                    }
                    true
                }) {
                    for (option in q.options) {
                        val checked = option.id in current.selected
                        val action = if (multi) Modifier.toggleable(checked, enabled = enabled, role = Role.Checkbox) { choose(option.id) }
                            else Modifier.selectable(checked, enabled = enabled, role = Role.RadioButton) { choose(option.id) }
                        Row(Modifier.fillMaxWidth().then(action).heightIn(min = 48.dp).padding(vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                            if (multi) Checkbox(checked, null, enabled = enabled)
                            else RadioButton(checked, null, enabled = enabled)
                            Column(Modifier.weight(1f)) {
                                Text(option.label, style = MaterialTheme.typography.titleSmall)
                                if (option.recommended) Text("Recommended", Modifier.background(colors.primaryContainer, RoundedCornerShape(5.dp))
                                    .padding(horizontal = 6.dp, vertical = 2.dp), color = colors.onPrimaryContainer, style = MaterialTheme.typography.labelSmall)
                                option.description?.takeIf { it.isNotBlank() }?.let {
                                    Text(it, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
                                }
                            }
                        }
                    }
                }
            }
            if (q.kind == "text" || q.allow_other) OutlinedTextField(
                current.input, { edit(q.id, current.edit(q, it)) }, Modifier.fillMaxWidth().tabMovesFocus(),
                isError = current.tooLong,
                supportingText = if (current.tooLong) ({ Text("Shorten your answer to 1,600 bytes or less.") }) else null,
                enabled = enabled, label = { Text(if (q.kind == "text") "Your answer" else "Other…") }, maxLines = 5)
        }
        if (failed) SelectionContainer {
            Text("Couldn’t confirm your answer. Check the chat before trying again.", color = colors.error)
        }
        if (!writable) SelectionContainer { Text("This device has read-only access.", color = VerdeColors.Muted) }
        else Button({ submit(answers) }, Modifier.align(Alignment.End).heightIn(min = 48.dp),
            enabled = ready, shape = MaterialTheme.shapes.small) { Text(if (sending) "Sending…" else "Submit") }
    }
}

@Composable
internal fun InboxQuestion(inbox: QuestionInbox, card: ChatQuestionCard) {
    if (card.status != "open") return ResolvedQuestion(card)
    val forms by inbox.forms.collectAsState()
    val writable by inbox.writable.collectAsState()
    val form = forms.find { it.card == card } ?: return
    QuestionCard(card, form.drafts, form.sending, form.failed,
        edit = { id, draft -> inbox.edit(card, id, draft) },
        submit = { answers -> inbox.submit(card, answers) }, writable = writable)
}
