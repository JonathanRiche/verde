package dev.verdeai.app

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.PointerIcon
import androidx.compose.ui.input.pointer.pointerHoverIcon
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import dev.verdeai.core.*
import kotlinx.coroutines.delay
import java.time.ZoneId
import kotlin.math.roundToInt

internal const val INSIGHTS_SCREEN = "insights-screen"
internal const val INSIGHTS_TAB_MACHINES = "insights-tab-machines"
internal const val INSIGHTS_TAB_USAGE = "insights-tab-usage"
internal const val INSIGHTS_REFRESH = "insights-refresh"
internal fun insightsMachineRowTag(hostId: String) = "insights-machine-$hostId"
internal fun insightsViewChipTag(mode: UsageViewMode) = "insights-view-${mode.name.lowercase()}"
internal fun insightsRangeChipTag(range: UsageRangeOption) = "insights-range-${range.wire}"

/** Route wrapper that owns the `InsightsModel`, periodic visible-only polling, and lifecycle hooks. */
@Composable
internal fun InsightsRoute(
    hosts: HostsModel,
    networkAvailable: Boolean,
    onOpenChats: (String) -> Unit,
    onManageDevices: () -> Unit,
    onBack: () -> Unit,
) {
    val context = LocalContext.current
    val appContext = context.applicationContext
    val initial = remember(appContext) { InsightsFilterPrefs.load(appContext) }
    val model: InsightsModel = viewModel(
        key = "insights",
        factory = viewModelFactory {
            initializer {
                InsightsModel(
                    hosts = hosts,
                    initialFilters = initial,
                    onPersistFilters = { InsightsFilterPrefs.save(appContext, it) },
                )
            }
        },
    )
    val state by model.state.collectAsState()
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    val resumed = lifecycle.isAtLeast(Lifecycle.State.RESUMED)

    LaunchedEffect(networkAvailable) { model.setNetworkAvailable(networkAvailable) }
    DisposableEffect(resumed) {
        model.setVisible(resumed)
        onDispose { model.setVisible(false) }
    }
    // Gentle 10 s metrics refresh only while visible on the Machines tab.
    LaunchedEffect(resumed, state.filters.tab) {
        if (!resumed || state.filters.tab != InsightsTab.Machines) return@LaunchedEffect
        while (true) {
            delay(10_000)
            model.refresh(parts = "metrics", force = false)
        }
    }

    InsightsScreen(
        state = state,
        onSelectTab = model::selectTab,
        onSelectViewMode = model::selectViewMode,
        onSelectRange = model::selectRange,
        onSelectMachine = model::selectMachine,
        onSelectProvider = model::selectProvider,
        onRefresh = { model.refresh(parts = "all", force = true) },
        onRetryHost = model::retryHost,
        onOpenChats = onOpenChats,
        onManageDevices = onManageDevices,
        onBack = onBack,
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun InsightsScreen(
    state: InsightsUiState,
    onSelectTab: (InsightsTab) -> Unit,
    onSelectViewMode: (UsageViewMode) -> Unit,
    onSelectRange: (UsageRangeOption) -> Unit,
    onSelectMachine: (String?) -> Unit,
    onSelectProvider: (String?) -> Unit,
    onRefresh: () -> Unit,
    onRetryHost: (String) -> Unit,
    onOpenChats: (String) -> Unit,
    onManageDevices: () -> Unit,
    onBack: () -> Unit,
    zone: ZoneId = ZoneId.systemDefault(),
) {
    var drilldownHostId by remember { mutableStateOf<String?>(null) }
    val drilldownHost = drilldownHostId?.let { id -> state.hosts.find { it.hostId == id } }

    Column(Modifier.fillMaxSize().background(VerdeColors.Background).testTag(INSIGHTS_SCREEN)) {
        VerdeTopBar(
            title = { Text("Machines & Usage", maxLines = 1, overflow = TextOverflow.Ellipsis) },
            showWorkspaceMenu = false,
            navigationIcon = {
                IconButton(onClick = onBack, modifier = Modifier.named("Back").pointerHoverIcon(PointerIcon.Hand)) {
                    Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = null)
                }
            },
            actions = {
                IconButton(
                    onClick = onRefresh,
                    modifier = Modifier.named("Refresh machines and usage").pointerHoverIcon(PointerIcon.Hand).testTag(INSIGHTS_REFRESH),
                ) {
                    Icon(Icons.Filled.Refresh, contentDescription = null)
                }
            },
        )

        TabRow(
            selectedTabIndex = state.filters.tab.ordinal,
            containerColor = VerdeColors.Panel,
            contentColor = VerdeColors.Accent,
        ) {
            InsightsTab.entries.forEach { tab ->
                val selected = state.filters.tab == tab
                val tag = if (tab == InsightsTab.Machines) INSIGHTS_TAB_MACHINES else INSIGHTS_TAB_USAGE
                Tab(
                    selected = selected,
                    onClick = { onSelectTab(tab) },
                    modifier = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand).testTag(tag),
                    text = { Text(tab.label, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    selectedContentColor = VerdeColors.Accent,
                    unselectedContentColor = VerdeColors.Muted,
                )
            }
        }

        PullToRefreshBox(
            isRefreshing = state.refreshing,
            onRefresh = onRefresh,
            modifier = Modifier.weight(1f).fillMaxWidth(),
        ) {
            when (state.filters.tab) {
                InsightsTab.Machines -> MachinesTabContent(
                    state = state,
                    onInspectHost = { drilldownHostId = it },
                    onRetryHost = onRetryHost,
                    onManageDevices = onManageDevices,
                )
                InsightsTab.Usage -> UsageTabContent(
                    state = state,
                    zone = zone,
                    onSelectViewMode = onSelectViewMode,
                    onSelectRange = onSelectRange,
                    onSelectMachine = onSelectMachine,
                    onSelectProvider = onSelectProvider,
                    onRefresh = onRefresh,
                )
            }
        }
    }

    if (drilldownHost != null) {
        MachineDrilldownSheet(
            host = drilldownHost,
            nowMs = state.nowMs,
            onOpenChats = {
                drilldownHostId = null
                onOpenChats(drilldownHost.hostId)
            },
            onManageDevices = {
                drilldownHostId = null
                onManageDevices()
            },
            onDismiss = { drilldownHostId = null },
        )
    }
}

// ---- Machines tab ----

@Composable
private fun MachinesTabContent(
    state: InsightsUiState,
    onInspectHost: (String) -> Unit,
    onRetryHost: (String) -> Unit,
    onManageDevices: () -> Unit,
) {
    if (state.hosts.isEmpty()) {
        Column(
            Modifier.fillMaxSize().padding(24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text("No paired machines yet.", style = MaterialTheme.typography.titleMedium)
            Text(
                "Pair this phone with Verde on a computer to monitor its CPU, memory, disk, and active agents.",
                style = MaterialTheme.typography.bodyMedium,
                color = VerdeColors.Muted,
            )
            OutlinedButton(
                onClick = onManageDevices,
                modifier = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand),
            ) { Text("Manage devices") }
        }
        return
    }

    LazyColumn(
        modifier = Modifier.fillMaxSize().testTag("insights-machines-list"),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        items(state.hosts, key = { it.hostId }) { host ->
            MachineCard(
                host = host,
                nowMs = state.nowMs,
                onClick = { onInspectHost(host.hostId) },
                onRetry = { onRetryHost(host.hostId) },
                onManageDevices = onManageDevices,
            )
        }
    }
}

@Composable
private fun MachineCard(
    host: HostInsightsItem,
    nowMs: Long,
    onClick: () -> Unit,
    onRetry: () -> Unit,
    onManageDevices: () -> Unit,
) {
    val metrics = host.view?.metrics
    val stale = host.view?.metrics_stale == true || host.metricsState != "ok"
    val statusText = hostStateHeadline(host.metricsState, host.metricsMessage, host.lastOkMs, nowMs)
    val dotColor = when (host.metricsState) {
        "ok" -> VerdeColors.Accent
        "connecting" -> VerdeColors.Subtle
        "access_revoked", "identity_changed" -> VerdeColors.Danger
        "unresponsive", "no_permission", "needs_update" -> VerdeColors.Warning
        else -> VerdeColors.Subtle
    }

    // Offline rows without cached data collapse to a single quiet line.
    val collapsedOffline = host.metricsState == "offline" && metrics == null

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .background(VerdeColors.Panel)
            .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
            .clickable(role = Role.Button, onClick = onClick)
            .pointerHoverIcon(PointerIcon.Hand)
            .testTag(insightsMachineRowTag(host.hostId))
            .padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Row(
            Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Box(Modifier.size(8.dp).background(dotColor, CircleShape))
            Text(
                host.label,
                style = MaterialTheme.typography.titleMedium,
                modifier = Modifier.weight(1f),
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            if (host.view?.metrics_pending == true) {
                CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 1.8.dp)
            }
            Text(
                statusText,
                style = MaterialTheme.typography.bodySmall,
                color = if (host.metricsState == "access_revoked" || host.metricsState == "identity_changed") VerdeColors.Danger else VerdeColors.Muted,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
        }

        if (collapsedOffline) {
            return@Column
        }

        if (metrics != null) {
            val cpuPct = metrics.cpu?.used_percent?.takeIf { it.isFinite() }?.coerceIn(0.0, 100.0)
            val mem = metrics.memory
            val memPct = mem?.let { if (it.total_bytes > 0uL) (it.used_bytes.toDouble() / it.total_bytes.toDouble()) * 100.0 else null }
            val primaryDisk = metrics.disks.firstOrNull()
            val diskFreePct = primaryDisk?.let {
                if (it.total_bytes > 0uL) (it.available_bytes.toDouble() / it.total_bytes.toDouble()) * 100.0 else null
            }
            val diskUsedPct = diskFreePct?.let { (100.0 - it).coerceIn(0.0, 100.0) }

            ResourceMeterRow(
                label = "CPU",
                valueText = cpuPct?.let { "${it.roundToInt()}%" } ?: "Unavailable",
                fraction = cpuPct?.let { (it / 100.0).toFloat().coerceIn(0f, 1f) },
                alert = cpuPct != null && cpuPct >= 90.0,
            )
            ResourceMeterRow(
                label = "Memory",
                valueText = mem?.let { "${formatBytes(it.used_bytes)} / ${formatBytes(it.total_bytes)}" + if (it.limited) " (limit)" else "" } ?: "Unavailable",
                fraction = memPct?.let { (it / 100.0).toFloat().coerceIn(0f, 1f) },
                alert = memPct != null && memPct >= 90.0,
            )
            ResourceMeterRow(
                label = primaryDisk?.label ?: "Disk",
                valueText = primaryDisk?.let { "${formatBytes(it.available_bytes)} free" } ?: "Unavailable",
                fraction = diskUsedPct?.let { (it / 100.0).toFloat().coerceIn(0f, 1f) },
                alert = diskFreePct != null && diskFreePct <= 10.0,
            )

            Row(
                Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                val activeCount = activeAgentCount(metrics.agents)
                val badgeBg = if (activeCount > 0L) VerdeColors.AccentWash else VerdeColors.PanelAlt
                val badgeFg = if (activeCount > 0L) VerdeColors.AccentHi else VerdeColors.Muted
                Text(
                    agentSummaryText(metrics.agents),
                    style = MaterialTheme.typography.labelMedium,
                    color = badgeFg,
                    modifier = Modifier
                        .clip(RoundedCornerShape(6.dp))
                        .background(badgeBg)
                        .padding(horizontal = 8.dp, vertical = 4.dp),
                )
                val fetched = host.view?.metrics_fetched_at_ms ?: 0L
                if (stale && fetched > 0L) {
                    Text(
                        "Values from ${formatClockTime(fetched)}",
                        style = MaterialTheme.typography.labelSmall,
                        color = VerdeColors.Subtle,
                    )
                }
            }
        } else {
            when (host.metricsState) {
                "access_revoked", "identity_changed" -> {
                    TextButton(
                        onClick = onManageDevices,
                        modifier = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand),
                    ) { Text("Review in Devices") }
                }
                "unresponsive" -> {
                    TextButton(
                        onClick = onRetry,
                        modifier = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand),
                    ) { Text("Retry") }
                }
                "ok" -> {
                    Text(
                        if (host.view?.metrics_pending == true) "Reading machine status…" else "No metrics received yet.",
                        style = MaterialTheme.typography.bodySmall,
                        color = VerdeColors.Muted,
                    )
                }
            }
        }
    }
}

