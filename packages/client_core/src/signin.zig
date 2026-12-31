//! Browser sign-in by approval (docs/web-sign-in.md): the browsers that ask to
//! be let in to this host, and the ones that were. The core reads
//! `access.signin.list` when the connection becomes ready, when the app comes
//! back, and when the host says something changed; it drops a request when its
//! time is over. The host lets only phones approve, so the list waits until
//! `client_info` has told it that this is one.
//!
//! Nothing here answers a request by itself. Only the `signin_decide` intent
//! does, which the app sends for a person's tap, with the code that was shown.
//! A link, a push or a refresh can only make the core read the list again.
//!
//! Codes, addresses and logins stay in memory: never stored, logged or put in
//! an error.
const std = @import("std");
const h = @import("host.zig");
const link = @import("link.zig");
const client_info = @import("client_info.zig");
const headless = @import("headless");
const access = headless.access_protocol;
const protocol = headless.signin_protocol;
const clone = @import("state_clone.zig");
const rpc = h.rpc;
const p = @import("projection.zig");
const add = @import("chat_catalogs.zig").append;
const A = std.mem.Allocator;
const V = std.json.Value;
const E = h.ApiError;
const eq = h.eq;

const INTENT = "@signin";
const EXPIRY_TIMER = "signin_expiry";
/// After a failed read, when to read again.
const ASK_AGAIN_MS = 30_000;
const MAX_BROWSERS = 200;
const VERSION = access.ACCESS_PROTOCOL_VERSION;

/// One waiting browser. `expires_at_ms` is by this phone's clock.
pub const Request = struct {
    request_id: []const u8,
    /// "Chrome on Android".
    browser: []const u8,
    requester_login: []const u8,
    requester_name: ?[]const u8 = null,
    requester_address: []const u8,
    /// What the browser shows. Send it back with the answer.
    match_code: []const u8,
    /// The browser asked to be kept signed in. Only then offer it.
    remember: bool = false,
    expires_at_ms: i64,
};

/// One browser that was let in. Times are the host's, as they are dates.
pub const Browser = struct {
    device_id: []const u8,
    label: []const u8,
    /// `full`, `chat` or `monitor`; null when the host doesn't say.
    preset: ?[]const u8 = null,
    created_at_ms: i64,
    last_used_at_ms: ?i64 = null,
    expires_at_ms: i64,
    approved_by: ?[]const u8 = null,
};

/// What became of the last `signin_decide` that the host settled: `allowed`,
/// `denied`, or `gone` when it was already answered or had expired.
pub const Answer = struct { intent_id: []const u8, request_id: []const u8, outcome: []const u8 };

pub const View = struct {
    /// `loading` (also while not connected), `ready`, `failed` (see `error`; read
    /// again by itself), `denied` (this phone may not let browsers in) or
    /// `unsupported` (the host's Verde is too old).
    state: []const u8 = "loading",
    /// Show the feature. False when it is unsupported, denied or not known yet.
    available: bool = false,
    /// The computer's name, as it says.
    host: []const u8 = "",
    /// Oldest first. Prompt for them only in state `ready`.
    requests: []const Request = &.{},
    browsers: []const Browser = &.{},
    /// Requests and browsers with an answer or removal on its way.
    busy_ids: []const []const u8 = &.{},
    answer: ?Answer = null,
    @"error": ?h.LocalError = null,
};

const Held = struct { request: Request, deadline_ms: i64 };
const Op = struct { rpc_id: u64, intent_id: []const u8, target_id: []const u8, kind: enum { allow, deny, revoke } };

pub const State = struct {
    /// The pairing this belongs to; another one starts from nothing.
    device_id: []const u8 = "",
    host: []const u8 = "",
    requests: []const Held = &.{},
    browsers: []const Browser = &.{},
    /// The list was read since the connection came up or the app came back.
    fresh: bool = false,
    loaded: bool = false,
    denied: bool = false,
    /// `client_info` reports the host had taken when it refused.
    denied_reports: u32 = 0,
    unsupported: bool = false,
    answer: ?Answer = null,
    @"error": ?h.LocalError = null,
    /// The person asked to read it again (`signin_refresh`).
    asking: bool = false,
    active: bool = false,
    due: bool = false,
    ask_at: i64 = 0,
    list_id: ?u64 = null,
    ops: []const Op = &.{},
};

