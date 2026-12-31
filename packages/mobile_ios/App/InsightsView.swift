import SwiftUI

/*
 * Native iOS 17+ SwiftUI Machines & Usage surface (Track G).
 *
 * Named `InsightsScreen` / `InsightsContentView` because `InsightsView` is the generated core
 * Codable DTO in `CoreModels.swift`. Styled with quiet VerdeTheme tokens, full Dynamic Type
 * safety, 44 pt+ targets, selectable detail text, VoiceOver labels carrying both `% left` and
 * `% used`, and hardware-keyboard navigation.
 */

// MARK: - Sheet & Settings wrappers

/// Sheet entry point presented beside `devicesSheet` in `VerdeApp`.
struct InsightsScreen: View {
    let model: InsightsModel
    let hosts: HostsModel
    var onOpenChats: ((String) -> Void)? = nil
    var onDone: (() -> Void)? = nil

    var body: some View {
        NavigationStack {
            InsightsContentView(
                model: model,
                hosts: hosts,
                onOpenChats: onOpenChats,
                onDone: onDone
            )
            .minimalBackTitle()
        }
        .tint(VerdeTheme.accent)
        .foregroundStyle(VerdeTheme.text)
        .font(VerdeTheme.ui())
    }
}

/// Pushed from `AppSettings` › Devices; reuses the shared `InsightsModel` when passed.
struct SettingsInsightsDestination: View {
    let hosts: HostsModel
    let shared: InsightsModel?
    var onOpenChats: ((String) -> Void)? = nil
    @State private var fallback: InsightsModel?

    var body: some View {
        Group {
            if let model = shared ?? fallback {
                InsightsContentView(model: model, hosts: hosts, onOpenChats: onOpenChats)
            } else {
                Color.clear.onAppear {
                    if fallback == nil { fallback = InsightsModel(hosts: hosts) }
                }
            }
        }
    }
}

// MARK: - Main content

struct InsightsContentView: View {
    let model: InsightsModel
    let hosts: HostsModel
    var onOpenChats: ((String) -> Void)? = nil
    var onDone: (() -> Void)? = nil
    var calendar: Calendar = .current

    @Environment(\.scenePhase) private var scenePhase

    private var tabBinding: Binding<InsightsTab> {
        Binding(get: { model.filters.tab }, set: { model.selectTab($0) })
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Section", selection: tabBinding) {
                ForEach(InsightsTab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(VerdeTheme.panel)
            .overlay(alignment: .bottom) {
                Rectangle().fill(VerdeTheme.border).frame(height: 1)
            }
            .accessibilityIdentifier("insights-tab-picker")

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch model.filters.tab {
                    case .machines:
                        MachinesTabContent(
                            model: model,
                            hosts: hosts,
                            calendar: calendar,
                            onOpenChats: onOpenChats
                        )
                    case .usage:
                        UsageTabContent(model: model, calendar: calendar)
                    }
                }
                .padding(16)
            }
            .refreshable {
                await model.refresh(parts: "all", force: true)
            }
            .modifier(ReadableListWidth())
            .background(VerdeTheme.background)
        }
        .background(VerdeTheme.background)
        .navigationTitle("Machines & Usage")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await model.refresh(parts: "all", force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect()
                .disabled(model.refreshing)
                .accessibilityLabel("Refresh machines and usage")
                .accessibilityIdentifier("insights-refresh")
                .keyboardShortcut("r", modifiers: .command)
            }
            if let onDone {
                ToolbarItem(placement: .confirmationAction) {
                    BarButton("Done", bold: true, action: onDone)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("insights-done")
                }
            }
        }
        .onAppear { model.setVisible(true) }
        .onDisappear { model.setVisible(false) }
        .task(id: "\(model.filters.tab.rawValue):\(scenePhase == .active)") {
            guard scenePhase == .active, model.filters.tab == .machines else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard !Task.isCancelled else { return }
                await model.refresh(parts: "metrics", force: false)
            }
        }
    }
}

// MARK: - Machines tab

private struct MachinesTabContent: View {
    let model: InsightsModel
    let hosts: HostsModel
    let calendar: Calendar
    let onOpenChats: ((String) -> Void)?

    var body: some View {
        if model.hosts.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("No paired machines yet.")
                    .font(VerdeTheme.ui(16, bold: true))
                    .foregroundStyle(VerdeTheme.text)
                Text("Pair this device with Verde on a computer to monitor its CPU, memory, disk, and active agents.")
                    .font(VerdeTheme.ui(14))
                    .foregroundStyle(VerdeTheme.muted)
                    .textSelection(.enabled)
                NavigationLink {
                    HostsScreenList(model: hosts)
                } label: {
                    Text("Manage devices")
                }
                .buttonStyle(TonalButtonStyle(fullWidth: false))
                .accessibilityIdentifier("insights-empty-manage-devices")
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
        } else {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(model.hosts) { host in
                    MachineCard(
                        model: model,
                        host: host,
                        hosts: hosts,
                        nowMs: model.nowMs,
                        calendar: calendar,
                        onRetry: { model.retryHost(host.hostId) },
                        onOpenChats: onOpenChats
                    )
                }
            }
        }
    }
}

private struct MachineCard: View {
    let model: InsightsModel
    let host: HostInsightsItem
    let hosts: HostsModel
    let nowMs: Int64
    let calendar: Calendar
    let onRetry: () -> Void
    let onOpenChats: ((String) -> Void)?

