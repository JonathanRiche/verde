//! Which process is at the other end of a loopback connection.
//!
//! A port proves nothing: when the Codex behind it ends, any program can take
//! it, while a launcher in front of Codex keeps running and looks healthy. So
//! Verde notes which process holds the port when its own Codex has just
//! announced it, and asks the system before every password whether that same
//! process holds the connection.
//!
//! Neither the process group nor being a descendant is enough later on. The
//! commands that Codex runs for a chat are its descendants, and a program can
//! join a group of its session. At launch there are no such commands yet.
//!
//! When the system does not say it clearly the answer is "unknown". Then nothing
//! counts as locked, but chats still get their Codex (codex.zig).

const std = @import("std");
const builtin = @import("builtin");
const codex_launch = @import("codex_launch.zig");
const codex_orphans = @import("codex_orphans.zig");
const peer_process = @import("../platform/peer_process.zig");
const platform_process = @import("../platform/process.zig");
const platform_runtime = @import("platform_runtime");

const Deadline = codex_launch.Deadline;

/// Without an answer from the system there is no lock.
pub const supported = switch (builtin.os.tag) {
    .linux, .macos, .windows => true,
    else => false,
};

/// Deeper than any launcher in front of Codex.
const MAX_DEPTH = 16;
const POLL_MS = 1;

pub const Process = struct {
    pid: u32,
    /// As the system counts it. Tells a reused pid apart.
    started: u64,

    /// True also when the system could not be asked just now, for instance
    /// without a free file handle: nothing may be stopped for that.
    pub fn isRunning(self: Process) bool {
        return self.state() != .ended;
    }

    fn state(self: Process) enum { running, ended, unknown } {
        return switch (system.startTime(self.pid)) {
            .at => |started| if (started == self.started) .running else .ended,
            .ended => .ended,
            .unknown => .unknown,
        };
    }
};

const StartTime = union(enum) {
    at: u64,
    /// The system says there is no such process, or only what is left of one.
    ended,
    /// It did not answer.
    unknown,
};

/// Tests listen in their own process, which no child of theirs could be.
pub var test_listener_pid: ?u32 = null;
/// What a test wants the system to say about every connection.
pub var test_holder: ?Holder = null;

/// The process that alone listens on 127.0.0.1:`port`, if that is `child` or
/// was started by it, through any number of launchers.
pub fn findListener(child: *const platform_process.OwnedChild, port: u16) ?Process {
    if (!supported) return null;
    if (builtin.is_test) if (test_listener_pid) |pid| return identify(pid);
    // Again if the system's tables changed while they were read.
    for (0..3) |_| {
        if (system.findListener(child, port)) |pid| return identify(pid);
        platform_runtime.sleepMillis(POLL_MS);
    }
    return null;
}

/// Null also when the system does not say.
pub fn identify(pid: u32) ?Process {
    return switch (system.startTime(pid)) {
        .at => |started| .{ .pid = pid, .started = started },
        .ended, .unknown => null,
    };
}

pub const Holder = enum { server, other, unknown };

/// Who reads what is sent on a connection from 127.0.0.1:`local_port` to
/// 127.0.0.1:`port`. Waits until the other end has accepted it: before that
/// nobody holds it.
pub fn connectionHolder(server: Process, local_port: u16, port: u16, deadline: Deadline) Holder {
    if (!supported) return .unknown;
    while (true) {
        const holder = (if (builtin.is_test) test_holder else null) orelse
            system.connectionHolder(server.pid, local_port, port);
        // Asked after the connection, so the pid was still its own then.
        switch (server.state()) {
            .running => if (holder != .unknown) return holder,
            .ended => return .other,
            // The pid may have been reused, so it proves nothing for Codex.
            .unknown => if (holder == .other) return .other,
        }
        if (deadline.passed()) return .unknown;
        platform_runtime.sleepMillis(POLL_MS);
    }
}

/// Whether another process certainly has the port that was the server's. False
/// also when the system does not say.
pub fn portIsTaken(server: Process, port: u16) bool {
    if (!supported) return false;
    return !server.isRunning() or system.portIsTaken(server.pid, port);
}