const tags = [_][]const u8{ "signin_refresh", "signin_decide", "signin_revoke" };
const Decide = struct { request_id: []const u8, match_code: []const u8, allow: bool, remember: bool, preset: []const u8 };
const Revoke = struct { device_id: []const u8 };

pub fn owns(tag: []const u8) bool {
    for (tags) |t| if (eq(t, tag)) return true;
    return false;
}

pub fn receiptFields(context: []const u8) ?[]const u8 {
    if (eq(context, "signin_refresh")) return "";
    if (eq(context, "signin_decide")) return "request_id match_code allow remember preset";
    if (eq(context, "signin_revoke")) return "device_id";
    return null;
}

pub fn validate(a: A, tag: []const u8, event: V) E!void {
    if (eq(tag, "signin_decide")) {
        const r = try h.decode(Decide, a, event);
        access.validatePairRequestId(r.request_id) catch return error.InvalidArgument;
        access.validateMatchCode(r.match_code) catch return error.InvalidArgument;
        if (std.meta.stringToEnum(access.PairingPreset, r.preset) == null) return error.InvalidArgument;
    } else if (eq(tag, "signin_revoke")) {
        access.validateDeviceId((try h.decode(Revoke, a, event)).device_id) catch return error.InvalidArgument;
    }
}

pub fn intent(tx: *h.Transaction, tag: []const u8, event: V) E!void {
    if (!owns(tag)) return;
    const a = tx.allocator();
    const id = try h.string(event, "intent_id");
    const s = &tx.state.signin;
    if (eq(tag, "signin_refresh")) {
        // Read now, or once connected. The view says how it went.
        s.asking = true;
        s.fresh = false;
        s.due = true;
        s.ask_at = 0;
        s.list_id = null;
        return receipt(tx, id, "succeeded", null);
    }
    if (!s.active) return receipt(tx, id, "failed", failure("offline", "Not connected. Nothing was changed."));
    if (s.denied) return receipt(tx, id, "failed", refused());
    if (eq(tag, "signin_revoke")) {
        const r = try h.decode(Revoke, a, event);
        if (busy(s, r.device_id)) return receipt(tx, id, "failed", waiting());
        const rpc_id = rpc.request(tx, "access.signin.revoke", protocol.RevokeRequest{ .access_protocol_version = VERSION, .device_id = r.device_id }, .{ .intent_id = INTENT }) catch |err| return notSent(tx, id, err);
        return started(tx, .{ .rpc_id = rpc_id, .intent_id = id, .target_id = r.device_id, .kind = .revoke });
    }
    const r = try h.decode(Decide, a, event);
    if (busy(s, r.request_id)) return receipt(tx, id, "failed", waiting());
    // One that isn't listed any more was answered elsewhere or ran out.
    const held = find(s, r.request_id) orelse return answered(tx, id, r.request_id, "gone");
    const rpc_id = rpc.request(tx, "access.signin.decide", protocol.DecideRequest{
        .access_protocol_version = VERSION,
        .request_id = r.request_id,
        // The code the person saw. The host compares it.
        .match_code = r.match_code,
        .allow = r.allow,
        .remember = r.allow and r.remember and held.request.remember,
        .preset = std.meta.stringToEnum(access.PairingPreset, r.preset).?,
    }, .{ .intent_id = INTENT }) catch |err| return notSent(tx, id, err);
    try started(tx, .{ .rpc_id = rpc_id, .intent_id = id, .target_id = r.request_id, .kind = if (r.allow) .allow else .deny });
}

/// `core.changes` named the sign-ins, or changes may have been missed.
pub fn changed(tx: *h.Transaction) void {
    const s = &tx.state.signin;
    // A phone that may not approve doesn't ask again on every change.
    if (s.denied) return;
    s.due = true;
    s.ask_at = 0;
}

pub fn isChange(topic: []const u8, resource_id: []const u8) bool {
    return eq(topic, "notification") and eq(resource_id, protocol.CHANGE_RESOURCE);
}

