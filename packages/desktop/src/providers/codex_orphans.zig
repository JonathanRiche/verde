//! Reaps `codex app-server` processes left behind by a Verde process that
//! died or exited without stopping them. An orphaned server keeps the Codex
//! thread-writer lock of every thread it had loaded, so the next daemon's
//! `thread/resume` fails with "thread-store conflict: ... already has an
//! active writer". Its private loopback port is never reused and its socket
//! password died with its owner, so nothing can ever reconnect to it: an
//! orphan is pure garbage that blocks recovery. Everything here therefore goes
//! by /proc and signals, never by the socket, and works the same for servers
//! from before the password existed.
//!
//! platform/daemon_guard.zig ends a server soon after its daemon. This is for
//! one that is still finishing a turn and for those of an older Verde.
//!
//! Only a server that names the Verde that started it is ended, and only when
//! that Verde has verifiably ended. All else is left alone, such as a server
//! that a person started, one without the marker, and one in a container.
//!
//! On macOS none is ended, see codex_orphans_macos.zig. On Windows none is
//! found.

const std = @import("std");
const builtin = @import("builtin");
// The daemon never initializes runtime_log, so reaps go through std.log.
const log = std.log.scoped(.codex_orphans);

/// Environment marker naming the Verde process that spawned an app-server,
/// as `<pid>:<starttime>` so a recycled pid never looks like the owner.
pub const OWNER_ENV = "VERDE_CODEX_APP_SERVER_OWNER";

const OWNER_CAPACITY = 48;
const TERM_GRACE_MS: u64 = 3_000;
const KILL_GRACE_MS: u64 = 1_000;
const POLL_MS: u64 = 50;
const MAX_PROC_FILE_BYTES = 256 * 1024;

pub const Identity = struct {
    pid: u32,
    start_time: u64,
};

/// The marker value for this process; null where /proc is unavailable.
pub fn ownerMarker(buffer: *[OWNER_CAPACITY]u8) ?[]const u8 {
    if (builtin.os.tag != .linux) return null;
    const pid: u32 = @intCast(std.c.getpid());
    const start = processStartTime(pid) orelse return null;
    return std.fmt.bufPrint(buffer, "{d}:{d}", .{ pid, start }) catch null;
}

pub fn parseOwner(value: []const u8) ?Identity {
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return null;
    return .{
        .pid = std.fmt.parseInt(u32, value[0..colon], 10) catch return null,
        .start_time = std.fmt.parseInt(u64, value[colon + 1 ..], 10) catch return null,
    };
}

/// What a candidate process looks like, read from /proc.
pub const Candidate = struct {
    /// argv without argv[0].
    args: []const []const u8,
    owner: ?Identity,
    /// Whether its process numbers and times mean the same as this process's.
    /// Not in a container: its Verde has another number out here.
    comparable: bool,
};

pub const Verdict = enum { keep, reap };

/// Pure decision so it can be tested without real processes.
/// `owner_alive` reports whether an owner still runs with the same start time.
pub fn classify(candidate: Candidate, self_identity: ?Identity, owner_alive: *const fn (Identity) bool) Verdict {
    if (!isVerdeAppServerArgs(candidate.args)) return .keep;
    const owner = candidate.owner orelse return .keep;
    if (!candidate.comparable) return .keep;
    if (self_identity) |me| {
        if (owner.pid == me.pid and owner.start_time == me.start_time) return .keep;
    }
    return if (owner_alive(owner)) .keep else .reap;
}

pub fn isVerdeAppServerArgs(args: []const []const u8) bool {
    if (args.len < 3) return false;
    if (!std.mem.eql(u8, args[0], "app-server") or !std.mem.eql(u8, args[1], "--listen")) return false;
    return std.mem.startsWith(u8, args[2], "ws://127.0.0.1:");
}