/// The socket of whoever connected from 127.0.0.1:`from` to 127.0.0.1:`port`,
/// as the system counts it. Null when the system does not say. Linux only.
pub fn clientSocket(from: u16, port: u16) ?u64 {
    if (comptime builtin.os.tag != .linux) return null;
    var rows = linux.Rows.open() orelse return null;
    defer rows.close();
    while (rows.next()) |row| {
        if (!linux.isOpen(row.state) or row.local_port != from or row.remote_port != port) continue;
        if (row.local_address == linux.LOOPBACK and row.remote_address == linux.LOOPBACK) return if (row.inode == 0) null else row.inode;
    }
    return null;
}

pub const Holds = enum {
    yes,
    no,
    /// The process doesn't let its open files be seen.
    hidden,
};

/// Whether a process holds this socket. `no` also for one that has ended.
pub fn holdsSocket(pid: u32, socket: u64) Holds {
    if (comptime builtin.os.tag != .linux) return .no;
    return if (linux.holds(pid, socket) catch |err| {
        peer_process.noteError(err);
        return if (err == error.AccessDenied or err == error.PermissionDenied) .hidden else .no;
    }) .yes else .no;
}

const system = switch (builtin.os.tag) {
    .linux => linux,
    .macos => macos,
    .windows => windows,
    else => struct {
        fn startTime(_: u32) StartTime {
            return .unknown;
        }
    },
};

