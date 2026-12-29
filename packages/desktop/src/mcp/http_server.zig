//! Daemon-owned loopback Streamable HTTP transport for Verde MCP.

const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless");
const endpoint_mod = @import("endpoint.zig");
const telemetry = @import("telemetry.zig");
const waiting = @import("waiting.zig");
const caller_check = @import("../daemon/caller_check.zig");
const chat_keys = @import("../daemon/chat_keys.zig");
const agent_runs = @import("../platform/agent_runs.zig");
const loopback_listener = @import("../platform/loopback_listener.zig");

const log = std.log.scoped(.mcp_http);

pub const MODERN_PROTOCOL_VERSION = "2026-07-28";
pub const SUPPORTED_PROTOCOL_VERSIONS = [_][]const u8{
    MODERN_PROTOCOL_VERSION,
    "2025-11-25",
    "2025-06-18",
    "2025-03-26",
    "2024-11-05",
};
const MAX_REQUEST_BYTES: usize = 1024 * 1024;

/// Begins what a connection owns by itself; the agent's name follows.
pub const OWNER_PREFIX = "mcp:http:";

pub const RequestContext = struct {
    internal_task_watch: bool = false,
    protocol_version: []const u8,
    client_name: []const u8,
    owner: []const u8,
    transport: enum { streamable_http } = .streamable_http,
    /// `X-Verde-Caller` (contract R6): the calling turn's caller token, which
    /// the daemon verifies. Unverified until then.
    caller_token: ?[]const u8 = null,
    /// `X-Verde-Chat-Key` (daemon/chat_keys.zig): the calling turn's key,
    /// which the daemon looks up. Unverified until then.
    chat_key: ?[]const u8 = null,
    /// What the agent's entry says of the run it belongs to
    /// (platform/agent_runs.zig). Null when it says nothing.
    agent_run: ?[]const u8 = null,
    /// `caller_check.Ticket`, for a call without a key.
    ticket: ?[]const u8 = null,
    said: ?Said = null,
    /// For a tool that waits for a person.
    wait: ?*waiting.Wait = null,
};

/// What `verde mcp` knows of its caller when it hands a call over
/// (hand_over.zig): the same as it says to the daemon itself
/// (`request_caller.Agent`). None of it proves anything, and the daemon only ever
/// gives less for it, so it doesn't matter who sends this.
pub const Said = struct {
    agent_access: ?[]const u8 = null,
    agent_conversations: ?[]const u8 = null,
    agent_run: ?[]const u8 = null,

    /// One that can't be read says the least there is.
    const UNREADABLE: Said = .{ .agent_access = "" };
};
/// `Said` as JSON.
pub const SAID_HEADER = "X-Verde-Agent-Said";

/// A null response means the JSON-RPC message was a notification.
pub const Handler = *const fn (
    allocator: std.mem.Allocator,
    io: std.Io,
    request: []const u8,
    context: RequestContext,
) anyerror!?[]u8;

pub const Server = struct {
    state: *State,

    pub fn deinit(self: *Server) void {
        const state = self.state;
        const io = state.threaded.io();
        state.stopping.store(true, .release);
        state.waits.closing.store(true, .release);
        // Closing an AFD listener under a pending accept completes it with
        // STATUS_CANCELLED, which std treats as unreachable and panics, so on
        // Windows wake the accept with a loopback connection before closing.
        const woke = builtin.os.tag == .windows and
            wakeAcceptWithConnection(io, state.endpoint.port);
        if (woke) {
            state.thread.join();
            state.listener.deinit(io);
        } else {
            // Closing a listening fd from another thread does not reliably wake a
            // blocking accept on Linux. Shutdown is the std.Io cancellation path
            // for accept, so use it before closing and joining the server thread.
            const listener_stream: std.Io.net.Stream = .{ .socket = state.listener.socket };
            listener_stream.shutdown(io, .both) catch {};
            state.listener.deinit(io);
            state.thread.join();
        }
        state.endpoint.deinit(state.allocator);
        state.allocator.free(state.pref_path);
        state.threaded.deinit();
        state.allocator.destroy(state);
        self.* = undefined;
    }

    pub fn endpoint(self: *const Server) endpoint_mod.Endpoint {
        return self.state.endpoint;
    }
};

const State = struct {
    allocator: std.mem.Allocator,
    threaded: std.Io.Threaded,
    listener: std.Io.net.Server,
    endpoint: endpoint_mod.Endpoint,
    pref_path: []u8,
    handler: Handler,
    subscriptions: std.atomic.Value(u32) = .init(0),
    waits: waiting.Waits = .{},
    stopping: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
};

pub fn start(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    handler: Handler,
) !Server {
    const state = try allocator.create(State);
    errdefer allocator.destroy(state);
    state.* = .{
        .allocator = allocator,
        .threaded = .init(allocator, .{}),
        .listener = undefined,
        .endpoint = undefined,
        .pref_path = try allocator.dupe(u8, pref_path),
        .handler = handler,
    };
    errdefer allocator.free(state.pref_path);
    errdefer state.threaded.deinit();
    const io = state.threaded.io();

    var existing = try endpoint_mod.load(allocator, io, pref_path);
    defer if (existing) |*value| value.deinit(allocator);
    const preferred_port = if (existing) |value| value.port else endpoint_mod.DEFAULT_PORT;
    const bound = try bindLoopback(io, preferred_port);
    state.listener = bound.listener;
    errdefer state.listener.socket.close(io);
    state.endpoint = try endpoint_mod.loadOrCreateForPort(allocator, io, pref_path, bound.port);
    errdefer state.endpoint.deinit(allocator);

    state.thread = try std.Thread.spawn(.{}, acceptLoop, .{state});
    log.info("MCP Streamable HTTP listening on 127.0.0.1:{d}", .{bound.port});
    return .{ .state = state };
}

const BoundListener = struct {
    listener: std.Io.net.Server,
    port: u16,
};

fn bindLoopback(io: std.Io, preferred_port: u16) !BoundListener {
    if (try tryBind(io, preferred_port, loopback_listener.listen)) |listener| return .{ .listener = listener, .port = preferred_port };
    var offset: u16 = 0;
    while (offset < endpoint_mod.PORT_SCAN_COUNT) : (offset += 1) {
        const port = endpoint_mod.DEFAULT_PORT + offset;
        if (port == preferred_port) continue;
        if (try tryBind(io, port, loopback_listener.listen)) |listener| return .{ .listener = listener, .port = port };
    }
    return error.McpHttpPortUnavailable;
}

/// Null when this port can't be had, for whatever reason: one odd port must not
/// keep the daemon from starting.
fn tryBind(io: std.Io, port: u16, comptime listen: @TypeOf(loopback_listener.listen)) !?std.Io.net.Server {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    if (comptime builtin.os.tag == .windows) {
        // A refused loopback connect probe surfaces as error.Unexpected after
        // ~2s of SYN retries, so the probe below would mark every port busy and
        // fail daemon readiness: consult the TCP table instead.
        if (windowsLoopbackPortListening(port)) return null;
    } else {
        // Where a program listens on every address, macOS would let this one
        // have the loopback address of the same port.
        if (loopbackListenerActive(io, &address)) return null;
    }
    // Nobody may join this port: requests carry the bearer token and chat
    // keys. Provider MCP clients keep this URL across daemon restarts, so it
    // is bound again although the previous daemon's connections linger.
    return listen(io, address, .{}) catch |err| switch (err) {
        error.AddressInUse => null,
        error.Canceled => |canceled| return canceled,
        // Windows has more answers to an exclusive bind than are known here.
        // Sharing the port instead is never the way out.
        else => |other| {
            log.warn("MCP HTTP port {d} skipped, it cannot be bound: {s}", .{ port, @errorName(other) });
            return null;
        },
    };
}

/// One `MIB_TCPROW` (iphlpapi); addresses and ports are in network byte order.
const MibTcpRow = extern struct {
    state: u32,
    local_addr: u32,
    local_port: u32,
    remote_addr: u32,
    remote_port: u32,
};

const MIB_TCP_STATE_LISTEN: u32 = 2;
const ERROR_INSUFFICIENT_BUFFER: u32 = 122;

