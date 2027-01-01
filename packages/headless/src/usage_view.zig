//! Pure, deterministic pace computation, account-key hashing, and multi-host
//! usage merge shared by the local daemon (`fleet.zig`) and mobile `client_core`
//! (`vc_render_query` `insights_merge`).
//!
//! Invariants:
//! - Duplicate `runtime_id`s collapse before summing measured totals.
//! - Shared accounts (matching non-null `account_key`) collapse to the freshest
//!   non-stale read as a whole; windows from different reads are never mixed.
//! - Null `account_key`s never merge; they stay per-machine and set
//!   `shared_uncertain = true` when the same provider appears on multiple hosts.
//! - Reported and estimated costs are never added together; distinct currencies
//!   stay distinct.
//! - Plan percentages and credits are never summed across rows.

const std = @import("std");
const insights = @import("insights_protocol.zig");
const providers = @import("providers_protocol.zig");

const MINUTES_PER_WEEK: i64 = 7 * 24 * 60;
const ACCOUNT_KEY_DOMAIN: []const u8 = "verde.usage.account.v1";

pub const PaceInfo = struct {
    left_percent: ?f64 = null,
    elapsed_percent: ?f64 = null,
    even_left_percent: ?f64 = null,
    delta_percent: ?f64 = null,
    pace: ?[]const u8 = null,
    estimated_exhaust_at_ms: ?i64 = null,
};

pub fn remainingPercent(window: providers.UsageWindow) ?f64 {
    const used = window.used_percent orelse return null;
    if (!std.math.isFinite(used)) return null;
    const left = std.math.clamp(100.0 - used, 0.0, 100.0);
    return @round(left * 10.0) / 10.0;
}

pub fn effectiveSeverity(window: providers.UsageWindow) []const u8 {
    if (window.severity) |sev| {
        if (sev.len > 0) return sev;
    }
    const left = remainingPercent(window) orelse return "normal";
    if (left <= 10.0) return "critical";
    if (left <= 25.0) return "warning";
    return "normal";
}

/// Computes window pace from `used_percent`, `resets_at_ms`, and `window_minutes`.
/// Windows longer than 7 days (or with unknown length/reset) report no pace.
pub fn computePace(window: providers.UsageWindow, now_ms: i64) PaceInfo {
    const used_raw = window.used_percent orelse return .{};
    if (!std.math.isFinite(used_raw)) return .{};
    const used = std.math.clamp(used_raw, 0.0, 100.0);
    const left = @round((100.0 - used) * 10.0) / 10.0;

    const resets_at = window.resets_at_ms orelse return .{ .left_percent = left };
    if (resets_at <= now_ms) {
        return .{
            .left_percent = left,
            .elapsed_percent = 100.0,
            .even_left_percent = 0.0,
            .pace = insights.PaceStatus.reset_due,
        };
    }

    const mins = window.window_minutes orelse return .{ .left_percent = left };
    if (mins <= 0 or mins > MINUTES_PER_WEEK) {
        return .{ .left_percent = left };
    }

    const window_ms_i128: i128 = @as(i128, mins) * 60_000;
    const start_ms_i128: i128 = @as(i128, resets_at) - window_ms_i128;
    const elapsed_ms_i128: i128 = @as(i128, now_ms) - start_ms_i128;
    if (elapsed_ms_i128 <= 0) {
        return .{
            .left_percent = left,
            .elapsed_percent = 0.0,
            .even_left_percent = 100.0,
            .pace = insights.PaceStatus.just_started,
        };
    }

    const elapsed_f: f64 = std.math.clamp(
        (@as(f64, @floatFromInt(elapsed_ms_i128)) / @as(f64, @floatFromInt(window_ms_i128))) * 100.0,
        0.0,
        100.0,
    );
    const elapsed_rounded = @round(elapsed_f * 10.0) / 10.0;
    const even_left = @round(std.math.clamp(100.0 - elapsed_f, 0.0, 100.0) * 10.0) / 10.0;

    if (elapsed_f < 2.0) {
        return .{
            .left_percent = left,
            .elapsed_percent = elapsed_rounded,
            .even_left_percent = even_left,
            .pace = insights.PaceStatus.just_started,
        };
    }

    const delta = used - elapsed_f;
    const delta_rounded = @round(delta * 10.0) / 10.0;
    if (@abs(delta) <= 5.0) {
        return .{
            .left_percent = left,
            .elapsed_percent = elapsed_rounded,
            .even_left_percent = even_left,
            .delta_percent = delta_rounded,
            .pace = insights.PaceStatus.on_pace,
        };
    }
    if (delta > 5.0) {
        var exhaust_at: ?i64 = null;
        if (used > 0.0 and used < 100.0) {
            const elapsed_ms_f: f64 = @floatFromInt(elapsed_ms_i128);
            const rate_per_ms = used / elapsed_ms_f;
            if (rate_per_ms > 0.0) {
                const rem_ms_f = (100.0 - used) / rate_per_ms;
                if (std.math.isFinite(rem_ms_f) and rem_ms_f > 0.0 and rem_ms_f < @as(f64, @floatFromInt(window_ms_i128))) {
                    const candidate: i64 = now_ms +| @as(i64, @intFromFloat(@round(rem_ms_f)));
                    if (candidate > now_ms and candidate < resets_at) {
                        exhaust_at = candidate;
                    }
                }
            }
        }
        return .{
            .left_percent = left,
            .elapsed_percent = elapsed_rounded,
            .even_left_percent = even_left,
            .delta_percent = delta_rounded,
            .pace = insights.PaceStatus.ahead,
            .estimated_exhaust_at_ms = exhaust_at,
        };
    }
    return .{
        .left_percent = left,
        .elapsed_percent = elapsed_rounded,
        .even_left_percent = even_left,
        .delta_percent = delta_rounded,
        .pace = insights.PaceStatus.under,
    };
}

