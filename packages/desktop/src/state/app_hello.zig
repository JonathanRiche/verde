//! Makes this app known to the daemon and holds the key it gets for that. With
//! it the daemon can tell what the person clicked from everything else here
//! (daemon/caller_check.zig, `hearApp`).
//!
//! It asks at the app's start and whenever another daemon answers, on a thread
//! of its own that ends when there is an answer. The key is only ever in this
//! memory, which is left out of core dumps, and in the requests that show it.
//! An older daemon doesn't know the method, and there is no key then.

const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless");
const platform_runtime = @import("platform_runtime");
const daemon_client = @import("../daemon/client.zig");
const platform_ipc = @import("../platform/ipc.zig");
const Mutex = @import("../platform/fair_mutex.zig").Mutex;

const access = headless.access_protocol;
const log = std.log.scoped(.native_shell);

/// Only there can the daemon tell which process asks.
const supported = builtin.os.tag == .linux;

/// What shows the daemon that a request is this app's own. Null until it knows
/// the app, and when an agent started it. Any thread may ask; don't keep it.
pub fn key() ?[]const u8 {
    return app.shownKey();
}

/// Call it once the app listens for live control: that is what it is known by.
pub fn start(pref_path: []const u8) void {
    if (comptime !supported) return;
    app.begin(pref_path);
}

/// A daemon has answered. `instance` is new with each one.
pub fn met(instance: []const u8) void {
    app.meets(instance);
}

/// Waits for the thread, which gives up at once.
pub fn stop() void {
    app.end();
}

var app: Hello = .{};

const KEY_LEN = 64;
const FIRST_WAIT_MS = 100;
/// About 25 seconds in all. The daemon may still be starting, or the app not
/// listening yet.
const TRIES = 9;
const SLICE_MS = 50;
const REQUEST_TIMEOUT_MS = 5_000;
const MAX_ANSWER_BYTES = 1024;

/// Everything that ever holds the key, in pages of their own.
const Memory = struct {
    /// A few in turn, so that whoever just asked for the last one can still
    /// read it while the next one arrives.
    keys: [8][KEY_LEN]u8 = @splat(@splat(0)),
    /// For the request and its answer.
    work: [2 * std.heap.page_size_max - 8 * KEY_LEN]u8 = @splat(0),
};

const Instance = struct {
    bytes: [64]u8 = undefined,
    len: usize = 0,

    fn of(text: []const u8) ?Instance {
        var instance: Instance = .{ .len = text.len };
        if (text.len == 0 or text.len > instance.bytes.len) return null;
        @memcpy(instance.bytes[0..text.len], text);
        return instance;
    }
    fn eql(self: Instance, other: Instance) bool {
        return std.mem.eql(u8, self.bytes[0..self.len], other.bytes[0..other.len]);
    }
};

const Answer = union(enum) {
    /// The daemon knows this app now, with a key if it is the person's.
    known: struct { instance: ?Instance, key: ?[]const u8 },
    /// It is older and will never know it.
    too_old,
    /// Not now.
    not_yet,
};

