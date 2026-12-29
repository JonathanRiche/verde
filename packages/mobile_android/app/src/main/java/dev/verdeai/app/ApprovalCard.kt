package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import dev.verdeai.core.ChatApproval
import dev.verdeai.core.ChatApprovalRequest
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

internal const val APPROVAL_CARD = "approval-card"
internal const val APPROVAL_BANNER = "approval-banner"
internal const val APPROVAL_OUTCOME = "approval-outcome"
internal const val APPROVAL_ALLOW_REST = "approval-allow-rest"
internal const val ALLOW_REST_GUARD_MS = 700L
internal const val APPROVE_LABEL = "Approve"
internal const val DENY_LABEL = "Deny"

/** D-09's `approval` renderer: decide inline, with state from the core receipt. */
internal val ApprovalRenderer: @Composable (TranscriptItem.Approval, TranscriptContext) -> Unit =
    { item, ctx -> ApprovalCard(item.approval, ctx.model.approvals) }

internal fun phaseText(phase: ApprovalPhase): String? = when (phase) {
    ApprovalPhase.Idle -> null
    is ApprovalPhase.Sending -> when (phase.decision) {
        ApprovalDecision.Approve, ApprovalDecision.ApproveRest -> "Sending your approval…"
        ApprovalDecision.Deny -> "Sending your denial…"
        null -> "Sending your decision…"
    }
    is ApprovalPhase.Sent -> when (phase.decision) {
        ApprovalDecision.Deny -> "Denied — waiting for the agent."
        else -> "Approved — waiting for the agent to continue."
    }
    ApprovalPhase.Stale -> APPROVAL_GONE
    is ApprovalPhase.Failed ->
        phase.message
            ?: if (phase.uncertain) "Couldn't confirm your decision reached the host. Try again."
            else "Couldn't send your decision. Try again."
}

/**
 * The button under a text that shows [limit] lines, or null when nothing is hidden. Until the text is
 * measured ([hidden] null) a long one is taken for cut, so a cut is never without its sign.
 */
internal fun moreLinesLabel(text: String, hidden: Int?, limit: Int, opened: Boolean): String? {
    if (hidden == null) {
        val long = text.length > 40 * limit || text.count { it == '\n' } >= limit
        return if (!long) null else if (opened) "Show less" else "Show all"
    }
    if (hidden <= 0) return null
    return if (opened) "Show less" else "$hidden more ${if (hidden == 1) "line" else "lines"} \u00b7 Show all"
}

/** A text of a request in a few lines. A cut one says how much is hidden, and one tap opens it. */
@Composable
private fun CutText(key: String, text: AnnotatedString, style: TextStyle, limit: Int, modifier: Modifier = Modifier,
                    color: Color = MaterialTheme.colorScheme.onSurface) {
    var opened by rememberSaveable(key) { mutableStateOf(false) }
    var width by remember { mutableIntStateOf(0) }
    val measurer = rememberTextMeasurer()
    val hidden = remember(text, style, width, measurer) {
        if (width == 0) null else maxOf(0, measurer.measure(text, style, constraints = Constraints(maxWidth = width)).lineCount - limit)
    }
    Column(modifier) {
        SelectionContainer {
            Text(text, Modifier.fillMaxWidth().onSizeChanged { width = it.width }, style = style, color = color,
                maxLines = if (opened) Int.MAX_VALUE else limit, overflow = TextOverflow.Ellipsis)
        }
        moreLinesLabel(text.text, hidden, limit, opened)?.let { label ->
            TextButton(onClick = { opened = !opened }, contentPadding = PaddingValues(horizontal = 0.dp)) { Text(label) }
        }
    }
}

/** A change's lines, tinted like the app's diffs. Every character stays as it is. */
internal fun approvalChangeText(text: String, added: Color, removed: Color): AnnotatedString = buildAnnotatedString {
    text.split('\n').forEachIndexed { index, line ->
        if (index > 0) append('\n')
        val background = when {
            line.startsWith("+") && !line.startsWith("+++ ") -> added
            line.startsWith("-") && !line.startsWith("--- ") -> removed
            else -> null
        }
        if (background == null) append(line) else withStyle(SpanStyle(background = background)) { append(line) }
    }
}

