//! Web sign-in by approval, the gateway's side (docs/web-sign-in.md).
//!
//! The browser's secrets stay in `HttpOnly` cookies: no body, link or log names
//! one. The gateway exchanges what a person approved, so the page's script never
//! holds a credential either.

const std = @import("std");
const headless = @import("headless");
const auth_mod = @import("auth.zig");
const daemon_mod = @import("daemon.zig");
const file_response = @import("file_response.zig");
const http = @import("http.zig");

const access = headless.access_protocol;
const protocol = headless.signin_protocol;
const log = std.log.scoped(.web_signin);

const PAGE = @embedFile("login/page.html");
pub const LOGIN_JS = @embedFile("login/page.js");
/// Offers approval first. Only for a browser that can ask for it.
pub const APPROVAL_HTML = pageFor("yes");
pub const TOKEN_HTML = pageFor("no");

fn pageFor(comptime approval: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        const mark = "@APPROVAL@";
        const at = std.mem.indexOf(u8, PAGE, mark).?;
        return PAGE[0..at] ++ approval ++ PAGE[at + mark.len ..];
    }
}

pub const Route = enum { request, status, cancel, @"resume", sign_out };

pub fn routeFor(path: []const u8) ?Route {
    const routes = [_]struct { []const u8, Route }{
        .{ protocol.HTTP_REQUEST_PATH, .request },
        .{ protocol.HTTP_STATUS_PATH, .status },
        .{ protocol.HTTP_CANCEL_PATH, .cancel },
        .{ protocol.HTTP_RESUME_PATH, .@"resume" },
        .{ protocol.HTTP_SIGN_OUT_PATH, .sign_out },
    };
    for (routes) |route| if (std.mem.eql(u8, path, route[0])) return route[1];
    return null;
}

const Answer = struct { std.http.Status, []const u8 };
const UNAVAILABLE: Answer = .{ .service_unavailable, "{\"ok\":false,\"error\":\"daemon_unavailable\"}" };
const RATE_LIMITED: Answer = .{ .too_many_requests, "{\"ok\":false,\"error\":\"sign_in_rate_limited\"}" };
const UNKNOWN: Answer = .{ .not_found, "{\"ok\":false,\"error\":\"unknown_sign_in\"}" };
/// Approved, but the browser got no session. It has to ask again.
const UNFINISHED: Answer = .{ .bad_gateway, "{\"ok\":false,\"error\":\"sign_in_unfinished\"}" };

