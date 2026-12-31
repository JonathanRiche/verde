//! Machines & Usage page state: what the page shows, and the short-lived
//! worker threads that read it from the local daemon.
//!
//! Three independent reads ("lanes"), so a slow machine or provider holds up
//! only its own part:
//! - metrics: `machines.overview`, every 10 s;
//! - limits: `usage.overview` with `parts=limits`, every 5 min. Always read
//!   unfiltered and narrowed locally, so changing a filter is instant;
//! - measured: `usage.overview` with `parts=measured`, on open and whenever a
//!   filter it depends on changes.
//!
//! Each read paints in two steps: `wait_ms: 0` returns whatever the daemon has
//! cached with `pending` flags, then one 8 s request collects the rest. No read
//! starts while the page is closed or the window is unfocused; countdowns tick
//! locally. A daemon without `fleet.overview.v1` still answers
//! `providers.usage`, so limits stay available for this machine and the other
//! parts say why they are not.

const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless");
const daemon = @import("../daemon/client.zig");
const daemon_features = @import("../daemon/features.zig");
const loop_wakeup = @import("loop_wakeup");

const protocol = headless.insights_protocol;
const usage_view = headless.usage_view;
const providers_protocol = headless.providers_protocol;
/// Jobs outlive the frame that started them and may outlive the page.
const allocator = std.heap.page_allocator;

pub const MachineOverviewRow = protocol.MachineOverviewRow;
pub const MachinesOverviewResult = protocol.MachinesOverviewResult;
pub const UsageOverviewResult = protocol.UsageOverviewResult;
pub const MergedAccountLimit = protocol.MergedAccountLimit;

pub const METRICS_INTERVAL_MS: i64 = 10 * std.time.ms_per_s;
pub const LIMITS_INTERVAL_MS: i64 = 5 * std.time.ms_per_min;
/// Budget of the second step; the daemon answers with what it has by then.
pub const WAIT_MS: u32 = 8_000;
/// Longer than the wait so a full-length answer still arrives.
const REQUEST_SLACK_MS: u32 = 7_000;
/// `providers.usage` on an older daemon ignores the wait budget and may take
/// 15 s to ask every provider.
const FALLBACK_TIMEOUT_MS: u32 = 25_000;
const FILTERS_FILE_NAME = "insights-filters.v1";
const MAX_OPTIONS: usize = 64;
const UNREACHABLE = "Could not reach the Verde daemon.";
pub const LOCAL_LABEL = "This machine";

/// Tests install results directly; nothing may dial a real daemon.
const fetch_enabled = !builtin.is_test;

/// Section shown below the wide breakpoint, where only one fits.
pub const Tab = enum { machines, usage };

pub const UsageView = enum {
    limits,
    tokens,
    cost,

    pub fn label(self: UsageView) []const u8 {
        return switch (self) {
            .limits => "Limits",
            .tokens => "Tokens",
            .cost => "Cost",
        };
    }
};

pub const Range = enum {
    h24,
    d7,
    d30,
    all,

    pub fn wire(self: Range) []const u8 {
        return switch (self) {
            .h24 => protocol.UsageRange.h24,
            .d7 => protocol.UsageRange.d7,
            .d30 => protocol.UsageRange.d30,
            .all => protocol.UsageRange.all,
        };
    }

    pub fn label(self: Range) []const u8 {
        return if (self == .all) "All" else self.wire();
    }
};

/// Open detail drawer (wide) or sheet (narrow). The id is owned by `State`.
pub const Drilldown = union(enum) {
    /// `rowKey` of the machine.
    machine: []const u8,
    /// `MergedAccountLimit.account_id`.
    provider: []const u8,

    pub fn id(self: Drilldown) []const u8 {
        return switch (self) {
            inline else => |value| value,
        };
    }
};

/// Runtime id when the host was ever reached, else its profile, else its name.
pub fn rowKey(row: anytype) []const u8 {
    if (row.runtime_id) |id| if (id.len > 0) return id;
    if (row.profile_id) |id| if (id.len > 0) return id;
    return row.label;
}