const linux = struct {
    const TCP_ESTABLISHED = 0x01;
    const TCP_FIN_WAIT1 = 0x04;
    const TCP_FIN_WAIT2 = 0x05;
    const TCP_LISTEN = 0x0A;

    /// Also when this side has nothing more to send and waits for the answer.
    fn isOpen(state: u8) bool {
        return state == TCP_ESTABLISHED or state == TCP_FIN_WAIT1 or state == TCP_FIN_WAIT2;
    }

    const LOOPBACK: u32 = @bitCast([4]u8{ 127, 0, 0, 1 });

    const Row = struct {
        local_address: u32,
        local_port: u16,
        remote_address: u32,
        remote_port: u16,
        state: u8,
        /// Zero until the connection is accepted.
        inode: u64,
    };

    fn startTime(pid: u32) StartTime {
        var path_buffer: [32]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/stat", .{pid}, 0) catch return .unknown;
        const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return unanswered(std.posix.errno(fd));
        defer _ = std.c.close(fd);
        var buffer: [1024]u8 = undefined;
        const len = std.c.read(fd, &buffer, buffer.len);
        if (len < 0) return unanswered(std.posix.errno(len));
        const stat = codex_orphans.parseStat(buffer[0..@intCast(len)]) orelse return .unknown;
        // A zombie has closed everything already.
        return if (stat.state == 'Z' or stat.state == 'X') .ended else .{ .at = stat.start_time };
    }

    fn unanswered(reason: std.posix.E) StartTime {
        return switch (reason) {
            .NOENT, .SRCH => .ended,
            else => .unknown,
        };
    }

    fn findListener(child: *const platform_process.OwnedChild, port: u16) ?u32 {
        const root = child.processId() orelse return null;
        const inode = listener(port) orelse return null;
        if (holds(root, inode) catch false) return root;

        var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        var proc = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return null;
        defer proc.close(io);
        var pids: std.ArrayList(u32) = .empty;
        var entries = proc.iterate();
        while (entries.next(io) catch return null) |entry| {
            const pid = std.fmt.parseInt(u32, entry.name, 10) catch continue;
            pids.append(arena, pid) catch return null;
        }
        for (pids.items) |pid| {
            if (!descendsFrom(pid, root) or !(holds(pid, inode) catch false)) continue;
            // Still so now that it is known to hold the port.
            return if (descendsFrom(pid, root)) pid else null;
        }
        return null;
    }

    /// Null also when several share the port.
    fn listener(port: u16) ?u64 {
        var found: ?u64 = null;
        var rows = Rows.open() orelse return null;
        defer rows.close();
        while (rows.next()) |row| {
            if (row.state != TCP_LISTEN or row.local_port != port) continue;
            if (found != null or row.local_address != LOOPBACK) return null;
            found = row.inode;
        }
        return found;
    }

    fn connectionHolder(pid: u32, local_port: u16, port: u16) Holder {
        const inode = blk: {
            var rows = Rows.open() orelse return .unknown;
            defer rows.close();
            while (rows.next()) |row| {
                if (row.state != TCP_ESTABLISHED or row.local_port != port or row.remote_port != local_port) continue;
                // Another program can use the same port at 127.0.0.2.
                if (row.local_address == LOOPBACK and row.remote_address == LOOPBACK) break :blk row.inode;
            }
            return .unknown;
        };
        if (inode == 0) return .unknown;
        // The kernel names a new connection a moment before the process that
        // accepted it can be seen to hold it.
        for (0..200) |_| {
            if (holds(pid, inode) catch return .unknown) return .server;
            platform_runtime.sleepMillis(5);
        }
        return .other;
    }

    fn portIsTaken(pid: u32, port: u16) bool {
        const inode = listener(port) orelse return false;
        return !(holds(pid, inode) catch return false);
    }

    fn descendsFrom(pid: u32, root: u32) bool {
        var current = pid;
        for (0..MAX_DEPTH) |_| {
            const stat = codex_orphans.readStat(current) orelse return false;
            if (stat.state == 'Z' or stat.state == 'X') return false;
            if (current == root) return true;
            current = stat.parent;
        }
        return false;
    }

    fn holds(pid: u32, inode: u64) !bool {
        var name_buffer: [32]u8 = undefined;
        const wanted = try std.fmt.bufPrint(&name_buffer, "socket:[{d}]", .{inode});
        var path_buffer: [96]u8 = undefined;
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        var fds = try std.Io.Dir.openDirAbsolute(io, try std.fmt.bufPrint(&path_buffer, "/proc/{d}/fd", .{pid}), .{ .iterate = true });
        defer fds.close(io);
        var entries = fds.iterate();
        while (try entries.next(io)) |entry| {
            const path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/fd/{s}", .{ pid, entry.name }, 0) catch continue;
            var link: [64]u8 = undefined;
            const len = std.c.readlink(path.ptr, &link, link.len);
            if (len > 0 and std.mem.eql(u8, link[0..@intCast(len)], wanted)) return true;
        }
        return false;
    }

    /// The IPv4 connections of this machine, a line at a time.
    const Rows = struct {
        fd: std.posix.fd_t,
        buffer: [8192]u8 = undefined,
        start: usize = 0,
        end: usize = 0,

        fn open() ?Rows {
            return .{ .fd = peer_process.openAt("/proc/net/tcp", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }) orelse return null };
        }

        fn close(self: *Rows) void {
            _ = std.c.close(self.fd);
        }

        fn next(self: *Rows) ?Row {
            while (true) {
                if (std.mem.indexOfScalarPos(u8, self.buffer[0..self.end], self.start, '\n')) |line_end| {
                    const line = self.buffer[self.start..line_end];
                    self.start = line_end + 1;
                    if (parseRow(line)) |row| return row;
                    continue;
                }
                const rest = self.end - self.start;
                std.mem.copyForwards(u8, self.buffer[0..rest], self.buffer[self.start..self.end]);
                self.start = 0;
                self.end = rest;
                const count = std.posix.read(self.fd, self.buffer[rest..]) catch return null;
                if (count == 0) return null;
                self.end += count;
            }
        }
    };

    /// `  0: 0100007F:B927 00000000:0000 0A <queues> <timer> <retries> <uid> <timeout> <inode> …`
    fn parseRow(line: []const u8) ?Row {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next() orelse return null;
        const local = parseAddress(fields.next() orelse return null) orelse return null;
        const remote = parseAddress(fields.next() orelse return null) orelse return null;
        const state = std.fmt.parseInt(u8, fields.next() orelse return null, 16) catch return null;
        for (0..5) |_| _ = fields.next() orelse return null;
        const inode = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
        return .{ .local_address = local[0], .local_port = @intCast(local[1]), .remote_address = remote[0], .remote_port = @intCast(remote[1]), .state = state, .inode = inode };
    }

    fn parseAddress(text: []const u8) ?[2]u32 {
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse return null;
        return .{
            std.fmt.parseInt(u32, text[0..colon], 16) catch return null,
            std.fmt.parseInt(u16, text[colon + 1 ..], 16) catch return null,
        };
    }
};

