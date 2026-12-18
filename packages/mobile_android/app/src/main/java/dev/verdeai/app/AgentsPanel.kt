package dev.verdeai.app

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.Alignment
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.font.FontWeight
import dev.verdeai.core.ChatThreadView
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.*
import androidx.compose.ui.focus.FocusDirection
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.verdeai.core.ChatOrchestration
import dev.verdeai.core.ChatLinkedAgent
import dev.verdeai.core.ChatSubagent

internal const val AGENTS_BAR_TITLE = "agents-bar-title"
internal const val AGENTS_BAR_ACTION = "agents-bar-action"

internal data class AgentAvatar(val id: String, val provider: String?, val warning: Boolean)
internal data class AgentSignature(val ids: List<String>, val approvals: Long) {
    // Finishing work can only shrink a dismissed set.
    fun covers(next: AgentSignature) = approvals >= next.approvals && ids.containsAll(next.ids)
}

internal fun ChatOrchestration.avatars(provider: String?) =
    links.filter { it.needs_you || it.status == "running" }.sortedByDescending { it.needs_you }
        .map { AgentAvatar("link:" + it.link_id, it.provider, it.needs_you) } +
        subagents.filter { it.status == "running" }.map { AgentAvatar("row:" + it.row_id, provider, false) }

internal fun ChatOrchestration.agentLabel(spoken: Boolean = false): String {
    val n = if (needs_you) approval_count else working_count.takeIf { it > 0 } ?: waiting_count
    val noun = if (!spoken) "" else if (n == 1L) " agent" else " agents"
    return "$n$noun " + when {
        !needs_you -> "working"
        n != 1L -> "need you"
        else -> "needs you"
    }
}

internal fun agentTime(ms: Long): String {
    val seconds = ms.coerceAtLeast(0) / 1000
    val minutes = seconds / 60
    val prefix = if (minutes < 60) "$minutes" else "${minutes / 60}:" + (minutes % 60).toString().padStart(2, '0')
    return prefix + ":" + (seconds % 60).toString().padStart(2, '0')
}

internal object AgentDismissals {
    val signatures = mutableStateMapOf<Pair<String, String>, AgentSignature>()
}

private fun Modifier.agentButton(action: () -> Unit) = onPreviewKeyEvent {
    if (it.key != Key.Spacebar) false else {
        if (it.type == KeyEventType.KeyUp) action()
        true
    }
}.clickable(role = Role.Button, onClick = action)

