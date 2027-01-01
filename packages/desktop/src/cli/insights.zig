//! CLI commands (`verde machines`, `verde usage`) and compact MCP result
//! formatters (`list_machines`, `get_usage`).
//!
//! Pure parsing, host-selector resolution, human table formatting, and MCP
//! compaction live here with unit tests; `cli/main.zig` supplies the daemon
//! RPC transport.

const std = @import("std");
const headless = @import("headless");
const output = @import("output.zig");

const insights_protocol = headless.insights_protocol;
const providers_protocol = headless.providers_protocol;
const usage_view = headless.usage_view;

pub const DEFAULT_WAIT_MS: u32 = 8_000;
pub const RPC_TIMEOUT_MS: u32 = 15_000;
pub const MCP_MAX_LIMITS: usize = 20;
pub const MCP_MAX_MODELS: usize = 10;

pub const MachinesSubcommand = enum {
    list,
    show,
};

pub const MachinesArgs = struct {
    subcommand: MachinesSubcommand = .list,
    target_host: ?[]const u8 = null,
    hosts: []const []const u8 = &.{},
    refresh: bool = false,
    json: bool = false,
    help: bool = false,
};

pub const UsageView = enum {
    limits,
    tokens,
    cost,

    pub fn wireName(self: UsageView) []const u8 {
        return @tagName(self);
    }

    pub fn parse(raw: []const u8) ?UsageView {
        if (std.mem.eql(u8, raw, "limits")) return .limits;
        if (std.mem.eql(u8, raw, "tokens")) return .tokens;
        if (std.mem.eql(u8, raw, "cost")) return .cost;
        return null;
    }
};

pub const UsageArgs = struct {
    view: UsageView = .limits,
    hosts: []const []const u8 = &.{},
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    range: []const u8 = insights_protocol.UsageRange.d7,
    refresh: bool = false,
    json: bool = false,
    help: bool = false,
};

pub const ParseError = error{
    InvalidArguments,
    OutOfMemory,
};

pub fn printMachinesHelp(out: output.Output) !void {
    try out.stdout(
        \\Usage:
        \\  verde machines [list] [--host <name|id>]... [--refresh] [--json]
        \\  verde machines show <host> [--refresh] [--json]
        \\
        \\Show local and authorized paired Verde machines with CPU, memory, disk,
        \\and active agent counts. Offline, stale, and older hosts are reported
        \\explicitly without failing healthy machines.
        \\
    , .{});
}

pub fn printUsageHelp(out: output.Output) !void {
    try out.stdout(
        \\Usage:
        \\  verde usage [limits] [--host <name|id>]... [--provider <name>] [--refresh] [--json]
        \\  verde usage tokens   [--host <name|id>]... [--provider <name>] [--model <id>] [--range 24h|7d|30d|all] [--refresh] [--json]
        \\  verde usage cost     [--host <name|id>]... [--provider <name>] [--model <id>] [--range 24h|7d|30d|all] [--refresh] [--json]
        \\
        \\Show provider plan limits and reset windows (`limits`), measured token
        \\usage (`tokens`), or measured costs (`cost`). Reported and estimated
        \\costs are never combined; unavailable fields are shown explicitly.
        \\
    , .{});
}

pub fn parseMachinesArgs(arena: std.mem.Allocator, argv: []const []const u8) ParseError!MachinesArgs {
    var result: MachinesArgs = .{};
    var hosts: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;

    if (argv.len > 0 and !std.mem.startsWith(u8, argv[0], "-")) {
        if (std.mem.eql(u8, argv[0], "list")) {
            result.subcommand = .list;
            index = 1;
        } else if (std.mem.eql(u8, argv[0], "show")) {
            result.subcommand = .show;
            index = 1;
        } else {
            return error.InvalidArguments;
        }
    }

    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            result.help = true;
            return result;
        } else if (std.mem.eql(u8, arg, "--json")) {
            result.json = true;
        } else if (std.mem.eql(u8, arg, "--refresh")) {
            result.refresh = true;
        } else if (std.mem.eql(u8, arg, "--host")) {
            if (index + 1 >= argv.len) return error.InvalidArguments;
            index += 1;
            const val = std.mem.trim(u8, argv[index], " \t");
            if (val.len == 0) return error.InvalidArguments;
            try hosts.append(arena, val);
        } else if (std.mem.startsWith(u8, arg, "--host=")) {
            const val = std.mem.trim(u8, arg["--host=".len..], " \t");
            if (val.len == 0) return error.InvalidArguments;
            try hosts.append(arena, val);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.InvalidArguments;
        } else if (result.subcommand == .show and result.target_host == null) {
            result.target_host = arg;
        } else {
            return error.InvalidArguments;
        }
    }

    if (result.subcommand == .show and result.target_host == null) {
        return error.InvalidArguments;
    }
    if (result.subcommand == .show) {
        try hosts.append(arena, result.target_host.?);
    }
    result.hosts = hosts.items;
    return result;
}

