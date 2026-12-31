//! Loopback HTTP and WebSocket gateway for SSH or one trusted HTTPS proxy.

const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless");

const auth_mod = @import("auth.zig");
const config_mod = @import("config.zig");
const daemon_mod = @import("daemon.zig");
const office_preview = @import("office_preview.zig");
const served_files = @import("served_files.zig");
const slice_queue = @import("slice_queue.zig");
const file_response = @import("file_response.zig");
const theme_mod = @import("theme.zig");
const desktop_mod = @import("desktop.zig");
const signin = @import("signin.zig");
const loopback_listener = @import("web_runtime").loopback_listener;

const log = std.log.scoped(.web_http);

pub const MAX_CONNECTIONS: usize = 64;
/// How long a connection stays after an answer that didn't wait for the request body.
const UNREAD_BODY_LINGER_MS: i64 = 2_000;
pub const MAX_WEBSOCKETS: usize = 16;
pub const MAX_KEEPALIVE_REQUESTS: usize = 32;
pub const MAX_HEADER_BYTES: usize = 4 * 1024;
pub const MAX_LOGIN_BODY_BYTES: usize = 4 * 1024;
pub const MAX_ACCESS_BODY_BYTES: usize = headless.access_protocol.MAX_PAIR_EXCHANGE_BODY_BYTES;
pub const MAX_CONNECT_BOOTSTRAP_BODY_BYTES: usize = headless.connect_protocol.MAX_BOOTSTRAP_BODY_BYTES;
pub const MAX_RPC_FRAME_BYTES: usize = daemon_mod.MAX_GATEWAY_RPC_BYTES;

const MIN_CHANGES_RETRY_MS: u64 = 250;
const WEB_CHAT_IMAGE_DIR = "web-chat-images";
const MAX_CHAT_IMAGE_BYTES: usize = 10 * 1024 * 1024;
const WEB_CHAT_FILE_DIR = "web-chat-files";
const MAX_CHAT_FILE_BYTES: usize = 100 * 1024 * 1024;
/// Office conversion remains bounded; /api/file streams without a size limit.
const MAX_SERVED_FILE_BYTES: usize = 32 * 1024 * 1024;
const CSP = "default-src 'self'; base-uri 'none'; object-src 'none'; frame-ancestors 'none'; form-action 'self'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self'; media-src 'self'; worker-src 'self' blob:; frame-src 'self' blob:";
/// PDF bytes are not HTML. `default-src 'none'` here blanks Safari's viewer.
const FILE_FRAME_CSP = "frame-ancestors 'self'";

pub const BASE_SECURITY_HEADERS = [_]std.http.Header{
    .{ .name = "content-security-policy", .value = CSP },
    .{ .name = "x-content-type-options", .value = "nosniff" },
    .{ .name = "referrer-policy", .value = "no-referrer" },
    .{ .name = "x-frame-options", .value = "DENY" },
    .{ .name = "cross-origin-resource-policy", .value = "same-origin" },
};

const Runtime = struct {
    connection_slots: std.Io.Semaphore = .{ .permits = MAX_CONNECTIONS },
    active_websockets: std.atomic.Value(usize) = .init(0),
    desktop_active: std.atomic.Value(bool) = .init(false),
    slices: slice_queue.Queue,

    fn tryAcquireWebSocket(self: *Runtime) bool {
        var active = self.active_websockets.load(.acquire);
        while (active < MAX_WEBSOCKETS) {
            if (self.active_websockets.cmpxchgWeak(
                active,
                active + 1,
                .acq_rel,
                .acquire,
            )) |observed| {
                active = observed;
            } else {
                return true;
            }
        }
        return false;
    }

    fn releaseWebSocket(self: *Runtime) void {
        const previous = self.active_websockets.fetchSub(1, .release);
        std.debug.assert(previous > 0);
    }
};

pub fn serve(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    env_map: *const std.process.Environ.Map,
) !void {
    const bind_host = if (std.ascii.eqlIgnoreCase(config.host, "localhost"))
        "127.0.0.1"
    else
        config.host;
    const address = try std.Io.net.IpAddress.parse(bind_host, config.port);
    var listener = try loopback_listener.listen(io, address, .{});
    defer listener.deinit(io);

    std.debug.print("verde-web listening on http://{f}/\n", .{listener.socket.address});
    std.debug.print("  daemon socket   {s}\n", .{config.sessionizer_endpoint});
    std.debug.print("  static          {s}\n", .{config.static_dir});
    if (config.trusted_proxy_origin.len > 0) {
        std.debug.print("  access          trusted HTTPS proxy at {s}\n", .{config.trusted_proxy_origin});
    } else {
        std.debug.print("  access          SSH tunnel to this loopback listener\n", .{});
    }

    var slice_sender: SliceSender(PairedDevices) = .{
        .allocator = allocator,
        .config = config,
        .daemon = daemon,
        .auth = auth,
        .env_map = env_map,
        .devices = .{ .allocator = allocator, .daemon = daemon, .auth = auth },
    };
    var runtime: Runtime = .{ .slices = .{
        .allocator = allocator,
        .sender = slice_sender.interface(),
        .limits = .forProcess(),
        .port = listener.socket.address.getPort(),
    } };
    const waiting = runtime.slices.limits.waitingPerDevice();
    if (waiting < slice_queue.MAX_WAITING_PER_DEVICE)
        log.warn("too few open files allowed: only {d} slices of a phone's downloads can wait instead of {d}, so some will be refused and asked for again", .{ waiting, slice_queue.MAX_WAITING_PER_DEVICE });
    var group: std.Io.Group = .init;
    defer auth.paired_clients.closeAll(allocator, io, daemon) catch {};
    defer group.cancel(io);
    try group.concurrent(io, reapPairedClients, .{ allocator, io, daemon, auth });
    try group.concurrent(io, sayWhereItAnswers, .{ allocator, io, daemon, headless.access_protocol.GatewayHere{
        .port = listener.socket.address.getPort(),
        .https_origin = if (config.trusted_proxy_origin.len > 0) config.trusted_proxy_origin else null,
    } });
    try group.concurrent(io, slice_queue.Queue.run, .{ &runtime.slices, io });

    while (true) {
        try runtime.connection_slots.wait(io);
        const stream = listener.accept(io) catch |err| switch (err) {
            error.Canceled => {
                runtime.connection_slots.post(io);
                return;
            },
            else => {
                runtime.connection_slots.post(io);
                log.err("accept failed: {s}", .{@errorName(err)});
                continue;
            },
        };
        group.concurrent(
            io,
            handleConnection,
            .{ allocator, io, config, daemon, auth, env_map, &runtime, stream },
        ) catch |err| {
            runtime.connection_slots.post(io);
            log.err("unable to spawn connection: {s}", .{@errorName(err)});
            var copy = stream;
            copy.close(io);
        };
    }
}

fn reapPairedClients(allocator: std.mem.Allocator, io: std.Io, daemon: *daemon_mod.Daemon, auth: *auth_mod.Service) void {
    while (true) {
        std.Io.sleep(io, .fromMilliseconds(headless.access_protocol.GATEWAY_HERE_EVERY_MS), .awake) catch return;
        auth.paired_clients.reap(allocator, io, daemon) catch |err| {
            if (err == error.Canceled) return;
        };
    }
}

/// Tells the daemon where this gateway answers, again and again: either of the
/// two may start first or be restarted. An older daemon doesn't know the call.
fn sayWhereItAnswers(allocator: std.mem.Allocator, io: std.Io, daemon: *daemon_mod.Daemon, here: headless.access_protocol.GatewayHere) void {
    while (true) {
        if (daemon.callMethod(headless.access_protocol.METHOD_DAEMON_GATEWAY_HERE, here)) |answer|
            allocator.free(answer.json)
        else |err| if (err == error.Canceled) return;
        std.Io.sleep(io, .fromMilliseconds(headless.access_protocol.GATEWAY_HERE_EVERY_MS), .awake) catch return;
    }
}

fn handleConnection(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    env_map: *const std.process.Environ.Map,
    runtime: *Runtime,
    stream: std.Io.net.Stream,
) void {
    defer runtime.connection_slots.post(io);
    // A slice that has to wait takes the connection along.
    var handed_over = false;
    defer if (!handed_over) stream.close(io);

    // `receiveHead` cannot consume more than this backing buffer, so the
    // advertised 4 KiB header ceiling is also the parser's allocation ceiling.
    var recv_buffer: [MAX_HEADER_BYTES]u8 = undefined;
    defer std.crypto.secureZero(u8, recv_buffer[0..]);
    var head_buffer: [MAX_HEADER_BYTES]u8 = undefined;
    defer std.crypto.secureZero(u8, head_buffer[0..]);
    var send_buffer: [16 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, send_buffer[0..]);
    var connection_reader = stream.reader(io, &recv_buffer);
    var connection_writer = stream.writer(io, &send_buffer);
    var server: std.http.Server = .init(&connection_reader.interface, &connection_writer.interface);
    defer if (!handed_over and file_response.hasUnreadBody(&server)) lingerBeforeClose(io, stream, UNREAD_BODY_LINGER_MS);

    var client_address = stream.socket.address;
    client_address.setPort(0);
    var peer_key_buffer: [128]u8 = undefined;
    const peer_key = std.fmt.bufPrint(&peer_key_buffer, "{f}", .{client_address}) catch "loopback";

    var limited = false;
    var request_count: usize = 0;
    while (request_count < MAX_KEEPALIVE_REQUESTS) {
        var request = server.receiveHead() catch |err| switch (err) {
            error.HttpConnectionClosing => return,
            else => {
                log.err("receiveHead: {s}", .{@errorName(err)});
                return;
            },
        };
        keepHead(&request, &head_buffer) catch |err| {
            log.err("receiveHead: {s}", .{@errorName(err)});
            return;
        };
        request_count += 1;
        if (request_count == MAX_KEEPALIVE_REQUESTS) request.head.keep_alive = false;

        if (request.head_buffer.len > MAX_HEADER_BYTES) {
            request.head.keep_alive = false;
            respondJson(
                &request,
                .request_header_fields_too_large,
                "{\"ok\":false,\"error\":\"headers_too_large\"}",
            ) catch {};
            return;
        }
        const request_envelope = classifyRequestEnvelope(config, &request) orelse {
            respondJson(&request, .bad_request, "{\"ok\":false,\"error\":\"invalid_request_origin\"}") catch {};
            if (!request.head.keep_alive) return;
            continue;
        };
        const client_key = requestClientKey(request_envelope, &request, peer_key);
        if (request.head.method == .OPTIONS) {
            respondJson(&request, .method_not_allowed, "{\"ok\":false,\"error\":\"options_not_supported\"}") catch {};
            if (!request.head.keep_alive) return;
            continue;
        }

        switch (request.upgradeRequested()) {
            .websocket => |opt_key| {
                handleWebSocketUpgrade(
                    allocator,
                    io,
                    daemon,
                    auth,
                    runtime,
                    config,
                    request_envelope,
                    client_key,
                    &request,
                    opt_key,
                ) catch |err| log.err("websocket session: {s}", .{@errorName(err)});
                return;
            },
            .other => {
                respondJson(&request, .bad_request, "{\"ok\":false,\"error\":\"unsupported_upgrade\"}") catch {};
                return;
            },
            .none => {
                const split = splitTarget(request.head.target);
                if (std.mem.eql(u8, split.path, "/api/file") and hasHeader(&request, FILE_PASS_HEADER)) {
                    const devices: PairedDevices = .{ .allocator = allocator, .daemon = daemon, .auth = auth };
                    handed_over = handleSliceRequest(allocator, io, config, request_envelope, daemon, auth, devices, env_map, &runtime.slices, stream, &request) catch |err| {
                        log.err("request failed: {s}", .{@errorName(err)});
                        return;
                    };
                    if (handed_over or !request.head.keep_alive) return;
                    continue;
                }
                const download = savesFile(split);
                if (download or limited) limitStalledWrites(stream, if (download) STALLED_DOWNLOAD_MS else 0);
                limited = download;
                handleRequest(
                    allocator,
                    io,
                    config,
                    request_envelope,
                    daemon,
                    auth,
                    env_map,
                    client_key,
                    &request,
                ) catch |err| {
                    log.err("request failed: {s}", .{@errorName(err)});
                    return;
                };
            },
        }
        if (!request.head.keep_alive) return;
    }
}

/// A download whose client takes nothing for this long is ended. Long, because
/// Linux doesn't restart it with every byte: a receiver reports new room only
/// after it has emptied a good part of its buffer, and a proxy may first pass on
/// megabytes over a slow link.
const STALLED_DOWNLOAD_MS: u32 = slice_queue.GIVE_UP_MS;

/// Responses that save a file. A paused media player also stops reading, for as
/// long as it likes, so views are not limited.
fn savesFile(split: SplitTarget) bool {
    return (std.mem.eql(u8, split.path, "/api/file") or std.mem.eql(u8, split.path, ATTACHED_VIDEO_PATH)) and
        queryValue(split.query, "download") != null;
}

/// Keeps the request's head in a buffer of its own, so that header values stay
/// valid while the body is read.
fn keepHead(request: *std.http.Server.Request, buffer: *[MAX_HEADER_BYTES]u8) !void {
    const received = request.head_buffer;
    if (received.len > buffer.len) return error.HttpHeadersOversize;
    const kept = buffer[0..received.len];
    @memcpy(kept, received);
    request.head = std.http.Server.Request.Head.parse(kept) catch return error.HttpHeadersInvalid;
    request.head_buffer = kept;
    std.crypto.secureZero(u8, @constCast(received));
}

/// Closing while a request body is still arriving resets the connection, and the
/// client may lose the answer it was already sent. Say that no more is coming and
/// throw away what still arrives, for `ms` in total however slow the client is.
fn lingerBeforeClose(io: std.Io, stream: std.Io.net.Stream, ms: i64) void {
    if (builtin.os.tag == .windows) return;
    stream.shutdown(io, .send) catch return;
    const deadline = auth_mod.bootMillis(io) + ms;
    var discarded: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, discarded[0..]);
    while (true) {
        const left = deadline - auth_mod.bootMillis(io);
        if (left <= 0) return;
        var polled = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if ((std.posix.poll(&polled, @intCast(left)) catch return) == 0) return;
        if ((std.posix.read(stream.socket.handle, &discarded) catch return) == 0) return;
    }
}

/// Ends the connection once its peer has made no room for `ms` (0: no limit),
/// also while it keeps answering that its window is full. A reader so slow that
/// it reports no new room for that long is cut off too. Linux only; elsewhere
/// just the slice queue ends stalled clients.
fn limitStalledWrites(stream: std.Io.net.Stream, ms: u32) void {
    if (builtin.os.tag != .linux) return;
    std.posix.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.os.linux.TCP.USER_TIMEOUT, std.mem.asBytes(&ms)) catch |err|
        log.warn("write limit unavailable: {s}", .{@errorName(err)});
}

fn handleWebSocketUpgrade(
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    runtime: *Runtime,
    config: config_mod,
    request_envelope: RequestEnvelope,
    client_key: []const u8,
    request: *std.http.Server.Request,
    opt_key: ?[]const u8,
) !void {
    if (desktopWebSocketTargetAllowed(request.head.method, request.head.target)) {
        return handleDesktopUpgrade(allocator, io, auth, runtime, config, request_envelope, request, opt_key);
    }
    if (!webSocketTargetAllowed(request.head.method, request.head.target)) {
        try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"websocket_not_found\"}");
        return;
    }
    var auth_context = if (try authenticate(auth, io, request)) |known| switch (known) {
        .owner_bearer, .owner_session => try webSocketAuthenticationFromOwner(known),
        .pair => |claims| browser: {
            const bootstrap_mask = headless.access_protocol.webSocketBootstrapScopeMask();
            if (!try authorizeApiContext(allocator, daemon, auth, known, bootstrap_mask, request)) return;
            break :browser WsAuthentication{ .pair = claims };
        },
    } else pair: {
        const now_ms = auth_mod.nowMillis(io);
        if (try auth.ticketPreflight(io, client_key, now_ms) == .rate_limited) {
            try respondJson(request, .too_many_requests, "{\"ok\":false,\"error\":\"ticket_auth_rate_limited\"}");
            return;
        }
        const ticket = parsePairWebSocketProtocols(request) orelse {
            _ = try auth.recordTicketAttempt(io, client_key, false, now_ms);
            try respondUnauthorized(request);
            return;
        };
        defer std.crypto.secureZero(u8, @constCast(ticket));
        var claims = (try auth.pair_credentials.consumeWebSocketTicket(
            io,
            ticket,
            auth_mod.nowMillis(io),
        )) orelse {
            _ = try auth.recordTicketAttempt(io, client_key, false, now_ms);
            try respondUnauthorized(request);
            return;
        };
        _ = try auth.recordTicketAttempt(io, client_key, true, now_ms);
        errdefer claims.clear();
        const bootstrap_mask = headless.access_protocol.webSocketBootstrapScopeMask();
        if (!headless.access_protocol.scopeMaskContains(claims.scope_mask, bootstrap_mask) or
            !authorizePairClaims(allocator, daemon, auth, claims, bootstrap_mask))
        {
            claims.clear();
            try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"insufficient_scope\"}");
            return;
        }
        break :pair WsAuthentication{ .pair = claims };
    };
    defer auth_context.clear();
    if (!requestOriginAllowed(config, request_envelope, request, auth_context.usesCookie())) {
        try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"origin_forbidden\"}");
        return;
    }
    if (!runtime.tryAcquireWebSocket()) {
        try respondJson(request, .service_unavailable, "{\"ok\":false,\"error\":\"websocket_limit\"}");
        return;
    }
    defer runtime.releaseWebSocket();

    const key = opt_key orelse {
        try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"missing_websocket_key\"}");
        return;
    };
    const owner_headers = BASE_SECURITY_HEADERS ++ [_]std.http.Header{
        .{ .name = "cache-control", .value = "no-store" },
    };
    const pair_headers = owner_headers ++ [_]std.http.Header{
        .{ .name = "sec-websocket-protocol", .value = headless.access_protocol.WEBSOCKET_PROTOCOL_NAME },
    };
    var socket = try request.respondWebSocket(.{
        .key = key,
        .extra_headers = if (auth_context == .pair and !auth_context.pair.browser) &pair_headers else &owner_headers,
    });
    try socket.flush();

    // HTTP headers are parsed from a 4 KiB buffer. Only an accepted WebSocket
    // upgrades to the bounded 1 MiB frame buffer, preserving any bytes that
    // arrived in the same packet as the upgrade request.
    const websocket_buffer = try allocator.alloc(u8, MAX_RPC_FRAME_BYTES + 14);
    defer allocator.free(websocket_buffer);
    const unread = socket.input.buffer[socket.input.seek..socket.input.end];
    if (unread.len > websocket_buffer.len) return error.MessageOversize;
    @memcpy(websocket_buffer[0..unread.len], unread);
    socket.input.buffer = websocket_buffer;
    socket.input.seek = 0;
    socket.input.end = unread.len;

    try serveWebSocket(allocator, io, daemon, auth, auth_context, &socket);
}

fn handleRequest(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod,
    request_envelope: RequestEnvelope,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    env_map: *const std.process.Environ.Map,
    client_key: []const u8,
    request: *std.http.Server.Request,
) !void {
    const split = splitTarget(request.head.target);

    if (std.mem.eql(u8, split.path, "/healthz")) {
        if (request.head.method != .GET) return respondMethodNotAllowed(request);
        try respondJson(request, .ok, "{\"ok\":true}");
        return;
    }

    if (std.mem.eql(u8, split.path, "/auth/session")) {
        if (request.head.method != .POST) return respondMethodNotAllowed(request);
        if (!requestOriginAllowed(config, request_envelope, request, true)) {
            try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"origin_forbidden\"}");
            return;
        }
        try handleLogin(allocator, io, auth, client_key, secureCookieForEnvelope(request_envelope), request);
        return;
    }

    if (signin.routeFor(split.path)) |route| {
        if (request.head.method != .POST) return respondMethodNotAllowed(request);
        // These act on cookies, so a page of another origin may not send them.
        if (!requestOriginAllowed(config, request_envelope, request, true)) {
            try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"origin_forbidden\"}");
            return;
        }
        const browser: signin.Browser = .{ .allocator = allocator, .io = io, .daemon = daemon, .auth = auth, .client_key = client_key, .request = request };
        // Leaving works however the browser came in.
        if (route == .sign_out) return browser.signOut();
        const requester = try tailscaleRequester(config, request_envelope, request) orelse return;
        return browser.handle(route, requester, config.trusted_proxy_origin);
    }

    if (std.mem.eql(u8, split.path, headless.access_protocol.HTTP_RUNTIME_METADATA_PATH)) {
        if (request.head.method != .GET) return respondMethodNotAllowed(request);
        if (config.trustedProxyAuthority() == null) {
            try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"not_found\"}");
            return;
        }
        try handleRuntimeMetadata(allocator, daemon, config, request);
        return;
    }

    if (std.mem.eql(u8, split.path, headless.connect_protocol.HTTP_BOOTSTRAP_PATH)) {
        if (request.head.method != .POST) return respondMethodNotAllowed(request);
        if (config.trustedProxyAuthority() == null) {
            try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"not_found\"}");
            return;
        }
        if (!requestOriginAllowed(config, request_envelope, request, false)) {
            try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"origin_forbidden\"}");
            return;
        }
        try handleConnectBootstrap(allocator, io, daemon, auth, client_key, request);
        return;
    }

    if (std.mem.eql(u8, split.path, headless.access_protocol.HTTP_PAIR_EXCHANGE_PATH)) {
        if (request.head.method != .POST) return respondMethodNotAllowed(request);
        if (!requestOriginAllowed(config, request_envelope, request, false)) {
            try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"origin_forbidden\"}");
            return;
        }
        try handlePairExchange(allocator, io, daemon, auth, client_key, request);
        return;
    }

    if (std.mem.eql(u8, split.path, headless.access_protocol.HTTP_PAIR_REQUEST_PATH) or
        std.mem.eql(u8, split.path, headless.access_protocol.HTTP_PAIR_REQUEST_STATUS_PATH))
    {
        if (request.head.method != .POST) return respondMethodNotAllowed(request);
        const requester = try tailscaleRequester(config, request_envelope, request) orelse return;
        if (!requestOriginAllowed(config, request_envelope, request, false)) {
            try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"origin_forbidden\"}");
            return;
        }
        if (std.mem.eql(u8, split.path, headless.access_protocol.HTTP_PAIR_REQUEST_PATH)) {
            try handlePairRequestSubmit(allocator, io, daemon, auth, client_key, requester, request);
        } else {
            try handlePairRequestStatus(allocator, io, daemon, auth, client_key, requester, request);
        }
        return;
    }

    if (std.mem.eql(u8, split.path, headless.access_protocol.HTTP_ACCESS_TOKEN_PATH)) {
        if (request.head.method != .POST) return respondMethodNotAllowed(request);
        if (!requestOriginAllowed(config, request_envelope, request, false)) {
            try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"origin_forbidden\"}");
            return;
        }
        try handleAccessToken(allocator, io, daemon, auth, client_key, request);
        return;
    }

    if (std.mem.eql(u8, split.path, headless.access_protocol.HTTP_WEBSOCKET_TICKET_PATH)) {
        if (request.head.method != .POST) return respondMethodNotAllowed(request);
        if (!requestOriginAllowed(config, request_envelope, request, false)) {
            try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"origin_forbidden\"}");
            return;
        }
        try handleWebSocketTicket(allocator, io, daemon, auth, client_key, request);
        return;
    }

    if (std.mem.eql(u8, split.path, "/login")) {
        if (request.head.method != .GET and request.head.method != .HEAD) return respondMethodNotAllowed(request);
        const approval = pairRequestGate(
            config.trustedProxyAuthority() != null,
            request_envelope,
            uniqueHeaderValue(request, TAILSCALE_USER_LOGIN_HEADER),
            uniqueHeaderValue(request, TAILSCALE_USER_NAME_HEADER),
        ) == .allowed;
        try respondAuthAsset(request, "text/html; charset=utf-8", if (approval) signin.APPROVAL_HTML else signin.TOKEN_HTML);
        return;
    }

    if (std.mem.eql(u8, split.path, "/login.js")) {
        if (request.head.method != .GET and request.head.method != .HEAD) return respondMethodNotAllowed(request);
        try respondAuthAsset(request, "text/javascript; charset=utf-8", signin.LOGIN_JS);
        return;
    }

    if (isApiPath(split.path)) {
        const auth_context = try authenticateApi(auth, io, request) orelse {
            try respondUnauthorized(request);
            return;
        };
        const state_changing = request.head.method != .GET and request.head.method != .HEAD;
        if (!requestOriginAllowed(config, request_envelope, request, state_changing and auth_context.usesCookie())) {
            try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"origin_forbidden\"}");
            return;
        }
        try handleApi(allocator, io, config, daemon, auth, env_map, auth_context, split, request);
        return;
    }

    if (std.mem.eql(u8, split.path, "/ws") or std.mem.startsWith(u8, split.path, "/ws/")) {
        try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"websocket_upgrade_required\"}");
        return;
    }

    // Keep hashed/static assets public so the login and app shells can load,
    // but direct unauthenticated navigation lands on the built-in login flow.
    if ((request.head.method == .GET or request.head.method == .HEAD) and
        !looksLikeAsset(split.path) and
        (try authenticate(auth, io, request)) == null)
    {
        try respondLoginRedirect(request);
        return;
    }

    if (request.head.method == .GET or request.head.method == .HEAD) {
        if (try serveStatic(allocator, io, config.static_dir, split.path, request)) return;
    }
    try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"not_found\"}");
}

fn handleLogin(
    allocator: std.mem.Allocator,
    io: std.Io,
    auth: *auth_mod.Service,
    client_key: []const u8,
    secure_cookie: bool,
    request: *std.http.Server.Request,
) !void {
    if (!contentTypeIsJson(requestContentType(request))) {
        try respondJson(request, .unsupported_media_type, "{\"ok\":false,\"error\":\"expected_json\"}");
        return;
    }
    if (request.head.content_length) |length| {
        if (length > MAX_LOGIN_BODY_BYTES) {
            request.head.keep_alive = false;
            try respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"login_body_too_large\"}");
            return;
        }
    }
    const body_reader = try request.readerExpectContinue(&.{});
    const body = body_reader.allocRemaining(allocator, .limited(MAX_LOGIN_BODY_BYTES)) catch {
        request.head.keep_alive = false;
        try respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"login_body_too_large\"}");
        return;
    };
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }

    const LoginBody = struct { token: []const u8 };
    var parsed = std.json.parseFromSlice(LoginBody, allocator, body, .{}) catch {
        try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"invalid_login_json\"}");
        return;
    };
    defer {
        std.crypto.secureZero(u8, @constCast(parsed.value.token));
        parsed.deinit();
    }
    if (parsed.value.token.len > auth_mod.TOKEN_MAX_BYTES) {
        try respondJson(request, .unauthorized, "{\"ok\":false,\"error\":\"invalid_credentials\"}");
        return;
    }

    const login = try auth.login(io, client_key, parsed.value.token, auth_mod.nowMillis(io));
    switch (login) {
        .invalid_credentials => try respondJson(
            request,
            .unauthorized,
            "{\"ok\":false,\"error\":\"invalid_credentials\"}",
        ),
        .rate_limited => try respondJson(
            request,
            .too_many_requests,
            "{\"ok\":false,\"error\":\"login_rate_limited\"}",
        ),
        .session => |issued_value| {
            var issued = issued_value;
            defer issued.clear();
            var cookie_buffer: [256]u8 = undefined;
            defer std.crypto.secureZero(u8, cookie_buffer[0..]);
            const cookie = try auth_mod.formatSessionCookie(&cookie_buffer, &issued, secure_cookie);
            var body_buffer: [128]u8 = undefined;
            const response_body = try std.fmt.bufPrint(
                &body_buffer,
                "{{\"ok\":true,\"max_age_seconds\":{d}}}",
                .{issued.max_age_seconds},
            );
            const headers = BASE_SECURITY_HEADERS ++ [_]std.http.Header{
                .{ .name = "content-type", .value = "application/json; charset=utf-8" },
                .{ .name = "cache-control", .value = "no-store" },
                .{ .name = "set-cookie", .value = cookie },
            };
            file_response.settleBody(request);
            try request.respond(response_body, .{
                .status = .ok,
                .extra_headers = &headers,
            });
        },
    }
}

fn handleRuntimeMetadata(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    config: config_mod,
    request: *std.http.Server.Request,
) !void {
    const status = daemon.callMethod("core.status", daemon_mod.Daemon.EmptyObject{}) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer allocator.free(status.json);
    var parsed = headless.parseResponse(allocator, status.json) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer parsed.deinit();
    const result = parsed.response.result orelse {
        try respondDaemonUnavailable(request);
        return;
    };
    const target = SessionRuntimeTarget.fromStatusResult(result) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    if (!statusAdvertisesCapability(result, headless.access_protocol.PAIR_RUNTIME_CAPABILITY)) {
        try respondDaemonUnavailable(request);
        return;
    }

    var wss_writer: std.Io.Writer.Allocating = .init(allocator);
    defer wss_writer.deinit();
    try wss_writer.writer.writeAll("wss://");
    try wss_writer.writer.writeAll(config.trustedProxyAuthority().?);
    try wss_writer.writer.writeAll("/ws");
    const wss_url = wss_writer.written();
    const metadata: headless.access_protocol.RuntimeEndpointMetadata = .{
        .access_protocol_version = headless.access_protocol.ACCESS_PROTOCOL_VERSION,
        .runtime_id = &target.runtime_id,
        .instance_id = &target.instance_id,
        .https_url = config.trusted_proxy_origin,
        .wss_url = wss_url,
        .capabilities = &.{ headless.access_protocol.PAIR_RUNTIME_CAPABILITY, headless.protocol.ACCESS_PAIR_IDEMPOTENT_CAPABILITY, headless.access_protocol.PAIR_REQUEST_CAPABILITY },
    };
    const body = try std.json.Stringify.valueAlloc(allocator, metadata, .{});
    defer allocator.free(body);
    try respondJson(request, .ok, body);
}

fn handleConnectBootstrap(
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    client_key: []const u8,
    request: *std.http.Server.Request,
) !void {
    const now_ms = auth_mod.nowMillis(io);
    if (try auth.connectPreflight(io, client_key, now_ms) == .rate_limited) {
        try respondJson(request, .too_many_requests, "{\"ok\":false,\"error\":\"connect_bootstrap_rate_limited\"}");
        return;
    }
    if (!contentTypeIsJson(requestContentType(request))) {
        try respondJson(request, .unsupported_media_type, "{\"ok\":false,\"error\":\"expected_json\"}");
        return;
    }
    const body = readBoundedSecretBody(allocator, request, MAX_CONNECT_BOOTSTRAP_BODY_BYTES) catch |err| switch (err) {
        error.AccessBodyTooLarge => {
            request.head.keep_alive = false;
            try respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"connect_bootstrap_body_too_large\"}");
            return;
        },
        else => return err,
    };
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    var parsed = headless.connect_protocol.parseHttpBootstrapRequest(allocator, body) catch {
        _ = try auth.recordConnectAttempt(io, client_key, false, now_ms);
        try respondJson(request, .unauthorized, "{\"ok\":false,\"error\":\"invalid_connect_grant\"}");
        return;
    };
    defer {
        std.crypto.secureZero(u8, @constCast(parsed.value.grant_jwt.reveal()));
        parsed.deinit();
    }
    const bridge_request: headless.connect_protocol.BootstrapConsumeRequest = .{
        .connect_protocol_version = parsed.value.connect_protocol_version,
        .grant_jwt = parsed.value.grant_jwt,
        .expected_issuer = parsed.value.expected_issuer,
        .expected_audience = parsed.value.expected_audience,
        .client_nonce = parsed.value.client_nonce,
        .device_id = parsed.value.connect_device_id,
        .device_key_thumbprint = parsed.value.device_key_thumbprint,
        .device_label = parsed.value.device_label,
    };
    const daemon_result = callConnectBootstrapTargetedAfterBootstrap(
        allocator,
        daemon,
        bridge_request,
    ) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer {
        std.crypto.secureZero(u8, daemon_result.json);
        allocator.free(daemon_result.json);
    }
    var envelope = headless.parseResponse(allocator, daemon_result.json) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer envelope.deinit();
    const result_value = envelope.response.result orelse {
        if (std.mem.eql(u8, rpcErrorCode(envelope.response.err) orelse "", "authentication_rejected")) {
            _ = try auth.recordConnectAttempt(io, client_key, false, now_ms);
            try respondJson(request, .unauthorized, "{\"ok\":false,\"error\":\"invalid_connect_grant\"}");
        } else {
            try respondDaemonUnavailable(request);
        }
        return;
    };
    defer eraseJsonStringField(result_value, "device_credential");
    var issued = std.json.parseFromValue(
        headless.connect_protocol.BootstrapConsumeResult,
        allocator,
        result_value,
        .{},
    ) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer {
        std.crypto.secureZero(u8, @constCast(issued.value.device_credential.reveal()));
        issued.deinit();
    }
    if (issued.value.connect_protocol_version != headless.connect_protocol.CONNECT_PROTOCOL_VERSION) {
        try respondDaemonUnavailable(request);
        return;
    }
    headless.protocol.validateRequestTarget(.{
        .runtime_id = issued.value.runtime_id,
        .instance_id = issued.value.instance_id,
    }) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    headless.access_protocol.validateDeviceId(issued.value.device_id) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    headless.access_protocol.validateSecret(issued.value.device_credential.reveal()) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    headless.access_protocol.validateScopeNames(issued.value.scopes) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    _ = try auth.recordConnectAttempt(io, client_key, true, now_ms);
    try respondConnectBootstrapResult(allocator, request, issued.value);
}