/// Returns the first 32 lowercase hex characters of
/// `sha256("verde.usage.account.v1\0" ++ provider ++ "\0" ++ id)`.
pub fn accountKeyHex(provider: []const u8, raw_id: []const u8) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(ACCOUNT_KEY_DOMAIN);
    hasher.update(&.{0});
    hasher.update(provider);
    hasher.update(&.{0});
    hasher.update(raw_id);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const alphabet = "0123456789abcdef";
    var out: [32]u8 = undefined;
    for (digest[0..16], 0..) |byte, idx| {
        out[idx * 2] = alphabet[byte >> 4];
        out[idx * 2 + 1] = alphabet[byte & 0x0f];
    }
    return out;
}

pub const HostUsageInput = struct {
    runtime_id: ?[]const u8 = null,
    profile_id: ?[]const u8 = null,
    label: []const u8,
    local: bool = false,
    limits_state: []const u8 = insights.HostState.ok,
    limits_message: ?[]const u8 = null,
    limits_pending: bool = false,
    limits_stale: bool = false,
    limits_fetched_at_ms: i64 = 0,
    limits: []const providers.ProviderUsage = &.{},
    measured_state: []const u8 = insights.HostState.ok,
    measured_message: ?[]const u8 = null,
    measured_pending: bool = false,
    measured_stale: bool = false,
    measured: ?insights.UsageSummaryResult = null,
    last_ok_ms: ?i64 = null,
};

pub const MergeOptions = struct {
    now_ms: i64,
    range: []const u8 = insights.UsageRange.d7,
    provider_filter: ?[]const u8 = null,
    model_filter: ?[]const u8 = null,
    restricted: bool = false,
};

const CostAccum = struct {
    basis: []const u8,
    currency: []const u8,
    micros: i64,
};

const TotalsAccum = struct {
    turns: u64 = 0,
    turns_measured: u64 = 0,
    turns_partial: u64 = 0,
    turns_with_cost: u64 = 0,
    input: u64 = 0,
    output: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    reasoning: u64 = 0,
    costs: std.ArrayList(CostAccum) = .empty,

    fn add(self: *TotalsAccum, arena: std.mem.Allocator, src: insights.UsageTotals) !void {
        self.turns +|= src.turns;
        self.turns_measured +|= src.turns_measured;
        self.turns_partial +|= src.turns_partial;
        self.turns_with_cost +|= src.turns_with_cost;
        self.input +|= src.input;
        self.output +|= src.output;
        self.cache_read +|= src.cache_read;
        self.cache_write +|= src.cache_write;
        self.reasoning +|= src.reasoning;
        for (src.cost) |c| {
            var found = false;
            for (self.costs.items) |*existing| {
                if (std.mem.eql(u8, existing.basis, c.basis) and std.mem.eql(u8, existing.currency, c.currency)) {
                    existing.micros +|= c.micros;
                    found = true;
                    break;
                }
            }
            if (!found) {
                try self.costs.append(arena, .{
                    .basis = try arena.dupe(u8, c.basis),
                    .currency = try arena.dupe(u8, c.currency),
                    .micros = c.micros,
                });
            }
        }
    }

    fn finish(self: *TotalsAccum, arena: std.mem.Allocator) !insights.UsageTotals {
        std.mem.sort(CostAccum, self.costs.items, {}, struct {
            fn lessThan(_: void, a: CostAccum, b: CostAccum) bool {
                const cmp = std.mem.order(u8, a.basis, b.basis);
                if (cmp != .eq) return cmp == .lt;
                return std.mem.order(u8, a.currency, b.currency) == .lt;
            }
        }.lessThan);
        const costs = try arena.alloc(insights.CostAmount, self.costs.items.len);
        for (self.costs.items, costs) |src, *dst| {
            dst.* = .{ .basis = src.basis, .currency = src.currency, .micros = src.micros };
        }
        return .{
            .turns = self.turns,
            .turns_measured = self.turns_measured,
            .turns_partial = self.turns_partial,
            .turns_with_cost = self.turns_with_cost,
            .input = self.input,
            .output = self.output,
            .cache_read = self.cache_read,
            .cache_write = self.cache_write,
            .reasoning = self.reasoning,
            .cost = costs,
        };
    }
};

