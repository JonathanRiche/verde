import Foundation
import XCTest
@testable import VerdeApp

private let insightsUTC: Calendar = {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    return cal
}()

/// 2026-12-31 10:00:00 UTC in milliseconds.
private let insightsNowMs: Int64 = 1_798_711_200_000
private let insightsHourMs: Int64 = 3_600_000

/// Minimal fake core that serves `hosts`, `operations`, and `insights` selectors and records `insights_refresh`.
private final class FakeInsightsCore: HostCore {
    private let lock = NSLock()
    private var row: HostView
    private var view: InsightsView
    private var refreshEvents: [EventInsightsRefresh] = []
    private var started = false

    init(row: HostView, view: InsightsView = InsightsView()) {
        self.row = row
        self.view = view
    }

    var recordedRefreshes: [EventInsightsRefresh] {
        lock.lock(); defer { lock.unlock() }
        return refreshEvents
    }

    func update(row: HostView? = nil, view: InsightsView? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let row { self.row = row }
        if let view { self.view = view }
    }

    func handle(_ bytes: Data) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        let event = try JSONDecoder().decode(Event.self, from: bytes)
        var scopes = ["hosts", "operations"]
        switch event {
        case .start:
            guard !started else { throw CoreBridgeError.status(4) }
            started = true
            scopes.append("insights")
        case .foreground:
            row.lifecycle = .foreground
        case .background:
            row.lifecycle = .background
        case .network_changed:
            break
        case .insights_refresh(let req):
            refreshEvents.append(req)
            scopes.append("insights")
        case .shutdown:
            return try encoded(EffectBatch(api_version: 1, revision: "1", effects: []))
        default:
            break
        }
        let batch = EffectBatch(api_version: 1, revision: "1", effects: [
            .state_changed(EffectStateChanged(effect_id: "e1", generation: "1", revision: "1", scopes: scopes)),
        ])
        return try encoded(batch)
    }

    func query(_ selector: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        switch selector {
        case "hosts":
            return try encoded(HostsQuery(api_version: 1, revision: "1", data: HostsView(items: [row], operations: []), error: nil))
        case "operations":
            return try encoded(OperationsQuery(api_version: 1, revision: "1", data: OperationsView(items: []), error: nil))
        case "insights":
            return try encoded(InsightsQuery(api_version: 1, revision: "1", data: view, error: nil))
        default:
            throw CoreBridgeError.status(1)
        }
    }

    func close() {}
}

private func makeHostRow(
    id: String,
    label: String,
    phase: String = "ready",
    auth: String = "paired",
    capabilities: [String] = ["host.metrics.v1", "providers.usage.v1", "usage.summary.v1"],
    scopes: [String] = ["runtime:read"],
    updateRequired: Bool = false,
    trustProposal: TrustProposal? = nil,
    fatal: Bool = false,
    runtimeID: String? = nil
) -> HostRow {
    var view = hostView(id, label, phase: phase, lifecycle: .foreground, auth: auth, sync: "ready")
    view.runtime_id = runtimeID ?? "rt-\(id)"
    view.capabilities = capabilities
    view.scopes = scopes
    view.update_required = updateRequired
    view.trust_proposal = trustProposal
    return HostRow(saved: SavedHost(id: id, label: label), view: view, operation: nil, busy: false, fatal: fatal)
}

private func sampleMetrics(runtimeID: String = "rt-studio", sampledAtMs: Int64 = insightsNowMs - 1_000) -> InsightsHostMetrics {
    InsightsHostMetrics(
        runtime_id: runtimeID,
        sampled_at_ms: sampledAtMs,
        os: "linux",
        arch: "x86_64",
        server_version: "0.4.2",
        cpu: InsightsCpuMetrics(used_percent: 23.6, cores: 16),
        memory: InsightsMemoryMetrics(used_bytes: 12_800_000_000, total_bytes: 24_000_000_000, limited: false),
        disks: [
            InsightsDiskMetrics(id: "home", label: "Home", available_bytes: 51_300_000_000, total_bytes: 500_000_000_000),
        ],
        agents: InsightsAgentCounts(working: 2, waiting: 1, queued: 0, terminal_known: true)
    )
}

final class InsightsTests: XCTestCase {

    // MARK: - Host state classification