/// libproc, part of libSystem. Offsets are those of sys/proc_info.h, the same
/// on both architectures.
const macos = struct {
    const PROC_PIDLISTFDS = 1;
    const PROC_PIDTBSDINFO = 3;
    const PROC_PIDFDSOCKETINFO = 3;
    const PROX_FDTYPE_SOCKET = 2;
    const SOCKINFO_TCP = 2;
    const TSI_S_LISTEN = 1;
    const INI_IPV4 = 1;
    const SZOMB = 5;
    const LOOPBACK: i32 = @bitCast([4]u8{ 127, 0, 0, 1 });

    const FdInfo = extern struct { fd: i32, kind: u32 };
    const BsdInfo = extern struct {
        flags: u32,
        status: u32,
        rest: [112]u8,
        start_seconds: u64,
        start_microseconds: u64,

        comptime {
            std.debug.assert(@sizeOf(BsdInfo) == 136 and @offsetOf(BsdInfo, "start_seconds") == 120);
        }
    };
    const SocketInfo = extern struct {
        bytes: [792]u8 align(8),

        fn int(self: *const SocketInfo, offset: usize) i32 {
            return std.mem.readInt(i32, self.bytes[offset..][0..4], .native);
        }
        fn port(self: *const SocketInfo, offset: usize) u16 {
            return std.mem.bigToNative(u16, @truncate(@as(u32, @bitCast(self.int(offset)))));
        }
        const KIND = 256;
        const REMOTE_PORT = 264;
        const LOCAL_PORT = 268;
        const IP_VERSION = 288;
        const REMOTE_ADDRESS = 308;
        const LOCAL_ADDRESS = 324;
        const STATE = 344;
    };

    extern "c" fn proc_listchildpids(parent: c_int, buffer: ?*anyopaque, size: c_int) c_int;
    extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, size: c_int) c_int;
    extern "c" fn proc_pidfdinfo(pid: c_int, fd: c_int, flavor: c_int, buffer: ?*anyopaque, size: c_int) c_int;

    fn startTime(pid: u32) StartTime {
        var info: BsdInfo = undefined;
        const filled = proc_pidinfo(@intCast(pid), PROC_PIDTBSDINFO, 0, &info, @sizeOf(BsdInfo));
        // It returns 0 for an error, and the reason is in errno.
        if (filled <= 0) return if (std.c._errno().* == @backingInt(std.c.E.SRCH)) .ended else .unknown;
        if (filled != @sizeOf(BsdInfo)) return .unknown;
        if (info.status == SZOMB) return .ended;
        return .{ .at = info.start_seconds *% 1_000_000 +% info.start_microseconds };
    }

    fn findListener(child: *const platform_process.OwnedChild, port: u16) ?u32 {
        return listenerBelow(child.processId() orelse return null, port, MAX_DEPTH);
    }

    fn listenerBelow(pid: u32, port: u16, depth: usize) ?u32 {
        if (hasSocket(pid, port, null) orelse false) return pid;
        if (depth == 0) return null;
        var children: [256]c_int = @splat(0);
        if (proc_listchildpids(@intCast(pid), &children, @sizeOf(@TypeOf(children))) <= 0) return null;
        for (children) |below| {
            if (below <= 0) continue;
            if (listenerBelow(@intCast(below), port, depth - 1)) |found| return found;
        }
        return null;
    }

    fn connectionHolder(pid: u32, local_port: u16, port: u16) Holder {
        // Who else holds it cannot be told apart from nobody yet.
        return if (hasSocket(pid, port, local_port) orelse false) .server else .unknown;
    }

    fn portIsTaken(pid: u32, port: u16) bool {
        return !(hasSocket(pid, port, null) orelse return false);
    }

    /// On 127.0.0.1: a listener for null, else the connection from
    /// `remote_port` there. Null when the system does not say.
    fn hasSocket(pid: u32, port: u16, remote_port: ?u16) ?bool {
        const allocator = std.heap.page_allocator;
        const needed = proc_pidinfo(@intCast(pid), PROC_PIDLISTFDS, 0, null, 0);
        if (needed <= 0) return null;
        // More may be open by the time it is filled in.
        const fds = allocator.alloc(FdInfo, @as(usize, @intCast(needed)) / @sizeOf(FdInfo) + 64) catch return null;
        defer allocator.free(fds);
        const filled = proc_pidinfo(@intCast(pid), PROC_PIDLISTFDS, 0, fds.ptr, @intCast(fds.len * @sizeOf(FdInfo)));
        if (filled <= 0) return null;
        var unread = false;
        for (fds[0..@min(fds.len, @as(usize, @intCast(filled)) / @sizeOf(FdInfo))]) |entry| {
            if (entry.kind != PROX_FDTYPE_SOCKET) continue;
            var info: SocketInfo = undefined;
            if (proc_pidfdinfo(@intCast(pid), entry.fd, PROC_PIDFDSOCKETINFO, &info, @sizeOf(SocketInfo)) != @sizeOf(SocketInfo)) {
                unread = true;
                continue;
            }
            if (info.int(SocketInfo.KIND) != SOCKINFO_TCP or info.port(SocketInfo.LOCAL_PORT) != port) continue;
            if (info.bytes[SocketInfo.IP_VERSION] & INI_IPV4 == 0 or info.int(SocketInfo.LOCAL_ADDRESS) != LOOPBACK) continue;
            if (remote_port) |remote| {
                // Another program can use the same port at another address.
                if (info.port(SocketInfo.REMOTE_PORT) == remote and info.int(SocketInfo.REMOTE_ADDRESS) == LOOPBACK) return true;
            } else if (info.int(SocketInfo.STATE) == TSI_S_LISTEN) return true;
        }
        return if (unread) null else false;
    }
};

