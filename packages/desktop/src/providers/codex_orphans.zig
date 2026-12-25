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
    session_id: ?u32,
};

pub const Verdict = enum { keep, reap };

/// Pure decision so it can be tested without real processes.
/// `owner_alive` reports whether a marked owner still runs with the same
/// start time; `session_leader_alive` covers servers spawned before the
/// marker existed, which Verde launched as `app-server --listen ws://127.0.0.1:N`
/// inside the daemon's own session.
pub fn classify(
    candidate: Candidate,
    self_identity: ?Identity,
    self_session: ?u32,
    owner_alive: *const fn (Identity) bool,
    session_leader_alive: *const fn (u32) bool,
) Verdict {
    if (!isVerdeAppServerArgs(candidate.args, candidate.owner != null)) return .keep;
    if (candidate.owner) |owner| {
        if (self_identity) |me| {
            if (owner.pid == me.pid and owner.start_time == me.start_time) return .keep;
        }
        return if (owner_alive(owner)) .keep else .reap;
    }
    // Unmarked legacy server: only Verde's exact launch shape, only once the
    // session it was launched in has lost its leader (the old daemon).
    const sid = candidate.session_id orelse return .keep;
    if (self_session) |mine| if (mine == sid) return .keep;
    return if (session_leader_alive(sid)) .keep else .reap;
}

fn isVerdeAppServerArgs(args: []const []const u8, marked: bool) bool {
    if (args.len < 3) return false;
    if (!std.mem.eql(u8, args[0], "app-server") or !std.mem.eql(u8, args[1], "--listen")) return false;
    if (!std.mem.startsWith(u8, args[2], "ws://127.0.0.1:")) return false;
    // Marked servers carry the marker; unmarked ones must match exactly.
    return marked or args.len == 3;
}

pub const ReapResult = struct {
    reaped: usize = 0,
    /// Orphans left running because they still hold a Codex thread-writer
    /// lock, i.e. they are finishing a turn nobody is watching. Their work
    /// lands in the thread history, so Verde waits rather than killing it.
    busy: usize = 0,
};

/// Terminates every idle orphaned Verde-owned app-server and waits for it to
/// exit. Orphans still mid-turn are counted as busy and left alone.
pub fn reapOrphans(allocator: std.mem.Allocator) ReapResult {
    if (builtin.os.tag != .linux) return .{};
    const self_pid: u32 = @intCast(std.c.getpid());
    const self_identity: ?Identity = if (processStartTime(self_pid)) |start| .{ .pid = self_pid, .start_time = start } else null;
    const self_session = processSessionId(self_pid);

    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var proc_dir = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return .{};
    defer proc_dir.close(io);

    var result: ReapResult = .{};
    var victims: std.ArrayList(u32) = .empty;
    defer victims.deinit(allocator);
    var iterator = proc_dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        const pid = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        if (pid == self_pid) continue;
        if (!candidateIsOrphan(allocator, pid, self_identity, self_session)) continue;
        if (holdsThreadWriterLock(allocator, pid)) {
            log.debug("keeping busy orphaned codex app-server pid={d} until its turn finishes", .{pid});
            result.busy += 1;
            continue;
        }
        victims.append(allocator, pid) catch break;
    }
    for (victims.items) |pid| terminateAndWait(pid);
    result.reaped = victims.items.len;
    return result;
}

/// True while `pid` holds a lock on a Codex `thread-writer-locks/<id>.lock`
/// file. Codex takes it when a thread is loaded for writing and drops it when
/// the turn ends, so an idle orphan holds none.
fn holdsThreadWriterLock(allocator: std.mem.Allocator, pid: u32) bool {
    var path_buf: [64]u8 = undefined;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const fd_path = std.fmt.bufPrint(&path_buf, "/proc/{d}/fd", .{pid}) catch return false;
    var fd_dir = std.Io.Dir.openDirAbsolute(io, fd_path, .{ .iterate = true }) catch return false;
    defer fd_dir.close(io);
    var iterator = fd_dir.iterate();
    while (iterator.next(io) catch null) |entry| {
        var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var link_path_buf: [96]u8 = undefined;
        const link_path = std.fmt.bufPrintSentinel(&link_path_buf, "/proc/{d}/fd/{s}", .{ pid, entry.name }, 0) catch continue;
        const len = std.c.readlink(link_path.ptr, &link_buf, link_buf.len);
        if (len <= 0) continue;
        if (!isThreadWriterLockPath(link_buf[0..@intCast(len)])) continue;
        var info_path_buf: [96]u8 = undefined;
        const info_path = std.fmt.bufPrint(&info_path_buf, "/proc/{d}/fdinfo/{s}", .{ pid, entry.name }) catch continue;
        const info = readProcFileAlloc(allocator, info_path) orelse continue;
        defer allocator.free(info);
        if (fdinfoHasLock(info)) return true;
    }
    return false;
}

