import Foundation
import Observation

/*
 * Multi-host Machines & Usage model for iOS (Track G).
 *
 * Reads each paired host's own `insights` selector, fans out `insights_refresh` across ready
 * paired host sessions, preserves cached per-host views when offline (marking them stale with
 * age), wipes cached views on credential revocation / repair / trust proposal, and delegates
 * multi-host deduplication and pace calculation to stateless `vc_render_query("insights_merge")`
 * off the main actor. Never calls `machines.overview` or `usage.overview` from the phone.
 */

// MARK: - Tabs, view modes, ranges, filters

/// Top-level sections on the Machines & Usage screen.
enum InsightsTab: String, CaseIterable, Hashable, Identifiable {
    case machines = "Machines"
    case usage = "Usage"

    var id: String { rawValue }
    var label: String { rawValue }
}

/// Views within the Usage tab.
enum UsageViewMode: String, CaseIterable, Hashable, Identifiable {
    case limits = "Limits"
    case tokens = "Tokens"
    case cost = "Cost"

    var id: String { rawValue }
    var label: String { rawValue }
}

/// Measured-usage time range values matching `headless.insights_protocol.UsageRange`.
enum UsageRangeOption: String, CaseIterable, Hashable, Identifiable {
    case h24 = "24h"
    case d7 = "7d"
    case d30 = "30d"
    case all = "all"

    var id: String { rawValue }
    var wire: String { rawValue }
    var label: String { self == .all ? "All" : rawValue }

    static func fromWire(_ value: String?) -> UsageRangeOption {
        guard let value else { return .d7 }
        return UsageRangeOption(rawValue: value) ?? .d7
    }
}

/// Per-device UI filter preferences (opaque host IDs and enum keys only; zero credentials or content).
struct InsightsFilters: Equatable {
    var tab: InsightsTab = .machines
    var viewMode: UsageViewMode = .limits
    var range: UsageRangeOption = .d7
    var machineHostId: String? = nil
    var provider: String? = nil
    var model: String? = nil
}

/// Persists non-sensitive Machines & Usage filter preferences in `UserDefaults`.
enum InsightsFilterPrefs {
    private static let tabKey = "insights.filters.tab"
    private static let modeKey = "insights.filters.mode"
    private static let rangeKey = "insights.filters.range"
    private static let machineKey = "insights.filters.machine"
    private static let providerKey = "insights.filters.provider"

    static func load(defaults: UserDefaults = .standard) -> InsightsFilters {
        let tab = defaults.string(forKey: tabKey).flatMap(InsightsTab.init(rawValue:)) ?? .machines
        let mode = defaults.string(forKey: modeKey).flatMap(UsageViewMode.init(rawValue:)) ?? .limits
        let range = UsageRangeOption.fromWire(defaults.string(forKey: rangeKey))
        let machineRaw = defaults.string(forKey: machineKey)
        let machine = (machineRaw?.isEmpty == false) ? machineRaw : nil
        let providerRaw = defaults.string(forKey: providerKey)
        let provider = (providerRaw?.isEmpty == false) ? providerRaw : nil
        return InsightsFilters(
            tab: tab,
            viewMode: mode,
            range: range,
            machineHostId: machine,
            provider: provider,
            model: nil
        )
    }

    static func save(_ filters: InsightsFilters, defaults: UserDefaults = .standard) {
        defaults.set(filters.tab.rawValue, forKey: tabKey)
        defaults.set(filters.viewMode.rawValue, forKey: modeKey)
        defaults.set(filters.range.wire, forKey: rangeKey)
        if let machine = filters.machineHostId, !machine.isEmpty {
            defaults.set(machine, forKey: machineKey)
        } else {
            defaults.removeObject(forKey: machineKey)
        }
        if let provider = filters.provider, !provider.isEmpty {
            defaults.set(provider, forKey: providerKey)
        } else {
            defaults.removeObject(forKey: providerKey)
        }
    }
}

/// One paired host's derived status and cached per-host `InsightsView` for display and merging.
struct HostInsightsItem: Identifiable {
    var id: String { hostId }
    let hostId: String
    let label: String
    let runtimeId: String?
    let row: HostRow?
    let view: InsightsView?
    let metricsState: String
    let metricsMessage: String?
    let limitsState: String
    let limitsMessage: String?
    let measuredState: String
    let measuredMessage: String?
    let lastOkMs: Int64?
}

/// Injectable stateless merge runner; defaults to `vc_render_query("insights_merge")`.
typealias InsightsMergeRunner = @Sendable (Data) throws -> Data

enum DefaultInsightsMergeRunner {
    static let native: InsightsMergeRunner = { requestData in
        guard let selector = String(data: requestData, encoding: .utf8) else {
            throw CoreBridgeError.invalidOutput
        }
        return try NativeHostCore.renderQuery(selector)
    }
}

// MARK: - Model

/// Coordinates Machines & Usage across all paired hosts on this device.
@MainActor @Observable
final class InsightsModel {
    private(set) var hosts: [HostInsightsItem] = []
    private(set) var overview: InsightsUsageOverview?
    private(set) var filters: InsightsFilters
    private(set) var refreshing = false
    private(set) var mergeError: String?
    private(set) var networkAvailable = true
    private(set) var nowMs: Int64

