//! JSON-RPC answers for `host.metrics`, `usage.summary`, `machines.overview`
//! and `usage.overview`.
//!
//! The daemon passes what only it knows (open turns, the store, who a token
//! belongs to) as callbacks in `Host`, so this file knows nothing of the
//! daemon. Call `handle` with no lock held: a first processor reading takes
//! 200 ms, and the overviews wait up to `wait_ms`.

const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless");
const platform_runtime = @import("platform_runtime");
const host_metrics = @import("../platform/host_metrics.zig");
const fleet_mod = @import("fleet.zig");
const provider_usage = @import("provider_usage.zig");

const insights = headless.insights_protocol;
const providers = headless.providers_protocol;
const log = std.log.scoped(.insights_rpc);

/// One per process, so each reading measures since the last one.
var daemon_sampler: host_metrics.Sampler = .{};

pub const Host = struct {
    /// Passed to each callback.
    context: *anyopaque,
    runtime_id: []const u8,
    server_version: []const u8,
    fleet: *fleet_mod.Fleet,
    remote: fleet_mod.RemoteSource,
    /// See `AgentCounter`.
    count_agents: *const fn (context: *anyopaque, arena: std.mem.Allocator) anyerror!insights.AgentCounts,
    /// `turn_usage.querySummary` under the store lock.
    usage_summary: *const fn (context: *anyopaque, arena: std.mem.Allocator, request: insights.UsageSummaryRequest) anyerror!insights.UsageSummaryResult,
    /// The access policy of the companion that `caller_token` proves, or null
    /// when it proves none. An error counts as null: never as more access.
    companion_policy: *const fn (context: *anyopaque, arena: std.mem.Allocator, caller_token: []const u8) anyerror!?fleet_mod.HostAccessPolicy,
    sampler: *host_metrics.Sampler = &daemon_sampler,
    /// Null reads the daemon's own service.
    provider_usage: ?*provider_usage.Service = null,

    fn limitsService(self: *const Host) *provider_usage.Service {
        return self.provider_usage orelse provider_usage.daemonService();
    }
};

pub fn isMethod(method: []const u8) bool {
    inline for (.{
        insights.METHOD_HOST_METRICS,
        insights.METHOD_USAGE_SUMMARY,
        insights.METHOD_MACHINES_OVERVIEW,
        insights.METHOD_USAGE_OVERVIEW,
    }) |name| if (std.mem.eql(u8, method, name)) return true;
    return false;
}

/// The whole JSON-RPC response, owned by the caller. `from_agent` is whether
/// the request carries agent marks; such a caller sees this machine only,
/// unless its `caller_token` proves a companion.
pub fn handle(
    allocator: std.mem.Allocator,
    host: Host,
    id_value: std.json.Value,
    method: []const u8,
    params: std.json.Value,
    from_agent: bool,
) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    return answer(allocator, arena, &host, id_value, method, params, from_agent) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidRequest => errorResponse(allocator, id_value, headless.protocol.ERR_INVALID_PARAMS, "invalid request for this method"),
        error.UnknownMethod => errorResponse(allocator, id_value, headless.protocol.ERR_UNKNOWN_METHOD, "unknown method"),
        else => blk: {
            log.warn("{s} failed: {s}", .{ method, @errorName(err) });
            break :blk errorResponse(allocator, id_value, headless.protocol.ERR_INTERNAL, "could not read this machine's numbers");
        },
    };
}

