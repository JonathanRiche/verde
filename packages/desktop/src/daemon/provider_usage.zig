//! `providers.usage`: plan limits for every installed provider, read without
//! running a model turn. Each provider is read on its own thread behind a
//! short cache. A request waits at most `deadline_ms` and answers with what
//! is ready, so one slow or failing provider never fails or stalls the rest.
//! Nothing here holds a daemon lock or touches chat turns; a read that is
//! still running after the deadline finishes in the background and fills the
//! cache for the next request.

const std = @import("std");
const platform_runtime = @import("platform_runtime");
const usage = @import("../providers/usage.zig");
const send_runner = @import("../chat/send_runner.zig");
const process_env = @import("../platform/env.zig");
const provider_cli_version = @import("../providers/cli_version.zig");
const custom_acp_agents = @import("../app/custom_acp_agents.zig");

const log = std.log.scoped(.provider_usage);

pub const Provider = usage.Provider;
pub const ProviderUsage = usage.ProviderUsage;

/// Answers younger than this are served from the cache unless refreshed.
pub const CACHE_TTL_MS: i64 = 60_000;
/// Longest one request waits before answering with what is ready.
pub const DEADLINE_MS: i64 = 15_000;
/// A read still running this long is abandoned: its late answer is dropped
/// and the next request starts a fresh one.
pub const ABANDON_AFTER_MS: i64 = 120_000;
/// A forced refresh this soon after a good answer returns that answer, so
/// several open screens (or paired devices) cannot hammer a provider.
pub const FORCED_REFRESH_COOLDOWN_MS: i64 = 10_000;
const POLL_MS: u64 = 25;
/// Shutdown waits this long for reads to finish before leaving them be.
const DEINIT_WAIT_MS: u64 = 2_000;

/// Reads one provider; everything returned lives in `arena`.
pub const ReadFn = *const fn (arena: std.mem.Allocator, provider: Provider, now_ms: i64) anyerror!ProviderUsage;
pub const InstalledFn = *const fn (provider: Provider) bool;
pub const ClockFn = *const fn () i64;

pub const Options = struct {
    read: ReadFn = productionRead,
    installed: InstalledFn = productionInstalled,
    now_ms: ClockFn = platform_runtime.unixTimestampMs,
    cache_ttl_ms: i64 = CACHE_TTL_MS,
    deadline_ms: i64 = DEADLINE_MS,
    abandon_after_ms: i64 = ABANDON_AFTER_MS,
    forced_refresh_cooldown_ms: i64 = FORCED_REFRESH_COOLDOWN_MS,
    poll_ms: u64 = POLL_MS,
};

