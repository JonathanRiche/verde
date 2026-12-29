//! How `verde mcp` has the daemon make a tool call: it sends the call to the
//! daemon's MCP address and passes the answer on. The tools that act in the
//! desktop app go this way for a supervised chat, because the app does those
//! only for the daemon, which has asked the person first.
//!
//! The daemon finds out by itself which program is at the other end, as for any
//! client of that address, so the call counts as coming from this one. What only
//! this process knows goes along (`http.Said`) and can only lower what the call
//! may do.
//!
//! The person may take their time. The daemon notices when this end hangs up,
//! which happens when the client cancels or leaves, and takes its question back.

const std = @import("std");
const builtin = @import("builtin");
const endpoint_mod = @import("endpoint.zig");
const http = @import("http_server.zig");
const waiting = @import("waiting.zig");

pub const Call = struct {
    endpoint: endpoint_mod.Endpoint,
    caller_token: ?[]const u8 = null,
    said: http.Said = .{},
    /// A `tools/call` of `PROTOCOL`.
    request: []const u8,
    /// The client's side of it.
    wait: ?*waiting.Wait = null,
    silence_ms: i64 = 3 * std.time.ms_per_min,
};

/// Whatever the client speaks: `verde mcp` puts the answer into its form.
pub const PROTOCOL = "2025-11-25";
pub const CLIENT = "stdio";

pub const Error = error{
    /// Nothing was sent.
    NotReached,
    /// Without an answer. It may have been done.
    Lost,
    CallerGone,
    OutOfMemory,
};

const MAX_ANSWER_BYTES = 32 * 1024 * 1024;
const SLICE_MS = 200;

/// The daemon's answer, a JSON-RPC message without its line end.
pub fn sendAlloc(allocator: std.mem.Allocator, io: std.Io, call: Call) Error![]u8 {
    if (comptime builtin.os.tag == .windows) return error.NotReached;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const head = try headAlloc(arena_state.allocator(), call);
    defer std.crypto.secureZero(u8, head);

    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(call.endpoint.port) };
    const stream = address.connect(io, .{ .mode = .stream }) catch return error.NotReached;
    defer stream.close(io);
    var buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    // From here on the daemon may have it.
    for ([_][]const u8{ head, call.request }) |part| writer.interface.writeAll(part) catch return error.Lost;
    writer.interface.flush() catch return error.Lost;

    var answer: Answer = .{ .fd = stream.socket.handle, .wait = call.wait, .silence_ms = call.silence_ms };
    return answer.readAlloc(allocator) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => if (answer.left) error.CallerGone else error.Lost,
    };
}

fn headAlloc(arena: std.mem.Allocator, call: Call) error{OutOfMemory}![]u8 {
    var head: std.Io.Writer.Allocating = .init(arena);
    writeHead(&head.writer, call) catch return error.OutOfMemory;
    return head.written();
}

fn writeHead(w: *std.Io.Writer, call: Call) !void {
    try w.print("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nConnection: close\r\n", .{ call.endpoint.port, call.endpoint.token });
    try w.print("Content-Type: application/json\r\nContent-Length: {d}\r\nAccept: application/json, text/event-stream\r\n", .{call.request.len});
    try w.print("MCP-Protocol-Version: {s}\r\nX-Verde-MCP-Client: {s}\r\n", .{ PROTOCOL, CLIENT });
    // One with a line end in it is no token of Verde's.
    if (call.caller_token) |token| if (std.mem.findNone(u8, token, TOKEN_CHARACTERS) == null) try w.print("X-Verde-Caller: {s}\r\n", .{token});
    try w.print("{s}: ", .{http.SAID_HEADER});
    try std.json.Stringify.value(call.said, .{ .escape_unicode = true }, w);
    try w.writeAll("\r\n\r\n");
}

const TOKEN_CHARACTERS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-+/=";