fn answer(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    host: *const Host,
    id_value: std.json.Value,
    method: []const u8,
    params: std.json.Value,
    from_agent: bool,
) ![]u8 {
    if (std.mem.eql(u8, method, insights.METHOD_HOST_METRICS)) {
        _ = try parseParams(insights.HostMetricsRequest, arena, params);
        return okResponse(allocator, id_value, try hostMetrics(host, arena));
    }
    if (std.mem.eql(u8, method, insights.METHOD_USAGE_SUMMARY)) {
        const request = try parseParams(insights.UsageSummaryRequest, arena, params);
        try fleet_mod.checkQuery(request.range, request.tz_offset_min);
        return okResponse(allocator, id_value, try host.usage_summary(host.context, arena, request));
    }
    if (std.mem.eql(u8, method, insights.METHOD_MACHINES_OVERVIEW)) {
        const request = try parseParams(insights.MachinesOverviewRequest, arena, params);
        return okResponse(allocator, id_value, try host.fleet.machines(arena, fleetCall(host, arena, request.caller_token, from_agent), request));
    }
    if (std.mem.eql(u8, method, insights.METHOD_USAGE_OVERVIEW)) {
        const request = try parseParams(insights.UsageOverviewRequest, arena, params);
        return okResponse(allocator, id_value, try host.fleet.usage(arena, fleetCall(host, arena, request.caller_token, from_agent), request));
    }
    return error.UnknownMethod;
}

fn fleetCall(host: *const Host, arena: std.mem.Allocator, caller_token: ?[]const u8, from_agent: bool) fleet_mod.Call {
    return .{
        .viewer = viewerOf(host, arena, caller_token, from_agent),
        .local = .{
            .context = @constCast(host),
            .runtime_id = host.runtime_id,
            .metrics = localMetrics,
            .summary = localSummary,
            .limits = localLimits,
        },
        .remote = host.remote,
    };
}

/// A token that proves nothing still says an agent asks, so it never widens
/// what the caller sees.
fn viewerOf(host: *const Host, arena: std.mem.Allocator, caller_token: ?[]const u8, from_agent: bool) fleet_mod.Viewer {
    const token = caller_token orelse "";
    if (token.len == 0) return if (from_agent) .agent else .person;
    const policy = host.companion_policy(host.context, arena, token) catch |err| {
        log.warn("could not check who asks: {s}", .{@errorName(err)});
        return .agent;
    };
    return if (policy) |found| .{ .companion = found } else .agent;
}

fn localMetrics(context: *anyopaque, arena: std.mem.Allocator) anyerror!insights.HostMetrics {
    const host: *const Host = @ptrCast(@alignCast(context));
    return hostMetrics(host, arena);
}

fn localSummary(context: *anyopaque, arena: std.mem.Allocator, request: insights.UsageSummaryRequest) anyerror!insights.UsageSummaryResult {
    const host: *const Host = @ptrCast(@alignCast(context));
    return host.usage_summary(host.context, arena, request);
}

fn localLimits(context: *anyopaque, arena: std.mem.Allocator, refresh: bool, wait_ms: u32) anyerror!fleet_mod.LocalLimits {
    const host: *const Host = @ptrCast(@alignCast(context));
    const service = host.limitsService();
    const rows = try service.collectWithin(arena, refresh, wait_ms);
    if (!service.anyRunning()) return .{ .rows = rows };
    // A provider that was never read has no answer yet, not a failed one.
    var known: std.ArrayList(providers.ProviderUsage) = .empty;
    for (rows) |row| {
        if (row.fetched_at_ms == 0 and std.mem.eql(u8, row.status, providers.UsageStatus.@"error")) continue;
        try known.append(arena, row);
    }
    return .{ .rows = known.items, .pending = true };
}

/// `host.metrics` for this machine. Parts that cannot be read are null.
pub fn hostMetrics(host: *const Host, arena: std.mem.Allocator) !insights.HostMetrics {
    const sample = host.sampler.sample();
    const disks = try arena.alloc(insights.DiskMetrics, sample.disks().len);
    for (sample.disks(), disks) |disk, *out| out.* = .{
        .id = disk.id,
        .label = disk.label,
        .available_bytes = disk.available_bytes,
        .total_bytes = disk.total_bytes,
    };
    return .{
        .runtime_id = host.runtime_id,
        .sampled_at_ms = platform_runtime.unixTimestampMs(),
        .os = @tagName(builtin.os.tag),
        .arch = @tagName(builtin.cpu.arch),
        .server_version = host.server_version,
        .cpu = if (sample.cpu) |cpu| .{ .used_percent = cpu.used_percent, .cores = cpu.cores } else null,
        .memory = if (sample.memory) |memory| .{
            .used_bytes = memory.used_bytes,
            .total_bytes = memory.total_bytes,
            .available_bytes = memory.available_bytes,
            .limited = memory.limited,
        } else null,
        .disks = disks,
        .agents = try host.count_agents(host.context, arena),
    };
}

