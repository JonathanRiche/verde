//! `machines.overview` and `usage.overview`: this machine plus the paired ones,
//! for the owner of this computer.
//!
//! A request never waits for one host longer than it asked to, and never fails
//! because of one. Every (host, method) is read by at most one background
//! sweep at a time; requests join it, answer with what is ready, and mark the
//! rest `pending`. The last good answer of a host stays, marked `stale`, while
//! the host is away.
//!
//! Local numbers come from direct calls (`LocalSource`), never the network.
//! Who sees which host is decided here, before any profile, keyring or network
//! access: see `Viewer`.

const std = @import("std");
const headless = @import("headless");
const platform_runtime = @import("platform_runtime");
const remote_hosts = @import("remote_hosts.zig");
const remote_hosts_store = @import("remote_hosts_store.zig");

const access_protocol = headless.access_protocol;
const insights = headless.insights_protocol;
const providers = headless.providers_protocol;
const usage_view = headless.usage_view;
const HostState = insights.HostState;
const ResolvedHost = remote_hosts.ResolvedHost;
const log = std.log.scoped(.fleet);

/// How long a host is told to wait for its own providers. Shorter than the
/// deadline for its answer, so slow providers do not make the host look silent.
pub const REMOTE_LIMITS_WAIT_MS: u32 = 6_000;
/// Longest a sweep waits for hosts to connect before it reports them as is.
pub const PROBE_CONNECT_WAIT_MS: u64 = 1_500;
/// Token queries (range and time zone) kept per host.
const MAX_QUERIES: usize = 8;
const WAIT_POLL_MS: u64 = 20;
/// Shutdown waits this long for sweeps, which end early once told to.
const DEINIT_WAIT_MS: u64 = 5_000;

pub const HostAccessPolicy = remote_hosts_store.HostAccessPolicy;

/// Who asks. Same boundary as `remote.hosts.list`.
pub const Viewer = union(enum) {
    /// The app, the terminal CLI or the web owner: every host.
    person,
    /// A companion with a verified `caller_token`: the hosts its policy allows.
    companion: HostAccessPolicy,
    /// Any other agent, over CLI or MCP: this machine only.
    agent,

    fn seesRemote(self: Viewer) bool {
        return switch (self) {
            .person => true,
            .companion => |policy| policy.mode != .none,
            .agent => false,
        };
    }

    fn sees(self: Viewer, runtime_id: ?[]const u8) bool {
        return switch (self) {
            .person => true,
            .companion => |policy| if (runtime_id) |id| policy.allowsHost(id) else policy.mode == .all,
            .agent => false,
        };
    }

    fn restricted(self: Viewer) bool {
        return switch (self) {
            .person => false,
            .companion => |policy| policy.mode != .all,
            .agent => true,
        };
    }
};

pub const LocalLimits = struct {
    rows: []const providers.ProviderUsage = &.{},
    /// Some providers are still being read.
    pending: bool = false,
};

/// This machine's own numbers, read by direct calls. Results live in `arena`.
pub const LocalSource = struct {
    context: *anyopaque,
    runtime_id: []const u8,
    label: []const u8 = "This machine",
    metrics: *const fn (context: *anyopaque, arena: std.mem.Allocator) anyerror!insights.HostMetrics,
    summary: *const fn (context: *anyopaque, arena: std.mem.Allocator, request: insights.UsageSummaryRequest) anyerror!insights.UsageSummaryResult,
    limits: *const fn (context: *anyopaque, arena: std.mem.Allocator, refresh: bool, wait_ms: u32) anyerror!LocalLimits,
};

/// The paired hosts. `context` must stay valid until `Fleet.deinit` returns:
/// sweeps outlive the request that started them.
pub const RemoteSource = struct {
    context: *anyopaque,
    /// False with `VERDE_REMOTE_HOSTS=0`; nothing else here is called then.
    enabled: *const fn (context: *anyopaque) bool,
    /// Saved profiles, without keyring or network access.
    saved: *const fn (context: *anyopaque, arena: std.mem.Allocator) anyerror![]const remote_hosts.SavedProfile,
    /// The state of every host now. May take a few seconds.
    probe: *const fn (context: *anyopaque, arena: std.mem.Allocator, cancel: *const std.atomic.Value(bool)) anyerror![]const ResolvedHost,
    /// Asks the targets and hands over each answer once. Outcomes are freed
    /// with `outcome_allocator`.
    fetch: *const fn (context: *anyopaque, targets: []const remote_hosts.FanOutTarget, sink: remote_hosts.FanOutSink, cancel: *const std.atomic.Value(bool)) error{OutOfMemory}!void,
    outcome_allocator: std.mem.Allocator,
};

pub fn routerSource(router: *remote_hosts.Router) RemoteSource {
    const Calls = struct {
        fn get(context: *anyopaque) *remote_hosts.Router {
            return @ptrCast(@alignCast(context));
        }
        fn enabled(context: *anyopaque) bool {
            return get(context).isEnabled();
        }
        fn saved(context: *anyopaque, arena: std.mem.Allocator) anyerror![]const remote_hosts.SavedProfile {
            return get(context).savedProfilesAlloc(arena);
        }
        fn probe(context: *anyopaque, arena: std.mem.Allocator, cancel: *const std.atomic.Value(bool)) anyerror![]const ResolvedHost {
            return get(context).listHostsAlloc(arena, .{ .connect_wait_ms = PROBE_CONNECT_WAIT_MS, .cancel = cancel });
        }
        fn fetch(context: *anyopaque, targets: []const remote_hosts.FanOutTarget, sink: remote_hosts.FanOutSink, cancel: *const std.atomic.Value(bool)) error{OutOfMemory}!void {
            return get(context).fanOut(targets, sink, cancel);
        }
    };
    return .{
        .context = router,
        .enabled = Calls.enabled,
        .saved = Calls.saved,
        .probe = Calls.probe,
        .fetch = Calls.fetch,
        .outcome_allocator = router.allocator,
    };
}

pub const Call = struct {
    viewer: Viewer,
    local: LocalSource,
    remote: RemoteSource,
};

pub const Options = struct {
    now_ms: *const fn () i64 = platform_runtime.unixTimestampMs,
    metrics_ttl_ms: i64 = 5_000,
    measured_ttl_ms: i64 = 30_000,
    limits_ttl_ms: i64 = 60_000,
    /// A host that did not answer is asked again after this.
    failure_ttl_ms: i64 = 5_000,
    metrics_timeout_ms: u64 = 3_000,
    measured_timeout_ms: u64 = 4_000,
    limits_timeout_ms: u64 = 8_000,
    /// Least time between two forced reads of a host's plan limits.
    limits_refresh_floor_ms: i64 = 10_000,
};

/// One method asked of a host.
const Part = enum {
    metrics,
    measured,
    limits,

    fn method(self: Part) []const u8 {
        return switch (self) {
            .metrics => insights.METHOD_HOST_METRICS,
            .measured => insights.METHOD_USAGE_SUMMARY,
            .limits => providers.METHOD_PROVIDERS_USAGE,
        };
    }

    fn capability(self: Part) []const u8 {
        return switch (self) {
            .metrics => insights.HOST_METRICS_CAPABILITY,
            .measured => insights.USAGE_SUMMARY_CAPABILITY,
            .limits => headless.protocol.PROVIDERS_USAGE_CAPABILITY,
        };
    }

    fn ttlMs(self: Part, options: Options) i64 {
        return switch (self) {
            .metrics => options.metrics_ttl_ms,
            .measured => options.measured_ttl_ms,
            .limits => options.limits_ttl_ms,
        };
    }

    fn timeoutMs(self: Part, options: Options) u64 {
        return switch (self) {
            .metrics => options.metrics_timeout_ms,
            .measured => options.measured_timeout_ms,
            .limits => options.limits_timeout_ms,
        };
    }
};