fn handlePairExchange(
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    client_key: []const u8,
    request: *std.http.Server.Request,
) !void {
    const now_ms = auth_mod.nowMillis(io);
    if (try auth.pairPreflight(io, client_key, now_ms) == .rate_limited) {
        try respondJson(request, .too_many_requests, "{\"ok\":false,\"error\":\"pairing_rate_limited\"}");
        return;
    }
    if (!contentTypeIsJson(requestContentType(request))) {
        try respondJson(request, .unsupported_media_type, "{\"ok\":false,\"error\":\"expected_json\"}");
        return;
    }
    const body = readBoundedSecretBody(allocator, request, MAX_ACCESS_BODY_BYTES) catch |err| switch (err) {
        error.AccessBodyTooLarge => {
            request.head.keep_alive = false;
            try respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"access_body_too_large\"}");
            return;
        },
        else => return err,
    };
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    var parsed = headless.access_protocol.parsePairingGrantExchangeRequest(allocator, body) catch {
        _ = try auth.recordPairAttempt(io, client_key, false, now_ms);
        try respondJson(request, .unauthorized, "{\"ok\":false,\"error\":\"invalid_pairing_grant\"}");
        return;
    };
    defer {
        std.crypto.secureZero(u8, @constCast(parsed.value.pairing_token.reveal()));
        parsed.deinit();
    }

    const daemon_result = callPairingExchangeTargetedAfterBootstrap(
        allocator,
        daemon,
        parsed.value,
    ) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer {
        std.crypto.secureZero(u8, daemon_result.json);
        allocator.free(daemon_result.json);
    }
    var envelope = headless.parseResponse(allocator, daemon_result.json) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer envelope.deinit();
    const result_value = envelope.response.result orelse {
        const invalid = rpcErrorCode(envelope.response.err) orelse "";
        if (std.mem.eql(u8, invalid, "authentication_rejected")) {
            _ = try auth.recordPairAttempt(io, client_key, false, now_ms);
            try respondJson(request, .unauthorized, "{\"ok\":false,\"error\":\"invalid_pairing_grant\"}");
        } else {
            try respondJson(request, .service_unavailable, "{\"ok\":false,\"error\":\"pairing_unavailable\"}");
        }
        return;
    };
    defer eraseJsonStringField(result_value, "device_credential");
    var exchanged = std.json.parseFromValue(
        headless.access_protocol.PairingGrantExchangeResult,
        allocator,
        result_value,
        .{},
    ) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer {
        std.crypto.secureZero(u8, @constCast(exchanged.value.device_credential.reveal()));
        exchanged.deinit();
    }
    if (exchanged.value.access_protocol_version != headless.access_protocol.ACCESS_PROTOCOL_VERSION) {
        try respondDaemonUnavailable(request);
        return;
    }
    _ = try auth.recordPairAttempt(io, client_key, true, now_ms);
    try respondPairExchangeResult(allocator, request, exchanged.value);
}

const TAILSCALE_USER_LOGIN_HEADER = "tailscale-user-login";
const TAILSCALE_USER_NAME_HEADER = "tailscale-user-name";

/// Tailnet identity Tailscale Serve attached to a proxied request.
pub const TailscaleRequester = struct {
    login: []const u8,
    name: ?[]const u8,
};

const PairRequestGate = union(enum) {
    /// No trusted proxy is configured: the endpoint does not exist.
    not_found,
    /// Loopback (SSH, local process) or anything else without Serve's envelope.
    serve_required,
    /// Serve envelope but no single valid user identity (for example a
    /// tagged node, which Serve does not attribute to a user).
    identity_required,
    allowed: TailscaleRequester,
};

/// Who asks, or null when the request can't ask for approval and was answered.
fn tailscaleRequester(config: config_mod, envelope: RequestEnvelope, request: *std.http.Server.Request) !?TailscaleRequester {
    switch (pairRequestGate(
        config.trustedProxyAuthority() != null,
        envelope,
        uniqueHeaderValue(request, TAILSCALE_USER_LOGIN_HEADER),
        uniqueHeaderValue(request, TAILSCALE_USER_NAME_HEADER),
    )) {
        .not_found => try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"not_found\"}"),
        .serve_required => try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"tailscale_serve_required\"}"),
        .identity_required => try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"tailscale_identity_required\"}"),
        .allowed => |identity| return identity,
    }
    return null;
}

/// Approval pairing is unauthenticated, so it is accepted only from the exact
/// Tailscale Serve envelope with exactly one valid user login. Serve replaces
/// any client-supplied `Tailscale-User-*` headers with the caller's identity.
fn pairRequestGate(
    trusted_proxy_configured: bool,
    envelope: RequestEnvelope,
    login_header: HeaderValue,
    name_header: HeaderValue,
) PairRequestGate {
    if (!trusted_proxy_configured) return .not_found;
    if (envelope != .trusted_proxy) return .serve_required;
    const login = switch (login_header) {
        .value => |value| value,
        else => return .identity_required,
    };
    headless.access_protocol.validateRequesterLogin(login) catch return .identity_required;
    const name: ?[]const u8 = switch (name_header) {
        .value => |value| if (headless.access_protocol.validateDeviceLabel(value)) |_| value else |_| null,
        else => null,
    };
    return .{ .allowed = .{ .login = login, .name = name } };
}

fn readPairRequestBody(allocator: std.mem.Allocator, request: *std.http.Server.Request) !?[]u8 {
    if (!contentTypeIsJson(requestContentType(request))) {
        try respondJson(request, .unsupported_media_type, "{\"ok\":false,\"error\":\"expected_json\"}");
        return null;
    }
    return readBoundedSecretBody(allocator, request, headless.access_protocol.MAX_PAIR_REQUEST_BODY_BYTES) catch |err| switch (err) {
        error.AccessBodyTooLarge => {
            request.head.keep_alive = false;
            try respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"pairing_request_body_too_large\"}");
            return null;
        },
        else => return err,
    };
}

/// `POST /auth/pair/request`: queue a request for the owner to approve.
fn handlePairRequestSubmit(
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    client_key: []const u8,
    requester: TailscaleRequester,
    request: *std.http.Server.Request,
) !void {
    const now_ms = auth_mod.nowMillis(io);
    if (try auth.pairRequestPreflight(io, client_key, now_ms) == .rate_limited) {
        try respondJson(request, .too_many_requests, "{\"ok\":false,\"error\":\"pairing_request_rate_limited\"}");
        return;
    }
    const body = (try readPairRequestBody(allocator, request)) orelse return;
    defer allocator.free(body);
    _ = try auth.recordPairRequest(io, client_key, now_ms);
    var parsed = headless.access_protocol.parsePairingRequestHttpRequest(allocator, body) catch {
        try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"invalid_pairing_request\"}");
        return;
    };
    defer parsed.deinit();
    const daemon_result = callMethodTargetedAfterBootstrap(
        allocator,
        daemon,
        headless.access_protocol.METHOD_DAEMON_PAIRING_REQUEST_SUBMIT,
        headless.access_protocol.PairingRequestSubmitRequest{
            .access_protocol_version = headless.access_protocol.ACCESS_PROTOCOL_VERSION,
            .request_id = parsed.value.request_id,
            .device_label = parsed.value.device_label,
            .requester_login = requester.login,
            .requester_name = requester.name,
            .requester_address = client_key,
        },
    ) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer allocator.free(daemon_result.json);
    var envelope = headless.parseResponse(allocator, daemon_result.json) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer envelope.deinit();
    const result_value = envelope.response.result orelse {
        const code = rpcErrorCode(envelope.response.err) orelse "";
        const mapped = pairRequestSubmitError(code);
        try respondJson(request, mapped.status, mapped.body);
        return;
    };
    var submitted = std.json.parseFromValue(headless.access_protocol.PairingRequestSubmitResult, allocator, result_value, .{}) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer submitted.deinit();
    const out = try std.json.Stringify.valueAlloc(allocator, submitted.value, .{});
    defer allocator.free(out);
    try respondJson(request, .accepted, out);
}

const MappedError = struct { status: std.http.Status, body: []const u8 };

fn pairRequestSubmitError(code: []const u8) MappedError {
    if (std.mem.eql(u8, code, "too_many_pairing_requests")) return .{ .status = .too_many_requests, .body = "{\"ok\":false,\"error\":\"too_many_pairing_requests\"}" };
    if (std.mem.eql(u8, code, "pairing_request_queue_full")) return .{ .status = .service_unavailable, .body = "{\"ok\":false,\"error\":\"pairing_request_queue_full\"}" };
    if (std.mem.eql(u8, code, "duplicate_pairing_request")) return .{ .status = .conflict, .body = "{\"ok\":false,\"error\":\"duplicate_pairing_request\"}" };
    if (std.mem.eql(u8, code, headless.protocol.ERR_INVALID_PARAMS)) return .{ .status = .bad_request, .body = "{\"ok\":false,\"error\":\"invalid_pairing_request\"}" };
    return .{ .status = .service_unavailable, .body = "{\"ok\":false,\"error\":\"pairing_unavailable\"}" };
}

/// `POST /auth/pair/request/status`: the requester's decision poll. Bound to
/// the identity and tailnet address that submitted; an approved grant is
/// written exactly once and every staging buffer is cleared.
fn handlePairRequestStatus(
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    client_key: []const u8,
    requester: TailscaleRequester,
    request: *std.http.Server.Request,
) !void {
    const now_ms = auth_mod.nowMillis(io);
    if (try auth.pairPollPreflight(io, client_key, now_ms) == .rate_limited) {
        try respondJson(request, .too_many_requests, "{\"ok\":false,\"error\":\"pairing_request_rate_limited\"}");
        return;
    }
    const body = (try readPairRequestBody(allocator, request)) orelse return;
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    var parsed = headless.access_protocol.parsePairingRequestPollHttpRequest(allocator, body) catch {
        _ = try auth.recordPairPollMiss(io, client_key, now_ms);
        try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"invalid_pairing_request\"}");
        return;
    };
    defer parsed.deinit();
    const daemon_result = callMethodTargetedAfterBootstrap(
        allocator,
        daemon,
        headless.access_protocol.METHOD_DAEMON_PAIRING_REQUEST_POLL,
        headless.access_protocol.PairingRequestPollRequest{
            .access_protocol_version = headless.access_protocol.ACCESS_PROTOCOL_VERSION,
            .request_id = parsed.value.request_id,
            .requester_login = requester.login,
            .requester_address = client_key,
        },
    ) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer {
        std.crypto.secureZero(u8, daemon_result.json);
        allocator.free(daemon_result.json);
    }
    var envelope = headless.parseResponse(allocator, daemon_result.json) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer envelope.deinit();
    const result_value = envelope.response.result orelse {
        if (std.mem.eql(u8, rpcErrorCode(envelope.response.err) orelse "", "unknown_pairing_request")) {
            _ = try auth.recordPairPollMiss(io, client_key, now_ms);
            try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"unknown_pairing_request\"}");
        } else {
            try respondDaemonUnavailable(request);
        }
        return;
    };
    defer eraseJsonStringField(result_value, "pairing_token");
    var polled = std.json.parseFromValue(headless.access_protocol.PairingRequestPollResult, allocator, result_value, .{}) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer {
        if (polled.value.pairing_token) |token| std.crypto.secureZero(u8, @constCast(token.reveal()));
        polled.deinit();
    }
    try respondPairRequestPollResult(allocator, request, polled.value);
}

fn respondPairRequestPollResult(
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    result: headless.access_protocol.PairingRequestPollResult,
) !void {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer {
        std.crypto.secureZero(u8, writer.written());
        writer.deinit();
    }
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try json.beginObject();
    try json.objectField("access_protocol_version");
    try json.write(result.access_protocol_version);
    try json.objectField("status");
    try json.write(result.status);
    try json.objectField("match_code");
    try json.write(result.match_code);
    try json.objectField("expires_at_ms");
    try json.write(result.expires_at_ms);
    if (result.status == .approved) {
        const token = result.pairing_token orelse return respondDaemonUnavailable(request);
        try json.objectField("runtime_id");
        try json.write(result.runtime_id orelse return respondDaemonUnavailable(request));
        try json.objectField("instance_id");
        try json.write(result.instance_id orelse return respondDaemonUnavailable(request));
        try json.objectField("grant_id");
        try json.write(result.grant_id orelse return respondDaemonUnavailable(request));
        try json.objectField("pairing_token");
        try json.write(token.reveal());
        try json.objectField("preset");
        try json.write(result.preset);
    }
    try json.endObject();
    const body = try writer.toOwnedSlice();
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    try respondJson(request, .ok, body);
}

fn handleAccessToken(
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    client_key: []const u8,
    request: *std.http.Server.Request,
) !void {
    const now_ms = auth_mod.nowMillis(io);
    if (try auth.devicePreflight(io, client_key, now_ms) == .rate_limited) {
        try respondJson(request, .too_many_requests, "{\"ok\":false,\"error\":\"device_auth_rate_limited\"}");
        return;
    }
    const header = switch (uniqueHeaderValue(request, "authorization")) {
        .value => |value| value,
        .invalid => {
            eraseHeaderValues(request, "authorization");
            _ = try auth.recordDeviceAttempt(io, client_key, false, now_ms);
            try respondUnauthorized(request);
            return;
        },
        .none => {
            _ = try auth.recordDeviceAttempt(io, client_key, false, now_ms);
            try respondUnauthorized(request);
            return;
        },
    };
    const device_auth = parseDeviceAuthorization(header) orelse {
        std.crypto.secureZero(u8, @constCast(header));
        _ = try auth.recordDeviceAttempt(io, client_key, false, now_ms);
        try respondUnauthorized(request);
        return;
    };
    defer std.crypto.secureZero(u8, @constCast(device_auth.credential));
    if (!contentTypeIsJson(requestContentType(request))) {
        try respondJson(request, .unsupported_media_type, "{\"ok\":false,\"error\":\"expected_json\"}");
        return;
    }
    const body = readBoundedSecretBody(allocator, request, MAX_ACCESS_BODY_BYTES) catch |err| switch (err) {
        error.AccessBodyTooLarge => {
            request.head.keep_alive = false;
            try respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"access_body_too_large\"}");
            return;
        },
        else => return err,
    };
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    var parsed = headless.access_protocol.parseAccessTokenRequest(allocator, body) catch {
        try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"invalid_access_request\"}");
        return;
    };
    defer parsed.deinit();
    const params: headless.access_protocol.DeviceAuthenticateRequest = .{
        .access_protocol_version = headless.access_protocol.ACCESS_PROTOCOL_VERSION,
        .device_id = device_auth.device_id,
        .device_credential = .{ .bytes = device_auth.credential },
        .requested_scopes = parsed.value.requested_scopes,
    };
    const daemon_result = callDeviceAuthenticateTargetedAfterBootstrap(
        allocator,
        daemon,
        params,
    ) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer {
        std.crypto.secureZero(u8, daemon_result.json);
        allocator.free(daemon_result.json);
    }
    var envelope = headless.parseResponse(allocator, daemon_result.json) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer envelope.deinit();
    const result_value = envelope.response.result orelse {
        const code = rpcErrorCode(envelope.response.err) orelse "";
        if (std.mem.eql(u8, code, "authentication_rejected")) {
            _ = try auth.recordDeviceAttempt(io, client_key, false, now_ms);
            try respondUnauthorized(request);
        } else {
            try respondDaemonUnavailable(request);
        }
        return;
    };
    var authorized = std.json.parseFromValue(
        headless.access_protocol.DeviceAuthorizationResult,
        allocator,
        result_value,
        .{},
    ) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer authorized.deinit();
    if (authorized.value.access_protocol_version != headless.access_protocol.ACCESS_PROTOCOL_VERSION or
        !std.mem.eql(u8, authorized.value.device_id, device_auth.device_id))
    {
        try respondDaemonUnavailable(request);
        return;
    }
    // A browser's credential is only good for its session cookie: a token would
    // work without the page's origin and without what browsers may not do.
    if (authorized.value.kind != null) {
        _ = try auth.recordDeviceAttempt(io, client_key, false, now_ms);
        try respondUnauthorized(request);
        return;
    }
    const scope_mask = headless.access_protocol.scopeMask(authorized.value.scopes) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    if (scope_mask != (headless.access_protocol.scopeMask(parsed.value.requested_scopes) catch unreachable)) {
        try respondDaemonUnavailable(request);
        return;
    }
    _ = try auth.recordDeviceAttempt(io, client_key, true, now_ms);
    var issued = auth.pair_credentials.issueAccessToken(
        io,
        device_auth.device_id,
        scope_mask,
        now_ms,
        auth_mod.unixNowMillis(io),
    ) catch {
        try respondJson(request, .service_unavailable, "{\"ok\":false,\"error\":\"access_token_capacity\"}");
        return;
    };
    defer issued.clear();
    try respondAccessTokenResult(allocator, request, &issued, authorized.value.scopes);
}

fn handleWebSocketTicket(
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    client_key: []const u8,
    request: *std.http.Server.Request,
) !void {
    const now_ms = auth_mod.nowMillis(io);
    if (try auth.ticketPreflight(io, client_key, now_ms) == .rate_limited) {
        try respondJson(request, .too_many_requests, "{\"ok\":false,\"error\":\"ticket_auth_rate_limited\"}");
        return;
    }
    const authorization = switch (uniqueHeaderValue(request, "authorization")) {
        .value => |value| value,
        .invalid => {
            eraseHeaderValues(request, "authorization");
            _ = try auth.recordTicketAttempt(io, client_key, false, now_ms);
            try respondUnauthorized(request);
            return;
        },
        .none => {
            _ = try auth.recordTicketAttempt(io, client_key, false, now_ms);
            try respondUnauthorized(request);
            return;
        },
    };
    const bearer = parseBearer(authorization) orelse {
        std.crypto.secureZero(u8, @constCast(authorization));
        _ = try auth.recordTicketAttempt(io, client_key, false, now_ms);
        try respondUnauthorized(request);
        return;
    };
    defer std.crypto.secureZero(u8, @constCast(bearer));
    var claims = (try auth.pair_credentials.validateAccessToken(
        io,
        bearer,
        now_ms,
    )) orelse {
        _ = try auth.recordTicketAttempt(io, client_key, false, now_ms);
        try respondUnauthorized(request);
        return;
    };
    _ = try auth.recordTicketAttempt(io, client_key, true, now_ms);
    defer claims.clear();
    if (!contentTypeIsJson(requestContentType(request))) {
        try respondJson(request, .unsupported_media_type, "{\"ok\":false,\"error\":\"expected_json\"}");
        return;
    }
    const body = readBoundedSecretBody(allocator, request, MAX_ACCESS_BODY_BYTES) catch |err| switch (err) {
        error.AccessBodyTooLarge => {
            request.head.keep_alive = false;
            try respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"access_body_too_large\"}");
            return;
        },
        else => return err,
    };
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    var parsed = headless.access_protocol.parseWebSocketTicketRequest(allocator, body) catch {
        try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"invalid_ticket_request\"}");
        return;
    };
    defer parsed.deinit();
    const bootstrap_mask = headless.access_protocol.webSocketBootstrapScopeMask();
    if (!headless.access_protocol.scopeMaskContains(claims.scope_mask, bootstrap_mask)) {
        try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"insufficient_scope\"}");
        return;
    }
    if (!try authorizeApiContext(allocator, daemon, auth, .{ .pair = claims }, claims.scope_mask, request)) return;
    var issued = auth.pair_credentials.issueWebSocketTicket(
        io,
        claims,
        auth_mod.nowMillis(io),
        auth_mod.unixNowMillis(io),
    ) catch {
        try respondJson(request, .service_unavailable, "{\"ok\":false,\"error\":\"ticket_capacity\"}");
        return;
    };
    defer issued.clear();
    try respondWebSocketTicketResult(allocator, request, &issued);
}

fn handleApi(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    env_map: *const std.process.Environ.Map,
    auth_context: AuthContext,
    split: SplitTarget,
    request: *std.http.Server.Request,
) !void {
    if (std.mem.eql(u8, split.path, "/api/file") or std.mem.eql(u8, split.path, "/api/preview")) {
        try handleWorkspaceFile(allocator, io, config, daemon, auth, env_map, auth_context, split, request);
        return;
    }

    if (std.mem.eql(u8, split.path, FILE_PASS_PATH)) {
        const devices: PairedDevices = .{ .allocator = allocator, .daemon = daemon, .auth = auth };
        return handleFilePassRequest(allocator, io, daemon, auth, devices, auth_context, request);
    }

    if (std.mem.eql(u8, split.path, "/api/desktop")) {
        if (auth_context == .pair) return respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"owner_required\"}");
        if (request.head.method != .GET) return respondMethodNotAllowed(request);
        // Enabled is configuration, not a claim that the graphical session is alive.
        const body = try std.json.Stringify.valueAlloc(allocator, .{
            .enabled = desktop_mod.enabled(config),
            .target = "gateway_host",
        }, .{});
        defer allocator.free(body);
        return respondJson(request, .ok, body);
    }

    if (std.mem.eql(u8, split.path, "/api/chat-connections")) {
        // Paired clients are scoped to this runtime, not the host's other accounts.
        if (auth_context == .pair) return respondJson(request, .forbidden, "{\"ok\":false,\"error\":{\"message\":\"Owner login required for saved connections\"}}");
        if (request.head.method != .GET) return respondMethodNotAllowed(request);
        const body = daemon.runtime_router.catalog() catch |err| {
            const message = try std.json.Stringify.valueAlloc(allocator, .{ .ok = false, .@"error" = .{ .message = @errorName(err) } }, .{});
            defer allocator.free(message);
            return respondJson(request, .service_unavailable, message);
        };
        defer allocator.free(body);
        return respondJson(request, .ok, body);
    }
    if (std.mem.eql(u8, split.path, "/api/chat-connection-rpc")) {
        if (auth_context == .pair) return respondJson(request, .forbidden, "{\"ok\":false,\"error\":{\"message\":\"Owner login required for saved connections\"}}");
        if (request.head.method != .POST) return respondMethodNotAllowed(request);
        if (request.head.content_length) |length| {
            if (length > MAX_RPC_FRAME_BYTES) {
                request.head.keep_alive = false;
                return respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":{\"message\":\"Connection request too large\"}}");
            }
        }
        const reader = try request.readerExpectContinue(&.{});
        const body = reader.allocRemaining(allocator, .limited(MAX_RPC_FRAME_BYTES)) catch {
            request.head.keep_alive = false;
            return respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":{\"message\":\"Connection request too large\"}}");
        };
        defer allocator.free(body);
        if (headless.protocol.tooDeep(body)) return respondJson(request, .bad_request, "{\"ok\":false,\"error\":{\"message\":\"" ++ headless.protocol.JSON_TOO_DEEP ++ "\"}}");
        const Input = struct { profile_id: []const u8, runtime_id: []const u8, method: []const u8, params: std.json.Value };
        var input = std.json.parseFromSlice(Input, allocator, body, .{}) catch
            return respondJson(request, .bad_request, "{\"ok\":false,\"error\":{\"message\":\"Invalid connection request\"}}");
        defer input.deinit();
        const result = daemon.runtime_router.call(input.value.profile_id, input.value.runtime_id, input.value.method, input.value.params) catch |err| {
            const message = try std.json.Stringify.valueAlloc(allocator, .{ .ok = false, .@"error" = .{ .message = @errorName(err) } }, .{});
            defer allocator.free(message);
            return respondJson(request, .service_unavailable, message);
        };
        defer allocator.free(result);
        return respondJson(request, .ok, result);
    }

    if (std.mem.eql(u8, split.path, "/api/theme")) {
        if (request.head.method != .GET) return respondMethodNotAllowed(request);
        if (!try authorizeApiContext(allocator, daemon, auth, auth_context, headless.access_protocol.scopeBit(.runtime_read), request)) return;
        const resolved = try theme_mod.resolve(allocator, io, env_map);
        const body = try theme_mod.encodeJson(allocator, resolved);
        defer allocator.free(body);
        try respondJson(request, .ok, body);
        return;
    }

    if (std.mem.eql(u8, split.path, "/api/health") or
        std.mem.eql(u8, split.path, "/api/status"))
    {
        if (request.head.method != .GET) return respondMethodNotAllowed(request);
        if (!try authorizeApiContext(allocator, daemon, auth, auth_context, headless.access_protocol.scopeBit(.runtime_read), request)) return;
        try respondDaemonStatus(allocator, daemon, request);
        return;
    }

    if (std.mem.eql(u8, split.path, "/api/snapshot")) {
        if (request.head.method != .GET) return respondMethodNotAllowed(request);
        if (!try authorizeApiContext(allocator, daemon, auth, auth_context, headless.access_protocol.webSocketBootstrapScopeMask(), request)) return;
        const result = callMethodTargetedAfterBootstrap(
            allocator,
            daemon,
            "core.snapshot",
            SnapshotParams{},
        ) catch {
            try respondDaemonUnavailable(request);
            return;
        };
        defer allocator.free(result.json);
        try respondJson(request, if (rpcSucceeded(allocator, result.json)) .ok else .service_unavailable, result.json);
        return;
    }

    if (std.mem.eql(u8, split.path, "/api/attachment") and request.head.method == .POST) {
        if (!try authorizeApiContext(allocator, daemon, auth, auth_context, headless.access_protocol.scopeBit(.chat_write), request)) return;
        const mime = supportedImageMime(requestContentType(request)) orelse {
            try respondJson(request, .unsupported_media_type, "{\"ok\":false,\"error\":\"unsupported_image_type\"}");
            return;
        };
        const body_reader = try request.readerExpectContinue(&.{});
        const body = body_reader.allocRemaining(allocator, .limited(MAX_CHAT_IMAGE_BYTES)) catch {
            request.head.keep_alive = false;
            try respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"image_too_large\"}");
            return;
        };
        defer allocator.free(body);
        if (!imageBytesMatchMime(mime, body)) {
            try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"invalid_image\"}");
            return;
        }

        const stored = try storeChatImage(allocator, io, config.pref_path, mime, body);
        defer stored.deinit(allocator);
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        try std.json.Stringify.value(.{
            .ok = true,
            .attachment = .{
                .path = stored.path,
                .mime = mime,
                .byte_size = body.len,
                .attachment_id = stored.attachment_id,
            },
        }, .{}, &writer.writer);
        const response = try writer.toOwnedSlice();
        defer allocator.free(response);
        try respondJson(request, .created, response);
        return;
    }

    if (std.mem.eql(u8, split.path, ATTACHED_VIDEO_PATH)) {
        try handleAttachedVideo(allocator, io, daemon, auth, auth_context, split, request);
        return;
    }

    // Non-image chat files (PDFs, documents, archives, ...) are stored on the
    // gateway host under their original name. The web composer inserts the
    // returned path into the prompt, and the agent reads the file from there.
    if (std.mem.eql(u8, split.path, "/api/chat-file") and request.head.method == .POST) {
        if (!try authorizeApiContext(allocator, daemon, auth, auth_context, headless.access_protocol.scopeBit(.chat_write), request)) return;
        const raw_name = queryValue(split.query, "name") orelse "";
        const decoded_name = try decodeQueryComponent(allocator, raw_name);
        defer allocator.free(decoded_name);
        const file_name = try sanitizeChatFileName(allocator, decoded_name);
        defer allocator.free(file_name);
        const body_reader = try request.readerExpectContinue(&.{});
        const body = body_reader.allocRemaining(allocator, .limited(MAX_CHAT_FILE_BYTES)) catch {
            request.head.keep_alive = false;
            try respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"file_too_large\"}");
            return;
        };
        defer allocator.free(body);
        const stored = try storeChatFile(allocator, io, config.pref_path, file_name, body);
        defer stored.deinit(allocator);
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        try std.json.Stringify.value(.{
            .ok = true,
            .file = .{
                .path = stored.path,
                .name = file_name,
                .byte_size = body.len,
            },
        }, .{}, &writer.writer);
        const response = try writer.toOwnedSlice();
        defer allocator.free(response);
        try respondJson(request, .created, response);
        return;
    }

    if (std.mem.eql(u8, split.path, "/api/attachment") and
        (request.head.method == .GET or request.head.method == .DELETE))
    {
        const attachment_scope = if (request.head.method == .GET)
            headless.access_protocol.scopeBit(.chat_read)
        else
            headless.access_protocol.scopeBit(.chat_write);
        if (!try authorizeApiContext(allocator, daemon, auth, auth_context, attachment_scope, request)) return;
        const attachment_id = queryValue(split.query, "id") orelse {
            try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"missing_attachment_id\"}");
            return;
        };
        if (!validAttachmentId(attachment_id)) {
            try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"invalid_attachment_id\"}");
            return;
        }
        const attachment_mime = attachmentMime(attachment_id) orelse unreachable;
        const path = try std.fs.path.join(allocator, &.{ config.pref_path, WEB_CHAT_IMAGE_DIR, attachment_id });
        defer allocator.free(path);
        if (request.head.method == .DELETE) {
            std.Io.Dir.deleteFileAbsolute(io, path) catch {
                try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"attachment_not_found\"}");
                return;
            };
            try respondJson(request, .ok, "{\"ok\":true}");
            return;
        }
        const bytes = readFileLimited(allocator, io, path) catch {
            try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"attachment_not_found\"}");
            return;
        };
        defer allocator.free(bytes);
        if (!imageBytesMatchMime(attachment_mime, bytes)) {
            try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"attachment_not_found\"}");
            return;
        }
        try respondData(request, .ok, attachment_mime, bytes);
        return;
    }

    if (std.mem.eql(u8, split.path, "/api/rpc")) {
        if (request.head.method != .POST) return respondMethodNotAllowed(request);
        try handleRpc(allocator, daemon, auth, auth_context, request);
        return;
    }

    try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"not_found\"}");
}

fn handleWorkspaceFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    env_map: *const std.process.Environ.Map,
    auth_context: AuthContext,
    split: SplitTarget,
    request: *std.http.Server.Request,
) !void {
    const devices: PairedDevices = .{ .allocator = allocator, .daemon = daemon, .auth = auth };
    if (!try authorizeFileContext(devices, auth_context, .repository_read, request)) return;
    try serveWorkspaceFile(allocator, io, config, daemon, env_map, split, request, null);
}

const FILE_PASS_PATH = "/api/file/pass";
const FILE_PASS_HEADER = "X-Verde-File-Pass";
const FilePass = auth_mod.PairCredentialManager.FilePass;
const MAX_FILE_PASS_BODY_BYTES = 3 * std.fs.max_path_bytes;

/// Re-checks a paired device with the daemon. Injected so tests can refuse one.
const PairedDevices = struct {
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,

    fn check(self: PairedDevices, device_id: *const [32]u8, scope: headless.access_protocol.Scope) DeviceAuthorizationStatus {
        return checkPairedDevice(self.allocator, self.daemon, self.auth, device_id, headless.access_protocol.scopeBit(scope));
    }
};

/// `authorizeApiContext` for a file: the deadline is not checked here, and tests
/// can stand in for the daemon.
fn authorizeFileContext(devices: anytype, context: AuthContext, scope: headless.access_protocol.Scope, request: *std.http.Server.Request) !bool {
    const claims = switch (context) {
        .owner_bearer, .owner_session => return true,
        .pair => |claims| claims,
    };
    if (!headless.access_protocol.scopeMaskContains(claims.scope_mask, headless.access_protocol.scopeBit(scope))) {
        try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"insufficient_scope\"}");
        return false;
    }
    return respondDeviceStatus(devices.check(&claims.device_id, scope), request);
}

fn respondDeviceStatus(status: DeviceAuthorizationStatus, request: *std.http.Server.Request) !bool {
    switch (status) {
        .authorized => return true,
        .rejected => try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"insufficient_scope\"}"),
        .unavailable => try respondDaemonUnavailable(request),
    }
    return false;
}

/// `POST /api/file/pass {"path"}`: a paired device trades its bearer for a pass
/// that reads this version of this one file. The path is checked exactly like
/// `/api/file`, here and again on every use. Its 404 says `file_not_found`; a
/// gateway without passes says `not_found`.
fn handleFilePassRequest(
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    devices: anytype,
    context: AuthContext,
    request: *std.http.Server.Request,
) !void {
    if (request.head.method != .POST) return respondMethodNotAllowed(request);
    const claims = switch (context) {
        .pair => |claims| claims,
        else => return respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"paired_device_required\"}"),
    };
    if (!try authorizeFileContext(devices, context, .repository_read, request)) return;
    if (!contentTypeIsJson(requestContentType(request)))
        return respondJson(request, .unsupported_media_type, "{\"ok\":false,\"error\":\"expected_json\"}");
    const body = readBoundedSecretBody(allocator, request, MAX_FILE_PASS_BODY_BYTES) catch |err| switch (err) {
        error.AccessBodyTooLarge => {
            request.head.keep_alive = false;
            return respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"path_too_long\"}");
        },
        else => return err,
    };
    defer allocator.free(body);
    var parsed = std.json.parseFromSlice(struct { path: []const u8 }, allocator, body, .{}) catch
        return respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"invalid_pass_request\"}");
    defer parsed.deinit();
    const opened = try openWorkspaceFile(allocator, io, daemon, parsed.value.path, request) orelse return;
    defer opened.file.close(io);
    var tag_buffer: [128]u8 = undefined;
    const tag = file_response.entityTag(&tag_buffer, opened.stat);
    var pass = auth.pair_credentials.issueFilePass(io, &claims.device_id, parsed.value.path, tag, auth_mod.bootMillis(io)) catch |err| switch (err) {
        error.Canceled => return err,
        else => return respondJson(request, .service_unavailable, "{\"ok\":false,\"error\":\"pass_capacity\"}"),
    };
    defer std.crypto.secureZero(u8, &pass);
    // A duration, not a date: the phone's clock may disagree with this one.
    var reply_buffer: [384]u8 = undefined;
    defer std.crypto.secureZero(u8, &reply_buffer);
    var reply_writer = std.Io.Writer.fixed(&reply_buffer);
    std.json.Stringify.value(.{ .pass = @as([]const u8, &pass), .expires_in_ms = auth_mod.FILE_PASS_TTL_MS, .size = opened.stat.size, .etag = tag }, .{}, &reply_writer) catch unreachable;
    const reply = reply_writer.buffered();
    try respondJson(request, .ok, reply);
}