pub fn isThreadWriterLockPath(path: []const u8) bool {
    const dir = "/thread-writer-locks/";
    const index = std.mem.lastIndexOf(u8, path, dir) orelse return false;
    const name = path[index + dir.len ..];
    return std.mem.endsWith(u8, name, ".lock") and name.len > ".lock".len and name[0] != '.';
}

pub fn fdinfoHasLock(info: []const u8) bool {
    var lines = std.mem.splitScalar(u8, info, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "lock:")) return true;
    }
    return false;
}

fn candidateIsOrphan(allocator: std.mem.Allocator, pid: u32, self_identity: ?Identity, self_session: ?u32) bool {
    var path_buf: [64]u8 = undefined;
    const cmdline = readProcFileAlloc(allocator, std.fmt.bufPrint(&path_buf, "/proc/{d}/cmdline", .{pid}) catch return false) orelse return false;
    defer allocator.free(cmdline);
    // Cheap prefilter before reading the environment.
    var args_storage: [8][]const u8 = undefined;
    _ = parseCandidate(cmdline, "", null, &args_storage) orelse return false;

    const environ = readProcFileAlloc(allocator, std.fmt.bufPrint(&path_buf, "/proc/{d}/environ", .{pid}) catch return false) orelse return false;
    defer allocator.free(environ);
    const candidate = parseCandidate(cmdline, environ, processSessionId(pid), &args_storage) orelse return false;
    const verdict = classify(candidate, self_identity, self_session, ownerAlive, sessionLeaderAlive);
    if (verdict == .reap) {
        log.debug("orphaned codex app-server found pid={d} marked={}", .{ pid, candidate.owner != null });
    }
    return verdict == .reap;
}

/// Builds a candidate from raw NUL-separated `/proc/<pid>/cmdline` and
/// `environ` bytes; null when it is not an `app-server` invocation at all.
pub fn parseCandidate(cmdline: []const u8, environ: []const u8, session_id: ?u32, args_storage: *[8][]const u8) ?Candidate {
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
    return .{ .args = args_storage[0..count], .owner = owner, .session_id = session_id };
}

fn ownerAlive(owner: Identity) bool {
    const start = processStartTime(owner.pid) orelse return false;
    return start == owner.start_time;
}

fn sessionLeaderAlive(sid: u32) bool {
    if (sid == 0) return true;
    // A live leader still has a /proc entry whose session is itself.
    return processSessionId(sid) == sid;
}

fn terminateAndWait(pid: u32) void {
    const native: std.posix.pid_t = @intCast(pid);
    log.info("reaping orphaned codex app-server pid={d}", .{pid});
    // Verde spawns the server as its own process-group leader; signal the
    // group so `codex-code-mode-host` and friends go with it.
    std.posix.kill(-native, .TERM) catch std.posix.kill(native, .TERM) catch return;
    if (waitGone(pid, TERM_GRACE_MS)) return;
    std.posix.kill(-native, .KILL) catch std.posix.kill(native, .KILL) catch return;
    _ = waitGone(pid, KILL_GRACE_MS);
}