@Composable
internal fun AgentsWaitingBar(agents: ChatOrchestration, view: ChatThreadView? = null, open: () -> Unit) {
    val key = view?.thread?.let { it.workspace_id to it.thread_id } ?: ("" to "")
    val avatars = agents.avatars(view?.thread?.provider)
    val signature = AgentSignature(avatars.map { it.id }.sorted(), agents.approval_count)
    val dismissed = AgentDismissals.signatures[key]
    val hidden = agents.waiting_count == 0L || dismissed?.covers(signature) == true
    if (dismissed != null) SideEffect {
        if (hidden && agents.waiting_count > 0) AgentDismissals.signatures[key] = signature
        else AgentDismissals.signatures.remove(key)
    }
    if (hidden) return
    val time = view?.turn?.takeIf { activeTurn(it.status) }?.let { turn ->
        val now = rememberNow(true)
        val start = turn.started_at_ms ?: remember(turn.turn_id, turn.elapsed_ms) { now - turn.elapsed_ms }
        agentTime(now - start)
    }
    val description = agents.agentLabel(true) + (time?.let { ", $it" } ?: "") +
        if (agents.needs_you) ". Review agents" else ". Show agents"
    val panel = VerdeColors.Panel
    val outline = VerdeColors.Border
    Box(Modifier.fillMaxWidth().padding(horizontal = 8.dp), contentAlignment = Alignment.Center) {
        Row(Modifier.height(48.dp).drawBehind {
            val inset = 4.dp.toPx()
            val bounds = size.copy(height = size.height - inset * 2)
            val radius = CornerRadius(bounds.height / 2)
            drawRoundRect(panel, Offset(0f, inset), bounds, radius)
            drawRoundRect(outline, Offset(0f, inset), bounds, radius, style = Stroke(1.dp.toPx()))
        }, verticalAlignment = Alignment.CenterVertically) {
            Row(Modifier.weight(1f, fill = false).height(48.dp).widthIn(min = 48.dp)
                .agentButton(open).semantics { liveRegion = LiveRegionMode.Polite; contentDescription = description }
                .padding(horizontal = 10.dp), horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically) {
                if (avatars.isNotEmpty()) Row(horizontalArrangement = Arrangement.spacedBy((-11).dp)) {
                    avatars.take(3).forEach { avatar ->
                        Box(Modifier.size(26.dp).background(panel, CircleShape).padding(2.dp)
                            .background(VerdeColors.PanelAlt, CircleShape)
                            .border(1.5.dp, if (avatar.warning) VerdeColors.Warning else VerdeColors.Accent, CircleShape),
                            contentAlignment = Alignment.Center) { ProviderGlyph(avatar.provider, Modifier.size(13.dp)) }
                    }
                }
                if (avatars.size > 3) Text("+${avatars.size - 3}", color = VerdeColors.Muted, style = MaterialTheme.typography.labelMedium, maxLines = 1)
                Text(agents.agentLabel(), color = if (agents.needs_you) VerdeColors.Warning else VerdeColors.Text,
                    fontWeight = FontWeight.SemiBold, style = MaterialTheme.typography.labelLarge,
                    maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, false).testTag(AGENTS_BAR_TITLE))
                if (time != null) Text(time, style = MaterialTheme.typography.labelMedium, color = VerdeColors.Subtle, maxLines = 1)
            }
            Box(Modifier.size(1.dp, 16.dp).background(outline))
            Box(Modifier.size(48.dp).testTag(AGENTS_BAR_ACTION).agentButton { AgentDismissals.signatures[key] = signature },
                contentAlignment = Alignment.Center) {
                Icon(painterResource(R.drawable.ic_close), "Dismiss agents", Modifier.size(16.dp), tint = VerdeColors.Subtle)
            }
        }
    }
}