extern "iphlpapi" fn GetTcpTable(table: ?*anyopaque, size: *u32, order: i32) callconv(.winapi) u32;

fn tcpRowListensOnLoopbackPort(row: MibTcpRow, port: u16) bool {
    if (row.state != MIB_TCP_STATE_LISTEN) return false;
    if (std.mem.bigToNative(u16, @truncate(row.local_port)) != port) return false;
    const addr = std.mem.bigToNative(u32, row.local_addr);
    return addr == 0x7f000001 or addr == 0;
}

/// Reports a TCP listener on 127.0.0.1:port or 0.0.0.0:port. When the table
/// cannot be read the caller falls back to a plain bind.
fn windowsLoopbackPortListening(port: u16) bool {
    const allocator = std.heap.page_allocator;
    var size: u32 = 0;
    var attempts: usize = 0;
    while (attempts < 4) : (attempts += 1) {
        const buffer = allocator.alignedAlloc(u8, .of(u32), @max(size, @sizeOf(u32))) catch return false;
        defer allocator.free(buffer);
        switch (GetTcpTable(buffer.ptr, &size, 0)) {
            0 => {
                const count = std.mem.readInt(u32, buffer[0..4], .little);
                const rows_bytes = buffer[@sizeOf(u32)..];
                const available = rows_bytes.len / @sizeOf(MibTcpRow);
                const rows: [*]align(1) const MibTcpRow = @ptrCast(rows_bytes.ptr);
                for (rows[0..@min(count, available)]) |row| {
                    if (tcpRowListensOnLoopbackPort(row, port)) return true;
                }
                return false;
            },
            ERROR_INSUFFICIENT_BUFFER => continue,
            else => return false,
        }
    }
    return false;
}

fn loopbackListenerActive(io: std.Io, address: *const std.Io.net.IpAddress) bool {
    var stream = address.connect(io, .{ .mode = .stream }) catch |err| return switch (err) {
        error.ConnectionRefused => false,
        else => true,
    };
    stream.close(io);
    return true;
}

fn wakeAcceptWithConnection(io: std.Io, port: u16) bool {
    const address = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return false;
    var stream = address.connect(io, .{ .mode = .stream }) catch return false;
    stream.close(io);
    return true;
}

fn acceptLoop(state: *State) void {
    const io = state.threaded.io();
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    while (!state.stopping.load(.acquire)) {
        const stream = state.listener.accept(io) catch |err| switch (err) {
            error.SocketNotListening, error.Canceled => return,
            else => {
                if (!state.stopping.load(.acquire)) log.warn("MCP HTTP accept failed: {s}", .{@errorName(err)});
                continue;
            },
        };
        if (state.stopping.load(.acquire)) {
            stream.close(io);
            return;
        }
        group.concurrent(io, handleConnection, .{ state, stream }) catch |err| {
            log.warn("MCP HTTP worker spawn failed: {s}", .{@errorName(err)});
            stream.close(io);
        };
    }
}

fn handleConnection(state: *State, stream: std.Io.net.Stream) void {
    const io = state.threaded.io();
    defer stream.close(io);
    var send_buffer: [8 * 1024]u8 = undefined;
    var receive_buffer: [32 * 1024]u8 = undefined;
    var connection_reader = stream.reader(io, &receive_buffer);
    var connection_writer = stream.writer(io, &send_buffer);
    var server: std.http.Server = .init(&connection_reader.interface, &connection_writer.interface);
    var request = server.receiveHead() catch return;
    handleRequest(state, io, &request, stream) catch |err| {
        log.warn("MCP HTTP request failed: {s}", .{@errorName(err)});
    };
}

const RequestHeaders = struct {
    authorization: [96]u8 = undefined,
    authorization_len: usize = 0,
    origin: [256]u8 = undefined,
    origin_len: usize = 0,
    protocol_version: [32]u8 = undefined,
    protocol_version_len: usize = 0,
    method: [64]u8 = undefined,
    method_len: usize = 0,
    name: [128]u8 = undefined,
    name_len: usize = 0,
    client: [64]u8 = undefined,
    client_len: usize = 0,
    takes_events: bool = false,
    tool_timeout: [16]u8 = undefined,
    tool_timeout_len: usize = 0,
    caller: [512]u8 = undefined,
    caller_len: usize = 0,
    chat_key: [chat_keys.KEY_LEN]u8 = undefined,
    chat_key_state: enum { absent, usable, malformed } = .absent,
    run: agent_runs.Number = undefined,
    run_state: enum { absent, empty, usable, malformed } = .absent,
    passes_run: bool = false,
    said: [2048]u8 = undefined,
    said_len: usize = 0,
    said_state: enum { absent, usable, malformed } = .absent,

    fn authorizationValue(self: *const RequestHeaders) []const u8 {
        return self.authorization[0..self.authorization_len];
    }

    fn originValue(self: *const RequestHeaders) ?[]const u8 {
        return if (self.origin_len == 0) null else self.origin[0..self.origin_len];
    }

    fn protocolVersion(self: *const RequestHeaders) ?[]const u8 {
        return if (self.protocol_version_len == 0) null else self.protocol_version[0..self.protocol_version_len];
    }

    fn methodValue(self: *const RequestHeaders) ?[]const u8 {
        return if (self.method_len == 0) null else self.method[0..self.method_len];
    }

    fn nameValue(self: *const RequestHeaders) ?[]const u8 {
        return if (self.name_len == 0) null else self.name[0..self.name_len];
    }

    /// A header that is no key still says that a key was meant, so it is
    /// passed on as one that proves nothing.
    fn chatKeyValue(self: *const RequestHeaders) ?[]const u8 {
        return switch (self.chat_key_state) {
            .absent => null,
            .usable => &self.chat_key,
            .malformed => "",
        };
    }

    /// The number, `NONE` from an entry that would have passed one on, or a
    /// text that is no number for one that can't be right.
    fn agentRunValue(self: *const RequestHeaders) ?[]const u8 {
        return switch (self.run_state) {
            .usable => &self.run,
            .malformed => "",
            .empty => agent_runs.NONE,
            .absent => if (self.passes_run) agent_runs.NONE else null,
        };
    }

    fn saidValue(self: *const RequestHeaders, arena: std.mem.Allocator) ?Said {
        return switch (self.said_state) {
            .absent => null,
            .malformed => Said.UNREADABLE,
            .usable => std.json.parseFromSliceLeaky(Said, arena, self.said[0..self.said_len], .{ .ignore_unknown_fields = true }) catch Said.UNREADABLE,
        };
    }

    fn clientValue(self: *const RequestHeaders) []const u8 {
        return if (self.client_len == 0) "unknown" else self.client[0..self.client_len];
    }
};

