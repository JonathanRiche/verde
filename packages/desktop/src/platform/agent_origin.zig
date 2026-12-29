//! Whether this CLI process was started by an agent rather than a person.
//!
//! A best guess, used only to hold an agent's CLI calls to the rules its MCP
//! calls already follow (daemon/approval_policy.zig). Two signs:
//!
//! - An agent CLI among the parent processes, up to the Verde daemon or
//!   desktop: what started those did not start this command.
//! - `ENV_NAME`, which Verde sets on the providers it runs for a chat turn
//!   and removes from everything else it starts. It counts when the parent
//!   processes lead to the Verde daemon, or when stdin is no terminal. A
//!   person can inherit it, in a tmux or terminal window an agent opened, and
//!   a person at a prompt must not be taken for an agent.
//!
//! When neither can be read the answer is "a person". So this misses:
//! - an agent that calls Verde's sockets itself, or clears the variable and
//!   leaves its own process tree (`env -u`, `setsid`, `systemd-run`, cron, a
//!   detached tmux session, `ssh` back to this machine);
//! - an agent that types the command into a terminal pane, for example with
//!   Verde's own terminal tools: that shell is a person's;
//! - on Windows, an agent CLI that runs as `node.exe` in a terminal, where
//!   only the executable's name is read;
//! - an agent CLI not in `AGENTS` that Verde did not start.
//! And it takes a person for an agent when they run the command from inside an
//! agent CLI, such as with Claude Code's `!`.
//!
//! `ACCESS_ENV` and `CONVERSATION_ENV` say what level the turn has that a command
//! comes from. They are a best guess too, and only ever give a command less.

const std = @import("std");
const builtin = @import("builtin");
const agent_runs = @import("agent_runs.zig");

/// Its value says which Verde started the agent (`mark`).
pub const ENV_NAME = "VERDE_AGENT_PROCESS";
/// "supervised" on the process of a supervised turn, and never set otherwise.
/// What the turn leaves running keeps it, so its `verde` commands get no more
/// than the turn had (`saidAccess` in terminal/sessionizer.zig).
pub const ACCESS_ENV = "VERDE_AGENT_ACCESS";
/// Codex and OpenCode run all chats in one process, which can't carry a level.
/// They tell each shell which conversation it belongs to instead.
pub const CONVERSATION_ENV = [_][:0]const u8{ "CODEX_THREAD_ID", "CODEX_SESSION_ID", "OPENCODE_SESSION_ID" };
/// What an agent's process carries and nothing else Verde starts may inherit,
/// even when an agent's process started Verde: the mark, the caller token its
/// MCP bridge was given (providers/mcp.zig `CALLER_ENV`), and what tells its
/// level (`ACCESS_ENV` and the number of its run, agent_runs.zig).
pub const AGENT_ENV = [_][:0]const u8{ ENV_NAME, "VERDE_CALLER_TOKEN", ACCESS_ENV, agent_runs.ENV_NAME } ++ CONVERSATION_ENV;

/// Stands for one Verde: made from its data folder, so a later daemon there has
/// the same.
const Verde = [8]u8;
var this_verde: ?Verde = null;

/// Call it before the daemon starts anything. `data_dir` is its canonical path.
pub fn setVerde(data_dir: []const u8) void {
    var hash: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data_dir, &hash, .{});
    this_verde = std.fmt.bytesToHex(hash[0..4].*, .lower);
}

/// What `ENV_NAME` is set to. "1", as from older versions, says nothing.
pub fn mark() []const u8 {
    return if (this_verde) |*verde| verde else "1";
}

/// Whether `text` stands for a Verde.
pub fn isVerde(text: []const u8) bool {
    if (text.len != @typeInfo(Verde).array.len) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return false;
    return true;
}

pub fn isThisVerde(text: []const u8) bool {
    return if (this_verde) |*verde| std.mem.eql(u8, verde, text) else false;
}