@Composable
private fun ResourceMeterRow(
    label: String,
    valueText: String,
    fraction: Float?,
    alert: Boolean,
) {
    val barColor = when {
        fraction == null -> VerdeColors.PanelMuted
        alert -> VerdeColors.Danger
        else -> VerdeColors.Muted
    }
    Column(
        Modifier.fillMaxWidth().semantics(mergeDescendants = true) {
            contentDescription = "$label: $valueText"
        },
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            Text(label, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
            Text(
                valueText,
                style = MaterialTheme.typography.bodySmall.copy(fontFamily = VerdeMono),
                color = if (alert) VerdeColors.Danger else VerdeColors.Text,
            )
        }
        Box(
            Modifier
                .fillMaxWidth()
                .height(4.dp)
                .clip(RoundedCornerShape(2.dp))
                .background(VerdeColors.PanelMuted),
        ) {
            if (fraction != null) {
                Box(
                    Modifier
                        .fillMaxWidth(fraction.coerceIn(0f, 1f))
                        .fillMaxHeight()
                        .background(barColor, RoundedCornerShape(2.dp)),
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun MachineDrilldownSheet(
    host: HostInsightsItem,
    nowMs: Long,
    onOpenChats: () -> Unit,
    onManageDevices: () -> Unit,
    onDismiss: () -> Unit,
) {
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        dragHandle = { TopModalDragHandle() },
        sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = VerdeColors.Panel,
    ) {
        LiveOverModal()
        Column(
            Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp)
                .testTag("insights-machine-sheet"),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(
                    host.label,
                    style = MaterialTheme.typography.titleLarge,
                    modifier = Modifier.weight(1f).semantics { heading() },
                )
                SheetCloseButton(onDismiss)
            }

            SelectionContainer {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    val statusText = hostStateHeadline(host.metricsState, host.metricsMessage, host.lastOkMs, nowMs)
                    Text(statusText, style = MaterialTheme.typography.bodyMedium, color = VerdeColors.Muted)

                    val metrics = host.view?.metrics
                    if (metrics != null) {
                        DetailLine("System", "${metrics.os} · ${metrics.arch}")
                        if (metrics.server_version.isNotBlank()) DetailLine("Verde", metrics.server_version)
                        metrics.cpu?.let { cpu ->
                            if (cpu.used_percent.isFinite()) {
                                val pct = cpu.used_percent.coerceIn(0.0, 100.0).roundToInt()
                                DetailLine("CPU", "$pct% across ${cpu.cores} cores")
                            }
                        }
                        metrics.memory?.let {
                            DetailLine(
                                "Memory",
                                "${formatBytes(it.used_bytes)} / ${formatBytes(it.total_bytes)}" + if (it.limited) " (container limit)" else "",
                            )
                        }
                        if (metrics.disks.isNotEmpty()) {
                            Text("Disks", style = MaterialTheme.typography.titleSmall, modifier = Modifier.semantics { heading() })
                            metrics.disks.forEach { d ->
                                DetailLine(d.label, "${formatBytes(d.available_bytes)} free of ${formatBytes(d.total_bytes)}")
                            }
                        }
                        Text("Agents", style = MaterialTheme.typography.titleSmall, modifier = Modifier.semantics { heading() })
                        DetailLine(
                            "Active",
                            "${metrics.agents.working} working · ${metrics.agents.waiting} waiting · ${metrics.agents.queued} queued" +
                                if (!metrics.agents.terminal_known) " (terminal liveness unverified)" else "",
                        )
                    }

                    val limits = host.view?.limits.orEmpty()
                    if (limits.isNotEmpty()) {
                        Text("Plan limits on this machine", style = MaterialTheme.typography.titleSmall, modifier = Modifier.semantics { heading() })
                        limits.forEach { p ->
                            val summary = if (p.status == "ok" && p.windows.isNotEmpty()) {
                                p.windows.joinToString(" · ") { "${it.label}: ${formatLeftLabel(it)}" }
                            } else {
                                p.message ?: p.status
                            }
                            DetailLine(p.label, summary)
                        }
                    }

                    val measured = host.view?.measured
                    if (measured != null) {
                        Text("Measured usage (${host.view.measured_range})", style = MaterialTheme.typography.titleSmall, modifier = Modifier.semantics { heading() })
                        DetailLine("Tokens", formatTokens(totalTokens(measured.totals)))
                        DetailLine("Turns", "${measured.totals.turns_measured} of ${measured.totals.turns} reported tokens")
                        measured.totals.cost.forEach { c ->
                            val label = if (c.basis == "reported") "Reported cost" else "Estimated cost"
                            DetailLine(label, formatMicros(c.micros, c.currency))
                        }
                    }
                }
            }

            HorizontalDivider(color = VerdeColors.Border)
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Button(
                    onClick = onOpenChats,
                    shape = MaterialTheme.shapes.small,
                    modifier = Modifier.weight(1f).heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand),
                ) { Text("Open chats") }
                OutlinedButton(
                    onClick = onManageDevices,
                    shape = MaterialTheme.shapes.small,
                    modifier = Modifier.weight(1f).heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand),
                ) { Text("Manage pairing") }
            }
        }
    }
}