/// One tool call that waits. A client that takes an event stream gets its
/// headers at once and then something every few seconds; the others hear
/// nothing until the end, as every client did before.
const HttpWait = struct {
    wait: waiting.Wait,
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    socket: std.Io.net.Socket,
    streams: bool,
    protocol_version: []const u8,
    buffer: [1024]u8 = undefined,
    body: ?std.http.BodyWriter = null,

    fn beat(wait: *waiting.Wait) anyerror!void {
        const self: *HttpWait = @alignCast(@fieldParentPtr("wait", wait));
        if (!self.streams) return;
        if (self.body == null) self.body = try self.request.respondStreaming(&self.buffer, .{ .respond_options = .{
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/event-stream" },
                .{ .name = "cache-control", .value = "no-cache" },
                .{ .name = "x-accel-buffering", .value = "no" },
                .{ .name = "mcp-protocol-version", .value = self.protocol_version },
            },
        } });
        const body = &self.body.?;
        // The comment keeps the connection; the message counts for clients that
        // measure the call itself.
        try body.writer.writeAll(": waiting for the answer\n\n");
        if (try wait.progressAlloc(self.allocator)) |message| {
            defer self.allocator.free(message);
            try body.writer.print("event: message\ndata: {s}\n\n", .{message});
        }
        try body.writer.flush();
        try body.flush();
    }

    fn hungUp(wait: *waiting.Wait) bool {
        const self: *HttpWait = @alignCast(@fieldParentPtr("wait", wait));
        return peerClosed(self.socket);
    }

    /// Whether the client was still there for what was just sent to it. One that
    /// has closed answers data with a reset.
    fn wasHeard(self: *HttpWait, stream: std.Io.net.Stream) bool {
        if (comptime builtin.os.tag == .windows) return true;
        // It closes when it has read the end. One that takes its time is there.
        stream.shutdown(self.wait.io, .send) catch return false;
        var fds = [_]std.posix.pollfd{.{ .fd = self.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        _ = std.posix.poll(&fds, 1_000) catch {};
        var failure: c_int = 0;
        var len: std.posix.socklen_t = @sizeOf(c_int);
        if (std.c.getsockopt(self.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.ERROR, &failure, &len) != 0) return false;
        return failure == 0;
    }

    /// The last message of the stream. A cancelled call gets no answer.
    fn finish(self: *HttpWait, message: []const u8) !void {
        const body = &self.body.?;
        if (self.wait.is(.gone)) return body.end() catch {};
        try body.writer.print("event: message\ndata: {s}\n\n", .{message});
        try body.end();
    }
};

/// Whether the other end is closed, without waiting and without reading what it
/// may still have sent.
fn peerClosed(socket: std.Io.net.Socket) bool {
    // Windows says it only to who writes, which every beat does.
    if (comptime builtin.os.tag == .windows) return false;
    var byte: [1]u8 = undefined;
    const got = std.c.recv(socket.handle, &byte, 1, std.posix.MSG.PEEK | std.posix.MSG.DONTWAIT);
    if (got >= 0) return got == 0;
    return switch (std.posix.errno(got)) {
        .AGAIN, .INTR => false,
        else => true,
    };
}

fn handleRequest(state: *State, io: std.Io, request: *std.http.Server.Request, stream: std.Io.net.Stream) !void {
    const started_ns = monotonicTimestampNs(io);
    var headers: RequestHeaders = .{};
    collectHeaders(request, &headers);
    if (!std.mem.eql(u8, request.head.target, "/mcp")) {
        recordHttpFailure(state, io, &headers, "transport", null, -32601, "MCP endpoint not found", started_ns);
        return respondJsonRpcError(request, .not_found, .null, -32601, "MCP endpoint not found");
    }
    if (request.head.method != .POST) {
        // Streamable HTTP clients may probe GET to discover whether the
        // optional server-to-client event stream is available. A 405 is the
        // supported no-stream response, not a failed MCP call.
        if (request.head.method != .GET) {
            recordHttpFailure(state, io, &headers, "transport", null, -32600, "HTTP method must be POST", started_ns);
        }
        const allow_headers = [_]std.http.Header{.{ .name = "allow", .value = "POST" }};
        return request.respond("", .{ .status = .method_not_allowed, .keep_alive = false, .extra_headers = &allow_headers });
    }
    if (!contentTypeIsJson(request.head.content_type)) {
        recordHttpFailure(state, io, &headers, "transport", null, -32600, "Content-Type must be application/json", started_ns);
        return respondJsonRpcError(request, .unsupported_media_type, .null, -32600, "Content-Type must be application/json");
    }

    if (!authorized(headers.authorizationValue(), state.endpoint.token)) {
        recordHttpFailure(state, io, &headers, "transport", null, -32001, "unauthorized", started_ns);
        return respondJsonRpcError(request, .unauthorized, .null, -32001, "unauthorized");
    }
    if (!originAllowed(headers.originValue(), state.endpoint.port)) {
        recordHttpFailure(state, io, &headers, "transport", null, -32002, "origin not allowed", started_ns);
        return respondJsonRpcError(request, .forbidden, .null, -32002, "origin not allowed");
    }

    const body_reader = try request.readerExpectContinue(&.{});
    const body = body_reader.allocRemaining(state.allocator, .limited(MAX_REQUEST_BYTES)) catch |err| switch (err) {
        error.StreamTooLong => {
            recordHttpFailure(state, io, &headers, "transport", null, -32600, "request too large", started_ns);
            return respondJsonRpcError(request, .payload_too_large, .null, -32600, "request too large");
        },
        else => return err,
    };
    defer state.allocator.free(body);

    var parsed = std.json.parseFromSlice(std.json.Value, state.allocator, body, .{}) catch {
        recordHttpFailure(state, io, &headers, "invalid", null, -32700, "invalid JSON", started_ns);
        return respondJsonRpcError(request, .bad_request, .null, -32700, "invalid JSON");
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        recordHttpFailure(state, io, &headers, "invalid", null, -32600, "request must be an object", started_ns);
        return respondJsonRpcError(request, .bad_request, .null, -32600, "request must be an object");
    }
    const id_value = parsed.value.object.get("id") orelse .null;
    if (headless.protocol.tooDeep(body)) {
        recordHttpFailure(state, io, &headers, "invalid", null, -32600, headless.protocol.JSON_TOO_DEEP, started_ns);
        return respondJsonRpcError(request, .bad_request, plainId(id_value), -32600, headless.protocol.JSON_TOO_DEEP);
    }
    const method = jsonString(parsed.value.object.get("method") orelse .null) orelse {
        recordHttpFailure(state, io, &headers, "invalid", null, -32600, "missing method", started_ns);
        return respondJsonRpcError(request, .bad_request, id_value, -32600, "missing method");
    };
    const params = parsed.value.object.get("params") orelse .null;
    const tool_name = requestName(method, params);
    const protocol_version = requestProtocolVersion(headers.protocolVersion(), params, method) orelse {
        recordHttpFailure(state, io, &headers, method, tool_name, -32022, "unsupported or missing protocol version", started_ns);
        return respondUnsupportedProtocolVersion(
            request,
            id_value,
            requestedProtocolVersion(headers.protocolVersion(), params) orelse "missing",
        );
    };
    if (std.mem.eql(u8, protocol_version, MODERN_PROTOCOL_VERSION)) {
        validateModernHeaders(&headers, method, params) catch {
            recordHttpFailure(state, io, &headers, method, tool_name, -32020, "MCP headers do not match the JSON-RPC request", started_ns);
            return respondJsonRpcError(request, .bad_request, id_value, -32020, "MCP headers do not match the JSON-RPC request");
        };
    }

    var client_buffer: [64]u8 = undefined;
    const client_name = sanitizeClientName(&headers, &client_buffer);
    var owner_buffer: [96]u8 = undefined;
    const owner = try std.fmt.bufPrint(&owner_buffer, OWNER_PREFIX ++ "{s}", .{client_name});
    // A key says which chat calls, and the daemon looks at the caller only if it
    // wants to. Without one the system has to say who it is, which takes a
    // moment, so only for what asks the daemon.
    var ticket: ?caller_check.Ticket = null;
    defer if (ticket) |*open| open.end();
    if (headers.chatKeyValue() != null) {
        if (std.mem.eql(u8, method, "tools/call")) ticket = .forKeyed(clientPort(stream.socket), state.endpoint.port);
    } else for ([_][]const u8{ "tools/call", "tasks/", "subscriptions/" }) |asking| {
        if (std.mem.startsWith(u8, method, asking)) ticket = .forClient(clientPort(stream.socket), state.endpoint.port);
    }
    const ticket_number: ?[]const u8 = if (ticket) |*open| open.text() else null;
    if (std.mem.eql(u8, method, "subscriptions/listen")) return taskSubscription(state, io, request, id_value, params, .{
        .protocol_version = protocol_version,
        .client_name = client_name,
        .owner = owner,
        .ticket = ticket_number,
    });
    const caller_token: ?[]const u8 = if (headers.caller_len == 0) null else headers.caller[0..headers.caller_len];
    const caller = headers.chatKeyValue() orelse caller_token orelse "";
    if (std.mem.eql(u8, method, "notifications/cancelled")) state.waits.cancelled(io, caller, client_name, params);
    var call: HttpWait = .{
        .wait = .{
            .io = io,
            .waits = &state.waits,
            .caller = caller,
            .client = client_name,
            .id = id_value,
            .token = waiting.progressToken(params),
            .beat = HttpWait.beat,
            .hungUp = HttpWait.hungUp,
            .limit_ms = waiting.limitMs(client_name, if (headers.tool_timeout_len == 0) null else headers.tool_timeout[0..headers.tool_timeout_len]),
        },
        .allocator = state.allocator,
        .request = request,
        .socket = stream.socket,
        // Verde's extension for Pi, as it is installed, asks for events and
        // reads only plain JSON.
        .streams = headers.takes_events and request.head.version == .@"HTTP/1.1" and !std.mem.eql(u8, client_name, "pi"),
        .protocol_version = protocol_version,
    };
    defer call.wait.end();
    defer call.wait.settle(false);
    var said_arena = std.heap.ArenaAllocator.init(state.allocator);
    defer said_arena.deinit();
    const response = state.handler(state.allocator, io, body, .{
        .protocol_version = protocol_version,
        .client_name = client_name,
        .owner = owner,
        .caller_token = caller_token,
        .chat_key = headers.chatKeyValue(),
        .agent_run = headers.agentRunValue(),
        .ticket = ticket_number,
        .said = headers.saidValue(said_arena.allocator()),
        .wait = &call.wait,
    }) catch |err| {
        recordHttpFailure(state, io, &headers, method, tool_name, -32603, @errorName(err), started_ns);
        if (call.body != null) {
            const message = try jsonRpcErrorAlloc(state.allocator, id_value, -32603, @errorName(err));
            defer state.allocator.free(message);
            return call.finish(message);
        }
        return respondJsonRpcError(request, .internal_server_error, id_value, -32603, @errorName(err));
    };
    if (response) |bytes| {
        defer state.allocator.free(bytes);
        const message = std.mem.trimEnd(u8, bytes, "\r\n");
        const gone = call.wait.is(.gone);
        // macOS doesn't say afterwards that one had left before.
        const left = call.wait.receipt != null and peerClosed(stream.socket);
        const sent = if (call.body != null) call.finish(message) else respondJson(request, .ok, message, protocol_version);
        if (call.wait.receipt != null) call.wait.settle(if (sent) |_| !left and call.wasHeard(stream) else |_| false);
        return if (gone) {} else sent;
    }
    return request.respond("", .{ .status = .accepted, .keep_alive = false });
}

/// The port that the client connected from. Zero when the system doesn't say.
fn clientPort(socket: std.Io.net.Socket) u16 {
    if (comptime builtin.os.tag == .windows) return 0;
    var address: std.posix.sockaddr.in = undefined;
    var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
    if (std.c.getpeername(socket.handle, @ptrCast(&address), &len) != 0 or address.family != std.posix.AF.INET) return 0;
    return std.mem.bigToNative(u16, address.port);
}

/// An id is a text or a number. Anything else is not repeated.
pub fn plainId(id: std.json.Value) std.json.Value {
    return if (id == .object or id == .array) .null else id;
}

fn taskCapability(params: std.json.Value) bool {
    if (params != .object) return false;
    const meta = params.object.get("_meta") orelse return false;
    if (meta != .object) return false;
    const caps = meta.object.get("io.modelcontextprotocol/clientCapabilities") orelse return false;
    if (caps != .object) return false;
    const extensions = caps.object.get("extensions") orelse return false;
    return extensions == .object and extensions.object.contains("io.modelcontextprotocol/tasks");
}

fn writeSse(body: *std.http.BodyWriter, allocator: std.mem.Allocator, value: anytype) !void {
    const encoded = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(encoded);
    try body.writer.print("event: message\ndata: {s}\n\n", .{encoded});
    try body.writer.flush();
    try body.flush();
}

/// The stream waits on daemon event signals. Reconnection snapshots every task,
/// so completion between creation and subscription cannot be missed.
fn taskSubscription(state: *State, io: std.Io, request: *std.http.Server.Request, id: std.json.Value, params: std.json.Value, context: RequestContext) !void {
    if (!std.mem.eql(u8, context.protocol_version, MODERN_PROTOCOL_VERSION) or !taskCapability(params)) {
        const encoded = try std.json.Stringify.valueAlloc(state.allocator, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{
            .code = @as(i32, -32021),
            .message = "Missing required client capability",
            .data = .{ .requiredCapabilities = .{ .extensions = .{ .@"io.modelcontextprotocol/tasks" = .{} } } },
        } }, .{});
        defer state.allocator.free(encoded);
        return respondJson(request, .bad_request, encoded, MODERN_PROTOCOL_VERSION);
    }
    const notifications = if (params == .object) params.object.get("notifications") orelse .null else .null;
    const ids = if (notifications == .object) notifications.object.get("taskIds") orelse .null else .null;
    if (ids != .array or ids.array.items.len == 0 or ids.array.items.len > 64)
        return respondJsonRpcError(request, .bad_request, id, -32602, "taskIds must contain 1 to 64 task ids");
    for (ids.array.items) |value| if (value != .string) return respondJsonRpcError(request, .bad_request, id, -32602, "taskIds must be strings");
    if (state.subscriptions.fetchAdd(1, .acq_rel) >= 32) {
        _ = state.subscriptions.fetchSub(1, .release);
        return respondJsonRpcError(request, .service_unavailable, id, -32000, "subscription capacity reached");
    }
    defer _ = state.subscriptions.fetchSub(1, .release);
    var revisions: [64]i64 = @splat(-1);
    var stream_context = context;
    stream_context.internal_task_watch = true;
    const first_request = try std.json.Stringify.valueAlloc(state.allocator, .{ .task_ids = ids, .wait_ms = 0 }, .{});
    defer state.allocator.free(first_request);
    const first = (try state.handler(state.allocator, io, first_request, stream_context)) orelse return error.InvalidResponse;
    defer state.allocator.free(first);
    var first_parsed = try std.json.parseFromSlice(std.json.Value, state.allocator, first, .{});
    defer first_parsed.deinit();
    if (first_parsed.value != .object or !first_parsed.value.object.contains("result"))
        return respondJsonRpcError(request, .bad_request, id, -32602, "unknown or unavailable task");
    var buffer: [4096]u8 = undefined;
    var body = try request.respondStreaming(&buffer, .{ .respond_options = .{
        .keep_alive = false,
        .extra_headers = &.{ .{ .name = "content-type", .value = "text/event-stream" }, .{ .name = "cache-control", .value = "no-cache" }, .{ .name = "mcp-protocol-version", .value = MODERN_PROTOCOL_VERSION } },
    } });
    const subscription_meta = .{ .@"io.modelcontextprotocol/subscriptionId" = id };
    try writeSse(&body, state.allocator, .{ .jsonrpc = "2.0", .method = "notifications/subscriptions/acknowledged", .params = .{ .notifications = .{ .taskIds = ids }, ._meta = subscription_meta } });
    try writeTaskUpdates(&body, state.allocator, first_parsed.value, &revisions, id);
    while (!state.stopping.load(.acquire)) {
        const started = monotonicTimestampNs(io);
        const watch = try std.json.Stringify.valueAlloc(state.allocator, .{ .task_ids = ids, .revisions = revisions[0..ids.array.items.len], .wait_ms = 25000 }, .{});
        defer state.allocator.free(watch);
        const reply = (try state.handler(state.allocator, io, watch, stream_context)) orelse return error.InvalidResponse;
        defer state.allocator.free(reply);
        var parsed = try std.json.parseFromSlice(std.json.Value, state.allocator, reply, .{});
        defer parsed.deinit();
        try writeTaskUpdates(&body, state.allocator, parsed.value, &revisions, id);
        try body.writer.writeAll(": keep-alive\n\n");
        try body.writer.flush();
        try body.flush();
        // A saturated daemon parking pool returns immediately; pace that
        // exceptional path rather than spinning. Normal changes wake instantly.
        if (elapsedMs(io, started) < 20) try io.sleep(.fromMilliseconds(50), .awake);
    }
    try writeSse(&body, state.allocator, .{ .jsonrpc = "2.0", .id = id, .result = .{ .resultType = "complete" } });
    try body.end();
}

