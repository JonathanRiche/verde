package dev.verdeai.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.ui.Alignment
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.stateDescription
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
import dev.verdeai.core.CompanionAvatarRing
import dev.verdeai.core.CompanionCrew
import dev.verdeai.core.CompanionCrewIndexView
import dev.verdeai.core.CompanionCrewSummary
import dev.verdeai.core.CompanionEntry
import dev.verdeai.core.CompanionLink

internal const val AGENTS_BAR_TITLE = "agents-bar-title"
internal const val AGENTS_BAR_ACTION = "agents-bar-action"
internal const val CREW_STRIP_BAR = "companion-crew-strip"
internal const val CREW_STRIP_TITLE = "companion-crew-strip-title"
internal const val CREW_STRIP_LIST = "companion-crew-strip-list"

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
internal fun AgentAvatarStack(avatars: List<AgentAvatar>, backdrop: Color) {
    if (avatars.isNotEmpty()) Row(horizontalArrangement = Arrangement.spacedBy((-11).dp)) {
        avatars.take(3).forEach { avatar ->
            Box(Modifier.size(26.dp).background(backdrop, CircleShape).padding(2.dp)
                .background(VerdeColors.PanelAlt, CircleShape)
                .border(1.5.dp, if (avatar.warning) VerdeColors.Warning else VerdeColors.Accent, CircleShape),
                contentAlignment = Alignment.Center) { ProviderGlyph(avatar.provider, Modifier.size(13.dp)) }
        }
    }
    if (avatars.size > 3) Text("+${avatars.size - 3}", color = VerdeColors.Muted, style = MaterialTheme.typography.labelMedium, maxLines = 1)
}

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
                AgentAvatarStack(avatars, panel)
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

// ---- Companion crew strip (same capsule and row language as AgentsWaitingBar / AgentsPanel) ----

internal fun isCrewLinkNeedsYou(link: CompanionLink): Boolean =
    link.needs_you || link.status == "waiting_approval"

internal fun isCrewLinkActive(link: CompanionLink): Boolean =
    !link.hidden && (isCrewLinkNeedsYou(link) || link.status in setOf("running", "sending", "accepted", "blocked"))

internal fun CompanionCrew.avatars(): List<AgentAvatar> =
    links.filter(::isCrewLinkActive)
        .sortedByDescending(::isCrewLinkNeedsYou)
        .map { AgentAvatar("crew:" + it.link_id, it.provider.ifBlank { null }, isCrewLinkNeedsYou(it)) }

internal fun visibleCrewLinks(crew: CompanionCrew): List<CompanionLink> =
    crew.links.filterNot { it.hidden }.sortedWith(
        compareBy<CompanionLink> { link ->
            when {
                isCrewLinkNeedsYou(link) -> 0
                link.status == "blocked" -> 1
                link.status in setOf("running", "sending", "accepted") -> 2
                else -> 3
            }
        }.thenByDescending { it.updated_at_ms }.thenBy { it.link_id },
    )

internal fun crewSummaryLabel(summary: CompanionCrewSummary): String {
    if (summary.label.isNotBlank()) return summary.label
    if (summary.active_count <= 0L) return ""
    val running = summary.working_count + summary.blocked_count
    val needs = summary.needs_you_count
    return when {
        running > 0L && needs > 0L ->
            "$running crew${if (running == 1L) "" else "s"} working \u00b7 $needs need${if (needs == 1L) "s" else ""} you"
        running > 0L ->
            "$running crew${if (running == 1L) "" else "s"} working"
        else ->
            "$needs crew${if (needs == 1L) "" else "s"} need${if (needs == 1L) "s" else ""} you"
    }
}

internal fun crewLinkStatusLabel(link: CompanionLink): String {
    if (link.status_label.isNotBlank()) return link.status_label
    return when {
        isCrewLinkNeedsYou(link) -> "Needs you"
        link.status in setOf("running", "sending", "accepted") -> "Working"
        link.status == "blocked" -> "Blocked"
        link.status == "completed" -> "Done"
        link.status == "failed" -> "Failed"
        link.status in setOf("aborted", "canceled", "cancelled") -> "Stopped"
        link.status == "interrupted" -> "Interrupted"
        else -> "Idle"
    }
}

@Composable
internal fun crewLinkStatusColor(link: CompanionLink): Color = when {
    isCrewLinkNeedsYou(link) -> VerdeColors.Warning
    link.status == "failed" || link.status == "blocked" -> VerdeColors.Danger
    link.status in setOf("aborted", "canceled", "cancelled", "interrupted", "idle") -> VerdeColors.Muted
    else -> VerdeColors.Accent
}

internal fun crewLinkTimeLabel(link: CompanionLink, nowMs: Long): String? = when {
    isCrewLinkActive(link) && link.started_at_ms > 0L -> agentTime(nowMs - link.started_at_ms)
    link.updated_at_ms > 0L -> agoLabel(link.updated_at_ms, nowMs)
    else -> null
}

/**
 * Resolves the crew view for [entry]: prefers the active companion's live [viewCrew] when loaded
 * or populated for this thread, otherwise falls back to [crewIndex].
 */