pub fn parseUsageArgs(arena: std.mem.Allocator, argv: []const []const u8) ParseError!UsageArgs {
    var result: UsageArgs = .{};
    var hosts: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;

    if (argv.len > 0 and !std.mem.startsWith(u8, argv[0], "-")) {
        result.view = UsageView.parse(argv[0]) orelse return error.InvalidArguments;
        index = 1;
    }

    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            result.help = true;
            return result;
        } else if (std.mem.eql(u8, arg, "--json")) {
            result.json = true;
        } else if (std.mem.eql(u8, arg, "--refresh")) {
            result.refresh = true;
        } else if (std.mem.eql(u8, arg, "--host")) {
            if (index + 1 >= argv.len) return error.InvalidArguments;
            index += 1;
            const val = std.mem.trim(u8, argv[index], " \t");
            if (val.len == 0) return error.InvalidArguments;
            try hosts.append(arena, val);
        } else if (std.mem.startsWith(u8, arg, "--host=")) {
            const val = std.mem.trim(u8, arg["--host=".len..], " \t");
            if (val.len == 0) return error.InvalidArguments;
            try hosts.append(arena, val);
        } else if (std.mem.eql(u8, arg, "--provider")) {
            if (index + 1 >= argv.len) return error.InvalidArguments;
            index += 1;
            result.provider = argv[index];
        } else if (std.mem.startsWith(u8, arg, "--provider=")) {
            result.provider = arg["--provider=".len..];
        } else if (std.mem.eql(u8, arg, "--model")) {
            if (index + 1 >= argv.len) return error.InvalidArguments;
            index += 1;
            result.model = argv[index];
        } else if (std.mem.startsWith(u8, arg, "--model=")) {
            result.model = arg["--model=".len..];
        } else if (std.mem.eql(u8, arg, "--range")) {
            if (index + 1 >= argv.len) return error.InvalidArguments;
            index += 1;
            const val = argv[index];
            if (!isValidRange(val)) return error.InvalidArguments;
            result.range = val;
        } else if (std.mem.startsWith(u8, arg, "--range=")) {
            const val = arg["--range=".len..];
            if (!isValidRange(val)) return error.InvalidArguments;
            result.range = val;
        } else {
            return error.InvalidArguments;
        }
    }

    result.hosts = hosts.items;
    return result;
}

pub fn isValidRange(raw: []const u8) bool {
    return std.mem.eql(u8, raw, insights_protocol.UsageRange.h24) or
        std.mem.eql(u8, raw, insights_protocol.UsageRange.d7) or
        std.mem.eql(u8, raw, insights_protocol.UsageRange.d30) or
        std.mem.eql(u8, raw, insights_protocol.UsageRange.all);
}

pub const HostMatchResult = union(enum) {
    matched: []const []const u8,
    unknown: []const u8,
    ambiguous: struct {
        selector: []const u8,
        candidates: []const insights_protocol.MachineOverviewRow,
    },
};

/// Resolves user-supplied host selectors (label, runtime_id, profile_id, or "local")
/// against the known hosts list into exact target IDs (runtime_id or profile_id).
pub fn resolveHostSelectors(
    arena: std.mem.Allocator,
    known: []const insights_protocol.MachineOverviewRow,
    selectors: []const []const u8,
) !HostMatchResult {
    var ids: std.ArrayList([]const u8) = .empty;
    for (selectors) |raw| {
        const selector = std.mem.trim(u8, raw, " \t");
        var matches: std.ArrayList(insights_protocol.MachineOverviewRow) = .empty;
        for (known) |row| {
            if (rowMatchesSelector(row, selector)) {
                try matches.append(arena, row);
            }
        }
        if (matches.items.len == 0) {
            return .{ .unknown = selector };
        }
        if (matches.items.len > 1) {
            // Exact runtime_id or profile_id beats a duplicate label.
            var exact_id: ?insights_protocol.MachineOverviewRow = null;
            var exact_count: usize = 0;
            for (matches.items) |row| {
                const is_exact = (row.runtime_id != null and std.mem.eql(u8, row.runtime_id.?, selector)) or
                    (row.profile_id != null and std.mem.eql(u8, row.profile_id.?, selector));
                if (is_exact) {
                    exact_id = row;
                    exact_count += 1;
                }
            }
            if (exact_count == 1) {
                const row = exact_id.?;
                const id = row.runtime_id orelse row.profile_id orelse row.label;
                try appendUnique(arena, &ids, id);
                continue;
            }
            return .{ .ambiguous = .{ .selector = selector, .candidates = matches.items } };
        }
        const row = matches.items[0];
        const id = row.runtime_id orelse row.profile_id orelse row.label;
        try appendUnique(arena, &ids, id);
    }
    return .{ .matched = ids.items };
}

fn rowMatchesSelector(row: insights_protocol.MachineOverviewRow, selector: []const u8) bool {
    if (row.local and (std.ascii.eqlIgnoreCase(selector, "local") or std.ascii.eqlIgnoreCase(selector, "this machine"))) {
        return true;
    }
    if (row.runtime_id) |rid| {
        if (std.mem.eql(u8, rid, selector)) return true;
    }
    if (row.profile_id) |pid| {
        if (std.mem.eql(u8, pid, selector)) return true;
    }
    return std.ascii.eqlIgnoreCase(row.label, selector);
}

fn appendUnique(arena: std.mem.Allocator, list: *std.ArrayList([]const u8), value: []const u8) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, value)) return;
    }
    try list.append(arena, value);
}

