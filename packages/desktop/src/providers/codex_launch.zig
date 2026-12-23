//! What Verde has to learn from Codex around launching `codex app-server`:
//! whether it can lock its socket with a password, and which address it
//! listens on. Both come from the output of our own child, never from a port
//! that another program could hold.

const std = @import("std");
const builtin = @import("builtin");
const platform_process = @import("../platform/process.zig");
const platform_runtime = @import("platform_runtime");

/// Codex 0.121.0 and newer take the password's hash, so the password itself
/// never reaches the command line or a file.
pub const SOCKET_TOKEN_HASH_FLAG = "--ws-token-sha256";

const POLL_MS = 5;
/// Longer than any line looked for; the rest of a longer line is dropped.
const LINE_CAPACITY = 512;
/// How soon a reader notices that its child was replaced while something else
/// still holds the pipe open.
const RELEASED_CHECK_MS = if (builtin.is_test) 50 else 30_000;

pub const Deadline = struct {
    at_ms: i64,

    pub fn after(ms: i64) Deadline {
        return .{ .at_ms = nowMs() + ms };
    }

    pub fn passed(self: Deadline) bool {
        return nowMs() >= self.at_ms;
    }
};

pub fn nowMs() i64 {
    var threaded = std.Io.Threaded.init_single_threaded;
    return std.Io.Clock.awake.now(threaded.io()).toMilliseconds();
}

/// Reads one output stream of a child until it ends, on a thread of its own,
/// and looks for one answer in it. An unread pipe would fill up and block
/// Codex in the middle of a turn. When Verde exits the pipe closes, and Codex
/// goes on without it.
///
/// The output may hold secrets: only the current line is kept, only until the
/// answer is found, and nothing of it is ever logged.
pub const OutputWatch = struct {
    shared: *Shared,

    pub const Looking = enum { listen_port, token_option };

    const Shared = struct {
        file: std.Io.File,
        looking: Looking,
        /// Zero until found: the port, or one for the option.
        answer: std.atomic.Value(u32) = .init(0),
        ended: std.atomic.Value(bool) = .init(false),
        released: std.atomic.Value(bool) = .init(false),
        /// The thread and the `OutputWatch`.
        users: std.atomic.Value(u8) = .init(2),

        fn drop(self: *Shared) void {
            if (self.users.fetchSub(1, .acq_rel) == 1) std.heap.page_allocator.destroy(self);
        }
    };

    /// Takes over `file`, also when it fails.
    pub fn start(file: std.Io.File, looking: Looking) !OutputWatch {
        errdefer closeFile(file);
        const shared = try std.heap.page_allocator.create(Shared);
        errdefer std.heap.page_allocator.destroy(shared);
        shared.* = .{ .file = file, .looking = looking };
        // Never joined, so that it cannot hold up a shutdown.
        const thread = try std.Thread.spawn(.{}, run, .{shared});
        thread.detach();
        return .{ .shared = shared };
    }

    /// The thread goes on until the output ends, which it does with the child.
    pub fn release(self: OutputWatch) void {
        self.shared.released.store(true, .release);
        self.shared.drop();
    }

    /// Null when the output ended or the time ran out without an answer.
    pub fn wait(self: OutputWatch, deadline: Deadline) ?u32 {
        while (true) {
            const ended = self.shared.ended.load(.acquire);
            const answer = self.shared.answer.load(.acquire);
            if (answer != 0) return answer;
            if (ended or deadline.passed()) return null;
            platform_runtime.sleepMillis(POLL_MS);
        }
    }

    fn run(shared: *Shared) void {
        defer shared.drop();
        defer closeFile(shared.file);
        defer shared.ended.store(true, .release);
        var chunk: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &chunk);
        var line: Line = .{};
        defer std.crypto.secureZero(u8, &line.bytes);
        while (!shared.released.load(.acquire)) {
            const count = readSome(shared.file, &chunk) catch return orelse continue;
            if (shared.answer.load(.monotonic) != 0) continue;
            for (chunk[0..count]) |byte| {
                if (byte != '\n') {
                    line.add(byte);
                    continue;
                }
                const answer = line.find(shared.looking);
                line.len = 0;
                line.cut = false;
                if (answer == 0) continue;
                shared.answer.store(answer, .release);
                std.crypto.secureZero(u8, &line.bytes);
                break;
            }
        }
    }

    /// Null when there is nothing yet.
    fn readSome(file: std.Io.File, buffer: []u8) !?usize {
        if (comptime builtin.os.tag != .windows) {
            var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, RELEASED_CHECK_MS) == 0) return null;
            const count = try std.posix.read(file.handle, buffer);
            return if (count == 0) error.EndOfStream else count;
        }
        // The child's job object takes everything that could hold the pipe.
        var threaded = std.Io.Threaded.init_single_threaded;
        return try file.readStreaming(threaded.io(), &.{buffer});
    }

    fn closeFile(file: std.Io.File) void {
        var threaded = std.Io.Threaded.init_single_threaded;
        file.close(threaded.io());
    }
};