const windows = struct {
    const HANDLE = std.os.windows.HANDLE;
    const BOOL = std.os.windows.BOOL;
    const AF_INET = 2;
    const TCP_TABLE_OWNER_PID_ALL = 5;
    const ERROR_INSUFFICIENT_BUFFER = 122;
    const STATE_LISTEN = 2;
    const STATE_ESTABLISHED = 5;
    const STATE_TIME_WAIT = 11;
    const PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    const SYNCHRONIZE = 0x00100000;
    const WAIT_OBJECT_0 = 0;
    const WAIT_TIMEOUT = 258;

    /// MIB_TCPROW_OWNER_PID. Addresses and ports are in network byte order.
    const Row = extern struct {
        state: u32,
        local_address: u32,
        local_port: u32,
        remote_address: u32,
        remote_port: u32,
        pid: u32,

        const LOOPBACK: u32 = @bitCast([4]u8{ 127, 0, 0, 1 });

        /// Whether it could receive what is sent to 127.0.0.1:`port`.
        fn isOn(self: Row, port: u16) bool {
            return std.mem.bigToNative(u16, @truncate(self.local_port)) == port and
                (self.local_address == LOOPBACK or self.local_address == 0);
        }
    };

    extern "iphlpapi" fn GetExtendedTcpTable(table: ?*anyopaque, size: *u32, order: BOOL, family: u32, class: c_int, reserved: u32) callconv(.winapi) u32;
    extern "kernel32" fn OpenProcess(access: u32, inherit: BOOL, pid: u32) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn WaitForSingleObject(process: HANDLE, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn GetProcessTimes(process: HANDLE, creation: *u64, exit: *u64, kernel: *u64, user: *u64) callconv(.winapi) BOOL;
    extern "kernel32" fn IsProcessInJob(process: HANDLE, job: ?HANDLE, result: *BOOL) callconv(.winapi) BOOL;

    fn startTime(pid: u32) StartTime {
        // It calls a pid that no process has an invalid parameter.
        const process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, .FALSE, pid) orelse
            return if (std.os.windows.GetLastError() == .INVALID_PARAMETER) .ended else .unknown;
        defer std.os.windows.CloseHandle(process);
        // Its exit code could be the very number that means "still running".
        switch (WaitForSingleObject(process, 0)) {
            WAIT_TIMEOUT => {},
            WAIT_OBJECT_0 => return .ended,
            else => return .unknown,
        }
        var times: [4]u64 align(8) = @splat(0);
        if (GetProcessTimes(process, &times[0], &times[1], &times[2], &times[3]) == .FALSE) return .unknown;
        return .{ .at = times[0] };
    }

    /// Everything the child started is in its job, and nothing else is.
    fn findListener(child: *const platform_process.OwnedChild, port: u16) ?u32 {
        const job = child.job orelse return null;
        const rows = tableAlloc() orelse return null;
        defer std.heap.page_allocator.free(rows);
        var found: ?u32 = null;
        for (rows) |row| {
            if (row.state != STATE_LISTEN or !row.isOn(port)) continue;
            if (found != null) return null;
            found = row.pid;
        }
        const pid = found orelse return null;
        const process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, .FALSE, pid) orelse return null;
        defer std.os.windows.CloseHandle(process);
        var in_job: BOOL = .FALSE;
        if (IsProcessInJob(process, job, &in_job) == .FALSE or in_job == .FALSE) return null;
        return pid;
    }

    /// Windows lets two programs share a port, so nobody else may have
    /// anything on it. Zig does not know the address of this end here.
    fn connectionHolder(pid: u32, _: u16, port: u16) Holder {
        const rows = tableAlloc() orelse return .unknown;
        defer std.heap.page_allocator.free(rows);
        var connected = false;
        for (rows) |row| {
            // No process has a closed connection any more.
            if (!row.isOn(port) or row.state == STATE_TIME_WAIT or row.pid == 0) continue;
            if (row.pid != pid) return .other;
            if (row.state == STATE_ESTABLISHED and row.remote_address == Row.LOOPBACK) connected = true;
        }
        return if (connected) .server else .unknown;
    }

    fn portIsTaken(pid: u32, port: u16) bool {
        return windows.connectionHolder(pid, 0, port) == .other;
    }

    fn tableAlloc() ?[]Row {
        const allocator = std.heap.page_allocator;
        var size: u32 = 64 * 1024;
        for (0..6) |_| {
            const buffer = allocator.alignedAlloc(u8, .of(u32), size) catch return null;
            defer allocator.free(buffer);
            const buffer_len = size;
            switch (GetExtendedTcpTable(buffer.ptr, &size, .FALSE, AF_INET, TCP_TABLE_OWNER_PID_ALL, 0)) {
                0 => {
                    const count = std.mem.readInt(u32, buffer[0..4], .little);
                    const rows: [*]align(4) const Row = @ptrCast(@alignCast(buffer.ptr + 4));
                    return allocator.dupe(Row, rows[0..@min(count, (buffer_len - 4) / @sizeOf(Row))]) catch null;
                },
                // It grew; leave some room for more.
                ERROR_INSUFFICIENT_BUFFER => size += 4096,
                else => return null,
            }
        }
        return null;
    }
};