@Composable
private fun DetailLine(label: String, value: String) {
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.Top) {
        Text(label, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted, modifier = Modifier.padding(end = 12.dp))
        Text(value, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Text)
    }
}

// ---- Usage tab ----

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun UsageTabContent(
    state: InsightsUiState,
    zone: ZoneId,
    onSelectViewMode: (UsageViewMode) -> Unit,
    onSelectRange: (UsageRangeOption) -> Unit,
    onSelectMachine: (String?) -> Unit,
    onSelectProvider: (String?) -> Unit,
    onRefresh: () -> Unit,
) {
    val overview = state.overview
    LazyColumn(
        modifier = Modifier.fillMaxSize().testTag("insights-usage-list"),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        // Filter bar: Machine + Provider dropdowns, View mode chips, Range chips
        item(key = "filters") {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(
                    Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    MachineFilterDropdown(state.hosts, state.filters.machineHostId, onSelectMachine)
                    ProviderFilterDropdown(state.availableProviders, state.filters.provider, onSelectProvider)
                }
                FlowRow(
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    UsageViewMode.entries.forEach { mode ->
                        FilterChip(
                            selected = state.filters.viewMode == mode,
                            onClick = { onSelectViewMode(mode) },
                            label = { Text(mode.label) },
                            modifier = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand).testTag(insightsViewChipTag(mode)),
                        )
                    }
                }
                if (state.filters.viewMode != UsageViewMode.Limits) {
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        UsageRangeOption.entries.forEach { rng ->
                            FilterChip(
                                selected = state.filters.range == rng,
                                onClick = { onSelectRange(rng) },
                                label = { Text(rng.label) },
                                modifier = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand).testTag(insightsRangeChipTag(rng)),
                            )
                        }
                    }
                }
            }
        }

        // Honest notices for offline / needs-update / no-permission hosts
        val hostStatuses = overview?.hosts.orEmpty().filter { hs ->
            val relevantState = if (state.filters.viewMode == UsageViewMode.Limits) hs.limits_state else hs.measured_state
            relevantState != "ok"
        }
        if (hostStatuses.isNotEmpty()) {
            item(key = "host-notices") {
                Column(
                    Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(8.dp))
                        .background(VerdeColors.PanelAlt)
                        .padding(12.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    hostStatuses.forEach { hs ->
                        val st = if (state.filters.viewMode == UsageViewMode.Limits) hs.limits_state else hs.measured_state
                        val msg = if (state.filters.viewMode == UsageViewMode.Limits) hs.limits_message else hs.measured_message
                        Text(
                            "${hs.label}: ${hostStateHeadline(st, msg, hs.last_ok_ms, state.nowMs)}",
                            style = MaterialTheme.typography.bodySmall,
                            color = VerdeColors.Muted,
                        )
                    }
                }
            }
        }

        state.mergeError?.let { err ->
            item(key = "merge-error") {
                Text(err, color = VerdeColors.Danger, style = MaterialTheme.typography.bodySmall)
            }
        }

        when (state.filters.viewMode) {
            UsageViewMode.Limits -> limitsItems(overview, state.nowMs, zone, onRefresh)
            UsageViewMode.Tokens -> tokensItems(overview, state.nowMs, zone)
            UsageViewMode.Cost -> costItems(overview, state.nowMs, zone)
        }
    }
}

