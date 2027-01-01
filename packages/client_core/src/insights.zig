//! Per-host Machines & Usage insights for the `insights` selector.
//!
//! Fetches read-only host metrics (`host.metrics`), plan limits (`providers.usage`),
//! and local measured usage (`usage.summary`) strictly from this host handle.
//! Never calls fleet overview methods (`machines.overview`, `usage.overview`).
//! Sans-IO: all requests are owned `/api/rpc` effects and timestamps come from
//! host responses or `wall_time_ms`.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const clone = @import("state_clone.zig");
const add = @import("chat_catalogs.zig").append;
const headless = @import("headless");
const ip = headless.insights_protocol;
const pp = headless.providers_protocol;
const A = std.mem.Allocator;
const V = std.json.Value;
const E = h.ApiError;
const eq = h.eq;

pub const METRICS_TIMEOUT_MS: u32 = 5_000;
pub const SUMMARY_TIMEOUT_MS: u32 = 6_000;
pub const LIMITS_TIMEOUT_MS: u32 = 20_000;

const MAX_FILTER_BYTES: usize = 128;
const MAX_INTENTS: usize = 16;

const BIT_METRICS: u8 = 1;
const BIT_LIMITS: u8 = 2;
const BIT_MEASURED: u8 = 4;

pub const Supported = struct {
    metrics: bool = false,
    limits: bool = false,
    measured: bool = false,
};

pub const View = struct {
    supported: Supported = .{},
    can_read: bool = false,
    metrics: ?ip.HostMetrics = null,
    metrics_fetched_at_ms: i64 = 0,
    metrics_stale: bool = false,
    metrics_pending: bool = false,
    metrics_failure: ?h.LocalError = null,
    limits: []const pp.ProviderUsage = &.{},
    limits_fetched_at_ms: i64 = 0,
    limits_stale: bool = false,
    limits_pending: bool = false,
    limits_failure: ?h.LocalError = null,
    measured: ?ip.UsageSummaryResult = null,
    measured_fetched_at_ms: i64 = 0,
    measured_stale: bool = false,
    measured_pending: bool = false,
    measured_failure: ?h.LocalError = null,
    measured_range: []const u8 = ip.UsageRange.d7,
    measured_provider: ?[]const u8 = null,
    measured_model: ?[]const u8 = null,
};

const PendingIntent = struct {
    intent_id: []const u8,
    waiting_mask: u8,
    had_success: bool = false,
    had_error: ?h.LocalError = null,
};

pub const State = struct {
    view: View = .{},
    metrics_rpc_id: ?u64 = null,
    limits_rpc_id: ?u64 = null,
    measured_rpc_id: ?u64 = null,
    measured_tz_offset_min: i32 = 0,
    metrics_unsupported: bool = false,
    limits_unsupported: bool = false,
    measured_unsupported: bool = false,
    intents: []const PendingIntent = &.{},
};

const Refresh = struct {
    parts: []const u8 = "all",
    range: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    tz_offset_min: ?i32 = null,
    refresh: bool = false,
};

pub fn owns(tag: []const u8) bool {
    return eq(tag, "insights_refresh");
}

pub fn receiptFields(context: []const u8) ?[]const u8 {
    if (eq(context, "insights_refresh")) return "parts range provider model tz_offset_min refresh";
    return null;
}

pub fn validate(a: A, tag: []const u8, event: V) E!void {
    if (eq(tag, "insights_refresh")) {
        _ = try h.decode(Refresh, a, event);
    }
}