/**
 * What the request asks: first what will run, then what Verde notes, then the agent's own words
 * under its name, never in place of the command.
 */
@Composable
private fun ApprovalRequestParts(key: String, request: ChatApprovalRequest) {
    val colors = MaterialTheme.colorScheme
    val plain = MaterialTheme.typography.bodySmall
    val question = request.kind == "question"
    if (question) Text("${request.speaker} says:", style = plain, color = colors.onSurfaceVariant)
    if (request.text.isNotEmpty()) {
        val added = VerdeColors.DiffAdd.copy(alpha = .08f)
        val removed = VerdeColors.Danger.copy(alpha = .10f)
        val text = remember(request.text, request.kind, added, removed) {
            if (request.kind == "file_change") approvalChangeText(request.text, added, removed)
            else AnnotatedString(request.text)
        }
        CutText("$key:text", text, if (question) MaterialTheme.typography.bodyMedium else plain.copy(fontFamily = VerdeMono), 6,
            Modifier.fillMaxWidth().background(colors.surfaceContainerHighest, RoundedCornerShape(8.dp)).padding(horizontal = 10.dp, vertical = 8.dp))
    }
    request.warnings.forEachIndexed { index, line -> CutText("$key:warning$index", AnnotatedString(line), plain, 4, color = VerdeColors.Warning) }
    request.notes.forEachIndexed { index, line -> CutText("$key:note$index", AnnotatedString(line), plain, 4, color = colors.onSurfaceVariant) }
    request.says?.let { CutText("$key:says", AnnotatedString("${request.speaker} says: $it"), plain, 4, color = colors.onSurfaceVariant) }
    request.rest?.let { rest ->
        CutText("$key:rest", AnnotatedString("${rest.label}: ${rest.text}"), plain, 6, color = colors.onSurfaceVariant)
    }
}

