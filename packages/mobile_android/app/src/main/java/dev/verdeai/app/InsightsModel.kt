package dev.verdeai.app

import android.content.Context
import androidx.lifecycle.ViewModel
import dev.verdeai.core.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.*
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.decodeFromJsonElement
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import kotlin.math.abs
import kotlin.math.roundToInt

/** Tabs on the Machines & Usage screen. */
internal enum class InsightsTab(val label: String) {
    Machines("Machines"),
    Usage("Usage"),
}

/** Views within the Usage tab. */
internal enum class UsageViewMode(val label: String) {
    Limits("Limits"),
    Tokens("Tokens"),
    Cost("Cost"),
}

/** Measured-usage time range values matching `headless.insights_protocol.UsageRange`. */
internal enum class UsageRangeOption(val wire: String, val label: String) {
    H24("24h", "24h"),
    D7("7d", "7d"),
    D30("30d", "30d"),
    All("all", "All"),
    ;

    companion object {
        fun fromWire(value: String?): UsageRangeOption =
            entries.firstOrNull { it.wire == value } ?: D7
    }
}

/** One host's status and cached insights snapshot for display and merging. */
internal data class HostInsightsItem(
    val hostId: String,
    val label: String,
    val runtimeId: String? = null,
    val row: HostRow? = null,
    val view: InsightsView? = null,
    val metricsState: String = "connecting",
    val metricsMessage: String? = null,
    val limitsState: String = "connecting",
    val limitsMessage: String? = null,
    val measuredState: String = "connecting",
    val measuredMessage: String? = null,
    val lastOkMs: Long? = null,
)

internal data class InsightsFilters(
    val tab: InsightsTab = InsightsTab.Machines,
    val viewMode: UsageViewMode = UsageViewMode.Limits,
    val range: UsageRangeOption = UsageRangeOption.D7,
    val machineHostId: String? = null,
    val provider: String? = null,
    val model: String? = null,
)

internal data class InsightsUiState(
    val hosts: List<HostInsightsItem> = emptyList(),
    val overview: InsightsUsageOverview? = null,
    val filters: InsightsFilters = InsightsFilters(),
    val refreshing: Boolean = false,
    val mergeError: String? = null,
    val networkAvailable: Boolean = true,
    val nowMs: Long = System.currentTimeMillis(),
) {
    val availableProviders: List<String>
        get() = buildSet {
            hosts.forEach { h ->
                h.view?.limits?.forEach { if (it.provider.isNotBlank()) add(it.provider) }
                h.view?.measured?.models?.forEach { if (it.provider.isNotBlank()) add(it.provider) }
            }
            overview?.limits?.forEach { if (it.provider.isNotBlank()) add(it.provider) }
            overview?.measured?.by_provider?.forEach { if (it.provider.isNotBlank()) add(it.provider) }
        }.sorted()
}

/** Saved per-device Insights filter preferences (opaque IDs and enum keys only). */
internal object InsightsFilterPrefs {
    private const val FILE = "verde-insights-filters"

    fun load(context: Context): InsightsFilters {
        val prefs = context.getSharedPreferences(FILE, Context.MODE_PRIVATE)
        val tab = runCatching { InsightsTab.valueOf(prefs.getString("tab", null) ?: "") }.getOrDefault(InsightsTab.Machines)
        val mode = runCatching { UsageViewMode.valueOf(prefs.getString("mode", null) ?: "") }.getOrDefault(UsageViewMode.Limits)
        val range = UsageRangeOption.fromWire(prefs.getString("range", null))
        val machine = prefs.getString("machine", null)?.takeIf { it.isNotBlank() }
        val provider = prefs.getString("provider", null)?.takeIf { it.isNotBlank() }
        return InsightsFilters(tab = tab, viewMode = mode, range = range, machineHostId = machine, provider = provider)
    }