pub const State = struct {
    open: bool = false,
    /// Bumped on every open, so the view starts from a clean scroll and focus.
    open_seq: u32 = 0,

    selected_machine: ?[]const u8 = null,
    selected_provider: ?[]const u8 = null,
    selected_model: ?[]const u8 = null,
    range: Range = .d7,
    usage_view: UsageView = .limits,
    active_tab: Tab = .machines,
    drilldown: ?Drilldown = null,

    metrics: Lane = .{ .kind = .metrics },
    limits: Lane = .{ .kind = .limits },
    measured: Lane = .{ .kind = .measured },

    /// Providers and models seen this session, so the filters keep their
    /// options while an answer is narrowed to one of them.
    providers: Options = .{},
    models: Options = .{},

    /// Input that had the keyboard before the page opened.
    return_focus: enum { none, composer, terminal } = .none,
    /// Minute of the last redraw, so countdowns tick while the page is open.
    last_minute: i64 = -1,

    /// Unfinished reads are left to end on their own (they only write their
    /// own job), so quitting never waits on the daemon.
    pub fn deinit(self: *State) void {
        for (self.lanes()) |lane| lane.deinit();
        freeOptional(&self.selected_machine);
        freeOptional(&self.selected_provider);
        freeOptional(&self.selected_model);
        self.closeDrilldown();
        self.providers.deinit();
        self.models.deinit();
        self.* = .{};
    }

    fn lanes(self: *State) [3]*Lane {
        return .{ &self.metrics, &self.limits, &self.measured };
    }

    /// Shows the page. Older answers paint at once and every part is re-read.
    pub fn show(self: *State, tab: ?Tab) void {
        if (tab) |value| self.active_tab = value;
        self.closeDrilldown();
        if (!self.open) {
            self.open = true;
            self.open_seq +%= 1;
            for (self.lanes()) |lane| lane.due = true;
        }
        self.last_minute = -1;
    }

    pub fn hide(self: *State) void {
        self.open = false;
        self.closeDrilldown();
        for (self.lanes()) |lane| lane.abandon();
    }

    // ---- filters ----

    pub fn setMachine(self: *State, value: ?[]const u8) void {
        if (setOptional(&self.selected_machine, value)) self.measured.invalidate();
    }

    pub fn setProvider(self: *State, value: ?[]const u8) void {
        if (!setOptional(&self.selected_provider, value)) return;
        // A model belongs to one provider; keep it only when it still fits.
        if (self.selected_model) |model| if (value) |provider| if (!self.models.has(provider, model)) freeOptional(&self.selected_model);
        self.measured.invalidate();
    }

    pub fn setModel(self: *State, value: ?[]const u8) void {
        if (setOptional(&self.selected_model, value)) self.measured.invalidate();
    }

    pub fn setRange(self: *State, value: Range) void {
        if (self.range == value) return;
        self.range = value;
        self.measured.invalidate();
    }

    pub fn openMachine(self: *State, key: []const u8) void {
        const owned = allocator.dupe(u8, key) catch return;
        self.closeDrilldown();
        self.drilldown = .{ .machine = owned };
    }

    pub fn openAccount(self: *State, account_id: []const u8) void {
        const owned = allocator.dupe(u8, account_id) catch return;
        self.closeDrilldown();
        self.drilldown = .{ .provider = owned };
    }

    pub fn closeDrilldown(self: *State) void {
        const current = self.drilldown orelse return;
        allocator.free(current.id());
        self.drilldown = null;
    }

    /// Refresh button: asks the daemon to read its sources again.
    pub fn refresh(self: *State) void {
        for (self.lanes()) |lane| lane.refresh_requested = true;
    }

    // ---- results ----

    pub fn machines(self: *const State) ?*const MachinesOverviewResult {
        const job = self.metrics.shown orelse return null;
        return if (job.machines) |*value| value else null;
    }

    pub fn limitsResult(self: *const State) ?*const UsageOverviewResult {
        const job = self.limits.shown orelse return null;
        return if (job.usage) |*value| value else null;
    }

    /// Null while the shown answer belongs to other filters: numbers never
    /// appear under a filter they were not read for.
    pub fn measuredResult(self: *const State) ?*const UsageOverviewResult {
        const job = self.measured.shown orelse return null;
        if (!job.query.matches(self)) return null;
        return if (job.usage) |*value| value else null;
    }

    pub fn loading(self: *const State) bool {
        return self.metrics.busy() or self.limits.busy() or self.measured.busy();
    }

    /// When the oldest visible usage answer was produced; 0 before one.
    pub fn usageGeneratedAt(self: *const State) i64 {
        const limits_at = if (self.limitsResult()) |r| r.generated_at_ms else 0;
        const measured_at = if (self.measuredResult()) |r| r.generated_at_ms else 0;
        return if (self.usage_view == .limits) limits_at else measured_at;
    }

    /// Collects finished reads at any time and starts due ones only while
    /// `focused` and open. True when the frame should redraw. Called from the
    /// main loop, never from the render path.
    pub fn poll(self: *State, pref_path: []const u8, now_ms: i64, focused: bool) bool {
        var changed = false;
        for (self.lanes()) |lane| {
            if (!lane.harvest()) continue;
            changed = true;
            if (lane.shown) |job| self.noteOptions(job);
        }
        if (!self.open or !focused) return changed;
        for (self.lanes()) |lane| {
            const step = lane.nextStep(now_ms) orelse continue;
            lane.start(pref_path, self.query(lane.kind, now_ms), step, now_ms);
            changed = true;
        }
        const minute = @divFloor(now_ms, std.time.ms_per_min);
        if (minute != self.last_minute) {
            self.last_minute = minute;
            changed = true;
        }
        return changed;
    }

    fn query(self: *const State, kind: Kind, now_ms: i64) Query {
        // Metrics and limits are read for everything and narrowed locally.
        if (kind != .measured) return .{ .tz_offset_min = offsetMinutes(now_ms) };
        return .{
            .machine = self.selected_machine,
            .provider = self.selected_provider,
            .model = self.selected_model,
            .range = self.range,
            .tz_offset_min = offsetMinutes(now_ms),
        };
    }

    fn noteOptions(self: *State, job: *const Job) void {
        const result = if (job.usage) |*value| value else return;
        for (result.limits) |row| self.providers.add(row.provider, row.provider);
        for (result.measured.by_provider) |row| self.providers.add(row.provider, row.provider);
        for (result.measured.by_model) |row| self.models.add(row.provider, row.model);
    }

    // ---- persistence ----

    /// Filters are remembered per device, like the sidebar's pins.
    pub fn saveFilters(self: *const State, pref_path: []const u8) void {
        if (pref_path.len == 0) return;
        writeFilters(self, pref_path) catch |err| std.log.scoped(.insights).warn("failed to save filters: {s}", .{@errorName(err)});
    }

    pub fn loadFilters(self: *State, pref_path: []const u8) void {
        if (pref_path.len == 0) return;
        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        var dir = std.Io.Dir.openDirAbsolute(threaded.io(), pref_path, .{}) catch return;
        defer dir.close(threaded.io());
        const bytes = dir.readFileAlloc(threaded.io(), FILTERS_FILE_NAME, allocator, .limited(16 * 1024)) catch return;
        defer allocator.free(bytes);
        self.parseFilters(bytes);
    }

    fn parseFilters(self: *State, bytes: []const u8) void {
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const sep = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            const name = line[0..sep];
            const value = line[sep + 1 ..];
            if (value.len == 0) continue;
            if (std.mem.eql(u8, name, "machine")) {
                _ = setOptional(&self.selected_machine, value);
            } else if (std.mem.eql(u8, name, "provider")) {
                _ = setOptional(&self.selected_provider, value);
            } else if (std.mem.eql(u8, name, "model")) {
                _ = setOptional(&self.selected_model, value);
            } else if (std.mem.eql(u8, name, "range")) {
                self.range = std.meta.stringToEnum(Range, value) orelse self.range;
            } else if (std.mem.eql(u8, name, "view")) {
                self.usage_view = std.meta.stringToEnum(UsageView, value) orelse self.usage_view;
            }
        }
    }
};

