package dev.verdeai.app

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import dev.verdeai.core.Workspace
import kotlinx.coroutines.delay

internal const val CHAT_LIST = "chat-list"
internal const val DEVICE_CHIP = "device-chip"
internal const val WORKSPACE_CHIP = "workspace-chip"
internal const val LIST_NEW_CHAT = "list-new-chat"
internal const val LIST_MORE = "list-more"
internal const val LIST_HEADER = "list-header"
internal const val LIST_COLLAPSE = "list-collapse"

/**
 * The list's one content inset: the header's first control, the workspace chip, the search field,
 * section titles and the row icons (8dp row margin + 8dp row padding) all start here.
 */
internal val LIST_CONTENT_INSET = 16.dp

/** Narrower than this (the docked sidebar), Collapse sidebar moves into ⋯ so the device label fits. */
internal val HEADER_INLINE_COLLAPSE_MIN = 360.dp
internal fun deviceLineTag(hostId: String) = "device-line-$hostId"
internal const val DEVICE_CHIP_OFFLINE_BADGE = "device-chip-offline-badge"
internal fun listRowTag(row: ListRow) = "list-row-${row.key}"

/** What the list's controls do; the shell routes each to the owning device. */
internal class ChatListActions(
    val onOpenChat: (ListRow) -> Unit,
    val onRetry: (String) -> Unit,
    val onNewChat: () -> Unit,
    val onChanges: (String, String) -> Unit,
    val onFiles: (String, String) -> Unit,
    /** The workspace's own screen: its terminals, archived chats and settings. */
    val onWorkspace: (String, String) -> Unit,
    val onNewWorkspace: () -> Unit,
    val onPairDevice: () -> Unit,
    val onManageDevices: () -> Unit,
    val onHistory: () -> Unit,
    val onNewTerminal: () -> Unit,
    val onSettings: (() -> Unit)?,
    /** ⋯ and Device menu > Machines & Usage. */
    val onInsights: (() -> Unit)? = null,
    /** ⋯ > Companions: every companion, full size (null before the host has companions). */
    val onCompanions: (() -> Unit)? = null,
    val onPinChat: ((ListRow, Boolean) -> Unit)? = null,
    val onReviewChat: ((ListRow, Long?) -> Unit)? = null,
)