/// One finished read with its own arena.
const Entry = struct {
    arena: std.heap.ArenaAllocator,
    usage: ProviderUsage,

    fn destroy(self: *Entry, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn failed(self: *const Entry) bool {
        return std.mem.eql(u8, self.usage.status, usage.Status.@"error");
    }
};

const Slot = struct {
    /// Most recent answer, good or not.
    latest: ?*Entry = null,
    /// Most recent non-error answer; shown (marked stale) when a later read fails.
    good: ?*Entry = null,
    in_flight: bool = false,
    started_ms: i64 = 0,
    /// Bumped per read so an abandoned read's answer is recognised and dropped.
    generation: u64 = 0,
};

const Job = struct {
    service: *Service,
    provider: Provider,
    generation: u64,
};

pub const Service = struct {
    allocator: std.mem.Allocator,
    options: Options = .{},
    mutex: std.atomic.Mutex = .unlocked,
    slots: std.EnumArray(Provider, Slot) = .initFill(.{}),
    workers: std.atomic.Value(usize) = .init(0),

    /// Waits briefly for running reads. A wedged read keeps its slot memory
    /// (leaked rather than freed under it); the process is exiting anyway.
    pub fn deinit(self: *Service) void {
        var waited: u64 = 0;
        while (self.workers.load(.acquire) != 0) : (waited += 5) {
            if (waited >= DEINIT_WAIT_MS) {
                log.warn("leaving {d} provider usage read(s) running at shutdown", .{self.workers.load(.acquire)});
                return;
            }
            platform_runtime.sleepMillis(5);
        }
        for (&self.slots.values) |*slot| {
            if (slot.latest) |entry| if (slot.good != entry) entry.destroy(self.allocator);
            if (slot.good) |entry| entry.destroy(self.allocator);
            slot.* = .{};
        }
    }

    /// One row per installed provider in display order, copied into `arena`.
    /// `refresh` ignores cached answers; reads already running are joined.
    pub fn collect(self: *Service, arena: std.mem.Allocator, refresh: bool) ![]ProviderUsage {
        return self.collectWithin(arena, refresh, null);
    }

    /// `collect` for a caller with its own patience. `wait_ms_override`
    /// shortens the wait (0 answers with what is ready now); it never extends
    /// it past the service's own deadline.
    pub fn collectWithin(self: *Service, arena: std.mem.Allocator, refresh: bool, wait_ms_override: ?u32) ![]ProviderUsage {
        const started = self.options.now_ms();
        const wait_limit_ms = if (wait_ms_override) |wait_ms| @min(@as(i64, wait_ms), self.options.deadline_ms) else self.options.deadline_ms;
        const order = usage.display_order;
        var installed: [order.len]bool = undefined;
        for (order, &installed) |provider, *flag| flag.* = self.options.installed(provider);

        var waiting: [order.len]bool = @splat(false);
        self.lock();
        for (order, installed, &waiting) |provider, is_installed, *wait| {
            if (!is_installed or !usage.supportsTurnFreeRead(provider)) continue;
            const slot = self.slots.getPtr(provider);
            if (slot.in_flight and started - slot.started_ms < self.options.abandon_after_ms) {
                wait.* = true;
                continue;
            }
            const fresh = if (slot.latest) |entry| started - entry.usage.fetched_at_ms < self.options.cache_ttl_ms else false;
            if (fresh and !refresh) continue;
            if (refresh and self.coolingDown(slot, started)) continue;
            self.startLocked(provider, slot, started) catch |err| {
                log.warn("could not start {s} usage read: {s}", .{ @tagName(provider), @errorName(err) });
                continue;
            };
            wait.* = true;
        }
        self.unlock();

        while (self.anyInFlight(&waiting)) {
            if (self.options.now_ms() - started >= wait_limit_ms) break;
            platform_runtime.sleepMillis(self.options.poll_ms);
        }

        var rows: std.ArrayList(ProviderUsage) = .empty;
        self.lock();
        defer self.unlock();
        for (order, installed) |provider, is_installed| {
            if (!is_installed) continue;
            if (!usage.supportsTurnFreeRead(provider)) {
                try rows.append(arena, usage.unsupported(provider));
                continue;
            }
            try rows.append(arena, try self.rowLocked(arena, provider, wait_limit_ms));
        }
        return rows.items;
    }

    /// Whether a read is still running, so an answer given now is not final.
    pub fn anyRunning(self: *Service) bool {
        self.lock();
        defer self.unlock();
        const now = self.options.now_ms();
        for (&self.slots.values) |*slot| {
            if (slot.in_flight and now - slot.started_ms < self.options.abandon_after_ms) return true;
        }
        return false;
    }

    /// Only a good latest answer holds a refresh back; after a failure the
    /// user may retry at once.
    fn coolingDown(self: *const Service, slot: *const Slot, now_ms: i64) bool {
        const latest = slot.latest orelse return false;
        return !latest.failed() and now_ms - latest.usage.fetched_at_ms < self.options.forced_refresh_cooldown_ms;
    }

    fn lock(self: *Service) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *Service) void {
        self.mutex.unlock();
    }

    fn anyInFlight(self: *Service, waiting: []const bool) bool {
        self.lock();
        defer self.unlock();
        for (usage.display_order, waiting) |provider, wait| {
            if (wait and self.slots.getPtr(provider).in_flight) return true;
        }
        return false;
    }

    fn startLocked(self: *Service, provider: Provider, slot: *Slot, now_ms: i64) !void {
        const job = try self.allocator.create(Job);
        errdefer self.allocator.destroy(job);
        job.* = .{ .service = self, .provider = provider, .generation = slot.generation +% 1 };
        _ = self.workers.fetchAdd(1, .acq_rel);
        errdefer _ = self.workers.fetchSub(1, .acq_rel);
        const thread = try std.Thread.spawn(.{}, worker, .{job});
        thread.detach();
        slot.generation = job.generation;
        slot.in_flight = true;
        slot.started_ms = now_ms;
    }

    fn worker(job: *Job) void {
        const self = job.service;
        const entry = self.readEntry(job.provider);
        self.lock();
        const slot = self.slots.getPtr(job.provider);
        if (slot.generation == job.generation) {
            slot.in_flight = false;
            if (entry) |fresh| self.storeLocked(slot, fresh);
        } else if (entry) |stale| {
            stale.destroy(self.allocator);
        }
        self.unlock();
        self.allocator.destroy(job);
        // Last: deinit may free the slots once this reaches zero.
        _ = self.workers.fetchSub(1, .acq_rel);
    }

    fn readEntry(self: *Service, provider: Provider) ?*Entry {
        const entry = self.allocator.create(Entry) catch return null;
        entry.arena = .init(self.allocator);
        const arena = entry.arena.allocator();
        const now = self.options.now_ms();
        entry.usage = self.options.read(arena, provider, now) catch |err| blk: {
            var buf: [160]u8 = undefined;
            break :blk usage.failure(arena, provider, usage.readErrorMessage(&buf, provider, err), now) catch {
                entry.destroy(self.allocator);
                return null;
            };
        };
        if (entry.usage.fetched_at_ms == 0) entry.usage.fetched_at_ms = now;
        return entry;
    }

    fn storeLocked(self: *Service, slot: *Slot, entry: *Entry) void {
        if (slot.latest) |old| if (old != slot.good) old.destroy(self.allocator);
        slot.latest = entry;
        if (!entry.failed()) {
            if (slot.good) |old| old.destroy(self.allocator);
            slot.good = entry;
        }
    }

    fn rowLocked(self: *Service, arena: std.mem.Allocator, provider: Provider, waited_ms: i64) !ProviderUsage {
        const slot = self.slots.getPtr(provider);
        var buf: [160]u8 = undefined;
        if (slot.in_flight) {
            // Past the deadline: last good numbers, marked stale, or a timeout.
            const message = std.fmt.bufPrint(&buf, "{s} is still answering; try Refresh in a moment.", .{usage.providerLabel(provider)}) catch "Still answering.";
            if (slot.good) |good| return staleCopy(arena, good.usage, message);
            const timeout = std.fmt.bufPrint(&buf, "{s} did not answer within {d} s.", .{ usage.providerLabel(provider), @divTrunc(waited_ms + 999, 1000) }) catch "No answer in time.";
            return usage.failure(arena, provider, timeout, 0);
        }
        const latest = slot.latest orelse return usage.failure(arena, provider, "Could not start the usage read.", 0);
        if (latest.failed()) if (slot.good) |good| return staleCopy(arena, good.usage, latest.usage.message orelse "Refresh failed.");
        return cloneUsage(arena, latest.usage);
    }
};

