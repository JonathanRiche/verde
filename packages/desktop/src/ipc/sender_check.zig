//! Who sent a command for live control, and what goes for that sender. It runs
//! on the thread that read the command, before the window sees it, so nothing
//! here holds the window up.
//!
//! The system says which process opened the connection. The app passes that on
//! to the daemon, which looks the process up for itself (daemon/app_sender.zig),
//! and does what the daemon says. The daemon's own commands go on at once: it
//! has checked them already, and must not wait for a question about itself.
//!
//! - Without a daemon that answers in time, only commands that show something
//!   are done, and their answers have no web addresses and no text.
//! - A daemon from before there was such a question leaves the app as it was, and
//!   so does a system that doesn't say who connected.

const std = @import("std");
const builtin = @import("builtin");
const platform_runtime = @import("platform_runtime");
const access_level = @import("../daemon/access_level.zig");
const action_gate = @import("../daemon/action_gate.zig");
const app_sender = @import("../daemon/app_sender.zig");
const blank_text = @import("../daemon/blank_text.zig");
const daemon_client = @import("../daemon/client.zig");
const peer_process = @import("../platform/peer_process.zig");
const platform_ipc = @import("../platform/ipc.zig");
const request_caller = @import("../daemon/request_caller.zig");

const Process = peer_process.Process;

pub const AWAY = "Verde's background service doesn't answer right now, so nothing was done. Try again in a moment.";
pub const AWAY_CODE = "server_unavailable";
pub const ENDED = "The program that sent this has ended, so nothing was done.";

/// Between two tries to reach the daemon.
const RETRY_MS = 100;

pub const Verdict = union(enum) {
    /// Nothing is done.
    refused: struct { code: []const u8 = access_level.REFUSAL_CODE, text: []const u8 },
    allowed: For,
};

/// For whom the app does it.
pub const For = struct {
    agent: bool = false,
    pages: action_gate.Pages = .all,
    chats: enum { all, not_private, unchecked } = .all,
    process: ?Process = null,
    /// `app_sender.Asked.unreadable`
    unreadable: ?bool = null,
};

