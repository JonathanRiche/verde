//! Files a process got from whatever started it, besides stdin, stdout and
//! stderr. A build script's lock file is one: it stays locked for as long as
//! any process has it open, and the daemon and the servers it starts run on
//! long after the script.
//!
//! Everything Verde opens itself is close-on-exec, so a file without that mark
//! came from outside.

const std = @import("std");
const builtin = @import("builtin");

const Handling = enum {
    /// For the daemon: it is given nothing this way.
    close,
    /// For a test that runs a daemon in its own process: only its children
    /// don't get them.
    keep_from_children,
};

/// Call before the process starts threads or children.
pub fn handle(handling: Handling) void {
    if (comptime builtin.os.tag == .windows) return;
    var found: [1024]std.c.fd_t = undefined;
    for (open(&found)) |fd| {
        if (fd <= std.posix.STDERR_FILENO) continue;
        const flags = std.c.fcntl(fd, std.c.F.GETFD, @as(c_int, 0));
        if (flags < 0 or flags & std.c.FD_CLOEXEC != 0) continue;
        switch (handling) {
            .close => _ = std.c.close(fd),
            .keep_from_children => _ = std.c.fcntl(fd, std.c.F.SETFD, flags | std.c.FD_CLOEXEC),
        }
    }
}

/// `/dev/fd` lists this process's own open files on Linux and macOS.
fn open(buffer: []std.c.fd_t) []const std.c.fd_t {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var count: usize = 0;
    listed: {
        var dir = std.Io.Dir.openDirAbsolute(io, "/dev/fd", .{ .iterate = true }) catch break :listed;
        defer dir.close(io);
        var entries = dir.iterate();
        while (count < buffer.len) : (count += 1) {
            const entry = (entries.next(io) catch break) orelse break;
            buffer[count] = std.fmt.parseInt(std.c.fd_t, entry.name, 10) catch -1;
        }
        return buffer[0..count];
    }
    for (buffer, 0..) |*fd, number| fd.* = @intCast(number);
    return buffer;
}

extern "c" fn dup(fd: std.c.fd_t) std.c.fd_t;

test "a file from outside is closed or kept from children, Verde's own stay" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const flagsOf = struct {
        fn of(fd: std.c.fd_t) c_int {
            return std.c.fcntl(fd, std.c.F.GETFD, @as(c_int, 0));
        }
    }.of;
    const own = std.c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    try std.testing.expect(own > 2);
    defer _ = std.c.close(own);
    // `dup` drops the mark, as for a file that a shell opened.
    const outside = dup(own);
    defer _ = std.c.close(outside);
    try std.testing.expect(flagsOf(outside) == 0);
    handle(.keep_from_children);
    try std.testing.expect(flagsOf(outside) == std.c.FD_CLOEXEC and flagsOf(own) == std.c.FD_CLOEXEC);
}
