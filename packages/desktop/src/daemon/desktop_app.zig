//! The one process that is Verde's desktop app, for as long as this daemon runs.
//! daemon/caller_check.zig decides which one that is, when the app says hello
//! (state/app_hello.zig).
//!
//! The person's app gets a key with it, which only counts from that very
//! process. Only its fingerprint is kept here.

const std = @import("std");
const peer_process = @import("../platform/peer_process.zig");
const Mutex = @import("../platform/fair_mutex.zig").Mutex;

const Process = peer_process.Process;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// As text, so that a request can carry it.
pub const Key = [64]u8;

const App = struct {
    process: Process,
    /// Null when somebody else than the person started it.
    fingerprint: ?[Sha256.digest_length]u8,
};

var mutex: Mutex = .{};
var known: ?App = null;

/// From now on it is this one. The key is null when it isn't the person's, and
/// that stays so for as long as it runs.
pub fn register(process: Process, by_person: bool) error{NoRandom}!?Key {
    mutex.lock();
    defer mutex.unlock();
    const before: ?App = if (known) |app| if (std.meta.eql(app.process, process)) app else null else null;
    if (!by_person or (before != null and before.?.fingerprint == null)) {
        known = .{ .process = process, .fingerprint = null };
        return null;
    }
    var random: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &random);
    std.Io.Threaded.global_single_threaded.io().randomSecure(&random) catch return error.NoRandom;
    const key = std.fmt.bytesToHex(random, .lower);
    known = .{ .process = process, .fingerprint = fingerprintOf(&key) };
    return key;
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
    known = null;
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
    const first = (try register(app, true)).?;
    const second = (try register(app, true)).?;
    try std.testing.expect(!proves(app, &first) and proves(app, &second));
    for ([_][]const u8{ "", "0", second[0..63] }) |wrong| try std.testing.expect(!proves(app, wrong));
    // Another one, and one that has its number since.
    for ([_]Process{ .{ .pid = 6, .started = 50 }, .{ .pid = 5, .started = 51 } }) |other| try std.testing.expect(!is(other) and !proves(other, &second));
    const next: Process = .{ .pid = 6, .started = 60 };
    const third = (try register(next, true)).?;
    try std.testing.expect(!is(app) and !proves(app, &second) and proves(next, &third) and !proves(next, &second));
}

test "an app that the person didn't start never gets a key" {
    forgetForTest();
    defer forgetForTest();
    const app: Process = .{ .pid = 5, .started = 50 };
    try std.testing.expect(try register(app, false) == null);
    // Also not once nothing shows any more who did.
    try std.testing.expect(try register(app, true) == null);
    try std.testing.expect(is(app) and !proves(app, ""));
    try std.testing.expect(try register(.{ .pid = 5, .started = 51 }, true) != null);
}
