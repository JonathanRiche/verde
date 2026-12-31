package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.input.key.*
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.verdeai.core.*

/*
 * Decisions: what a companion may decide by itself ("Remember for similar decisions" on a question),
 * each for one kind of decision in one workspace, and the log of who decided what. A preference never
 * approves anything: approvals, rules and access stay as they are.
 */

internal const val COMPANION_DECISIONS = "companion-decisions"
internal const val DELEGATION_EDITOR = "delegation-editor"
private const val MAX_DELEGATION_LABEL_BYTES = 80

// ---- Pure (unit tested) ----

private val DECISION_TYPE = Regex("[a-z0-9]+(-[a-z0-9]+)*")

/** The shape the core accepts; the host also refuses broad and protected kinds. */
internal fun validDecisionType(type: String): Boolean = type.length in 3..48 && DECISION_TYPE.matches(type)

internal fun delegationName(item: CompanionDelegation): String = item.label.ifBlank { item.decision_type.replace('-', ' ') }.ifBlank { "Decision" }

/** The workspace the host names, else the one this phone knows; a preference on another machine says so. */
internal fun delegationPlace(item: CompanionDelegation, labels: RuleLabels): String =
    item.workspace_label.ifBlank { labels.workspace(item.workspace_id).takeIf { item.runtime_id.isBlank() } ?: "A workspace" }

internal fun delegationError(code: String?, fallback: String = ""): String = when (code) {
    "unsupported", "method_not_found", "unknown_method", "forbidden" -> "Update Verde on your computer to manage decisions."
    "invalid_decision_type" -> "That kind of decision can’t be remembered. Name one specific thing, such as “button colors”. Anything about access, money, releases or deleting always comes to you."
    "scope_required" -> "Choose a workspace that is still open."
    "invalid_params" -> "Write the name on one line, up to 80 bytes."
    "conflict" -> "This changed on another device, or the same decision is already remembered. Check it and try again."
    "not_found" -> "That was removed on another device."
    "busy" -> "Still saving. Try again in a moment."
    "offline", "unavailable", "cancelled" -> "Connect to the host first."
    "insufficient_scope", "scope_denied" -> "This phone has limited access: it can delete a remembered decision, but not change one."
    else -> fallback.ifBlank { "Couldn’t save that. Try again." }
}

/** What happened, in the log's words. A newer host's event reads as its own name. */
internal fun auditLabel(event: String, name: String): String = when (event) {
    "delegated_once" -> "You let $name decide"
    "decided_delegated" -> "$name decided"
    "decided_by_preference" -> "$name decided, as remembered"
    "decided_autonomy" -> "$name decided within its autonomy"
    "resolved_by_companion" -> "$name settled it"
    "escalated" -> "$name asked you"
    "escalation_refused" -> "$name was told to decide itself"
    "returned" -> "$name gave it back to you"
    "review_stalled" -> "$name didn’t review it"
    "preference_created" -> "Remembered for similar decisions"
    "preference_changed" -> "Remembered decision changed"
    "preference_revoked" -> "Remembered decision removed"
    else -> event.replace('_', ' ').replaceFirstChar { it.uppercase() }.ifBlank { "Decision" }
}

/** An audit row's chat, when the host names one on this computer. */
internal fun auditChat(item: CompanionDecisionAuditItem): Pair<String, String>? =
    if (item.runtime_id.isBlank() && item.workspace_id.isNotBlank() && item.source_thread_id.isNotBlank()) item.workspace_id to item.source_thread_id else null

// ---- Tab ----