/// The daemon's single service; reads go through `send_runner` providers.
var daemon_service: Service = .{ .allocator = std.heap.page_allocator };

pub fn daemonService() *Service {
    return &daemon_service;
}

/// Claude through the bridge's SDK read, Codex through its app-server.
/// Clients get a thread-safe allocator (they run processes and I/O threads);
/// only their answers are copied into `arena`.
fn productionRead(arena: std.mem.Allocator, provider: Provider, now_ms: i64) anyerror!ProviderUsage {
    const client_allocator = std.heap.smp_allocator;
    switch (provider) {
        .claude => {
            var client = try send_runner.connectProvider(client_allocator, .claude, "", false);
            defer client.deinit();
            const line = try client.claude.readUsageAlloc(arena);
            return usage.normalizedUsage(arena, .claude, line, now_ms);
        },
        .codex => {
            // Same shared app-server `/usage` uses; started if it is not running.
            var client = try send_runner.connectProvider(client_allocator, .codex, "", true);
            defer client.deinit();
            const payloads = try client.codex.readUsagePayloadsAlloc(arena);
            return usage.codexUsage(arena, payloads.rate_limits, payloads.account, now_ms);
        },
        .antigravity => {
            var client = try send_runner.connectProvider(client_allocator, .antigravity, "", false);
            defer client.deinit();
            const usage_json = client.antigravity.readUsageJsonAlloc(arena) catch |err| switch (err) {
                error.AntigravitySignedOut => return .{
                    .provider = "antigravity",
                    .label = usage.providerLabel(.antigravity),
                    .status = usage.Status.not_signed_in,
                    .message = "Sign in to Antigravity to see your plan and limits.",
                    .fetched_at_ms = now_ms,
                },
                error.FileNotFound => return err,
                else => null,
            };
            const tier = client.antigravity.readTierAlloc(arena) catch |err| switch (err) {
                error.AntigravitySignedOut => if (usage_json != null) null else return .{
                    .provider = "antigravity",
                    .label = usage.providerLabel(.antigravity),
                    .status = usage.Status.not_signed_in,
                    .message = "Sign in to Antigravity to see your plan.",
                    .fetched_at_ms = now_ms,
                },
                else => if (usage_json != null) null else return err,
            };
            return usage.antigravityUsage(arena, usage_json, tier, now_ms);
        },
        .grok => {
            var client = try send_runner.connectProvider(client_allocator, .grok, "", false);
            defer client.deinit();
            const tier = client.grok.readPlanTierAlloc(arena) catch |err| switch (err) {
                error.GrokSignedOut => return .{
                    .provider = "grok",
                    .label = usage.providerLabel(.grok),
                    .status = usage.Status.not_signed_in,
                    .message = "Sign in to Grok Build (`grok login`) to see your plan.",
                    .fetched_at_ms = now_ms,
                },
                else => return err,
            };
            return usage.grokUsage(arena, tier, now_ms);
        },
        .fx => {
            var client = try send_runner.connectProvider(client_allocator, .fx, "", false);
            defer client.deinit();
            const payloads = try client.fx.readUsagePayloadsAlloc(arena);
            return usage.fxUsage(arena, payloads.usage_json, payloads.credits_json, now_ms);
        },
        else => return usage.unsupported(provider),
    }
}