    var availableProviders: [String] {
        var set = Set<String>()
        for host in hosts {
            if let limits = host.view?.limits {
                for item in limits where !item.provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    set.insert(item.provider)
                }
            }
            if let models = host.view?.measured?.models {
                for item in models where !item.provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    set.insert(item.provider)
                }
            }
        }
        if let limits = overview?.limits {
            for item in limits where !item.provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                set.insert(item.provider)
            }
        }
        if let byProvider = overview?.measured.by_provider {
            for item in byProvider where !item.provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                set.insert(item.provider)
            }
        }
        return set.sorted()
    }

    @ObservationIgnored private let hostsModel: HostsModel
    @ObservationIgnored private let mergeRunner: InsightsMergeRunner
    @ObservationIgnored private let clockMs: () -> Int64
    @ObservationIgnored private let tzOffsetMinutes: () -> Int32
    @ObservationIgnored private let persistFilters: (InsightsFilters) -> Void

    @ObservationIgnored private var lastGoodViews: [String: InsightsView] = [:]
    @ObservationIgnored private var lastSnapshotBytes: [String: Data] = [:]
    @ObservationIgnored private var wasReadyHosts: Set<String> = []
    @ObservationIgnored private var mergeTask: Task<Void, Never>?
    @ObservationIgnored private var mergeGeneration: UInt64 = 0
    @ObservationIgnored private var activeVisible = false
    @ObservationIgnored private var observing = false
    @ObservationIgnored private var stopped = false

    init(
        hosts: HostsModel,
        initialFilters: InsightsFilters? = nil,
        defaults: UserDefaults = .standard,
        mergeRunner: @escaping InsightsMergeRunner = DefaultInsightsMergeRunner.native,
        clockMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        tzOffsetMinutes: @escaping () -> Int32 = { Int32(TimeZone.current.secondsFromGMT() / 60) },
        onPersistFilters: ((InsightsFilters) -> Void)? = nil
    ) {
        self.hostsModel = hosts
        self.filters = initialFilters ?? InsightsFilterPrefs.load(defaults: defaults)
        self.mergeRunner = mergeRunner
        self.clockMs = clockMs
        self.tzOffsetMinutes = tzOffsetMinutes
        self.persistFilters = onPersistFilters ?? { InsightsFilterPrefs.save($0, defaults: defaults) }
        self.nowMs = clockMs()
        syncFromHosts()
        startObserving()
    }

    func setVisible(_ visible: Bool) {
        activeVisible = visible
        if visible {
            syncFromHosts()
            Task { await refresh(parts: "all", force: false) }
        }
    }

    func setNetworkAvailable(_ available: Bool) {
        guard networkAvailable != available else { return }
        networkAvailable = available
        nowMs = clockMs()
        rebuildHosts(hostsModel.rows.filter(isInsightsPairedHost))
    }

    func selectTab(_ tab: InsightsTab) {
        updateFilters { $0.tab = tab }
    }

    func selectViewMode(_ mode: UsageViewMode) {
        updateFilters { $0.viewMode = mode }
    }

    func selectRange(_ range: UsageRangeOption) {
        guard filters.range != range else { return }
        // Never carry old-range measured totals across a range switch (e.g. offline host 7d into 30d).
        for (id, cached) in lastGoodViews where cached.measured_range != range.wire {
            var cleared = cached
            cleared.measured = nil
            cleared.measured_fetched_at_ms = 0
            cleared.measured_stale = false
            cleared.measured_range = range.wire
            lastGoodViews[id] = cleared
        }
        var next = filters
        next.range = range
        filters = next
        nowMs = clockMs()
        persistFilters(next)
        rebuildHosts(hostsModel.rows.filter(isInsightsPairedHost))
        Task { await refresh(parts: "measured", force: false) }
    }

    func selectMachine(_ hostId: String?) {
        updateFilters { $0.machineHostId = hostId }
    }

    func selectProvider(_ provider: String?) {
        updateFilters {
            $0.provider = provider
            $0.model = nil
        }
    }

    /// Fans out `insights_refresh` across ready paired hosts. Never calls fleet RPCs.
    func refresh(parts: String = "all", force: Bool = true) async {
        guard !stopped else { return }
        let rangeWire = filters.range.wire
        let tz = tzOffsetMinutes()
        refreshing = true
        nowMs = clockMs()

        let pairedRows = hostsModel.rows.filter(isInsightsPairedHost)
        await withTaskGroup(of: Void.self) { group in
            for row in pairedRows {
                guard let hostView = row.view,
                      hostView.phase == "ready",
                      hostView.auth_state == "paired",
                      hostView.trust_proposal == nil,
                      let session = hostsModel.session(row.saved.id) else { continue }
                let hostID = row.saved.id
                group.addTask { @MainActor [weak self] in
                    await session.start()
                    guard let self, !self.stopped, let core = session.host else { return }
                    if session.store.snapshots["insights"] == nil,
                       let seeded = try? await core.query("insights") {
                        self.applyInsightsData(hostID: hostID, data: seeded)
                    }
                    let event = Event.insights_refresh(EventInsightsRefresh(
                        now_ms: 0,
                        wall_time_ms: 0,
                        intent_id: UUID().uuidString,
                        parts: parts,
                        range: rangeWire,
                        provider: nil,
                        model: nil,
                        tz_offset_min: tz,
                        refresh: force
                    ))
                    try? await core.send(event)
                }
            }
        }

        if !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
        }
        refreshing = false
        nowMs = clockMs()
        syncFromHosts()
    }

    func retryHost(_ hostId: String) {
        hostsModel.retry(hostId)
    }

    func stop() {
        stopped = true
        observing = false
        mergeTask?.cancel()
        mergeTask = nil
    }

    /// Re-reads all paired host rows and their `insights` selectors from `HostsModel`.
    func syncFromHosts() {
        guard !stopped else { return }
        if hostsModel.loading { return }
        networkAvailable = hostsModel.networkState?.available ?? true
        let pairedRows = hostsModel.rows.filter(isInsightsPairedHost)
        let activeIDs = Set(pairedRows.map(\.saved.id))

        for gone in Set(lastGoodViews.keys).subtracting(activeIDs) {
            lastGoodViews.removeValue(forKey: gone)
            lastSnapshotBytes.removeValue(forKey: gone)
            wasReadyHosts.remove(gone)
        }

        var newlyReady: [String] = []
        for row in pairedRows {
            let id = row.saved.id
            let hv = row.view
            let auth = hv?.auth_state
            if shouldWipeInsightsCache(authState: auth, trustProposal: hv?.trust_proposal) {
                lastGoodViews.removeValue(forKey: id)
                lastSnapshotBytes.removeValue(forKey: id)
                wasReadyHosts.remove(id)
                continue
            }

            if let data = hostsModel.session(id)?.store.snapshots["insights"],
               data != lastSnapshotBytes[id] {
                lastSnapshotBytes[id] = data
                if let decoded = (try? JSONDecoder().decode(InsightsQuery.self, from: data))?.data {
                    lastGoodViews[id] = mergePreservingLastGood(prev: lastGoodViews[id], next: decoded)
                }
            }

            let isReady = hv?.phase == "ready" && auth == "paired" && hv?.trust_proposal == nil
            if isReady {
                if !wasReadyHosts.contains(id) {
                    wasReadyHosts.insert(id)
                    if activeVisible { newlyReady.append(id) }
                }
            } else {
                wasReadyHosts.remove(id)
            }
        }

        rebuildHosts(pairedRows)

        if !newlyReady.isEmpty {
            let rangeWire = filters.range.wire
            let tz = tzOffsetMinutes()
            for id in newlyReady {
                guard let session = hostsModel.session(id) else { continue }
                Task { @MainActor [weak self] in
                    await session.start()
                    guard let self, !self.stopped, let core = session.host else { return }
                    let event = Event.insights_refresh(EventInsightsRefresh(
                        now_ms: 0,
                        wall_time_ms: 0,
                        intent_id: UUID().uuidString,
                        parts: "all",
                        range: rangeWire,
                        provider: nil,
                        model: nil,
                        tz_offset_min: tz,
                        refresh: false
                    ))
                    try? await core.send(event)
                }
            }
        }
    }

    private func startObserving() {
        guard !observing, !stopped else { return }
        observing = true
        observeNextChange()
    }

    private func observeNextChange() {
        guard observing, !stopped else { return }
        withObservationTracking {
            _ = hostsModel.loading
            _ = hostsModel.networkState?.available
            for row in hostsModel.rows {
                _ = row.saved.label
                _ = row.view?.phase
                _ = row.view?.auth_state
                _ = row.view?.trust_proposal?.id
                _ = row.view?.update_required
                _ = row.view?.capabilities
                _ = row.view?.scopes
                _ = row.view?.runtime_id
                _ = row.fatal
                _ = hostsModel.session(row.saved.id)?.store.snapshots["insights"]
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.observing, !self.stopped else { return }
                self.syncFromHosts()
                self.observeNextChange()
            }
        }
    }

    private func applyInsightsData(hostID: String, data: Data) {
        guard !stopped else { return }
        let row = hostsModel.row(hostID)
        if shouldWipeInsightsCache(authState: row?.view?.auth_state, trustProposal: row?.view?.trust_proposal) {
            lastGoodViews.removeValue(forKey: hostID)
            lastSnapshotBytes.removeValue(forKey: hostID)
        } else if let decoded = (try? JSONDecoder().decode(InsightsQuery.self, from: data))?.data {
            lastSnapshotBytes[hostID] = data
            lastGoodViews[hostID] = mergePreservingLastGood(prev: lastGoodViews[hostID], next: decoded)
        }
        rebuildHosts(hostsModel.rows.filter(isInsightsPairedHost))
    }

    private func updateFilters(_ mutate: (inout InsightsFilters) -> Void) {
        var next = filters
        mutate(&next)
        guard next != filters else { return }
        filters = next
        nowMs = clockMs()
        persistFilters(next)
        scheduleMerge()
    }

    private func rebuildHosts(_ pairedRows: [HostRow]) {
        let now = clockMs()
        let net = networkAvailable
        let activeRange = filters.range.wire
        let items = pairedRows.map { row -> HostInsightsItem in
            let id = row.saved.id
            if shouldWipeInsightsCache(authState: row.view?.auth_state, trustProposal: row.view?.trust_proposal) {
                lastGoodViews.removeValue(forKey: id)
                lastSnapshotBytes.removeValue(forKey: id)
            }
            return buildHostInsightsItem(
                row: row,
                insights: lastGoodViews[id],
                networkAvailable: net,
                targetRange: activeRange
            )
        }

        if let selected = filters.machineHostId, !items.contains(where: { $0.hostId == selected }) {
            var adjusted = filters
            adjusted.machineHostId = nil
            filters = adjusted
        }
        hosts = items
        nowMs = now
        scheduleMerge()
    }

    private func scheduleMerge() {
        let selectedHosts: [HostInsightsItem]
        if let target = filters.machineHostId {
            selectedHosts = hosts.filter { $0.hostId == target }
        } else {
            selectedHosts = hosts
        }
        let rangeWire = filters.range.wire
        let request = InsightsMergeRequest(
            utility: "insights_merge",
            now_ms: nowMs,
            range: rangeWire,
            provider: filters.provider,
            model: filters.model,
            restricted: false,
            hosts: selectedHosts.map { toMergeHost($0, targetRange: rangeWire) }
        )
        guard let requestData = try? JSONEncoder().encode(request) else {
            mergeError = "Couldn't prepare usage data."
            return
        }

        mergeGeneration &+= 1
        let generation = mergeGeneration
        let runner = mergeRunner
        mergeTask?.cancel()
        mergeTask = Task.detached(priority: .userInitiated) {
            let outcome: Result<InsightsMergeQuery, Error> = Result {
                let responseData = try runner(requestData)
                return try JSONDecoder().decode(InsightsMergeQuery.self, from: responseData)
            }
            await MainActor.run { [weak self] in
                guard let self, !self.stopped, !Task.isCancelled, self.mergeGeneration == generation else { return }
                switch outcome {
                case .success(let query):
                    if let err = query.error {
                        self.mergeError = err.message
                    } else {
                        self.overview = query.data
                        self.mergeError = nil
                    }
                case .failure:
                    self.mergeError = "Couldn't merge usage data."
                }
            }
        }
    }
}