@Composable
internal fun ApprovalCard(approval: ChatApproval, controller: ApprovalController) {
    val local by controller.local.collectAsState()
    val phase = approvalPhase(approval, local)
    val haptics = LocalHapticFeedback.current
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    val scope = rememberCoroutineScope()
    var copyFailed by remember(approval.key) { mutableStateOf(false) }
    val parts = approval.request
    val preview = remember(approval.title, approval.body, parts == null) { if (parts == null) approvalPreview(approval) else ApprovalPreview() }
    val colors = MaterialTheme.colorScheme
    val title = approval.title.ifBlank { "Permission required" }
    // A failure the user didn't just cause (e.g. a retried send) still gets felt once.
    var lastPhase by remember(approval.key) { mutableStateOf<ApprovalPhase>(phase) }
    LaunchedEffect(phase) {
        if (phase is ApprovalPhase.Failed && lastPhase !is ApprovalPhase.Failed) haptics.performHapticFeedback(HapticFeedbackType.Reject)
        if (phase is ApprovalPhase.Sent && lastPhase !is ApprovalPhase.Sent) haptics.performHapticFeedback(HapticFeedbackType.Confirm)
        lastPhase = phase
    }
    Column(
        Modifier.fillMaxWidth().testTag(APPROVAL_CARD)
            .border(1.dp, colors.tertiary, RoundedCornerShape(10.dp))
            .background(VerdeColors.Assistant, RoundedCornerShape(10.dp))
            .padding(12.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        // S12: one title, then the body, then Deny / Approve; Copy request is the header's icon button.
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Box(Modifier.size(9.dp).background(colors.tertiary, CircleShape))
            // Announced once when the card appears (TalkBack reads polite live regions on change).
            // V: the card's own description carries the request, once ("Approval needed: <request>").
            val request = listOfNotNull(title.takeIf { !it.equals("Approval needed", ignoreCase = true) },
                // The parts below are read on their own; a long one isn't cut here without a sign.
                if (parts != null) parts.text.takeIf { it.isNotBlank() && it.length <= 200 }
                else preview.command ?: preview.reason ?: approval.body.lineSequence().map { it.trim() }.firstOrNull { it.isNotEmpty() })
                .distinct().joinToString(". ").ifEmpty { title }
            Text(title, Modifier.weight(1f).semantics { heading(); liveRegion = LiveRegionMode.Polite; contentDescription = "Approval needed: $request" },
                style = MaterialTheme.typography.titleSmall, color = colors.onSurface)
            if ((parts?.text ?: approval.body).isNotBlank()) CopyIconButton("Copy request") {
                copyFailed = false
                scope.launch {
                    val text = controller.realText(approval)
                    if (text != null) clipboard.setText(AnnotatedString(text))
                    copyFailed = text == null
                }
                null
            }
        }
        if (parts != null) ApprovalRequestParts(approval.key, parts) else {
            ApprovalSummary(approval.key, preview)
            ApprovalDetails(approval, preview)
        }
        if (copyFailed) Text("Could not copy the text of this request. Try again.", style = MaterialTheme.typography.bodySmall, color = colors.error,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Assertive })
        phaseText(phase)?.let { text ->
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (phase is ApprovalPhase.Sending) CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp)
                Text(text, style = MaterialTheme.typography.bodySmall,
                    color = if (phase is ApprovalPhase.Failed) colors.error else colors.onSurfaceVariant,
                    modifier = Modifier.semantics { liveRegion = if (phase is ApprovalPhase.Failed) LiveRegionMode.Assertive else LiveRegionMode.Polite })
            }
        }
        if (phase !is ApprovalPhase.Stale && phase !is ApprovalPhase.Sent) {
            val enabled = phase.canDecide()
            val sending = (phase as? ApprovalPhase.Sending)?.decision
            // S37: Deny and Approve are always the same height, even when one label wraps at large
            // text; each button's own node is just "Deny" / "Approve" (the request is the card's).
            // Place the optional "Allow the rest of this turn" button above Deny / Approve so
            // bottom-anchored Deny / Approve stay in place when the offer arrives, and ignore
            // taps on it for its first 0.7 s on screen.
            val colors = MaterialTheme.colorScheme
            parts?.rest?.let { rest ->
                var allowRestReady by remember(approval.key, rest.offer) { mutableStateOf(false) }
                LaunchedEffect(approval.key, rest.offer) {
                    allowRestReady = false
                    delay(ALLOW_REST_GUARD_MS)
                    allowRestReady = true
                }
                val restLabel = if (sending == ApprovalDecision.ApproveRest) "Allowing…" else rest.label
                NamedButton(restLabel, {
                    if (allowRestReady && controller.decide(approval, ApprovalDecision.ApproveRest)) {
                        haptics.performHapticFeedback(HapticFeedbackType.Confirm)
                    }
                }, Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag(APPROVAL_ALLOW_REST), enabled = enabled,
                    container = colors.secondaryContainer, content = colors.onSecondaryContainer, shape = MaterialTheme.shapes.small) {
                    Text(restLabel, textAlign = androidx.compose.ui.text.style.TextAlign.Center)
                }
            }
            Row(Modifier.fillMaxWidth().height(IntrinsicSize.Min), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                NamedButton(if (sending == ApprovalDecision.Deny) "Denying…" else DENY_LABEL, {
                    if (controller.decide(approval, ApprovalDecision.Deny)) haptics.performHapticFeedback(HapticFeedbackType.Reject)
                }, Modifier.weight(1f).fillMaxHeight().heightIn(min = 48.dp), enabled = enabled,
                    container = colors.secondaryContainer, content = colors.onSecondaryContainer, shape = MaterialTheme.shapes.small) {
                    Text(if (sending == ApprovalDecision.Deny) "Denying…" else DENY_LABEL, textAlign = androidx.compose.ui.text.style.TextAlign.Center)
                }
                NamedButton(if (sending == ApprovalDecision.Approve) "Approving…" else APPROVE_LABEL, {
                    if (controller.decide(approval, ApprovalDecision.Approve)) haptics.performHapticFeedback(HapticFeedbackType.Confirm)
                }, Modifier.weight(1f).fillMaxHeight().heightIn(min = 48.dp), enabled = enabled,
                    container = if (enabled) colors.primary else colors.onSurface.copy(alpha = .12f),
                    content = if (enabled) colors.onPrimary else colors.onSurface, shape = MaterialTheme.shapes.small) {
                    Text(if (sending == ApprovalDecision.Approve) "Approving…" else APPROVE_LABEL, textAlign = androidx.compose.ui.text.style.TextAlign.Center)
                }
            }
        }
    }
}