    fun save(context: Context, filters: InsightsFilters) {
        context.getSharedPreferences(FILE, Context.MODE_PRIVATE).edit()
            .putString("tab", filters.tab.name)
            .putString("mode", filters.viewMode.name)
            .putString("range", filters.range.wire)
            .putString("machine", filters.machineHostId)
            .putString("provider", filters.provider)
            .apply()
    }
}

/** Testable stateless merge runner; defaults to `vc_render_query("insights_merge")` via JNI. */
internal typealias InsightsMergeRunner = (String) -> String

internal object DefaultInsightsMergeRunner {
    val jni: InsightsMergeRunner = { requestJson ->
        JniCoreBridge.renderQuery(requestJson).decodeToString()
    }
}

/**
 * Multi-host coordinator for Machines & Usage.
 *
 * Fans out `insights_refresh` across every connected paired host session, reads each host's
 * `insights` selector, preserves last cached views for offline hosts, and merges limits and
 * measured usage through stateless `vc_render_query("insights_merge")` on `Dispatchers.Default`.
 */
internal class InsightsModel(
    private val hosts: HostsModel,
    initialFilters: InsightsFilters = InsightsFilters(),
    private val mergeRunner: InsightsMergeRunner = DefaultInsightsMergeRunner.jni,
    private val mergeDispatcher: CoroutineDispatcher = Dispatchers.Default,
    private val clockMs: () -> Long = System::currentTimeMillis,
    private val tzOffsetMinutes: () -> Int = { TimeZone.getDefault().getOffset(System.currentTimeMillis()) / 60_000 },
    private val onPersistFilters: ((InsightsFilters) -> Unit)? = null,
) : ViewModel() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val mutableState = MutableStateFlow(InsightsUiState(filters = initialFilters, nowMs = clockMs()))
    val state: StateFlow<InsightsUiState> = mutableState.asStateFlow()

    private val jobs = mutableMapOf<String, Job>()
    private val followedVersions = mutableMapOf<String, Int>()
    private val lastGoodViews = mutableMapOf<String, InsightsView>()
    private var mergeJob: Job? = null
    private var activeVisible = false

    init {
        scope.launch {
            combine(hosts.state, hosts.sessionVersions) { value, versions -> value to versions }.collect { (value, versions) ->
                if (value.loading) return@collect
                val pairedRows = value.rows.filter(::isPairedDevice)
                val ids = pairedRows.map { it.saved.id }.toSet()
                (jobs.keys - ids).forEach {
                    jobs.remove(it)?.cancel()
                    followedVersions.remove(it)
                    lastGoodViews.remove(it)
                }
                rebuildHosts(pairedRows)
                ids.forEach { id ->
                    val ver = versions[id] ?: 0
                    if (id !in jobs || followedVersions[id] != ver) {
                        jobs.remove(id)?.cancel()
                        followedVersions[id] = ver
                        jobs[id] = scope.launch { follow(id) }
                    }
                }
            }
        }
    }

    fun setNetworkAvailable(available: Boolean) {
        if (mutableState.value.networkAvailable == available) return
        mutableState.update { it.copy(networkAvailable = available, nowMs = clockMs()) }
        rebuildHosts(hosts.state.value.rows.filter(::isPairedDevice))
    }

    fun setVisible(visible: Boolean) {
        activeVisible = visible
        if (visible) {
            refresh(parts = "all", force = false)
        }
    }

    fun selectTab(tab: InsightsTab) {
        updateFilters { it.copy(tab = tab) }
    }

    fun selectViewMode(mode: UsageViewMode) {
        updateFilters { it.copy(viewMode = mode) }
    }

    fun selectRange(range: UsageRangeOption) {
        if (mutableState.value.filters.range == range) return
        updateFilters { it.copy(range = range) }
        refresh(parts = "measured", force = false)
    }

    fun selectMachine(hostId: String?) {
        updateFilters { it.copy(machineHostId = hostId) }
    }

    fun selectProvider(provider: String?) {
        updateFilters { it.copy(provider = provider, model = null) }
    }

    fun refresh(parts: String = "all", force: Boolean = true) {
        val filters = mutableState.value.filters
        val tz = tzOffsetMinutes().toLong()
        mutableState.update { it.copy(refreshing = true, nowMs = clockMs()) }
        scope.launch {
            val pairedRows = hosts.state.value.rows.filter(::isPairedDevice)
            val tasks = pairedRows.map { row ->
                async {
                    val hostView = row.view ?: return@async
                    if (hostView.phase != "ready" || hostView.auth_state != "paired") return@async
                    val core = hosts.currentCoreOrNull(row.saved.id)
                        ?: runCatching { hosts.core(row.saved.id) }.getOrNull()
                        ?: return@async
                    runCatching {
                        val intentId = UUID.randomUUID().toString()
                        core.send { n, w ->
                            EventInsightsRefresh(
                                now_ms = n,
                                wall_time_ms = w,
                                intent_id = intentId,
                                parts = parts,
                                range = filters.range.wire,
                                provider = null,
                                model = null,
                                tz_offset_min = tz,
                                refresh = force,
                            )
                        }
                    }
                }
            }
            tasks.awaitAll()
            delay(250)
            mutableState.update { it.copy(refreshing = false, nowMs = clockMs()) }
        }
    }

    fun retryHost(hostId: String) {
        hosts.retry(hostId)
    }

    private fun updateFilters(change: (InsightsFilters) -> InsightsFilters) {
        val next = change(mutableState.value.filters)
        if (next == mutableState.value.filters) return
        mutableState.update { it.copy(filters = next, nowMs = clockMs()) }
        onPersistFilters?.invoke(next)
        scheduleMerge()
    }

    private suspend fun follow(hostId: String) = coroutineScope {
        val core = try { hosts.core(hostId) } catch (e: CancellationException) { throw e } catch (_: Exception) { null } ?: return@coroutineScope
        launch {
            try {
                applyInsights(hostId, core.query("insights"))
            } catch (e: CancellationException) { throw e } catch (_: Exception) { }
            core.views.map { it["insights"] }.distinctUntilChanged().collect { elem ->
                if (elem != null) applyInsights(hostId, elem)
            }
        }
        launch {
            var wasReady = false
            core.hosts.map { it?.data?.items?.firstOrNull() }.collect { view ->
                val isReady = view != null && view.phase == "ready" && view.auth_state == "paired"
                if (isReady && !wasReady && activeVisible) {
                    wasReady = true
                    val filters = mutableState.value.filters
                    val tz = tzOffsetMinutes().toLong()
                    runCatching {
                        core.send { n, w ->
                            EventInsightsRefresh(
                                now_ms = n,
                                wall_time_ms = w,
                                intent_id = UUID.randomUUID().toString(),
                                parts = "all",
                                range = filters.range.wire,
                                tz_offset_min = tz,
                                refresh = false,
                            )
                        }
                    }
                } else if (!isReady) {
                    wasReady = false
                }
            }
        }
    }

    private fun applyInsights(hostId: String, elem: JsonElement) {
        val decoded = try { CoreJson.decodeFromJsonElement<InsightsQuery>(elem).data } catch (_: Exception) { null } ?: return
        val row = hosts.state.value.rows.find { it.saved.id == hostId }
        val auth = row?.view?.auth_state
        if (auth in HostsModel.WIPED || auth == "repair_required" || row?.view?.trust_proposal != null) {
            lastGoodViews.remove(hostId)
        } else {
            val prev = lastGoodViews[hostId]
            val merged = mergePreservingLastGood(prev, decoded)
            lastGoodViews[hostId] = merged
        }
        rebuildHosts(hosts.state.value.rows.filter(::isPairedDevice))
    }

    private fun rebuildHosts(pairedRows: List<HostRow>) {
        val netAvailable = mutableState.value.networkAvailable
        val now = clockMs()
        val items = pairedRows.map { row ->
            val id = row.saved.id
            val hostView = row.view
            val auth = hostView?.auth_state
            if (auth in HostsModel.WIPED || auth == "repair_required" || hostView?.trust_proposal != null) {
                lastGoodViews.remove(id)
            }
            val cached = lastGoodViews[id]
            buildHostInsightsItem(row, cached, netAvailable)
        }
        val currentFilters = mutableState.value.filters
        val validMachine = currentFilters.machineHostId?.takeIf { id -> items.any { it.hostId == id } }
        val adjustedFilters = if (validMachine != currentFilters.machineHostId) {
            currentFilters.copy(machineHostId = validMachine)
        } else currentFilters
        mutableState.update { it.copy(hosts = items, filters = adjustedFilters, nowMs = now) }
        scheduleMerge()
    }

    private fun scheduleMerge() {
        val snapshot = mutableState.value
        val selectedHosts = snapshot.filters.machineHostId?.let { target ->
            snapshot.hosts.filter { it.hostId == target }
        } ?: snapshot.hosts
        val request = InsightsMergeRequest(
            now_ms = snapshot.nowMs,
            range = snapshot.filters.range.wire,
            provider = snapshot.filters.provider,
            model = snapshot.filters.model,
            hosts = selectedHosts.map { toMergeHost(it, snapshot.filters.range.wire) },
        )
        mergeJob?.cancel()
        mergeJob = scope.launch {
            val outcome = withContext(mergeDispatcher) {
                runCatching {
                    val reqJson = CoreJson.encodeToString(request)
                    val resJson = mergeRunner(reqJson)
                    CoreJson.decodeFromString<InsightsMergeQuery>(resJson)
                }
            }
            outcome.fold(
                onSuccess = { query ->
                    if (query.error != null) {
                        mutableState.update { it.copy(mergeError = query.error.message) }
                    } else {
                        mutableState.update { it.copy(overview = query.data, mergeError = null) }
                    }
                },
                onFailure = {
                    mutableState.update { it.copy(mergeError = "Couldn't merge usage data.") }
                },
            )
        }
    }

    override fun onCleared() {
        mergeJob?.cancel()
        jobs.values.forEach { it.cancel() }
        scope.cancel()
    }
}

