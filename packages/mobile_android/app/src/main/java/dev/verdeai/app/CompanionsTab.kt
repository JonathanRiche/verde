package dev.verdeai.app

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Home
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.vector.rememberVectorPainter
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import dev.verdeai.core.*
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map

/*
 * Companions v2, mockup section 6 (contract R2.3) on Android: the bottom bar with a Companions tab
 * first, the Companions tab (one card per companion), and the full companion screen (pills, tabs,
 * crew pills and the conversation with its mic).
 */

internal const val COMPANIONS_BOTTOM_BAR = "companions-bottom-bar"
internal const val COMPANIONS_TAB_SCREEN = "companions-tab"
internal const val COMPANION_SCREEN = "companion-screen"

// ---- Pure (unit tested) ----

/** "All workspaces", or "verde-website only" / "verde, cloud only" / "4 workspaces" for a selected scope. */
internal fun companionScopeText(entry: CompanionEntry, workspaces: List<Workspace>): String {
    if (entry.scope != CompanionScope.`selected`) return "All workspaces"
    val names = entry.scope_workspace_ids.mapNotNull { id -> workspaces.find { it.workspace_id == id }?.label }
    return when {
        names.isEmpty() -> scopeLabel(entry)
        names.size <= 2 -> names.joinToString(", ") + " only"
        else -> "${names.size} workspaces"
    }
}

/** The scope pill: "↔ All workspaces" or "↔ N workspaces". */
internal fun scopePillText(entry: CompanionEntry): String = "↔ " + scopeLabel(entry)

/**
 * A card's status line, from real signals only: what needs the user first ("Approve: run
 * benchmark"), then where it is working ("Working in verde, cloud, website"), else idle with its
 * reach ("Idle · verde-website only").
 */
internal fun companionStatusLine(needsTitle: String?, workingIn: List<String>, scopeText: String, doneTitle: String? = null): String = when {
    needsTitle != null -> "Approve: $needsTitle"
    workingIn.isNotEmpty() -> "Working in " + workingIn.distinct().joinToString(", ")
    doneTitle != null -> "Done: $doneTitle"
    else -> "Idle \u00b7 $scopeText"
}

/** R5: "Setting up · <Name> is getting to know you" while onboarding is pending; null once done. */
internal fun setupNote(entry: CompanionEntry): String? =
    if (entry.setup_state.name == "pending") "Setting up \u00b7 ${entry.displayName} is getting to know you" else null

/** R5: a self-tool call shown as a chip; [memory] opens Memory and [skills] opens Skills. */
internal data class SelfChip(val rowId: String, val text: String, val memory: Boolean, val atMs: Long?, val skills: Boolean = false)

private fun toolName(tool: ChatTool) = listOfNotNull(tool.title, tool.kind, tool.summary).joinToString(" ").lowercase()
// `mcp__verde__update_skill` counts, `my_update_skill` does not.
private fun hasTool(name: String, tool: String) = Regex("(^|[^a-z_]|__)${tool}($|[^a-z_])").containsMatchIn(name)

// Verde answered a finished call with `{"ok":false,...}` (quotes may be escaped in MCP content): nothing changed.
private val REFUSED = Regex("""\\?"ok\\?"\s*:\s*false""")
internal fun toolRefused(output: String?): Boolean = output != null && REFUSED.containsMatchIn(output.take(200))