pub const Check = struct {
    /// Lives as long as the check.
    pref_path: []const u8,
    stopping: *const std.atomic.Value(bool),
    wait_ms: i64 = 3_000,
    ask: *const fn (self: *const Check, arena: std.mem.Allocator, asked: app_sender.Asked) Asked = askDaemon,
    is_daemon: *const fn (pref_path: []const u8, process: Process) bool = isDaemon,

    /// `peer` has to stay open until this returns. `said` is what the command
    /// says of its sender.
    pub fn sender(self: *const Check, arena: std.mem.Allocator, peer: peer_process.Peer, method: []const u8, said: ?std.json.Value) Verdict {
        if (comptime !peer_process.supported) return .{ .allowed = .{} };
        var process: ?Process = null;
        var unreadable: ?bool = null;
        // Zero is a process that this one can't see.
        if (peer.pid) |pid| if (pid != 0) switch (peer_process.stat(pid)) {
            .stat => |known| process = .{ .pid = pid, .started = known.started },
            .ended => return .{ .refused = .{ .text = ENDED } },
            .unknown => unreadable = true,
        };
        const of_daemon = if (process) |known| self.is_daemon(self.pref_path, known) else false;
        const answer = if (of_daemon) null else switch (self.ask(self, arena, .{ .process = process, .unreadable = unreadable, .method = method, .said = said })) {
            .older => return .{ .allowed = .{} },
            .away => return if (action_gate.appCommand(method) == null)
                .{ .allowed = .{ .pages = .state, .chats = .unchecked } }
            else
                .{ .refused = .{ .code = AWAY_CODE, .text = AWAY } },
            .answer => |answer| answer,
        };
        // Whoever has the number by now need not be who sent it.
        if (process) |known| if (!peer.isStill(known.started)) return .{ .refused = .{ .text = ENDED } };
        const found = answer orelse return .{ .allowed = .{} };
        if (found.refusal) |text| return .{ .refused = .{ .text = text } };
        return .{ .allowed = .{ .agent = found.agent, .pages = found.pages, .chats = if (found.private) .not_private else .all, .process = process, .unreadable = unreadable } };
    }

    /// What the app answered, without what its sender may not see. What the app
    /// did is done, so an answer that can't be checked loses its text and is no
    /// error. Frees `response`.
    pub fn answerAlloc(self: *const Check, allocator: std.mem.Allocator, whom: For, method: []const u8, said: ?std.json.Value, response: []u8) ![]u8 {
        var answer = response;
        errdefer allocator.free(answer);
        if (request_caller.answersNoChat(method)) return answer;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var unchecked = whom.chats == .unchecked;
        if (action_gate.withoutPagesAlloc(allocator, method, answer, whom.pages)) |shorter| {
            if (shorter) |text| {
                allocator.free(answer);
                answer = text;
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unchecked = true,
        }
        const blanked = blanked: {
            if (!unchecked) {
                if (whom.chats == .all) return answer;
                switch (self.ask(self, arena, .{ .process = whom.process, .unreadable = whom.unreadable, .method = method, .said = said, .response = answer })) {
                    .answer => |found| if (found.response) |text| break :blanked try allocator.dupe(u8, text),
                    .older, .away => {},
                }
            }
            break :blanked try blank_text.withoutTextAlloc(allocator, arena, answer, blank_text.UNCHECKED);
        };
        allocator.free(answer);
        return blanked;
    }
};

pub const Asked = union(enum) {
    answer: app_sender.Answer,
    /// It never knows the question.
    older,
    away,
};

/// `daemon` listens where the daemon does, and no other process can meanwhile.
fn isDaemon(pref_path: []const u8, process: Process) bool {
    var buffer: [std.fs.max_path_bytes + 64]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var listener = peer_process.ofListener(daemon_client.socketPath(fixed.allocator(), pref_path) catch return false);
    defer listener.close();
    return listener.pid == process.pid and listener.isStill(process.started);
}

fn askDaemon(self: *const Check, arena: std.mem.Allocator, asked: app_sender.Asked) Asked {
    const deadline = daemon_client.monotonicNowMs() + self.wait_ms;
    const endpoint = daemon_client.socketPath(arena, self.pref_path) catch return .away;
    const request = std.json.Stringify.valueAlloc(arena, .{ .id = 1, .method = app_sender.METHOD, .params = asked }, .{ .emit_null_optional_fields = false }) catch return .away;
    while (!self.stopping.load(.acquire)) {
        const left = deadline - daemon_client.monotonicNowMs();
        if (left <= 0) break;
        if (platform_ipc.requestAlloc(arena, endpoint, request, .{
            .max_message_bytes = daemon_client.MAX_RESPONSE_BYTES,
            .max_response_bytes = daemon_client.MAX_RESPONSE_BYTES,
            .timeout_ms = @intCast(left),
            .cancel = self.stopping,
        })) |response| {
            if (read(arena, response)) |answer| return answer;
        } else |err| if (err == error.MessageTooLarge) break;
        platform_runtime.sleepMillis(RETRY_MS);
    }
    return .away;
}

/// Null for one that is no answer yet: the daemon is busy, just starting, or
/// doesn't know this app so far.
fn read(arena: std.mem.Allocator, response: []const u8) ?Asked {
    const Reply = struct {
        result: ?app_sender.Answer = null,
        @"error": ?struct { code: []const u8 = "" } = null,
    };
    const reply = std.json.parseFromSliceLeaky(Reply, arena, response, .{ .ignore_unknown_fields = true }) catch return null;
    if (reply.@"error") |failure| return if (std.mem.eql(u8, failure.code, "method_not_found")) .older else null;
    const answer = reply.result orelse return null;
    return if (answer.known) .{ .answer = answer } else null;
}

const testing = std.testing;

/// A daemon that gives the same answer each time.
const Said = struct {
    threadlocal var answer: Asked = .away;
    threadlocal var asked: usize = 0;
    threadlocal var last: app_sender.Asked = .{ .method = "" };
    threadlocal var daemons: bool = false;
    const never: std.atomic.Value(bool) = .init(false);

    fn ask(_: *const Check, _: std.mem.Allocator, about: app_sender.Asked) Asked {
        asked += 1;
        last = about;
        return answer;
    }
    fn isIt(_: []const u8, _: Process) bool {
        return daemons;
    }
    fn check() Check {
        asked = 0;
        daemons = false;
        return .{ .pref_path = "/nowhere", .stopping = &never, .ask = ask, .is_daemon = isIt };
    }
};

const ALL: app_sender.Answer = .{ .known = true, .agent = false, .pages = .all, .private = false };

test "the app does for a sender what the daemon says of its process" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const check = Said.check();
    var peer = peer_process.ofProcess(peer_process.ownId());
    defer peer.close();

    Said.answer = .{ .answer = .{ .known = true, .agent = true, .pages = .state, .private = true } };
    const said: std.json.Value = .{ .string = "of itself" };
    const agents = check.sender(arena, peer, "chat.stop", said).allowed;
    try testing.expect(agents.agent and agents.pages == .state and agents.chats == .not_private);
    try testing.expectEqual(peer_process.identify(peer_process.ownId()).?, Said.last.process.?);
    try testing.expectEqualStrings("chat.stop", Said.last.method);
    try testing.expectEqualStrings("of itself", Said.last.said.?.string);
    Said.answer = .{ .answer = .{ .known = true, .agent = true, .pages = .all, .private = false, .refusal = "use the tool" } };
    try testing.expectEqualStrings("use the tool", check.sender(arena, peer, "terminal.write", null).refused.text);
    Said.answer = .{ .answer = ALL };
    try testing.expectEqualDeep(For{ .process = Said.last.process }, check.sender(arena, peer, "terminal.write", null).allowed);

    // The system didn't say who it is, or it is out of sight: the daemon decides.
    for ([_]?u32{ null, 0 }) |pid| {
        Said.asked = 0;
        _ = check.sender(arena, .{ .pid = pid }, "status", null).allowed;
        try testing.expect(Said.asked == 1 and Said.last.process == null);
    }

    // The daemon's own commands go on without a question.
    Said.answer = .away;
    Said.asked = 0;
    Said.daemons = true;
    try testing.expect(!check.sender(arena, peer, "terminal.write", null).allowed.agent);
    try testing.expectEqual(0, Said.asked);
}

