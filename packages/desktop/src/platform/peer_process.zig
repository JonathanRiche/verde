//! Which process is at the other end of a local connection, and what the system
//! says about a process: its parent, when it started, its systemd scope.
//!
//! Only Linux answers so far. Elsewhere, and when anything can't be read, the
//! answer is that nobody knows. daemon/caller_check.zig makes a caller of it.

const std = @import("std");
const builtin = @import("builtin");
const own_scope = @import("own_scope.zig");

pub const supported = builtin.os.tag == .linux;

/// A process number is used again after its process has ended, so it only
/// counts together with the start time, as the system counts it.
pub const Process = struct {
    pid: u32,
    started: u64,
};

pub const Stat = struct { parent: u32, started: u64 };

pub const Answer = union(enum) {
    stat: Stat,
    /// There is no such process (any more), or only what is left of one.
    ended,
    /// The system did not say.
    unknown,
};

const Descriptor = if (builtin.os.tag == .windows) void else std.posix.fd_t;
const NO_DESCRIPTOR: Descriptor = if (builtin.os.tag == .windows) {} else -1;

/// This thread couldn't read something because no file handle was free.
threadlocal var lacked_handle = false;

/// Whether that has happened since this was last asked. What was read since then
/// may be only half of it.
pub fn lackedHandle() bool {
    defer lacked_handle = false;
    return lacked_handle;
}

/// Call it with every error of opening something about a process.
pub fn noteError(err: anyerror) void {
    if (err == error.ProcessFdQuotaExceeded or err == error.SystemFdQuotaExceeded) lacked_handle = true;
}

fn noteErrno(reason: std.posix.E) void {
    if (reason == .MFILE or reason == .NFILE) lacked_handle = true;
}

/// Opens a file only to read it. Null when that isn't possible.
pub fn openAt(path: [*:0]const u8, flags: std.c.O) ?std.c.fd_t {
    const file = std.c.open(path, flags);
    if (file >= 0) return file;
    noteErrno(std.posix.errno(file));
    return null;
}

/// The process that opened a connection, as the system noted it then.
pub const Peer = struct {
    /// Null when the system didn't say. Zero for a process outside the part of
    /// the system that this one can see.
    pid: ?u32 = null,
    /// Stands for the process itself, whoever has its number by now. Needs
    /// Linux 6.5.
    handle: Descriptor = NO_DESCRIPTOR,
    /// When the connection was accepted, counted like `Process.started`.
    accepted: u64 = 0,

    pub fn close(self: *Peer) void {
        if (comptime !supported) return;
        if (self.handle >= 0) _ = std.c.close(self.handle);
        self.handle = NO_DESCRIPTOR;
    }

    /// Whether `started` can be the start of the process that connected, and
    /// that one still runs. Ask after everything else was read.
    pub fn isStill(self: Peer, started: u64) bool {
        if (comptime !supported) return false;
        if (self.handle < 0) return started <= self.accepted;
        // Readable once the process has ended.
        var fds = [_]std.posix.pollfd{.{ .fd = self.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        return std.c.poll(&fds, 1, 0) == 0;
    }
};

/// A process by its number, for a connection of another kind. Whether it is the
/// one behind that has to be asked afterwards.
pub fn ofProcess(pid: u32) Peer {
    if (comptime !supported) return .{};
    const handle = std.os.linux.pidfd_open(@intCast(pid), 0);
    noteErrno(std.os.linux.errno(handle));
    return .{ .pid = pid, .accepted = now(), .handle = if (std.os.linux.errno(handle) == .SUCCESS) @intCast(handle) else -1 };
}

/// The process that listens at a Unix address, by connecting to it. Never waits.
/// Unknown when nobody listens there, or can take no more connections.
pub fn ofListener(path: []const u8) Peer {
    if (comptime !supported) return .{};
    var address: std.posix.sockaddr.un = .{ .path = @splat(0) };
    if (path.len == 0 or path.len >= address.path.len) return .{};
    @memcpy(address.path[0..path.len], path);
    const socket = std.c.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC, 0);
    if (socket < 0) return .{};
    defer _ = std.c.close(socket);
    if (std.c.connect(socket, @ptrCast(&address), @sizeOf(std.posix.sockaddr.un)) != 0) return .{};
    return ofConnection(socket);
}

/// Every process there is. Empty when the system doesn't say.
pub fn everyAlloc(allocator: std.mem.Allocator) error{OutOfMemory}![]const u32 {
    if (comptime !supported) return &.{};
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var folder = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch |err| {
        noteError(err);
        return &.{};
    };
    defer folder.close(io);
    var pids: std.ArrayList(u32) = .empty;
    var entries = folder.iterate();
    while (entries.next(io) catch null) |entry| try pids.append(allocator, std.fmt.parseInt(u32, entry.name, 10) catch continue);
    return pids.items;
}

/// What a process was started with, `NAME=value` with a zero after each. Null
/// when it can't be read, as for another user's.
pub fn environAlloc(allocator: std.mem.Allocator, pid: u32) error{OutOfMemory}!?[]const u8 {
    if (comptime !supported) return null;
    var path_buffer: [48]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/environ", .{pid}, 0) catch return null;
    const fd = openAt(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }) orelse return null;
    defer _ = std.c.close(fd);
    var text: std.ArrayList(u8) = .empty;
    while (text.items.len < MAX_ENVIRON_BYTES) {
        const room = try text.addManyAsSlice(allocator, 16 * 1024);
        const len = std.c.read(fd, room.ptr, room.len);
        text.items.len -= room.len - @as(usize, @intCast(@max(0, len)));
        if (len <= 0) break;
    }
    return text.items;
}

