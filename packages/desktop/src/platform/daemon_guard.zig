//! Ends a server the daemon started, such as Codex's app-server, once that
//! daemon is gone, however it ended.
//!
//! The daemon starts a guard, and the guard starts the server and stays its
//! parent. So the guard needs no search to know which process to end: the
//! system keeps a child's number until its parent has collected it. The guard
//! watches the daemon's process. Linux's parent-death signal would not do: it
//! already comes when the thread that started the child ends.
//!
//! While the daemon runs nothing changes: it still ends the whole process
//! group, guard included, and sees the guard exit when the server does.

const std = @import("std");
const builtin = @import("builtin");

/// Hidden command of `verde-daemon`: `__end-with-daemon <daemon pid> <command>
/// [args...]`. An update may replace the daemon's file while it runs, so an
/// older daemon can call a newer guard: keep the arguments.
pub const COMMAND = "__end-with-daemon";

/// Asked to stop, Codex ends at once when idle and otherwise finishes its
/// turns first, which land in the chat's history. A turn that waits for an
/// approval never finishes, because nobody can give it any more; from here it
/// looks like any other. So a server gets this long, then it is ended.
const FINISH_MS: u64 = 2 * 60 * 60 * 1000;
/// How long others get to ask first: systemd stops what a service started
/// when that ends. Codex takes a second request as an order to drop its turns.
const ASK_AFTER_MS: u64 = 1_000;
/// Tests set it, in milliseconds, to not wait that long.
pub const FINISH_ENV = "VERDE_IT_GUARD_FINISH_MS";

const supported = builtin.os.tag == .linux or builtin.os.tag == .macos;
/// The program that runs `COMMAND`; null leaves the daemon's children alone.
var program: ?[:0]const u8 = null;

/// Turns on `childArgv`, for the rest of the process. Only for a program that
/// calls `runCommand` first; a test binary would run its tests again instead.
pub fn enableForChildren() void {
    if (comptime !supported) return;
    if (program != null) return;
    // On Linux still this version's file after an update replaced it.
    program = if (builtin.os.tag == .linux) "/proc/self/exe" else @import("platform_runtime").executablePathAlloc(std.heap.page_allocator) catch null;
}

/// The argv that starts `argv` under a guard, or null to start it plainly.
/// `argv[0]` must be a path. The caller frees the slice and `pid_buffer` stays
/// in use as long.
pub fn childArgv(allocator: std.mem.Allocator, argv: []const []const u8, pid_buffer: *[16]u8) ?[]const []const u8 {
    if (comptime !supported) return null;
    const guard = program orelse return null;
    // An app that was moved or removed can still start Codex.
    if (std.c.access(guard.ptr, std.c.X_OK) != 0) return null;
    const guarded = allocator.alloc([]const u8, argv.len + 3) catch return null;
    guarded[0..3].* = .{ guard, COMMAND, std.fmt.bufPrint(pid_buffer, "{d}", .{std.c.getpid()}) catch unreachable };
    @memcpy(guarded[3..], argv);
    return guarded;
}