const LimitGroup = struct {
    provider: []const u8,
    account_key: ?[]const u8,
    owner_machine: ?[]const u8,
    best: providers.ProviderUsage,
    machines: std.ArrayList([]const u8) = .empty,
    machine_labels: std.ArrayList([]const u8) = .empty,

    fn addMachine(self: *LimitGroup, arena: std.mem.Allocator, machine_id: []const u8, label: []const u8) !void {
        for (self.machines.items) |m| {
            if (std.mem.eql(u8, m, machine_id)) return;
        }
        try self.machines.append(arena, try arena.dupe(u8, machine_id));
        try self.machine_labels.append(arena, try arena.dupe(u8, label));
    }
};

/// Merges per-host limits and measured summaries into one `UsageOverviewResult`
/// allocated entirely in `arena`.
pub fn mergeUsage(
    arena: std.mem.Allocator,
    inputs: []const HostUsageInput,
    options: MergeOptions,
) !insights.UsageOverviewResult {
    // 1. Collapse duplicate runtime_ids before any aggregation.
    var unique_indices: std.ArrayList(usize) = .empty;
    for (inputs, 0..) |host, idx| {
        const rid = host.runtime_id orelse {
            try unique_indices.append(arena, idx);
            continue;
        };
        var existing_pos: ?usize = null;
        for (unique_indices.items, 0..) |prev_idx, pos| {
            if (inputs[prev_idx].runtime_id) |prev_rid| {
                if (std.mem.eql(u8, prev_rid, rid)) {
                    existing_pos = pos;
                    break;
                }
            }
        }
        if (existing_pos) |pos| {
            const prev = inputs[unique_indices.items[pos]];
            if (preferHost(host, prev)) {
                unique_indices.items[pos] = idx;
            }
        } else {
            try unique_indices.append(arena, idx);
        }
    }

    // 2. Host status list.
    const host_statuses = try arena.alloc(insights.UsageOverviewHostStatus, unique_indices.items.len);
    for (unique_indices.items, host_statuses) |idx, *dst| {
        const h = inputs[idx];
        dst.* = .{
            .runtime_id = if (h.runtime_id) |r| try arena.dupe(u8, r) else null,
            .profile_id = if (h.profile_id) |p| try arena.dupe(u8, p) else null,
            .label = try arena.dupe(u8, h.label),
            .local = h.local,
            .limits_state = try arena.dupe(u8, h.limits_state),
            .limits_message = if (h.limits_message) |m| try arena.dupe(u8, m) else null,
            .limits_pending = h.limits_pending,
            .limits_stale = h.limits_stale,
            .measured_state = try arena.dupe(u8, h.measured_state),
            .measured_message = if (h.measured_message) |m| try arena.dupe(u8, m) else null,
            .measured_pending = h.measured_pending,
            .measured_stale = h.measured_stale,
            .last_ok_ms = h.last_ok_ms,
        };
    }

    // 3. Merge plan limits.
    var groups: std.ArrayList(LimitGroup) = .empty;
    var provider_null_counts: std.StringHashMapUnmanaged(u32) = .empty;
    for (unique_indices.items) |idx| {
        const host = inputs[idx];
        const machine_id = host.runtime_id orelse host.profile_id orelse host.label;
        for (host.limits) |row| {
            if (options.provider_filter) |pf| {
                if (pf.len > 0 and !std.ascii.eqlIgnoreCase(pf, row.provider)) continue;
            }
            if (row.account_key) |key| {
                if (key.len > 0) {
                    var matched: ?*LimitGroup = null;
                    for (groups.items) |*g| {
                        if (g.account_key) |gk| {
                            if (std.mem.eql(u8, g.provider, row.provider) and std.mem.eql(u8, gk, key)) {
                                matched = g;
                                break;
                            }
                        }
                    }
                    if (matched) |g| {
                        try g.addMachine(arena, machine_id, host.label);
                        if (preferLimit(row, g.best)) {
                            g.best = row;
                        }
                    } else {
                        var g: LimitGroup = .{
                            .provider = row.provider,
                            .account_key = key,
                            .owner_machine = null,
                            .best = row,
                        };
                        try g.addMachine(arena, machine_id, host.label);
                        try groups.append(arena, g);
                    }
                    continue;
                }
            }
            // Unknown account identity: keep per-machine and count provider occurrences.
            const gop = try provider_null_counts.getOrPut(arena, row.provider);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;

            var g: LimitGroup = .{
                .provider = row.provider,
                .account_key = null,
                .owner_machine = machine_id,
                .best = row,
            };
            try g.addMachine(arena, machine_id, host.label);
            try groups.append(arena, g);
        }
    }

    var provider_ordinals: std.StringHashMapUnmanaged(u32) = .empty;
    const limits_out = try arena.alloc(insights.MergedAccountLimit, groups.items.len);
    for (groups.items, limits_out) |*g, *dst| {
        const ord_gop = try provider_ordinals.getOrPut(arena, g.provider);
        if (!ord_gop.found_existing) ord_gop.value_ptr.* = 0;
        ord_gop.value_ptr.* += 1;
        const account_id = try std.fmt.allocPrint(arena, "{s}-{d}", .{ g.provider, ord_gop.value_ptr.* });

        const windows = try arena.alloc(providers.UsageWindow, g.best.windows.len);
        for (g.best.windows, windows) |src_w, *dst_w| {
            const clean_used: ?f64 = if (src_w.used_percent) |u|
                (if (std.math.isFinite(u)) std.math.clamp(u, 0.0, 100.0) else null)
            else
                null;
            var clean_src = src_w;
            clean_src.used_percent = clean_used;
            const pace = computePace(clean_src, options.now_ms);
            dst_w.* = .{
                .id = try arena.dupe(u8, src_w.id),
                .label = try arena.dupe(u8, src_w.label),
                .used_percent = clean_used,
                .resets_at_ms = src_w.resets_at_ms,
                .window_minutes = src_w.window_minutes,
                .severity = if (src_w.severity) |s| try arena.dupe(u8, s) else null,
                .active = src_w.active,
                .elapsed_percent = pace.elapsed_percent,
                .pace = if (pace.pace) |p| try arena.dupe(u8, p) else null,
            };
        }

        const credits_copy: ?providers.UsageCredits = if (g.best.credits) |c| .{
            .label = try arena.dupe(u8, c.label),
            .enabled = c.enabled,
            .used = finiteOpt(c.used),
            .limit = finiteOpt(c.limit),
            .balance = finiteOpt(c.balance),
            .currency = if (c.currency) |cur| try arena.dupe(u8, cur) else null,
            .used_percent = finiteOpt(c.used_percent),
            .unlimited = c.unlimited,
            .note = if (c.note) |n| try arena.dupe(u8, n) else null,
        } else null;

        const uncertain = g.account_key == null and (provider_null_counts.get(g.provider) orelse 0) > 1;
        dst.* = .{
            .account_id = account_id,
            .provider = try arena.dupe(u8, g.best.provider),
            .label = try arena.dupe(u8, g.best.label),
            .status = try arena.dupe(u8, g.best.status),
            .message = if (g.best.message) |m| try arena.dupe(u8, m) else null,
            .plan = if (g.best.plan) |p| try arena.dupe(u8, p) else null,
            .windows = windows,
            .credits = credits_copy,
            .fetched_at_ms = g.best.fetched_at_ms,
            .stale = g.best.stale,
            .shared_uncertain = uncertain,
            .machines = g.machines.items,
            .machine_labels = g.machine_labels.items,
        };
    }

    // 4. Merge measured usage across deduplicated hosts.
    var overall: TotalsAccum = .{};
    const ProvEntry = struct { provider: []const u8, acc: TotalsAccum = .{} };
    const ModelEntry = struct { provider: []const u8, model: []const u8, acc: TotalsAccum = .{} };
    const MachineEntry = struct { runtime_id: []const u8, label: []const u8, local: bool, acc: TotalsAccum = .{} };
    var by_prov: std.ArrayList(ProvEntry) = .empty;
    var by_model: std.ArrayList(ModelEntry) = .empty;
    var by_machine: std.ArrayList(MachineEntry) = .empty;
    var series_list: std.ArrayList(insights.UsageSeriesPoint) = .empty;

    var since_ms: i64 = 0;
    var from_ms: ?i64 = null;
    var to_ms: i64 = options.now_ms;
    var hosts_reporting: u32 = 0;

    for (unique_indices.items) |idx| {
        const host = inputs[idx];
        const summary = host.measured orelse continue;
        hosts_reporting += 1;
        if (summary.since_ms > 0 and (since_ms == 0 or summary.since_ms < since_ms)) {
            since_ms = summary.since_ms;
        }
        if (summary.from_ms) |fm| {
            if (from_ms == null or fm < from_ms.?) from_ms = fm;
        }
        if (summary.to_ms > to_ms) to_ms = summary.to_ms;

        const rid = host.runtime_id orelse summary.runtime_id;
        var machine_entry: MachineEntry = .{
            .runtime_id = try arena.dupe(u8, rid),
            .label = try arena.dupe(u8, host.label),
            .local = host.local,
        };

        const has_provider_filter = options.provider_filter != null and options.provider_filter.?.len > 0;
        const has_model_filter = options.model_filter != null and options.model_filter.?.len > 0;
        const has_filters = has_provider_filter or has_model_filter;
        const use_host_by_provider = summary.by_provider.len > 0 and !has_model_filter;

        if (!has_filters) {
            try overall.add(arena, summary.totals);
            try machine_entry.acc.add(arena, summary.totals);
        }

        if (use_host_by_provider) {
            for (summary.by_provider) |prow| {
                if (options.provider_filter) |pf| {
                    if (pf.len > 0 and !std.ascii.eqlIgnoreCase(pf, prow.provider)) continue;
                }
                if (has_provider_filter) {
                    try overall.add(arena, prow.totals);
                    try machine_entry.acc.add(arena, prow.totals);
                }
                var prov_found: ?*ProvEntry = null;
                for (by_prov.items) |*p| {
                    if (std.mem.eql(u8, p.provider, prow.provider)) {
                        prov_found = p;
                        break;
                    }
                }
                if (prov_found) |p| {
                    try p.acc.add(arena, prow.totals);
                } else {
                    var entry: ProvEntry = .{ .provider = try arena.dupe(u8, prow.provider) };
                    try entry.acc.add(arena, prow.totals);
                    try by_prov.append(arena, entry);
                }
            }
        }

        for (summary.models) |row| {
            if (options.provider_filter) |pf| {
                if (pf.len > 0 and !std.ascii.eqlIgnoreCase(pf, row.provider)) continue;
            }
            if (options.model_filter) |mf| {
                if (mf.len > 0 and !std.ascii.eqlIgnoreCase(mf, row.model)) continue;
            }
            if (has_filters and !use_host_by_provider) {
                try overall.add(arena, row.totals);
                try machine_entry.acc.add(arena, row.totals);
            }

            // Provider bucket (fallback for older hosts lacking `by_provider` or when filtered by model)
            if (!use_host_by_provider) {
                var prov_found: ?*ProvEntry = null;
                for (by_prov.items) |*p| {
                    if (std.mem.eql(u8, p.provider, row.provider)) {
                        prov_found = p;
                        break;
                    }
                }
                if (prov_found) |p| {
                    try p.acc.add(arena, row.totals);
                } else {
                    var entry: ProvEntry = .{ .provider = try arena.dupe(u8, row.provider) };
                    try entry.acc.add(arena, row.totals);
                    try by_prov.append(arena, entry);
                }
            }

            // Model bucket
            var model_found: ?*ModelEntry = null;
            for (by_model.items) |*m| {
                if (std.mem.eql(u8, m.provider, row.provider) and std.mem.eql(u8, m.model, row.model)) {
                    model_found = m;
                    break;
                }
            }
            if (model_found) |m| {
                try m.acc.add(arena, row.totals);
            } else {
                var entry: ModelEntry = .{
                    .provider = try arena.dupe(u8, row.provider),
                    .model = try arena.dupe(u8, row.model),
                };
                try entry.acc.add(arena, row.totals);
                try by_model.append(arena, entry);
            }
        }

        try by_machine.append(arena, machine_entry);

        // Series merge
        if (options.model_filter == null or options.model_filter.?.len == 0) {
            for (summary.series) |pt| {
                if (options.provider_filter) |pf| {
                    if (pf.len > 0 and !std.ascii.eqlIgnoreCase(pf, pt.provider)) continue;
                }
                var found = false;
                for (series_list.items) |*existing| {
                    if (existing.start_ms == pt.start_ms and std.mem.eql(u8, existing.provider, pt.provider)) {
                        existing.tokens +|= pt.tokens;
                        existing.cost_estimated_micros +|= pt.cost_estimated_micros;
                        existing.cost_reported_micros +|= pt.cost_reported_micros;
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    try series_list.append(arena, .{
                        .start_ms = pt.start_ms,
                        .provider = try arena.dupe(u8, pt.provider),
                        .tokens = pt.tokens,
                        .cost_estimated_micros = pt.cost_estimated_micros,
                        .cost_reported_micros = pt.cost_reported_micros,
                    });
                }
            }
        }
    }

    // Sort providers by total tokens descending, then name.
    std.mem.sort(ProvEntry, by_prov.items, {}, struct {
        fn lessThan(_: void, a: ProvEntry, b: ProvEntry) bool {
            const ta = a.acc.input +| a.acc.output +| a.acc.cache_read +| a.acc.cache_write;
            const tb = b.acc.input +| b.acc.output +| b.acc.cache_read +| b.acc.cache_write;
            if (ta != tb) return ta > tb;
            return std.mem.order(u8, a.provider, b.provider) == .lt;
        }
    }.lessThan);
    const prov_out = try arena.alloc(insights.ProviderUsageRow, by_prov.items.len);
    for (by_prov.items, prov_out) |*src, *dst| {
        dst.* = .{ .provider = src.provider, .totals = try src.acc.finish(arena) };
    }

    // Sort models by total tokens descending, cap at MAX_MODEL_ROWS + "other".
    std.mem.sort(ModelEntry, by_model.items, {}, struct {
        fn lessThan(_: void, a: ModelEntry, b: ModelEntry) bool {
            const ta = a.acc.input +| a.acc.output +| a.acc.cache_read +| a.acc.cache_write;
            const tb = b.acc.input +| b.acc.output +| b.acc.cache_read +| b.acc.cache_write;
            if (ta != tb) return ta > tb;
            const pcmp = std.mem.order(u8, a.provider, b.provider);
            if (pcmp != .eq) return pcmp == .lt;
            return std.mem.order(u8, a.model, b.model) == .lt;
        }
    }.lessThan);
    const model_out = blk: {
        if (by_model.items.len <= insights.MAX_MODEL_ROWS) {
            const out = try arena.alloc(insights.ModelUsageRow, by_model.items.len);
            for (by_model.items, out) |*src, *dst| {
                dst.* = .{ .provider = src.provider, .model = src.model, .totals = try src.acc.finish(arena) };
            }
            break :blk out;
        }
        const out = try arena.alloc(insights.ModelUsageRow, insights.MAX_MODEL_ROWS + 1);
        for (by_model.items[0..insights.MAX_MODEL_ROWS], out[0..insights.MAX_MODEL_ROWS]) |*src, *dst| {
            dst.* = .{ .provider = src.provider, .model = src.model, .totals = try src.acc.finish(arena) };
        }
        var other_acc: TotalsAccum = .{};
        for (by_model.items[insights.MAX_MODEL_ROWS..]) |*src| {
            try other_acc.add(arena, try src.acc.finish(arena));
        }
        out[insights.MAX_MODEL_ROWS] = .{
            .provider = "other",
            .model = "other",
            .totals = try other_acc.finish(arena),
        };
        break :blk out;
    };

    const machine_out = try arena.alloc(insights.MachineUsageRow, by_machine.items.len);
    for (by_machine.items, machine_out) |*src, *dst| {
        dst.* = .{
            .runtime_id = src.runtime_id,
            .label = src.label,
            .local = src.local,
            .totals = try src.acc.finish(arena),
        };
    }

    std.mem.sort(insights.UsageSeriesPoint, series_list.items, {}, struct {
        fn lessThan(_: void, a: insights.UsageSeriesPoint, b: insights.UsageSeriesPoint) bool {
            if (a.start_ms != b.start_ms) return a.start_ms < b.start_ms;
            return std.mem.order(u8, a.provider, b.provider) == .lt;
        }
    }.lessThan);

    return .{
        .generated_at_ms = options.now_ms,
        .restricted = options.restricted,
        .range = try arena.dupe(u8, options.range),
        .hosts = host_statuses,
        .limits = limits_out,
        .measured = .{
            .since_ms = since_ms,
            .from_ms = from_ms,
            .to_ms = to_ms,
            .hosts_reporting = hosts_reporting,
            .hosts_total = @intCast(unique_indices.items.len),
            .totals = try overall.finish(arena),
            .by_provider = prov_out,
            .by_model = model_out,
            .by_machine = machine_out,
            .series = series_list.items,
        },
    };
}

fn finiteOpt(val: ?f64) ?f64 {
    const v = val orelse return null;
    return if (std.math.isFinite(v)) v else null;
}

fn preferHost(candidate: HostUsageInput, current: HostUsageInput) bool {
    if (candidate.local != current.local) return candidate.local;
    const c_ok = std.mem.eql(u8, candidate.limits_state, insights.HostState.ok) or
        std.mem.eql(u8, candidate.measured_state, insights.HostState.ok);
    const cur_ok = std.mem.eql(u8, current.limits_state, insights.HostState.ok) or
        std.mem.eql(u8, current.measured_state, insights.HostState.ok);
    if (c_ok != cur_ok) return c_ok;
    return (candidate.last_ok_ms orelse 0) > (current.last_ok_ms orelse 0);
}

fn preferLimit(candidate: providers.ProviderUsage, current: providers.ProviderUsage) bool {
    const c_ok = std.mem.eql(u8, candidate.status, providers.UsageStatus.ok);
    const cur_ok = std.mem.eql(u8, current.status, providers.UsageStatus.ok);
    if (c_ok != cur_ok) return c_ok;
    if (candidate.stale != current.stale) return !candidate.stale;
    return candidate.fetched_at_ms > current.fetched_at_ms;
}

test "computePace handles all states and refuses monthly/unknown windows" {
    const now: i64 = 1_000_000_000;
    const w5h: i64 = 300;
    const w5h_ms: i64 = w5h * 60_000;

    // 50% elapsed, 52% used -> on_pace
    const on = computePace(.{
        .id = "five_hour",
        .label = "5-hour",
        .used_percent = 52.0,
        .resets_at_ms = now + @divTrunc(w5h_ms, 2),
        .window_minutes = w5h,
    }, now);
    try std.testing.expectEqualStrings(insights.PaceStatus.on_pace, on.pace.?);
    try std.testing.expectEqual(@as(f64, 48.0), on.left_percent.?);
    try std.testing.expectEqual(@as(f64, 50.0), on.elapsed_percent.?);

    // 50% elapsed, 80% used -> ahead with exhaustion estimate before reset
    const ahead = computePace(.{
        .id = "five_hour",
        .label = "5-hour",
        .used_percent = 80.0,
        .resets_at_ms = now + @divTrunc(w5h_ms, 2),
        .window_minutes = w5h,
    }, now);
    try std.testing.expectEqualStrings(insights.PaceStatus.ahead, ahead.pace.?);
    try std.testing.expect(ahead.estimated_exhaust_at_ms != null);
    try std.testing.expect(ahead.estimated_exhaust_at_ms.? < now + @divTrunc(w5h_ms, 2));

    // 50% elapsed, 20% used -> under
    const under = computePace(.{
        .id = "five_hour",
        .label = "5-hour",
        .used_percent = 20.0,
        .resets_at_ms = now + @divTrunc(w5h_ms, 2),
        .window_minutes = w5h,
    }, now);
    try std.testing.expectEqualStrings(insights.PaceStatus.under, under.pace.?);

    // 1% elapsed -> just_started
    const fresh = computePace(.{
        .id = "five_hour",
        .label = "5-hour",
        .used_percent = 10.0,
        .resets_at_ms = now + w5h_ms - @divTrunc(w5h_ms, 100),
        .window_minutes = w5h,
    }, now);
    try std.testing.expectEqualStrings(insights.PaceStatus.just_started, fresh.pace.?);

    // Reset passed -> reset_due
    const due = computePace(.{
        .id = "five_hour",
        .label = "5-hour",
        .used_percent = 95.0,
        .resets_at_ms = now - 1000,
        .window_minutes = w5h,
    }, now);
    try std.testing.expectEqualStrings(insights.PaceStatus.reset_due, due.pace.?);

    // 30-day window -> no pace
    const monthly = computePace(.{
        .id = "monthly",
        .label = "Monthly",
        .used_percent = 40.0,
        .resets_at_ms = now + 10 * 86_400_000,
        .window_minutes = 30 * 24 * 60,
    }, now);
    try std.testing.expect(monthly.pace == null);
    try std.testing.expectEqual(@as(f64, 60.0), monthly.left_percent.?);
}

test "accountKeyHex is deterministic and domain-separated by provider" {
    const a = accountKeyHex("codex", "acct-123");
    const b = accountKeyHex("codex", "acct-123");
    const c = accountKeyHex("claude", "acct-123");
    try std.testing.expectEqualStrings(&a, &b);
    try std.testing.expect(!std.mem.eql(u8, &a, &c));
}

test "mergeUsage deduplicates shared accounts, flags null keys, collapses duplicate runtimes, and separates cost bases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const shared_key = accountKeyHex("codex", "acct-shared");
    const now: i64 = 1_700_000_000_000;

    const host_a_limits = [_]providers.ProviderUsage{
        .{
            .provider = "codex",
            .label = "Codex",
            .status = "ok",
            .plan = "Plus",
            .account_key = &shared_key,
            .fetched_at_ms = now - 5_000,
            .stale = false,
            .windows = &.{.{ .id = "primary", .label = "5-hour", .used_percent = 30.0, .resets_at_ms = now + 9_000_000, .window_minutes = 300 }},
        },
        .{
            .provider = "antigravity",
            .label = "Antigravity",
            .status = "ok",
            .account_key = null,
            .fetched_at_ms = now - 2_000,
        },
    };
    const host_b_limits = [_]providers.ProviderUsage{
        .{
            .provider = "codex",
            .label = "Codex",
            .status = "ok",
            .plan = "Plus",
            .account_key = &shared_key,
            .fetched_at_ms = now - 1_000, // newer than host A
            .stale = false,
            .windows = &.{.{ .id = "primary", .label = "5-hour", .used_percent = 28.0, .resets_at_ms = now + 9_000_000, .window_minutes = 300 }},
        },
        .{
            .provider = "antigravity",
            .label = "Antigravity",
            .status = "ok",
            .account_key = null,
            .fetched_at_ms = now - 1_000,
        },
    };

    const host_a_measured: insights.UsageSummaryResult = .{
        .runtime_id = "rt-a",
        .generated_at_ms = now,
        .since_ms = now - 86_400_000,
        .to_ms = now,
        .totals = .{
            .turns = 2,
            .turns_measured = 2,
            .turns_with_cost = 1,
            .input = 1000,
            .output = 500,
            .cost = &.{.{ .basis = "estimated", .currency = "USD", .micros = 12_000 }},
        },
        .models = &.{.{
            .provider = "claude",
            .model = "opus",
            .totals = .{
                .turns = 2,
                .turns_measured = 2,
                .turns_with_cost = 1,
                .input = 1000,
                .output = 500,
                .cost = &.{.{ .basis = "estimated", .currency = "USD", .micros = 12_000 }},
            },
        }},
    };
    const host_b_measured: insights.UsageSummaryResult = .{
        .runtime_id = "rt-b",
        .generated_at_ms = now,
        .since_ms = now - 43_200_000,
        .to_ms = now,
        .totals = .{
            .turns = 1,
            .turns_measured = 1,
            .turns_with_cost = 1,
            .input = 400,
            .output = 100,
            .cost = &.{.{ .basis = "reported", .currency = "USD", .micros = 5_000 }},
        },
        .models = &.{.{
            .provider = "claude",
            .model = "opus",
            .totals = .{
                .turns = 1,
                .turns_measured = 1,
                .turns_with_cost = 1,
                .input = 400,
                .output = 100,
                .cost = &.{.{ .basis = "reported", .currency = "USD", .micros = 5_000 }},
            },
        }},
    };

    const inputs = [_]HostUsageInput{
        .{ .runtime_id = "rt-a", .label = "this machine", .local = true, .limits = &host_a_limits, .measured = host_a_measured, .last_ok_ms = now },
        // Duplicate profile pointing at rt-a must collapse!
        .{ .runtime_id = "rt-a", .label = "self-pair", .local = false, .limits = &host_a_limits, .measured = host_a_measured, .last_ok_ms = now - 500 },
        .{ .runtime_id = "rt-b", .label = "studio", .local = false, .limits = &host_b_limits, .measured = host_b_measured, .last_ok_ms = now },
    };

    const merged = try mergeUsage(alloc, &inputs, .{ .now_ms = now });

    // Duplicate runtime collapsed: 2 unique hosts.
    try std.testing.expectEqual(@as(usize, 2), merged.hosts.len);
    try std.testing.expectEqual(@as(u32, 2), merged.measured.hosts_reporting);
    try std.testing.expectEqual(@as(u64, 1400), merged.measured.totals.input);
    try std.testing.expectEqual(@as(u64, 600), merged.measured.totals.output);

    // Reported and estimated costs stay separate!
    try std.testing.expectEqual(@as(usize, 2), merged.measured.totals.cost.len);
    try std.testing.expectEqualStrings("estimated", merged.measured.totals.cost[0].basis);
    try std.testing.expectEqual(@as(i64, 12_000), merged.measured.totals.cost[0].micros);
    try std.testing.expectEqualStrings("reported", merged.measured.totals.cost[1].basis);
    try std.testing.expectEqual(@as(i64, 5_000), merged.measured.totals.cost[1].micros);

    // Shared Codex account merged to 1 row with fresher reading (28% used) and both machines.
    // Two null-key Antigravity rows stay separate and both set shared_uncertain = true.
    try std.testing.expectEqual(@as(usize, 3), merged.limits.len);
    try std.testing.expectEqualStrings("codex-1", merged.limits[0].account_id);
    try std.testing.expect(!merged.limits[0].shared_uncertain);
    try std.testing.expectEqual(@as(usize, 2), merged.limits[0].machines.len);
    try std.testing.expectEqual(@as(f64, 28.0), merged.limits[0].windows[0].used_percent.?);
    try std.testing.expect(merged.limits[0].windows[0].pace != null);

    try std.testing.expectEqualStrings("antigravity-1", merged.limits[1].account_id);
    try std.testing.expect(merged.limits[1].shared_uncertain);
    try std.testing.expectEqualStrings("antigravity-2", merged.limits[2].account_id);
    try std.testing.expect(merged.limits[2].shared_uncertain);
}