    private var metrics: InsightsHostMetrics? { host.view?.metrics }
    private var stale: Bool { host.view?.metrics_stale == true || host.metricsState != "ok" }
    private var collapsedOffline: Bool { host.metricsState == "offline" && metrics == nil }

    private var dotColor: Color {
        switch host.metricsState {
        case "ok": return VerdeTheme.accent
        case "connecting": return VerdeTheme.subtle
        case "access_revoked", "identity_changed": return VerdeTheme.danger
        case "unresponsive", "no_permission", "needs_update": return VerdeTheme.warning
        default: return VerdeTheme.subtle
        }
    }

    private var statusColor: Color {
        (host.metricsState == "access_revoked" || host.metricsState == "identity_changed")
            ? VerdeTheme.danger : VerdeTheme.muted
    }

    var body: some View {
        let statusText = hostStateHeadline(
            state: host.metricsState,
            message: host.metricsMessage,
            lastOkMs: host.lastOkMs,
            nowMs: nowMs,
            calendar: calendar
        )
        VStack(alignment: .leading, spacing: 10) {
            NavigationLink {
                MachineDrilldownView(
                    model: model,
                    fallbackHost: host,
                    hosts: hosts,
                    calendar: calendar,
                    onOpenChats: onOpenChats
                )
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    headerRow(statusText: statusText)
                    if !collapsedOffline, let metrics {
                        metricsMeters(metrics)
                        agentsFooter(metrics)
                    } else if !collapsedOffline && metrics == nil && host.metricsState == "ok" {
                        Text(host.view?.metrics_pending == true ? "Reading machine status…" : "No metrics received yet.")
                            .font(VerdeTheme.ui(13))
                            .foregroundStyle(VerdeTheme.muted)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect()
            .accessibilityIdentifier("insights-machine-\(host.hostId)")

            if metrics == nil {
                switch host.metricsState {
                case "access_revoked", "identity_changed":
                    NavigationLink {
                        HostsScreenList(model: hosts)
                    } label: {
                        Text("Review in Devices")
                            .font(VerdeTheme.ui(14, bold: true))
                            .foregroundStyle(VerdeTheme.accent)
                            .frame(minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect()
                case "unresponsive":
                    Button("Retry", action: onRetry)
                        .font(VerdeTheme.ui(14, bold: true))
                        .foregroundStyle(VerdeTheme.accent)
                        .frame(minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                        .buttonStyle(.plain)
                        .hoverEffect()
                default:
                    EmptyView()
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
    }

    private func headerRow(statusText: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Circle().fill(dotColor).frame(width: 8, height: 8).accessibilityHidden(true)
                Text(host.label)
                    .font(VerdeTheme.ui(16, bold: true))
                    .foregroundStyle(VerdeTheme.text)
                    .lineLimit(2)
                Spacer(minLength: 8)
                if host.view?.metrics_pending == true {
                    ProgressView().controlSize(.mini)
                }
                Text(statusText)
                    .font(VerdeTheme.ui(13))
                    .foregroundStyle(statusColor)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VerdeTheme.subtle)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Circle().fill(dotColor).frame(width: 8, height: 8).accessibilityHidden(true)
                    Text(host.label)
                        .font(VerdeTheme.ui(16, bold: true))
                        .foregroundStyle(VerdeTheme.text)
                    Spacer(minLength: 4)
                    if host.view?.metrics_pending == true {
                        ProgressView().controlSize(.mini)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(VerdeTheme.subtle)
                        .accessibilityHidden(true)
                }
                Text(statusText)
                    .font(VerdeTheme.ui(13))
                    .foregroundStyle(statusColor)
            }
        }
    }

    @ViewBuilder
    private func metricsMeters(_ metrics: InsightsHostMetrics) -> some View {
        let cpuPct = metrics.cpu?.used_percent
        let mem = metrics.memory
        let memPct: Double? = mem.flatMap { $0.total_bytes > 0 ? (Double($0.used_bytes) / Double($0.total_bytes)) * 100.0 : nil }
        let primaryDisk = metrics.disks.first
        let diskFreePct: Double? = primaryDisk.flatMap {
            $0.total_bytes > 0 ? (Double($0.available_bytes) / Double($0.total_bytes)) * 100.0 : nil
        }
        let diskUsedPct: Double? = diskFreePct.map { min(max(100.0 - $0, 0.0), 100.0) }

        ResourceMeterRow(
            label: "CPU",
            valueText: cpuPct.map { "\(Int($0.rounded()))%" } ?? "Unavailable",
            fraction: cpuPct.map { min(max($0 / 100.0, 0.0), 1.0) },
            alert: isCpuAlert(cpuPct)
        )
        ResourceMeterRow(
            label: "Memory",
            valueText: mem.map { formatMemoryRatio($0) } ?? "Unavailable",
            fraction: memPct.map { min(max($0 / 100.0, 0.0), 1.0) },
            alert: isMemoryAlert(mem)
        )
        ResourceMeterRow(
            label: primaryDisk?.label ?? "Disk",
            valueText: primaryDisk.map { "\(formatBytes($0.available_bytes)) free" } ?? "Unavailable",
            fraction: diskUsedPct.map { min(max($0 / 100.0, 0.0), 1.0) },
            alert: isDiskAlert(primaryDisk)
        )
    }

    private func agentsFooter(_ metrics: InsightsHostMetrics) -> some View {
        let activeCount = UInt64(metrics.agents.working) + UInt64(metrics.agents.waiting)
        let badgeBg = activeCount > 0 ? VerdeTheme.accent.opacity(0.16) : VerdeTheme.alternate
        let badgeFg = activeCount > 0 ? VerdeTheme.accent : VerdeTheme.muted
        let fetched = host.view?.metrics_fetched_at_ms ?? 0

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(agentSummaryText(metrics.agents))
                    .font(VerdeTheme.ui(12, bold: true))
                    .foregroundStyle(badgeFg)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(badgeBg, in: RoundedRectangle(cornerRadius: 6))
                Spacer(minLength: 4)
                if stale && fetched > 0 {
                    Text("Values from \(formatClockTime(fetched, calendar: calendar))")
                        .font(VerdeTheme.ui(12))
                        .foregroundStyle(VerdeTheme.subtle)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(agentSummaryText(metrics.agents))
                    .font(VerdeTheme.ui(12, bold: true))
                    .foregroundStyle(badgeFg)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(badgeBg, in: RoundedRectangle(cornerRadius: 6))
                if stale && fetched > 0 {
                    Text("Values from \(formatClockTime(fetched, calendar: calendar))")
                        .font(VerdeTheme.ui(12))
                        .foregroundStyle(VerdeTheme.subtle)
                }
            }
        }
    }
}

private struct ResourceMeterRow: View {
    let label: String
    let valueText: String
    let fraction: Double?
    let alert: Bool

    private var fillColor: Color {
        if fraction == nil { return VerdeTheme.mutedPanel }
        return alert ? VerdeTheme.danger : VerdeTheme.muted
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(label).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                    Spacer(minLength: 8)
                    Text(valueText)
                        .font(VerdeTheme.mono(12))
                        .foregroundStyle(alert ? VerdeTheme.danger : VerdeTheme.text)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(VerdeTheme.ui(13)).foregroundStyle(VerdeTheme.muted)
                    Text(valueText)
                        .font(VerdeTheme.mono(12))
                        .foregroundStyle(alert ? VerdeTheme.danger : VerdeTheme.text)
                }
            }
            Canvas { context, size in
                let track = RoundedRectangle(cornerRadius: 2).path(in: CGRect(origin: .zero, size: size))
                context.fill(track, with: .color(VerdeTheme.mutedPanel))
                if let fraction, fraction > 0 {
                    let w = max(2, size.width * min(max(fraction, 0), 1))
                    let fill = RoundedRectangle(cornerRadius: 2).path(in: CGRect(x: 0, y: 0, width: w, height: size.height))
                    context.fill(fill, with: .color(fillColor))
                }
            }
            .frame(height: 4)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(valueText)
    }
}

// MARK: - Machine drilldown

struct MachineDrilldownView: View {
    let model: InsightsModel
    let fallbackHost: HostInsightsItem
    let hosts: HostsModel
    var calendar: Calendar = .current
    var onOpenChats: ((String) -> Void)? = nil

    private var host: HostInsightsItem {
        model.hosts.first(where: { $0.hostId == fallbackHost.hostId }) ?? fallbackHost
    }

    var body: some View {
        let current = host
        let statusText = hostStateHeadline(
            state: current.metricsState,
            message: current.metricsMessage,
            lastOkMs: current.lastOkMs,
            nowMs: model.nowMs,
            calendar: calendar
        )
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(statusText)
                        .font(VerdeTheme.ui(14))
                        .foregroundStyle(VerdeTheme.muted)

                    if let metrics = current.view?.metrics {
                        DetailLine(label: "System", value: "\(metrics.os) · \(metrics.arch)")
                        if !metrics.server_version.isEmpty {
                            DetailLine(label: "Verde", value: metrics.server_version)
                        }
                        if let cpu = metrics.cpu {
                            DetailLine(label: "CPU", value: "\(Int(cpu.used_percent.rounded()))% across \(cpu.cores) cores")
                        }
                        if let memory = metrics.memory {
                            DetailLine(label: "Memory", value: formatMemoryRatio(memory, detail: true))
                        }
                        if !metrics.disks.isEmpty {
                            Divider().overlay(VerdeTheme.border)
                            Text("Disks")
                                .font(VerdeTheme.ui(14, bold: true))
                                .accessibilityAddTraits(.isHeader)
                            ForEach(metrics.disks, id: \.id) { disk in
                                DetailLine(
                                    label: disk.label,
                                    value: "\(formatBytes(disk.available_bytes)) free of \(formatBytes(disk.total_bytes))"
                                )
                            }
                        }
                        Divider().overlay(VerdeTheme.border)
                        Text("Agents")
                            .font(VerdeTheme.ui(14, bold: true))
                            .accessibilityAddTraits(.isHeader)
                        let unverified = metrics.agents.terminal_known ? "" : " (terminal liveness unverified)"
                        DetailLine(
                            label: "Active",
                            value: "\(metrics.agents.working) working · \(metrics.agents.waiting) waiting · \(metrics.agents.queued) queued\(unverified)"
                        )
                    }
                }
                .textSelection(.enabled)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))

