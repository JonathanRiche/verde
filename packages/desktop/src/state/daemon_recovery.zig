//! Brings the session daemon back when it dies while the desktop is open.

const std = @import("std");
const builtin = @import("builtin");
const platform_runtime = @import("platform_runtime");

const daemon_client = @import("../daemon/client.zig");
const state = @import("../state.zig");

const ChangeCursorLoopState = state.ChangeCursorLoopState;
const Storage = state.Storage;

const log = std.log.scoped(.native_shell);

/// Failed calls in a row before the loop checks whether the daemon is gone.
/// One is normal while a restart hands the endpoint to the next daemon.
const DAEMON_RECOVERY_FAILURES: u32 = 2;
/// Spacing between starts, doubled while they fail (a broken daemon binary).
const DAEMON_RECOVERY_RETRY_MIN_MS: i64 = 5_000;
const DAEMON_RECOVERY_RETRY_MAX_MS: i64 = 60_000;

/// Restarts a daemon that died while the desktop was open. The loop is the
/// only caller that always notices: storage and chats ensure a daemon only
/// when the user does something, so an idle desktop would wait forever.
pub const DaemonRecovery = struct {
    failures: u32 = 0,
    next_attempt_ms: i64 = 0,
    retry_ms: i64 = DAEMON_RECOVERY_RETRY_MIN_MS,

    pub fn noteAnswered(self: *DaemonRecovery) void {
        self.failures = 0;
    }

    /// Returns whether a daemon was started, so the caller retries at once.
    pub fn noteFailure(self: *DaemonRecovery, storage: *const Storage, loop: *ChangeCursorLoopState, now_ms: i64) bool {
        self.failures +|= 1;
        if (self.failures < DAEMON_RECOVERY_FAILURES or now_ms < self.next_attempt_ms) return false;
        if (loop.shutdown.load(.acquire)) return false;
        const started = loop.start_daemon_if_gone(storage) catch |err| {
            log.warn("session daemon is gone and could not be started: {s}; retrying in {d}ms", .{ @errorName(err), self.retry_ms });
            self.next_attempt_ms = now_ms + self.retry_ms;
            self.retry_ms = @min(self.retry_ms * 2, DAEMON_RECOVERY_RETRY_MAX_MS);
            return false;
        };
        if (!started) return false;
        log.info("session daemon was gone; started a new one", .{});
        self.failures = 0;
        self.retry_ms = DAEMON_RECOVERY_RETRY_MIN_MS;
        self.next_attempt_ms = now_ms + self.retry_ms;
        return true;
    }
};

pub fn startDaemonIfGone(storage: *const Storage) anyerror!bool {
    // Unit tests never start a real daemon.
    if (builtin.is_test) return false;
    var threaded = std.Io.Threaded.init_single_threaded;
    const exe_path = try std.process.executablePathAlloc(threaded.io(), storage.allocator);
    defer storage.allocator.free(exe_path);
    return daemon_client.startDaemonIfGone(storage.allocator, storage.pref_path, exe_path);
}

const Fixture = struct {
    var starts: std.atomic.Value(u32) = .init(0);
    var fail: std.atomic.Value(bool) = .init(false);

    fn start(_: *const Storage) anyerror!bool {
        _ = starts.fetchAdd(1, .acq_rel);
        if (fail.load(.acquire)) return error.SessionDaemonUnavailable;
        return true;
    }
};

test "an idle desktop starts a daemon within seconds of losing it" {
    if (std.c.getenv(daemon_client.SESSIONIZER_SOCKET_ENV_NAME) != null) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var storage = try Storage.initWithPrefPath(allocator, root);
    defer storage.deinit();
    Fixture.starts.store(0, .release);
    Fixture.fail.store(false, .release);

    // No endpoint under `root`, and nothing but the loop ever asks for one.
    var loop: ChangeCursorLoopState = .{ .start_daemon_if_gone = Fixture.start };
    const worker = try std.Thread.spawn(.{}, state.changeCursorLoopMain, .{ &storage, &loop });
    const deadline = daemon_client.nowMs() + 5_000;
    while (Fixture.starts.load(.acquire) == 0 and daemon_client.nowMs() < deadline) platform_runtime.sleepMillis(10);
    loop.shutdown.store(true, .release);
    worker.join();
    try std.testing.expect(Fixture.starts.load(.acquire) != 0);
}

test "daemon recovery ignores one failed call and spaces out failing starts" {
    var loop: ChangeCursorLoopState = .{ .start_daemon_if_gone = Fixture.start };
    const storage: *const Storage = undefined;
    Fixture.starts.store(0, .release);
    Fixture.fail.store(true, .release);
    var recovery: DaemonRecovery = .{};
    try std.testing.expect(!recovery.noteFailure(storage, &loop, 0));
    recovery.noteAnswered();
    try std.testing.expect(!recovery.noteFailure(storage, &loop, 0));
    try std.testing.expectEqual(@as(u32, 0), Fixture.starts.load(.acquire));

    // Starts at 0, 5 s, 15 s and 35 s; every other failure waits.
    var now: i64 = 0;
    while (now <= 40_000) : (now += 1_000) try std.testing.expect(!recovery.noteFailure(storage, &loop, now));
    try std.testing.expectEqual(@as(u32, 4), Fixture.starts.load(.acquire));

    Fixture.fail.store(false, .release);
    try std.testing.expect(recovery.noteFailure(storage, &loop, 100_000));
    // Closing the window never starts a daemon.
    loop.shutdown.store(true, .release);
    try std.testing.expect(!recovery.noteFailure(storage, &loop, 200_000));
    try std.testing.expect(!recovery.noteFailure(storage, &loop, 200_000));
    try std.testing.expectEqual(@as(u32, 5), Fixture.starts.load(.acquire));
}
