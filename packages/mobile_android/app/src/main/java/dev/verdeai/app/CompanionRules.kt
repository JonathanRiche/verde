package dev.verdeai.app

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.verdeai.core.*
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/*
 * Companions R9 on Android: the companion's standing rules (scope, text, flags, source; edit, delete,
 * add) and its commitments (open with Done/Drop, resolved collapsed), plus the inline notice chips
 * for the rule and commitment tools. The core keeps both lists live and applies writes
 * optimistically. Rule text is never logged.
 */

internal const val MAX_RULE_TEXT_BYTES = 500
internal const val COMPANION_RULES = "companion-rules"
internal const val RULE_EDITOR = "rule-editor"

// ---- Pure (unit tested) ----

/** One `companion_rule_upsert`; [id] null adds a rule. Ids, never labels. */
internal data class RuleDraft(
    val id: String? = null,
    val scope: CompanionRuleScope = CompanionRuleScope.`global`,
    val workspaceId: String = "",
    val threadId: String = "",
    val text: String = "",
    val manualOnly: Boolean = false,
    val noWatch: Boolean = false,
    val noLink: Boolean = false,
) {
    /** Saving needs text, and a workspace (and a chat) for the narrower scopes. */
    val complete: Boolean get() = cleanRuleText(text).isNotEmpty() && when (scope) {
        CompanionRuleScope.`global` -> true
        CompanionRuleScope.`workspace` -> workspaceId.isNotEmpty()
        CompanionRuleScope.`thread` -> workspaceId.isNotEmpty() && threadId.isNotEmpty()
    }

    companion object {
        fun of(rule: CompanionRule) = RuleDraft(rule.id, rule.scope, rule.workspace_id, rule.thread_id, rule.text, rule.manual_only, rule.no_watch, rule.no_link)
    }
}

/** One line (control characters become spaces), trimmed, at most 500 UTF-8 bytes (the daemon's limit). */
internal fun cleanRuleText(raw: String): String =
    clipUtf8(raw.replace(Regex("[\\u0000-\\u001f\\u007f]+"), " ").trim(), MAX_RULE_TEXT_BYTES).trim()

/** Workspace label and chat title lookups for scope labels; null when unknown on this phone. */
internal data class RuleLabels(val workspace: (String) -> String?, val chat: (String, String) -> String?) {
    companion object {
        fun of(workspaces: List<Workspace>) = RuleLabels(
            workspace = { id -> workspaces.find { it.workspace_id == id }?.label?.takeIf { it.isNotBlank() } },
            chat = { ws, t -> workspaces.find { it.workspace_id == ws }?.threads?.find { it.thread_id == t }?.title?.takeIf { it.isNotBlank() }
                ?: workspaces.flatMap { it.threads }.find { it.thread_id == t }?.title?.takeIf { it.isNotBlank() } })
    }
}

/** "Everywhere", the workspace label, or the chat title; the daemon's `scope_label`, then a generic name, when unknown. */
internal fun ruleScopeLabel(scope: CompanionRuleScope, workspaceId: String, threadId: String, labels: RuleLabels, fallback: String = ""): String = when (scope) {
    CompanionRuleScope.`global` -> "Everywhere"
    CompanionRuleScope.`workspace` -> labels.workspace(workspaceId) ?: fallback.ifBlank { "A workspace" }
    CompanionRuleScope.`thread` -> labels.chat(workspaceId, threadId) ?: fallback.ifBlank { "A chat" }
}

internal fun ruleScopeLabel(rule: CompanionRule, labels: RuleLabels) = ruleScopeLabel(rule.scope, rule.workspace_id, rule.thread_id, labels, rule.scope_label)

/** The flag pills, in contract order (Manual only · No watch · No Crew link), as stored. */
internal fun ruleFlags(rule: CompanionRule): List<String> = listOfNotNull(
    "Manual only".takeIf { rule.manual_only }, "No watch".takeIf { rule.no_watch }, "No Crew link".takeIf { rule.no_link })

/** "from your message · 5 min ago", "added by you · …", or "saved by <Name> · …". */
internal fun ruleSourceLabel(rule: CompanionRule, companionName: String, nowMs: Long): String {
    val time = rule.created_at_ms.takeIf { it > 0 }?.let { " · " + agoLabel(it, nowMs) }.orEmpty()
    val who = when {
        rule.source.message_id.isNotEmpty() -> "from your message"
        rule.created_by == "companion" -> "saved by $companionName"
        else -> "added by you"
    }
    return who + time
}