/// A request that presents a pass is judged by the pass alone. Answers it and
/// returns null unless the pass is live, names exactly this path, and its
/// device is still paired with `repository:read`. The caller compares the version.
fn acceptFilePass(
    allocator: std.mem.Allocator,
    io: std.Io,
    auth: *auth_mod.Service,
    devices: anytype,
    split: SplitTarget,
    request: *std.http.Server.Request,
) !?FilePass {
    const path = try decodeQueryComponent(allocator, queryValue(split.query, "path") orelse "");
    defer allocator.free(path);
    const known = switch (uniqueHeaderValue(request, FILE_PASS_HEADER)) {
        .value => |pass| try auth.pair_credentials.validateFilePass(io, pass, path, auth_mod.bootMillis(io)),
        else => null,
    };
    // Before any answer: a sent response ends access to the request's headers.
    eraseHeaderValues(request, FILE_PASS_HEADER);
    if (request.head.method != .GET and request.head.method != .HEAD) {
        try respondMethodNotAllowed(request);
        return null;
    }
    const pass = known orelse {
        // Unknown, expired and another file's pass look the same.
        try respondUnauthorized(request);
        return null;
    };
    return if (try respondDeviceStatus(devices.check(&pass.device_id, .repository_read), request)) pass else null;
}

/// Answers a request that presents a pass, or, when it asks for the bytes of a
/// slice, lets it wait for its turn. Returns whether the queue has taken over
/// the connection. Everything is checked before the wait, so a refusal comes at
/// once, and again when the turn comes.
fn handleSliceRequest(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod,
    request_envelope: RequestEnvelope,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    devices: anytype,
    env_map: *const std.process.Environ.Map,
    queue: *slice_queue.Queue,
    stream: std.Io.net.Stream,
    request: *std.http.Server.Request,
) !bool {
    if (!requestOriginAllowed(config, request_envelope, request, false)) {
        eraseHeaderValues(request, FILE_PASS_HEADER);
        try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"origin_forbidden\"}");
        return false;
    }
    const target = request.head.target;
    const split = splitTarget(target);
    const pass = try acceptFilePass(allocator, io, auth, devices, split, request) orelse return false;
    if (request.head.method == .HEAD) {
        try serveWorkspaceFile(allocator, io, config, daemon, env_map, split, request, .{ .pass = pass });
        return false;
    }
    var checked: ?file_response.Slice = null;
    try serveWorkspaceFile(allocator, io, config, daemon, env_map, split, request, .{ .pass = pass, .step = .{ .check = &checked } });
    const slice = checked orelse return false;
    queue.enter(io, .{ .stream = stream, .device_id = pass.device_id, .pass = pass.digest, .from = slice.from, .target = target }) catch |err| {
        if (err == error.Canceled) return err;
        try respondJson(request, .service_unavailable, "{\"ok\":false,\"error\":\"slice_queue_full\"}");
        return false;
    };
    return true;
}

/// Answers slices whose turn has come. `devices` is injected so tests can refuse one.
fn SliceSender(comptime Devices: type) type {
    return struct {
        allocator: std.mem.Allocator,
        config: config_mod,
        daemon: *daemon_mod.Daemon,
        auth: *auth_mod.Service,
        env_map: *const std.process.Environ.Map,
        devices: Devices,

        fn interface(self: *@This()) slice_queue.Sender {
            return .{ .context = self, .send = send, .refuse = refuse };
        }

        fn send(context: *anyopaque, turn: slice_queue.Turn) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            const stream = turn.place.request.stream;
            limitStalledWrites(stream, STALLED_DOWNLOAD_MS);
            var answer: SliceAnswer = undefined;
            self.sendChecked(turn, answer.init(turn.io, stream)) catch |err| switch (err) {
                error.SliceReplaced, error.Canceled => {},
                else => log.warn("slice ended early: {s}", .{@errorName(err)}),
            };
        }

        fn sendChecked(self: *@This(), turn: slice_queue.Turn, request: *std.http.Server.Request) !void {
            const io = turn.io;
            const split = splitTarget(turn.place.request.target);
            const path = try decodeQueryComponent(self.allocator, queryValue(split.query, "path") orelse "");
            defer self.allocator.free(path);
            const pass = try self.auth.pair_credentials.findFilePass(io, turn.place.request.pass, path, auth_mod.bootMillis(io)) orelse
                return respondUnauthorized(request);
            if (!try respondDeviceStatus(self.devices.check(&pass.device_id, .repository_read), request)) return;
            try serveWorkspaceFile(self.allocator, io, self.config, self.daemon, self.env_map, split, request, .{ .pass = pass, .step = .{ .send = turn } });
        }

        fn refuse(io: std.Io, stream: std.Io.net.Stream) void {
            var answer: SliceAnswer = undefined;
            respondSliceReplaced(answer.init(io, stream));
        }
    };
}

fn respondSliceReplaced(request: *std.http.Server.Request) void {
    respondJson(request, .service_unavailable, "{\"ok\":false,\"error\":\"slice_replaced\"}") catch {};
}

/// Answers on a connection whose request was read, checked and discarded before
/// the wait. The connection ends with this answer.
const SliceAnswer = struct {
    const HEAD = "GET /api/file HTTP/1.1\r\nConnection: close\r\n\r\n";

    head: [HEAD.len]u8,
    input: std.Io.Reader,
    send_buffer: [16 * 1024]u8,
    writer: std.Io.net.Stream.Writer,
    server: std.http.Server,
    request: std.http.Server.Request,

    /// Keeps pointers into `self`, which must not move.
    fn init(self: *SliceAnswer, io: std.Io, stream: std.Io.net.Stream) *std.http.Server.Request {
        self.head = HEAD.*;
        self.input = .fixed(&self.head);
        self.writer = stream.writer(io, &self.send_buffer);
        self.server = .init(&self.input, &self.writer.interface);
        self.request = self.server.receiveHead() catch unreachable;
        return &self.request;
    }
};

/// How a request with a pass goes through `serveWorkspaceFile`.
const SliceStep = struct {
    pass: FilePass,
    step: union(enum) {
        /// HEAD: nothing to wait for.
        answer,
        /// Check everything and store the slice here instead of sending it.
        check: *?file_response.Slice,
        /// Its turn has come: send it, unless it was asked for again meanwhile.
        send: slice_queue.Turn,
    } = .answer,
};

const OpenedFile = struct { file: std.Io.File, stat: std.Io.File.Stat };

/// Opens a regular file beneath a registered workspace root. Answers the
/// request itself and returns null when the file may not be served.
fn openWorkspaceFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    path: []const u8,
    request: *std.http.Server.Request,
) !?OpenedFile {
    if (!validServedFilePath(path)) {
        try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"invalid_path\"}");
        return null;
    }
    var lister: WorkspaceRootLister = .{ .allocator = allocator, .daemon = daemon };
    const paths = daemon.workspace_roots.snapshot(allocator, io, auth_mod.nowMillis(io), &lister) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => {
            try respondDaemonUnavailable(request);
            return null;
        },
    };
    const roots: served_files.Roots = .{ .paths = paths };
    defer roots.deinit(allocator);
    const file = roots.open(allocator, io, path) catch |err| {
        switch (err) {
            error.PathOutsideWorkspace => try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"path_outside_workspace\"}"),
            error.FileNotFound => try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"file_not_found\"}"),
            error.FileSystemFailure => try respondJson(request, .internal_server_error, "{\"ok\":false,\"error\":\"file_open_failed\"}"),
            error.OutOfMemory, error.Canceled => return err,
        }
        return null;
    };
    errdefer file.close(io);
    const stat = file.stat(io) catch {
        try respondJson(request, .internal_server_error, "{\"ok\":false,\"error\":\"file_stat_failed\"}");
        file.close(io);
        return null;
    };
    return .{ .file = file, .stat = stat };
}

/// Serves an already authorized request: path confinement, type rules, then
/// bytes. With a pass, only the version it was issued for and only a slice.
fn serveWorkspaceFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: config_mod,
    daemon: *daemon_mod.Daemon,
    env_map: *const std.process.Environ.Map,
    split: SplitTarget,
    request: *std.http.Server.Request,
    slice_step: ?SliceStep,
) !void {
    if (request.head.method != .GET and request.head.method != .HEAD) return respondMethodNotAllowed(request);

    const raw_path = queryValue(split.query, "path") orelse {
        try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"missing_path\"}");
        return;
    };
    const decoded = try decodeQueryComponent(allocator, raw_path);
    defer allocator.free(decoded);
    const opened = try openWorkspaceFile(allocator, io, daemon, decoded, request) orelse return;
    const file = opened.file;
    const stat = opened.stat;
    defer file.close(io);
    // The descriptor supplies both the bytes and the name used for type checks.
    // Never reopen this path: the workspace may change after authorization.
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = file.realPath(io, &path_buffer) catch
        return respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"path_outside_workspace\"}");
    const served_path = path_buffer[0..path_len];
    var tag_buffer: [128]u8 = undefined;
    // 412, unlike 401 (expired) and 403 (not allowed): start over with a new pass.
    if (slice_step) |use| if (!use.pass.covers(file_response.entityTag(&tag_buffer, stat)))
        return respondJson(request, .precondition_failed, "{\"ok\":false,\"error\":\"file_changed\"}");
    // Attachments are never rendered, so SVG/HTML may download; only inline
    // responses refuse documents that would execute in the gateway's origin.
    const download = queryValue(split.query, "download") != null;
    if (!download and executableDocumentPath(served_path)) {
        try respondJson(request, .unsupported_media_type, "{\"ok\":false,\"error\":\"unsupported_document_type\"}");
        return;
    }

    const preview = std.mem.eql(u8, split.path, "/api/preview");
    if (preview) {
        if (stat.size > MAX_SERVED_FILE_BYTES) return respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"file_too_large\"}");
        if (!office_preview.convertible(served_path)) {
            try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"unsupported_document_type\"}");
            return;
        }
        const pdf = office_preview.previewPdf(allocator, io, config.pref_path, env_map, served_path, file, MAX_SERVED_FILE_BYTES) catch |err| switch (err) {
            error.SourceNotFound => {
                try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"file_not_found\"}");
                return;
            },
            error.ConverterUnavailable => {
                try respondJson(request, .not_implemented, "{\"ok\":false,\"error\":\"preview_needs_libreoffice_on_the_verde_host\"}");
                return;
            },
            error.ConversionFailed => {
                try respondJson(request, .internal_server_error, "{\"ok\":false,\"error\":\"preview_conversion_failed\"}");
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer pdf.close(io);
        const bytes = served_files.readAlloc(allocator, io, pdf, MAX_SERVED_FILE_BYTES) catch {
            try respondJson(request, .internal_server_error, "{\"ok\":false,\"error\":\"preview_conversion_failed\"}");
            return;
        };
        defer allocator.free(bytes);
        try respondFramedFile(request, "application/pdf", bytes);
        return;
    }

    const disposition = if (download) try attachmentDisposition(allocator, decoded) else try allocator.dupe(u8, "inline");
    defer allocator.free(disposition);
    const headers = [_]std.http.Header{
        .{ .name = "content-security-policy", .value = if (download) CSP else FILE_FRAME_CSP },
        .{ .name = "x-content-type-options", .value = "nosniff" },
        .{ .name = "referrer-policy", .value = "no-referrer" },
        .{ .name = "cross-origin-resource-policy", .value = "same-origin" },
        .{ .name = "content-type", .value = servedFileMime(served_path) },
        .{ .name = "content-disposition", .value = disposition },
        .{ .name = "cache-control", .value = "no-store" },
    };
    const download_headers = headers ++ [_]std.http.Header{.{ .name = "x-frame-options", .value = "DENY" }};
    const all_headers: []const std.http.Header = if (download) &download_headers else &headers;
    if (slice_step) |use| {
        const slice = file_response.Slice.parse(queryValue(split.query, "from"), queryValue(split.query, "to")) catch null;
        if (slice == null or slice.?.to > stat.size) return respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"invalid_slice\"}");
        const turn: ?slice_queue.Turn = switch (use.step) {
            .answer => null,
            .check => |checked| {
                checked.* = slice;
                return;
            },
            .send => |turn| turn,
        };
        if (turn) |t| if (t.replaced()) return respondSliceReplaced(request);
        return file_response.respondSlice(io, request, file, stat, slice.?, all_headers, turn);
    }
    try file_response.respond(io, request, file, stat, all_headers, .{ .one_version = download });
}

const ATTACHED_VIDEO_PATH = "/api/attachment/video";

/// A video attached to a chat message, named by chat and attachment id. The
/// daemon decides whether that chat carries it; no path is accepted.
fn handleAttachedVideo(
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    auth_context: AuthContext,
    split: SplitTarget,
    request: *std.http.Server.Request,
) !void {
    const devices: PairedDevices = .{ .allocator = allocator, .daemon = daemon, .auth = auth };
    if (!try authorizeFileContext(devices, auth_context, .chat_read, request)) return;
    if (request.head.method != .GET and request.head.method != .HEAD) return respondMethodNotAllowed(request);
    const workspace_id = try decodeQueryComponent(allocator, queryValue(split.query, "workspace_id") orelse "");
    defer allocator.free(workspace_id);
    const thread_id = try decodeQueryComponent(allocator, queryValue(split.query, "thread_id") orelse "");
    defer allocator.free(thread_id);
    const id = queryValue(split.query, "id") orelse "";
    if (workspace_id.len == 0 or thread_id.len == 0 or !headless.attachment_protocol.isValidAttachmentId(id))
        return respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"invalid_attachment\"}");
    const result = callMethodTargetedAfterBootstrap(allocator, daemon, headless.attachment_protocol.METHOD_CHAT_ATTACHMENT_VIDEO, .{
        .workspace_id = workspace_id,
        .local_thread_id = thread_id,
        .attachment_id = id,
    }) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return respondDaemonUnavailable(request),
    };
    defer allocator.free(result.json);
    try respondAttachedVideo(allocator, io, id, result.json, queryValue(split.query, "download") != null, request);
}

fn respondAttachedVideo(allocator: std.mem.Allocator, io: std.Io, id: []const u8, reply: []const u8, download: bool, request: *std.http.Server.Request) !void {
    const missing = "{\"ok\":false,\"error\":\"attachment_not_found\"}";
    var parsed = headless.parseResponse(allocator, reply) catch return respondDaemonUnavailable(request);
    defer parsed.deinit();
    // Refusals and daemons without the method look the same: nothing to play.
    const fields = switch (parsed.response.result orelse .null) {
        .object => |object| object,
        else => return respondJson(request, .not_found, missing),
    };
    const path = jsonString(fields.get("path") orelse .null) orelse return respondJson(request, .not_found, missing);
    const name = jsonString(fields.get("name") orelse .null) orelse "video";
    // The store names files by id; anything else is not an attachment.
    const dir = std.fs.path.dirname(path) orelse "";
    if (!std.fs.path.isAbsolute(path) or !std.mem.eql(u8, std.fs.path.basename(path), id) or
        !std.mem.eql(u8, std.fs.path.basename(dir), headless.attachment_protocol.ATTACHMENT_STORE_DIR_NAME))
        return respondJson(request, .not_found, missing);
    const file = std.Io.Dir.openFileAbsolute(io, path, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return respondJson(request, .not_found, missing),
    };
    defer file.close(io);
    const stat = file.stat(io) catch return respondJson(request, .not_found, missing);
    if (stat.kind != .file) return respondJson(request, .not_found, missing);
    // The type comes from the bytes being served, never from a stored label.
    var head: [headless.attachment_protocol.VIDEO_SNIFF_BYTES]u8 = undefined;
    const count = file.readPositionalAll(io, &head, 0) catch return respondJson(request, .not_found, missing);
    const mime = headless.attachment_protocol.sniffVideoMime(head[0..count]) orelse return respondJson(request, .not_found, missing);
    const disposition = if (download) try attachmentDisposition(allocator, name) else try allocator.dupe(u8, "inline");
    defer allocator.free(disposition);
    try file_response.respond(io, request, file, stat, &.{
        .{ .name = "content-security-policy", .value = CSP },
        .{ .name = "x-content-type-options", .value = "nosniff" },
        .{ .name = "x-frame-options", .value = "DENY" },
        .{ .name = "referrer-policy", .value = "no-referrer" },
        .{ .name = "cross-origin-resource-policy", .value = "same-origin" },
        .{ .name = "content-type", .value = mime },
        .{ .name = "content-disposition", .value = disposition },
        .{ .name = "cache-control", .value = "no-store" },
    }, .{ .one_version = download });
}

const WorkspaceRootLister = struct {
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,

    pub fn list(self: *WorkspaceRootLister, cursor: ?[]const u8) ![]u8 {
        const result = try callMethodTargetedAfterBootstrap(
            self.allocator,
            self.daemon,
            headless.store_protocol.METHOD_WORKSPACE_LIST,
            headless.store_protocol.WorkspaceListRequest{
                .limit = served_files.LIST_PAGE_LIMIT,
                .cursor = cursor,
                .include_archived = true,
            },
        );
        return result.json;
    }
};

/// Resolves a cited document against the daemon's registered workspace and
/// repository roots. Answers the request itself and returns null when the
/// document may not be served.
fn confineServedFilePath(
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    requested: []const u8,
    request: *std.http.Server.Request,
) !?[]u8 {
    var lister: WorkspaceRootLister = .{ .allocator = allocator, .daemon = daemon };
    const paths = daemon.workspace_roots.snapshot(allocator, io, auth_mod.nowMillis(io), &lister) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => {
            try respondDaemonUnavailable(request);
            return null;
        },
    };
    const roots: served_files.Roots = .{ .paths = paths };
    defer roots.deinit(allocator);
    return roots.confine(allocator, io, requested) catch |err| switch (err) {
        error.PathOutsideWorkspace => {
            try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"path_outside_workspace\"}");
            return null;
        },
        error.FileNotFound => {
            try respondJson(request, .not_found, "{\"ok\":false,\"error\":\"file_not_found\"}");
            return null;
        },
        error.OutOfMemory, error.Canceled => return err,
        error.FileSystemFailure => {
            try respondJson(request, .internal_server_error, "{\"ok\":false,\"error\":\"file_open_failed\"}");
            return null;
        },
    };
}

fn handleRpc(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    auth_context: AuthContext,
    request: *std.http.Server.Request,
) !void {
    if (request.head.content_length) |length| {
        if (length > MAX_RPC_FRAME_BYTES) {
            request.head.keep_alive = false;
            try respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"rpc_frame_too_large\"}");
            return;
        }
    }
    const body_reader = try request.readerExpectContinue(&.{});
    const body = body_reader.allocRemaining(allocator, .limited(MAX_RPC_FRAME_BYTES)) catch {
        request.head.keep_alive = false;
        try respondJson(request, .payload_too_large, "{\"ok\":false,\"error\":\"rpc_frame_too_large\"}");
        return;
    };
    defer allocator.free(body);
    const trimmed = std.mem.trim(u8, body, &std.ascii.whitespace);

    var parsed = headless.parseRequest(allocator, trimmed) catch {
        try respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"invalid_rpc\"}");
        return;
    };
    defer parsed.deinit();
    if (headless.protocol.tooDeep(trimmed)) {
        const refused = try headless.encodeErrorResponse(allocator, parsed.request.id, headless.protocol.ERR_INVALID_REQUEST, headless.protocol.JSON_TOO_DEEP);
        defer allocator.free(refused);
        return respondJson(request, .bad_request, refused);
    }
    if (blockedRpcMethod(parsed.request.method)) {
        const unsupported = try headless.encodeErrorResponse(
            allocator,
            parsed.request.id,
            "unsupported",
            "method is disabled in remote gateways",
        );
        defer allocator.free(unsupported);
        try respondJson(request, .not_implemented, unsupported);
        return;
    }
    var verified_policy: VerifiedPolicy = .{};
    if (auth_context == .pair) {
        // Feed controls only exist on the WebSocket that owns the feed.
        const policy: PairedRpcPolicy = if (websocketOnlyRpcMethod(parsed.request.method))
            .forbidden
        else
            pairedRpcPolicy(parsed.request.method, auth_context.pair.scope_mask);
        switch (policy) {
            .forbidden => {
                const forbidden = try headless.encodeErrorResponse(
                    allocator,
                    parsed.request.id,
                    "forbidden",
                    headless.access_protocol.pairedDenialMessage(parsed.request.method) orelse "method is not available to paired sessions",
                );
                defer allocator.free(forbidden);
                try respondJson(request, .forbidden, forbidden);
                return;
            },
            .insufficient_scope => {
                try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"insufficient_scope\"}");
                return;
            },
            .authorize => |required_mask| {
                const verified = try authorizeApiContextPolicy(allocator, daemon, auth, auth_context, required_mask, request) orelse return;
                verified_policy = verified;
            },
        }
    }
    if (rpcRequestMissingRequiredTarget(parsed.request)) {
        const rejected = try headless.encodeErrorResponse(
            allocator,
            parsed.request.id,
            headless.protocol.ERR_RUNTIME_IDENTITY_MISSING,
            "remote RPC requires a runtime target",
        );
        defer allocator.free(rejected);
        try respondJson(request, .ok, rejected);
        return;
    }

    if (auth_context.isBrowserSignIn() and browserBlockedRpcMethod(parsed.request.method)) {
        const forbidden = try headless.encodeErrorResponse(
            allocator,
            parsed.request.id,
            "forbidden",
            "method is not available from a browser session",
        );
        defer allocator.free(forbidden);
        try respondJson(request, .forbidden, forbidden);
        return;
    }

    const result = (if (auth_context == .pair)
        callPairedRpc(allocator, daemon, auth, auth_context.pair, trimmed, verified_policy)
    else
        daemon.callRaw(trimmed)) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        try respondDaemonUnavailable(request);
        return;
    };
    defer allocator.free(result.json);
    try clearRevokedDevice(allocator, daemon, auth, parsed.request.method, result.json);
    const forwarded = try forwardedCapabilities(allocator, parsed.request.method, result.json);
    defer allocator.free(forwarded);
    try respondJson(request, .ok, forwarded);
}

fn respondDaemonStatus(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    request: *std.http.Server.Request,
) !void {
    const result = daemon.callMethod("core.status", daemon_mod.Daemon.EmptyObject{}) catch {
        try respondDaemonUnavailable(request);
        return;
    };
    defer allocator.free(result.json);
    const forwarded = try forwardedCapabilities(allocator, "core.status", result.json);
    defer allocator.free(forwarded);
    try respondJson(
        request,
        if (rpcSucceeded(allocator, result.json)) .ok else .service_unavailable,
        forwarded,
    );
}

pub fn respondDaemonUnavailable(request: *std.http.Server.Request) !void {
    try respondJson(
        request,
        .service_unavailable,
        "{\"ok\":false,\"error\":\"daemon_unavailable\"}",
    );
}

fn rpcSucceeded(allocator: std.mem.Allocator, json: []const u8) bool {
    var parsed = headless.parseResponse(allocator, json) catch return false;
    defer parsed.deinit();
    return parsed.response.isOk();
}

fn rpcErrorIs(allocator: std.mem.Allocator, json: []const u8, code: []const u8) bool {
    var parsed = headless.parseResponse(allocator, json) catch return false;
    defer parsed.deinit();
    return std.mem.eql(u8, rpcErrorCode(parsed.response.err) orelse "", code);
}

pub fn callMethodTargetedAfterBootstrap(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    method: []const u8,
    params: anytype,
) !daemon_mod.CallResult {
    const target = try runtimeTargetAfterBootstrap(allocator, daemon);
    return daemon.callMethodTargeted(method, params, target.borrowed());
}

pub fn callPairingExchangeTargetedAfterBootstrap(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    request: headless.access_protocol.PairingGrantExchangeRequest,
) !daemon_mod.CallResult {
    const target = try runtimeTargetAfterBootstrap(allocator, daemon);
    return daemon.callPairingExchangeTargeted(request, target.borrowed());
}

pub fn callDeviceAuthenticateTargetedAfterBootstrap(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    request: headless.access_protocol.DeviceAuthenticateRequest,
) !daemon_mod.CallResult {
    const target = try runtimeTargetAfterBootstrap(allocator, daemon);
    return daemon.callDeviceAuthenticateTargeted(request, target.borrowed());
}

fn callConnectBootstrapTargetedAfterBootstrap(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    request: headless.connect_protocol.BootstrapConsumeRequest,
) !daemon_mod.CallResult {
    const target = try runtimeTargetAfterBootstrap(allocator, daemon);
    return daemon.callConnectBootstrapTargeted(request, target.borrowed());
}

fn runtimeTargetAfterBootstrap(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
) !SessionRuntimeTarget {
    return (try runtimeAfterBootstrap(allocator, daemon)).target;
}

const DaemonRuntime = struct { target: SessionRuntimeTarget, limits_devices: bool };

fn runtimeAfterBootstrap(allocator: std.mem.Allocator, daemon: *daemon_mod.Daemon) !DaemonRuntime {
    const status = try daemon.callMethod("core.status", daemon_mod.Daemon.EmptyObject{});
    defer allocator.free(status.json);
    var parsed = try headless.parseResponse(allocator, status.json);
    defer parsed.deinit();
    if (!parsed.response.isOk()) return error.DaemonUnavailable;
    const result = parsed.response.result orelse return error.InvalidRuntimeStatus;
    return .{
        .target = try SessionRuntimeTarget.fromStatusResult(result),
        .limits_devices = statusAdvertisesCapability(result, headless.protocol.ACCESS_DEVICE_LIMIT_CAPABILITY),
    };
}

fn rpcRequestMissingRequiredTarget(request: headless.protocol.Request) bool {
    return request.target == null and !std.mem.eql(u8, request.method, "core.status");
}

const SessionRuntimeTarget = struct {
    runtime_id: [32]u8,
    instance_id: [32]u8,

    fn fromStatusEnvelope(allocator: std.mem.Allocator, status_json: []const u8) !SessionRuntimeTarget {
        var parsed = try headless.parseResponse(allocator, status_json);
        defer parsed.deinit();
        const result = parsed.response.result orelse return error.InvalidRuntimeStatus;
        return fromStatusResult(result);
    }

    fn fromStatusResult(result: std.json.Value) !SessionRuntimeTarget {
        if (result != .object) return error.InvalidRuntimeStatus;
        const runtime_id = jsonString(result.object.get("runtime_id") orelse .null) orelse
            return error.InvalidRuntimeStatus;
        const instance_id = jsonString(result.object.get("instance_id") orelse .null) orelse
            return error.InvalidRuntimeStatus;
        const candidate: headless.protocol.RequestTarget = .{
            .runtime_id = runtime_id,
            .instance_id = instance_id,
        };
        try headless.protocol.validateRequestTarget(candidate);
        if (!statusAdvertisesCapability(result, "rpc.target.v1")) return error.TargetRpcUnavailable;

        var target: SessionRuntimeTarget = undefined;
        @memcpy(target.runtime_id[0..], runtime_id);
        @memcpy(target.instance_id[0..], instance_id);
        return target;
    }

    fn borrowed(self: *const SessionRuntimeTarget) headless.protocol.RequestTarget {
        return .{
            .runtime_id = &self.runtime_id,
            .instance_id = &self.instance_id,
        };
    }
};

fn statusAdvertisesCapability(result: std.json.Value, expected: []const u8) bool {
    const capabilities = result.object.get("runtime_capabilities") orelse return false;
    if (capabilities != .array) return false;
    for (capabilities.array.items) |capability| {
        const name = jsonString(capability) orelse continue;
        if (std.mem.eql(u8, name, expected)) return true;
    }
    return false;
}

fn jsonString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

// Only network clients can opt into the gateway's delta feed. Preserve the
// daemon envelope (including future fields) while adding this transport promise.
fn forwardedCapabilities(allocator: std.mem.Allocator, method: []const u8, json: []const u8) ![]u8 {
    if (!std.mem.eql(u8, method, "core.status") and !std.mem.eql(u8, method, "core.capabilities"))
        return allocator.dupe(u8, json);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return allocator.dupe(u8, json);
    const result = parsed.value.object.getPtr("result") orelse return allocator.dupe(u8, json);
    if (result.* != .object) return allocator.dupe(u8, json);
    const capabilities = result.object.getPtr("runtime_capabilities") orelse return allocator.dupe(u8, json);
    if (capabilities.* != .array) return allocator.dupe(u8, json);
    if (!statusAdvertisesCapability(result.*, headless.protocol.CORE_CHANGES_DELTA_CAPABILITY))
        try capabilities.array.append(.{ .string = headless.protocol.CORE_CHANGES_DELTA_CAPABILITY });
    return std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
}

const ChangeFeed = struct {
    delta: bool = false,
    cursor: ?u64 = null,
    generation: u64 = 0,
    snapshot_cursor: ?u64 = null,
    nonce: ?[]u8 = null,

    fn deinit(self: *ChangeFeed, allocator: std.mem.Allocator) void {
        if (self.nonce) |nonce| allocator.free(nonce);
    }

    fn setMode(self: *ChangeFeed, allocator: std.mem.Allocator, params: std.json.Value) !void {
        if (params != .object) return error.InvalidMode;
        if (params.object.get("cursor")) |cursor| {
            switch (cursor) {
                .null => {},
                .integer => |value| if (value < 0) {
                    return error.InvalidMode;
                },
                .number_string => |value| for (value) |byte| {
                    if (!std.ascii.isDigit(byte)) return error.InvalidMode;
                },
                else => return error.InvalidMode,
            }
        }
        const Mode = struct { mode: []const u8, cursor: ?u64 = null };
        var parsed = std.json.parseFromValue(Mode, allocator, params, .{}) catch return error.InvalidMode;
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.value.mode, "delta")) return error.InvalidMode;
        self.delta = true;
        self.cursor = parsed.value.cursor orelse self.snapshot_cursor;
        self.generation +%= 1;
    }

    fn observeNonce(self: *ChangeFeed, allocator: std.mem.Allocator, result: std.json.Value) !bool {
        if (result != .object) return false;
        const envelope = result.object.get("envelope") orelse return false;
        if (envelope != .object) return false;
        const nonce = jsonString(envelope.object.get("instance_nonce") orelse .null) orelse return false;
        const changed = if (self.nonce) |previous| !std.mem.eql(u8, previous, nonce) else false;
        const copy = try allocator.dupe(u8, nonce);
        if (self.nonce) |previous| allocator.free(previous);
        self.nonce = copy;
        return changed;
    }

    fn needsSnapshot(self: *ChangeFeed, allocator: std.mem.Allocator, json: []const u8) !bool {
        if (!self.delta) return !isHeartbeat(json);
        var parsed = try headless.parseResponse(allocator, json);
        defer parsed.deinit();
        const result = parsed.response.result orelse return error.InvalidChanges;
        if (result != .object) return error.InvalidChanges;
        const changed = try self.observeNonce(allocator, result);
        const expired = result.object.get("expired") orelse .null;
        return changed or (expired == .bool and expired.bool);
    }
};

const WsSession = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    authentication: WsAuthentication,
    socket: *std.http.Server.WebSocket,
    runtime_target: ?SessionRuntimeTarget = null,
    write_mutex: std.Io.Mutex = .init,
    // Never hold this while long-polling. Generation checks discard polls
    // started before an opt-in/resume, and serialize its ack with pushes.
    feed_mutex: std.Io.Mutex = .init,
    feed: ChangeFeed = .{},
    closed: std.atomic.Value(bool) = .init(false),

    fn send(self: *WsSession, payload: []const u8) !void {
        if (payload.len > MAX_RPC_FRAME_BYTES) return error.ResponseTooLarge;
        try self.write_mutex.lock(self.io);
        defer self.write_mutex.unlock(self.io);
        try self.socket.writeMessage(payload, .text);
    }

    fn authenticationValid(self: *WsSession) bool {
        return switch (self.authentication) {
            .owner_bearer => true,
            .owner_session => |session_id| self.auth.verifySession(
                self.io,
                session_id[0..],
                auth_mod.nowMillis(self.io),
            ) catch false,
            .pair => |claims| authorizePairClaims(
                self.allocator,
                self.daemon,
                self.auth,
                claims,
                claims.scope_mask,
            ),
        };
    }

    /// What the daemon says about the device for this method, or null when the
    /// session may not call it.
    fn rpcPolicy(self: *WsSession, method: []const u8) ?VerifiedPolicy {
        return switch (self.authentication) {
            .owner_bearer, .owner_session => .{},
            .pair => |claims| switch (pairedRpcPolicy(method, claims.scope_mask)) {
                .forbidden, .insufficient_scope => null,
                .authorize => |required_mask| authorizePairClaimsPolicy(
                    self.allocator,
                    self.daemon,
                    self.auth,
                    claims,
                    required_mask,
                ) catch null,
            },
        };
    }

    fn closeExpired(self: *WsSession) void {
        if (self.closed.swap(true, .acq_rel)) return;
        self.write_mutex.lock(self.io) catch return;
        defer self.write_mutex.unlock(self.io);
        self.socket.writeMessage("", .connection_close) catch {};
    }
};

fn daemonUnavailableResponseAlloc(allocator: std.mem.Allocator, request_id: u64) ![]u8 {
    return headless.encodeErrorResponse(allocator, request_id, "unavailable", "daemon unavailable");
}