pub const ReapResult = struct {
    reaped: usize = 0,
    /// Orphans left running because they still hold a Codex thread-writer
    /// lock, i.e. they are finishing a turn nobody is watching. Their work
    /// lands in the thread history, so Verde waits rather than killing it.
    busy: usize = 0,
    /// Those left running although they hold no lock or that can't be told:
    /// where none was to be ended, and always on macOS.
    spared: usize = 0,
};

/// Tests look at this process only, never at those of whoever runs them.
pub var only_for_test: ?u32 = null;

/// Terminates every idle orphaned Verde-owned app-server and waits for it to
/// exit. Orphans still mid-turn are counted as busy and left alone.
pub fn reapOrphans(allocator: std.mem.Allocator) ReapResult {
    return lookAtOrphans(allocator, true, null) catch .{};
}

/// The same, or with `ends` false without ending any. Adds to `held` the
/// conversations that the busy ones have open.
pub fn lookAtOrphans(allocator: std.mem.Allocator, ends: bool, held: ?*std.ArrayList([]const u8)) error{OutOfMemory}!ReapResult {
    if (builtin.os.tag == .macos) return @import("codex_orphans_macos.zig").look(allocator, held);
    if (builtin.os.tag != .linux) return .{};
    const self_pid: u32 = @intCast(std.c.getpid());
    const self_identity: ?Identity = if (processStartTime(self_pid)) |start| .{ .pid = self_pid, .start_time = start } else null;

    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var proc_dir = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return .{};
    defer proc_dir.close(io);

    var result: ReapResult = .{};
    var victims: std.ArrayList(Identity) = .empty;
    defer victims.deinit(allocator);
    var iterator = proc_dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        const pid = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        if (pid == self_pid or (builtin.is_test and pid != only_for_test)) continue;
        // Read first: what the checks below find belongs to this one.
        const start = processStartTime(pid) orelse continue;
        if (!candidateIsOrphan(allocator, pid, self_identity)) continue;
        if (try holdsThreadWriterLock(allocator, pid, held)) {
            log.debug("keeping busy orphaned codex app-server pid={d} until its turn finishes", .{pid});
            result.busy += 1;
            continue;
        }
        if (ends) try victims.append(allocator, .{ .pid = pid, .start_time = start }) else result.spared += 1;
    }
    for (victims.items) |victim| terminateAndWait(victim);
    result.reaped = victims.items.len;
    return result;
}

/// True while `pid` holds a lock on a Codex `thread-writer-locks/<id>.lock`
/// file. Codex 0.180.0 holds one for every thread it has loaded, sub-agents
/// included, until it ends; asked to stop, it ends once its last turn is over.
/// 0.146.0 has no such locks, so an orphan of that age never counts as busy.
fn holdsThreadWriterLock(allocator: std.mem.Allocator, pid: u32, held: ?*std.ArrayList([]const u8)) error{OutOfMemory}!bool {
    var path_buf: [64]u8 = undefined;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const fd_path = std.fmt.bufPrint(&path_buf, "/proc/{d}/fd", .{pid}) catch return false;
    var fd_dir = std.Io.Dir.openDirAbsolute(io, fd_path, .{ .iterate = true }) catch return false;
    defer fd_dir.close(io);
    var holds = false;
    var iterator = fd_dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var link_path_buf: [96]u8 = undefined;
        const link_path = std.fmt.bufPrintSentinel(&link_path_buf, "/proc/{d}/fd/{s}", .{ pid, entry.name }, 0) catch continue;
        const len = std.c.readlink(link_path.ptr, &link_buf, link_buf.len);
        if (len <= 0) continue;
        const thread = lockedThread(link_buf[0..@intCast(len)]) orelse continue;
        var info_path_buf: [96]u8 = undefined;
        const info_path = std.fmt.bufPrint(&info_path_buf, "/proc/{d}/fdinfo/{s}", .{ pid, entry.name }) catch continue;
        const info = readProcFileAlloc(allocator, info_path) orelse continue;
        defer allocator.free(info);
        if (!fdinfoHasLock(info)) continue;
        holds = true;
        const names = held orelse break;
        try names.append(allocator, try allocator.dupe(u8, thread));
    }
    return holds;
}