// ---- Agent counts ----------------------------------------------------------------

/// Counts agents at work. Feed it every open turn, open question and running
/// terminal, then read `counts`. Chats that both wait and work count once, as
/// waiting. Only numbers leave it, so private chats show nothing else.
pub const AgentCounter = struct {
    arena: std.mem.Allocator,
    /// Whether each chat with a turn or a question waits for the person.
    chats: std.StringHashMapUnmanaged(bool) = .empty,
    working_terminals: u32 = 0,
    waiting_terminals: u32 = 0,
    queued: u32 = 0,

    pub const Activity = enum {
        working,
        waiting,

        /// `surface_completions.status`; null for any other status.
        pub fn fromSurfaceStatus(code: i64) ?Activity {
            return switch (code) {
                1 => .working,
                2 => .waiting,
                else => null,
            };
        }
    };

    /// A turn that has not ended; `.waiting` when it waits for approval.
    pub fn addTurn(self: *AgentCounter, workspace_id: []const u8, thread_id: []const u8, activity: Activity) !void {
        const key = try std.mem.concat(self.arena, u8, &.{ workspace_id, "\x00", thread_id });
        const entry = try self.chats.getOrPut(self.arena, key);
        const waited = entry.found_existing and entry.value_ptr.*;
        entry.value_ptr.* = waited or activity == .waiting;
    }

    /// A question a chat asked that has no answer yet.
    pub fn addQuestion(self: *AgentCounter, workspace_id: []const u8, thread_id: []const u8) !void {
        return self.addTurn(workspace_id, thread_id, .waiting);
    }

    pub fn addQueued(self: *AgentCounter, count: usize) void {
        self.queued +|= std.math.cast(u32, count) orelse std.math.maxInt(u32);
    }

    /// A terminal whose process still runs. `foreground_pid` is the leader of
    /// its foreground process group. On Linux a status left behind by an agent
    /// that has quit is not counted.
    pub fn addTerminal(self: *AgentCounter, activity: Activity, foreground_pid: ?usize) void {
        if (builtin.os.tag == .linux and !isAgentProcess(foreground_pid orelse return)) return;
        switch (activity) {
            .working => self.working_terminals +|= 1,
            .waiting => self.waiting_terminals +|= 1,
        }
    }

    pub fn counts(self: *const AgentCounter) insights.AgentCounts {
        var result: insights.AgentCounts = .{
            .working = self.working_terminals,
            .waiting = self.waiting_terminals,
            .queued = self.queued,
            .terminal_known = builtin.os.tag == .linux,
        };
        var it = self.chats.valueIterator();
        while (it.next()) |waits| if (waits.*) {
            result.waiting +|= 1;
        } else {
            result.working +|= 1;
        };
        return result;
    }
};

/// Whether the process is a terminal agent, by name. Linux only.
pub fn isAgentProcess(pid: usize) bool {
    if (builtin.os.tag != .linux or pid == 0) return false;
    var buffer: [512]u8 = undefined;
    const comm = std.mem.trim(u8, readProcFile(pid, "comm", &buffer) orelse return false, &std.ascii.whitespace);
    if (isAgentName(comm)) return true;
    if (!isScriptRuntime(comm)) return false;
    // Agents written in JavaScript or Python run under their runtime's name.
    return commandNamesAgent(readProcFile(pid, "cmdline", &buffer) orelse return false);
}