fn serveWebSocket(
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    authentication: WsAuthentication,
    socket: *std.http.Server.WebSocket,
) !void {
    var session: WsSession = .{
        .allocator = allocator,
        .io = io,
        .daemon = daemon,
        .auth = auth,
        .authentication = authentication,
        .socket = socket,
    };
    defer session.authentication.clear();
    defer session.feed.deinit(allocator);

    try sendHello(&session);
    var poll_task = try io.concurrent(pollChanges, .{&session});
    defer poll_task.cancel(io);

    while (!session.closed.load(.acquire)) {
        const message = socket.readSmallMessage() catch |err| switch (err) {
            error.ConnectionClose, error.EndOfStream => break,
            else => return err,
        };
        switch (message.opcode) {
            .ping => {
                try session.write_mutex.lock(io);
                defer session.write_mutex.unlock(io);
                socket.writeMessage(message.data, .pong) catch {};
            },
            .text, .binary => {
                if (!session.authenticationValid()) {
                    session.closeExpired();
                    break;
                }
                if (message.data.len > MAX_RPC_FRAME_BYTES) return error.MessageOversize;
                const trimmed = std.mem.trim(u8, message.data, &std.ascii.whitespace);
                if (trimmed.len == 0) continue;
                var parsed = headless.parseRequest(allocator, trimmed) catch {
                    const encoded = try headless.encodeErrorResponse(allocator, 0, "invalid_request", "invalid RPC request");
                    defer allocator.free(encoded);
                    session.send(encoded) catch {};
                    continue;
                };
                defer parsed.deinit();
                if (headless.protocol.tooDeep(trimmed)) {
                    const encoded = try headless.encodeErrorResponse(allocator, parsed.request.id, headless.protocol.ERR_INVALID_REQUEST, headless.protocol.JSON_TOO_DEEP);
                    defer allocator.free(encoded);
                    session.send(encoded) catch {};
                    continue;
                }
                if (blockedRpcMethod(parsed.request.method)) {
                    const encoded = try headless.encodeErrorResponse(
                        allocator,
                        parsed.request.id,
                        "unsupported",
                        "method is disabled in remote gateways",
                    );
                    defer allocator.free(encoded);
                    session.send(encoded) catch {};
                    continue;
                }
                const verified = session.rpcPolicy(parsed.request.method) orelse {
                    const encoded = try headless.encodeErrorResponse(
                        allocator,
                        parsed.request.id,
                        "forbidden",
                        headless.access_protocol.pairedDenialMessage(parsed.request.method) orelse "method is not authorized for this paired session",
                    );
                    defer allocator.free(encoded);
                    session.send(encoded) catch {};
                    continue;
                };
                if (rpcRequestMissingRequiredTarget(parsed.request)) {
                    const encoded = try headless.encodeErrorResponse(
                        allocator,
                        parsed.request.id,
                        headless.protocol.ERR_RUNTIME_IDENTITY_MISSING,
                        "remote RPC requires a runtime target",
                    );
                    defer allocator.free(encoded);
                    session.send(encoded) catch {};
                    continue;
                }

                if (std.mem.eql(u8, parsed.request.method, "core.changes.mode")) {
                    try session.feed_mutex.lock(io);
                    defer session.feed_mutex.unlock(io);
                    const target = session.runtime_target.?.borrowed();
                    const requested = parsed.request.target.?;
                    const valid_target = std.mem.eql(u8, target.runtime_id, requested.runtime_id) and
                        std.mem.eql(u8, target.instance_id, requested.instance_id);
                    const encoded = if (!valid_target)
                        try headless.encodeErrorResponse(allocator, parsed.request.id, headless.protocol.ERR_RUNTIME_IDENTITY_MISMATCH, "mode target differs from WebSocket runtime")
                    else blk: {
                        session.feed.setMode(allocator, parsed.request.params) catch {
                            break :blk try headless.encodeErrorResponse(allocator, parsed.request.id, "invalid_params", "expected {mode: delta, cursor?: unsigned integer}");
                        };
                        break :blk try headless.encodeOkResponse(allocator, parsed.request.id, .{ .mode = "delta", .cursor = session.feed.cursor });
                    };
                    defer allocator.free(encoded);
                    try session.send(encoded);
                    continue;
                }

                if (session.authentication.isBrowserSignIn() and browserBlockedRpcMethod(parsed.request.method)) {
                    const encoded = try headless.encodeErrorResponse(
                        allocator,
                        parsed.request.id,
                        "forbidden",
                        "method is not available from a browser session",
                    );
                    defer allocator.free(encoded);
                    session.send(encoded) catch {};
                    continue;
                }

                const result = (if (session.authentication == .pair)
                    callPairedRpc(allocator, daemon, auth, session.authentication.pair, trimmed, verified)
                else
                    session.daemon.callRaw(trimmed)) catch |err| {
                    if (err == error.Canceled) return error.Canceled;
                    const encoded = try daemonUnavailableResponseAlloc(allocator, parsed.request.id);
                    defer allocator.free(encoded);
                    session.send(encoded) catch {};
                    continue;
                };
                defer allocator.free(result.json);
                try clearRevokedDevice(allocator, daemon, auth, parsed.request.method, result.json);
                const forwarded = try forwardedCapabilities(allocator, parsed.request.method, result.json);
                defer allocator.free(forwarded);
                session.send(forwarded) catch {};
                if (std.mem.eql(u8, parsed.request.method, headless.access_protocol.METHOD_DEVICE_SELF_REVOKE) and rpcSucceeded(allocator, result.json)) {
                    session.closeExpired();
                    break;
                }
            },
            else => {},
        }
    }
    session.closed.store(true, .release);
}

fn sendHello(session: *WsSession) !void {
    if (!session.authenticationValid()) {
        session.closeExpired();
        return error.AuthenticationExpired;
    }
    const status = try session.daemon.callMethod("core.status", daemon_mod.Daemon.EmptyObject{});
    defer session.allocator.free(status.json);
    if (!rpcSucceeded(session.allocator, status.json)) return error.DaemonUnavailable;
    session.runtime_target = try SessionRuntimeTarget.fromStatusEnvelope(session.allocator, status.json);

    const status_forwarded = try forwardedCapabilities(session.allocator, "core.status", status.json);
    defer session.allocator.free(status_forwarded);
    const hello = try std.fmt.allocPrint(
        session.allocator,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"core.hello\",\"params\":{{\"source\":\"daemon\",\"status_envelope\":{s}}}}}",
        .{status_forwarded},
    );
    defer session.allocator.free(hello);
    if (!session.authenticationValid()) {
        session.closeExpired();
        return error.AuthenticationExpired;
    }
    try session.send(hello);
    pushSnapshot(session) catch {};
}

fn sendNotification(session: *WsSession, method: []const u8, payload: []const u8) !void {
    const note = try std.fmt.allocPrint(
        session.allocator,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}",
        .{ method, payload },
    );
    defer session.allocator.free(note);
    try session.send(note);
}

fn pollChanges(session: *WsSession) void {
    while (!session.closed.load(.acquire)) {
        if (!session.authenticationValid()) {
            session.closeExpired();
            return;
        }
        const started_ms = monotonicMillis(session.io);
        const target = if (session.runtime_target) |*value| value.borrowed() else return;
        session.feed_mutex.lock(session.io) catch return;
        const cursor = session.feed.cursor;
        const generation = session.feed.generation;
        session.feed_mutex.unlock(session.io);
        const result = session.daemon.callMethodTargeted("core.changes", changesParams(cursor), target) catch {
            sleepMs(session.io, 1_000) catch return;
            continue;
        };
        defer session.allocator.free(result.json);
        {
            session.feed_mutex.lock(session.io) catch return;
            defer session.feed_mutex.unlock(session.io);
            if (generation != session.feed.generation) continue;
            if (rpcErrorIs(session.allocator, result.json, headless.protocol.ERR_REVISION_EXPIRED)) {
                // A resume cursor below the journal floor is stale client state, not a
                // dead session. Closing made clients reconnect with the same cursor
                // forever; forwarding lets them re-seed and re-negotiate from head.
                sendNotification(session, "core.changes", result.json) catch {
                    session.closed.store(true, .release);
                    return;
                };
                session.feed.cursor = null;
                continue;
            }
            if (!rpcSucceeded(session.allocator, result.json)) {
                session.closeExpired();
                return;
            }
            if (!session.authenticationValid()) {
                session.closeExpired();
                return;
            }

            const note = std.fmt.allocPrint(
                session.allocator,
                "{{\"jsonrpc\":\"2.0\",\"method\":\"core.changes\",\"params\":{s}}}",
                .{result.json},
            ) catch continue;
            defer session.allocator.free(note);
            session.send(note) catch {
                session.closed.store(true, .release);
                return;
            };

            session.feed.cursor = extractNextCursor(result.json) orelse session.feed.cursor;
            const resync = session.feed.needsSnapshot(session.allocator, result.json) catch {
                session.closeExpired();
                return;
            };
            if (resync) pushSnapshot(session) catch {
                // Continuing after a failed delta resync would silently lose state.
                if (session.feed.delta) {
                    session.closeExpired();
                    return;
                }
            };
        }
        const elapsed_ms = monotonicMillis(session.io) -| started_ms;
        if (elapsed_ms < MIN_CHANGES_RETRY_MS) {
            sleepMs(session.io, MIN_CHANGES_RETRY_MS - elapsed_ms) catch return;
        }
    }
}

const SnapshotParams = struct {
    scopes: [5][]const u8 = .{ "workspaces", "registry", "sessions", "turns", "config" },
};

fn pushSnapshot(session: *WsSession) !void {
    if (!session.authenticationValid()) {
        session.closeExpired();
        return error.AuthenticationExpired;
    }
    const target = if (session.runtime_target) |*value| value.borrowed() else return error.TargetRpcUnavailable;
    const snapshot = session.daemon.callMethodTargeted("core.snapshot", SnapshotParams{}, target) catch
        return error.DaemonUnavailable;
    defer session.allocator.free(snapshot.json);
    if (!rpcSucceeded(session.allocator, snapshot.json)) return error.DaemonUnavailable;
    if (!session.authenticationValid()) {
        session.closeExpired();
        return error.AuthenticationExpired;
    }
    try sendNotification(session, "core.snapshot", snapshot.json);
    var parsed = try headless.parseResponse(session.allocator, snapshot.json);
    defer parsed.deinit();
    if (parsed.response.result) |result| {
        _ = try session.feed.observeNonce(session.allocator, result);
        if (result == .object) {
            if (result.object.get("change_cursor")) |value| {
                const cursor: ?u64 = switch (value) {
                    .integer => |number| if (number >= 0) @intCast(number) else null,
                    .number_string => |number| std.fmt.parseInt(u64, number, 10) catch null,
                    else => null,
                };
                if (cursor) |number| {
                    session.feed.snapshot_cursor = number;
                    if (session.feed.delta) session.feed.cursor = number;
                }
            }
        }
    }
}

fn isHeartbeat(json: []const u8) bool {
    return std.mem.indexOf(u8, json, "\"heartbeat\":true") != null and
        std.mem.indexOf(u8, json, "\"entries\":[]") != null;
}

const ChangesParams = struct {
    cursor: ?u64 = null,
    wait_ms: u32 = 4_000,
};

fn changesParams(cursor: ?u64) ChangesParams {
    return .{ .cursor = cursor };
}

fn extractNextCursor(json: []const u8) ?u64 {
    const key = "\"next_cursor\":";
    const start = std.mem.indexOf(u8, json, key) orelse return null;
    const rest = json[start + key.len ..];
    var index: usize = 0;
    while (index < rest.len and (rest[index] == ' ' or rest[index] == '\t')) : (index += 1) {}
    var end = index;
    while (end < rest.len and std.ascii.isDigit(rest[end])) : (end += 1) {}
    if (end == index) return null;
    return std.fmt.parseInt(u64, rest[index..end], 10) catch null;
}

fn monotonicMillis(io: std.Io) u64 {
    return @intCast(@max(std.Io.Clock.awake.now(io).toMilliseconds(), 0));
}

fn sleepMs(io: std.Io, ms: u64) !void {
    io.sleep(std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
    };
}

const AuthContext = union(enum) {
    owner_bearer,
    owner_session: []const u8,
    pair: auth_mod.PairClaims,

    /// The browser sends the credential by itself, so the request's origin counts.
    fn usesCookie(self: AuthContext) bool {
        return switch (self) {
            .owner_bearer => false,
            .owner_session => true,
            .pair => |claims| claims.browser,
        };
    }

    fn isBrowserSignIn(self: AuthContext) bool {
        return self != .pair or self.pair.browser;
    }
};

fn authenticateSession(auth: *auth_mod.Service, io: std.Io, request: *const std.http.Server.Request) !?AuthContext {
    const session_id = requestCookie(request, auth_mod.SESSION_COOKIE_NAME) orelse return null;
    return switch (try auth.sessions.identify(io, session_id, auth_mod.nowMillis(io)) orelse return null) {
        .owner => .{ .owner_session = session_id },
        .browser => |claims| .{ .pair = claims },
    };
}

fn authenticate(
    auth: *auth_mod.Service,
    io: std.Io,
    request: *const std.http.Server.Request,
) !?AuthContext {
    const authorization = uniqueHeaderValue(request, "authorization");
    switch (authorization) {
        .invalid => {
            eraseHeaderValues(request, "authorization");
            return null;
        },
        .value => |value| {
            const bearer = parseBearer(value) orelse {
                std.crypto.secureZero(u8, @constCast(value));
                return null;
            };
            const valid = auth.verifyBearer(bearer);
            std.crypto.secureZero(u8, @constCast(bearer));
            return if (valid) .owner_bearer else null;
        },
        .none => {},
    }

    return authenticateSession(auth, io, request);
}

fn authenticateApi(
    auth: *auth_mod.Service,
    io: std.Io,
    request: *const std.http.Server.Request,
) !?AuthContext {
    const authorization = uniqueHeaderValue(request, "authorization");
    switch (authorization) {
        .invalid => {
            eraseHeaderValues(request, "authorization");
            return null;
        },
        .value => |value| {
            const bearer = parseBearer(value) orelse {
                std.crypto.secureZero(u8, @constCast(value));
                return null;
            };
            defer std.crypto.secureZero(u8, @constCast(bearer));
            if (auth.verifyBearer(bearer)) return .owner_bearer;
            if (try auth.pair_credentials.validateAccessToken(
                io,
                bearer,
                auth_mod.nowMillis(io),
            )) |claims| return .{ .pair = claims };
            return null;
        },
        .none => {},
    }

    return authenticateSession(auth, io, request);
}

const WsAuthentication = union(enum) {
    owner_bearer,
    owner_session: [auth_mod.SESSION_ID_BYTES]u8,
    pair: auth_mod.PairClaims,

    fn usesCookie(self: WsAuthentication) bool {
        return self == .owner_session or (self == .pair and self.pair.browser);
    }

    fn isBrowserSignIn(self: WsAuthentication) bool {
        return self != .pair or self.pair.browser;
    }

    fn clear(self: *WsAuthentication) void {
        switch (self.*) {
            .owner_bearer => {},
            .owner_session => |*session_id| std.crypto.secureZero(u8, session_id[0..]),
            .pair => |*claims| claims.clear(),
        }
        self.* = undefined;
    }
};

fn webSocketAuthenticationFromOwner(owner: AuthContext) !WsAuthentication {
    return switch (owner) {
        .owner_bearer => .owner_bearer,
        .owner_session => |session_id| copied: {
            if (session_id.len != auth_mod.SESSION_ID_BYTES) return error.InvalidSession;
            var copy: [auth_mod.SESSION_ID_BYTES]u8 = undefined;
            @memcpy(copy[0..], session_id);
            std.crypto.secureZero(u8, @constCast(session_id));
            break :copied .{ .owner_session = copy };
        },
        .pair => unreachable,
    };
}

/// Gateway-side decision for one paired-session RPC, shared verbatim by the
/// HTTP `/api/rpc` and WebSocket forwarding paths. Kept pure so tests can
/// exercise the exact rejection the gateway emits without a live daemon.
const PairedRpcPolicy = union(enum) {
    /// Unknown or owner-only method: never forwarded for a paired session.
    forbidden,
    /// Known method, but the session's granted scopes do not cover it.
    insufficient_scope,
    /// Forward after the daemon re-authorizes the device for this mask.
    authorize: u16,
};

/// Allowlisted methods the gateway answers on the feed WebSocket itself. Paired
/// `/api/rpc` refuses them rather than forwarding to the daemon.
fn websocketOnlyRpcMethod(method: []const u8) bool {
    return std.mem.eql(u8, method, "core.changes.mode");
}

fn pairedRpcPolicy(method: []const u8, scope_mask: u16) PairedRpcPolicy {
    if (blockedRpcMethod(method)) return .forbidden;
    const required_mask = headless.access_protocol.requiredScopeMaskForRpc(method) orelse return .forbidden;
    if (!headless.access_protocol.scopeMaskContains(scope_mask, required_mask)) return .insufficient_scope;
    return .{ .authorize = required_mask };
}

fn callPairedRpc(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    claims: auth_mod.PairClaims,
    raw: []const u8,
    verified: VerifiedPolicy,
) !daemon_mod.CallResult {
    return .{ .json = try auth.paired_clients.forwardWithPolicy(allocator, daemon.io, claims, raw, daemon, verified) };
}

/// Clear access tokens and tickets immediately after a successful revoke.
/// Other sockets observe durable revocation before/after their bounded poll.
fn clearRevokedDevice(allocator: std.mem.Allocator, daemon: anytype, auth: *auth_mod.Service, method: []const u8, raw: []const u8) !void {
    const access = headless.access_protocol;
    if (!std.mem.eql(u8, method, access.METHOD_DEVICE_SELF_REVOKE) and
        !std.mem.eql(u8, method, access.METHOD_DEVICE_REVOKE) and
        !std.mem.eql(u8, method, headless.signin_protocol.METHOD_REVOKE)) return;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object or parsed.value.object.contains("error")) return;
    const result = parsed.value.object.get("result") orelse return;
    if (result != .object) return;
    const revoked = result.object.get("revoked") orelse return;
    if (revoked != .bool) return;
    const device = result.object.get("device_id") orelse return;
    if (device != .string) return;
    access.validateDeviceId(device.string) catch return;
    try auth.clearDevice(daemon.io, device.string);
    auth.paired_clients.closeDevice(allocator, daemon.io, daemon, device.string) catch |err| {
        if (err == error.Canceled) return error.Canceled;
    };
}

fn authorizeApiContext(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    context: AuthContext,
    required_mask: u16,
    request: *std.http.Server.Request,
) !bool {
    return (try authorizeApiContextPolicy(allocator, daemon, auth, context, required_mask, request)) != null;
}

/// Null when the request was refused, and answered. A daemon that gives no
/// verdict answers 503, so a phone tries again instead of reading a refusal.
fn authorizeApiContextPolicy(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    context: AuthContext,
    required_mask: u16,
    request: *std.http.Server.Request,
) !?VerifiedPolicy {
    switch (context) {
        .owner_bearer, .owner_session => return .{},
        .pair => |claims| {
            if (!headless.access_protocol.scopeMaskContains(claims.scope_mask, required_mask)) {
                try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"insufficient_scope\"}");
                return null;
            }
            const policy = (authorizePairClaimsPolicy(allocator, daemon, auth, claims, required_mask) catch {
                try respondDaemonUnavailable(request);
                return null;
            }) orelse {
                try respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"insufficient_scope\"}");
                return null;
            };
            return policy;
        },
    }
}

fn authorizePairClaims(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    claims: auth_mod.PairClaims,
    required_mask: u16,
) bool {
    return (authorizePairClaimsPolicy(allocator, daemon, auth, claims, required_mask) catch return false) != null;
}

fn authorizePairClaimsPolicy(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    claims: auth_mod.PairClaims,
    required_mask: u16,
) error{DaemonUnavailable}!?VerifiedPolicy {
    if (claims.deadline_ms <= auth_mod.nowMillis(daemon.io)) return null;
    return switch (checkPairedDevice(allocator, daemon, auth, &claims.device_id, required_mask)) {
        .authorized => |policy| policy,
        .rejected => null,
        .unavailable => error.DaemonUnavailable,
    };
}

/// Ask the daemon whether this device is still paired with these scopes, and
/// drop everything it holds here when it is not.
fn checkPairedDevice(
    allocator: std.mem.Allocator,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    device_id: *const [32]u8,
    required_mask: u16,
) DeviceAuthorizationStatus {
    const scope_names = headless.access_protocol.scopeNamesAlloc(allocator, required_mask) catch return .unavailable;
    defer allocator.free(scope_names);
    const runtime = runtimeAfterBootstrap(allocator, daemon) catch return .unavailable;
    const params: headless.access_protocol.DeviceAuthorizeRequest = .{
        .access_protocol_version = headless.access_protocol.ACCESS_PROTOCOL_VERSION,
        .device_id = device_id,
        .required_scopes = scope_names,
    };
    const result = daemon.callMethodTargeted(
        headless.access_protocol.METHOD_DAEMON_DEVICE_AUTHORIZE,
        params,
        runtime.target.borrowed(),
    ) catch return .unavailable;
    defer {
        std.crypto.secureZero(u8, result.json);
        allocator.free(result.json);
    }
    var status = deviceAuthorizationStatus(allocator, result.json, device_id, required_mask);
    if (status == .authorized) status.authorized.daemon_limits = runtime.limits_devices;
    if (status == .rejected) {
        auth.clearDevice(daemon.io, device_id) catch {};
        auth.paired_clients.closeDevice(allocator, daemon.io, daemon, device_id) catch |err| {
            if (err == error.Canceled) daemon.io.recancel();
        };
    }
    return status;
}

const VerifiedPolicy = @import("paired_clients.zig").Manager.VerifiedPolicy;

const DeviceAuthorizationStatus = union(enum) {
    authorized: VerifiedPolicy,
    rejected,
    unavailable,
};

fn deviceAuthorizationStatus(
    allocator: std.mem.Allocator,
    json: []const u8,
    expected_device_id: []const u8,
    expected_mask: u16,
) DeviceAuthorizationStatus {
    var parsed = headless.parseResponse(allocator, json) catch return .unavailable;
    defer parsed.deinit();
    const result = parsed.response.result orelse return if (std.mem.eql(
        u8,
        rpcErrorCode(parsed.response.err) orelse "",
        "authentication_rejected",
    )) .rejected else .unavailable;
    var typed = std.json.parseFromValue(
        headless.access_protocol.DeviceAuthorizationResult,
        allocator,
        result,
        .{},
    ) catch return .unavailable;
    defer typed.deinit();
    if (typed.value.access_protocol_version != headless.access_protocol.ACCESS_PROTOCOL_VERSION or
        !std.mem.eql(u8, typed.value.device_id, expected_device_id)) return .unavailable;
    const actual_mask = headless.access_protocol.scopeMask(typed.value.scopes) catch return .unavailable;
    return if (actual_mask == expected_mask) .{ .authorized = .{ .max_access_mode = typed.value.max_access_mode } } else .unavailable;
}

const RequestEnvelope = enum {
    loopback,
    trusted_proxy,
};

fn classifyRequestEnvelope(config: config_mod, request: *const std.http.Server.Request) ?RequestEnvelope {
    const split = splitTarget(request.head.target);
    if (eraseQueryCredentials(split.query)) return null;
    if (eraseLegacyTokenHeaders(request)) return null;
    if (!headerIsNone(uniqueHeaderValue(request, "forwarded"))) return null;
    const host = switch (uniqueHeaderValue(request, "host")) {
        .value => |value| value,
        else => return null,
    };
    return classifyEnvelopeValues(
        config.trustedProxyAuthority(),
        host,
        uniqueHeaderValue(request, "x-forwarded-proto"),
        uniqueHeaderValue(request, "x-forwarded-host"),
        uniqueHeaderValue(request, "x-forwarded-for"),
    );
}

fn classifyEnvelopeValues(
    trusted_proxy_authority: ?[]const u8,
    host: []const u8,
    forwarded_proto: HeaderValue,
    forwarded_host: HeaderValue,
    forwarded_for: HeaderValue,
) ?RequestEnvelope {
    if (headerIsNone(forwarded_proto) and
        headerIsNone(forwarded_host) and
        headerIsNone(forwarded_for))
    {
        return if (validLoopbackAuthority(host)) .loopback else null;
    }

    const authority = trusted_proxy_authority orelse return null;
    return if (trustedProxyEnvelopeAllowed(
        authority,
        host,
        forwarded_proto,
        forwarded_host,
        forwarded_for,
    )) .trusted_proxy else null;
}

fn requestClientKey(
    envelope: RequestEnvelope,
    request: *const std.http.Server.Request,
    peer_key: []const u8,
) []const u8 {
    return clientKeyForEnvelope(envelope, uniqueHeaderValue(request, "x-forwarded-for"), peer_key);
}

fn clientKeyForEnvelope(
    envelope: RequestEnvelope,
    forwarded_for: HeaderValue,
    peer_key: []const u8,
) []const u8 {
    return switch (envelope) {
        .loopback => peer_key,
        .trusted_proxy => switch (forwarded_for) {
            .value => |value| value,
            else => unreachable,
        },
    };
}

fn secureCookieForEnvelope(envelope: RequestEnvelope) bool {
    return envelope == .trusted_proxy;
}

fn requestOriginAllowed(
    config: config_mod,
    envelope: RequestEnvelope,
    request: *const std.http.Server.Request,
    required: bool,
) bool {
    const host = switch (uniqueHeaderValue(request, "host")) {
        .value => |value| value,
        else => return false,
    };
    return originAllowedForEnvelope(
        config,
        envelope,
        host,
        uniqueHeaderValue(request, "origin"),
        required,
    );
}

fn originAllowedForEnvelope(
    config: config_mod,
    envelope: RequestEnvelope,
    host: []const u8,
    origin_header: HeaderValue,
    required: bool,
) bool {
    return switch (origin_header) {
        .invalid => false,
        .none => !required,
        .value => |origin| switch (envelope) {
            .loopback => sameLoopbackOrigin(host, origin),
            .trusted_proxy => std.ascii.eqlIgnoreCase(origin, config.trusted_proxy_origin),
        },
    };
}

fn trustedProxyEnvelopeAllowed(
    authority: []const u8,
    host: []const u8,
    forwarded_proto: HeaderValue,
    forwarded_host: HeaderValue,
    forwarded_for: HeaderValue,
) bool {
    if (!validLoopbackAuthority(host) and !std.ascii.eqlIgnoreCase(host, authority)) return false;
    const proto = switch (forwarded_proto) {
        .value => |value| value,
        else => return false,
    };
    const public_host = switch (forwarded_host) {
        .value => |value| value,
        else => return false,
    };
    const client = switch (forwarded_for) {
        .value => |value| value,
        else => return false,
    };
    return std.mem.eql(u8, proto, "https") and
        std.ascii.eqlIgnoreCase(public_host, authority) and
        validForwardedClient(client);
}

fn validForwardedClient(value: []const u8) bool {
    if (value.len == 0 or !std.mem.eql(u8, value, std.mem.trim(u8, value, " \t")) or
        std.mem.indexOfScalar(u8, value, ',') != null)
    {
        return false;
    }
    _ = std.Io.net.IpAddress.parse(value, 0) catch return false;
    return true;
}

const HeaderValue = union(enum) {
    none,
    invalid,
    value: []const u8,
};

fn headerIsNone(value: HeaderValue) bool {
    return switch (value) {
        .none => true,
        else => false,
    };
}

pub fn uniqueHeaderValue(request: *const std.http.Server.Request, name: []const u8) HeaderValue {
    var found: ?[]const u8 = null;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, name)) continue;
        if (found != null) return .invalid;
        found = header.value;
    }
    return if (found) |value| .{ .value = value } else .none;
}

fn hasHeader(request: *const std.http.Server.Request, name: []const u8) bool {
    return uniqueHeaderValue(request, name) != .none;
}

fn eraseHeaderValues(request: *const std.http.Server.Request, name: []const u8) void {
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, name)) continue;
        std.crypto.secureZero(u8, @constCast(header.value));
    }
}

fn eraseLegacyTokenHeaders(request: *const std.http.Server.Request) bool {
    var found = false;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "x-verde-token")) continue;
        std.crypto.secureZero(u8, @constCast(header.value));
        found = true;
    }
    return found;
}

fn parseBearer(value: []const u8) ?[]const u8 {
    const prefix = "Bearer ";
    if (value.len <= prefix.len or !std.ascii.startsWithIgnoreCase(value, prefix)) return null;
    const token = value[prefix.len..];
    if (std.mem.indexOfAny(u8, token, " \t\r\n") != null) return null;
    return token;
}

pub fn requestCookie(request: *const std.http.Server.Request, name: []const u8) ?[]const u8 {
    var result: ?[]const u8 = null;
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "cookie")) continue;
        const candidate = cookieValue(header.value, name) orelse continue;
        if (result != null) return null;
        result = candidate;
    }
    return result;
}

fn cookieValue(header: []const u8, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var cookies = std.mem.splitScalar(u8, header, ';');
    while (cookies.next()) |raw_cookie| {
        const cookie = std.mem.trim(u8, raw_cookie, " \t");
        const equals = std.mem.indexOfScalar(u8, cookie, '=') orelse continue;
        if (!std.mem.eql(u8, cookie[0..equals], name)) continue;
        if (found != null) return null;
        const value = cookie[equals + 1 ..];
        if (value.len == 0 or std.mem.indexOfAny(u8, value, " \t\r\n,;") != null) return null;
        found = value;
    }
    return found;
}

fn validLoopbackAuthority(authority: []const u8) bool {
    if (authority.len == 0 or !std.mem.eql(u8, authority, std.mem.trim(u8, authority, " \t"))) return false;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return false;
        if (!std.ascii.eqlIgnoreCase(authority[1..close], "::1")) return false;
        return validOptionalPort(authority[close + 1 ..]);
    }

    const colon = std.mem.indexOfScalar(u8, authority, ':');
    const host = if (colon) |index| authority[0..index] else authority;
    const rest = if (colon) |index| authority[index..] else "";
    if (!std.ascii.eqlIgnoreCase(host, "localhost") and !std.mem.eql(u8, host, "127.0.0.1")) return false;
    return validOptionalPort(rest);
}

fn validOptionalPort(rest: []const u8) bool {
    if (rest.len == 0) return true;
    if (rest.len == 1 or rest[0] != ':') return false;
    const port = std.fmt.parseInt(u16, rest[1..], 10) catch return false;
    return port != 0;
}

fn sameLoopbackOrigin(host: []const u8, origin: []const u8) bool {
    const prefix = "http://";
    if (!std.ascii.startsWithIgnoreCase(origin, prefix)) return false;
    const authority = origin[prefix.len..];
    if (!validLoopbackAuthority(authority)) return false;
    return std.ascii.eqlIgnoreCase(authority, host);
}

fn webSocketTargetAllowed(method: std.http.Method, target: []const u8) bool {
    return method == .GET and std.mem.eql(u8, target, "/ws");
}

fn isApiPath(path: []const u8) bool {
    return std.mem.eql(u8, path, "/api") or std.mem.startsWith(u8, path, "/api/");
}

/// Refuses RPCs that are not available through a browser sign-in, whether it was
/// approved or used the host token. A browser never lets another one in.
fn browserBlockedRpcMethod(method: []const u8) bool {
    return std.mem.eql(u8, method, "chat.turn.allow_rest") or headless.signin_protocol.isPersonMethod(method);
}

fn blockedRpcMethod(method: []const u8) bool {
    return std.mem.eql(u8, method, "web.directory.list") or
        // Answers with a host path; clients use GET /api/attachment/video.
        std.mem.eql(u8, method, headless.attachment_protocol.METHOD_CHAT_ATTACHMENT_VIDEO) or
        headless.connect_protocol.isMethod(method) or
        headless.signin_protocol.isGatewayMethod(method) or
        // Only the person at the host answers these, never through a gateway.
        headless.connection_approval_protocol.isMethod(method) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_PAIRING_GRANT_CREATE) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_PAIRING_GRANT_LIST) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_PAIRING_GRANT_REVOKE) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_DEVICE_LIST) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_DEVICE_REVOKE) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_PAIRING_EXCHANGE) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_DEVICE_AUTHENTICATE) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_DEVICE_AUTHORIZE) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_PAIRING_REQUEST_SUBMIT) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_PAIRING_REQUEST_POLL) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_PAIRING_REQUEST_LIST) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_PAIRING_REQUEST_DECIDE) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_DAEMON_GATEWAY_HERE) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_APP_HELLO) or
        std.mem.eql(u8, method, headless.access_protocol.METHOD_APP_SENDER);
}

const SplitTarget = struct { path: []const u8, query: []const u8 };

fn splitTarget(target: []const u8) SplitTarget {
    if (std.mem.indexOfScalar(u8, target, '?')) |index| {
        return .{ .path = target[0..index], .query = target[index + 1 ..] };
    }
    return .{ .path = target, .query = "" };
}

fn queryValue(query: []const u8, key: []const u8) ?[]const u8 {
    var iter = std.mem.splitScalar(u8, query, '&');
    while (iter.next()) |pair| {
        if (std.mem.indexOfScalar(u8, pair, '=')) |equals| {
            if (std.mem.eql(u8, pair[0..equals], key)) return pair[equals + 1 ..];
        } else if (std.mem.eql(u8, pair, key)) {
            return "";
        }
    }
    return null;
}

/// Decodes one query-string component: '+' means space (URLSearchParams
/// convention; a literal '+' arrives as %2B) and %XX escapes are resolved.
fn decodeQueryComponent(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const buffer = try allocator.dupe(u8, raw);
    for (buffer) |*byte| {
        if (byte.* == '+') byte.* = ' ';
    }
    const decoded = std.Uri.percentDecodeInPlace(buffer);
    if (decoded.len == buffer.len) return buffer;
    const shrunk = try allocator.dupe(u8, decoded);
    allocator.free(buffer);
    return shrunk;
}

/// Cheap lexical gate before the realpath confinement in `served_files`:
/// served file paths must be absolute and free of traversal segments.
fn validServedFilePath(path: []const u8) bool {
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) return false;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return false;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

fn executableDocumentPath(path: []const u8) bool {
    const extensions = [_][]const u8{ ".html", ".htm", ".svg", ".js", ".mjs", ".cjs", ".wasm" };
    for (extensions) |extension| {
        if (std.ascii.endsWithIgnoreCase(path, extension)) return true;
    }
    return false;
}

/// content-disposition value advertising the file's basename; header-unsafe
/// bytes are replaced so the value never breaks out of the quoted string.
fn attachmentDisposition(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const basename = std.fs.path.basename(path);
    const name = if (basename.len == 0) "download" else basename;
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    try writer.writer.writeAll("attachment; filename=\"");
    for (name) |byte| {
        const safe = byte >= 0x20 and byte != '"' and byte != '\\' and byte != 0x7f;
        try writer.writer.writeByte(if (safe) byte else '_');
    }
    try writer.writer.writeByte('"');
    return try writer.toOwnedSlice();
}

pub fn requestContentType(request: *const std.http.Server.Request) ?[]const u8 {
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "content-type")) continue;
        const value = if (std.mem.indexOfScalar(u8, header.value, ';')) |separator|
            header.value[0..separator]
        else
            header.value;
        return std.mem.trim(u8, value, &std.ascii.whitespace);
    }
    return null;
}

pub fn contentTypeIsJson(value: ?[]const u8) bool {
    return if (value) |mime| std.ascii.eqlIgnoreCase(mime, "application/json") else false;
}