/// Mirrors the readiness checks: an executable on PATH (Claude also needs
/// Node for the bridge), or a configured custom ACP agent.
fn productionInstalled(provider: Provider) bool {
    return switch (provider) {
        .claude => process_env.commandExists("node") and provider_cli_version.executableForProvider("claude") != null,
        .custom_acp => customAcpAgentConfigured(),
        else => provider_cli_version.executableForProvider(@tagName(provider)) != null,
    };
}

fn customAcpAgentConfigured() bool {
    const allocator = std.heap.page_allocator;
    const agents = custom_acp_agents.loadFromConfigFileAlloc(allocator) catch return false;
    defer custom_acp_agents.freeAgents(allocator, agents);
    for (agents) |agent| if (process_env.commandExists(agent.command)) return true;
    return false;
}

fn staleCopy(arena: std.mem.Allocator, source: ProviderUsage, message: []const u8) !ProviderUsage {
    var copy = try cloneUsage(arena, source);
    copy.stale = true;
    copy.message = try arena.dupe(u8, message);
    return copy;
}

/// Deep copy so the answer outlives cache entries replaced after unlock.
fn cloneUsage(arena: std.mem.Allocator, source: ProviderUsage) !ProviderUsage {
    var copy = source;
    copy.provider = try arena.dupe(u8, source.provider);
    copy.label = try arena.dupe(u8, source.label);
    copy.status = try arena.dupe(u8, source.status);
    copy.message = try dupeOptional(arena, source.message);
    copy.plan = try dupeOptional(arena, source.plan);
    copy.account_key = try dupeOptional(arena, source.account_key);
    const windows = try arena.alloc(usage.UsageWindow, source.windows.len);
    for (windows, source.windows) |*dst, src| {
        dst.* = src;
        dst.id = try arena.dupe(u8, src.id);
        dst.label = try arena.dupe(u8, src.label);
        dst.severity = try dupeOptional(arena, src.severity);
        dst.pace = try dupeOptional(arena, src.pace);
    }
    copy.windows = windows;
    if (source.credits) |credits| {
        var credits_copy = credits;
        credits_copy.label = try arena.dupe(u8, credits.label);
        credits_copy.currency = try dupeOptional(arena, credits.currency);
        credits_copy.note = try dupeOptional(arena, credits.note);
        copy.credits = credits_copy;
    }
    return copy;
}