/**
 * The one chat list (Home, Workspaces and the sidebar in one): a context header with the device and
 * workspace filters, search, the companion and ⋯; then Needs you · Active · To review · Done.
 * [selected] marks the open chat beside it on wide windows.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ChatListScreen(
    state: DevicesState,
    filter: ListFilter,
    onFilter: (ListFilter) -> Unit,
    listState: LazyListState,
    query: String,
    onQuery: (String) -> Unit,
    searching: Boolean,
    onSearching: (Boolean) -> Unit,
    actions: ChatListActions,
    companion: CompanionDockState? = null,
    selected: String? = null,
    /** The permanent sidebar's collapse control. */
    onCollapse: (() -> Unit)? = null,
    hidden: Set<String> = emptySet(),
    hiddenByHost: Set<String> = emptySet(),
    modifier: Modifier = Modifier,
    pinRow: (@Composable () -> Unit)? = null,
    /** Everything that needs the user, on every computer: the header's button and the unfiltered section's count. */
    needsYou: NeedsYouState? = null,
    reviews: ChatReviews,
    activity: ListSections,
) {
    val paired = pairedDevices(state.devices)
    val multi = paired.size > 1
    val visible = visibleDevices(state.devices, filter)
    val sections = if (filter == ListFilter() && query.isBlank()) activity else
        remember(state, filter, hidden, hiddenByHost, query) { mergedSections(state, filter, hidden, query, hiddenByHost) }
    val pending = reviews.pendingRows(sections.recent)
    val preview = pending.firstOrNull { it.reviewKey == reviews.preferred } ?: pending.firstOrNull()
    var doneOpen by rememberSaveable(filter) { mutableStateOf(false) }
    var showReviews by rememberSaveable(filter) { mutableStateOf(false) }
    var undo by remember(filter) { mutableStateOf<Pair<ListRow, ReviewStamp>?>(null) }
    LaunchedEffect(undo) {
        if (undo != null) { delay(5000); undo = null }
    }
    val questions = deliveredQuestions(visible, state.networkAvailable).filter { (_, card) ->
        (!filter.scoped || filter.wsId == card.workspace_id) &&
            (listOfNotNull(card.title, card.ask, card.why, card.companion_name).any { it.contains(query.trim(), ignoreCase = true) } ||
                (card.ask.isNullOrBlank() && card.questions.any { it.question.contains(query.trim(), ignoreCase = true) }))
    }
    // A filter or a search narrows the rows, so its number counts just those.
    val needsTotal = needsYou?.count?.takeIf { filter == ListFilter() && query.isBlank() && it > 0 }
    val (failures, needs) = sections.needs.partition { it.state == ChatState.Failed }
    val now = rememberListNow(sections.running.isNotEmpty())
    val colorIndex = state.devices.mapIndexed { i, d -> d.hostId to i }.toMap()
    val scope = workspaceFilterLabel(state, filter)
    Column(modifier.fillMaxSize().background(VerdeColors.Panel).testTag(CHAT_LIST)) {
        // ---- Context header: [devices ▾] · Search · companion · ⋯ · ‹ (the sidebar's collapse) ----
        // The device control takes what the icons leave, so the icons never shrink; in a narrow
        // sidebar Collapse goes into ⋯ instead of squeezing the label.
        BoxWithConstraints(Modifier.fillMaxWidth().testTag(LIST_HEADER)) {
            val collapseInMenu = onCollapse != null && maxWidth < HEADER_INLINE_COLLAPSE_MIN
            Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(start = LIST_CONTENT_INSET, end = 4.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                Box(Modifier.weight(1f)) {
                    if (multi) DeviceMenu(state, filter, onFilter, colorIndex, actions) else VerdeWordmark()
                }
                IconButton(onClick = { onSearching(!searching); if (searching) onQuery("") },
                    modifier = Modifier.pointerHoverIcon(PointerIcon.Hand).named(if (searching) "Close search" else "Search chats")) {
                    Icon(if (searching) Icons.Filled.Close else Icons.Filled.Search, null)
                }
                companion?.let { c ->
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        CompanionHeaderButton(c)
                        c.switcher?.let { SidebarCompanionChevron(it) }
                    }
                }
                MoreMenu(actions, onCollapse.takeIf { collapseInMenu })
                if (!collapseInMenu) onCollapse?.let {
                    IconButton(onClick = it, modifier = Modifier.pointerHoverIcon(PointerIcon.Hand).named("Hide sidebar").testTag(LIST_COLLAPSE)) {
                        Icon(painterResource(R.drawable.ic_sidebar_hide), null, modifier = Modifier.size(22.dp))
                    }
                }
            }
        }
        if (paired.isNotEmpty()) Row(Modifier.fillMaxWidth().padding(end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.weight(1f)) { WorkspaceMenu(state, filter, onFilter, scope, colorIndex, actions) }
            needsYou?.let { NeedsYouButton(it) }
        }
        pinRow?.invoke()
        if (searching) OutlinedTextField(query, onQuery, singleLine = true, placeholder = { Text("Search chats") },
            leadingIcon = { Icon(Icons.Filled.Search, null) },
            modifier = Modifier.fillMaxWidth().padding(horizontal = LIST_CONTENT_INSET, vertical = 4.dp).testTag("list-search"))
        // ---- One slim line per device that isn't simply online; never a list-wide spinner. ----
        visible.forEach { d ->
            val status = deviceStatus(d, state.networkAvailable)
            if (showsDeviceLine(status, isProminentDevice(d.hostId, state.active, filter, visible.size))) DeviceLine(d, status, actions)
        }
        if (filter.scoped) ScopeShortcuts(filter, actions)
        HorizontalDivider(color = VerdeColors.Border)
        // ---- Sections ----
        var refreshing by remember { mutableStateOf(false) }
        LaunchedEffect(refreshing) { if (refreshing) { delay(800); refreshing = false } }
        PullToRefreshBox(isRefreshing = refreshing, onRefresh = { refreshing = true; visible.forEach { actions.onRetry(it.hostId) } },
            modifier = Modifier.weight(1f).fillMaxWidth()) {
            LazyColumn(Modifier.fillMaxSize().focusProperties { canFocus = false }, state = listState,
                contentPadding = PaddingValues(bottom = 12.dp)) {
                if (state.loaded && paired.isEmpty()) {
                    item(key = "pair") {
                        Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                            Text("Pair this phone with verde on your computer to see its chats.")
                            Button(shape = MaterialTheme.shapes.small, onClick = actions.onPairDevice) { Text("Pair a device") }
                        }
                    }
                    return@LazyColumn
                }
                val showDevice = multi && filter.device == null && !filter.scoped
                fun section(title: String, rows: List<ListRow>) {
                    if (rows.isEmpty()) return
                    if (title != "Needs you" || questions.isEmpty()) item(key = "section:$title") {
                        VerdeSection(if (title == "Needs you" && needsTotal != null) "$title · $needsTotal" else title)
                    }
                    items(rows, key = { "$title:${it.key}" }) { row ->
                        ListChatRow(row, now, showWorkspace = !filter.scoped, showDevice = showDevice,
                            mark = colorIndex[row.hostId] ?: 0, selected = selected == row.key,
                            onPin = actions.onPinChat?.let { fn -> { next -> fn(row, next) } }) { actions.onOpenChat(row) }
                    }
                }
                if (questions.isNotEmpty()) {
                    item(key = "section:questions") { VerdeSection("Needs you · ${needsTotal ?: (questions.size + needs.size)}") }
                    items(questions, key = { (device, card) -> "question:${device.hostId}:${card.id}" }) { (device, card) ->
                        device.inbox?.let { inbox ->
                            val workspace = device.workspaces?.items?.find { it.workspace_id == card.workspace_id }?.label
                            if (onCollapse != null) {
                                val openDetails = LocalQuestionDetails.current
                                val selectedQuestion = selected == "${device.hostId}/${card.workspace_id}/${card.contextThread}"
                                CompactQuestionRow(
                                    card = card,
                                    deviceLabel = device.label.takeIf { showDevice },
                                    workspaceLabel = (card.companion_name?.takeIf { it.isNotBlank() } ?: workspace).takeIf { !filter.scoped || card.companion_id != null },
                                    mark = colorIndex[device.hostId] ?: 0,
                                    selected = selectedQuestion,
                                    onClick = {
                                        if (openDetails != null) openDetails(inbox, card)
                                        else actions.onOpenChat(
                                            ListRow(device.hostId, device.label, card.workspace_id, card.contextThread,
                                                card.title, null, "blocked", ChatState.NeedsYou, null, workspace ?: card.workspace_id),
                                        )
                                    },
                                    tag = "compact-question-${device.hostId}:${card.id}",
                                )
                            } else {
                                Column(Modifier.padding(horizontal = 12.dp, vertical = 4.dp)) {
                                    val place = questionPlace(card, device.label.takeIf { showDevice }, now)
                                    // An older host names no source chat, so the card's own workspace stands in.
                                    val source = listOfNotNull(device.label.takeIf { showDevice }, workspace).joinToString(" · ").takeIf { card.source == null }
                                    if (!source.isNullOrBlank()) Text(source, color = VerdeColors.Muted, style = MaterialTheme.typography.labelSmall)
                                    InboxQuestion(inbox, card, place = place.takeIf { card.source != null })
                                }
                            }
                        }
                    }
                }
                section("Needs you", needs)
                section("Failed", failures)
                section("Pinned", sections.pinned)
                section("Active", sections.running)
                if (searching) {
                    section("Chats", sections.recent)
                } else if (sections.recent.isNotEmpty()) {
                    if (preview != null) item(key = "review:${preview.key}") {
                        val stamp = reviews.pending(preview)
                        Row(Modifier.fillMaxWidth().background(VerdeColors.AccentWash).padding(end = 8.dp),
                            verticalAlignment = Alignment.CenterVertically) {
                            Box(Modifier.weight(1f)) {
                                ListChatRow(preview, now, !filter.scoped, showDevice, colorIndex[preview.hostId] ?: 0,
                                    selected == preview.key, review = true,
                                    onPin = actions.onPinChat?.let { fn -> { next -> fn(preview, next) } }) { actions.onOpenChat(preview) }
                            }
                            IconButton(onClick = {
                                if (stamp != null) {
                                    reviews.reviewed(preview, stamp)
                                    undo = preview to stamp
                                    if (preview.canReview) actions.onReviewChat?.invoke(preview, maxOf(stamp.at, now))
                                }
                            }, modifier = Modifier.named("Mark reviewed: ${preview.title}").pointerHoverIcon(PointerIcon.Hand)
                                .testTag("review-check-${preview.key}")) {
                                Icon(Icons.Filled.Check, null, tint = VerdeColors.Accent)
                            }
                        }
                    }
                    item(key = "done-header") {
                        DoneHeader(doneOpen, { doneOpen = !doneOpen }, pending.size, { showReviews = true },
                            undo?.let { (row, stamp) -> {
                                reviews.undo(row, stamp)
                                if (row.canReview) actions.onReviewChat?.invoke(row, null)
                                undo = null
                            } })
                    }
                    if (doneOpen) items(sections.recent.filter { reviews.pending(it) == null }, key = { "done:${it.key}" }) { row ->
                        ListChatRow(row, now, !filter.scoped, showDevice, colorIndex[row.hostId] ?: 0,
                            selected == row.key,
                            onPin = actions.onPinChat?.let { fn -> { next -> fn(row, next) } }) { actions.onOpenChat(row) }
                    }
                }
                // A cold device's place: placeholder rows tagged with it, while the others render.
                visible.filter { !it.hasData && deviceStatus(it, state.networkAvailable) == DeviceStatus.Loading }.forEach { d ->
                    item(key = "placeholder:${d.hostId}") { PlaceholderRow(d.label, colorIndex[d.hostId] ?: 0) }
                }
                val anyData = visible.any { it.hasData }
                if (anyData && sections.all.isEmpty() && questions.isEmpty()) item(key = "empty") {
                    Text(when {
                        query.isNotBlank() -> "No chats match “${query.trim()}”."
                        filter.scoped -> "No chats in ${scope ?: "this workspace"} yet."
                        else -> "Nothing is running or waiting on you."
                    }, Modifier.padding(16.dp), style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Muted)
                }
                if (filter.scoped && sections.archived > 0) item(key = "archived") {
                    LinkRow("Archived (${sections.archived})") { actions.onWorkspace(filter.wsHost!!, filter.wsId!!) }
                }
                if (query.isNotBlank()) item(key = "history") { LinkRow("Search all chat history for “${query.trim()}”", actions.onHistory) }
                else if (!filter.scoped && anyData) item(key = "all-chats") { LinkRow("All chats", actions.onHistory) }
            }
        }
        if (paired.isNotEmpty()) {
            HorizontalDivider(color = VerdeColors.Border)
            TextButton(onClick = actions.onNewChat, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(horizontal = 8.dp)
                .pointerHoverIcon(PointerIcon.Hand).testTag(LIST_NEW_CHAT)) {
                Icon(Icons.Filled.Add, null, Modifier.size(18.dp))
                Spacer(Modifier.width(6.dp))
                Text(if (scope != null) "New chat in $scope" else "New chat", maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
    if (showReviews) {
        ModalBottomSheet(dragHandle = { TopModalDragHandle() }, onDismissRequest = { showReviews = false },
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true), containerColor = VerdeColors.Panel) {
            LiveOverModal()
            Row(Modifier.fillMaxWidth().padding(horizontal = LIST_CONTENT_INSET), verticalAlignment = Alignment.CenterVertically) {
                Text("To review", Modifier.weight(1f).semantics { heading() }, style = MaterialTheme.typography.titleLarge)
                IconButton(onClick = { showReviews = false }, modifier = Modifier.named("Close").pointerHoverIcon(PointerIcon.Hand)) {
                    Icon(Icons.Filled.Close, null)
                }
            }
            LazyColumn {
                items(pending, key = { it.key }) { row ->
                    ListChatRow(row, now, !filter.scoped, multi && filter.device == null && !filter.scoped,
                        colorIndex[row.hostId] ?: 0, row.key == preview?.key) {
                        reviews.prefer(row)
                        showReviews = false
                        actions.onOpenChat(row)
                    }
                }
            }
        }
    }
}

@Composable
private fun DoneHeader(expanded: Boolean, onToggle: () -> Unit, count: Int, onReview: () -> Unit, onUndo: (() -> Unit)?) {
    Row(Modifier.fillMaxWidth().padding(end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        Row(Modifier.weight(1f).heightIn(min = 48.dp).clickable(role = Role.Button, onClick = onToggle)
            .pointerHoverIcon(PointerIcon.Hand).testTag("done-toggle").nameOnly("Done", state = if (expanded) "Expanded" else "Collapsed")
            .padding(start = 12.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, Modifier.rotate(if (expanded) 90f else 0f), tint = VerdeColors.Muted)
            Text("Done", style = MaterialTheme.typography.labelLarge, color = VerdeColors.Muted)
        }
        if (onUndo != null) TextButton(onClick = onUndo, modifier = Modifier.pointerHoverIcon(PointerIcon.Hand)) { Text("Undo") }
        if (count > 0) TextButton(onClick = onReview, modifier = Modifier.testTag("review-count").pointerHoverIcon(PointerIcon.Hand)) {
            Text("$count to review", Modifier.background(VerdeColors.AccentWash, CircleShape).padding(horizontal = 10.dp, vertical = 6.dp),
                color = VerdeColors.AccentHi)
        }
    }
}

@Composable
private fun DeviceMark(index: Int, size: androidx.compose.ui.unit.Dp = 8.dp) {
    Box(Modifier.size(size).background(deviceColor(index, VerdeColors.Accent, VerdeColors.dark), RoundedCornerShape(2.dp)))
}

/** A filter pill: what it filters by, its value and ▾. TalkBack reads "[name], drop down list". */
@Composable
private fun Chip(label: String, name: String, tag: String, modifier: Modifier = Modifier, leading: @Composable () -> Unit = {}, onClick: () -> Unit) {
    val shape = RoundedCornerShape(50)
    Row(modifier.heightIn(min = 40.dp).clip(shape).background(VerdeColors.PanelAlt, shape)
        .clickable(role = Role.DropdownList, onClick = onClick).pointerHoverIcon(PointerIcon.Hand).testTag(tag).nameOnly(name)
        .padding(start = 12.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        leading()
        Text(label, style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
        Icon(Icons.Filled.ArrowDropDown, null, tint = VerdeColors.Muted)
    }
}

@Composable
private fun DeviceMenu(state: DevicesState, filter: ListFilter, onFilter: (ListFilter) -> Unit, colors: Map<String, Int>,
    actions: ChatListActions, modifier: Modifier = Modifier) {
    var open by remember { mutableStateOf(false) }
    val chosen = state.devices.find { it.hostId == filter.device }
    val label = chosen?.label ?: "All devices"
    // Another device's outage is a quiet dot here, not a line over the list; the menu names it.
    val quiet = quietOfflineDevices(state, filter).size
    val name = "Devices: $label" + if (quiet > 0) " · $quiet offline" else ""
    Box(modifier) {
        // A labelled dropdown, not a bare caret: devices icon, "All devices" (or the device), ▾.
        Chip(label, name, DEVICE_CHIP, leading = {
            Icon(painterResource(R.drawable.host_machine), null, Modifier.size(18.dp), tint = VerdeColors.Muted)
            if (chosen != null) DeviceMark(colors[chosen.hostId] ?: 0)
            if (quiet > 0) Box(Modifier.size(6.dp).background(VerdeColors.Subtle, CircleShape).testTag(DEVICE_CHIP_OFFLINE_BADGE))
        }) { open = true }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }, containerColor = VerdeColors.PanelAlt) {
            LiveOverMenu()
            DropdownMenuItem(text = { Text("All connected devices") },
                trailingIcon = if (filter.device == null) ({ Icon(Icons.Filled.Check, null, Modifier.size(18.dp)) }) else null,
                modifier = Modifier.semantics { this.selected = filter.device == null },
                onClick = { open = false; onFilter(filter.copy(device = null)) })
            pairedDevices(state.devices).forEach { d ->
                val status = deviceStatus(d, state.networkAvailable)
                DropdownMenuItem(
                    leadingIcon = { DeviceMark(colors[d.hostId] ?: 0, 10.dp) },
                    text = { Column {
                        Text(d.label, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(deviceStatusLabel(status, d.hasData), style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
                    } },
                    trailingIcon = if (filter.device == d.hostId) ({ Icon(Icons.Filled.Check, null, Modifier.size(18.dp)) }) else null,
                    modifier = Modifier.semantics { this.selected = filter.device == d.hostId },
                    onClick = {
                        open = false
                        // A workspace on another device no longer applies.
                        onFilter(if (filter.wsHost != null && filter.wsHost != d.hostId) ListFilter(d.hostId) else filter.copy(device = d.hostId))
                    })
            }
            HorizontalDivider(color = VerdeColors.Border)
            actions.onInsights?.let { insights ->
                DropdownMenuItem(text = { Text("Machines & Usage") }, onClick = { open = false; insights() })
            }
            DropdownMenuItem(text = { Text("Pair a device…") }, leadingIcon = { Icon(Icons.Filled.Add, null, Modifier.size(20.dp)) },
                onClick = { open = false; actions.onPairDevice() })
            DropdownMenuItem(text = { Text("Manage devices…") }, onClick = { open = false; actions.onManageDevices() })
        }
    }
}

@Composable
private fun WorkspaceMenu(state: DevicesState, filter: ListFilter, onFilter: (ListFilter) -> Unit, scope: String?,
    colors: Map<String, Int>, actions: ChatListActions) {
    var open by remember { mutableStateOf(false) }
    var closedOpen by remember { mutableStateOf(false) }
    val multi = pairedDevices(state.devices).size > 1
    val scoped = state.devices.find { it.hostId == filter.wsHost }?.workspaces?.items?.find { it.workspace_id == filter.wsId }
    Box(Modifier.fillMaxWidth().padding(horizontal = LIST_CONTENT_INSET, vertical = 2.dp)) {
        Chip(scope ?: "All workspaces", "Workspace filter: ${scope ?: "All workspaces"}", WORKSPACE_CHIP,
            leading = { if (scoped != null) WorkspaceChip(scoped, 20.dp) }) { closedOpen = false; open = true }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }, containerColor = VerdeColors.PanelAlt,
            modifier = Modifier.widthIn(min = 260.dp, max = 340.dp).testTag("workspace-menu")) {
            LiveOverMenu()
            DropdownMenuItem(text = { Text("All workspaces") },
                trailingIcon = if (!filter.scoped) ({ Icon(Icons.Filled.Check, null, Modifier.size(18.dp)) }) else null,
                modifier = Modifier.semantics { this.selected = !filter.scoped },
                onClick = { open = false; onFilter(filter.copy(wsHost = null, wsId = null)) })
            val devices = pairedDevices(state.devices).filter { filter.device == null || it.hostId == filter.device }
            @Composable fun heading(d: DeviceProjection, suffix: String = "") {
                val status = deviceStatus(d, state.networkAvailable)
                Row(Modifier.fillMaxWidth().padding(start = 16.dp, end = 12.dp, top = 10.dp, bottom = 4.dp).semantics { heading() },
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    DeviceMark(colors[d.hostId] ?: 0)
                    Text(d.label + suffix + if (status != DeviceStatus.Online) " · ${deviceStatusLabel(status, d.hasData)}" else "",
                        style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
            @Composable fun row(d: DeviceProjection, ws: Workspace, needs: Int, closed: Boolean) {
                val on = filter.wsHost == d.hostId && filter.wsId == ws.workspace_id
                val offline = deviceStatus(d, state.networkAvailable) == DeviceStatus.Offline
                val name = workspaceLabels(d.workspaces?.items.orEmpty())[ws.workspace_id] ?: ws.label
                DropdownMenuItem(
                    leadingIcon = { WorkspaceChip(ws, 22.dp) },
                    text = { Text(name, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    trailingIcon = { Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        if (needs > 0) Text("$needs need${if (needs == 1) "s" else ""} you", style = MaterialTheme.typography.labelSmall, color = VerdeColors.Warning)
                        if (on) Icon(Icons.Filled.Check, null, Modifier.size(18.dp))
                    } },
                    modifier = Modifier.alpha(if (offline || closed) .55f else 1f).semantics { this.selected = on }
                        .testTag("ws-option-${d.hostId}-${ws.workspace_id}"),
                    onClick = {
                        open = false
                        // A closed workspace opens its own screen, where it can be reopened.
                        if (closed) actions.onWorkspace(d.hostId, ws.workspace_id)
                        else onFilter(filter.copy(wsHost = d.hostId, wsId = ws.workspace_id))
                    })
            }
            devices.forEach { d ->
                if (multi) heading(d)
                val openWs = menuWorkspaces(d, open = true)
                if (openWs.isEmpty() && d.hasData) Text("No open workspaces", Modifier.padding(horizontal = 16.dp, vertical = 6.dp),
                    style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle)
                openWs.forEach { (ws, needs) -> row(d, ws, needs, closed = false) }
            }
            val closed = devices.associateWith { menuWorkspaces(it, open = false) }.filterValues { it.isNotEmpty() }
            if (closed.isNotEmpty()) {
                HorizontalDivider(color = VerdeColors.Border)
                DropdownMenuItem(text = { Text("Closed workspaces", color = VerdeColors.Muted) },
                    trailingIcon = { Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, Modifier.rotate(if (closedOpen) 90f else 0f)) },
                    modifier = Modifier.semantics { stateDescription = if (closedOpen) "expanded" else "collapsed" },
                    onClick = { closedOpen = !closedOpen })
                if (closedOpen) closed.forEach { (d, list) ->
                    if (multi) heading(d, " · closed")
                    list.forEach { (ws, _) -> row(d, ws, 0, closed = true) }
                }
            }
            HorizontalDivider(color = VerdeColors.Border)
            DropdownMenuItem(text = { Text("New workspace…") }, leadingIcon = { Icon(Icons.Filled.Add, null, Modifier.size(20.dp)) },
                onClick = { open = false; actions.onNewWorkspace() })
        }
    }
}

@Composable
private fun MoreMenu(actions: ChatListActions, onCollapse: (() -> Unit)? = null) {
    var open by remember { mutableStateOf(false) }
    Box {
        IconButton(onClick = { open = true }, modifier = Modifier.pointerHoverIcon(PointerIcon.Hand).named("More").testTag(LIST_MORE)) {
            Icon(Icons.Filled.MoreVert, null, Modifier.rotate(90f))
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            LiveOverMenu()
            actions.onCompanions?.let { companions -> DropdownMenuItem(text = { Text("Companions") }, onClick = { open = false; companions() }) }
            actions.onInsights?.let { insights -> DropdownMenuItem(text = { Text("Machines & Usage") }, onClick = { open = false; insights() }) }
            DropdownMenuItem(text = { Text("All chats") }, onClick = { open = false; actions.onHistory() })
            DropdownMenuItem(text = { Text("New terminal") }, onClick = { open = false; actions.onNewTerminal() })
            actions.onSettings?.let { settings -> DropdownMenuItem(text = { Text("Settings") }, onClick = { open = false; settings() }) }
            // A narrow sidebar keeps its hide control here as a secondary path beside the chat header toggle.
            onCollapse?.let { collapse ->
                HorizontalDivider(color = VerdeColors.Border)
                DropdownMenuItem(text = { Text("Hide sidebar") }, modifier = Modifier.testTag(LIST_COLLAPSE),
                    leadingIcon = { Icon(painterResource(R.drawable.ic_sidebar_hide), null, modifier = Modifier.size(20.dp)) },
                    onClick = { open = false; collapse() })
            }
        }
    }
}

/** A device's own slim status line; Retry refreshes only that device. */
@Composable
private fun DeviceLine(device: DeviceProjection, status: DeviceStatus, actions: ChatListActions) {
    val text = when (status) {
        DeviceStatus.Online -> return
        DeviceStatus.Updating -> "Updating ${device.label}…"
        DeviceStatus.Loading -> "Loading ${device.label}…"
        DeviceStatus.Reconnecting -> "Reconnecting to ${device.label}…"
        DeviceStatus.Offline -> "${device.label} offline · " + if (device.hasData) "showing cached" else "nothing cached"
        DeviceStatus.NeedsAttention -> "${device.label} needs attention"
    }
    Row(Modifier.fillMaxWidth().heightIn(min = 32.dp).padding(horizontal = 16.dp).testTag(deviceLineTag(device.hostId))
        .semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite },
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        when (status) {
            DeviceStatus.Updating, DeviceStatus.Loading, DeviceStatus.Reconnecting -> CircularProgressIndicator(Modifier.size(12.dp), strokeWidth = 1.5.dp)
            else -> Box(Modifier.size(7.dp).background(if (status == DeviceStatus.Offline) VerdeColors.Subtle else VerdeColors.Warning, CircleShape))
        }
        Text(text, Modifier.weight(1f), style = MaterialTheme.typography.labelMedium, color = VerdeColors.Muted, maxLines = 1, overflow = TextOverflow.Ellipsis)
        when (status) {
            DeviceStatus.Offline -> TextButton(onClick = { actions.onRetry(device.hostId) },
                modifier = Modifier.heightIn(min = 40.dp).pointerHoverIcon(PointerIcon.Hand).named("Retry ${device.label}")) { Text("Retry") }
            DeviceStatus.NeedsAttention -> TextButton(onClick = actions.onManageDevices,
                modifier = Modifier.heightIn(min = 40.dp).pointerHoverIcon(PointerIcon.Hand)) { Text("Devices") }
            else -> Unit
        }
    }
}

@Composable
private fun ScopeShortcuts(filter: ListFilter, actions: ChatListActions) {
    val host = filter.wsHost ?: return
    val ws = filter.wsId ?: return
    Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        @Composable fun shortcut(label: String, icon: Int, onClick: () -> Unit) {
            Row(Modifier.weight(1f).heightIn(min = 40.dp).clip(RoundedCornerShape(8.dp)).background(VerdeColors.PanelAlt)
                .clickable(role = Role.Button, onClick = onClick).pointerHoverIcon(PointerIcon.Hand).nameOnly(label).padding(horizontal = 8.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally)) {
                Icon(painterResource(icon), null, Modifier.size(16.dp), tint = VerdeColors.Muted)
                Text(label, style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        shortcut("Changes", R.drawable.ic_changes) { actions.onChanges(host, ws) }
        shortcut("Files", R.drawable.ic_folder) { actions.onFiles(host, ws) }
        shortcut("Terminals", R.drawable.ic_tool_terminal) { actions.onWorkspace(host, ws) }
    }
}

@Composable
private fun LinkRow(label: String, onClick: () -> Unit) {
    Text(label, Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(role = Role.Button, onClick = onClick).pointerHoverIcon(PointerIcon.Hand)
        .wrapContentHeight(Alignment.CenterVertically).padding(horizontal = 16.dp),
        style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Accent, maxLines = 1, overflow = TextOverflow.Ellipsis)
}

@Composable
private fun PlaceholderRow(device: String, mark: Int) {
    Row(Modifier.fillMaxWidth().heightIn(min = 56.dp).padding(horizontal = 16.dp).nameOnly("Loading $device"),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Box(Modifier.fillMaxWidth(.7f).height(10.dp).background(VerdeColors.PanelMuted, RoundedCornerShape(4.dp)))
            Box(Modifier.fillMaxWidth(.4f).height(8.dp).background(VerdeColors.PanelMuted, RoundedCornerShape(4.dp)))
        }
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            DeviceMark(mark)
            Text(device, style = MaterialTheme.typography.labelSmall, color = VerdeColors.Subtle)
        }
    }
}

@Composable
private fun CompactQuestionRow(
    card: ChatQuestionCard,
    deviceLabel: String?,
    workspaceLabel: String?,
    mark: Int,
    selected: Boolean,
    tag: String,
    onClick: () -> Unit,
) {
    val heading = card.title.ifBlank { card.ask?.ifBlank { null } ?: "Question" }
    val parts = listOf(workspaceLabel, deviceLabel, "Needs you")
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 1.dp).clip(RoundedCornerShape(8.dp))
            .background(if (selected) VerdeColors.AccentWash else VerdeColors.Panel)
            .clickable(role = Role.Button, onClick = onClick)
            .pointerHoverIcon(PointerIcon.Hand).testTag(tag)
            .nameOnly(listOfNotNull(heading, *parts.filterNotNull().toTypedArray()).joinToString(", "), selected = selected)
            .heightIn(min = 56.dp).padding(horizontal = 8.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Box(Modifier.size(8.dp).background(VerdeColors.Warning, CircleShape))
        Column(Modifier.weight(1f)) {
            Text(heading, maxLines = 2, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium)
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                if (deviceLabel != null) DeviceMark(mark, 7.dp)
                Text(stateLine(parts, "Needs you", RowState.NeedsYou), style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        StateMark(ChatState.NeedsYou)
    }
}

/** Title, then "workspace · device · state · time" (each dropped when the filter already says it). */
@OptIn(ExperimentalFoundationApi::class, ExperimentalMaterial3Api::class)
@Composable
internal fun ListChatRow(row: ListRow, now: Long, showWorkspace: Boolean, showDevice: Boolean, mark: Int, selected: Boolean,
    review: Boolean = false, onPin: ((Boolean) -> Unit)? = null, onOpen: () -> Unit) {
    @Suppress("DEPRECATION") val clipboard = LocalClipboardManager.current
    var menu by remember(row.key) { mutableStateOf(false) }
    val reviewedHint = if (!review && row.reviewedAtMs != null && !row.reviewedBy.isNullOrBlank() &&
        row.state != ChatState.Running && row.state != ChatState.NeedsYou && row.state != ChatState.Failed)
        "Marked done by ${row.reviewedBy}" else null
    val state = row.orchestration.takeIf { it.isNotBlank() } ?: reviewedHint ?: chatStateLabel(row.state, row.status)
    val parts = listOf(row.workspaceLabel.takeIf { showWorkspace }, row.device.takeIf { showDevice }, state,
        row.lastActivityMs?.let { agoLabel(it, now) }, "offline".takeIf { row.stale })
    val canPin = onPin != null && row.canPin
    val content: @Composable () -> Unit = {
        Box(Modifier.fillMaxWidth().background(VerdeColors.Panel)) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 1.dp).clip(RoundedCornerShape(8.dp))
                .background(if (selected || review) VerdeColors.AccentWash else VerdeColors.Panel)
                .combinedClickable(onClick = onOpen, onLongClickLabel = "Chat actions", onLongClick = { menu = true })
                .pointerHoverIcon(PointerIcon.Hand).testTag(listRowTag(row))
                .nameOnly(listOfNotNull(row.title, "pinned".takeIf { row.pinned }, row.orchestrating.ifBlank { null }, *parts.filterNotNull().toTypedArray()).joinToString(", "), selected = selected)
                .alpha(if (row.stale) .55f else 1f)
                .heightIn(min = 56.dp).padding(horizontal = 8.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                ProviderGlyph(row.provider, Modifier.size(20.dp))
                Column(Modifier.weight(1f)) {
                    Text(row.title.ifBlank { "Untitled chat" }, maxLines = if (selected) 2 else 1, overflow = TextOverflow.Ellipsis,
                        style = MaterialTheme.typography.bodyLarge, fontWeight = if (row.state == ChatState.Unread) FontWeight.SemiBold else FontWeight.Normal)
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                        if (showDevice) DeviceMark(mark, 7.dp)
                        Text(stateLine(parts, state, row.state.rowState()), style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted,
                            maxLines = 1, overflow = TextOverflow.Ellipsis)
                    }
                }
                OrchestratingMark(row.orchestrating)
                if (row.pinned) {
                    Icon(painterResource(R.drawable.ic_pin), null, Modifier.size(13.dp).testTag("pin-indicator-${row.key}"), tint = VerdeColors.Muted)
                }
                if (row.state != ChatState.Running) StateMark(row.state)
            }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                LiveOverMenu()
                DropdownMenuItem(text = { Text("Open chat") }, onClick = { menu = false; onOpen() })
                if (canPin) {
                    DropdownMenuItem(
                        text = { Text(if (row.pinned) "Unpin" else "Pin") },
                        leadingIcon = { Icon(painterResource(R.drawable.ic_pin), null, Modifier.size(18.dp)) },
                        enabled = !row.stale,
                        modifier = Modifier.testTag("chat-action-pin-${row.key}"),
                        onClick = { menu = false; onPin!!(!row.pinned) },
                    )
                }
                DropdownMenuItem(text = { Text("Copy title") }, onClick = { menu = false; clipboard.setText(AnnotatedString(row.title)) })
            }
        }
    }
    if (canPin && !row.stale) {
        val dismissState = rememberSwipeToDismissBoxState(
            confirmValueChange = { value ->
                if (value == SwipeToDismissBoxValue.StartToEnd) onPin!!(!row.pinned)
                false
            },
        )
        SwipeToDismissBox(
            state = dismissState,
            enableDismissFromStartToEnd = true,
            enableDismissFromEndToStart = false,
            backgroundContent = {
                if (dismissState.dismissDirection == SwipeToDismissBoxValue.StartToEnd) {
                    Row(
                        Modifier.fillMaxSize().padding(horizontal = 8.dp, vertical = 1.dp)
                            .clip(RoundedCornerShape(8.dp)).background(VerdeColors.AccentWash)
                            .padding(horizontal = 16.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(painterResource(R.drawable.ic_pin), null, Modifier.size(16.dp), tint = VerdeColors.Accent)
                        Text(if (row.pinned) "Unpin" else "Pin", style = MaterialTheme.typography.labelLarge, color = VerdeColors.Accent)
                    }
                } else {
                    Box(Modifier.fillMaxSize())
                }
            },
            content = { content() },
        )
    } else {
        content()
    }
}

/** The detail pane before anything is open beside the list. */
@Composable
internal fun DetailPlaceholder() {
    val toggle = LocalSidebarToggle.current
    val onNewChat = LocalNewChat.current
    Box(Modifier.fillMaxSize().background(VerdeColors.Background)) {
        if (toggle != null) {
            Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
                SidebarToggleButton(toggle)
                Spacer(Modifier.weight(1f))
                LocalCompanionHeader.current?.let { CompanionHeaderButton(it) }
                LocalNeedsYou.current?.let { NeedsYouButton(it) }
            }
        }
        Column(Modifier.align(Alignment.Center), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(if (toggle?.visible == false) "Sidebar hidden." else "Pick a chat on the left.",
                style = MaterialTheme.typography.bodyLarge, color = VerdeColors.Muted)
            if (toggle?.visible == false && onNewChat != null) {
                OutlinedButton(onClick = onNewChat, modifier = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand)) {
                    Icon(Icons.Filled.Add, null, Modifier.size(18.dp))
                    Spacer(Modifier.width(6.dp))
                    Text("New chat")
                }
            }
        }
    }
}