fn readProcFile(pid: usize, name: []const u8, buffer: []u8) ?[]const u8 {
    if (builtin.os.tag != .linux) return null;
    var path_buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/{s}", .{ pid, name }) catch return null;
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer _ = std.c.close(fd);
    const read = std.c.read(fd, buffer.ptr, buffer.len);
    return if (read <= 0) null else buffer[0..@intCast(read)];
}

/// Same names as the sidebar's `providerFromComm`, plus Pi.
fn isAgentName(name: []const u8) bool {
    for ([_][]const u8{ "claude", "codex", "opencode", "opencode2", "agent", "grok", "amp", "fx", "agy", "muse", "pi" }) |known| {
        if (std.mem.eql(u8, name, known)) return true;
    }
    return std.mem.startsWith(u8, name, "cursor") or std.mem.startsWith(u8, name, "muse-bin-");
}

fn isScriptRuntime(comm: []const u8) bool {
    // Node names its main thread "MainThread" in newer releases.
    for ([_][]const u8{ "node", "MainThread", "bun", "deno" }) |known| if (std.mem.eql(u8, comm, known)) return true;
    return std.mem.startsWith(u8, comm, "node-") or std.mem.startsWith(u8, comm, "python");
}

/// Whether the script a runtime was started with belongs to an agent:
/// `/usr/bin/codex`, `…/node_modules/@anthropic-ai/claude-code/cli.js`.
fn commandNamesAgent(cmdline: []const u8) bool {
    var args = std.mem.splitScalar(u8, cmdline, 0);
    _ = args.next();
    while (args.next()) |arg| {
        if (arg.len == 0 or arg[0] == '-') continue;
        // The first plain argument is the script; what follows is its own.
        var parts = std.mem.splitScalar(u8, arg, '/');
        while (parts.next()) |part| {
            for ([_][]const u8{ "claude-code", "opencode-ai", "pi-coding-agent" }) |package| if (std.mem.eql(u8, part, package)) return true;
        }
        return isAgentName(std.fs.path.stem(arg));
    }
    return false;
}

// ---- JSON-RPC --------------------------------------------------------------------

fn parseParams(comptime T: type, arena: std.mem.Allocator, params: std.json.Value) !T {
    return switch (params) {
        .null => .{},
        .object => std.json.parseFromValueLeaky(T, arena, params, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidRequest,
        },
        else => error.InvalidRequest,
    };
}

fn okResponse(allocator: std.mem.Allocator, id_value: std.json.Value, result: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id_value, .result = result }, .{});
}

fn errorResponse(allocator: std.mem.Allocator, id_value: std.json.Value, code: []const u8, message: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .jsonrpc = "2.0",
        .id = id_value,
        .@"error" = .{ .code = code, .message = message },
    }, .{});
}

// ---- Tests -----------------------------------------------------------------------

const testing = std.testing;
const remote_hosts = @import("remote_hosts.zig");

