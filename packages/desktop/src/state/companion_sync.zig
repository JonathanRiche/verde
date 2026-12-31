//! Background sync between the GUI's Companion roster and the daemon-owned
//! companions (Companions v2: `companion.list/create/update/delete/
//! set_active`). Requests run one at a time on worker threads with
//! page-allocated buffers so the render thread never waits on the daemon;
//! results are collected by `poll`. Mutations queue in order; a list follows
//! every mutation, every `companions` change-journal entry, and a slow
//! fallback timer.

const Self = @This();

const std = @import("std");
const loop_wakeup = @import("loop_wakeup");
const daemon_client = @import("../daemon/client.zig");
const roster_model = @import("companion_roster.zig");

const log = std.log.scoped(.companion_sync);

pub const METHOD_LIST = "companion.list";
pub const METHOD_CREATE = "companion.create";
pub const METHOD_UPDATE = "companion.update";
pub const METHOD_DELETE = "companion.delete";
pub const METHOD_SET_ACTIVE = "companion.set_active";
pub const METHOD_NEW_CONVERSATION = "companion.new_conversation";
pub const METHOD_ROUTINE_RESOLVE = "companion.routine.resolve";
pub const METHOD_ACCESS_RESOLVE = "companion.access.resolve";
pub const METHOD_BUDGET_EXTEND = "companion.budget.extend";

/// R2 reads behind the main view: crew index, needs-you cards, activity, memory.
pub const Read = enum {
    crew,
    needs_you,
    activity,
    memory,

    pub fn method(self: Read) []const u8 {
        return switch (self) {
            .crew => "companion.crew.list",
            .needs_you => "companion.needs_you.list",
            .activity => "companion.activity.list",
            .memory => "companion.memory.read",
        };
    }
};
/// Change-journal topic the daemon publishes every companion mutation under.
pub const TOPIC = "companions";
/// Fallback refresh when no journal entry arrives (older daemon, missed
/// entry). The topic drives normal live sync.
pub const REFRESH_MS: i64 = 30_000;
/// Retry delay while the first list has not landed (daemon starting).
pub const RETRY_MS: i64 = 1_500;
const MAX_QUEUED: usize = 16;

pub const Mutation = enum {
    create,
    update,
    delete,
    set_active,
    new_conversation,
    routine_resolve,
    access_resolve,
    budget_extend,
    /// `chat.turn.approve` for a crew approval card.
    turn_approve,
    memory_write,
    /// R5 `self_change` card: Approve/Deny.
    self_change_resolve,
    /// Pending user decision card: Snooze / Dismiss.
    decision_update,

    pub fn method(self: Mutation) []const u8 {
        return switch (self) {
            .create => METHOD_CREATE,
            .update => METHOD_UPDATE,
            .delete => METHOD_DELETE,
            .set_active => METHOD_SET_ACTIVE,
            .new_conversation => METHOD_NEW_CONVERSATION,
            .routine_resolve => METHOD_ROUTINE_RESOLVE,
            .access_resolve => METHOD_ACCESS_RESOLVE,
            .budget_extend => METHOD_BUDGET_EXTEND,
            .turn_approve => "chat.turn.approve",
            .self_change_resolve => "companion.self_change.resolve",
            .decision_update => "companion.decision.update",
            .memory_write => "companion.memory.write",
        };
    }
};

const JobKind = union(enum) { list, mutation: Mutation, read: Read };

/// Daemon `error.code`, clipped; empty when the request never got an answer.
pub const ErrorCode = struct {
    bytes: [40]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *ErrorCode, value: []const u8) void {
        const len = @min(value.len, self.bytes.len);
        @memcpy(self.bytes[0..len], value[0..len]);
        self.len = len;
    }

    pub fn slice(self: *const ErrorCode) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const ReadId = roster_model.Text(96);

const Job = struct {
    kind: JobKind,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    worker: ?std.Thread = null,
    pref_path: []u8,
    params_json: []u8,
    /// The `result` object as JSON on success.
    result_json: ?[]u8 = null,
    error_code: ErrorCode = .{},
    failed: bool = false,
    /// Companion a read is for; empty for the crew index.
    read_id: ReadId = .{},

    fn destroy(self: *Job) void {
        const page = std.heap.page_allocator;
        if (self.worker) |worker| worker.join();
        page.free(self.pref_path);
        page.free(self.params_json);
        if (self.result_json) |json| page.free(json);
        page.destroy(self);
    }
};

const Queued = struct { mutation: Mutation, params_json: []u8 };