test "the app says that it couldn't look at a sender" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const check = Said.check();
    Said.answer = .{ .answer = .{ .known = true, .agent = true, .pages = .state, .private = true } };
    const peer: peer_process.Peer = .{ .pid = peer_process.ownId() };
    // Without a free file handle nothing can be read about it.
    const usual = try std.posix.getrlimit(.NOFILE);
    const next = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
    _ = std.c.close(next);
    try std.posix.setrlimit(.NOFILE, .{ .cur = @intCast(next), .max = usual.max });
    const verdict = check.sender(arena, peer, "threads", null);
    try std.posix.setrlimit(.NOFILE, usual);
    try testing.expect(Said.last.process == null and Said.last.unreadable orelse false);
    // Also when it asks about the answer.
    Said.last = .{ .method = "" };
    testing.allocator.free(try check.answerAlloc(testing.allocator, verdict.allowed, "threads", null, try testing.allocator.dupe(u8, "{\"id\":1,\"result\":{}}")));
    try testing.expect(Said.last.process == null and Said.last.unreadable orelse false);
    // Whom it can read, and whom the system doesn't name, it says nothing of.
    for ([_]?u32{ peer_process.ownId(), 0, null }) |pid| {
        try testing.expect(check.sender(arena, .{ .pid = pid, .accepted = std.math.maxInt(u64) }, "threads", null).allowed.unreadable == null);
        try testing.expect(Said.last.unreadable == null);
    }
}

