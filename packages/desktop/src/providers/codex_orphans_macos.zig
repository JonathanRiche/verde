//! What `codex_orphans.zig` finds on macOS, which has no /proc: the guards of
//! `platform/daemon_guard.zig` whose daemon is gone. Each runs for as long as
//! its Codex does and has asked it to finish already. Nothing is ended here: a
//! command that Codex started may be in a group of its own and would go on.

const std = @import("std");
const builtin = @import("builtin");
const agent_origin = @import("../platform/agent_origin.zig");
const daemon_guard = @import("../platform/daemon_guard.zig");
const orphans = @import("codex_orphans.zig");
const log = std.log.scoped(.codex_orphans);

// libproc, part of libSystem. The layouts are those of sys/proc_info.h, the
// same on both architectures.
const PROC_PIDLISTFDS = 1;
const PROC_PIDTBSDINFO = 3;
const PROC_PIDFDVNODEPATHINFO = 2;
const PROX_FDTYPE_VNODE = 1;
const SZOMB = 5;

const Process = extern struct {
    flags: u32,
    status: u32,
    exit_status: u32,
    pid: u32,
    parent: u32,
    user: u32,
    ids: [6]u32,
    command: [16]u8,
    name: [32]u8,
    files: u32,
    group: u32,
    rest: [4]u32,
    start_seconds: u64,
    start_microseconds: u64,

    comptime {
        std.debug.assert(@sizeOf(Process) == 136 and @offsetOf(Process, "group") == 100 and @offsetOf(Process, "start_seconds") == 120);
    }
};
const OpenFile = extern struct { fd: i32, kind: u32 };
const FilePath = extern struct { info: [176]u8 align(8), path: [1024]u8 };

extern "c" fn proc_listallpids(buffer: ?*anyopaque, size: c_int) c_int;
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: ?*anyopaque, size: c_int) c_int;
extern "c" fn proc_pidfdinfo(pid: c_int, fd: c_int, flavor: c_int, buffer: ?*anyopaque, size: c_int) c_int;

/// Counts one as busy if the conversations it has open can be told, and adds
/// them to `held`. Any other counts as spared, and so does what can't be read.
pub fn look(allocator: std.mem.Allocator, held: ?*std.ArrayList([]const u8)) error{OutOfMemory}!orphans.ReapResult {
    var result: orphans.ReapResult = .{};
    const processes = try listAlloc(allocator) orelse {
        log.warn("processes not listed, so a Codex may be left behind", .{});
        return .{ .spared = 1 };
    };
    defer allocator.free(processes);
    const raw = try allocator.alloc(u8, agent_origin.DARWIN_ARGS_BYTES);
    defer allocator.free(raw);
    for (processes) |process| {
        if (builtin.is_test and process.pid != orphans.only_for_test) continue;
        if (!(isLeftGuard(process, raw) orelse {
            result.spared += 1;
            continue;
        })) continue;
        if (try conversationsOpen(allocator, processes, process.pid, held)) result.busy += 1 else result.spared += 1;
    }
    return result;
}

/// This user's processes that haven't ended. Null when they can't be told.
fn listAlloc(allocator: std.mem.Allocator) error{OutOfMemory}!?[]Process {
    const count = proc_listallpids(null, 0);
    if (count <= 0) return null;
    // More may have started by the time it is filled in.
    const pids = try allocator.alloc(c_int, @as(usize, @intCast(count)) + 512);
    defer allocator.free(pids);
    const filled = proc_listallpids(pids.ptr, @intCast(pids.len * @sizeOf(c_int)));
    if (filled <= 0 or filled >= pids.len) return null;
    var found: std.ArrayList(Process) = .empty;
    errdefer found.deinit(allocator);
    for (pids[0..@intCast(filled)]) |pid| {
        if (pid <= 0) continue;
        const process = read(pid) catch |err| switch (err) {
            error.NotThere => continue,
            error.Unread => {
                found.deinit(allocator);
                return null;
            },
        };
        if (process.user == std.c.getuid()) try found.append(allocator, process);
    }
    return try found.toOwnedSlice(allocator);
}

/// One that ended or is another user's isn't there.
fn read(pid: c_int) error{ NotThere, Unread }!Process {
    var process: Process = undefined;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &process, @sizeOf(Process)) != @sizeOf(Process)) return switch (lastError()) {
        .SRCH, .PERM => error.NotThere,
        else => error.Unread,
    };
    return if (process.status == SZOMB) error.NotThere else process;
}

fn lastError() std.c.E {
    return @fromBackingInt(@intCast(std.c._errno().*));
}