pub fn formatMachinesTableAlloc(
    allocator: std.mem.Allocator,
    overview: insights_protocol.MachinesOverviewResult,
    now_ms: i64,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    const w = &writer.writer;

    if (overview.hosts.len == 0) {
        try w.writeAll("No machines available.\n");
        return try writer.toOwnedSlice();
    }

    var name_width: usize = "MACHINE".len;
    for (overview.hosts) |row| {
        if (row.label.len > name_width) name_width = @min(row.label.len, 28);
    }

    try writePadded(w, "MACHINE", name_width + 2);
    try writePadded(w, "CPU", 7);
    try writePadded(w, "MEMORY", 18);
    try writePadded(w, "DISK FREE", 13);
    try w.writeAll("AGENTS\n");

    for (overview.hosts) |row| {
        try writePadded(w, row.label, name_width + 2);
        const healthy = std.mem.eql(u8, row.state, insights_protocol.HostState.ok);
        if (row.metrics) |m| {
            var cpu_buf: [24]u8 = undefined;
            const cpu_str = if (m.cpu) |cpu|
                std.fmt.bufPrint(&cpu_buf, "{d:.0}%", .{cpu.used_percent}) catch "n/a"
            else
                "n/a";
            try writePadded(w, cpu_str, 7);

            var mem_buf: [48]u8 = undefined;
            const mem_str = if (m.memory) |mem|
                formatMemRatio(&mem_buf, mem.used_bytes, mem.total_bytes)
            else
                "n/a";
            try writePadded(w, mem_str, 18);

            var disk_buf: [32]u8 = undefined;
            const disk_str = if (m.disks.len > 0)
                formatBytes(&disk_buf, m.disks[0].available_bytes)
            else
                "n/a";
            try writePadded(w, disk_str, 13);

            var agents_buf: [96]u8 = undefined;
            try w.writeAll(formatAgents(&agents_buf, m.agents));
            if (!healthy or row.stale) {
                try w.writeAll("  (");
                try writeHostStateSummary(w, row, now_ms);
                try w.writeByte(')');
            }
            try w.writeByte('\n');
        } else {
            try writeHostStateSummary(w, row, now_ms);
            try w.writeByte('\n');
        }
    }
    if (overview.restricted) {
        try w.writeAll("\nNote: restricted agent view (this machine only).\n");
    }
    return try writer.toOwnedSlice();
}

pub fn formatMachineDetailAlloc(
    allocator: std.mem.Allocator,
    row: insights_protocol.MachineOverviewRow,
    now_ms: i64,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    const w = &writer.writer;

    try w.print("{s}", .{row.label});
    if (row.local) try w.writeAll(" (this machine)");
    try w.writeByte('\n');
    try w.writeAll("  State:   ");
    try writeHostStateSummary(w, row, now_ms);
    try w.writeByte('\n');
    if (row.runtime_id) |rid| try w.print("  Runtime: {s}\n", .{rid});

    if (row.metrics) |m| {
        if (m.server_version.len > 0) {
            try w.print("  System:  {s}/{s} · Verde {s}\n", .{ m.os, m.arch, m.server_version });
        } else {
            try w.print("  System:  {s}/{s}\n", .{ m.os, m.arch });
        }
        if (m.cpu) |cpu| {
            try w.print("  CPU:     {d:.1}% ({d} cores)\n", .{ cpu.used_percent, cpu.cores });
        } else {
            try w.writeAll("  CPU:     unavailable\n");
        }
        if (m.memory) |mem| {
            var u_buf: [24]u8 = undefined;
            var t_buf: [24]u8 = undefined;
            try w.print("  Memory:  {s} / {s}", .{ formatBytes(&u_buf, mem.used_bytes), formatBytes(&t_buf, mem.total_bytes) });
            if (mem.available_bytes) |avail| {
                var a_buf: [24]u8 = undefined;
                try w.print(" ({s} available)", .{formatBytes(&a_buf, avail)});
            }
            if (mem.limited) try w.writeAll(" [cgroup limit]");
            try w.writeByte('\n');
        } else {
            try w.writeAll("  Memory:  unavailable\n");
        }
        if (m.disks.len == 0) {
            try w.writeAll("  Disks:   unavailable\n");
        } else {
            for (m.disks) |d| {
                var a_buf: [24]u8 = undefined;
                var t_buf: [24]u8 = undefined;
                try w.print("  Disk ({s}): {s} free / {s} total\n", .{ d.label, formatBytes(&a_buf, d.available_bytes), formatBytes(&t_buf, d.total_bytes) });
            }
        }
        var ag_buf: [96]u8 = undefined;
        try w.print("  Agents:  {s}\n", .{formatAgents(&ag_buf, m.agents)});
    }
    return try writer.toOwnedSlice();
}