fn supportedImageMime(value: ?[]const u8) ?[]const u8 {
    const mime = value orelse return null;
    if (std.ascii.eqlIgnoreCase(mime, "image/png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(mime, "image/jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(mime, "image/webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(mime, "image/gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(mime, "image/bmp")) return "image/bmp";
    return null;
}

fn imageExtension(mime: []const u8) []const u8 {
    if (std.mem.eql(u8, mime, "image/png")) return "png";
    if (std.mem.eql(u8, mime, "image/jpeg")) return "jpg";
    if (std.mem.eql(u8, mime, "image/webp")) return "webp";
    if (std.mem.eql(u8, mime, "image/gif")) return "gif";
    if (std.mem.eql(u8, mime, "image/bmp")) return "bmp";
    unreachable;
}

fn imageBytesMatchMime(mime: []const u8, bytes: []const u8) bool {
    if (std.mem.eql(u8, mime, "image/png"))
        return bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n");
    if (std.mem.eql(u8, mime, "image/jpeg"))
        return bytes.len >= 3 and bytes[0] == 0xff and bytes[1] == 0xd8 and bytes[2] == 0xff;
    if (std.mem.eql(u8, mime, "image/webp"))
        return bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP");
    if (std.mem.eql(u8, mime, "image/gif"))
        return bytes.len >= 6 and (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"));
    if (std.mem.eql(u8, mime, "image/bmp"))
        return bytes.len >= 2 and bytes[0] == 'B' and bytes[1] == 'M';
    return false;
}

fn validAttachmentId(value: []const u8) bool {
    if (value.len == 0 or value.len > 96) return false;
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '.') return false;
    }
    return std.mem.startsWith(u8, value, "web-") and attachmentMime(value) != null;
}

fn attachmentMime(value: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, value, ".png")) return "image/png";
    if (std.mem.endsWith(u8, value, ".jpg") or std.mem.endsWith(u8, value, ".jpeg")) return "image/jpeg";
    if (std.mem.endsWith(u8, value, ".webp")) return "image/webp";
    if (std.mem.endsWith(u8, value, ".gif")) return "image/gif";
    if (std.mem.endsWith(u8, value, ".bmp")) return "image/bmp";
    return null;
}

/// Keeps an uploaded file's basename readable for the agent while making it
/// safe as one path component: no separators, no leading dots, bounded length.
fn sanitizeChatFileName(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const base = if (std.mem.lastIndexOfAny(u8, raw, "/\\")) |slash| raw[slash + 1 ..] else raw;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (base) |byte| {
        if (out.items.len >= 120) break;
        const safe = std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '-' or byte == '_';
        if (byte == '.' and out.items.len == 0) continue;
        try out.append(allocator, if (safe) byte else '_');
    }
    if (out.items.len == 0) try out.appendSlice(allocator, "file");
    return out.toOwnedSlice(allocator);
}

fn storeChatFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    pref_path: []const u8,
    file_name: []const u8,
    bytes: []const u8,
) !StoredChatImage {
    const root = try std.fs.path.join(allocator, &.{ pref_path, WEB_CHAT_FILE_DIR });
    defer allocator.free(root);
    std.Io.Dir.createDirAbsolute(io, root, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const timestamp = std.Io.Clock.real.now(io);
    const timestamp_ns: u128 = @intCast(@max(timestamp.nanoseconds, 0));
    const content_hash = std.hash.Wyhash.hash(0, bytes);
    var attempt: usize = 0;
    while (attempt < 256) : (attempt += 1) {
        const upload_id = try std.fmt.allocPrint(allocator, "web-{x}-{x}-{d}", .{ timestamp_ns, content_hash, attempt });
        errdefer allocator.free(upload_id);
        const directory = try std.fs.path.join(allocator, &.{ root, upload_id });
        defer allocator.free(directory);
        std.Io.Dir.createDirAbsolute(io, directory, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(upload_id);
                continue;
            },
            else => return err,
        };
        const path = try std.fs.path.join(allocator, &.{ directory, file_name });
        errdefer allocator.free(path);
        const created = try std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true });
        defer created.close(io);
        var write_buffer: [8 * 1024]u8 = undefined;
        var writer = created.writer(io, &write_buffer);
        try writer.interface.writeAll(bytes);
        try writer.interface.flush();
        return .{ .path = path, .attachment_id = upload_id };
    }
    return error.PathAlreadyExists;
}

const StoredChatImage = struct {
    path: []u8,
    attachment_id: []u8,

    fn deinit(self: StoredChatImage, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.attachment_id);
    }
};

fn storeChatImage(
    allocator: std.mem.Allocator,
    io: std.Io,
    pref_path: []const u8,
    mime: []const u8,
    bytes: []const u8,
) !StoredChatImage {
    const directory = try std.fs.path.join(allocator, &.{ pref_path, WEB_CHAT_IMAGE_DIR });
    defer allocator.free(directory);
    std.Io.Dir.createDirAbsolute(io, directory, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    const timestamp = std.Io.Clock.real.now(io);
    const timestamp_ns: u128 = @intCast(@max(timestamp.nanoseconds, 0));
    const content_hash = std.hash.Wyhash.hash(0, bytes);
    var attempt: usize = 0;
    while (attempt < 256) : (attempt += 1) {
        const attachment_id = if (attempt == 0)
            try std.fmt.allocPrint(allocator, "web-{x}-{x}.{s}", .{ timestamp_ns, content_hash, imageExtension(mime) })
        else
            try std.fmt.allocPrint(allocator, "web-{x}-{x}-{d}.{s}", .{ timestamp_ns, content_hash, attempt, imageExtension(mime) });
        errdefer allocator.free(attachment_id);
        const path = try std.fs.path.join(allocator, &.{ directory, attachment_id });
        errdefer allocator.free(path);

        const file = std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true });
        if (file) |created| {
            defer created.close(io);
            var write_buffer: [8 * 1024]u8 = undefined;
            var writer = created.writer(io, &write_buffer);
            try writer.interface.writeAll(bytes);
            try writer.interface.flush();
            return .{ .path = path, .attachment_id = attachment_id };
        } else |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(path);
                allocator.free(attachment_id);
                continue;
            },
            else => return err,
        }
    }
    return error.PathAlreadyExists;
}

fn respondMethodNotAllowed(request: *std.http.Server.Request) !void {
    try respondJson(request, .method_not_allowed, "{\"ok\":false,\"error\":\"method_not_allowed\"}");
}

fn respondUnauthorized(request: *std.http.Server.Request) !void {
    const headers = BASE_SECURITY_HEADERS ++ [_]std.http.Header{
        .{ .name = "content-type", .value = "application/json; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "www-authenticate", .value = "Bearer" },
    };
    file_response.settleBody(request);
    try request.respond("{\"ok\":false,\"error\":\"unauthorized\"}", .{
        .status = .unauthorized,
        .extra_headers = &headers,
    });
}

fn respondLoginRedirect(request: *std.http.Server.Request) !void {
    const headers = BASE_SECURITY_HEADERS ++ [_]std.http.Header{
        .{ .name = "location", .value = "/login" },
        .{ .name = "cache-control", .value = "no-store" },
    };
    file_response.settleBody(request);
    try request.respond("", .{
        .status = .found,
        .extra_headers = &headers,
    });
}

fn respondAuthAsset(
    request: *std.http.Server.Request,
    content_type: []const u8,
    body: []const u8,
) !void {
    const headers = BASE_SECURITY_HEADERS ++ [_]std.http.Header{
        .{ .name = "content-type", .value = content_type },
        .{ .name = "cache-control", .value = "no-store" },
    };
    file_response.settleBody(request);
    try request.respond(body, .{
        .status = .ok,
        .extra_headers = &headers,
    });
}

pub fn respondJson(request: *std.http.Server.Request, status: std.http.Status, body: []const u8) !void {
    const headers = BASE_SECURITY_HEADERS ++ [_]std.http.Header{
        .{ .name = "content-type", .value = "application/json; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-store" },
    };
    file_response.settleBody(request);
    try request.respond(body, .{
        .status = status,
        .extra_headers = &headers,
    });
}

fn respondData(
    request: *std.http.Server.Request,
    status: std.http.Status,
    content_type: []const u8,
    body: []const u8,
) !void {
    const headers = BASE_SECURITY_HEADERS ++ [_]std.http.Header{
        .{ .name = "content-type", .value = content_type },
        .{ .name = "cache-control", .value = "no-store" },
    };
    file_response.settleBody(request);
    try request.respond(body, .{
        .status = status,
        .extra_headers = &headers,
    });
}

fn respondFramedFile(
    request: *std.http.Server.Request,
    content_type: []const u8,
    body: []const u8,
) !void {
    // Same-origin FileViewer iframes need to embed this response. The SPA
    // itself still sends x-frame-options DENY / frame-ancestors 'none'.
    const headers = [_]std.http.Header{
        .{ .name = "content-security-policy", .value = FILE_FRAME_CSP },
        .{ .name = "x-content-type-options", .value = "nosniff" },
        .{ .name = "referrer-policy", .value = "no-referrer" },
        .{ .name = "cross-origin-resource-policy", .value = "same-origin" },
        .{ .name = "content-type", .value = content_type },
        .{ .name = "cache-control", .value = "no-store" },
    };
    file_response.settleBody(request);
    try request.respond(body, .{
        .status = .ok,
        .extra_headers = &headers,
    });
}

fn respondStatic(
    request: *std.http.Server.Request,
    content_type: []const u8,
    body: []const u8,
) !void {
    const headers = BASE_SECURITY_HEADERS ++ [_]std.http.Header{
        .{ .name = "content-type", .value = content_type },
        .{ .name = "cache-control", .value = "no-store" },
    };
    file_response.settleBody(request);
    try request.respond(body, .{
        .status = .ok,
        .extra_headers = &headers,
    });
}

fn serveStatic(
    allocator: std.mem.Allocator,
    io: std.Io,
    static_dir: []const u8,
    request_path: []const u8,
    request: *std.http.Server.Request,
) !bool {
    if (static_dir.len == 0) return false;
    const rel = staticRelPath(request_path) orelse return false;
    const full = try std.fs.path.join(allocator, &.{ static_dir, rel });
    defer allocator.free(full);

    if (readFileLimited(allocator, io, full)) |bytes| {
        defer allocator.free(bytes);
        try respondStatic(request, mimeType(full), bytes);
        return true;
    } else |_| {}

    if (!looksLikeAsset(request_path)) {
        const index_path = try std.fs.path.join(allocator, &.{ static_dir, "index.html" });
        defer allocator.free(index_path);
        if (readFileLimited(allocator, io, index_path)) |bytes| {
            defer allocator.free(bytes);
            try respondStatic(request, "text/html; charset=utf-8", bytes);
            return true;
        } else |_| {}
    }
    return false;
}

fn staticRelPath(request_path: []const u8) ?[]const u8 {
    if (request_path.len == 0 or request_path[0] != '/') return null;
    if (std.mem.indexOf(u8, request_path, "..") != null) return null;
    if (std.mem.eql(u8, request_path, "/")) return "index.html";
    return request_path[1..];
}

fn looksLikeAsset(path: []const u8) bool {
    return std.mem.indexOfScalar(u8, path, '.') != null;
}

fn readFileLimited(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024));
}

const DeviceAuthorization = struct {
    device_id: []const u8,
    credential: []const u8,
};

fn parseDeviceAuthorization(value: []const u8) ?DeviceAuthorization {
    const prefix = headless.access_protocol.DEVICE_AUTHORIZATION_SCHEME ++ " ";
    if (!std.mem.startsWith(u8, value, prefix)) return null;
    const payload = value[prefix.len..];
    if (std.mem.indexOfAny(u8, payload, " \t\r\n") != null) return null;
    const separator = std.mem.indexOfScalar(u8, payload, '.') orelse return null;
    if (std.mem.findScalarPos(u8, payload, separator + 1, '.') != null) return null;
    const device_id = payload[0..separator];
    const credential = payload[separator + 1 ..];
    headless.access_protocol.validateDeviceId(device_id) catch return null;
    headless.access_protocol.validateSecret(credential) catch return null;
    return .{ .device_id = device_id, .credential = credential };
}

fn parsePairWebSocketProtocols(request: *const std.http.Server.Request) ?[]const u8 {
    const value = switch (uniqueHeaderValue(request, "sec-websocket-protocol")) {
        .value => |header| header,
        .invalid => {
            eraseHeaderValues(request, "sec-websocket-protocol");
            return null;
        },
        .none => return null,
    };
    const ticket = parsePairWebSocketProtocolValue(value);
    if (ticket == null) eraseWebSocketProtocolSecrets(value);
    return ticket;
}

fn parsePairWebSocketProtocolValue(value: []const u8) ?[]const u8 {
    var saw_protocol = false;
    var ticket: ?[]const u8 = null;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |raw| {
        count += 1;
        const part = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, part, headless.access_protocol.WEBSOCKET_PROTOCOL_NAME)) {
            if (saw_protocol) return null;
            saw_protocol = true;
            continue;
        }
        if (std.mem.startsWith(u8, part, headless.access_protocol.WEBSOCKET_TICKET_PROTOCOL_PREFIX)) {
            if (ticket != null) return null;
            const candidate = part[headless.access_protocol.WEBSOCKET_TICKET_PROTOCOL_PREFIX.len..];
            if (candidate.len != auth_mod.PAIR_TOKEN_BYTES) return null;
            for (candidate) |byte| {
                if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return null;
            }
            ticket = candidate;
            continue;
        }
        return null;
    }
    return if (count == 2 and saw_protocol) ticket else null;
}

fn eraseWebSocketProtocolSecrets(value: []const u8) void {
    var parts = std.mem.splitScalar(u8, value, ',');
    while (parts.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t");
        if (!std.mem.startsWith(u8, part, headless.access_protocol.WEBSOCKET_TICKET_PROTOCOL_PREFIX)) continue;
        std.crypto.secureZero(
            u8,
            @constCast(part[headless.access_protocol.WEBSOCKET_TICKET_PROTOCOL_PREFIX.len..]),
        );
    }
}

fn eraseQueryCredentials(query: []const u8) bool {
    var found = false;
    const names = [_][]const u8{ "token", "access_token", "pairing_token", "device_credential", "ticket" };
    for (names) |name| {
        if (queryValue(query, name)) |value| {
            std.crypto.secureZero(u8, @constCast(value));
            found = true;
        }
    }
    return found;
}

pub fn readBoundedSecretBody(
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    limit: usize,
) ![]u8 {
    if (request.head.content_length) |length| if (length > limit) return error.AccessBodyTooLarge;
    const reader = try request.readerExpectContinue(&.{});
    return reader.allocRemaining(allocator, .limited(limit)) catch |err| switch (err) {
        error.StreamTooLong => error.AccessBodyTooLarge,
        else => err,
    };
}

pub fn rpcErrorCode(value: ?headless.protocol.Error) ?[]const u8 {
    return if (value) |rpc_error| rpc_error.code else null;
}

pub fn eraseJsonStringField(value: std.json.Value, field: []const u8) void {
    if (value != .object) return;
    const candidate = value.object.get(field) orelse return;
    if (candidate == .string) std.crypto.secureZero(u8, @constCast(candidate.string));
}

fn respondConnectBootstrapResult(
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    result: headless.connect_protocol.HttpBootstrapResult,
) !void {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer {
        std.crypto.secureZero(u8, writer.written());
        writer.deinit();
    }
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try json.beginObject();
    try json.objectField("connect_protocol_version");
    try json.write(result.connect_protocol_version);
    try json.objectField("runtime_id");
    try json.write(result.runtime_id);
    try json.objectField("instance_id");
    try json.write(result.instance_id);
    try json.objectField("device_id");
    try json.write(result.device_id);
    try json.objectField("device_credential");
    try json.write(result.device_credential.reveal());
    try json.objectField("scopes");
    try json.write(result.scopes);
    try json.endObject();
    const body = try writer.toOwnedSlice();
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    try respondJson(request, .ok, body);
}

fn respondPairExchangeResult(
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    result: headless.access_protocol.PairingGrantExchangeResult,
) !void {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer {
        std.crypto.secureZero(u8, writer.written());
        writer.deinit();
    }
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try json.beginObject();
    try json.objectField("access_protocol_version");
    try json.write(result.access_protocol_version);
    try json.objectField("runtime_id");
    try json.write(result.runtime_id);
    try json.objectField("instance_id");
    try json.write(result.instance_id);
    try json.objectField("device_id");
    try json.write(result.device_id);
    try json.objectField("device_credential");
    try json.write(result.device_credential.reveal());
    try json.objectField("preset");
    try json.write(result.preset);
    try json.objectField("max_access_mode");
    try json.write(result.max_access_mode);
    try json.objectField("scopes");
    try json.write(result.scopes);
    try json.endObject();
    const body = try writer.toOwnedSlice();
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    try respondJson(request, .ok, body);
}

fn respondAccessTokenResult(
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    issued: *const auth_mod.IssuedPairCredential,
    scopes: []const []const u8,
) !void {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer {
        std.crypto.secureZero(u8, writer.written());
        writer.deinit();
    }
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try json.beginObject();
    try json.objectField("access_protocol_version");
    try json.write(headless.access_protocol.ACCESS_PROTOCOL_VERSION);
    try json.objectField("access_token");
    try json.write(issued.value[0..]);
    try json.objectField("token_type");
    try json.write(headless.access_protocol.ACCESS_TOKEN_TYPE);
    try json.objectField("expires_at_ms");
    try json.write(issued.expires_at_ms);
    try json.objectField("scopes");
    try json.write(scopes);
    try json.endObject();
    const body = try writer.toOwnedSlice();
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    try respondJson(request, .ok, body);
}

fn respondWebSocketTicketResult(
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    issued: *const auth_mod.IssuedPairCredential,
) !void {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer {
        std.crypto.secureZero(u8, writer.written());
        writer.deinit();
    }
    var json: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    try json.beginObject();
    try json.objectField("access_protocol_version");
    try json.write(headless.access_protocol.ACCESS_PROTOCOL_VERSION);
    try json.objectField("ticket");
    try json.write(issued.value[0..]);
    try json.objectField("expires_at_ms");
    try json.write(issued.expires_at_ms);
    try json.endObject();
    const body = try writer.toOwnedSlice();
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    try respondJson(request, .ok, body);
}

fn mimeType(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".html")) return "text/html; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".js") or std.mem.endsWith(u8, path, ".mjs") or std.mem.endsWith(u8, path, ".cjs")) {
        return "text/javascript; charset=utf-8";
    }
    if (std.mem.endsWith(u8, path, ".css")) return "text/css; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".svg")) return "image/svg+xml";
    if (std.mem.endsWith(u8, path, ".png")) return "image/png";
    if (std.mem.endsWith(u8, path, ".jpg") or std.mem.endsWith(u8, path, ".jpeg")) return "image/jpeg";
    if (std.mem.endsWith(u8, path, ".webp")) return "image/webp";
    if (std.mem.endsWith(u8, path, ".gif")) return "image/gif";
    if (std.mem.endsWith(u8, path, ".bmp")) return "image/bmp";
    if (std.mem.endsWith(u8, path, ".woff2")) return "font/woff2";
    if (std.mem.endsWith(u8, path, ".ttf")) return "font/ttf";
    if (std.mem.endsWith(u8, path, ".wasm")) return "application/wasm";
    if (std.mem.endsWith(u8, path, ".json") or std.mem.endsWith(u8, path, ".map")) return "application/json";
    if (std.mem.endsWith(u8, path, ".webmanifest")) return "application/manifest+json";
    return "application/octet-stream";
}

fn servedFileMime(path: []const u8) []const u8 {
    if (std.ascii.endsWithIgnoreCase(path, ".mp3")) return "audio/mpeg";
    if (std.ascii.endsWithIgnoreCase(path, ".m4a")) return "audio/mp4";
    if (std.ascii.endsWithIgnoreCase(path, ".mp4") or std.ascii.endsWithIgnoreCase(path, ".m4v")) return "video/mp4";
    if (std.ascii.endsWithIgnoreCase(path, ".mov")) return "video/quicktime";
    if (std.ascii.endsWithIgnoreCase(path, ".wav")) return "audio/wav";
    if (std.ascii.endsWithIgnoreCase(path, ".ogg") or std.ascii.endsWithIgnoreCase(path, ".opus")) return "audio/ogg";
    if (std.ascii.endsWithIgnoreCase(path, ".flac")) return "audio/flac";
    if (std.ascii.endsWithIgnoreCase(path, ".webm")) return "video/webm";
    if (std.ascii.endsWithIgnoreCase(path, ".pdf")) return "application/pdf";
    if (std.ascii.endsWithIgnoreCase(path, ".pptx")) return "application/vnd.openxmlformats-officedocument.presentationml.presentation";
    if (std.ascii.endsWithIgnoreCase(path, ".docx")) return "application/vnd.openxmlformats-officedocument.wordprocessingml.document";
    if (std.ascii.endsWithIgnoreCase(path, ".xlsx")) return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet";
    if (std.ascii.endsWithIgnoreCase(path, ".md") or std.ascii.endsWithIgnoreCase(path, ".markdown")) return "text/markdown; charset=utf-8";
    if (std.ascii.endsWithIgnoreCase(path, ".txt") or std.ascii.endsWithIgnoreCase(path, ".log")) return "text/plain; charset=utf-8";
    if (std.ascii.endsWithIgnoreCase(path, ".csv")) return "text/csv; charset=utf-8";
    if (std.ascii.endsWithIgnoreCase(path, ".png")) return "image/png";
    if (std.ascii.endsWithIgnoreCase(path, ".jpg") or std.ascii.endsWithIgnoreCase(path, ".jpeg")) return "image/jpeg";
    if (std.ascii.endsWithIgnoreCase(path, ".webp")) return "image/webp";
    if (std.ascii.endsWithIgnoreCase(path, ".gif")) return "image/gif";
    if (std.ascii.endsWithIgnoreCase(path, ".bmp")) return "image/bmp";
    return "application/octet-stream";
}

test "every api route and exact websocket target require authentication" {
    try std.testing.expect(isApiPath("/api"));
    try std.testing.expect(isApiPath("/api/rpc"));
    try std.testing.expect(!isApiPath("/apix"));
    try std.testing.expect(!isApiPath("/healthz"));
    try std.testing.expect(webSocketTargetAllowed(.GET, "/ws"));
    try std.testing.expect(!webSocketTargetAllowed(.POST, "/ws"));
    try std.testing.expect(!webSocketTargetAllowed(.GET, "/ws/"));
    try std.testing.expect(!webSocketTargetAllowed(.GET, "/ws?token=secret"));
}

test "target query parsing and blocked internal RPC methods" {
    const split = splitTarget("/ws?token=abc&x=1");
    try std.testing.expectEqualStrings("/ws", split.path);
    try std.testing.expectEqualStrings("abc", queryValue(split.query, "token").?);
    try std.testing.expect(blockedRpcMethod("web.directory.list"));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_PAIRING_GRANT_CREATE));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_PAIRING_GRANT_LIST));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_PAIRING_GRANT_REVOKE));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_DEVICE_LIST));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_DEVICE_REVOKE));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_PAIRING_EXCHANGE));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_DEVICE_AUTHENTICATE));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_DEVICE_AUTHORIZE));
    try std.testing.expect(blockedRpcMethod(headless.connect_protocol.METHOD_LOGIN));
    try std.testing.expect(blockedRpcMethod(headless.connect_protocol.METHOD_BOOTSTRAP_CONSUME));
    for (headless.connection_approval_protocol.METHODS) |method| {
        try std.testing.expect(blockedRpcMethod(method));
        try std.testing.expectEqual(PairedRpcPolicy.forbidden, pairedRpcPolicy(method, 0xffff));
    }
    try std.testing.expect(blockedRpcMethod(headless.connection_approval_protocol.METHOD_PREFIX ++ "added_later"));
    try std.testing.expect(!blockedRpcMethod("core.status"));
}

test "device authorization and WebSocket ticket headers are exact" {
    const device_id = "0123456789abcdef0123456789abcdef";
    const credential = &@as([headless.access_protocol.SECRET_HEX_BYTES]u8, @splat('a'));
    const value = headless.access_protocol.DEVICE_AUTHORIZATION_SCHEME ++ " " ++ device_id ++ "." ++ credential;
    const parsed = parseDeviceAuthorization(value).?;
    try std.testing.expectEqualStrings(device_id, parsed.device_id);
    try std.testing.expectEqualStrings(credential, parsed.credential);
    try std.testing.expect(parseDeviceAuthorization("verdedevice " ++ device_id ++ "." ++ credential) == null);
    try std.testing.expect(parseDeviceAuthorization(headless.access_protocol.DEVICE_AUTHORIZATION_SCHEME ++ "  " ++ device_id ++ "." ++ credential) == null);

    const ticket = &@as([auth_mod.PAIR_TOKEN_BYTES]u8, @splat('b'));
    const protocols = headless.access_protocol.WEBSOCKET_PROTOCOL_NAME ++ ", " ++
        headless.access_protocol.WEBSOCKET_TICKET_PROTOCOL_PREFIX ++ ticket;
    try std.testing.expectEqualStrings(ticket, parsePairWebSocketProtocolValue(protocols).?);
    try std.testing.expect(parsePairWebSocketProtocolValue(protocols ++ ", extra") == null);
    try std.testing.expect(parsePairWebSocketProtocolValue(
        headless.access_protocol.WEBSOCKET_TICKET_PROTOCOL_PREFIX ++ ticket,
    ) == null);
    try std.testing.expect(parsePairWebSocketProtocolValue(
        headless.access_protocol.WEBSOCKET_PROTOCOL_NAME ++ ", " ++
            headless.access_protocol.WEBSOCKET_TICKET_PROTOCOL_PREFIX ++ (&@as([auth_mod.PAIR_TOKEN_BYTES]u8, @splat('B'))),
    ) == null);
}

test "paired gateway forwards staged attachment uploads with default device scopes" {
    // Regression: a gateway built without the attachment allowlist answered
    // chat.attachment.* with `forbidden` even though the daemon advertised
    // chat.attachments.v1. Drive the exact gateway decision both transports
    // use, not just the headless lookup.
    const default_mask = try headless.access_protocol.scopeMask(&headless.access_protocol.DEFAULT_SCOPE_NAMES);
    const chat_write = headless.access_protocol.scopeBit(.chat_write);
    const upload_methods = [_][]const u8{
        headless.attachment_protocol.METHOD_CHAT_ATTACHMENT_CREATE,
        headless.attachment_protocol.METHOD_CHAT_ATTACHMENT_APPEND,
        headless.attachment_protocol.METHOD_CHAT_ATTACHMENT_COMMIT,
        "chat.turn.start",
    };
    for (upload_methods) |method| {
        try std.testing.expect(!blockedRpcMethod(method));
        switch (pairedRpcPolicy(method, default_mask)) {
            .authorize => |mask| try std.testing.expectEqual(chat_write, mask),
            .forbidden, .insufficient_scope => return error.UploadMethodNotForwarded,
        }
        // A read-only device must be refused for scope, not treated as an
        // unknown method.
        try std.testing.expectEqual(
            PairedRpcPolicy.insufficient_scope,
            pairedRpcPolicy(method, headless.access_protocol.scopeBit(.chat_read)),
        );
    }
    // Owner-only and unknown methods stay closed regardless of scope.
    try std.testing.expectEqual(PairedRpcPolicy.forbidden, pairedRpcPolicy("daemon.stop", default_mask));
    try std.testing.expectEqual(PairedRpcPolicy.forbidden, pairedRpcPolicy("web.directory.list", default_mask));
    try std.testing.expectEqual(
        PairedRpcPolicy.forbidden,
        pairedRpcPolicy(headless.access_protocol.METHOD_DAEMON_DEVICE_REVOKE, default_mask),
    );
}

test "paired gateway forwards structured questions for every pairing preset" {
    // Regression (test 147/162): a gateway built before 7893aa8f had no
    // chat.question.* allowlist entries, so it answered chat.question.list with
    // HTTP 403 `forbidden` (the mobile core's `scope_denied`) while the newer
    // daemon advertised chat.questions.v1 through the unfiltered capability
    // pass-through. Questions are method-scoped: the thread filter must not
    // change the decision.
    const access = headless.access_protocol;
    const FakeDaemon = struct {
        pub fn callRaw(_: *@This(), raw: []const u8) !daemon_mod.CallResult {
            return .{ .json = try std.testing.allocator.dupe(u8, raw) };
        }
    };
    const allocator = std.testing.allocator;
    const chat_read = access.scopeBit(.chat_read);
    const chat_write = access.scopeBit(.chat_write);
    for (access.PAIRING_PRESETS) |preset| {
        const mask = try access.scopeMask(preset.scopes());
        try std.testing.expectEqual(PairedRpcPolicy{ .authorize = chat_read }, pairedRpcPolicy("chat.question.list", mask));
        try std.testing.expectEqual(
            if (mask & chat_write != 0) PairedRpcPolicy{ .authorize = chat_write } else PairedRpcPolicy.insufficient_scope,
            pairedRpcPolicy("chat.question.answer", mask),
        );
    }
    try std.testing.expectEqual(PairedRpcPolicy.insufficient_scope, pairedRpcPolicy("chat.question.list", access.scopeBit(.runtime_read)));

    const advertised = try forwardedCapabilities(allocator, "core.status",
        \\{"id":1,"result":{"runtime_capabilities":["chat.questions.v1"]}}
    );
    defer allocator.free(advertised);
    try std.testing.expect(std.mem.indexOf(u8, advertised, headless.protocol.CHAT_QUESTIONS_CAPABILITY) != null);

    var daemon: FakeDaemon = .{};
    var manager: @import("paired_clients.zig").Manager = .{};
    const claims: auth_mod.PairClaims = .{
        .device_id = @splat('a'),
        .scope_mask = chat_read,
        .deadline_ms = auth_mod.nowMillis(std.testing.io) + 60_000,
    };
    // The core sends `[]` (an empty Zig tuple) for the host inbox and
    // `{thread_id}` for an open chat.
    for ([_][]const u8{
        \\{"id":7,"method":"chat.question.list","params":[]}
        ,
        \\{"id":7,"method":"chat.question.list","params":{}}
        ,
        \\{"id":7,"method":"chat.question.list","params":{"thread_id":"cli-thread-1"}}
    }) |raw| {
        const forwarded = try manager.forward(allocator, std.testing.io, claims, raw, &daemon);
        defer allocator.free(forwarded);
        var expected = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
        defer expected.deinit();
        var actual = try std.json.parseFromSlice(std.json.Value, allocator, forwarded, .{});
        defer actual.deinit();
        try std.testing.expectEqualStrings("chat.question.list", actual.value.object.get("method").?.string);
        // Only the name of the device is added, and an empty list has no room for it.
        const params = expected.value.object.get("params").?;
        const want = try std.json.Stringify.valueAlloc(allocator, if (params == .array) std.json.Value{ .object = .empty } else params, .{});
        defer allocator.free(want);
        try std.testing.expect(actual.value.object.getPtr("params").?.object.swapRemove("_gateway_actor"));
        const got = try std.json.Stringify.valueAlloc(allocator, actual.value.object.get("params").?, .{});
        defer allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
}

test "network RPC requires a target after bootstrap status" {
    const untargeted_status: headless.protocol.Request = .{
        .id = 1,
        .method = "core.status",
    };
    try std.testing.expect(!rpcRequestMissingRequiredTarget(untargeted_status));

    const untargeted_mutation: headless.protocol.Request = .{
        .id = 2,
        .method = "chat.turn.start",
    };
    try std.testing.expect(rpcRequestMissingRequiredTarget(untargeted_mutation));

    const targeted_mutation: headless.protocol.Request = .{
        .id = 3,
        .method = "chat.turn.start",
        .target = .{
            .runtime_id = "0123456789abcdef0123456789abcdef",
            .instance_id = "00112233445566778899aabbccddeeff",
        },
    };
    try std.testing.expect(!rpcRequestMissingRequiredTarget(targeted_mutation));
}

test "loopback Host and exact HTTP Origin validation" {
    try std.testing.expect(validLoopbackAuthority("127.0.0.1:7420"));
    try std.testing.expect(validLoopbackAuthority("localhost:6783"));
    try std.testing.expect(validLoopbackAuthority("[::1]:7420"));
    try std.testing.expect(!validLoopbackAuthority("0.0.0.0:7420"));
    try std.testing.expect(!validLoopbackAuthority("verde.example:7420"));
    try std.testing.expect(!validLoopbackAuthority("127.0.0.1:0"));
    try std.testing.expect(sameLoopbackOrigin("127.0.0.1:7420", "http://127.0.0.1:7420"));
    try std.testing.expect(sameLoopbackOrigin("LOCALHOST:6783", "http://localhost:6783"));
    try std.testing.expect(!sameLoopbackOrigin("127.0.0.1:7420", "http://127.0.0.1:6783"));
    try std.testing.expect(!sameLoopbackOrigin("127.0.0.1:7420", "https://127.0.0.1:7420"));
}

test "trusted proxy mode preserves loopback and classifies exact proxy envelopes" {
    const authority = "runtime.example.test";
    try std.testing.expectEqual(RequestEnvelope.loopback, classifyEnvelopeValues(
        authority,
        "127.0.0.1:7420",
        .none,
        .none,
        .none,
    ).?);
    try std.testing.expectEqual(RequestEnvelope.trusted_proxy, classifyEnvelopeValues(
        authority,
        "127.0.0.1:7420",
        .{ .value = "https" },
        .{ .value = authority },
        .{ .value = "100.64.0.7" },
    ).?);
    try std.testing.expectEqual(RequestEnvelope.trusted_proxy, classifyEnvelopeValues(
        authority,
        "runtime.example.test",
        .{ .value = "https" },
        .{ .value = "RUNTIME.EXAMPLE.TEST" },
        .{ .value = "2001:db8::7" },
    ).?);
    try std.testing.expect(classifyEnvelopeValues(
        authority,
        "127.0.0.1:7420",
        .{ .value = "http" },
        .{ .value = authority },
        .{ .value = "100.64.0.7" },
    ) == null);
    try std.testing.expect(classifyEnvelopeValues(
        authority,
        "127.0.0.1:7420",
        .{ .value = "https" },
        .{ .value = "attacker.example.test" },
        .{ .value = "100.64.0.7" },
    ) == null);
    try std.testing.expect(classifyEnvelopeValues(
        authority,
        "127.0.0.1:7420",
        .{ .value = "https" },
        .none,
        .{ .value = "100.64.0.7" },
    ) == null);
    try std.testing.expect(classifyEnvelopeValues(
        authority,
        "127.0.0.1:7420",
        .invalid,
        .{ .value = authority },
        .{ .value = "100.64.0.7" },
    ) == null);
    try std.testing.expect(classifyEnvelopeValues(
        null,
        "127.0.0.1:7420",
        .{ .value = "https" },
        .{ .value = authority },
        .{ .value = "100.64.0.7" },
    ) == null);
    try std.testing.expect(classifyEnvelopeValues(
        authority,
        authority,
        .none,
        .none,
        .none,
    ) == null);
    try std.testing.expect(!validForwardedClient("100.64.0.7, 127.0.0.1"));
    try std.testing.expect(!validForwardedClient("not-an-ip"));

    const proxy_config: config_mod = .{ .trusted_proxy_origin = "https://runtime.example.test" };
    try std.testing.expect(proxy_config.trustedProxyAuthority() != null);
    try std.testing.expect(originAllowedForEnvelope(
        proxy_config,
        .loopback,
        "127.0.0.1:7420",
        .{ .value = "http://127.0.0.1:7420" },
        true,
    ));
    try std.testing.expect(!originAllowedForEnvelope(
        proxy_config,
        .loopback,
        "127.0.0.1:7420",
        .{ .value = "https://runtime.example.test" },
        true,
    ));
    try std.testing.expect(originAllowedForEnvelope(
        proxy_config,
        .trusted_proxy,
        "127.0.0.1:7420",
        .{ .value = "https://runtime.example.test" },
        true,
    ));
    try std.testing.expect(!originAllowedForEnvelope(
        proxy_config,
        .trusted_proxy,
        "127.0.0.1:7420",
        .{ .value = "http://127.0.0.1:7420" },
        true,
    ));
    try std.testing.expectEqualStrings(
        "127.0.0.1",
        clientKeyForEnvelope(.loopback, .none, "127.0.0.1"),
    );
    try std.testing.expectEqualStrings(
        "100.64.0.7",
        clientKeyForEnvelope(.trusted_proxy, .{ .value = "100.64.0.7" }, "127.0.0.1"),
    );
    try std.testing.expect(!secureCookieForEnvelope(.loopback));
    try std.testing.expect(secureCookieForEnvelope(.trusted_proxy));
}

test "session cookie parsing is exact and rejects duplicates" {
    try std.testing.expectEqualStrings(
        "abc123",
        cookieValue("theme=dark; verde_session=abc123; x=y", "verde_session").?,
    );
    try std.testing.expect(cookieValue("verde_sessionish=no", "verde_session") == null);
    try std.testing.expect(cookieValue("verde_session=one; verde_session=two", "verde_session") == null);
    try std.testing.expect(cookieValue("verde_session=bad value", "verde_session") == null);
}

test "security headers omit CORS and constrain active content" {
    var saw_csp = false;
    var saw_nosniff = false;
    var saw_referrer = false;
    for (BASE_SECURITY_HEADERS) |header| {
        try std.testing.expect(!std.ascii.startsWithIgnoreCase(header.name, "access-control-"));
        if (std.ascii.eqlIgnoreCase(header.name, "content-security-policy")) {
            saw_csp = true;
            try std.testing.expect(std.mem.indexOf(u8, header.value, "object-src 'none'") != null);
            try std.testing.expect(std.mem.indexOf(u8, header.value, "frame-ancestors 'none'") != null);
            try std.testing.expect(std.mem.indexOf(u8, header.value, "frame-src 'self' blob:") != null);
            try std.testing.expect(std.mem.indexOf(u8, header.value, "worker-src 'self' blob:") != null);
            // The web terminal engine is libghostty-vt WebAssembly; without
            // this source compiling it throws and every terminal pane stays
            // blank. It permits wasm compilation only, never JS eval.
            try std.testing.expect(std.mem.indexOf(u8, header.value, "script-src 'self' 'wasm-unsafe-eval';") != null);
            try std.testing.expect(std.mem.indexOf(u8, header.value, "'unsafe-eval'") == null);
        }
        if (std.ascii.eqlIgnoreCase(header.name, "x-content-type-options")) saw_nosniff = true;
        if (std.ascii.eqlIgnoreCase(header.name, "referrer-policy")) saw_referrer = true;
    }
    try std.testing.expect(saw_csp and saw_nosniff and saw_referrer);
}

test "web chat image upload validation accepts supported signatures only" {
    try std.testing.expectEqualStrings("image/jpeg", supportedImageMime("IMAGE/JPEG").?);
    try std.testing.expect(supportedImageMime("application/pdf") == null);
    try std.testing.expect(imageBytesMatchMime("image/png", "\x89PNG\r\n\x1a\nrest"));
    try std.testing.expect(imageBytesMatchMime("image/webp", "RIFF1234WEBPrest"));
    try std.testing.expect(!imageBytesMatchMime("image/png", "not an image"));
    try std.testing.expect(validAttachmentId("web-abc-123.png"));
    try std.testing.expect(!validAttachmentId("../state.sqlite"));
    try std.testing.expect(!validAttachmentId("web-a/b.png"));
    try std.testing.expect(!validAttachmentId("web-user.svg"));
    try std.testing.expect(!validAttachmentId("web-user.html"));
}

test "served file path validation rejects traversal, relative paths, and HTML" {
    try std.testing.expect(validServedFilePath("/home/user/deliverables/report.pdf"));
    try std.testing.expect(!validServedFilePath("deliverables/report.pdf"));
    try std.testing.expect(!validServedFilePath("/home/user/../../etc/passwd"));
    try std.testing.expect(!validServedFilePath(""));
    try std.testing.expect(executableDocumentPath("/tmp/note.html"));
    try std.testing.expect(executableDocumentPath("/tmp/icon.SVG"));
    try std.testing.expect(!executableDocumentPath("/tmp/report.docx"));
    try std.testing.expectEqualStrings("application/pdf", servedFileMime("/tmp/Pitch-Deck.pdf"));
    try std.testing.expect(std.mem.indexOf(u8, FILE_FRAME_CSP, "frame-ancestors 'self'") != null);
    try std.testing.expect(std.mem.indexOf(u8, FILE_FRAME_CSP, "default-src") == null);
}

test "chat file names stay one readable path component" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "Pitch Deck (final).pdf", "Pitch_Deck__final_.pdf" },
        .{ "../../etc/passwd", "passwd" },
        .{ "C:\\Users\\me\\report.docx", "report.docx" },
        .{ "..hidden", "hidden" },
        .{ "", "file" },
        .{ "/", "file" },
    };
    for (cases) |case| {
        const name = try sanitizeChatFileName(allocator, case[0]);
        defer allocator.free(name);
        try std.testing.expectEqualStrings(case[1], name);
    }
}