test "mergeUsage uses by_provider for multi-model single turn and sanitizes non-finite percents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const now: i64 = 1_700_000_000_000;

    const bad_limits = [_]providers.ProviderUsage{
        .{
            .provider = "codex",
            .label = "Codex",
            .status = "ok",
            .fetched_at_ms = now,
            .windows = &.{
                .{ .id = "p", .label = "5-hour", .used_percent = std.math.inf(f64), .resets_at_ms = now + 60_000, .window_minutes = 300 },
                .{ .id = "w", .label = "Weekly", .used_percent = std.math.nan(f64), .resets_at_ms = now + 60_000, .window_minutes = 10080 },
            },
            .credits = .{
                .label = "Extra usage",
                .enabled = true,
                .used = std.math.inf(f64),
                .limit = 100.0,
                .used_percent = std.math.nan(f64),
            },
        },
    };

    const measured: insights.UsageSummaryResult = .{
        .runtime_id = "rt-a",
        .generated_at_ms = now,
        .since_ms = now - 10_000,
        .to_ms = now,
        .totals = .{ .turns = 1, .turns_measured = 1, .input = 150, .output = 40 },
        .by_provider = &.{
            .{ .provider = "claude", .totals = .{ .turns = 1, .turns_measured = 1, .input = 150, .output = 40 } },
        },
        .models = &.{
            .{ .provider = "claude", .model = "claude-opus-4-7", .totals = .{ .turns = 1, .turns_measured = 1, .input = 100, .output = 30 } },
            .{ .provider = "claude", .model = "claude-haiku-4-5", .totals = .{ .turns = 1, .turns_measured = 1, .input = 50, .output = 10 } },
        },
    };

    const merged = try mergeUsage(alloc, &.{.{
        .runtime_id = "rt-a",
        .label = "this machine",
        .local = true,
        .limits = &bad_limits,
        .measured = measured,
        .last_ok_ms = now,
    }}, .{ .now_ms = now, .provider_filter = "claude" });

    // Multi-model single turn stays 1 turn in both by_provider and provider-filtered headline.
    try std.testing.expectEqual(@as(u64, 1), merged.measured.totals.turns);
    try std.testing.expectEqual(@as(usize, 1), merged.measured.by_provider.len);
    try std.testing.expectEqual(@as(u64, 1), merged.measured.by_provider[0].totals.turns);

    // Non-finite percents and credits amounts are sanitized to null.
    const merged_unfiltered = try mergeUsage(alloc, &.{.{
        .runtime_id = "rt-a",
        .label = "this machine",
        .local = true,
        .limits = &bad_limits,
        .last_ok_ms = now,
    }}, .{ .now_ms = now });
    try std.testing.expectEqual(@as(usize, 1), merged_unfiltered.limits.len);
    try std.testing.expect(merged_unfiltered.limits[0].windows[0].used_percent == null);
    try std.testing.expect(merged_unfiltered.limits[0].windows[1].used_percent == null);
    try std.testing.expect(merged_unfiltered.limits[0].credits.?.used == null);
    try std.testing.expect(merged_unfiltered.limits[0].credits.?.used_percent == null);
}