pub fn intent(tx: *h.Transaction, tag: []const u8, event: V) E!void {
    if (!owns(tag)) return;
    const a = tx.allocator();
    const id = try h.string(event, "intent_id");
    const r = try h.decode(Refresh, a, event);

    const want_metrics = eq(r.parts, "all") or eq(r.parts, "metrics");
    const want_limits = eq(r.parts, "all") or eq(r.parts, "limits");
    const want_measured = eq(r.parts, "all") or eq(r.parts, "measured");
    if (!want_metrics and !want_limits and !want_measured) {
        return receipt(tx, id, "failed", failure("invalid_parts", "Choose metrics, limits, measured, or all."));
    }
    if (r.range) |rng| {
        if (!validRange(rng)) return receipt(tx, id, "failed", failure("invalid_range", "Choose 24h, 7d, 30d, or all."));
    }
    const provider = normalizeOptional(r.provider);
    if (provider) |p| if (!validFilter(p)) return receipt(tx, id, "failed", failure("invalid_provider", "Provider filter is invalid."));
    const model = normalizeOptional(r.model);
    if (model) |m| if (!validFilter(m)) return receipt(tx, id, "failed", failure("invalid_model", "Model filter is invalid."));
    if (r.tz_offset_min) |tz| {
        if (tz < -840 or tz > 840) return receipt(tx, id, "failed", failure("invalid_tz_offset", "Timezone offset is out of range."));
    }

    const s = &tx.state.insights;
    if (!online(&tx.state)) {
        markCachedStale(s, tx);
        return receipt(tx, id, "failed", failure("offline", "Connect to the host first."));
    }
    if (!scoped(&tx.state, "runtime:read")) {
        return receipt(tx, id, "failed", failure("insufficient_scope", "This pairing can't read machine status."));
    }

    const sup = computeSupported(&tx.state);
    var any_supported = false;
    var wait_mask: u8 = 0;

    if (want_metrics and sup.metrics) {
        any_supported = true;
        if (s.metrics_rpc_id == null) {
            s.metrics_rpc_id = try rpc.request(tx, "host.metrics", .{}, .{
                .mutation = false,
                .intent_id = "@insights",
                .timeout_ms = METRICS_TIMEOUT_MS,
            });
            s.view.metrics_pending = true;
            tx.changed = true;
            wait_mask |= BIT_METRICS;
        }
    }

    if (want_limits and sup.limits) {
        any_supported = true;
        if (s.limits_rpc_id == null) {
            s.limits_rpc_id = try rpc.request(tx, "providers.usage", .{ .refresh = r.refresh }, .{
                .mutation = false,
                .intent_id = "@insights",
                .timeout_ms = LIMITS_TIMEOUT_MS,
            });
            s.view.limits_pending = true;
            tx.changed = true;
            wait_mask |= BIT_LIMITS;
        }
    }

    if (want_measured and sup.measured) {
        any_supported = true;
        const next_range = r.range orelse s.view.measured_range;
        const next_tz = r.tz_offset_min orelse s.measured_tz_offset_min;
        const same_filter = eq(s.view.measured_range, next_range) and
            sameOptional(s.view.measured_provider, provider) and
            sameOptional(s.view.measured_model, model) and
            s.measured_tz_offset_min == next_tz;

        if (s.measured_rpc_id == null or !same_filter) {
            if (s.measured_rpc_id) |old_id| {
                try tx.cancelRpc(old_id);
                s.measured_rpc_id = null;
                try resolveBit(tx, BIT_MEASURED, true, null);
            }
            if (!same_filter) {
                s.view.measured = null;
                s.view.measured_fetched_at_ms = 0;
                s.view.measured_stale = false;
                s.view.measured_failure = null;
            }
            var params: std.json.ObjectMap = .empty;
            try params.put(a, "range", .{ .string = next_range });
            try params.put(a, "tz_offset_min", .{ .integer = next_tz });
            if (provider) |p| try params.put(a, "provider", .{ .string = p });
            if (model) |m| try params.put(a, "model", .{ .string = m });
            s.measured_rpc_id = try rpc.request(tx, "usage.summary", V{ .object = params }, .{
                .mutation = false,
                .intent_id = "@insights",
                .timeout_ms = SUMMARY_TIMEOUT_MS,
            });
            s.view.measured_range = next_range;
            s.view.measured_provider = provider;
            s.view.measured_model = model;
            s.measured_tz_offset_min = next_tz;
            s.view.measured_pending = true;
            tx.changed = true;
            wait_mask |= BIT_MEASURED;
        }
    }

    if (!any_supported) {
        return receipt(tx, id, "failed", failure("unsupported", "Update Verde on this machine."));
    }
    if (wait_mask == 0) {
        // Every requested supported part is already in flight with identical parameters.
        return receipt(tx, id, "succeeded", null);
    }

    if (s.intents.len >= MAX_INTENTS) {
        receipt(tx, s.intents[0].intent_id, "succeeded", null);
        s.intents = s.intents[1..];
    }
    try add(PendingIntent, a, &s.intents, .{ .intent_id = id, .waiting_mask = wait_mask });
    receipt(tx, id, "pending", null);
}