/**
 * Preserves previously fetched metrics/limits/measured values if a fresh view arrives empty
 * while offline/loading. Measured totals are only restored when the filter `(range, provider,
 * model)` matches, so switching ranges never resurrects stale totals from another window.
 */
internal fun mergePreservingLastGood(prev: InsightsView?, next: InsightsView): InsightsView {
    if (prev == null) return next
    val sameMeasuredFilter = prev.measured_range == next.measured_range &&
        prev.measured_provider == next.measured_provider &&
        prev.measured_model == next.measured_model
    return next.copy(
        metrics = next.metrics ?: prev.metrics,
        metrics_fetched_at_ms = if (next.metrics != null || next.metrics_fetched_at_ms > 0) next.metrics_fetched_at_ms else prev.metrics_fetched_at_ms,
        metrics_stale = next.metrics_stale || (next.metrics == null && prev.metrics != null),
        limits = if (next.limits.isNotEmpty() || next.limits_fetched_at_ms > 0) next.limits else prev.limits,
        limits_fetched_at_ms = if (next.limits.isNotEmpty() || next.limits_fetched_at_ms > 0) next.limits_fetched_at_ms else prev.limits_fetched_at_ms,
        limits_stale = next.limits_stale || (next.limits.isEmpty() && prev.limits.isNotEmpty()),
        measured = next.measured ?: if (sameMeasuredFilter) prev.measured else null,
        measured_fetched_at_ms = when {
            next.measured != null || next.measured_fetched_at_ms > 0 -> next.measured_fetched_at_ms
            sameMeasuredFilter -> prev.measured_fetched_at_ms
            else -> 0L
        },
        measured_stale = next.measured_stale || (sameMeasuredFilter && next.measured == null && prev.measured != null),
    )
}