const Hello = struct {
    ask: *const fn (self: *Hello, pref_path: []const u8) Answer = askDaemon,
    first_wait_ms: u64 = FIRST_WAIT_MS,

    mutex: Mutex = .{},
    pref_path: ?[]const u8 = null,
    worker: ?std.Thread = null,
    running: bool = false,
    /// Another daemon has answered since the thread began to ask.
    again: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    /// The daemon that answered last, and the one that has given the key.
    answering: ?Instance = null,
    knows: ?Instance = null,

    memory: Memory align(std.heap.page_size_max) = .{},
    next_key: usize = 0,
    /// Which of `memory.keys` it is.
    shown: std.atomic.Value(u8) = .init(NONE),

    const NONE: u8 = 0xff;

    fn shownKey(self: *const Hello) ?[]const u8 {
        const index = self.shown.load(.acquire);
        return if (index == NONE) null else &self.memory.keys[index];
    }

    fn begin(self: *Hello, pref_path: []const u8) void {
        if (comptime builtin.os.tag == .linux) std.posix.madvise(std.mem.asBytes(&self.memory), @sizeOf(Memory), std.posix.MADV.DONTDUMP) catch {};
        self.mutex.lock();
        defer self.mutex.unlock();
        self.pref_path = pref_path;
        self.launch();
    }

    fn meets(self: *Hello, text: []const u8) void {
        const instance = Instance.of(text) orelse return;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.answering) |last| if (last.eql(instance)) return;
        self.answering = instance;
        if (self.knows) |last| if (last.eql(instance)) return;
        // This one doesn't know the key of the one before.
        self.shown.store(NONE, .release);
        self.launch();
    }

    /// With the lock held.
    fn launch(self: *Hello) void {
        if (self.pref_path == null or self.stopping.load(.acquire)) return;
        if (self.running) {
            self.again.store(true, .release);
            return;
        }
        if (self.worker) |worker| worker.join();
        self.running = true;
        self.worker = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            self.worker = null;
            self.running = false;
            log.warn("the daemon wasn't told about this app: {s}", .{@errorName(err)});
            return;
        };
    }

    fn end(self: *Hello) void {
        self.stopping.store(true, .release);
        self.mutex.lock();
        const worker = self.worker;
        self.worker = null;
        self.mutex.unlock();
        if (worker) |thread| thread.join();
    }

    fn run(self: *Hello) void {
        while (true) {
            self.askUntilKnown();
            self.mutex.lock();
            defer self.mutex.unlock();
            const done = !self.again.swap(false, .acq_rel) or self.stopping.load(.acquire) or
                (self.knows != null and self.answering != null and self.knows.?.eql(self.answering.?));
            if (!done) continue;
            self.running = false;
            return;
        }
    }

    /// Or until another daemon has answered.
    fn askUntilKnown(self: *Hello) void {
        var wait_ms = self.first_wait_ms;
        for (0..TRIES) |_| {
            if (self.stopping.load(.acquire)) return;
            defer std.crypto.secureZero(u8, &self.memory.work);
            switch (self.ask(self, self.pref_path.?)) {
                .known => |known| return self.keep(known.instance, known.key),
                .too_old => return,
                .not_yet => {},
            }
            var waited: u64 = 0;
            while (waited < wait_ms and !self.stopping.load(.acquire)) {
                if (self.again.load(.acquire)) return;
                platform_runtime.sleepMillis(SLICE_MS);
                waited += SLICE_MS;
            }
            wait_ms *= 2;
        }
    }

    fn keep(self: *Hello, instance: ?Instance, given: ?[]const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.knows = instance;
        const text = given orelse return self.shown.store(NONE, .release);
        if (text.len != KEY_LEN) return self.shown.store(NONE, .release);
        const index = self.next_key;
        self.next_key = (index + 1) % self.memory.keys.len;
        @memcpy(&self.memory.keys[index], text);
        self.shown.store(@intCast(index), .release);
    }
};

/// The answer lies in `memory.work` and is only good until that is wiped.
fn askDaemon(self: *Hello, pref_path: []const u8) Answer {
    var fixed: std.heap.FixedBufferAllocator = .init(&self.memory.work);
    const allocator = fixed.allocator();
    const endpoint = daemon_client.socketPath(std.heap.page_allocator, pref_path) catch return .not_yet;
    defer std.heap.page_allocator.free(endpoint);
    const response = platform_ipc.requestAlloc(allocator, endpoint, "{\"id\":1,\"method\":\"" ++ access.METHOD_APP_HELLO ++ "\",\"params\":{}}", .{
        .max_response_bytes = MAX_ANSWER_BYTES,
        .timeout_ms = REQUEST_TIMEOUT_MS,
        .cancel = &self.stopping,
    }) catch return .not_yet;
    return read(allocator, response);
}

fn read(allocator: std.mem.Allocator, response: []const u8) Answer {
    const Reply = struct {
        result: ?access.AppHello = null,
        @"error": ?struct { code: []const u8 = "" } = null,
    };
    const reply = std.json.parseFromSliceLeaky(Reply, allocator, response, .{ .ignore_unknown_fields = true }) catch return .not_yet;
    if (reply.@"error") |refusal| return if (std.mem.eql(u8, refusal.code, "method_not_found")) .too_old else .not_yet;
    const hello = reply.result orelse return .not_yet;
    return if (hello.known) .{ .known = .{ .instance = Instance.of(hello.instance), .key = hello.key } } else .not_yet;
}

const testing = std.testing;