/// The answer as it comes in, while the client may leave.
const Answer = struct {
    fd: std.Io.net.Socket.Handle,
    wait: ?*waiting.Wait,
    silence_ms: i64,
    buffer: [16 * 1024]u8 = undefined,
    /// The client doesn't want it any more.
    left: bool = false,
    waits: bool = false,
    reader: std.Io.Reader = undefined,

    fn readAlloc(self: *Answer, allocator: std.mem.Allocator) ![]u8 {
        self.reader = .{ .buffer = &self.buffer, .seek = 0, .end = 0, .vtable = &.{ .stream = stream } };
        var http_reader: std.http.Reader = .{ .in = &self.reader, .interface = undefined, .state = .ready, .max_head_len = self.buffer.len, .side = .response };
        const head: std.http.Client.Response.Head = try .parse(try http_reader.receiveHead());
        const events = std.ascii.startsWithIgnoreCase(head.content_type orelse "", "text/event-stream");
        var transfer: [4096]u8 = undefined;
        const body = http_reader.bodyReader(&transfer, head.transfer_encoding, head.content_length);
        if (!events) {
            const message = try body.allocRemaining(allocator, .limited(MAX_ANSWER_BYTES));
            errdefer allocator.free(message);
            if (message.len == 0) return error.NoAnswer;
            return message;
        }
        while (true) {
            var line: std.Io.Writer.Allocating = .init(allocator);
            defer line.deinit();
            _ = body.streamDelimiterLimit(&line.writer, '\n', .limited(MAX_ANSWER_BYTES)) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
            if (body.bufferedLen() == 0) return error.EndOfStream;
            body.toss(1);
            const message = std.mem.cutPrefix(u8, line.written(), "data: ") orelse continue;
            // The others only say that the call goes on. The client hears that
            // from this process.
            if (try isAnswer(allocator, message)) return allocator.dupe(u8, message);
        }
    }

    fn stream(reader: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Answer = @alignCast(@fieldParentPtr("reader", reader));
        const room = limit.slice(try w.writableSliceGreedy(1));
        if (!self.hasMore()) return error.ReadFailed;
        const len = std.c.recv(self.fd, room.ptr, room.len, 0);
        if (len < 0) return error.ReadFailed;
        if (len == 0) return error.EndOfStream;
        w.advance(@intCast(len));
        return @intCast(len);
    }

    /// Waits for it. False when nobody wants it any more, or the daemon has said
    /// nothing for too long.
    fn hasMore(self: *Answer) bool {
        var waited: i64 = 0;
        while (waited < self.silence_ms) : (waited += SLICE_MS) {
            var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, SLICE_MS) catch return false;
            if (ready > 0) return true;
            const wait = self.wait orelse continue;
            // So that the client can cancel, and hears that the call goes on.
            if (!self.waits) self.waits = if (wait.begin()) |_| true else |_| false;
            if (self.waits and !wait.pause(0) or wait.waits.closing.load(.acquire)) {
                self.left = true;
                return false;
            }
        }
        return false;
    }
};

fn isAnswer(allocator: std.mem.Allocator, message: []const u8) error{OutOfMemory}!bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, message, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else false;
    defer parsed.deinit();
    return parsed.value == .object and (parsed.value.object.contains("result") or parsed.value.object.contains("error"));
}

const testing = std.testing;

/// The daemon's side: a tool that answers at once, waits for the person, or
/// never looks up again.
const Daemon = struct {
    var answered: std.atomic.Value(bool) = .init(false);
    var waits: std.atomic.Value(bool) = .init(false);
    var withdrawn: std.atomic.Value(bool) = .init(false);

    server: http.Server,
    tmp: testing.TmpDir,

    fn begin() !Daemon {
        for ([_]*std.atomic.Value(bool){ &answered, &waits, &withdrawn }) |flag| flag.store(false, .release);
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
        var kept = try endpoint_mod.loadOrCreateForPort(testing.allocator, testing.io, root, try freePort());
        kept.deinit(testing.allocator);
        return .{ .server = try http.start(testing.allocator, root, handle), .tmp = tmp };
    }
    fn end(self: *Daemon) void {
        self.server.deinit();
        self.tmp.cleanup();
    }
    fn freePort() !u16 {
        // Verde itself may be running here.
        var probe = try @import("../platform/loopback_listener.zig").listen(testing.io, .{ .ip4 = .loopback(0) }, .{});
        defer probe.deinit(testing.io);
        return probe.socket.address.getPort();
    }
    fn handle(allocator: std.mem.Allocator, _: std.Io, body: []const u8, context: http.RequestContext) anyerror!?[]u8 {
        if (std.mem.indexOf(u8, body, "ask") != null) {
            try context.wait.?.begin();
            waits.store(true, .release);
            while (!answered.load(.acquire)) if (!context.wait.?.pause(20)) {
                withdrawn.store(true, .release);
                return error.CallerGone;
            };
        }
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const said = context.said orelse http.Said{};
        try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = 7, .result = .{
            .client = context.client_name,
            .protocol = context.protocol_version,
            .token = context.caller_token,
            .key = context.chat_key,
            .access = said.agent_access,
            .conversations = said.agent_conversations,
            .run = said.agent_run,
            .long = if (std.mem.indexOf(u8, body, "long") != null) &@as([100_000]u8, @splat('x')) else "",
        } }, .{}, &out.writer);
        try out.writer.writeByte('\n');
        return try out.toOwnedSlice();
    }
};

/// A client that hears each sign of life.
const Client = struct {
    wait: waiting.Wait,
    beats: std.atomic.Value(u32) = .init(0),

    fn init(waits: *waiting.Waits) Client {
        return .{ .wait = .{ .io = testing.io, .waits = waits, .caller = "stdio", .client = "stdio", .id = .{ .integer = 7 }, .token = null, .beat = beat, .hungUp = here } };
    }
    fn beat(wait: *waiting.Wait) anyerror!void {
        const self: *Client = @alignCast(@fieldParentPtr("wait", wait));
        _ = self.beats.fetchAdd(1, .acq_rel);
    }
    fn here(_: *waiting.Wait) bool {
        return false;
    }
};

