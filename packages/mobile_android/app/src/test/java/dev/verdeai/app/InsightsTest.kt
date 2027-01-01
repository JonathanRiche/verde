package dev.verdeai.app

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import dev.verdeai.core.*
import kotlinx.serialization.encodeToString
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.time.LocalDate
import java.time.ZoneOffset

/**
 * Plain-JUnit JNI check against the real native core (`zig build jvm-lib`) for stateless
 * `vc_render_query("insights_merge")`. Kept out of Robolectric so the native library stays in
 * the system classloader alongside other `*JniTest` suites.
 */
class InsightsJniTest {
    // 2026-12-31 10:00 UTC
    private val nowMs = LocalDate.of(2026, 12, 31).atTime(10, 0).toInstant(ZoneOffset.UTC).toEpochMilli()
    private val hourMs = 3_600_000L

    @Test
    fun nativeInsightsMergeDeduplicatesAccountsFlagsNullKeysAndSeparatesCosts() {
        val sharedKey = "0123456789abcdef0123456789abcdef"
        val req = InsightsMergeRequest(
            now_ms = nowMs,
            range = "7d",
            hosts = listOf(
                InsightsMergeHost(
                    runtime_id = "rt-studio",
                    profile_id = "studio",
                    label = "Studio",
                    limits_state = "ok",
                    measured_state = "ok",
                    last_ok_ms = nowMs - 2_000L,
                    limits = listOf(
                        InsightsProviderUsage(
                            provider = "codex",
                            label = "Codex",
                            status = "ok",
                            plan = "Plus",
                            account_key = sharedKey,
                            fetched_at_ms = nowMs - 5_000L,
                            windows = listOf(
                                InsightsUsageWindow(
                                    id = "primary",
                                    label = "5-hour",
                                    used_percent = 30.0,
                                    resets_at_ms = nowMs + 150 * 60_000L,
                                    window_minutes = 300,
                                ),
                            ),
                        ),
                        InsightsProviderUsage(
                            provider = "antigravity",
                            label = "Antigravity",
                            status = "ok",
                            account_key = null,
                            fetched_at_ms = nowMs - 2_000L,
                            windows = listOf(
                                InsightsUsageWindow(
                                    id = "w1",
                                    label = "5-hour",
                                    used_percent = 80.0,
                                    resets_at_ms = nowMs + 150 * 60_000L,
                                    window_minutes = 300,
                                ),
                            ),
                        ),
                    ),
                    measured = InsightsUsageSummary(
                        runtime_id = "rt-studio",
                        generated_at_ms = nowMs,
                        since_ms = nowMs - 24 * hourMs,
                        to_ms = nowMs,
                        totals = InsightsUsageTotals(
                            turns = 5uL,
                            turns_measured = 5uL,
                            turns_with_cost = 2uL,
                            input = 1_000uL,
                            output = 500uL,
                            cost = listOf(InsightsCostAmount(basis = "estimated", currency = "USD", micros = 1_250_000L)),
                        ),
                        models = listOf(
                            InsightsModelUsageRow(
                                provider = "claude",
                                model = "opus",
                                totals = InsightsUsageTotals(
                                    turns = 5uL,
                                    turns_measured = 5uL,
                                    turns_with_cost = 2uL,
                                    input = 1_000uL,
                                    output = 500uL,
                                    cost = listOf(InsightsCostAmount(basis = "estimated", currency = "USD", micros = 1_250_000L)),
                                ),
                            ),
                        ),
                    ),
                ),
                // Duplicate runtime_id must collapse instead of double counting.
                InsightsMergeHost(
                    runtime_id = "rt-studio",
                    profile_id = "studio-dup",
                    label = "Studio (dup)",
                    limits_state = "ok",
                    measured_state = "ok",
                    last_ok_ms = nowMs - 9_000L,
                    measured = InsightsUsageSummary(
                        runtime_id = "rt-studio",
                        generated_at_ms = nowMs,
                        since_ms = nowMs - 24 * hourMs,
                        to_ms = nowMs,
                        totals = InsightsUsageTotals(turns = 5uL, input = 1_000uL, output = 500uL),
                    ),
                ),
                InsightsMergeHost(
                    runtime_id = "rt-build",
                    profile_id = "build",
                    label = "Build box",
                    limits_state = "ok",
                    measured_state = "ok",
                    last_ok_ms = nowMs - 1_000L,
                    limits = listOf(
                        InsightsProviderUsage(
                            provider = "codex",
                            label = "Codex",
                            status = "ok",
                            plan = "Plus",
                            account_key = sharedKey,
                            fetched_at_ms = nowMs - 1_000L, // fresher than Studio
                            windows = listOf(
                                InsightsUsageWindow(
                                    id = "primary",
                                    label = "5-hour",
                                    used_percent = 20.0,
                                    resets_at_ms = nowMs + 150 * 60_000L,
                                    window_minutes = 300,
                                ),
                            ),
                        ),
                        InsightsProviderUsage(
                            provider = "antigravity",
                            label = "Antigravity",
                            status = "ok",
                            account_key = null,
                            fetched_at_ms = nowMs - 1_000L,
                        ),
                    ),
                    measured = InsightsUsageSummary(
                        runtime_id = "rt-build",
                        generated_at_ms = nowMs,
                        since_ms = nowMs - 48 * hourMs,
                        to_ms = nowMs,
                        totals = InsightsUsageTotals(
                            turns = 3uL,
                            turns_measured = 3uL,
                            turns_with_cost = 3uL,
                            input = 2_000uL,
                            output = 1_000uL,
                            cost = listOf(InsightsCostAmount(basis = "reported", currency = "USD", micros = 500_000L)),
                        ),
                        models = listOf(
                            InsightsModelUsageRow(
                                provider = "claude",
                                model = "opus",
                                totals = InsightsUsageTotals(
                                    turns = 3uL,
                                    turns_measured = 3uL,
                                    turns_with_cost = 3uL,
                                    input = 2_000uL,
                                    output = 1_000uL,
                                    cost = listOf(InsightsCostAmount(basis = "reported", currency = "USD", micros = 500_000L)),
                                ),
                            ),
                        ),
                    ),
                ),
            ),
        )

        val responseJson = DefaultInsightsMergeRunner.jni(CoreJson.encodeToString(req))
        assertFalse("Raw account_key hash must not leak into merged JSON", responseJson.contains(sharedKey))
        val parsed = CoreJson.decodeFromString(InsightsMergeQuery.serializer(), responseJson)
        assertNull(parsed.error)
        val overview = parsed.data!!

        assertEquals(2, overview.hosts.size)
        assertEquals(8uL, overview.measured.totals.turns)
        assertEquals(3_000uL, overview.measured.totals.input)
        assertEquals(1_500uL, overview.measured.totals.output)

        // Separate estimated & reported cost entries
        assertEquals(2, overview.measured.totals.cost.size)
        assertEquals("estimated", overview.measured.totals.cost[0].basis)
        assertEquals(1_250_000L, overview.measured.totals.cost[0].micros)
        assertEquals("reported", overview.measured.totals.cost[1].basis)
        assertEquals(500_000L, overview.measured.totals.cost[1].micros)

        // Shared Codex merged to 1 row using fresher 20% used read (under pace), 2 machines listed
        assertEquals(3, overview.limits.size)
        val codex = overview.limits[0]
        assertEquals("codex-1", codex.account_id)
        assertFalse(codex.shared_uncertain)
        assertEquals(listOf("Studio", "Build box"), codex.machine_labels)
        assertEquals(20.0, codex.windows[0].used_percent!!, 0.01)
        assertEquals("under", codex.windows[0].pace)

        // Both Antigravity rows flagged shared_uncertain
        assertTrue(overview.limits[1].shared_uncertain)
        assertTrue(overview.limits[2].shared_uncertain)
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class InsightsTest {
    @get:Rule val compose = createComposeRule()

    private val utc = ZoneOffset.UTC
    // 2026-12-31 10:00 UTC
    private val nowMs = LocalDate.of(2026, 12, 31).atTime(10, 0).toInstant(ZoneOffset.UTC).toEpochMilli()
    private val hourMs = 3_600_000L

    // ---- Pure formatting & state derivation tests ----

    @Test
    fun formattersAndStateDerivationStayHonest() {
        assertEquals("12.8 GB", formatBytes(12_800_000_000uL))
        assertEquals("512 MB", formatBytes(512_000_000uL))
        assertEquals("1.50M", formatTokens(1_500_000uL))
        assertEquals("48.5K", formatTokens(48_500uL))
        assertEquals("$1.25", formatMicros(1_250_000L, "USD"))
        assertEquals("<$0.01", formatMicros(1_500L, "USD"))
        assertEquals("€0.50", formatMicros(500_000L, "EUR"))

        val w = InsightsUsageWindow(
            id = "primary",
            label = "5-hour",
            used_percent = 28.0,
            elapsed_percent = 50.0,
            pace = "under",
        )
        assertEquals("72% left", formatLeftLabel(w))
        assertEquals("28% used", formatUsedLabel(w))
        assertEquals("Under pace · even pace leaves 50% now", paceSentence(w))

        val due = w.copy(pace = "reset_due")
        assertEquals("Reset due · refresh", formatLeftLabel(due))

        // Agenda groups Today and Tomorrow separately
        val agenda = buildResetsAgenda(
            limits = listOf(
                InsightsMergedAccountLimit(
                    account_id = "codex-1",
                    provider = "codex",
                    label = "Codex",
                    status = "ok",
                    windows = listOf(
                        InsightsUsageWindow("w1", "5-hour", 28.0, resets_at_ms = nowMs + 3 * hourMs, window_minutes = 300),
                        InsightsUsageWindow("w2", "Weekly", 60.0, resets_at_ms = nowMs + 26 * hourMs, window_minutes = 10080),
                    ),
                ),
            ),
            nowMs = nowMs,
            zone = utc,
        )
        assertEquals(listOf("Today", "Tomorrow"), agenda.map { it.first })

        // Preserving last good view across offline transitions (same filter only)
        val summary7d = InsightsUsageSummary(
            runtime_id = "rt-studio",
            generated_at_ms = nowMs - 10_000L,
            since_ms = nowMs - 24 * hourMs,
            to_ms = nowMs - 10_000L,
            totals = InsightsUsageTotals(turns = 5uL, input = 1_000uL, output = 500uL),
        )
        val good = InsightsView(
            supported = InsightsSupported(metrics = true, limits = true, measured = true),
            can_read = true,
            metrics = sampleMetrics(),
            metrics_fetched_at_ms = nowMs - 10_000L,
            metrics_stale = false,
            measured = summary7d,
            measured_fetched_at_ms = nowMs - 10_000L,
            measured_range = "7d",
        )
        val preservedSameRange = mergePreservingLastGood(good, InsightsView(metrics = null, metrics_stale = true, measured = null, measured_range = "7d"))
        assertNotNull(preservedSameRange.metrics)
        assertTrue(preservedSameRange.metrics_stale)
        assertEquals(nowMs - 10_000L, preservedSameRange.metrics_fetched_at_ms)
        assertNotNull(preservedSameRange.measured)
        assertTrue(preservedSameRange.measured_stale)

        // Switching range 7d -> 30d must NOT resurrect 7d measured totals.
        val switchedRange = mergePreservingLastGood(good, InsightsView(measured = null, measured_range = "30d", measured_pending = true))
        assertNull(switchedRange.measured)
        assertEquals(0L, switchedRange.measured_fetched_at_ms)
        assertFalse(switchedRange.measured_stale)

        // toMergeHost omits cached 7d measured totals when merging for 30d (offline host protection).
        val offline7dItem = HostInsightsItem(
            hostId = "studio",
            label = "Studio",
            runtimeId = "rt-studio",
            view = good.copy(measured_stale = true),
            metricsState = "offline",
            limitsState = "offline",
            measuredState = "offline",
            lastOkMs = nowMs - 10_000L,
        )
        assertNotNull(toMergeHost(offline7dItem, activeRange = "7d").measured)
        assertNull(toMergeHost(offline7dItem, activeRange = "30d").measured)

        // Saturating agent count addition never overflows.
        assertEquals(Long.MAX_VALUE, saturatingAdd(Long.MAX_VALUE, 5L))
        assertEquals(Long.MAX_VALUE, activeAgentCount(InsightsAgentCounts(working = Long.MAX_VALUE, waiting = 3L)))

        // Cost chart series selector strictly separates reported vs estimated cost.
        val pt = InsightsUsageSeriesPoint(nowMs, "claude", tokens = 1000uL, cost_estimated_micros = 400_000L, cost_reported_micros = 250_000L)
        assertEquals(250_000.0, seriesPointValue(pt, SeriesChartMode.ReportedCost), 0.01)
        assertEquals(400_000.0, seriesPointValue(pt, SeriesChartMode.EstimatedCost), 0.01)
    }

    // ---- Compose UI tests ----

    @Test
    fun machinesTabShowsHealthyOfflineOldAndNoPermissionHostsAndOpensDrilldown() {
        var openedChatsFor: String? = null
        var managedDevices = false
        val state = sampleUiState(tab = InsightsTab.Machines)

        compose.setContent {
            VerdeTheme {
                InsightsScreen(
                    state = state,
                    onSelectTab = {},
                    onSelectViewMode = {},
                    onSelectRange = {},
                    onSelectMachine = {},
                    onSelectProvider = {},
                    onRefresh = {},
                    onRetryHost = {},
                    onOpenChats = { openedChatsFor = it },
                    onManageDevices = { managedDevices = true },
                    onBack = {},
                    zone = utc,
                )
            }
        }

        // Healthy host meters & agents badge
        compose.onNodeWithText("Studio").assertIsDisplayed()
        compose.onNodeWithText("24%").assertIsDisplayed()
        compose.onNodeWithText("12.8 GB / 24.0 GB").assertIsDisplayed()
        compose.onNodeWithText("51.3 GB free").assertIsDisplayed()
        compose.onNodeWithText("2 working, 1 waiting").assertIsDisplayed()

        // Honest offline, needs-update, and no-permission states
        compose.onNodeWithTag("insights-machines-list").performScrollToNode(hasText("Laptop"))
        compose.onNodeWithText("Laptop").assertIsDisplayed()
        compose.onNodeWithText("Offline · last seen 2h ago").assertIsDisplayed()
        compose.onNodeWithTag("insights-machines-list").performScrollToNode(hasText("OldBox"))
        compose.onNodeWithText("OldBox").assertIsDisplayed()
        compose.onNodeWithText("Update Verde on this machine").assertIsDisplayed()
        compose.onNodeWithTag("insights-machines-list").performScrollToNode(hasText("LockedBox"))
        compose.onNodeWithText("LockedBox").assertIsDisplayed()
        compose.onNodeWithText("This pairing can't read machine status").assertIsDisplayed()

        // Tap healthy machine to open ModalBottomSheet drilldown
        compose.onNodeWithTag("insights-machines-list").performScrollToNode(hasTestTag(insightsMachineRowTag("studio")))
        compose.onNodeWithTag(insightsMachineRowTag("studio")).performClick()
        compose.waitForIdle()
        compose.onNodeWithTag("insights-machine-sheet").assertIsDisplayed()
        compose.onNodeWithText("linux · x86_64").assertIsDisplayed()
        compose.onNodeWithText("0.4.2").assertIsDisplayed()
        compose.onNodeWithText("Open chats").performScrollTo().performSemanticsAction(SemanticsActions.OnClick)
        compose.waitForIdle()
        assertEquals("studio", openedChatsFor)
        assertFalse(managedDevices)
    }

    @Test
    fun usageTabDisplaysLimitsPaceSharedUncertainAndSeparateEstimatedReportedCosts() {
        var uiState by mutableStateOf(sampleUiState(tab = InsightsTab.Usage, viewMode = UsageViewMode.Limits))
        var selectedRange: UsageRangeOption? = null
        var refreshed = false

        compose.setContent {
            VerdeTheme {
                InsightsScreen(
                    state = uiState,
                    onSelectTab = { uiState = uiState.copy(filters = uiState.filters.copy(tab = it)) },
                    onSelectViewMode = { uiState = uiState.copy(filters = uiState.filters.copy(viewMode = it)) },
                    onSelectRange = {
                        selectedRange = it
                        uiState = uiState.copy(filters = uiState.filters.copy(range = it))
                    },
                    onSelectMachine = { uiState = uiState.copy(filters = uiState.filters.copy(machineHostId = it)) },
                    onSelectProvider = { uiState = uiState.copy(filters = uiState.filters.copy(provider = it)) },
                    onRefresh = { refreshed = true },
                    onRetryHost = {},
                    onOpenChats = {},
                    onManageDevices = {},
                    onBack = {},
                    zone = utc,
                )
            }
        }

        // Limits view: Resets agenda, % left + pace, TalkBack with both % left and % used, shared_uncertain note
        compose.onNodeWithTag("insights-usage-list").performScrollToNode(hasTestTag("insights-resets-agenda"))
        compose.onNodeWithTag("insights-resets-agenda").assertIsDisplayed()
        compose.onNodeWithText("Today").assertIsDisplayed()
        compose.onNodeWithTag("insights-usage-list").performScrollToNode(hasTestTag("insights-account-codex-1"))
        compose.onNodeWithText("Codex · Plus").assertIsDisplayed()
        compose.onNodeWithText("Studio, Build box").assertIsDisplayed()
        compose.onNodeWithText("Under pace · even pace leaves 50% now", substring = true).assertIsDisplayed()
        // TalkBack nodes on both the Resets agenda and the Limit window row carry both % left and % used
        compose.onAllNodes(
            hasContentDescription("72% left", substring = true) and hasContentDescription("28% used", substring = true),
        ).assertCountEquals(2)
        compose.onNodeWithTag("insights-usage-list").performScrollToNode(hasTestTag("insights-account-antigravity-1"))
        compose.onNodeWithText("May be the same account as another machine").assertIsDisplayed()

        // Switch to Tokens view
        compose.onNodeWithTag("insights-usage-list").performScrollToIndex(0)
        compose.onNodeWithTag(insightsViewChipTag(UsageViewMode.Tokens)).performClick()
        compose.onNodeWithTag("insights-usage-list").performScrollToNode(hasText("Total tokens"))
        compose.onNodeWithText("Total tokens").assertIsDisplayed()
        compose.onNodeWithText("38 of 41 turns reported tokens", substring = true).assertIsDisplayed()
        compose.onNodeWithText("Terminal sessions aren't included.", substring = true).assertIsDisplayed()

        // Switch range chip
        compose.onNodeWithTag("insights-usage-list").performScrollToIndex(0)
        compose.onNodeWithTag(insightsRangeChipTag(UsageRangeOption.D30)).performClick()
        assertEquals(UsageRangeOption.D30, selectedRange)

        // Switch to Cost view -> separate Reported and Estimated lines + separate cost charts + Not a bill
        compose.onNodeWithTag(insightsViewChipTag(UsageViewMode.Cost)).performClick()
        compose.onNodeWithTag("insights-usage-list").performScrollToNode(hasTestTag("insights-cost-summary"))
        compose.onNodeWithTag("insights-cost-summary").assertIsDisplayed()
        compose.onNodeWithText("Not a bill").assertIsDisplayed()
        compose.onNodeWithText("Reported").assertIsDisplayed()
        compose.onNodeWithText("$0.50").assertIsDisplayed()
        compose.onNodeWithText("Estimated").assertIsDisplayed()
        compose.onNodeWithText("$1.25").assertIsDisplayed()
        compose.onNodeWithText("36 of 41 turns have no cost").assertIsDisplayed()
        compose.onNodeWithText("Cost over time").assertDoesNotExist()
        compose.onNodeWithTag("insights-usage-list").performScrollToNode(hasTestTag(SeriesChartMode.ReportedCost.tag))
        compose.onNodeWithText("Reported cost over time").assertIsDisplayed()
        compose.onNodeWithTag("insights-usage-list").performScrollToNode(hasTestTag(SeriesChartMode.EstimatedCost.tag))
        compose.onNodeWithText("Estimated cost over time").assertIsDisplayed()

        // Explicit refresh button
        compose.onNodeWithTag(INSIGHTS_REFRESH).performClick()
        assertTrue(refreshed)
    }

    private fun sampleMetrics() = InsightsHostMetrics(
        runtime_id = "rt-studio",
        sampled_at_ms = nowMs - 1_000L,
        os = "linux",
        arch = "x86_64",
        server_version = "0.4.2",
        cpu = InsightsCpuMetrics(used_percent = 23.6, cores = 16),
        memory = InsightsMemoryMetrics(used_bytes = 12_800_000_000uL, total_bytes = 24_000_000_000uL, limited = false),
        disks = listOf(
            InsightsDiskMetrics(id = "home", label = "Home", available_bytes = 51_300_000_000uL, total_bytes = 500_000_000_000uL),
        ),
        agents = InsightsAgentCounts(working = 2, waiting = 1, queued = 0, terminal_known = true),
    )

    private fun sampleUiState(
        tab: InsightsTab = InsightsTab.Machines,
        viewMode: UsageViewMode = UsageViewMode.Limits,
    ): InsightsUiState {
        val studio = HostInsightsItem(
            hostId = "studio",
            label = "Studio",
            runtimeId = "rt-studio",
            view = InsightsView(
                supported = InsightsSupported(metrics = true, limits = true, measured = true),
                can_read = true,
                metrics = sampleMetrics(),
                metrics_fetched_at_ms = nowMs - 1_000L,
            ),
            metricsState = "ok",
            limitsState = "ok",
            measuredState = "ok",
            lastOkMs = nowMs - 1_000L,
        )
        val offline = HostInsightsItem(
            hostId = "laptop",
            label = "Laptop",
            runtimeId = "rt-laptop",
            metricsState = "offline",
            limitsState = "offline",
            measuredState = "offline",
            lastOkMs = nowMs - 2 * hourMs,
        )
        val old = HostInsightsItem(
            hostId = "old",
            label = "OldBox",
            runtimeId = "rt-old",
            metricsState = "needs_update",
            metricsMessage = "Update Verde on this machine",
            limitsState = "ok",
            measuredState = "needs_update",
        )
        val noPerm = HostInsightsItem(
            hostId = "locked",
            label = "LockedBox",
            runtimeId = "rt-locked",
            metricsState = "no_permission",
            metricsMessage = "This pairing can't read machine status",
            limitsState = "no_permission",
            measuredState = "no_permission",
        )
        val overview = InsightsUsageOverview(
            generated_at_ms = nowMs,
            range = "7d",
            hosts = listOf(
                InsightsUsageHostStatus("rt-studio", "studio", "Studio", false, "ok", null, false, false, "ok", null, false, false, nowMs),
                InsightsUsageHostStatus("rt-laptop", "laptop", "Laptop", false, "offline", null, false, true, "offline", null, false, true, nowMs - 2 * hourMs),
            ),
            limits = listOf(
                InsightsMergedAccountLimit(
                    account_id = "codex-1",
                    provider = "codex",
                    label = "Codex",
                    status = "ok",
                    plan = "Plus",
                    windows = listOf(
                        InsightsUsageWindow(
                            id = "primary",
                            label = "5-hour",
                            used_percent = 28.0,
                            resets_at_ms = nowMs + 3 * hourMs,
                            window_minutes = 300,
                            elapsed_percent = 50.0,
                            pace = "under",
                        ),
                    ),
                    credits = InsightsUsageCredits(label = "Extra spend", used = 4.20, limit = 20.0, currency = "USD"),
                    fetched_at_ms = nowMs - 1_000L,
                    stale = false,
                    shared_uncertain = false,
                    machines = listOf("rt-studio", "rt-build"),
                    machine_labels = listOf("Studio", "Build box"),
                ),
                InsightsMergedAccountLimit(
                    account_id = "antigravity-1",
                    provider = "antigravity",
                    label = "Antigravity",
                    status = "ok",
                    windows = listOf(
                        InsightsUsageWindow(
                            id = "w1",
                            label = "Daily",
                            used_percent = 55.0,
                            resets_at_ms = nowMs + 26 * hourMs,
                            window_minutes = 1440,
                            elapsed_percent = 40.0,
                            pace = "ahead",
                        ),
                    ),
                    fetched_at_ms = nowMs - 1_000L,
                    stale = false,
                    shared_uncertain = true,
                    machines = listOf("rt-studio"),
                    machine_labels = listOf("Studio"),
                ),
            ),
            measured = InsightsMeasuredOverview(
                since_ms = nowMs - 24 * hourMs,
                to_ms = nowMs,
                hosts_reporting = 1,
                hosts_total = 2,
                totals = InsightsUsageTotals(
                    turns = 41uL,
                    turns_measured = 38uL,
                    turns_partial = 1uL,
                    turns_with_cost = 5uL,
                    input = 100_000uL,
                    output = 25_000uL,
                    cache_read = 15_000uL,
                    cost = listOf(
                        InsightsCostAmount(basis = "estimated", currency = "USD", micros = 1_250_000L),
                        InsightsCostAmount(basis = "reported", currency = "USD", micros = 500_000L),
                    ),
                ),
                by_provider = listOf(
                    InsightsProviderUsageRow(
                        provider = "claude",
                        totals = InsightsUsageTotals(
                            turns = 10uL,
                            input = 60_000uL,
                            output = 15_000uL,
                            cost = listOf(InsightsCostAmount(basis = "estimated", currency = "USD", micros = 1_250_000L)),
                        ),
                    ),
                    InsightsProviderUsageRow(
                        provider = "codex",
                        totals = InsightsUsageTotals(turns = 31uL, input = 40_000uL, output = 10_000uL),
                    ),
                ),
                by_model = listOf(
                    InsightsModelUsageRow(
                        provider = "claude",
                        model = "opus",
                        totals = InsightsUsageTotals(
                            turns = 10uL,
                            input = 60_000uL,
                            output = 15_000uL,
                            cost = listOf(InsightsCostAmount(basis = "estimated", currency = "USD", micros = 1_250_000L)),
                        ),
                    ),
                ),
                by_machine = listOf(
                    InsightsMachineUsageRow(
                        runtime_id = "rt-studio",
                        label = "Studio",
                        totals = InsightsUsageTotals(
                            turns = 41uL,
                            input = 100_000uL,
                            output = 25_000uL,
                            cost = listOf(
                                InsightsCostAmount(basis = "estimated", currency = "USD", micros = 1_250_000L),
                                InsightsCostAmount(basis = "reported", currency = "USD", micros = 500_000L),
                            ),
                        ),
                    ),
                ),
                series = listOf(
                    InsightsUsageSeriesPoint(nowMs - 2 * hourMs, "claude", 75_000uL, 1_250_000L, 500_000L),
                    InsightsUsageSeriesPoint(nowMs - 2 * hourMs, "codex", 50_000uL, 0L, 0L),
                ),
            ),
        )
        return InsightsUiState(
            hosts = listOf(studio, offline, old, noPerm),
            overview = overview,
            filters = InsightsFilters(tab = tab, viewMode = viewMode, range = UsageRangeOption.D7),
            nowMs = nowMs,
        )
    }
}