const testing = std.testing;

test "the connection table is read as the kernel writes it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const listening = linux.parseRow("   0: 0100007F:B927 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 71191760 1 0000000000000000 100 0 0 10 0").?;
    try testing.expectEqual(linux.Row{ .local_address = 0x0100007F, .local_port = 0xB927, .remote_address = 0, .remote_port = 0, .state = 0x0A, .inode = 71191760 }, listening);
    const connected = linux.parseRow("  12: 0100007F:B927 0200007F:D431 01 00000000:00000000 00:00000000 00000000  1000        0 71191761 1 0000000000000000 20 4 30 10 -1").?;
    try testing.expectEqual(linux.Row{ .local_address = 0x0100007F, .local_port = 0xB927, .remote_address = 0x0200007F, .remote_port = 0xD431, .state = 0x01, .inode = 71191761 }, connected);
    try testing.expect(linux.parseRow("  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode") == null);
    try testing.expect(linux.parseRow("   0: 0100007F:B927 00000000:0000 0A") == null);
    try testing.expect(linux.parseRow("") == null);
}

const TestListener = struct {
    server: std.Io.net.Server,

    fn init(inherited: bool) !TestListener {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var server = try address.listen(testing.io, .{});
        errdefer server.deinit(testing.io);
        if (inherited and std.c.fcntl(server.socket.handle, std.c.F.SETFD, @as(c_int, 0)) != 0) return error.Unexpected;
        return .{ .server = server };
    }
    fn port(self: *const TestListener) u16 {
        return self.server.socket.address.getPort();
    }
};