/// A machine with one paired host, and a companion that may not use it.
const Fixture = struct {
    fleet: fleet_mod.Fleet = .{ .allocator = testing.allocator },
    limits: provider_usage.Service = .{ .allocator = testing.allocator, .options = .{ .installed = nothingInstalled } },
    sampler: host_metrics.Sampler = .{},
    profile_reads: u32 = 0,

    fn host(self: *Fixture) Host {
        return .{
            .context = self,
            .runtime_id = "rt-local",
            .server_version = "1.2.3",
            .fleet = &self.fleet,
            .remote = .{ .context = self, .enabled = enabled, .saved = saved, .probe = probe, .fetch = fetch, .outcome_allocator = testing.allocator },
            .count_agents = countAgents,
            .usage_summary = usageSummary,
            .companion_policy = companionPolicy,
            .sampler = &self.sampler,
            .provider_usage = &self.limits,
        };
    }

    fn deinit(self: *Fixture) void {
        self.fleet.deinit();
        self.limits.deinit();
    }

    fn ask(self: *Fixture, method: []const u8, params_json: []const u8, from_agent: bool) !std.json.Parsed(std.json.Value) {
        const params = try std.json.parseFromSlice(std.json.Value, testing.allocator, params_json, .{});
        defer params.deinit();
        const response = try handle(testing.allocator, self.host(), .{ .integer = 7 }, method, params.value, from_agent);
        defer testing.allocator.free(response);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, response, .{ .allocate = .alloc_always });
        errdefer parsed.deinit();
        try testing.expectEqual(@as(i64, 7), parsed.value.object.get("id").?.integer);
        return parsed;
    }

    fn hostCount(self: *Fixture, params_json: []const u8, from_agent: bool) !usize {
        const parsed = try self.ask(insights.METHOD_MACHINES_OVERVIEW, params_json, from_agent);
        defer parsed.deinit();
        return parsed.value.object.get("result").?.object.get("hosts").?.array.items.len;
    }

    fn nothingInstalled(_: headless.provider_types.Provider) bool {
        return false;
    }
    fn enabled(_: *anyopaque) bool {
        return true;
    }
    fn saved(context: *anyopaque, arena: std.mem.Allocator) anyerror![]const remote_hosts.SavedProfile {
        const self: *Fixture = @ptrCast(@alignCast(context));
        self.profile_reads += 1;
        return arena.dupe(remote_hosts.SavedProfile, &.{.{ .profile_id = "p", .label = "Studio", .runtime_id = "rt-studio" }});
    }
    fn probe(_: *anyopaque, _: std.mem.Allocator, _: *const std.atomic.Value(bool)) anyerror![]const remote_hosts.ResolvedHost {
        return &.{};
    }
    fn fetch(_: *anyopaque, _: []const remote_hosts.FanOutTarget, _: remote_hosts.FanOutSink, _: *const std.atomic.Value(bool)) error{OutOfMemory}!void {}
    fn countAgents(_: *anyopaque, _: std.mem.Allocator) anyerror!insights.AgentCounts {
        return .{ .working = 2, .waiting = 1 };
    }
    fn usageSummary(_: *anyopaque, _: std.mem.Allocator, request: insights.UsageSummaryRequest) anyerror!insights.UsageSummaryResult {
        return .{ .runtime_id = "rt-local", .generated_at_ms = 1, .since_ms = 1, .to_ms = 2, .totals = .{ .turns = if (std.mem.eql(u8, request.range, "24h")) 1 else 9 } };
    }
    fn companionPolicy(_: *anyopaque, _: std.mem.Allocator, token: []const u8) anyerror!?fleet_mod.HostAccessPolicy {
        if (std.mem.eql(u8, token, "broken")) return error.StoreUnavailable;
        if (std.mem.eql(u8, token, "all")) return .{ .mode = .all };
        if (std.mem.eql(u8, token, "none")) return .{ .mode = .none };
        return null;
    }
};

test "insights: a machine answers about itself" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    {
        const parsed = try fixture.ask(insights.METHOD_HOST_METRICS, "null", false);
        defer parsed.deinit();
        const result = parsed.value.object.get("result").?.object;
        try testing.expectEqualStrings("rt-local", result.get("runtime_id").?.string);
        try testing.expectEqualStrings("1.2.3", result.get("server_version").?.string);
        try testing.expectEqual(@as(i64, 2), result.get("agents").?.object.get("working").?.integer);
        if (builtin.os.tag == .linux) try testing.expect(result.get("memory").? == .object);
    }
    {
        const parsed = try fixture.ask(insights.METHOD_USAGE_SUMMARY, "{\"range\":\"24h\",\"newer_field\":true}", false);
        defer parsed.deinit();
        try testing.expectEqual(@as(i64, 1), parsed.value.object.get("result").?.object.get("totals").?.object.get("turns").?.integer);
    }
    {
        const parsed = try fixture.ask(insights.METHOD_USAGE_OVERVIEW, "{\"parts\":\"measured\"}", false);
        defer parsed.deinit();
        try testing.expectEqual(@as(usize, 2), parsed.value.object.get("result").?.object.get("hosts").?.array.items.len);
    }
    for ([_][2][]const u8{
        .{ insights.METHOD_HOST_METRICS, "[]" },
        .{ insights.METHOD_USAGE_SUMMARY, "{\"range\":\"forever\"}" },
        .{ insights.METHOD_MACHINES_OVERVIEW, "{\"wait_ms\":-1}" },
        .{ insights.METHOD_USAGE_OVERVIEW, "{\"parts\":3}" },
    }) |case| {
        const parsed = try fixture.ask(case[0], case[1], false);
        defer parsed.deinit();
        try testing.expectEqualStrings(headless.protocol.ERR_INVALID_PARAMS, parsed.value.object.get("error").?.object.get("code").?.string);
    }
    try testing.expect(isMethod("machines.overview") and !isMethod("machines.other"));
}