test "paired gateway dispatches every allowlisted RPC and binds process ownership" {
    const access = headless.access_protocol;
    const FakeDaemon = struct {
        calls: usize = 0,
        pub fn callRaw(self: *@This(), raw: []const u8) !daemon_mod.CallResult {
            self.calls += 1;
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, raw, .{});
            defer parsed.deinit();
            if (std.mem.eql(u8, parsed.value.object.get("method").?.string, headless.access_protocol.METHOD_DAEMON_DEVICE_AUTHORIZE)) {
                const params = parsed.value.object.get("params").?.object;
                return .{ .json = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .result = .{
                    .access_protocol_version = 1,
                    .device_id = params.get("device_id").?.string,
                    .scopes = params.get("required_scopes").?,
                    .max_access_mode = @as(?headless.access_protocol.AccessMode, null),
                } }, .{}) };
            }
            if (std.mem.eql(u8, parsed.value.object.get("method").?.string, "daemon.client.register")) {
                const params = parsed.value.object.get("params").?.object;
                try std.testing.expect(!params.get("persistent").?.bool);
                try std.testing.expect(!params.contains("client_id"));
                return .{ .json = try std.testing.allocator.dupe(u8,
                    \\{"result":{"client_id":"paired-client"}}
                ) };
            }
            return .{ .json = try std.testing.allocator.dupe(u8, raw) };
        }
    };
    const allocator = std.testing.allocator;
    var daemon: FakeDaemon = .{};
    var manager: @import("paired_clients.zig").Manager = .{};
    const default_mask = try access.scopeMask(&access.DEFAULT_SCOPE_NAMES);
    for (access.PAIRED_RPC_METHODS) |entry| {
        try std.testing.expectEqual(PairedRpcPolicy{ .authorize = entry.scope_mask }, pairedRpcPolicy(entry.method, entry.scope_mask));
        try std.testing.expectEqual(PairedRpcPolicy.insufficient_scope, pairedRpcPolicy(entry.method, 0));
        if (entry.scope_mask & (access.scopeBit(.process_read) | access.scopeBit(.process_write)) != 0) {
            try std.testing.expectEqual(PairedRpcPolicy.insufficient_scope, pairedRpcPolicy(entry.method, default_mask));
        }
        const raw = try std.json.Stringify.valueAlloc(allocator, .{
            .id = 42,
            .method = entry.method,
            .target = .{ .runtime_id = &@as([32]u8, @splat('a')), .instance_id = &@as([32]u8, @splat('b')) },
            .params = .{ .client_id = "forged-owner", .persistent = true },
        }, .{});
        defer allocator.free(raw);
        const claims: auth_mod.PairClaims = .{
            .device_id = @splat('a'),
            .scope_mask = entry.scope_mask,
            .deadline_ms = auth_mod.nowMillis(std.testing.io) + 60_000,
        };
        const result = try manager.forward(allocator, std.testing.io, claims, raw, &daemon);
        defer allocator.free(result);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, result, .{});
        defer parsed.deinit();
        if (std.mem.eql(u8, entry.method, "daemon.client.register")) {
            try std.testing.expectEqualStrings("paired-client", parsed.value.object.get("result").?.object.get("client_id").?.string);
            try std.testing.expect(!parsed.value.object.get("result").?.object.get("persistent").?.bool);
        } else {
            try std.testing.expectEqualStrings(entry.method, parsed.value.object.get("method").?.string);
            try std.testing.expectEqual(@as(i64, 42), parsed.value.object.get("id").?.integer);
            try std.testing.expectEqualStrings(&@as([32]u8, @splat('b')), parsed.value.object.get("target").?.object.get("instance_id").?.string);
            if (entry.scope_mask == access.scopeBit(.process_write)) {
                try std.testing.expectEqualStrings("paired-client", parsed.value.object.get("params").?.object.get("client_id").?.string);
            }
        }
    }
    // The real daemon dispatcher is exercised separately by the P2 test in
    // sessionizer.zig; this gate exercises the policy shared by HTTP and WS
    // together with the actual paired-client forwarder (no live runtime).
    try std.testing.expect(daemon.calls >= access.PAIRED_RPC_METHODS.len);
}

test "machine and usage reads work for paired devices, and the overviews of other machines only for the owner" {
    const access = headless.access_protocol;
    const runtime_read = access.scopeBit(.runtime_read);
    for ([_][]const u8{ "host.metrics", "usage.summary", "providers.usage" }) |method| {
        try std.testing.expect(!blockedRpcMethod(method));
        try std.testing.expectEqual(PairedRpcPolicy{ .authorize = runtime_read }, pairedRpcPolicy(method, runtime_read));
        try std.testing.expectEqual(PairedRpcPolicy.insufficient_scope, pairedRpcPolicy(method, access.scopeBit(.chat_read)));
    }
    for ([_][]const u8{ "machines.overview", "usage.overview" }) |method| {
        // An owner session forwards every method that is not blocked.
        try std.testing.expect(!blockedRpcMethod(method));
        // No set of scopes lets a paired device see this computer's machines.
        try std.testing.expectEqual(PairedRpcPolicy.forbidden, pairedRpcPolicy(method, 0xffff));
        for (access.PAIRED_RPC_METHODS) |entry| try std.testing.expect(!std.mem.eql(u8, entry.method, method));
    }
}

test "delta opt-in validates params and resumes from explicit or snapshot cursor" {
    const allocator = std.testing.allocator;
    var feed: ChangeFeed = .{ .snapshot_cursor = 18 };
    defer feed.deinit(allocator);
    for ([_][]const u8{ "{}", "null", "{\"mode\":\"legacy\"}", "{\"mode\":\"delta\",\"cursor\":-1}", "{\"mode\":\"delta\",\"cursor\":\"12\"}" }) |json| {
        var params = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
        defer params.deinit();
        try std.testing.expectError(error.InvalidMode, feed.setMode(allocator, params.value));
        try std.testing.expect(!feed.delta);
    }
    var params = try std.json.parseFromSlice(std.json.Value, allocator, "{\"mode\":\"delta\",\"cursor\":0}", .{});
    defer params.deinit();
    try feed.setMode(allocator, params.value);
    try std.testing.expectEqual(@as(?u64, 0), changesParams(feed.cursor).cursor);
    try std.testing.expectEqual(@as(u64, 1), feed.generation);
    _ = params.value.object.swapRemove("cursor");
    try feed.setMode(allocator, params.value);
    try std.testing.expectEqual(@as(?u64, 18), feed.cursor);
    try std.testing.expectEqual(@as(u64, 2), feed.generation);
}

test "delta changes resync on expiry or nonce change but legacy snapshots every change" {
    const allocator = std.testing.allocator;
    var delta: ChangeFeed = .{ .delta = true };
    defer delta.deinit(allocator);
    var legacy: ChangeFeed = .{};
    defer legacy.deinit(allocator);
    const cases = .{
        .{ "a", false, false, false },
        .{ "a", false, true, false },
        .{ "a", true, false, true },
        .{ "a", false, false, false },
        .{ "b", false, true, true },
        .{ "b", false, true, false },
    };
    inline for (cases) |case| {
        const json = try headless.encodeOkResponse(allocator, 1, .{
            .entries = .{},
            .next_cursor = 7,
            .envelope = .{ .instance_nonce = case[0] },
            .expired = case[1],
            .heartbeat = case[2],
        });
        defer allocator.free(json);
        try std.testing.expectEqual(case[3], try delta.needsSnapshot(allocator, json));
        try std.testing.expectEqual(!case[2], try legacy.needsSnapshot(allocator, json));
    }
}

test "gateway alone adds delta capability once and preserves response fields" {
    const allocator = std.testing.allocator;
    for (headless.protocol.RUNTIME_CAPABILITY_NAMES) |name|
        try std.testing.expect(!std.mem.eql(u8, name, headless.protocol.CORE_CHANGES_DELTA_CAPABILITY));
    const original = "{\"jsonrpc\":\"2.0\",\"id\":42,\"ok\":true,\"result\":{\"runtime_capabilities\":[\"rpc.target.v1\"],\"mobile\":{\"min_client\":1},\"future\":true}}";
    for ([_][]const u8{ "core.status", "core.capabilities" }) |method| {
        const once = try forwardedCapabilities(allocator, method, original);
        defer allocator.free(once);
        const twice = try forwardedCapabilities(allocator, method, once);
        defer allocator.free(twice);
        try std.testing.expectEqualStrings(once, twice);
        var parsed = try headless.parseResponse(allocator, twice);
        defer parsed.deinit();
        const result = parsed.response.result.?;
        try std.testing.expect(statusAdvertisesCapability(result, headless.protocol.CORE_CHANGES_DELTA_CAPABILITY));
        try std.testing.expectEqual(@as(usize, 2), result.object.get("runtime_capabilities").?.array.items.len);
        try std.testing.expect(result.object.get("future").?.bool);
        try std.testing.expectEqual(@as(i64, 1), result.object.get("mobile").?.object.get("min_client").?.integer);
    }
    const untouched = try forwardedCapabilities(allocator, "core.snapshot", original);
    defer allocator.free(untouched);
    try std.testing.expectEqualStrings(original, untouched);
    const failure = "{\"id\":42,\"ok\":false,\"error\":{\"code\":\"unavailable\",\"message\":\"offline\"}}";
    const forwarded = try forwardedCapabilities(allocator, "core.status", failure);
    defer allocator.free(forwarded);
    try std.testing.expectEqualStrings(failure, forwarded);
}

test "paired gateway requires chat read scope for message search" {
    const access = headless.access_protocol;
    const method = "chat.message.search";
    const chat_read = access.scopeBit(.chat_read);
    try std.testing.expectEqual(PairedRpcPolicy{ .authorize = chat_read }, pairedRpcPolicy(method, chat_read));
    try std.testing.expectEqual(PairedRpcPolicy.insufficient_scope, pairedRpcPolicy(method, access.scopeBit(.runtime_read)));
    try std.testing.expectEqual(PairedRpcPolicy.insufficient_scope, pairedRpcPolicy(method, 0));
}

test "device management is available to owners and denied to every paired scope" {
    const access = headless.access_protocol;
    for ([_][]const u8{ access.METHOD_DEVICE_LIST, access.METHOD_DEVICE_REVOKE }) |method| {
        try std.testing.expect(!blockedRpcMethod(method));
        try std.testing.expectEqual(PairedRpcPolicy.forbidden, pairedRpcPolicy(method, 0xffff));
        // rpcPolicy's owner branches do not borrow the transport or daemon.
        var session: WsSession = undefined;
        session.authentication = .{ .owner_session = @splat('a') };
        try std.testing.expect(session.rpcPolicy(method) != null);
        session.authentication = .owner_bearer;
        try std.testing.expect(session.rpcPolicy(method) != null);
        session.authentication = .{ .pair = .{ .device_id = @splat('b'), .scope_mask = 0xffff, .deadline_ms = 1000 } };
        try std.testing.expect(session.rpcPolicy(method) == null);
    }
    for ([_][]const u8{ access.METHOD_DEVICE_SELF_GET, access.METHOD_DEVICE_SELF_REVOKE }) |method| {
        try std.testing.expect(!blockedRpcMethod(method));
        try std.testing.expectEqual(PairedRpcPolicy{ .authorize = access.scopeBit(.device_read) }, pairedRpcPolicy(method, try access.scopeMask(&access.DEFAULT_SCOPE_NAMES)));
        try std.testing.expectEqual(PairedRpcPolicy.insufficient_scope, pairedRpcPolicy(method, access.scopeBit(.device_write)));
    }
}

test "successful self and owner revoke invalidate the next token call and ticket only for that device" {
    const FakeDaemon = struct {
        io: std.Io = std.testing.io,
        pub fn callRaw(_: *@This(), _: []const u8) !daemon_mod.CallResult {
            return .{ .json = try std.testing.allocator.dupe(u8, "{\"result\":{}}") };
        }
    };
    var daemon: FakeDaemon = .{};
    var auth: auth_mod.Service = .{
        .token = .{ .digest = @splat(0) },
        .sessions = try auth_mod.SessionManager.init(.{}),
        .rate_limiter = try auth_mod.LoginRateLimiter.init(.{}),
        .pair_rate_limiter = try auth_mod.LoginRateLimiter.init(.{}),
        .connect_rate_limiter = try auth_mod.LoginRateLimiter.init(.{}),
        .device_rate_limiter = try auth_mod.LoginRateLimiter.init(.{}),
        .ticket_rate_limiter = try auth_mod.LoginRateLimiter.init(.{}),
        .pair_credentials = try auth_mod.PairCredentialManager.init(.{}),
    };
    defer auth.deinit();
    const a = std.testing.allocator;
    const io = std.testing.io;
    const device = &@as([32]u8, @splat('a'));
    const other = &@as([32]u8, @splat('b'));
    for ([_][]const u8{ "device.self.revoke", "device.revoke" }) |method| {
        var token = try auth.pair_credentials.issueAccessToken(io, device, 1, 1000, 1000);
        defer token.clear();
        var other_token = try auth.pair_credentials.issueAccessToken(io, other, 1, 1000, 1000);
        defer other_token.clear();
        const claims = (try auth.pair_credentials.validateAccessToken(io, &token.value, 1001)).?;
        var ticket = try auth.pair_credentials.issueWebSocketTicket(io, claims, 1001, 1001);
        defer ticket.clear();
        try clearRevokedDevice(a, &daemon, &auth, method, "{\"error\":{\"code\":\"invalid_params\"}}");
        try std.testing.expect((try auth.pair_credentials.validateAccessToken(io, &token.value, 1002)) != null);
        try clearRevokedDevice(a, &daemon, &auth, method, "{\"result\":{\"revoked\":true,\"device_id\":\"" ++ device ++ "\"}}");
        try std.testing.expect((try auth.pair_credentials.validateAccessToken(io, &token.value, 1002)) == null);
        try std.testing.expect((try auth.pair_credentials.consumeWebSocketTicket(io, &ticket.value, 1002)) == null);
        try std.testing.expect((try auth.pair_credentials.validateAccessToken(io, &other_token.value, 1002)) != null);
    }
}

fn desktopWebSocketTargetAllowed(method: std.http.Method, target: []const u8) bool {
    return method == .GET and std.mem.eql(u8, target, "/ws/desktop");
}

fn handleDesktopUpgrade(
    allocator: std.mem.Allocator,
    io: std.Io,
    auth: *auth_mod.Service,
    runtime: *Runtime,
    config: config_mod,
    envelope: RequestEnvelope,
    request: *std.http.Server.Request,
    opt_key: ?[]const u8,
) !void {
    // No pairing-ticket fallback: existing device grants do not authorize the desktop.
    const owner = (try authenticate(auth, io, request)) orelse return respondUnauthorized(request);
    if (!requestOriginAllowed(config, envelope, request, owner.usesCookie())) {
        return respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"origin_forbidden\"}");
    }
    // An approved browser is a device too.
    if (owner == .pair) return respondJson(request, .forbidden, "{\"ok\":false,\"error\":\"owner_required\"}");
    if (!desktop_mod.enabled(config)) return respondJson(request, .not_found, "{\"ok\":false,\"error\":\"desktop_disabled\"}");
    if (runtime.desktop_active.swap(true, .acq_rel)) {
        return respondJson(request, .conflict, "{\"ok\":false,\"error\":\"desktop_in_use\"}");
    }
    defer runtime.desktop_active.store(false, .release);
    if (!runtime.tryAcquireWebSocket()) return respondJson(request, .service_unavailable, "{\"ok\":false,\"error\":\"websocket_limit\"}");
    defer runtime.releaseWebSocket();
    const key = opt_key orelse return respondJson(request, .bad_request, "{\"ok\":false,\"error\":\"missing_websocket_key\"}");
    var authentication = try webSocketAuthenticationFromOwner(owner);
    defer authentication.clear();
    const backend = desktop_mod.connect(io, config) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        request.head.keep_alive = false;
        return respondJson(request, .service_unavailable, "{\"ok\":false,\"error\":\"desktop_unavailable\"}");
    };
    defer backend.close(io);
    const headers = BASE_SECURITY_HEADERS ++ [_]std.http.Header{
        .{ .name = "cache-control", .value = "no-store" },
    };
    var socket = try request.respondWebSocket(.{ .key = key, .extra_headers = &headers });
    try socket.flush();
    const buffer = try allocator.alloc(u8, desktop_mod.MAX_FRAME_BYTES + 14);
    defer allocator.free(buffer);
    defer std.crypto.secureZero(u8, buffer);
    const unread = socket.input.buffer[socket.input.seek..socket.input.end];
    if (unread.len > buffer.len) return error.MessageOversize;
    @memcpy(buffer[0..unread.len], unread);
    socket.input.buffer = buffer;
    socket.input.seek = 0;
    socket.input.end = unread.len;
    var session: desktop_mod.Session = .{
        .io = io,
        .socket = &socket,
        .backend = backend,
        .auth = auth,
        .session_id = switch (authentication) {
            .owner_session => |id| id,
            .owner_bearer => null,
            .pair => unreachable,
        },
    };
    try session.run();
}

test "approval pairing is reachable only through Tailscale Serve with a user identity" {
    const login: HeaderValue = .{ .value = "j.riche64@example.com" };
    const name: HeaderValue = .{ .value = "Jonathan" };
    // No trusted proxy configured (plain loopback or SSH-forwarded gateway).
    try std.testing.expect(pairRequestGate(false, .loopback, login, name) == .not_found);
    try std.testing.expect(pairRequestGate(false, .trusted_proxy, login, name) == .not_found);
    // Loopback without Serve's envelope, even with forged identity headers.
    try std.testing.expect(pairRequestGate(true, .loopback, login, name) == .serve_required);
    // Serve envelope without exactly one valid identity (tagged nodes).
    try std.testing.expect(pairRequestGate(true, .trusted_proxy, .none, name) == .identity_required);
    try std.testing.expect(pairRequestGate(true, .trusted_proxy, .invalid, name) == .identity_required);
    try std.testing.expect(pairRequestGate(true, .trusted_proxy, .{ .value = "" }, name) == .identity_required);
    try std.testing.expect(pairRequestGate(true, .trusted_proxy, .{ .value = "a b@example.com" }, name) == .identity_required);
    const allowed = pairRequestGate(true, .trusted_proxy, login, name).allowed;
    try std.testing.expectEqualStrings("j.riche64@example.com", allowed.login);
    try std.testing.expectEqualStrings("Jonathan", allowed.name.?);
    // A malformed display name is dropped rather than shown.
    try std.testing.expect(pairRequestGate(true, .trusted_proxy, login, .{ .value = "bad\x07" }).allowed.name == null);
    // The bridge methods never pass the generic RPC forwarders.
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_PAIRING_REQUEST_SUBMIT));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_PAIRING_REQUEST_POLL));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_PAIRING_REQUEST_LIST));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_PAIRING_REQUEST_DECIDE));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_DAEMON_GATEWAY_HERE));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_APP_HELLO));
    try std.testing.expect(blockedRpcMethod(headless.access_protocol.METHOD_APP_SENDER));
    const mapped = pairRequestSubmitError("too_many_pairing_requests");
    try std.testing.expectEqual(std.http.Status.too_many_requests, mapped.status);
    try std.testing.expectEqual(std.http.Status.service_unavailable, pairRequestSubmitError("pairing_request_queue_full").status);
}

test "workspace file route integrates confinement errors metadata and streaming" {
    const t = std.testing;
    const allocator = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    try tmp.dir.writeFile(io, .{ .sub_path = "small.txt", .data = "hello" });
    try tmp.dir.writeFile(io, .{ .sub_path = "active.html", .data = "<script>no</script>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "test-only-gateway-token-01234567890123456789", .flags = .{ .permissions = .fromMode(0o600) } });
    const token_path = try std.fs.path.join(allocator, &.{ root, "token" });
    defer allocator.free(token_path);
    var auth = try auth_mod.Service.initFromTokenFile(allocator, io, token_path, .{}, .{});
    defer auth.deinit();
    var daemon = daemon_mod.Daemon.init(allocator, io, .{});
    defer daemon.deinit();
    try daemon.workspace_roots.roots.append(allocator, try allocator.dupe(u8, root));
    daemon.workspace_roots.fetched_at_ms = auth_mod.nowMillis(io);
    daemon.workspace_roots.ttl_ms = std.math.maxInt(i64);
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    const large = try tmp.dir.createFile(io, "large.mp3", .{});
    try large.setLength(io, 33 * 1024 * 1024);
    large.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "clip.mp4", .data = "0123456789" });
    try tmp.dir.writeFile(io, .{ .sub_path = "clip.M4V", .data = "0123456789" });
    try tmp.dir.writeFile(io, .{ .sub_path = "clip.mov", .data = "0123456789" });
    const denied = try tmp.dir.createFile(io, "denied.txt", .{});
    defer denied.close(io);
    try denied.setPermissions(io, .fromMode(0));
    defer denied.setPermissions(io, .default_file) catch {};
    const cases = .{
        .{ "GET", "small.txt", "", "", "200 OK", "hello", "text/plain" },
        .{ "GET", "small.txt", "", "Range: bytes=1-3\r\n", "206 Partial Content", "ell", "text/plain" },
        .{ "GET", "small.txt", "", "Range: bytes=9-\r\n", "416 Range Not Satisfiable", "invalid_range\n", "text/plain" },
        .{ "HEAD", "large.mp3", "", "", "200 OK", "", "audio/mpeg" },
        .{ "GET", "clip.mp4", "", "Range: bytes=4-6\r\n", "206 Partial Content", "456", "video/mp4" },
        .{ "HEAD", "clip.M4V", "", "", "200 OK", "", "video/mp4" },
        .{ "HEAD", "clip.mov", "", "", "200 OK", "", "video/quicktime" },
        .{ "GET", "missing.txt", "", "", "404 Not Found", "file_not_found", "application/json" },
        .{ "GET", "../outside.txt", "", "", "400 Bad Request", "invalid_path", "application/json" },
        .{ "GET", "active.html", "", "", "415 Unsupported Media Type", "unsupported_document_type", "application/json" },
        .{ "GET", "active.html", "&download=1", "", "200 OK", "<script>no</script>", "application/octet-stream" },
        .{ "GET", "denied.txt", "", "", "403 Forbidden", "path_outside_workspace", "application/json" },
    };
    inline for (cases) |case| {
        if (!(std.mem.eql(u8, case[1], "denied.txt") and (@import("builtin").os.tag != .linux or std.os.linux.geteuid() == 0))) {
            const query = try std.fmt.allocPrint(allocator, "path={s}/{s}{s}", .{ root, case[1], case[2] });
            defer allocator.free(query);
            const wire = try std.fmt.allocPrint(allocator, "{s} /api/file?{s} HTTP/1.1\r\nHost: localhost\r\n{s}\r\n", .{ case[0], query, case[3] });
            defer allocator.free(wire);
            var input = std.Io.Reader.fixed(wire);
            var output: std.Io.Writer.Allocating = .init(allocator);
            defer output.deinit();
            var server = std.http.Server.init(&input, &output.writer);
            var request = try server.receiveHead();
            try handleWorkspaceFile(allocator, io, .{}, &daemon, &auth, &env, .owner_bearer, .{ .path = "/api/file", .query = query }, &request);
            const response = output.written();
            try t.expect(std.mem.indexOf(u8, response, case[4]) != null);
            try t.expect(std.mem.indexOf(u8, response, case[6]) != null);
            const body_start = (std.mem.indexOf(u8, response, "\r\n\r\n") orelse return error.MissingHeaders) + 4;
            if (std.mem.startsWith(u8, case[4], "2")) {
                try t.expectEqualStrings(case[5], response[body_start..]);
            } else {
                try t.expect(std.mem.indexOf(u8, response[body_start..], case[5]) != null);
            }
        }
    }
}

test "a connection is reused only when the whole request body is accounted for" {
    const t = std.testing;
    const post = "POST /auth/access-token HTTP/1.1\r\nHost: localhost\r\n";
    const next = "GET /next HTTP/1.1\r\nHost: localhost\r\n\r\n";
    // request, whether the connection may take another one afterwards
    const unread = .{
        .{ post ++ "Content-Length: 100\r\n\r\nabc", false },
        .{ post ++ "Content-Length: 100\r\n\r\n", false },
        .{ post ++ "Content-Length: 100\r\nExpect: 100-continue\r\n\r\n", false },
        .{ post ++ "Transfer-Encoding: chunked\r\n\r\n5\r\nab", false },
        .{ post ++ "Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n" ++ next, false },
        .{ "HEAD / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1\r\n\r\n", false },
        .{ post ++ "Content-Length: 3\r\n\r\nabc" ++ next, true },
        .{ post ++ "Content-Length: 0\r\n\r\n" ++ next, true },
        .{ "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n" ++ next, true },
    };
    inline for (unread) |case| {
        var input = std.Io.Reader.fixed(case[0]);
        var output: std.Io.Writer.Allocating = .init(t.allocator);
        defer output.deinit();
        var server = std.http.Server.init(&input, &output.writer);
        var request = try server.receiveHead();
        try respondUnauthorized(&request);
        try t.expect(std.mem.startsWith(u8, output.written(), "HTTP/1.1 401 "));
        try t.expectEqual(case[1], request.head.keep_alive);
        if (case[1]) try t.expectEqualStrings("/next", (try server.receiveHead()).head.target);
    }
    // A body over the limit was read in part: the connection ends.
    inline for (.{ "Transfer-Encoding: chunked\r\n\r\n20\r\n" ++ next ++ "\r\n0\r\n\r\n", "Content-Length: 400\r\n\r\n" ++ next }) |rest| {
        var input = std.Io.Reader.fixed(post ++ rest);
        var output: std.Io.Writer.Allocating = .init(t.allocator);
        defer output.deinit();
        var server = std.http.Server.init(&input, &output.writer);
        var request = try server.receiveHead();
        const body = try request.readerExpectContinue(&.{});
        try t.expectError(error.StreamTooLong, body.allocRemaining(t.allocator, .limited(4)));
        try t.expect(request.head.keep_alive);
        try respondUnauthorized(&request);
        try t.expect(!request.head.keep_alive);
        try t.expect(file_response.hasUnreadBody(&server));
    }
}

test "a connection with an unread body closes in time, and its client still gets the answer" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const accepted = try listener.accept(io);
    var closed = false;
    defer if (!closed) accepted.close(io);

    var out: [256]u8 = undefined;
    var writer = client.writer(io, &out);
    try writer.interface.writeAll("still sending");
    try writer.interface.flush();
    const start = auth_mod.bootMillis(io);
    lingerBeforeClose(io, accepted, 200);
    const took = auth_mod.bootMillis(io) - start;
    try t.expect(took >= 150 and took < 2_000);
    accepted.close(io);
    closed = true;
    // An orderly end, not a reset.
    var in: [16]u8 = undefined;
    var reader = client.reader(io, &in);
    try t.expectError(error.EndOfStream, reader.interface.takeByte());
}