private fun androidx.compose.foundation.lazy.LazyListScope.limitsItems(
    overview: InsightsUsageOverview?,
    nowMs: Long,
    zone: ZoneId,
    onRefresh: () -> Unit,
) {
    val limits = overview?.limits.orEmpty()
    if (limits.isEmpty()) {
        item(key = "limits-empty") {
            EmptyPanel(
                title = "No plan limits available",
                body = "Connect a machine with a signed-in provider to view rolling limit windows and reset times.",
            )
        }
        return
    }

    val agenda = buildResetsAgenda(limits, nowMs, zone)
    if (agenda.isNotEmpty()) {
        item(key = "resets-heading") {
            VerdeSection("Resets agenda", inset = 0.dp)
        }
        item(key = "resets-card") {
            Column(
                Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(10.dp))
                    .background(VerdeColors.Panel)
                    .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
                    .padding(12.dp)
                    .testTag("insights-resets-agenda"),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                agenda.forEach { (group, groupItems) ->
                    Text(
                        group,
                        style = MaterialTheme.typography.labelLarge,
                        color = VerdeColors.Muted,
                        modifier = Modifier.semantics { heading() },
                    )
                    groupItems.forEach { item ->
                        val a11y = listOfNotNull(
                            "${item.timeLabel}, ${item.providerLabel} ${item.windowLabel}",
                            item.leftLabel,
                            item.usedLabel,
                            "resets in ${item.countdownLabel}",
                        ).joinToString(", ")
                        Row(
                            Modifier
                                .fillMaxWidth()
                                .semantics(mergeDescendants = true) { contentDescription = a11y },
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(
                                "${item.timeLabel} · ${item.providerLabel} ${item.windowLabel}",
                                style = MaterialTheme.typography.bodySmall,
                                modifier = Modifier.weight(1f).padding(end = 8.dp),
                            )
                            Text(
                                item.leftLabel,
                                style = MaterialTheme.typography.labelMedium.copy(fontFamily = VerdeMono),
                                color = severityColor(item.severity),
                            )
                        }
                    }
                }
            }
        }
    }

    item(key = "accounts-heading") {
        VerdeSection("Plan limits", inset = 0.dp)
    }

    items(limits, key = { it.account_id }) { account ->
        AccountLimitCard(account, nowMs, zone, onRefresh)
    }
}