                if let limits = current.view?.limits, !limits.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Plan limits on this machine")
                            .font(VerdeTheme.ui(14, bold: true))
                            .accessibilityAddTraits(.isHeader)
                        ForEach(Array(limits.enumerated()), id: \.offset) { _, provider in
                            let summary: String = {
                                if provider.status == "ok", !provider.windows.isEmpty {
                                    return provider.windows.map { "\($0.label): \(formatLeftLabel($0))" }.joined(separator: " · ")
                                }
                                return provider.message ?? provider.status
                            }()
                            DetailLine(label: provider.label, value: summary)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
                }

                if let measured = current.view?.measured, let range = current.view?.measured_range {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Measured usage (\(range))")
                            .font(VerdeTheme.ui(14, bold: true))
                            .accessibilityAddTraits(.isHeader)
                        DetailLine(label: "Tokens", value: formatTokens(totalTokens(measured.totals)))
                        DetailLine(label: "Turns", value: "\(measured.totals.turns_measured) of \(measured.totals.turns) reported tokens")
                        ForEach(Array(measured.totals.cost.enumerated()), id: \.offset) { _, cost in
                            DetailLine(
                                label: cost.basis == "reported" ? "Reported cost" : "Estimated cost",
                                value: formatMicros(cost.micros, currency: cost.currency)
                            )
                        }
                    }
                    .textSelection(.enabled)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
                }

                VStack(spacing: 10) {
                    if let onOpenChats {
                        Button("Open chats") { onOpenChats(current.hostId) }
                            .buttonStyle(PrimaryButtonStyle())
                            .accessibilityIdentifier("insights-drilldown-open-chats")
                    }
                    NavigationLink {
                        HostsScreenList(model: hosts)
                    } label: {
                        Text("Manage devices")
                    }
                    .buttonStyle(TonalButtonStyle())
                    .accessibilityIdentifier("insights-drilldown-manage-devices")
                }
            }
            .padding(16)
        }
        .refreshable {
            await model.refresh(parts: "all", force: true)
        }
        .modifier(ReadableListWidth())
        .background(VerdeTheme.background)
        .navigationTitle(current.label)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Usage tab