/** Remembered decisions (edit, on/off, delete), then the decision log with older pages on request. */
@Composable
internal fun DecisionsTab(companion: CompanionModel, entry: CompanionEntry, workspaces: List<Workspace>, supported: Boolean, online: Boolean,
    onOpenChat: (String, String) -> Unit) {
    if (!supported) return DecisionsNote(if (online) "Remembered decisions need a newer Verde on your computer. Update it to manage them here."
        else "Connect to the host to see what ${entry.displayName} may decide.")
    val delegations by companion.delegations.collectAsState()
    val auditView by companion.decisionAudit.collectAsState()
    val state by companion.state.collectAsState()
    LaunchedEffect(entry.id, online) {
        if (!online) return@LaunchedEffect
        companion.loadDelegations(entry.id)
        companion.loadDecisionAudit(entry.id)
    }
    DecisionsContent(entry.displayName, delegations?.takeIf { it.companion_id == entry.id }, auditView?.takeIf { it.companion_id == entry.id },
        workspaces, canEdit = state.view?.can_edit == true,
        onSave = companion::saveDelegation, onDelete = { item, done -> companion.deleteDelegation(entry.id, item.id, done) },
        onMore = { last -> companion.loadDecisionAudit(entry.id, last) }, onOpenChat = onOpenChat)
}

@Composable
internal fun DecisionsContent(name: String, remembered: CompanionDelegationsView?, audit: CompanionDecisionAuditView?, workspaces: List<Workspace>, canEdit: Boolean,
    onSave: (CompanionDelegation, (String?) -> Unit) -> Unit, onDelete: (CompanionDelegation, (String?) -> Unit) -> Unit,
    onMore: (CompanionDecisionAuditItem) -> Unit, onOpenChat: (String, String) -> Unit) {
    val labels = remember(workspaces) { RuleLabels.of(workspaces) }
    val now = rememberListNow(false)
    var editing by remember { mutableStateOf<CompanionDelegation?>(null) }
    var deleting by remember { mutableStateOf<CompanionDelegation?>(null) }
    var message by remember { mutableStateOf<String?>(null) }
    val report: (String?) -> Unit = { message = it }
    LazyColumn(Modifier.fillMaxSize().testTag(COMPANION_DECISIONS), contentPadding = PaddingValues(bottom = 24.dp)) {
        message?.let { text -> item(key = "error") {
            SelectionContainer { Text(text, Modifier.padding(horizontal = 16.dp, vertical = 8.dp).semantics { liveRegion = LiveRegionMode.Polite }.testTag("decisions-error"),
                color = MaterialTheme.colorScheme.error) }
        } }
        item(key = "remembered") { VerdeSection("Remembered") }
        when {
            remembered?.loaded != true && remembered?.error != null -> item(key = "remembered-note") {
                DecisionsNote("Couldn’t load these: ${delegationError(remembered.error?.code, remembered.error?.message.orEmpty())}") }
            remembered?.loaded != true -> item(key = "remembered-note") { DecisionsNote("Loading…") }
            remembered.items.isEmpty() -> item(key = "remembered-note") {
                DecisionsNote("Nothing yet. When $name asks you something, choose “Let $name decide”, then “Remember for similar decisions”.") }
            else -> items(remembered.items, key = { "d:" + it.id }) { item ->
                DelegationRowCard(item, delegationPlace(item, labels), enabled = canEdit && !item.pending && item.id !in remembered.busy_ids,
                    onToggle = { on -> message = null; onSave(item.copy(enabled = on), report) },
                    onEdit = { message = null; editing = item }, onDelete = { message = null; deleting = item })
            }
        }
        item(key = "log") { VerdeSection("Decision log") }
        when {
            audit?.loaded != true && audit?.error != null -> item(key = "log-note") {
                DecisionsNote("Couldn’t load the log: ${delegationError(audit.error?.code, audit.error?.message.orEmpty())}") }
            audit?.loaded != true -> item(key = "log-note") { DecisionsNote("Loading…") }
            audit.items.isEmpty() -> item(key = "log-note") { DecisionsNote("No decisions yet.") }
            else -> {
                items(audit.items, key = { "a:" + it.id }) { item -> AuditRow(item, name, now, labels, onOpenChat) }
                if (audit.has_more) item(key = "more") {
                    TextButton(onClick = { audit.items.lastOrNull()?.let(onMore) }, enabled = !audit.loading, modifier = Modifier.padding(horizontal = 8.dp).testTag("decisions-more")) {
                        Text(if (audit.loading) "Loading…" else "Show older")
                    }
                }
            }
        }
    }
    editing?.let { item ->
        DelegationEditorSheet(item, workspaces, delegationPlace(item, labels), onDismiss = { editing = null }) { next -> editing = null; onSave(next, report) }
    }
    deleting?.let { item ->
        AlertDialog(onDismissRequest = { deleting = null }, title = { LiveOverModal(); Text("Forget this decision?") },
            text = { SelectionContainer { Text("$name will ask you about ${delegationName(item)} in ${delegationPlace(item, labels)} again.") } },
            confirmButton = { TextButton(onClick = { deleting = null; onDelete(item, report) }, modifier = Modifier.testTag("delegation-delete-confirm")) {
                Text("Delete", color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton(onClick = { deleting = null }) { Text("Cancel") } })
    }
}

@Composable
private fun DecisionsNote(text: String) {
    SelectionContainer { Text(text, Modifier.padding(horizontal = 16.dp, vertical = 8.dp), color = VerdeColors.Muted, style = MaterialTheme.typography.bodyMedium) }
}

@Composable
private fun DelegationRowCard(item: CompanionDelegation, place: String, enabled: Boolean, onToggle: (Boolean) -> Unit, onEdit: () -> Unit, onDelete: () -> Unit) {
    val name = delegationName(item)
    Column(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp).clip(RoundedCornerShape(12.dp)).background(VerdeColors.PanelAlt)
        .padding(horizontal = 12.dp, vertical = 8.dp).testTag("delegation-${item.id}")) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            SelectionContainer(Modifier.weight(1f)) {
                Column {
                    Text(name, style = MaterialTheme.typography.titleSmall)
                    Text(listOfNotNull(place, "Off".takeIf { !item.enabled }, "Saving…".takeIf { item.pending }).joinToString(" · "),
                        style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted)
                }
            }
            Box(Modifier.size(width = 60.dp, height = 48.dp).toggleable(item.enabled, enabled = enabled, role = Role.Switch, onValueChange = onToggle)
                .semantics { contentDescription = "Let it decide: $name" }.testTag("delegation-toggle-${item.id}"), contentAlignment = Alignment.Center) {
                Switch(checked = item.enabled, onCheckedChange = null, enabled = enabled)
            }
        }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            NamedButton("Edit $name", onClick = onEdit, enabled = enabled, modifier = Modifier.testTag("delegation-edit-${item.id}")) { Text("Edit") }
            NamedButton("Delete $name", onClick = onDelete, enabled = enabled, content = MaterialTheme.colorScheme.error,
                modifier = Modifier.testTag("delegation-delete-${item.id}")) { Text("Delete") }
        }
    }
}