@Composable
private fun AccountLimitCard(
    account: InsightsMergedAccountLimit,
    nowMs: Long,
    zone: ZoneId,
    onRefresh: () -> Unit,
) {
    Column(
        Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .background(VerdeColors.Panel)
            .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
            .padding(14.dp)
            .testTag("insights-account-${account.account_id}"),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Row(
            Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            ProviderGlyph(account.provider, Modifier.size(20.dp))
            Column(Modifier.weight(1f)) {
                val title = listOfNotNull(account.label, account.plan?.takeIf { it.isNotBlank() }).joinToString(" · ")
                Text(title, style = MaterialTheme.typography.titleMedium)
                if (account.machine_labels.isNotEmpty()) {
                    Text(
                        account.machine_labels.joinToString(", "),
                        style = MaterialTheme.typography.bodySmall,
                        color = VerdeColors.Muted,
                    )
                }
            }
            if (account.stale && account.fetched_at_ms > 0) {
                Text(
                    "Stale · ${formatRelativeAge(account.fetched_at_ms, nowMs)}",
                    style = MaterialTheme.typography.labelSmall,
                    color = VerdeColors.Warning,
                )
            }
        }

        if (account.shared_uncertain) {
            Text(
                "May be the same account as another machine",
                style = MaterialTheme.typography.bodySmall,
                color = VerdeColors.Warning,
            )
        }

        SelectionContainer {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                if (account.status != "ok") {
                    Text(
                        account.message ?: when (account.status) {
                            "not_signed_in" -> "Not signed in"
                            "not_supported" -> "Plan limits not supported for this provider"
                            "unavailable" -> "No plan limits for this account"
                            else -> "Couldn't read plan limits"
                        },
                        style = MaterialTheme.typography.bodySmall,
                        color = VerdeColors.Muted,
                    )
                } else if (account.windows.isEmpty()) {
                    Text(
                        account.message ?: "No active limit windows reported.",
                        style = MaterialTheme.typography.bodySmall,
                        color = VerdeColors.Muted,
                    )
                } else {
                    account.windows.forEach { w ->
                        LimitWindowRow(account.label, w, nowMs, zone, onRefresh)
                    }
                    account.message?.takeIf { it.isNotBlank() }?.let { note ->
                        Text(note, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
                    }
                }

                account.credits?.let { credits ->
                    HorizontalDivider(color = VerdeColors.Border)
                    AccountSpendBlock(credits)
                }
            }
        }
    }
}

@Composable
private fun LimitWindowRow(
    providerLabel: String,
    window: InsightsUsageWindow,
    nowMs: Long,
    zone: ZoneId,
    onRefresh: () -> Unit,
) {
    val left = remainingPercent(window.used_percent)
    val used = formatUsedLabel(window)
    val leftText = formatLeftLabel(window)
    val pace = paceSentence(window)
    val severity = effectiveWindowSeverity(window)
    val resetText = window.resets_at_ms?.let {
        if (it <= nowMs) "reset due" else "resets ${formatResetTime(it, nowMs, zone)} (${formatCountdown(it, nowMs)})"
    }
    val a11y = listOfNotNull(
        "$providerLabel ${window.label}",
        leftText,
        used,
        resetText,
        pace,
    ).joinToString(", ")

    Column(
        Modifier
            .fillMaxWidth()
            .semantics(mergeDescendants = true) { contentDescription = a11y },
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Row(
            Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(window.label, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
            Text(
                leftText,
                style = MaterialTheme.typography.bodyMedium.copy(fontFamily = VerdeMono),
                color = severityColor(severity),
            )
        }

        // Window bar: fill is remaining %, tick marks where even pace would be.
        if (window.pace != "reset_due" && left != null) {
            val fillFrac = (left / 100.0).toFloat().coerceIn(0f, 1f)
            val evenLeftFrac = window.elapsed_percent?.let { ((100.0 - it) / 100.0).toFloat().coerceIn(0f, 1f) }
            val trackColor = VerdeColors.PanelMuted
            val fillColor = severityColor(severity)
            val tickColor = VerdeColors.Text
            Canvas(Modifier.fillMaxWidth().height(10.dp)) {
                val barTop = size.height * 0.2f
                val barHeight = size.height * 0.6f
                val r = CornerRadius(3.dp.toPx(), 3.dp.toPx())
                drawRoundRect(trackColor, Offset(0f, barTop), Size(size.width, barHeight), r)
                if (fillFrac > 0f) {
                    drawRoundRect(fillColor, Offset(0f, barTop), Size(size.width * fillFrac, barHeight), r)
                }
                if (evenLeftFrac != null) {
                    val x = size.width * evenLeftFrac
                    drawLine(
                        color = tickColor,
                        start = Offset(x, 0f),
                        end = Offset(x, size.height),
                        strokeWidth = 2.dp.toPx(),
                    )
                }
            }
        }

        Row(
            Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            val sub = listOfNotNull(pace, resetText).joinToString(" · ")
            if (sub.isNotBlank()) {
                Text(sub, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted, modifier = Modifier.weight(1f))
            }
            if (window.pace == "reset_due") {
                TextButton(
                    onClick = onRefresh,
                    modifier = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand),
                ) { Text("Refresh") }
            }
        }
    }
}