internal fun buildHostInsightsItem(
    row: HostRow,
    insights: InsightsView?,
    networkAvailable: Boolean,
): HostInsightsItem {
    val hv = row.view
    val ready = hv != null && hv.phase == "ready" && hv.auth_state == "paired" && !row.fatal && networkAvailable
    val effectiveView = insights?.let { v ->
        if (!ready) v.copy(
            metrics_stale = v.metrics_stale || v.metrics != null || v.metrics_fetched_at_ms > 0,
            limits_stale = v.limits_stale || v.limits.isNotEmpty() || v.limits_fetched_at_ms > 0,
            measured_stale = v.measured_stale || v.measured != null || v.measured_fetched_at_ms > 0,
        ) else v
    }

    val (mState, mMsg) = derivePartState(
        row = row,
        networkAvailable = networkAvailable,
        supported = effectiveView?.supported?.metrics ?: (hv?.capabilities?.contains("host.metrics.v1") == true),
        canRead = effectiveView?.can_read ?: (hv?.scopes?.contains("runtime:read") == true),
        failure = effectiveView?.metrics_failure,
        hasData = effectiveView?.metrics != null,
    )
    val (lState, lMsg) = derivePartState(
        row = row,
        networkAvailable = networkAvailable,
        supported = effectiveView?.supported?.limits ?: (hv?.capabilities?.contains("providers.usage.v1") == true),
        canRead = effectiveView?.can_read ?: (hv?.scopes?.contains("runtime:read") == true),
        failure = effectiveView?.limits_failure,
        hasData = effectiveView?.limits?.isNotEmpty() == true || (effectiveView?.limits_fetched_at_ms ?: 0L) > 0L,
    )
    val (uState, uMsg) = derivePartState(
        row = row,
        networkAvailable = networkAvailable,
        supported = effectiveView?.supported?.measured ?: (hv?.capabilities?.contains("usage.summary.v1") == true),
        canRead = effectiveView?.can_read ?: (hv?.scopes?.contains("runtime:read") == true),
        failure = effectiveView?.measured_failure,
        hasData = effectiveView?.measured != null,
    )

    val lastOk = listOfNotNull(
        effectiveView?.metrics_fetched_at_ms?.takeIf { it > 0 },
        effectiveView?.limits_fetched_at_ms?.takeIf { it > 0 },
        effectiveView?.measured_fetched_at_ms?.takeIf { it > 0 },
    ).maxOrNull()

    return HostInsightsItem(
        hostId = row.saved.id,
        label = row.saved.label,
        runtimeId = hv?.runtime_id ?: effectiveView?.metrics?.runtime_id ?: effectiveView?.measured?.runtime_id,
        row = row,
        view = effectiveView,
        metricsState = mState,
        metricsMessage = mMsg,
        limitsState = lState,
        limitsMessage = lMsg,
        measuredState = uState,
        measuredMessage = uMsg,
        lastOkMs = lastOk,
    )
}