/// What makes one host's token summary differ from another request's. Provider
/// and model filters are applied while merging, so changing them asks nobody.
const Query = struct {
    range: Range = .d7,
    tz_offset_min: i32 = 0,

    const Range = enum { h24, d7, d30, all };

    fn rangeName(self: Query) []const u8 {
        return switch (self.range) {
            .h24 => insights.UsageRange.h24,
            .d7 => insights.UsageRange.d7,
            .d30 => insights.UsageRange.d30,
            .all => insights.UsageRange.all,
        };
    }

    fn parse(range: []const u8, tz_offset_min: i32) error{InvalidRequest}!Query {
        // No time zone is more than 14 hours from UTC.
        if (tz_offset_min < -14 * 60 or tz_offset_min > 14 * 60) return error.InvalidRequest;
        inline for (.{ Range.h24, Range.d7, Range.d30, Range.all }) |value| {
            const query: Query = .{ .range = value, .tz_offset_min = tz_offset_min };
            if (std.mem.eql(u8, query.rangeName(), range)) return query;
        }
        return error.InvalidRequest;
    }
};

/// `error.InvalidRequest` unless a token summary for this range and time zone
/// can be made.
pub fn checkQuery(range: []const u8, tz_offset_min: i32) error{InvalidRequest}!void {
    _ = try Query.parse(range, tz_offset_min);
}

const Status = struct {
    /// A `HostState` constant.
    state: []const u8,
    /// Always a literal: nothing a host sends is repeated to the user.
    message: ?[]const u8 = null,

    fn isOk(self: Status) bool {
        return std.mem.eql(u8, self.state, HostState.ok);
    }
};

/// The latest knowledge about one method on one host.
const Slot = struct {
    status: Status = .{ .state = HostState.connecting },
    /// When `status` was found; null before the first attempt ended.
    checked_at_ms: ?i64 = null,
    /// Whole JSON-RPC answer of the last good read.
    good: ?[]u8 = null,
    good_at_ms: i64 = 0,
    /// A sweep owns this slot and will settle it.
    in_flight: bool = false,

    fn clear(self: *Slot, allocator: std.mem.Allocator) void {
        if (self.good) |text| allocator.free(text);
        self.good = null;
        self.good_at_ms = 0;
        self.checked_at_ms = null;
        self.status = .{ .state = HostState.connecting };
    }

    fn isDue(self: *const Slot, part: Part, options: Options, now_ms: i64, refresh: bool) bool {
        const checked_at = self.checked_at_ms orelse return true;
        const age = now_ms - checked_at;
        if (!self.status.isOk()) return refresh or age >= options.failure_ttl_ms;
        if (refresh) return part != .limits or age >= options.limits_refresh_floor_ms;
        return age >= part.ttlMs(options);
    }
};

const Measured = struct {
    query: Query,
    used_at_ms: i64,
    slot: Slot = .{},
};

const Host = struct {
    profile_id: []u8,
    runtime_id: ?[]u8,
    last_ok_ms: ?i64 = null,
    metrics: Slot = .{},
    limits: Slot = .{},
    measured: std.ArrayList(Measured) = .empty,

    fn destroy(self: *Host, allocator: std.mem.Allocator) void {
        self.forget(allocator);
        self.measured.deinit(allocator);
        if (self.runtime_id) |id| allocator.free(id);
        allocator.free(self.profile_id);
        allocator.destroy(self);
    }

    fn forget(self: *Host, allocator: std.mem.Allocator) void {
        self.metrics.clear(allocator);
        self.limits.clear(allocator);
        for (self.measured.items) |*entry| entry.slot.clear(allocator);
        self.last_ok_ms = null;
    }

    fn isBusy(self: *const Host) bool {
        if (self.metrics.in_flight or self.limits.in_flight) return true;
        for (self.measured.items) |*entry| if (entry.slot.in_flight) return true;
        return false;
    }

    fn find(self: *Host, part: Part, query: Query) ?*Slot {
        switch (part) {
            .metrics => return &self.metrics,
            .limits => return &self.limits,
            .measured => for (self.measured.items) |*entry| {
                if (std.meta.eql(entry.query, query)) return &entry.slot;
            },
        }
        return null;
    }

    /// `find`, making room for a new query by dropping the longest unused one.
    fn need(self: *Host, allocator: std.mem.Allocator, part: Part, query: Query, now_ms: i64) !*Slot {
        if (part != .measured) return self.find(part, query).?;
        for (self.measured.items) |*entry| if (std.meta.eql(entry.query, query)) {
            entry.used_at_ms = now_ms;
            return &entry.slot;
        };
        if (self.measured.items.len >= MAX_QUERIES) {
            var oldest: ?usize = null;
            for (self.measured.items, 0..) |*entry, index| {
                if (entry.slot.in_flight) continue;
                if (oldest == null or entry.used_at_ms < self.measured.items[oldest.?].used_at_ms) oldest = index;
            }
            if (oldest) |index| {
                self.measured.items[index].slot.clear(allocator);
                _ = self.measured.swapRemove(index);
            }
        }
        try self.measured.append(allocator, .{ .query = query, .used_at_ms = now_ms });
        return &self.measured.items[self.measured.items.len - 1].slot;
    }
};