const Line = struct {
    bytes: [LINE_CAPACITY]u8 = undefined,
    len: usize = 0,
    cut: bool = false,

    fn add(self: *Line, byte: u8) void {
        if (self.len == self.bytes.len) {
            self.cut = true;
            return;
        }
        self.bytes[self.len] = byte;
        self.len += 1;
    }

    fn find(self: *const Line, looking: OutputWatch.Looking) u32 {
        const text = self.bytes[0..self.len];
        return switch (looking) {
            .listen_port => if (self.cut) 0 else listenPort(text) orelse 0,
            .token_option => @intFromBool(std.mem.indexOf(u8, text, SOCKET_TOKEN_HASH_FLAG) != null),
        };
    }
};

/// The port in `  listening on: ws://127.0.0.1:<port>`, which Codex prints once
/// it is bound. A log line that merely mentions an address does not count.
fn listenPort(line: []const u8) ?u16 {
    var plain_buffer: [LINE_CAPACITY]u8 = undefined;
    const plain = withoutColors(line, &plain_buffer);
    const label = "listening on:";
    const text = std.mem.trim(u8, plain, " \t\r");
    if (!std.mem.startsWith(u8, text, label)) return null;
    const url = std.mem.trimStart(u8, text[label.len..], " ");
    const scheme = "ws://127.0.0.1:";
    if (!std.mem.startsWith(u8, url, scheme)) return null;
    const digits = url[scheme.len..];
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return null;
    const port = std.fmt.parseInt(u16, digits, 10) catch return null;
    return if (port == 0) null else port;
}

/// Drops the `ESC [ … letter` sequences that Codex prints when told to use color.
fn withoutColors(line: []const u8, buffer: *[LINE_CAPACITY]u8) []const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < line.len) : (index += 1) {
        if (line[index] == 0x1b and index + 1 < line.len and line[index + 1] == '[') {
            index += 2;
            while (index < line.len and !std.ascii.isAlphabetic(line[index])) index += 1;
            continue;
        }
        buffer[len] = line[index];
        len += 1;
    }
    return buffer[0..len];
}

pub const SocketLock = enum {
    available,
    /// This Codex answered, and has no such option.
    too_old,
    /// It crashed, hung or could not be started, which says nothing about it.
    unknown,
};

/// Asks this Codex whether it can lock its socket. Its own help is the
/// reliable answer: version numbers say nothing about forks and local builds.
/// Asks once more after a failure, both within `timeout_ms`.
pub fn socketLock(
    allocator: std.mem.Allocator,
    executable: []const u8,
    env_map: *const std.process.Environ.Map,
    timeout_ms: i64,
) SocketLock {
    const deadline: Deadline = .after(timeout_ms);
    for (0..2) |_| {
        const answer = askSocketLock(allocator, executable, env_map, deadline) catch .unknown;
        if (answer != .unknown or deadline.passed()) return answer;
    }
    return .unknown;
}