/** The source chat to open when the rule came from a message; null otherwise. */
internal fun ruleSourceChat(rule: CompanionRule): Pair<String, String>? =
    rule.source.takeIf { it.workspace_id.isNotEmpty() && it.thread_id.isNotEmpty() }?.let { it.workspace_id to it.thread_id }

internal fun openCommitments(list: List<CompanionCommitment>?) = list.orEmpty().filter { it.status == CompanionCommitmentStatus.`open` }
internal fun resolvedCommitments(list: List<CompanionCommitment>?) =
    list.orEmpty().filter { it.status != CompanionCommitmentStatus.`open` }.sortedByDescending { maxOf(it.resolved_at_ms, it.updated_at_ms) }

internal fun commitmentStatusLabel(status: CompanionCommitmentStatus) = when (status) {
    CompanionCommitmentStatus.`open` -> "Open"
    CompanionCommitmentStatus.`done` -> "Done"
    CompanionCommitmentStatus.`dropped` -> "Dropped"
}

/** Failure text for a rule or commitment write. */
internal fun ruleError(code: String?, fallback: String = ""): String = when (code) {
    "unsupported", "method_not_found", "unknown_method", "forbidden" -> "Update verde on your computer to use companion rules."
    "too_many_rules" -> "A companion can keep up to 50 rules."
    "invalid_scope" -> "Choose where the rule applies."
    "invalid_params" -> "Write the rule on one line, up to 500 bytes."
    "not_found" -> "That was removed on another device."
    "busy" -> "Still saving. Try again in a moment."
    "offline", "unavailable", "cancelled" -> "Connect to the host first."
    "insufficient_scope" -> "This phone isn't allowed to change companions. Pair again with chat access."
    else -> fallback.ifBlank { "Couldn't save that. Try again." }
}

/** Both lists refused by an older host: hide the Rules tab. */
internal fun rulesHidden(rules: CompanionRulesView?, commitments: CompanionCommitmentsView?): Boolean =
    rules?.supported == false && commitments?.supported == false

/** An inline notice for a rule or commitment tool call; [rules] chips open the Rules tab. */
internal data class RuleChip(val rowId: String, val text: String, val atMs: Long?)

private fun toolNameOf(tool: ChatTool) = listOfNotNull(tool.title, tool.kind, tool.summary).joinToString(" ").lowercase()
private fun namesTool(name: String, tool: String) = Regex("(^|[^a-z_])${tool}($|[^a-z_])").containsMatchIn(name)

private fun parseJson(text: String?): JsonElement? =
    text?.trim()?.takeIf { it.startsWith("{") || it.startsWith("[") }?.let { try { CoreJson.parseToJsonElement(it) } catch (_: Exception) { null } }

/** The first object (depth-limited) holding [key], looking inside MCP text content that is itself JSON. */
private fun findObject(element: JsonElement?, key: String, depth: Int = 0): JsonObject? {
    if (element == null || depth > 5) return null
    return when (element) {
        is JsonObject -> (element[key] as? JsonObject) ?: element.values.firstNotNullOfOrNull { findObject(it, key, depth + 1) }
        is JsonArray -> element.firstNotNullOfOrNull { findObject(it, key, depth + 1) }
        is JsonPrimitive -> if (element.isString) findObject(parseJson(element.content), key, depth + 1) else null
    }
}