fn writeTaskUpdates(body: *std.http.BodyWriter, allocator: std.mem.Allocator, envelope: std.json.Value, revisions: *[64]i64, subscription: std.json.Value) !void {
    if (envelope != .object) return error.InvalidResponse;
    const result = envelope.object.get("result") orelse return error.InvalidResponse;
    const tasks = result.object.get("tasks") orelse return error.InvalidResponse;
    if (tasks != .array or tasks.array.items.len > 64) return error.InvalidResponse;
    for (tasks.array.items, 0..) |entry, index| {
        const revision = entry.object.get("revision").?.integer;
        if (revisions[index] == revision) continue;
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var task = entry.object.get("task").?;
        var fields = try task.object.clone(arena);
        var meta: std.json.ObjectMap = .empty;
        try meta.put(arena, "io.modelcontextprotocol/subscriptionId", subscription);
        try fields.put(arena, "_meta", .{ .object = meta });
        task = .{ .object = fields };
        try writeSse(body, allocator, .{ .jsonrpc = "2.0", .method = "notifications/tasks", .params = task });
        revisions[index] = revision;
    }
}

fn recordHttpFailure(
    state: *State,
    io: std.Io,
    headers: *const RequestHeaders,
    method: []const u8,
    tool: ?[]const u8,
    code: i64,
    detail: []const u8,
    started_ns: u64,
) void {
    var client_buffer: [64]u8 = undefined;
    const client_name = sanitizeClientName(headers, &client_buffer);
    telemetry.append(state.allocator, io, state.pref_path, .{
        .transport = "streamable_http",
        .client = client_name,
        .method = method,
        .tool = tool,
        .ok = false,
        .code = code,
        .detail = detail,
        .duration_ms = elapsedMs(io, started_ns),
    }) catch |err| log.warn("MCP HTTP telemetry append failed: {s}", .{@errorName(err)});
}