fn testChild(script: []const u8) !platform_process.OwnedChild {
    return platform_process.spawn(testing.allocator, testing.io, .{ .argv = &.{ "sh", "-c", script }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
}

/// Waits for the child to have got as far as its script.
fn findSoon(child: *const platform_process.OwnedChild, port: u16) ?Process {
    for (0..200) |_| {
        if (findListener(child, port)) |found| return found;
        platform_runtime.sleepMillis(10);
    }
    return null;
}

test "the listener is found in the child or behind its launchers, and nowhere else" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // Only this process listens, and it is no child of its own child.
    var mine = try TestListener.init(false);
    defer mine.server.deinit(testing.io);
    var plain = try testChild("exec sleep 60");
    defer plain.kill(testing.io);
    try testing.expect(findListener(&plain, mine.port()) == null);
    try testing.expect(findListener(&plain, 1) == null);

    // The child has the port too.
    var shared = try TestListener.init(true);
    defer shared.server.deinit(testing.io);
    const fd = shared.server.socket.handle;
    var direct = try testChild("exec sleep 60");
    defer direct.kill(testing.io);
    try testing.expectEqual(direct.processId().?, findSoon(&direct, shared.port()).?.pid);

    // Launchers that do not hold it stay in front of the one that does.
    const script = try testing.allocator.print("(sh -c 'sleep 60; :' ; :) & exec {d}>&-; wait", .{fd});
    defer testing.allocator.free(script);
    var launcher = try testChild(script);
    defer launcher.kill(testing.io);
    const behind = blk: {
        for (0..200) |_| {
            if (findListener(&launcher, shared.port())) |found| if (found.pid != launcher.processId().?) break :blk found;
            platform_runtime.sleepMillis(10);
        }
        return error.NotFound;
    };
    try testing.expect(behind.isRunning());
    launcher.kill(testing.io);
    // It is told to end too, but nobody waits for it.
    for (0..500) |_| {
        if (!behind.isRunning()) break;
        platform_runtime.sleepMillis(10);
    }
    try testing.expect(!behind.isRunning());
    try testing.expect(!(Process{ .pid = direct.processId().?, .started = 1 }).isRunning());
}

test "only the process that accepted a connection is its holder" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var listener = try TestListener.init(false);
    defer listener.server.deinit(testing.io);
    const own_pid: u32 = @intCast(std.c.getpid());
    const own: Process = .{ .pid = own_pid, .started = linux.startTime(own_pid).at };
    var other_child = try testChild("exec sleep 60");
    defer other_child.kill(testing.io);
    const other: Process = .{ .pid = other_child.processId().?, .started = linux.startTime(other_child.processId().?).at };

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", listener.port());
    const stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    const local_port = stream.socket.address.getPort();
    // Nobody has it before it is accepted.
    try testing.expectEqual(Holder.unknown, connectionHolder(own, local_port, listener.port(), .after(30)));
    const accepted = try listener.server.accept(testing.io);
    defer accepted.close(testing.io);
    try testing.expectEqual(Holder.server, connectionHolder(own, local_port, listener.port(), .after(5_000)));
    try testing.expectEqual(Holder.other, connectionHolder(other, local_port, listener.port(), .after(5_000)));
    try testing.expectEqual(Holder.unknown, connectionHolder(own, 1, listener.port(), .after(30)));
    try testing.expect(!portIsTaken(own, listener.port()));
    try testing.expect(portIsTaken(other, listener.port()));
    // The same number, but not the same process.
    try testing.expectEqual(Holder.other, connectionHolder(.{ .pid = own.pid, .started = own.started + 1 }, local_port, listener.port(), .after(5_000)));
}

test "whoever waits for an answer still holds its connection" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var listener = try TestListener.init(false);
    defer listener.server.deinit(testing.io);
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", listener.port());
    const stream = try address.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    const from = stream.socket.address.getPort();
    const accepted = try listener.server.accept(testing.io);
    defer accepted.close(testing.io);
    const socket = clientSocket(from, listener.port()).?;
    try testing.expectEqual(Holds.yes, holdsSocket(@intCast(std.c.getpid()), socket));
    // It has said all it has to say.
    try testing.expectEqual(0, std.c.shutdown(stream.socket.handle, std.posix.SHUT.WR));
    try testing.expectEqual(socket, clientSocket(from, listener.port()).?);
}