/// Drains `@insights` RPC outcomes.
pub fn pump(tx: *h.Transaction) E!void {
    const s = &tx.state.insights;
    const a = tx.allocator();
    const count = tx.state.rpc.results.len;
    for (0..count) |_| {
        const result = rpc.takeResult(tx).?;
        if (result.intent_id == null or !eq(result.intent_id.?, "@insights")) {
            try add(rpc.Result, a, &tx.state.rpc.results, result);
            continue;
        }
        tx.changed = true;
        if (s.metrics_rpc_id != null and s.metrics_rpc_id.? == result.id) {
            s.metrics_rpc_id = null;
            s.view.metrics_pending = false;
            try handleMetricsResult(tx, result);
        } else if (s.limits_rpc_id != null and s.limits_rpc_id.? == result.id) {
            s.limits_rpc_id = null;
            s.view.limits_pending = false;
            try handleLimitsResult(tx, result);
        } else if (s.measured_rpc_id != null and s.measured_rpc_id.? == result.id) {
            s.measured_rpc_id = null;
            s.view.measured_pending = false;
            try handleMeasuredResult(tx, result);
        }
    }
}

/// Clears data on sign-out/forget, resets unsupported overrides on handshake,
/// and marks cached views stale when disconnected.
pub fn observe(tx: *h.Transaction) void {
    const s = &tx.state.insights;
    if (tx.state.auth.credential == null) {
        if (hasAnyState(s)) {
            tx.state.insights = .{};
            tx.changed = true;
        }
        return;
    }
    if (tx.state.rpc.phase == .handshaking) {
        if (s.metrics_unsupported or s.limits_unsupported or s.measured_unsupported) {
            s.metrics_unsupported = false;
            s.limits_unsupported = false;
            s.measured_unsupported = false;
            tx.changed = true;
        }
    }
    if (!online(&tx.state) or tx.state.stale) {
        markCachedStale(s, tx);
    }
}

pub fn query(a: A, state: *const h.State, selector: []const u8) E!?V {
    if (!eq(selector, "insights")) return null;
    const view = effectiveView(state);
    return try h.parseLimit(a, try h.encode(a, view), h.MAX_HTTP_INPUT);
}

pub fn scopes(before: *const h.State, after: *const h.State, host_changed: bool) []const []const u8 {
    if (host_changed or !clone.equal(View, effectiveView(before), effectiveView(after))) return &.{"insights"};
    return &.{};
}

pub fn effectiveView(state: *const h.State) View {
    var view = state.insights.view;
    view.supported = computeSupported(state);
    view.can_read = scoped(state, "runtime:read");
    if (!online(state) or state.stale) {
        if (view.metrics != null or view.metrics_fetched_at_ms > 0) view.metrics_stale = true;
        if (view.limits.len > 0 or view.limits_fetched_at_ms > 0) view.limits_stale = true;
        if (view.measured != null or view.measured_fetched_at_ms > 0) view.measured_stale = true;
    }
    return view;
}

fn handleMetricsResult(tx: *h.Transaction, result: rpc.Result) E!void {
    const s = &tx.state.insights;
    if (result.@"error") |e| {
        if (isUnsupported(e)) s.metrics_unsupported = true;
        const err = named(e, "machine metrics");
        s.view.metrics_failure = err;
        if (s.view.metrics != null or s.view.metrics_fetched_at_ms > 0) s.view.metrics_stale = true;
        return resolveBit(tx, BIT_METRICS, false, err);
    }
    const v = result.value orelse .null;
    var parsed = std.json.parseFromValueLeaky(ip.HostMetrics, tx.allocator(), v, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const local = failure("invalid_metrics", "The host returned unreadable machine metrics.");
            s.view.metrics_failure = local;
            if (s.view.metrics != null or s.view.metrics_fetched_at_ms > 0) s.view.metrics_stale = true;
            return resolveBit(tx, BIT_METRICS, false, local);
        },
    };
    if (parsed.cpu) |cpu| {
        if (!std.math.isFinite(cpu.used_percent)) {
            parsed.cpu = null;
        } else {
            parsed.cpu = .{
                .used_percent = std.math.clamp(cpu.used_percent, 0.0, 100.0),
                .cores = cpu.cores,
            };
        }
    }
    s.view.metrics = parsed;
    s.view.metrics_fetched_at_ms = if (parsed.sampled_at_ms > 0) parsed.sampled_at_ms else tx.state.wall_time_ms;
    s.view.metrics_stale = false;
    s.view.metrics_failure = null;
    try resolveBit(tx, BIT_METRICS, true, null);
}