/// Runs the hidden command and returns its exit code, or null when `args`
/// (without the executable) is something else.
pub fn runCommand(allocator: std.mem.Allocator, args: []const []const u8) ?u8 {
    if (comptime !supported) return null;
    if (args.len == 0 or !std.mem.eql(u8, args[0], COMMAND)) return null;
    if (args.len < 3) return 2;
    const daemon = std.fmt.parseInt(std.c.pid_t, args[1], 10) catch return 2;
    const argv = allocator.allocSentinel(?[*:0]const u8, args.len - 2, null) catch return 1;
    for (args[2..], argv) |arg, *slot| slot.* = (allocator.dupeSentinel(u8, arg, 0) catch return 1).ptr;

    // What a stopped unit or a closed terminal sends reaches the server too.
    // The guard outlasts it: nobody else would end what stays behind.
    const deaf = [_]std.posix.SIG{ .TERM, .INT, .HUP, .QUIT, .PIPE };
    var before: [deaf.len]std.posix.Sigaction = undefined;
    for (deaf, &before) |signal, *was| std.posix.sigaction(signal, &.{
        .handler = .{ .handler = if (signal == .TERM) noteAsked else std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    }, was);

    // Nobody would end a server that is started now.
    if (std.c.getppid() != daemon) return 1;
    const server = std.c.fork();
    if (server < 0) return 1;
    if (server == 0) {
        for (deaf, before) |signal, was| std.posix.sigaction(signal, &was, null);
        _ = std.c.execve(argv[0].?, argv.ptr, std.c.environ);
        const message = "verde: could not start the server\n";
        _ = std.c.write(std.posix.STDERR_FILENO, message, message.len);
        std.c._exit(127);
    }

    var guard: Guard = .{ .daemon = daemon, .server = server };
    const watcher = std.Thread.spawn(.{}, Guard.watch, .{&guard}) catch {
        // Unwatched it could outlive the daemon.
        std.posix.kill(server, .KILL) catch {};
        return 1;
    };
    watcher.detach();
    const status = guard.collect();
    // The daemon ends what is left of the group; without it the guard does.
    if (std.c.getppid() != daemon) guard.endGroup();
    return if (std.posix.W.IFEXITED(status)) std.posix.W.EXITSTATUS(status) else 1;
}

/// The command that a guard runs whose daemon is gone, or null. `args` is a
/// process's whole command line and `parent` its parent now. A guard is always
/// started by its daemon, so another parent is proof. That the daemon's number is
/// free would be none, because it may be another process's by now.
pub fn leftCommand(args: []const []const u8, parent: u32) ?[]const []const u8 {
    if (args.len < 4 or !std.mem.eql(u8, args[1], COMMAND)) return null;
    const daemon = std.fmt.parseInt(u32, args[2], 10) catch return null;
    return if (daemon == parent) null else args[3..];
}

/// Whether the whole group or unit was asked to stop, and so the server too.
var asked: std.atomic.Value(bool) = .init(false);

fn noteAsked(_: std.posix.SIG) callconv(.c) void {
    asked.store(true, .release);
}

const Guard = struct {
    daemon: std.c.pid_t,
    server: std.c.pid_t,
    mutex: std.c.pthread_mutex_t = .{},
    /// From here on `server` may be another process's number.
    collected: bool = false,

    /// Waits for the server to end.
    fn collect(self: *Guard) u32 {
        waitUncollected(self.server);
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        self.collected = true;
        var status: c_int = 0;
        while (std.c.waitpid(self.server, &status, 0) < 0 and std.c.errno(-1) == .INTR) {}
        return @bitCast(status);
    }

    fn watch(self: *Guard) void {
        waitForEnd(self.daemon);
        sleepMs(ASK_AFTER_MS);
        if (!asked.load(.acquire)) self.signalServer(.TERM);
        sleepMs(finishMs());
        self.endGroup();
        self.signalServer(.KILL);
    }

    fn signalServer(self: *Guard, signal: std.posix.SIG) void {
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        if (!self.collected) std.posix.kill(self.server, signal) catch {};
    }

    /// The server's helpers are in the guard's own process group, and so is
    /// the guard: this ends it as well.
    fn endGroup(_: *Guard) void {
        if (getpgrp() == std.c.getpid()) _ = std.c.kill(0, .KILL);
    }
};

extern "c" fn getpgrp() std.c.pid_t;

/// Returns once `daemon`, the parent of this process, is gone.
fn waitForEnd(daemon: std.c.pid_t) void {
    // Its number could only be reused after this process got a new parent.
    while (std.c.getppid() == daemon) {
        const exited = switch (builtin.os.tag) {
            .linux => waitForExitLinux(daemon),
            .macos => waitForExitMac(daemon),
            else => false,
        };
        // Without a way to be told, or before the new parent is there.
        sleepMs(if (exited) 10 else 1_000);
    }
}

fn waitForExitLinux(pid: std.c.pid_t) bool {
    const opened = std.os.linux.pidfd_open(pid, 0);
    if (std.os.linux.errno(opened) != .SUCCESS) return false;
    const fd: std.c.fd_t = @intCast(opened);
    defer _ = std.c.close(fd);
    // It may have ended, and its number been reused, before it was opened.
    if (std.c.getppid() != pid) return true;
    var watched = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
    return std.c.poll(&watched, 1, -1) == 1;
}

fn waitForExitMac(pid: std.c.pid_t) bool {
    const queue = std.c.kqueue();
    if (queue < 0) return false;
    defer _ = std.c.close(queue);
    const exit: std.c.Kevent = .{
        .ident = @intCast(pid),
        .filter = std.c.EVFILT.PROC,
        .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
        .fflags = std.c.NOTE.EXIT,
        .data = 0,
        .udata = 0,
    };
    var none: [1]std.c.Kevent = undefined;
    if (std.c.kevent(queue, &.{exit}, 1, &none, 0, null) < 0) return false;
    if (std.c.getppid() != pid) return true;
    return std.c.kevent(queue, &.{exit}, 0, &none, 1, null) == 1;
}

/// Leaves it uncollected, so its number stays its own.
fn waitUncollected(pid: std.c.pid_t) void {
    _ = @import("process.zig").waitForExitedUnreaped(pid, false) catch {};
}

fn finishMs() u64 {
    const text = std.c.getenv(FINISH_ENV) orelse return FINISH_MS;
    return std.fmt.parseInt(u64, std.mem.span(text), 10) catch FINISH_MS;
}

fn sleepMs(milliseconds: u64) void {
    @import("platform_runtime").sleepMillis(milliseconds);
}

extern "c" fn setpgid(pid: std.c.pid_t, group: std.c.pid_t) c_int;

test "a guard is left behind once it has another parent than its daemon" {
    const args = [_][]const u8{ "/Applications/Verde.app/Contents/MacOS/verde-daemon", COMMAND, "700", "/usr/local/bin/codex", "app-server", "--listen", "ws://127.0.0.1:0" };
    const command = leftCommand(&args, 1).?;
    try std.testing.expectEqual(@as(usize, 4), command.len);
    try std.testing.expectEqualStrings("/usr/local/bin/codex", command[0]);
    // This daemon's own one, and that of another that runs.
    try std.testing.expect(leftCommand(&args, 700) == null);
    // What a person started is no guard, whatever it is about.
    try std.testing.expect(leftCommand(args[3..], 1) == null);
    // Nor is the background service that Codex runs for itself.
    try std.testing.expect(leftCommand(&.{ "codex", "app-server", "daemon", "pid-update-loop" }, 1) == null);
    try std.testing.expect(leftCommand(&.{ "codex", "app-server", "--listen", "unix://", "--analytics-default-enabled", "--managed-daemon" }, 7211) == null);
    try std.testing.expect(leftCommand(&.{ "sh", "-c", COMMAND, "700", "codex" }, 1) == null);
    try std.testing.expect(leftCommand(args[0..3], 1) == null);
    try std.testing.expect(leftCommand(&.{ "verde-daemon", COMMAND, "x", "codex" }, 1) == null);
}

test "a server is asked to stop once its daemon is killed" {
    if (comptime !supported) return error.SkipZigTest;
    var output: [2]std.c.fd_t = undefined;
    try std.testing.expect(std.c.pipe(&output) == 0);
    defer _ = std.c.close(output[0]);
    const daemon = std.c.fork();
    if (daemon == 0) {
        var number: [16]u8 = undefined;
        const pid = std.fmt.bufPrint(&number, "{d}", .{std.c.getpid()}) catch unreachable;
        if (std.c.fork() == 0) {
            _ = setpgid(0, 0);
            _ = std.c.dup2(output[1], std.posix.STDOUT_FILENO);
            _ = std.c.close(output[1]);
            const server = "trap 'echo asked; exit 0' TERM; echo up; for i in $(seq 200); do sleep 0.05; done; echo left";
            std.c._exit(runCommand(std.heap.page_allocator, &.{ COMMAND, pid, "/bin/sh", "-c", server }) orelse 1);
        }
        _ = std.c.close(output[1]);
        sleepMs(20_000);
        std.c._exit(0);
    }
    _ = std.c.close(output[1]);
    try std.testing.expect(daemon > 0);

    // The output ends when neither the server nor the guard has it open.
    var said: [64]u8 = undefined;
    var len: usize = 0;
    while (len < said.len) {
        const got = std.c.read(output[0], said[len..].ptr, said.len - len);
        if (got <= 0) break;
        if (len == 0) std.posix.kill(daemon, .KILL) catch {};
        len += @intCast(got);
    }
    var status: c_int = 0;
    _ = std.c.waitpid(daemon, &status, 0);
    try std.testing.expectEqualStrings("up\nasked\n", said[0..len]);
}