/// One request of one browser.
pub const Browser = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon: *daemon_mod.Daemon,
    auth: *auth_mod.Service,
    client_key: []const u8,
    request: *std.http.Server.Request,

    pub fn handle(self: Browser, route: Route, requester: http.TailscaleRequester, origin: []const u8) !void {
        return switch (route) {
            .request => self.ask(requester, origin),
            .status => self.status(requester),
            .cancel => self.cancel(requester),
            .@"resume" => self.@"resume"(),
            .sign_out => unreachable,
        };
    }

    /// Queue a sign-in for a person to approve.
    fn ask(self: Browser, requester: http.TailscaleRequester, origin: []const u8) !void {
        const now_ms = auth_mod.nowMillis(self.io);
        if (try self.auth.sign_in_rate_limiter.preflight(self.io, self.client_key, now_ms) == .rate_limited) return self.respond(RATE_LIMITED, &.{});
        if (!http.contentTypeIsJson(http.requestContentType(self.request))) return self.respond(.{ .unsupported_media_type, "{\"ok\":false,\"error\":\"expected_json\"}" }, &.{});
        const invalid: Answer = .{ .bad_request, "{\"ok\":false,\"error\":\"invalid_sign_in\"}" };
        // The headers can only be searched until the body is read.
        const old = self.cookie(auth_mod.SIGN_IN_COOKIE_NAME);
        var label_buffer: [protocol.MAX_BROWSER_BYTES]u8 = undefined;
        const label = protocol.browserLabel(&label_buffer, switch (http.uniqueHeaderValue(self.request, "user-agent")) {
            .value => |value| value,
            else => "",
        });
        const body = http.readBoundedSecretBody(self.allocator, self.request, protocol.MAX_BODY_BYTES) catch |err| switch (err) {
            error.AccessBodyTooLarge => {
                self.request.head.keep_alive = false;
                return self.respond(invalid, &.{});
            },
            else => return err,
        };
        defer self.allocator.free(body);
        const parsed = std.json.parseFromSlice(protocol.HttpRequest, self.allocator, body, .{}) catch return self.respond(invalid, &.{});
        defer parsed.deinit();
        _ = try self.auth.sign_in_rate_limiter.recordAttempt(self.io, self.client_key, false, now_ms);
        // This browser asks again: what it asked before is over.
        if (old) |request| self.withdraw(requester, request);

        var random: [16 + 32]u8 = undefined;
        defer std.crypto.secureZero(u8, &random);
        try std.Io.randomSecure(self.io, &random);
        const request_id = std.fmt.bytesToHex(random[0..16].*, .lower);
        var secret = std.fmt.bytesToHex(random[16..].*, .lower);
        defer std.crypto.secureZero(u8, &secret);
        const answer = http.callMethodTargetedAfterBootstrap(self.allocator, self.daemon, protocol.METHOD_SUBMIT, protocol.SubmitRequest{
            .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
            .request_id = &request_id,
            .secret_digest = &auth_mod.secretDigestHex(&secret),
            .browser = label,
            .origin = origin,
            .remember = parsed.value.remember,
            .requester_login = requester.login,
            .requester_name = requester.name,
            .requester_address = self.client_key,
        }) catch return self.respond(UNAVAILABLE, &.{});
        defer self.allocator.free(answer.json);
        var envelope = headless.parseResponse(self.allocator, answer.json) catch return self.respond(UNAVAILABLE, &.{});
        defer envelope.deinit();
        const result = envelope.response.result orelse return self.respond(submitError(http.rpcErrorCode(envelope.response.err) orelse ""), &.{});
        const submitted = std.json.parseFromValue(protocol.SubmitResult, self.allocator, result, .{ .ignore_unknown_fields = true }) catch return self.respond(UNAVAILABLE, &.{});
        defer submitted.deinit();

        var link_buffer: [protocol.MAX_LINK_BYTES]u8 = undefined;
        const link = protocol.link(&link_buffer, submitted.value.runtime_id, &request_id) catch return self.respond(UNAVAILABLE, &.{});
        const code = try headless.qr.encodeBytes(link, .{});
        const path = try qrPathAlloc(self.allocator, &code);
        defer self.allocator.free(path);
        const out = try std.json.Stringify.valueAlloc(self.allocator, .{
            .ok = true,
            .match_code = submitted.value.match_code,
            .expires_in_ms = submitted.value.expires_in_ms,
            .link = link,
            .qr = .{ .size = code.size, .path = path },
        }, .{});
        defer self.allocator.free(out);
        var cookie_buffer: [256]u8 = undefined;
        defer std.crypto.secureZero(u8, &cookie_buffer);
        const waiting = try auth_mod.formatSignInCookie(&cookie_buffer, .{ .id = &request_id, .secret = &secret }, @divFloor(protocol.REQUEST_TTL_MS + access.PAIR_REQUEST_GRANT_TTL_SECONDS * 1000, 1000));
        try self.respond(.{ .accepted, out }, &.{waiting});
    }

    /// The person's answer. After a yes the browser is signed in with this response.
    fn status(self: Browser, requester: http.TailscaleRequester) !void {
        const now_ms = auth_mod.nowMillis(self.io);
        if (try self.missesLimited(now_ms)) return self.respond(RATE_LIMITED, &.{});
        const mine = self.cookie(auth_mod.SIGN_IN_COOKIE_NAME) orelse return self.respond(UNKNOWN, &.{});
        const over = &.{auth_mod.CLEAR_SIGN_IN_COOKIE};
        const answer = http.callMethodTargetedAfterBootstrap(self.allocator, self.daemon, protocol.METHOD_POLL, pollRequest(requester, mine, &auth_mod.secretDigestHex(mine.secret))) catch return self.respond(UNAVAILABLE, &.{});
        defer {
            std.crypto.secureZero(u8, answer.json);
            self.allocator.free(answer.json);
        }
        var envelope = headless.parseResponse(self.allocator, answer.json) catch return self.respond(UNAVAILABLE, &.{});
        defer envelope.deinit();
        const result = envelope.response.result orelse {
            if (!std.mem.eql(u8, http.rpcErrorCode(envelope.response.err) orelse "", "unknown_sign_in")) return self.respond(UNAVAILABLE, &.{});
            _ = try self.auth.sign_in_miss_rate_limiter.recordAttempt(self.io, self.client_key, false, now_ms);
            return self.respond(UNKNOWN, over);
        };
        defer http.eraseJsonStringField(result, "pairing_token");
        const polled = std.json.parseFromValue(protocol.PollResult, self.allocator, result, .{ .ignore_unknown_fields = true }) catch return self.respond(UNAVAILABLE, &.{});
        defer polled.deinit();
        switch (polled.value.status) {
            .pending => {
                var buffer: [96]u8 = undefined;
                try self.respond(.{ .ok, try std.fmt.bufPrint(&buffer, "{{\"ok\":true,\"status\":\"pending\",\"expires_in_ms\":{d}}}", .{polled.value.expires_in_ms}) }, &.{});
            },
            .denied => try self.respond(.{ .ok, "{\"ok\":true,\"status\":\"denied\"}" }, over),
            .expired => try self.respond(.{ .ok, "{\"ok\":true,\"status\":\"expired\"}" }, over),
            .approved => self.enter(polled.value) catch |err| {
                // Nothing more can be said on a broken connection.
                if (err == error.Canceled or err == error.WriteFailed) return err;
                log.warn("approved sign-in not finished: {s}", .{@errorName(err)});
                try self.respond(UNFINISHED, over);
            },
        }
    }

    /// Turn what was approved into this browser's device and session. Every error
    /// leaves neither.
    fn enter(self: Browser, approved: protocol.PollResult) !void {
        const grant_id = approved.grant_id orelse return error.InvalidApproval;
        const token = approved.pairing_token orelse return error.InvalidApproval;
        const answer = try http.callPairingExchangeTargetedAfterBootstrap(self.allocator, self.daemon, .{
            .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
            .grant_id = grant_id,
            .pairing_token = token,
            .device_label = approved.browser orelse return error.InvalidApproval,
        });
        defer {
            std.crypto.secureZero(u8, answer.json);
            self.allocator.free(answer.json);
        }
        var envelope = try headless.parseResponse(self.allocator, answer.json);
        defer envelope.deinit();
        const result = envelope.response.result orelse return error.ExchangeRefused;
        defer http.eraseJsonStringField(result, "device_credential");
        const exchanged = try std.json.parseFromValue(access.PairingGrantExchangeResult, self.allocator, result, .{ .ignore_unknown_fields = true });
        defer exchanged.deinit();
        try access.validateDeviceId(exchanged.value.device_id);
        const device_id = exchanged.value.device_id[0..32];
        errdefer {
            self.auth.clearDevice(self.io, device_id) catch {};
            if (!self.endDevice(device_id)) log.warn("a browser that got no session stays a device until it expires or is removed", .{});
        }
        try access.validateSecret(exchanged.value.device_credential.reveal());
        var session = try self.auth.sessions.createForBrowser(self.io, device_id, try access.scopeMask(exchanged.value.scopes), auth_mod.nowMillis(self.io));
        defer session.clear();
        var session_buffer: [256]u8 = undefined;
        defer std.crypto.secureZero(u8, &session_buffer);
        var kept_buffer: [256]u8 = undefined;
        defer std.crypto.secureZero(u8, &kept_buffer);
        const session_cookie = try auth_mod.formatSessionCookie(&session_buffer, &session, true);
        const kept = if (approved.remember) try auth_mod.formatBrowserCookie(&kept_buffer, .{
            .id = device_id,
            .secret = exchanged.value.device_credential.reveal()[0..auth_mod.PAIR_TOKEN_BYTES],
        }, @divExact(protocol.REMEMBER_TTL_MS, 1000)) else auth_mod.CLEAR_BROWSER_COOKIE;
        self.endEarlier(device_id);
        try self.respond(.{ .ok, "{\"ok\":true,\"status\":\"approved\"}" }, &.{ session_cookie, kept, auth_mod.CLEAR_SIGN_IN_COOKIE });
    }

    /// What this browser's cookies were before: they are about to be replaced, and
    /// nobody could sign it out any more.
    fn endEarlier(self: Browser, now: *const [32]u8) void {
        _ = self.endSession() catch {};
        const kept = self.cookie(auth_mod.BROWSER_COOKIE_NAME) orelse return;
        if (std.mem.eql(u8, kept.id, now)) return;
        if (self.keptScopes(kept)) |_| _ = self.endDevice(kept.id) else |_| {}
    }

    fn cancel(self: Browser, requester: http.TailscaleRequester) !void {
        if (try self.missesLimited(auth_mod.nowMillis(self.io))) return self.respond(RATE_LIMITED, &.{});
        if (self.cookie(auth_mod.SIGN_IN_COOKIE_NAME)) |mine| self.withdraw(requester, mine);
        try self.respond(.{ .ok, "{\"ok\":true}" }, &.{auth_mod.CLEAR_SIGN_IN_COOKIE});
    }

    /// A new session for a browser that was kept signed in.
    fn @"resume"(self: Browser) !void {
        const now_ms = auth_mod.nowMillis(self.io);
        const no = "{\"ok\":true,\"signed_in\":false}";
        const kept = self.cookie(auth_mod.BROWSER_COOKIE_NAME) orelse return self.respond(.{ .ok, no }, &.{});
        if (try self.missesLimited(now_ms)) return self.respond(RATE_LIMITED, &.{});
        const scope_mask = self.keptScopes(kept) catch |err| switch (err) {
            error.Rejected => {
                _ = try self.auth.sign_in_miss_rate_limiter.recordAttempt(self.io, self.client_key, false, now_ms);
                return self.respond(.{ .ok, no }, &.{auth_mod.CLEAR_BROWSER_COOKIE});
            },
            error.Unavailable => return self.respond(UNAVAILABLE, &.{}),
        };
        var session = self.auth.sessions.createForBrowser(self.io, kept.id, scope_mask, now_ms) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            return self.respond(.{ .service_unavailable, "{\"ok\":false,\"error\":\"session_capacity\"}" }, &.{});
        };
        defer session.clear();
        var buffer: [256]u8 = undefined;
        defer std.crypto.secureZero(u8, &buffer);
        try self.respond(.{ .ok, "{\"ok\":true,\"signed_in\":true}" }, &.{try auth_mod.formatSessionCookie(&buffer, &session, true)});
    }

    /// Sign this browser out. An approved one loses its access altogether; when
    /// that can't be done now it stays signed in, and says so.
    pub fn signOut(self: Browser) !void {
        // What needs the daemon comes first: a host token's session must not end
        // when the rest can't. Only who holds the credential ends the device, and
        // the session may be over already.
        if (self.cookie(auth_mod.BROWSER_COOKIE_NAME)) |kept| {
            if (try self.missesLimited(auth_mod.nowMillis(self.io))) return self.respond(RATE_LIMITED, &.{});
            const ended = if (self.keptScopes(kept)) |_| self.endDevice(kept.id) else |err| err == error.Rejected;
            if (!ended) return self.respond(UNAVAILABLE, &.{});
        }
        if (!try self.endSession()) return self.respond(UNAVAILABLE, &.{});
        var buffer: [128]u8 = undefined;
        try self.respond(.{ .ok, "{\"ok\":true}" }, &.{ try auth_mod.formatClearSessionCookie(&buffer), auth_mod.CLEAR_BROWSER_COOKIE });
    }

    /// False when the device behind the session couldn't be ended.
    fn endSession(self: Browser) !bool {
        const session_id = http.requestCookie(self.request, auth_mod.SESSION_COOKIE_NAME) orelse return true;
        switch (try self.auth.sessions.identify(self.io, session_id, auth_mod.nowMillis(self.io)) orelse return true) {
            .owner => _ = try self.auth.logout(self.io, session_id),
            .browser => |claims| return self.endDevice(&claims.device_id),
        }
        return true;
    }

    /// What the daemon still allows the browser that holds this credential.
    fn keptScopes(self: Browser, kept: auth_mod.CookiePair) error{ Rejected, Unavailable }!u16 {
        const answer = http.callDeviceAuthenticateTargetedAfterBootstrap(self.allocator, self.daemon, .{
            .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
            .device_id = kept.id,
            .device_credential = .{ .bytes = kept.secret },
            .requested_scopes = &.{"runtime:read"},
        }) catch return error.Unavailable;
        defer {
            std.crypto.secureZero(u8, answer.json);
            self.allocator.free(answer.json);
        }
        var envelope = headless.parseResponse(self.allocator, answer.json) catch return error.Unavailable;
        defer envelope.deinit();
        const result = envelope.response.result orelse
            return if (std.mem.eql(u8, http.rpcErrorCode(envelope.response.err) orelse "", "authentication_rejected")) error.Rejected else error.Unavailable;
        const known = std.json.parseFromValue(access.DeviceAuthorizationResult, self.allocator, result, .{ .ignore_unknown_fields = true }) catch return error.Unavailable;
        defer known.deinit();
        if (!std.mem.eql(u8, known.value.device_id, kept.id)) return error.Unavailable;
        if (known.value.kind != .browser) return error.Rejected;
        // Browsers are only ever let in with a preset.
        const preset = known.value.preset orelse return error.Rejected;
        return access.scopeMask(preset.scopes()) catch unreachable;
    }

    fn withdraw(self: Browser, requester: http.TailscaleRequester, mine: auth_mod.CookiePair) void {
        const answer = http.callMethodTargetedAfterBootstrap(self.allocator, self.daemon, protocol.METHOD_CANCEL, pollRequest(requester, mine, &auth_mod.secretDigestHex(mine.secret))) catch return;
        self.allocator.free(answer.json);
    }

    fn pollRequest(requester: http.TailscaleRequester, mine: auth_mod.CookiePair, digest: []const u8) protocol.PollRequest {
        return .{
            .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
            .request_id = mine.id,
            .secret_digest = digest,
            .requester_login = requester.login,
        };
    }

    /// Whether the device is gone, with all its sessions here.
    fn endDevice(self: Browser, device_id: *const [32]u8) bool {
        const answer = http.callMethodTargetedAfterBootstrap(self.allocator, self.daemon, protocol.METHOD_REVOKE, protocol.RevokeRequest{
            .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
            .device_id = device_id,
        }) catch return false;
        defer self.allocator.free(answer.json);
        var envelope = headless.parseResponse(self.allocator, answer.json) catch return false;
        defer envelope.deinit();
        if (envelope.response.result == null) return false;
        self.auth.clearDevice(self.io, device_id) catch return false;
        // The daemon closes what this can't, when the client is gone for a while.
        self.auth.paired_clients.closeDevice(self.allocator, self.io, self.daemon, device_id) catch {};
        return true;
    }

    fn missesLimited(self: Browser, now_ms: i64) !bool {
        return try self.auth.sign_in_miss_rate_limiter.preflight(self.io, self.client_key, now_ms) == .rate_limited;
    }

    fn cookie(self: Browser, name: []const u8) ?auth_mod.CookiePair {
        return auth_mod.parseCookiePair(http.requestCookie(self.request, name) orelse return null);
    }

    fn respond(self: Browser, answer: Answer, cookies: []const []const u8) !void {
        const fixed = http.BASE_SECURITY_HEADERS ++ [_]std.http.Header{
            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
        };
        var headers: [fixed.len + 3]std.http.Header = undefined;
        headers[0..fixed.len].* = fixed;
        for (cookies, headers[fixed.len..][0..cookies.len]) |value, *header| header.* = .{ .name = "set-cookie", .value = value };
        file_response.settleBody(self.request);
        try self.request.respond(answer[1], .{ .status = answer[0], .extra_headers = headers[0 .. fixed.len + cookies.len] });
    }
};

