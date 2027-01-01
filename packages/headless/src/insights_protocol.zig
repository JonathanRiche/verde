//! Read-only Machines and Usage protocol DTOs (`host.metrics`, `usage.summary`,
//! `machines.overview`, `usage.overview`).
//!
//! Per-host methods (`host.metrics`, `usage.summary`) answer strictly about the
//! host receiving the request and require `runtime:read` when paired. Fleet
//! methods (`machines.overview`, `usage.overview`) run only on the owner's
//! local daemon and are intentionally absent from `PAIRED_RPC_METHODS`.
//!
//! Strings are used for state and basis enums on the wire so older clients
//! tolerate newer values without JSON decode failure.

const std = @import("std");
const providers_protocol = @import("providers_protocol.zig");

pub const METHOD_HOST_METRICS: []const u8 = "host.metrics";
pub const METHOD_USAGE_SUMMARY: []const u8 = "usage.summary";
pub const METHOD_MACHINES_OVERVIEW: []const u8 = "machines.overview";
pub const METHOD_USAGE_OVERVIEW: []const u8 = "usage.overview";

pub const HOST_METRICS_CAPABILITY: []const u8 = "host.metrics.v1";
pub const USAGE_SUMMARY_CAPABILITY: []const u8 = "usage.summary.v1";
pub const FLEET_OVERVIEW_CAPABILITY: []const u8 = "fleet.overview.v1";

pub const MAX_WAIT_MS: u32 = 10_000;
pub const MAX_MODEL_ROWS: usize = 50;

pub const HostState = struct {
    pub const ok = "ok";
    pub const connecting = "connecting";
    pub const offline = "offline";
    pub const unresponsive = "unresponsive";
    pub const access_revoked = "access_revoked";
    pub const identity_changed = "identity_changed";
    pub const no_permission = "no_permission";
    pub const needs_update = "needs_update";
    pub const needs_app = "needs_app";
};

pub const CostBasis = struct {
    pub const reported = "reported";
    pub const estimated = "estimated";
    pub const unavailable = "unavailable";
};

pub const UsageRange = struct {
    pub const h24 = "24h";
    pub const d7 = "7d";
    pub const d30 = "30d";
    pub const all = "all";
};

pub const UsageParts = struct {
    pub const limits = "limits";
    pub const measured = "measured";
    pub const both = "both";
};

pub const PaceStatus = struct {
    pub const on_pace = "on_pace";
    pub const ahead = "ahead";
    pub const under = "under";
    pub const just_started = "just_started";
    pub const reset_due = "reset_due";
};

/// Named empty request object for `host.metrics`.
pub const HostMetricsRequest = struct {};

pub const CpuMetrics = struct {
    used_percent: f64,
    cores: u32,
};

pub const MemoryMetrics = struct {
    used_bytes: u64,
    total_bytes: u64,
    available_bytes: ?u64 = null,
    /// True when constrained by a cgroup / container memory limit.
    limited: bool = false,
};

pub const DiskMetrics = struct {
    id: []const u8,
    /// Human label such as "Home" or "System"; never exposes raw paths.
    label: []const u8,
    available_bytes: u64,
    total_bytes: u64,
};

pub const AgentCounts = struct {
    working: u32 = 0,
    waiting: u32 = 0,
    queued: u32 = 0,
    /// False when terminal foreground agent liveness cannot be verified on this OS.
    terminal_known: bool = true,
};

pub const HostMetrics = struct {
    runtime_id: []const u8,
    sampled_at_ms: i64,
    os: []const u8,
    arch: []const u8,
    server_version: []const u8 = "",
    cpu: ?CpuMetrics = null,
    memory: ?MemoryMetrics = null,
    disks: []const DiskMetrics = &.{},
    agents: AgentCounts = .{},
};

pub const UsageSummaryRequest = struct {
    range: []const u8 = UsageRange.d7,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    /// Client local timezone offset from UTC in minutes to align daily buckets.
    tz_offset_min: i32 = 0,
};

/// Monetary spend grouped strictly by basis (`reported` vs `estimated`) and currency.
pub const CostAmount = struct {
    basis: []const u8,
    currency: []const u8,
    /// Micro-units of `currency` (e.g. 1_000_000 = $1.00 USD).
    micros: i64,
};

pub const UsageTotals = struct {
    turns: u64 = 0,
    turns_measured: u64 = 0,
    turns_partial: u64 = 0,
    turns_with_cost: u64 = 0,
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    reasoning: u64 = 0,
    cost: []const CostAmount = &.{},

    pub fn totalTokens(self: UsageTotals) u64 {
        return self.input +| self.output +| self.cache_read +| self.cache_write;
    }
};

pub const ModelUsageRow = struct {
    provider: []const u8,
    model: []const u8,
    totals: UsageTotals = .{},
};

pub const UsageSeriesPoint = struct {
    start_ms: i64,
    provider: []const u8,
    tokens: u64 = 0,
    cost_estimated_micros: i64 = 0,
    cost_reported_micros: i64 = 0,
};

pub const UsageSummaryResult = struct {
    runtime_id: []const u8,
    generated_at_ms: i64,
    since_ms: i64,
    from_ms: ?i64 = null,
    to_ms: i64,
    totals: UsageTotals = .{},
    /// Per-provider totals with exact deduplicated turn counts across multi-model turns.
    by_provider: []const ProviderUsageRow = &.{},
    models: []const ModelUsageRow = &.{},
    series: []const UsageSeriesPoint = &.{},
};