/// One background pass over the slots a request found due.
const Sweep = struct {
    fleet: *Fleet,
    source: RemoteSource,
    arena: std.heap.ArenaAllocator,
    query: Query,
    refresh: bool,
    items: std.ArrayList(Item) = .empty,

    const Item = struct {
        profile_id: []const u8,
        /// The machine the profile led to when this was asked.
        runtime_id: ?[]const u8,
        part: Part,
        settled: bool = false,
    };

    fn destroy(self: *Sweep) void {
        const allocator = self.fleet.allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// One paired host as shown to a caller, with a copy of what is known.
const View = struct {
    profile: remote_hosts.SavedProfile,
    last_ok_ms: ?i64 = null,
    metrics: Reading = .{},
    limits: Reading = .{},
    measured: Reading = .{},

    const Reading = struct {
        status: Status = .{ .state = HostState.connecting },
        json: ?[]const u8 = null,
        good_at_ms: i64 = 0,
        pending: bool = false,
        stale: bool = false,
    };
};

pub const Fleet = struct {
    allocator: std.mem.Allocator,
    options: Options = .{},
    /// Guards `hosts` for short copies only; nothing is read or parsed under it.
    mutex: std.atomic.Mutex = .unlocked,
    hosts: std.StringHashMapUnmanaged(*Host) = .empty,
    sweeps: std.atomic.Value(usize) = .init(0),
    closing: std.atomic.Value(bool) = .init(false),

    /// Call before the router goes away. A sweep that will not end keeps its
    /// memory (leaked rather than freed under it); the process is exiting.
    pub fn deinit(self: *Fleet) void {
        self.closing.store(true, .release);
        var waited: u64 = 0;
        while (self.sweeps.load(.acquire) != 0) : (waited += 5) {
            if (waited >= DEINIT_WAIT_MS) {
                log.warn("leaving {d} fleet sweep(s) running at shutdown", .{self.sweeps.load(.acquire)});
                return;
            }
            platform_runtime.sleepMillis(5);
        }
        var it = self.hosts.valueIterator();
        while (it.next()) |host| host.*.destroy(self.allocator);
        self.hosts.deinit(self.allocator);
        self.hosts = .empty;
    }

    /// `machines.overview`. The answer lives in `arena`.
    pub fn machines(self: *Fleet, arena: std.mem.Allocator, call: Call, request: insights.MachinesOverviewRequest) !insights.MachinesOverviewResult {
        const deadline = monotonicMs() + @min(request.wait_ms, insights.MAX_WAIT_MS);
        const views = try self.startRemote(arena, call, request.hosts, &.{.metrics}, .{}, request.refresh);

        var rows: std.ArrayList(insights.MachineOverviewRow) = .empty;
        if (isAskedFor(request.hosts, call.local.runtime_id, null)) {
            const metrics: ?insights.HostMetrics = call.local.metrics(call.local.context, arena) catch |err| blk: {
                log.warn("could not read this machine's metrics: {s}", .{@errorName(err)});
                break :blk null;
            };
            const now = self.options.now_ms();
            try rows.append(arena, .{
                .runtime_id = call.local.runtime_id,
                .label = call.local.label,
                .local = true,
                .state = HostState.ok,
                .last_ok_ms = now,
                .sampled_at_ms = if (metrics) |sample| sample.sampled_at_ms else null,
                .metrics = metrics,
            });
        }
        self.waitFor(views, &.{.metrics}, .{}, deadline);
        try self.readViews(arena, views, .{});
        for (views) |*view| {
            const reading = view.metrics;
            const metrics = if (reading.json) |json| parseResult(insights.HostMetrics, arena, json) else null;
            try appendMachine(arena, &rows, .{
                .runtime_id = view.profile.runtime_id,
                .profile_id = view.profile.profile_id,
                .label = view.profile.label,
                .state = reading.status.state,
                .message = reading.status.message,
                .last_ok_ms = view.last_ok_ms,
                .sampled_at_ms = if (metrics != null) reading.good_at_ms else null,
                .stale = reading.stale,
                .pending = reading.pending,
                .metrics = metrics,
            });
        }
        return .{ .generated_at_ms = self.options.now_ms(), .restricted = call.viewer.restricted(), .hosts = rows.items };
    }

    /// `usage.overview`. The answer lives in `arena`. A part that was not asked
    /// for is reported as `ok` without data.
    pub fn usage(self: *Fleet, arena: std.mem.Allocator, call: Call, request: insights.UsageOverviewRequest) !insights.UsageOverviewResult {
        const deadline = monotonicMs() + @min(request.wait_ms, insights.MAX_WAIT_MS);
        const query = try Query.parse(request.range, request.tz_offset_min);
        const both = std.mem.eql(u8, request.parts, insights.UsageParts.both);
        const want_measured = both or std.mem.eql(u8, request.parts, insights.UsageParts.measured);
        const want_limits = both or std.mem.eql(u8, request.parts, insights.UsageParts.limits);
        if (!want_measured and !want_limits) return error.InvalidRequest;
        // The quick one first: both use the same connection to a host.
        const parts: []const Part = if (both) &.{ .measured, .limits } else if (want_measured) &.{.measured} else &.{.limits};
        const views = try self.startRemote(arena, call, request.hosts, parts, query, request.refresh);

        var inputs: std.ArrayList(usage_view.HostUsageInput) = .empty;
        if (isAskedFor(request.hosts, call.local.runtime_id, null)) {
            try inputs.append(arena, self.localUsage(arena, call.local, request, query, want_measured, want_limits, deadline));
        }
        self.waitFor(views, parts, query, deadline);
        try self.readViews(arena, views, query);
        for (views) |*view| {
            var input: usage_view.HostUsageInput = .{
                .runtime_id = view.profile.runtime_id,
                .profile_id = view.profile.profile_id,
                .label = view.profile.label,
                .last_ok_ms = view.last_ok_ms,
            };
            if (want_limits) {
                const reading = view.limits;
                input.limits_state = reading.status.state;
                input.limits_message = reading.status.message;
                input.limits_pending = reading.pending;
                input.limits_stale = reading.stale;
                input.limits_fetched_at_ms = reading.good_at_ms;
                if (reading.json) |json| if (parseResult(providers.UsageResult, arena, json)) |result| {
                    const rows = try arena.dupe(providers.ProviderUsage, result.providers);
                    // Old numbers must lose to another machine's fresh ones.
                    if (reading.stale) for (rows) |*row| {
                        row.stale = true;
                    };
                    input.limits = rows;
                };
            }
            if (want_measured) {
                const reading = view.measured;
                input.measured_state = reading.status.state;
                input.measured_message = reading.status.message;
                input.measured_pending = reading.pending;
                input.measured_stale = reading.stale;
                if (reading.json) |json| input.measured = parseResult(insights.UsageSummaryResult, arena, json);
            }
            try inputs.append(arena, input);
        }
        return usage_view.mergeUsage(arena, inputs.items, .{
            .now_ms = self.options.now_ms(),
            .range = query.rangeName(),
            .provider_filter = request.provider,
            .model_filter = request.model,
            .restricted = call.viewer.restricted(),
        });
    }

    fn localUsage(
        self: *Fleet,
        arena: std.mem.Allocator,
        local: LocalSource,
        request: insights.UsageOverviewRequest,
        query: Query,
        want_measured: bool,
        want_limits: bool,
        deadline: i64,
    ) usage_view.HostUsageInput {
        const now = self.options.now_ms();
        var input: usage_view.HostUsageInput = .{ .runtime_id = local.runtime_id, .label = local.label, .local = true, .last_ok_ms = now };
        if (want_measured) {
            // Unfiltered, like the other hosts': the merge applies the filters.
            if (local.summary(local.context, arena, .{ .range = query.rangeName(), .tz_offset_min = query.tz_offset_min })) |summary| {
                input.measured = summary;
            } else |err| {
                log.warn("could not read this machine's usage: {s}", .{@errorName(err)});
                input.measured_state = HostState.unresponsive;
                input.measured_message = "Verde could not read its usage records.";
            }
        }
        if (want_limits) {
            const left: u32 = @intCast(std.math.clamp(deadline - monotonicMs(), 0, insights.MAX_WAIT_MS));
            if (local.limits(local.context, arena, request.refresh, left)) |limits| {
                input.limits = limits.rows;
                input.limits_pending = limits.pending;
                input.limits_fetched_at_ms = now;
            } else |err| {
                log.warn("could not read this machine's plan limits: {s}", .{@errorName(err)});
                input.limits_state = HostState.unresponsive;
                input.limits_message = "Verde could not read plan limits.";
            }
        }
        return input;
    }

    /// The hosts this caller may see, with a sweep on its way for everything
    /// about them that is due.
    fn startRemote(
        self: *Fleet,
        arena: std.mem.Allocator,
        call: Call,
        asked: []const []const u8,
        parts: []const Part,
        query: Query,
        refresh: bool,
    ) ![]View {
        if (!call.viewer.seesRemote() or !call.remote.enabled(call.remote.context)) return &.{};
        const profiles = call.remote.saved(call.remote.context, arena) catch |err| {
            log.warn("could not read the paired machines: {s}", .{@errorName(err)});
            return &.{};
        };
        var views: std.ArrayList(View) = .empty;
        for (profiles) |profile| {
            if (!call.viewer.sees(profile.runtime_id)) continue;
            if (!isAskedFor(asked, profile.runtime_id, profile.profile_id)) continue;
            // This machine paired with itself is already listed.
            if (profile.runtime_id) |id| if (std.mem.eql(u8, id, call.local.runtime_id)) continue;
            try views.append(arena, .{ .profile = profile });
        }

        const sweep = try self.allocator.create(Sweep);
        sweep.* = .{ .fleet = self, .source = call.remote, .arena = .init(self.allocator), .query = query, .refresh = refresh };
        self.claimDue(sweep, profiles, views.items, parts) catch |err| {
            self.settleRest(sweep, .{ .state = HostState.connecting });
            sweep.destroy();
            return err;
        };
        if (sweep.items.items.len == 0 or self.closing.load(.acquire)) {
            self.settleRest(sweep, .{ .state = HostState.connecting });
            sweep.destroy();
            return views.items;
        }
        _ = self.sweeps.fetchAdd(1, .acq_rel);
        const thread = std.Thread.spawn(.{}, runSweep, .{sweep}) catch |err| {
            log.warn("could not start a fleet sweep: {s}", .{@errorName(err)});
            self.settleRest(sweep, .{ .state = HostState.connecting });
            sweep.destroy();
            _ = self.sweeps.fetchSub(1, .acq_rel);
            return views.items;
        };
        thread.detach();
        return views.items;
    }

    /// Marks each due slot as being read, which is what keeps two sweeps from
    /// asking one host the same thing.
    fn claimDue(self: *Fleet, sweep: *Sweep, profiles: []const remote_hosts.SavedProfile, views: []const View, parts: []const Part) !void {
        const arena = sweep.arena.allocator();
        const now = self.options.now_ms();
        self.lock();
        defer self.unlock();
        self.pruneLocked(profiles);
        for (views) |*view| {
            if (view.profile.needs_app) continue;
            const host = try self.hostLocked(view.profile);
            const profile_id = try arena.dupe(u8, host.profile_id);
            const runtime_id = if (host.runtime_id) |id| try arena.dupe(u8, id) else null;
            for (parts) |part| {
                const slot = try host.need(self.allocator, part, sweep.query, now);
                if (slot.in_flight or !slot.isDue(part, self.options, now, sweep.refresh)) continue;
                try sweep.items.append(arena, .{ .profile_id = profile_id, .runtime_id = runtime_id, .part = part });
                slot.in_flight = true;
            }
        }
    }

    fn hostLocked(self: *Fleet, profile: remote_hosts.SavedProfile) !*Host {
        if (self.hosts.get(profile.profile_id)) |host| {
            if (sameOptional(host.runtime_id, profile.runtime_id)) return host;
            // Paired with another machine now: its numbers are not that one's.
            const runtime_id = if (profile.runtime_id) |id| try self.allocator.dupe(u8, id) else null;
            if (host.runtime_id) |old| self.allocator.free(old);
            host.runtime_id = runtime_id;
            host.forget(self.allocator);
            return host;
        }
        const host = try self.allocator.create(Host);
        errdefer self.allocator.destroy(host);
        const profile_id = try self.allocator.dupe(u8, profile.profile_id);
        errdefer self.allocator.free(profile_id);
        const runtime_id = if (profile.runtime_id) |id| try self.allocator.dupe(u8, id) else null;
        errdefer if (runtime_id) |id| self.allocator.free(id);
        host.* = .{ .profile_id = profile_id, .runtime_id = runtime_id };
        try self.hosts.put(self.allocator, profile_id, host);
        return host;
    }

    /// Drops what is known about machines that are no longer paired.
    fn pruneLocked(self: *Fleet, profiles: []const remote_hosts.SavedProfile) void {
        restart: while (true) {
            var it = self.hosts.iterator();
            next: while (it.next()) |entry| {
                for (profiles) |profile| if (std.mem.eql(u8, profile.profile_id, entry.key_ptr.*)) continue :next;
                const host = entry.value_ptr.*;
                if (host.isBusy()) continue;
                _ = self.hosts.remove(host.profile_id);
                host.destroy(self.allocator);
                continue :restart;
            }
            return;
        }
    }

    fn waitFor(self: *Fleet, views: []const View, parts: []const Part, query: Query, deadline: i64) void {
        while (monotonicMs() < deadline and !self.closing.load(.acquire)) {
            if (!self.anyInFlight(views, parts, query)) return;
            platform_runtime.sleepMillis(WAIT_POLL_MS);
        }
    }

    fn anyInFlight(self: *Fleet, views: []const View, parts: []const Part, query: Query) bool {
        self.lock();
        defer self.unlock();
        for (views) |*view| {
            const host = self.hosts.get(view.profile.profile_id) orelse continue;
            for (parts) |part| if (host.find(part, query)) |slot| if (slot.in_flight) return true;
        }
        return false;
    }

    /// Copies what is known into the views.
    fn readViews(self: *Fleet, arena: std.mem.Allocator, views: []View, query: Query) !void {
        const now = self.options.now_ms();
        self.lock();
        defer self.unlock();
        for (views) |*view| {
            if (view.profile.needs_app) {
                const reading: View.Reading = .{ .status = .{ .state = HostState.needs_app, .message = "Connects from the desktop app." } };
                view.metrics = reading;
                view.limits = reading;
                view.measured = reading;
                continue;
            }
            const host = self.hosts.get(view.profile.profile_id) orelse continue;
            view.last_ok_ms = host.last_ok_ms;
            view.metrics = try self.readSlot(arena, .metrics, &host.metrics, now);
            view.limits = try self.readSlot(arena, .limits, &host.limits, now);
            if (host.find(.measured, query)) |slot| view.measured = try self.readSlot(arena, .measured, slot, now);
        }
    }

    fn readSlot(self: *const Fleet, arena: std.mem.Allocator, part: Part, slot: *const Slot, now: i64) !View.Reading {
        // Well past its freshness, not just due: a screen that asks again
        // every few seconds must not flicker.
        const old = now - slot.good_at_ms > 6 * part.ttlMs(self.options);
        return .{
            .status = slot.status,
            .json = if (slot.good) |json| try arena.dupe(u8, json) else null,
            .good_at_ms = slot.good_at_ms,
            .pending = slot.in_flight,
            .stale = slot.good != null and (old or !slot.status.isOk()),
        };
    }

    // ---- Sweep thread ------------------------------------------------------------

    fn runSweep(sweep: *Sweep) void {
        const self = sweep.fleet;
        self.sweepHosts(sweep) catch |err| log.warn("fleet sweep failed: {s}", .{@errorName(err)});
        self.settleRest(sweep, .{ .state = HostState.offline, .message = "Could not reach this machine." });
        sweep.destroy();
        // Last: deinit may free the hosts once this reaches zero.
        _ = self.sweeps.fetchSub(1, .acq_rel);
    }

    fn sweepHosts(self: *Fleet, sweep: *Sweep) !void {
        const arena = sweep.arena.allocator();
        const resolved = try sweep.source.probe(sweep.source.context, arena, &self.closing);
        var targets: std.ArrayList(remote_hosts.FanOutTarget) = .empty;
        var indices: std.ArrayList(usize) = .empty;
        for (sweep.items.items, 0..) |*item, index| {
            const host = findHost(resolved, item.profile_id) orelse {
                self.settle(sweep, index, .{ .state = HostState.connecting }, null);
                continue;
            };
            if (classify(host, item.part)) |status| {
                self.settle(sweep, index, status, null);
                continue;
            }
            // Its first connection may have just told Verde which machine it is.
            if (item.runtime_id != null and !sameOptional(item.runtime_id, host.runtime_id)) {
                self.settle(sweep, index, .{ .state = HostState.connecting }, null);
                continue;
            }
            try indices.append(arena, index);
            try targets.append(arena, .{
                .profile_id = host.profile_id,
                .expected_runtime_id = host.runtime_id.?,
                .method = item.part.method(),
                .params = try requestParams(arena, item.part, sweep.query, sweep.refresh),
                .timeout_ms = item.part.timeoutMs(self.options),
            });
        }
        var receiver: Receiver = .{ .sweep = sweep, .indices = indices.items };
        try sweep.source.fetch(sweep.source.context, targets.items, .{ .context = &receiver, .on_result = Receiver.onResult }, &self.closing);
    }

    const Receiver = struct {
        sweep: *Sweep,
        indices: []const usize,

        fn onResult(context: *anyopaque, target: usize, result: remote_hosts.TimedCallError!remote_hosts.CallOutcome) void {
            const self: *Receiver = @ptrCast(@alignCast(context));
            const sweep = self.sweep;
            const index = self.indices[target];
            var outcome = result catch |err| {
                sweep.fleet.settle(sweep, index, statusOfError(err), null);
                return;
            };
            defer outcome.deinit(sweep.source.outcome_allocator);
            if (outcome.rpc_error_code) |code| {
                const denied = std.mem.eql(u8, code, "insufficient_scope") or std.mem.eql(u8, code, "forbidden");
                sweep.fleet.settle(sweep, index, if (denied) NO_PERMISSION else NOT_READABLE, null);
                return;
            }
            var scratch = std.heap.ArenaAllocator.init(sweep.fleet.allocator);
            defer scratch.deinit();
            const readable = switch (sweep.items.items[index].part) {
                .metrics => parseResult(insights.HostMetrics, scratch.allocator(), outcome.json) != null,
                .measured => parseResult(insights.UsageSummaryResult, scratch.allocator(), outcome.json) != null,
                .limits => parseResult(providers.UsageResult, scratch.allocator(), outcome.json) != null,
            };
            if (!readable) return sweep.fleet.settle(sweep, index, NOT_READABLE, null);
            sweep.fleet.settle(sweep, index, .{ .state = HostState.ok }, outcome.json);
        }
    };

    /// Ends one slot's read. A null status keeps the one it had.
    fn settle(self: *Fleet, sweep: *Sweep, index: usize, status: ?Status, json: ?[]const u8) void {
        const item = &sweep.items.items[index];
        if (item.settled) return;
        item.settled = true;
        const copy: ?[]u8 = if (json) |text| self.allocator.dupe(u8, text) catch null else null;
        const now = self.options.now_ms();
        self.lock();
        defer self.unlock();
        // A claimed slot is neither dropped nor pruned.
        const host = self.hosts.get(item.profile_id).?;
        const slot = host.find(item.part, sweep.query).?;
        slot.in_flight = false;
        // Paired with another machine meanwhile: this says nothing about it.
        if (!sameOptional(host.runtime_id, item.runtime_id)) return;
        slot.checked_at_ms = now;
        if (json != null and copy == null) return;
        if (status) |found| slot.status = found;
        const text = copy orelse return;
        if (slot.good) |old| self.allocator.free(old);
        slot.good = text;
        slot.good_at_ms = now;
        host.last_ok_ms = now;
    }

    fn settleRest(self: *Fleet, sweep: *Sweep, status: Status) void {
        for (0..sweep.items.items.len) |index| self.settle(sweep, index, status, null);
    }

    fn lock(self: *Fleet) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Fleet) void {
        self.mutex.unlock();
    }
};

const NO_PERMISSION: Status = .{ .state = HostState.no_permission, .message = "This pairing can't read machine status." };
const NOT_READABLE: Status = .{ .state = HostState.unresponsive, .message = "This machine answered, but not with readable numbers." };
const NOT_ANSWERING: Status = .{ .state = HostState.unresponsive, .message = "Not answering." };

/// Why a host cannot be asked for `part`, or null when it can. An older host is
/// recognised by its capabilities: its gateway answers an unknown method with
/// `forbidden`, which reads like a missing permission.
fn classify(host: ResolvedHost, part: Part) ?Status {
    if (host.access_revoked) return .{ .state = HostState.access_revoked, .message = "Access removed. Pair again." };
    if (host.identity_changed) return .{ .state = HostState.identity_changed, .message = "This isn't the machine you paired. Review it in Settings." };
    if (host.offline) return .{ .state = HostState.offline, .message = "Offline." };
    if (!host.ready) {
        const reason = host.not_ready_reason orelse "connecting";
        if (std.mem.eql(u8, reason, "credential_unavailable")) return .{ .state = HostState.needs_app, .message = "Open Verde on this computer to unlock this pairing, or pair again." };
        if (std.mem.eql(u8, reason, "identity_verification_required")) return .{ .state = HostState.needs_app, .message = "Confirm this machine in the desktop app first." };
        if (std.mem.eql(u8, reason, "unsupported")) return .{ .state = HostState.offline, .message = "Its Verde can't talk to this one. Update both." };
        if (std.mem.eql(u8, reason, "failed")) return .{ .state = HostState.offline, .message = "Could not connect." };
        if (std.mem.eql(u8, host.phase, "disabled")) return .{ .state = HostState.offline, .message = "Turned off in Settings." };
        return .{ .state = HostState.connecting };
    }
    if (host.runtime_id == null) return .{ .state = HostState.connecting };
    if (host.access_known and host.scope_mask & access_protocol.scopeBit(.runtime_read) == 0) return NO_PERMISSION;
    if (!host.capabilities_known) return if (host.meta_failed) NOT_ANSWERING else .{ .state = HostState.connecting };
    if (!remote_hosts.containsString(host.capabilities, part.capability())) return .{ .state = HostState.needs_update, .message = "Update Verde on this machine." };
    return null;
}

/// Null when the attempt says nothing about the host.
fn statusOfError(err: remote_hosts.TimedCallError) ?Status {
    return switch (err) {
        error.HostTimedOut => NOT_ANSWERING,
        error.HostOffline, error.UnknownHost => .{ .state = HostState.offline, .message = "Offline." },
        error.HostNotReady => .{ .state = HostState.connecting },
        error.HostIdentityChanged, error.HostInstanceChanged => .{ .state = HostState.identity_changed, .message = "This isn't the machine you paired. Review it in Settings." },
        error.HostAccessRevoked => .{ .state = HostState.access_revoked, .message = "Access removed. Pair again." },
        error.HostPermissionDenied => NO_PERMISSION,
        error.HostBusy, error.OutOfMemory, error.RemoteRequestCanceled, error.RemoteHostsDisabled, error.UnsupportedRemoteMethod => null,
    };
}

fn requestParams(arena: std.mem.Allocator, part: Part, query: Query, refresh: bool) !std.json.Value {
    var params: std.json.ObjectMap = .empty;
    switch (part) {
        .metrics => {},
        .measured => {
            try params.put(arena, "range", .{ .string = query.rangeName() });
            try params.put(arena, "tz_offset_min", .{ .integer = query.tz_offset_min });
        },
        .limits => {
            try params.put(arena, "refresh", .{ .bool = refresh });
            try params.put(arena, "wait_ms", .{ .integer = REMOTE_LIMITS_WAIT_MS });
        },
    }
    return .{ .object = params };
}

fn parseResult(comptime T: type, arena: std.mem.Allocator, json: []const u8) ?T {
    const Envelope = struct { result: T };
    var parsed = std.json.parseFromSliceLeaky(Envelope, arena, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    sanitizeIngested(T, arena, &parsed.result);
    return parsed.result;
}

fn sanitizeIngested(comptime T: type, arena: std.mem.Allocator, value: *T) void {
    if (T == insights.HostMetrics) {
        if (value.cpu) |*cpu| {
            if (!std.math.isFinite(cpu.used_percent)) {
                value.cpu = null;
            } else {
                cpu.used_percent = std.math.clamp(cpu.used_percent, 0.0, 100.0);
            }
        }
        return;
    }
    if (T == providers.UsageResult) {
        const clean_provs = arena.dupe(providers.ProviderUsage, value.providers) catch return;
        for (clean_provs) |*prov| {
            if (prov.windows.len > 0) {
                const clean_wins = arena.dupe(providers.UsageWindow, prov.windows) catch continue;
                for (clean_wins) |*win| {
                    if (win.used_percent) |u| {
                        win.used_percent = if (std.math.isFinite(u)) std.math.clamp(u, 0.0, 100.0) else null;
                    }
                    if (win.elapsed_percent) |e| {
                        win.elapsed_percent = if (std.math.isFinite(e)) std.math.clamp(e, 0.0, 100.0) else null;
                    }
                }
                prov.windows = clean_wins;
            }
            if (prov.credits) |*c| {
                if (c.used) |v| if (!std.math.isFinite(v)) {
                    c.used = null;
                };
                if (c.limit) |v| if (!std.math.isFinite(v)) {
                    c.limit = null;
                };
                if (c.balance) |v| if (!std.math.isFinite(v)) {
                    c.balance = null;
                };
                if (c.used_percent) |v| if (!std.math.isFinite(v)) {
                    c.used_percent = null;
                };
            }
        }
        value.providers = clean_provs;
    }
}

/// Two profiles may lead to one machine: it is listed once, by the profile
/// that works.
fn appendMachine(arena: std.mem.Allocator, rows: *std.ArrayList(insights.MachineOverviewRow), row: insights.MachineOverviewRow) !void {
    if (row.runtime_id) |id| for (rows.items) |*existing| {
        if (existing.runtime_id == null or !std.mem.eql(u8, existing.runtime_id.?, id)) continue;
        const ok = std.mem.eql(u8, row.state, HostState.ok);
        const existing_ok = std.mem.eql(u8, existing.state, HostState.ok);
        if (!existing.local and ok and !existing_ok) existing.* = row;
        return;
    };
    try rows.append(arena, row);
}

fn findHost(hosts: []const ResolvedHost, profile_id: []const u8) ?ResolvedHost {
    for (hosts) |host| if (std.mem.eql(u8, host.profile_id, profile_id)) return host;
    return null;
}

fn isAskedFor(asked: []const []const u8, runtime_id: ?[]const u8, profile_id: ?[]const u8) bool {
    if (asked.len == 0) return true;
    for (asked) |id| {
        if (runtime_id) |own| if (std.mem.eql(u8, id, own)) return true;
        if (profile_id) |own| if (std.mem.eql(u8, id, own)) return true;
    }
    return false;
}

fn sameOptional(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn monotonicMs() i64 {
    return @intCast(platform_runtime.monotonicTimestampNs() / std.time.ns_per_ms);
}

// ---- Tests -----------------------------------------------------------------------

const testing = std.testing;

/// This machine and any number of made-up hosts, answering without a network.
const FakeSources = struct {
    hosts: []const FakeHost = &.{},
    is_enabled: bool = true,
    saved_calls: std.atomic.Value(u32) = .init(0),
    probes: std.atomic.Value(u32) = .init(0),
    fetches: [3]std.atomic.Value(u32) = @splat(.init(0)),
    /// Hosts of this kind are away until this is cleared.
    is_away: std.atomic.Value(bool) = .init(false),
    limits_refresh_seen: std.atomic.Value(bool) = .init(false),
    /// Answers wait for this, so a test can look while a read is running.
    hold_answers: std.atomic.Value(bool) = .init(false),
    asked_filtered_summary: bool = false,

    const Behavior = enum { healthy, hung, offline, old, sometimes_away, revoked, changed, no_permission, silent_meta, garbage };
    const FakeHost = struct { id: []const u8, runtime_id: ?[]const u8 = null, behavior: Behavior = .healthy, needs_app: bool = false };

    const ALL_CAPABILITIES = [_][]const u8{ insights.HOST_METRICS_CAPABILITY, insights.USAGE_SUMMARY_CAPABILITY, headless.protocol.PROVIDERS_USAGE_CAPABILITY };
    const OLD_CAPABILITIES = [_][]const u8{headless.protocol.PROVIDERS_USAGE_CAPABILITY};

    fn call(self: *FakeSources, viewer: Viewer) Call {
        return .{
            .viewer = viewer,
            .local = .{ .context = self, .runtime_id = "rt-local", .metrics = localMetrics, .summary = localSummary, .limits = localLimits },
            .remote = .{ .context = self, .enabled = enabled, .saved = saved, .probe = probe, .fetch = fetch, .outcome_allocator = testing.allocator },
        };
    }

    fn of(context: *anyopaque) *FakeSources {
        return @ptrCast(@alignCast(context));
    }

    fn fetched(self: *const FakeSources, part: Part) u32 {
        return self.fetches[@backingInt(part)].load(.acquire);
    }

    fn remoteCalls(self: *const FakeSources) u32 {
        return self.saved_calls.load(.acquire) + self.probes.load(.acquire) + self.fetched(.metrics) + self.fetched(.measured) + self.fetched(.limits);
    }

    fn localMetrics(_: *anyopaque, _: std.mem.Allocator) anyerror!insights.HostMetrics {
        return .{ .runtime_id = "rt-local", .sampled_at_ms = 1, .os = "linux", .arch = "x86_64", .agents = .{ .working = 1 } };
    }

    fn localSummary(context: *anyopaque, _: std.mem.Allocator, request: insights.UsageSummaryRequest) anyerror!insights.UsageSummaryResult {
        if (request.provider != null or request.model != null) of(context).asked_filtered_summary = true;
        return .{
            .runtime_id = "rt-local",
            .generated_at_ms = 1,
            .since_ms = 1,
            .to_ms = 2,
            .totals = .{ .turns = 1, .turns_measured = 1, .input = 100 },
            .models = &.{.{ .provider = "codex", .model = "m", .totals = .{ .turns = 1, .turns_measured = 1, .input = 100 } }},
        };
    }

    fn localLimits(_: *anyopaque, _: std.mem.Allocator, _: bool, _: u32) anyerror!LocalLimits {
        return .{ .rows = &.{.{ .provider = "codex", .label = "Codex", .status = "ok", .fetched_at_ms = 1, .account_key = "same-account" }} };
    }

    fn enabled(context: *anyopaque) bool {
        return of(context).is_enabled;
    }

    fn saved(context: *anyopaque, arena: std.mem.Allocator) anyerror![]const remote_hosts.SavedProfile {
        const self = of(context);
        _ = self.saved_calls.fetchAdd(1, .acq_rel);
        const profiles = try arena.alloc(remote_hosts.SavedProfile, self.hosts.len);
        for (self.hosts, profiles) |host, *out| out.* = .{ .profile_id = host.id, .label = host.id, .runtime_id = host.runtime_id, .needs_app = host.needs_app };
        return profiles;
    }

    fn probe(context: *anyopaque, arena: std.mem.Allocator, _: *const std.atomic.Value(bool)) anyerror![]const ResolvedHost {
        const self = of(context);
        _ = self.probes.fetchAdd(1, .acq_rel);
        const resolved = try arena.alloc(ResolvedHost, self.hosts.len);
        for (self.hosts, resolved) |host, *out| {
            const is_offline = host.behavior == .offline or (host.behavior == .sometimes_away and self.is_away.load(.acquire));
            out.* = .{
                .profile_id = host.id,
                .runtime_id = host.runtime_id,
                .instance_id = null,
                .label = host.id,
                .phase = "connected",
                .ready = !is_offline and host.behavior != .revoked and host.behavior != .changed,
                .offline = is_offline,
                .access_revoked = host.behavior == .revoked,
                .identity_changed = host.behavior == .changed,
                .access_known = true,
                .scope_mask = if (host.behavior == .no_permission) 0 else access_protocol.scopeBit(.runtime_read),
                .capabilities_known = host.behavior != .silent_meta,
                .meta_failed = host.behavior == .silent_meta,
                .capabilities = switch (host.behavior) {
                    .old => &OLD_CAPABILITIES,
                    .silent_meta => &.{},
                    else => &ALL_CAPABILITIES,
                },
            };
        }
        return resolved;
    }

    fn fetch(context: *anyopaque, targets: []const remote_hosts.FanOutTarget, sink: remote_hosts.FanOutSink, cancel: *const std.atomic.Value(bool)) error{OutOfMemory}!void {
        const self = of(context);
        while (self.hold_answers.load(.acquire) and !cancel.load(.acquire)) platform_runtime.sleepMillis(1);
        for (targets, 0..) |target, index| {
            _ = self.fetches[@backingInt(partOf(target.method))].fetchAdd(1, .acq_rel);
            if (target.params.object.get("refresh")) |refresh| if (refresh.bool) self.limits_refresh_seen.store(true, .release);
            const behavior = self.behaviorOf(target.profile_id);
            if (behavior == .hung) continue;
            const json = if (behavior == .garbage)
                testing.allocator.dupe(u8, "{\"result\":{\"unexpected\":1}}") catch return error.OutOfMemory
            else
                answerFor(partOf(target.method), target.expected_runtime_id) catch return error.OutOfMemory;
            sink.on_result(sink.context, index, .{ .json = json });
        }
        const started = monotonicMs();
        for (targets, 0..) |target, index| {
            if (self.behaviorOf(target.profile_id) != .hung) continue;
            while (!cancel.load(.acquire) and monotonicMs() - started < target.timeout_ms) platform_runtime.sleepMillis(1);
            sink.on_result(sink.context, index, if (cancel.load(.acquire)) error.RemoteRequestCanceled else error.HostTimedOut);
        }
    }

    fn behaviorOf(self: *const FakeSources, id: []const u8) Behavior {
        for (self.hosts) |host| if (std.mem.eql(u8, host.id, id)) return host.behavior;
        unreachable;
    }

    fn partOf(method: []const u8) Part {
        inline for (.{ Part.metrics, Part.measured, Part.limits }) |part| if (std.mem.eql(u8, method, part.method())) return part;
        unreachable;
    }

    fn answerFor(part: Part, runtime_id: []const u8) ![]u8 {
        return switch (part) {
            .metrics => std.json.Stringify.valueAlloc(testing.allocator, .{ .jsonrpc = "2.0", .id = "1", .result = insights.HostMetrics{
                .runtime_id = runtime_id,
                .sampled_at_ms = 5,
                .os = "linux",
                .arch = "aarch64",
                .cpu = .{ .used_percent = 10, .cores = 4 },
            } }, .{}),
            .measured => std.json.Stringify.valueAlloc(testing.allocator, .{ .jsonrpc = "2.0", .id = "1", .result = insights.UsageSummaryResult{
                .runtime_id = runtime_id,
                .generated_at_ms = 5,
                .since_ms = 1,
                .to_ms = 5,
                .totals = .{ .turns = 1, .turns_measured = 1, .input = 1_000 },
                .models = &.{.{ .provider = "claude", .model = "m", .totals = .{ .turns = 1, .turns_measured = 1, .input = 1_000 } }},
            } }, .{}),
            .limits => std.json.Stringify.valueAlloc(testing.allocator, .{ .jsonrpc = "2.0", .id = "1", .result = providers.UsageResult{
                .runtime_id = runtime_id,
                .generated_at_ms = 5,
                .providers = &.{.{ .provider = "codex", .label = "Codex", .status = "ok", .fetched_at_ms = 5, .account_key = "same-account" }},
            } }, .{}),
        };
    }
};

/// Time stands still in these tests unless one moves it.
const FakeClock = struct {
    var now_ms: std.atomic.Value(i64) = .init(1_000_000);

    fn now() i64 {
        return now_ms.load(.acquire);
    }

    fn advance(ms: i64) void {
        _ = now_ms.fetchAdd(ms, .acq_rel);
    }
};

fn testFleet() Fleet {
    return .{ .allocator = testing.allocator, .options = .{
        .now_ms = FakeClock.now,
        .metrics_timeout_ms = 60,
        .measured_timeout_ms = 60,
        .limits_timeout_ms = 60,
    } };
}

/// Before changing what the made-up hosts are: a sweep still reads them for a
/// moment after its last answer.
fn waitForSweeps(fleet: *Fleet) void {
    while (fleet.sweeps.load(.acquire) != 0) platform_runtime.sleepMillis(1);
}

fn machineRow(result: insights.MachinesOverviewResult, id: []const u8) !insights.MachineOverviewRow {
    for (result.hosts) |row| if (std.mem.eql(u8, row.profile_id orelse "", id)) return row;
    return error.TestExpectedRow;
}

fn usageRow(result: insights.UsageOverviewResult, id: []const u8) !insights.UsageOverviewHostStatus {
    for (result.hosts) |row| if (std.mem.eql(u8, row.profile_id orelse "", id)) return row;
    return error.TestExpectedRow;
}

fn expectState(expected: []const u8, actual: []const u8) !void {
    try testing.expectEqualStrings(expected, actual);
}

const MIXED_HOSTS = [_]FakeSources.FakeHost{
    .{ .id = "hung", .runtime_id = "rt-hung", .behavior = .hung },
    .{ .id = "offline", .runtime_id = "rt-offline", .behavior = .offline },
    .{ .id = "old", .runtime_id = "rt-old", .behavior = .old },
    .{ .id = "healthy", .runtime_id = "rt-healthy" },
};

test "fleet: a silent, an offline and an old machine never hold back or fail the others" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sources: FakeSources = .{ .hosts = &MIXED_HOSTS };
    var fleet = testFleet();
    defer fleet.deinit();
    fleet.options.metrics_timeout_ms = 60_000;
    fleet.options.limits_timeout_ms = 60_000;
    fleet.options.measured_timeout_ms = 60_000;

    const started = monotonicMs();
    const machines = try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 300 });
    try testing.expect(monotonicMs() - started < 5_000);
    try testing.expectEqual(@as(usize, 5), machines.hosts.len);
    try testing.expect(!machines.restricted);
    try testing.expect(machines.hosts[0].local and machines.hosts[0].metrics != null);
    try testing.expect((try machineRow(machines, "hung")).pending);
    try expectState(HostState.offline, (try machineRow(machines, "offline")).state);
    try expectState(HostState.needs_update, (try machineRow(machines, "old")).state);
    const healthy = try machineRow(machines, "healthy");
    try expectState(HostState.ok, healthy.state);
    try testing.expectEqual(@as(u32, 4), healthy.metrics.?.cpu.?.cores);
    try testing.expect(!healthy.pending and !healthy.stale);

    const usage = try fleet.usage(arena, sources.call(.person), .{ .wait_ms = 300 });
    const old = try usageRow(usage, "old");
    // An older Verde still tells its plan limits.
    try expectState(HostState.ok, old.limits_state);
    try expectState(HostState.needs_update, old.measured_state);
    try testing.expect((try usageRow(usage, "hung")).measured_pending);
    try testing.expectEqual(@as(u64, 1_100), usage.measured.totals.input);
    // One account on three machines is one row.
    try testing.expectEqual(@as(usize, 1), usage.limits.len);
    try testing.expectEqual(@as(usize, 3), usage.limits[0].machines.len);
}