pub fn pump(tx: *h.Transaction) E!void {
    const credential = tx.state.auth.credential orelse {
        if (tx.state.signin.device_id.len > 0) {
            tx.state.signin = .{};
            tx.changed = true;
        }
        return discard(tx);
    };
    if (!eq(tx.state.signin.device_id, credential.device_id)) {
        tx.state.signin = .{ .device_id = credential.device_id };
        tx.changed = true;
    }
    const s = &tx.state.signin;
    const a = tx.allocator();
    for (0..tx.state.rpc.results.len) |_| {
        const result = rpc.takeResult(tx).?;
        if (!eq(result.intent_id orelse "", INTENT)) {
            try add(rpc.Result, a, &tx.state.rpc.results, result);
            continue;
        }
        if (s.list_id != null and s.list_id.? == result.id) {
            s.list_id = null;
            try listed(tx, result);
            continue;
        }
        for (s.ops, 0..) |op, i| if (op.rpc_id == result.id) {
            const rest = try a.alloc(Op, s.ops.len - 1);
            @memcpy(rest[0..i], s.ops[0..i]);
            @memcpy(rest[i..], s.ops[i + 1 ..]);
            s.ops = rest;
            try settled(tx, op, result);
            break;
        };
    }
    const active = link.ready(&tx.state) and tx.state.lifecycle == .foreground and tx.state.network_available and !link.holding(&tx.state);
    if (active and !s.active) {
        // Connected, or back in the app: what is known may be old by now, and an
        // answer still on its way was asked before.
        s.due = true;
        s.ask_at = 0;
        s.fresh = false;
        s.list_id = null;
        tx.changed = true;
    }
    s.active = active;
    // Only what reported itself as a phone may approve, so a refusal from before
    // the report says nothing about this phone.
    if (s.denied and s.denied_reports != tx.state.client_info.accepted) {
        s.denied_reports = tx.state.client_info.accepted;
        s.due = true;
        s.ask_at = 0;
    }
    try expire(tx);
    if (!active or !s.due or s.list_id != null or now(tx) < s.ask_at) return;
    if (client_info.waiting(&tx.state)) return;
    s.due = false;
    const unsupported = !advertised(&tx.state);
    if (unsupported != s.unsupported) {
        s.unsupported = unsupported;
        tx.changed = true;
    }
    if (unsupported) return;
    if (!scoped(credential.scopes)) return hide(tx);
    s.list_id = rpc.request(tx, "access.signin.list", .{ .access_protocol_version = VERSION }, .{ .mutation = false, .intent_id = INTENT }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // Busy or between connections: asked again at the next pump.
        else => {
            s.due = true;
            return;
        },
    };
}

/// The timer only wakes the core up; `pump` drops what has expired.
pub fn complete(pending: h.Pending) bool {
    return pending.kind == .timer and eq(pending.purpose, EXPIRY_TIMER);
}

pub fn query(a: A, state: *const h.State, selector: []const u8) E!?V {
    if (!eq(selector, "signin")) return null;
    return try h.parse(a, try h.encode(a, try viewOf(a, &state.signin)));
}

pub fn scopes(before: *const h.State, after: *const h.State) []const []const u8 {
    const old = before.signin;
    const new = after.signin;
    inline for (.{ "host", "requests", "browsers", "fresh", "loaded", "denied", "unsupported", "asking", "answer", "error", "ops" }) |name| {
        if (!clone.equal(@TypeOf(@field(old, name)), @field(old, name), @field(new, name))) return &.{"signin"};
    }
    return &.{};
}

fn viewOf(a: A, s: *const State) E!View {
    var busy_ids: []const []const u8 = &.{};
    for (s.ops) |op| try add([]const u8, a, &busy_ids, op.target_id);
    var requests: []const Request = &.{};
    for (s.requests) |held| try add(Request, a, &requests, held.request);
    return .{
        .state = if (s.unsupported) "unsupported" else if (s.asking) "loading" else if (s.denied) "denied" else if (s.fresh) "ready" else if (s.@"error" != null) "failed" else "loading",
        .available = !s.unsupported and !s.denied and (s.loaded or s.@"error" != null),
        .host = s.host,
        .requests = requests,
        .browsers = s.browsers,
        .busy_ids = busy_ids,
        .answer = s.answer,
        .@"error" = s.@"error",
    };
}