    func testHostStateClassificationCoversOnlineOfflineNeedsUpdateNoPermissionRevokedAndIdentityChanged() {
        // Online healthy host
        let onlineRow = makeHostRow(id: "studio", label: "Studio")
        let onlineView = InsightsView(
            supported: InsightsSupported(metrics: true, limits: true, measured: true),
            can_read: true,
            metrics: sampleMetrics(),
            metrics_fetched_at_ms: insightsNowMs - 2_000,
            metrics_stale: false
        )
        let onlineItem = buildHostInsightsItem(row: onlineRow, insights: onlineView, networkAvailable: true)
        XCTAssertEqual(onlineItem.metricsState, "ok")
        XCTAssertEqual(onlineItem.limitsState, "ok")
        XCTAssertEqual(onlineItem.measuredState, "ok")
        XCTAssertEqual(onlineItem.view?.metrics_stale, false)
        XCTAssertEqual(hostStateHeadline(state: onlineItem.metricsState, message: onlineItem.metricsMessage, lastOkMs: onlineItem.lastOkMs, nowMs: insightsNowMs, calendar: insightsUTC), "Connected")

        // Offline host preserves cached metrics and marks them stale with lastOkMs
        let offlineRow = makeHostRow(id: "laptop", label: "Laptop", phase: "failed")
        let cachedView = InsightsView(
            supported: InsightsSupported(metrics: true, limits: true, measured: true),
            can_read: true,
            metrics: sampleMetrics(runtimeID: "rt-laptop", sampledAtMs: insightsNowMs - 2 * insightsHourMs),
            metrics_fetched_at_ms: insightsNowMs - 2 * insightsHourMs,
            metrics_stale: false
        )
        let offlineItem = buildHostInsightsItem(row: offlineRow, insights: cachedView, networkAvailable: true)
        XCTAssertEqual(offlineItem.metricsState, "offline")
        XCTAssertNotNil(offlineItem.view?.metrics)
        XCTAssertEqual(offlineItem.view?.metrics_stale, true)
        XCTAssertEqual(offlineItem.lastOkMs, insightsNowMs - 2 * insightsHourMs)
        XCTAssertEqual(
            hostStateHeadline(state: offlineItem.metricsState, message: offlineItem.metricsMessage, lastOkMs: offlineItem.lastOkMs, nowMs: insightsNowMs, calendar: insightsUTC),
            "Offline · last seen 2h ago"
        )

        // Needs update (missing host.metrics.v1 & usage.summary.v1, still supports providers.usage.v1)
        let oldRow = makeHostRow(id: "old", label: "OldBox", capabilities: ["providers.usage.v1"])
        let oldItem = buildHostInsightsItem(row: oldRow, insights: nil, networkAvailable: true)
        XCTAssertEqual(oldItem.metricsState, "needs_update")
        XCTAssertEqual(oldItem.limitsState, "ok")
        XCTAssertEqual(oldItem.measuredState, "needs_update")
        XCTAssertEqual(
            hostStateHeadline(state: oldItem.metricsState, message: oldItem.metricsMessage, lastOkMs: nil, nowMs: insightsNowMs, calendar: insightsUTC),
            "Update Verde on this machine"
        )

        // No permission (lacks runtime:read)
        let noPermRow = makeHostRow(id: "locked", label: "LockedBox", scopes: ["chat:read"])
        let noPermItem = buildHostInsightsItem(row: noPermRow, insights: nil, networkAvailable: true)
        XCTAssertEqual(noPermItem.metricsState, "no_permission")
        XCTAssertEqual(noPermItem.limitsState, "no_permission")
        XCTAssertEqual(
            hostStateHeadline(state: noPermItem.metricsState, message: noPermItem.metricsMessage, lastOkMs: nil, nowMs: insightsNowMs, calendar: insightsUTC),
            "This pairing can't read machine status"
        )

        // Access revoked (repair_required)
        let revokedRow = makeHostRow(id: "revoked", label: "RevokedBox", auth: "repair_required")
        let revokedItem = buildHostInsightsItem(row: revokedRow, insights: nil, networkAvailable: true)
        XCTAssertEqual(revokedItem.metricsState, "access_revoked")
        XCTAssertTrue(shouldWipeInsightsCache(authState: revokedRow.view?.auth_state, trustProposal: nil))
        XCTAssertEqual(
            hostStateHeadline(state: revokedItem.metricsState, message: revokedItem.metricsMessage, lastOkMs: nil, nowMs: insightsNowMs, calendar: insightsUTC),
            "Access removed. Pair again"
        )

        // Identity changed (trust_proposal present)
        let proposal = TrustProposal(id: "p1", origin: "https://box.example", spki_sha256: "SHA256:abc", runtime_id: "rt-changed")
        let changedRow = makeHostRow(id: "changed", label: "ChangedBox", trustProposal: proposal)
        let changedItem = buildHostInsightsItem(row: changedRow, insights: nil, networkAvailable: true)
        XCTAssertEqual(changedItem.metricsState, "identity_changed")
        XCTAssertTrue(shouldWipeInsightsCache(authState: changedRow.view?.auth_state, trustProposal: proposal))
        XCTAssertEqual(
            hostStateHeadline(state: changedItem.metricsState, message: changedItem.metricsMessage, lastOkMs: nil, nowMs: insightsNowMs, calendar: insightsUTC),
            "This isn't the machine you paired. Review"
        )

        // Unresponsive (timeout)
        let timeoutView = InsightsView(
            supported: InsightsSupported(metrics: true, limits: true, measured: true),
            can_read: true,
            metrics_fetched_at_ms: insightsNowMs - 600_000,
            metrics_failure: LocalError(domain: "insights", code: "timeout", message: "Timed out", retryable: true)
        )
        let timeoutItem = buildHostInsightsItem(row: onlineRow, insights: timeoutView, networkAvailable: true)
        XCTAssertEqual(timeoutItem.metricsState, "unresponsive")
        XCTAssertEqual(
            hostStateHeadline(state: timeoutItem.metricsState, message: timeoutItem.metricsMessage, lastOkMs: timeoutItem.lastOkMs, nowMs: insightsNowMs, calendar: insightsUTC),
            "Not answering · values from 09:50"
        )
    }

    func testMergePreservingLastGoodRetainsCachedValuesWhileOffline() {
        let good = InsightsView(
            supported: InsightsSupported(metrics: true, limits: true, measured: true),
            can_read: true,
            metrics: sampleMetrics(),
            metrics_fetched_at_ms: insightsNowMs - 10_000,
            metrics_stale: false
        )
        let preserved = mergePreservingLastGood(prev: good, next: InsightsView(metrics: nil, metrics_stale: true))
        XCTAssertNotNil(preserved.metrics)
        XCTAssertTrue(preserved.metrics_stale)
        XCTAssertEqual(preserved.metrics_fetched_at_ms, insightsNowMs - 10_000)
    }

    // MARK: - Native vc_render_query("insights_merge")