test "fleet: a machine that stops answering is reported once its time is up" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sources: FakeSources = .{ .hosts = &MIXED_HOSTS };
    var fleet = testFleet();
    defer fleet.deinit();
    const machines = try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 10_000 });
    const hung = try machineRow(machines, "hung");
    try expectState(HostState.unresponsive, hung.state);
    try testing.expect(!hung.pending and hung.metrics == null);
}

test "fleet: every way a machine can be out of reach has its own state" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sources: FakeSources = .{ .hosts = &.{
        .{ .id = "revoked", .runtime_id = "rt-1", .behavior = .revoked },
        .{ .id = "changed", .runtime_id = "rt-2", .behavior = .changed },
        .{ .id = "no_permission", .runtime_id = "rt-3", .behavior = .no_permission },
        .{ .id = "silent", .runtime_id = "rt-4", .behavior = .silent_meta },
        .{ .id = "ssh", .needs_app = true },
        .{ .id = "garbage", .runtime_id = "rt-5", .behavior = .garbage },
        .{ .id = "new" },
        .{ .id = "itself", .runtime_id = "rt-local" },
        .{ .id = "twice", .runtime_id = "rt-6", .behavior = .offline },
        .{ .id = "again", .runtime_id = "rt-6" },
    } };
    var fleet = testFleet();
    defer fleet.deinit();
    const machines = try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 10_000 });
    try testing.expectEqual(@as(usize, 9), machines.hosts.len);
    try expectState(HostState.access_revoked, (try machineRow(machines, "revoked")).state);
    try expectState(HostState.identity_changed, (try machineRow(machines, "changed")).state);
    try expectState(HostState.no_permission, (try machineRow(machines, "no_permission")).state);
    try expectState(HostState.unresponsive, (try machineRow(machines, "silent")).state);
    try expectState(HostState.needs_app, (try machineRow(machines, "ssh")).state);
    try expectState(HostState.unresponsive, (try machineRow(machines, "garbage")).state);
    try expectState(HostState.connecting, (try machineRow(machines, "new")).state);
    // One machine paired twice is listed once, by the pairing that works.
    try expectState(HostState.ok, (try machineRow(machines, "again")).state);
    try testing.expectError(error.TestExpectedRow, machineRow(machines, "twice"));
    try testing.expectError(error.TestExpectedRow, machineRow(machines, "itself"));
}