// MARK: - Host state classification & merge inputs

func isInsightsPairedHost(_ row: HostRow) -> Bool {
    guard let auth = row.view?.auth_state else { return true }
    return !HostsModel.wiped.contains(auth)
}

func shouldWipeInsightsCache(authState: String?, trustProposal: TrustProposal?) -> Bool {
    if trustProposal != nil { return true }
    guard let authState else { return false }
    return HostsModel.wiped.contains(authState) || authState == "repair_required"
}

/// Preserves previously fetched metrics/limits/measured values if a fresh view arrives empty while offline/loading.
func mergePreservingLastGood(prev: InsightsView?, next: InsightsView) -> InsightsView {
    guard let prev else { return next }
    var merged = next
    if merged.metrics == nil {
        merged.metrics = prev.metrics
    }
    if next.metrics == nil && next.metrics_fetched_at_ms <= 0 {
        merged.metrics_fetched_at_ms = prev.metrics_fetched_at_ms
    }
    merged.metrics_stale = next.metrics_stale || (next.metrics == nil && prev.metrics != nil)

    if merged.limits.isEmpty && next.limits_fetched_at_ms <= 0 {
        merged.limits = prev.limits
        merged.limits_fetched_at_ms = prev.limits_fetched_at_ms
    }
    merged.limits_stale = next.limits_stale || (next.limits.isEmpty && !prev.limits.isEmpty)

    // Only preserve cached measured data when the range matches; never carry e.g. 7d totals into 30d.
    if prev.measured_range == next.measured_range {
        if merged.measured == nil {
            merged.measured = prev.measured
        }
        if next.measured == nil && next.measured_fetched_at_ms <= 0 {
            merged.measured_fetched_at_ms = prev.measured_fetched_at_ms
        }
        merged.measured_stale = next.measured_stale || (next.measured == nil && prev.measured != nil)
    }
    return merged
}