/// Null when it may be one but can't be read.
fn isLeftGuard(process: Process, raw: []u8) ?bool {
    var storage: [16][]const u8 = undefined;
    for (0..3) |attempt| {
        if (attempt != 0) @import("platform_runtime").sleepMillis(20);
        if (agent_origin.darwinArguments(process.pid, raw, &storage)) |args| {
            const command = daemon_guard.leftCommand(args, process.parent) orelse return false;
            return orphans.isVerdeAppServerArgs(command[1..]);
        }
        if (!std.mem.startsWith(u8, &process.name, "verde-daemon")) return false;
        const now = read(@intCast(process.pid)) catch return false;
        if (now.start_seconds != process.start_seconds or now.start_microseconds != process.start_microseconds) return false;
    }
    return null;
}

/// Whether Codex, which runs in the guard's own group, names at least one. False
/// as well when not all of its files can be read.
fn conversationsOpen(allocator: std.mem.Allocator, processes: []const Process, guard: u32, held: ?*std.ArrayList([]const u8)) error{OutOfMemory}!bool {
    var any = false;
    for (processes) |process| {
        if (process.group != guard) continue;
        const pid: c_int = @intCast(process.pid);
        const needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, null, 0);
        if (needed <= 0) if (lastError() == .SRCH) continue else return false;
        const files = try allocator.alloc(OpenFile, @as(usize, @intCast(needed)) / @sizeOf(OpenFile) + 64);
        defer allocator.free(files);
        const filled = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, files.ptr, @intCast(files.len * @sizeOf(OpenFile)));
        if (filled <= 0) if (lastError() == .SRCH) continue else return false;
        const count = @as(usize, @intCast(filled)) / @sizeOf(OpenFile);
        if (count >= files.len) return false;
        for (files[0..count]) |file| {
            if (file.kind != PROX_FDTYPE_VNODE) continue;
            var info: FilePath = undefined;
            if (proc_pidfdinfo(pid, file.fd, PROC_PIDFDVNODEPATHINFO, &info, @sizeOf(FilePath)) != @sizeOf(FilePath)) switch (lastError()) {
                // Closed or removed since.
                .BADF, .NOENT, .SRCH => continue,
                else => return false,
            };
            const thread = orphans.lockedThread(std.mem.sliceTo(&info.path, 0)) orelse continue;
            any = true;
            const names = held orelse continue;
            // What Codex starts can have the same file open.
            for (names.items) |known| {
                if (std.mem.eql(u8, known, thread)) break;
            } else try names.append(allocator, try allocator.dupe(u8, thread));
        }
    }
    return any;
}

test "a Codex whose daemon is gone counts as left behind, with what it has open" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const platform_process = @import("../platform/process.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var own_number: [16]u8 = undefined;
    const own = try std.fmt.bufPrint(&own_number, "{d}", .{std.c.getpid()});
    for ([_]struct { daemon: []const u8, script: []const u8, expected: orphans.ReapResult }{
        .{ .daemon = "999999999", .script = "exec 9>thread-writer-locks/x-kid.lock\n", .expected = .{ .busy = 1 } },
        .{ .daemon = "999999999", .script = "", .expected = .{ .spared = 1 } },
        // Its daemon runs: this process.
        .{ .daemon = own, .script = "exec 9>thread-writer-locks/x-kid.lock\n", .expected = .{} },
    }) |case| {
        tmp.dir.deleteFile(std.testing.io, "up") catch {};
        try tmp.dir.createDirPath(std.testing.io, "thread-writer-locks");
        const script = try std.fmt.allocPrint(allocator, "{s}echo > up\nwhile :; do sleep 0.1; done\n", .{case.script});
        defer allocator.free(script);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = daemon_guard.COMMAND, .data = script });
        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        var child = try platform_process.spawn(allocator, threaded.io(), .{
            .argv = &.{ "/bin/sh", daemon_guard.COMMAND, case.daemon, "/usr/bin/codex", "app-server", "--listen", "ws://127.0.0.1:0" },
            .cwd = .{ .path = root },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer {
            orphans.only_for_test = null;
            child.kill(threaded.io());
        }
        for (0..500) |_| {
            if (tmp.dir.access(std.testing.io, "up", .{})) |_| break else |_| @import("platform_runtime").sleepMillis(10);
        } else return error.NotStarted;
        orphans.only_for_test = child.processId().?;
        var held: std.ArrayList([]const u8) = .empty;
        defer held.deinit(allocator);
        defer for (held.items) |name| allocator.free(name);
        try std.testing.expectEqual(case.expected, try look(allocator, &held));
        try std.testing.expectEqual(case.expected.busy, held.items.len);
        if (held.items.len != 0) try std.testing.expectEqualStrings("x-kid", held.items[0]);
    }
}