pub const Outcome = union(enum) {
    none,
    /// A `companion.list` result object (owned by the caller's allocator).
    listed: []u8,
    /// A mutation landed; its result object (owned by the caller's allocator).
    mutated: struct { mutation: Mutation, json: []u8 },
    /// The daemon refused a mutation (`invalid_name`, `duplicate_name`, …).
    rejected: struct { mutation: Mutation, code: ErrorCode },
    /// No answer (daemon down or a transport error).
    failed: ?Mutation,
    /// An R2 read landed (result object, owned by the caller's allocator).
    read: struct { read: Read, id: ReadId, json: []u8 },
    /// An R2 read failed (older daemon: `unknown_method`); the view degrades.
    read_failed: struct { read: Read, id: ReadId },
};

var change_signal = std.atomic.Value(bool).init(false);
/// Counts `companions` change entries; other readers (R9 rules) compare it.
var change_generation = std.atomic.Value(u64).init(0);

job: ?*Job = null,
queue: [MAX_QUEUED]Queued = undefined,
queue_len: usize = 0,
/// Set when the roster must be re-read (after a mutation or a change entry).
list_wanted: bool = true,
/// R2 reads wanted, with the companion id they are for (activity, memory,
/// needs-you take one; crew lists every companion).
reads_wanted: std.EnumSet(Read) = .empty,
read_id: [96]u8 = undefined,
read_id_len: usize = 0,
last_list_started_ms: i64 = 0,

/// True for a change-journal entry about companions.
pub fn isChangeEntry(topic: []const u8) bool {
    return std.mem.eql(u8, topic, TOPIC);
}

/// Called from the change-cursor thread; the frame thread lists on its next poll.
pub fn signalChanged() void {
    change_signal.store(true, .release);
    _ = change_generation.fetchAdd(1, .acq_rel);
}

/// Bumped by every `companions` change entry (see `signalChanged`).
pub fn changeGeneration() u64 {
    return change_generation.load(.acquire);
}

pub fn deinit(self: *Self) void {
    if (self.job) |job| job.destroy();
    self.job = null;
    for (self.queue[0..self.queue_len]) |queued| std.heap.page_allocator.free(queued.params_json);
    self.queue_len = 0;
}

pub fn busy(self: *const Self) bool {
    return self.job != null;
}

pub fn hasPendingMutations(self: *const Self) bool {
    return self.queue_len > 0 or (self.job != null and std.meta.activeTag(self.job.?.kind) == .mutation);
}

/// Queues a mutation with JSON-encodable `params`. False when the queue is
/// full or encoding failed.
pub fn enqueue(self: *Self, mutation: Mutation, params: anytype) bool {
    if (self.queue_len >= MAX_QUEUED) return false;
    const json = std.json.Stringify.valueAlloc(std.heap.page_allocator, params, .{ .emit_null_optional_fields = false }) catch return false;
    self.queue[self.queue_len] = .{ .mutation = mutation, .params_json = json };
    self.queue_len += 1;
    return true;
}

pub fn requestList(self: *Self) void {
    self.list_wanted = true;
}

/// Drops queued per-companion reads (preserving global `.crew`) on switch.
pub fn clearScopedReads(self: *Self) void {
    self.reads_wanted.remove(.needs_you);
    self.reads_wanted.remove(.activity);
    self.reads_wanted.remove(.memory);
    self.read_id_len = 0;
}

/// Asks for an R2 read on the next idle pump (`companion_id` may be empty for crew).
pub fn requestRead(self: *Self, read: Read, companion_id: []const u8) void {
    if (read != .crew) {
        const len = @min(companion_id.len, self.read_id.len);
        @memcpy(self.read_id[0..len], companion_id[0..len]);
        self.read_id_len = len;
    }
    self.reads_wanted.insert(read);
}

/// Starts the next request when idle: queued mutations first, then a list
/// when one is wanted, signalled, due, or the roster never loaded.
pub fn pump(self: *Self, pref_path: []const u8, loaded: bool, now_ms: i64) void {
    if (self.job != null) return;
    if (self.queue_len > 0) {
        const next = self.queue[0];
        std.mem.copyForwards(Queued, self.queue[0 .. self.queue_len - 1], self.queue[1..self.queue_len]);
        self.queue_len -= 1;
        self.job = spawn(.{ .mutation = next.mutation }, pref_path, next.params_json);
        std.heap.page_allocator.free(next.params_json);
        return;
    }
    if (change_signal.swap(false, .acq_rel)) self.list_wanted = true;
    if (loaded and !self.list_wanted) {
        var reads = self.reads_wanted.iterator();
        if (reads.next()) |read| {
            self.reads_wanted.remove(read);
            const id = self.read_id[0..self.read_id_len];
            var buffer: [160]u8 = undefined;
            const params = switch (read) {
                .crew => "{}",
                .activity => std.fmt.bufPrint(&buffer, "{{\"id\":\"{s}\",\"limit\":40}}", .{id}) catch return,
                .needs_you, .memory => std.fmt.bufPrint(&buffer, "{{\"id\":\"{s}\"}}", .{id}) catch return,
            };
            if (read != .crew and id.len == 0) return;
            self.job = spawn(.{ .read = read }, pref_path, params);
            if (self.job) |job| job.read_id.set(id);
            return;
        }
    }
    const elapsed = now_ms - self.last_list_started_ms;
    // Before the first list lands, retry on a short timer (daemon starting).
    const start = if (!loaded) elapsed >= RETRY_MS else self.list_wanted or elapsed >= REFRESH_MS;
    if (!start) return;
    self.list_wanted = false;
    self.last_list_started_ms = now_ms;
    self.job = spawn(.list, pref_path, "{}");
}