test "fleet: people see every machine, companions the ones they may use, other agents only this one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sources: FakeSources = .{ .hosts = &.{
        .{ .id = "a", .runtime_id = "rt-a" },
        .{ .id = "b", .runtime_id = "rt-b" },
        .{ .id = "unknown" },
    } };
    var fleet = testFleet();
    defer fleet.deinit();
    const allowed: Viewer = .{ .companion = .{ .mode = .selected, .runtime_ids = &.{"rt-b"} } };

    // Nothing about other machines is even read for an agent.
    for ([_]Viewer{ .agent, .{ .companion = .{ .mode = .none } } }) |viewer| {
        const machines = try fleet.machines(arena, sources.call(viewer), .{ .wait_ms = 1_000, .hosts = &.{ "rt-local", "rt-a", "a" } });
        try testing.expectEqual(@as(usize, 1), machines.hosts.len);
        try testing.expect(machines.hosts[0].local and machines.restricted);
        const usage = try fleet.usage(arena, sources.call(viewer), .{ .wait_ms = 1_000 });
        try testing.expectEqual(@as(usize, 1), usage.hosts.len);
        try testing.expect(usage.restricted);
        try testing.expectEqual(@as(u64, 100), usage.measured.totals.input);
    }
    try testing.expectEqual(@as(u32, 0), sources.remoteCalls());

    // Fill the cache as the owner: a companion must not see it through that.
    const everything = try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 10_000 });
    try testing.expectEqual(@as(usize, 4), everything.hosts.len);
    try testing.expect(!everything.restricted);

    const some = try fleet.machines(arena, sources.call(allowed), .{ .wait_ms = 10_000 });
    try testing.expectEqual(@as(usize, 2), some.hosts.len);
    try testing.expect(some.restricted);
    try expectState(HostState.ok, (try machineRow(some, "b")).state);
    const some_usage = try fleet.usage(arena, sources.call(allowed), .{ .wait_ms = 10_000 });
    try testing.expectEqual(@as(usize, 2), some_usage.hosts.len);
    try testing.expectEqual(@as(u64, 1_100), some_usage.measured.totals.input);
    // Only the allowed machine was asked.
    try testing.expectEqual(@as(u32, 1), sources.fetched(.measured));

    const all = try fleet.machines(arena, sources.call(.{ .companion = .{ .mode = .all } }), .{ .wait_ms = 10_000 });
    try testing.expectEqual(@as(usize, 4), all.hosts.len);
    try testing.expect(!all.restricted);
}