/// A daemon that answers with what is written here, one after the other.
const Script = struct {
    hello: Hello = .{ .ask = answer, .first_wait_ms = 1 },
    lines: []const []const u8,
    asked: std.atomic.Value(usize) = .init(0),

    fn answer(hello: *Hello, _: []const u8) Answer {
        const self: *Script = @fieldParentPtr("hello", hello);
        const index = self.asked.fetchAdd(1, .acq_rel);
        const line = self.lines[@min(index, self.lines.len - 1)];
        var fixed: std.heap.FixedBufferAllocator = .init(&hello.memory.work);
        return read(fixed.allocator(), fixed.allocator().dupe(u8, line) catch unreachable);
    }
    /// Until the thread has its answer or gives up.
    fn settle(self: *Script) void {
        const worker = self.hello.worker orelse return;
        worker.join();
        self.hello.worker = null;
    }
    fn expect(self: *Script, asked: usize, shown: ?[]const u8) !void {
        self.settle();
        try testing.expectEqual(asked, self.asked.load(.acquire));
        if (shown) |text| try testing.expectEqualStrings(text, self.hello.shownKey().?) else try testing.expect(self.hello.shownKey() == null);
        try testing.expect(std.mem.allEqual(u8, &self.hello.memory.work, 0));
    }
};

const FIRST_KEY: [KEY_LEN]u8 = @splat('1');
const SECOND_KEY: [KEY_LEN]u8 = @splat('2');

fn gives(comptime instance: []const u8, comptime text: []const u8) []const u8 {
    return "{\"id\":1,\"ok\":true,\"result\":{\"known\":true,\"key\":" ++ text ++ ",\"instance\":\"" ++ instance ++ "\"}}";
}
const NOT_YET = "{\"id\":1,\"result\":{\"known\":false,\"key\":null,\"instance\":\"a\"}}";

test "the app says hello until the daemon knows it, and once to each daemon" {
    var script: Script = .{ .lines = &.{
        NOT_YET,
        "{\"id\":1,\"error\":{\"code\":\"invalid_state\",\"message\":\"busy\"}}",
        gives("a", "\"" ++ FIRST_KEY ++ "\""),
        gives("b", "\"" ++ SECOND_KEY ++ "\""),
    } };
    // Nothing is asked before the app listens.
    script.hello.meets("a");
    try script.expect(0, null);
    script.hello.begin("/nowhere");
    try script.expect(3, &FIRST_KEY);
    const before = script.hello.shownKey().?;
    for ([_][]const u8{ "a", "", "a" }) |again| script.hello.meets(again);
    try script.expect(3, &FIRST_KEY);
    script.hello.meets("b");
    try script.expect(4, &SECOND_KEY);
    // Whoever still reads the one before reads all of it.
    try testing.expectEqualStrings(&FIRST_KEY, before);
    script.hello.end();
    script.hello.meets("c");
    try script.expect(4, null);
}

test "without a key from this daemon the app shows none" {
    for ([_]struct { []const u8, usize }{
        // An older daemon, one that knows an agent's app, and one that never does.
        .{ "{\"id\":1,\"error\":{\"code\":\"method_not_found\",\"message\":\"app.hello\"}}", 2 },
        .{ gives("b", "null"), 2 },
        .{ gives("b", "\"short\""), 2 },
        .{ NOT_YET, 1 + TRIES },
        .{ "nonsense", 1 + TRIES },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        var script: Script = .{ .lines = &.{ gives("a", "\"" ++ FIRST_KEY ++ "\""), case[0] } };
        script.hello.begin("/nowhere");
        try script.expect(1, &FIRST_KEY);
        script.hello.meets("b");
        try script.expect(case[1], null);
        script.hello.end();
    }
}

test "the key is in no core dump" {
    if (comptime !supported) return error.SkipZigTest;
    var hello: Hello = .{ .ask = struct {
        fn none(_: *Hello, _: []const u8) Answer {
            return .too_old;
        }
    }.none };
    hello.begin("/nowhere");
    hello.end();
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, "/proc/self/smaps", testing.allocator, .limited(16 << 20));
    defer testing.allocator.free(text);
    // Not every sandbox says it.
    if (std.mem.indexOf(u8, text, "VmFlags:") == null) return error.SkipZigTest;
    var range: [2]usize = .{ 0, 0 };
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "VmFlags:")) {
            const at = @intFromPtr(&hello.memory);
            if (at >= range[0] and at < range[1]) return testing.expect(std.mem.indexOf(u8, line, " dd") != null);
            continue;
        }
        const dash = std.mem.indexOfScalar(u8, line, '-') orelse continue;
        const end = std.mem.indexOfScalarPos(u8, line, dash, ' ') orelse continue;
        range = .{ std.fmt.parseInt(usize, line[0..dash], 16) catch continue, std.fmt.parseInt(usize, line[dash + 1 .. end], 16) catch continue };
    }
    return error.TestMemoryNotFound;
}