private struct UsageTabContent: View {
    let model: InsightsModel
    let calendar: Calendar

    private var viewModeBinding: Binding<UsageViewMode> {
        Binding(get: { model.filters.viewMode }, set: { model.selectViewMode($0) })
    }

    private var rangeBinding: Binding<UsageRangeOption> {
        Binding(get: { model.filters.range }, set: { model.selectRange($0) })
    }

    var body: some View {
        let overview = model.overview
        VStack(alignment: .leading, spacing: 14) {
            filterControls

            if let overview {
                let notices = overview.hosts.filter { hs in
                    let st = model.filters.viewMode == .limits ? hs.limits_state : hs.measured_state
                    return st != "ok"
                }
                if !notices.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(notices.enumerated()), id: \.offset) { _, hs in
                            let st = model.filters.viewMode == .limits ? hs.limits_state : hs.measured_state
                            let msg = model.filters.viewMode == .limits ? hs.limits_message : hs.measured_message
                            Text("\(hs.label): \(hostStateHeadline(state: st, message: msg, lastOkMs: hs.last_ok_ms, nowMs: model.nowMs, calendar: calendar))")
                                .font(VerdeTheme.ui(13))
                                .foregroundStyle(VerdeTheme.muted)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VerdeTheme.alternate, in: RoundedRectangle(cornerRadius: 10))
                }
            }

            if let err = model.mergeError {
                Text(err)
                    .font(VerdeTheme.ui(13))
                    .foregroundStyle(VerdeTheme.danger)
                    .textSelection(.enabled)
            }

            switch model.filters.viewMode {
            case .limits:
                LimitsSectionContent(
                    overview: overview,
                    nowMs: model.nowMs,
                    calendar: calendar,
                    onRefresh: { Task { await model.refresh(parts: "limits", force: true) } }
                )
            case .tokens:
                TokensSectionContent(overview: overview, nowMs: model.nowMs, calendar: calendar)
            case .cost:
                CostSectionContent(overview: overview, nowMs: model.nowMs, calendar: calendar)
            }
        }
    }

    private var filterControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    machineMenu
                    providerMenu
                }
            }

            Picker("Usage view", selection: viewModeBinding) {
                ForEach(UsageViewMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("insights-view-picker")

            if model.filters.viewMode != .limits {
                Picker("Time range", selection: rangeBinding) {
                    ForEach(UsageRangeOption.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("insights-range-picker")
            }
        }
    }

    private var machineMenu: some View {
        let selectedLabel = model.hosts.first(where: { $0.hostId == model.filters.machineHostId })?.label ?? "All machines"
        return Menu {
            Button {
                model.selectMachine(nil)
            } label: {
                if model.filters.machineHostId == nil {
                    Label("All machines", systemImage: "checkmark")
                } else {
                    Text("All machines")
                }
            }
            ForEach(model.hosts) { host in
                Button {
                    model.selectMachine(host.hostId)
                } label: {
                    if model.filters.machineHostId == host.hostId {
                        Label(host.label, systemImage: "checkmark")
                    } else {
                        Text(host.label)
                    }
                }
            }
        } label: {
            filterChipLabel(
                title: selectedLabel,
                selected: model.filters.machineHostId != nil,
                accessibility: "Machine filter: \(selectedLabel)"
            )
        }
        .hoverEffect()
        .accessibilityIdentifier("insights-filter-machine")
    }

    private var providerMenu: some View {
        let selectedLabel = model.filters.provider ?? "All providers"
        return Menu {
            Button {
                model.selectProvider(nil)
            } label: {
                if model.filters.provider == nil {
                    Label("All providers", systemImage: "checkmark")
                } else {
                    Text("All providers")
                }
            }
            ForEach(model.availableProviders, id: \.self) { provider in
                Button {
                    model.selectProvider(provider)
                } label: {
                    if model.filters.provider == provider {
                        Label(provider, systemImage: "checkmark")
                    } else {
                        Text(provider)
                    }
                }
            }
        } label: {
            filterChipLabel(
                title: selectedLabel,
                selected: model.filters.provider != nil,
                accessibility: "Provider filter: \(selectedLabel)"
            )
        }
        .hoverEffect()
        .accessibilityIdentifier("insights-filter-provider")
    }

    private func filterChipLabel(title: String, selected: Bool, accessibility: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(VerdeTheme.ui(13, bold: true))
                .foregroundStyle(selected ? VerdeTheme.accent : VerdeTheme.text)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(VerdeTheme.muted)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 34)
        .background(selected ? VerdeTheme.accent.opacity(0.14) : VerdeTheme.panel, in: Capsule())
        .overlay(Capsule().stroke(selected ? VerdeTheme.accent : VerdeTheme.border))
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityLabel(accessibility)
    }
}