internal fun derivePartState(
    row: HostRow,
    networkAvailable: Boolean,
    supported: Boolean,
    canRead: Boolean,
    failure: LocalError?,
    hasData: Boolean,
): Pair<String, String?> {
    val hv = row.view
    return when {
        hv?.auth_state == "repair_required" -> "access_revoked" to "Access removed. Pair again"
        hv?.trust_proposal != null -> "identity_changed" to "This isn't the machine you paired. Review"
        hv?.update_required == true -> "needs_update" to "Update Verde on this machine"
        row.fatal || !networkAvailable -> "offline" to "Offline"
        hv == null || hv.auth_state == "loading" -> "connecting" to "Connecting…"
        hv.phase == "connecting" || hv.phase == "handshaking" -> "connecting" to "Connecting…"
        hv.phase != "ready" -> "offline" to "Offline"
        !canRead -> "no_permission" to "This pairing can't read machine status"
        !supported -> "needs_update" to "Update Verde on this machine"
        failure?.code == "timeout" -> "unresponsive" to "Not answering"
        failure?.code == "scope_denied" || failure?.code == "forbidden" || failure?.code == "insufficient_scope" ->
            "no_permission" to "This pairing can't read machine status"
        failure?.code == "method_not_found" || failure?.code == "unknown_method" ->
            "needs_update" to "Update Verde on this machine"
        failure != null && !hasData -> "unresponsive" to failure.message
        else -> "ok" to null
    }
}