const Sending = struct {
    call: Call,
    result: Error![]u8 = error.Lost,

    fn run(self: *Sending) void {
        self.result = sendAlloc(testing.allocator, testing.io, self.call);
    }
    fn until(flag: *std.atomic.Value(bool)) !void {
        for (0..2_000) |_| {
            if (flag.load(.acquire)) return;
            try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
        }
        return error.TestUnexpectedResult;
    }
};

test "a call that is handed over carries what its own process knows, and the answer comes back whole" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var daemon = try Daemon.begin();
    defer daemon.end();
    const endpoint = daemon.server.endpoint();
    for ([_]struct { Call, []const u8 }{
        .{ .{ .endpoint = endpoint, .request = "{\"id\":7,\"method\":\"tools/call\"}" }, "\"token\":null,\"key\":null,\"access\":null,\"conversations\":null,\"run\":null" },
        .{
            .{ .endpoint = endpoint, .request = "{\"id\":7,\"method\":\"tools/call\"}", .caller_token = "vct1.a.b.c", .said = .{ .agent_access = "", .agent_conversations = "k\u{fc}d chat\r\nX-Verde-Chat-Key: x ", .agent_run = "marked" } },
            "\"token\":\"vct1.a.b.c\",\"key\":null,\"access\":\"\",\"conversations\":\"k\u{fc}d chat\\r\\nX-Verde-Chat-Key: x \",\"run\":\"marked\"",
        },
        // One that is no token isn't sent.
        .{ .{ .endpoint = endpoint, .request = "{\"id\":7,\"method\":\"tools/call\",\"long\":1}", .caller_token = "a\r\nX-Verde-Chat-Key: x" }, "\"token\":null,\"key\":null" },
    }) |case| {
        const answer = try sendAlloc(testing.allocator, testing.io, case[0]);
        defer testing.allocator.free(answer);
        errdefer std.debug.print("{s}\n", .{answer[0..@min(answer.len, 400)]});
        try testing.expect(std.mem.indexOf(u8, answer, case[1]) != null);
        try testing.expect(std.mem.indexOf(u8, answer, "\"client\":\"stdio\",\"protocol\":\"" ++ PROTOCOL ++ "\"") != null);
        if (std.mem.indexOf(u8, case[0].request, "long") != null) try testing.expect(answer.len > 100_000);
    }
    var other = endpoint;
    other.port = try Daemon.freePort();
    try testing.expectError(error.NotReached, sendAlloc(testing.allocator, testing.io, .{ .endpoint = other, .request = "{}" }));
}

test "a call that is handed over waits for the person, and its question goes when the client leaves" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const ASK = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"ask\"}}";
    for ([_]enum { answers, cancels, ends, silent, daemon_ends }{ .answers, .cancels, .ends, .silent, .daemon_ends }) |what| {
        errdefer std.debug.print("{t}\n", .{what});
        var daemon = try Daemon.begin();
        var running = true;
        defer if (running) daemon.end();
        var waits: waiting.Waits = .{};
        var client: Client = .init(&waits);
        defer client.wait.end();
        var sending: Sending = .{ .call = .{ .endpoint = daemon.server.endpoint(), .request = ASK, .wait = &client.wait, .silence_ms = if (what == .silent) 400 else 60_000 } };
        const thread = try std.Thread.spawn(.{}, Sending.run, .{&sending});
        const asked = Sending.until(&Daemon.waits);
        // Until the client can be heard.
        for (0..2_000) |_| {
            if (client.beats.load(.acquire) > 0) break;
            try std.Io.sleep(testing.io, .fromMilliseconds(5), .awake);
        }
        switch (what) {
            .answers => Daemon.answered.store(true, .release),
            .cancels => {
                var params = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"requestId\":7}", .{});
                defer params.deinit();
                waits.cancelled(testing.io, "stdio", "stdio", params.value);
            },
            .ends => waits.closing.store(true, .release),
            .silent => {},
            .daemon_ends => {
                daemon.end();
                running = false;
            },
        }
        thread.join();
        try asked;
        try testing.expect(client.beats.load(.acquire) > 0);
        switch (what) {
            .answers => {
                const answer = try sending.result;
                defer testing.allocator.free(answer);
                try testing.expect(std.mem.startsWith(u8, answer, "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{"));
            },
            .cancels, .ends => {
                try testing.expectError(error.CallerGone, sending.result);
                try Sending.until(&Daemon.withdrawn);
            },
            .silent => try testing.expectError(error.Lost, sending.result),
            // It says that something ended.
            .daemon_ends => {
                const answer = try sending.result;
                defer testing.allocator.free(answer);
                try testing.expect(std.mem.indexOf(u8, answer, "\"error\"") != null);
            },
        }
    }
}