test "a file pass reads slices of one version of one file for its paired device and nothing else" {
    const t = std.testing;
    const io = t.io;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    try tmp.dir.writeFile(io, .{ .sub_path = "my app.apk", .data = "0123456789" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other.apk", .data = "other" });
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "test-only-gateway-token-01234567890123456789", .flags = .{ .permissions = .fromMode(0o600) } });
    var auth = try auth_mod.Service.initFromTokenFile(t.allocator, io, try std.fs.path.join(a, &.{ root, "token" }), .{}, .{});
    defer auth.deinit();
    var daemon = daemon_mod.Daemon.init(t.allocator, io, .{});
    defer daemon.deinit();
    try daemon.workspace_roots.roots.append(t.allocator, try t.allocator.dupe(u8, root));
    daemon.workspace_roots.fetched_at_ms = auth_mod.nowMillis(io);
    daemon.workspace_roots.ttl_ms = std.math.maxInt(i64);
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const Devices = struct {
        status: DeviceAuthorizationStatus = .{ .authorized = .{} },
        fn check(self: @This(), device_id: *const [32]u8, scope: headless.access_protocol.Scope) DeviceAuthorizationStatus {
            std.testing.expectEqual(@as([32]u8, @splat('a')), device_id.*) catch return .unavailable;
            std.testing.expectEqual(headless.access_protocol.Scope.repository_read, scope) catch return .unavailable;
            return self.status;
        }
    };
    const Call = struct {
        fn send(arena: std.mem.Allocator, method: []const u8, target: []const u8, extra: []const u8, body: []const u8, ctx: anytype) ![]const u8 {
            const wire = try std.fmt.allocPrint(arena, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:6783\r\n{s}\r\n{s}", .{ method, target, extra, body });
            var input = std.Io.Reader.fixed(wire);
            var output: std.Io.Writer.Allocating = .init(arena);
            var server = std.http.Server.init(&input, &output.writer);
            var request = try server.receiveHead();
            try ctx.run(&request);
            return output.written();
        }
    };
    const Issue = struct {
        arena: std.mem.Allocator,
        auth: *auth_mod.Service,
        daemon: *daemon_mod.Daemon,
        devices: Devices = .{},
        context: AuthContext,
        fn run(self: @This(), request: *std.http.Server.Request) !void {
            try handleFilePassRequest(self.arena, std.testing.io, self.daemon, self.auth, self.devices, self.context, request);
        }
    };
    const Use = struct {
        arena: std.mem.Allocator,
        auth: *auth_mod.Service,
        daemon: *daemon_mod.Daemon,
        env: *std.process.Environ.Map,
        devices: Devices = .{},
        fn run(self: @This(), request: *std.http.Server.Request) !void {
            const split = splitTarget(request.head.target);
            if (try acceptFilePass(self.arena, std.testing.io, self.auth, self.devices, split, request)) |pass|
                try serveWorkspaceFile(self.arena, std.testing.io, .{}, self.daemon, self.env, split, request, .{ .pass = pass });
        }
    };
    const pair: AuthContext = .{ .pair = .{ .device_id = @splat('a'), .scope_mask = headless.access_protocol.scopeBit(.repository_read), .deadline_ms = std.math.maxInt(i64) } };
    const unscoped: AuthContext = .{ .pair = .{ .device_id = @splat('a'), .scope_mask = headless.access_protocol.scopeBit(.chat_read), .deadline_ms = std.math.maxInt(i64) } };
    const ask = try std.fmt.allocPrint(a, "{{\"path\":\"{s}/my app.apk\"}}", .{root});
    const json = try std.fmt.allocPrint(a, "Content-Type: application/json\r\nContent-Length: {d}\r\n", .{ask.len});
    const refused = [_]struct { Issue, []const u8, []const u8, []const u8, []const u8 }{
        .{ .{ .arena = a, .auth = &auth, .daemon = &daemon, .context = .owner_bearer }, "POST", json, ask, "403 Forbidden" },
        .{ .{ .arena = a, .auth = &auth, .daemon = &daemon, .context = unscoped }, "POST", json, ask, "403 Forbidden" },
        .{ .{ .arena = a, .auth = &auth, .daemon = &daemon, .context = pair, .devices = .{ .status = .rejected } }, "POST", json, ask, "403 Forbidden" },
        .{ .{ .arena = a, .auth = &auth, .daemon = &daemon, .context = pair, .devices = .{ .status = .unavailable } }, "POST", json, ask, "503 Service Unavailable" },
        .{ .{ .arena = a, .auth = &auth, .daemon = &daemon, .context = pair }, "GET", "", "", "405 Method Not Allowed" },
        .{ .{ .arena = a, .auth = &auth, .daemon = &daemon, .context = pair }, "POST", "Content-Type: application/json\r\nContent-Length: 18\r\n", "{\"path\":\"/a/../b\"}", "400 Bad Request" },
        .{ .{ .arena = a, .auth = &auth, .daemon = &daemon, .context = pair }, "POST", "Content-Type: application/json\r\nContent-Length: 2\r\n", "{}", "400 Bad Request" },
    };
    for (refused) |case| {
        const response = try Call.send(a, case[1], FILE_PASS_PATH, case[2], case[3], case[0]);
        try t.expect(std.mem.indexOf(u8, response, case[4]) != null);
        try t.expect(std.mem.indexOf(u8, response, "\"pass\"") == null);
    }
    // Issuing checks the file like `/api/file` does, and a missing one doesn't look like a gateway without passes.
    try tmp.dir.symLink(io, "/etc/hostname", "escape", .{});
    for ([_][3][]const u8{
        .{ "/etc/hostname", "403 Forbidden", "path_outside_workspace" },
        .{ root, "403 Forbidden", "path_outside_workspace" },
        .{ try std.fmt.allocPrint(a, "{s}/escape", .{root}), "403 Forbidden", "path_outside_workspace" },
        .{ try std.fmt.allocPrint(a, "{s}/gone.apk", .{root}), "404 Not Found", "\"file_not_found\"" },
    }) |case| {
        const body = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{case[0]});
        const response = try Call.send(a, "POST", FILE_PASS_PATH, try std.fmt.allocPrint(a, "Content-Type: application/json\r\nContent-Length: {d}\r\n", .{body.len}), body, @as(Issue, .{ .arena = a, .auth = &auth, .daemon = &daemon, .context = pair }));
        try t.expect(std.mem.indexOf(u8, response, case[1]) != null and std.mem.indexOf(u8, response, case[2]) != null);
        try t.expect(std.mem.indexOf(u8, response, "\"pass\"") == null);
    }
    const issued = try Call.send(a, "POST", FILE_PASS_PATH, json, ask, @as(Issue, .{ .arena = a, .auth = &auth, .daemon = &daemon, .context = pair }));
    try t.expect(std.mem.indexOf(u8, issued, "200 OK") != null);
    try t.expect(std.mem.indexOf(u8, issued, "cache-control: no-store") != null);
    const reply = try std.json.parseFromSliceLeaky(struct { pass: []const u8, expires_in_ms: i64, size: u64, etag: []const u8 }, a, issued[std.mem.indexOf(u8, issued, "\r\n\r\n").? + 4 ..], .{});
    try t.expectEqual(auth_mod.FILE_PASS_TTL_MS, reply.expires_in_ms);
    try t.expectEqual(10, reply.size);
    try t.expect(reply.etag[0] == '"' and reply.etag[reply.etag.len - 1] == '"');

    const use: Use = .{ .arena = a, .auth = &auth, .daemon = &daemon, .env = &env };
    const own = try std.fmt.allocPrint(a, "/api/file?download=1&path={s}/my%20app.apk", .{root});
    const header = try std.fmt.allocPrint(a, "{s}: {s}\r\n", .{ FILE_PASS_HEADER, reply.pass });
    const first = try std.fmt.allocPrint(a, "{s}&from=0&to=4", .{own});
    const last = try std.fmt.allocPrint(a, "{s}&from=4&to=10", .{own});
    const ranged = try std.fmt.allocPrint(a, "{s}Range: bytes=6-\r\nIf-Range: {s}\r\n", .{ header, reply.etag });
    const twice = try std.fmt.allocPrint(a, "{s}{s}", .{ header, header });
    var gone = use;
    gone.devices.status = .rejected;
    var restarting = use;
    restarting.devices.status = .unavailable;
    const cases = [_]struct { Use, []const u8, []const u8, []const u8, []const u8, []const u8 }{
        .{ use, "GET", first, header, "200 OK", "0123" },
        .{ use, "GET", last, header, "200 OK", "456789" },
        // A Range the downloader added by itself changes nothing.
        .{ use, "GET", last, ranged, "200 OK", "456789" },
        .{ use, "HEAD", last, header, "200 OK", "" },
        // A pass never opens the whole file, nor bytes the file doesn't have.
        .{ use, "GET", own, header, "400 Bad Request", "invalid_slice" },
        .{ use, "GET", try std.fmt.allocPrint(a, "{s}&from=4", .{own}), header, "400 Bad Request", "invalid_slice" },
        .{ use, "GET", try std.fmt.allocPrint(a, "{s}&from=6&to=4", .{own}), header, "400 Bad Request", "invalid_slice" },
        .{ use, "GET", try std.fmt.allocPrint(a, "{s}&from=4&to=11", .{own}), header, "400 Bad Request", "invalid_slice" },
        .{ use, "POST", last, header, "405 Method Not Allowed", "method_not_allowed" },
        .{ use, "GET", try std.fmt.allocPrint(a, "/api/file?download=1&from=0&to=4&path={s}/other.apk", .{root}), header, "401 Unauthorized", "unauthorized" },
        .{ use, "GET", "/api/file?download=1&from=0&to=4", header, "401 Unauthorized", "unauthorized" },
        .{ use, "GET", last, twice, "401 Unauthorized", "unauthorized" },
        .{ use, "GET", last, FILE_PASS_HEADER ++ ": " ++ @as([64]u8, @splat('0')) ++ "\r\n", "401 Unauthorized", "unauthorized" },
        .{ gone, "GET", last, header, "403 Forbidden", "insufficient_scope" },
        .{ restarting, "GET", last, header, "503 Service Unavailable", "daemon_unavailable" },
    };
    for (cases) |case| {
        const response = try Call.send(a, case[1], case[2], case[3], "", case[0]);
        try t.expect(std.mem.indexOf(u8, response, case[4]) != null);
        const rest = response[std.mem.indexOf(u8, response, "\r\n\r\n").? + 4 ..];
        if (case[4][0] == '2') try t.expectEqualStrings(case[5], rest) else try t.expect(std.mem.indexOf(u8, rest, case[5]) != null);
        try t.expect(std.mem.indexOf(u8, response, reply.pass) == null);
        if (case[4][0] != '2') continue;
        try t.expect(std.mem.indexOf(u8, response, reply.etag) != null);
        for ([_][]const u8{ "\r\netag:", "last-modified:", "accept-ranges:", "content-range:" }) |name| try t.expect(std.mem.indexOf(u8, response, name) == null);
    }
    // Confinement decides again on every use, whatever the pass says.
    const outside = try auth.pair_credentials.issueFilePass(io, &@as([32]u8, @splat('a')), "/etc/hostname", "any", auth_mod.bootMillis(io));
    const escaped = try Call.send(a, "GET", "/api/file?path=/etc/hostname&from=0&to=1", try std.fmt.allocPrint(a, "{s}: {s}\r\n", .{ FILE_PASS_HEADER, outside }), "", use);
    try t.expect(std.mem.indexOf(u8, escaped, "path_outside_workspace") != null);
    // Another file of the same size and date in its place: refused, and not as expired or forbidden.
    const before = try tmp.dir.statFile(io, "my app.apk", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "next", .data = "abcdefghij" });
    {
        const next = try tmp.dir.openFile(io, "next", .{ .mode = .read_write });
        defer next.close(io);
        try next.setTimestamps(io, .{ .modify_timestamp = .{ .new = before.mtime } });
    }
    try tmp.dir.rename("next", tmp.dir, "my app.apk", io);
    const changed = try Call.send(a, "GET", last, header, "", use);
    try t.expect(std.mem.indexOf(u8, changed, "412 Precondition Failed") != null and std.mem.indexOf(u8, changed, "file_changed") != null);
    // Unpairing ends the pass.
    try auth.pair_credentials.clearDeviceCredentials(io, &@as([32]u8, @splat('a')));
    try t.expect(std.mem.indexOf(u8, try Call.send(a, "GET", last, header, "", use), "401 Unauthorized") != null);
}

test "a slice waits without its handler and passes every check again when its turn comes" {
    const t = std.testing;
    const io = t.io;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "test-only-gateway-token-01234567890123456789", .flags = .{ .permissions = .fromMode(0o600) } });
    var auth = try auth_mod.Service.initFromTokenFile(t.allocator, io, try std.fs.path.join(a, &.{ root, "token" }), .{}, .{});
    defer auth.deinit();
    var daemon = daemon_mod.Daemon.init(t.allocator, io, .{});
    defer daemon.deinit();
    try daemon.workspace_roots.roots.append(t.allocator, try t.allocator.dupe(u8, root));
    daemon.workspace_roots.fetched_at_ms = auth_mod.nowMillis(io);
    daemon.workspace_roots.ttl_ms = std.math.maxInt(i64);
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const Devices = struct {
        status: *const std.atomic.Value(u8),
        fn check(self: @This(), _: *const [32]u8, _: headless.access_protocol.Scope) DeviceAuthorizationStatus {
            return switch (self.status.load(.acquire)) {
                0 => .{ .authorized = .{} },
                1 => .rejected,
                else => .unavailable,
            };
        }
    };
    const Phone = struct {
        arena: std.mem.Allocator,
        listener: *std.Io.net.Server,
        queue: *slice_queue.Queue,
        sender: *SliceSender(Devices),
        path: []const u8,
        pass: []const u8,

        /// Sends one request through the handler. Returns the client's end, the
        /// gateway's, and whether the request now waits without the handler.
        fn ask(self: @This(), query: []const u8) !struct { std.Io.net.Stream, std.Io.net.Stream, bool } {
            const client = try self.listener.socket.address.connect(io, .{ .mode = .stream });
            errdefer client.close(io);
            var client_writer = client.writer(io, &.{});
            try client_writer.interface.writeAll(try std.fmt.allocPrint(self.arena, "GET /api/file?path={s}{s} HTTP/1.1\r\nHost: 127.0.0.1:6783\r\n{s}: {s}\r\n\r\n", .{ self.path, query, FILE_PASS_HEADER, self.pass }));
            const served = try self.listener.accept(io);
            var in: [MAX_HEADER_BYTES]u8 = undefined;
            var out: [4096]u8 = undefined;
            var reader = served.reader(io, &in);
            var writer = served.writer(io, &out);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            const s = self.sender;
            const waits = try handleSliceRequest(self.arena, io, s.config, .loopback, s.daemon, s.auth, s.devices, s.env_map, self.queue, served, &request);
            if (!waits) served.close(io);
            return .{ client, served, waits };
        }

        fn answer(self: @This(), client: std.Io.net.Stream) ![]const u8 {
            try awaitBytes(client);
            var buffer: [4096]u8 = undefined;
            var reader = client.reader(io, &buffer);
            return reader.interface.allocRemaining(self.arena, .limited(64 * 1024));
        }

        fn awaitBytes(client: std.Io.net.Stream) !void {
            var polled = [_]std.posix.pollfd{.{ .fd = client.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&polled, 10_000) == 0) return error.NoAnswer;
        }
    };
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const big = 256 * 1024 * 1024;
    const Change = enum { nothing, unpaired, daemon_gone, pass_ended, edited, moved_out };
    const cases = [_]struct { Change, []const u8, []const u8 }{
        .{ .nothing, "200 OK", "x-verde-slice: 0-4/" },
        .{ .unpaired, "403 Forbidden", "insufficient_scope" },
        .{ .daemon_gone, "503 Service Unavailable", "daemon_unavailable" },
        .{ .pass_ended, "401 Unauthorized", "unauthorized" },
        .{ .edited, "412 Precondition Failed", "file_changed" },
        .{ .moved_out, "403 Forbidden", "path_outside_workspace" },
    };
    for (cases) |case| {
        tmp.dir.deleteFile(io, "app.bin") catch {};
        const file = try tmp.dir.createFile(io, "app.bin", .{ .read = true });
        defer file.close(io);
        try file.setLength(io, big);
        var status: std.atomic.Value(u8) = .init(0);
        var tag_buffer: [128]u8 = undefined;
        const path = try std.fmt.allocPrint(a, "{s}/app.bin", .{root});
        const pass = try auth.pair_credentials.issueFilePass(io, &@as([32]u8, @splat('a')), path, file_response.entityTag(&tag_buffer, try file.stat(io)), auth_mod.bootMillis(io));
        var sender: SliceSender(Devices) = .{ .allocator = t.allocator, .config = .{}, .daemon = &daemon, .auth = &auth, .env_map = &env, .devices = .{ .status = &status } };
        var queue: slice_queue.Queue = .{ .allocator = t.allocator, .sender = sender.interface() };
        var group: std.Io.Group = .init;
        defer group.cancel(io);
        try group.concurrent(io, slice_queue.Queue.run, .{ &queue, io });
        const phone: Phone = .{ .arena = a, .listener = &listener, .queue = &queue, .sender = &sender, .path = path, .pass = &pass };
        // Refused at once, without a wait.
        {
            const client, _, const waits = try phone.ask("&from=9&to=4");
            defer client.close(io);
            try t.expect(!waits);
            try t.expect(std.mem.indexOf(u8, try phone.answer(client), "invalid_slice") != null);
        }
        // Too large for the buffers between them: under way until the client leaves.
        const first, const first_served, const first_waits = try phone.ask("&from=8&to=268435456");
        var first_open = true;
        defer if (first_open) first.close(io);
        try t.expect(first_waits);
        try Phone.awaitBytes(first);
        var byte: [1]u8 = undefined;
        var first_reader = first.reader(io, &byte);
        try t.expectEqual('H', try first_reader.interface.takeByte());
        // The stall limit covers every slice, also without `download=1`.
        if (builtin.os.tag == .linux) {
            var limit: u32 = 0;
            var len: std.posix.socklen_t = @sizeOf(u32);
            try t.expectEqual(0, std.os.linux.getsockopt(first_served.socket.handle, std.posix.IPPROTO.TCP, std.os.linux.TCP.USER_TIMEOUT, @ptrCast(&limit), &len));
            try t.expectEqual(15 * 60 * 1000, limit);
        }
        const second, _, const second_waits = try phone.ask("&from=0&to=4");
        defer second.close(io);
        try t.expect(second_waits);
        switch (case[0]) {
            .nothing => {},
            .unpaired => status.store(1, .release),
            .daemon_gone => status.store(2, .release),
            .pass_ended => try auth.pair_credentials.clearDeviceCredentials(io, &@as([32]u8, @splat('a'))),
            .edited => try file.writePositionalAll(io, "x", 1000),
            .moved_out => {
                try tmp.dir.deleteFile(io, "app.bin");
                try tmp.dir.symLink(io, "/etc/hostname", "app.bin", .{});
            },
        }
        first.close(io);
        first_open = false;
        const response = try phone.answer(second);
        errdefer std.debug.print("{s}: {s}\n", .{ @tagName(case[0]), response });
        try t.expect(std.mem.indexOf(u8, response, case[1]) != null and std.mem.indexOf(u8, response, case[2]) != null);
        try t.expect(std.mem.indexOf(u8, response, "connection: close") != null);
        try t.expect(std.mem.indexOf(u8, response, &pass) == null);
        if (case[0] == .nothing) try t.expect(std.mem.endsWith(u8, response, "\r\n\r\n\x00\x00\x00\x00"));
    }
}

/// The two questions the gateway asks the daemon about a device, over its real
/// socket. One of the checks can be held up, or all answered with an error.
const TestDaemon = struct {
    const io = std.testing.io;

    listener: std.Io.net.Server,
    group: std.Io.Group = .init,
    checks: std.atomic.Value(usize) = .init(0),
    held_check: usize = 0,
    error_code: ?[]const u8 = null,
    /// Who the last approval request was from, as the owner would see it.
    requester_buffer: [256]u8 = undefined,
    requester: []const u8 = "",
    holding: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    fn run(self: *TestDaemon) void {
        while (self.listener.accept(io)) |stream| {
            self.group.concurrent(io, answer, .{ self, stream }) catch stream.close(io);
        } else |_| {}
    }

    fn answer(self: *TestDaemon, stream: std.Io.net.Stream) void {
        defer stream.close(io);
        var in: [4096]u8 = undefined;
        var out: [1024]u8 = undefined;
        var reader = stream.reader(io, &in);
        var writer = stream.writer(io, &out);
        const line = reader.interface.takeDelimiter('\n') catch return orelse return;
        const Call = struct { id: u64, method: []const u8, params: struct { device_id: []const u8 = "", requester_login: []const u8 = "", requester_name: ?[]const u8 = null, requester_address: []const u8 = "" } = .{} };
        const call = std.json.parseFromSlice(Call, std.testing.allocator, line, .{ .ignore_unknown_fields = true }) catch return;
        defer call.deinit();
        const id = call.value.id;
        if (std.mem.eql(u8, call.value.method, "core.status")) {
            writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"runtime_id\":\"{s}\",\"instance_id\":\"{s}\",\"runtime_capabilities\":[\"rpc.target.v1\",\"access.pair.v1\"]}}}}\n", .{ id, @as([32]u8, @splat('1')), @as([32]u8, @splat('2')) }) catch return;
        } else if (std.mem.eql(u8, call.value.method, headless.access_protocol.METHOD_DAEMON_PAIRING_REQUEST_SUBMIT)) {
            const from = call.value.params;
            self.requester = std.fmt.bufPrint(&self.requester_buffer, "{s} {s} {s}", .{ from.requester_login, from.requester_name orelse "-", from.requester_address }) catch return;
            writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"access_protocol_version\":1,\"status\":\"pending\",\"match_code\":\"ABCD\",\"expires_at_ms\":1}}}}\n", .{id}) catch return;
        } else if (self.error_code) |code| {
            writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":\"{s}\",\"message\":\"no\"}}}}\n", .{ id, code }) catch return;
        } else {
            if (self.checks.fetchAdd(1, .monotonic) + 1 == self.held_check) {
                self.holding.set(io);
                self.release.wait(io) catch return;
            }
            writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"access_protocol_version\":1,\"device_id\":\"{s}\",\"scopes\":[\"repository:read\"]}}}}\n", .{ id, call.value.params.device_id }) catch return;
        }
        writer.interface.flush() catch {};
    }
};

test "a ticket or RPC answers 503 while the daemon gives no verdict and 403 once it refuses the device" {
    const t = std.testing;
    const io = t.io;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "test-only-gateway-token-01234567890123456789", .flags = .{ .permissions = .fromMode(0o600) } });
    var auth = try auth_mod.Service.initFromTokenFile(t.allocator, io, try tmp.dir.realPathFileAlloc(io, "token", a), .{}, .{});
    defer auth.deinit();
    const socket_path = try std.fmt.allocPrint(a, "/tmp/verde-web-test-{x}.sock", .{std.mem.readInt(u64, tmp.sub_path[0..8], .little)});
    std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    var daemon = daemon_mod.Daemon.init(t.allocator, io, .{ .sessionizer_endpoint = socket_path });
    defer daemon.deinit();

    const device: [32]u8 = @splat('a');
    const granted = headless.access_protocol.webSocketBootstrapScopeMask();
    const Route = enum { ticket, rpc, deep_rpc };
    const Phone = struct {
        arena: std.mem.Allocator,
        auth: *auth_mod.Service,
        daemon: *daemon_mod.Daemon,

        /// The status line and body of the answer, and whether the bearer survived it.
        fn expect(self: @This(), route: Route, mask: u16, expired: bool, status: []const u8, body: []const u8, kept: bool) !void {
            const now_ms = auth_mod.nowMillis(io);
            var token = try self.auth.pair_credentials.issueAccessToken(io, &device, mask, now_ms, auth_mod.unixNowMillis(io));
            defer token.clear();
            const sent = switch (route) {
                .ticket => "{\"access_protocol_version\":1}",
                .rpc => "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"core.snapshot\",\"params\":{}}",
                .deep_rpc => "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"core.snapshot\",\"params\":{\"extra\":" ++ headless.protocol.TEST_DEEP_JSON ++ "}}",
            };
            const wire = try std.fmt.allocPrint(self.arena, "POST / HTTP/1.1\r\nHost: 127.0.0.1:6783\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ &token.value, sent.len, sent });
            var input = std.Io.Reader.fixed(wire);
            var output: std.Io.Writer.Allocating = .init(self.arena);
            var server = std.http.Server.init(&input, &output.writer);
            var request = try server.receiveHead();
            switch (route) {
                .ticket => try handleWebSocketTicket(t.allocator, io, self.daemon, self.auth, "phone", &request),
                .rpc, .deep_rpc => try handleRpc(t.allocator, self.daemon, self.auth, .{ .pair = .{ .device_id = device, .scope_mask = mask, .deadline_ms = if (expired) now_ms else now_ms + 60_000 } }, &request),
            }
            errdefer std.debug.print("{s}: {s}\n", .{ @tagName(route), output.written() });
            try t.expect(std.mem.startsWith(u8, output.written(), status));
            try t.expect(std.mem.endsWith(u8, output.written(), body));
            try t.expectEqual(kept, try self.auth.pair_credentials.validateAccessToken(io, &token.value, auth_mod.nowMillis(io)) != null);
        }
    };
    const phone: Phone = .{ .arena = a, .auth = &auth, .daemon = &daemon };
    const unavailable = .{ "HTTP/1.1 503 ", "{\"ok\":false,\"error\":\"daemon_unavailable\"}", true };
    const refused = .{ "HTTP/1.1 403 ", "{\"ok\":false,\"error\":\"insufficient_scope\"}" };

    // Nested too deep: refused before the daemon is asked, and the bearer stays.
    const too_deep = try headless.encodeErrorResponse(a, 1, "invalid_request", headless.protocol.JSON_TOO_DEEP);
    try phone.expect(.deep_rpc, granted, false, "HTTP/1.1 400 ", too_deep, true);

    // Nothing listens: no verdict. What the gateway refuses by itself stays refused.
    const chat_only = headless.access_protocol.scopeBit(.chat_read);
    for ([_]Route{ .ticket, .rpc }) |route| {
        try @call(.auto, Phone.expect, .{ phone, route, granted, false } ++ unavailable);
        try @call(.auto, Phone.expect, .{ phone, route, chat_only, false } ++ refused ++ .{true});
    }
    try @call(.auto, Phone.expect, .{ phone, .rpc, granted, true } ++ refused ++ .{true});

    const address = try std.Io.net.UnixAddress.init(socket_path);
    var fake: TestDaemon = .{ .listener = try address.listen(io, .{}), .error_code = "store_unavailable" };
    defer fake.listener.deinit(io);
    defer fake.group.cancel(io);
    try fake.group.concurrent(io, TestDaemon.run, .{&fake});
    for ([_]Route{ .ticket, .rpc }) |route| try @call(.auto, Phone.expect, .{ phone, route, granted, false } ++ unavailable);
    // The device is unpaired: refused, and its bearer is gone.
    fake.error_code = "authentication_rejected";
    for ([_]Route{ .ticket, .rpc }) |route| try @call(.auto, Phone.expect, .{ phone, route, granted, false } ++ refused ++ .{false});
}