    func testNativeInsightsMergeDeduplicatesAccountsFlagsNullKeysAndSeparatesCosts() throws {
        let sharedKey = "0123456789abcdef0123456789abcdef"
        let req = InsightsMergeRequest(
            now_ms: insightsNowMs,
            range: "7d",
            hosts: [
                InsightsMergeHost(
                    runtime_id: "rt-studio",
                    profile_id: "studio",
                    label: "Studio",
                    limits_state: "ok",
                    limits: [
                        InsightsProviderUsage(
                            provider: "codex",
                            label: "Codex",
                            status: "ok",
                            plan: "Plus",
                            windows: [
                                InsightsUsageWindow(
                                    id: "primary",
                                    label: "5-hour",
                                    used_percent: 30.0,
                                    resets_at_ms: insightsNowMs + 150 * 60_000,
                                    window_minutes: 300
                                ),
                            ],
                            fetched_at_ms: insightsNowMs - 5_000,
                            account_key: sharedKey
                        ),
                        InsightsProviderUsage(
                            provider: "antigravity",
                            label: "Antigravity",
                            status: "ok",
                            windows: [
                                InsightsUsageWindow(
                                    id: "w1",
                                    label: "5-hour",
                                    used_percent: 80.0,
                                    resets_at_ms: insightsNowMs + 150 * 60_000,
                                    window_minutes: 300
                                ),
                            ],
                            fetched_at_ms: insightsNowMs - 2_000,
                            account_key: nil
                        ),
                    ],
                    measured_state: "ok",
                    measured: InsightsUsageSummary(
                        runtime_id: "rt-studio",
                        generated_at_ms: insightsNowMs,
                        since_ms: insightsNowMs - 24 * insightsHourMs,
                        to_ms: insightsNowMs,
                        totals: InsightsUsageTotals(
                            turns: 5,
                            turns_measured: 5,
                            turns_with_cost: 2,
                            input: 1_000,
                            output: 500,
                            cost: [InsightsCostAmount(basis: "estimated", currency: "USD", micros: 1_250_000)]
                        ),
                        models: [
                            InsightsModelUsageRow(
                                provider: "claude",
                                model: "opus",
                                totals: InsightsUsageTotals(
                                    turns: 5,
                                    turns_measured: 5,
                                    turns_with_cost: 2,
                                    input: 1_000,
                                    output: 500,
                                    cost: [InsightsCostAmount(basis: "estimated", currency: "USD", micros: 1_250_000)]
                                )
                            ),
                        ]
                    ),
                    last_ok_ms: insightsNowMs - 2_000
                ),
                // Duplicate runtime_id must collapse instead of double counting.
                InsightsMergeHost(
                    runtime_id: "rt-studio",
                    profile_id: "studio-dup",
                    label: "Studio (dup)",
                    limits_state: "ok",
                    measured_state: "ok",
                    measured: InsightsUsageSummary(
                        runtime_id: "rt-studio",
                        generated_at_ms: insightsNowMs,
                        since_ms: insightsNowMs - 24 * insightsHourMs,
                        to_ms: insightsNowMs,
                        totals: InsightsUsageTotals(turns: 5, input: 1_000, output: 500)
                    ),
                    last_ok_ms: insightsNowMs - 9_000
                ),
                InsightsMergeHost(
                    runtime_id: "rt-build",
                    profile_id: "build",
                    label: "Build box",
                    limits_state: "ok",
                    limits: [
                        InsightsProviderUsage(
                            provider: "codex",
                            label: "Codex",
                            status: "ok",
                            plan: "Plus",
                            windows: [
                                InsightsUsageWindow(
                                    id: "primary",
                                    label: "5-hour",
                                    used_percent: 20.0,
                                    resets_at_ms: insightsNowMs + 150 * 60_000,
                                    window_minutes: 300
                                ),
                            ],
                            fetched_at_ms: insightsNowMs - 1_000,
                            account_key: sharedKey
                        ),
                        InsightsProviderUsage(
                            provider: "antigravity",
                            label: "Antigravity",
                            status: "ok",
                            fetched_at_ms: insightsNowMs - 1_000,
                            account_key: nil
                        ),
                    ],
                    measured_state: "ok",
                    measured: InsightsUsageSummary(
                        runtime_id: "rt-build",
                        generated_at_ms: insightsNowMs,
                        since_ms: insightsNowMs - 48 * insightsHourMs,
                        to_ms: insightsNowMs,
                        totals: InsightsUsageTotals(
                            turns: 3,
                            turns_measured: 3,
                            turns_with_cost: 3,
                            input: 2_000,
                            output: 1_000,
                            cost: [InsightsCostAmount(basis: "reported", currency: "USD", micros: 500_000)]
                        ),
                        models: [
                            InsightsModelUsageRow(
                                provider: "claude",
                                model: "opus",
                                totals: InsightsUsageTotals(
                                    turns: 3,
                                    turns_measured: 3,
                                    turns_with_cost: 3,
                                    input: 2_000,
                                    output: 1_000,
                                    cost: [InsightsCostAmount(basis: "reported", currency: "USD", micros: 500_000)]
                                )
                            ),
                        ]
                    ),
                    last_ok_ms: insightsNowMs - 1_000
                ),
            ]
        )

        let reqData = try JSONEncoder().encode(req)
        let resData = try DefaultInsightsMergeRunner.native(reqData)
        let resText = try XCTUnwrap(String(data: resData, encoding: .utf8))
        XCTAssertFalse(resText.contains(sharedKey), "Raw account_key hash must not leak into merged JSON")

        let query = try JSONDecoder().decode(InsightsMergeQuery.self, from: resData)
        XCTAssertNil(query.error)
        let overview = try XCTUnwrap(query.data)

        XCTAssertEqual(overview.hosts.count, 2)
        XCTAssertEqual(overview.measured.totals.turns, 8)
        XCTAssertEqual(overview.measured.totals.input, 3_000)
        XCTAssertEqual(overview.measured.totals.output, 1_500)

        // Estimated & reported costs remain strictly separate
        XCTAssertEqual(overview.measured.totals.cost.count, 2)
        XCTAssertEqual(overview.measured.totals.cost[0].basis, "estimated")
        XCTAssertEqual(overview.measured.totals.cost[0].micros, 1_250_000)
        XCTAssertEqual(overview.measured.totals.cost[1].basis, "reported")
        XCTAssertEqual(overview.measured.totals.cost[1].micros, 500_000)

        // Shared Codex account collapses to 1 row with fresher 20% read and both machine labels
        XCTAssertEqual(overview.limits.count, 3)
        let codex = overview.limits[0]
        XCTAssertEqual(codex.account_id, "codex-1")
        XCTAssertFalse(codex.shared_uncertain)
        XCTAssertEqual(codex.machine_labels, ["Studio", "Build box"])
        XCTAssertEqual(codex.windows[0].used_percent ?? -1, 20.0, accuracy: 0.01)
        XCTAssertEqual(codex.windows[0].pace, "under")

        // Null-key Antigravity rows stay separate and flagged shared_uncertain
        XCTAssertTrue(overview.limits[1].shared_uncertain)
        XCTAssertTrue(overview.limits[2].shared_uncertain)
    }

