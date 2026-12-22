//! Gives the session daemon, each chat agent and terminal it starts, and each
//! `verde lease run` command its own systemd scope.
//!
//! systemd ends a unit by killing everything in its cgroup, and `setsid` does
//! not leave a cgroup. Without this, a daemon started on demand died with
//! whatever unit its caller ran in: a oneshot timer job, or an app that
//! `systemd-oomd` killed. `systemd-oomd` also picks whole units, so a build
//! or agent that eats the memory must not share one with the daemon.
//! The move is best effort; a process that cannot be moved runs where its
//! caller does.

const std = @import("std");
const builtin = @import("builtin");

/// Bounds the D-Bus call. It normally takes a few milliseconds.
const CALL_TIMEOUT_MS: i64 = 1_000;
const MOVE_WAIT_MS: u64 = 500;
const MOVE_POLL_MS: u64 = 2;

/// Hidden commands of `verde` and `verde-daemon`, handled by `runCommand`.
/// `__scoped-exec <kind> <command> [args...]` moves itself, then becomes the
/// command: same PID and process group, and nothing it forks is left behind.
const EXEC_COMMAND = "__scoped-exec";
/// `__scope-parent <kind> <pid>` moves the process that started it.
const MOVE_PARENT_COMMAND = "__scope-parent";
/// Still this version's file after an update replaced it on disk.
const SELF_EXE = "/proc/self/exe";

pub const Kind = enum {
    daemon,
    build,
    agent,
    terminal,

    fn description(kind: Kind) []const u8 {
        return switch (kind) {
            .daemon => "Verde session daemon",
            .build => "Verde lease run command",
            .agent => "Verde chat agent",
            .terminal => "Verde terminal session",
        };
    }

    /// How the scope follows the user unit its launcher is in. A build ends
    /// with it, as it did inside it: the wrapper holding its lease is gone by
    /// then. Agents and terminals end when that unit is stopped, but what they
    /// leave running still outlives a daemon that exits.
    fn launcherDependency(kind: Kind) ?[]const u8 {
        return switch (kind) {
            .daemon => null,
            .build => "BindsTo",
            .agent, .terminal => "PartOf",
        };
    }
};

var children_enabled = false;

/// Turns on `childArgv` and `moveForkedChild`. Only for an executable that
/// calls `runCommand`; a test binary would run its tests again instead.
pub fn enableForChildren(allocator: std.mem.Allocator) void {
    if (comptime builtin.os.tag != .linux) return;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    var cgroup_buffer: [4096]u8 = undefined;
    const cgroup = readCgroup(threaded.io(), std.c.getpid(), &cgroup_buffer) catch return;
    // Outside the user manager, stopping the daemon's unit could no longer
    // reach what it started.
    children_enabled = userUnit(cgroup) != null and available(allocator);
}

/// The argv that starts `argv` in a scope of its own, or null to start it
/// plainly. The caller frees the slice, not its strings.
pub fn childArgv(allocator: std.mem.Allocator, kind: Kind, argv: []const []const u8) ?[]const []const u8 {
    if (!children_enabled) return null;
    return execArgv(allocator, kind, argv) catch null;
}

pub fn execArgv(allocator: std.mem.Allocator, kind: Kind, argv: []const []const u8) ![]const []const u8 {
    const scoped = try allocator.alloc([]const u8, argv.len + 3);
    scoped[0..3].* = .{ SELF_EXE, EXEC_COMMAND, @tagName(kind) };
    @memcpy(scoped[3..], argv);
    return scoped;
}

/// Moves the calling process, forked from the daemon and about to exec. Only
/// async-signal-safe calls: other threads' locks are held forever here.
pub fn moveForkedChild(comptime kind: Kind) void {
    if (comptime builtin.os.tag != .linux) return;
    if (!children_enabled) return;
    var pid_buffer: [16]u8 = undefined;
    const pid_text = std.fmt.bufPrintSentinel(&pid_buffer, "{d}", .{std.c.getpid()}, 0) catch return;
    const helper = std.c.fork();
    if (helper < 0) return;
    if (helper == 0) {
        const argv: [4:null]?[*:0]const u8 = .{ SELF_EXE, MOVE_PARENT_COMMAND, @tagName(kind), pid_text.ptr };
        _ = std.c.execve(SELF_EXE, &argv, std.c.environ);
        std.c._exit(127);
    }
    var status: c_int = 0;
    while (std.c.waitpid(helper, &status, 0) < 0 and std.c.errno(-1) == .INTR) {}
}

/// Runs one of the hidden commands and returns its exit code, or null when
/// `args` (without the executable) is something else.
pub fn runCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) ?u8 {
    if (comptime builtin.os.tag == .windows) return null;
    if (args.len < 2) return null;
    const exec = std.mem.eql(u8, args[0], EXEC_COMMAND);
    if (!exec and !std.mem.eql(u8, args[0], MOVE_PARENT_COMMAND)) return null;
    const kind = std.meta.stringToEnum(Kind, args[1]) orelse return 2;
    if (args.len < 3) return 2;
    const pid = if (exec) std.c.getpid() else std.c.getppid();
    // The parent may be gone already, and its number with it.
    if (!exec and pid != std.fmt.parseInt(std.posix.pid_t, args[2], 10) catch return 2) return 1;
    // A failed move is not reported: this is the command's own output.
    _ = moveToOwnScope(allocator, pid, kind) catch {};
    if (!exec) return 0;
    const err = std.process.replace(io, .{ .argv = args[2..] });
    var buffer: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, "verde: could not start `{s}`: {s}\n", .{ args[2], @errorName(err) }) catch "verde: could not start the command\n";
    std.Io.File.stderr().writeStreamingAll(io, message) catch {};
    return 127;
}