internal fun toMergeHost(item: HostInsightsItem, activeRange: String = "7d"): InsightsMergeHost {
    val v = item.view
    val rangeMatches = v != null && v.measured_range == activeRange
    return InsightsMergeHost(
        runtime_id = item.runtimeId,
        profile_id = item.hostId,
        label = item.label,
        local = false,
        limits_state = item.limitsState,
        limits_message = item.limitsMessage,
        limits_pending = v?.limits_pending == true,
        limits_stale = v?.limits_stale == true,
        limits_fetched_at_ms = v?.limits_fetched_at_ms ?: 0L,
        limits = v?.limits.orEmpty(),
        measured_state = item.measuredState,
        measured_message = item.measuredMessage,
        measured_pending = v?.measured_pending == true,
        measured_stale = rangeMatches && v.measured_stale,
        measured = if (rangeMatches) v.measured else null,
        last_ok_ms = item.lastOkMs,
    )
}

// ---- Formatting & presentation helpers ----

internal fun hostStateHeadline(state: String, message: String?, lastOkMs: Long?, nowMs: Long): String = when (state) {
    "ok" -> "Connected"
    "connecting" -> "Connecting…"
    "offline" -> if (lastOkMs != null && lastOkMs > 0) "Offline · last seen ${formatRelativeAge(lastOkMs, nowMs)}" else "Offline"
    "unresponsive" -> if (lastOkMs != null && lastOkMs > 0) "Not answering · values from ${formatClockTime(lastOkMs)}" else (message ?: "Not answering")
    "access_revoked" -> "Access removed. Pair again"
    "identity_changed" -> "This isn't the machine you paired. Review"
    "no_permission" -> "This pairing can't read machine status"
    "needs_update" -> "Update Verde on this machine"
    "needs_app" -> "Connects from the desktop app"
    else -> message ?: state
}

internal fun formatBytes(bytes: ULong): String {
    val d = bytes.toDouble()
    return when {
        d >= 1_000_000_000_000.0 -> String.format(Locale.US, "%.1f TB", d / 1_000_000_000_000.0)
        d >= 1_000_000_000.0 -> String.format(Locale.US, "%.1f GB", d / 1_000_000_000.0)
        d >= 1_000_000.0 -> String.format(Locale.US, "%.0f MB", d / 1_000_000.0)
        d >= 1_000.0 -> String.format(Locale.US, "%.0f KB", d / 1_000.0)
        else -> "$bytes B"
    }
}

internal fun formatTokens(tokens: ULong): String {
    val d = tokens.toDouble()
    return when {
        d >= 1_000_000_000.0 -> String.format(Locale.US, "%.2fB", d / 1_000_000_000.0)
        d >= 1_000_000.0 -> String.format(Locale.US, "%.2fM", d / 1_000_000.0)
        d >= 1_000.0 -> String.format(Locale.US, "%.1fK", d / 1_000.0)
        else -> tokens.toString()
    }
}

internal fun totalTokens(totals: InsightsUsageTotals): ULong =
    totals.input + totals.output + totals.cache_read + totals.cache_write

/** Formats micro-units of currency (`1_000_000` = 1.00) without floating-point drift. */
internal fun formatMicros(micros: Long, currency: String = "USD"): String {
    val neg = micros < 0
    val absMicros = if (micros == Long.MIN_VALUE) Long.MAX_VALUE else abs(micros)
    // Round to cents (10_000 micros = 1 cent) unless under 1 cent and non-zero.
    val prefix = when (currency.uppercase(Locale.US)) {
        "USD" -> "$"
        "EUR" -> "€"
        "GBP" -> "£"
        else -> "${currency.uppercase(Locale.US)} "
    }
    val sign = if (neg) "-" else ""
    if (absMicros in 1L..9_999L) {
        return "$sign<${prefix}0.01"
    }
    val cents = (absMicros + 5_000L) / 10_000L
    val whole = cents / 100L
    val frac = cents % 100L
    return String.format(Locale.US, "%s%s%d.%02d", sign, prefix, whole, frac)
}