pub const MachinesOverviewRequest = struct {
    refresh: bool = false,
    wait_ms: u32 = 0,
    /// Optional runtime_id allowlist; empty means all visible hosts.
    hosts: []const []const u8 = &.{},
    caller_token: ?[]const u8 = null,
};

pub const MachineOverviewRow = struct {
    runtime_id: ?[]const u8 = null,
    profile_id: ?[]const u8 = null,
    label: []const u8,
    local: bool = false,
    state: []const u8,
    message: ?[]const u8 = null,
    last_ok_ms: ?i64 = null,
    sampled_at_ms: ?i64 = null,
    stale: bool = false,
    pending: bool = false,
    metrics: ?HostMetrics = null,
};

pub const MachinesOverviewResult = struct {
    generated_at_ms: i64,
    restricted: bool = false,
    hosts: []const MachineOverviewRow = &.{},
};

pub const UsageOverviewRequest = struct {
    refresh: bool = false,
    wait_ms: u32 = 0,
    hosts: []const []const u8 = &.{},
    range: []const u8 = UsageRange.d7,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    tz_offset_min: i32 = 0,
    parts: []const u8 = UsageParts.both,
    caller_token: ?[]const u8 = null,
};

/// One deduplicated account (or one per-machine row when account identity is unknown).
pub const MergedAccountLimit = struct {
    /// Display-safe ordinal such as "claude-1"; never contains raw hashes or emails.
    account_id: []const u8,
    provider: []const u8,
    label: []const u8,
    status: []const u8,
    message: ?[]const u8 = null,
    plan: ?[]const u8 = null,
    windows: []const providers_protocol.UsageWindow = &.{},
    credits: ?providers_protocol.UsageCredits = null,
    fetched_at_ms: i64 = 0,
    stale: bool = false,
    /// True when account identity is unavailable and another machine also reports this provider.
    shared_uncertain: bool = false,
    machines: []const []const u8 = &.{},
    machine_labels: []const []const u8 = &.{},
};

pub const ProviderUsageRow = struct {
    provider: []const u8,
    totals: UsageTotals = .{},
};

pub const MachineUsageRow = struct {
    runtime_id: []const u8,
    label: []const u8,
    local: bool = false,
    totals: UsageTotals = .{},
};

pub const MeasuredOverview = struct {
    since_ms: i64 = 0,
    from_ms: ?i64 = null,
    to_ms: i64 = 0,
    hosts_reporting: u32 = 0,
    hosts_total: u32 = 0,
    totals: UsageTotals = .{},
    by_provider: []const ProviderUsageRow = &.{},
    by_model: []const ModelUsageRow = &.{},
    by_machine: []const MachineUsageRow = &.{},
    series: []const UsageSeriesPoint = &.{},
};

pub const UsageOverviewHostStatus = struct {
    runtime_id: ?[]const u8 = null,
    profile_id: ?[]const u8 = null,
    label: []const u8,
    local: bool = false,
    limits_state: []const u8,
    limits_message: ?[]const u8 = null,
    limits_pending: bool = false,
    limits_stale: bool = false,
    measured_state: []const u8,
    measured_message: ?[]const u8 = null,
    measured_pending: bool = false,
    measured_stale: bool = false,
    last_ok_ms: ?i64 = null,
};

pub const UsageOverviewResult = struct {
    generated_at_ms: i64,
    restricted: bool = false,
    range: []const u8 = UsageRange.d7,
    hosts: []const UsageOverviewHostStatus = &.{},
    limits: []const MergedAccountLimit = &.{},
    measured: MeasuredOverview = .{},
};

test "insights DTOs round-trip and tolerate missing and unknown fields" {
    const allocator = std.testing.allocator;
    const raw =
        \\{
        \\  "runtime_id": "rt-local",
        \\  "sampled_at_ms": 1700000000000,
        \\  "os": "linux",
        \\  "arch": "x86_64",
        \\  "cpu": {"used_percent": 31.5, "cores": 16, "future_field": true},
        \\  "memory": {"used_bytes": 1200, "total_bytes": 2400},
        \\  "disks": [{"id": "home", "label": "Home", "available_bytes": 500, "total_bytes": 1000}],
        \\  "agents": {"working": 2, "waiting": 1, "queued": 0, "terminal_known": true},
        \\  "extra_future": "ignored"
        \\}
    ;
    var parsed = try std.json.parseFromSlice(HostMetrics, allocator, raw, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("rt-local", parsed.value.runtime_id);
    try std.testing.expectEqual(@as(u32, 16), parsed.value.cpu.?.cores);
    try std.testing.expectEqual(@as(?u64, null), parsed.value.memory.?.available_bytes);
    try std.testing.expect(!parsed.value.memory.?.limited);
    try std.testing.expectEqual(@as(u32, 2), parsed.value.agents.working);

    // Minimal payload with null optional hardware fields decodes cleanly.
    var minimal = try std.json.parseFromSlice(HostMetrics, allocator,
        \\{"runtime_id":"rt-2","sampled_at_ms":42,"os":"macos","arch":"aarch64"}
    , .{ .ignore_unknown_fields = true });
    defer minimal.deinit();
    try std.testing.expect(minimal.value.cpu == null);
    try std.testing.expect(minimal.value.memory == null);
    try std.testing.expectEqual(@as(usize, 0), minimal.value.disks.len);
}