test "a sender that has ended, or whose number is another's by now, gets nothing done" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const check = Said.check();
    Said.answer = .{ .answer = ALL };
    try testing.expectEqualStrings(ENDED, check.sender(arena, .{ .pid = std.math.maxInt(i32) }, "status", null).refused.text);
    try testing.expectEqual(0, Said.asked);

    // This process has the number, but started after the connection was made.
    const reused: peer_process.Peer = .{ .pid = peer_process.ownId(), .accepted = peer_process.identify(peer_process.ownId()).?.started - 1 };
    for ([_]bool{ false, true }) |daemons| {
        Said.daemons = daemons;
        try testing.expectEqualStrings(ENDED, check.sender(arena, reused, "terminal.write", null).refused.text);
    }

    // It ended while the daemon looked.
    const Ending = struct {
        threadlocal var child: ?std.process.Child = null;
        fn ask(_: *const Check, _: std.mem.Allocator, _: app_sender.Asked) Asked {
            child.?.kill(testing.io);
            return .{ .answer = ALL };
        }
    };
    Ending.child = try std.process.spawn(testing.io, .{ .argv = &.{ "sleep", "60" } });
    var peer = peer_process.ofProcess(@intCast(Ending.child.?.id.?));
    defer peer.close();
    var ending = check;
    ending.ask = Ending.ask;
    Said.daemons = false;
    try testing.expectEqualStrings(ENDED, ending.sender(arena, peer, "terminal.write", null).refused.text);
}

test "without a daemon the app only shows things, and an older one leaves it as it was" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const check = Said.check();
    var peer = peer_process.ofProcess(peer_process.ownId());
    defer peer.close();
    Said.answer = .away;
    for (&action_gate.APP_READS) |method| {
        const whom = check.sender(arena, peer, method, null).allowed;
        try testing.expect(whom.pages == .state and whom.chats == .unchecked);
    }
    for (app_sender.OTHER_COMMANDS_FOR_TEST ++ [_][]const u8{ "terminal.write", "chat.send", "browser.status", "browser.screenshot", "not.a.command" }) |method| {
        const refused = check.sender(arena, peer, method, null).refused;
        try testing.expectEqualStrings(AWAY, refused.text);
        try testing.expectEqualStrings(AWAY_CODE, refused.code);
    }
    Said.answer = .older;
    try testing.expectEqualDeep(For{}, check.sender(arena, peer, "terminal.write", null).allowed);
}

test "an answer leaves out what its sender may not see" {
    const allocator = testing.allocator;
    const check = Said.check();
    const status = "{\"id\":1,\"ok\":true,\"result\":{\"pid\":7,\"title\":\"tulip\",\"browser\":{\"status\":\"ready\",\"url\":\"https://bank.example\"}}}";
    for ([_]struct { []const u8, For, Asked, []const []const u8, []const []const u8 }{
        .{ "status", .{}, .away, &.{ "tulip", "bank" }, &.{} },
        .{ "status", .{ .agent = true, .pages = .state }, .away, &.{ "tulip", "ready" }, &.{"bank"} },
        .{ "status", .{ .agent = true, .pages = .nothing }, .away, &.{"tulip"}, &.{ "bank", "ready" } },
        .{ "status", .{ .pages = .state, .chats = .unchecked }, .away, &.{ "\"pid\":7", "\"ok\":true" }, &.{ "tulip", "bank" } },
        // The daemon blanks private chats, or nothing of a chat is told.
        .{ "status", .{ .agent = true, .chats = .not_private }, .{ .answer = .{ .known = true, .agent = true, .pages = .all, .private = true, .response = "{\"blanked\":true}" } }, &.{"{\"blanked\":true}"}, &.{} },
        .{ "status", .{ .agent = true, .chats = .not_private }, .{ .answer = ALL }, &.{"\"pid\":7"}, &.{"tulip"} },
        .{ "status", .{ .agent = true, .chats = .not_private }, .away, &.{"\"pid\":7"}, &.{"tulip"} },
        .{ "browser.eval", .{ .agent = true, .chats = .not_private }, .away, &.{"tulip"}, &.{} },
    }) |case| {
        const method, const whom, Said.answer, const kept, const gone = case;
        errdefer std.debug.print("{s} {any}\n", .{ method, whom });
        const told = try check.answerAlloc(allocator, whom, method, null, try allocator.dupe(u8, status));
        defer allocator.free(told);
        for (kept) |text| try testing.expect(std.mem.indexOf(u8, told, text) != null);
        for (gone) |text| try testing.expect(std.mem.indexOf(u8, told, text) == null);
    }
}