@Composable
private fun ApprovalSummary(key: String, preview: ApprovalPreview) {
    val colors = MaterialTheme.colorScheme
    val mono = MaterialTheme.typography.bodySmall.copy(fontFamily = VerdeMono)
    if (preview.tool != null || preview.path != null) {
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            preview.tool?.let { Label(it) }
            // Host paths stay abstract on the phone: the file name here, the full request in details.
            preview.path?.let { Text(basename(it), style = mono, maxLines = 1, overflow = TextOverflow.Ellipsis,
                modifier = Modifier.semantics { contentDescription = "File ${basename(it)}" }) }
        }
    }
    preview.reason?.let { CutText("$key:reason", AnnotatedString(it), MaterialTheme.typography.bodySmall, 4) }
    preview.command?.let { command ->
        CutText("$key:command", AnnotatedString("$ $command"), mono, 6, Modifier.fillMaxWidth()
            .background(colors.surfaceContainerHighest, RoundedCornerShape(8.dp)).padding(horizontal = 10.dp, vertical = 8.dp))
    }
    if (preview.changes.isNotEmpty()) ChangePreview(preview)
}

@Composable
private fun Label(text: String) {
    Text(text, Modifier.background(MaterialTheme.colorScheme.secondaryContainer, RoundedCornerShape(6.dp)).padding(horizontal = 6.dp, vertical = 2.dp),
        style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSecondaryContainer, fontWeight = FontWeight.Medium)
}

@Composable
private fun ChangePreview(preview: ApprovalPreview) {
    val colors = MaterialTheme.colorScheme
    val mono = MaterialTheme.typography.bodySmall.copy(fontFamily = VerdeMono)
    val added = VerdeColors.DiffAdd.copy(alpha = .08f); val removed = VerdeColors.Danger.copy(alpha = .10f)
    Column(Modifier.fillMaxWidth().background(colors.surfaceContainerHighest, RoundedCornerShape(8.dp)).padding(vertical = 6.dp)
        .horizontalScroll(rememberScrollState())) {
        preview.changes.forEach { line ->
            val (prefix, background) = when (line.kind) {
                PreviewKind.Add -> "+ " to added
                PreviewKind.Remove -> "− " to removed
                PreviewKind.Hunk -> "" to Color.Transparent
                PreviewKind.Context -> "  " to Color.Transparent
            }
            Text(prefix + line.text, Modifier.background(background).padding(horizontal = 10.dp), style = mono, softWrap = false,
                color = if (line.kind == PreviewKind.Hunk) colors.outline else colors.onSurface)
        }
        if (preview.changesTruncated) Text("…", Modifier.padding(horizontal = 10.dp), style = mono, color = colors.outline)
    }
}

private const val DETAIL_LINES = 40