fn monotonicTimestampNs(io: std.Io) u64 {
    const timestamp = std.Io.Clock.awake.now(io);
    return @intCast(@max(timestamp.nanoseconds, 0));
}

fn elapsedMs(io: std.Io, started_ns: u64) u64 {
    const now_ns = monotonicTimestampNs(io);
    return if (now_ns >= started_ns) (now_ns - started_ns) / std.time.ns_per_ms else 0;
}

fn collectHeaders(request: *const std.http.Server.Request, out: *RequestHeaders) void {
    var iterator = request.iterateHeaders();
    while (iterator.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            out.authorization_len = copyHeader(&out.authorization, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "origin")) {
            out.origin_len = copyHeader(&out.origin, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "mcp-protocol-version")) {
            out.protocol_version_len = copyHeader(&out.protocol_version, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "mcp-method")) {
            out.method_len = copyHeader(&out.method, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "mcp-name")) {
            out.name_len = copyHeader(&out.name, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-verde-mcp-client")) {
            out.client_len = copyHeader(&out.client, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "accept")) {
            if (std.ascii.findIgnoreCase(header.value, "text/event-stream") != null) out.takes_events = true;
        } else if (std.ascii.eqlIgnoreCase(header.name, waiting.LIMIT_HEADER)) {
            out.tool_timeout_len = copyHeader(&out.tool_timeout, header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-verde-caller")) {
            // Longer values are not tokens this daemon minted; drop them.
            out.caller_len = if (header.value.len <= out.caller.len) copyHeader(&out.caller, header.value) else 0;
        } else if (std.ascii.eqlIgnoreCase(header.name, chat_keys.HEADER)) {
            // Two of them cannot both be the chat's.
            if (out.chat_key_state == .absent and chat_keys.isKey(header.value)) {
                @memcpy(&out.chat_key, header.value);
                out.chat_key_state = .usable;
            } else out.chat_key_state = .malformed;
        } else if (std.ascii.eqlIgnoreCase(header.name, agent_runs.HEADER)) {
            // An agent that can't fill the placeholder in sends it as it is.
            if (isPlaceholder(header.value)) continue;
            if (out.run_state != .absent) {
                out.run_state = .malformed;
            } else if (header.value.len == 0) {
                out.run_state = .empty;
            } else if (agent_runs.isNumber(header.value)) {
                @memcpy(&out.run, header.value);
                out.run_state = .usable;
            } else out.run_state = .malformed;
        } else if (std.ascii.eqlIgnoreCase(header.name, agent_runs.PASSES_HEADER)) {
            out.passes_run = header.value.len > 0 and !isPlaceholder(header.value);
        } else if (std.ascii.eqlIgnoreCase(header.name, SAID_HEADER)) {
            const whole = out.said_state == .absent and header.value.len <= out.said.len;
            out.said_len = copyHeader(&out.said, header.value);
            out.said_state = if (whole) .usable else .malformed;
        }
    }
}

fn isPlaceholder(value: []const u8) bool {
    return std.mem.startsWith(u8, value, "${") or std.mem.startsWith(u8, value, "{env:");
}

fn copyHeader(buffer: []u8, value: []const u8) usize {
    const count = @min(buffer.len, value.len);
    @memcpy(buffer[0..count], value[0..count]);
    return count;
}

fn contentTypeIsJson(value: ?[]const u8) bool {
    const content_type = value orelse return false;
    const media_type = if (std.mem.indexOfScalar(u8, content_type, ';')) |index| content_type[0..index] else content_type;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, media_type, &std.ascii.whitespace), "application/json");
}

fn authorized(value: []const u8, token: []const u8) bool {
    const prefix = "Bearer ";
    if (!std.ascii.startsWithIgnoreCase(value, prefix)) return false;
    const candidate = value[prefix.len..];
    if (candidate.len != token.len) return false;
    return std.crypto.timing_safe.eql([endpoint_mod.TOKEN_HEX_LEN]u8, candidate[0..endpoint_mod.TOKEN_HEX_LEN].*, token[0..endpoint_mod.TOKEN_HEX_LEN].*);
}

fn originAllowed(origin: ?[]const u8, port: u16) bool {
    const value = origin orelse return true;
    var first_buffer: [64]u8 = undefined;
    const first = std.fmt.bufPrint(&first_buffer, "http://127.0.0.1:{d}", .{port}) catch return false;
    if (std.mem.eql(u8, value, first)) return true;
    var second_buffer: [64]u8 = undefined;
    const second = std.fmt.bufPrint(&second_buffer, "http://localhost:{d}", .{port}) catch return false;
    return std.ascii.eqlIgnoreCase(value, second);
}

fn requestProtocolVersion(header: ?[]const u8, params: std.json.Value, method: []const u8) ?[]const u8 {
    if (header) |value| {
        if (supportedProtocolVersion(value)) return value;
        return null;
    }
    if (requestMetaProtocolVersion(params)) |value| {
        if (supportedProtocolVersion(value)) return value;
        return null;
    }
    if (std.mem.eql(u8, method, "initialize")) {
        if (params == .object) {
            if (jsonString(params.object.get("protocolVersion") orelse .null)) |value| {
                if (supportedProtocolVersion(value) and !std.mem.eql(u8, value, MODERN_PROTOCOL_VERSION)) return value;
            }
        }
    }
    return "2025-03-26";
}

fn supportedProtocolVersion(value: []const u8) bool {
    for (SUPPORTED_PROTOCOL_VERSIONS) |supported| {
        if (std.mem.eql(u8, value, supported)) return true;
    }
    return false;
}

fn requestedProtocolVersion(header: ?[]const u8, params: std.json.Value) ?[]const u8 {
    return header orelse requestMetaProtocolVersion(params);
}

fn requestMetaProtocolVersion(params: std.json.Value) ?[]const u8 {
    if (params != .object) return null;
    const meta = params.object.get("_meta") orelse return null;
    if (meta != .object) return null;
    return jsonString(meta.object.get("io.modelcontextprotocol/protocolVersion") orelse .null);
}

