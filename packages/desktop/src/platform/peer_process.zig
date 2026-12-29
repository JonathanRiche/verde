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
const TICKS = 100;

/// The present, counted like `Process.started`.
fn now() u64 {
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.BOOTTIME, &time) != 0) return 0;
    return @as(u64, @intCast(time.sec)) * TICKS + @as(u64, @intCast(time.nsec)) * TICKS / std.time.ns_per_s;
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
    return switch (std.posix.errno(result)) {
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

    var none = ofConnection(-1);
    defer none.close();
    try testing.expect(none.pid == null);
}
