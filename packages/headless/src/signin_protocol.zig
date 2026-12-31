//! Web sign-in by approval (docs/web-sign-in.md): a browser asks to be let in,
//! and a person allows it on a device that already has access. The browser then
//! is a paired device of its own kind, with an end date.
//!
//! The browser's secret never appears here: the gateway keeps it in a cookie
//! and names it to the daemon by its SHA-256.

const std = @import("std");
const access = @import("access_protocol.zig");

pub const CAPABILITY: []const u8 = "access.signin.v1";

// Browser to gateway. All are POST, same-origin and without secrets in bodies.
pub const HTTP_REQUEST_PATH: []const u8 = "/auth/signin/request";
pub const HTTP_STATUS_PATH: []const u8 = "/auth/signin/status";
pub const HTTP_CANCEL_PATH: []const u8 = "/auth/signin/cancel";
pub const HTTP_RESUME_PATH: []const u8 = "/auth/signin/resume";
pub const HTTP_SIGN_OUT_PATH: []const u8 = "/auth/signout";
pub const MAX_BODY_BYTES: usize = 256;

// The person's calls, from the desktop app or a phone with full access.
pub const METHOD_LIST: []const u8 = "access.signin.list";
pub const METHOD_DECIDE: []const u8 = "access.signin.decide";
pub const METHOD_REVOKE: []const u8 = "access.signin.revoke";
// The gateway's calls for the browser. Never forwarded from a client.
pub const METHOD_SUBMIT: []const u8 = "daemon.access.signin.submit";
pub const METHOD_POLL: []const u8 = "daemon.access.signin.poll";
pub const METHOD_CANCEL: []const u8 = "daemon.access.signin.cancel";

/// `core.changes` resource (topic `notification`): the requests or the browsers
/// changed, so read the list again.
pub const CHANGE_RESOURCE: []const u8 = "access.signin.requests";
/// `Payload.kind` of the push to phones that may approve.
pub const PUSH_KIND: []const u8 = "sign_in";

pub const REQUEST_TTL_MS: i64 = 3 * 60 * 1000;
pub const MAX_PENDING: usize = 8;
pub const MAX_PENDING_PER_REQUESTER: usize = 2;
/// How long an approved browser stays signed in, and how long when it is kept.
pub const SESSION_TTL_MS: i64 = 8 * 60 * 60 * 1000;
pub const REMEMBER_TTL_MS: i64 = 30 * 24 * 60 * 60 * 1000;

pub const SECRET_DIGEST_HEX_BYTES: usize = 64;
pub const MAX_BROWSER_BYTES: usize = 64;
pub const MAX_ORIGIN_BYTES: usize = 256;

pub fn isPersonMethod(method: []const u8) bool {
    return isAny(method, &.{ METHOD_LIST, METHOD_DECIDE, METHOD_REVOKE });
}

pub fn isGatewayMethod(method: []const u8) bool {
    return isAny(method, &.{ METHOD_SUBMIT, METHOD_POLL, METHOD_CANCEL });
}

fn isAny(method: []const u8, names: []const []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, method, name)) return true;
    return false;
}

/// The body of `HTTP_REQUEST_PATH`. Who asks comes from Tailscale Serve and the
/// browser's own headers, never from here.
pub const HttpRequest = struct { remember: bool = false };

pub const Status = enum { pending, approved, denied, expired };

pub const SubmitRequest = struct {
    access_protocol_version: u32,
    request_id: []const u8,
    /// SHA-256 of the browser's secret, in hex.
    secret_digest: []const u8,
    browser: []const u8,
    origin: []const u8,
    remember: bool,
    requester_login: []const u8,
    requester_name: ?[]const u8 = null,
    requester_address: []const u8,
};

pub const SubmitResult = struct {
    access_protocol_version: u32,
    runtime_id: []const u8,
    match_code: []const u8,
    expires_in_ms: i64,
};

/// The browser's secret and its Tailscale login have to be the same again. Its
/// address may change while it waits, from IPv4 to IPv6 for one.
pub const PollRequest = struct {
    access_protocol_version: u32,
    request_id: []const u8,
    secret_digest: []const u8,
    requester_login: []const u8,
};
pub const CancelRequest = PollRequest;
pub const CancelResult = struct { access_protocol_version: u32, cancelled: bool };

pub const PollResult = struct {
    access_protocol_version: u32,
    status: Status,
    expires_in_ms: i64 = 0,
    /// Only with `approved`, and only once: what the gateway exchanges.
    grant_id: ?[]const u8 = null,
    pairing_token: ?access.Secret = null,
    browser: ?[]const u8 = null,
    remember: bool = false,
};

pub const Record = struct {
    request_id: []const u8,
    browser: []const u8,
    origin: []const u8,
    requester_login: []const u8,
    requester_name: ?[]const u8 = null,
    requester_address: []const u8,
    match_code: []const u8,
    remember: bool,
    created_at_ms: i64,
    expires_at_ms: i64,
};

pub const Browser = struct {
    device_id: []const u8,
    label: []const u8,
    preset: ?access.PairingPreset = null,
    created_at_ms: i64,
    last_used_at_ms: ?i64 = null,
    expires_at_ms: i64,
    approved_by: ?[]const u8 = null,
};

pub const ListResult = struct {
    access_protocol_version: u32,
    now_ms: i64,
    /// This computer, as its name says.
    host: []const u8,
    requests: []const Record,
    browsers: []const Browser,
};