fn writeFilters(state: *const State, pref_path: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ pref_path, FILTERS_FILE_NAME });
    defer allocator.free(path);
    const text = try allocator.print("machine\t{s}\nprovider\t{s}\nmodel\t{s}\nrange\t{s}\nview\t{s}\n", .{
        state.selected_machine orelse "", state.selected_provider orelse "", state.selected_model orelse "",
        @tagName(state.range),            @tagName(state.usage_view),
    });
    defer allocator.free(text);
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    var file = try std.Io.Dir.createFileAbsolute(threaded.io(), path, .{ .truncate = true });
    defer file.close(threaded.io());
    try file.writeStreamingAll(threaded.io(), text);
}

fn freeOptional(slot: *?[]const u8) void {
    if (slot.*) |value| allocator.free(value);
    slot.* = null;
}

/// True when the value changed.
fn setOptional(slot: *?[]const u8, value: ?[]const u8) bool {
    if (eqlOptional(slot.*, value)) return false;
    // Copy first: `value` may point into the slot's own old text.
    const owned: ?[]const u8 = if (value) |text| (allocator.dupe(u8, text) catch return false) else null;
    freeOptional(slot);
    slot.* = owned;
    return true;
}

fn eqlOptional(a: ?[]const u8, b: ?[]const u8) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return std.mem.eql(u8, x, y);
}

/// Bounded, insertion-ordered list of (provider, value) pairs.
pub const Options = struct {
    pub const Item = struct { provider: []const u8, value: []const u8 };

    buf: [MAX_OPTIONS]Item = undefined,
    len: usize = 0,

    pub fn items(self: *const Options) []const Item {
        return self.buf[0..self.len];
    }

    pub fn has(self: *const Options, provider: []const u8, value: []const u8) bool {
        for (self.items()) |item| if (std.mem.eql(u8, item.provider, provider) and std.mem.eql(u8, item.value, value)) return true;
        return false;
    }

    fn add(self: *Options, provider: []const u8, value: []const u8) void {
        if (value.len == 0 or self.len == self.buf.len or self.has(provider, value)) return;
        const owned_provider = allocator.dupe(u8, provider) catch return;
        const owned_value = allocator.dupe(u8, value) catch {
            allocator.free(owned_provider);
            return;
        };
        self.buf[self.len] = .{ .provider = owned_provider, .value = owned_value };
        self.len += 1;
    }

    fn deinit(self: *Options) void {
        for (self.items()) |item| {
            allocator.free(item.provider);
            allocator.free(item.value);
        }
        self.len = 0;
    }
};