/// Moves `pid`, which has not started its work yet, into a new scope of the
/// user's systemd manager. Returns whether it moved; false means there is
/// nothing to leave or no user manager.
pub fn moveToOwnScope(allocator: std.mem.Allocator, pid: std.posix.pid_t, kind: Kind) !bool {
    if (comptime builtin.os.tag != .linux) return false;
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
    const unit = try std.fmt.bufPrint(&unit_buffer, "verde-{s}-{d}.scope", .{ @tagName(kind), pid });

    // systemd before 253 has no OOMPolicy for scopes and refuses the call.
    if (!try startScope(allocator, io, address, unit, pid_text, kind, before, .full) and
        !try startScope(allocator, io, address, unit, pid_text, kind, before, .basic)) return error.ScopeRefused;

    // The call only queues the job; the work must not start before it ran.
    var waited: u64 = 0;
    while (waited < MOVE_WAIT_MS) : (waited += MOVE_POLL_MS) {
        var now_buffer: [4096]u8 = undefined;
        if (!std.mem.eql(u8, before, try readCgroup(io, pid, &now_buffer))) return true;
        std.Io.sleep(io, .fromMilliseconds(MOVE_POLL_MS), .awake) catch {};
    }
    return error.ScopeNotEntered;
}

/// Asks the user manager for the scope. Returns false when it refuses.
fn startScope(
    allocator: std.mem.Allocator,
    io: std.Io,
    address: []const u8,
    unit: []const u8,
    pid_text: []const u8,
    kind: Kind,
    launcher_cgroup: []const u8,
    properties: enum { full, basic },
) !bool {
    var argv_buffer: [40][]const u8 = undefined;
    var argv: std.ArrayList([]const u8) = .initBuffer(&argv_buffer);
    argv.appendSliceAssumeCapacity(&.{
        "busctl",                   address,                     "--timeout=1",                      "call",
        "org.freedesktop.systemd1", "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager", "StartTransientUnit",
        "ssa(sv)a(sa(sv))",         unit,                        "fail",
    });
    const dependency = if (properties == .full) kind.launcherDependency() else null;
    const launcher = if (dependency != null) userUnit(launcher_cgroup) else null;
    argv.appendAssumeCapacity(if (properties == .basic) "3" else if (launcher == null) "4" else "5");
    argv.appendSliceAssumeCapacity(&.{
        "Description", "s",  kind.description(),
        "CollectMode", "s",  "inactive-or-failed",
        "PIDs",        "au", "1",
        pid_text,
    });
    // When the kernel kills one process for memory, systemd's default is to
    // stop the whole unit: one oversized agent would end the daemon.
    if (properties == .full) argv.appendSliceAssumeCapacity(&.{ "OOMPolicy", "s", "continue" });
    if (launcher) |name| argv.appendSliceAssumeCapacity(&.{ dependency.?, "as", "1", name });
    argv.appendAssumeCapacity("0");

    const result = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(CALL_TIMEOUT_MS), .clock = .awake } },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term == .exited and result.term.exited == 0;
}

/// Whether a process started by this one would be moved.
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

/// The unit of the user's own systemd manager that holds the process.
fn userUnit(cgroup: []const u8) ?[]const u8 {
    const manager = "/user@";
    const start = std.mem.indexOf(u8, cgroup, manager) orelse return null;
    var parts = std.mem.tokenizeAny(u8, cgroup[start + manager.len ..], "/\n");
    _ = parts.next();
    while (parts.next()) |part| {
        if (std.mem.endsWith(u8, part, ".service") or std.mem.endsWith(u8, part, ".scope")) return part;
    }
    return null;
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

test "a build is bound to the user unit it was started from" {
    try std.testing.expectEqualStrings("verde-daemon-7.scope", userUnit("0::/user.slice/user-1000.slice/user@1000.service/app.slice/verde-daemon-7.scope\n").?);
    try std.testing.expectEqualStrings("a.service", userUnit("0::/user.slice/user-1000.slice/user@1000.service/app.slice/a.service/payload\n").?);
    try std.testing.expect(userUnit("0::/system.slice/cron.service\n") == null);
    try std.testing.expect(userUnit("0::/user.slice/user-1000.slice/user@1000.service/app.slice\n") == null);
}

test "a moved process leaves the caller's unit" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    if (!available(std.testing.allocator)) return error.SkipZigTest;
    const io = std.testing.io;
    inline for (.{ Kind.build, Kind.agent, Kind.terminal }) |kind| {
        var child = try std.process.spawn(io, .{ .argv = &.{ "sleep", "30" } });
        defer child.kill(io);
        try std.testing.expect(try moveToOwnScope(std.testing.allocator, child.id.?, kind));
        var buffer: [4096]u8 = undefined;
        const cgroup = try readCgroup(io, child.id.?, &buffer);
        try std.testing.expect(std.mem.indexOf(u8, cgroup, "/verde-" ++ @tagName(kind) ++ "-") != null);
    }
}

test "children are wrapped only once enabled" {
    const allocator = std.testing.allocator;
    try std.testing.expect(childArgv(allocator, .agent, &.{"true"}) == null);
    const argv = try execArgv(allocator, .agent, &.{ "codex", "app-server" });
    defer allocator.free(argv);
    try std.testing.expectEqual(5, argv.len);
    try std.testing.expectEqualStrings("agent", argv[2]);
    try std.testing.expectEqualStrings("codex", argv[3]);
    if (comptime builtin.os.tag != .windows) {
        try std.testing.expect(runCommand(allocator, std.testing.io, &.{ "status", "--json" }) == null);
        try std.testing.expectEqual(2, runCommand(allocator, std.testing.io, &.{ EXEC_COMMAND, "nonsense", "true" }).?);
    }
}
