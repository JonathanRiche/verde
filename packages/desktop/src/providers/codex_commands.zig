//! Which conversation of Verde's Codex app-server a command belongs to.
//!
//! One process runs the commands of all conversations, and only what a command
//! was started with says whose it is. Codex reports each command to its
//! conversation: about 150 ms after the start, or at the end if that is sooner.
//! At that moment this looks which processes Codex has started, and remembers
//! which reports may be about which of them. A process counts as a conversation's
//! while the open reports of its group are as many as the processes in it. So
//! one that Codex didn't report leaves its whole group unknown.
//!
//! After the person's yes Codex starts a command without another report. Then
//! the answer stands for it.
//!
//! It only matters next to a supervised chat, so nothing is kept before the
//! first of them runs, or the first yes to a supervised conversation. Linux
//! only, like daemon/caller_check.zig. In memory only, and gone with the
//! app-server.

const std = @import("std");
const platform_runtime = @import("platform_runtime");
const codex_conversations = @import("codex_conversations.zig");
const peer_process = @import("../platform/peer_process.zig");
const Mutex = @import("../platform/fair_mutex.zig").Mutex;

pub const Process = peer_process.Process;

/// Codex reports a command that still runs no sooner and, on a busy computer,
/// not much later than this after its start. Tried with 0.146, 0.179 and 0.180.
const REPORT_AFTER_MS = 140;
const REPORT_BEFORE_MS = 450;
/// One that the person types is reported at once.
const TYPED_BEFORE_MS = 100;
/// A report that is heard later than this says nothing of what runs now.
const HEARD_WITHIN_MS = 300;
/// The end of a command that was reported at its end follows by then.
const END_FOLLOWS_MS = 30;
/// Codex starts a command that soon after the answer.
const ANSWER_BEFORE_MS = 300;
const MAX_ANSWERS = 1024;

const Id = struct {
    buffer: [codex_conversations.MAX_ID_LEN]u8,
    len: usize,

    fn of(value: []const u8) ?Id {
        if (value.len == 0 or value.len > codex_conversations.MAX_ID_LEN) return null;
        var id: Id = .{ .buffer = undefined, .len = value.len };
        @memcpy(id.buffer[0..value.len], value);
        return id;
    }
    fn text(self: *const Id) []const u8 {
        return self.buffer[0..self.len];
    }
};

/// A command that hasn't ended yet, as far as was heard.
const Report = struct { conversation: Id, item: u64, group: u32, heard_ms: i64 };
const Started = struct { process: Process, group: u32 };
const Answer = struct { conversation: Id, at_ms: i64 };

/// Leaf lock but for that of `codex_conversations`.
var mutex: Mutex = .{};
const allocator = std.heap.page_allocator;
var server: ?Process = null;
/// Since when a supervised conversation may run commands there that can call.
var since_ms: ?i64 = null;
/// The same for any app-server of this daemon. What one left running goes on.
var ever_ms: ?i64 = null;
var reports: std.ArrayList(Report) = .empty;
var started: std.ArrayList(Started) = .empty;
var answers: std.ArrayList(Answer) = .empty;
var last_group: u32 = 0;

/// Verde's app-server runs. Its commands are its own children.
pub fn noteServer(process: Process) void {
    mutex.lock();
    defer mutex.unlock();
    server = process;
}

pub fn serverProcess() ?Process {
    mutex.lock();
    defer mutex.unlock();
    return server;
}

/// Call before a supervised chat can run a command.
pub fn noteSupervised() void {
    if (comptime !peer_process.supported) return;
    mutex.lock();
    defer mutex.unlock();
    noteSupervisedLocked();
}

fn noteSupervisedLocked() void {
    if (since_ms == null) since_ms = nowMs();
    if (ever_ms == null) ever_ms = since_ms;
}

/// The app-server is gone.
pub fn forgetAll() void {
    mutex.lock();
    defer mutex.unlock();
    server = null;
    since_ms = null;
    reports.clearRetainingCapacity();
    started.clearRetainingCapacity();
    answers.clearRetainingCapacity();
}

pub fn forgetAllForTest() void {
    forgetAll();
    mutex.lock();
    defer mutex.unlock();
    ever_ms = null;
}