test "the app waits a moment for a daemon that is away, busy or doesn't know it yet" {
    if (comptime !peer_process.supported) return error.SkipZigTest;
    const Daemon = struct {
        lines: []const []const u8,
        asked: std.atomic.Value(usize) = .init(0),
        done: std.atomic.Value(bool) = .init(false),
        endpoint: []const u8,

        fn run(self: *@This()) void {
            platform_ipc.serve(testing.allocator, self.endpoint, .{ .context = self, .should_stop = ends, .handle_request = answers }, .{}) catch {};
        }
        fn ends(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.done.load(.acquire);
        }
        fn answers(context: *anyopaque, request: []u8) anyerror![]u8 {
            defer testing.allocator.free(request);
            const self: *@This() = @ptrCast(@alignCast(context));
            // Without a word of who the app thinks it is.
            if (std.mem.indexOf(u8, request, "\"method\":\"app.sender\",\"params\":{\"process\":{\"pid\":5,\"started\":50},\"method\":\"status\"}") == null) return error.Unexpected;
            return testing.allocator.dupe(u8, self.lines[@min(self.asked.fetchAdd(1, .acq_rel), self.lines.len - 1)]);
        }
    };
    const NOT_YET = "{\"id\":1,\"result\":{\"known\":false,\"agent\":true,\"pages\":\"state\",\"private\":false}}";
    const BUSY = "{\"id\":1,\"error\":{\"code\":\"invalid_state\",\"data\":{\"reason\":\"busy\"}}}";
    const KNOWN = "{\"id\":1,\"ok\":true,\"result\":{\"known\":true,\"agent\":true,\"pages\":\"nothing\",\"private\":true,\"later\":1}}";
    var stopping: std.atomic.Value(bool) = .init(false);
    for ([_]struct { []const []const u8, std.meta.Tag(Asked) }{
        .{ &.{KNOWN}, .answer },
        .{ &.{ NOT_YET, BUSY, "nonsense", KNOWN }, .answer },
        .{ &.{"{\"id\":1,\"error\":{\"code\":\"method_not_found\",\"message\":\"app.sender\"}}"}, .older },
        // What leaves something out is no answer.
        .{ &.{"{\"id\":1,\"result\":{\"known\":true,\"agent\":false}}"}, .away },
        .{ &.{NOT_YET}, .away },
        .{ &.{}, .away },
    }) |case| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [std.fs.max_path_bytes]u8 = undefined;
        const pref_path = path[0..try tmp.dir.realPath(testing.io, &path)];
        var daemon: Daemon = .{ .lines = case[0], .endpoint = try daemon_client.socketPath(arena, pref_path) };
        const thread = if (case[0].len > 0) try std.Thread.spawn(.{}, Daemon.run, .{&daemon}) else null;
        defer if (thread) |running| {
            daemon.done.store(true, .release);
            platform_ipc.wake(testing.allocator, daemon.endpoint, .{});
            running.join();
        };
        const began = daemon_client.monotonicNowMs();
        const check: Check = .{ .pref_path = pref_path, .stopping = &stopping, .wait_ms = if (case[1] == .away) 400 else 10_000 };
        const answer = askDaemon(&check, arena, .{ .process = .{ .pid = 5, .started = 50 }, .method = "status" });
        try testing.expectEqual(case[1], std.meta.activeTag(answer));
        if (answer == .answer) try testing.expect(answer.answer.agent and answer.answer.pages == .nothing and answer.answer.private);
        if (case[1] == .away) try testing.expect(daemon_client.monotonicNowMs() - began >= 300);
        // The test itself listens there.
        const own = peer_process.identify(peer_process.ownId()).?;
        try testing.expectEqual(thread != null, isDaemon(pref_path, own));
        try testing.expect(!isDaemon(pref_path, .{ .pid = own.pid + 1, .started = own.started }));
    }
    // An app that ends waits for nobody.
    stopping.store(true, .release);
    const ending: Check = .{ .pref_path = "/nowhere", .stopping = &stopping, .wait_ms = 60_000 };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect(askDaemon(&ending, arena_state.allocator(), .{ .method = "status" }) == .away);
}