// MARK: - Limits view

private struct LimitsSectionContent: View {
    let overview: InsightsUsageOverview?
    let nowMs: Int64
    let calendar: Calendar
    let onRefresh: () -> Void

    var body: some View {
        let limits = overview?.limits ?? []
        if limits.isEmpty {
            EmptyPanel(
                title: "No plan limits available",
                message: "Connect a machine with a signed-in provider to view rolling limit windows and reset times."
            )
        } else {
            let agenda = buildResetsAgenda(limits: limits, nowMs: nowMs, calendar: calendar)
            if !agenda.isEmpty {
                SectionTitle("Resets agenda")
                ResetsAgendaCard(groups: agenda)
            }

            SectionTitle("Plan limits")
            ForEach(limits, id: \.account_id) { account in
                AccountLimitCard(
                    account: account,
                    nowMs: nowMs,
                    calendar: calendar,
                    onRefresh: onRefresh
                )
            }
        }
    }
}

private struct ResetsAgendaCard: View {
    let groups: [ResetAgendaGroup]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(groups) { group in
                Text(group.title)
                    .font(VerdeTheme.ui(13, bold: true))
                    .foregroundStyle(VerdeTheme.muted)
                    .accessibilityAddTraits(.isHeader)
                ForEach(group.items) { item in
                    let valueParts = [item.leftLabel, item.usedLabel, "resets in \(item.countdownLabel)"].compactMap { $0 }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            Text("\(item.timeLabel) · \(item.providerLabel) \(item.windowLabel)")
                                .font(VerdeTheme.ui(13))
                                .foregroundStyle(VerdeTheme.text)
                            Spacer(minLength: 8)
                            Text(item.leftLabel)
                                .font(VerdeTheme.mono(12))
                                .foregroundStyle(insightsSeverityColor(item.severity))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(item.timeLabel) · \(item.providerLabel) \(item.windowLabel)")
                                .font(VerdeTheme.ui(13))
                                .foregroundStyle(VerdeTheme.text)
                            Text(item.leftLabel)
                                .font(VerdeTheme.mono(12))
                                .foregroundStyle(insightsSeverityColor(item.severity))
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(item.timeLabel), \(item.providerLabel) \(item.windowLabel)")
                    .accessibilityValue(valueParts.joined(separator: ", "))
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
        .accessibilityIdentifier("insights-resets-agenda")
    }
}

private struct AccountLimitCard: View {
    let account: InsightsMergedAccountLimit
    let nowMs: Int64
    let calendar: Calendar
    let onRefresh: () -> Void

    var body: some View {
        let titleParts = [account.label, account.plan].compactMap { s -> String? in
            guard let s, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return s
        }
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                ProviderGlyph(provider: account.provider)
                VStack(alignment: .leading, spacing: 2) {
                    Text(titleParts.joined(separator: " · "))
                        .font(VerdeTheme.ui(16, bold: true))
                        .foregroundStyle(VerdeTheme.text)
                    if !account.machine_labels.isEmpty {
                        Text(account.machine_labels.joined(separator: ", "))
                            .font(VerdeTheme.ui(13))
                            .foregroundStyle(VerdeTheme.muted)
                    }
                }
                Spacer(minLength: 4)
                if account.stale && account.fetched_at_ms > 0 {
                    Text("Stale · \(formatRelativeAge(timestampMs: account.fetched_at_ms, nowMs: nowMs))")
                        .font(VerdeTheme.ui(12))
                        .foregroundStyle(VerdeTheme.warning)
                }
            }

            if account.shared_uncertain {
                Text("May be the same account as another machine")
                    .font(VerdeTheme.ui(13))
                    .foregroundStyle(VerdeTheme.warning)
            }

            VStack(alignment: .leading, spacing: 10) {
                if account.status != "ok" {
                    Text(account.message ?? fallbackStatusMessage(account.status))
                        .font(VerdeTheme.ui(13))
                        .foregroundStyle(VerdeTheme.muted)
                } else if account.windows.isEmpty {
                    Text(account.message ?? "No active limit windows reported.")
                        .font(VerdeTheme.ui(13))
                        .foregroundStyle(VerdeTheme.muted)
                } else {
                    ForEach(account.windows, id: \.id) { window in
                        LimitWindowRow(
                            providerLabel: account.label,
                            window: window,
                            nowMs: nowMs,
                            calendar: calendar,
                            onRefresh: onRefresh
                        )
                    }
                    if let note = account.message, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(note)
                            .font(VerdeTheme.ui(13))
                            .foregroundStyle(VerdeTheme.muted)
                    }
                }