internal fun companionCrewFor(
    entry: CompanionEntry,
    viewCrew: CompanionCrew?,
    crewIndex: CompanionCrewIndexView?,
): CompanionCrew? {
    val crewMatches = viewCrew != null &&
        entry.thread_id.isNotEmpty() &&
        viewCrew.thread_id == entry.thread_id &&
        (entry.workspace_id.isEmpty() || viewCrew.workspace_id == entry.workspace_id) &&
        (viewCrew.loaded || viewCrew.links.isNotEmpty() || viewCrew.summary.active_count > 0L)
    if (crewMatches) return viewCrew
    if (crewIndex != null) {
        val summary = crewIndex.summaries.firstOrNull { it.companion_id == entry.id }?.summary
        val entries = crewOf(crewIndex, entry.id)
        if (summary != null || entries.isNotEmpty()) {
            return CompanionCrew(
                workspace_id = entry.workspace_id,
                thread_id = entry.thread_id,
                links = entries.map {
                    CompanionLink(
                        link_id = "${it.workspace_id}:${it.thread_id}",
                        workspace_id = it.workspace_id,
                        local_thread_id = it.thread_id,
                        title = it.title,
                        provider = it.provider,
                        status = it.status,
                        status_label = it.status_label,
                        needs_you = it.needs_you || it.attention == "needs_you",
                        started_at_ms = it.started_at_ms,
                        updated_at_ms = it.updated_at_ms,
                        host = it.host,
                    )
                },
                summary = summary ?: CompanionCrewSummary(),
                loaded = crewIndex.loaded,
                loading = crewIndex.loading,
                error = crewIndex.error,
            )
        }
    }
    return null
}

/**
 * Resolves the companion avatar ring state from client_core's summary: checks the active
 * companion's [crew] summary first when matching, then [crewIndex] summaries for any companion.
 */
internal fun companionAvatarRing(
    companionId: String,
    workspaceId: String = "",
    threadId: String = "",
    crew: CompanionCrew? = null,
    crewIndex: CompanionCrewIndexView? = null,
): CompanionAvatarRing {
    val crewMatches = crew != null &&
        threadId.isNotEmpty() &&
        crew.thread_id == threadId &&
        (workspaceId.isEmpty() || crew.workspace_id == workspaceId) &&
        (crew.loaded || crew.links.isNotEmpty() || crew.summary.active_count > 0L)
    if (crewMatches) return crew.summary.avatar_ring
    val indexSummary = crewIndex?.summaries?.firstOrNull { it.companion_id == companionId }?.summary
    if (indexSummary != null) return indexSummary.avatar_ring
    if (crew != null && threadId.isEmpty() && (crew.loaded || crew.summary.active_count > 0L)) {
        return crew.summary.avatar_ring
    }
    return CompanionAvatarRing.`none`
}