/// The thread whose writer lock file this is, if it is one.
pub fn lockedThread(path: []const u8) ?[]const u8 {
    const dir = "/thread-writer-locks/";
    const index = std.mem.lastIndexOf(u8, path, dir) orelse return null;
    const name = path[index + dir.len ..];
    if (!std.mem.endsWith(u8, name, ".lock") or name[0] == '.') return null;
    return name[0 .. name.len - ".lock".len];
}

pub fn fdinfoHasLock(info: []const u8) bool {
    var lines = std.mem.splitScalar(u8, info, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "lock:")) return true;
    }
    return false;
}

fn candidateIsOrphan(allocator: std.mem.Allocator, pid: u32, self_identity: ?Identity) bool {
    var path_buf: [64]u8 = undefined;
    const cmdline = readProcFileAlloc(allocator, std.fmt.bufPrint(&path_buf, "/proc/{d}/cmdline", .{pid}) catch return false) orelse return false;
    defer allocator.free(cmdline);
    // Cheap prefilter before reading the environment.
    var args_storage: [8][]const u8 = undefined;
    _ = parseCandidate(cmdline, "", false, &args_storage) orelse return false;

    const environ = readProcFileAlloc(allocator, std.fmt.bufPrint(&path_buf, "/proc/{d}/environ", .{pid}) catch return false) orelse return false;
    defer allocator.free(environ);
    const candidate = parseCandidate(cmdline, environ, sharesNumbers(pid), &args_storage) orelse return false;
    const verdict = classify(candidate, self_identity, ownerAlive);
    if (verdict == .reap) log.debug("orphaned codex app-server found pid={d}", .{pid});
    return verdict == .reap;
}

/// Builds a candidate from raw NUL-separated `/proc/<pid>/cmdline` and
/// `environ` bytes; null when it is not an `app-server` invocation at all.
pub fn parseCandidate(cmdline: []const u8, environ: []const u8, comparable: bool, args_storage: *[8][]const u8) ?Candidate {
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, cmdline, "\x00"), 0);
    _ = parts.next() orelse return null; // argv[0]
    while (parts.next()) |part| {
        if (count == args_storage.len) return null;
        args_storage[count] = part;
        count += 1;
    }
    if (count < 3 or !std.mem.eql(u8, args_storage[0], "app-server")) return null;
    var owner: ?Identity = null;
    var vars = std.mem.splitScalar(u8, environ, 0);
    while (vars.next()) |entry| {
        if (std.mem.startsWith(u8, entry, OWNER_ENV ++ "=")) owner = parseOwner(entry[OWNER_ENV.len + 1 ..]);
    }
    return .{ .args = args_storage[0..count], .owner = owner, .comparable = comparable };
}

fn ownerAlive(owner: Identity) bool {
    const start = processStartTime(owner.pid) orelse return false;
    return start == owner.start_time;
}

/// Whether `pid` counts processes and time as this process does. False when
/// that can't be told.
fn sharesNumbers(pid: u32) bool {
    for ([_][]const u8{ "pid", "time" }) |kind| {
        var own_buffer: [64]u8 = undefined;
        var its_buffer: [64]u8 = undefined;
        // A system without this kind has the same one for all.
        const own = namespaceOf(null, kind, &own_buffer) orelse if (std.mem.eql(u8, kind, "time")) continue else return false;
        const its = namespaceOf(pid, kind, &its_buffer) orelse return false;
        if (!std.mem.eql(u8, own, its)) return false;
    }
    return true;
}

fn namespaceOf(pid: ?u32, kind: []const u8, buffer: *[64]u8) ?[]const u8 {
    var path_buffer: [64]u8 = undefined;
    const path = (if (pid) |number|
        std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/ns/{s}", .{ number, kind }, 0)
    else
        std.fmt.bufPrintSentinel(&path_buffer, "/proc/self/ns/{s}", .{kind}, 0)) catch return null;
    const len = std.c.readlink(path.ptr, buffer, buffer.len);
    return if (len > 0) buffer[0..@intCast(len)] else null;
}