                if let credits = account.credits {
                    Divider().overlay(VerdeTheme.border)
                    AccountSpendBlock(credits: credits)
                }
            }
            .textSelection(.enabled)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
        .accessibilityIdentifier("insights-account-\(account.account_id)")
    }

    private func fallbackStatusMessage(_ status: String) -> String {
        switch status {
        case "not_signed_in": return "Not signed in"
        case "not_supported": return "Plan limits not supported for this provider"
        case "unavailable": return "No plan limits for this account"
        default: return "Couldn't read plan limits"
        }
    }
}

private struct LimitWindowRow: View {
    let providerLabel: String
    let window: InsightsUsageWindow
    let nowMs: Int64
    let calendar: Calendar
    let onRefresh: () -> Void

    var body: some View {
        let left = remainingPercent(window.used_percent)
        let leftText = formatLeftLabel(window)
        let usedText = formatUsedLabel(window)
        let pace = paceSentence(window)
        let severity = effectiveWindowSeverity(window)
        let resetText: String? = window.resets_at_ms.map { resetMs in
            if resetMs <= nowMs {
                return "reset due"
            }
            return "resets \(formatResetTime(resetMs, nowMs: nowMs, calendar: calendar)) (\(formatCountdown(resetsAtMs: resetMs, nowMs: nowMs)))"
        }
        let a11yValue = [leftText, usedText, resetText, pace].compactMap { $0 }.joined(separator: ", ")

        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text(window.label)
                            .font(VerdeTheme.ui(14, bold: true))
                            .foregroundStyle(VerdeTheme.text)
                        Spacer(minLength: 8)
                        Text(leftText)
                            .font(VerdeTheme.mono(13))
                            .foregroundStyle(insightsSeverityColor(severity))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(window.label)
                            .font(VerdeTheme.ui(14, bold: true))
                            .foregroundStyle(VerdeTheme.text)
                        Text(leftText)
                            .font(VerdeTheme.mono(13))
                            .foregroundStyle(insightsSeverityColor(severity))
                    }
                }

                if window.pace != "reset_due", let left {
                    let fillFraction = min(max(left / 100.0, 0.0), 1.0)
                    let evenLeftFraction: Double? = window.elapsed_percent.flatMap { elapsed in
                        guard elapsed.isFinite else { return nil }
                        return min(max((100.0 - elapsed) / 100.0, 0.0), 1.0)
                    }
                    let fillColor = insightsSeverityColor(severity)
                    Canvas { context, size in
                        let barTop = size.height * 0.2
                        let barHeight = size.height * 0.6
                        let trackRect = CGRect(x: 0, y: barTop, width: size.width, height: barHeight)
                        context.fill(RoundedRectangle(cornerRadius: 3).path(in: trackRect), with: .color(VerdeTheme.mutedPanel))
                        if fillFraction > 0 {
                            let fillRect = CGRect(x: 0, y: barTop, width: size.width * fillFraction, height: barHeight)
                            context.fill(RoundedRectangle(cornerRadius: 3).path(in: fillRect), with: .color(fillColor))
                        }
                        if let evenLeftFraction {
                            let x = size.width * evenLeftFraction
                            var tick = Path()
                            tick.move(to: CGPoint(x: x, y: 0))
                            tick.addLine(to: CGPoint(x: x, y: size.height))
                            context.stroke(tick, with: .color(VerdeTheme.text), lineWidth: 2)
                        }
                    }
                    .frame(height: 12)
                    .accessibilityHidden(true)
                }

                let sub = [pace, resetText].compactMap { $0 }.joined(separator: " · ")
                if !sub.isEmpty {
                    Text(sub)
                        .font(VerdeTheme.ui(12))
                        .foregroundStyle(VerdeTheme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(providerLabel) \(window.label)")
            .accessibilityValue(a11yValue)

            if window.pace == "reset_due" {
                Button("Refresh", action: onRefresh)
                    .font(VerdeTheme.ui(13, bold: true))
                    .foregroundStyle(VerdeTheme.accent)
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
                    .hoverEffect()
            }
        }
    }
}

private struct AccountSpendBlock: View {
    let credits: InsightsUsageCredits

    var body: some View {
        let detail: String = {
            var parts: [String] = []
            if credits.unlimited { parts.append("Unlimited") }
            if let used = credits.used {
                let cur = credits.currency ?? ""
                let lim = credits.limit.map { " / \(formatMajorCurrency($0, currency: cur))" } ?? ""
                parts.append("Used \(formatMajorCurrency(used, currency: cur))\(lim)")
            }
            if let balance = credits.balance {
                parts.append("Balance \(formatMajorCurrency(balance, currency: credits.currency ?? ""))")
            }
            if let note = credits.note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append(note)
            }
            return parts.joined(separator: " · ")
        }()

        VStack(alignment: .leading, spacing: 4) {
            Text("Account spend")
                .font(VerdeTheme.ui(13, bold: true))
                .foregroundStyle(VerdeTheme.muted)
                .accessibilityAddTraits(.isHeader)
            Text(detail.isEmpty ? credits.label : "\(credits.label): \(detail)")
                .font(VerdeTheme.ui(13))
                .foregroundStyle(VerdeTheme.text)
        }
    }
}