internal fun remainingPercent(usedPercent: Double?): Double? {
    val u = usedPercent ?: return null
    if (!u.isFinite()) return null
    return (100.0 - u.coerceIn(0.0, 100.0)).let { kotlin.math.round(it * 10.0) / 10.0 }
}

internal fun formatPercentInt(pct: Double): String = "${pct.roundToInt()}%"

internal fun formatLeftLabel(window: InsightsUsageWindow): String {
    if (window.pace == "reset_due") return "Reset due · refresh"
    val left = remainingPercent(window.used_percent) ?: return "Unavailable"
    return "${left.roundToInt()}% left"
}

internal fun formatUsedLabel(window: InsightsUsageWindow): String? {
    val u = window.used_percent ?: return null
    if (!u.isFinite()) return null
    return "${u.coerceIn(0.0, 100.0).roundToInt()}% used"
}

internal fun effectiveWindowSeverity(window: InsightsUsageWindow): String {
    window.severity?.takeIf { it.isNotBlank() }?.let { return it }
    val left = remainingPercent(window.used_percent) ?: return "normal"
    return when {
        left <= 10.0 -> "critical"
        left <= 25.0 -> "warning"
        else -> "normal"
    }
}

internal fun paceSentence(window: InsightsUsageWindow): String? {
    val pace = window.pace ?: return null
    val evenLeft = window.elapsed_percent?.let { (100.0 - it.coerceIn(0.0, 100.0)).roundToInt() }
    return when (pace) {
        "on_pace" -> "On pace"
        "ahead" -> if (evenLeft != null) "Ahead of pace · even pace leaves $evenLeft% now" else "Ahead of pace"
        "under" -> if (evenLeft != null) "Under pace · even pace leaves $evenLeft% now" else "Under pace"
        "just_started" -> "Window just started"
        "reset_due" -> "Reset due · refresh"
        else -> null
    }
}

internal fun formatRelativeAge(timestampMs: Long, nowMs: Long): String {
    val diffMs = (nowMs - timestampMs).coerceAtLeast(0L)
    val mins = diffMs / 60_000L
    val hours = mins / 60L
    val days = hours / 24L
    return when {
        mins < 1 -> "just now"
        mins < 60 -> "${mins}m ago"
        hours < 24 -> "${hours}h ago"
        else -> "${days}d ago"
    }
}

internal fun formatCountdown(resetsAtMs: Long, nowMs: Long): String {
    val remMs = resetsAtMs - nowMs
    if (remMs <= 0L) return "now"
    val mins = (remMs + 59_999L) / 60_000L
    val hours = mins / 60L
    val days = hours / 24L
    return when {
        days >= 1 -> "${days}d ${hours % 24}h"
        hours >= 1 -> if (mins % 60 == 0L) "${hours}h" else "${hours}h ${mins % 60}m"
        else -> "${mins}m"
    }
}

internal fun formatClockTime(epochMs: Long, zone: ZoneId = ZoneId.systemDefault()): String =
    Instant.ofEpochMilli(epochMs).atZone(zone).format(DateTimeFormatter.ofPattern("HH:mm", Locale.US))

internal fun formatSinceDate(sinceMs: Long, nowMs: Long, zone: ZoneId = ZoneId.systemDefault()): String {
    if (sinceMs <= 0L) return "today"
    val sinceDate = Instant.ofEpochMilli(sinceMs).atZone(zone).toLocalDate()
    val today = Instant.ofEpochMilli(nowMs).atZone(zone).toLocalDate()
    if (sinceDate == today) return "today"
    return sinceDate.format(DateTimeFormatter.ofPattern("d MMM", Locale.US))
}