pub const Kind = enum { metrics, limits, measured };

/// What a job was asked for, kept to tell whether its answer still applies.
const Query = struct {
    machine: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    range: Range = .d7,
    tz_offset_min: i32 = 0,

    fn dupe(self: Query, a: std.mem.Allocator) !Query {
        var copy = self;
        if (self.machine) |value| copy.machine = try a.dupe(u8, value);
        if (self.provider) |value| copy.provider = try a.dupe(u8, value);
        if (self.model) |value| copy.model = try a.dupe(u8, value);
        return copy;
    }

    fn matches(self: Query, state: *const State) bool {
        return self.range == state.range and eqlOptional(self.machine, state.selected_machine) and
            eqlOptional(self.provider, state.selected_provider) and eqlOptional(self.model, state.selected_model);
    }
};

const Step = struct { wait_ms: u32, refresh: bool };

/// One kind of read: at most one request in flight, the last good answer, and
/// the reason the newest one failed.
pub const Lane = struct {
    kind: Kind,
    running: ?*Job = null,
    shown: ?*Job = null,
    /// Static text for the last failed read; an older answer stays shown.
    failure: ?[]const u8 = null,
    due: bool = true,
    /// The cached step had gaps; wait for the rest.
    follow_up: bool = false,
    refresh_requested: bool = false,
    last_start_ms: i64 = 0,

    fn deinit(self: *Lane) void {
        self.abandon();
        if (self.shown) |job| job.destroy();
        self.shown = null;
    }

    pub fn busy(self: *const Lane) bool {
        return self.running != null or self.follow_up or self.refresh_requested;
    }

    /// A forced re-read is asked for or running, unlike a background poll.
    pub fn refreshing(self: *const Lane) bool {
        if (self.refresh_requested) return true;
        return if (self.running) |job| job.step.refresh else false;
    }

    /// Drops the request in flight; its worker frees the job when it ends.
    fn abandon(self: *Lane) void {
        self.follow_up = false;
        self.refresh_requested = false;
        const job = self.running orelse return;
        self.running = null;
        job.release();
    }

    /// The answer on screen no longer fits the filters.
    fn invalidate(self: *Lane) void {
        self.abandon();
        self.failure = null;
        self.due = true;
    }

    fn intervalMs(self: *const Lane) ?i64 {
        return switch (self.kind) {
            .metrics => METRICS_INTERVAL_MS,
            .limits => LIMITS_INTERVAL_MS,
            .measured => null,
        };
    }

    /// The request to send now, if any. A first read asks for cached values
    /// before it waits; a refresh over an answer already on screen waits at
    /// once, because there is nothing newer to paint in between.
    fn nextStep(self: *const Lane, now_ms: i64) ?Step {
        if (self.running != null) return null;
        if (self.refresh_requested and self.shown != null) return .{ .wait_ms = WAIT_MS, .refresh = true };
        if (self.follow_up) return .{ .wait_ms = WAIT_MS, .refresh = false };
        const elapsed = if (self.intervalMs()) |interval| @abs(now_ms - self.last_start_ms) >= interval else false;
        if (self.due or self.refresh_requested or elapsed) return .{ .wait_ms = 0, .refresh = false };
        return null;
    }

    fn start(self: *Lane, pref_path: []const u8, query: Query, step: Step, now_ms: i64) void {
        self.due = false;
        self.last_start_ms = now_ms;
        if (step.wait_ms > 0) {
            self.follow_up = false;
            if (step.refresh) self.refresh_requested = false;
        }
        if (!fetch_enabled) return;
        const fleet = daemon_features.current().unavailableReason(.fleet);
        if (fleet != null and (self.kind != .limits or daemon_features.current().unavailableReason(.usage) != null)) {
            return self.fail(daemon_features.UPDATE_NEEDED_REASON);
        }
        self.running = Job.create(self.kind, pref_path, query, step, fleet == null) catch {
            return self.fail("Could not start the request.");
        };
    }

    fn fail(self: *Lane, text: []const u8) void {
        self.failure = text;
        // One attempt per interval or press, never a tight retry loop.
        self.follow_up = false;
        self.refresh_requested = false;
    }

    fn harvest(self: *Lane) bool {
        const job = self.running orelse return false;
        if (job.phase.load(.acquire) != .done) return false;
        self.running = null;
        self.accept(job);
        return true;
    }

    fn accept(self: *Lane, job: *Job) void {
        if (job.failure) |text| {
            self.fail(text);
            job.destroy();
            return;
        }
        if (self.shown) |old| old.destroy();
        self.shown = job;
        self.failure = null;
        self.follow_up = job.step.wait_ms == 0 and job.pending();
    }
};