// MARK: - Tokens view

private struct TokensSectionContent: View {
    let overview: InsightsUsageOverview?
    let nowMs: Int64
    let calendar: Calendar

    var body: some View {
        let measured = overview?.measured
        let sinceLabel = formatSinceDate(measured?.since_ms ?? 0, nowMs: nowMs, calendar: calendar)
        let footnote = "Measured since \(sinceLabel) · Terminal sessions aren't included."

        if let measured, measured.totals.turns > 0 {
            VStack(alignment: .leading, spacing: 10) {
                Text("Total tokens")
                    .font(VerdeTheme.ui(13, bold: true))
                    .foregroundStyle(VerdeTheme.muted)
                Text(formatTokens(totalTokens(measured.totals)))
                    .font(VerdeTheme.mono(26))
                    .foregroundStyle(VerdeTheme.text)
                let partialSuffix = measured.totals.turns_partial > 0 ? " (\(measured.totals.turns_partial) partial)" : ""
                Text("\(measured.totals.turns_measured) of \(measured.totals.turns) turns reported tokens\(partialSuffix)")
                    .font(VerdeTheme.ui(13))
                    .foregroundStyle(VerdeTheme.muted)
                Divider().overlay(VerdeTheme.border)
                DetailLine(label: "Input", value: formatTokens(measured.totals.input))
                DetailLine(label: "Output", value: formatTokens(measured.totals.output))
                if measured.totals.cache_read > 0 {
                    DetailLine(label: "Cache read", value: formatTokens(measured.totals.cache_read))
                }
                if measured.totals.cache_write > 0 {
                    DetailLine(label: "Cache write", value: formatTokens(measured.totals.cache_write))
                }
                if measured.totals.reasoning > 0 {
                    DetailLine(label: "Reasoning (in output)", value: formatTokens(measured.totals.reasoning))
                }
                Text(footnote)
                    .font(VerdeTheme.ui(12))
                    .foregroundStyle(VerdeTheme.subtle)
            }
            .textSelection(.enabled)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))

            if !measured.series.isEmpty {
                SeriesBarsCard(series: measured.series, costMode: false)
            }

            if !measured.by_provider.isEmpty {
                BreakdownCard(
                    title: "By provider",
                    rows: measured.by_provider.map { ($0.provider, "\(formatTokens(totalTokens($0.totals))) (\($0.totals.turns) turns)") }
                )
            }

            if !measured.by_model.isEmpty {
                BreakdownCard(
                    title: "By model",
                    rows: measured.by_model.map { ("\($0.provider) · \($0.model)", formatTokens(totalTokens($0.totals))) }
                )
            }

            if !measured.by_machine.isEmpty {
                BreakdownCard(
                    title: "By machine",
                    rows: measured.by_machine.map { ($0.label, formatTokens(totalTokens($0.totals))) }
                )
            }
        } else {
            EmptyPanel(title: "Nothing measured yet", message: footnote)
        }
    }
}

// MARK: - Cost view

private struct CostSectionContent: View {
    let overview: InsightsUsageOverview?
    let nowMs: Int64
    let calendar: Calendar

    var body: some View {
        let measured = overview?.measured
        let sinceLabel = formatSinceDate(measured?.since_ms ?? 0, nowMs: nowMs, calendar: calendar)
        let footnote = "Measured since \(sinceLabel) · Terminal sessions aren't included."

        if let measured, measured.totals.turns > 0 {
            let reported = measured.totals.cost.filter { $0.basis == "reported" }
            let estimated = measured.totals.cost.filter { $0.basis == "estimated" }
            let turnsWithoutCost = measured.totals.turns >= measured.totals.turns_with_cost
                ? (measured.totals.turns - measured.totals.turns_with_cost) : 0

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Measured cost")
                        .font(VerdeTheme.ui(13, bold: true))
                        .foregroundStyle(VerdeTheme.muted)
                    Spacer(minLength: 8)
                    Text("Not a bill")
                        .font(VerdeTheme.ui(11, bold: true))
                        .foregroundStyle(VerdeTheme.warning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(VerdeTheme.warning.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                }

                if reported.isEmpty && estimated.isEmpty {
                    Text("No cost reported")
                        .font(VerdeTheme.ui(16, bold: true))
                        .foregroundStyle(VerdeTheme.text)
                } else {
                    if !reported.isEmpty {
                        DetailLine(
                            label: "Reported",
                            value: reported.map { formatMicros($0.micros, currency: $0.currency) }.joined(separator: " + ")
                        )
                    }
                    if !estimated.isEmpty {
                        DetailLine(
                            label: "Estimated",
                            value: estimated.map { formatMicros($0.micros, currency: $0.currency) }.joined(separator: " + ")
                        )
                    }
                }

                if turnsWithoutCost > 0 {
                    Text("\(turnsWithoutCost) of \(measured.totals.turns) turns have no cost")
                        .font(VerdeTheme.ui(13))
                        .foregroundStyle(VerdeTheme.muted)
                }
                Text(footnote)
                    .font(VerdeTheme.ui(12))
                    .foregroundStyle(VerdeTheme.subtle)
            }
            .textSelection(.enabled)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
            .accessibilityIdentifier("insights-cost-summary")

            if measured.series.contains(where: { $0.cost_estimated_micros > 0 || $0.cost_reported_micros > 0 }) {
                SeriesBarsCard(series: measured.series, costMode: true)
            }

            if !measured.by_provider.isEmpty {
                BreakdownCard(
                    title: "By provider",
                    rows: measured.by_provider.map { ($0.provider, formatSeparateCosts($0.totals.cost)) }
                )
            }

            if !measured.by_model.isEmpty {
                BreakdownCard(
                    title: "By model",
                    rows: measured.by_model.map { ("\($0.provider) · \($0.model)", formatSeparateCosts($0.totals.cost)) }
                )
            }

            if !measured.by_machine.isEmpty {
                BreakdownCard(
                    title: "By machine",
                    rows: measured.by_machine.map { ($0.label, formatSeparateCosts($0.totals.cost)) }
                )
            }

            let accountsWithCredits = (overview?.limits ?? []).filter { $0.credits != nil }
            if !accountsWithCredits.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Account spend")
                        .font(VerdeTheme.ui(14, bold: true))
                        .accessibilityAddTraits(.isHeader)
                    ForEach(accountsWithCredits, id: \.account_id) { acct in
                        if let credits = acct.credits {
                            AccountSpendBlock(credits: credits)
                        }
                    }
                }
                .textSelection(.enabled)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
            }
        } else {
            EmptyPanel(title: "Nothing measured yet", message: "Not a bill. \(footnote)")
        }
    }
}