fn listed(tx: *h.Transaction, result: rpc.Result) E!void {
    const s = &tx.state.signin;
    const a = tx.allocator();
    tx.changed = true;
    s.asking = false;
    if (result.@"error") |err| {
        if (isRefusal(err)) return hide(tx);
        s.due = true;
        s.ask_at = now(tx) + ASK_AGAIN_MS;
        // Cut off by our own disconnect: asked again when connected.
        if (!rpc.cancelled(err)) s.@"error" = failure("list_failed", "Couldn't load browser sign-ins.");
        return;
    }
    const value = result.value orelse V.null;
    const host_now = p.num(p.get(value, "now_ms"));
    if (host_now == null or p.get(value, "requests") != .array or p.get(value, "browsers") != .array) {
        s.due = true;
        s.ask_at = now(tx) + ASK_AGAIN_MS;
        s.@"error" = failure("invalid_response", "Couldn't load browser sign-ins.");
        return;
    }
    var requests: []const Held = &.{};
    for (p.rows(p.get(value, "requests"))) |row| {
        if (requests.len >= protocol.MAX_PENDING) break;
        try add(Held, a, &requests, try readRequest(a, row, host_now.?, now(tx), tx.state.wall_time_ms) orelse continue);
    }
    std.mem.sort(Held, @constCast(requests), {}, struct {
        fn before(_: void, x: Held, y: Held) bool {
            if (x.deadline_ms != y.deadline_ms) return x.deadline_ms < y.deadline_ms;
            return std.mem.lessThan(u8, x.request.request_id, y.request.request_id);
        }
    }.before);
    var browsers: []const Browser = &.{};
    for (p.rows(p.get(value, "browsers"))) |row| {
        if (browsers.len >= MAX_BROWSERS) break;
        try add(Browser, a, &browsers, readBrowser(row) orelse continue);
    }
    s.requests = requests;
    s.browsers = browsers;
    s.host = p.s(value, "host");
    s.fresh = true;
    s.loaded = true;
    s.denied = false;
    s.@"error" = null;
}