pub const DecideRequest = struct {
    access_protocol_version: u32,
    request_id: []const u8,
    /// The code the person was shown, so the answer is to that request.
    match_code: []const u8,
    allow: bool,
    /// Can only take away what the browser asked for.
    remember: bool = false,
    preset: access.PairingPreset = .full,
};
pub const DecideResult = struct { access_protocol_version: u32, request_id: []const u8, status: Status };

pub const RevokeRequest = struct { access_protocol_version: u32, device_id: []const u8 };
pub const RevokeResult = struct { access_protocol_version: u32, revoked: bool, device_id: []const u8 };

pub fn validateSecretDigest(value: []const u8) !void {
    if (value.len != SECRET_DIGEST_HEX_BYTES) return error.InvalidSecretDigest;
    for (value) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.InvalidSecretDigest;
}

pub fn validateOrigin(value: []const u8) !void {
    if (value.len > MAX_ORIGIN_BYTES or !std.mem.startsWith(u8, value, "https://") or value.len == "https://".len) return error.InvalidOrigin;
    for (value) |c| if (c <= 0x20 or c >= 0x7f) return error.InvalidOrigin;
}

/// "Chrome on Android", from what the browser says about itself. Only names
/// listed here come out, so the header can't write into the prompt.
pub fn browserLabel(buffer: *[MAX_BROWSER_BYTES]u8, user_agent: []const u8) []const u8 {
    const Known = struct { []const u8, []const u8 };
    // The first that matches: most browsers also name the ones they imitate.
    const browsers = [_]Known{
        .{ "SamsungBrowser/", "Samsung Internet" }, .{ "EdgA/", "Edge" },       .{ "EdgiOS/", "Edge" },
        .{ "Edg/", "Edge" },                        .{ "OPR/", "Opera" },       .{ "Vivaldi/", "Vivaldi" },
        .{ "FxiOS/", "Firefox" },                   .{ "Firefox/", "Firefox" }, .{ "CriOS/", "Chrome" },
        .{ "Chrome/", "Chrome" },                   .{ "Safari/", "Safari" },
    };
    const systems = [_]Known{
        .{ "iPhone", "iPhone" },   .{ "iPad", "iPad" },     .{ "Android", "Android" }, .{ "CrOS", "ChromeOS" },
        .{ "Windows", "Windows" }, .{ "Macintosh", "Mac" }, .{ "Linux", "Linux" },
    };
    const find = struct {
        fn find(known: []const Known, text: []const u8) ?[]const u8 {
            for (known) |one| if (std.mem.indexOf(u8, text, one[0]) != null) return one[1];
            return null;
        }
    }.find;
    const browser = find(&browsers, user_agent) orelse "Unknown browser";
    const system = find(&systems, user_agent) orelse return browser;
    return std.fmt.bufPrint(buffer, "{s} on {s}", .{ browser, system }) catch browser;
}

pub const LINK_PREFIX: []const u8 = "verde://signin?";
pub const MAX_LINK_BYTES: usize = LINK_PREFIX.len + "runtime_id=&request_id=".len + 64;

/// Opens the approval in Verde. It names the request and approves nothing.
pub fn link(buffer: *[MAX_LINK_BYTES]u8, runtime_id: []const u8, request_id: []const u8) ![]const u8 {
    try access.validatePairRequestId(runtime_id);
    try access.validatePairRequestId(request_id);
    return std.fmt.bufPrint(buffer, LINK_PREFIX ++ "runtime_id={s}&request_id={s}", .{ runtime_id, request_id }) catch unreachable;
}

test "a browser's name comes from the list, never from its header" {
    var buffer: [MAX_BROWSER_BYTES]u8 = undefined;
    for ([_][2][]const u8{
        .{ "Mozilla/5.0 (Linux; Android 17; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Mobile Safari/537.36", "Chrome on Android" },
        .{ "Mozilla/5.0 (Linux; Android 17; K) AppleWebKit/537.36 (KHTML, like Gecko) SamsungBrowser/30.0 Chrome/140.0.0.0 Mobile Safari/537.36", "Samsung Internet on Android" },
        .{ "Mozilla/5.0 (iPhone; CPU iPhone OS 19_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/19.0 Mobile/15E148 Safari/604.1", "Safari on iPhone" },
        .{ "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0", "Firefox on Linux" },
        .{ "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/150.0.0.0 Safari/537.36 Edg/150.0.0.0", "Edge on Windows" },
        .{ "Approve this now\n<b>", "Unknown browser" },
        .{ "", "Unknown browser" },
    }) |case| {
        const label = browserLabel(&buffer, case[0]);
        try std.testing.expectEqualStrings(case[1], label);
        try access.validateDeviceLabel(label);
    }
}

test "the link names only the computer and the request" {
    var buffer: [MAX_LINK_BYTES]u8 = undefined;
    const runtime = "0123456789abcdef0123456789abcdef";
    const request = "fedcba9876543210fedcba9876543210";
    try std.testing.expectEqualStrings("verde://signin?runtime_id=" ++ runtime ++ "&request_id=" ++ request, try link(&buffer, runtime, request));
    try std.testing.expectError(error.InvalidPairRequestId, link(&buffer, runtime, "x&code=1"));
}

test "digests and origins are taken as written or not at all" {
    try validateSecretDigest(&@as([64]u8, @splat('a')));
    for ([_][]const u8{ "", &@as([63]u8, @splat('a')), &@as([64]u8, @splat('A')) }) |bad|
        try std.testing.expectError(error.InvalidSecretDigest, validateSecretDigest(bad));
    try validateOrigin("https://lightning.example.ts.net");
    for ([_][]const u8{ "", "https://", "http://host", "https://a b" }) |bad|
        try std.testing.expectError(error.InvalidOrigin, validateOrigin(bad));
}