@Composable
private fun AccountSpendBlock(credits: InsightsUsageCredits) {
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text("Account spend", style = MaterialTheme.typography.labelLarge, color = VerdeColors.Muted)
        val detail = buildList {
            if (credits.unlimited) add("Unlimited")
            credits.used?.let { u ->
                val cur = credits.currency ?: ""
                val lim = credits.limit?.let { " / ${formatMajor(it, cur)}" } ?: ""
                add("Used ${formatMajor(u, cur)}$lim")
            }
            credits.balance?.let { b ->
                add("Balance ${formatMajor(b, credits.currency ?: "")}")
            }
            credits.note?.takeIf { it.isNotBlank() }?.let { add(it) }
        }.joinToString(" · ")
        Text(
            if (detail.isNotBlank()) "${credits.label}: $detail" else credits.label,
            style = MaterialTheme.typography.bodySmall,
            color = VerdeColors.Text,
        )
    }
}

private fun formatMajor(value: Double, currency: String): String {
    if (!value.isFinite()) return "Unavailable"
    return when (currency.uppercase()) {
        "USD" -> String.format(java.util.Locale.US, "$%.2f", value)
        "EUR" -> String.format(java.util.Locale.US, "€%.2f", value)
        "GBP" -> String.format(java.util.Locale.US, "£%.2f", value)
        "" -> String.format(java.util.Locale.US, "%.2f", value)
        else -> String.format(java.util.Locale.US, "%s %.2f", currency.uppercase(), value)
    }
}

private fun androidx.compose.foundation.lazy.LazyListScope.tokensItems(
    overview: InsightsUsageOverview?,
    nowMs: Long,
    zone: ZoneId,
) {
    val measured = overview?.measured
    val sinceLabel = formatSinceDate(measured?.since_ms ?: 0L, nowMs, zone)
    val footnote = "Measured since $sinceLabel · Terminal sessions aren't included."

    if (measured == null || measured.totals.turns == 0uL) {
        item(key = "tokens-empty") {
            EmptyPanel(
                title = "Nothing measured yet",
                body = footnote,
            )
        }
        return
    }

    item(key = "tokens-summary") {
        SelectionContainer {
            Column(
                Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(10.dp))
                    .background(VerdeColors.Panel)
                    .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
                    .padding(14.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text("Total tokens", style = MaterialTheme.typography.labelLarge, color = VerdeColors.Muted)
                Text(
                    formatTokens(totalTokens(measured.totals)),
                    style = MaterialTheme.typography.headlineMedium.copy(fontFamily = VerdeMono),
                )
                Text(
                    "${measured.totals.turns_measured} of ${measured.totals.turns} turns reported tokens" +
                        if (measured.totals.turns_partial > 0uL) " (${measured.totals.turns_partial} partial)" else "",
                    style = MaterialTheme.typography.bodySmall,
                    color = VerdeColors.Muted,
                )
                HorizontalDivider(color = VerdeColors.Border)
                DetailLine("Input", formatTokens(measured.totals.input))
                DetailLine("Output", formatTokens(measured.totals.output))
                if (measured.totals.cache_read > 0uL) DetailLine("Cache read", formatTokens(measured.totals.cache_read))
                if (measured.totals.cache_write > 0uL) DetailLine("Cache write", formatTokens(measured.totals.cache_write))
                if (measured.totals.reasoning > 0uL) DetailLine("Reasoning (in output)", formatTokens(measured.totals.reasoning))
                Text(footnote, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle)
            }
        }
    }

    if (measured.series.isNotEmpty()) {
        item(key = "tokens-series") {
            SeriesBarsCard(measured.series, SeriesChartMode.Tokens)
        }
    }

    if (measured.by_provider.isNotEmpty()) {
        item(key = "tokens-by-provider") {
            BreakdownCard("By provider", measured.by_provider.map { row ->
                row.provider to "${formatTokens(totalTokens(row.totals))} (${row.totals.turns} turns)"
            })
        }
    }

    if (measured.by_model.isNotEmpty()) {
        item(key = "tokens-by-model") {
            BreakdownCard("By model", measured.by_model.map { row ->
                "${row.provider} · ${row.model}" to formatTokens(totalTokens(row.totals))
            })
        }
    }

    if (measured.by_machine.isNotEmpty()) {
        item(key = "tokens-by-machine") {
            BreakdownCard("By machine", measured.by_machine.map { row ->
                row.label to formatTokens(totalTokens(row.totals))
            })
        }
    }
}