@Composable
internal fun CompanionCrewStrip(
    crew: CompanionCrew,
    onOpenChat: (workspaceId: String, threadId: String) -> Unit,
    workspaceLabels: Map<String, String> = emptyMap(),
) {
    if (crew.summary.active_count <= 0L) return
    var expanded by rememberSaveable(crew.thread_id) { mutableStateOf(false) }
    val focus = LocalFocusManager.current
    BackHandler(enabled = expanded) { expanded = false }

    val avatars = crew.avatars()
    val label = crewSummaryLabel(crew.summary)
    val hasNeedsYou = crew.summary.needs_you_count > 0L
    val panel = VerdeColors.Panel
    val outline = VerdeColors.Border

    Column(
        Modifier.fillMaxWidth().onPreviewKeyEvent { event ->
            if (expanded && event.type == KeyEventType.KeyDown && event.key == Key.Escape) {
                expanded = false
                true
            } else false
        },
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        if (expanded) {
            val now = rememberNow(true)
            val rows = visibleCrewLinks(crew)
            Surface(
                shape = RoundedCornerShape(12.dp),
                color = panel,
                border = BorderStroke(1.dp, outline),
                modifier = Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp),
            ) {
                LazyColumn(
                    Modifier.fillMaxWidth().heightIn(max = 220.dp).testTag(CREW_STRIP_LIST).onPreviewKeyEvent { event ->
                        if (event.type != KeyEventType.KeyDown) false else when (event.key) {
                            Key.Escape -> { expanded = false; true }
                            Key.DirectionDown -> focus.moveFocus(FocusDirection.Next)
                            Key.DirectionUp -> focus.moveFocus(FocusDirection.Previous)
                            else -> false
                        }
                    },
                    contentPadding = PaddingValues(6.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    items(rows, key = { it.link_id.ifBlank { "${it.workspace_id}:${it.local_thread_id}" } }) { link ->
                        val title = childTitle(link.local_thread_id, link.title)
                        val statusLabel = crewLinkStatusLabel(link)
                        val timeLabel = crewLinkTimeLabel(link, now)
                        // A chat on another machine shows that machine here.
                        val workspace = linkHostLabel(link.host) ?: workspaceLabels[link.workspace_id]?.takeIf { it.isNotBlank() }
                        val rowDescription = listOfNotNull(
                            title,
                            linkHostLabel(link.host),
                            statusLabel,
                            link.provider.takeIf { it.isNotBlank() },
                            timeLabel,
                        ).joinToString(", ") + ". Open crew chat"
                        Surface(
                            onClick = {
                                expanded = false
                                onOpenChat(link.workspace_id, link.local_thread_id)
                            },
                            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)
                                .pointerHoverIcon(PointerIcon.Hand)
                                .testTag("crew-strip-row-${link.link_id}")
                                .named(rowDescription),
                            shape = MaterialTheme.shapes.small,
                            color = VerdeColors.PanelAlt,
                        ) {
                            Row(
                                Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 8.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                ProviderGlyph(link.provider.ifBlank { null }, Modifier.size(16.dp))
                                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                                    Text(
                                        title,
                                        style = MaterialTheme.typography.titleSmall,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    if (workspace != null) {
                                        Text(
                                            workspace,
                                            style = MaterialTheme.typography.labelSmall,
                                            color = VerdeColors.Muted,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                }
                                if (timeLabel != null) {
                                    Text(
                                        timeLabel,
                                        style = MaterialTheme.typography.labelMedium,
                                        color = VerdeColors.Subtle,
                                        maxLines = 1,
                                        modifier = Modifier.testTag("crew-strip-time-${link.link_id}"),
                                    )
                                }
                                Surface(
                                    shape = MaterialTheme.shapes.small,
                                    color = MaterialTheme.colorScheme.surfaceContainerHigh,
                                ) {
                                    Text(
                                        statusLabel,
                                        color = crewLinkStatusColor(link),
                                        style = MaterialTheme.typography.labelSmall,
                                        maxLines = 1,
                                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 3.dp)
                                            .testTag("crew-strip-status-${link.link_id}"),
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        Box(Modifier.fillMaxWidth().padding(horizontal = 8.dp), contentAlignment = Alignment.Center) {
            Row(
                Modifier.height(48.dp).drawBehind {
                    val inset = 4.dp.toPx()
                    val bounds = size.copy(height = size.height - inset * 2)
                    val radius = CornerRadius(bounds.height / 2)
                    drawRoundRect(panel, Offset(0f, inset), bounds, radius)
                    drawRoundRect(outline, Offset(0f, inset), bounds, radius, style = Stroke(1.dp.toPx()))
                },
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Row(
                    Modifier.weight(1f, fill = false).height(48.dp).widthIn(min = 48.dp)
                        .agentButton { expanded = !expanded }
                        .pointerHoverIcon(PointerIcon.Hand)
                        .testTag(CREW_STRIP_BAR)
                        .semantics {
                            liveRegion = LiveRegionMode.Polite
                            contentDescription = "$label. ${if (expanded) "Collapse" else "Show"} crew"
                            stateDescription = if (expanded) "Expanded" else "Collapsed"
                        }
                        .padding(horizontal = 12.dp),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    AgentAvatarStack(avatars, panel)
                    Text(
                        label,
                        color = if (hasNeedsYou) VerdeColors.Warning else VerdeColors.Text,
                        fontWeight = FontWeight.SemiBold,
                        style = MaterialTheme.typography.labelLarge,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, false).testTag(CREW_STRIP_TITLE),
                    )
                    Icon(
                        if (expanded) Icons.Filled.KeyboardArrowDown else Icons.Filled.KeyboardArrowUp,
                        contentDescription = null,
                        tint = VerdeColors.Subtle,
                        modifier = Modifier.size(16.dp),
                    )
                }
            }
        }
    }
}

@Composable
internal fun AgentsPanel(agents: ChatOrchestration?, close: () -> Unit, open: (ChatLinkedAgent) -> Unit, workspaceLabels: Map<String, String> = emptyMap(), entryFocus: FocusRequester? = null,
    provider: String? = null, showSubagent: (ChatSubagent) -> Unit = {}, onRetry: () -> Unit = {}) {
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
        if (agents?.error != null) Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            SelectionContainer(Modifier.weight(1f)) { Text("Couldn't refresh agents.") }
            TextButton(onClick = onRetry, modifier = Modifier.heightIn(min = 48.dp)) { Text("Retry") }
        }
        val subagents = agents?.subagents.orEmpty()
        val failed = agents?.error != null && !agents.loaded
        if (agents?.links.isNullOrEmpty() && subagents.isEmpty() && !failed) SelectionContainer {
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
                        Text(linkHostLabel(agent.host) ?: workspaceLabels[agent.workspace_id] ?: agent.workspace_id, style = MaterialTheme.typography.bodySmall)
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
    provider: String? = null, showSubagent: (ChatSubagent) -> Unit = {}, onRetry: () -> Unit = {}) {
    ModalBottomSheet(onDismissRequest = close) { Box(Modifier.fillMaxWidth().fillMaxHeight(0.85f)) { AgentsPanel(agents, close, open, workspaceLabels, provider = provider, showSubagent = showSubagent, onRetry = onRetry) } }
}

internal val LocalAgentsPanelVisible = androidx.compose.runtime.staticCompositionLocalOf<(Boolean) -> Unit> { {} }