fn terminateAndWait(victim: Identity) void {
    // Its number may be another process's by now.
    if (!ownerAlive(victim)) return;
    const native: std.posix.pid_t = @intCast(victim.pid);
    log.info("reaping orphaned codex app-server pid={d}", .{victim.pid});
    // Verde spawns the server as its own process-group leader; signal the
    // group so `codex-code-mode-host` and friends go with it.
    std.posix.kill(-native, .TERM) catch std.posix.kill(native, .TERM) catch return;
    if (waitGone(victim, TERM_GRACE_MS)) return;
    if (!ownerAlive(victim)) return;
    std.posix.kill(-native, .KILL) catch std.posix.kill(native, .KILL) catch return;
    _ = waitGone(victim, KILL_GRACE_MS);
}

/// The orphan's parent is init or a subreaper, which reaps it; treat a
/// zombie as gone because its file locks are already released.
fn waitGone(process: Identity, budget_ms: u64) bool {
    var waited: u64 = 0;
    while (waited <= budget_ms) : (waited += POLL_MS) {
        const stat = readStat(process.pid) orelse return true;
        if (stat.start_time != process.start_time or stat.state == 'Z' or stat.state == 'X') return true;
        var threaded = std.Io.Threaded.init_single_threaded;
        std.Io.sleep(threaded.io(), .fromMilliseconds(POLL_MS), .awake) catch {};
    }
    return false;
}

pub const StatFields = struct { state: u8, parent: u32, start_time: u64 };

pub fn readStat(pid: u32) ?StatFields {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch return null;
    var buffer: [1024]u8 = undefined;
    const contents = readProcFile(path, &buffer) orelse return null;
    return parseStat(contents);
}

/// Parses /proc/<pid>/stat. The command name may contain spaces and
/// parentheses, so fields are counted after its last ')'.
pub fn parseStat(contents: []const u8) ?StatFields {
    const close = std.mem.lastIndexOfScalar(u8, contents, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, contents[close + 1 ..], ' ');
    // Field 3 (state) is the first token; the parent is field 4, starttime 22.
    var index: usize = 3;
    var result: StatFields = .{ .state = 0, .parent = 0, .start_time = 0 };
    while (fields.next()) |field| : (index += 1) {
        switch (index) {
            3 => result.state = if (field.len > 0) field[0] else 0,
            4 => result.parent = std.fmt.parseInt(u32, field, 10) catch return null,
            22 => {
                result.start_time = std.fmt.parseInt(u64, field, 10) catch return null;
                return result;
            },
            else => {},
        }
    }
    return null;
}

fn processStartTime(pid: u32) ?u64 {
    return (readStat(pid) orelse return null).start_time;
}

fn readProcFile(path: []const u8, buffer: []u8) ?[]const u8 {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    const len = file.readStreaming(io, &.{buffer}) catch return null;
    return buffer[0..len];
}

/// procfs reports size 0, so size-driven whole-file reads return nothing;
/// read in a loop until EOF instead.
fn readProcFileAlloc(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (out.items.len < MAX_PROC_FILE_BYTES) {
        const len = file.readStreaming(io, &.{&chunk}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => {
                out.deinit(allocator);
                return null;
            },
        };
        if (len == 0) break;
        out.appendSlice(allocator, chunk[0..len]) catch {
            out.deinit(allocator);
            return null;
        };
    }
    return out.toOwnedSlice(allocator) catch {
        out.deinit(allocator);
        return null;
    };
}

fn testAlwaysAlive(_: Identity) bool {
    return true;
}
fn testNeverAlive(_: Identity) bool {
    return false;
}