@Composable
private fun ApprovalDetails(approval: ChatApproval, preview: ApprovalPreview) {
    if (approval.body.isBlank()) return
    // Without a structured summary the raw request *is* the summary, so it starts open.
    val structured = preview.command != null || preview.changes.isNotEmpty() || preview.tool != null
    var expanded by rememberSaveable(approval.key) { mutableStateOf(!structured) }
    var all by rememberSaveable(approval.key + ":all") { mutableStateOf(false) }
    val colors = MaterialTheme.colorScheme
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (structured) Row(Modifier.heightIn(min = 48.dp).clickable(onClickLabel = if (expanded) "Hide full request" else "Show full request") { expanded = !expanded },
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            Chevron(expanded)
            Text(if (expanded) "Hide full request" else "Show full request", style = MaterialTheme.typography.labelMedium, color = colors.onSurfaceVariant)
        }
        if (expanded) {
            val total = remember(approval.body) { countLines(approval.body) }
            val (shown, truncated) = remember(approval.body, all) { if (all) approval.body.trim() to false else leadingLines(approval.body, DETAIL_LINES) }
            Text(shown, Modifier.fillMaxWidth()
                .then(if (structured) Modifier.background(colors.surfaceContainerHighest, RoundedCornerShape(8.dp))
                    .horizontalScroll(rememberScrollState()).padding(horizontal = 10.dp, vertical = 8.dp) else Modifier)
                .semantics { contentDescription = "Approval details" },
                style = if (structured) MaterialTheme.typography.bodySmall.copy(fontFamily = VerdeMono) else MaterialTheme.typography.bodyMedium,
                softWrap = !structured)
            if (truncated) TextButton(onClick = { all = true }) { Text("Show all $total lines") }
        }
    }
}

/**
 * Top-of-transcript strip: while an approval is pending and its card is off screen, a tap jumps to
 * it; after an approval leaves, a short notice says how it was resolved.
 */
@Composable
internal fun ApprovalBanner(reversed: List<TranscriptItem>, list: LazyListState, controller: ApprovalController, modifier: Modifier = Modifier) {
    val scope = rememberCoroutineScope()
    val local by controller.local.collectAsState()
    val outcome by controller.outcome.collectAsState()
    val index = reversed.indexOfFirst { it is TranscriptItem.Approval }
    val approval = (reversed.getOrNull(index) as? TranscriptItem.Approval)?.approval
    val cardKey = approval?.let { reversed[index].key }
    val cardVisible by remember(cardKey) {
        derivedStateOf { cardKey != null && list.layoutInfo.visibleItemsInfo.any { it.key == cardKey } }
    }
    val colors = MaterialTheme.colorScheme
    Box(modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp), contentAlignment = Alignment.TopCenter) {
        val notice = outcome?.outcome?.takeIf { approval == null || it.important }
        when {
            notice != null -> {
                Surface(shape = RoundedCornerShape(20.dp), color = colors.secondaryContainer, tonalElevation = 3.dp) {
                    Text(notice.text, Modifier.testTag(APPROVAL_OUTCOME)
                        .semantics { liveRegion = if (notice.important) LiveRegionMode.Assertive else LiveRegionMode.Polite }
                        .padding(horizontal = 14.dp, vertical = 8.dp), style = MaterialTheme.typography.labelLarge,
                        color = colors.onSecondaryContainer)
                }
            }
            approval != null && !cardVisible -> {
                val phase = approvalPhase(approval, local)
                Surface(
                    onClick = { scope.launch { list.animateScrollToItem(index) } },
                    shape = RoundedCornerShape(20.dp), color = colors.tertiaryContainer, tonalElevation = 3.dp, shadowElevation = 3.dp,
                    modifier = Modifier.testTag(APPROVAL_BANNER).semantics { liveRegion = LiveRegionMode.Polite },
                ) {
                    Row(Modifier.padding(horizontal = 14.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Box(Modifier.size(8.dp).background(colors.tertiary, CircleShape))
                        Text(if (phase.canDecide()) "Needs approval · ${approval.title.ifBlank { "Permission required" }}" else phaseText(phase) ?: "Needs approval",
                            Modifier.weight(1f, fill = false), style = MaterialTheme.typography.labelLarge, color = colors.onTertiaryContainer,
                            maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text("View", style = MaterialTheme.typography.labelLarge, color = colors.tertiary, fontWeight = FontWeight.SemiBold)
                    }
                }
            }
        }
    }
}