fn validateModernHeaders(headers: *const RequestHeaders, method: []const u8, params: std.json.Value) !void {
    const header_version = headers.protocolVersion() orelse return error.HeaderMismatch;
    if (!std.mem.eql(u8, header_version, MODERN_PROTOCOL_VERSION)) return error.HeaderMismatch;
    const meta_version = requestMetaProtocolVersion(params) orelse return error.HeaderMismatch;
    if (!std.mem.eql(u8, meta_version, MODERN_PROTOCOL_VERSION)) return error.HeaderMismatch;
    const meta = params.object.get("_meta") orelse return error.HeaderMismatch;
    const capabilities = meta.object.get("io.modelcontextprotocol/clientCapabilities") orelse return error.HeaderMismatch;
    if (capabilities != .object) return error.HeaderMismatch;
    if (meta.object.get("io.modelcontextprotocol/clientInfo")) |client_info| {
        if (client_info != .object) return error.HeaderMismatch;
    }
    const header_method = headers.methodValue() orelse return error.HeaderMismatch;
    if (!std.mem.eql(u8, header_method, method)) return error.HeaderMismatch;
    const expected_name = requestName(method, params);
    if (expected_name) |name| {
        const header_name = headers.nameValue() orelse return error.HeaderMismatch;
        if (!std.mem.eql(u8, header_name, name)) return error.HeaderMismatch;
    } else if (headers.nameValue() != null) {
        return error.HeaderMismatch;
    }
}

fn requestName(method: []const u8, params: std.json.Value) ?[]const u8 {
    if (std.mem.startsWith(u8, method, "tasks/") and params == .object) return jsonString(params.object.get("taskId") orelse .null);
    const named = std.mem.eql(u8, method, "tools/call") or
        std.mem.eql(u8, method, "resources/read") or
        std.mem.eql(u8, method, "prompts/get");
    if (!named or params != .object) return null;
    return jsonString(params.object.get("name") orelse .null) orelse
        jsonString(params.object.get("uri") orelse .null);
}

fn sanitizeClientName(headers: *const RequestHeaders, client_buffer: *[64]u8) []const u8 {
    const raw = headers.clientValue();
    const capacity = @min(raw.len, client_buffer.len);
    for (raw[0..capacity], 0..) |byte, index| {
        const safe = std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '_' or byte == '-';
        client_buffer[index] = if (safe) byte else '_';
    }
    return client_buffer[0..capacity];
}

fn respondJson(
    request: *std.http.Server.Request,
    status: std.http.Status,
    body: []const u8,
    protocol_version: []const u8,
) !void {
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = "application/json; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "mcp-protocol-version", .value = protocol_version },
    };
    try request.respond(body, .{ .status = status, .keep_alive = false, .extra_headers = &headers });
}

fn respondJsonRpcError(
    request: *std.http.Server.Request,
    status: std.http.Status,
    id_value: std.json.Value,
    code: i32,
    message: []const u8,
) !void {
    const encoded = try jsonRpcErrorAlloc(std.heap.page_allocator, id_value, code, message);
    defer std.heap.page_allocator.free(encoded);
    const headers = [_]std.http.Header{.{ .name = "content-type", .value = "application/json; charset=utf-8" }};
    try request.respond(encoded, .{ .status = status, .keep_alive = false, .extra_headers = &headers });
}

fn jsonRpcErrorAlloc(allocator: std.mem.Allocator, id: std.json.Value, code: i32, message: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } }, .{});
}

fn respondUnsupportedProtocolVersion(
    request: *std.http.Server.Request,
    id_value: std.json.Value,
    requested: []const u8,
) !void {
    var writer: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try stringify.beginObject();
    try stringify.objectField("jsonrpc");
    try stringify.write("2.0");
    try stringify.objectField("id");
    try writeJsonValue(&stringify, id_value);
    try stringify.objectField("error");
    try stringify.beginObject();
    try stringify.objectField("code");
    try stringify.write(@as(i32, -32022));
    try stringify.objectField("message");
    try stringify.write("unsupported protocol version");
    try stringify.objectField("data");
    try stringify.beginObject();
    try stringify.objectField("supported");
    try stringify.write(&SUPPORTED_PROTOCOL_VERSIONS);
    try stringify.objectField("requested");
    try stringify.write(requested);
    try stringify.endObject();
    try stringify.endObject();
    try stringify.endObject();
    const response_headers = [_]std.http.Header{.{ .name = "content-type", .value = "application/json; charset=utf-8" }};
    try request.respond(writer.written(), .{ .status = .bad_request, .keep_alive = false, .extra_headers = &response_headers });
}

fn writeJsonValue(stringify: *std.json.Stringify, value: std.json.Value) !void {
    try stringify.write(value);
}

fn jsonString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

test "modern requests require matching routable headers" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"name":"list_processes","arguments":{},"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}
    , .{});
    defer parsed.deinit();
    var headers: RequestHeaders = .{};
    headers.protocol_version_len = copyHeader(&headers.protocol_version, MODERN_PROTOCOL_VERSION);
    headers.method_len = copyHeader(&headers.method, "tools/call");
    headers.name_len = copyHeader(&headers.name, "list_processes");
    try validateModernHeaders(&headers, "tools/call", parsed.value);
    headers.name_len = copyHeader(&headers.name, "wrong");
    try std.testing.expectError(error.HeaderMismatch, validateModernHeaders(&headers, "tools/call", parsed.value));
}

test "origin policy accepts only the bound loopback origin" {
    try std.testing.expect(originAllowed(null, 47_371));
    try std.testing.expect(originAllowed("http://127.0.0.1:47371", 47_371));
    try std.testing.expect(originAllowed("http://localhost:47371", 47_371));
    try std.testing.expect(!originAllowed("https://attacker.invalid", 47_371));
}

test "the chat key header is passed on whole, once, or as a key that proves nothing" {
    const key = chat_keys.PREFIX ++ comptime @as([64]u8, @splat('a'));
    const header = "x-verde-chat-key: ";
    const cases = [_]struct { head: []const u8, expected: ?[]const u8 }{
        .{ .head = "", .expected = null },
        .{ .head = header ++ key ++ "\r\n", .expected = key },
        .{ .head = "X-Verde-Chat-Key: " ++ key ++ "\r\nX-Verde-Caller: vct1.a.b.c\r\n", .expected = key },
        .{ .head = header ++ "\r\n", .expected = "" },
        .{ .head = header ++ key ++ "a\r\n", .expected = "" },
        .{ .head = header ++ key[0 .. key.len - 1] ++ "\r\n", .expected = "" },
        .{ .head = header ++ "vct1.a.b.c\r\n", .expected = "" },
        .{ .head = header ++ key ++ "\r\n" ++ header ++ key ++ "\r\n", .expected = "" },
        // The two proofs never stand in for each other.
        .{ .head = "X-Verde-Caller: " ++ key ++ "\r\n", .expected = null },
    };
    for (cases) |case| {
        const raw = try std.mem.concat(std.testing.allocator, u8, &.{ "POST /mcp HTTP/1.1\r\nHost: x\r\n", case.head, "\r\n" });
        defer std.testing.allocator.free(raw);
        var reader: std.Io.Reader = .fixed(raw);
        var buffer: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var server: std.http.Server = .init(&reader, &writer);
        const request = try server.receiveHead();
        var headers: RequestHeaders = .{};
        collectHeaders(&request, &headers);
        if (case.expected) |expected|
            try std.testing.expectEqualStrings(expected, headers.chatKeyValue().?)
        else
            try std.testing.expect(headers.chatKeyValue() == null);
    }
}

test "an entry says which run the agent belongs to, that there is none, or nothing" {
    const number = agent_runs.PREFIX ++ comptime @as([32]u8, @splat('a'));
    const run = "x-verde-agent-run: ";
    const passes = "x-verde-passes-agent-run: ";
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "", null },
        .{ run ++ number ++ "\r\n", number },
        .{ run ++ "\r\n", agent_runs.NONE },
        .{ passes ++ "1\r\n", agent_runs.NONE },
        .{ passes ++ "1\r\n" ++ run ++ number ++ "\r\n", number },
        // Not filled in: only the second header can say why.
        .{ run ++ "${VERDE_AGENT_RUN:-}\r\n", null },
        .{ run ++ "{env:VERDE_AGENT_RUN}\r\n", null },
        .{ passes ++ "${HOME}\r\n" ++ run ++ "${VERDE_AGENT_RUN}\r\n", null },
        .{ passes ++ "/home/me\r\n" ++ run ++ "${VERDE_AGENT_RUN}\r\n", agent_runs.NONE },
        // Something else, or two.
        .{ run ++ "1\r\n", "" },
        .{ run ++ number ++ "a\r\n", "" },
        .{ run ++ number ++ "\r\n" ++ run ++ number ++ "\r\n", "" },
        .{ run ++ "\r\n" ++ run ++ "\r\n", "" },
    }) |case| {
        const raw = try std.mem.concat(std.testing.allocator, u8, &.{ "POST /mcp HTTP/1.1\r\nHost: x\r\n", case[0], "\r\n" });
        defer std.testing.allocator.free(raw);
        var reader: std.Io.Reader = .fixed(raw);
        var buffer: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var server: std.http.Server = .init(&reader, &writer);
        const request = try server.receiveHead();
        var headers: RequestHeaders = .{};
        collectHeaders(&request, &headers);
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqualDeep(case[1], headers.agentRunValue());
    }
}