func buildHostInsightsItem(
    row: HostRow,
    insights: InsightsView?,
    networkAvailable: Bool,
    targetRange: String? = nil
) -> HostInsightsItem {
    let hv = row.view
    let ready = hv != nil && hv?.phase == "ready" && hv?.auth_state == "paired" && !row.fatal && networkAvailable
    var effectiveView = insights
    if var v = effectiveView {
        if let targetRange, v.measured_range != targetRange {
            v.measured = nil
            v.measured_fetched_at_ms = 0
            v.measured_stale = false
        }
        if !ready {
            v.metrics_stale = v.metrics_stale || v.metrics != nil || v.metrics_fetched_at_ms > 0
            v.limits_stale = v.limits_stale || !v.limits.isEmpty || v.limits_fetched_at_ms > 0
            v.measured_stale = v.measured_stale || v.measured != nil || v.measured_fetched_at_ms > 0
        }
        effectiveView = v
    }

    let canReadFallback = hv?.scopes.contains("runtime:read") ?? false
    let canRead = effectiveView?.can_read ?? canReadFallback

    let metricsResult = deriveInsightsPartState(
        row: row,
        networkAvailable: networkAvailable,
        supported: effectiveView?.supported.metrics ?? (hv?.capabilities.contains("host.metrics.v1") ?? false),
        canRead: canRead,
        failure: effectiveView?.metrics_failure,
        hasData: effectiveView?.metrics != nil
    )
    let limitsResult = deriveInsightsPartState(
        row: row,
        networkAvailable: networkAvailable,
        supported: effectiveView?.supported.limits ?? (hv?.capabilities.contains("providers.usage.v1") ?? false),
        canRead: canRead,
        failure: effectiveView?.limits_failure,
        hasData: !(effectiveView?.limits.isEmpty ?? true) || (effectiveView?.limits_fetched_at_ms ?? 0) > 0
    )
    let measuredResult = deriveInsightsPartState(
        row: row,
        networkAvailable: networkAvailable,
        supported: effectiveView?.supported.measured ?? (hv?.capabilities.contains("usage.summary.v1") ?? false),
        canRead: canRead,
        failure: effectiveView?.measured_failure,
        hasData: effectiveView?.measured != nil
    )

    let lastOkCandidates: [Int64] = [
        effectiveView?.metrics_fetched_at_ms ?? 0,
        effectiveView?.limits_fetched_at_ms ?? 0,
        effectiveView?.measured_fetched_at_ms ?? 0,
    ].filter { $0 > 0 }
    let lastOk = lastOkCandidates.max()

    return HostInsightsItem(
        hostId: row.saved.id,
        label: row.saved.label,
        runtimeId: hv?.runtime_id ?? effectiveView?.metrics?.runtime_id ?? effectiveView?.measured?.runtime_id,
        row: row,
        view: effectiveView,
        metricsState: metricsResult.state,
        metricsMessage: metricsResult.message,
        limitsState: limitsResult.state,
        limitsMessage: limitsResult.message,
        measuredState: measuredResult.state,
        measuredMessage: measuredResult.message,
        lastOkMs: lastOk
    )
}