test "orphaned app-servers are reaped only when their Verde owner is gone" {
    const me: Identity = .{ .pid = 100, .start_time = 5 };
    const other: Identity = .{ .pid = 7, .start_time = 1 };
    // As older versions started it, and with a password on a port Codex picks.
    const plain = [_][]const u8{ "app-server", "--listen", "ws://127.0.0.1:47403" };
    const locked = [_][]const u8{ "app-server", "--listen", "ws://127.0.0.1:0", "--ws-auth", "capability-token", "--ws-token-sha256", "6162" };
    for ([_][]const []const u8{ &plain, &locked }) |args| {
        // Our own server is never touched.
        try std.testing.expectEqual(Verdict.keep, classify(.{ .args = args, .owner = me, .comparable = true }, me, testNeverAlive));
        // A server whose owner still runs belongs to another live Verde.
        try std.testing.expectEqual(Verdict.keep, classify(.{ .args = args, .owner = other, .comparable = true }, me, testAlwaysAlive));
        // Owner dead (or its pid recycled with another start time): reap.
        try std.testing.expectEqual(Verdict.reap, classify(.{ .args = args, .owner = other, .comparable = true }, me, testNeverAlive));
        // In a container the owner's number says nothing out here.
        try std.testing.expectEqual(Verdict.keep, classify(.{ .args = args, .owner = other, .comparable = false }, me, testNeverAlive));
        // Without the marker nothing says that Verde started it.
        try std.testing.expectEqual(Verdict.keep, classify(.{ .args = args, .owner = null, .comparable = true }, me, testNeverAlive));
    }

    // Never touch the user's own Codex, also when a marked Codex started it.
    for ([_][]const []const u8{
        &.{ "app-server", "daemon", "pid-update-loop" },
        &.{ "app-server", "--listen", "unix://", "--managed-daemon" },
        &.{ "app-server", "--listen", "unix://", "--analytics-default-enabled", "--managed-daemon" },
        &.{"resume"},
        &.{ "exec", "--json", "hi" },
    }) |args| for ([_]?Identity{ null, other }) |owner| {
        try std.testing.expectEqual(Verdict.keep, classify(.{ .args = args, .owner = owner, .comparable = true }, me, testNeverAlive));
    };
}

test "a process in a container is told apart from those around it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    try std.testing.expect(sharesNumbers(@intCast(std.c.getpid())));
    var told: [2]std.c.fd_t = undefined;
    try std.testing.expect(std.c.pipe(&told) == 0);
    defer _ = std.c.close(told[0]);
    const outer = std.c.fork();
    if (outer == 0) {
        var inner: std.c.pid_t = 0;
        // The next child is the first process of a container.
        if (linux.errno(linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWPID)) == .SUCCESS) {
            inner = std.c.fork();
            if (inner == 0) {
                _ = std.c.close(told[1]);
                @import("platform_runtime").sleepMillis(20_000);
                std.c._exit(0);
            }
        }
        _ = std.c.write(told[1], std.mem.asBytes(&inner), @sizeOf(std.c.pid_t));
        _ = std.c.close(told[1]);
        if (inner > 0) _ = std.c.waitpid(inner, null, 0);
        std.c._exit(0);
    }
    _ = std.c.close(told[1]);
    try std.testing.expect(outer > 0);
    var inner: std.c.pid_t = 0;
    const got = std.c.read(told[0], std.mem.asBytes(&inner), @sizeOf(std.c.pid_t));
    defer {
        if (inner > 0) std.posix.kill(inner, .KILL) catch {};
        _ = std.c.waitpid(outer, null, 0);
    }
    try std.testing.expect(got == @sizeOf(std.c.pid_t));
    // This system lets no one make one.
    if (inner <= 0) return error.SkipZigTest;
    try std.testing.expect(processStartTime(@intCast(inner)) != null);
    try std.testing.expect(!sharesNumbers(@intCast(inner)));
}