    // MARK: - Multi-host InsightsModel orchestration, off-main merge, filtering, and cache wipe

    @MainActor
    func testInsightsModelFansOutRefreshMergesOffMainActorFiltersAndWipesOnRevocation() async throws {
        let storage = MemoryStorage()
        let catalog = HostCatalog(
            hosts: [
                SavedHost(id: "studio", label: "Studio"),
                SavedHost(id: "laptop", label: "Laptop"),
            ],
            active: "studio"
        )
        storage.set(HostsModel.catalogKey, try encoded(catalog))

        var studioView = hostView("studio", "Studio", phase: "ready", lifecycle: .foreground, auth: "paired", sync: "ready")
        studioView.runtime_id = "rt-studio"
        studioView.capabilities = ["host.metrics.v1", "providers.usage.v1", "usage.summary.v1"]
        studioView.scopes = ["runtime:read"]

        var laptopView = hostView("laptop", "Laptop", phase: "failed", lifecycle: .foreground, auth: "paired", sync: "stale")
        laptopView.runtime_id = "rt-laptop"
        laptopView.capabilities = ["host.metrics.v1"]
        laptopView.scopes = ["runtime:read"]

        let studioCore = FakeInsightsCore(
            row: studioView,
            view: InsightsView(
                supported: InsightsSupported(metrics: true, limits: true, measured: true),
                can_read: true,
                metrics: sampleMetrics(runtimeID: "rt-studio"),
                metrics_fetched_at_ms: insightsNowMs - 1_000,
                limits: [
                    InsightsProviderUsage(
                        provider: "codex",
                        label: "Codex",
                        status: "ok",
                        fetched_at_ms: insightsNowMs - 1_000
                    ),
                ],
                limits_fetched_at_ms: insightsNowMs - 1_000
            )
        )
        let laptopCore = FakeInsightsCore(row: laptopView)

        let hostsModel = HostsModel(storage: storage, cache: nil, deviceLabel: "iPhone") { saved, store in
            let core: HostCore = saved.id == "studio" ? studioCore : laptopCore
            return CoreHost(core: core, store: store, transport: NullTransport(), storage: MemoryStorage())
        }
        hostsModel.foreground(true)
        hostsModel.load()
        try await waitUntil("hosts loaded and ready") {
            hostsModel.row("studio")?.view?.phase == "ready" && hostsModel.row("laptop")?.view?.phase == "failed"
        }

        final class MergeCapture: @unchecked Sendable {
            private let lock = NSLock()
            var requests: [InsightsMergeRequest] = []
            var sawMainThread = false
            func record(_ req: InsightsMergeRequest, isMain: Bool) {
                lock.lock(); defer { lock.unlock() }
                requests.append(req)
                if isMain { sawMainThread = true }
            }
            var last: InsightsMergeRequest? { lock.lock(); defer { lock.unlock() }; return requests.last }
        }
        let capture = MergeCapture()
        let runner: InsightsMergeRunner = { data in
            let req = try JSONDecoder().decode(InsightsMergeRequest.self, from: data)
            capture.record(req, isMain: Thread.isMainThread)
            let overview = InsightsUsageOverview(
                generated_at_ms: req.now_ms,
                range: req.range,
                hosts: req.hosts.map {
                    InsightsUsageHostStatus(
                        runtime_id: $0.runtime_id,
                        profile_id: $0.profile_id,
                        label: $0.label,
                        limits_state: $0.limits_state,
                        measured_state: $0.measured_state
                    )
                }
            )
            return try JSONEncoder().encode(InsightsMergeQuery(api_version: 1, revision: "1", data: overview, error: nil))
        }

        let suiteName = "verde.insights.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = InsightsModel(
            hosts: hostsModel,
            defaults: defaults,
            mergeRunner: runner,
            clockMs: { insightsNowMs },
            tzOffsetMinutes: { -300 }
        )
        defer { model.stop() }

        model.setVisible(true)
        try await waitUntil("initial fan-out and merge") {
            !studioCore.recordedRefreshes.isEmpty && model.overview?.hosts.count == 2
        }
        XCTAssertFalse(capture.sawMainThread, "vc_render_query merge must run off the main actor")
        XCTAssertTrue(laptopCore.recordedRefreshes.isEmpty, "Offline host must not receive refresh fan-out")
        XCTAssertEqual(studioCore.recordedRefreshes.first?.parts, "all")
        XCTAssertEqual(studioCore.recordedRefreshes.first?.tz_offset_min, -300)

        // Machine filter narrows hosts sent to merge
        model.selectMachine("studio")
        try await waitUntil("machine filter applied") {
            model.overview?.hosts.count == 1 && model.overview?.hosts.first?.profile_id == "studio"
        }

        // Provider filter passes provider to merge
        model.selectProvider("codex")
        try await waitUntil("provider filter applied") {
            capture.last?.provider == "codex"
        }