fn handleLimitsResult(tx: *h.Transaction, result: rpc.Result) E!void {
    const s = &tx.state.insights;
    if (result.@"error") |e| {
        if (isUnsupported(e)) s.limits_unsupported = true;
        const err = named(e, "plan limits");
        s.view.limits_failure = err;
        if (s.view.limits.len > 0 or s.view.limits_fetched_at_ms > 0) s.view.limits_stale = true;
        return resolveBit(tx, BIT_LIMITS, false, err);
    }
    const a = tx.allocator();
    const v = result.value orelse .null;
    const parsed = std.json.parseFromValueLeaky(pp.UsageResult, a, v, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const local = failure("invalid_limits", "The host returned unreadable plan limits.");
            s.view.limits_failure = local;
            if (s.view.limits.len > 0 or s.view.limits_fetched_at_ms > 0) s.view.limits_stale = true;
            return resolveBit(tx, BIT_LIMITS, false, local);
        },
    };
    s.view.limits = try sanitizeProviders(a, parsed.providers);
    s.view.limits_fetched_at_ms = if (parsed.generated_at_ms > 0) parsed.generated_at_ms else tx.state.wall_time_ms;
    s.view.limits_stale = false;
    s.view.limits_failure = null;
    try resolveBit(tx, BIT_LIMITS, true, null);
}

fn sanitizeFloat(value: ?f64) ?f64 {
    const v = value orelse return null;
    return if (std.math.isFinite(v)) v else null;
}

fn sanitizeProviders(a: A, providers: []const pp.ProviderUsage) E![]const pp.ProviderUsage {
    const out = try a.alloc(pp.ProviderUsage, providers.len);
    for (providers, out) |src, *dst| {
        const windows = try a.alloc(pp.UsageWindow, src.windows.len);
        for (src.windows, windows) |w, *dw| {
            dw.* = w;
            dw.used_percent = sanitizeFloat(w.used_percent);
            dw.elapsed_percent = sanitizeFloat(w.elapsed_percent);
        }
        dst.* = src;
        dst.windows = windows;
        if (src.credits) |c| {
            var clean = c;
            clean.used = sanitizeFloat(c.used);
            clean.limit = sanitizeFloat(c.limit);
            clean.balance = sanitizeFloat(c.balance);
            clean.used_percent = sanitizeFloat(c.used_percent);
            dst.credits = clean;
        }
    }
    return out;
}

fn handleMeasuredResult(tx: *h.Transaction, result: rpc.Result) E!void {
    const s = &tx.state.insights;
    if (result.@"error") |e| {
        if (isUnsupported(e)) s.measured_unsupported = true;
        const err = named(e, "measured usage");
        s.view.measured_failure = err;
        if (s.view.measured != null or s.view.measured_fetched_at_ms > 0) s.view.measured_stale = true;
        return resolveBit(tx, BIT_MEASURED, false, err);
    }
    const v = result.value orelse .null;
    const parsed = std.json.parseFromValueLeaky(ip.UsageSummaryResult, tx.allocator(), v, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const local = failure("invalid_measured", "The host returned unreadable usage data.");
            s.view.measured_failure = local;
            if (s.view.measured != null or s.view.measured_fetched_at_ms > 0) s.view.measured_stale = true;
            return resolveBit(tx, BIT_MEASURED, false, local);
        },
    };
    s.view.measured = parsed;
    s.view.measured_fetched_at_ms = if (parsed.generated_at_ms > 0) parsed.generated_at_ms else tx.state.wall_time_ms;
    s.view.measured_stale = false;
    s.view.measured_failure = null;
    try resolveBit(tx, BIT_MEASURED, true, null);
}

fn resolveBit(tx: *h.Transaction, bit: u8, ok: bool, err: ?h.LocalError) E!void {
    const s = &tx.state.insights;
    if (s.intents.len == 0) return;
    const a = tx.allocator();
    var remaining: std.ArrayList(PendingIntent) = .empty;
    for (s.intents) |item| {
        var next = item;
        if ((next.waiting_mask & bit) != 0) {
            next.waiting_mask &= ~bit;
            if (ok) {
                next.had_success = true;
            } else if (next.had_error == null) {
                next.had_error = err;
            }
        }
        if (next.waiting_mask == 0) {
            if (next.had_success or next.had_error == null) {
                receipt(tx, next.intent_id, "succeeded", null);
            } else {
                receipt(tx, next.intent_id, "failed", next.had_error);
            }
        } else {
            try remaining.append(a, next);
        }
    }
    s.intents = remaining.items;
}