const Phase = enum(u8) { running, done, abandoned };

/// One request on its own detached thread. Whoever lets go last frees it: the
/// UI thread after `done`, or the worker when the UI abandoned it first.
pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    kind: Kind,
    pref_path: []const u8 = "",
    query: Query = .{},
    step: Step = .{ .wait_ms = 0, .refresh = false },
    fleet: bool = true,
    phase: std.atomic.Value(Phase) = .init(.running),
    cancel: std.atomic.Value(bool) = .init(false),

    /// Static user-facing text when the request failed.
    failure: ?[]const u8 = null,
    machines: ?MachinesOverviewResult = null,
    usage: ?UsageOverviewResult = null,
    /// Limits came from `providers.usage`: this machine only.
    fallback: bool = false,

    fn create(kind: Kind, pref_path: []const u8, query: Query, step: Step, fleet: bool) !*Job {
        const job = try allocator.create(Job);
        job.* = .{ .arena = .init(allocator), .kind = kind, .step = step, .fleet = fleet };
        errdefer job.destroy();
        job.pref_path = try job.arena.allocator().dupe(u8, pref_path);
        job.query = try query.dupe(job.arena.allocator());
        const thread = try std.Thread.spawn(.{}, worker, .{job});
        thread.detach();
        return job;
    }

    fn destroy(self: *Job) void {
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn release(self: *Job) void {
        // `cancel` before the hand-over: afterwards the worker may free it.
        self.cancel.store(true, .release);
        if (self.phase.swap(.abandoned, .acq_rel) == .done) self.destroy();
    }

    fn worker(self: *Job) void {
        self.failure = self.run() catch |err| switch (err) {
            error.MethodNotFound => daemon_features.UPDATE_NEEDED_REASON,
            else => UNREACHABLE,
        };
        if (self.phase.swap(.done, .acq_rel) == .abandoned) return self.destroy();
        loop_wakeup.notify();
    }

    /// Whether the answer still has parts the daemon is reading.
    fn pending(self: *const Job) bool {
        if (self.machines) |result| for (result.hosts) |host| if (host.pending) return true;
        if (self.usage) |result| for (result.hosts) |host| {
            if (if (self.kind == .limits) host.limits_pending else host.measured_pending) return true;
        };
        return false;
    }

    fn run(self: *Job) !?[]const u8 {
        const a = self.arena.allocator();
        var transport: daemon.HeadlessTransport = .{
            .allocator = a,
            .pref_path = self.pref_path,
            .timeout_ms = self.step.wait_ms + REQUEST_SLACK_MS,
            .cancel = &self.cancel,
        };
        var client = daemon.headlessClient(a, &transport);
        if (!self.fleet) return self.runFallback(&transport, &client);

        if (self.kind == .metrics) {
            const response = try client.callMachinesOverview(.{ .refresh = self.step.refresh, .wait_ms = self.step.wait_ms });
            if (response.response.err) |remote| {
                if (daemon_features.isUnknownMethodCode(remote.code)) return error.MethodNotFound;
                return "The daemon could not read machine status.";
            }
            self.machines = try decodeResult(MachinesOverviewResult, a, response.response.result);
            return null;
        }
        const hosts: []const []const u8 = if (self.query.machine) |machine| try a.dupe([]const u8, &.{machine}) else &.{};
        const response = try client.callUsageOverview(.{
            .refresh = self.step.refresh,
            .wait_ms = self.step.wait_ms,
            .hosts = hosts,
            .range = self.query.range.wire(),
            .provider = self.query.provider,
            .model = self.query.model,
            .tz_offset_min = self.query.tz_offset_min,
            .parts = if (self.kind == .limits) protocol.UsageParts.limits else protocol.UsageParts.measured,
        });
        if (response.response.err) |remote| {
            if (daemon_features.isUnknownMethodCode(remote.code)) {
                if (self.kind == .limits) return self.runFallback(&transport, &client);
                return error.MethodNotFound;
            }
            return "The daemon could not read usage.";
        }
        self.usage = try decodeResult(UsageOverviewResult, a, response.response.result);
        return null;
    }

    /// Older daemon: its own provider limits, shaped like a one-machine fleet.
    fn runFallback(self: *Job, transport: *daemon.HeadlessTransport, client: anytype) !?[]const u8 {
        if (self.kind != .limits) return error.MethodNotFound;
        transport.timeout_ms = FALLBACK_TIMEOUT_MS;
        var response = try client.callProvidersUsage(headless.Capabilities.phase1(), .{ .refresh = self.step.refresh });
        if (response.response.err) |remote| {
            if (daemon_features.isUnknownMethodCode(remote.code)) return error.MethodNotFound;
            return "The daemon could not read provider usage.";
        }
        try self.adoptProviderUsage(try client.decodeProvidersUsage(&response));
        return null;
    }

    fn adoptProviderUsage(self: *Job, result: providers_protocol.UsageResult) !void {
        self.usage = try usage_view.mergeUsage(self.arena.allocator(), &.{.{
            .runtime_id = result.runtime_id,
            .label = LOCAL_LABEL,
            .local = true,
            .limits = result.providers,
            .limits_fetched_at_ms = result.generated_at_ms,
            .measured_state = protocol.HostState.needs_update,
            .last_ok_ms = result.generated_at_ms,
        }}, .{ .now_ms = result.generated_at_ms });
        self.fallback = true;
    }
};