        // Range change triggers measured refresh & passes range to merge
        let beforeCount = studioCore.recordedRefreshes.count
        model.selectRange(.d30)
        try await waitUntil("range change refreshed measured") {
            studioCore.recordedRefreshes.count > beforeCount && model.overview?.range == "30d"
        }
        XCTAssertEqual(studioCore.recordedRefreshes.last?.parts, "measured")
        XCTAssertEqual(studioCore.recordedRefreshes.last?.range, "30d")

        // Revoking credential wipes cached insights for that host
        studioView.auth_state = "repair_required"
        studioCore.update(row: studioView)
        try await hostsModel.session("studio")?.host?.send(.foreground(EventForeground(now_ms: 0, wall_time_ms: 0)))
        try await waitUntil("revoked host cache wiped") {
            let item = model.hosts.first(where: { $0.hostId == "studio" })
            return item?.metricsState == "access_revoked" && item?.view == nil
        }

        await hostsModel.close()
    }

    // MARK: - Formatting, pace, thresholds, and resets agenda

    func testFormattersThresholdsPaceAndResetsAgenda() {
        XCTAssertEqual(formatBytes(12_800_000_000), "12.8 GB")
        XCTAssertEqual(formatBytes(512_000_000), "512 MB")
        XCTAssertEqual(formatBytes(950), "950 B")
        XCTAssertEqual(
            formatMemoryRatio(InsightsMemoryMetrics(used_bytes: 12_800_000_000, total_bytes: 24_000_000_000, limited: true)),
            "12.8 GB / 24.0 GB (limit)"
        )
        XCTAssertEqual(formatTokens(1_500_000), "1.50M")
        XCTAssertEqual(formatTokens(48_500), "48.5K")
        XCTAssertEqual(formatTokens(42), "42")

        // Overflow-safe totalTokens
        let huge = InsightsUsageTotals(input: UInt64.max - 10, output: 50)
        XCTAssertEqual(totalTokens(huge), UInt64.max)

        // Separate estimated vs reported currency formatting
        XCTAssertEqual(formatMicros(1_250_000, currency: "USD"), "$1.25")
        XCTAssertEqual(formatMicros(1_500, currency: "USD"), "<$0.01")
        XCTAssertEqual(formatMicros(-500_000, currency: "USD"), "-$0.50")
        XCTAssertEqual(formatMicros(500_000, currency: "EUR"), "€0.50")
        XCTAssertEqual(formatMicros(2_000_000, currency: "GBP"), "£2.00")
        XCTAssertEqual(formatMicros(0, currency: "USD"), "$0.00")

        XCTAssertEqual(formatSeparateCosts([]), "No cost reported")
        XCTAssertEqual(
            formatSeparateCosts([
                InsightsCostAmount(basis: "reported", currency: "USD", micros: 500_000),
                InsightsCostAmount(basis: "estimated", currency: "USD", micros: 1_250_000),
            ]),
            "Reported $0.50 · Est. $1.25"
        )
        XCTAssertEqual(
            formatSeparateCosts([InsightsCostAmount(basis: "unavailable", currency: "USD", micros: 0)]),
            "No cost reported"
        )

        // Alert thresholds: CPU/RAM >= 90%, Disk <= 10% free
        XCTAssertFalse(isCpuAlert(89.9))
        XCTAssertTrue(isCpuAlert(90.0))
        XCTAssertFalse(isMemoryAlert(InsightsMemoryMetrics(used_bytes: 89, total_bytes: 100)))
        XCTAssertTrue(isMemoryAlert(InsightsMemoryMetrics(used_bytes: 90, total_bytes: 100)))
        XCTAssertFalse(isDiskAlert(InsightsDiskMetrics(id: "d", label: "Home", available_bytes: 11, total_bytes: 100)))
        XCTAssertTrue(isDiskAlert(InsightsDiskMetrics(id: "d", label: "Home", available_bytes: 10, total_bytes: 100)))

        // Agents badge text
        XCTAssertEqual(agentSummaryText(InsightsAgentCounts()), "No active agents")
        XCTAssertEqual(
            agentSummaryText(InsightsAgentCounts(working: 2, waiting: 1, queued: 0, terminal_known: true)),
            "2 working, 1 waiting"
        )
        XCTAssertEqual(
            agentSummaryText(InsightsAgentCounts(working: 1, waiting: 0, queued: 2, terminal_known: false)),
            "At least 1 working, 2 queued"
        )

        // Pace & remaining %
        let window = InsightsUsageWindow(
            id: "primary",
            label: "5-hour",
            used_percent: 28.0,
            elapsed_percent: 50.0,
            pace: "under"
        )
        XCTAssertEqual(remainingPercent(28.0), 72.0)
        XCTAssertEqual(formatLeftLabel(window), "72% left")
        XCTAssertEqual(formatUsedLabel(window), "28% used")
        XCTAssertEqual(effectiveWindowSeverity(window), "normal")
        XCTAssertEqual(paceSentence(window), "Under pace · even pace leaves 50% now")

        var due = window
        due.pace = "reset_due"
        XCTAssertEqual(formatLeftLabel(due), "Reset due · refresh")
        XCTAssertEqual(paceSentence(due), "Reset due · refresh")

        let warningWin = InsightsUsageWindow(id: "w", label: "Weekly", used_percent: 80.0)
        XCTAssertEqual(effectiveWindowSeverity(warningWin), "warning")
        let critWin = InsightsUsageWindow(id: "c", label: "Weekly", used_percent: 92.0)
        XCTAssertEqual(effectiveWindowSeverity(critWin), "critical")

        // Resets agenda groups Today / Tomorrow / This week / Later and skips past resets
        let agenda = buildResetsAgenda(
            limits: [
                InsightsMergedAccountLimit(
                    account_id: "codex-1",
                    provider: "codex",
                    label: "Codex",
                    status: "ok",
                    windows: [
                        InsightsUsageWindow(id: "past", label: "Past", used_percent: 50.0, resets_at_ms: insightsNowMs - 1_000),
                        InsightsUsageWindow(id: "today", label: "5-hour", used_percent: 28.0, resets_at_ms: insightsNowMs + 3 * insightsHourMs),
                        InsightsUsageWindow(id: "tomorrow", label: "Daily", used_percent: 40.0, resets_at_ms: insightsNowMs + 26 * insightsHourMs),
                        InsightsUsageWindow(id: "week", label: "Weekly", used_percent: 60.0, resets_at_ms: insightsNowMs + 4 * 24 * insightsHourMs),
                        InsightsUsageWindow(id: "later", label: "Monthly", used_percent: 15.0, resets_at_ms: insightsNowMs + 12 * 24 * insightsHourMs),
                    ]
                ),
            ],
            nowMs: insightsNowMs,
            calendar: insightsUTC
        )
        XCTAssertEqual(agenda.map(\.title), ["Today", "Tomorrow", "This week", "Later"])
        XCTAssertEqual(agenda[0].items.first?.leftLabel, "72% left")
        XCTAssertEqual(agenda[0].items.first?.usedLabel, "28% used")
        XCTAssertEqual(agenda[0].items.first?.countdownLabel, "3h")
    }

    // MARK: - Filter persistence & privacy

    func testFilterPreferencesPersistOnlyOpaqueKeysAndRoundTrip() throws {
        let suiteName = "verde.insights.prefs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let saved = InsightsFilters(
            tab: .usage,
            viewMode: .cost,
            range: .d30,
            machineHostId: "host-abc",
            provider: "claude",
            model: "should-not-persist"
        )
        InsightsFilterPrefs.save(saved, defaults: defaults)

        let loaded = InsightsFilterPrefs.load(defaults: defaults)
        XCTAssertEqual(loaded.tab, .usage)
        XCTAssertEqual(loaded.viewMode, .cost)
        XCTAssertEqual(loaded.range, .d30)
        XCTAssertEqual(loaded.machineHostId, "host-abc")
        XCTAssertEqual(loaded.provider, "claude")
        XCTAssertNil(loaded.model)

        // Verify persisted dictionary contains only opaque keys/values (no secrets or transcripts)
        let domain = defaults.persistentDomain(forName: suiteName) ?? [:]
        for (key, value) in domain {
            XCTAssertTrue(key.hasPrefix("insights.filters."), "Unexpected persisted key: \(key)")
            let text = String(describing: value).lowercased()
            XCTAssertFalse(text.contains("token"))
            XCTAssertFalse(text.contains("secret"))
            XCTAssertFalse(text.contains("bearer"))
        }

        // Clearing optional filters removes their UserDefaults entries
        var cleared = saved
        cleared.machineHostId = nil
        cleared.provider = nil
        InsightsFilterPrefs.save(cleared, defaults: defaults)
        let reloaded = InsightsFilterPrefs.load(defaults: defaults)
        XCTAssertNil(reloaded.machineHostId)
        XCTAssertNil(reloaded.provider)
    }

    // MARK: - P1 regression tests (float clamping, range isolation, separated cost series)

    func testNonFiniteAndOutOfRangeHostNumbersNeverTrap() {
        // Non-finite CPU percentages return "Unavailable" and nil fraction
        for bad in [Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertNil(clampedPercent(bad))
            XCTAssertNil(roundedPercentInt(bad))
            XCTAssertNil(normalizedFraction(bad))
            XCTAssertEqual(formatCpuPercent(bad), "Unavailable")
            XCTAssertEqual(formatCpuDetail(InsightsCpuMetrics(used_percent: bad, cores: 8)), "Unavailable (8 cores)")
            XCTAssertFalse(isCpuAlert(bad))
            XCTAssertEqual(formatMajorCurrency(bad, currency: "USD"), "Unavailable")
        }

        // Huge / negative finite numbers clamp cleanly to 0...100 without Int(Double) overflow traps
        XCTAssertEqual(formatCpuPercent(1e30), "100%")
        XCTAssertEqual(formatCpuPercent(-1e30), "0%")
        XCTAssertEqual(formatCpuDetail(InsightsCpuMetrics(used_percent: 250.4, cores: 12)), "100% across 12 cores")
        XCTAssertEqual(formatCpuDetail(InsightsCpuMetrics(used_percent: -12.8, cores: 12)), "0% across 12 cores")
        XCTAssertEqual(normalizedFraction(1e30), 1.0)
        XCTAssertEqual(normalizedFraction(-50.0), 0.0)

        let badWindow = InsightsUsageWindow(
            id: "w-bad",
            label: "5-hour",
            used_percent: Double.nan,
            elapsed_percent: Double.infinity,
            pace: "ahead"
        )
        XCTAssertEqual(formatLeftLabel(badWindow), "Unavailable")
        XCTAssertNil(formatUsedLabel(badWindow))
        XCTAssertEqual(paceSentence(badWindow), "Ahead of pace")

        let hugeWindow = InsightsUsageWindow(
            id: "w-huge",
            label: "5-hour",
            used_percent: 1e25,
            elapsed_percent: -1e25,
            pace: "ahead"
        )
        XCTAssertEqual(formatLeftLabel(hugeWindow), "0% left")
        XCTAssertEqual(formatUsedLabel(hugeWindow), "100% used")
        XCTAssertEqual(paceSentence(hugeWindow), "Ahead of pace · even pace leaves 100% now")

        // Saturating integer helpers never trap at extremes
        XCTAssertEqual(activeAgentsCount(InsightsAgentCounts(working: UInt32.max, waiting: UInt32.max)), UInt64(UInt32.max) * 2)
        XCTAssertEqual(saturatingAdd(UInt64.max, 100), UInt64.max)
        XCTAssertEqual(saturatingAdd(Int64.max, 100), Int64.max)
        XCTAssertEqual(saturatingAdd(Int64.min, -100), Int64.min)
        XCTAssertFalse(formatMicros(Int64.min, currency: "USD").isEmpty)
        XCTAssertFalse(formatCountdown(resetsAtMs: Int64.max, nowMs: 0).isEmpty)
        XCTAssertEqual(formatRelativeAge(timestampMs: Int64.min, nowMs: Int64.max), "\(Int64.max / 86_400_000)d ago")
    }

    func testRangeMismatchExcludesOldRangeTotalsFromOfflineHosts() {
        let summary7d = InsightsUsageSummary(
            runtime_id: "rt-laptop",
            generated_at_ms: insightsNowMs - insightsHourMs,
            since_ms: insightsNowMs - 7 * 24 * insightsHourMs,
            to_ms: insightsNowMs - insightsHourMs,
            totals: InsightsUsageTotals(turns: 9, turns_measured: 9, input: 4_000, output: 1_000)
        )
        let cached7d = InsightsView(
            supported: InsightsSupported(metrics: true, limits: true, measured: true),
            can_read: true,
            metrics: sampleMetrics(runtimeID: "rt-laptop"),
            metrics_fetched_at_ms: insightsNowMs - insightsHourMs,
            measured: summary7d,
            measured_fetched_at_ms: insightsNowMs - insightsHourMs,
            measured_range: "7d"
        )

        // mergePreservingLastGood keeps measured on same range, drops it on range change
        let sameRangeMerged = mergePreservingLastGood(
            prev: cached7d,
            next: InsightsView(measured: nil, measured_stale: true, measured_range: "7d")
        )
        XCTAssertNotNil(sameRangeMerged.measured)
        XCTAssertEqual(sameRangeMerged.measured?.totals.turns, 9)

        let newRangeMerged = mergePreservingLastGood(
            prev: cached7d,
            next: InsightsView(measured: nil, measured_stale: false, measured_range: "30d")
        )
        XCTAssertNil(newRangeMerged.measured, "Cached 7d totals must not be carried into a 30d view")
        XCTAssertNotNil(newRangeMerged.metrics, "Metrics remain preserved across measured range change")

        // Offline host item built without targetRange retains 7d view, but toMergeHost(targetRange: "30d") excludes measured
        let offlineRow = makeHostRow(id: "laptop", label: "Laptop", phase: "failed")
        let unfilteredItem = buildHostInsightsItem(row: offlineRow, insights: cached7d, networkAvailable: true)
        XCTAssertNotNil(toMergeHost(unfilteredItem, targetRange: "7d").measured)
        XCTAssertNil(toMergeHost(unfilteredItem, targetRange: "30d").measured, "Offline host 7d totals must not enter 30d merge")

        // buildHostInsightsItem with targetRange: "30d" strips mismatched measured while preserving metrics
        let rangeFilteredItem = buildHostInsightsItem(row: offlineRow, insights: cached7d, networkAvailable: true, targetRange: "30d")
        XCTAssertNil(rangeFilteredItem.view?.measured)
        XCTAssertNotNil(rangeFilteredItem.view?.metrics)
    }

    @MainActor
    func testInsightsModelRangeSwitchDropsOfflineHostsOldRangeMeasuredFromMerge() async throws {
        let storage = MemoryStorage()
        let catalog = HostCatalog(
            hosts: [
                SavedHost(id: "studio", label: "Studio"),
                SavedHost(id: "laptop", label: "Laptop"),
            ],
            active: "studio"
        )
        storage.set(HostsModel.catalogKey, try encoded(catalog))

        var studioView = hostView("studio", "Studio", phase: "ready", lifecycle: .foreground, auth: "paired", sync: "ready")
        studioView.runtime_id = "rt-studio"
        studioView.capabilities = ["host.metrics.v1", "providers.usage.v1", "usage.summary.v1"]
        studioView.scopes = ["runtime:read"]

        var laptopView = hostView("laptop", "Laptop", phase: "ready", lifecycle: .foreground, auth: "paired", sync: "ready")
        laptopView.runtime_id = "rt-laptop"
        laptopView.capabilities = ["host.metrics.v1", "providers.usage.v1", "usage.summary.v1"]
        laptopView.scopes = ["runtime:read"]

        let laptop7dSummary = InsightsUsageSummary(
            runtime_id: "rt-laptop",
            generated_at_ms: insightsNowMs,
            since_ms: insightsNowMs - 24 * insightsHourMs,
            to_ms: insightsNowMs,
            totals: InsightsUsageTotals(turns: 11, turns_measured: 11, input: 7_000, output: 3_000)
        )
        let studioCore = FakeInsightsCore(row: studioView, view: InsightsView(measured_range: "7d"))
        let laptopCore = FakeInsightsCore(
            row: laptopView,
            view: InsightsView(
                supported: InsightsSupported(metrics: true, limits: true, measured: true),
                can_read: true,
                metrics: sampleMetrics(runtimeID: "rt-laptop"),
                metrics_fetched_at_ms: insightsNowMs - 1_000,
                measured: laptop7dSummary,
                measured_fetched_at_ms: insightsNowMs - 1_000,
                measured_range: "7d"
            )
        )

        let hostsModel = HostsModel(storage: storage, cache: nil, deviceLabel: "iPhone") { saved, store in
            let core: HostCore = saved.id == "studio" ? studioCore : laptopCore
            return CoreHost(core: core, store: store, transport: NullTransport(), storage: MemoryStorage())
        }
        hostsModel.foreground(true)
        hostsModel.load()
        try await waitUntil("both hosts ready") {
            hostsModel.row("studio")?.view?.phase == "ready" && hostsModel.row("laptop")?.view?.phase == "ready"
        }

        final class Capture: @unchecked Sendable {
            private let lock = NSLock()
            var last: InsightsMergeRequest?
            func set(_ req: InsightsMergeRequest) { lock.lock(); last = req; lock.unlock() }
            func get() -> InsightsMergeRequest? { lock.lock(); defer { lock.unlock() }; return last }
        }
        let capture = Capture()
        let runner: InsightsMergeRunner = { data in
            let req = try JSONDecoder().decode(InsightsMergeRequest.self, from: data)
            capture.set(req)
            let overview = InsightsUsageOverview(generated_at_ms: req.now_ms, range: req.range)
            return try JSONEncoder().encode(InsightsMergeQuery(api_version: 1, revision: "1", data: overview, error: nil))
        }

        let suiteName = "verde.insights.range.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = InsightsModel(hosts: hostsModel, defaults: defaults, mergeRunner: runner, clockMs: { insightsNowMs })
        defer { model.stop() }

        try await waitUntil("initial 7d merge includes laptop measured totals") {
            capture.get()?.hosts.first(where: { $0.profile_id == "laptop" })?.measured?.totals.turns == 11
        }

        // Laptop goes offline, then user switches from 7d to 30d.
        laptopView.phase = "failed"
        laptopCore.update(row: laptopView)
        try await hostsModel.session("laptop")?.host?.send(.foreground(EventForeground(now_ms: 0, wall_time_ms: 0)))
        try await waitUntil("laptop marked offline") {
            model.hosts.first(where: { $0.hostId == "laptop" })?.metricsState == "offline"
        }

        model.selectRange(.d30)
        try await waitUntil("30d merge excludes laptop 7d measured totals") {
            guard let req = capture.get(), req.range == "30d" else { return false }
            let laptopMerge = req.hosts.first(where: { $0.profile_id == "laptop" })
            return laptopMerge != nil && laptopMerge?.measured == nil
        }

        await hostsModel.close()
    }

    func testCostChartSeparatesReportedAndEstimatedAndHandlesInt64Overflow() {
        let t1 = insightsNowMs - 2 * insightsHourMs
        let t2 = insightsNowMs - insightsHourMs

        // Same bucket contains BOTH reported and estimated costs; they must stay in separate charts and never be added.
        let series = [
            InsightsUsageSeriesPoint(
                start_ms: t1,
                provider: "claude",
                tokens: 50_000,
                cost_estimated_micros: 1_500_000,
                cost_reported_micros: 0
            ),
            InsightsUsageSeriesPoint(
                start_ms: t1,
                provider: "pi",
                tokens: 10_000,
                cost_estimated_micros: 250_000,
                cost_reported_micros: 400_000
            ),
            InsightsUsageSeriesPoint(
                start_ms: t2,
                provider: "pi",
                tokens: 20_000,
                cost_estimated_micros: 0,
                cost_reported_micros: 800_000
            ),
        ]

        let reported = buildSeriesChart(series, metric: .reportedCost)
        XCTAssertEqual(reported?.metric, .reportedCost)
        XCTAssertEqual(reported?.metric.title, "Reported cost over time")
        XCTAssertEqual(reported?.providers, ["pi"])
        XCTAssertEqual(reported?.maxBucketTotal, 800_000)
        XCTAssertEqual(reported?.buckets.first(where: { $0.startMs == t1 })?.total, 400_000)
        XCTAssertEqual(reported?.buckets.first(where: { $0.startMs == t2 })?.total, 800_000)

        let estimated = buildSeriesChart(series, metric: .estimatedCost)
        XCTAssertEqual(estimated?.metric, .estimatedCost)
        XCTAssertEqual(estimated?.metric.title, "Estimated cost over time")
        XCTAssertEqual(estimated?.providers, ["claude", "pi"])
        XCTAssertEqual(estimated?.maxBucketTotal, 1_750_000)
        XCTAssertEqual(estimated?.buckets.first(where: { $0.startMs == t1 })?.total, 1_750_000)
        XCTAssertEqual(estimated?.buckets.first(where: { $0.startMs == t2 })?.total, 0)

        // Estimated-only series produces no reported chart
        let estimatedOnly = [
            InsightsUsageSeriesPoint(start_ms: t1, provider: "claude", tokens: 1_000, cost_estimated_micros: 500_000, cost_reported_micros: 0),
        ]
        XCTAssertNil(buildSeriesChart(estimatedOnly, metric: .reportedCost))
        XCTAssertNotNil(buildSeriesChart(estimatedOnly, metric: .estimatedCost))

        // Extreme Int64.max values in both bases and across multiple providers in one bucket never trap on overflow
        let extreme = [
            InsightsUsageSeriesPoint(start_ms: t1, provider: "a", tokens: UInt64.max, cost_estimated_micros: Int64.max, cost_reported_micros: Int64.max),
            InsightsUsageSeriesPoint(start_ms: t1, provider: "b", tokens: UInt64.max, cost_estimated_micros: Int64.max, cost_reported_micros: Int64.max),
        ]
        let extremeReported = buildSeriesChart(extreme, metric: .reportedCost)
        XCTAssertNotNil(extremeReported)
        XCTAssertEqual(extremeReported?.maxBucketTotal, UInt64(Int64.max) &+ UInt64(Int64.max))
        let extremeEstimated = buildSeriesChart(extreme, metric: .estimatedCost)
        XCTAssertNotNil(extremeEstimated)
        XCTAssertEqual(extremeEstimated?.maxBucketTotal, UInt64(Int64.max) &+ UInt64(Int64.max))
        let extremeTokens = buildSeriesChart(extreme, metric: .tokens)
        XCTAssertEqual(extremeTokens?.maxBucketTotal, UInt64.max)
    }
}