/// Whether this thread runs the agent of a supervised turn, or one beside the
/// turns that is supervised. Set by the daemon for as long as that agent runs.
pub threadlocal var turn_is_supervised = false;

/// Executable names of agent CLIs. Not `cursor`: that is the editor, whose
/// terminal belongs to a person.
const AGENTS = [_][]const u8{
    "claude", "codex", "cursor-agent", "opencode", "amp", "pi", "fx", "grok", "agy", "muse", "gemini", "copilot",
};
/// Agent CLIs that run as a script of one of these.
const INTERPRETERS = [_][]const u8{ "node", "bun", "deno" };
const AGENT_SCRIPT_PATHS = [_][]const u8{
    "/@anthropic-ai/claude-code/", "/@openai/codex/", "/@google/gemini-cli/", "/cursor-agent/versions/",
};
/// The walk ends here: a terminal in Verde is a person's, even when an agent
/// happened to start the daemon.
const VERDE_HOSTS = [_][]const u8{ "verde-daemon", "verde-gui", "Verde" };
const DAEMON_ARGUMENT = "__session-daemon";
const MAX_DEPTH = 64;

/// What the parent processes say.
const Ancestry = enum { unknown, verde, agent };

/// `marked`: `ENV_NAME` is set. `stdin_is_terminal`: someone may be typing.
pub fn startedByAgent(marked: bool, stdin_is_terminal: bool) bool {
    return decide(ancestry(), marked, stdin_is_terminal);
}

fn decide(found: Ancestry, marked: bool, stdin_is_terminal: bool) bool {
    return switch (found) {
        .agent => true,
        .verde => marked,
        .unknown => marked and !stdin_is_terminal,
    };
}

fn classify(name: []const u8, args: []const []const u8) ?Ancestry {
    const command = if (args.len > 0) baseName(args[0]) else name;
    for (args) |arg| if (std.mem.eql(u8, arg, DAEMON_ARGUMENT)) return .verde;
    for ([_][]const u8{ name, command }) |candidate| {
        if (oneOf(&VERDE_HOSTS, candidate)) return .verde;
        if (oneOf(&AGENTS, candidate)) return .agent;
    }
    if (!oneOf(&INTERPRETERS, command) and !oneOf(&INTERPRETERS, name)) return null;
    if (args.len < 2) return null;
    for (args[1..]) |arg| {
        if (arg.len == 0 or arg[0] == '-') continue;
        const script = baseName(arg);
        const stem = if (std.mem.lastIndexOfScalar(u8, script, '.')) |dot| script[0..dot] else script;
        if (oneOf(&AGENTS, stem)) return .agent;
        for (AGENT_SCRIPT_PATHS) |path| if (std.mem.indexOf(u8, arg, path) != null) return .agent;
        return null;
    }
    return null;
}

/// Whether this process is an agent CLI, by its name: a guess that only says
/// what kind of program it is, never whose. Linux only.
pub fn isAgentCli(pid: u32) bool {
    if (comptime builtin.os.tag != .linux) return false;
    return (linuxProcess(pid) orelse return false).found == .agent;
}

