//! Local daemon policy, persistence and launch for OSC 7577.
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("program_resume.zig");
const env = @import("../platform/env.zig");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.program_resume);

pub const supported = builtin.os.tag == .linux or builtin.os.tag == .macos;
const max_age = 14 * std.time.s_per_day;

fn remoteLauncher(command: []const u8) bool {
    const name = std.fs.path.basename(command);
    for ([_][]const u8{ "ssh", "mosh", "mosh-client", "et", "autossh", "docker", "podman", "nerdctl", "kubectl", "distrobox", "toolbox", "lxc", "incus", "devcontainer", "vagrant", "gcloud", "az", "aws" }) |launcher| {
        if (std.mem.eql(u8, name, launcher)) return true;
    }
    return false;
}

pub fn eligible(targeted: bool, managed: bool, uid: u32, command: []const u8) bool {
    return supported and !targeted and !managed and uid != 0 and !remoteLauncher(command);
}

const Process = struct { parent: u32, start: u64 };

// Darwin PROC_PIDT_SHORTBSDINFO, from sys/proc_info.h.
const ShortInfo = extern struct {
    pid: u32,
    parent: u32,
    pgid: u32,
    status: u32,
    comm: [16]u8,
    flags: u32,
    uid: u32,
    gid: u32,
    ruid: u32,
    rgid: u32,
    svuid: u32,
    svgid: u32,
    reserved: u32,
};
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: *ShortInfo, size: c_int) c_int;

fn process(pid: u32) ?Process {
    if (pid == 0 or pid > std.math.maxInt(i32)) return null;
    if (builtin.os.tag == .macos) {
        var info: ShortInfo = undefined;
        if (proc_pidinfo(@intCast(pid), 13, 0, &info, @sizeOf(ShortInfo)) != @sizeOf(ShortInfo) or
            info.uid != std.c.geteuid() or info.status == 5) return null;
        return .{ .parent = info.parent, .start = 0 };
    }
    if (builtin.os.tag != .linux) return null;
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch return null;
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0) catch return null;
    defer _ = std.c.close(fd);
    var buf: [1024]u8 = undefined;
    const len = std.c.read(fd, &buf, buf.len);
    if (len <= 0) return null;
    const stat = buf[0..@intCast(len)];
    const end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[end + 1 ..], ' ');
    const state = fields.next() orelse return null;
    if (state[0] == 'Z' or state[0] == 'X') return null;
    const parent = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
    for (5..22) |_| _ = fields.next() orelse return null;
    return .{ .parent = parent, .start = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null };
}

fn ownerStart(pid: u32, root: usize) ?u64 {
    var current = pid;
    var start: u64 = 0;
    for (0..64) |depth| {
        const info = process(current) orelse return null;
        if (depth == 0) start = info.start;
        if (current == root) return start;
        current = info.parent;
    }
    return null;
}

pub const Stored = struct {
    v: u8 = 1,
    session_id: []const u8,
    project_id: []const u8,
    uid: u32,
    start: u64,
    record: protocol.Record,
};