/// Call right before a yes to a command of this conversation is sent.
pub fn noteAnswer(conversation: []const u8) void {
    if (comptime !peer_process.supported) return;
    const id = Id.of(conversation) orelse return;
    const level = (codex_conversations.Call{ .thread = conversation }).level();
    mutex.lock();
    defer mutex.unlock();
    if (level != .full_access) noteSupervisedLocked();
    if (since_ms == null) return;
    if (answers.items.len >= MAX_ANSWERS) _ = answers.orderedRemove(0);
    answers.append(allocator, .{ .conversation = id, .at_ms = nowMs() }) catch {};
}

/// Call with every message from Codex as soon as it is there.
pub fn hear(message: []const u8) void {
    if (comptime !peer_process.supported) return;
    if (std.mem.indexOf(u8, message, "commandExecution") == null or std.mem.indexOf(u8, message, "\"item/") == null) return;
    {
        mutex.lock();
        defer mutex.unlock();
        if (since_ms == null or server == null) return;
    }
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const Notice = struct {
        method: []const u8 = "",
        params: struct {
            threadId: []const u8 = "",
            startedAtMs: ?i64 = null,
            item: struct { type: []const u8 = "", id: []const u8 = "", source: ?[]const u8 = null } = .{},
        } = .{},
    };
    const notice = std.json.parseFromSliceLeaky(Notice, arena_state.allocator(), message, .{ .ignore_unknown_fields = true }) catch return;
    const params = notice.params;
    if (!std.mem.eql(u8, params.item.type, "commandExecution")) return;
    const conversation = Id.of(params.threadId) orelse return;
    var hash: std.hash.Wyhash = .init(0);
    hash.update(params.threadId);
    hash.update("\n");
    hash.update(params.item.id);
    const item = hash.final();
    if (std.mem.eql(u8, notice.method, "item/completed")) return noteEnd(item);
    if (!std.mem.eql(u8, notice.method, "item/started")) return;
    // Input for a command that runs already.
    if (std.mem.eql(u8, params.item.source orelse "", "unifiedExecInteraction")) return;
    const late_ms = @max(0, platform_runtime.unixTimestampMs() - (params.startedAtMs orelse return));
    if (late_ms > HEARD_WITHIN_MS) return;
    noteReport(conversation, item, late_ms, std.mem.eql(u8, params.item.source orelse "", "userShell")) catch {};
}

fn noteEnd(item: u64) void {
    mutex.lock();
    defer mutex.unlock();
    for (reports.items, 0..) |report, index| if (report.item == item) {
        _ = reports.swapRemove(index);
        return;
    };
}

fn noteReport(conversation: Id, item: u64, late_ms: i64, typed: bool) error{OutOfMemory}!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const children = try commandsAlloc(arena_state.allocator());
    mutex.lock();
    defer mutex.unlock();
    // Several connections hear the same report.
    for (reports.items) |report| if (report.item == item) return;
    forgetEndedLocked();
    last_group += 1;
    const group = last_group;
    const said_ms = nowMs() - late_ms;
    var any = false;
    for (children) |child| {
        const age_ms = said_ms - startMs(child);
        if (if (typed) age_ms < -late_ms - TICK_MS or age_ms > TYPED_BEFORE_MS else age_ms < REPORT_AFTER_MS or age_ms > REPORT_BEFORE_MS) continue;
        const known = for (started.items) |*one| {
            if (std.meta.eql(one.process, child)) break one;
        } else null;
        if (known) |one| {
            if (isCompleteLocked(one.group)) continue;
            joinLocked(one.group, group);
        } else try started.append(allocator, .{ .process = child, .group = group });
        any = true;
    }
    if (any) try reports.append(allocator, .{ .conversation = conversation, .item = item, .group = group, .heard_ms = nowMs() });
}

fn joinLocked(from: u32, to: u32) void {
    for (started.items) |*one| if (one.group == from) {
        one.group = to;
    };
    for (reports.items) |*report| if (report.group == from) {
        report.group = to;
    };
}

fn forgetEndedLocked() void {
    var index = started.items.len;
    while (index > 0) {
        index -= 1;
        if (!isRunning(started.items[index].process)) _ = started.swapRemove(index);
    }
    index = reports.items.len;
    while (index > 0) {
        index -= 1;
        for (started.items) |one| {
            if (one.group == reports.items[index].group) break;
        } else _ = reports.swapRemove(index);
    }
}