test "proc stat parsing tolerates spaces and parentheses in the command name" {
    const stat = "1844372 (codex (app) srv) S 1200 1844372 1844034 0 -1 4194560 1 2 3 4 5 6 7 8 20 0 30 0 987654 0 0";
    const parsed = parseStat(stat).?;
    try std.testing.expectEqual(@as(u8, 'S'), parsed.state);
    try std.testing.expectEqual(@as(u32, 1200), parsed.parent);
    try std.testing.expectEqual(@as(u64, 987654), parsed.start_time);
    try std.testing.expectEqual(@as(?Identity, .{ .pid = 12, .start_time = 34 }), parseOwner("12:34"));
    try std.testing.expect(parseOwner("garbage") == null);
}

test "proc files with a zero reported size are read in full" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const cmdline = readProcFileAlloc(allocator, "/proc/self/cmdline").?;
    defer allocator.free(cmdline);
    try std.testing.expect(cmdline.len > 0);
    const environ = readProcFileAlloc(allocator, "/proc/self/environ").?;
    defer allocator.free(environ);
    try std.testing.expect(environ.len > 0 or std.c.environ[0] == null);
}

test "proc bytes parse into an app-server candidate with its owner marker" {
    var storage: [8][]const u8 = undefined;
    const cmdline = "/home/u/.local/bin/codex\x00app-server\x00--listen\x00ws://127.0.0.1:47403\x00";
    const environ = "PATH=/usr/bin\x00" ++ OWNER_ENV ++ "=6:71191760\x00HOME=/home/u\x00";
    const marked = parseCandidate(cmdline, environ, true, &storage).?;
    try std.testing.expectEqual(@as(usize, 3), marked.args.len);
    try std.testing.expectEqualStrings("ws://127.0.0.1:47403", marked.args[2]);
    try std.testing.expectEqual(@as(?Identity, .{ .pid = 6, .start_time = 71191760 }), marked.owner);
    const unmarked = parseCandidate(cmdline, "PATH=/usr/bin\x00", true, &storage).?;
    try std.testing.expect(unmarked.owner == null);
    // The whole command line of a server with a socket password still fits.
    const locked = "/usr/bin/codex\x00app-server\x00--listen\x00ws://127.0.0.1:0\x00--ws-auth\x00capability-token\x00--ws-token-sha256\x006162\x00";
    const locked_candidate = parseCandidate(locked, environ, true, &storage).?;
    try std.testing.expectEqual(@as(usize, 7), locked_candidate.args.len);
    try std.testing.expectEqual(@as(?Identity, .{ .pid = 6, .start_time = 71191760 }), locked_candidate.owner);
    try std.testing.expect(parseCandidate("/usr/bin/codex\x00resume\x00", "", true, &storage) == null);
    try std.testing.expect(parseCandidate("", "", true, &storage) == null);
}

test "only an active lock on a thread writer file marks an orphan busy" {
    try std.testing.expectEqualStrings("01a2677f-4ba7", lockedThread("/home/u/.codex/thread-writer-locks/01a2677f-4ba7.lock").?);
    try std.testing.expect(lockedThread("/home/u/.codex/thread-writer-locks/.coordination.lock") == null);
    try std.testing.expect(lockedThread("/home/u/.codex/state_5.sqlite") == null);
    try std.testing.expect(lockedThread("/home/u/.codex/thread-writer-locks/notes.txt") == null);
    try std.testing.expect(fdinfoHasLock("pos:\t0\nflags:\t02100002\nmnt_id:\t54\nino:\t10470011\nlock:\t1: FLOCK  ADVISORY  WRITE 1844372 00:36:10470011 0 EOF\n"));
    try std.testing.expect(!fdinfoHasLock("pos:\t0\nflags:\t02100002\nmnt_id:\t54\nino:\t10470011\n"));
}

extern "c" fn flock(fd: std.posix.fd_t, operation: c_int) c_int;
const LOCK_EX: c_int = 2;
const LOCK_UN: c_int = 8;