test "what a bridge says of its caller is read whole, or says the least there is" {
    const said = "X-Verde-Agent-Said: ";
    const least: Said = .{ .agent_access = "" };
    for ([_]struct { []const u8, ?Said }{
        .{ "", null },
        .{ said ++ "{}\r\n", .{} },
        .{ said ++ "{\"agent_access\":\"supervised\",\"agent_conversations\":\"a b \",\"agent_run\":\"none\",\"later\":1}\r\n", .{ .agent_access = "supervised", .agent_conversations = "a b ", .agent_run = "none" } },
        .{ said ++ "\r\n", least },
        .{ said ++ "{\"agent_conversations\":7}\r\n", least },
        .{ said ++ "{}\r\n" ++ said ++ "{}\r\n", least },
        .{ said ++ "{\"agent_run\":\"" ++ @as([2048]u8, @splat('a')) ++ "\"}\r\n", least },
    }) |case| {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var reader: std.Io.Reader = .fixed(try std.mem.concat(arena, u8, &.{ "POST /mcp HTTP/1.1\r\nHost: x\r\n", case[0], "\r\n" }));
        var buffer: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var server: std.http.Server = .init(&reader, &writer);
        const request = try server.receiveHead();
        var headers: RequestHeaders = .{};
        collectHeaders(&request, &headers);
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqualDeep(case[1], headers.saidValue(arena));
    }
}

test "a port that fails to bind in an unexpected way is skipped, not shared" {
    const io = std.testing.io;
    var probe = try loopback_listener.listen(io, .{ .ip4 = .loopback(0) }, .{});
    const port = probe.socket.address.getPort();
    probe.deinit(io);
    const Listen = struct {
        var fails: loopback_listener.Error = error.Unexpected;
        fn listen(_: std.Io, _: std.Io.net.IpAddress, _: loopback_listener.Options) loopback_listener.Error!std.Io.net.Server {
            return fails;
        }
    };
    for ([_]loopback_listener.Error{ error.Unexpected, error.SystemResources, error.AccessDenied, error.AddressInUse }) |failure| {
        Listen.fails = failure;
        try std.testing.expect(try tryBind(io, port, Listen.listen) == null);
        // Nothing was left listening there.
        try std.testing.expect(!loopbackListenerActive(io, &.{ .ip4 = .loopback(port) }));
    }
    Listen.fails = error.Canceled;
    try std.testing.expectError(error.Canceled, tryBind(io, port, Listen.listen));
    var server = (try tryBind(io, port, loopback_listener.listen)).?;
    server.deinit(io);
}

test "nobody shares the MCP port, and a restart gets it back" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    // A free port of its own: Verde itself may be running here.
    var probe = try loopback_listener.listen(io, .{ .ip4 = .loopback(0) }, .{});
    const port = probe.socket.address.getPort();
    probe.deinit(io);
    var kept = try endpoint_mod.loadOrCreateForPort(allocator, io, root, port);
    kept.deinit(allocator);

    const Unused = struct {
        fn handle(_: std.mem.Allocator, _: std.Io, _: []const u8, _: RequestContext) anyerror!?[]u8 {
            return error.TestUnexpectedResult;
        }
    };
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    for (0..3) |_| {
        var server = try start(allocator, root, Unused.handle);
        defer server.deinit();
        try std.testing.expectEqual(port, server.endpoint().port);
        try std.testing.expectError(error.AddressInUse, address.listen(io, .{ .reuse_address = true }));
        // Answered and closed by the server, which then waits in TIME_WAIT.
        for (0..4) |_| {
            const stream = try address.connect(io, .{ .mode = .stream });
            defer stream.close(io);
            var write_buffer: [128]u8 = undefined;
            var writer = stream.writer(io, &write_buffer);
            try writer.interface.writeAll("POST /mcp HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n");
            try writer.interface.flush();
            var read_buffer: [2048]u8 = undefined;
            var reader = stream.reader(io, &read_buffer);
            try std.testing.expectEqualStrings("HTTP/1.1 4", try reader.interface.take(10));
            _ = try reader.interface.discardRemaining();
        }
    }
}

/// A person who answers when the test says so, behind the real server.
const WaitTest = struct {
    var answered: std.atomic.Value(bool) = .init(false);
    var left: std.atomic.Value(u32) = .init(0);
    /// Of those, how many heard that the server ends.
    var closed: std.atomic.Value(u32) = .init(0);
    /// Replies that reached their client, and those that did not.
    var heard: std.atomic.Value(u32) = .init(0);
    var unheard: std.atomic.Value(u32) = .init(0);
    /// The tool does not look whether the client is still there.
    var blind: std.atomic.Value(bool) = .init(false);
    const LATE = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"late\":true}}";
    const ANSWER = "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"content\":[]}}";
    const ASK = "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"ask_user\",\"_meta\":{\"progressToken\":5}}}";
    const OTHER = "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/list\"}";
    const CANCEL = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":7}}";
    const EVENTS = "Accept: application/json, text/event-stream\r\n";
    const KEY = "X-Verde-Chat-Key: " ++ chat_keys.PREFIX ++ @as([64]u8, @splat('a')) ++ "\r\n";

    fn handle(allocator: std.mem.Allocator, _: std.Io, body: []const u8, context: RequestContext) anyerror!?[]u8 {
        if (std.mem.eql(u8, body, CANCEL)) return null;
        if (std.mem.eql(u8, body, OTHER)) return try allocator.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":8,\"result\":{}}\n");
        const wait = context.wait.?;
        try wait.begin();
        if (blind.load(.acquire)) {
            while (!answered.load(.acquire)) try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
        } else while (!answered.load(.acquire)) {
            if (!wait.pause(20)) {
                _ = left.fetchAdd(1, .acq_rel);
                if (wait.waits.closing.load(.acquire)) _ = closed.fetchAdd(1, .acq_rel);
                return error.CallerGone;
            }
            if (wait.runsOut()) return try allocator.dupe(u8, LATE ++ "\n");
        }
        wait.receipt = .{ .context = &heard, .run = received };
        return try allocator.dupe(u8, ANSWER ++ "\n");
    }

    fn received(_: *anyopaque, reached: bool) void {
        _ = (if (reached) &heard else &unheard).fetchAdd(1, .acq_rel);
    }

    fn expectReceipts(reached: u32, not_reached: u32) !void {
        for (0..500) |_| {
            if (heard.load(.acquire) == reached and unheard.load(.acquire) == not_reached) return;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
        }
        std.debug.print("reached {d}, not reached {d}\n", .{ heard.load(.acquire), unheard.load(.acquire) });
        return error.TestUnexpectedResult;
    }

    server: Server,
    tmp: std.testing.TmpDir,

    fn begin() !WaitTest {
        const io = std.testing.io;
        answered.store(false, .release);
        left.store(0, .release);
        closed.store(0, .release);
        heard.store(0, .release);
        unheard.store(0, .release);
        blind.store(false, .release);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
        // A free port of its own: Verde itself may be running here.
        var probe = try loopback_listener.listen(io, .{ .ip4 = .loopback(0) }, .{});
        const port = probe.socket.address.getPort();
        probe.deinit(io);
        var kept = try endpoint_mod.loadOrCreateForPort(std.testing.allocator, io, root, port);
        kept.deinit(std.testing.allocator);
        return .{ .server = try start(std.testing.allocator, root, handle), .tmp = tmp };
    }

    fn post(self: *WaitTest, headers: []const u8, body: []const u8) !std.Io.net.Stream {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(self.server.endpoint().port) };
        const stream = try address.connect(std.testing.io, .{ .mode = .stream });
        errdefer stream.close(std.testing.io);
        // Without an answer a read fails instead of hanging the tests.
        const patience: std.posix.timeval = .{ .sec = 5, .usec = 0 };
        try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&patience));
        var buffer: [1024]u8 = undefined;
        var writer = stream.writer(std.testing.io, &buffer);
        try writer.interface.print("POST /mcp HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nX-Verde-MCP-Client: test\r\nContent-Length: {d}\r\n{s}\r\n{s}", .{ self.server.endpoint().token, body.len, headers, body });
        try writer.interface.flush();
        return stream;
    }

    /// What has arrived up to and with `last`, or up to the end.
    fn read(stream: std.Io.net.Stream, buffer: []u8, last: ?[]const u8) ![]u8 {
        var len: usize = 0;
        while (len < buffer.len) {
            const got = std.c.recv(stream.socket.handle, buffer[len..].ptr, buffer.len - len, 0);
            if (got < 0) return error.NothingCame;
            if (got == 0) break;
            len += @intCast(got);
            if (last) |text| if (std.mem.indexOf(u8, buffer[0..len], text) != null) break;
        }
        return buffer[0..len];
    }

    fn expectWaiting(self: *WaitTest, count: usize) !void {
        for (0..500) |_| {
            if (self.server.state.waits.count(std.testing.io) == count) return;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
        }
        return error.TestUnexpectedResult;
    }
};