fn submitError(code: []const u8) Answer {
    if (std.mem.eql(u8, code, "too_many_sign_ins")) return .{ .too_many_requests, "{\"ok\":false,\"error\":\"too_many_sign_ins\"}" };
    if (std.mem.eql(u8, code, "sign_in_queue_full")) return .{ .service_unavailable, "{\"ok\":false,\"error\":\"sign_in_queue_full\"}" };
    // The daemon takes this from its own gateway only, which is beside it.
    if (std.mem.eql(u8, code, "access_denied")) return .{ .service_unavailable, "{\"ok\":false,\"error\":\"gateway_not_recognized\"}" };
    if (std.mem.eql(u8, code, headless.protocol.ERR_INVALID_PARAMS)) return .{ .bad_request, "{\"ok\":false,\"error\":\"invalid_sign_in\"}" };
    if (std.mem.eql(u8, code, headless.protocol.ERR_UNKNOWN_METHOD) or std.mem.eql(u8, code, "method_not_found")) return .{ .service_unavailable, "{\"ok\":false,\"error\":\"sign_in_unsupported\"}" };
    return UNAVAILABLE;
}

/// The dark modules as one SVG path, a run of them at a time.
fn qrPathAlloc(allocator: std.mem.Allocator, code: *const headless.qr.QrCode) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    for (0..code.size) |y| {
        var x: usize = 0;
        while (x < code.size) : (x += 1) {
            const from = x;
            while (code.isDark(@intCast(x), @intCast(y))) x += 1;
            if (x > from) try out.writer.print("M{d} {d}h{d}v1H{d}z", .{ from, y, x - from, from });
        }
    }
    return out.toOwnedSlice();
}