func deriveInsightsPartState(
    row: HostRow,
    networkAvailable: Bool,
    supported: Bool,
    canRead: Bool,
    failure: LocalError?,
    hasData: Bool
) -> (state: String, message: String?) {
    let hv = row.view
    if hv?.auth_state == "repair_required" {
        return ("access_revoked", "Access removed. Pair again")
    }
    if hv?.trust_proposal != nil {
        return ("identity_changed", "This isn't the machine you paired. Review")
    }
    if hv?.update_required == true {
        return ("needs_update", "Update Verde on this machine")
    }
    if row.fatal || !networkAvailable {
        return ("offline", "Offline")
    }
    guard let hv, hv.auth_state != "loading" else {
        return ("connecting", "Connecting…")
    }
    if hv.phase == "connecting" || hv.phase == "handshaking" {
        return ("connecting", "Connecting…")
    }
    if hv.phase != "ready" {
        return ("offline", "Offline")
    }
    if !canRead {
        return ("no_permission", "This pairing can't read machine status")
    }
    if !supported {
        return ("needs_update", "Update Verde on this machine")
    }
    if failure?.code == "timeout" {
        return ("unresponsive", "Not answering")
    }
    if let code = failure?.code, ["scope_denied", "forbidden", "insufficient_scope"].contains(code) {
        return ("no_permission", "This pairing can't read machine status")
    }
    if let code = failure?.code, ["method_not_found", "unknown_method"].contains(code) {
        return ("needs_update", "Update Verde on this machine")
    }
    if let failure, !hasData {
        return ("unresponsive", failure.message)
    }
    return ("ok", nil)
}

func toMergeHost(_ item: HostInsightsItem, targetRange: String? = nil) -> InsightsMergeHost {
    let v = item.view
    let rangeMatches = targetRange == nil || v?.measured_range == targetRange
    let measured = rangeMatches ? v?.measured : nil
    let measuredStale = rangeMatches ? (v?.measured_stale == true) : (v?.measured != nil || item.measuredState != "ok")
    return InsightsMergeHost(
        runtime_id: item.runtimeId,
        profile_id: item.hostId,
        label: item.label,
        local: false,
        limits_state: item.limitsState,
        limits_message: item.limitsMessage,
        limits_pending: v?.limits_pending == true,
        limits_stale: v?.limits_stale == true,
        limits_fetched_at_ms: v?.limits_fetched_at_ms ?? 0,
        limits: v?.limits ?? [],
        measured_state: item.measuredState,
        measured_message: item.measuredMessage,
        measured_pending: v?.measured_pending == true,
        measured_stale: measuredStale,
        measured: measured,
        last_ok_ms: item.lastOkMs
    )
}

// MARK: - Safe numeric & percentage helpers

func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
    let res = lhs.addingReportingOverflow(rhs)
    return res.overflow ? UInt64.max : res.partialValue
}

func saturatingAdd(_ lhs: Int64, _ rhs: Int64) -> Int64 {
    let res = lhs.addingReportingOverflow(rhs)
    if !res.overflow { return res.partialValue }
    return lhs < 0 ? Int64.min : Int64.max
}

func activeAgentsCount(_ agents: InsightsAgentCounts) -> UInt64 {
    saturatingAdd(UInt64(agents.working), UInt64(agents.waiting))
}

/// Returns `value` clamped to `0...100` when finite, or `nil` for `NaN`/`Inf`/`nil`.
func clampedPercent(_ value: Double?) -> Double? {
    guard let value, value.isFinite else { return nil }
    return min(max(value, 0.0), 100.0)
}

/// Safely converts a finite percentage clamped to `0...100` into an `Int` without trapping.
func roundedPercentInt(_ value: Double?) -> Int? {
    guard let clamped = clampedPercent(value) else { return nil }
    return Int(clamped.rounded())
}

/// Returns a finite `0...1` meter fraction or `nil` for non-finite inputs.
func normalizedFraction(_ percent: Double?) -> Double? {
    guard let clamped = clampedPercent(percent) else { return nil }
    return clamped / 100.0
}

func formatCpuPercent(_ usedPercent: Double?) -> String {
    guard let pct = roundedPercentInt(usedPercent) else { return "Unavailable" }
    return "\(pct)%"
}

func formatCpuDetail(_ cpu: InsightsCpuMetrics) -> String {
    guard let pct = roundedPercentInt(cpu.used_percent) else {
        return "Unavailable (\(cpu.cores) cores)"
    }
    return "\(pct)% across \(cpu.cores) cores"
}

// MARK: - Thresholds & formatting helpers

/// Alert threshold: CPU >= 90%.
func isCpuAlert(_ usedPercent: Double?) -> Bool {
    guard let usedPercent, usedPercent.isFinite else { return false }
    return usedPercent >= 90.0
}

/// Alert threshold: Memory >= 90% used.
func isMemoryAlert(_ memory: InsightsMemoryMetrics?) -> Bool {
    guard let memory, memory.total_bytes > 0 else { return false }
    return (Double(memory.used_bytes) / Double(memory.total_bytes)) * 100.0 >= 90.0
}

/// Alert threshold: Disk <= 10% free.
func isDiskAlert(_ disk: InsightsDiskMetrics?) -> Bool {
    guard let disk, disk.total_bytes > 0 else { return false }
    return (Double(disk.available_bytes) / Double(disk.total_bytes)) * 100.0 <= 10.0
}