internal fun formatResetTime(resetsAtMs: Long, nowMs: Long, zone: ZoneId = ZoneId.systemDefault()): String {
    val target = Instant.ofEpochMilli(resetsAtMs).atZone(zone)
    val today = Instant.ofEpochMilli(nowMs).atZone(zone).toLocalDate()
    val date = target.toLocalDate()
    val hm = target.format(DateTimeFormatter.ofPattern("HH:mm", Locale.US))
    return when {
        date == today -> hm
        date == today.plusDays(1) -> "Tomorrow $hm"
        !date.isAfter(today.plusDays(6)) -> target.format(DateTimeFormatter.ofPattern("EEE HH:mm", Locale.US))
        else -> target.format(DateTimeFormatter.ofPattern("d MMM HH:mm", Locale.US))
    }
}

/** One entry in the time-ordered Resets agenda. */
internal data class ResetAgendaItem(
    val key: String,
    val group: String,
    val resetsAtMs: Long,
    val timeLabel: String,
    val countdownLabel: String,
    val provider: String,
    val providerLabel: String,
    val windowLabel: String,
    val leftLabel: String,
    val usedLabel: String?,
    val severity: String,
)

/** Groups upcoming window resets into Today / Tomorrow / This week / Later. */
internal fun buildResetsAgenda(
    limits: List<InsightsMergedAccountLimit>,
    nowMs: Long,
    zone: ZoneId = ZoneId.systemDefault(),
): List<Pair<String, List<ResetAgendaItem>>> {
    val today: LocalDate = Instant.ofEpochMilli(nowMs).atZone(zone).toLocalDate()
    val tomorrow = today.plusDays(1)
    val weekEnd = today.plusDays(6)

    val items = limits.flatMap { acct ->
        acct.windows.mapNotNull { w ->
            val reset = w.resets_at_ms ?: return@mapNotNull null
            if (reset <= nowMs) return@mapNotNull null
            val d = Instant.ofEpochMilli(reset).atZone(zone).toLocalDate()
            val group = when {
                !d.isAfter(today) -> "Today"
                d == tomorrow -> "Tomorrow"
                !d.isAfter(weekEnd) -> "This week"
                else -> "Later"
            }
            ResetAgendaItem(
                key = "${acct.account_id}:${w.id}:$reset",
                group = group,
                resetsAtMs = reset,
                timeLabel = formatResetTime(reset, nowMs, zone),
                countdownLabel = formatCountdown(reset, nowMs),
                provider = acct.provider,
                providerLabel = acct.label,
                windowLabel = w.label,
                leftLabel = formatLeftLabel(w),
                usedLabel = formatUsedLabel(w),
                severity = effectiveWindowSeverity(w),
            )
        }
    }.sortedBy { it.resetsAtMs }

    val order = listOf("Today", "Tomorrow", "This week", "Later")
    return order.mapNotNull { g ->
        val matching = items.filter { it.group == g }
        if (matching.isEmpty()) null else g to matching
    }
}

internal fun saturatingAdd(a: Long, b: Long): Long {
    if (b > 0 && a > Long.MAX_VALUE - b) return Long.MAX_VALUE
    if (b < 0 && a < Long.MIN_VALUE - b) return Long.MIN_VALUE
    return a + b
}

internal fun activeAgentCount(agents: InsightsAgentCounts): Long =
    saturatingAdd(agents.working.coerceAtLeast(0L), agents.waiting.coerceAtLeast(0L))

internal fun agentSummaryText(agents: InsightsAgentCounts): String {
    val working = agents.working.coerceAtLeast(0L)
    val waiting = agents.waiting.coerceAtLeast(0L)
    val queued = agents.queued.coerceAtLeast(0L)
    val prefix = if (!agents.terminal_known && activeAgentCount(agents) > 0L) "At least " else ""
    val parts = buildList {
        if (working > 0L) add("$working working")
        if (waiting > 0L) add("$waiting waiting")
        if (queued > 0L) add("$queued queued")
    }
    if (parts.isEmpty()) return "No active agents"
    return prefix + parts.joinToString(", ")
}