/// Whether there is an open report for each process of the group.
fn isCompleteLocked(group: u32) bool {
    var open: usize = 0;
    var running: usize = 0;
    for (reports.items) |report| if (report.group == group) {
        open += 1;
    };
    for (started.items) |one| if (one.group == group and isRunning(one.process)) {
        running += 1;
    };
    return open > 0 and open >= running;
}

/// For a process whose way up to its app-server is broken: whether a supervised
/// conversation may be behind it.
pub fn mayBeLeftBySupervised(process: Process) bool {
    mutex.lock();
    defer mutex.unlock();
    return startMs(process) + TICK_MS > ever_ms orelse return false;
}

/// Whether a supervised conversation may have started this child of the
/// app-server.
pub fn mayBeSupervised(process: Process) bool {
    mutex.lock();
    defer mutex.unlock();
    return startMs(process) + TICK_MS > since_ms orelse return false;
}

pub const Whose = union(enum) {
    /// No supervised conversation had run by then.
    any,
    /// The conversations that it may belong to.
    of: []const []const u8,
    unknown,
};

/// Whose command a child of the app-server is that names the conversations
/// `named`. Waits for the report when it has only just started. Strings live in
/// `arena` or are those of `named`.
pub fn whose(arena: std.mem.Allocator, process: Process, named: []const []const u8) error{OutOfMemory}!Whose {
    if (!mayBeSupervised(process)) return .any;
    const asked_ms = nowMs();
    while (true) {
        {
            mutex.lock();
            defer mutex.unlock();
            if (try reportedLocked(arena, process)) |ids| {
                try addAnsweredLocked(arena, process, ids);
                return choose(named, ids.items);
            }
        }
        const now = nowMs();
        const waited_ms = now - asked_ms;
        if (waited_ms > END_FOLLOWS_MS and (now - startMs(process) > REPORT_BEFORE_MS + END_FOLLOWS_MS or waited_ms > REPORT_BEFORE_MS + END_FOLLOWS_MS)) break;
        platform_runtime.sleepMillis(5);
    }
    mutex.lock();
    defer mutex.unlock();
    var ids: std.ArrayList([]const u8) = .empty;
    try addAnsweredLocked(arena, process, &ids);
    return if (ids.items.len == 0) .unknown else choose(named, ids.items);
}

fn addAnsweredLocked(arena: std.mem.Allocator, process: Process, ids: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    for (answers.items) |*answer| {
        const after_ms = startMs(process) - answer.at_ms;
        if (after_ms > -TICK_MS and after_ms <= ANSWER_BEFORE_MS) try ids.append(arena, try arena.dupe(u8, answer.conversation.text()));
    }
}

fn reportedLocked(arena: std.mem.Allocator, process: Process) error{OutOfMemory}!?*std.ArrayList([]const u8) {
    const group = for (started.items) |one| {
        if (std.meta.eql(one.process, process)) break one.group;
    } else return null;
    if (!isCompleteLocked(group)) return null;
    const ids = try arena.create(std.ArrayList([]const u8));
    ids.* = .empty;
    for (reports.items) |*report| if (report.group == group) {
        if (nowMs() - report.heard_ms < END_FOLLOWS_MS) return null;
        try ids.append(arena, try arena.dupe(u8, report.conversation.text()));
    };
    return ids;
}

/// What it names counts if that is one of `ids`, unless one of them has less.
fn choose(named: []const []const u8, ids: []const []const u8) Whose {
    var is_named = false;
    for (ids) |id| {
        switch ((codex_conversations.Call{ .thread = id }).level() orelse return .unknown) {
            .supervised => return .{ .of = ids },
            .full_access => {},
        }
        for (named) |name| if (std.mem.eql(u8, name, id)) {
            is_named = true;
        };
    }
    return .{ .of = if (is_named) named else ids };
}

/// The processes that the app-server has started itself.
fn commandsAlloc(arena: std.mem.Allocator) error{OutOfMemory}![]const Process {
    const parent = serverProcess() orelse return &.{};
    var found: std.ArrayList(Process) = .empty;
    for (try peer_process.everyAlloc(arena)) |pid| switch (peer_process.stat(pid)) {
        .stat => |stat| if (stat.parent == parent.pid) try found.append(arena, .{ .pid = pid, .started = stat.started }),
        .ended, .unknown => {},
    };
    return found.items;
}

