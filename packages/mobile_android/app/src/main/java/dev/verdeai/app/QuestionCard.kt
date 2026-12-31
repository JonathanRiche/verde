package dev.verdeai.app

import androidx.activity.compose.BackHandler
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
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.verdeai.core.*

internal val LocalQuestionDetails = staticCompositionLocalOf<((QuestionInbox, ChatQuestionCard) -> Unit)?> { null }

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
internal fun ResolvedDecisionSummary(title: String, answers: List<String>, decidedBy: String? = null) {
    val answered = if (decidedBy != null) "$decidedBy decided" else "Answered"
    SelectionContainer {
        if (answers.size <= 1) {
            val value = answers.firstOrNull()?.takeIf { it.isNotBlank() } ?: "Resolved"
            Text("✓ $title · $answered: $value", Modifier.padding(vertical = 6.dp),
                style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Muted, maxLines = 2, overflow = TextOverflow.Ellipsis)
        } else {
            Column(Modifier.padding(vertical = 6.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text("✓ $title · $answered:", style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Muted,
                    maxLines = 2, overflow = TextOverflow.Ellipsis)
                answers.forEach { choice ->
                    Text("· $choice", Modifier.padding(start = 12.dp),
                        style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Muted,
                        maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
            }
        }
    }
}

@Composable
private fun ResolvedQuestion(card: ChatQuestionCard) {
    ResolvedDecisionSummary(card.title, listOf(card.summary().ifBlank { "Resolved" }),
        decidedBy = if (card.decidedByCompanion) card.companion_name?.takeIf { it.isNotBlank() } ?: "Your companion" else null)
}

/** Who asks: the companion, or the chat that waits. */
internal fun questionOwner(card: ChatQuestionCard): String? =
    card.companion_name?.takeIf { it.isNotBlank() } ?: card.source?.title?.takeIf { it.isNotBlank() }

/** "workspace · chat · 5 min ago · on Studio"; a host that sends no details leaves its parts out. */
internal fun questionPlace(card: ChatQuestionCard, hostLabel: String?, nowMs: Long): String? = listOfNotNull(
    card.source?.workspace_label?.takeIf { it.isNotBlank() },
    card.source?.title?.takeIf { it.isNotBlank() && it != questionOwner(card) },
    card.created_at_ms?.let { agoLabel(it, nowMs) },
    hostLabel?.takeIf { it.isNotBlank() }?.let { "on $it" },
).joinToString(" · ").ifBlank { null }

/**
 * "Let Moss decide" on a card that can also be remembered. Delegating is once by default; the box
 * starts empty every time and names exactly what it would cover.
 */
@Composable
private fun DelegateConfirm(card: ChatQuestionCard, offer: QuestionOffer, enabled: Boolean, onCancel: () -> Unit, onConfirm: (QuestionRemember?) -> Unit) {
    var similar by remember(offer) { mutableStateOf(false) }
    val label = QuestionAction.Delegate.label(card.companion_name)
    BackHandler(onBack = onCancel)
    Column(Modifier.fillMaxWidth().onPreviewKeyEvent { event ->
        if (event.type != KeyEventType.KeyDown || event.key != Key.Escape) return@onPreviewKeyEvent false
        onCancel(); true
    }.testTag(DELEGATE_CONFIRM), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row(Modifier.fillMaxWidth().toggleable(similar, enabled = enabled, role = Role.Checkbox) { similar = it }.pointerHoverIcon(PointerIcon.Hand).heightIn(min = 48.dp).padding(vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            Checkbox(similar, null, enabled = enabled)
            Column(Modifier.weight(1f)) {
                Text("Remember for similar decisions", style = MaterialTheme.typography.titleSmall)
                Text(offer.preview, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
            }
        }
        SelectionContainer {
            Text(if (similar) "Similar decisions will go to ${companionOr(card)} until you change this in Decisions."
                else "Only this decision. The next one still comes to you.", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
        }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            TextButton(onCancel, Modifier.pointerHoverIcon(PointerIcon.Hand)) { Text("Cancel") }
            Button({ onConfirm(if (similar) offer.wire() else null) }, Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand), enabled = enabled,
                shape = MaterialTheme.shapes.small) { Text(label) }
        }
    }
}

private fun companionOr(card: ChatQuestionCard) = card.companion_name?.takeIf { it.isNotBlank() } ?: "your companion"

internal const val DELEGATE_CONFIRM = "delegate-confirm"

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun QuestionCard(
    card: ChatQuestionCard,
    drafts: Map<String, QuestionDraft>,
    sending: Boolean,
    failed: Boolean,
    edit: (String, QuestionDraft) -> Unit,
    writable: Boolean = true,
    details: (() -> Unit)? = null,
    onAction: (QuestionAction) -> Unit = {},
    /** Null when the host can't remember a delegation: "Let … decide" is then once, with nothing to ask. */
    onRemember: ((QuestionRemember) -> Unit)? = null,
    place: String? = null,
    stale: Boolean = false,
    error: String? = null,
    submit: (List<QuestionResponse>) -> Unit,
) {
    val colors = MaterialTheme.colorScheme
    val shape = RoundedCornerShape(10.dp)
    if (card.status != "open") return ResolvedQuestion(card)
    fun draft(q: ChatQuestion) = drafts[q.id] ?: QuestionDraft(q.default)
    val answers = card.questions.mapNotNull { draft(it).answer(it) }
    val enabled = writable && !sending
    val sendable = enabled && !stale
    // A refusal such as `scope_changed` brings a new card: ask again, with the box empty.
    var confirming by remember(card.id, card.remember, error) { mutableStateOf(false) }
    val ready = sendable && answers.isNotEmpty() && answers.size == card.questions.size
    Column(Modifier.fillMaxWidth().border(1.dp, colors.tertiary, shape)
        .background(VerdeColors.Assistant, shape).padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        SelectionContainer {
            Column(verticalArrangement = Arrangement.spacedBy(5.dp)) {
                (if (place != null) questionOwner(card) else card.companion_name?.takeIf { it.isNotBlank() })?.let {
                    Text(it, color = colors.primary, style = MaterialTheme.typography.labelLarge)
                }
                place?.takeIf { it.isNotBlank() }?.let { Text(it, style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted) }
                Text(card.title.ifBlank { "Needs your input" }, Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                    style = MaterialTheme.typography.titleMedium)
                card.ask?.takeIf { it.isNotBlank() && it != card.title }?.let { Text(it, style = MaterialTheme.typography.bodyLarge) }
                card.why?.takeIf { it.isNotBlank() }?.let {
                    Text("Why this matters", style = MaterialTheme.typography.labelMedium, color = colors.tertiary)
                    Text(it, style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Muted)
                }
            }
        }
        for ((index, q) in card.questions.withIndex()) {
            if (index > 0) HorizontalDivider(color = VerdeColors.Border)
            val current = draft(q)
            val multi = q.kind == "multi"
            // A rewritten ask replaces the lone prompt, which may contain the original crew wording.
            val showPrompt = card.ask.isNullOrBlank() || (card.questions.size > 1 && q.question != card.ask)
            if (showPrompt || multi) SelectionContainer {
                Column {
                    if (showPrompt) Text(q.question, style = MaterialTheme.typography.bodyLarge)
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
            Text(questionFailure(error), color = colors.error)
        }
        if (stale) SelectionContainer {
            Text("This may be out of date. You can answer once this host responds.", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
        }
        if (!writable) SelectionContainer { Text("This device has read-only access.", color = VerdeColors.Muted) }
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            if (details != null) TextButton(details, enabled = !sending) {
                Text(if (card.companionId == null && card.origin == "chat") "Open chat" else "View details")
            }
            Spacer(Modifier.weight(1f))
            if (writable) Button({ submit(answers) }, Modifier.heightIn(min = 48.dp),
                enabled = ready, shape = MaterialTheme.shapes.small) { Text(if (sending) "Sending…" else "Submit") }
        }
        val actions = QuestionAction.entries.filter(card::supports)
        if (writable && actions.isNotEmpty()) {
            HorizontalDivider(color = VerdeColors.Border)
            val offer = card.offer?.takeIf { onRemember != null && confirming }
            if (offer != null) DelegateConfirm(card, offer, sendable, onCancel = { confirming = false }) { scope ->
                confirming = false
                if (scope != null) onRemember?.invoke(scope) else onAction(QuestionAction.Delegate)
            } else FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                actions.forEach { action ->
                    TextButton({
                        if (action == QuestionAction.Delegate && onRemember != null && card.offer != null) confirming = true else onAction(action)
                    }, enabled = sendable, contentPadding = PaddingValues(horizontal = 8.dp)) {
                        Text(action.label(card.companion_name))
                    }
                }
            }
        }
    }
}

@Composable
internal fun InboxQuestion(inbox: QuestionInbox, card: ChatQuestionCard, place: String? = null, stale: Boolean = false) {
    if (card.status != "open") return ResolvedQuestion(card)
    val forms by inbox.forms.collectAsState()
    val writable by inbox.writable.collectAsState()
    val feed by inbox.feed.collectAsState()
    val remembers by inbox.remembers.collectAsState()
    val form = forms.find { it.card.sameAsk(card) } ?: return
    val open = LocalQuestionDetails.current
    QuestionCard(card, form.drafts, form.sending, form.failed,
        edit = { id, draft -> inbox.edit(card, id, draft) },
        details = open?.let { show -> { show(inbox, card) } },
        onAction = { action -> inbox.submit(card, emptyList(), action) },
        onRemember = if (remembers) ({ scope -> inbox.submit(card, emptyList(), QuestionAction.Delegate, scope) }) else null,
        place = place, stale = stale || feed.stale, error = form.error,
        submit = { answers -> inbox.submit(card, answers) }, writable = writable)
}