func hostStateHeadline(
    state: String,
    message: String?,
    lastOkMs: Int64?,
    nowMs: Int64,
    calendar: Calendar = .current
) -> String {
    switch state {
    case "ok":
        return "Connected"
    case "connecting":
        return "Connecting…"
    case "offline":
        if let lastOkMs, lastOkMs > 0 {
            return "Offline · last seen \(formatRelativeAge(timestampMs: lastOkMs, nowMs: nowMs))"
        }
        return "Offline"
    case "unresponsive":
        if let lastOkMs, lastOkMs > 0 {
            return "Not answering · values from \(formatClockTime(lastOkMs, calendar: calendar))"
        }
        return message ?? "Not answering"
    case "access_revoked":
        return "Access removed. Pair again"
    case "identity_changed":
        return "This isn't the machine you paired. Review"
    case "no_permission":
        return "This pairing can't read machine status"
    case "needs_update":
        return "Update Verde on this machine"
    case "needs_app":
        return "Connects from the desktop app"
    default:
        return message ?? state
    }
}

func formatBytes(_ bytes: UInt64) -> String {
    let d = Double(bytes)
    let posix = Locale(identifier: "en_US_POSIX")
    if d >= 1_000_000_000_000.0 {
        return String(format: "%.1f TB", locale: posix, d / 1_000_000_000_000.0)
    }
    if d >= 1_000_000_000.0 {
        return String(format: "%.1f GB", locale: posix, d / 1_000_000_000.0)
    }
    if d >= 1_000_000.0 {
        return String(format: "%.0f MB", locale: posix, d / 1_000_000.0)
    }
    if d >= 1_000.0 {
        return String(format: "%.0f KB", locale: posix, d / 1_000.0)
    }
    return "\(bytes) B"
}

func formatMemoryRatio(_ memory: InsightsMemoryMetrics, detail: Bool = false) -> String {
    let suffix = memory.limited ? (detail ? " (container limit)" : " (limit)") : ""
    return "\(formatBytes(memory.used_bytes)) / \(formatBytes(memory.total_bytes))\(suffix)"
}

func formatTokens(_ tokens: UInt64) -> String {
    let d = Double(tokens)
    let posix = Locale(identifier: "en_US_POSIX")
    if d >= 1_000_000_000.0 {
        return String(format: "%.2fB", locale: posix, d / 1_000_000_000.0)
    }
    if d >= 1_000_000.0 {
        return String(format: "%.2fM", locale: posix, d / 1_000_000.0)
    }
    if d >= 1_000.0 {
        return String(format: "%.1fK", locale: posix, d / 1_000.0)
    }
    return "\(tokens)"
}

func totalTokens(_ totals: InsightsUsageTotals) -> UInt64 {
    saturatingAdd(
        saturatingAdd(saturatingAdd(totals.input, totals.output), totals.cache_read),
        totals.cache_write
    )
}

/// Formats micro-units of currency (`1_000_000` = 1.00) using exact integer rounding.
func formatMicros(_ micros: Int64, currency: String = "USD") -> String {
    let negative = micros < 0
    let absMicros: UInt64 = micros == Int64.min ? UInt64(Int64.max) &+ 1 : UInt64(abs(micros))
    let upper = currency.uppercased()
    let prefix: String
    switch upper {
    case "USD": prefix = "$"
    case "EUR": prefix = "€"
    case "GBP": prefix = "£"
    default: prefix = "\(upper) "
    }
    let sign = negative ? "-" : ""
    if absMicros >= 1 && absMicros <= 9_999 {
        return "\(sign)<\(prefix)0.01"
    }
    let cents = saturatingAdd(absMicros, 5_000) / 10_000
    let whole = cents / 100
    let frac = cents % 100
    let fracText = frac < 10 ? "0\(frac)" : "\(frac)"
    return "\(sign)\(prefix)\(whole).\(fracText)"
}

/// Keeps reported and estimated cost figures strictly separate and never sums them.
func formatSeparateCosts(_ costs: [InsightsCostAmount]) -> String {
    guard !costs.isEmpty else { return "No cost reported" }
    let reported = costs.filter { $0.basis == "reported" }
    let estimated = costs.filter { $0.basis == "estimated" }
    var parts: [String] = []
    if !reported.isEmpty {
        parts.append("Reported " + reported.map { formatMicros($0.micros, currency: $0.currency) }.joined(separator: ", "))
    }
    if !estimated.isEmpty {
        parts.append("Est. " + estimated.map { formatMicros($0.micros, currency: $0.currency) }.joined(separator: ", "))
    }
    return parts.isEmpty ? "No cost reported" : parts.joined(separator: " · ")
}

func formatMajorCurrency(_ value: Double, currency: String) -> String {
    guard value.isFinite else { return "Unavailable" }
    let posix = Locale(identifier: "en_US_POSIX")
    switch currency.uppercased() {
    case "USD": return String(format: "$%.2f", locale: posix, value)
    case "EUR": return String(format: "€%.2f", locale: posix, value)
    case "GBP": return String(format: "£%.2f", locale: posix, value)
    case "": return String(format: "%.2f", locale: posix, value)
    default: return String(format: "%@ %.2f", locale: posix, currency.uppercased(), value)
    }
}

func remainingPercent(_ usedPercent: Double?) -> Double? {
    guard let clamped = clampedPercent(usedPercent) else { return nil }
    return ((100.0 - clamped) * 10.0).rounded() / 10.0
}