private fun androidx.compose.foundation.lazy.LazyListScope.costItems(
    overview: InsightsUsageOverview?,
    nowMs: Long,
    zone: ZoneId,
) {
    val measured = overview?.measured
    val sinceLabel = formatSinceDate(measured?.since_ms ?: 0L, nowMs, zone)
    val footnote = "Measured since $sinceLabel · Terminal sessions aren't included."

    if (measured == null || measured.totals.turns == 0uL) {
        item(key = "cost-empty") {
            EmptyPanel(
                title = "Nothing measured yet",
                body = "Not a bill. $footnote",
            )
        }
        return
    }

    val estimated = measured.totals.cost.filter { it.basis == "estimated" }
    val reported = measured.totals.cost.filter { it.basis == "reported" }
    val turnsWithoutCost = measured.totals.turns - measured.totals.turns_with_cost

    item(key = "cost-summary") {
        SelectionContainer {
            Column(
                Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(10.dp))
                    .background(VerdeColors.Panel)
                    .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
                    .padding(14.dp)
                    .testTag("insights-cost-summary"),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                    Text("Measured cost", style = MaterialTheme.typography.labelLarge, color = VerdeColors.Muted)
                    Text(
                        "Not a bill",
                        style = MaterialTheme.typography.labelSmall,
                        color = VerdeColors.Warning,
                        modifier = Modifier
                            .clip(RoundedCornerShape(4.dp))
                            .background(VerdeColors.WarningPanel)
                            .padding(horizontal = 6.dp, vertical = 2.dp),
                    )
                }

                if (estimated.isEmpty() && reported.isEmpty()) {
                    Text("No cost reported", style = MaterialTheme.typography.titleMedium)
                } else {
                    if (reported.isNotEmpty()) {
                        DetailLine(
                            "Reported",
                            reported.joinToString(" + ") { formatMicros(it.micros, it.currency) },
                        )
                    }
                    if (estimated.isNotEmpty()) {
                        DetailLine(
                            "Estimated",
                            estimated.joinToString(" + ") { formatMicros(it.micros, it.currency) },
                        )
                    }
                }

                if (turnsWithoutCost > 0uL) {
                    Text(
                        "$turnsWithoutCost of ${measured.totals.turns} turns have no cost",
                        style = MaterialTheme.typography.bodySmall,
                        color = VerdeColors.Muted,
                    )
                }
                Text(footnote, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Subtle)
            }
        }
    }

    // Reported and estimated costs are rendered as separate series and never summed.
    if (measured.series.any { it.cost_reported_micros > 0L }) {
        item(key = "cost-series-reported") {
            SeriesBarsCard(measured.series, SeriesChartMode.ReportedCost)
        }
    }
    if (measured.series.any { it.cost_estimated_micros > 0L }) {
        item(key = "cost-series-estimated") {
            SeriesBarsCard(measured.series, SeriesChartMode.EstimatedCost)
        }
    }

    if (measured.by_provider.isNotEmpty()) {
        item(key = "cost-by-provider") {
            BreakdownCard("By provider", measured.by_provider.map { row ->
                row.provider to formatSeparateCosts(row.totals.cost)
            })
        }
    }

    if (measured.by_model.isNotEmpty()) {
        item(key = "cost-by-model") {
            BreakdownCard("By model", measured.by_model.map { row ->
                "${row.provider} · ${row.model}" to formatSeparateCosts(row.totals.cost)
            })
        }
    }

    if (measured.by_machine.isNotEmpty()) {
        item(key = "cost-by-machine") {
            BreakdownCard("By machine", measured.by_machine.map { row ->
                row.label to formatSeparateCosts(row.totals.cost)
            })
        }
    }

    val accountsWithCredits = overview.limits.filter { it.credits != null }
    if (accountsWithCredits.isNotEmpty()) {
        item(key = "cost-account-spend") {
            SelectionContainer {
                Column(
                    Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(10.dp))
                        .background(VerdeColors.Panel)
                        .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
                        .padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text("Account spend", style = MaterialTheme.typography.titleSmall, modifier = Modifier.semantics { heading() })
                    accountsWithCredits.forEach { acct ->
                        acct.credits?.let { AccountSpendBlock(it) }
                    }
                }
            }
        }
    }
}

internal fun formatSeparateCosts(costs: List<InsightsCostAmount>): String {
    if (costs.isEmpty()) return "No cost reported"
    val reported = costs.filter { it.basis == "reported" }
    val estimated = costs.filter { it.basis == "estimated" }
    val parts = buildList {
        if (reported.isNotEmpty()) add("Reported ${reported.joinToString(", ") { formatMicros(it.micros, it.currency) }}")
        if (estimated.isNotEmpty()) add("Est. ${estimated.joinToString(", ") { formatMicros(it.micros, it.currency) }}")
    }
    return if (parts.isEmpty()) "No cost reported" else parts.joinToString(" · ")
}

internal enum class SeriesChartMode(val title: String, val tag: String) {
    Tokens("Tokens over time", "insights-series-tokens"),
    ReportedCost("Reported cost over time", "insights-series-reported-cost"),
    EstimatedCost("Estimated cost over time", "insights-series-estimated-cost"),
}

internal fun seriesPointValue(pt: InsightsUsageSeriesPoint, mode: SeriesChartMode): Double = when (mode) {
    SeriesChartMode.Tokens -> pt.tokens.toDouble()
    SeriesChartMode.ReportedCost -> pt.cost_reported_micros.coerceAtLeast(0L).toDouble()
    SeriesChartMode.EstimatedCost -> pt.cost_estimated_micros.coerceAtLeast(0L).toDouble()
}