/// Stands in for the daemon's part of a browser sign-in.
const SignInDaemon = struct {
    const io = std.testing.io;
    const access = headless.access_protocol;
    const protocol = headless.signin_protocol;
    const DEVICE: [32]u8 = @splat('b');
    const CREDENTIAL: [64]u8 = @splat('c');
    const TOKEN: [64]u8 = @splat('d');

    listener: std.Io.net.Server,
    group: std.Io.Group = .init,
    arena: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    status: protocol.Status = .pending,
    remember: bool = true,
    paired: bool = false,
    exchange_fails: bool = false,
    down: bool = false,
    /// A device that this browser was before.
    earlier: ?[32]u8 = null,
    registered: usize = 0,
    submitted: ?protocol.SubmitRequest = null,
    withdrawn: usize = 0,
    forwarded: usize = 0,

    fn run(self: *SignInDaemon) void {
        while (self.listener.accept(io)) |stream| {
            self.group.concurrent(io, answer, .{ self, stream }) catch stream.close(io);
        } else |_| {}
    }

    fn answer(self: *SignInDaemon, stream: std.Io.net.Stream) void {
        defer stream.close(io);
        self.reply(stream) catch {};
    }

    fn reply(self: *SignInDaemon, stream: std.Io.net.Stream) !void {
        var in: [16 * 1024]u8 = undefined;
        var out: [4096]u8 = undefined;
        var reader = stream.reader(io, &in);
        var writer = stream.writer(io, &out);
        const line = try reader.interface.takeDelimiter('\n') orelse return;
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const call = try std.json.parseFromSliceLeaky(struct { id: u64, method: []const u8, params: std.json.Value = .null }, self.arena, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        const text = if (self.resultFor(call.method, call.params)) |result|
            try std.fmt.allocPrint(self.arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}\n", .{ call.id, result })
        else |err|
            try std.fmt.allocPrint(self.arena, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":\"{s}\",\"message\":\"no\"}}}}\n", .{ call.id, @errorName(err) });
        try writer.interface.writeAll(text);
        try writer.interface.flush();
    }

    fn resultFor(self: *SignInDaemon, method: []const u8, params: std.json.Value) ![]const u8 {
        const is = struct {
            fn is(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.is;
        if (self.down) return error.store_unavailable;
        if (is(method, "core.status")) return "{\"runtime_id\":\"" ++ @as([32]u8, @splat('1')) ++ "\",\"instance_id\":\"" ++ @as([32]u8, @splat('2')) ++ "\",\"runtime_capabilities\":[\"rpc.target.v1\",\"" ++ headless.protocol.ACCESS_DEVICE_LIMIT_CAPABILITY ++ "\"]}";
        if (is(method, protocol.METHOD_SUBMIT)) {
            self.submitted = try std.json.parseFromValueLeaky(protocol.SubmitRequest, self.arena, params, .{});
            return "{\"access_protocol_version\":1,\"runtime_id\":\"" ++ @as([32]u8, @splat('1')) ++ "\",\"match_code\":\"K7QD\",\"expires_in_ms\":180000}";
        }
        if (is(method, protocol.METHOD_POLL) or is(method, protocol.METHOD_CANCEL)) {
            const asked = try std.json.parseFromValueLeaky(protocol.PollRequest, self.arena, params, .{});
            const own = self.submitted orelse return error.unknown_sign_in;
            const same = is(asked.request_id, own.request_id) and is(asked.secret_digest, own.secret_digest) and
                is(asked.requester_login, own.requester_login);
            if (is(method, protocol.METHOD_CANCEL)) {
                if (same) self.submitted = null;
                self.withdrawn += @intFromBool(same);
                return "{\"access_protocol_version\":1,\"cancelled\":true}";
            }
            if (!same) return error.unknown_sign_in;
            if (self.status != .approved) return std.fmt.allocPrint(self.arena, "{{\"access_protocol_version\":1,\"status\":\"{s}\",\"expires_in_ms\":1000}}", .{@tagName(self.status)});
            self.submitted = null;
            return std.fmt.allocPrint(self.arena, "{{\"access_protocol_version\":1,\"status\":\"approved\",\"grant_id\":\"{s}\",\"pairing_token\":\"{s}\",\"browser\":\"Chrome on Android\",\"remember\":{}}}", .{ @as([32]u8, @splat('e')), TOKEN, self.remember });
        }
        if (is(method, access.METHOD_DAEMON_PAIRING_EXCHANGE)) {
            if (self.exchange_fails or !is(params.object.get("pairing_token").?.string, &TOKEN)) return error.authentication_rejected;
            self.paired = true;
            return std.fmt.allocPrint(self.arena, "{{\"access_protocol_version\":1,\"preset\":\"full\",\"runtime_id\":\"{s}\",\"instance_id\":\"{s}\",\"device_id\":\"{s}\",\"device_credential\":\"{s}\",\"scopes\":{f}}}", .{
                @as([32]u8, @splat('1')), @as([32]u8, @splat('2')), DEVICE, CREDENTIAL, std.json.fmt(access.PairingPreset.full.scopes(), .{}),
            });
        }
        if (is(method, protocol.METHOD_REVOKE)) {
            if (self.earlier) |id| if (is(params.object.get("device_id").?.string, &id)) {
                self.earlier = null;
                return std.fmt.allocPrint(self.arena, "{{\"access_protocol_version\":1,\"revoked\":true,\"device_id\":\"{s}\"}}", .{id});
            };
            self.paired = false;
            return std.fmt.allocPrint(self.arena, "{{\"access_protocol_version\":1,\"revoked\":true,\"device_id\":\"{s}\"}}", .{DEVICE});
        }
        const authenticates = is(method, access.METHOD_DAEMON_DEVICE_AUTHENTICATE);
        if (authenticates or is(method, access.METHOD_DAEMON_DEVICE_AUTHORIZE)) {
            const id = params.object.get("device_id").?.string;
            const known = if (self.earlier) |one| is(id, &one) else false;
            if (!known and (!self.paired or !is(id, &DEVICE))) return error.authentication_rejected;
            if (authenticates and !is(params.object.get("device_credential").?.string, &CREDENTIAL)) return error.authentication_rejected;
            const scopes = params.object.get(if (authenticates) "requested_scopes" else "required_scopes").?;
            return std.fmt.allocPrint(self.arena, "{{\"access_protocol_version\":1,\"preset\":\"full\",{s}\"device_id\":\"{s}\",\"scopes\":{f}}}", .{ if (authenticates) "\"kind\":\"browser\"," else "", id, std.json.fmt(scopes, .{}) });
        }
        if (is(method, "daemon.client.register")) {
            self.registered += 1;
            return "{\"client_id\":\"client-1\",\"persistent\":false}";
        }
        self.forwarded += 1;
        return "{}";
    }
};

test "a browser signs in by approval, with its secrets only in cookies, and stays a device" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    const protocol = headless.signin_protocol;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "test-only-gateway-token-01234567890123456789", .flags = .{ .permissions = .fromMode(0o600) } });
    const socket_path = try std.fmt.allocPrint(a, "/tmp/verde-web-test-{x}.sock", .{std.mem.readInt(u64, tmp.sub_path[0..8], .little)});
    std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    const address = try std.Io.net.UnixAddress.init(socket_path);
    var fake_arena = std.heap.ArenaAllocator.init(t.allocator);
    defer fake_arena.deinit();
    var fake: SignInDaemon = .{ .listener = try address.listen(io, .{}), .arena = fake_arena.allocator() };
    defer fake.listener.deinit(io);
    defer fake.group.cancel(io);
    try fake.group.concurrent(io, SignInDaemon.run, .{&fake});
    const origin = "https://computer.example.ts.net";
    const config: config_mod = .{ .sessionizer_endpoint = socket_path, .trusted_proxy_origin = origin };
    var auth = try auth_mod.Service.initFromTokenFile(t.allocator, io, try tmp.dir.realPathFileAlloc(io, "token", a), .{}, .{});
    defer auth.deinit();
    var daemon = daemon_mod.Daemon.init(t.allocator, io, config);
    defer daemon.deinit();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();

    const Page = struct {
        arena: std.mem.Allocator,
        config: config_mod,
        daemon: *daemon_mod.Daemon,
        auth: *auth_mod.Service,
        env: *std.process.Environ.Map,
        origin: ?[]const u8 = origin,
        login: ?[]const u8 = "jonathan@example.com",
        client: []const u8 = "100.64.0.7",
        proxied: bool = true,
        authorization: ?[]const u8 = null,

        const Answer = struct {
            text: []const u8,

            fn is(self: @This(), status: []const u8, part: []const u8) !void {
                errdefer std.debug.print("{s}\n", .{self.text});
                try t.expect(std.mem.startsWith(u8, self.text["HTTP/1.1 ".len..], status));
                try t.expect(std.mem.indexOf(u8, self.body(), part) != null);
            }
            fn body(self: @This()) []const u8 {
                return self.text[std.mem.indexOf(u8, self.text, "\r\n\r\n").? + 4 ..];
            }
            /// The whole `Set-Cookie` value of this name.
            fn cookie(self: @This(), name: []const u8) ?[]const u8 {
                var lines = std.mem.splitSequence(u8, self.text, "\r\n");
                while (lines.next()) |line| {
                    const value = if (std.mem.startsWith(u8, line, "set-cookie: ")) line["set-cookie: ".len..] else continue;
                    if (std.mem.startsWith(u8, value, name) and value[name.len] == '=') return value;
                }
                return null;
            }
            /// What a browser would send back.
            fn pair(self: @This(), name: []const u8) []const u8 {
                const value = self.cookie(name).?;
                return value[0..std.mem.indexOfScalar(u8, value, ';').?];
            }
        };

        fn send(self: @This(), method: []const u8, target: []const u8, cookies: []const u8, body: []const u8) !Answer {
            var head: std.Io.Writer.Allocating = .init(self.arena);
            const w = &head.writer;
            try w.print("{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:6783\r\nUser-Agent: Mozilla/5.0 (Linux; Android 17; K) Chrome/150.0.0.0 Mobile Safari/537.36\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n", .{ method, target, body.len });
            if (self.proxied) try w.print("X-Forwarded-Proto: https\r\nX-Forwarded-Host: computer.example.ts.net\r\nX-Forwarded-For: {s}\r\n", .{self.client});
            if (self.login) |login| try w.print("Tailscale-User-Login: {s}\r\n", .{login});
            if (self.origin) |value| try w.print("Origin: {s}\r\n", .{value});
            if (self.authorization) |value| try w.print("Authorization: {s}\r\n", .{value});
            if (cookies.len > 0) try w.print("Cookie: {s}\r\n", .{cookies});
            try w.print("\r\n{s}", .{body});
            var input = std.Io.Reader.fixed(head.written());
            var output: std.Io.Writer.Allocating = .init(self.arena);
            var server = std.http.Server.init(&input, &output.writer);
            var request = try server.receiveHead();
            const envelope = classifyRequestEnvelope(self.config, &request).?;
            try handleRequest(t.allocator, io, self.config, envelope, self.daemon, self.auth, self.env, requestClientKey(envelope, &request, "loopback"), &request);
            return .{ .text = output.written() };
        }

        fn rpc(self: @This(), cookies: []const u8, method: []const u8) !Answer {
            return self.send("POST", "/api/rpc", cookies, try std.fmt.allocPrint(self.arena, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":{{}},\"target\":{{\"runtime_id\":\"{s}\",\"instance_id\":\"{s}\"}}}}", .{ method, @as([32]u8, @splat('1')), @as([32]u8, @splat('2')) }));
        }
    };
    const page: Page = .{ .arena = a, .config = config, .daemon = &daemon, .auth = &auth, .env = &env };

    // Only the page itself may ask, through Tailscale, for a known person.
    {
        var other = page;
        for ([_]?[]const u8{ null, "https://evil.example.com" }) |from| {
            other.origin = from;
            for ([_][]const u8{ "request", "status", "cancel", "resume" }) |what|
                try (try other.send("POST", try std.fmt.allocPrint(a, "/auth/signin/{s}", .{what}), "", "{}")).is("403 ", "origin_forbidden");
            try (try other.send("POST", protocol.HTTP_SIGN_OUT_PATH, "", "{}")).is("403 ", "origin_forbidden");
        }
        other = page;
        other.login = null;
        try (try other.send("POST", protocol.HTTP_REQUEST_PATH, "", "{}")).is("403 ", "tailscale_identity_required");
        try (try other.send("GET", "/login", "", "")).is("200 ", "data-approval=\"no\"");
        other.proxied = false;
        other.origin = "http://127.0.0.1:6783";
        try (try other.send("POST", protocol.HTTP_REQUEST_PATH, "", "{}")).is("403 ", "tailscale_serve_required");
        try (try page.send("GET", "/login", "", "")).is("200 ", "data-approval=\"yes\"");
        try (try page.send("GET", protocol.HTTP_REQUEST_PATH, "", "")).is("405 ", "");
        try (try page.send("POST", protocol.HTTP_REQUEST_PATH, "", "{\"remember\":true,\"browser\":\"x\"}")).is("400 ", "invalid_sign_in");
        try t.expect(fake.submitted == null);
    }

    const asked = try page.send("POST", protocol.HTTP_REQUEST_PATH, "", "{\"remember\":true}");
    try asked.is("202 ", "\"match_code\":\"K7QD\"");
    try t.expect(std.mem.endsWith(u8, asked.cookie("verde_signin").?, "; Path=/auth/signin; HttpOnly; Secure; SameSite=Strict; Max-Age=300"));
    const waiting = asked.pair("verde_signin");
    const mine = auth_mod.parseCookiePair(waiting["verde_signin=".len..]).?;
    try t.expect(std.mem.indexOf(u8, asked.body(), mine.secret) == null);
    try t.expectEqualStrings(&auth_mod.secretDigestHex(mine.secret), fake.submitted.?.secret_digest);
    try t.expectEqualStrings("Chrome on Android", fake.submitted.?.browser);
    try t.expectEqualStrings(origin, fake.submitted.?.origin);
    try t.expectEqualStrings("jonathan@example.com", fake.submitted.?.requester_login);
    try t.expectEqualStrings("100.64.0.7", fake.submitted.?.requester_address);
    try t.expect(fake.submitted.?.remember);
    try asked.is("202 ", try std.fmt.allocPrint(a, "verde://signin?runtime_id={s}&request_id={s}", .{ @as([32]u8, @splat('1')), mine.id }));

    // Nobody else gets the answer, and nothing is open before it.
    try (try page.send("POST", protocol.HTTP_STATUS_PATH, "", "{}")).is("404 ", "unknown_sign_in");
    try (try page.send("POST", protocol.HTTP_STATUS_PATH, try std.fmt.allocPrint(a, "verde_signin={s}.{s}", .{ mine.id, @as([64]u8, @splat('0')) }), "{}")).is("404 ", "unknown_sign_in");
    try (try page.send("POST", protocol.HTTP_STATUS_PATH, waiting, "{}")).is("200 ", "\"status\":\"pending\"");
    try (try page.rpc(waiting, "core.snapshot")).is("401 ", "unauthorized");
    fake.status = .denied;
    const denied = try page.send("POST", protocol.HTTP_STATUS_PATH, waiting, "{}");
    try denied.is("200 ", "\"status\":\"denied\"");
    try t.expect(denied.cookie("verde_session") == null);
    try t.expectEqualStrings(auth_mod.CLEAR_SIGN_IN_COOKIE, denied.cookie("verde_signin").?);

    // Asking again takes the old request back.
    const again = (try page.send("POST", protocol.HTTP_REQUEST_PATH, waiting, "{\"remember\":true}")).pair("verde_signin");
    try t.expectEqual(@as(usize, 1), fake.withdrawn);
    fake.status = .approved;
    const in = try page.send("POST", protocol.HTTP_STATUS_PATH, again, "{}");
    try in.is("200 ", "{\"ok\":true,\"status\":\"approved\"}");
    try t.expect(std.mem.endsWith(u8, in.cookie("verde_session").?, "; Path=/; HttpOnly; SameSite=Lax; Max-Age=28800; Secure"));
    try t.expect(std.mem.endsWith(u8, in.cookie("verde_browser").?, "; Path=/auth; HttpOnly; Secure; SameSite=Strict; Max-Age=2592000"));
    try t.expectEqualStrings(auth_mod.CLEAR_SIGN_IN_COOKIE, in.cookie("verde_signin").?);
    const session = in.pair("verde_session");
    const kept = in.pair("verde_browser");
    // Delivered once.
    try (try page.send("POST", protocol.HTTP_STATUS_PATH, again, "{}")).is("404 ", "unknown_sign_in");

    // A device, not the owner: no other browsers, no saved connections, no screen.
    try (try page.rpc(session, "core.snapshot")).is("200 ", "\"result\"");
    {
        var other = page;
        other.origin = null;
        try (try other.rpc(session, "core.snapshot")).is("403 ", "origin_forbidden");
    }
    const forwarded = fake.forwarded;
    for ([_][]const u8{ protocol.METHOD_LIST, protocol.METHOD_DECIDE, protocol.METHOD_REVOKE, "chat.turn.allow_rest", "device.list", "device.revoke" }) |method|
        try (try page.rpc(session, method)).is("403 ", "forbidden");
    for ([_][]const u8{ protocol.METHOD_SUBMIT, protocol.METHOD_POLL, protocol.METHOD_CANCEL }) |method|
        try (try page.rpc(session, method)).is("501 ", "unsupported");
    try (try page.send("GET", "/api/chat-connections", session, "")).is("403 ", "Owner login required");
    try (try page.send("GET", "/api/desktop", session, "")).is("403 ", "owner_required");
    {
        // Nor does the host token let another browser in.
        const owner = try page.send("POST", "/auth/session", "", "{\"token\":\"test-only-gateway-token-01234567890123456789\"}");
        try (try page.rpc(owner.pair("verde_session"), protocol.METHOD_DECIDE)).is("403 ", "not available from a browser session");
        var wire = std.Io.Reader.fixed(try std.fmt.allocPrint(a, "GET /ws/desktop HTTP/1.1\r\nHost: 127.0.0.1:6783\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: computer.example.ts.net\r\nX-Forwarded-For: 100.64.0.7\r\nOrigin: " ++ origin ++ "\r\nCookie: {s}\r\n\r\n", .{session}));
        var output: std.Io.Writer.Allocating = .init(a);
        var server = std.http.Server.init(&wire, &output.writer);
        var request = try server.receiveHead();
        try handleDesktopUpgrade(t.allocator, io, &auth, undefined, config, .trusted_proxy, &request, null);
        try (Page.Answer{ .text = output.written() }).is("403 ", "owner_required");
    }
    try t.expectEqual(forwarded, fake.forwarded);

    {
        // What the cookie holds is no phone's credential.
        var other = page;
        other.origin = null;
        other.authorization = try std.fmt.allocPrint(a, headless.access_protocol.DEVICE_AUTHORIZATION_SCHEME ++ " {s}.{s}", .{ SignInDaemon.DEVICE, SignInDaemon.CREDENTIAL });
        try (try other.send("POST", headless.access_protocol.HTTP_ACCESS_TOKEN_PATH, "", "{\"access_protocol_version\":1,\"requested_scopes\":[\"chat:read\"]}")).is("401 ", "unauthorized");
    }

    // Kept: back without asking. Other tabs keep their session, and all of them
    // are one client of the daemon.
    const back = try page.send("POST", protocol.HTTP_RESUME_PATH, kept, "{}");
    try back.is("200 ", "\"signed_in\":true");
    for ([_][]const u8{ session, back.pair("verde_session") }) |tab| {
        try (try page.rpc(tab, "core.snapshot")).is("200 ", "\"result\"");
        try (try page.rpc(tab, "daemon.client.register")).is("200 ", "client-1");
    }
    try t.expectEqual(@as(usize, 1), fake.registered);
    try (try page.send("POST", protocol.HTTP_RESUME_PATH, "", "{}")).is("200 ", "\"signed_in\":false");
    const forged = try page.send("POST", protocol.HTTP_RESUME_PATH, try std.fmt.allocPrint(a, "verde_browser={s}.{s}", .{ SignInDaemon.DEVICE, @as([64]u8, @splat('0')) }), "{}");
    try forged.is("200 ", "\"signed_in\":false");
    try t.expectEqualStrings(auth_mod.CLEAR_BROWSER_COOKIE, forged.cookie("verde_browser").?);

    // Removed in Verde: refused at once, then signed out.
    fake.paired = false;
    try (try page.rpc(back.pair("verde_session"), "core.snapshot")).is("403 ", "insufficient_scope");
    try (try page.rpc(back.pair("verde_session"), "core.snapshot")).is("401 ", "unauthorized");
    try (try page.send("POST", protocol.HTTP_RESUME_PATH, kept, "{}")).is("200 ", "\"signed_in\":false");

    // Signing out ends the device, also when only the kept credential is left.
    fake.paired = true;
    for ([_][]const u8{ (try page.send("POST", protocol.HTTP_RESUME_PATH, kept, "{}")).pair("verde_session"), kept }) |with| {
        fake.paired = true;
        // Not while it can't be done: it would look signed out and not be.
        fake.down = true;
        const not_yet = try page.send("POST", protocol.HTTP_SIGN_OUT_PATH, with, "{}");
        try not_yet.is("503 ", "daemon_unavailable");
        try t.expect(not_yet.cookie("verde_browser") == null and not_yet.cookie("verde_session") == null);
        fake.down = false;
        const out = try page.send("POST", protocol.HTTP_SIGN_OUT_PATH, with, "{}");
        try out.is("200 ", "{\"ok\":true}");
        try t.expectEqualStrings(auth_mod.CLEAR_BROWSER_COOKIE, out.cookie("verde_browser").?);
        try t.expect(std.mem.endsWith(u8, out.cookie("verde_session").?, "Max-Age=0"));
        try t.expect(!fake.paired);
    }

    {
        // The host token's session of a kept browser: all of it ends, or nothing.
        fake.paired = true;
        const owner = (try page.send("POST", "/auth/session", "", "{\"token\":\"test-only-gateway-token-01234567890123456789\"}")).pair("verde_session");
        const both = try std.fmt.allocPrint(a, "{s}; {s}", .{ owner, kept });
        fake.down = true;
        try (try page.send("POST", protocol.HTTP_SIGN_OUT_PATH, both, "{}")).is("503 ", "daemon_unavailable");
        fake.down = false;
        try (try page.rpc(owner, "core.snapshot")).is("200 ", "\"result\"");
        try (try page.send("POST", protocol.HTTP_SIGN_OUT_PATH, both, "{}")).is("200 ", "{\"ok\":true}");
        try (try page.rpc(owner, "core.snapshot")).is("401 ", "unauthorized");
        try t.expect(!fake.paired);
    }

    // Not kept, and an approval that can't be finished.
    fake.remember = false;
    const once = (try page.send("POST", protocol.HTTP_REQUEST_PATH, "", "{}")).pair("verde_signin");
    // What it was before is over: nobody could sign that out any more.
    fake.earlier = @splat('9');
    const was = try std.fmt.allocPrint(a, "{s}; verde_browser={s}.{s}", .{ once, @as([32]u8, @splat('9')), SignInDaemon.CREDENTIAL });
    try t.expectEqualStrings(auth_mod.CLEAR_BROWSER_COOKIE, (try page.send("POST", protocol.HTTP_STATUS_PATH, was, "{}")).cookie("verde_browser").?);
    try t.expect(fake.earlier == null and fake.paired);
    fake.exchange_fails = true;
    const failing = (try page.send("POST", protocol.HTTP_REQUEST_PATH, "", "{}")).pair("verde_signin");
    const unfinished = try page.send("POST", protocol.HTTP_STATUS_PATH, failing, "{}");
    try unfinished.is("502 ", "sign_in_unfinished");
    try t.expect(unfinished.cookie("verde_session") == null);

    // Five requests in five minutes from one address, others go on.
    var crowd = page;
    crowd.client = "100.64.0.8";
    for (0..5) |_| try (try crowd.send("POST", protocol.HTTP_REQUEST_PATH, "", "{}")).is("202 ", "");
    try (try crowd.send("POST", protocol.HTTP_REQUEST_PATH, "", "{}")).is("429 ", "sign_in_rate_limited");
}

test "an approval request names the person Tailscale Serve identified" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "test-only-gateway-token-01234567890123456789", .flags = .{ .permissions = .fromMode(0o600) } });
    const socket_path = try std.fmt.allocPrint(a, "/tmp/verde-web-test-{x}.sock", .{std.mem.readInt(u64, tmp.sub_path[0..8], .little)});
    std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    const daemon_address = try std.Io.net.UnixAddress.init(socket_path);
    var fake: TestDaemon = .{ .listener = try daemon_address.listen(io, .{}) };
    defer fake.listener.deinit(io);
    defer fake.group.cancel(io);
    try fake.group.concurrent(io, TestDaemon.run, .{&fake});
    const config: config_mod = .{ .sessionizer_endpoint = socket_path, .trusted_proxy_origin = "https://computer.example.ts.net" };
    var auth = try auth_mod.Service.initFromTokenFile(t.allocator, io, try tmp.dir.realPathFileAlloc(io, "token", a), .{}, .{});
    defer auth.deinit();
    var daemon = daemon_mod.Daemon.init(t.allocator, io, config);
    defer daemon.deinit();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var sender: SliceSender(PairedDevices) = .{ .allocator = t.allocator, .config = config, .daemon = &daemon, .auth = &auth, .env_map = &env, .devices = .{ .allocator = t.allocator, .daemon = &daemon, .auth = &auth } };
    var runtime: Runtime = .{ .slices = .{ .allocator = t.allocator, .sender = sender.interface(), .port = listener.socket.address.getPort() } };
    var group: std.Io.Group = .init;
    defer group.cancel(io);

    // The person's login and the label their device gave itself, which may look like a login.
    const people = [_][2][]const u8{
        .{ "jonathan@example.com", "Jonathan's new phone" },
        .{ "stranger@example.com", "jonathan@example.com" },
    };
    for (people) |person| for (0..256) |step| {
        // At first the body comes along with the head, then after it, with the label in every position.
        const json = try std.fmt.allocPrint(a, "{{\"device_label\":\"{s}\",\"access_protocol_version\":1,\"request_id\":\"{x:0>32}\"}}", .{ person[1], step });
        var body: [headless.access_protocol.MAX_PAIR_REQUEST_BODY_BYTES]u8 = @splat(' ');
        @memcpy(body[step..][0..json.len], json);
        const head = try std.fmt.allocPrint(a, "POST /auth/pair/request HTTP/1.1\r\nHost: 127.0.0.1:6783\r\nTailscale-User-Login: {s}\r\nTailscale-User-Name: Someone\r\nX-Forwarded-Proto: https\r\nX-Forwarded-Host: computer.example.ts.net\r\nX-Forwarded-For: 100.64.0.7\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: {d}\r\n", .{ person[0], body.len });
        const client = try listener.socket.address.connect(io, .{ .mode = .stream });
        defer client.close(io);
        try runtime.connection_slots.wait(io);
        try group.concurrent(io, handleConnection, .{ t.allocator, io, config, &daemon, &auth, &env, &runtime, try listener.accept(io) });
        var writer = client.writer(io, &.{});
        var buffer: [4096]u8 = undefined;
        var reader = client.reader(io, &buffer);
        try writer.interface.writeAll(head);
        if (step == 0) {
            try writer.interface.writeAll("\r\n");
        } else {
            const go = "HTTP/1.1 100 Continue\r\n\r\n";
            try writer.interface.writeAll("Expect: 100-continue\r\n\r\n");
            try t.expectEqualStrings(go, try reader.interface.take(go.len));
        }
        try writer.interface.writeAll(&body);
        const answer = try reader.interface.allocRemaining(a, .limited(4096));
        errdefer std.debug.print("{s}, step {d}: {s}\n", .{ person[0], step, answer });
        auth.pair_request_rate_limiter.deinit();
        auth.pair_request_rate_limiter = .{ .options = auth_mod.PAIR_REQUEST_RATE_LIMIT };
        try t.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 202 "));
        try t.expectEqualStrings(try std.fmt.allocPrint(a, "{s} Someone 100.64.0.7", .{person[0]}), fake.requester);
    };
}

test "a connection with a pass waits, is replaced, expires and answers HEAD as documented" {
    const t = std.testing;
    const io = t.io;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "test-only-gateway-token-01234567890123456789", .flags = .{ .permissions = .fromMode(0o600) } });
    // Relative to the socket directory limit: a short name of its own.
    const socket_path = try std.fmt.allocPrint(a, "/tmp/verde-web-test-{x}.sock", .{std.mem.readInt(u64, tmp.sub_path[0..8], .little)});
    std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    const daemon_address = try std.Io.net.UnixAddress.init(socket_path);
    var fake: TestDaemon = .{ .listener = try daemon_address.listen(io, .{}) };
    defer fake.listener.deinit(io);
    defer fake.group.cancel(io);
    try fake.group.concurrent(io, TestDaemon.run, .{&fake});

    const config: config_mod = .{ .sessionizer_endpoint = socket_path };
    var auth = try auth_mod.Service.initFromTokenFile(t.allocator, io, try std.fs.path.join(a, &.{ root, "token" }), .{}, .{});
    defer auth.deinit();
    var daemon = daemon_mod.Daemon.init(t.allocator, io, config);
    defer daemon.deinit();
    try daemon.workspace_roots.roots.append(t.allocator, try t.allocator.dupe(u8, root));
    daemon.workspace_roots.fetched_at_ms = auth_mod.nowMillis(io);
    daemon.workspace_roots.ttl_ms = std.math.maxInt(i64);
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const file = try tmp.dir.createFile(io, "app.bin", .{ .read = true });
    defer file.close(io);
    try file.setLength(io, 256 * 1024 * 1024);
    const path = try std.fmt.allocPrint(a, "{s}/app.bin", .{root});
    var tag_buffer: [128]u8 = undefined;
    const tag = file_response.entityTag(&tag_buffer, try file.stat(io));
    const pass = try auth.pair_credentials.issueFilePass(io, &@as([32]u8, @splat('a')), path, tag, auth_mod.bootMillis(io));

    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var sender: SliceSender(PairedDevices) = .{ .allocator = t.allocator, .config = config, .daemon = &daemon, .auth = &auth, .env_map = &env, .devices = .{ .allocator = t.allocator, .daemon = &daemon, .auth = &auth } };
    var runtime: Runtime = .{ .slices = .{ .allocator = t.allocator, .sender = sender.interface(), .port = listener.socket.address.getPort() } };
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, slice_queue.Queue.run, .{ &runtime.slices, io });

    const Phone = struct {
        arena: std.mem.Allocator,
        listener: *std.Io.net.Server,
        group: *std.Io.Group,
        context: struct { config_mod, *daemon_mod.Daemon, *auth_mod.Service, *const std.process.Environ.Map, *Runtime },
        path: []const u8,
        pass: []const u8,

        /// Sends one request through `handleConnection`, like `serve` does.
        fn ask(self: @This(), method: []const u8, query: []const u8) !std.Io.net.Stream {
            const client = try self.listener.socket.address.connect(io, .{ .mode = .stream });
            errdefer client.close(io);
            const config_, const daemon_, const auth_, const env_, const runtime_ = self.context;
            try runtime_.connection_slots.wait(io);
            try self.group.concurrent(io, handleConnection, .{ t.allocator, io, config_, daemon_, auth_, env_, runtime_, try self.listener.accept(io) });
            var writer = client.writer(io, &.{});
            try writer.interface.writeAll(try std.fmt.allocPrint(self.arena, "{s} /api/file?path={s}{s} HTTP/1.1\r\nHost: 127.0.0.1:6783\r\n{s}: {s}\r\n\r\n", .{ method, self.path, query, FILE_PASS_HEADER, self.pass }));
            return client;
        }

        fn silent(client: std.Io.net.Stream, timeout_ms: i32) !bool {
            var polled = [_]std.posix.pollfd{.{ .fd = client.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            return try std.posix.poll(&polled, timeout_ms) == 0;
        }

        /// The headers and the first `len` bytes after them.
        fn answer(self: @This(), client: std.Io.net.Stream, len: usize) ![]const u8 {
            var buffer: [4096]u8 = undefined;
            var reader = client.reader(io, &buffer);
            var got: std.ArrayList(u8) = .empty;
            while (true) {
                if (std.mem.indexOf(u8, got.items, "\r\n\r\n")) |end| if (got.items.len >= end + 4 + len) return got.items;
                if (reader.interface.bufferedLen() == 0 and try silent(client, 10_000)) return error.NoAnswer;
                try got.append(self.arena, try reader.interface.takeByte());
            }
        }

        fn ended(client: std.Io.net.Stream) !bool {
            var buffer: [1]u8 = undefined;
            var reader = client.reader(io, &buffer);
            if (try silent(client, 10_000)) return false;
            return if (reader.interface.takeByte()) |_| false else |_| true;
        }

        fn waiting(self: @This(), count: usize) !void {
            const queue = &self.context[4].slices;
            const deadline = auth_mod.nowMillis(io) + 10_000;
            while (true) {
                {
                    try queue.mutex.lock(io);
                    defer queue.mutex.unlock(io);
                    var found: usize = 0;
                    for (queue.places.items) |place| found += @intFromBool(place.state == .waiting);
                    if (found == count) return;
                }
                if (auth_mod.nowMillis(io) > deadline) return error.NotWaiting;
                try std.Io.sleep(io, .fromMilliseconds(2), .awake);
            }
        }
    };
    const phone: Phone = .{ .arena = a, .listener = &listener, .group = &group, .context = .{ config, &daemon, &auth, &env, &runtime }, .path = path, .pass = &pass };

    // Under way until the client leaves.
    const first = try phone.ask("GET", "&from=8&to=268435456");
    var first_open = true;
    defer if (first_open) first.close(io);
    try t.expect(std.mem.indexOf(u8, try phone.answer(first, 0), "200 OK") != null);
    // HEAD is answered meanwhile, and its connection stays usable.
    const head = try phone.ask("HEAD", "&from=0&to=4");
    defer head.close(io);
    const described = try phone.answer(head, 0);
    try t.expect(std.mem.indexOf(u8, described, "200 OK") != null and std.mem.indexOf(u8, described, "x-verde-slice: 0-4/") != null);
    try t.expect(std.mem.indexOf(u8, described, "connection: close") == null);
    // A waiting request holds no connection slot, and its connection stays open.
    const old = try phone.ask("GET", "&from=0&to=4");
    defer old.close(io);
    try phone.waiting(1);
    try t.expect(try Phone.silent(old, 100));
    try t.expectEqual(MAX_CONNECTIONS - 1, runtime.connection_slots.permits);
    // Asked for again: the old request is answered before its connection ends.
    const new = try phone.ask("GET", "&from=0&to=4");
    defer new.close(io);
    const lost = "{\"ok\":false,\"error\":\"slice_replaced\"}";
    const refused = try phone.answer(old, lost.len);
    try t.expect(std.mem.indexOf(u8, refused, "503 Service Unavailable") != null and std.mem.endsWith(u8, refused, lost));
    try t.expect(try Phone.ended(old));
    // Asked for again while the daemon is still being asked at its turn: the same.
    fake.held_check = fake.checks.load(.monotonic) + 1;
    first.close(io);
    first_open = false;
    try fake.holding.wait(io);
    const newest = try phone.ask("GET", "&from=0&to=4");
    defer newest.close(io);
    try t.expect(std.mem.endsWith(u8, try phone.answer(newest, 4), "\r\n\r\n\x00\x00\x00\x00"));
    fake.release.set(io);
    const refused_late = try phone.answer(new, lost.len);
    try t.expect(std.mem.indexOf(u8, refused_late, "503 Service Unavailable") != null and std.mem.endsWith(u8, refused_late, lost));
    try t.expect(try Phone.ended(new) and try Phone.ended(newest));
    // The pass runs out during the wait.
    const long = try phone.ask("GET", "&from=8&to=268435456");
    var long_open = true;
    defer if (long_open) long.close(io);
    _ = try phone.answer(long, 0);
    const late = try phone.ask("GET", "&from=0&to=4");
    defer late.close(io);
    try phone.waiting(1);
    {
        try auth.pair_credentials.mutex.lock(io);
        defer auth.pair_credentials.mutex.unlock(io);
        for (&auth.pair_credentials.file_passes) |*entry| if (entry.active) {
            entry.deadline_ms = auth_mod.bootMillis(io);
        };
    }
    long.close(io);
    long_open = false;
    try t.expect(std.mem.indexOf(u8, try phone.answer(late, 0), "401 Unauthorized") != null);
}

test "a download whose client stops reading gives its connection back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    try t.expect(savesFile(splitTarget("/api/file?download=1&path=/w/a.apk")));
    try t.expect(savesFile(splitTarget(ATTACHED_VIDEO_PATH ++ "?download=1&id=x")));
    try t.expect(!savesFile(splitTarget("/api/file?path=/w/film.mp4")));
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var served = try listener.accept(io);
    defer served.close(io);
    limitStalledWrites(served, 500);
    var buffer: [4096]u8 = undefined;
    var writer = served.writer(io, &buffer);
    const chunk: [64 * 1024]u8 = @splat('x');
    // Without the limit this blocks for good once both socket buffers are full.
    const start = auth_mod.nowMillis(io);
    const result: anyerror!void = while (true) writer.interface.writeAll(&chunk) catch |err| break err;
    try t.expectError(error.WriteFailed, result);
    try t.expect(auth_mod.nowMillis(io) - start >= 400);
}

test "attached video route serves only stored video bytes by id" {
    const t = std.testing;
    const io = t.io;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store = headless.attachment_protocol.ATTACHMENT_STORE_DIR_NAME;
    const clip = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const page = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const link = "cccccccccccccccccccccccccccccccc";
    const bytes = "\x00\x00\x00\x18ftypisom0123456789";
    try tmp.dir.createDirPath(io, store);
    try tmp.dir.writeFile(io, .{ .sub_path = store ++ "/" ++ clip, .data = bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = store ++ "/" ++ page, .data = "<html>not a video</html>" });
    try tmp.dir.writeFile(io, .{ .sub_path = clip, .data = bytes });
    try tmp.dir.symLink(io, clip, store ++ "/" ++ link, .{});
    const Case = struct { method: []const u8 = "GET", id: []const u8, path: ?[]const u8, range: []const u8 = "", download: bool = false, status: []const u8, header: []const u8 = "", body: []const u8 };
    const missing = "{\"ok\":false,\"error\":\"attachment_not_found\"}";
    for ([_]Case{
        .{ .id = clip, .path = store ++ "/" ++ clip, .status = "200 OK", .header = "content-type: video/mp4\r\n", .body = bytes },
        .{ .id = clip, .path = store ++ "/" ++ clip, .range = "Range: bytes=12-14\r\n", .status = "206 Partial Content", .header = "content-range: bytes 12-14/22\r\n", .body = "012" },
        .{ .id = clip, .path = store ++ "/" ++ clip, .range = "Range: bytes=99-\r\n", .status = "416 Range Not Satisfiable", .body = "invalid_range\n" },
        .{ .id = clip, .path = store ++ "/" ++ clip, .method = "HEAD", .status = "200 OK", .header = "content-length: 22\r\n", .body = "" },
        .{ .id = clip, .path = store ++ "/" ++ clip, .download = true, .status = "200 OK", .header = "content-disposition: attachment; filename=\"My trip.mp4\"\r\n", .body = bytes },
        // Refused by the daemon (another chat's id), not a video, a symlink,
        // a name that is not the id, and a file outside the store.
        .{ .id = clip, .path = null, .status = "404 Not Found", .body = missing },
        .{ .id = page, .path = store ++ "/" ++ page, .status = "404 Not Found", .body = missing },
        .{ .id = link, .path = store ++ "/" ++ link, .status = "404 Not Found", .body = missing },
        .{ .id = page, .path = store ++ "/" ++ clip, .status = "404 Not Found", .body = missing },
        .{ .id = clip, .path = clip, .status = "404 Not Found", .body = missing },
    }) |case| {
        const reply = if (case.path) |relative|
            try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"path\":\"{s}/{s}\",\"mime\":\"text/html\",\"name\":\"My trip.mp4\"}}}}", .{ root, relative })
        else
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":\"resource_not_found\",\"message\":\"video not found\"}}";
        const wire = try std.fmt.allocPrint(arena, "{s} {s} HTTP/1.1\r\nHost: localhost\r\n{s}\r\n", .{ case.method, ATTACHED_VIDEO_PATH, case.range });
        var input = std.Io.Reader.fixed(wire);
        var output: std.Io.Writer.Allocating = .init(arena);
        var server = std.http.Server.init(&input, &output.writer);
        var request = try server.receiveHead();
        try respondAttachedVideo(arena, io, case.id, reply, case.download, &request);
        const response = output.written();
        try t.expect(std.mem.indexOf(u8, response, case.status) != null);
        try t.expect(std.mem.indexOf(u8, response, case.header) != null);
        try t.expect(std.mem.indexOf(u8, response, "x-content-type-options: nosniff\r\n") != null);
        try t.expectEqualStrings(case.body, response[std.mem.indexOf(u8, response, "\r\n\r\n").? + 4 ..]);
    }
    // The host-path lookup never crosses the generic RPC forwarders.
    try t.expect(blockedRpcMethod(headless.attachment_protocol.METHOD_CHAT_ATTACHMENT_VIDEO));
    try t.expect(browserBlockedRpcMethod("chat.turn.allow_rest"));
    try t.expect(!browserBlockedRpcMethod("chat.turn.ask_again"));
    try t.expect(!blockedRpcMethod("chat.turn.allow_rest"));
    try t.expect(!blockedRpcMethod("chat.turn.ask_again"));
    const all = try headless.access_protocol.scopeMask(&headless.access_protocol.DEFAULT_SCOPE_NAMES);
    try t.expectEqual(PairedRpcPolicy.forbidden, pairedRpcPolicy(headless.attachment_protocol.METHOD_CHAT_ATTACHMENT_VIDEO, all));
}

test "daemonUnavailableResponseAlloc preserves the JSON-RPC request id" {
    const encoded = try daemonUnavailableResponseAlloc(std.testing.allocator, 42);
    defer std.testing.allocator.free(encoded);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 42), parsed.value.object.get("id").?.integer);
    try std.testing.expectEqualStrings("unavailable", parsed.value.object.get("error").?.object.get("code").?.string);
}