fn isRunning(process: Process) bool {
    return switch (peer_process.stat(process.pid)) {
        .stat => |stat| stat.started == process.started,
        .ended => false,
        .unknown => true,
    };
}

const TICK_MS = std.time.ms_per_s / peer_process.TICKS;

/// Up to one tick before the real start.
fn startMs(process: Process) i64 {
    return @intCast(process.started * TICK_MS);
}

/// Counted like that.
fn nowMs() i64 {
    if (comptime !peer_process.supported) return 0;
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.BOOTTIME, &time) != 0) return 0;
    return @as(i64, @intCast(time.sec)) * std.time.ms_per_s + @divTrunc(@as(i64, @intCast(time.nsec)), std.time.ns_per_ms);
}

const testing = std.testing;

/// The test's own process is the app-server, and its children are the commands.
const Server = struct {
    children: [8]?std.process.Child = @splat(null),
    len: usize = 0,

    fn start(self: *Server) error{ OutOfMemory, InvalidId }!void {
        self.* = .{};
        forgetAllForTest();
        codex_conversations.forgetAll();
        noteServer(peer_process.identify(peer_process.ownId()).?);
        for ([_][]const u8{ "c-full", "c-other" }) |id| try codex_conversations.note(id, .full_access);
        try codex_conversations.note("c-low", .supervised);
    }

    fn stop(self: *Server) void {
        for (self.children[0..self.len]) |*slot| if (slot.*) |*child| child.kill(testing.io);
        codex_conversations.forgetAll();
        forgetAllForTest();
    }

    fn run(self: *Server) !Process {
        self.children[self.len] = try std.process.spawn(testing.io, .{ .argv = &.{ "/bin/sh", "-c", "exec sleep 60" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        self.len += 1;
        return peer_process.identify(@intCast(self.children[self.len - 1].?.id.?)).?;
    }

    fn end(self: *Server, process: Process) void {
        for (self.children[0..self.len]) |*slot| if (slot.*) |*child| if (child.id.? == @as(@TypeOf(child.id.?), @intCast(process.pid))) {
            child.kill(testing.io);
            slot.* = null;
        };
    }

    fn says(method: []const u8, conversation: []const u8, item: []const u8, source: []const u8, ago_ms: i64) void {
        var buffer: [512]u8 = undefined;
        hear(std.fmt.bufPrint(&buffer, "{{\"method\":\"item/{s}\",\"params\":{{\"threadId\":\"{s}\",\"turnId\":\"t\",\"startedAtMs\":{d},\"item\":{{\"type\":\"commandExecution\",\"id\":\"{s}\",\"source\":\"{s}\",\"command\":\"x\"}}}}}}", .{ method, conversation, platform_runtime.unixTimestampMs() - ago_ms, item, source }) catch unreachable);
    }
    fn reported(conversation: []const u8, item: []const u8) void {
        says("started", conversation, item, "unifiedExecStartup", 0);
    }
    fn ends(conversation: []const u8, item: []const u8) void {
        says("completed", conversation, item, "unifiedExecStartup", 0);
    }

    /// Null for nobody knows whose.
    fn expect(process: Process, named: []const u8, wanted: ?[]const []const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const found = try whose(arena_state.allocator(), process, &.{named});
        errdefer std.debug.print("{s}: {any}\n", .{ named, found });
        const ids = wanted orelse return testing.expectEqual(Whose.unknown, found);
        try testing.expect(found == .of and found.of.len == ids.len);
        for (ids) |id| for (found.of) |own| {
            if (std.mem.eql(u8, id, own)) break;
        } else return error.TestExpectedEqual;
    }
};

test "a command is the conversation's that reported it, whichever one it names" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    var s: Server = undefined;
    try s.start();
    defer s.stop();
    const before = try s.run();
    platform_runtime.sleepMillis(40);
    noteSupervised();
    try testing.expect(!mayBeSupervised(before) and !mayBeLeftBySupervised(before));
    try testing.expectEqual(Whose.any, try whose(testing.failing_allocator, before, &.{"c-full"}));

    platform_runtime.sleepMillis(500);
    const low = try s.run();
    platform_runtime.sleepMillis(170);
    Server.reported("c-low", "a");
    // Each connection hears it.
    Server.reported("c-low", "a");
    try testing.expect(mayBeSupervised(low));
    for ([_][]const u8{ "c-low", "c-full", "c-new" }) |named| try Server.expect(low, named, &.{"c-low"});

    platform_runtime.sleepMillis(500);
    const full = try s.run();
    platform_runtime.sleepMillis(170);
    Server.reported("c-full", "a");
    try Server.expect(full, "c-full", &.{"c-full"});
    try Server.expect(full, "c-other", &.{"c-full"});
    // What it had been started for stays, also when more is reported.
    try Server.expect(low, "c-full", &.{"c-low"});

    // One that the person types is reported at once.
    platform_runtime.sleepMillis(500);
    const typed = try s.run();
    platform_runtime.sleepMillis(5);
    Server.says("started", "c-full", "typed", "userShell", 0);
    try Server.expect(typed, "c-full", &.{"c-full"});

    // The next app-server's commands are others.
    forgetAll();
    try testing.expect(!mayBeSupervised(low) and mayBeLeftBySupervised(low) and !mayBeLeftBySupervised(before));
}

test "a command that nobody reported is nobody's, and leaves those beside it unknown" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    var s: Server = undefined;
    try s.start();
    defer s.stop();
    noteSupervised();
    platform_runtime.sleepMillis(20);
    const silent = try s.run();
    const full = try s.run();
    platform_runtime.sleepMillis(170);
    Server.reported("c-full", "a");
    for ([_]Process{ silent, full }) |process| try Server.expect(process, "c-full", null);
    // Input for a command and one that was only heard of late say nothing.
    Server.says("started", "c-full", "b", "unifiedExecInteraction", 0);
    Server.says("started", "c-full", "c", "unifiedExecStartup", 400);
    for ([_]Process{ silent, full }) |process| try Server.expect(process, "c-full", null);

    // A short one is reported at its end, and the report ends with it.
    platform_runtime.sleepMillis(500);
    const alone = try s.run();
    platform_runtime.sleepMillis(170);
    Server.reported("c-full", "short");
    Server.ends("c-full", "short");
    try Server.expect(alone, "c-full", null);

    // Nothing at all.
    platform_runtime.sleepMillis(500);
    try Server.expect(try s.run(), "c-full", null);
}

test "commands that start together belong to all that reported them" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    var s: Server = undefined;
    try s.start();
    defer s.stop();
    noteSupervised();
    platform_runtime.sleepMillis(20);
    // Two of full access keep what they name.
    const one = try s.run();
    const two = try s.run();
    platform_runtime.sleepMillis(170);
    Server.reported("c-full", "a");
    Server.reported("c-other", "a");
    try Server.expect(one, "c-full", &.{"c-full"});
    try Server.expect(two, "c-other", &.{"c-other"});
    try Server.expect(two, "c-new", &.{ "c-full", "c-other" });

    // Beside a supervised one neither can say which it is.
    platform_runtime.sleepMillis(500);
    const three = try s.run();
    const low = try s.run();
    platform_runtime.sleepMillis(170);
    Server.reported("c-full", "b");
    Server.reported("c-low", "b");
    for ([_]Process{ three, low }) |process| try Server.expect(process, "c-full", &.{ "c-full", "c-low" });
    // Once that is over, only one is left.
    s.end(low);
    Server.ends("c-low", "b");
    try Server.expect(three, "c-full", &.{"c-full"});
}

test "a command that waited for a yes belongs to the conversation that got it" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    var s: Server = undefined;
    try s.start();
    defer s.stop();
    noteAnswer("c-full");
    const before = try s.run();
    try testing.expect(!mayBeSupervised(before));
    platform_runtime.sleepMillis(40);
    // From here on it matters.
    noteAnswer("c-low");
    const low = try s.run();
    try Server.expect(low, "c-full", &.{"c-low"});
    // One beside it may be the one that waited.
    platform_runtime.sleepMillis(500);
    noteAnswer("c-low");
    const full = try s.run();
    platform_runtime.sleepMillis(170);
    Server.reported("c-full", "a");
    try Server.expect(full, "c-full", &.{ "c-full", "c-low" });
}