fn oneOf(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

/// Without the folders, a login shell's leading `-`, or `.exe`.
fn baseName(path: []const u8) []const u8 {
    const start = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |slash| slash + 1 else 0;
    const name = std.mem.trimStart(u8, path[start..], "-");
    return if (std.ascii.endsWithIgnoreCase(name, ".exe")) name[0 .. name.len - 4] else name;
}

fn ancestry() Ancestry {
    return switch (builtin.os.tag) {
        .linux => walk(linuxProcess, @intCast(std.c.getppid())),
        .macos => walk(darwinProcess, @intCast(std.c.getppid())),
        .windows => windowsAncestry() catch .unknown,
        else => .unknown,
    };
}

const Process = struct { parent: u32, found: ?Ancestry };

fn walk(comptime read: fn (pid: u32) ?Process, first: u32) Ancestry {
    var pid = first;
    for (0..MAX_DEPTH) |_| {
        if (pid <= 1) return .unknown;
        const process = read(pid) orelse return .unknown;
        if (process.found) |found| return found;
        pid = process.parent;
    }
    return .unknown;
}

fn splitArgs(raw: []const u8, buffer: [][]const u8) []const []const u8 {
    var count: usize = 0;
    var rest = std.mem.splitScalar(u8, raw, 0);
    while (rest.next()) |arg| {
        if (count == buffer.len) break;
        buffer[count] = arg;
        count += 1;
    }
    return buffer[0..count];
}

fn linuxProcess(pid: u32) ?Process {
    var stat_buffer: [1024]u8 = undefined;
    const stat = readProc(pid, "stat", &stat_buffer) orelse return null;
    // `pid (name) state parent ...`; the name may hold spaces and brackets.
    const open = std.mem.indexOfScalar(u8, stat, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    if (close < open) return null;
    var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    _ = fields.next() orelse return null;
    const parent = std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch return null;
    var args_buffer: [4096]u8 = undefined;
    var args: [16][]const u8 = undefined;
    const raw = readProc(pid, "cmdline", &args_buffer) orelse "";
    return .{ .parent = parent, .found = classify(stat[open + 1 .. close], if (raw.len == 0) &.{} else splitArgs(raw, &args)) };
}

fn readProc(pid: u32, file: []const u8, buffer: []u8) ?[]const u8 {
    var path_buffer: [48]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/{s}", .{ pid, file }, 0) catch return null;
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    const len = std.c.read(fd, buffer.ptr, buffer.len);
    return if (len <= 0) null else buffer[0..@intCast(len)];
}

const darwin = struct {
    /// PROC_PIDT_SHORTBSDINFO, from sys/proc_info.h.
    const ShortInfo = extern struct {
        pid: u32,
        parent: u32,
        pgid: u32,
        status: u32,
        name: [16]u8,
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
    extern "c" fn sysctl(name: [*]const c_int, name_len: c_uint, old: ?*anyopaque, old_len: *usize, new: ?*const anyopaque, new_len: usize) c_int;
    const CTL_KERN = 1;
    const KERN_PROCARGS2 = 49;
};
/// ARG_MAX; the kernel wants room for all of it.
pub const DARWIN_ARGS_BYTES = 1024 * 1024;

fn darwinProcess(pid: u32) ?Process {
    var info: darwin.ShortInfo = undefined;
    if (darwin.proc_pidinfo(@intCast(pid), 13, 0, &info, @sizeOf(darwin.ShortInfo)) != @sizeOf(darwin.ShortInfo)) return null;
    const name = std.mem.sliceTo(&info.name, 0);
    // Another user's arguments are not readable; the name alone still counts.
    const by_name: Process = .{ .parent = info.parent, .found = classify(name, &.{}) };
    const raw = std.heap.page_allocator.alloc(u8, DARWIN_ARGS_BYTES) catch return by_name;
    defer std.heap.page_allocator.free(raw);
    var args: [16][]const u8 = undefined;
    return .{ .parent = info.parent, .found = classify(name, darwinArguments(pid, raw, &args) orelse return by_name) };
}

/// The command line of a process, as much of it as fits into `args`. Null when it
/// can't be read. `raw` has `DARWIN_ARGS_BYTES`.
pub fn darwinArguments(pid: u32, raw: []u8, args: [][]const u8) ?[]const []const u8 {
    var len = raw.len;
    if (darwin.sysctl(&.{ darwin.CTL_KERN, darwin.KERN_PROCARGS2, @intCast(pid) }, 3, raw.ptr, &len, null, 0) != 0) return null;
    return darwinArgs(raw[0..len], args);
}

/// KERN_PROCARGS2: the argument count, the executable's path, zero padding,
/// then the arguments, followed by the environment.
fn darwinArgs(raw: []const u8, buffer: [][]const u8) []const []const u8 {
    if (raw.len < 4) return &.{};
    const count = std.mem.readInt(u32, raw[0..4], builtin.cpu.arch.endian());
    var start = std.mem.indexOfScalarPos(u8, raw, 4, 0) orelse return &.{};
    while (start < raw.len and raw[start] == 0) start += 1;
    return splitArgs(raw[start..], buffer[0..@min(buffer.len, count)]);
}

const win32 = struct {
    const windows = std.os.windows;
    const ProcessEntry = extern struct {
        size: u32,
        usage: u32,
        pid: u32,
        default_heap: usize,
        module: u32,
        threads: u32,
        parent: u32,
        base_priority: i32,
        flags: u32,
        name: [260]u16,
    };
    const FileTime = extern struct {
        low: u32,
        high: u32,

        fn value(self: FileTime) u64 {
            return @as(u64, self.high) << 32 | self.low;
        }
    };
    const SNAPSHOT_PROCESSES = 0x2;
    const QUERY_LIMITED = 0x1000;
    extern "kernel32" fn CreateToolhelp32Snapshot(flags: u32, pid: u32) callconv(.winapi) windows.HANDLE;
    extern "kernel32" fn Process32FirstW(snapshot: windows.HANDLE, entry: *ProcessEntry) callconv(.winapi) c_int;
    extern "kernel32" fn Process32NextW(snapshot: windows.HANDLE, entry: *ProcessEntry) callconv(.winapi) c_int;
    extern "kernel32" fn OpenProcess(access: u32, inherit: c_int, pid: u32) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn GetProcessTimes(process: windows.HANDLE, created: *FileTime, exited: *FileTime, kernel: *FileTime, user: *FileTime) callconv(.winapi) c_int;

    fn createdAt(pid: u32) ?u64 {
        const process = OpenProcess(QUERY_LIMITED, 0, pid) orelse return null;
        defer windows.CloseHandle(process);
        var created: FileTime = undefined;
        var other: [3]FileTime = undefined;
        if (GetProcessTimes(process, &created, &other[0], &other[1], &other[2]) == 0) return null;
        return created.value();
    }
};

fn windowsAncestry() !Ancestry {
    if (comptime builtin.os.tag != .windows) unreachable;
    const allocator = std.heap.page_allocator;
    var processes: std.AutoHashMapUnmanaged(u32, Process) = .empty;
    defer processes.deinit(allocator);
    {
        const snapshot = win32.CreateToolhelp32Snapshot(win32.SNAPSHOT_PROCESSES, 0);
        if (snapshot == win32.windows.INVALID_HANDLE_VALUE) return .unknown;
        defer win32.windows.CloseHandle(snapshot);
        var entry: win32.ProcessEntry = std.mem.zeroes(win32.ProcessEntry);
        entry.size = @sizeOf(win32.ProcessEntry);
        var more = win32.Process32FirstW(snapshot, &entry);
        while (more != 0) : (more = win32.Process32NextW(snapshot, &entry)) {
            var name: [780]u8 = undefined;
            const len = std.unicode.wtf16LeToWtf8(&name, std.mem.sliceTo(&entry.name, 0));
            try processes.put(allocator, entry.pid, .{ .parent = entry.parent, .found = classify(baseName(name[0..len]), &.{}) });
        }
    }
    const self = std.os.windows.GetCurrentProcessId();
    var child_created = win32.createdAt(self) orelse return .unknown;
    var pid = (processes.get(self) orelse return .unknown).parent;
    for (0..MAX_DEPTH) |_| {
        const process = processes.get(pid) orelse return .unknown;
        // Windows reuses the id of a parent that ended for a new process.
        const created = win32.createdAt(pid) orelse return .unknown;
        if (created > child_created) return .unknown;
        if (process.found) |found| return found;
        child_created = created;
        pid = process.parent;
    }
    return .unknown;
}

test "agent command lines are told from a person's" {
    const agents = [_][]const []const u8{
        &.{"claude"},
        &.{ "/home/me/.local/bin/codex", "exec", "x" },
        &.{ "node", "/usr/local/bin/claude" },
        &.{ "/usr/bin/node", "--no-warnings", "/usr/lib/node_modules/@openai/codex/bin/codex.js" },
        &.{ "node", "/usr/lib/node_modules/@anthropic-ai/claude-code/cli.js" },
        &.{ "/home/me/.local/share/cursor-agent/versions/1/node", "/home/me/.local/share/cursor-agent/versions/1/index.js" },
        &.{ "bun", "/home/me/.bun/bin/opencode" },
    };
    for (agents) |args| try std.testing.expectEqual(Ancestry.agent, classify("x", args).?);
    // A native install runs from a file named after its version.
    try std.testing.expectEqual(Ancestry.agent, classify("claude", &.{"/home/me/.local/share/claude/versions/2.1.0"}).?);

    const people = [_][]const []const u8{
        &.{"-zsh"},
        &.{ "tmux", "new", "-s", "claude" },
        &.{ "vim", "codex" },
        &.{ "/usr/share/cursor/cursor", "." },
        &.{ "node", "server.js", "claude" },
        &.{ "node", "/home/me/codex/server.js" },
        &.{ "verde", "live", "chat", "approve" },
        &.{},
    };
    for (people) |args| try std.testing.expect(classify("x", args) == null);

    for ([_][]const []const u8{ &.{ "/opt/verde/verde-daemon", "serve" }, &.{ "verde", DAEMON_ARGUMENT }, &.{"C:\\Verde\\app\\Verde.exe"} }) |args|
        try std.testing.expectEqual(Ancestry.verde, classify("x", args).?);
}

test "a person at a prompt stays a person" {
    // An agent opened the window, so the mark was inherited.
    try std.testing.expect(!decide(.unknown, true, true));
    try std.testing.expect(!decide(.unknown, false, false));
    try std.testing.expect(!decide(.verde, false, false));
    try std.testing.expect(!decide(.verde, false, true));

    try std.testing.expect(decide(.unknown, true, false));
    try std.testing.expect(decide(.verde, true, true));
    try std.testing.expect(decide(.agent, false, true));
}

test "the walk stops at Verde and at the first agent" {
    const Tree = struct {
        // 10 terminal shell -> 11 daemon -> 12 claude; 20 shell -> 12.
        fn read(pid: u32) ?Process {
            return switch (pid) {
                10 => .{ .parent = 11, .found = null },
                11 => .{ .parent = 12, .found = .verde },
                12 => .{ .parent = 1, .found = .agent },
                20 => .{ .parent = 12, .found = null },
                30 => .{ .parent = 30, .found = null },
                40 => .{ .parent = 99, .found = null },
                else => null,
            };
        }
    };
    try std.testing.expectEqual(Ancestry.verde, walk(Tree.read, 10));
    try std.testing.expectEqual(Ancestry.agent, walk(Tree.read, 20));
    try std.testing.expectEqual(Ancestry.unknown, walk(Tree.read, 30));
    try std.testing.expectEqual(Ancestry.unknown, walk(Tree.read, 40));
}

test "macOS process arguments follow the executable path" {
    var raw = "\x02\x00\x00\x00/usr/bin/node\x00\x00\x00\x00node\x00/bin/claude\x00HOME=/x\x00".*;
    std.mem.writeInt(u32, raw[0..4], 2, builtin.cpu.arch.endian());
    var buffer: [16][]const u8 = undefined;
    const args = darwinArgs(&raw, &buffer);
    try std.testing.expectEqual(@as(usize, 2), args.len);
    try std.testing.expectEqualStrings("node", args[0]);
    try std.testing.expectEqualStrings("/bin/claude", args[1]);
}

test "this machine's own process list is readable" {
    if (builtin.os.tag == .linux) {
        const self = linuxProcess(@intCast(std.c.getpid())).?;
        try std.testing.expectEqual(@as(u32, @intCast(std.c.getppid())), self.parent);
    }
    if (builtin.os.tag == .macos) {
        const self = darwinProcess(@intCast(std.c.getpid())).?;
        try std.testing.expectEqual(@as(u32, @intCast(std.c.getppid())), self.parent);
    }
    _ = ancestry();
}

/// For tests, before they unset a variable. Zig goes on reading the list of
/// variables the process started with, and `unsetenv` leaves a hole in it. A
/// new name makes libc work on a copy of its own.
pub fn ownEnvironmentForTest() void {
    const c = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    };
    if (c.setenv("VERDE_TEST_OWN_ENVIRONMENT", "1", 1) != 0) @panic("OOM");
}

test "a mark says which Verde it is from" {
    const before = this_verde;
    defer this_verde = before;
    this_verde = null;
    try std.testing.expectEqualStrings("1", mark());
    try std.testing.expect(!isVerde("1") and !isThisVerde("1"));
    setVerde("/home/one/verde");
    const one = this_verde.?;
    try std.testing.expect(isVerde(mark()) and isThisVerde(&one) and !isThisVerde("1"));
    setVerde("/home/other/verde");
    try std.testing.expect(!isThisVerde(&one));
    setVerde("/home/one/verde");
    try std.testing.expectEqualStrings(&one, mark());
    for ([_][]const u8{ "", "0a1b2c3", "0a1b2c3d4", "0A1B2C3D", "0a1b2c3g" }) |text| try std.testing.expect(!isVerde(text));
}

test "only the agents Verde starts carry the mark" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const process = @import("process.zig");
    const allocator = std.testing.allocator;
    const c = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    ownEnvironmentForTest();
    // As in a Verde that an agent's process started.
    try std.testing.expectEqualStrings(@import("../providers/mcp.zig").CALLER_ENV, AGENT_ENV[1]);
    var env = env: {
        for (AGENT_ENV) |name| _ = c.setenv(name, "x", 1);
        defer for (AGENT_ENV) |name| {
            _ = c.unsetenv(name);
        };
        break :env try @import("env.zig").buildAugmentedEnvMap(allocator);
    };
    defer env.deinit();
    for (AGENT_ENV) |name| try std.testing.expect(env.get(name) == null);
    defer turn_is_supervised = false;
    const number: agent_runs.Number = (agent_runs.PREFIX ++ "0123456789abcdef0123456789abcdef").*;
    agent_runs.current = number;
    defer agent_runs.current = null;
    for ([_]struct { typed_by_person: bool, scope: ?@import("own_scope.zig").Kind, supervised: bool = false, for_all_chats: bool = false, marked: bool }{
        .{ .typed_by_person = false, .scope = .agent, .marked = true },
        .{ .typed_by_person = false, .scope = .agent, .supervised = true, .marked = true },
        .{ .typed_by_person = false, .scope = .agent, .supervised = true, .for_all_chats = true, .marked = true },
        .{ .typed_by_person = true, .scope = .agent, .supervised = true, .marked = false },
        .{ .typed_by_person = false, .scope = null, .supervised = true, .marked = false },
    }) |case| {
        turn_is_supervised = case.supervised;
        var child = try process.spawn(allocator, std.testing.io, .{
            // `mark:level:number`, the last at both levels.
            .argv = &.{ "/bin/sh", "-c", "test \"$" ++ ENV_NAME ++ ":$" ++ ACCESS_ENV ++ ":$" ++ agent_runs.ENV_NAME ++ "\" = \"$1\"", "sh", if (!case.marked)
                "::"
            else if (case.for_all_chats)
                "1::"
            else if (case.supervised)
                "1:supervised:" ++ number
            else
                "1::" ++ number },
            .environ_map = &env,
            .for_all_chats = case.for_all_chats,
            .scope = case.scope,
            .typed_by_person = case.typed_by_person,
        });
        const term = try child.wait(std.testing.io);
        try std.testing.expectEqual(@as(u8, 0), term.exited);
    }
}