pub fn formatUsageHumanAlloc(
    allocator: std.mem.Allocator,
    overview: insights_protocol.UsageOverviewResult,
    view: UsageView,
    now_ms: i64,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    const w = &writer.writer;

    switch (view) {
        .limits => {
            var any_limits_pending = false;
            for (overview.hosts) |h| {
                if (h.limits_pending) {
                    any_limits_pending = true;
                    break;
                }
            }
            if (overview.limits.len == 0) {
                if (any_limits_pending) {
                    try w.writeAll("Still reading provider plan limits... try again in a moment.\n");
                } else {
                    try w.writeAll("No provider plan limits reported.\n");
                }
            }
            for (overview.limits, 0..) |acct, idx| {
                if (idx > 0) try w.writeByte('\n');
                try w.writeAll(acct.label);
                if (acct.plan) |plan| try w.print(" · {s}", .{plan});
                if (acct.machine_labels.len > 0) {
                    try w.writeAll(" (");
                    for (acct.machine_labels, 0..) |ml, mi| {
                        if (mi > 0) try w.writeAll(", ");
                        try w.writeAll(ml);
                    }
                    try w.writeByte(')');
                }
                if (acct.stale) try w.writeAll(" [stale]");
                try w.writeByte('\n');

                if (acct.shared_uncertain) {
                    try w.writeAll("  Note: may be the same account as another machine.\n");
                }
                for (acct.windows) |win| {
                    const is_expired = (win.pace != null and std.mem.eql(u8, win.pace.?, insights_protocol.PaceStatus.reset_due)) or
                        (win.resets_at_ms != null and win.resets_at_ms.? <= now_ms);
                    try w.writeAll("  ");
                    try writePadded(w, win.label, 20);
                    if (is_expired) {
                        try w.writeAll("reset due · refresh\n");
                        continue;
                    }
                    const left = usage_view.remainingPercent(win);
                    if (left) |lp| {
                        var pbuf: [24]u8 = undefined;
                        const pstr = std.fmt.bufPrint(&pbuf, "{d:.0}% left", .{lp}) catch "n/a";
                        try writePadded(w, pstr, 12);
                    } else {
                        try writePadded(w, "n/a", 12);
                    }
                    if (win.resets_at_ms) |reset_ms| {
                        var rbuf: [48]u8 = undefined;
                        try writePadded(w, formatResetIn(&rbuf, now_ms, reset_ms), 22);
                    }
                    if (win.pace) |pace| {
                        try w.writeAll(paceLabel(pace));
                    }
                    try w.writeByte('\n');
                }
                if (acct.credits) |c| {
                    try w.print("  Account spend · {s}: ", .{c.label});
                    if (c.unlimited) {
                        try w.writeAll("unlimited");
                    } else if (c.balance != null or c.used != null) {
                        const cur = c.currency orelse "";
                        if (c.balance) |b| try w.print("{s}{d:.2} remaining", .{ currencyPrefix(cur), b });
                        if (c.balance != null and c.used != null) try w.writeAll(" · ");
                        if (c.used) |u| try w.print("{s}{d:.2} used", .{ currencyPrefix(cur), u });
                        if (c.limit) |l| try w.print(" / {s}{d:.2}", .{ currencyPrefix(cur), l });
                    } else {
                        try w.writeAll("available");
                    }
                    if (c.note) |n| try w.print(" ({s})", .{n});
                    try w.writeByte('\n');
                }
                if (!std.mem.eql(u8, acct.status, providers_protocol.UsageStatus.ok)) {
                    try w.print("  Status: {s}", .{acct.status});
                    if (acct.message) |m| try w.print(" — {s}", .{m});
                    try w.writeByte('\n');
                } else if (acct.message) |m| {
                    try w.print("  {s}\n", .{m});
                }
            }
        },
        .tokens => {
            const m = overview.measured;
            const total_tok = m.totals.totalTokens();
            try w.print("Measured tokens ({s}): {d} total  (in {d}, out {d}, cache read {d}, cache write {d})\n", .{
                overview.range,
                total_tok,
                m.totals.input,
                m.totals.output,
                m.totals.cache_read,
                m.totals.cache_write,
            });
            try w.print("Coverage: {d} of {d} turns reported tokens ({d} partial) · {d}/{d} hosts reporting · terminal sessions aren't included.\n", .{
                m.totals.turns_measured,
                m.totals.turns,
                m.totals.turns_partial,
                m.hosts_reporting,
                m.hosts_total,
            });
            if (m.by_provider.len > 0) {
                try w.writeAll("\nBy provider:\n");
                for (m.by_provider) |row| {
                    try w.print("  {s:<14} {d:>12} tokens  ({d}/{d} turns)\n", .{
                        row.provider,
                        row.totals.totalTokens(),
                        row.totals.turns_measured,
                        row.totals.turns,
                    });
                }
            }
            if (m.by_model.len > 0) {
                try w.writeAll("\nBy model:\n");
                for (m.by_model) |row| {
                    const model_label = if (row.model.len > 0) row.model else "(unknown model)";
                    try w.print("  {s}/{s:<26} {d:>12} tokens\n", .{ row.provider, model_label, row.totals.totalTokens() });
                }
            }
            if (m.by_machine.len > 1) {
                try w.writeAll("\nBy machine:\n");
                for (m.by_machine) |row| {
                    try w.print("  {s:<18} {d:>12} tokens\n", .{ row.label, row.totals.totalTokens() });
                }
            }
        },
        .cost => {
            const m = overview.measured;
            try w.print("Measured cost ({s}) — Not a bill:\n", .{overview.range});
            if (m.totals.cost.len == 0) {
                try w.writeAll("  No cost reported.\n");
            } else {
                for (m.totals.cost) |c| {
                    try w.print("  {s:<10} {s}{d:.4} ({s})\n", .{
                        c.basis,
                        currencyPrefix(c.currency),
                        @as(f64, @floatFromInt(c.micros)) / 1_000_000.0,
                        c.currency,
                    });
                }
            }
            const missing_cost = m.totals.turns -| m.totals.turns_with_cost;
            try w.print("Coverage: {d} of {d} turns have cost ({d} have no cost reported) · {d}/{d} hosts reporting · terminal sessions aren't included.\n", .{
                m.totals.turns_with_cost,
                m.totals.turns,
                missing_cost,
                m.hosts_reporting,
                m.hosts_total,
            });
            if (m.by_provider.len > 0) {
                try w.writeAll("\nBy provider:\n");
                for (m.by_provider) |row| {
                    try w.print("  {s:<14} ", .{row.provider});
                    if (row.totals.cost.len == 0) {
                        try w.writeAll("no cost reported");
                    } else {
                        for (row.totals.cost, 0..) |c, ci| {
                            if (ci > 0) try w.writeAll(" + ");
                            try w.print("{s} {s}{d:.4}", .{
                                c.basis,
                                currencyPrefix(c.currency),
                                @as(f64, @floatFromInt(c.micros)) / 1_000_000.0,
                            });
                        }
                    }
                    try w.writeByte('\n');
                }
            }
        },
    }

    // Mention non-ok or still-pending hosts explicitly so partial fleet data is never hidden.
    var saw_host_note = false;
    for (overview.hosts) |h| {
        const relevant_state = if (view == .limits) h.limits_state else h.measured_state;
        const relevant_msg = if (view == .limits) h.limits_message else h.measured_message;
        const relevant_pending = if (view == .limits) h.limits_pending else h.measured_pending;
        if (!std.mem.eql(u8, relevant_state, insights_protocol.HostState.ok) or relevant_pending) {
            if (!saw_host_note) {
                try w.writeAll("\nHost notes:\n");
                saw_host_note = true;
            }
            if (relevant_pending and std.mem.eql(u8, relevant_state, insights_protocol.HostState.ok)) {
                try w.print("  {s}: still reading...", .{h.label});
            } else {
                try w.print("  {s}: {s}", .{ h.label, relevant_state });
                if (relevant_msg) |msg| try w.print(" — {s}", .{msg});
            }
            try w.writeByte('\n');
        }
    }
    if (overview.restricted) {
        try w.writeAll("\nNote: restricted agent view (this machine only).\n");
    }
    return try writer.toOwnedSlice();
}

