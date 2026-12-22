//! Gives a daemon started by a CLI, MCP or GUI process its own systemd scope.
//!
//! systemd ends a unit by killing everything in its cgroup, and `setsid` does
//! not leave a cgroup. Without this, a daemon started on demand died with
//! whatever unit its caller ran in: a oneshot timer job, or an app that
//! `systemd-oomd` killed. The move is best effort; a daemon that cannot be
//! moved still runs where its caller does.

const std = @import("std");
const builtin = @import("builtin");

const log = std.log.scoped(.daemon_scope);

/// Bounds the D-Bus call. It normally takes a few milliseconds.
const CALL_TIMEOUT_MS: i64 = 1_000;
const MOVE_WAIT_MS: u64 = 500;
const MOVE_POLL_MS: u64 = 2;

/// Moves `pid`, a child of this process that has not started its work yet,
/// into a new scope of the user's systemd manager. Returns whether it moved.
pub fn moveToOwnScope(allocator: std.mem.Allocator, pid: std.posix.pid_t) bool {
    if (comptime builtin.os.tag != .linux) return false;
    return move(allocator, pid) catch |err| {
        log.warn("session daemon stays in its launcher's systemd unit: {s}", .{@errorName(err)});
        return false;
    };
}

fn move(allocator: std.mem.Allocator, pid: std.posix.pid_t) !bool {
    var threaded: std.Io.Threaded = .init(allocator, .{ .environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } } });
    defer threaded.deinit();
    const io = threaded.io();

    var before_buffer: [4096]u8 = undefined;
    const before = try readCgroup(io, pid, &before_buffer);
    if (!launcherOwnsLifetime(before)) return false;
    var bus_buffer: [64]u8 = undefined;
    const bus = userBus(io, &bus_buffer) orelse return false;
    var address_buffer: [96]u8 = undefined;
    const address = try std.fmt.bufPrint(&address_buffer, "--address=unix:path={s}", .{bus});
    var pid_buffer: [16]u8 = undefined;
    const pid_text = try std.fmt.bufPrint(&pid_buffer, "{d}", .{pid});
    var unit_buffer: [48]u8 = undefined;
    const unit = try std.fmt.bufPrint(&unit_buffer, "verde-daemon-{d}.scope", .{pid});

    const result = try std.process.run(allocator, io, .{
        .argv = &.{
            "busctl",                   address,                     "--timeout=1",                      "call",
            "org.freedesktop.systemd1", "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager", "StartTransientUnit",
            "ssa(sv)a(sa(sv))",         unit,                        "fail",                             "3",
            "Description",              "s",                         "Verde session daemon",             "CollectMode",
            "s",                        "inactive-or-failed",        "PIDs",                             "au",
            "1",                        pid_text,                    "0",
        },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(CALL_TIMEOUT_MS), .clock = .awake } },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.ScopeRefused;

    // The call only queues the job; the daemon must not start before it ran.
    var waited: u64 = 0;
    while (waited < MOVE_WAIT_MS) : (waited += MOVE_POLL_MS) {
        var now_buffer: [4096]u8 = undefined;
        if (!std.mem.eql(u8, before, try readCgroup(io, pid, &now_buffer))) return true;
        std.Io.sleep(io, .fromMilliseconds(MOVE_POLL_MS), .awake) catch {};
    }
    return error.ScopeNotEntered;
}

/// Whether a daemon started by this process would be moved.
pub fn available(allocator: std.mem.Allocator) bool {
    if (comptime builtin.os.tag != .linux) return false;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    var cgroup_buffer: [4096]u8 = undefined;
    const cgroup = readCgroup(threaded.io(), std.c.getpid(), &cgroup_buffer) catch return false;
    var bus_buffer: [64]u8 = undefined;
    return launcherOwnsLifetime(cgroup) and userBus(threaded.io(), &bus_buffer) != null;
}

/// The user manager's bus, or null without one (container, other init). Named
/// by uid, not XDG_RUNTIME_DIR: system units and cron jobs lack that.
fn userBus(io: std.Io, buffer: []u8) ?[]const u8 {
    const path = std.fmt.bufPrint(buffer, "/run/user/{d}/bus", .{std.c.getuid()}) catch return null;
    std.Io.Dir.cwd().access(io, path, .{}) catch return null;
    return path;
}

fn readCgroup(io: std.Io, pid: std.posix.pid_t, buffer: []u8) ![]const u8 {
    var path_buffer: [40]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/proc/{d}/cgroup", .{pid});
    return std.Io.Dir.cwd().readFile(io, path, buffer);
}

/// Whether the process sits in a unit that takes it down when it ends. A
/// login session's scope does not (logind's default leaves its processes
/// running), while the user manager stops at the last logout, so moving out
/// of a session would shorten the daemon's life on a server used over SSH.
fn launcherOwnsLifetime(cgroup: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, cgroup, '\n');
    while (lines.next()) |line| {
        const path = if (std.mem.startsWith(u8, line, "0::"))
            line["0::".len..]
        else if (std.mem.indexOf(u8, line, ":name=systemd:")) |at|
            line[at + ":name=systemd:".len ..]
        else
            continue;
        const unit = std.fs.path.basenamePosix(path);
        if (std.mem.startsWith(u8, unit, "session-") and std.mem.endsWith(u8, unit, ".scope")) return false;
        if (std.mem.indexOf(u8, path, ".service") != null or std.mem.indexOf(u8, path, ".scope") != null) return true;
    }
    return false;
}

test "a daemon leaves units that would end it, and stays in a login session" {
    // The oneshot keepalive job and the terminal app of the 2026-12-21 outage.
    try std.testing.expect(launcherOwnsLifetime("0::/user.slice/user-1000.slice/user@1000.service/app.slice/verde-watch-keepalive.service\n"));
    try std.testing.expect(launcherOwnsLifetime("0::/user.slice/user-1000.slice/user@1000.service/app.slice/app-grok\\x2dbot-10789.scope\n"));
    try std.testing.expect(launcherOwnsLifetime("0::/system.slice/nightly.service\n"));
    try std.testing.expect(launcherOwnsLifetime("4:memory:/x\n1:name=systemd:/system.slice/cron.service\n"));
    try std.testing.expect(!launcherOwnsLifetime("0::/user.slice/user-1000.slice/session-4.scope\n"));
    try std.testing.expect(!launcherOwnsLifetime("0::/\n"));
    try std.testing.expect(!launcherOwnsLifetime(""));
}