/// Collects a finished request. `allocator` owns any returned JSON.
pub fn poll(self: *Self, allocator: std.mem.Allocator) Outcome {
    const job = self.job orelse return .none;
    if (!job.done.load(.acquire)) return .none;
    self.job = null;
    defer job.destroy();
    if (job.kind == .read) {
        const read = job.kind.read;
        if (job.failed or job.error_code.len > 0) return .{ .read_failed = .{ .read = read, .id = job.read_id } };
        const json = allocator.dupe(u8, job.result_json orelse return .{ .read_failed = .{ .read = read, .id = job.read_id } }) catch return .{ .read_failed = .{ .read = read, .id = job.read_id } };
        return .{ .read = .{ .read = read, .id = job.read_id, .json = json } };
    }
    const mutation: ?Mutation = switch (job.kind) {
        .list, .read => null,
        .mutation => |value| value,
    };
    if (mutation != null) self.list_wanted = true;
    if (job.error_code.len > 0) return .{ .rejected = .{ .mutation = mutation orelse return .{ .failed = null }, .code = job.error_code } };
    if (job.failed) return .{ .failed = mutation };
    const json = allocator.dupe(u8, job.result_json orelse return .{ .failed = mutation }) catch return .{ .failed = mutation };
    return if (mutation) |value| .{ .mutated = .{ .mutation = value, .json = json } } else .{ .listed = json };
}

fn spawn(kind: JobKind, pref_path: []const u8, params_json: []const u8) ?*Job {
    const page = std.heap.page_allocator;
    const job = page.create(Job) catch return null;
    job.* = .{
        .kind = kind,
        .pref_path = page.dupe(u8, pref_path) catch {
            page.destroy(job);
            return null;
        },
        .params_json = page.dupe(u8, params_json) catch {
            page.free(job.pref_path);
            page.destroy(job);
            return null;
        },
    };
    job.worker = std.Thread.spawn(.{}, workerMain, .{job}) catch {
        job.worker = null;
        job.failed = true;
        job.done.store(true, .release);
        return job;
    };
    return job;
}

fn workerMain(job: *Job) void {
    defer {
        job.done.store(true, .release);
        loop_wakeup.notify();
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const method = switch (job.kind) {
        .list => METHOD_LIST,
        .mutation => |mutation| mutation.method(),
        .read => |read| read.method(),
    };
    const params = std.json.parseFromSliceLeaky(std.json.Value, allocator, job.params_json, .{}) catch {
        job.failed = true;
        return;
    };
    var transport: daemon_client.HeadlessTransport = .{ .allocator = allocator, .pref_path = job.pref_path };
    var client = daemon_client.headlessClient(allocator, &transport);
    var parsed = client.call(method, params) catch |err| {
        log.debug("{s} failed: {s}", .{ method, @errorName(err) });
        job.failed = true;
        return;
    };
    defer parsed.deinit();
    if (parsed.response.err) |err| {
        job.error_code.set(if (err.code.len > 0) err.code else "error");
        return;
    }
    const result = parsed.response.result orelse {
        job.failed = true;
        return;
    };
    if (result != .object) {
        job.failed = true;
        return;
    }
    job.result_json = std.json.Stringify.valueAlloc(std.heap.page_allocator, result, .{}) catch {
        job.failed = true;
        return;
    };
}

test "mutations run before lists and a change signal asks for a list" {
    var sync: Self = .{ .list_wanted = false, .last_list_started_ms = 0 };
    defer sync.deinit();
    try std.testing.expect(sync.enqueue(.update, .{ .id = "cmp_a", .name = @as(?[]const u8, "Otto"), .look = @as(?[]const u8, null) }));
    try std.testing.expectEqualStrings("{\"id\":\"cmp_a\",\"name\":\"Otto\"}", sync.queue[0].params_json);
    try std.testing.expect(sync.hasPendingMutations());
    signalChanged();
    try std.testing.expect(change_signal.load(.acquire));
    try std.testing.expect(isChangeEntry("companions"));
    try std.testing.expect(!isChangeEntry("chat.thread"));
    change_signal.store(false, .release);
}