/// Leaves this process without a free file handle until it is put back.
pub const NoFreeHandles = struct {
    before: std.posix.rlimit,

    pub fn begin() !NoFreeHandles {
        const before = try std.posix.getrlimit(.NOFILE);
        try std.posix.setrlimit(.NOFILE, .{ .cur = 0, .max = before.max });
        return .{ .before = before };
    }
    pub fn end(self: NoFreeHandles) void {
        std.posix.setrlimit(.NOFILE, self.before) catch @panic("cannot restore the limit of file handles");
    }
};

test "a process that cannot be asked about has not ended, and is not recognised" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    defer test_holder = null;
    var listener = try TestListener.init(false);
    defer listener.server.deinit(testing.io);
    const port = listener.port();
    const own = identify(@intCast(std.c.getpid())).?;
    const stream = try connectFrom(try std.Io.net.IpAddress.parse("127.0.0.1", 0), port);
    defer stream.close(testing.io);
    const accepted = try listener.server.accept(testing.io);
    defer accepted.close(testing.io);
    const local_port = accepted.socket.address.getPort();

    {
        const handles = try NoFreeHandles.begin();
        defer handles.end();
        try testing.expect(own.isRunning());
        try testing.expect(!portIsTaken(own, port));
        try testing.expectEqual(Holder.unknown, connectionHolder(own, local_port, port, .after(30)));
        // Only a clear yes is one, whatever the table of connections said.
        test_holder = .server;
        try testing.expectEqual(Holder.unknown, connectionHolder(own, local_port, port, .after(30)));
        test_holder = null;
        // A new Codex is not noted without knowing which process it is.
        try testing.expect(identify(own.pid) == null);
    }
    try testing.expectEqual(Holder.server, connectionHolder(own, local_port, port, .after(5_000)));

    // What has ended is still seen to have, before and after it is reaped.
    var child = try testChild("exec sleep 60");
    const ended = identify(child.processId().?).?;
    _ = std.c.kill(@intCast(ended.pid), .KILL);
    for (0..500) |_| {
        if (!ended.isRunning()) break;
        platform_runtime.sleepMillis(10);
    }
    try testing.expect(!ended.isRunning());
    child.kill(testing.io);
    try testing.expect(!ended.isRunning());
    try testing.expect(portIsTaken(ended, port));
    try testing.expectEqual(Holder.other, connectionHolder(ended, local_port, port, .after(30)));
}

test "a connection from the same port at another address is not taken for ours" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var listener = try TestListener.init(false);
    defer listener.server.deinit(testing.io);
    const own = identify(@intCast(std.c.getpid())).?;

    // Someone else's connection, accepted and held by the server.
    const elsewhere = try std.Io.net.IpAddress.parse("127.0.0.2", 0);
    const theirs = try connectFrom(elsewhere, listener.port());
    defer theirs.close(testing.io);
    const theirs_accepted = try listener.server.accept(testing.io);
    defer theirs_accepted.close(testing.io);
    const local_port = theirs_accepted.socket.address.getPort();
    try testing.expectEqual(Holder.unknown, connectionHolder(own, local_port, listener.port(), .after(30)));

    // Ours from the same port, which nobody has accepted yet.
    const ours = try connectFrom(try std.Io.net.IpAddress.parse("127.0.0.1", local_port), listener.port());
    defer ours.close(testing.io);
    try testing.expectEqual(Holder.unknown, connectionHolder(own, local_port, listener.port(), .after(30)));
    const ours_accepted = try listener.server.accept(testing.io);
    defer ours_accepted.close(testing.io);
    try testing.expectEqual(Holder.server, connectionHolder(own, local_port, listener.port(), .after(5_000)));
}

/// Connects to 127.0.0.1:`port` from the given address.
fn connectFrom(from: std.Io.net.IpAddress, port: u16) !std.Io.net.Stream {
    const fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
    if (fd < 0) return error.Unexpected;
    errdefer _ = std.c.close(fd);
    const local: std.posix.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, from.getPort()), .addr = @bitCast(from.ip4.bytes) };
    const remote: std.posix.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = linux.LOOPBACK };
    if (std.c.bind(fd, @ptrCast(&local), @sizeOf(@TypeOf(local))) != 0) return error.Unexpected;
    if (std.c.connect(fd, @ptrCast(&remote), @sizeOf(@TypeOf(remote))) != 0) return error.Unexpected;
    return .{ .socket = .{ .handle = fd, .address = from } };
}