@Composable
private fun AuditRow(item: CompanionDecisionAuditItem, name: String, now: Long, labels: RuleLabels, onOpenChat: (String, String) -> Unit) {
    val place = item.workspace_label.ifBlank { labels.workspace(item.workspace_id).takeIf { item.runtime_id.isBlank() }.orEmpty() }
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp).testTag("audit-${item.id}")) {
        SelectionContainer {
            Column(verticalArrangement = Arrangement.spacedBy(1.dp)) {
                Text(item.title.ifBlank { item.decision_type.replace('-', ' ') }.ifBlank { "Decision" }, style = MaterialTheme.typography.bodyMedium)
                item.summary.takeIf { it.isNotBlank() }?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted) }
                Text(listOfNotNull(auditLabel(item.event, name), item.reason.takeIf { it.isNotBlank() }?.replace('_', ' '), place.takeIf { it.isNotBlank() },
                    item.created_at_ms.takeIf { it > 0 }?.let { agoLabel(it, now) }).joinToString(" · "),
                    style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
            }
        }
        auditChat(item)?.let { (ws, thread) -> TextButton(onClick = { onOpenChat(ws, thread) }, contentPadding = PaddingValues(0.dp)) { Text("Open chat") } }
    }
}

// ---- Editor ----

/** Name, kind and workspace; Escape or Cancel closes without saving. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun DelegationEditorSheet(initial: CompanionDelegation, workspaces: List<Workspace>, place: String, onDismiss: () -> Unit, onSave: (CompanionDelegation) -> Unit) {
    var label by remember(initial) { mutableStateOf(delegationName(initial)) }
    var type by remember(initial) { mutableStateOf(initial.decision_type) }
    var workspace by remember(initial) { mutableStateOf(initial.workspace_id) }
    // Only this computer's workspaces are known here; one on another machine keeps its own.
    val choices = remember(workspaces) { workspaces.filter { it.workspace_id != COMPANIONS_WORKSPACE_ID } }
    val valid = validDecisionType(type)
    ModalBottomSheet(dragHandle = { TopModalDragHandle() }, onDismissRequest = onDismiss, containerColor = VerdeColors.Panel,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), modifier = Modifier.testTag(DELEGATION_EDITOR)) {
        LiveOverModal()
        Column(Modifier.fillMaxWidth().onPreviewKeyEvent { e -> if (e.key == Key.Escape && e.type == KeyEventType.KeyDown) { onDismiss(); true } else false }
            .verticalScroll(rememberScrollState()).padding(horizontal = 16.dp).padding(bottom = 24.dp)) {
            Text("Edit remembered decision", style = MaterialTheme.typography.titleLarge)
            OutlinedTextField(label, { label = clipUtf8(it.replace('\n', ' '), MAX_DELEGATION_LABEL_BYTES) }, label = { Text("Name") }, singleLine = true,
                modifier = Modifier.fillMaxWidth().padding(top = 8.dp).testTag("delegation-label"))
            OutlinedTextField(type, { type = it.lowercase().replace(Regex("[^a-z0-9]+"), "-").trimStart('-').take(48) }, label = { Text("Kind of decision") }, singleLine = true, isError = !valid,
                supportingText = { Text(if (valid) "Only questions of this kind go to the companion." else "Use 3–48 lowercase letters, digits and dashes, such as button-colors.") },
                modifier = Modifier.fillMaxWidth().padding(top = 8.dp).testTag("delegation-type"))
            VerdeSection("Workspace", inset = 0.dp)
            if (initial.runtime_id.isNotBlank() || choices.none { it.workspace_id == initial.workspace_id }) SelectionContainer { Text(place) }
            if (initial.runtime_id.isBlank()) Column(Modifier.selectableGroup()) {
                choices.forEach { ws ->
                    val name = ws.label.ifBlank { ws.workspace_id }
                    Row(Modifier.testTag("delegation-ws-${ws.workspace_id}").fillMaxWidth().heightIn(min = 48.dp).selectable(workspace == ws.workspace_id, role = Role.RadioButton) { workspace = ws.workspace_id }
                        .nameOnly(name, selected = workspace == ws.workspace_id), verticalAlignment = Alignment.CenterVertically) {
                        RadioButton(selected = workspace == ws.workspace_id, onClick = null)
                        Text(name, Modifier.padding(start = 12.dp), maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                }
            }
            Row(Modifier.fillMaxWidth().padding(top = 12.dp), horizontalArrangement = Arrangement.End) {
                TextButton(onClick = onDismiss) { Text("Cancel") }
                Button(onClick = { onSave(initial.copy(label = label.trim(), decision_type = type, workspace_id = workspace)) }, enabled = valid && label.isNotBlank(),
                    shape = MaterialTheme.shapes.small, modifier = Modifier.testTag("delegation-save")) { Text("Save") }
            }
        }
    }
}