pub fn fileName(id: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(id, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn directory(io: std.Io, pref: []const u8) !std.Io.Dir {
    if (pref.len == 0) return error.NoPreferences;
    var base = try std.Io.Dir.cwd().openDir(io, pref, .{});
    defer base.close(io);
    const mode: std.Io.File.Permissions = @fromBackingInt(0o700);
    base.createDir(io, "program-resume", mode) catch |err| if (err != error.PathAlreadyExists) return err;
    var dir = try base.openDir(io, "program-resume", .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io);
    try dir.setPermissions(io, mode);
    return dir;
}

pub fn forget(pref: []const u8, id: []const u8) void {
    if (!supported or pref.len == 0) return;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var base = std.Io.Dir.cwd().openDir(io, pref, .{}) catch return;
    defer base.close(io);
    var dir = base.openDir(io, "program-resume", .{ .follow_symlinks = false }) catch return;
    defer dir.close(io);
    remove(dir, io, id) catch |err| log.warn("forget failed: {s}", .{@errorName(err)});
}

fn remove(dir: std.Io.Dir, io: std.Io, id: []const u8) !void {
    dir.deleteFile(io, &fileName(id)) catch |err| if (err != error.FileNotFound) return err;
}

fn save(a: Allocator, io: std.Io, dir: std.Io.Dir, stored: Stored) !void {
    const data = try std.json.Stringify.valueAlloc(a, stored, .{});
    defer a.free(data);
    var file = try dir.createFileAtomic(io, &fileName(stored.session_id), .{ .replace = true, .permissions = @fromBackingInt(0o600) });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data);
    try file.file.sync(io);
    try file.replace(io);
}

pub const Pane = struct {
    dir: std.Io.Dir,
    token: [64]u8,
    tracker: protocol.Tracker = .{},
    owner: ?struct { pid: u32, start: u64 } = null,
    next_check: i64 = 0,
    missing_since: ?i64 = null,

    pub fn init(pref: []const u8) !Pane {
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        return .{ .token = try protocol.generateToken(io), .dir = try directory(io, pref) };
    }

    pub fn deinit(self: *Pane, a: Allocator) void {
        var threaded = std.Io.Threaded.init_single_threaded;
        self.dir.close(threaded.io());
        self.tracker.deinit(a);
    }

    pub fn clear(self: *Pane, id: []const u8) void {
        var threaded = std.Io.Threaded.init_single_threaded;
        remove(self.dir, threaded.io(), id) catch |err| {
            log.warn("clear failed: {s}", .{@errorName(err)});
            return;
        };
        self.owner = null;
        self.missing_since = null;
    }

    pub fn observe(self: *Pane, a: Allocator, bytes: []const u8, now: i64, session: anytype) void {
        self.tracker.feed(a, bytes, &self.token, now);
        while (self.tracker.takeReport()) |value| {
            var report = value;
            defer report.deinit(a);
            switch (report) {
                .clear => |item| if (self.owner != null and self.owner.?.pid == item.pid) self.clear(session.session_id),
                .record => |record| {
                    const start = ownerStart(record.pid, session.child_pid) orelse {
                        if (self.owner != null and self.owner.?.pid == record.pid) self.clear(session.session_id);
                        continue;
                    };
                    var threaded = std.Io.Threaded.init_single_threaded;
                    save(a, threaded.io(), self.dir, .{
                        .session_id = session.session_id,
                        .project_id = session.project_id,
                        .uid = std.c.geteuid(),
                        .start = start,
                        .record = record,
                    }) catch |err| {
                        log.warn("save failed: {s}", .{@errorName(err)});
                        self.clear(session.session_id);
                        continue;
                    };
                    self.owner = .{ .pid = record.pid, .start = start };
                    self.missing_since = null;
                },
            }
        }
    }

    pub fn tick(self: *Pane, id: []const u8, now: i64) void {
        const owner = self.owner orelse return;
        if (now < self.next_check) return;
        self.next_check = now + 1000;
        if (process(owner.pid)) |info| {
            if (info.start == owner.start) {
                self.missing_since = null;
                return;
            }
        }
        const since = self.missing_since orelse now;
        self.missing_since = since;
        if (now - since >= 2000) self.clear(id);
    }

    /// All launch data is prepared before forkpty, in the caller's scratch arena.
    pub fn load(self: *Pane, arena: Allocator, id: []const u8, project: []const u8, cwd: []const u8, now: i64) !?Launch {
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        const data = self.dir.readFileAlloc(io, &fileName(id), arena, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        const stored = try std.json.parseFromSliceLeaky(Stored, arena, data, .{});
        if (stored.v != 1 or stored.uid != std.c.geteuid() or stored.uid == 0 or
            !std.mem.eql(u8, stored.session_id, id) or !std.mem.eql(u8, stored.project_id, project)) return error.IdentityMismatch;
        return try prepare(arena, io, stored.record, cwd, now);
    }
};

pub const Launch = struct {
    executable: [:0]const u8,
    argv: [64:null]?[*:0]const u8 = @splat(null),
    cwd: [:0]const u8,
    notice: []const u8,

    /// Run the saved argv in the foreground process group. Only the grandchild
    /// changes directory, so the regular pane command retains its original cwd.
    pub fn supervise(self: *const Launch) void {
        for ([_]std.posix.SIG{ .HUP, .TERM, .PIPE, .CHLD }) |sig| disposition(sig, false);
        const empty = std.posix.sigemptyset();
        std.posix.sigprocmask(std.c.SIG.SETMASK, &empty, null);
        const signals = [_]std.posix.SIG{ .INT, .QUIT, .TSTP };
        for (signals) |sig| disposition(sig, true);
        defer for (signals) |sig| disposition(sig, false);
        const pid = std.c.fork();
        if (pid < 0) return;
        if (pid == 0) {
            for (signals) |sig| disposition(sig, false);
            if (std.c.chdir(self.cwd.ptr) == 0) _ = std.c.execve(self.executable.ptr, &self.argv, std.c.environ);
            std.c._exit(127);
        }
        var status: c_int = 0;
        while (std.c.waitpid(pid, &status, 0) < 0) {
            if (std.c._errno().* != @backingInt(std.c.E.INTR)) break;
        }
    }
};

fn disposition(sig: std.posix.SIG, ignore: bool) void {
    var action: std.posix.Sigaction = std.mem.zeroes(std.posix.Sigaction);
    action.handler.handler = if (ignore) @ptrFromInt(1) else null;
    action.mask = std.posix.sigemptyset();
    std.posix.sigaction(sig, &action, null);
}

fn prepare(arena: Allocator, io: std.Io, record: protocol.Record, fallback: []const u8, now: i64) !Launch {
    try record.validate();
    if (record.time < now - max_age or record.time > now + 60) return error.Expired;
    if (remoteLauncher(record.argv[0])) return error.RemoteLauncher;
    const cwd = if (record.cwd) |path| @as([]const u8, path) else try std.Io.Dir.cwd().realPathFileAlloc(io, fallback, arena);
    if ((try std.Io.Dir.cwd().statFile(io, cwd, .{})).kind != .directory) return error.NotDir;
    var map = try env.buildAugmentedEnvMap(arena);
    defer map.deinit();
    const resolved = try env.resolveExecutableInEnvMapAlloc(arena, &map, record.argv[0]);
    if (!std.fs.path.isAbsolute(resolved) or (try std.Io.Dir.cwd().statFile(io, resolved, .{})).kind != .file) return error.InvalidExecutable;
    var launch: Launch = .{
        .executable = try arena.dupeSentinel(u8, resolved, 0),
        .cwd = try arena.dupeSentinel(u8, cwd, 0),
        .notice = try notice(arena, record.argv, cwd),
    };
    for (record.argv, 0..) |arg, i| launch.argv[i] = (try arena.dupeSentinel(u8, arg, 0)).ptr;
    return launch;
}

fn notice(a: Allocator, args: []const []const u8, cwd: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try out.writer.writeAll("\r\n[Verde] Resuming:");
    for (args) |arg| {
        try out.writer.writeByte(' ');
        try quote(&out.writer, arg);
    }
    try out.writer.writeAll(" in ");
    try quote(&out.writer, cwd);
    try out.writer.writeAll("\r\n");
    return out.toOwnedSlice();
}

fn quote(w: *std.Io.Writer, text: []const u8) !void {
    const quoted = text.len == 0 or std.mem.indexOfAny(u8, text, " \"") != null;
    if (quoted) try w.writeByte('"');
    for (text) |byte| switch (byte) {
        '"', '\\' => {
            try w.writeByte('\\');
            try w.writeByte(byte);
        },
        0x20...0x21, 0x23...0x5b, 0x5d...0x7e => try w.writeByte(byte),
        else => try w.print("\\x{x:0>2}", .{byte}),
    };
    if (quoted) try w.writeByte('"');
}

const testing = std.testing;

test "program_resume only local unprivileged shell and program panes" {
    if (!supported) return error.SkipZigTest;
    try testing.expect(eligible(false, false, 1000, "/bin/bash"));
    try testing.expect(!eligible(true, false, 1000, "sh"));
    try testing.expect(!eligible(false, true, 1000, "sh"));
    try testing.expect(!eligible(false, false, 0, "sh"));
    for ([_][]const u8{ "/usr/bin/ssh", "mosh", "docker", "/bin/podman", "kubectl", "distrobox", "devcontainer" }) |command| {
        try testing.expect(!eligible(false, false, 1000, command));
    }
}

test "program_resume owner must be in the child tree" {
    if (!supported) return error.SkipZigTest;
    const pid: u32 = @intCast(std.c.getpid());
    const info = process(pid).?;
    if (builtin.os.tag == .linux) try testing.expect(info.start != 0);
    try testing.expectEqual(info.start, ownerStart(pid, pid).?);
    try testing.expectEqual(info.start, ownerStart(pid, info.parent).?);
    try testing.expect(ownerStart(info.parent, pid) == null);
    try testing.expect(ownerStart(0, pid) == null);
}

test "program_resume notice quotes and escapes terminal and bidi controls" {
    const text = try notice(testing.allocator, &.{ "cmd", "two words", "\x1b\n", "\u{202e}", "", "\"\\" }, "/tmp/a b");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("\r\n[Verde] Resuming: cmd \"two words\" \\x1b\\x0a \\xe2\\x80\\xae \"\" \"\\\"\\\\\" in \"/tmp/a b\"\r\n", text);
}

test "program_resume private persistence, validation and stale owner grace" {
    if (!supported or std.c.geteuid() == 0) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const pref = path[0..try tmp.dir.realPath(testing.io, &path)];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pane = try Pane.init(pref);
    defer pane.deinit(a);
    const record = try protocol.Record.deserialize(a,
        \\{"v":1,"pid":42,"time":100,"argv":["sh","-i"],"cwd":"/tmp"}
    );
    try save(a, testing.io, pane.dir, .{ .record = record, .session_id = "a/b", .project_id = "p", .uid = std.c.geteuid(), .start = 12 });
    try testing.expectError(error.IdentityMismatch, pane.load(a, "a/b", "other", "/", 100));
    try testing.expectError(error.Expired, pane.load(a, "a/b", "p", "/", 101 + max_age));
    const launch = (try pane.load(a, "a/b", "p", "/", 100)).?;
    try testing.expectEqualStrings("/tmp", launch.cwd);
    try testing.expectEqualStrings("sh", std.mem.span(launch.argv[0].?));
    try testing.expectEqualStrings("-i", std.mem.span(launch.argv[1].?));
    var bad = record;
    bad.cwd = try a.dupe(u8, "/dev/null");
    try testing.expectError(error.NotDir, prepare(a, testing.io, bad, "/", 100));
    bad.cwd = null;
    bad.argv[0] = try a.dupe(u8, "/no/such/verde-executable");
    try testing.expectError(error.FileNotFound, prepare(a, testing.io, bad, "/", 100));
    pane.owner = .{ .pid = @intCast(std.c.getpid()), .start = std.math.maxInt(u64) };
    pane.tick("a/b", 100);
    pane.tick("a/b", 1100);
    try testing.expect(pane.owner != null);
    pane.tick("a/b", 2100);
    try testing.expect(pane.owner == null);
    try testing.expect(try pane.load(a, "a/b", "p", "/", 100) == null);
}