fn askSocketLock(
    allocator: std.mem.Allocator,
    executable: []const u8,
    env_map: *const std.process.Environ.Map,
    deadline: Deadline,
) !SocketLock {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var child = try platform_process.spawn(allocator, io, .{
        .argv = &.{ executable, "app-server", "--help" },
        .environ_map = env_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer if (child.child.id != null) child.kill(io);
    const output = child.child.stdout.?;
    child.child.stdout = null;
    const watch = try OutputWatch.start(output, .token_option);
    defer watch.release();

    const term = while (true) {
        if (try child.poll(io)) |term| break term;
        if (deadline.passed()) return .unknown;
        platform_runtime.sleepMillis(POLL_MS);
    };
    if (term != .exited or term.exited != 0) return .unknown;
    if (watch.wait(deadline) != null) return .available;
    // Only the whole help can show that the option is missing.
    return if (watch.shared.ended.load(.acquire)) .too_old else .unknown;
}

const testing = std.testing;

test "only Codex's own banner line names the address" {
    try testing.expectEqual(@as(?u16, 45337), listenPort("  listening on: ws://127.0.0.1:45337"));
    try testing.expectEqual(@as(?u16, 45337), listenPort("  listening on: ws://127.0.0.1:45337\r"));
    try testing.expectEqual(@as(?u16, 45337), listenPort("  \x1b[2mlistening on:\x1b[0m \x1b[32mws://127.0.0.1:45337\x1b[0m"));
    for ([_][]const u8{
        "",
        "\x1b[",
        "codex app-server (WebSockets)",
        "  readyz: http://127.0.0.1:45337/readyz",
        "INFO app-server websocket listening on: ws://127.0.0.1:45337",
        "{\"message\":\"listening on: ws://127.0.0.1:45337\"}",
        "listening on: ws://127.0.0.1:0",
        "listening on: ws://127.0.0.1:99999",
        "listening on: ws://127.0.0.1:+45",
        "listening on: ws://127.0.0.1:",
        "listening on: ws://127.0.0.1:45337/other",
        "listening on: ws://10.0.0.1:45337",
    }) |line| try testing.expectEqual(@as(?u16, null), listenPort(line));
}

/// Runs a shell script with one end of the watched pipe as its stderr.
fn watchScript(script: []const u8) !struct { child: platform_process.OwnedChild, watch: OutputWatch } {
    var child = try platform_process.spawn(testing.allocator, testing.io, .{
        .argv = &.{ "sh", "-c", script },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    errdefer child.kill(testing.io);
    const output = child.child.stderr.?;
    child.child.stderr = null;
    return .{ .child = child, .watch = try .start(output, .listen_port) };
}

test "a child's output is read to its end, whatever its length" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // An endless line, then the address, then far more than a pipe holds.
    var run = try watchScript(
        \\head -c 100000 /dev/zero | tr '\0' x >&2
        \\printf '\n  listening on: ws://127.0.0.1:4321\n  listening on: ws://127.0.0.1:9999\n' >&2
        \\head -c 3000000 /dev/zero >&2
    );
    defer run.child.kill(testing.io);
    defer run.watch.release();
    const deadline: Deadline = .after(30_000);
    try testing.expectEqual(@as(?u32, 4321), run.watch.wait(deadline));
    const term = while (!deadline.passed()) {
        if (try run.child.poll(testing.io)) |term| break term;
        platform_runtime.sleepMillis(POLL_MS);
    } else return error.OutputNotRead;
    try testing.expectEqual(@as(u8, 0), term.exited);
    try testing.expectEqual(@as(?u32, 4321), run.watch.wait(deadline));
}

test "a silent or ended child names no address" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var silent = try watchScript("exec sleep 60");
    defer silent.child.kill(testing.io);
    defer silent.watch.release();
    try testing.expectEqual(@as(?u32, null), silent.watch.wait(.after(100)));

    // Without the end of the line the port may be incomplete.
    var ended = try watchScript("printf 'listening on: ws://127.0.0.1:43' >&2");
    defer ended.child.kill(testing.io);
    defer ended.watch.release();
    const deadline: Deadline = .after(30_000);
    try testing.expectEqual(@as(?u32, null), ended.watch.wait(deadline));
    try testing.expect(!deadline.passed());
}

test "the reader ends with its server, even if something keeps the pipe open" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const write_end: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    defer write_end.close(testing.io);
    const watch = try OutputWatch.start(.{ .handle = pipe[0], .flags = .{ .nonblocking = false } }, .listen_port);
    watch.release();
    // Nobody reads any more once the other end reports an error.
    const deadline: Deadline = .after(30_000);
    while (!deadline.passed()) {
        var fds = [_]std.posix.pollfd{.{ .fd = pipe[1], .events = 0, .revents = 0 }};
        if (try std.posix.poll(&fds, 20) != 0 and fds[0].revents & std.posix.POLL.ERR != 0) return;
    }
    return error.ReaderStillRunning;
}

test "only a Codex that answers without the option is too old for a password" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const executable = try std.fs.path.join(testing.allocator, &.{ directory, "codex" });
    defer testing.allocator.free(executable);
    var env_map = try @import("../platform/env.zig").buildAugmentedEnvMap(testing.allocator);
    defer env_map.deinit();

    const Case = struct { body: []const u8, answer: SocketLock, asked: usize, timeout_ms: i64 = 30_000 };
    for ([_]Case{
        .{ .body = "echo '      --ws-token-sha256 <HEX>'", .answer = .available, .asked = 1 },
        .{ .body = "head -c 200000 /dev/zero; echo; echo ' --ws-token-sha256 <HEX>'", .answer = .available, .asked = 1 },
        .{ .body = "echo '      --ws-token-file <PATH>'", .answer = .too_old, .asked = 1 },
        // A failure says nothing, and is asked about once more.
        .{ .body = "echo '      --ws-token-sha256 <HEX>'; exit 3", .answer = .unknown, .asked = 2 },
        .{ .body = "kill -9 $$", .answer = .unknown, .asked = 2 },
        .{ .body = "[ $(wc -l < \"$0.asked\") = 1 ] && exit 1; echo ' --ws-token-sha256 <HEX>'", .answer = .available, .asked = 2 },
        // Neither a slow answer nor closed output stretches the time.
        .{ .body = "while :; do echo x; sleep 0.05; done", .answer = .unknown, .asked = 1, .timeout_ms = 600 },
        .{ .body = "exec >&-; exec sleep 60", .answer = .unknown, .asked = 1, .timeout_ms = 600 },
    }) |case| {
        errdefer std.debug.print("codex: {s}\n", .{case.body});
        const script = try testing.allocator.print("#!/bin/sh\necho asked >> \"$0.asked\"\n{s}\n", .{case.body});
        defer testing.allocator.free(script);
        // A new file each time: the last one may still be closing after its run.
        tmp.dir.deleteFile(testing.io, "codex") catch {};
        tmp.dir.deleteFile(testing.io, "codex.asked") catch {};
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "codex", .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
        const started = nowMs();
        try testing.expectEqual(case.answer, socketLock(testing.allocator, executable, &env_map, case.timeout_ms));
        if (case.timeout_ms < 30_000) try testing.expect(nowMs() - started < 10_000);
        const log = try tmp.dir.readFileAlloc(testing.io, "codex.asked", testing.allocator, .limited(4096));
        defer testing.allocator.free(log);
        try testing.expectEqual(case.asked, std.mem.count(u8, log, "\n"));
    }

    try testing.expectEqual(SocketLock.unknown, socketLock(testing.allocator, "/nonexistent/codex", &env_map, 1_000));
}