/// `arena` keeps everything the answer points at. Fields a newer daemon adds
/// are ignored.
fn decodeResult(comptime T: type, arena: std.mem.Allocator, result: ?std.json.Value) !T {
    return std.json.parseFromValueLeaky(T, arena, result orelse return error.InvalidResponse, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

// ---- test fixtures ----------------------------------------------------------

/// Installs an answer as if a worker had delivered it. The view's tests use
/// this too; the slices in `value` must outlive the state.
pub fn installForTesting(state: *State, kind: Kind, value: anytype) void {
    const job = allocator.create(Job) catch @panic("out of memory");
    job.* = .{ .arena = .init(allocator), .kind = kind, .step = .{ .wait_ms = WAIT_MS, .refresh = false } };
    if (kind == .measured) {
        const query = state.query(.measured, 0);
        job.query = query.dupe(job.arena.allocator()) catch @panic("out of memory");
    }
    if (@TypeOf(value) == MachinesOverviewResult) job.machines = value else job.usage = value;
    const lane = switch (kind) {
        .metrics => &state.metrics,
        .limits => &state.limits,
        .measured => &state.measured,
    };
    lane.due = false;
    lane.accept(job);
    state.noteOptions(job);
}

// ---- local time -------------------------------------------------------------

/// Leading fields of C `struct tm`; the tail pads past every libc's
/// `tm_gmtoff` / `tm_zone` so `localtime_r` never writes out of bounds.
const CTm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tail: [32]u8,
};

extern "c" fn localtime_r(timer: *const std.c.time_t, result: *CTm) ?*CTm;
extern "c" fn _localtime64_s(result: *CTm, timer: *const i64) c_int;

/// Minutes this device's local time is ahead of UTC at `ms` (daylight saving
/// included); 0 without a libc clock.
pub fn offsetMinutes(ms: i64) i32 {
    if (!builtin.link_libc) return 0;
    var tm: CTm = undefined;
    const seconds = @divFloor(ms, std.time.ms_per_s);
    if (builtin.os.tag == .windows) {
        const timer: i64 = seconds;
        if (_localtime64_s(&tm, &timer) != 0) return 0;
    } else {
        const timer: std.c.time_t = std.math.cast(std.c.time_t, seconds) orelse return 0;
        if (localtime_r(&timer, &tm) == null) return 0;
    }
    const local_min = daysFromCivil(@as(i64, tm.tm_year) + 1900, @as(i64, tm.tm_mon) + 1, tm.tm_mday) * 1440 + @as(i64, tm.tm_hour) * 60 + tm.tm_min;
    return @intCast(std.math.clamp(local_min - @divFloor(seconds, 60), -24 * 60, 24 * 60));
}

/// Days since 1970-01-01 of a proleptic Gregorian date.
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (if (month > 2) month - 3 else month + 9) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146_097 + doe - 719_468;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn testHost(pending: bool) MachineOverviewRow {
    return .{ .runtime_id = "rt-1", .label = "Studio", .state = protocol.HostState.ok, .pending = pending };
}

fn testJob(kind: Kind, wait_ms: u32) *Job {
    const job = allocator.create(Job) catch @panic("out of memory");
    job.* = .{ .arena = .init(allocator), .kind = kind, .step = .{ .wait_ms = wait_ms, .refresh = false } };
    return job;
}

test "insights lanes paint cached values first, then wait once for the rest" {
    var state: State = .{};
    defer state.deinit();
    state.show(.machines);
    const lane = &state.metrics;
    try testing.expectEqual(Step{ .wait_ms = 0, .refresh = false }, lane.nextStep(1_000).?);

    lane.start("", .{}, lane.nextStep(1_000).?, 1_000);
    const hosts = [_]MachineOverviewRow{testHost(true)};
    const cached = testJob(.metrics, 0);
    cached.machines = .{ .generated_at_ms = 1, .hosts = &hosts };
    lane.running = cached;
    try testing.expect(lane.nextStep(1_000) == null); // one request at a time
    try testing.expect(!lane.harvest()); // still running
    cached.phase.store(.done, .release);
    try testing.expect(lane.harvest());
    try testing.expectEqual(@as(usize, 1), state.machines().?.hosts.len);
    try testing.expectEqual(Step{ .wait_ms = WAIT_MS, .refresh = false }, lane.nextStep(1_001).?);

    // A host that is still pending after the long wait is not asked again
    // until the next interval.
    lane.start("", .{}, lane.nextStep(1_001).?, 1_001);
    const waited = testJob(.metrics, WAIT_MS);
    waited.machines = .{ .generated_at_ms = 2, .hosts = &hosts };
    waited.phase.store(.done, .release);
    lane.running = waited;
    try testing.expect(lane.harvest());
    try testing.expect(lane.nextStep(2_000) == null);
    try testing.expect(lane.nextStep(1_001 + METRICS_INTERVAL_MS) != null);
}

test "insights polls only while open and focused" {
    var state: State = .{};
    defer state.deinit();
    // Closed: nothing starts, nothing redraws.
    try testing.expect(!state.poll("", 60_000, true));
    try testing.expectEqual(@as(i64, 0), state.metrics.last_start_ms);
    state.show(null);
    try testing.expect(!state.poll("", 60_000, false));
    try testing.expectEqual(@as(i64, 0), state.metrics.last_start_ms);
    // Focused: every part is read once.
    try testing.expect(state.poll("", 60_000, true));
    for (state.lanes()) |lane| try testing.expectEqual(@as(i64, 60_000), lane.last_start_ms);
    // Nothing is due a moment later, and the minute did not change.
    try testing.expect(!state.poll("", 61_000, true));
    // Metrics every 10 s, limits every 5 min, measured never on its own.
    try testing.expect(state.poll("", 70_000, true));
    try testing.expectEqual(@as(i64, 70_000), state.metrics.last_start_ms);
    try testing.expectEqual(@as(i64, 60_000), state.limits.last_start_ms);
    _ = state.poll("", 60_000 + LIMITS_INTERVAL_MS, true);
    try testing.expectEqual(60_000 + LIMITS_INTERVAL_MS, state.limits.last_start_ms);
    try testing.expectEqual(@as(i64, 60_000), state.measured.last_start_ms);
    state.hide();
    try testing.expect(!state.poll("", 9_000_000, true));
}

test "insights countdown redraws once a minute without a request" {
    var state: State = .{};
    defer state.deinit();
    state.show(null);
    _ = state.poll("", 60_000, true);
    for (state.lanes()) |lane| lane.last_start_ms = 119_000;
    try testing.expect(state.poll("", 120_000, true));
    try testing.expectEqual(@as(i64, 119_000), state.metrics.last_start_ms);
    try testing.expect(!state.poll("", 120_500, true));
}

test "insights refresh waits at once over values already on screen" {
    var state: State = .{};
    defer state.deinit();
    state.show(null);
    state.refresh();
    // Nothing shown yet: paint the cache first, keep the refresh for after.
    try testing.expectEqual(@as(u32, 0), state.limits.nextStep(1).?.wait_ms);
    installForTesting(&state, .limits, UsageOverviewResult{ .generated_at_ms = 5 });
    try testing.expectEqual(Step{ .wait_ms = WAIT_MS, .refresh = true }, state.limits.nextStep(1).?);
    state.limits.start("", .{}, state.limits.nextStep(1).?, 1);
    try testing.expect(state.limits.nextStep(2) == null);
    try testing.expect(!state.limits.busy());
}

test "insights failure keeps the last answer and does not retry in a loop" {
    var state: State = .{};
    defer state.deinit();
    state.show(null);
    installForTesting(&state, .limits, UsageOverviewResult{ .generated_at_ms = 5 });
    state.limits.refresh_requested = true;
    state.limits.last_start_ms = 1_000;
    const failed = testJob(.limits, WAIT_MS);
    failed.failure = UNREACHABLE;
    failed.phase.store(.done, .release);
    state.limits.running = failed;
    try testing.expect(state.limits.harvest());
    try testing.expectEqual(@as(i64, 5), state.limitsResult().?.generated_at_ms);
    try testing.expectEqualStrings(UNREACHABLE, state.limits.failure.?);
    try testing.expect(state.limits.nextStep(1_050) == null);
}

test "insights filter changes hide numbers read for other filters" {
    var state: State = .{};
    defer state.deinit();
    state.show(null);
    installForTesting(&state, .measured, UsageOverviewResult{ .generated_at_ms = 5, .measured = .{
        .by_provider = &.{.{ .provider = "codex" }},
        .by_model = &.{ .{ .provider = "codex", .model = "gpt-6" }, .{ .provider = "claude", .model = "opus" } },
    } });
    try testing.expect(state.measuredResult() != null);
    try testing.expect(!state.measured.due);
    state.setRange(.d30);
    try testing.expect(state.measuredResult() == null);
    try testing.expect(state.measured.due);
    // Back to the filters the answer was read for.
    state.setRange(.d7);
    try testing.expect(state.measuredResult() != null);
    // A model survives a provider change only when it belongs to it.
    state.setModel("gpt-6");
    state.setProvider("codex");
    try testing.expectEqualStrings("gpt-6", state.selected_model.?);
    state.setProvider("claude");
    try testing.expect(state.selected_model == null);
    // Setting a filter from its own text is safe.
    state.setProvider(state.selected_provider);
    try testing.expectEqualStrings("claude", state.selected_provider.?);
}

test "insights abandons a superseded request without waiting for it" {
    var state: State = .{};
    defer state.deinit();
    state.show(null);
    const job = testJob(.measured, WAIT_MS);
    state.measured.running = job;
    state.setRange(.all);
    try testing.expect(state.measured.running == null);
    try testing.expect(job.cancel.load(.acquire));
    try testing.expectEqual(Phase.abandoned, job.phase.load(.acquire));
    job.destroy(); // the worker's part of the hand-over
}

test "insights worker compiles and reads answers from a newer daemon" {
    // Tests never start a worker, so nothing else would analyze its code.
    _ = &Job.create;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"generated_at_ms":7,"later_field":true,"hosts":[{"label":"Studio","state":"ok","local":true,"pending":true,
        \\"metrics":{"runtime_id":"rt","sampled_at_ms":5,"os":"linux","arch":"x86_64","cpu":{"used_percent":12.5,"cores":8}}}]}
    , .{});
    const machines = try decodeResult(MachinesOverviewResult, arena, value);
    try testing.expectEqual(@as(usize, 1), machines.hosts.len);
    try testing.expect(machines.hosts[0].pending);
    try testing.expectEqual(@as(f64, 12.5), machines.hosts[0].metrics.?.cpu.?.used_percent);
    try testing.expectError(error.InvalidResponse, decodeResult(UsageOverviewResult, arena, null));
}