test "a held flock is visible to the busy check" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "thread-writer-locks");
    var file = try tmp.dir.createFile(std.testing.io, "thread-writer-locks/01a2-test.lock", .{});
    defer file.close(std.testing.io);
    const self_pid: u32 = @intCast(std.c.getpid());
    try std.testing.expect(!try holdsThreadWriterLock(allocator, self_pid, null));
    if (flock(file.handle, LOCK_EX) != 0) return error.SkipZigTest;
    try std.testing.expect(try holdsThreadWriterLock(allocator, self_pid, null));
    var held: std.ArrayList([]const u8) = .empty;
    defer held.deinit(allocator);
    defer for (held.items) |name| allocator.free(name);
    try std.testing.expect(try holdsThreadWriterLock(allocator, self_pid, &held));
    try std.testing.expectEqual(@as(usize, 1), held.items.len);
    try std.testing.expectEqualStrings("01a2-test", held.items[0]);
    _ = flock(file.handle, LOCK_UN);
    try std.testing.expect(!try holdsThreadWriterLock(allocator, self_pid, null));
}

test "this process is its own live owner" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buffer: [OWNER_CAPACITY]u8 = undefined;
    const marker = ownerMarker(&buffer).?;
    const identity = parseOwner(marker).?;
    try std.testing.expect(ownerAlive(identity));
    try std.testing.expect(!ownerAlive(.{ .pid = identity.pid, .start_time = identity.start_time + 1 }));
}

test "the background service that Codex runs for itself isn't left behind by Verde" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const platform_process = @import("../platform/process.zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    try tmp.dir.createDirPath(io, "thread-writer-locks");
    const guard = @import("../platform/daemon_guard.zig").COMMAND;
    for ([_]struct { args: []const []const u8, expected: ReapResult = .{} }{
        .{ .args = &.{ "app-server", "daemon", "pid-update-loop" } },
        .{ .args = &.{ "app-server", "--listen", "unix://", "--analytics-default-enabled", "--managed-daemon" } },
        // One that a person started with the same address as Verde's.
        .{ .args = &.{ "app-server", "--listen", "ws://127.0.0.1:0" } },
        // A guard without a daemon, started the same way, is found where Verde
        // goes by those.
        .{ .args = &.{ guard, "999999999", "/usr/bin/codex", "app-server", "--listen", "ws://127.0.0.1:0" }, .expected = .{ .spared = if (builtin.os.tag == .macos) 1 else 0 } },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case.args[0], case.args[1] });
        tmp.dir.deleteFile(io, "up") catch {};
        try tmp.dir.writeFile(io, .{ .sub_path = case.args[0], .data = "exec 9>thread-writer-locks/x-kid.lock\necho $$ > number\nmv number up\nwhile :; do sleep 0.1; done\n" });
        var argv: [12][]const u8 = undefined;
        for ([_][]const u8{ "/bin/sh", "-c", "/bin/sh \"$@\" &", "start" }, argv[0..4]) |text, *slot| slot.* = text;
        @memcpy(argv[4..][0..case.args.len], case.args);
        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        var starter = try platform_process.spawn(allocator, threaded.io(), .{
            .argv = argv[0 .. 4 + case.args.len],
            .cwd = .{ .path = root },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            // Otherwise waiting for it ends what it has started.
            .own_process_tree = false,
        });
        // It ends at once, and what it has started has no parent of its own then.
        _ = try starter.wait(threaded.io());
        var number: [32]u8 = undefined;
        const pid = for (0..500) |_| {
            const text = tmp.dir.readFile(io, "up", &number) catch {
                @import("platform_runtime").sleepMillis(10);
                continue;
            };
            break try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \n"), 10);
        } else return error.NotStarted;
        defer std.posix.kill(pid, .KILL) catch {};
        only_for_test = @intCast(pid);
        defer only_for_test = null;
        try std.testing.expectEqual(case.expected, try lookAtOrphans(allocator, false, null));
        // It was there to be found.
        try std.posix.kill(pid, @fromBackingInt(@intCast(0)));
    }
}