/// The program and its arguments, with a zero after each, as far as `buffer`
/// holds them. Null when it can't be read.
pub fn commandLine(pid: u32, buffer: []u8) ?[]const u8 {
    if (comptime !supported) return null;
    return read(pid, "cmdline", buffer) catch null;
}

/// Linux gives a program's arguments and environment no more than this by default.
const MAX_ENVIRON_BYTES = 6 * 1024 * 1024;

/// Call it right after the connection was accepted.
pub fn ofConnection(socket: Descriptor) Peer {
    if (comptime !supported) return .{};
    const Credentials = extern struct { pid: i32, uid: u32, gid: u32 };
    const PEER_HANDLE = 77;
    var credentials: Credentials = undefined;
    var len: std.posix.socklen_t = @sizeOf(Credentials);
    if (std.c.getsockopt(socket, std.posix.SOL.SOCKET, std.posix.SO.PEERCRED, &credentials, &len) != 0 or len != @sizeOf(Credentials)) return .{};
    if (credentials.pid < 0) return .{};
    var peer: Peer = .{ .pid = @intCast(credentials.pid), .accepted = now() };
    var handle: c_int = -1;
    len = @sizeOf(c_int);
    if (std.c.getsockopt(socket, std.posix.SOL.SOCKET, PEER_HANDLE, &handle, &len) == 0 and len == @sizeOf(c_int)) peer.handle = handle;
    return peer;
}

pub fn ownId() u32 {
    if (comptime !supported) return 0;
    return @intCast(std.c.getpid());
}

/// Linux counts starts in hundredths of a second for every program.
pub const TICKS = 100;

/// The present, counted like `Process.started`.
fn now() u64 {
    if (comptime !supported) return 0;
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.BOOTTIME, &time) != 0) return 0;
    return @as(u64, @intCast(time.sec)) * TICKS + @as(u64, @intCast(time.nsec)) * TICKS / std.time.ns_per_s;
}

/// How many seconds ago a process with this start began.
pub fn secondsSince(started: u64) u64 {
    return (now() -| started) / TICKS;
}

pub fn stat(pid: u32) Answer {
    if (comptime !supported) return .unknown;
    var buffer: [1024]u8 = undefined;
    const text = read(pid, "stat", &buffer) catch |err| return if (err == error.Ended) .ended else .unknown;
    return parseStat(text) orelse .unknown;
}