// Some providers don't send their input as JSON; the result names the skill too.
private val SKILL_NAME = Regex("""\\?"name\\?"\s*:\s*\\?"([a-z0-9-]{1,64})\\?"""")
internal fun skillNameIn(output: String?): String? = output?.let { SKILL_NAME.find(it.take(1000))?.groupValues?.get(1) }

private val UNDONE = setOf("running", "pending", "in_progress", "cancelled", "denied", "error", "failed")

/** The R5 self tools (`update_soul`, `update_user`, `update_profile`, `finish_setup`, `set_autonomy`, `set_scope`) and skill tools as chips. */
internal fun selfChipFrom(row: ChatRow): SelfChip? {
    val tool = row.tool ?: return null
    // Nothing has changed before the call is done, or when it was stopped or denied.
    if (tool.status.lowercase() in UNDONE || tool.error != null || toolRefused(tool.output)) return null
    val name = toolName(tool)
    val input = try { CoreJson.parseToJsonElement(tool.input.orEmpty()) as? kotlinx.serialization.json.JsonObject } catch (_: Exception) { null }
    fun str(key: String) = (input?.get(key) as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content?.trim()?.takeIf { it.isNotEmpty() }
    fun skill(verb: String) = Triple((str("name") ?: skillNameIn(tool.output))?.let { "\uD83E\uDDE9 $verb skill: $it" } ?: "\uD83E\uDDE9 $verb a skill", false, true)
    val text = when {
        hasTool(name, "update_soul") -> Triple("\u270f\ufe0f Updated personality", true, false)
        hasTool(name, "update_user") -> Triple("\u270f\ufe0f Updated what it knows about you", true, false)
        hasTool(name, "update_profile") -> Triple(str("name")?.let { "\u270f\ufe0f Renamed to $it" } ?: "\u270f\ufe0f Updated its profile", true, false)
        hasTool(name, "finish_setup") -> Triple("\u2713 Finished setting up", true, false)
        hasTool(name, "set_autonomy") -> Triple("\u270f\ufe0f Autonomy: ${str("level") ?: "changed"}", false, false)
        hasTool(name, "set_scope") -> Triple("\u270f\ufe0f Works across: ${if (str("scope") == "selected") "selected workspaces" else "all workspaces"}", false, false)
        hasTool(name, "create_skill") -> skill("Created")
        hasTool(name, "update_skill") -> skill("Updated")
        hasTool(name, "remove_skill") -> skill("Removed")
        else -> return null
    }
    return SelfChip(row.id, text.first, text.second, row.created_at_ms, text.third)
}

internal fun selfChipsIn(items: List<TranscriptItem>): List<SelfChip> = items.flatMap { item ->
    when (item) {
        is TranscriptItem.Tool -> listOfNotNull(selfChipFrom(item.row))
        is TranscriptItem.ToolGroup -> item.rows.mapNotNull(::selfChipFrom)
        is TranscriptItem.CrewExchange -> item.rows.mapNotNull(::selfChipFrom)
        else -> emptyList()
    }
}

/** R4: the daily budget has no UI on Android; its needs-you cards are not shown either. */
internal fun visibleCard(card: CompanionNeedsYouCard, structured: Boolean = false): Boolean =
    card.kind != "budget" && card.kind != "blocked" && !(structured && card.kind == "decision")

internal fun companionQuestions(cards: List<ChatQuestionCard>, entry: CompanionEntry) = cards.filter {
    it.status == "open" && it.companionId == entry.id &&
        (entry.thread_id.isBlank() || it.contextThread == entry.thread_id)
}

internal fun companionNeeds(cards: CompanionNeedsYouView?, id: String, structured: Boolean): List<CompanionNeedsYouCard> =
    cards?.takeIf { it.companion_id == id || it.companion_id == null }?.cards.orEmpty()
        .filter { (it.companion_id == id || it.companion_id.isEmpty()) && visibleCard(it, structured) }

/** One companion's crew from the all-companion index, newest first. */
internal fun crewOf(index: CompanionCrewIndexView?, companionId: String): List<CompanionCrewEntry> =
    index?.crew.orEmpty().filter { it.companion_id == companionId }.sortedByDescending { it.updated_at_ms }

internal fun crewEntryStatus(entry: CompanionCrewEntry): ChildStatus =
    if (entry.attention == "needs_you") ChildStatus.WaitingApproval else ChildStatus.parse(entry.status) ?: ChildStatus.Idle

/** The companion that started a chat, from the crew index (any companion, not only the active one). */
internal fun companionStartedChat(index: CompanionCrewIndexView?, workspaceId: String, threadId: String): String? =
    index?.crew.orEmpty().firstOrNull { it.host == null && it.thread_id == threadId && it.workspace_id == workspaceId }?.companion_id

/** The tabs of the companion screen, in the mockup's order; Memory, Skills and Crew may scroll into view. */
internal enum class CompanionTab(val label: String) { Chat("Chat"), Needs("Needs you"), Activity("Activity"), Files("Files"), Routines("Routines"), Memory("Memory"), Skills("Skills"), Rules("Rules"), Decisions("Decisions"), Crew("Crew") }

/** Crew rows grouped by workspace label (or the other machine they run on), in first-seen order ("Crew by workspace"). */
internal fun crewByWorkspace(crew: List<CrewRow>, label: (String) -> String): List<Pair<String, List<CrewRow>>> =
    crew.groupBy { it.where(label) }.toList()

/** One crew row, from the crew index or (older hosts) the active companion's links. */
internal data class CrewRow(val key: String, val workspaceId: String, val threadId: String, val title: String, val status: ChildStatus, val atMs: Long = 0,
    /** The other machine the chat runs on; null for the companion's own. */
    val host: CompanionLinkHost? = null) {
    /** Its workspace, or the machine for a chat that runs elsewhere. */
    fun where(label: (String) -> String): String = linkHostLabel(host) ?: label(workspaceId)
}

internal fun crewRows(index: CompanionCrewIndexView?, companionId: String, links: List<CompanionLink>?): List<CrewRow> {
    val fromIndex = crewOf(index, companionId)
    if (index?.loaded == true || fromIndex.isNotEmpty())
        return fromIndex.map { CrewRow("i:${it.workspace_id}:${it.thread_id}", it.workspace_id, it.thread_id, childTitle(it.thread_id, it.title), crewEntryStatus(it), it.updated_at_ms, it.host) }
    return links.orEmpty().map { CrewRow("l:" + it.link_id, it.workspace_id, it.local_thread_id, childTitle(it.local_thread_id, it.title), crewStatus(it), it.updated_at_ms, it.host) }
}

// ---- Bottom bar (phone) ----

/** Companions first (avatar + needs-you badge), then Home, Workspaces, Hosts. */
@Composable
internal fun CompanionsBottomBar(currentTab: String, needsYou: Int, avatar: AvatarSpec, onTab: (String) -> Unit) {
    Surface(color = VerdeColors.Panel, tonalElevation = 0.dp) {
        Row(Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 4.dp, vertical = 2.dp).selectableGroup().testTag(COMPANIONS_BOTTOM_BAR),
            horizontalArrangement = Arrangement.spacedBy(2.dp)) {
            BottomTab("Companions", currentTab == Routes.COMPANIONS, Modifier.weight(1f), badge = needsYou,
                icon = { tint -> CompanionAvatar(avatar, CompanionState.Idle, size = 22.dp, badges = false, still = true) }) { onTab(Routes.COMPANIONS) }
            BottomTab("Home", currentTab == Routes.HOME, Modifier.weight(1f),
                icon = { tint -> Icon(rememberVectorPainter(Icons.Filled.Home), null, tint = tint, modifier = Modifier.size(22.dp)) }) { onTab(Routes.HOME) }
            BottomTab("Workspaces", currentTab == Routes.WORKSPACES, Modifier.weight(1f),
                icon = { tint -> Icon(painterResource(R.drawable.ic_folder), null, tint = tint, modifier = Modifier.size(22.dp)) }) { onTab(Routes.WORKSPACES) }
            BottomTab("Hosts", currentTab == Routes.HOSTS, Modifier.weight(1f),
                icon = { tint -> Icon(painterResource(R.drawable.host_machine), null, tint = tint, modifier = Modifier.size(22.dp)) }) { onTab(Routes.HOSTS) }
        }
    }
}

@Composable
private fun BottomTab(label: String, active: Boolean, modifier: Modifier, badge: Int = 0, icon: @Composable (androidx.compose.ui.graphics.Color) -> Unit, onClick: () -> Unit) {
    val tint = if (active) VerdeColors.AccentHi else VerdeColors.Muted
    Column(modifier.testTag("bottom-tab-$label").heightIn(min = 56.dp).clip(RoundedCornerShape(10.dp))
        .selectable(selected = active, role = Role.Tab, onClick = onClick)
        .nameOnly(if (badge > 0) "$label, ${needsLabel(badge)}" else label, selected = active)
        .padding(vertical = 6.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(2.dp, Alignment.CenterVertically)) {
        Box {
            icon(tint)
            if (badge > 0) Box(Modifier.align(Alignment.TopEnd).offset(x = 8.dp, y = (-4).dp).background(VerdeColors.Warning, CircleShape)
                .padding(horizontal = 5.dp)) {
                Text("$badge", style = MaterialTheme.typography.labelSmall.copy(fontSize = 10.sp), color = VerdeColors.Background)
            }
        }
        Text(label, color = if (active) VerdeColors.AccentHi else VerdeColors.Text, style = MaterialTheme.typography.labelSmall.copy(fontSize = 11.sp),
            maxLines = 1, softWrap = false, overflow = TextOverflow.Ellipsis)
    }
}

// ---- Companions tab ----

/** One card's data, computed by the shell from the companion list, the crew index and needs-you cards. */
internal data class CompanionCardData(
    val entry: CompanionEntry,
    val active: Boolean,
    val state: CompanionState,
    val status: String,
    val needsYou: Int,
    val hostId: String = "",
    val hostLabel: String = "",
    val available: Boolean = true,
)

internal fun unifiedCompanionCards(
    roster: UnifiedCompanionRoster,
    activeHostId: String?,
    activeState: CompanionUiState,
    activeSnapshot: CompanionSnapshot,
    index: CompanionCrewIndexView? = null,
    cards: CompanionNeedsYouView? = null,
): List<CompanionCardData> {
    val activeHostCards = if (activeHostId != null && activeState.hostId == activeHostId) {
        companionCards(activeState, activeSnapshot, roster.entries.firstOrNull { it.hostId == activeHostId }?.workspaces.orEmpty(),
            online = roster.entries.firstOrNull { it.hostId == activeHostId }?.available != false, index = index, cards = cards,
            questions = roster.entries.filter { it.hostId == activeHostId }.mapNotNull { it.questions }.takeIf { it.isNotEmpty() }?.flatten())
            .associateBy { it.entry.id }
    } else emptyMap()
    return roster.entries.map { item ->
        val detailed = if (item.hostId == activeHostId) activeHostCards[item.entry.id] else null
        if (detailed != null) {
            detailed.copy(
                hostId = item.hostId,
                hostLabel = item.hostLabel,
                available = item.available,
                state = if (!item.available) CompanionState.Blocked else detailed.state,
                status = if (!item.available) "Offline · ${detailed.status}" else detailed.status,
            )
        } else {
            val scopeText = companionScopeText(item.entry, item.workspaces)
            val baseStatus = setupNote(item.entry) ?: item.questions?.firstOrNull()?.title ?: companionStatusLine(
                if (item.needsYou > 0) needsLabel(item.needsYou) else null,
                emptyList(),
                scopeText,
            )
            val pose = when {
                !item.available -> CompanionState.Blocked
                item.needsYou > 0 -> CompanionState.Waiting
                else -> CompanionState.Idle
            }
            CompanionCardData(
                entry = item.entry,
                active = item.hostId == activeHostId && item.activeOnHost,
                state = pose,
                status = if (!item.available) "Offline · $baseStatus" else baseStatus,
                needsYou = item.needsYou,
                hostId = item.hostId,
                hostLabel = item.hostLabel,
                available = item.available,
            )
        }
    }
}

internal fun companionCards(state: CompanionUiState, snapshot: CompanionSnapshot, workspaces: List<Workspace>, online: Boolean,
    index: CompanionCrewIndexView? = null, cards: CompanionNeedsYouView? = null,
    questions: List<ChatQuestionCard>? = null): List<CompanionCardData> {
    val active = state.active
    val label = { ws: String -> workspaces.find { it.workspace_id == ws }?.label ?: "a workspace" }
    return state.companions.orEmpty().map { entry ->
        val isActive = entry.id == active?.id
        val crew = crewRows(index, entry.id, if (isActive) snapshot.crew else null)
        val myQuestions = companionQuestions(questions.orEmpty(), entry)
        val myCards = companionNeeds(cards, entry.id, questions != null)
        val counted = if (cards?.loaded == true && cards.companion_id == null) myCards.size else entry.needs_you.toInt()
        val needs = if (questions != null) myQuestions.size + myCards.size
            else maxOf(counted, if (isActive && index == null) snapshot.pulse.needsYou else 0)
        val needsTitle = myCards.firstOrNull()?.let { it.title.ifBlank { it.summary } }?.ifBlank { null }
            ?: crew.firstOrNull { it.status == ChildStatus.WaitingApproval }?.title
            ?: if (isActive && snapshot.asking) snapshot.needs.firstOrNull()?.title?.ifBlank { null } else null
        val working = crew.filter { it.status.running }.map { it.where(label) }
        val done = crew.firstOrNull()?.takeIf { it.status == ChildStatus.Completed }?.title
        val avatarState = when {
            !online -> CompanionState.Blocked
            needs > 0 -> CompanionState.Waiting
            working.isNotEmpty() || (isActive && snapshot.isWorking) -> CompanionState.Working
            done != null -> CompanionState.Done
            else -> CompanionState.Idle
        }
        CompanionCardData(entry, isActive, avatarState,
            setupNote(entry) ?: myQuestions.firstOrNull()?.title ?: companionStatusLine(if (needs > 0) needsTitle ?: needsLabel(needs) else null, working, companionScopeText(entry, workspaces), done), needs)
    }
}

@Composable
internal fun CompanionsTabScreen(
    state: CompanionUiState,
    cards: List<CompanionCardData>,
    onOpen: (String) -> Unit,
    onNew: () -> Unit,
    onSettings: () -> Unit,
    onRetry: () -> Unit,
    onBack: (() -> Unit)? = null,
    roster: UnifiedCompanionRoster? = null,
    onOpenTarget: ((hostId: String, companionId: String) -> Unit)? = null,
    canCreateMore: Boolean = cards.size < MAX_COMPANIONS,
    quickAccess: CompanionQuickAccess? = null,
) {
    val status = if (roster != null) {
        when {
            roster.entries.isNotEmpty() -> CompanionsStatus.Ready
            roster.anyLoading -> CompanionsStatus.Loading
            roster.anySupported -> CompanionsStatus.Ready
            else -> companionsStatus(state.view)
        }
    } else companionsStatus(state.view)
    Column(Modifier.fillMaxSize().testTag(COMPANIONS_TAB_SCREEN)) {
        val sidebarToggle = LocalSidebarToggle.current
        val back = onBack?.takeIf { LocalBackVisible.current != false }
        Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(start = if (sidebarToggle != null || back != null) 4.dp else 16.dp, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically) {
            sidebarToggle?.let { SidebarToggleButton(it) }
            back?.let { IconButton(onClick = it, modifier = Modifier.named("Back")) { Icon(Icons.AutoMirrored.Filled.ArrowBack, null, tint = VerdeColors.Accent) } }
            Text("Companions", Modifier.weight(1f), style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
            LocalNeedsYou.current?.let { NeedsYouButton(it) }
            if (quickAccess != null && roster != null && (roster.entries.isNotEmpty() || quickAccess.pins.isNotEmpty())) QuickAccessEditor(roster, quickAccess)
            IconButton(onClick = onSettings, modifier = Modifier.named("Companion settings")) { Icon(Icons.Filled.Settings, null, tint = VerdeColors.Subtle) }
        }
        when (status) {
            CompanionsStatus.Loading -> Box(Modifier.fillMaxWidth().padding(32.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
            CompanionsStatus.Unsupported, CompanionsStatus.Failed -> Column(Modifier.fillMaxWidth().padding(24.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                SelectionContainer { Text(if (status == CompanionsStatus.Unsupported) "$COMPANIONS_UPDATE_TEXT." else companionError(state.view?.error)) }
                Button(onClick = onRetry, shape = MaterialTheme.shapes.small) { Text("Retry") }
            }
            CompanionsStatus.Ready -> LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                items(cards, key = { if (it.hostId.isNotEmpty()) "${it.hostId}:${it.entry.id}" else it.entry.id }) { card ->
                    CompanionCard(card) {
                        if (onOpenTarget != null && card.hostId.isNotEmpty()) onOpenTarget(card.hostId, card.entry.id)
                        else onOpen(card.entry.id)
                    }
                }
                if (roster != null && roster.offlineHosts.isNotEmpty()) {
                    item(key = "offline-hosts") {
                        val names = roster.offlineHosts.joinToString(", ") { it.label }
                        Text("Offline: $names", Modifier.padding(horizontal = 4.dp, vertical = 2.dp).testTag("companions-offline-note"),
                            style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
                    }
                }
                if (roster != null && roster.anyLoading && cards.isNotEmpty()) {
                    item(key = "loading-hosts") {
                        Text("Syncing other connected devices…", Modifier.padding(horizontal = 4.dp, vertical = 2.dp).testTag("companions-loading-note"),
                            style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
                    }
                }
                item(key = "new") {
                    if (cards.isEmpty()) FirstCompanionCreateCard(onNew)
                    else if (canCreateMore) OutlinedButton(onClick = onNew, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag(COMPANION_NEW),
                        shape = RoundedCornerShape(14.dp)) {
                        Icon(Icons.Filled.Add, null, Modifier.size(18.dp)); Spacer(Modifier.width(6.dp)); Text("New companion")
                    }
                }
            }
        }
    }
}

@Composable
private fun CompanionCard(card: CompanionCardData, onClick: () -> Unit) {
    val e = card.entry
    val tag = if (card.hostId.isNotEmpty()) "companion-card-${card.hostId}-${e.id}" else "companion-card-${e.id}"
    val home = card.hostLabel.takeIf { it.isNotBlank() }
    val description = listOfNotNull(
        e.displayName,
        home,
        "lead".takeIf { e.lead },
        card.status,
        card.needsYou.takeIf { it > 0 }?.let(::needsLabel),
    ).joinToString(", ")
    Row(Modifier.testTag(tag).fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(VerdeColors.PanelAlt)
        .clickable(role = Role.Button, onClickLabel = if (home != null) "Open ${e.displayName} on $home" else "Open ${e.displayName}", onClick = onClick)
        .nameOnly(description)
        .padding(12.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        CompanionAvatar(e.avatar, card.state, size = 46.dp)
        Column(Modifier.weight(1f)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(e.displayName + if (e.lead) " \u2605" else "", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold, maxLines = 1,
                    overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
                if (home != null) {
                    Box(Modifier.clip(RoundedCornerShape(6.dp)).background(VerdeColors.Panel).border(1.dp, VerdeColors.Border, RoundedCornerShape(6.dp))
                        .padding(horizontal = 6.dp, vertical = 1.dp)) {
                        Text(home, style = MaterialTheme.typography.labelSmall, color = VerdeColors.Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                }
                if (card.needsYou > 0) Box(Modifier.background(VerdeColors.Warning, CircleShape).padding(horizontal = 7.dp, vertical = 1.dp)) {
                    Text("${card.needsYou}", style = MaterialTheme.typography.labelSmall, color = VerdeColors.Background)
                }
            }
            Text(card.status, style = MaterialTheme.typography.bodySmall, color = if (card.needsYou > 0) VerdeColors.Warning else VerdeColors.Muted,
                maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
    }
}

@Composable
private fun FirstCompanionCreateCard(onCreate: () -> Unit) {
    Row(Modifier.testTag("companions-create-card").fillMaxWidth().clip(RoundedCornerShape(14.dp)).background(VerdeColors.PanelAlt)
        .clickable(role = Role.Button, onClickLabel = "Create a companion", onClick = onCreate)
        .nameOnly("Create your first companion. A companion works across all your workspaces.").padding(12.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        CompanionAvatar(AvatarSpec(), CompanionState.Thinking, size = 46.dp, badges = false)
        Column(Modifier.weight(1f)) {
            Text("Create your first companion", style = MaterialTheme.typography.titleSmall)
            Text("It works across all your workspaces.", style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
        }
        Text("+ New", style = MaterialTheme.typography.labelLarge, color = VerdeColors.Accent)
    }
}

// ---- Companion screen ----

/**
 * Companion chat header trigger (avatar, name + chevron, host label) and its switcher dropdown
 * listing every companion across paired hosts plus "Add new companion".
 */
@Composable
internal fun CompanionHeaderSwitcher(
    entry: CompanionEntry,
    pose: CompanionState,
    hostLabel: String?,
    showHostLabel: Boolean,
    switcherItems: List<CompanionSwitcherItem>,
    addEnabled: Boolean,
    onSelect: (CompanionSwitcherItem) -> Unit,
    onAddNew: () -> Unit,
    modifier: Modifier = Modifier,
    avatarRing: CompanionAvatarRing = CompanionAvatarRing.`none`,
) {
    val context = LocalContext.current
    val reduced = remember(context) { reducedMotion(context) }
    var switcherOpen by remember { mutableStateOf(false) }
    val switcherLabel = buildString {
        append(entry.displayName)
        if (showHostLabel && !hostLabel.isNullOrBlank()) append(", $hostLabel")
        append(". Switch companion")
    }
    Box(modifier) {
        Row(
            Modifier
                .heightIn(min = CHAT_HEADER_HEIGHT)
                .clip(RoundedCornerShape(10.dp))
                .clickable(role = Role.Button, onClickLabel = "Switch companion") { switcherOpen = true }
                .pointerHoverIcon(PointerIcon.Hand)
                .testTag("companion-switcher-trigger")
                .named(switcherLabel)
                .padding(end = 4.dp),
            verticalAlignment = Alignment.Top,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            // The same slot and face as the companion's button in a chat's header.
            Box(Modifier.width(48.dp).height(CHAT_HEADER_HEIGHT), contentAlignment = Alignment.Center) {
                CompanionHeaderFace(entry.avatar, pose, border = VerdeColors.Border, Modifier.testTag(COMPANION_HEADER_FACE),
                    description = companionAvatarLabel(entry.displayName, entry.avatarLook, pose), badges = true) {
                    when {
                        avatarRing == CompanionAvatarRing.`needs_you` -> NeedsYouRing(Modifier.testTag(COMPANION_HEADER_RING_NEEDS_YOU))
                        avatarRing == CompanionAvatarRing.`working` -> RunningRing(reduced, Modifier.testTag(COMPANION_HEADER_RING_WORKING))
                        pose == CompanionState.Working -> RunningRing(reduced)
                    }
                }
            }
            Column(Modifier.weight(1f, fill = false).align(Alignment.CenterVertically).padding(vertical = 4.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(
                        entry.displayName + if (entry.lead) " \u2605" else "",
                        style = MaterialTheme.typography.titleLarge,
                        fontWeight = FontWeight.Bold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    Icon(
                        Icons.Filled.KeyboardArrowDown,
                        contentDescription = null,
                        tint = VerdeColors.Muted,
                        modifier = Modifier.size(18.dp).testTag("companion-switcher-chevron"),
                    )
                }
                if (showHostLabel && !hostLabel.isNullOrBlank()) {
                    Text(
                        hostLabel,
                        Modifier.semantics(mergeDescendants = true) {}.testTag("companion-home-host"),
                        style = MaterialTheme.typography.labelSmall,
                        color = VerdeColors.Muted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                setupNote(entry)?.let { Text(it, Modifier.semantics(mergeDescendants = true) {}.testTag("companion-setup-note"), style = MaterialTheme.typography.labelSmall, color = VerdeColors.Accent, maxLines = 1,
                    overflow = TextOverflow.Ellipsis) }
            }
        }
        DropdownMenu(
            expanded = switcherOpen,
            onDismissRequest = { switcherOpen = false },
            modifier = Modifier.testTag("companion-switcher-menu"),
        ) {
            LiveOverMenu()
            switcherItems.forEach { item ->
                DropdownMenuItem(
                    text = {
                        Column {
                            Text(
                                item.displayName + if (item.lead) " \u2605" else "",
                                fontWeight = if (item.isCurrent) FontWeight.SemiBold else FontWeight.Normal,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            if (item.subtitle.isNotBlank()) {
                                Text(
                                    item.subtitle,
                                    style = MaterialTheme.typography.bodySmall,
                                    color = VerdeColors.Muted,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                    },
                    leadingIcon = {
                        Box(Modifier.size(32.dp), contentAlignment = Alignment.Center) {
                            when (item.avatarRing) {
                                CompanionAvatarRing.`needs_you` -> NeedsYouRing(Modifier.testTag("companion-switcher-ring-${item.hostId}-${item.companionId}-needs-you"))
                                CompanionAvatarRing.`working` -> RunningRing(reduced, Modifier.testTag("companion-switcher-ring-${item.hostId}-${item.companionId}-working"))
                                CompanionAvatarRing.`none` -> Unit
                            }
                            CompanionAvatar(item.avatar, item.avatarState, size = 26.dp, badges = false, still = true)
                        }
                    },
                    trailingIcon = if (item.isCurrent) ({
                        Icon(Icons.Filled.Check, contentDescription = "Current companion", tint = VerdeColors.Accent, modifier = Modifier.size(18.dp))
                    }) else null,
                    modifier = Modifier.testTag("companion-switcher-item-${item.hostId}-${item.companionId}"),
                    onClick = {
                        switcherOpen = false
                        onSelect(item)
                    },
                )
            }
            HorizontalDivider()
            DropdownMenuItem(
                text = { Text("Add new companion", color = if (addEnabled) VerdeColors.Accent else VerdeColors.Muted) },
                leadingIcon = { Icon(Icons.Filled.Add, contentDescription = null, tint = if (addEnabled) VerdeColors.Accent else VerdeColors.Muted) },
                enabled = addEnabled,
                modifier = Modifier.testTag("companion-switcher-add"),
                onClick = {
                    switcherOpen = false
                    onAddNew()
                },
            )
        }
    }
}

/**
 * The full companion screen: back, avatar, name (★ for the lead), ⋯ (Works across, Edit, …); tabs.
 * R3/R4: the "↔ scope" pill shows only with the "Show workspace scope in companion header" pref. Opening it makes this companion the active one, so the bubble, crew and
 * conversation follow it.
 */
@Composable
internal fun CompanionScreen(
    id: String,
    companion: CompanionModel,
    browse: BrowseState,
    snapshot: CompanionSnapshot,
    transcript: TranscriptModel?,
    voice: CompanionVoice?,
    onBack: () -> Unit,
    onOpenChat: (workspaceId: String, threadId: String) -> Unit,
    onCitation: (workspaceId: String, citation: FileCitation) -> Unit,
    onMention: (MentionRef) -> Unit = {},
    onEdit: () -> Unit,
    onNewCompanion: (() -> Unit)? = null,
    onRoutines: () -> Unit,
    /** Real-time voice, when the shell has it: Live's button, its full view (from the call bar) and a failed call's card. */
    live: LiveVoice? = null,
    liveStarting: Boolean = false,
    onLive: () -> Unit = {},
    liveExpanded: Boolean = false,
    onLiveExpanded: (Boolean) -> Unit = {},
    onLiveSettings: () -> Unit = {},
    onRetry: () -> Unit = companion::refresh,
    onHosts: () -> Unit = {},
    hostId: String = "",
    hostLabelOverride: String? = null,
    hostRevoked: Boolean = false,
    hostMissing: Boolean = false,
    showHostLabel: Boolean = false,
    fallbackEntry: CompanionEntry? = null,
    device: DeviceProjection? = null,
    roster: UnifiedCompanionRoster? = null,
    onSwitchCompanion: ((hostId: String, companionId: String) -> Unit)? = null,
    canAddCompanion: Boolean? = null,
    manage: ManageModel? = null,
) {
    val state by companion.state.collectAsState()
    val index by companion.crewIndex.collectAsState()
    // Open: the roster and crew refresh faster, as they did for the companion sheet.
    DisposableEffect(companion) {
        companion.setSheetOpen(true)
        onDispose { companion.setSheetOpen(false) }
    }
    val liveUi = live?.ui?.collectAsState()?.value
    val liveSupported = live?.voice?.collectAsState()?.value?.supported != false
    val cards by companion.needsYouCards.collectAsState()
    val hostMatches = hostId.isEmpty() || (state.hostId == hostId && browse.hostId == hostId)
    val entry = if (!hostRevoked && !hostMissing) {
        (if (hostMatches) state.companions?.firstOrNull { it.id == id } else null) ?: fallbackEntry
    } else null
    LaunchedEffect(hostId, id, entry?.workspace_id, entry?.thread_id, hostMatches) {
        if (!hostMatches || entry == null) return@LaunchedEffect
        if (state.active?.id != id) companion.switchTo(id)
        if (index?.loaded != true && index?.loading != true) companion.refreshCrewIndex()
        val crewView = state.view?.crew
        if (entry.thread_id.isNotEmpty() && (crewView == null || (!crewView.loaded && !crewView.loading) ||
                crewView.workspace_id != entry.workspace_id || crewView.thread_id != entry.thread_id)) {
            companion.refreshCrew(entry.workspace_id, entry.thread_id)
        }
        // Read for every companion: the panel is one per host, and Needs you counts them all.
        if (cards?.companion_id != null || cards?.loaded != true) companion.refreshNeedsYou(null)
        // `chat_opened` times place the crew pills in the conversation.
        val act = companion.activity.value
        if (act?.companion_id != id || act.loaded != true) companion.refreshActivity(id)
    }
    val host = browse.host
    val online = hostMatches && host?.phase == "ready" && browse.networkAvailable
    val hostLabel = hostLabelOverride ?: browse.row?.saved?.label ?: host?.label
    if (hostRevoked || hostMissing) {
        Column(Modifier.fillMaxSize().statusBarsPadding().padding(24.dp).testTag("companion-host-unavailable"), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                LocalSidebarToggle.current?.let { SidebarToggleButton(it) }
                if (LocalBackVisible.current != false) IconButton(onClick = onBack, modifier = Modifier.named("Back")) {
                    Icon(Icons.AutoMirrored.Filled.ArrowBack, null)
                }
            }
            SelectionContainer {
                Text(
                    if (hostRevoked) "Access to ${hostLabel ?: "this device"} was revoked. Re-pair to continue."
                    else "${hostLabel ?: "This device"} is no longer connected.",
                )
            }
            Button(onClick = onHosts, shape = MaterialTheme.shapes.small) { Text("Manage devices") }
        }
        return
    }
    if (entry == null) {
        Column(Modifier.fillMaxSize().statusBarsPadding().padding(24.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                LocalSidebarToggle.current?.let { SidebarToggleButton(it) }
                if (LocalBackVisible.current != false) IconButton(onClick = onBack, modifier = Modifier.named("Back")) {
                    Icon(Icons.AutoMirrored.Filled.ArrowBack, null)
                }
            }
            val unreachable = hostMatches && (!online || (host?.connection_notice == true && host.connection in setOf("failed", "reconnecting", "offline")))
            if (hostMatches && state.companions == null && (unreachable || state.view?.error != null)) {
                Text(if (hostLabel != null && unreachable) "Can't reach $hostLabel." else companionError(state.view?.error))
                Button(onClick = onRetry, shape = MaterialTheme.shapes.small) { Text("Retry") }
            } else {
                Text(if (!hostMatches || state.companions == null) "Loading…" else "This companion was removed.")
            }
        }
        return
    }
    val workspaces = browse.workspaces?.items.orEmpty()
    // While the phone switches computers, the old one's companion can have the same id.
    val isActive = hostMatches && state.active?.id == id
    val crew = crewRows(index.takeIf { hostMatches }, id, if (isActive) snapshot.crew else null)
    val working = crew.count { it.status.running }
    val structured = (device?.view ?: host.takeIf { hostMatches }).supportsQuestions()
    val questions = companionQuestions(device?.questions.orEmpty(), entry)
    val myCards = companionNeeds(cards.takeIf { hostMatches }, id, structured)
    val needs = if (structured || cards?.loaded == true) questions.size + myCards.size else entry.needs_you.toInt()
    val pose = when {
        !online -> CompanionState.Blocked
        needs > 0 -> CompanionState.Waiting
        working > 0 || (isActive && snapshot.isWorking) -> CompanionState.Working
        else -> CompanionState.Idle
    }
    var tab by rememberSaveable(id) { mutableStateOf(CompanionTab.Chat) }
    val details = device?.inbox?.context?.collectAsState()?.value
    LaunchedEffect(details, id) {
        if (details?.companionId == id) tab = CompanionTab.Chat
    }
    // A "Using skill" chip: the Skills tab takes the request from here. A Memory draft stays in the model.
    LaunchedEffect(companion.skillRequest, id) {
        if (companion.skillRequest?.companionId == id) tab = CompanionTab.Skills
    }
    // R9: an older host refuses both rules and commitments; the Rules tab then disappears.
    val rulesView by companion.rules.collectAsState()
    val commitmentsView by companion.commitments.collectAsState()
    val noRules = rulesHidden(rulesView?.takeIf { it.companion_id == id }, commitmentsView?.takeIf { it.companion_id == id })
    val tabs = CompanionTab.entries.filter { it != CompanionTab.Rules || !noRules }
    LaunchedEffect(id, hostMatches) {
        if (!hostMatches) return@LaunchedEffect
        if (rulesView?.companion_id != id) companion.loadRules(id)
        if (commitmentsView?.companion_id != id) companion.loadCommitments(id)
    }
    if (tab !in tabs) tab = CompanionTab.Chat
    var menu by remember { mutableStateOf(false) }
    var scoping by rememberSaveable { mutableStateOf(false) }
    var confirmDelete by rememberSaveable { mutableStateOf(false) }
    val matchedViewCrew = state.view?.crew.takeIf { hostMatches }
    val matchedCrewIndex = index.takeIf { hostMatches }
    val activeCrew = companionCrewFor(entry, matchedViewCrew, matchedCrewIndex)
    val headerAvatarRing = companionAvatarRing(entry.id, entry.workspace_id, entry.thread_id, matchedViewCrew, matchedCrewIndex)
    val switcherItems = remember(roster, hostId, entry, hostLabel, state.companions, online, matchedViewCrew, matchedCrewIndex) {
        buildCompanionSwitcherItems(
            roster = roster,
            currentHostId = hostId,
            currentEntry = entry,
            currentHostLabel = hostLabel,
            fallbackCompanions = state.companions.orEmpty(),
            currentAvailable = online,
            activeCrew = matchedViewCrew,
            crewIndex = matchedCrewIndex,
        )
    }
    val addEnabled = onNewCompanion != null && (canAddCompanion ?: (state.canEdit && (state.companions?.size ?: 0) < MAX_COMPANIONS))
    // Activity rows carry no machine: a workspace only a remote crew chat has reads as that machine.
    fun label(ws: String) = workspaces.find { it.workspace_id == ws }?.label
        ?: crew.firstOrNull { it.host != null && it.workspaceId == ws }?.let { linkHostLabel(it.host) } ?: "Workspace"
    var findFocus by remember(transcript) { mutableIntStateOf(0) }
    val findFlow = remember(transcript) { transcript?.state?.map { it.thread?.find }?.distinctUntilChanged() }
    val find = findFlow?.collectAsState(initial = null)?.value
    val covered = LocalAppLocked.current
    val openFind: (() -> Unit)? = transcript?.let { chat -> { chat.openFind(); findFocus += 1 } }
    Column(Modifier.fillMaxSize().testTag(COMPANION_SCREEN).chatFindKeys(
        active = find?.active == true,
        open = { openFind?.invoke() },
        close = { transcript?.closeFind() },
        enabled = tab == CompanionTab.Chat && !covered && transcript != null,
        step = { transcript?.stepFind(it) },
    )) {
        Row(Modifier.fillMaxWidth().statusBarsPadding().heightIn(min = CHAT_HEADER_HEIGHT).padding(end = 4.dp), verticalAlignment = Alignment.Top) {
          Row(Modifier.heightIn(min = CHAT_HEADER_HEIGHT), verticalAlignment = Alignment.CenterVertically) {
            LocalSidebarToggle.current?.let { SidebarToggleButton(it) }
            // Beside the list on a fold the list is the way back from a first screen, as for any chat.
            if (LocalBackVisible.current != false) IconButton(onClick = onBack, modifier = Modifier.named("Back")) {
                Icon(Icons.AutoMirrored.Filled.ArrowBack, null, tint = VerdeColors.Accent)
            }
          }
            CompanionHeaderSwitcher(
                entry = entry,
                pose = pose,
                hostLabel = hostLabel,
                showHostLabel = showHostLabel,
                switcherItems = switcherItems,
                addEnabled = addEnabled,
                onSelect = { item ->
                    if (!item.isCurrent) {
                        if (onSwitchCompanion != null) {
                            onSwitchCompanion(item.hostId, item.companionId)
                        } else if (item.hostId.isEmpty() || item.hostId == hostId) {
                            companion.switchTo(item.companionId)
                        }
                    }
                },
                onAddNew = { onNewCompanion?.invoke() },
                modifier = Modifier.weight(1f),
                avatarRing = headerAvatarRing,
            )
          Row(Modifier.heightIn(min = CHAT_HEADER_HEIGHT).padding(start = 8.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            val find = openFind.takeIf { tab == CompanionTab.Chat }
            val findInMenu = findInMenu()
            if (!findInMenu) find?.let { ChatFindButton(it) }
            LocalCompanionHeader.current?.takeIf { it.favoriteHost != null }?.let { CompanionHeaderButton(it) }
            LocalNeedsYou.current?.let { NeedsYouButton(it) }
            if (live != null) {
                val liveState = companionLiveButtonState(liveUi, liveStarting && isActive, liveSupported, online, isActive)
                CompanionLiveButton(liveState, entry.displayName, hostLabel, onClick = {
                    voice?.clearError(); transcript?.composer?.clearNotice(); onLive()
                })
            }
            Box {
                IconButton(onClick = { menu = true }, modifier = Modifier.named("More for ${entry.displayName}")) { Icon(Icons.Filled.MoreVert, null) }
                DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                    LiveOverMenu()
                    if (findInMenu) find?.let { open -> DropdownMenuItem(text = { Text("Find in chat") }, onClick = { menu = false; open() }) }
                    DropdownMenuItem(text = { Text("Works across: ${scopeLabel(entry)}\u2026") }, enabled = state.canEdit,
                        modifier = Modifier.testTag("companion-menu-scope"), onClick = { menu = false; scoping = true })
                    DropdownMenuItem(text = { Text("Edit\u2026") }, onClick = { menu = false; onEdit() })
                    if (onNewCompanion != null) {
                        DropdownMenuItem(text = { Text("New companion") },
                            enabled = addEnabled,
                            modifier = Modifier.testTag("companion-menu-new"),
                            onClick = { menu = false; onNewCompanion() })
                    }
                    DropdownMenuItem(text = { Text(if (entry.lead) "Remove lead" else "Make lead") }, enabled = state.canEdit,
                        modifier = Modifier.testTag("companion-lead-toggle"),
                        onClick = { menu = false; if (entry.lead) companion.removeLead(entry.id) else companion.makeLead(entry.id) })
                    DropdownMenuItem(text = { Text("Delete…", color = MaterialTheme.colorScheme.error) }, enabled = state.canEdit,
                        onClick = { menu = false; confirmDelete = true })
                }
            }
          }
        }
        if (companionArtPrefs().headerScope) Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 2.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Pill(scopePillText(entry), "companion-scope-pill", onClick = { scoping = true }, enabled = state.canEdit)
        }
        // Tabs: Chat · Needs you · More ▾, so nothing clips at any width (740dp included); the rest are in More.
        val more = tabs.filter { it != CompanionTab.Chat && it != CompanionTab.Needs }
        var moreOpen by remember { mutableStateOf(false) }
        TabRow(selectedTabIndex = if (tab in more) 2 else tabs.indexOf(tab).coerceIn(0, 1), containerColor = VerdeColors.Background,
            modifier = Modifier.testTag("companion-tabs")) {
            listOf(CompanionTab.Chat, CompanionTab.Needs).forEach { t ->
                val count = if (t == CompanionTab.Needs) needs else 0
                Tab(selected = tab == t, onClick = { tab = t }, modifier = Modifier.testTag("companion-tab-${t.name}"),
                    text = { Text(if (count > 0) "${t.label} $count" else t.label, maxLines = 1, overflow = TextOverflow.Ellipsis) })
            }
            Box {
                Tab(selected = tab in more, onClick = { moreOpen = true }, modifier = Modifier.testTag("companion-tab-More"),
                    text = { Text((if (tab in more) tab.label else "More") + " \u25BE", maxLines = 1, overflow = TextOverflow.Ellipsis) })
                DropdownMenu(expanded = moreOpen, onDismissRequest = { moreOpen = false }) {
                    LiveOverMenu()
                    more.forEach { t ->
                        DropdownMenuItem(text = { Text(t.label) }, modifier = Modifier.testTag("companion-tab-${t.name}"),
                            trailingIcon = if (tab == t) ({ Icon(Icons.Filled.Check, null, Modifier.size(18.dp)) }) else null,
                            onClick = { moreOpen = false; tab = t })
                    }
                    HorizontalDivider()
                    DropdownMenuItem(text = { Text("Companion settings") }, enabled = state.canEdit, onClick = { moreOpen = false; onEdit() })
                }
            }
        }
        val hasTranscript = tab == CompanionTab.Chat && transcript != null && !(isActive && liveUi?.active == true && liveExpanded)
        Box(Modifier.weight(1f).fillMaxWidth().then(if (hasTranscript) Modifier else Modifier.liveBarAnchor())) {
            when (tab) {
                CompanionTab.Chat -> Column(Modifier.fillMaxSize()) {
                    // Crew pills, Remembered chips and cards sit among the messages, at their time.
                    val inline = rememberCompanionInlines(companion, entry, crew, myCards, ::label, onOpenChat, onMemory = { tab = CompanionTab.Memory },
                        onRules = { tab = CompanionTab.Rules }, ruleLabels = RuleLabels.of(workspaces), onSkills = { tab = CompanionTab.Skills })
                    // S9: a failed call explains itself here and offers its repair.
                    if (live != null && isActive && liveUi?.phase == LivePhase.Failed) LiveFailureCard(liveUi,
                        onSettings = { live.dismissError(); onLiveSettings() }, onRetry = onLive, onClose = live::dismissError)
                    // The call bar's companion, dots or captions open Live's full view in place of the conversation.
                    if (live != null && isActive && liveUi?.active == true && liveExpanded) {
                        LivePanel(live, entry.name.ifBlank { "your companion" }, onCollapse = { onLiveExpanded(false) })
                    } else if (transcript != null) {
                        CoreChatFindBar(transcript, find, findFocus)
                        val known = remember(workspaces) { workspaces.flatMap { it.threads } }
                        CompanionConversation(transcript, entry, known, voice, onBrain = onEdit, onCitation = { onCitation(entry.workspace_id, it) },
                            onOpenThread = { childId -> onOpenChat(known.find { it.thread_id == childId }?.workspace_id ?: entry.workspace_id, childId) },
                            onMention = onMention, inline = inline,
                            onSelection = { choice, picked -> companion.persistBrain(entry, choice, transcript.composer.takeIf { picked }) }, onRetry = onRetry, onHosts = onHosts,
                            crew = activeCrew, onOpenCrewChat = onOpenChat,
                            workspaceLabels = remember(workspaces) { workspaceLabels(workspaces) })
                    } else Column(Modifier.fillMaxSize().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically)) {
                        if (!online || state.view?.can_edit != true) {
                            Text(if (hostLabel != null) "Can't reach $hostLabel." else "${entry.displayName} will be ready when the host is reachable.",
                                color = VerdeColors.Muted)
                            Button(onClick = onRetry, shape = MaterialTheme.shapes.small) { Text("Retry") }
                        } else {
                            CircularProgressIndicator()
                            Text(if (entry.thread_id.isEmpty()) "Waking ${entry.displayName}…" else "Loading the conversation…", color = VerdeColors.Muted)
                        }
                    }
                }
                CompanionTab.Needs -> NeedsTab(companion, entry, myCards, cards, if (isActive) snapshot else null, ::label,
                    onOpenChat, questions, device?.inbox, structured)
                CompanionTab.Activity -> ActivityTab(companion, entry, if (isActive) snapshot.activity else emptyList(), ::label, onOpenChat)
                CompanionTab.Files -> FilesTab(companion, entry, hostId.ifEmpty { browse.hostId.orEmpty() }, online,
                    LocalMediaPreviews.current?.devices.orEmpty()) { onCitation(entry.workspace_id, it) }
                CompanionTab.Routines -> RoutinesTab(
                    companion = companion,
                    manage = manage,
                    browse = browse,
                    entry = entry,
                    onOpenChat = onOpenChat,
                    onManage = onRoutines,
                )
                CompanionTab.Memory -> MemoryTab(companion, entry)
                CompanionTab.Skills -> SkillsTab(companion, entry)
                CompanionTab.Rules -> RulesTab(companion, entry, workspaces, onOpenChat)
                CompanionTab.Decisions -> DecisionsTab(companion, entry, workspaces,
                    supported = (device?.view ?: host.takeIf { hostMatches }).supportsDelegation(), online = online, onOpenChat = onOpenChat)
                CompanionTab.Crew -> CrewTab(crew, ::label, onOpenChat)
            }
        }
    }
    if (scoping) ScopeDialog(entry, workspaces.filter { it.workspace_id != COMPANIONS_WORKSPACE_ID }, onDismiss = { scoping = false }) { patch ->
        scoping = false
        companion.update(entry.id, patch)
    }
    if (confirmDelete) AlertDialog(onDismissRequest = { confirmDelete = false }, title = { LiveOverModal(); Text("Delete ${entry.displayName}?") },
        text = { Text("${entry.displayName}, its conversation and its memory are deleted from the host. You can't undo this.") },
        confirmButton = { TextButton(onClick = { confirmDelete = false; companion.remove(entry.id, onSaved = onBack) }) {
            Text("Delete", color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton(onClick = { confirmDelete = false }) { Text("Cancel") } })
}

@Composable
private fun Pill(text: String, tag: String, enabled: Boolean = true, onClick: () -> Unit) {
    val warn = false
    Box(Modifier.testTag(tag).heightIn(min = 36.dp).clip(CircleShape).background(if (warn) VerdeColors.WarningPanel else VerdeColors.PanelAlt, CircleShape)
        .border(1.dp, if (warn) VerdeColors.Warning else VerdeColors.Border, CircleShape).clickable(enabled = enabled, role = Role.Button, onClick = onClick)
        .nameOnly(text).padding(horizontal = 12.dp, vertical = 6.dp), contentAlignment = Alignment.Center) {
        Text(text, style = MaterialTheme.typography.labelMedium, color = if (warn) VerdeColors.Warning else VerdeColors.Text, maxLines = 1)
    }
}

@Composable
private fun statusColor(status: ChildStatus) = when {
    status == ChildStatus.Failed || status == ChildStatus.Blocked -> VerdeColors.Danger
    status.needsYou -> VerdeColors.Warning
    status.running -> VerdeColors.Accent
    status == ChildStatus.Completed -> androidx.compose.ui.graphics.Color(0xFF5AA9FF)
    else -> VerdeColors.Subtle
}

/** Crew pills above the chat: workspace chip, title, status dot. */
@Composable
internal fun CrewPills(crew: List<CrewRow>, label: (String) -> String, onOpen: (CrewRow) -> Unit) {
    Column(Modifier.fillMaxWidth().heightIn(max = 140.dp).verticalScroll(rememberScrollState()).padding(horizontal = 12.dp, vertical = 4.dp)
        .testTag("companion-crew-pills"), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        crew.forEach { row ->
            Row(Modifier.fillMaxWidth().heightIn(min = 40.dp).clip(RoundedCornerShape(10.dp)).background(VerdeColors.PanelAlt)
                .clickable(role = Role.Button, onClickLabel = "Open chat") { onOpen(row) }
                .nameOnly("${row.where(label)}, ${row.title}, ${row.status.label}").padding(horizontal = 10.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(row.where(label), Modifier.background(VerdeColors.PanelMuted, RoundedCornerShape(6.dp)).padding(horizontal = 6.dp, vertical = 1.dp),
                    style = MaterialTheme.typography.labelSmall, maxLines = 1)
                Text(row.title, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                StatusPip(statusColor(row.status), null, active = row.status.running, size = 8.dp)
            }
        }
    }
}

@Composable
private fun Note(text: String) {
    Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.TopStart) {
        SelectionContainer { Text(text, color = VerdeColors.Muted, style = MaterialTheme.typography.bodyMedium) }
    }
}

@Composable
private fun LinkRow(title: String, where: String, color: androidx.compose.ui.graphics.Color, running: Boolean, onClick: (() -> Unit)?) {
    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).then(if (onClick != null) Modifier.clickable(onClickLabel = "Open chat", onClick = onClick) else Modifier)
        .nameOnly("$title, $where").padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        StatusPip(color, null, active = running, size = 8.dp)
        Text(title, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium, maxLines = 2, overflow = TextOverflow.Ellipsis)
        Text(where, style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle, maxLines = 1)
    }
}

/** Shared human questions and the companion's protected requests. */
@Composable
private fun NeedsTab(companion: CompanionModel, entry: CompanionEntry, cards: List<CompanionNeedsYouCard>, view: CompanionNeedsYouView?,
    snapshot: CompanionSnapshot?, label: (String) -> String, onOpenChat: (String, String) -> Unit,
    questions: List<ChatQuestionCard>, inbox: QuestionInbox?, structured: Boolean) {
    val state by companion.state.collectAsState()
    val now = rememberListNow(false)
    val enabled = state.canEdit
    if (!structured && questions.isEmpty() && (view == null || view.error != null && !view.loaded)) {
        // Older hosts: what the active companion's crew and the machine's attention say.
        val needs = snapshot?.needs.orEmpty()
        val crew = snapshot?.crew.orEmpty().filter { crewStatus(it) == ChildStatus.WaitingApproval }
        if (needs.isEmpty() && crew.isEmpty()) return Note("Nothing needs you right now.")
        LazyColumn(Modifier.fillMaxSize().testTag("companion-needs")) {
            items(needs, key = { "p:" + it.id }) { pane ->
                LinkRow(pane.title.ifBlank { "Chat" }, label(pane.workspace_id), VerdeColors.Warning, false) { pane.thread_id?.let { onOpenChat(pane.workspace_id, it) } }
            }
            items(crew, key = { "l:" + it.link_id }) { link ->
                LinkRow(childTitle(link.local_thread_id, link.title), linkHostLabel(link.host) ?: label(link.workspace_id), statusColor(crewStatus(link)), false) {
                    onOpenChat(link.workspace_id, link.local_thread_id)
                }
            }
        }
        return
    }
    if (cards.isEmpty() && questions.isEmpty()) return Note(if (view?.loading == true && !view.loaded) "Loading…" else "Nothing needs you right now.")
    LazyColumn(Modifier.fillMaxSize().testTag("companion-needs"), contentPadding = PaddingValues(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (inbox != null) items(questions, key = { "question:" + it.id }) { card -> InboxQuestion(inbox, card, place = questionPlace(card, null, now)) }
        items(cards, key = { it.kind + ":" + it.id }) { card ->
            NeedsCard(card, entry, label, enabled, onOpenChat,
                onRoutine = { approve -> companion.resolveRoutine(entry.id, card.schedule_id, approve) },
                onAccess = { action -> companion.resolveAccess(entry.id, card.request_id, action) },
                onSelfChange = { approve -> companion.resolveSelfChange(entry.id, card.request_id, approve) },
                onDecision = { action, snoozeMs -> companion.updateDecision(entry.id, card.decision_id.ifEmpty { card.id }, action, snoozeMs) })
        }
    }
}

/** Title for a needs-you card, by kind. */
internal fun needsCardTitle(card: CompanionNeedsYouCard, name: String, workspace: String): String = when (card.kind) {
    "approval" -> "Approve: " + card.title.ifBlank { card.summary.ifBlank { "a command" } }
    "routine_proposal" -> "$name proposes a routine: " + card.title.ifBlank { card.summary }
    "workspace_request" -> "$name wants a new workspace: $workspace"
    "self_change" -> "$name asks to " + card.title.ifBlank { card.summary.ifBlank { "change its settings" } }.replaceFirstChar { it.lowercase() }
    "decision" -> "Decision: " + card.title.ifBlank { card.summary.ifBlank { "Needs your decision" } }
    "blocked" -> "Blocked: " + card.title.ifBlank { card.summary.ifBlank { "a chat" } }
    else -> card.title.ifBlank { card.summary.ifBlank { card.kind } }
}

@Composable
internal fun NeedsCard(card: CompanionNeedsYouCard, entry: CompanionEntry, label: (String) -> String, enabled: Boolean,
    onOpenChat: (String, String) -> Unit, onRoutine: (Boolean) -> Unit, onAccess: (String) -> Unit, onSelfChange: (Boolean) -> Unit = {},
    onDecision: (String, Long?) -> Unit = { _, _ -> }) {
    val name = entry.displayName
    val ws = linkHostLabel(card.host.takeIf { card.thread_id.isNotEmpty() }) ?: card.workspace_id.takeIf { it.isNotEmpty() }?.let(label) ?: ""
    Column(Modifier.testTag("needs-card-${card.kind}").fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(VerdeColors.PanelAlt)
        .border(1.dp, VerdeColors.Warning.copy(alpha = .5f), RoundedCornerShape(12.dp)).padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        SelectionContainer {
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(needsCardTitle(card, name, ws), style = MaterialTheme.typography.titleSmall)
                card.summary.takeIf { it.isNotBlank() && it != card.title }?.let { Text(it, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted) }
                if (card.kind == "decision") {
                    val detail = card.reason.ifBlank { listOfNotNull(card.waiting_on.takeIf { it.isNotBlank() }?.let { "Waiting: $it" }, card.relevance.takeIf { it.isNotBlank() }).joinToString(" · ") }
                    if (detail.isNotBlank()) Text(detail, style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
                }
                if (ws.isNotEmpty() && card.kind != "workspace_request") Text(ws, style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
            }
        }
        Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            when (card.kind) {
                "self_change" -> {
                    Button(onClick = { onSelfChange(true) }, enabled = enabled, shape = MaterialTheme.shapes.small) { Text("Approve") }
                    OutlinedButton(onClick = { onSelfChange(false) }, enabled = enabled, shape = MaterialTheme.shapes.small) { Text("Deny") }
                }
                "routine_proposal" -> {
                    Button(onClick = { onRoutine(true) }, enabled = enabled, shape = MaterialTheme.shapes.small) { Text("Approve") }
                    OutlinedButton(onClick = { onRoutine(false) }, enabled = enabled, shape = MaterialTheme.shapes.small) { Text("Deny") }
                }
                "workspace_request" -> {
                    Button(onClick = { onAccess("allow_once") }, enabled = enabled, shape = MaterialTheme.shapes.small) { Text("Allow once") }
                    OutlinedButton(onClick = { onAccess("add") }, enabled = enabled, shape = MaterialTheme.shapes.small) { Text("Add to $name's workspaces") }
                    TextButton(onClick = { onAccess("deny") }, enabled = enabled) { Text("Deny") }
                }
                "decision" -> {
                    if (card.thread_id.isNotEmpty() && card.workspace_id.isNotEmpty())
                        Button(onClick = { onOpenChat(card.workspace_id, card.thread_id) }, shape = MaterialTheme.shapes.small) { Text("Open") }
                    OutlinedButton(onClick = { onDecision("snooze", 2 * 60 * 60 * 1000L) }, enabled = enabled, shape = MaterialTheme.shapes.small) { Text("Snooze") }
                    TextButton(onClick = { onDecision("dismiss", null) }, enabled = enabled) { Text("Dismiss") }
                }
                else -> if (card.thread_id.isNotEmpty() && card.workspace_id.isNotEmpty())
                    Button(onClick = { onOpenChat(card.workspace_id, card.thread_id) }, shape = MaterialTheme.shapes.small) { Text("Open") }
            }
        }
    }
}

/** "chat_opened" → "Opened a chat", etc. */
internal fun activityKindLabel(kind: String): String = when (kind) {
    "chat_opened" -> "Opened a chat"
    "crew_result" -> "Crew finished"
    "routine_run" -> "Routine ran"
    "approval_requested" -> "Asked for approval"
    "approval_resolved" -> "Approval resolved"
    "wake" -> "Woke up"
    "error" -> "Error"
    else -> kind.replace('_', ' ').replaceFirstChar { it.uppercase() }
}

@Composable
private fun ActivityTab(companion: CompanionModel, entry: CompanionEntry, fallback: List<CompanionActivity>, label: (String) -> String,
    onOpenChat: (String, String) -> Unit) {
    val view by companion.activity.collectAsState()
    LaunchedEffect(entry.id) { companion.refreshActivity(entry.id) }
    val mine = view?.takeIf { it.companion_id == entry.id }
    val now = rememberNow(false)
    when {
        mine != null && mine.loaded -> if (mine.events.isEmpty()) Note("No activity yet.") else
            LazyColumn(Modifier.fillMaxSize().testTag("companion-activity")) {
                // Two events can be alike in every field, and a repeated key stops the app.
                itemsIndexed(mine.events, key = { i, e -> "$i:${e.ts_ms}:${e.kind}" }) { _, e ->
                    val open = if (e.thread_id.isNotEmpty() && e.workspace_id.isNotEmpty()) ({ onOpenChat(e.workspace_id, e.thread_id) }) else null
                    Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).then(if (open != null) Modifier.clickable(onClickLabel = "Open chat", onClick = open) else Modifier)
                        .padding(horizontal = 16.dp, vertical = 6.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        Column(Modifier.weight(1f)) {
                            SelectionContainer { Text(e.summary.ifBlank { activityKindLabel(e.kind) }, style = MaterialTheme.typography.bodyMedium) }
                            Text(listOfNotNull(activityKindLabel(e.kind), e.workspace_id.takeIf { it.isNotEmpty() }?.let(label), e.outcome.takeIf { it.isNotEmpty() },
                                e.ts_ms.takeIf { it > 0 }?.let { agoLabel(it, now) }).joinToString(" · "),
                                style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
                        }
                    }
                }
            }
        mine?.error != null || view?.error != null -> if (fallback.isEmpty()) Note("No activity to show.") else LazyColumn(Modifier.fillMaxSize().testTag("companion-activity")) {
            items(fallback, key = { it.key }) { item -> LinkRow(item.title, label(item.workspaceId), statusColor(item.status), item.status.running) { onOpenChat(item.workspaceId, item.threadId) } }
        }
        else -> Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
    }
}

@Composable
private fun CrewTab(crew: List<CrewRow>, label: (String) -> String, onOpenChat: (String, String) -> Unit) {
    if (crew.isEmpty()) return Note("No crew yet. Chats this companion starts in your workspaces show here, by workspace.")
    LazyColumn(Modifier.fillMaxSize().testTag("companion-crew")) {
        item { VerdeSection("Crew by workspace") }
        crewByWorkspace(crew, label).forEach { (ws, rows) ->
            item(key = "ws:$ws") { Text(ws, Modifier.padding(horizontal = 16.dp, vertical = 6.dp), style = MaterialTheme.typography.titleSmall) }
            items(rows, key = { it.key }) { row ->
                LinkRow(row.title, row.status.label, statusColor(row.status), row.status.running) { onOpenChat(row.workspaceId, row.threadId) }
            }
        }
    }
}

/** Memory: SOUL / USER / MEMORY / topics / journal, readable and copyable; the first four are editable. */
@Composable
private fun MemoryTab(companion: CompanionModel, entry: CompanionEntry) {
    val view by companion.memory.collectAsState()
    LaunchedEffect(entry.id) { companion.refreshMemory(entry.id) }
    val mine = view?.takeIf { it.companion_id == entry.id }
    var editing by remember(entry.id) { companion.editorState<MemoryEdit?>("memory/${entry.id}", null) }
    val state by companion.state.collectAsState()
    when {
        mine == null || (!mine.loaded && mine.error == null) -> Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
        !mine.loaded -> Note("${entry.displayName}'s memory isn't available: ${companionError(mine.error)}")
        else -> Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(bottom = 24.dp).testTag("companion-memory")) {
            listOf(Triple("soul", "Persona (SOUL.md)", mine.soul), Triple("user", "About you (USER.md)", mine.user),
                Triple("memory", "Memory (MEMORY.md)", mine.memory)).forEach { (file, title, body) ->
                MemorySection(title, body, state.canEdit) { editing = memoryFile(mine, file)?.let(::MemoryEdit) }
            }
            mine.topics.forEach { t -> MemorySection("Topic: ${t.name}", t.body, state.canEdit) { editing = memoryFile(mine, "topics/${t.name}")?.let(::MemoryEdit) } }
            if (mine.journal.isNotEmpty()) {
                VerdeSection("Journal")
                mine.journal.forEach { j -> MemorySection(j.date, j.body, editable = false) {} }
            }
        }
    }
    editing?.let { edit -> key(edit) { MemoryEditDialog(companion, entry, mine, edit) { if (editing === edit) editing = null } } }
}

@Composable
private fun MemorySection(title: String, body: String, editable: Boolean, onEdit: () -> Unit) {
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(title, Modifier.weight(1f), style = MaterialTheme.typography.titleSmall)
            if (editable) TextButton(onClick = onEdit, modifier = Modifier.named("Edit $title")) { Text("Edit") }
        }
        SelectionContainer { Text(body.ifBlank { "Empty." }, style = MaterialTheme.typography.bodySmall, color = if (body.isBlank()) VerdeColors.Subtle else VerdeColors.Text) }
    }
}

@Composable
private fun RoutinesTab(
    companion: CompanionModel,
    manage: ManageModel?,
    browse: BrowseState,
    entry: CompanionEntry,
    onOpenChat: (workspaceId: String, threadId: String) -> Unit,
    onManage: () -> Unit,
) {
    val schedules by companion.schedules.collectAsState()
    val activityView by companion.activity.collectAsState()
    val activity = activityView?.takeIf { it.companion_id == entry.id }?.events.orEmpty()
    DisposableEffect(companion) {
        companion.setSchedulesOpen(true)
        onDispose { companion.setSchedulesOpen(false) }
    }
    val all = schedules.view?.schedules.orEmpty()
    val mine = companionRoutines(all, entry.thread_id)
    val now = schedules.clockNow(System.currentTimeMillis())
    val canEdit = schedules.view?.can_edit == true
    var selectedId by rememberSaveable(entry.id) { mutableStateOf<String?>(null) }
    var editing by remember { mutableStateOf<ScheduleEntry?>(null) }
    val selected = selectedId?.let { id -> all.find { it.id == id } }

    LaunchedEffect(selectedId) {
        if (selectedId != null) {
            companion.clearScheduleErrors()
            val act = companion.activity.value
            if (act?.companion_id != entry.id || !act.loaded) companion.refreshActivity(entry.id)
        }
    }

    if (selected != null) {
        BackHandler { selectedId = null }
        RoutineDetailScreen(
            entry = selected,
            state = schedules,
            active = entry,
            browse = browse,
            activity = activity,
            onBack = { selectedId = null },
            onEnabled = { companion.setScheduleEnabled(selected, it) },
            onRun = { companion.runSchedule(selected) },
            onEdit = if (manage != null) ({ editing = selected }) else null,
            onDelete = {
                companion.deleteSchedule(selected)
                selectedId = null
            },
            onOpenChat = onOpenChat,
        )
        editing?.let { target ->
            if (manage != null) {
                ScheduleFormSheet(ScheduleFormRequest.Edit(target), companion, manage, browse, scheduleHome(entry)) {
                    editing = null
                }
            }
        }
        return
    }

    RoutinesList(
        schedules = mine,
        state = schedules,
        now = now,
        canEdit = canEdit,
        companionName = entry.displayName,
        onSelect = { selectedId = it.id },
        onEnabled = { s, on -> companion.setScheduleEnabled(s, on) },
        onManage = onManage,
    )
}

@Composable
internal fun RoutinesList(
    schedules: List<ScheduleEntry>,
    state: ScheduleUiState,
    now: Long,
    canEdit: Boolean,
    companionName: String,
    onSelect: (ScheduleEntry) -> Unit,
    onEnabled: (ScheduleEntry, Boolean) -> Unit,
    onManage: () -> Unit,
) {
    Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).testTag("companion-routines")) {
        if (state.view?.supported == false) Note("Routines need a newer verde on your computer.")
        else if (!state.loaded) Box(Modifier.fillMaxWidth().padding(24.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
        else if (schedules.isEmpty()) Text("No routines yet. Ask $companionName to do something on a schedule, or add one.",
            Modifier.padding(16.dp), color = VerdeColors.Muted)
        schedules.forEach { s ->
            val enabled = state.enabled(s)
            val title = scheduleTitle(s)
            val subtitle = "${repeatLabel(s, now)} · ${nextRunLabel(s.copy(enabled = enabled), now)}"
            Row(
                Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(end = 16.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Row(
                    Modifier.weight(1f).heightIn(min = 56.dp)
                        .testTag("companion-routine-row-${s.id}")
                        .clickable(onClickLabel = "Open routine details", role = Role.Button) { onSelect(s) }
                        .nameOnly("$title, $subtitle")
                        .padding(start = 16.dp, end = 8.dp, top = 8.dp, bottom = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(
                            title,
                            style = MaterialTheme.typography.bodyMedium,
                            color = if (enabled) VerdeColors.Text else VerdeColors.Muted,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        Text(subtitle, style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                    Icon(
                        Icons.AutoMirrored.Filled.KeyboardArrowRight,
                        contentDescription = null,
                        tint = VerdeColors.Subtle,
                        modifier = Modifier.size(18.dp),
                    )
                }
                Switch(
                    checked = enabled,
                    onCheckedChange = { onEnabled(s, it) },
                    enabled = canEdit && s.id !in state.toggling,
                    modifier = Modifier.testTag("companion-routine-switch-${s.id}")
                        .semantics { contentDescription = "$title enabled" },
                )
            }
            HorizontalDivider(color = VerdeColors.Border)
        }
        TextButton(onClick = onManage, modifier = Modifier.padding(8.dp).testTag("companion-routines-manage")) { Text("Manage routines…") }
    }
}

/** "↔ Works across": All workspaces (new ones too) or Only selected, with a checklist. */
@Composable
internal fun ScopeDialog(entry: CompanionEntry?, workspaces: List<Workspace>, onDismiss: () -> Unit, onSave: (CompanionPatch) -> Unit) {
    var all by remember { mutableStateOf(entry?.scope != CompanionScope.`selected`) }
    var picked by remember { mutableStateOf(entry?.scope_workspace_ids.orEmpty().filter { id -> workspaces.any { it.workspace_id == id } }.toSet()) }
    AlertDialog(onDismissRequest = onDismiss, title = { LiveOverModal(); Text("Works across") },
        text = {
            Column(Modifier.heightIn(max = 460.dp).verticalScroll(rememberScrollState()).selectableGroup().testTag("companion-scope-dialog")) {
                listOf(true to "All workspaces (new ones too)", false to "Only selected…").forEach { (value, text) ->
                    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).selectable(all == value, role = Role.RadioButton) { all = value }
                        .nameOnly(text, selected = all == value), verticalAlignment = Alignment.CenterVertically) {
                        RadioButton(selected = all == value, onClick = null)
                        Text(text, Modifier.padding(start = 12.dp))
                    }
                }
                if (!all) workspaces.forEach { ws ->
                    val on = ws.workspace_id in picked
                    Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(start = 24.dp)
                        .toggleable(on, role = Role.Checkbox) { picked = if (it) picked + ws.workspace_id else picked - ws.workspace_id }
                        .nameOnly(ws.label, state = if (on) "Selected" else "Not selected"), verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(checked = on, onCheckedChange = null)
                        Text(ws.label, Modifier.padding(start = 12.dp), maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = {
                onSave(if (all) CompanionPatch(scope = "all") else CompanionPatch(scope = "selected", scopeWorkspaceIds = workspaces.map { it.workspace_id }.filter { it in picked }))
            }, enabled = all || picked.isNotEmpty()) { Text("Save") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } })
}

// ---- In a normal chat (section 5 on mobile) ----

/** The shell's `companion.ask` for the composer (name, text, workspace, thread, done). */
internal val LocalCompanionAsk = compositionLocalOf<((String, String, String, String, (String?) -> Unit) -> Unit)?> { null }

/** Companions the composer's `@` offers; empty inside a companion's own chat. */
internal val LocalCompanionMentions = compositionLocalOf { emptyList<CompanionEntry>() }

/** The companion that started a chat: "started by <Name>" and "↩ Back to <Name>". */
internal data class CompanionOrigin(val name: String, val avatar: AvatarSpec, val onBack: () -> Unit)

/** Looks up the companion that started (workspace, thread); null for ordinary chats. */
internal val LocalCompanionOrigin = compositionLocalOf<(String, String) -> CompanionOrigin?> { { _, _ -> null } }

/** Did the companion with this crew start the chat? */
internal fun startedByCompanion(crew: List<CompanionLink>, workspaceId: String, threadId: String): Boolean =
    crew.any { it.host == null && it.local_thread_id == threadId && (it.workspace_id.isEmpty() || it.workspace_id == workspaceId) }

@Composable
internal fun CompanionOriginStrip(origin: CompanionOrigin) {
    Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp).testTag("companion-origin"),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(Modifier.clip(CircleShape).background(VerdeColors.PanelAlt).nameOnly("Started by ${origin.name}").padding(horizontal = 8.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            CompanionAvatar(origin.avatar, CompanionState.Idle, size = 18.dp, badges = false, still = true)
            Text("started by ${origin.name}", style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted, maxLines = 1)
        }
        Spacer(Modifier.weight(1f))
        Box(Modifier.testTag("companion-back-to").heightIn(min = 36.dp).clip(CircleShape).background(VerdeColors.AccentWash)
            .clickable(role = Role.Button, onClick = origin.onBack).nameOnly("Back to ${origin.name}").padding(horizontal = 12.dp, vertical = 6.dp),
            contentAlignment = Alignment.Center) {
            Text("\u21a9 Back to ${origin.name}", style = MaterialTheme.typography.labelMedium, color = VerdeColors.AccentHi, maxLines = 1)
        }
    }
}

// ---- Inline in the companion's conversation (R2: crew pills, Remembered chips, needs-you cards) ----

/** When a crew chat started: its `chat_opened` activity time, else the crew row's own time; null when unknown. */
internal fun crewStartedAt(row: CrewRow, activity: CompanionActivityView?): Long? =
    activity?.events.orEmpty().filter { it.kind == "chat_opened" && it.thread_id == row.threadId }.minOfOrNull { it.ts_ms }?.takeIf { it > 0 }
        ?: row.atMs.takeIf { it > 0 }

/** A `remember` tool call that saved something: what, where, and the id Undo needs. */
internal data class Remembered(val rowId: String, val text: String, val file: String, val memoryId: String, val atMs: Long?)

private val MEMORY_ID = Regex("\"memory_id\"\\s*:\\s*\"([0-9a-fA-F]{8,64})\"")
private val MEMORY_FILE = Regex("\"file\"\\s*:\\s*\"([^\"]+)\"")

/** The `remember` tool (Verde MCP), from its input `{text, topic?}` and output `{memory_id, file}`; null otherwise. */
internal fun rememberedFrom(row: ChatRow): Remembered? {
    val tool = row.tool ?: return null
    val name = listOfNotNull(tool.title, tool.kind, tool.summary).joinToString(" ").lowercase()
    if (!Regex("(^|[^a-z])remember($|[^a-z])").containsMatchIn(name)) return null
    if (tool.status == "failed" || tool.error != null) return null
    val output = tool.output.orEmpty()
    val id = MEMORY_ID.find(output)?.groupValues?.get(1) ?: return null
    val input = try { CoreJson.parseToJsonElement(tool.input.orEmpty()) as? kotlinx.serialization.json.JsonObject } catch (_: Exception) { null }
    fun str(key: String) = (input?.get(key) as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content
    val text = str("text") ?: return null
    val file = MEMORY_FILE.find(output)?.groupValues?.get(1) ?: str("topic")?.let { "topics/$it" } ?: "memory"
    return Remembered(row.id, text, file, id, row.created_at_ms)
}

internal fun rememberedIn(items: List<TranscriptItem>): List<Remembered> = items.flatMap { item ->
    when (item) {
        is TranscriptItem.Tool -> listOfNotNull(rememberedFrom(item.row))
        is TranscriptItem.ToolGroup -> item.rows.mapNotNull(::rememberedFrom)
        is TranscriptItem.CrewExchange -> item.rows.mapNotNull(::rememberedFrom)
        else -> emptyList()
    }
}

/** Cards that belong inline in the conversation (everything but this thread's own approval, which the transcript shows). */
internal fun inlineCards(cards: List<CompanionNeedsYouCard>, ownThreadId: String): List<CompanionNeedsYouCard> =
    cards.filter { visibleCard(it) }.filterNot { it.kind == "approval" && it.thread_id == ownThreadId }

/** Builds the companion conversation's inline items for [entry]. */
@Composable
internal fun rememberCompanionInlines(companion: CompanionModel, entry: CompanionEntry, crew: List<CrewRow>, cards: List<CompanionNeedsYouCard>,
    label: (String) -> String, onOpenChat: (String, String) -> Unit, onMemory: () -> Unit = {}, onRules: () -> Unit = {},
    ruleLabels: RuleLabels = RuleLabels({ null }, { _, _ -> null }), onSkills: () -> Unit = {}): (List<TranscriptItem>) -> List<TranscriptItem> {
    val activity by companion.activity.collectAsState()
    val state by companion.state.collectAsState()
    val undone = remember(entry.id) { mutableStateListOf<String>() }
    val mine = activity?.takeIf { it.companion_id == entry.id }
    // Stable across streamed deltas: the builder (and so the merged items) changes only when what it
    // shows does. Values that change often are read inside the chips, which recompose on their own.
    val canEdit = rememberUpdatedState(state.canEdit)
    val labelNow = rememberUpdatedState(label)
    val openNow = rememberUpdatedState(onOpenChat)
    val memoryNow = rememberUpdatedState(onMemory)
    val skillsNow = rememberUpdatedState(onSkills)
    val label: (String) -> String = { labelNow.value(it) }
    val onOpenChat: (String, String) -> Unit = { ws, t -> openNow.value(ws, t) }
    val onMemory: () -> Unit = { memoryNow.value() }
    val onSkills: () -> Unit = { skillsNow.value() }
    val rulesNow = rememberUpdatedState(onRules)
    val onRules: () -> Unit = { rulesNow.value() }
    val labelsNow = rememberUpdatedState(ruleLabels)
    val ruleLabels = remember { RuleLabels({ labelsNow.value.workspace(it) }, { ws, t -> labelsNow.value.chat(ws, t) }) }
    // R10: a tapped chip's change detail, in a sheet over the transcript (its scroll stays put).
    var detail by remember(entry.id) { mutableStateOf<ChangeDetailRequest?>(null) }
    val changes by companion.changes.collectAsState()
    detail?.let { req ->
        val retry = { companion.loadChange(req.ref) }
        ChangeDetailSheet(req.ref, changes?.get(req.ref.key), onDismiss = { detail = null }, onRetry = retry,
            extra = req.open?.let { (label, open) -> @Composable { NamedButton(label, onClick = { detail = null; open() }, modifier = Modifier.testTag("change-open")) } })
    }
    val showChange: (ChatRow, String, Pair<String, () -> Unit>?) -> Unit = { row, title, open ->
        val ref = changeRefFor(row, entry.id, entry.workspace_id.ifEmpty { COMPANIONS_WORKSPACE_ID }, entry.thread_id, title)
        companion.loadChange(ref)
        detail = ChangeDetailRequest(ref, open)
    }
    return remember(entry, crew, cards, mine) { { items ->
        val toolRows = toolRowsIn(items)
        val extras = ArrayList<InlineAt>()
        crew.forEach { row ->
            extras += InlineAt(atMs = crewStartedAt(row, mine), item = TranscriptItem.Extra("crew:" + row.key) {
                Box(Modifier.padding(vertical = 2.dp)) { CrewPills(listOf(row), label) { onOpenChat(it.workspaceId, it.threadId) } }
            })
        }
        rememberedIn(items).forEach { r ->
            // R8: anchored at its tool call (or the collapsed group holding it), never the bottom.
            extras += InlineAt(afterRowId = r.rowId, atMs = r.atMs, item = TranscriptItem.Extra("mem:" + r.rowId) {
                RememberedChip(r, undone = r.memoryId in undone, enabled = canEdit.value,
                    onShow = toolRows[r.rowId]?.let { row -> { showChange(row, "Remembered: " + r.text, "Open Memory" to onMemory) } }) {
                    companion.undoMemory(entry.id, r.memoryId) { undone += r.memoryId }
                }
            })
        }
        selfChipsIn(items).forEach { chip ->
            val target = when {
                chip.memory -> "Open Memory" to onMemory
                chip.skills -> "Open Skills" to onSkills
                else -> null
            }
            extras += InlineAt(afterRowId = chip.rowId, atMs = chip.atMs,
                item = TranscriptItem.Extra("self:" + chip.rowId) {
                    SelfToolChip(chip, target?.second,
                        onShow = toolRows[chip.rowId]?.let { row -> { showChange(row, chip.text, target) } },
                        openLabel = target?.first ?: "Open Memory")
                })
        }
        // R9: rule and commitment notices, anchored like the R8 self chips.
        ruleChipsIn(items, ruleLabels).forEach { chip ->
            extras += InlineAt(afterRowId = chip.rowId, atMs = chip.atMs,
                item = TranscriptItem.Extra("rule:" + chip.rowId) {
                    RuleNoticeChip(chip, onRules,
                        onShow = toolRows[chip.rowId]?.takeIf(::isRuleChangeRow)?.let { row -> { showChange(row, chip.text, "Open rules" to onRules) } })
                })
        }
        inlineCards(cards, entry.thread_id).forEach { card ->
            extras += InlineAt(atMs = card.created_at_ms.takeIf { it > 0 }, item = TranscriptItem.Extra("card:${card.kind}:${card.id}") {
                NeedsCard(card, entry, label, canEdit.value, onOpenChat,
                    onRoutine = { approve -> companion.resolveRoutine(entry.id, card.schedule_id, approve) },
                    onAccess = { action -> companion.resolveAccess(entry.id, card.request_id, action) },
                    onSelfChange = { approve -> companion.resolveSelfChange(entry.id, card.request_id, approve) },
                    onDecision = { action, snoozeMs -> companion.updateDecision(entry.id, card.decision_id.ifEmpty { card.id }, action, snoozeMs) })
            })
        }
        mergeInlineAt(items, extras)
    } }
}

/** "Remembered: <text>" with Undo (`companion.memory.undo`). */
@Composable
internal fun RememberedChip(r: Remembered, undone: Boolean, enabled: Boolean, onShow: (() -> Unit)? = null, onUndo: () -> Unit) {
    Row(Modifier.testTag("remembered-${r.memoryId}").fillMaxWidth().padding(vertical = 2.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(Modifier.weight(1f, fill = false).clip(RoundedCornerShape(10.dp)).background(VerdeColors.AccentWash)
            .then(if (onShow != null) Modifier.testTag("remembered-show").changeChip((if (undone) "Forgot: " else "Remembered: ") + r.text, onShow = onShow) else Modifier)
            .padding(horizontal = 10.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically) {
            SelectionContainer {
                Text((if (undone) "Forgot: " else "Remembered: ") + r.text, style = MaterialTheme.typography.bodySmall,
                    color = if (undone) VerdeColors.Subtle else VerdeColors.Text, maxLines = 3, overflow = TextOverflow.Ellipsis)
            }
        }
        if (!undone) TextButton(onClick = onUndo, enabled = enabled, modifier = Modifier.heightIn(min = 40.dp).named("Undo remembering ${r.text}")) { Text("Undo") }
    }
}

/** Companions asked from (workspace, thread) with `@` (newest last): the "Asked <Name>" chips. */
internal val LocalCompanionAsked = compositionLocalOf<(String, String) -> List<CompanionOrigin>> { { _, _ -> emptyList() } }

/** The companion ids asked from a chat: this session's asks plus the core's latest. */
internal fun askedFrom(asked: Map<String, List<String>>, last: CompanionAsked?, workspaceId: String, threadId: String): List<String> {
    val local = asked[workspaceId + "\u001f" + threadId].orEmpty()
    val core = last?.takeIf { it.workspace_id == workspaceId && it.thread_id == threadId }?.companion_id
    return if (core == null || core in local) local else listOf(core) + local
}

@Composable
internal fun AskedChips(asked: List<CompanionOrigin>) {
    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 12.dp, vertical = 2.dp).testTag("companion-asked"),
        horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        asked.forEach { a ->
            Row(Modifier.heightIn(min = 36.dp).clip(CircleShape).background(VerdeColors.PanelAlt)
                .clickable(role = Role.Button, onClickLabel = "Open ${a.name}", onClick = a.onBack).nameOnly("Asked ${a.name}")
                .padding(horizontal = 10.dp, vertical = 4.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                CompanionAvatar(a.avatar, CompanionState.Idle, size = 18.dp, badges = false, still = true)
                Text("Asked ${a.name}", style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted, maxLines = 1)
            }
        }
    }
}

/** "✏️ Updated personality", "🧩 Created skill: triage", etc.; memory chips open Memory and skill chips open Skills. */
@Composable
internal fun SelfToolChip(chip: SelfChip, onOpen: (() -> Unit)?, onShow: (() -> Unit)? = null, openLabel: String = "Open Memory") {
    Box(Modifier.padding(vertical = 2.dp)) {
        Box(Modifier.testTag("self-chip").heightIn(min = 32.dp).clip(CircleShape).background(VerdeColors.PanelAlt)
            .then(when {
                // R10: the chip shows what changed (the sheet links on to Memory or Skills).
                onShow != null -> Modifier.changeChip(chip.text, onShow = onShow)
                onOpen != null -> Modifier.clickable(role = Role.Button, onClickLabel = openLabel, onClick = onOpen).nameOnly(chip.text)
                else -> Modifier.nameOnly(chip.text)
            })
            .padding(horizontal = 10.dp, vertical = 5.dp), contentAlignment = Alignment.Center) {
            Text(chip.text, style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted, maxLines = 1)
        }
    }
}

/** R10: a chip's change detail request; [open] is the sheet's onward link ("Open Memory"). */
internal data class ChangeDetailRequest(val ref: ChangeRef, val open: Pair<String, () -> Unit>?)

/** Tool rows by row id, inside collapsed groups too (to find a chip's tool call). */
internal fun toolRowsIn(items: List<TranscriptItem>): Map<String, ChatRow> = buildMap {
    items.forEach { item ->
        when (item) {
            is TranscriptItem.Tool -> put(item.row.id, item.row)
            is TranscriptItem.ToolGroup -> item.rows.forEach { put(it.id, it) }
            is TranscriptItem.CrewExchange -> item.rows.forEach { put(it.id, it) }
            else -> {}
        }
    }
}