test "fleet: the kill switch reads no profile and asks no machine" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sources: FakeSources = .{ .hosts = &MIXED_HOSTS, .is_enabled = false };
    var fleet = testFleet();
    defer fleet.deinit();
    const machines = try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 1_000, .refresh = true });
    try testing.expectEqual(@as(usize, 1), machines.hosts.len);
    const usage = try fleet.usage(arena, sources.call(.person), .{ .wait_ms = 1_000, .refresh = true });
    try testing.expectEqual(@as(usize, 1), usage.hosts.len);
    try testing.expectEqual(@as(u32, 0), sources.remoteCalls());
}

test "fleet: requests share one running read and fresh numbers, and never wait when told not to" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sources: FakeSources = .{ .hosts = &.{.{ .id = "a", .runtime_id = "rt-a" }} };
    sources.hold_answers.store(true, .release);
    var fleet = testFleet();
    defer fleet.deinit();

    for (0..3) |_| {
        const early = try fleet.machines(arena, sources.call(.person), .{ .refresh = true });
        const row = try machineRow(early, "a");
        try testing.expect(row.pending and row.metrics == null);
        try expectState(HostState.connecting, row.state);
    }
    sources.hold_answers.store(false, .release);
    _ = try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 10_000 });
    try testing.expectEqual(@as(u32, 1), sources.fetched(.metrics));

    // Fresh for five seconds, then read again.
    FakeClock.advance(4_000);
    _ = try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 10_000 });
    try testing.expectEqual(@as(u32, 1), sources.fetched(.metrics));
    FakeClock.advance(1_000);
    _ = try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 10_000 });
    try testing.expectEqual(@as(u32, 2), sources.fetched(.metrics));

    // Another range is another question; another filter is not.
    _ = try fleet.usage(arena, sources.call(.person), .{ .wait_ms = 10_000 });
    const filtered = try fleet.usage(arena, sources.call(.person), .{ .wait_ms = 10_000, .provider = "claude" });
    try testing.expectEqual(@as(u64, 1_000), filtered.measured.totals.input);
    try testing.expect(!sources.asked_filtered_summary);
    try testing.expectEqual(@as(u32, 1), sources.fetched(.measured));
    _ = try fleet.usage(arena, sources.call(.person), .{ .wait_ms = 10_000, .range = "30d" });
    try testing.expectEqual(@as(u32, 2), sources.fetched(.measured));

    // Plan limits are read again at most every ten seconds, however often asked.
    try testing.expectEqual(@as(u32, 1), sources.fetched(.limits));
    _ = try fleet.usage(arena, sources.call(.person), .{ .wait_ms = 10_000, .refresh = true, .parts = "limits" });
    try testing.expectEqual(@as(u32, 1), sources.fetched(.limits));
    FakeClock.advance(10_000);
    _ = try fleet.usage(arena, sources.call(.person), .{ .wait_ms = 10_000, .refresh = true, .parts = "limits" });
    try testing.expectEqual(@as(u32, 2), sources.fetched(.limits));
    try testing.expect(sources.limits_refresh_seen.load(.acquire));
}