fn dupeOptional(arena: std.mem.Allocator, value: ?[]const u8) !?[]const u8 {
    return if (value) |text| try arena.dupe(u8, text) else null;
}

// Tests drive the service with fake readers and a fake clock; no provider
// CLI, network, or daemon is involved.

const testing = std.testing;

const Fake = struct {
    var clock_ms: std.atomic.Value(i64) = .init(1_000_000);
    var reads: std.atomic.Value(u32) = .init(0);
    /// While set, reads park until it clears (finite: tests always clear it).
    var hold: std.atomic.Value(bool) = .init(false);
    var fail_codex: std.atomic.Value(bool) = .init(false);

    fn reset() void {
        clock_ms.store(1_000_000, .release);
        reads.store(0, .release);
        hold.store(false, .release);
        fail_codex.store(false, .release);
    }

    fn now() i64 {
        return clock_ms.load(.acquire);
    }

    fn installed(provider: Provider) bool {
        return provider == .claude or provider == .codex or provider == .cursor;
    }

    fn read(arena: std.mem.Allocator, provider: Provider, now_ms: i64) anyerror!ProviderUsage {
        _ = reads.fetchAdd(1, .acq_rel);
        var spins: usize = 0;
        while (hold.load(.acquire) and spins < 4_000) : (spins += 1) platform_runtime.sleepMillis(1);
        if (provider == .codex and fail_codex.load(.acquire)) return error.ConnectionRefused;
        const windows = try arena.alloc(usage.UsageWindow, 1);
        windows[0] = .{ .id = "weekly", .label = "Weekly", .used_percent = @floatFromInt(@rem(now_ms, 100)) };
        return .{ .provider = @tagName(provider), .label = usage.providerLabel(provider), .status = usage.Status.ok, .windows = windows, .fetched_at_ms = now_ms, .account_key = try arena.dupe(u8, "account-key") };
    }
};

/// Reads start on their own threads; wait (finitely) until `count` began.
fn waitForReads(count: u32) void {
    var spins: usize = 0;
    while (Fake.reads.load(.acquire) < count and spins < 4_000) : (spins += 1) platform_runtime.sleepMillis(1);
}

fn testService() Service {
    Fake.reset();
    return .{ .allocator = testing.allocator, .options = .{
        .read = Fake.read,
        .installed = Fake.installed,
        .now_ms = Fake.now,
        .deadline_ms = 2_000,
        .poll_ms = 1,
        .forced_refresh_cooldown_ms = 0,
    } };
}