fn computeSupported(state: *const h.State) Supported {
    return .{
        .metrics = hasCapability(state, ip.HOST_METRICS_CAPABILITY) and !state.insights.metrics_unsupported,
        .limits = hasCapability(state, headless.protocol.PROVIDERS_USAGE_CAPABILITY) and !state.insights.limits_unsupported,
        .measured = hasCapability(state, ip.USAGE_SUMMARY_CAPABILITY) and !state.insights.measured_unsupported,
    };
}

fn hasCapability(state: *const h.State, name: []const u8) bool {
    for (state.rpc.runtime_capabilities) |cap| {
        if (eq(cap, name)) return true;
    }
    return false;
}

fn markCachedStale(s: *State, tx: *h.Transaction) void {
    if ((s.view.metrics != null or s.view.metrics_fetched_at_ms > 0) and !s.view.metrics_stale) {
        s.view.metrics_stale = true;
        tx.changed = true;
    }
    if ((s.view.limits.len > 0 or s.view.limits_fetched_at_ms > 0) and !s.view.limits_stale) {
        s.view.limits_stale = true;
        tx.changed = true;
    }
    if ((s.view.measured != null or s.view.measured_fetched_at_ms > 0) and !s.view.measured_stale) {
        s.view.measured_stale = true;
        tx.changed = true;
    }
}

fn hasAnyState(s: *const State) bool {
    return s.view.metrics != null or s.view.limits.len > 0 or s.view.measured != null or
        s.view.metrics_fetched_at_ms > 0 or s.view.limits_fetched_at_ms > 0 or s.view.measured_fetched_at_ms > 0 or
        s.metrics_rpc_id != null or s.limits_rpc_id != null or s.measured_rpc_id != null or
        s.intents.len > 0;
}

fn validRange(rng: []const u8) bool {
    return eq(rng, ip.UsageRange.h24) or eq(rng, ip.UsageRange.d7) or
        eq(rng, ip.UsageRange.d30) or eq(rng, ip.UsageRange.all);
}

fn normalizeOptional(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    if (s.len == 0) return null;
    return s;
}

fn validFilter(text: []const u8) bool {
    if (text.len == 0 or text.len > MAX_FILTER_BYTES) return false;
    for (text) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn sameOptional(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return eq(x.?, y.?);
}

fn isUnsupported(e: h.LocalError) bool {
    const code = e.rpc_code orelse e.code;
    return eq(code, "method_not_found") or eq(code, "unknown_method");
}

fn named(e: h.LocalError, comptime subject: []const u8) h.LocalError {
    const code = e.rpc_code orelse e.code;
    var out: h.LocalError = .{
        .domain = "insights",
        .code = code,
        .message = "Couldn't read " ++ subject ++ " from this host.",
        .retryable = e.retryable,
        .delivery = e.delivery,
        .rpc_code = e.rpc_code,
    };
    if (isUnsupported(e)) {
        out.message = "Update Verde on this machine.";
    } else if (eq(code, "scope_denied") or eq(code, "forbidden") or eq(code, "insufficient_scope")) {
        out.message = "This pairing can't read machine status.";
    } else if (eq(code, "timeout")) {
        out.message = "This machine didn't answer in time.";
    } else if (eq(code, "cancelled") or eq(code, "offline") or eq(e.domain, "transport")) {
        out.message = "Connect to the host to refresh " ++ subject ++ ".";
    }
    return out;
}

fn failure(code: []const u8, message: []const u8) h.LocalError {
    return .{ .domain = "insights", .code = code, .message = message };
}

fn receipt(tx: *h.Transaction, id: []const u8, state: []const u8, err: ?h.LocalError) void {
    if (id.len == 0) return;
    for (@constCast(tx.state.receipts)) |*r| if (eq(r.operation.intent_id, id)) {
        r.operation.state = state;
        r.operation.@"error" = err;
    };
    tx.changed = true;
}

fn scoped(s: *const h.State, name: []const u8) bool {
    const credential = s.auth.credential orelse return false;
    for (credential.scopes) |scope| if (eq(scope, name)) return true;
    return false;
}

fn online(s: *const h.State) bool {
    return s.lifecycle == .foreground and s.network_available and s.rpc.phase == .ready and s.rpc.bearer != null;
}