test "fleet: a machine that goes away keeps its last numbers, marked stale" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sources: FakeSources = .{ .hosts = &.{.{ .id = "a", .runtime_id = "rt-a", .behavior = .sometimes_away }} };
    var fleet = testFleet();
    defer fleet.deinit();
    const before = try machineRow(try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 10_000 }), "a");
    _ = try fleet.usage(arena, sources.call(.person), .{ .wait_ms = 10_000 });
    try expectState(HostState.ok, before.state);

    sources.is_away.store(true, .release);
    FakeClock.advance(60_000);
    const away = try machineRow(try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 10_000 }), "a");
    try expectState(HostState.offline, away.state);
    try testing.expect(away.stale and away.metrics != null);
    try testing.expect(away.last_ok_ms.? <= FakeClock.now() - 60_000);
    const usage = try fleet.usage(arena, sources.call(.person), .{ .wait_ms = 10_000 });
    const status = try usageRow(usage, "a");
    try testing.expect(status.measured_stale and status.limits_stale);
    try testing.expectEqual(@as(u64, 1_100), usage.measured.totals.input);
    // This machine's fresh read of the shared account wins over the old one.
    try testing.expect(!usage.limits[0].stale);

    sources.is_away.store(false, .release);
    FakeClock.advance(5_000);
    const back = try machineRow(try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 10_000 }), "a");
    try expectState(HostState.ok, back.state);
    try testing.expect(!back.stale);

    // Paired with another machine: none of the old numbers are shown for it.
    waitForSweeps(&fleet);
    sources.hosts = &.{.{ .id = "a", .runtime_id = "rt-other", .behavior = .offline }};
    const other = try machineRow(try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 10_000 }), "a");
    try testing.expect(other.metrics == null and other.last_ok_ms == null);
    // No longer paired: nothing is kept.
    waitForSweeps(&fleet);
    sources.hosts = &.{};
    _ = try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 10_000 });
    try testing.expectEqual(@as(u32, 0), fleet.hosts.count());
}