@Composable
internal fun AgentsPanel(agents: ChatOrchestration?, close: () -> Unit, open: (ChatLinkedAgent) -> Unit, workspaceLabels: Map<String, String> = emptyMap(), entryFocus: FocusRequester? = null,
    provider: String? = null, showSubagent: (ChatSubagent) -> Unit = {}) {
    val focus = LocalFocusManager.current
    Column(Modifier.fillMaxSize().padding(12.dp).onPreviewKeyEvent { event ->
        if (event.type != KeyEventType.KeyDown) false else when (event.key) {
            Key.Escape -> { close(); true }
            Key.DirectionDown -> focus.moveFocus(FocusDirection.Next)
            Key.DirectionUp -> focus.moveFocus(FocusDirection.Previous)
            else -> false
        }
    }) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            Text("Agents", style = MaterialTheme.typography.titleMedium, modifier = Modifier.weight(1f).padding(vertical = 12.dp))
            TextButton(onClick = close, modifier = Modifier.heightIn(min = 48.dp).then(entryFocus?.let { Modifier.focusRequester(it) } ?: Modifier)) { Text("Close agents") }
        }
        if (agents?.error != null) SelectionContainer { Text("Couldn't refresh agents. Reconnect to try again.") }
        val subagents = agents?.subagents.orEmpty()
        if (agents?.links.isNullOrEmpty() && subagents.isEmpty()) SelectionContainer {
            Text(if (agents == null || !agents.loaded) "Loading agents…" else "No agents yet. Linked chats and subagents will appear here.")
        }
        LazyColumn(Modifier.weight(1f)) {
            items(agents?.links.orEmpty(), key = { it.link_id }) { agent ->
                Surface(onClick = { open(agent) }, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)
                    .named("${agent.title}, ${agent.status_label}, ${agent.provider}. Open child chat"),
                    shape = MaterialTheme.shapes.small, color = VerdeColors.Panel) {
                    Column(Modifier.fillMaxWidth().padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            ProviderGlyph(agent.provider)
                            Text(agent.title, style = MaterialTheme.typography.titleSmall)
                        }
                        Surface(shape = MaterialTheme.shapes.small, color = MaterialTheme.colorScheme.surfaceContainerHigh) {
                            Text(agent.status_label, color = when { agent.needs_you -> VerdeColors.Warning; agent.status == "failed" -> VerdeColors.Danger; agent.status in listOf("aborted", "interrupted", "idle") -> VerdeColors.Muted; else -> VerdeColors.Accent },
                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp))
                        }
                        Text(listOf(agent.provider, agent.model).filter { it.isNotBlank() }.joinToString(" · "), style = MaterialTheme.typography.bodySmall)
                        Text(workspaceLabels[agent.workspace_id] ?: agent.workspace_id, style = MaterialTheme.typography.bodySmall)
                        if (agent.updated_at_ms > 0) Text(agoLabel(agent.updated_at_ms, System.currentTimeMillis()), style = MaterialTheme.typography.bodySmall)
                    }
                }
            }
            // Provider subagents (desktop's "{provider} subagents"): they live in this chat's transcript.
            if (subagents.isNotEmpty()) item(key = "subagents") {
                Text(subagentsHeading(provider), style = MaterialTheme.typography.labelLarge, color = VerdeColors.Muted,
                    modifier = Modifier.fillMaxWidth().padding(top = 16.dp, bottom = 8.dp).semantics { heading() })
            }
            items(subagents, key = { "subagent:" + it.row_id }) { agent ->
                Surface(onClick = { showSubagent(agent) }, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)
                    .named("${agent.title}, ${agent.status_label}. Open subagent transcript"),
                    shape = MaterialTheme.shapes.small, color = VerdeColors.Panel) {
                    Column(Modifier.fillMaxWidth().padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(agent.title, style = MaterialTheme.typography.titleSmall, maxLines = 2, overflow = TextOverflow.Ellipsis)
                        Surface(shape = MaterialTheme.shapes.small, color = MaterialTheme.colorScheme.surfaceContainerHigh) {
                            Text(agent.status_label, color = when (agent.status) { "failed" -> VerdeColors.Danger; "aborted", "unknown" -> VerdeColors.Muted; else -> VerdeColors.Accent },
                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp))
                        }
                        agent.updated_at_ms?.takeIf { it > 0 }?.let { Text(agoLabel(it, System.currentTimeMillis()), style = MaterialTheme.typography.bodySmall) }
                    }
                }
            }
        }
    }
}

/** "Claude subagents", as the desktop panel names the section; "Subagents" without a provider. */
internal fun subagentsHeading(provider: String?): String {
    val id = provider?.takeIf { it.isNotBlank() } ?: return "Subagents"
    return "${PROVIDERS.find { it.first == id }?.second ?: id.replaceFirstChar { it.uppercase() }} subagents"
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AgentsSheet(agents: ChatOrchestration?, close: () -> Unit, open: (ChatLinkedAgent) -> Unit, workspaceLabels: Map<String, String> = emptyMap(),
    provider: String? = null, showSubagent: (ChatSubagent) -> Unit = {}) {
    ModalBottomSheet(onDismissRequest = close) { Box(Modifier.fillMaxWidth().fillMaxHeight(0.85f)) { AgentsPanel(agents, close, open, workspaceLabels, provider = provider, showSubagent = showSubagent) } }
}

internal val LocalAgentsPanelVisible = androidx.compose.runtime.staticCompositionLocalOf<(Boolean) -> Unit> { {} }