test "a waiting tool call answers with an event stream at once, and with JSON at the end where only that is read" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const T = WaitTest;
    var self = try T.begin();
    defer self.tmp.cleanup();
    defer self.server.deinit();
    const io = std.testing.io;
    var buffer: [4096]u8 = undefined;

    const events = try self.post(T.EVENTS, T.ASK);
    defer events.close(io);
    const head = try T.read(events, &buffer, "\"progress\":1}}\n\n");
    try std.testing.expect(std.mem.startsWith(u8, head, "HTTP/1.1 200"));
    for ([_][]const u8{ "content-type: text/event-stream\r\n", ": waiting for the answer\n\n", "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progressToken\":5,\"progress\":1}}\n\n" }) |part|
        try std.testing.expect(std.mem.indexOf(u8, head, part) != null);
    try std.testing.expect(std.mem.indexOf(u8, head, T.ANSWER) == null);
    // One that asks for JSON alone, and Pi's extension, which can't read more.
    const plain = try self.post("Accept: application/json\r\n", T.ASK);
    defer plain.close(io);
    const pi = try self.post("Accept: application/json, text/event-stream\r\nX-Verde-MCP-Client: pi\r\n", T.ASK);
    defer pi.close(io);
    try self.expectWaiting(3);
    // The waiting ones keep nothing from the others.
    const other = try self.post(T.EVENTS, T.OTHER);
    defer other.close(io);
    const listed = try T.read(other, &buffer, null);
    try std.testing.expect(std.mem.indexOf(u8, listed, "application/json") != null and std.mem.endsWith(u8, listed, "\"result\":{}}"));

    T.answered.store(true, .release);
    const rest = try T.read(events, &buffer, null);
    try std.testing.expect(std.mem.indexOf(u8, rest, "event: message\ndata: " ++ T.ANSWER ++ "\n\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, rest, "0\r\n\r\n"));
    for ([_]std.Io.net.Stream{ plain, pi }) |stream| {
        const reply = try T.read(stream, &buffer, null);
        try std.testing.expect(std.mem.indexOf(u8, reply, "application/json") != null and std.mem.endsWith(u8, reply, "\r\n\r\n" ++ T.ANSWER));
    }
    // Clients that keep the connection open have the reply all the same.
    try T.expectReceipts(3, 0);
    try self.expectWaiting(0);
}

test "a wait ends when its client hangs up or cancels, and when the server ends" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const T = WaitTest;
    var self = try T.begin();
    defer self.tmp.cleanup();
    var ended = false;
    defer if (!ended) self.server.deinit();
    const io = std.testing.io;
    var buffer: [4096]u8 = undefined;

    for ([_][]const u8{ T.EVENTS, "" }) |headers| {
        const stream = try self.post(headers, T.ASK);
        try self.expectWaiting(1);
        stream.close(io);
        try self.expectWaiting(0);
    }
    try std.testing.expectEqual(2, T.left.load(.acquire));

    // Cancelled with the connection left open, by the chat that asked.
    const mine = try self.post(T.EVENTS ++ T.KEY, T.ASK);
    defer mine.close(io);
    const others = try self.post(T.EVENTS, T.ASK);
    defer others.close(io);
    try self.expectWaiting(2);
    const cancel = try self.post(T.EVENTS ++ T.KEY, T.CANCEL);
    defer cancel.close(io);
    try std.testing.expect(std.mem.startsWith(u8, try T.read(cancel, &buffer, null), "HTTP/1.1 202"));
    try self.expectWaiting(1);
    const silent = try T.read(mine, &buffer, null);
    try std.testing.expect(std.mem.endsWith(u8, silent, "0\r\n\r\n") and std.mem.indexOf(u8, silent, "\"id\":7") == null);

    const started = monotonicTimestampNs(io);
    try std.testing.expectEqual(0, T.closed.load(.acquire));
    self.server.deinit();
    ended = true;
    try std.testing.expectEqual(1, T.closed.load(.acquire));
    try std.testing.expect(elapsedMs(io, started) < 2_000);
    try std.testing.expectEqual(4, T.left.load(.acquire));
    // The client that is still there hears that something ended.
    try std.testing.expect(std.mem.indexOf(u8, try T.read(others, &buffer, null), "\"id\":7,\"error\"") != null);
}

test "a reply counts only when its client was still there" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const T = WaitTest;
    var self = try T.begin();
    defer self.tmp.cleanup();
    defer self.server.deinit();
    const io = std.testing.io;
    var buffer: [4096]u8 = undefined;
    T.blind.store(true, .release);
    // It leaves after the tool looked for the last time: the reply is written
    // all the same, to nobody.
    const long = "X-Verde-Tool-Timeout: 86400\r\n";
    for ([_][]const u8{ T.EVENTS, "", T.EVENTS ++ long }, 1..) |headers, n| {
        T.answered.store(false, .release);
        const leaving = try self.post(headers, T.ASK);
        try self.expectWaiting(1);
        if (std.mem.indexOf(u8, headers, "event-stream") != null) _ = try T.read(leaving, &buffer, "\"progress\":1}}\n\n");
        leaving.close(io);
        T.answered.store(true, .release);
        try T.expectReceipts(@intCast(n - 1), @intCast(n));
        try self.expectWaiting(0);
        // The next one stays until it has the reply, and closes at once.
        const staying = try self.post(headers, T.ASK);
        // An event is whole with its empty line. What ends the stream has come
        // with it, or closing now would look like having left.
        const streams = std.mem.indexOf(u8, headers, "event-stream") != null;
        const reply = try T.read(staying, &buffer, if (streams) T.ANSWER ++ "\n\n" else T.ANSWER);
        try std.testing.expect(std.mem.indexOf(u8, reply, T.ANSWER) != null);
        staying.close(io);
        try T.expectReceipts(@intCast(n), @intCast(n));
    }

    // Cancelled while the reply is on its way: the client has dropped the call.
    T.answered.store(false, .release);
    const crossed = try self.post(T.EVENTS ++ T.KEY, T.ASK);
    defer crossed.close(io);
    try self.expectWaiting(1);
    T.answered.store(true, .release);
    _ = try T.read(crossed, &buffer, T.ANSWER);
    const cancel = try self.post(T.EVENTS ++ T.KEY, T.CANCEL);
    defer cancel.close(io);
    try T.expectReceipts(3, 4);

    // A client that gives up soon gets its reply before that.
    T.blind.store(false, .release);
    T.answered.store(false, .release);
    const hurried = try self.post(T.EVENTS ++ "X-Verde-Tool-Timeout: 1\r\n", T.ASK);
    defer hurried.close(io);
    const started = monotonicTimestampNs(io);
    try std.testing.expect(std.mem.indexOf(u8, try T.read(hurried, &buffer, null), T.LATE) != null);
    try std.testing.expect(elapsedMs(io, started) < 1_000);
}
