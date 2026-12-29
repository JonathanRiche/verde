//! The one process that is Verde's desktop app, for as long as this daemon runs.
//! daemon/caller_check.zig decides which one that is, when the app says hello
//! (state/app_hello.zig).
//!
//! The person's app gets a key with it, which only counts from that very
//! process. Only its fingerprint is kept here.

const std = @import("std");
const chat_keys = @import("chat_keys.zig");
const peer_process = @import("../platform/peer_process.zig");
const Mutex = @import("../platform/fair_mutex.zig").Mutex;

const Process = peer_process.Process;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// As text, so that a request can carry it.
pub const Key = [64]u8;

/// Who had the app started.
pub const Starter = union(enum) {
    person,
    /// Some agent, not shown to be a supervised one.
    agent,
    /// The agent of a supervised chat. Null when nothing says which.
    supervised: ?chat_keys.Chat,
};

const App = struct {
    process: Process,
    /// Null when somebody else than the person started it.
    fingerprint: ?[Sha256.digest_length]u8,
    /// Its strings are this file's.
    starter: Starter,
};

var mutex: Mutex = .{};
var known: ?App = null;

/// From now on it is this one. The key is null when it isn't the person's, and
/// that stays so for as long as it runs, as does the first starter that isn't.
pub fn register(process: Process, starter: Starter) error{ NoRandom, OutOfMemory }!?Key {
    mutex.lock();
    defer mutex.unlock();
    if (known) |app| if (std.meta.eql(app.process, process) and app.starter != .person) return null;
    const own = try copy(std.heap.page_allocator, starter);
    if (starter != .person) {
        become(.{ .process = process, .fingerprint = null, .starter = own });
        return null;
    }
    var random: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &random);
    std.Io.Threaded.global_single_threaded.io().randomSecure(&random) catch return error.NoRandom;
    const key = std.fmt.bytesToHex(random, .lower);
    become(.{ .process = process, .fingerprint = fingerprintOf(&key), .starter = own });
    return key;
}

fn copy(allocator: std.mem.Allocator, starter: Starter) error{OutOfMemory}!Starter {
    const chat = if (starter == .supervised) starter.supervised orelse return starter else return starter;
    const workspace_id = try allocator.dupe(u8, chat.workspace_id);
    errdefer allocator.free(workspace_id);
    return .{ .supervised = .{ .workspace_id = workspace_id, .thread_id = try allocator.dupe(u8, chat.thread_id) } };
}

/// With the lock held.
fn become(app: ?App) void {
    if (known) |before| if (before.starter == .supervised) if (before.starter.supervised) |chat| {
        std.heap.page_allocator.free(chat.workspace_id);
        std.heap.page_allocator.free(chat.thread_id);
    };
    known = app;
}

/// Who had this app started, in `arena`. Null when it isn't the known one.
pub fn starterOf(arena: std.mem.Allocator, process: Process) error{OutOfMemory}!?Starter {
    mutex.lock();
    defer mutex.unlock();
    const app = known orelse return null;
    return if (std.meta.eql(app.process, process)) try copy(arena, app.starter) else null;
}

pub fn is(process: Process) bool {
    mutex.lock();
    defer mutex.unlock();
    return if (known) |app| std.meta.eql(app.process, process) else false;
}

/// Whether this process is the person's app and shows the key that it got.
pub fn proves(process: Process, key: []const u8) bool {
    mutex.lock();
    defer mutex.unlock();
    const app = known orelse return false;
    if (!std.meta.eql(app.process, process)) return false;
    return std.crypto.timing_safe.eql([Sha256.digest_length]u8, app.fingerprint orelse return false, fingerprintOf(key));
}

/// Like a daemon that has just started.
pub fn forgetForTest() void {
    mutex.lock();
    defer mutex.unlock();
    become(null);
}

fn fingerprintOf(key: []const u8) [Sha256.digest_length]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(key, &digest, .{});
    return digest;
}

test "a key counts only from the process that got it, and only the last one" {
    forgetForTest();
    defer forgetForTest();
    const app: Process = .{ .pid = 5, .started = 50 };
    const first = (try register(app, .person)).?;
    const second = (try register(app, .person)).?;
    try std.testing.expect(!proves(app, &first) and proves(app, &second));
    for ([_][]const u8{ "", "0", second[0..63] }) |wrong| try std.testing.expect(!proves(app, wrong));
    // Another one, and one that has its number since.
    for ([_]Process{ .{ .pid = 6, .started = 50 }, .{ .pid = 5, .started = 51 } }) |other| try std.testing.expect(!is(other) and !proves(other, &second));
    const next: Process = .{ .pid = 6, .started = 60 };
    const third = (try register(next, .person)).?;
    try std.testing.expect(!is(app) and !proves(app, &second) and proves(next, &third) and !proves(next, &second));
}

test "an app that the person didn't start never gets a key" {
    forgetForTest();
    defer forgetForTest();
    const app: Process = .{ .pid = 5, .started = 50 };
    try std.testing.expect(try register(app, .agent) == null);
    // Also not once nothing shows any more who did.
    try std.testing.expect(try register(app, .person) == null);
    try std.testing.expect(is(app) and !proves(app, ""));
    try std.testing.expect(try register(.{ .pid = 5, .started = 51 }, .person) != null);
}

test "an app keeps the supervised chat that started it" {
    forgetForTest();
    defer forgetForTest();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const app: Process = .{ .pid = 5, .started = 50 };
    const starter: Starter = .{ .supervised = .{ .workspace_id = "w", .thread_id = "low" } };
    try std.testing.expect(try register(app, starter) == null);
    // Whatever shows as its starter later.
    for ([_]Starter{ .person, .agent, .{ .supervised = null } }) |later| {
        try std.testing.expect(try register(app, later) == null);
        try std.testing.expectEqualDeep(starter, (try starterOf(arena, app)).?);
    }
    const next: Process = .{ .pid = 5, .started = 51 };
    try std.testing.expect(try starterOf(arena, next) == null);
    _ = try register(next, .person);
    try std.testing.expectEqual(Starter.person, (try starterOf(arena, next)).?);
    try std.testing.expect(try starterOf(arena, app) == null);
}