/// Null for a row that can't be shown whole: nobody should answer half of one.
fn readRequest(a: A, row: V, host_now: i64, monotonic: i64, wall: i64) E!?Held {
    const record = std.json.parseFromValueLeaky(protocol.Record, a, row, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    access.validatePairRequestId(record.request_id) catch return null;
    access.validateMatchCode(record.match_code) catch return null;
    access.validateDeviceLabel(record.browser) catch return null;
    access.validateRequesterLogin(record.requester_login) catch return null;
    access.validateDeviceLabel(record.requester_address) catch return null;
    // The host's clock can differ from this one, so only the difference counts.
    const left = std.math.clamp(record.expires_at_ms -| host_now, 0, protocol.REQUEST_TTL_MS);
    if (left == 0) return null;
    return .{ .deadline_ms = monotonic + left, .request = .{
        .request_id = record.request_id,
        .browser = record.browser,
        .requester_login = record.requester_login,
        .requester_name = record.requester_name,
        .requester_address = record.requester_address,
        .match_code = record.match_code,
        .remember = record.remember,
        .expires_at_ms = wall +| left,
    } };
}

fn readBrowser(row: V) ?Browser {
    const device_id = p.s(row, "device_id");
    access.validateDeviceId(device_id) catch return null;
    const preset = p.s(row, "preset");
    const approved_by = p.s(row, "approved_by");
    return .{
        .device_id = device_id,
        .label = p.s(row, "label"),
        .preset = if (preset.len > 0) preset else null,
        .created_at_ms = p.num(p.get(row, "created_at_ms")) orelse 0,
        .last_used_at_ms = p.num(p.get(row, "last_used_at_ms")),
        .expires_at_ms = p.num(p.get(row, "expires_at_ms")) orelse 0,
        .approved_by = if (approved_by.len > 0) approved_by else null,
    };
}

fn settled(tx: *h.Transaction, op: Op, result: rpc.Result) E!void {
    const s = &tx.state.signin;
    tx.changed = true;
    // Whatever happened, the list tells. One asked for before the answer could
    // bring the request back, so it doesn't count.
    s.list_id = null;
    s.due = true;
    s.ask_at = 0;
    if (result.@"error") |err| {
        if (isRefusal(err)) {
            hide(tx);
            return receipt(tx, op.intent_id, "failed", refused());
        }
        const code = err.rpc_code orelse err.code;
        if (op.kind != .revoke and (eq(code, "unknown_sign_in") or eq(code, "sign_in_not_pending"))) {
            try drop(tx, op.target_id);
            return answered(tx, op.intent_id, op.target_id, "gone");
        }
        if (eq(code, "sign_in_code_mismatch"))
            return receipt(tx, op.intent_id, "failed", failure("sign_in_code_mismatch", "The code didn't match. Nothing was changed. Compare it with the browser again."));
        // Sent, but no answer came back: it may have been done.
        if (eq(err.delivery orelse "", "uncertain"))
            return receipt(tx, op.intent_id, "failed", unconfirmed());
        return receipt(tx, op.intent_id, "failed", failure("rejected", "That didn't work. Nothing was changed. Try again."));
    }
    const value = result.value orelse V.null;
    if (op.kind == .revoke) {
        // `revoked` is false when it was gone already, which is what was wanted.
        if (!eq(p.s(value, "device_id"), op.target_id) or p.get(value, "revoked") != .bool) return receipt(tx, op.intent_id, "failed", unconfirmed());
        var rest: []const Browser = &.{};
        for (s.browsers) |browser| if (!eq(browser.device_id, op.target_id)) try add(Browser, tx.allocator(), &rest, browser);
        s.browsers = rest;
        return receipt(tx, op.intent_id, "succeeded", null);
    }
    const wanted: protocol.Status = if (op.kind == .allow) .approved else .denied;
    if (!eq(p.s(value, "request_id"), op.target_id) or !eq(p.s(value, "status"), @tagName(wanted))) return receipt(tx, op.intent_id, "failed", unconfirmed());
    try drop(tx, op.target_id);
    answered(tx, op.intent_id, op.target_id, if (op.kind == .allow) "allowed" else "denied");
}

/// This phone may not approve: forget what it was shown and stop asking.
fn hide(tx: *h.Transaction) void {
    const s = &tx.state.signin;
    s.requests = &.{};
    s.browsers = &.{};
    s.loaded = false;
    s.fresh = false;
    s.asking = false;
    s.due = false;
    s.denied = true;
    s.denied_reports = tx.state.client_info.accepted;
    s.@"error" = null;
    tx.changed = true;
}

fn expire(tx: *h.Transaction) E!void {
    const s = &tx.state.signin;
    var kept: []const Held = &.{};
    var next: ?i64 = null;
    for (s.requests) |held| {
        if (held.deadline_ms <= now(tx)) continue;
        next = @min(next orelse held.deadline_ms, held.deadline_ms);
        try add(Held, tx.allocator(), &kept, held);
    }
    if (kept.len != s.requests.len) {
        s.requests = kept;
        tx.changed = true;
    }
    const deadline = next orelse return tx.cancelTimer(EXPIRY_TIMER);
    // Armed here because a lost connection cancels every timer.
    for (tx.state.pending) |pending| if (complete(pending) and pending.deadline == deadline) return;
    try tx.setTimer(EXPIRY_TIMER, @intCast(deadline - now(tx)));
}

fn drop(tx: *h.Transaction, request_id: []const u8) E!void {
    const s = &tx.state.signin;
    var kept: []const Held = &.{};
    for (s.requests) |held| if (!eq(held.request.request_id, request_id)) try add(Held, tx.allocator(), &kept, held);
    s.requests = kept;
}

/// Results nobody waits for any more must not fill the queue.
fn discard(tx: *h.Transaction) E!void {
    for (0..tx.state.rpc.results.len) |_| {
        const result = rpc.takeResult(tx).?;
        if (!eq(result.intent_id orelse "", INTENT)) try add(rpc.Result, tx.allocator(), &tx.state.rpc.results, result);
    }
}

fn find(s: *const State, request_id: []const u8) ?Held {
    for (s.requests) |held| if (eq(held.request.request_id, request_id)) return held;
    return null;
}

fn busy(s: *const State, target_id: []const u8) bool {
    for (s.ops) |op| if (eq(op.target_id, target_id)) return true;
    return false;
}

fn started(tx: *h.Transaction, op: Op) E!void {
    try add(Op, tx.allocator(), &tx.state.signin.ops, op);
    receipt(tx, op.intent_id, "pending", null);
}

fn answered(tx: *h.Transaction, intent_id: []const u8, request_id: []const u8, outcome: []const u8) void {
    tx.state.signin.answer = .{ .intent_id = intent_id, .request_id = request_id, .outcome = outcome };
    receipt(tx, intent_id, "succeeded", null);
}

fn notSent(tx: *h.Transaction, id: []const u8, err: E) E!void {
    if (err == error.OutOfMemory) return err;
    receipt(tx, id, "failed", failure("offline", "Not connected. Nothing was changed."));
}

fn receipt(tx: *h.Transaction, id: []const u8, state: []const u8, err: ?h.LocalError) void {
    for (@constCast(tx.state.receipts)) |*r| if (eq(r.operation.intent_id, id)) {
        r.operation.state = state;
        r.operation.@"error" = err;
    };
    tx.changed = true;
}

fn isRefusal(err: h.LocalError) bool {
    const code = err.rpc_code orelse err.code;
    return eq(code, "access_denied") or eq(code, "scope_denied") or eq(code, "method_not_found") or eq(code, "unknown_method");
}

fn failure(code: []const u8, message: []const u8) h.LocalError {
    return .{ .domain = "signin", .code = code, .message = message, .retryable = true };
}
fn refused() h.LocalError {
    return .{ .domain = "signin", .code = "access_denied", .message = "This phone can't let browsers in to this computer." };
}
fn waiting() h.LocalError {
    return failure("busy", "Your answer is on its way.");
}
fn unconfirmed() h.LocalError {
    var err = failure("unconfirmed", "Couldn't confirm that it worked. Look at the browser before you try again.");
    err.delivery = "uncertain";
    return err;
}

fn advertised(s: *const h.State) bool {
    for (s.rpc.runtime_capabilities) |cap| if (eq(cap, protocol.CAPABILITY)) return true;
    return false;
}

fn scoped(names: []const []const u8) bool {
    for (names) |name| if (eq(name, "device:write")) return true;
    return false;
}

fn now(tx: *const h.Transaction) i64 {
    return tx.state.now_ms orelse 0;
}

// ---------------------------------------------------------------------------
// The link (pure; `signin_link` in rendering.zig).

pub const LinkHost = struct { host_id: []const u8, runtime_id: ?[]const u8 = null };
pub const LinkRequest = struct { link: []const u8, hosts: []const LinkHost = &.{} };
/// `invalid`, `unknown_host` (this phone isn't paired with that computer) or
/// `ok`, which names what to show and nothing more.
pub const Link = struct { status: []const u8, host_id: ?[]const u8 = null, request_id: ?[]const u8 = null };

/// `verde://signin?runtime_id=<32 hex>&request_id=<32 hex>`, in either order and
/// with nothing else: no escapes, no third parameter, no fragment.
pub fn parseLink(text: []const u8) ?struct { runtime_id: []const u8, request_id: []const u8 } {
    if (!std.mem.startsWith(u8, text, protocol.LINK_PREFIX) or text.len != protocol.MAX_LINK_BYTES) return null;
    var runtime_id: ?[]const u8 = null;
    var request_id: ?[]const u8 = null;
    var parts = std.mem.splitScalar(u8, text[protocol.LINK_PREFIX.len..], '&');
    while (parts.next()) |part| {
        const split = std.mem.indexOfScalar(u8, part, '=') orelse return null;
        const value = part[split + 1 ..];
        access.validatePairRequestId(value) catch return null;
        if (eq(part[0..split], "runtime_id") and runtime_id == null) {
            runtime_id = value;
        } else if (eq(part[0..split], "request_id") and request_id == null) {
            request_id = value;
        } else return null;
    }
    return .{ .runtime_id = runtime_id orelse return null, .request_id = request_id orelse return null };
}

pub fn resolveLink(request: LinkRequest) Link {
    const parsed = parseLink(request.link) orelse return .{ .status = "invalid" };
    for (request.hosts) |host| if (eq(host.runtime_id orelse "", parsed.runtime_id))
        return .{ .status = "ok", .host_id = host.host_id, .request_id = parsed.request_id };
    return .{ .status = "unknown_host" };
}