test "fleet: odd requests are refused before any machine is asked" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sources: FakeSources = .{ .hosts = &MIXED_HOSTS };
    var fleet = testFleet();
    defer fleet.deinit();
    try testing.expectError(error.InvalidRequest, fleet.usage(arena, sources.call(.person), .{ .range = "1y" }));
    try testing.expectError(error.InvalidRequest, fleet.usage(arena, sources.call(.person), .{ .parts = "some" }));
    try testing.expectError(error.InvalidRequest, fleet.usage(arena, sources.call(.person), .{ .tz_offset_min = 100_000 }));
    try testing.expectEqual(@as(u32, 0), sources.remoteCalls());
    const one = try fleet.machines(arena, sources.call(.person), .{ .wait_ms = 10_000, .hosts = &.{"rt-healthy"} });
    try testing.expectEqual(@as(usize, 1), one.hosts.len);
    try testing.expectEqual(@as(u32, 1), sources.fetched(.metrics));
}

test "fleet: paired machines are asked through the real router" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var paired: remote_hosts.FakeFleet = .{};
    paired.hosts[1].held.store(true, .release);
    paired.hosts[2].capabilities = &.{"chat.turns.v1"};
    var router: remote_hosts.Router = undefined;
    try paired.setUp(&router, 5_000);
    defer paired.tearDown(&router);
    var sources: FakeSources = .{};
    var fleet: Fleet = .{ .allocator = testing.allocator, .options = .{ .metrics_timeout_ms = 300 } };
    // Before the router goes: a sweep may still use it.
    defer fleet.deinit();
    var call = sources.call(.person);
    call.remote = routerSource(&router);

    const machines = try fleet.machines(arena, call, .{ .wait_ms = 10_000 });
    try testing.expectEqual(@as(usize, 4), machines.hosts.len);
    const healthy = try machineRow(machines, paired.profile_ids[0]);
    try expectState(HostState.ok, healthy.state);
    try testing.expectEqualStrings("linux", healthy.metrics.?.os);
    try expectState(HostState.unresponsive, (try machineRow(machines, paired.profile_ids[1])).state);
    try expectState(HostState.needs_update, (try machineRow(machines, paired.profile_ids[2])).state);
}