/// The orphan's parent is init or a subreaper, which reaps it; treat a
/// zombie as gone because its file locks are already released.
fn waitGone(pid: u32, budget_ms: u64) bool {
    var waited: u64 = 0;
    while (waited <= budget_ms) : (waited += POLL_MS) {
        const state = processState(pid) orelse return true;
        if (state == 'Z' or state == 'X') return true;
        var threaded = std.Io.Threaded.init_single_threaded;
        std.Io.sleep(threaded.io(), .fromMilliseconds(POLL_MS), .awake) catch {};
    }
    return false;
}

pub const StatFields = struct { state: u8, parent: u32, session: u32, start_time: u64 };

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
    // Field 3 (state) is the first token; the parent is field 4, session 6,
    // starttime 22.
    var index: usize = 3;
    var result: StatFields = .{ .state = 0, .parent = 0, .session = 0, .start_time = 0 };
    while (fields.next()) |field| : (index += 1) {
        switch (index) {
            3 => result.state = if (field.len > 0) field[0] else 0,
            4 => result.parent = std.fmt.parseInt(u32, field, 10) catch return null,
            6 => result.session = std.fmt.parseInt(u32, field, 10) catch return null,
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

fn processSessionId(pid: u32) ?u32 {
    return (readStat(pid) orelse return null).session;
}

fn processState(pid: u32) ?u8 {
    return (readStat(pid) orelse return null).state;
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
fn testLeaderAlive(_: u32) bool {
    return true;
}
fn testLeaderDead(_: u32) bool {
    return false;
}

test "orphaned app-servers are reaped only when their Verde owner is gone" {
    const verde_args = [_][]const u8{ "app-server", "--listen", "ws://127.0.0.1:47403" };
    const me: Identity = .{ .pid = 100, .start_time = 5 };

    // Our own server is never touched.
    try std.testing.expectEqual(Verdict.keep, classify(.{ .args = &verde_args, .owner = me, .session_id = 100 }, me, 100, testNeverAlive, testLeaderDead));
    // A server whose owner still runs belongs to another live Verde.
    try std.testing.expectEqual(Verdict.keep, classify(.{ .args = &verde_args, .owner = .{ .pid = 7, .start_time = 1 }, .session_id = 7 }, me, 100, testAlwaysAlive, testLeaderDead));
    // Owner dead (or its pid recycled with another start time): reap.
    try std.testing.expectEqual(Verdict.reap, classify(.{ .args = &verde_args, .owner = .{ .pid = 7, .start_time = 1 }, .session_id = 7 }, me, 100, testNeverAlive, testLeaderAlive));
    // Pre-marker server from a dead daemon session: reap.
    try std.testing.expectEqual(Verdict.reap, classify(.{ .args = &verde_args, .owner = null, .session_id = 42 }, me, 100, testAlwaysAlive, testLeaderDead));
    // Pre-marker server whose session leader still runs: keep.
    try std.testing.expectEqual(Verdict.keep, classify(.{ .args = &verde_args, .owner = null, .session_id = 42 }, me, 100, testAlwaysAlive, testLeaderAlive));
    // Pre-marker server in our own session: keep.
    try std.testing.expectEqual(Verdict.keep, classify(.{ .args = &verde_args, .owner = null, .session_id = 100 }, me, 100, testAlwaysAlive, testLeaderDead));

    // A password on the socket, on a port that Codex picks, changes none of
    // this, and is no reason to take an unmarked server for Verde's.
    const locked = [_][]const u8{ "app-server", "--listen", "ws://127.0.0.1:0", "--ws-auth", "capability-token", "--ws-token-sha256", "6162" };
    try std.testing.expectEqual(Verdict.keep, classify(.{ .args = &locked, .owner = me, .session_id = 100 }, me, 100, testNeverAlive, testLeaderDead));
    try std.testing.expectEqual(Verdict.keep, classify(.{ .args = &locked, .owner = .{ .pid = 7, .start_time = 1 }, .session_id = 7 }, me, 100, testAlwaysAlive, testLeaderDead));
    try std.testing.expectEqual(Verdict.reap, classify(.{ .args = &locked, .owner = .{ .pid = 7, .start_time = 1 }, .session_id = 7 }, me, 100, testNeverAlive, testLeaderAlive));
    try std.testing.expectEqual(Verdict.keep, classify(.{ .args = &locked, .owner = null, .session_id = 9 }, me, 100, testNeverAlive, testLeaderDead));

    // Never touch the user's own Codex servers.
    const managed = [_][]const u8{ "app-server", "--listen", "unix://", "--managed-daemon" };
    try std.testing.expectEqual(Verdict.keep, classify(.{ .args = &managed, .owner = null, .session_id = 9 }, me, 100, testNeverAlive, testLeaderDead));
    const extra_flags = [_][]const u8{ "app-server", "--listen", "ws://127.0.0.1:1", "--analytics-default-enabled" };
    try std.testing.expectEqual(Verdict.keep, classify(.{ .args = &extra_flags, .owner = null, .session_id = 9 }, me, 100, testNeverAlive, testLeaderDead));
    const tui = [_][]const u8{"resume"};
    try std.testing.expectEqual(Verdict.keep, classify(.{ .args = &tui, .owner = null, .session_id = 9 }, me, 100, testNeverAlive, testLeaderDead));
}

test "proc stat parsing tolerates spaces and parentheses in the command name" {
    const stat = "1844372 (codex (app) srv) S 1200 1844372 1844034 0 -1 4194560 1 2 3 4 5 6 7 8 20 0 30 0 987654 0 0";
    const parsed = parseStat(stat).?;
    try std.testing.expectEqual(@as(u8, 'S'), parsed.state);
    try std.testing.expectEqual(@as(u32, 1200), parsed.parent);
    try std.testing.expectEqual(@as(u32, 1844034), parsed.session);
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
    const marked = parseCandidate(cmdline, environ, 6, &storage).?;
    try std.testing.expectEqual(@as(usize, 3), marked.args.len);
    try std.testing.expectEqualStrings("ws://127.0.0.1:47403", marked.args[2]);
    try std.testing.expectEqual(@as(?Identity, .{ .pid = 6, .start_time = 71191760 }), marked.owner);
    const unmarked = parseCandidate(cmdline, "PATH=/usr/bin\x00", 6, &storage).?;
    try std.testing.expect(unmarked.owner == null);
    // The whole command line of a server with a socket password still fits.
    const locked = "/usr/bin/codex\x00app-server\x00--listen\x00ws://127.0.0.1:0\x00--ws-auth\x00capability-token\x00--ws-token-sha256\x006162\x00";
    const locked_candidate = parseCandidate(locked, environ, 6, &storage).?;
    try std.testing.expectEqual(@as(usize, 7), locked_candidate.args.len);
    try std.testing.expectEqual(@as(?Identity, .{ .pid = 6, .start_time = 71191760 }), locked_candidate.owner);
    try std.testing.expect(parseCandidate("/usr/bin/codex\x00resume\x00", "", 6, &storage) == null);
    try std.testing.expect(parseCandidate("", "", 6, &storage) == null);
}

test "only an active lock on a thread writer file marks an orphan busy" {
    try std.testing.expect(isThreadWriterLockPath("/home/u/.codex/thread-writer-locks/01a2677f-4ba7.lock"));
    try std.testing.expect(!isThreadWriterLockPath("/home/u/.codex/thread-writer-locks/.coordination.lock"));
    try std.testing.expect(!isThreadWriterLockPath("/home/u/.codex/state_5.sqlite"));
    try std.testing.expect(!isThreadWriterLockPath("/home/u/.codex/thread-writer-locks/notes.txt"));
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
    try std.testing.expect(!holdsThreadWriterLock(allocator, self_pid));
    if (flock(file.handle, LOCK_EX) != 0) return error.SkipZigTest;
    try std.testing.expect(holdsThreadWriterLock(allocator, self_pid));
    _ = flock(file.handle, LOCK_UN);
    try std.testing.expect(!holdsThreadWriterLock(allocator, self_pid));
}

test "this process is its own live owner" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buffer: [OWNER_CAPACITY]u8 = undefined;
    const marker = ownerMarker(&buffer).?;
    const identity = parseOwner(marker).?;
    try std.testing.expect(ownerAlive(identity));
    try std.testing.expect(!ownerAlive(.{ .pid = identity.pid, .start_time = identity.start_time + 1 }));
}