@Composable
private fun SeriesBarsCard(series: List<InsightsUsageSeriesPoint>, mode: SeriesChartMode) {
    val relevant = series.filter { seriesPointValue(it, mode) > 0.0 }
    val providers = relevant.map { it.provider }.distinct().sorted()
    val buckets = series.groupBy { it.start_ms }.toSortedMap()
    val maxVal = buckets.values.maxOfOrNull { pts ->
        pts.sumOf { pt -> seriesPointValue(pt, mode) }
    }?.takeIf { it > 0.0 } ?: return

    val colors = listOf(VerdeColors.Accent, VerdeColors.Warning, VerdeColors.Heading1, VerdeColors.DiffAdd, VerdeColors.Subtle)
    val colorFor: (String) -> Color = { p -> colors[providers.indexOf(p).coerceAtLeast(0) % colors.size] }

    Column(
        Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(10.dp))
            .background(VerdeColors.Panel)
            .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
            .padding(14.dp)
            .testTag(mode.tag),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text(
            mode.title,
            style = MaterialTheme.typography.titleSmall,
            modifier = Modifier.semantics { heading() },
        )
        Row(
            Modifier.fillMaxWidth().height(72.dp),
            horizontalArrangement = Arrangement.spacedBy(4.dp),
            verticalAlignment = Alignment.Bottom,
        ) {
            buckets.values.forEach { pts ->
                Column(
                    Modifier.weight(1f).fillMaxHeight(),
                    verticalArrangement = Arrangement.Bottom,
                ) {
                    pts.forEach { pt ->
                        val v = seriesPointValue(pt, mode)
                        val hFrac = (v / maxVal).toFloat().coerceIn(0f, 1f)
                        if (hFrac > 0.01f) {
                            Box(
                                Modifier
                                    .fillMaxWidth()
                                    .height((72.dp * hFrac).coerceAtLeast(2.dp))
                                    .background(colorFor(pt.provider)),
                            )
                        }
                    }
                }
            }
        }
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp), modifier = Modifier.horizontalScroll(rememberScrollState())) {
            providers.forEach { p ->
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    Box(Modifier.size(8.dp).background(colorFor(p), CircleShape))
                    Text(p, style = MaterialTheme.typography.labelSmall, color = VerdeColors.Muted)
                }
            }
        }
    }
}

@Composable
private fun BreakdownCard(title: String, rows: List<Pair<String, String>>) {
    SelectionContainer {
        Column(
            Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(10.dp))
                .background(VerdeColors.Panel)
                .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
                .padding(14.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(title, style = MaterialTheme.typography.titleSmall, modifier = Modifier.semantics { heading() })
            rows.forEach { (label, value) ->
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.Top) {
                    Text(label, style = MaterialTheme.typography.bodySmall, modifier = Modifier.weight(1f).padding(end = 12.dp))
                    Text(value, style = MaterialTheme.typography.bodySmall.copy(fontFamily = VerdeMono), color = VerdeColors.Muted)
                }
            }
        }
    }
}

@Composable
private fun EmptyPanel(title: String, body: String) {
    SelectionContainer {
        Column(
            Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(10.dp))
                .background(VerdeColors.Panel)
                .border(1.dp, VerdeColors.Border, RoundedCornerShape(10.dp))
                .padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            Text(body, style = MaterialTheme.typography.bodySmall, color = VerdeColors.Muted)
        }
    }
}

@Composable
private fun MachineFilterDropdown(
    hosts: List<HostInsightsItem>,
    selectedHostId: String?,
    onSelect: (String?) -> Unit,
) {
    var expanded by remember { mutableStateOf(false) }
    val label = hosts.find { it.hostId == selectedHostId }?.label ?: "All machines"
    Box {
        FilterChip(
            selected = selectedHostId != null,
            onClick = { expanded = true },
            label = { Text(label, maxLines = 1, overflow = TextOverflow.Ellipsis) },
            trailingIcon = { Icon(Icons.Filled.ArrowDropDown, contentDescription = null) },
            modifier = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand).testTag("insights-filter-machine"),
        )
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }, containerColor = VerdeColors.PanelAlt) {
            LiveOverMenu()
            DropdownMenuItem(
                text = { Text("All machines") },
                trailingIcon = if (selectedHostId == null) ({ Icon(Icons.Filled.Check, null, Modifier.size(18.dp)) }) else null,
                onClick = { expanded = false; onSelect(null) },
            )
            hosts.forEach { host ->
                DropdownMenuItem(
                    text = { Text(host.label) },
                    trailingIcon = if (selectedHostId == host.hostId) ({ Icon(Icons.Filled.Check, null, Modifier.size(18.dp)) }) else null,
                    onClick = { expanded = false; onSelect(host.hostId) },
                )
            }
        }
    }
}

@Composable
private fun ProviderFilterDropdown(
    providers: List<String>,
    selectedProvider: String?,
    onSelect: (String?) -> Unit,
) {
    var expanded by remember { mutableStateOf(false) }
    val label = selectedProvider ?: "All providers"
    Box {
        FilterChip(
            selected = selectedProvider != null,
            onClick = { expanded = true },
            label = { Text(label, maxLines = 1, overflow = TextOverflow.Ellipsis) },
            trailingIcon = { Icon(Icons.Filled.ArrowDropDown, contentDescription = null) },
            modifier = Modifier.heightIn(min = 48.dp).pointerHoverIcon(PointerIcon.Hand).testTag("insights-filter-provider"),
        )
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }, containerColor = VerdeColors.PanelAlt) {
            LiveOverMenu()
            DropdownMenuItem(
                text = { Text("All providers") },
                trailingIcon = if (selectedProvider == null) ({ Icon(Icons.Filled.Check, null, Modifier.size(18.dp)) }) else null,
                onClick = { expanded = false; onSelect(null) },
            )
            providers.forEach { p ->
                DropdownMenuItem(
                    text = { Text(p) },
                    trailingIcon = if (selectedProvider == p) ({ Icon(Icons.Filled.Check, null, Modifier.size(18.dp)) }) else null,
                    onClick = { expanded = false; onSelect(p) },
                )
            }
        }
    }
}

@Composable
private fun severityColor(severity: String): Color = when (severity) {
    "critical" -> VerdeColors.Danger
    "warning" -> VerdeColors.Warning
    else -> VerdeColors.Accent
}