/// The process with this number, or null.
pub fn identify(pid: u32) ?Process {
    return switch (stat(pid)) {
        .stat => |known| .{ .pid = pid, .started = known.started },
        .ended, .unknown => null,
    };
}

/// `pid (name) state parent …`, with the start as the 22nd. The name may hold
/// spaces and brackets.
fn parseStat(text: []const u8) ?Answer {
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    const state = fields.next() orelse return null;
    if (state[0] == 'Z' or state[0] == 'X') return .ended;
    const parent = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
    for (5..22) |_| _ = fields.next() orelse return null;
    const started = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    return .{ .stat = .{ .parent = parent, .started = started } };
}

/// The unit of the user's systemd that a process is in, however it left the one
/// that started it. The text lives in `buffer`. Null without systemd too.
pub fn unit(pid: u32, buffer: []u8) ?[]const u8 {
    if (comptime !supported) return null;
    return own_scope.userUnit(read(pid, "cgroup", buffer) catch return null);
}

fn read(pid: u32, file: []const u8, buffer: []u8) error{ Ended, Unknown }![]const u8 {
    var path_buffer: [48]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/{s}", .{ pid, file }, 0) catch return error.Unknown;
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return unanswered(fd);
    defer _ = std.c.close(fd);
    const len = std.c.read(fd, buffer.ptr, buffer.len);
    if (len < 0) return unanswered(len);
    return buffer[0..@intCast(len)];
}

fn unanswered(result: anytype) error{ Ended, Unknown } {
    const reason = std.posix.errno(result);
    noteErrno(reason);
    return switch (reason) {
        .NOENT, .SRCH => error.Ended,
        else => error.Unknown,
    };
}

const testing = std.testing;

test "a process has its parent and its start, and one that has ended has neither" {
    const waiting = "4242 (a) b (c) S 17 1 1 0 -1 4194304 0 0 0 0 1 2 0 0 20 0 1 0 987654 0 0";
    try testing.expectEqual(Stat{ .parent = 17, .started = 987654 }, parseStat(waiting).?.stat);
    try testing.expectEqual(Answer.ended, parseStat("1 (x) Z 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 5 0").?);
    for ([_][]const u8{ "", "1 x S 1", "1 (x)", "1 (x) S", "1 (x) S y 1 1", "1 (x) S 1 1 1" }) |text| try testing.expect(parseStat(text) == null);
    if (comptime !supported) return error.SkipZigTest;
    const own = stat(ownId()).stat;
    try testing.expectEqual(@as(u32, @intCast(std.c.getppid())), own.parent);
    try testing.expect(own.started > 0 and own.started <= now());
    try testing.expectEqual(Process{ .pid = ownId(), .started = own.started }, identify(ownId()).?);
    try testing.expectEqual(Answer.ended, stat(std.math.maxInt(i32)));
}

test "a connection says which process opened it, also when that has ended" {
    if (comptime !supported) return error.SkipZigTest;
    var pair: [2]std.c.fd_t = undefined;
    try testing.expectEqual(0, std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &pair));
    defer for (pair) |fd| {
        _ = std.c.close(fd);
    };
    var peer = ofConnection(pair[0]);
    defer peer.close();
    try testing.expectEqual(ownId(), peer.pid.?);
    try testing.expect(peer.isStill(stat(ownId()).stat.started));
    // Without a handle only a process from before the connection can be it.
    try testing.expect(!(Peer{ .pid = 5, .accepted = 100 }).isStill(101));
    try testing.expect((Peer{ .pid = 5, .accepted = 100 }).isStill(100));

    var again = ofProcess(ownId());
    defer again.close();
    try testing.expect(again.isStill(stat(ownId()).stat.started));
    // One that has ended meanwhile is no process to hold on to.
    try testing.expectEqual(NO_DESCRIPTOR, ofProcess(std.math.maxInt(i32)).handle);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect(std.mem.indexOfScalar(u32, try everyAlloc(arena_state.allocator()), ownId()) != null);
    try testing.expect(try environAlloc(arena_state.allocator(), std.math.maxInt(i32)) == null);

    var none = ofConnection(-1);
    defer none.close();
    try testing.expect(none.pid == null);
}