/// Builds a compact structured MCP JSON envelope for `list_machines`.
pub fn compactMachinesMcpAlloc(
    allocator: std.mem.Allocator,
    overview: insights_protocol.MachinesOverviewResult,
) ![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };

    var ok_count: usize = 0;
    for (overview.hosts) |h| {
        if (std.mem.eql(u8, h.state, insights_protocol.HostState.ok)) ok_count += 1;
    }

    try s.beginObject();
    try s.objectField("ok");
    try s.write(true);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("generated_at_ms");
    try s.write(overview.generated_at_ms);
    try s.objectField("restricted");
    try s.write(overview.restricted);
    try s.objectField("coverage");
    try s.beginObject();
    try s.objectField("hosts_total");
    try s.write(overview.hosts.len);
    try s.objectField("hosts_ok");
    try s.write(ok_count);
    try s.objectField("hosts_unavailable");
    try s.write(overview.hosts.len - ok_count);
    try s.endObject();
    try s.objectField("hosts");
    try s.write(overview.hosts);
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

/// Builds a compact structured MCP JSON envelope for `get_usage`:
/// limits sorted by least remaining % and capped at 20, models capped at 10,
/// time-series omitted, coverage and honesty notes included.
pub fn compactUsageMcpAlloc(
    allocator: std.mem.Allocator,
    overview: insights_protocol.UsageOverviewResult,
    view: UsageView,
) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sorted_limits = try arena.dupe(insights_protocol.MergedAccountLimit, overview.limits);
    std.mem.sort(insights_protocol.MergedAccountLimit, sorted_limits, {}, struct {
        fn minLeft(row: insights_protocol.MergedAccountLimit) f64 {
            var best: f64 = 101.0;
            for (row.windows) |w| {
                // Skip expired windows whose percentage is no longer current.
                if (w.pace) |p| if (std.mem.eql(u8, p, insights_protocol.PaceStatus.reset_due)) continue;
                if (usage_view.remainingPercent(w)) |left| {
                    if (left < best) best = left;
                }
            }
            return best;
        }
        fn lessThan(_: void, a: insights_protocol.MergedAccountLimit, b: insights_protocol.MergedAccountLimit) bool {
            const la = minLeft(a);
            const lb = minLeft(b);
            if (la != lb) return la < lb;
            return std.mem.order(u8, a.account_id, b.account_id) == .lt;
        }
    }.lessThan);
    const capped_limits = sorted_limits[0..@min(sorted_limits.len, MCP_MAX_LIMITS)];
    const capped_models = overview.measured.by_model[0..@min(overview.measured.by_model.len, MCP_MAX_MODELS)];

    var limits_hosts_ok: u32 = 0;
    var any_limits_pending = false;
    for (overview.hosts) |h| {
        if (std.mem.eql(u8, h.limits_state, insights_protocol.HostState.ok)) limits_hosts_ok += 1;
        if (h.limits_pending) any_limits_pending = true;
    }

    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };

    try s.beginObject();
    try s.objectField("ok");
    try s.write(true);
    try s.objectField("result");
    try s.beginObject();
    try s.objectField("view");
    try s.write(view.wireName());
    try s.objectField("generated_at_ms");
    try s.write(overview.generated_at_ms);
    try s.objectField("restricted");
    try s.write(overview.restricted);
    try s.objectField("range");
    try s.write(overview.range);
    try s.objectField("hosts");
    try s.write(overview.hosts);
    try s.objectField("coverage");
    try s.beginObject();
    if (view == .limits) {
        try s.objectField("hosts_reporting");
        try s.write(limits_hosts_ok);
        try s.objectField("hosts_total");
        try s.write(@as(u32, @intCast(overview.hosts.len)));
        try s.objectField("limits_pending");
        try s.write(any_limits_pending);
        try s.objectField("limits_truncated");
        try s.write(sorted_limits.len > MCP_MAX_LIMITS);
    } else {
        try s.objectField("hosts_reporting");
        try s.write(overview.measured.hosts_reporting);
        try s.objectField("hosts_total");
        try s.write(overview.measured.hosts_total);
        try s.objectField("since_ms");
        try s.write(overview.measured.since_ms);
        try s.objectField("turns");
        try s.write(overview.measured.totals.turns);
        try s.objectField("turns_measured");
        try s.write(overview.measured.totals.turns_measured);
        try s.objectField("turns_partial");
        try s.write(overview.measured.totals.turns_partial);
        try s.objectField("turns_with_cost");
        try s.write(overview.measured.totals.turns_with_cost);
        try s.objectField("models_truncated");
        try s.write(overview.measured.by_model.len > MCP_MAX_MODELS);
    }
    try s.endObject();

    if (view == .limits) {
        try s.objectField("limits");
        try s.write(capped_limits);
    } else {
        try s.objectField("measured");
        try s.beginObject();
        try s.objectField("totals");
        try s.write(overview.measured.totals);
        try s.objectField("by_provider");
        try s.write(overview.measured.by_provider);
        try s.objectField("by_model");
        try s.write(capped_models);
        try s.objectField("by_machine");
        try s.write(overview.measured.by_machine);
        try s.endObject();
    }

    try s.objectField("notes");
    try s.beginArray();
    if (overview.restricted) {
        try s.write("Restricted agent view: local machine only.");
    }
    if (view == .limits) {
        try s.write("Plan limits are account-wide and never summed across machines.");
    } else {
        try s.write("Measured totals include Verde chat runs since since_ms; agents run directly in terminals are not included.");
        if (view == .cost) {
            try s.write("Reported and estimated costs are kept separate and are not a billing statement.");
        }
    }
    try s.endArray();
    try s.endObject();
    try s.endObject();
    return try writer.toOwnedSlice();
}