private fun JsonObject.str(key: String) = (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim()?.takeIf { it.isNotEmpty() }

/**
 * R9 `add_rule` / `update_rule` / `remove_rule` rows as "📌 Rule saved · <scope> — <text>", and
 * (optional) `commit` / `resolve_commitment` as "🗒 Will follow up: …". Text and scope come from the
 * daemon's reply (`rule` / `commitment`), else the call's input. Failed calls get no chip.
 */
internal fun ruleChipFrom(row: ChatRow, labels: RuleLabels): RuleChip? {
    val tool = row.tool ?: return null
    if (tool.status == "failed" || tool.error != null) return null
    val name = toolNameOf(tool)
    val input = parseJson(tool.input) as? JsonObject
    val output = parseJson(tool.output)
    fun ruleText(verb: String): String {
        val rule = findObject(output, "rule")
        val text = rule?.str("text") ?: input?.str("text")
        val scope = (rule?.str("scope") ?: input?.str("scope"))?.let { s -> CompanionRuleScope.entries.find { it.name == s } }
        val ws = rule?.str("workspace_id") ?: input?.str("workspace_id") ?: ""
        val thread = rule?.str("thread_id") ?: input?.str("thread_id") ?: ""
        val where = scope?.let { ruleScopeLabel(it, ws, thread, labels, rule?.str("scope_label").orEmpty()) }
        return "📌 Rule $verb" + (where?.let { " · $it" } ?: "") + (text?.let { " — $it" } ?: "")
    }
    val text = when {
        namesTool(name, "add_rule") -> ruleText("saved")
        namesTool(name, "update_rule") -> ruleText("updated")
        namesTool(name, "remove_rule") -> ruleText("removed")
        namesTool(name, "commit") -> {
            // Only Verde's `commit {text}` (a git tool named commit carries a message, not text).
            val what = findObject(output, "commitment")?.str("text") ?: input?.str("text") ?: return null
            "🗒 Will follow up: $what"
        }
        namesTool(name, "resolve_commitment") -> {
            val item = findObject(output, "commitment")
            val what = item?.str("text")
            val dropped = (item?.str("status") ?: input?.str("status")) == "dropped"
            (if (dropped) "🗒 Dropped a follow-up" else "🗒 Followed up") + (what?.let { ": $it" } ?: "")
        }
        else -> return null
    }
    return RuleChip(row.id, text, row.created_at_ms)
}

/** R10: `add_rule` / `update_rule` / `remove_rule` change the companion's rules (commitments don't). */
internal fun isRuleChangeRow(row: ChatRow): Boolean {
    val name = toolNameOf(row.tool ?: return false)
    return namesTool(name, "add_rule") || namesTool(name, "update_rule") || namesTool(name, "remove_rule")
}

internal fun ruleChipsIn(items: List<TranscriptItem>, labels: RuleLabels): List<RuleChip> = items.flatMap { item ->
    when (item) {
        is TranscriptItem.Tool -> listOfNotNull(ruleChipFrom(item.row, labels))
        is TranscriptItem.ToolGroup -> item.rows.mapNotNull { ruleChipFrom(it, labels) }
        is TranscriptItem.CrewExchange -> item.rows.mapNotNull { ruleChipFrom(it, labels) }
        else -> emptyList()
    }
}

// ---- Chips ----

@Composable
internal fun RuleNoticeChip(chip: RuleChip, onOpen: () -> Unit, onShow: (() -> Unit)? = null) {
    Box(Modifier.padding(vertical = 2.dp)) {
        Box(Modifier.testTag("rule-chip").heightIn(min = 32.dp).clip(RoundedCornerShape(16.dp)).background(VerdeColors.PanelAlt)
            // R10: rule edits show what changed (the sheet links on to the Rules tab).
            .then(if (onShow != null) Modifier.changeChip(chip.text, onShow = onShow) else Modifier.clickable(role = Role.Button, onClickLabel = "Open rules", onClick = onOpen).nameOnly(chip.text))
            .padding(horizontal = 10.dp, vertical = 5.dp), contentAlignment = Alignment.CenterStart) {
            Text(chip.text, style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
    }
}

// ---- Rules tab ----

/** Rules (scope, text, flags, source; edit/delete/add) and commitments (open, then resolved collapsed). */
@Composable
internal fun RulesTab(companion: CompanionModel, entry: CompanionEntry, workspaces: List<Workspace>, onOpenChat: (String, String) -> Unit) {
    val rulesView by companion.rules.collectAsState()
    val commitmentsView by companion.commitments.collectAsState()
    val state by companion.state.collectAsState()
    LaunchedEffect(entry.id) {
        companion.loadRules(entry.id)
        companion.loadCommitments(entry.id)
    }
    val rules = rulesView?.takeIf { it.companion_id == entry.id }
    val commitments = commitmentsView?.takeIf { it.companion_id == entry.id }
    val labels = remember(workspaces) { RuleLabels.of(workspaces) }
    val now = remember(rules, commitments) { System.currentTimeMillis() }
    var editing by remember(entry.id) { mutableStateOf<RuleDraft?>(null) }
    var deleting by remember(entry.id) { mutableStateOf<CompanionRule?>(null) }
    var message by remember(entry.id) { mutableStateOf<String?>(null) }
    var showResolved by rememberSaveable(entry.id) { mutableStateOf(false) }
    val canEdit = state.view?.can_edit == true
    val report: (String?) -> Unit = { message = it }

    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(bottom = 24.dp).testTag(COMPANION_RULES)) {
        message?.let { Text(it, Modifier.padding(horizontal = 16.dp, vertical = 8.dp).testTag("rules-error"), color = MaterialTheme.colorScheme.error) }
        Row(Modifier.fillMaxWidth().padding(end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            VerdeSection("Rules", Modifier.weight(1f))
            if (rules?.supported != false) NamedButton("Add rule", onClick = { message = null; editing = RuleDraft() }, enabled = canEdit && rules?.loaded == true,
                modifier = Modifier.testTag("rule-add"))
        }
        when {
            rules?.supported == false -> RulesNote("Rules need a newer verde on your computer.")
            rules == null || (!rules.loaded && rules.error == null) -> Box(Modifier.fillMaxWidth().padding(16.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
            !rules.loaded -> RulesNote("Rules aren't available: ${ruleError(rules.error?.code, rules.error?.message.orEmpty())}")
            rules.rules.isEmpty() -> RulesNote("No rules yet. Tell ${entry.displayName} something like “for this project: manual checks only”, or add one.")
            else -> rules.rules.forEach { rule ->
                RuleRow(rule, labels, ruleSourceLabel(rule, entry.displayName, now), enabled = canEdit && !rule.pending && rule.id !in rules.busy_ids,
                    onSource = ruleSourceChat(rule)?.let { (ws, t) -> { onOpenChat(ws, t) } },
                    onEdit = { message = null; editing = RuleDraft.of(rule) }, onDelete = { message = null; deleting = rule })
            }
        }

        VerdeSection("Commitments")
        when {
            commitments?.supported == false -> RulesNote("Commitments need a newer verde on your computer.")
            commitments == null || (!commitments.loaded && commitments.error == null) -> Box(Modifier.fillMaxWidth().padding(16.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
            !commitments.loaded -> RulesNote("Commitments aren't available: ${ruleError(commitments.error?.code, commitments.error?.message.orEmpty())}")
            else -> {
                val open = openCommitments(commitments.commitments)
                val resolved = resolvedCommitments(commitments.commitments)
                if (open.isEmpty()) RulesNote("Nothing promised right now. When ${entry.displayName} says it will follow up, it shows here.")
                open.forEach { item ->
                    CommitmentRow(item, labels, enabled = canEdit && !item.pending && item.id !in commitments.busy_ids,
                        onDone = { companion.resolveCommitment(entry.id, item.id, CompanionCommitmentStatus.`done`, report) },
                        onDrop = { companion.resolveCommitment(entry.id, item.id, CompanionCommitmentStatus.`dropped`, report) })
                }
                if (resolved.isNotEmpty()) {
                    val label = "Resolved (${resolved.size})"
                    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(role = Role.Button) { showResolved = !showResolved }
                        .nameOnly(label, state = if (showResolved) "Expanded" else "Collapsed").padding(horizontal = 16.dp).testTag("commitments-resolved"),
                        verticalAlignment = Alignment.CenterVertically) {
                        Text(label, Modifier.weight(1f), style = MaterialTheme.typography.titleSmall)
                        Text(if (showResolved) "▾" else "▸", color = VerdeColors.Subtle)
                    }
                    if (showResolved) resolved.forEach { item -> CommitmentRow(item, labels, enabled = false, onDone = null, onDrop = null) }
                }
            }
        }
    }

    editing?.let { draft ->
        RuleEditorSheet(draft, workspaces, labels, onDismiss = { editing = null }) { next ->
            editing = null
            companion.saveRule(entry.id, next, report)
        }
    }
    deleting?.let { rule ->
        AlertDialog(onDismissRequest = { deleting = null }, title = { LiveOverModal(); Text("Delete this rule?") },
            text = { Text("${entry.displayName} stops following “${rule.text}”.") },
            confirmButton = { TextButton(onClick = { deleting = null; companion.deleteRule(entry.id, rule.id, report) }, modifier = Modifier.testTag("rule-delete-confirm")) {
                Text("Delete", color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton(onClick = { deleting = null }) { Text("Cancel") } })
    }
}

@Composable
private fun RulesNote(text: String) {
    SelectionContainer { Text(text, Modifier.padding(horizontal = 16.dp, vertical = 8.dp), color = VerdeColors.Muted, style = MaterialTheme.typography.bodyMedium) }
}

@Composable
private fun FlagPill(text: String) {
    Text(text, Modifier.border(1.dp, VerdeColors.Border, CircleShape).padding(horizontal = 8.dp, vertical = 2.dp),
        style = MaterialTheme.typography.labelSmall, color = VerdeColors.Muted, maxLines = 1)
}

@Composable
private fun RuleRow(rule: CompanionRule, labels: RuleLabels, source: String, enabled: Boolean, onSource: (() -> Unit)?, onEdit: () -> Unit, onDelete: () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp).clip(RoundedCornerShape(12.dp)).background(VerdeColors.PanelAlt)
        .padding(horizontal = 12.dp, vertical = 8.dp).testTag("rule-${rule.id}"), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Text(ruleScopeLabel(rule, labels), Modifier.weight(1f).semantics { heading() }, style = MaterialTheme.typography.labelMedium, color = VerdeColors.Accent,
                maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (rule.pending) Text("Saving…", style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
        }
        SelectionContainer { Text(rule.text, style = MaterialTheme.typography.bodyMedium) }
        val flags = ruleFlags(rule)
        if (flags.isNotEmpty()) Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) { flags.forEach { FlagPill(it) } }
        Row(verticalAlignment = Alignment.CenterVertically) {
            val sourceModifier = if (onSource != null) Modifier.heightIn(min = 40.dp).clickable(role = Role.Button, onClickLabel = "Open the message", onClick = onSource)
                .nameOnly("$source, open the chat") else Modifier
            Box(Modifier.weight(1f).then(sourceModifier), contentAlignment = Alignment.CenterStart) {
                Text(source, style = MaterialTheme.typography.labelSmall, color = if (onSource != null) VerdeColors.Accent else VerdeColors.Subtle, maxLines = 1,
                    overflow = TextOverflow.Ellipsis)
            }
            NamedButton("Edit rule: ${rule.text}", onClick = onEdit, enabled = enabled, modifier = Modifier.testTag("rule-edit-${rule.id}")) { Text("Edit") }
            NamedButton("Delete rule: ${rule.text}", onClick = onDelete, enabled = enabled, content = MaterialTheme.colorScheme.error,
                modifier = Modifier.testTag("rule-delete-${rule.id}")) { Text("Delete") }
        }
    }
}

@Composable
private fun CommitmentRow(item: CompanionCommitment, labels: RuleLabels, enabled: Boolean, onDone: (() -> Unit)?, onDrop: (() -> Unit)?) {
    val where = item.workspace_id.takeIf { it.isNotEmpty() }?.let { ws ->
        if (item.thread_id.isNotEmpty()) labels.chat(ws, item.thread_id) ?: labels.workspace(ws) else labels.workspace(ws)
    }
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp).testTag("commitment-${item.id}"), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        Column(Modifier.weight(1f)) {
            SelectionContainer { Text(item.text, style = MaterialTheme.typography.bodyMedium, color = if (onDone == null) VerdeColors.Muted else VerdeColors.Text) }
            val meta = listOfNotNull(where, commitmentStatusLabel(item.status).takeIf { item.status != CompanionCommitmentStatus.`open` },
                "saving".takeIf { item.pending }).joinToString(" · ")
            if (meta.isNotEmpty()) Text(meta, style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        if (onDone != null) NamedButton("Mark done: ${item.text}", onClick = onDone, enabled = enabled, modifier = Modifier.testTag("commitment-done-${item.id}")) { Text("Done") }
        if (onDrop != null) NamedButton("Drop: ${item.text}", onClick = onDrop, enabled = enabled, content = VerdeColors.Muted,
            modifier = Modifier.testTag("commitment-drop-${item.id}")) { Text("Drop") }
    }
}

// ---- Editor ----

/** Text, scope (Everywhere / a workspace / a chat) and flags; Escape or Cancel closes without saving. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun RuleEditorSheet(initial: RuleDraft, workspaces: List<Workspace>, labels: RuleLabels, onDismiss: () -> Unit, onSave: (RuleDraft) -> Unit) {
    var draft by remember(initial) { mutableStateOf(initial) }
    val choices = remember(workspaces) { workspaces.filter { it.workspace_id != COMPANIONS_WORKSPACE_ID } }
    ModalBottomSheet(dragHandle = { TopModalDragHandle() }, onDismissRequest = onDismiss, containerColor = VerdeColors.Panel,
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), modifier = Modifier.testTag(RULE_EDITOR)) {
        LiveOverModal()
        Column(Modifier.fillMaxWidth().onPreviewKeyEvent { e -> if (e.key == Key.Escape && e.type == KeyEventType.KeyDown) { onDismiss(); true } else false }
            .verticalScroll(rememberScrollState()).padding(horizontal = 16.dp).padding(bottom = 24.dp)) {
            Text(if (initial.id == null) "Add rule" else "Edit rule", style = MaterialTheme.typography.titleLarge)
            OutlinedTextField(draft.text, { draft = draft.copy(text = clipUtf8(it.replace('\n', ' '), MAX_RULE_TEXT_BYTES)) },
                label = { Text("Rule") }, placeholder = { Text("Manual checks only, no watch or Crew link") },
                minLines = 2, maxLines = 6, modifier = Modifier.fillMaxWidth().padding(top = 8.dp).testTag("rule-text"))

            VerdeSection("Applies to", inset = 0.dp)
            Column(Modifier.selectableGroup()) {
                listOf(CompanionRuleScope.`global` to "Everywhere", CompanionRuleScope.`workspace` to "One workspace", CompanionRuleScope.`thread` to "One chat")
                    .forEach { (scope, text) ->
                        EditorRadio(text, draft.scope == scope, "rule-scope-${scope.name}") {
                            draft = draft.copy(scope = scope, threadId = if (scope == CompanionRuleScope.`thread`) draft.threadId else "")
                        }
                    }
            }
            if (draft.scope != CompanionRuleScope.`global`) {
                VerdeSection("Workspace", inset = 0.dp)
                if (choices.isEmpty()) Text("No workspaces on this host yet.", color = VerdeColors.Muted)
                Column(Modifier.selectableGroup()) {
                    choices.forEach { ws ->
                        EditorRadio(ws.label.ifBlank { ws.workspace_id }, draft.workspaceId == ws.workspace_id, "rule-ws-${ws.workspace_id}") {
                            draft = draft.copy(workspaceId = ws.workspace_id, threadId = "")
                        }
                    }
                }
            }
            if (draft.scope == CompanionRuleScope.`thread` && draft.workspaceId.isNotEmpty()) {
                VerdeSection("Chat", inset = 0.dp)
                val threads = choices.find { it.workspace_id == draft.workspaceId }?.threads.orEmpty().filter { !it.archived }
                // Keep the rule's current chat selectable even when this phone hasn't synced it.
                if (threads.none { it.thread_id == draft.threadId } && draft.threadId.isNotEmpty())
                    EditorRadio(labels.chat(draft.workspaceId, draft.threadId) ?: "Current chat", true, "rule-thread-current") {}
                if (threads.isEmpty() && draft.threadId.isEmpty()) Text("No chats in this workspace.", color = VerdeColors.Muted)
                Column(Modifier.selectableGroup()) {
                    threads.forEach { t ->
                        EditorRadio(t.title.ifBlank { "Chat" }, draft.threadId == t.thread_id, "rule-thread-${t.thread_id}") { draft = draft.copy(threadId = t.thread_id) }
                    }
                }
            }

            VerdeSection("Limits", inset = 0.dp)
            EditorCheck("Manual only", "No watching, routines or Crew links", draft.manualOnly, "rule-flag-manual") { draft = draft.copy(manualOnly = it) }
            EditorCheck("No watch", "Don't follow chats here as they run", draft.noWatch, "rule-flag-watch") { draft = draft.copy(noWatch = it) }
            EditorCheck("No Crew link", "Chats it starts here aren't linked to it", draft.noLink, "rule-flag-link") { draft = draft.copy(noLink = it) }

            Row(Modifier.fillMaxWidth().padding(top = 12.dp), horizontalArrangement = Arrangement.End) {
                TextButton(onClick = onDismiss) { Text("Cancel") }
                Button(onClick = { onSave(draft.copy(text = cleanRuleText(draft.text))) }, enabled = draft.complete, shape = MaterialTheme.shapes.small,
                    modifier = Modifier.testTag("rule-save")) { Text("Save") }
            }
        }
    }
}

@Composable
private fun EditorRadio(text: String, selected: Boolean, tag: String, onClick: () -> Unit) {
    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).selectable(selected, role = Role.RadioButton, onClick = onClick).nameOnly(text, selected = selected).testTag(tag),
        verticalAlignment = Alignment.CenterVertically) {
        RadioButton(selected = selected, onClick = null)
        Text(text, Modifier.padding(start = 12.dp), maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
private fun EditorCheck(text: String, detail: String, checked: Boolean, tag: String, onChange: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).toggleable(checked, role = Role.Checkbox, onValueChange = onChange).nameOnly("$text, $detail").testTag(tag),
        verticalAlignment = Alignment.CenterVertically) {
        Checkbox(checked = checked, onCheckedChange = null)
        Column(Modifier.padding(start = 12.dp)) {
            Text(text, style = MaterialTheme.typography.bodyMedium)
            Text(detail, style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
        }
    }
}