test "usage lists installed providers in order and marks unreadable ones unsupported" {
    var service = testService();
    defer service.deinit();
    // The fake clock never advances, so the request waits for both reads.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const rows = try service.collect(arena_state.allocator(), false);
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqualStrings("claude", rows[0].provider);
    try testing.expectEqualStrings("codex", rows[1].provider);
    try testing.expectEqualStrings("cursor", rows[2].provider);
    try testing.expectEqualStrings(usage.Status.ok, rows[0].status);
    try testing.expectEqualStrings(usage.Status.not_supported, rows[2].status);
    try testing.expectEqual(@as(u32, 2), Fake.reads.load(.acquire));
}

test "usage serves the cache inside the TTL and rereads after it or on refresh" {
    var service = testService();
    defer service.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try service.collect(arena, false);
    try testing.expectEqual(@as(u32, 2), Fake.reads.load(.acquire));
    _ = Fake.clock_ms.fetchAdd(CACHE_TTL_MS - 1, .acq_rel);
    _ = try service.collect(arena, false);
    try testing.expectEqual(@as(u32, 2), Fake.reads.load(.acquire));
    _ = try service.collect(arena, true);
    try testing.expectEqual(@as(u32, 4), Fake.reads.load(.acquire));
    _ = Fake.clock_ms.fetchAdd(CACHE_TTL_MS, .acq_rel);
    const rows = try service.collect(arena, false);
    try testing.expectEqual(@as(u32, 6), Fake.reads.load(.acquire));
    try testing.expectEqual(Fake.now(), rows[0].fetched_at_ms);
}

test "usage: a failing provider keeps others ok and falls back to its last good answer" {
    var service = testService();
    defer service.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try service.collect(arena, false);
    const first_fetch = first[1].fetched_at_ms;
    Fake.fail_codex.store(true, .release);
    _ = Fake.clock_ms.fetchAdd(5, .acq_rel);
    const rows = try service.collect(arena, true);
    try testing.expectEqualStrings(usage.Status.ok, rows[0].status);
    try testing.expect(!rows[0].stale);
    // Codex failed: the earlier numbers come back, marked stale, with why.
    try testing.expectEqualStrings(usage.Status.ok, rows[1].status);
    try testing.expect(rows[1].stale);
    try testing.expectEqual(first_fetch, rows[1].fetched_at_ms);
    try testing.expectEqualStrings("Could not reach Codex.", rows[1].message.?);
}

test "usage: a failure with no earlier answer is an error row, not a failed response" {
    var service = testService();
    defer service.deinit();
    Fake.fail_codex.store(true, .release);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const rows = try service.collect(arena_state.allocator(), false);
    try testing.expectEqualStrings(usage.Status.ok, rows[0].status);
    try testing.expectEqualStrings(usage.Status.@"error", rows[1].status);
    try testing.expectEqualStrings("Could not reach Codex.", rows[1].message.?);
}

test "usage: the deadline answers with what is ready and the late read fills the cache" {
    var service = testService();
    service.options.now_ms = platform_runtime.unixTimestampMs;
    service.options.deadline_ms = 30;
    defer service.deinit();
    // Runs before deinit, even when an expectation fails.
    defer Fake.hold.store(false, .release);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    Fake.hold.store(true, .release);
    const rows = try service.collect(arena, false);
    try testing.expectEqualStrings(usage.Status.@"error", rows[0].status);
    try testing.expectEqualStrings("Claude did not answer within 1 s.", rows[0].message.?);
    // A second request while the reads still run joins them instead of
    // starting more.
    waitForReads(2);
    _ = try service.collect(arena, true);
    try testing.expectEqual(@as(u32, 2), Fake.reads.load(.acquire));

    Fake.hold.store(false, .release);
    var spins: usize = 0;
    while (service.workers.load(.acquire) != 0 and spins < 2_000) : (spins += 1) platform_runtime.sleepMillis(1);
    try testing.expectEqual(@as(usize, 0), service.workers.load(.acquire));
    const later = try service.collect(arena, false);
    try testing.expectEqualStrings(usage.Status.ok, later[0].status);
    try testing.expectEqual(@as(u32, 2), Fake.reads.load(.acquire));
}