fn writeHostStateSummary(w: *std.Io.Writer, row: insights_protocol.MachineOverviewRow, now_ms: i64) !void {
    const State = insights_protocol.HostState;
    const is_offline = std.mem.eql(u8, row.state, State.offline);
    const is_unresponsive = std.mem.eql(u8, row.state, State.unresponsive);
    if (row.message) |msg| {
        try w.writeAll(msg);
        if (is_offline and row.last_ok_ms != null and std.ascii.findIgnoreCase(msg, "last seen") == null) {
            var age_buf: [32]u8 = undefined;
            try w.print(" · last seen {s}", .{formatAge(&age_buf, now_ms, row.last_ok_ms.?)});
        } else if (is_unresponsive and row.sampled_at_ms != null and std.ascii.findIgnoreCase(msg, "values from") == null) {
            var age_buf: [32]u8 = undefined;
            try w.print(" · values from {s}", .{formatAge(&age_buf, now_ms, row.sampled_at_ms.?)});
        }
        return;
    }
    if (std.mem.eql(u8, row.state, State.ok)) {
        try w.writeAll("online");
    } else if (std.mem.eql(u8, row.state, State.connecting)) {
        try w.writeAll("connecting");
    } else if (is_offline) {
        if (row.last_ok_ms) |last| {
            var age_buf: [32]u8 = undefined;
            try w.print("offline · last seen {s}", .{formatAge(&age_buf, now_ms, last)});
        } else {
            try w.writeAll("offline");
        }
    } else if (is_unresponsive) {
        if (row.sampled_at_ms) |at| {
            var age_buf: [32]u8 = undefined;
            try w.print("not answering · values from {s}", .{formatAge(&age_buf, now_ms, at)});
        } else {
            try w.writeAll("not answering");
        }
    } else if (std.mem.eql(u8, row.state, State.access_revoked)) {
        try w.writeAll("access removed · pair again");
    } else if (std.mem.eql(u8, row.state, State.identity_changed)) {
        try w.writeAll("identity changed · review pairing");
    } else if (std.mem.eql(u8, row.state, State.no_permission)) {
        try w.writeAll("this pairing can't read machine status");
    } else if (std.mem.eql(u8, row.state, State.needs_update)) {
        try w.writeAll("update Verde on this machine");
    } else if (std.mem.eql(u8, row.state, State.needs_app)) {
        try w.writeAll("connects from the desktop app");
    } else {
        try w.writeAll(row.state);
    }
}

fn paceLabel(pace: []const u8) []const u8 {
    const Pace = insights_protocol.PaceStatus;
    if (std.mem.eql(u8, pace, Pace.on_pace)) return "on pace";
    if (std.mem.eql(u8, pace, Pace.ahead)) return "ahead of pace";
    if (std.mem.eql(u8, pace, Pace.under)) return "under pace";
    if (std.mem.eql(u8, pace, Pace.just_started)) return "window just started";
    if (std.mem.eql(u8, pace, Pace.reset_due)) return "reset due · refresh";
    return pace;
}

fn currencyPrefix(cur: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(cur, "USD")) return "$";
    if (std.ascii.eqlIgnoreCase(cur, "EUR")) return "€";
    if (std.ascii.eqlIgnoreCase(cur, "GBP")) return "£";
    return "";
}

fn formatAgents(buf: []u8, agents: insights_protocol.AgentCounts) []const u8 {
    const total = agents.working +| agents.waiting;
    if (total == 0 and agents.queued == 0) {
        return if (agents.terminal_known) "none" else "0 chats";
    }
    const prefix = if (agents.terminal_known) "" else "at least ";
    if (agents.working > 0 and agents.waiting > 0) {
        if (agents.queued > 0) {
            return std.fmt.bufPrint(buf, "{s}{d} working, {d} waiting, {d} queued", .{ prefix, agents.working, agents.waiting, agents.queued }) catch "active";
        }
        return std.fmt.bufPrint(buf, "{s}{d} working, {d} waiting", .{ prefix, agents.working, agents.waiting }) catch "active";
    }
    if (agents.working > 0) {
        if (agents.queued > 0) {
            return std.fmt.bufPrint(buf, "{s}{d} working, {d} queued", .{ prefix, agents.working, agents.queued }) catch "working";
        }
        return std.fmt.bufPrint(buf, "{s}{d} working", .{ prefix, agents.working }) catch "working";
    }
    if (agents.waiting > 0) {
        return std.fmt.bufPrint(buf, "{s}{d} waiting", .{ prefix, agents.waiting }) catch "waiting";
    }
    return std.fmt.bufPrint(buf, "{d} queued", .{agents.queued}) catch "queued";
}

fn formatMemRatio(buf: []u8, used: u64, total: u64) []const u8 {
    const gib: f64 = 1024.0 * 1024.0 * 1024.0;
    const u_gb = @as(f64, @floatFromInt(used)) / gib;
    const t_gb = @as(f64, @floatFromInt(total)) / gib;
    return std.fmt.bufPrint(buf, "{d:.1} / {d:.1} GB", .{ u_gb, t_gb }) catch "n/a";
}