test "the QR path draws every dark module and no other" {
    const code = try headless.qr.encodeBytes("verde://signin?runtime_id=x", .{});
    const path = try qrPathAlloc(std.testing.allocator, &code);
    defer std.testing.allocator.free(path);
    var drawn: [headless.qr.MAX_SIZE][headless.qr.MAX_SIZE]bool = @splat(@splat(false));
    var runs = std.mem.tokenizeAny(u8, path, "Mz");
    while (runs.next()) |run| {
        var numbers = std.mem.tokenizeAny(u8, run, " hvH");
        const x = try std.fmt.parseInt(usize, numbers.next().?, 10);
        const y = try std.fmt.parseInt(usize, numbers.next().?, 10);
        for (0..try std.fmt.parseInt(usize, numbers.next().?, 10)) |i| drawn[y][x + i] = true;
    }
    for (0..code.size) |y| for (0..code.size) |x| try std.testing.expectEqual(code.isDark(@intCast(x), @intCast(y)), drawn[y][x]);
}

test "the login page offers approval only where it works" {
    try std.testing.expect(std.mem.indexOf(u8, APPROVAL_HTML, "data-approval=\"yes\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, TOKEN_HTML, "data-approval=\"no\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, APPROVAL_HTML, "@APPROVAL@") == null);
}