test "insights falls back to this machine's provider usage" {
    const job = testJob(.limits, 0);
    defer job.destroy();
    try job.adoptProviderUsage(.{ .runtime_id = "rt-local", .generated_at_ms = 9, .providers = &.{.{
        .provider = "codex",
        .label = "Codex",
        .status = "ok",
        .windows = &.{.{ .id = "primary", .label = "5-hour", .used_percent = 28 }},
        .fetched_at_ms = 9,
    }} });
    try testing.expect(job.fallback);
    const usage = job.usage.?;
    try testing.expectEqual(@as(usize, 1), usage.limits.len);
    try testing.expectEqualStrings(LOCAL_LABEL, usage.hosts[0].label);
    try testing.expectEqualStrings(protocol.HostState.needs_update, usage.hosts[0].measured_state);
}

test "insights filters survive a restart" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(path);
    var state: State = .{};
    defer state.deinit();
    state.setMachine("rt-1");
    state.setProvider("claude");
    state.setRange(.d30);
    state.usage_view = .cost;
    state.saveFilters(path);
    var restored: State = .{};
    defer restored.deinit();
    restored.loadFilters(path);
    try testing.expectEqualStrings("rt-1", restored.selected_machine.?);
    try testing.expectEqualStrings("claude", restored.selected_provider.?);
    try testing.expect(restored.selected_model == null);
    try testing.expectEqual(Range.d30, restored.range);
    try testing.expectEqual(UsageView.cost, restored.usage_view);
    // Unknown lines and values are ignored.
    restored.parseFilters("range\tyear\nfuture\tx\nbroken\n");
    try testing.expectEqual(Range.d30, restored.range);
}

test "insights drilldown owns its id" {
    var state: State = .{};
    defer state.deinit();
    var key = "rt-1".*;
    state.openMachine(&key);
    key[0] = 'x';
    try testing.expectEqualStrings("rt-1", state.drilldown.?.id());
    state.openAccount("claude-1");
    try testing.expectEqualStrings("claude-1", state.drilldown.?.provider);
    state.hide();
    try testing.expect(state.drilldown == null);
}

test "insights local clock offset" {
    try testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    try testing.expectEqual(@as(i64, 11_016), daysFromCivil(2000, 2, 29));
    try testing.expectEqual(@as(i64, 11_017), daysFromCivil(2000, 3, 1));
    const offset = offsetMinutes(1_796_230_800_000);
    try testing.expect(offset >= -12 * 60 and offset <= 14 * 60);
}
