//! What the agents that Verde starts may do, by a number each of them gets.
//!
//! The daemon gives every agent it starts, for a turn or beside the turns, a
//! random number in its environment (`ENV_NAME`), and keeps which level that
//! run has. Whatever the agent starts inherits the number, so a call from any
//! program below it says which run it belongs to, also once the turn has ended.
//!
//! It is no proof of which chat calls (daemon/chat_keys.zig is): it only stands
//! for a level. It never names a chat, never decides where the person is asked,
//! and approves nothing. How a call without proof is judged by it is in
//! `callPlace` in terminal/sessionizer.zig.
//!
//! Codex and OpenCode run the agents of all chats in one process, which gets no
//! number: their calls name the conversation instead.
//!
//! Next to it the daemon keeps which processes it started and for whom, so that
//! it can tell from a process itself which run it belongs to
//! (daemon/caller_check.zig). That does name the chat.
//!
//! Only hashes of the numbers are kept, in memory, so a restarted daemon knows
//! none.

const std = @import("std");
const Mutex = @import("fair_mutex.zig").Mutex;
const peer_process = @import("peer_process.zig");
const Chat = @import("../daemon/caller_token.zig").Caller;
const secret_pieces = @import("../daemon/secret_pieces.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
/// Stands for a number where the number itself isn't needed.
pub const Id = [Sha256.digest_length]u8;

pub const ENV_NAME = "VERDE_AGENT_RUN";
/// The header an agent's own `verde` entry copies `ENV_NAME` into.
pub const HEADER = "X-Verde-Agent-Run";
/// Says that the entry would have passed a number on. For agents that leave out
/// a header without a value, or send the placeholder when the variable isn't set.
pub const PASSES_HEADER = "X-Verde-Passes-Agent-Run";
pub const PREFIX = "vrn1_";
const SECRET_BYTES = 16;
pub const Number = [PREFIX.len + SECRET_BYTES * 2]u8;

/// Said instead of a number: the agent's entry passes one on, and there is none.
/// So a person started this agent.
pub const NONE = "none";
/// The same for a program that carries the mark of an agent Verde started
/// (agent_origin.zig), and no number.
pub const MARKED = "marked";

pub const Run = struct {
    supervised: bool,
    /// It works for a device limited to supervised work.
    limited: bool = false,
    ended: bool = false,
};

const MAX_RUNS = 4096;

const Entry = struct {
    id: Id,
    run: Run,
    /// Null when it isn't known. The strings are its own.
    chat: ?Chat = null,
    probes: secret_pieces.Probes(SECRET_BYTES * 2),
};

/// Leaf lock but for that of `secret_pieces`.
var mutex: Mutex = .{};
/// Oldest first.
var entries: std.ArrayList(Entry) = .empty;
const allocator = std.heap.page_allocator;

/// The number of the agent this thread runs. `process.spawn` puts it into that
/// agent's environment.
pub threadlocal var current: ?Number = null;

/// A number for an agent that is about to start. Null when there is none to be
/// had: what that agent calls then counts as from an unknown one. Pair with
/// `end`.
pub fn begin(run: Run) ?Number {
    return beginFor(null, run);
}

/// The same with the chat that the agent works for.
pub fn beginFor(chat: ?Chat, run: Run) ?Number {
    var secret: [SECRET_BYTES]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    std.Io.Threaded.global_single_threaded.io().randomSecure(&secret) catch return null;
    const number: Number = (PREFIX ++ std.fmt.bytesToHex(secret, .lower)).*;
    const own_chat: ?Chat = if (chat) |named| copy(allocator, named) catch return null else null;
    mutex.lock();
    defer mutex.unlock();
    entries.ensureUnusedCapacity(allocator, 1) catch {
        if (own_chat) |named| free(named);
        return null;
    };
    if (entries.items.len >= MAX_RUNS) {
        const index = for (entries.items, 0..) |entry, index| {
            if (entry.run.ended) break index;
        } else 0;
        const forgotten = entries.orderedRemove(index);
        secret_pieces.forget(&forgotten.probes);
        if (forgotten.chat) |named| free(named);
    }
    entries.appendAssumeCapacity(.{ .id = idOf(&number), .run = run, .chat = own_chat, .probes = secret_pieces.remember(SECRET_BYTES * 2, number[PREFIX.len..]) });
    return number;
}

/// The agent has ended. What it left running keeps its level.
pub fn end(number: ?Number) void {
    const text = number orelse return;
    mutex.lock();
    defer mutex.unlock();
    if (findLocked(idOf(&text))) |entry| entry.run.ended = true;
}

/// From now on this run works for a limited device.
pub fn limit(id: Id) void {
    mutex.lock();
    defer mutex.unlock();
    if (findLocked(id)) |entry| entry.run.limited = true;
}

/// Null for anything that isn't a number this daemon gave out and still knows.
pub fn known(text: []const u8) ?Run {
    if (!isNumber(text)) return null;
    mutex.lock();
    defer mutex.unlock();
    return if (findLocked(idOf(text))) |entry| entry.run else null;
}

/// A run with its chat, in `arena`. Null for one that isn't known (any more).
pub fn ofId(arena: std.mem.Allocator, id: Id) error{OutOfMemory}!?struct { run: Run, chat: ?Chat } {
    mutex.lock();
    defer mutex.unlock();
    const entry = findLocked(id) orelse return null;
    return .{ .run = entry.run, .chat = if (entry.chat) |chat| try copy(arena, chat) else null };
}

fn copy(into: std.mem.Allocator, chat: Chat) error{OutOfMemory}!Chat {
    const workspace_id = try into.dupe(u8, chat.workspace_id);
    errdefer into.free(workspace_id);
    return .{ .workspace_id = workspace_id, .thread_id = try into.dupe(u8, chat.thread_id) };
}

fn free(chat: Chat) void {
    allocator.free(chat.workspace_id);
    allocator.free(chat.thread_id);
}

/// Whose work a process does that this daemon started.
pub const Whose = union(enum) {
    /// An agent's. Null when its run has no number.
    run: ?Id,
    /// A server that runs the agents of all chats.
    all_chats,
    /// OpenCode's service, as Verde has started it, or what started that. It has
    /// the person's own conversations as well.
    opencode_service,
    /// A terminal or a command of the person's.
    person,
};

const Start = struct { process: peer_process.Process, whose: Whose };

/// Oldest first, under `mutex`.
var starts: std.ArrayList(Start) = .empty;

/// This daemon has just started `pid`, its own child. The last word counts. Best
/// effort: one that isn't noted is nobody's.
pub fn noteStart(pid: u32, whose: Whose) void {
    const process = peer_process.identify(pid) orelse return;
    mutex.lock();
    defer mutex.unlock();
    for (starts.items) |*start| if (std.meta.eql(start.process, process)) {
        start.whose = whose;
        return;
    };
    if (starts.items.len >= MAX_RUNS) {
        // What one of them left running still leads to it, so those that run
        // stay, and then the later ones.
        const index = for (starts.items, 0..) |start, index| {
            const now = peer_process.identify(start.process.pid);
            if (now == null or now.?.started != start.process.started) break index;
        } else 0;
        _ = starts.orderedRemove(index);
    }
    starts.append(allocator, .{ .process = process, .whose = whose }) catch {};
}

/// Null for a process that this daemon didn't start itself.
pub fn whoseIs(process: peer_process.Process) ?Whose {
    mutex.lock();
    defer mutex.unlock();
    for (starts.items) |start| if (std.meta.eql(start.process, process)) return start.whose;
    return null;
}

/// By the number alone, for a scope that is named after it and outlives it.
/// Null also when several processes had that number.
pub fn whoseWas(pid: u32) ?Whose {
    mutex.lock();
    defer mutex.unlock();
    var found: ?Whose = null;
    for (starts.items) |start| if (start.process.pid == pid) {
        if (found != null) return null;
        found = start.whose;
    };
    return found;
}

pub fn idOf(text: []const u8) Id {
    var id: Id = undefined;
    Sha256.hash(text, &id, .{});
    return id;
}

pub fn isNumber(text: []const u8) bool {
    if (text.len != @typeInfo(Number).array.len or !std.mem.startsWith(u8, text, PREFIX)) return false;
    for (text[PREFIX.len..]) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

fn findLocked(id: Id) ?*Entry {
    for (entries.items) |*entry| if (std.mem.eql(u8, &entry.id, &id)) return entry;
    return null;
}

/// As after a restart of the daemon.
pub fn forgetAllForTest() void {
    mutex.lock();
    defer mutex.unlock();
    for (entries.items) |entry| {
        secret_pieces.forget(&entry.probes);
        if (entry.chat) |chat| free(chat);
    }
    entries.clearRetainingCapacity();
    starts.clearRetainingCapacity();
}

const testing = std.testing;

test "a number stands for its run, also when that has ended" {
    forgetAllForTest();
    defer forgetAllForTest();
    const low = begin(.{ .supervised = true }).?;
    const full = begin(.{ .supervised = false }).?;
    try testing.expect(isNumber(&low) and !std.mem.eql(u8, &low, &full));
    try testing.expectEqual(Run{ .supervised = true }, known(&low).?);
    limit(idOf(&low));
    end(low);
    end(null);
    try testing.expectEqual(Run{ .supervised = true, .limited = true, .ended = true }, known(&low).?);
    try testing.expectEqual(Run{ .supervised = false }, known(&full).?);
    for ([_][]const u8{ "", NONE, MARKED, PREFIX, low[0 .. low.len - 1], PREFIX ++ "0123456789abcdef0123456789abcdef" }) |text|
        try testing.expect(known(text) == null);
    for (entries.items) |entry| try testing.expect(std.mem.indexOf(u8, &entry.id, low[PREFIX.len..]) == null);
    forgetAllForTest();
    try testing.expect(known(&full) == null);
}

test "without room the oldest that has ended goes first" {
    forgetAllForTest();
    defer forgetAllForTest();
    const first = begin(.{ .supervised = false }).?;
    const second = begin(.{ .supervised = true }).?;
    const third = begin(.{ .supervised = true }).?;
    end(second);
    end(third);
    for (3..MAX_RUNS + 1) |_| _ = begin(.{ .supervised = false }).?;
    try testing.expect(known(&second) == null and known(&third) != null and known(&first) != null);
    _ = begin(.{ .supervised = false }).?;
    try testing.expect(known(&third) == null and known(&first) != null);
    // Then the oldest.
    _ = begin(.{ .supervised = false }).?;
    try testing.expect(known(&first) == null);
    try testing.expectEqual(MAX_RUNS, entries.items.len);
}

test "a run keeps the chat it was begun for" {
    forgetAllForTest();
    defer forgetAllForTest();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var thread = "thread-1".*;
    const chat: Chat = .{ .workspace_id = "ws", .thread_id = &thread };
    const one = beginFor(chat, .{ .supervised = false }).?;
    const other = begin(.{ .supervised = true }).?;
    @memset(&thread, 'x');
    const found = (try ofId(arena, idOf(&one))).?;
    try testing.expect(!found.run.supervised and found.chat.?.eql(.{ .workspace_id = "ws", .thread_id = "thread-1" }));
    try testing.expect((try ofId(arena, idOf(&other))).?.chat == null);
    try testing.expect(try ofId(arena, idOf("unknown")) == null);
}

test "a process that was started here is known by number and start" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    forgetAllForTest();
    defer forgetAllForTest();
    const own = peer_process.identify(peer_process.ownId()).?;
    try testing.expect(whoseIs(own) == null and whoseWas(own.pid) == null);
    noteStart(own.pid, .all_chats);
    try testing.expectEqual(Whose.all_chats, whoseIs(own).?);
    try testing.expectEqual(Whose.all_chats, whoseWas(own.pid).?);
    // Somebody else has the number by now.
    const next: peer_process.Process = .{ .pid = own.pid, .started = own.started + 1 };
    try testing.expect(whoseIs(next) == null);
    try starts.append(allocator, .{ .process = next, .whose = .person });
    try testing.expect(whoseWas(own.pid) == null);
    // What is known better later replaces what was noted.
    noteStart(own.pid, .opencode_service);
    try testing.expectEqual(Whose.opencode_service, whoseIs(own).?);
    // There is no such process.
    noteStart(std.math.maxInt(i32), .person);
    try testing.expect(whoseWas(std.math.maxInt(i32)) == null);
}