// MARK: - Shared visual blocks

private struct SeriesBarsCard: View {
    let series: [InsightsUsageSeriesPoint]
    let costMode: Bool

    var body: some View {
        let providers = Array(Set(series.map(\.provider))).sorted()
        let grouped = Dictionary(grouping: series, by: \.start_ms)
        let sortedKeys = grouped.keys.sorted()
        let maxValue = sortedKeys.compactMap { key -> Double? in
            let pts = grouped[key] ?? []
            return pts.reduce(0.0) { acc, pt in acc + pointValue(pt) }
        }.max() ?? 0.0

        if maxValue > 0 {
            let palette: [Color] = [VerdeTheme.accent, VerdeTheme.warning, VerdeTheme.heading1, VerdeTheme.diffAdd, VerdeTheme.subtle]
            let colorFor: (String) -> Color = { provider in
                let idx = providers.firstIndex(of: provider) ?? 0
                return palette[idx % palette.count]
            }

            VStack(alignment: .leading, spacing: 10) {
                Text(costMode ? "Cost over time" : "Tokens over time")
                    .font(VerdeTheme.ui(14, bold: true))
                    .accessibilityAddTraits(.isHeader)

                HStack(alignment: .bottom, spacing: 4) {
                    ForEach(sortedKeys, id: \.self) { key in
                        let pts = (grouped[key] ?? []).sorted { $0.provider < $1.provider }
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            ForEach(Array(pts.enumerated()), id: \.offset) { _, pt in
                                let fraction = min(max(pointValue(pt) / maxValue, 0.0), 1.0)
                                if fraction > 0.01 {
                                    Rectangle()
                                        .fill(colorFor(pt.provider))
                                        .frame(height: max(2, CGFloat(fraction) * 72))
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: 72)
                    }
                }
                .frame(height: 72)
                .accessibilityHidden(true)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(providers, id: \.self) { provider in
                            HStack(spacing: 5) {
                                Circle().fill(colorFor(provider)).frame(width: 8, height: 8).accessibilityHidden(true)
                                Text(provider).font(VerdeTheme.ui(12)).foregroundStyle(VerdeTheme.muted)
                            }
                        }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
            .accessibilityElement(children: .combine)
        }
    }

    private func pointValue(_ pt: InsightsUsageSeriesPoint) -> Double {
        if costMode {
            return Double(max(0, pt.cost_estimated_micros) + max(0, pt.cost_reported_micros))
        }
        return Double(pt.tokens)
    }
}

private struct BreakdownCard: View {
    let title: String
    let rows: [(String, String)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(VerdeTheme.ui(14, bold: true))
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                DetailLine(label: row.0, value: row.1, monoValue: true)
            }
        }
        .textSelection(.enabled)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
    }
}

private struct DetailLine: View {
    let label: String
    let value: String
    var monoValue = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                Text(label)
                    .font(VerdeTheme.ui(13))
                    .foregroundStyle(VerdeTheme.muted)
                Spacer(minLength: 8)
                Text(value)
                    .font(monoValue ? VerdeTheme.mono(12) : VerdeTheme.ui(13))
                    .foregroundStyle(VerdeTheme.text)
                    .multilineTextAlignment(.trailing)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(VerdeTheme.ui(13))
                    .foregroundStyle(VerdeTheme.muted)
                Text(value)
                    .font(monoValue ? VerdeTheme.mono(12) : VerdeTheme.ui(13))
                    .foregroundStyle(VerdeTheme.text)
            }
        }
    }
}

private struct EmptyPanel: View {
    let title: String
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(VerdeTheme.ui(16, bold: true))
                .foregroundStyle(VerdeTheme.text)
            Text(message)
                .font(VerdeTheme.ui(13))
                .foregroundStyle(VerdeTheme.muted)
        }
        .textSelection(.enabled)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VerdeTheme.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(VerdeTheme.border))
    }
}

private func insightsSeverityColor(_ severity: String) -> Color {
    switch severity {
    case "critical": return VerdeTheme.danger
    case "warning": return VerdeTheme.warning
    default: return VerdeTheme.accent
    }
}