func formatLeftLabel(_ window: InsightsUsageWindow) -> String {
    if window.pace == "reset_due" { return "Reset due · refresh" }
    guard let pct = roundedPercentInt(remainingPercent(window.used_percent)) else { return "Unavailable" }
    return "\(pct)% left"
}

func formatUsedLabel(_ window: InsightsUsageWindow) -> String? {
    guard let pct = roundedPercentInt(window.used_percent) else { return nil }
    return "\(pct)% used"
}

func effectiveWindowSeverity(_ window: InsightsUsageWindow) -> String {
    if let sev = window.severity, !sev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return sev
    }
    guard let left = remainingPercent(window.used_percent) else { return "normal" }
    if left <= 10.0 { return "critical" }
    if left <= 25.0 { return "warning" }
    return "normal"
}

func paceSentence(_ window: InsightsUsageWindow) -> String? {
    guard let pace = window.pace else { return nil }
    let evenLeft: Int? = clampedPercent(window.elapsed_percent).flatMap { roundedPercentInt(100.0 - $0) }
    switch pace {
    case "on_pace":
        return "On pace"
    case "ahead":
        if let evenLeft { return "Ahead of pace · even pace leaves \(evenLeft)% now" }
        return "Ahead of pace"
    case "under":
        if let evenLeft { return "Under pace · even pace leaves \(evenLeft)% now" }
        return "Under pace"
    case "just_started":
        return "Window just started"
    case "reset_due":
        return "Reset due · refresh"
    default:
        return nil
    }
}

func formatRelativeAge(timestampMs: Int64, nowMs: Int64) -> String {
    let sub = nowMs.subtractingReportingOverflow(timestampMs)
    let diffMs: Int64 = sub.overflow ? (nowMs >= timestampMs ? Int64.max : 0) : max(0, sub.partialValue)
    let mins = diffMs / 60_000
    let hours = mins / 60
    let days = hours / 24
    if mins < 1 { return "just now" }
    if mins < 60 { return "\(mins)m ago" }
    if hours < 24 { return "\(hours)h ago" }
    return "\(days)d ago"
}

func formatCountdown(resetsAtMs: Int64, nowMs: Int64) -> String {
    let sub = resetsAtMs.subtractingReportingOverflow(nowMs)
    let remMs: Int64 = sub.overflow ? (resetsAtMs > nowMs ? Int64.max : 0) : sub.partialValue
    if remMs <= 0 { return "now" }
    let mins = saturatingAdd(remMs, 59_999) / 60_000
    let hours = mins / 60
    let days = hours / 24
    if days >= 1 { return "\(days)d \(hours % 24)h" }
    if hours >= 1 { return (mins % 60 == 0) ? "\(hours)h" : "\(hours)h \(mins % 60)m" }
    return "\(mins)m"
}

func formatClockTime(_ epochMs: Int64, calendar: Calendar = .current) -> String {
    let date = Date(timeIntervalSince1970: TimeInterval(epochMs) / 1000.0)
    let f = DateFormatter()
    f.calendar = calendar
    f.timeZone = calendar.timeZone
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "HH:mm"
    return f.string(from: date)
}

func formatSinceDate(_ sinceMs: Int64, nowMs: Int64, calendar: Calendar = .current) -> String {
    guard sinceMs > 0 else { return "today" }
    let sinceDate = Date(timeIntervalSince1970: TimeInterval(sinceMs) / 1000.0)
    let nowDate = Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000.0)
    if calendar.isDate(sinceDate, inSameDayAs: nowDate) { return "today" }
    let f = DateFormatter()
    f.calendar = calendar
    f.timeZone = calendar.timeZone
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "d MMM"
    return f.string(from: sinceDate)
}

func formatResetTime(_ resetsAtMs: Int64, nowMs: Int64, calendar: Calendar = .current) -> String {
    let target = Date(timeIntervalSince1970: TimeInterval(resetsAtMs) / 1000.0)
    let nowDate = Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000.0)
    let startToday = calendar.startOfDay(for: nowDate)
    let startTarget = calendar.startOfDay(for: target)
    let dayDiff = calendar.dateComponents([.day], from: startToday, to: startTarget).day ?? 0

    let f = DateFormatter()
    f.calendar = calendar
    f.timeZone = calendar.timeZone
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "HH:mm"
    let hm = f.string(from: target)

    if dayDiff <= 0 { return hm }
    if dayDiff == 1 { return "Tomorrow \(hm)" }
    if dayDiff <= 6 {
        f.dateFormat = "EEE HH:mm"
        return f.string(from: target)
    }
    f.dateFormat = "d MMM HH:mm"
    return f.string(from: target)
}

/// One entry in the time-ordered Resets agenda.
struct ResetAgendaItem: Identifiable, Equatable {
    var id: String { key }
    let key: String
    let group: String
    let resetsAtMs: Int64
    let timeLabel: String
    let countdownLabel: String
    let provider: String
    let providerLabel: String
    let windowLabel: String
    let leftLabel: String
    let usedLabel: String?
    let severity: String
}

/// One day-bucket section in the Resets agenda.
struct ResetAgendaGroup: Identifiable, Equatable {
    var id: String { title }
    let title: String
    let items: [ResetAgendaItem]
}