test "usage: an abandoned read's late answer is dropped" {
    var service = testService();
    service.options.deadline_ms = 0;
    defer service.deinit();
    defer Fake.hold.store(false, .release);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    Fake.hold.store(true, .release);
    _ = try service.collect(arena, false);
    const first_generation = service.slots.getPtr(.claude).generation;
    waitForReads(2);
    _ = Fake.clock_ms.fetchAdd(ABANDON_AFTER_MS, .acq_rel);
    _ = try service.collect(arena, false);
    try testing.expectEqual(first_generation + 1, service.slots.getPtr(.claude).generation);
    waitForReads(4);
    try testing.expectEqual(@as(u32, 4), Fake.reads.load(.acquire));
    Fake.hold.store(false, .release);
    // The first reads answer late with the old generation and are dropped;
    // only the second read's answer lands.
    var spins: usize = 0;
    while (service.workers.load(.acquire) != 0 and spins < 4_000) : (spins += 1) platform_runtime.sleepMillis(1);
    try testing.expectEqual(@as(usize, 0), service.workers.load(.acquire));
    try testing.expect(!service.slots.getPtr(.claude).in_flight);
    try testing.expectEqual(Fake.now(), service.slots.getPtr(.claude).latest.?.usage.fetched_at_ms);
}

test "usage: a caller's shorter wait answers with what is ready, and a longer one keeps the deadline" {
    var service = testService();
    service.options.now_ms = platform_runtime.unixTimestampMs;
    defer service.deinit();
    defer Fake.hold.store(false, .release);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    Fake.hold.store(true, .release);
    service.options.deadline_ms = 60_000;
    const started = platform_runtime.unixTimestampMs();
    const rows = try service.collectWithin(arena, false, 0);
    try testing.expect(platform_runtime.unixTimestampMs() - started < 5_000);
    try testing.expectEqualStrings(usage.Status.@"error", rows[0].status);
    try testing.expect(service.anyRunning());

    service.options.deadline_ms = 60;
    const capped = platform_runtime.unixTimestampMs();
    _ = try service.collectWithin(arena, false, 60_000);
    try testing.expect(platform_runtime.unixTimestampMs() - capped < 5_000);

    Fake.hold.store(false, .release);
    var spins: usize = 0;
    while (service.anyRunning() and spins < 4_000) : (spins += 1) platform_runtime.sleepMillis(1);
    try testing.expect(!service.anyRunning());
    const later = try service.collectWithin(arena, false, 0);
    try testing.expectEqualStrings(usage.Status.ok, later[0].status);
    try testing.expectEqualStrings("account-key", later[0].account_key.?);
}

test "usage: forced refreshes keep 10 s between good reads, but a failure may be retried at once" {
    var service = testService();
    service.options.forced_refresh_cooldown_ms = FORCED_REFRESH_COOLDOWN_MS;
    defer service.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    Fake.fail_codex.store(true, .release);
    _ = try service.collect(arena, true);
    try testing.expectEqual(@as(u32, 2), Fake.reads.load(.acquire));
    // Claude answered and cools down; Codex failed and is read again.
    Fake.fail_codex.store(false, .release);
    _ = Fake.clock_ms.fetchAdd(1, .acq_rel);
    const rows = try service.collect(arena, true);
    try testing.expectEqual(@as(u32, 3), Fake.reads.load(.acquire));
    try testing.expectEqualStrings(usage.Status.ok, rows[1].status);
    _ = try service.collect(arena, true);
    try testing.expectEqual(@as(u32, 3), Fake.reads.load(.acquire));
    _ = Fake.clock_ms.fetchAdd(FORCED_REFRESH_COOLDOWN_MS, .acq_rel);
    _ = try service.collect(arena, true);
    try testing.expectEqual(@as(u32, 5), Fake.reads.load(.acquire));
}
