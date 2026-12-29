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
//! Only hashes are kept, in memory, so a restarted daemon knows none.

const std = @import("std");
const Mutex = @import("fair_mutex.zig").Mutex;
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
    var secret: [SECRET_BYTES]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    std.Io.Threaded.global_single_threaded.io().randomSecure(&secret) catch return null;
    const number: Number = (PREFIX ++ std.fmt.bytesToHex(secret, .lower)).*;
    mutex.lock();
    defer mutex.unlock();
    entries.ensureUnusedCapacity(allocator, 1) catch return null;
    if (entries.items.len >= MAX_RUNS) {
        const index = for (entries.items, 0..) |entry, index| {
            if (entry.run.ended) break index;
        } else 0;
        const forgotten = entries.orderedRemove(index);
        secret_pieces.forget(&forgotten.probes);
    }
    entries.appendAssumeCapacity(.{ .id = idOf(&number), .run = run, .probes = secret_pieces.remember(SECRET_BYTES * 2, number[PREFIX.len..]) });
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
    for (entries.items) |entry| secret_pieces.forget(&entry.probes);
    entries.clearRetainingCapacity();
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