fn formatBytes(buf: []u8, bytes: u64) []const u8 {
    const f: f64 = @floatFromInt(bytes);
    const tb: f64 = 1024.0 * 1024.0 * 1024.0 * 1024.0;
    const gb: f64 = 1024.0 * 1024.0 * 1024.0;
    const mb: f64 = 1024.0 * 1024.0;
    if (f >= tb) return std.fmt.bufPrint(buf, "{d:.1} TB", .{f / tb}) catch "n/a";
    if (f >= gb) return std.fmt.bufPrint(buf, "{d:.1} GB", .{f / gb}) catch "n/a";
    if (f >= mb) return std.fmt.bufPrint(buf, "{d:.0} MB", .{f / mb}) catch "n/a";
    return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "n/a";
}

fn formatResetIn(buf: []u8, now_ms: i64, reset_ms: i64) []const u8 {
    if (reset_ms <= now_ms) return "reset due";
    const diff_min = @divTrunc(reset_ms - now_ms, 60_000);
    if (diff_min < 60) return std.fmt.bufPrint(buf, "resets in {d}m", .{@max(diff_min, 1)}) catch "resets soon";
    const hours = @divTrunc(diff_min, 60);
    const mins = @mod(diff_min, 60);
    if (hours < 24) return std.fmt.bufPrint(buf, "resets in {d}h {d}m", .{ hours, mins }) catch "resets soon";
    const days = @divTrunc(hours, 24);
    const rem_h = @mod(hours, 24);
    return std.fmt.bufPrint(buf, "resets in {d}d {d}h", .{ days, rem_h }) catch "resets later";
}

fn formatAge(buf: []u8, now_ms: i64, then_ms: i64) []const u8 {
    if (now_ms <= then_ms) return "just now";
    const diff_s = @divTrunc(now_ms - then_ms, 1_000);
    if (diff_s < 60) return std.fmt.bufPrint(buf, "{d}s ago", .{diff_s}) catch "just now";
    const diff_m = @divTrunc(diff_s, 60);
    if (diff_m < 60) return std.fmt.bufPrint(buf, "{d}m ago", .{diff_m}) catch "recently";
    const diff_h = @divTrunc(diff_m, 60);
    if (diff_h < 24) return std.fmt.bufPrint(buf, "{d}h ago", .{diff_h}) catch "earlier";
    const diff_d = @divTrunc(diff_h, 24);
    return std.fmt.bufPrint(buf, "{d}d ago", .{diff_d}) catch "days ago";
}

fn writePadded(w: *std.Io.Writer, text: []const u8, width: usize) !void {
    try w.writeAll(text);
    if (text.len < width) {
        var i: usize = 0;
        while (i < width - text.len) : (i += 1) try w.writeByte(' ');
    } else {
        try w.writeByte(' ');
    }
}

test "parseMachinesArgs and parseUsageArgs validate flags and ranges" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const m1 = try parseMachinesArgs(arena, &.{ "--host", "studio", "--refresh", "--json" });
    try std.testing.expectEqual(MachinesSubcommand.list, m1.subcommand);
    try std.testing.expectEqual(@as(usize, 1), m1.hosts.len);
    try std.testing.expectEqualStrings("studio", m1.hosts[0]);
    try std.testing.expect(m1.refresh and m1.json);

    const m2 = try parseMachinesArgs(arena, &.{ "show", "build-box" });
    try std.testing.expectEqual(MachinesSubcommand.show, m2.subcommand);
    try std.testing.expectEqualStrings("build-box", m2.target_host.?);

    try std.testing.expectError(error.InvalidArguments, parseMachinesArgs(arena, &.{"show"}));
    try std.testing.expectError(error.InvalidArguments, parseUsageArgs(arena, &.{ "tokens", "--range", "99d" }));

    const usage_args = try parseUsageArgs(arena, &.{ "cost", "--provider", "claude", "--model", "opus", "--range", "30d", "--json" });
    try std.testing.expectEqual(UsageView.cost, usage_args.view);
    try std.testing.expectEqualStrings("claude", usage_args.provider.?);
    try std.testing.expectEqualStrings("opus", usage_args.model.?);
    try std.testing.expectEqualStrings("30d", usage_args.range);
}

test "resolveHostSelectors detects ambiguous labels and resolves exact ids" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const hosts = [_]insights_protocol.MachineOverviewRow{
        .{ .runtime_id = "rt-1", .profile_id = "p-1", .label = "studio", .state = "ok" },
        .{ .runtime_id = "rt-2", .profile_id = "p-2", .label = "studio", .state = "ok" },
    };

    const amb = try resolveHostSelectors(arena, &hosts, &.{"studio"});
    try std.testing.expect(amb == .ambiguous);
    try std.testing.expectEqual(@as(usize, 2), amb.ambiguous.candidates.len);

    const exact = try resolveHostSelectors(arena, &hosts, &.{"rt-2"});
    try std.testing.expect(exact == .matched);
    try std.testing.expectEqualStrings("rt-2", exact.matched[0]);

    const missing = try resolveHostSelectors(arena, &hosts, &.{"nope"});
    try std.testing.expect(missing == .unknown);
}