test "insights: only a proven companion or a person learns of other machines" {
    var fixture: Fixture = .{};
    defer fixture.deinit();
    try testing.expectEqual(@as(usize, 1), try fixture.hostCount("{}", true));
    // A token that proves nothing, or cannot be checked, is an agent's.
    for ([_][]const u8{ "forged", "broken", "none" }) |token| {
        var buffer: [64]u8 = undefined;
        const params = try std.fmt.bufPrint(&buffer, "{{\"caller_token\":\"{s}\"}}", .{token});
        try testing.expectEqual(@as(usize, 1), try fixture.hostCount(params, false));
        try testing.expectEqual(@as(usize, 1), try fixture.hostCount(params, true));
    }
    try testing.expectEqual(@as(u32, 0), fixture.profile_reads);
    try testing.expectEqual(@as(usize, 2), try fixture.hostCount("{\"caller_token\":\"all\"}", true));
    try testing.expectEqual(@as(usize, 2), try fixture.hostCount("{}", false));
}

test "insights: a chat that waits counts once, and terminals only while their agent runs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var counter: AgentCounter = .{ .arena = arena_state.allocator() };
    try counter.addTurn("w", "working", .working);
    try counter.addTurn("w", "asks", .working);
    try counter.addQuestion("w", "asks");
    try counter.addQuestion("w", "asks");
    try counter.addTurn("w", "approval", .waiting);
    try counter.addTurn("other", "working", .working);
    counter.addQueued(3);
    // The test itself runs in the foreground here, and is no agent.
    counter.addTerminal(.working, if (builtin.os.tag == .linux) @intCast(std.c.getpid()) else null);
    const counts = counter.counts();
    const terminals: u32 = if (builtin.os.tag == .linux) 0 else 1;
    try testing.expectEqual(2 + terminals, counts.working);
    try testing.expectEqual(@as(u32, 2), counts.waiting);
    try testing.expectEqual(@as(u32, 3), counts.queued);
    try testing.expectEqual(builtin.os.tag == .linux, counts.terminal_known);
    try testing.expectEqual(AgentCounter.Activity.waiting, AgentCounter.Activity.fromSurfaceStatus(2).?);
    try testing.expectEqual(null, AgentCounter.Activity.fromSurfaceStatus(3));
}

test "insights: agents are recognised by their own name or the script their runtime runs" {
    for ([_][]const u8{ "claude", "codex", "opencode2", "cursor-agent", "agent", "muse-bin-x64", "pi" }) |name| try testing.expect(isAgentName(name));
    for ([_][]const u8{ "bash", "node", "vim", "pico", "claude-monitor", "" }) |name| try testing.expect(!isAgentName(name));
    try testing.expect(isScriptRuntime("MainThread") and isScriptRuntime("python3.13") and !isScriptRuntime("bash"));
    try testing.expect(commandNamesAgent("node\x00/usr/bin/codex\x00resume\x00"));
    try testing.expect(commandNamesAgent("node\x00--no-warnings\x00/lib/node_modules/@anthropic-ai/claude-code/cli.js\x00"));
    try testing.expect(!commandNamesAgent("node\x00/srv/app/server.js\x00codex\x00"));
    try testing.expect(!commandNamesAgent("node\x00"));
}