/// Groups upcoming window resets into Today / Tomorrow / This week / Later.
func buildResetsAgenda(
    limits: [InsightsMergedAccountLimit],
    nowMs: Int64,
    calendar: Calendar = .current
) -> [ResetAgendaGroup] {
    let nowDate = Date(timeIntervalSince1970: TimeInterval(nowMs) / 1000.0)
    let startToday = calendar.startOfDay(for: nowDate)

    var items: [ResetAgendaItem] = []
    for acct in limits {
        for w in acct.windows {
            guard let reset = w.resets_at_ms, reset > nowMs else { continue }
            let target = Date(timeIntervalSince1970: TimeInterval(reset) / 1000.0)
            let startTarget = calendar.startOfDay(for: target)
            let dayDiff = calendar.dateComponents([.day], from: startToday, to: startTarget).day ?? 0
            let group: String
            if dayDiff <= 0 { group = "Today" }
            else if dayDiff == 1 { group = "Tomorrow" }
            else if dayDiff <= 6 { group = "This week" }
            else { group = "Later" }

            items.append(ResetAgendaItem(
                key: "\(acct.account_id):\(w.id):\(reset)",
                group: group,
                resetsAtMs: reset,
                timeLabel: formatResetTime(reset, nowMs: nowMs, calendar: calendar),
                countdownLabel: formatCountdown(resetsAtMs: reset, nowMs: nowMs),
                provider: acct.provider,
                providerLabel: acct.label,
                windowLabel: w.label,
                leftLabel: formatLeftLabel(w),
                usedLabel: formatUsedLabel(w),
                severity: effectiveWindowSeverity(w)
            ))
        }
    }
    items.sort { lhs, rhs in
        if lhs.resetsAtMs != rhs.resetsAtMs { return lhs.resetsAtMs < rhs.resetsAtMs }
        return lhs.key < rhs.key
    }

    let order = ["Today", "Tomorrow", "This week", "Later"]
    return order.compactMap { groupTitle in
        let matching = items.filter { $0.group == groupTitle }
        return matching.isEmpty ? nil : ResetAgendaGroup(title: groupTitle, items: matching)
    }
}

func agentSummaryText(_ agents: InsightsAgentCounts) -> String {
    let prefix = (!agents.terminal_known && (agents.working > 0 || agents.waiting > 0)) ? "At least " : ""
    var parts: [String] = []
    if agents.working > 0 { parts.append("\(agents.working) working") }
    if agents.waiting > 0 { parts.append("\(agents.waiting) waiting") }
    if agents.queued > 0 { parts.append("\(agents.queued) queued") }
    if parts.isEmpty { return "No active agents" }
    return prefix + parts.joined(separator: ", ")
}

// MARK: - Overflow-safe, separated time-series chart models

/// Reported and estimated cost stay separate series and are never summed together.
enum SeriesChartMetric: Equatable {
    case tokens
    case reportedCost
    case estimatedCost

    var title: String {
        switch self {
        case .tokens: return "Tokens over time"
        case .reportedCost: return "Reported cost over time"
        case .estimatedCost: return "Estimated cost over time"
        }
    }
}

struct SeriesChartSegment: Identifiable, Equatable {
    var id: String { provider }
    let provider: String
    let value: UInt64
    let fraction: Double
}

struct SeriesChartBucket: Identifiable, Equatable {
    var id: Int64 { startMs }
    let startMs: Int64
    let segments: [SeriesChartSegment]
    let total: UInt64
}

struct SeriesChartModel: Equatable {
    let metric: SeriesChartMetric
    let providers: [String]
    let buckets: [SeriesChartBucket]
    let maxBucketTotal: UInt64
}

/// Builds one time-series bar chart strictly for a single metric (`tokens`, `reportedCost`,
/// or `estimatedCost`) using saturating `UInt64` addition so huge values never trap.
func buildSeriesChart(
    _ series: [InsightsUsageSeriesPoint],
    metric: SeriesChartMetric
) -> SeriesChartModel? {
    func extract(_ pt: InsightsUsageSeriesPoint) -> UInt64 {
        switch metric {
        case .tokens:
            return pt.tokens
        case .reportedCost:
            return pt.cost_reported_micros > 0 ? UInt64(pt.cost_reported_micros) : 0
        case .estimatedCost:
            return pt.cost_estimated_micros > 0 ? UInt64(pt.cost_estimated_micros) : 0
        }
    }

    var bucketProviders: [Int64: [String: UInt64]] = [:]
    var activeProviders = Set<String>()
    for pt in series {
        let v = extract(pt)
        if bucketProviders[pt.start_ms] == nil {
            bucketProviders[pt.start_ms] = [:]
        }
        guard v > 0 else { continue }
        activeProviders.insert(pt.provider)
        let prev = bucketProviders[pt.start_ms]?[pt.provider] ?? 0
        bucketProviders[pt.start_ms]?[pt.provider] = saturatingAdd(prev, v)
    }

    let sortedStarts = bucketProviders.keys.sorted()
    var maxTotal: UInt64 = 0
    for start in sortedStarts {
        let map = bucketProviders[start] ?? [:]
        let total = map.values.reduce(UInt64(0), saturatingAdd)
        if total > maxTotal { maxTotal = total }
    }
    guard maxTotal > 0 else { return nil }

    let maxDouble = Double(maxTotal)
    let buckets: [SeriesChartBucket] = sortedStarts.map { start in
        let map = bucketProviders[start] ?? [:]
        let total = map.values.reduce(UInt64(0), saturatingAdd)
        let segments = map.keys.sorted().compactMap { provider -> SeriesChartSegment? in
            guard let val = map[provider], val > 0 else { return nil }
            let rawFrac = Double(val) / maxDouble
            let frac = rawFrac.isFinite ? min(max(rawFrac, 0.0), 1.0) : 0.0
            return SeriesChartSegment(provider: provider, value: val, fraction: frac)
        }
        return SeriesChartBucket(startMs: start, segments: segments, total: total)
    }

    return SeriesChartModel(
        metric: metric,
        providers: activeProviders.sorted(),
        buckets: buckets,
        maxBucketTotal: maxTotal
    )
}