test "formatMachinesTableAlloc and compactUsageMcpAlloc enforce honesty and caps" {
    const alloc = std.testing.allocator;
    const now: i64 = 1_700_000_000_000;
    const gib: u64 = 1024 * 1024 * 1024;
    const machines_out = try formatMachinesTableAlloc(alloc, .{
        .generated_at_ms = now,
        .hosts = &.{
            .{
                .runtime_id = "rt-local",
                .label = "this machine",
                .local = true,
                .state = "ok",
                .metrics = .{
                    .runtime_id = "rt-local",
                    .sampled_at_ms = now,
                    .os = "linux",
                    .arch = "x86_64",
                    .cpu = .{ .used_percent = 23.0, .cores = 16 },
                    .memory = .{ .used_bytes = 12 * gib, .total_bytes = 24 * gib },
                    .disks = &.{.{ .id = "home", .label = "Home", .available_bytes = 50 * gib, .total_bytes = 500 * gib }},
                    .agents = .{ .working = 2, .waiting = 1, .queued = 0, .terminal_known = true },
                },
            },
            .{
                .runtime_id = "rt-off",
                .label = "build-box",
                .local = false,
                .state = "offline",
                .last_ok_ms = now - 2 * 3_600_000,
            },
        },
    }, now);
    defer alloc.free(machines_out);
    try std.testing.expect(std.mem.indexOf(u8, machines_out, "23%") != null);
    try std.testing.expect(std.mem.indexOf(u8, machines_out, "2 working, 1 waiting") != null);
    try std.testing.expect(std.mem.indexOf(u8, machines_out, "offline · last seen 2h ago") != null);

    // MCP compact usage sorts limits by least remaining % and omits series.
    const compact = try compactUsageMcpAlloc(alloc, .{
        .generated_at_ms = now,
        .restricted = true,
        .range = "7d",
        .limits = &.{
            .{
                .account_id = "codex-1",
                .provider = "codex",
                .label = "Codex",
                .status = "ok",
                .windows = &.{.{ .id = "p", .label = "Weekly", .used_percent = 20.0 }},
            },
            .{
                .account_id = "claude-1",
                .provider = "claude",
                .label = "Claude",
                .status = "ok",
                .windows = &.{.{ .id = "w", .label = "Weekly", .used_percent = 94.0 }},
            },
        },
    }, .limits);
    defer alloc.free(compact);
    const claude_pos = std.mem.indexOf(u8, compact, "claude-1").?;
    const codex_pos = std.mem.indexOf(u8, compact, "codex-1").?;
    try std.testing.expect(claude_pos < codex_pos);
    try std.testing.expect(std.mem.indexOf(u8, compact, "\"series\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "Restricted agent view") != null);
}

test "cli and mcp usage formatting handle offline message+age, reset_due, pending limits, and limits hosts_reporting" {
    const alloc = std.testing.allocator;
    const now: i64 = 1_700_000_000_000;

    // P1 #14: offline machine with message still appends last seen age.
    const machines_out = try formatMachinesTableAlloc(alloc, .{
        .generated_at_ms = now,
        .hosts = &.{.{
            .runtime_id = "rt-off",
            .label = "studio",
            .local = false,
            .state = "offline",
            .message = "connection refused",
            .last_ok_ms = now - 3 * 3_600_000,
        }},
    }, now);
    defer alloc.free(machines_out);
    try std.testing.expect(std.mem.indexOf(u8, machines_out, "connection refused · last seen 3h ago") != null);

    // P1 #15 + #16: reset_due hides stale % left; limits_pending shows reading message.
    const reset_out = try formatUsageHumanAlloc(alloc, .{
        .generated_at_ms = now,
        .range = "7d",
        .limits = &.{.{
            .account_id = "claude-1",
            .provider = "claude",
            .label = "Claude",
            .status = "ok",
            .windows = &.{.{
                .id = "five_hour",
                .label = "5-hour",
                .used_percent = 95.0,
                .resets_at_ms = now - 10_000,
                .pace = "reset_due",
            }},
        }},
    }, .limits, now);
    defer alloc.free(reset_out);
    try std.testing.expect(std.mem.indexOf(u8, reset_out, "reset due · refresh") != null);
    try std.testing.expect(std.mem.indexOf(u8, reset_out, "5% left") == null);

    const pending_out = try formatUsageHumanAlloc(alloc, .{
        .generated_at_ms = now,
        .range = "7d",
        .hosts = &.{.{
            .runtime_id = "rt-1",
            .label = "this machine",
            .local = true,
            .limits_state = "pending",
            .limits_pending = true,
            .measured_state = "ok",
        }},
    }, .limits, now);
    defer alloc.free(pending_out);
    try std.testing.expect(std.mem.indexOf(u8, pending_out, "Still reading provider plan limits") != null);

    // P1 #15 + #17: MCP limits view skips reset_due in min-left sorting, counts limits_state=="ok" hosts, and omits measured turn fields.
    const mcp_limits = try compactUsageMcpAlloc(alloc, .{
        .generated_at_ms = now,
        .range = "7d",
        .hosts = &.{
            .{ .runtime_id = "rt-1", .label = "local", .local = true, .limits_state = "ok", .measured_state = "offline" },
            .{ .runtime_id = "rt-2", .label = "remote", .local = false, .limits_state = "offline", .measured_state = "ok" },
        },
        .limits = &.{
            .{
                .account_id = "expired-1",
                .provider = "claude",
                .label = "Claude",
                .status = "ok",
                .windows = &.{.{ .id = "five_hour", .label = "5-hour", .used_percent = 99.0, .pace = "reset_due" }},
            },
            .{
                .account_id = "active-1",
                .provider = "codex",
                .label = "Codex",
                .status = "ok",
                .windows = &.{.{ .id = "primary", .label = "5-hour", .used_percent = 60.0, .pace = "on_pace" }},
            },
        },
    }, .limits);
    defer alloc.free(mcp_limits);
    const active_pos = std.mem.indexOf(u8, mcp_limits, "active-1").?;
    const expired_pos = std.mem.indexOf(u8, mcp_limits, "expired-1").?;
    try std.testing.expect(active_pos < expired_pos);
    try std.testing.expect(std.mem.indexOf(u8, mcp_limits, "\"hosts_reporting\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, mcp_limits, "\"turns\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, mcp_limits, "\"total_tokens\":") == null);
}
