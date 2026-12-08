//! Sans-IO owner-authorized peer host introductions (`peer.introduce.v1`).
//!
//! Each `Host` handle talks only to its own paired Verde host. The mobile
//! `PeerIntroCoordinator` uses these intents across pairs of owned hosts:
//! - `peer_intro_status`: read a host's endpoints, paired peers, and durable revocations.
//! - `peer_intro_grant`: ask Target B to mint a single-use scoped grant for Initiator A.
//! - `peer_intro_accept`: deliver B's one-time offer to Initiator A so A exchanges directly
//!   with B for A's own independent device credential (never copying phone credentials).
//! - `peer_intro_clear_grant`: immediately wipe any in-memory one-time grant after handoff.
//!
//! One-time `pairing_token` values are never persisted to secure storage, never logged,
//! and automatically cleared on background, shutdown, or disconnect.
const std = @import("std");
const h = @import("host.zig");
const rpc = h.rpc;
const access = @import("headless").access_protocol;
const protocol = @import("headless").protocol;
const A = std.mem.Allocator;
const V = std.json.Value;
const E = h.ApiError;
const eq = h.eq;

pub const CAPABILITY = protocol.PEER_INTRODUCE_CAPABILITY;
pub const METHOD_STATUS = access.METHOD_PEER_INTRODUCE_STATUS;
pub const METHOD_GRANT = access.METHOD_PEER_INTRODUCE_GRANT;
pub const METHOD_ACCEPT = access.METHOD_PEER_INTRODUCE_ACCEPT;

const TAGS = [_][]const u8{
    "peer_intro_status",
    "peer_intro_grant",
    "peer_intro_accept",
    "peer_intro_clear_grant",
};

pub const Endpoint = struct {
    kind: []const u8,
    https_url: []const u8,
    wss_url: ?[]const u8 = null,
    spki_sha256: ?[]const u8 = null,
};

pub const PairedPeer = struct {
    runtime_id: []const u8,
    profile_id: []const u8,
    label: []const u8,
    device_id: ?[]const u8 = null,
    revoked: bool = false,
};

pub const RevokedPeer = struct {
    peer_runtime_id: []const u8,
    direction: []const u8,
    reason: []const u8,
    revoked_at_ms: i64,
};

pub const Status = struct {
    intent_id: []const u8,
    runtime_id: []const u8,
    instance_id: []const u8,
    label: []const u8,
    intro_authorized: bool = false,
    endpoints: []const Endpoint = &.{},
    paired_peers: []const PairedPeer = &.{},
    revoked_peers: []const RevokedPeer = &.{},
};

pub const Grant = struct {
    intent_id: []const u8,
    status: []const u8,
    runtime_id: []const u8,
    instance_id: ?[]const u8 = null,
    label: ?[]const u8 = null,
    grant_id: ?[]const u8 = null,
    pairing_token: ?[]const u8 = null,
    expires_at_ms: ?i64 = null,
    scopes: []const []const u8 = &.{},
    preset: ?[]const u8 = null,
    max_access_mode: ?[]const u8 = null,
    endpoints: []const Endpoint = &.{},
};

pub const Accept = struct {
    intent_id: []const u8,
    status: []const u8,
    runtime_id: []const u8,
    profile_id: ?[]const u8 = null,
    device_id: ?[]const u8 = null,
};

pub const View = struct {
    supported: bool,
    can_manage_devices: bool,
    origin: ?[]const u8 = null,
    spki_sha256: ?[]const u8 = null,
    loading: bool = false,
    status: ?Status = null,
    grant: ?Grant = null,
    accept: ?Accept = null,
    @"error": ?h.LocalError = null,
};

const PendingKind = enum { status, grant, accept };
const InFlight = struct {
    kind: PendingKind,
    rpc_id: u64,
    intent_id: []const u8,
};

pub const State = struct {
    in_flight: ?InFlight = null,
    status: ?Status = null,
    grant: ?Grant = null,
    accept: ?Accept = null,
    @"error": ?h.LocalError = null,
};

pub fn owns(tag: []const u8) bool {
    for (TAGS) |t| if (eq(t, tag)) return true;
    return false;
}

pub fn validate(a: A, tag: []const u8, event: V) E!void {
    if (eq(tag, "peer_intro_status") or eq(tag, "peer_intro_clear_grant")) return;
    if (eq(tag, "peer_intro_grant")) {
        _ = try h.decode(struct {
            peer_runtime_id: []const u8,
            peer_label: []const u8,
            preset: ?[]const u8 = null,
            force_reintroduce: bool = false,
        }, a, event);
        return;
    }
    if (eq(tag, "peer_intro_accept")) {
        _ = try h.decode(struct {
            target_runtime_id: []const u8,
            target_instance_id: ?[]const u8 = null,
            target_label: []const u8,
            grant_id: []const u8,
            pairing_token: []const u8,
            expires_at_ms: ?i64 = null,
            endpoints: []const Endpoint,
            force_reintroduce: bool = false,
        }, a, event);
        return;
    }
}

pub fn receiptFields(context: []const u8) ?[]const u8 {
    if (eq(context, "peer_intro_status") or eq(context, "peer_intro_clear_grant")) return "";
    if (eq(context, "peer_intro_grant")) return "peer_runtime_id peer_label preset force_reintroduce";
    if (eq(context, "peer_intro_accept")) return "target_runtime_id target_instance_id target_label grant_id pairing_token expires_at_ms endpoints force_reintroduce";
    if (eq(context, "endpoints")) return "kind https_url wss_url spki_sha256";
    return null;
}

pub fn isSupported(s: *const h.State) bool {
    return advertised(s) and hasDeviceWrite(s);
}

pub fn advertised(s: *const h.State) bool {
    for (s.rpc.runtime_capabilities) |cap| if (eq(cap, CAPABILITY)) return true;
    return false;
}

pub fn hasDeviceWrite(s: *const h.State) bool {
    const cred = s.auth.credential orelse return false;
    for (cred.scopes) |sc| if (eq(sc, "device:write")) return true;
    return false;
}

pub fn clearTransientGrant(tx: *h.Transaction) void {
    if (tx.state.peer_intro.grant != null) {
        tx.state.peer_intro.grant = null;
        tx.changed = true;
    }
}

pub fn intent(tx: *h.Transaction, tag: []const u8, event: V) E!void {
    if (!owns(tag)) return;
    const id = try h.string(event, "intent_id");
    const s = &tx.state.peer_intro;
    if (eq(tag, "peer_intro_clear_grant")) {
        s.grant = null;
        setReceipt(tx, id, "succeeded", null);
        tx.changed = true;
        return;
    }

    if (!advertised(&tx.state)) {
        const err: h.LocalError = .{ .domain = "capability", .code = "unsupported", .message = "This host does not support peer introductions yet. Update Verde on this host." };
        s.@"error" = err;
        setReceipt(tx, id, "failed", err);
        return;
    }
    if (!hasDeviceWrite(&tx.state)) {
        const err: h.LocalError = .{ .domain = "auth", .code = "forbidden", .message = "Owner-level device access (device:write) is required for peer introductions." };
        s.@"error" = err;
        setReceipt(tx, id, "failed", err);
        return;
    }
    if (tx.state.rpc.phase != .ready or !tx.state.network_available) {
        const err: h.LocalError = .{ .domain = "transport", .code = "offline", .message = "Host is not ready.", .retryable = true };
        s.@"error" = err;
        setReceipt(tx, id, "failed", err);
        return;
    }
    if (s.in_flight != null) {
        const err: h.LocalError = .{ .domain = "lifecycle", .code = "busy", .message = "Another peer introduction request is already in progress.", .retryable = true };
        setReceipt(tx, id, "failed", err);
        return;
    }

    const a = tx.allocator();
    if (eq(tag, "peer_intro_status")) {
        const rpc_id = rpc.request(tx, "peer.introduce.status", .{}, .{ .mutation = false, .intent_id = id }) catch |err| return failStart(tx, id, err);
        s.in_flight = .{ .kind = .status, .rpc_id = rpc_id, .intent_id = id };
        s.@"error" = null;
        setReceipt(tx, id, "pending", null);
        return;
    }
    if (eq(tag, "peer_intro_grant")) {
        const req = try h.decode(struct {
            peer_runtime_id: []const u8,
            peer_label: []const u8,
            preset: ?[]const u8 = null,
            force_reintroduce: bool = false,
        }, a, event);
        const rpc_id = rpc.request(tx, "peer.introduce.grant", .{
            .peer_runtime_id = req.peer_runtime_id,
            .peer_label = req.peer_label,
            .preset = req.preset,
            .force_reintroduce = req.force_reintroduce,
        }, .{ .mutation = false, .intent_id = id }) catch |err| return failStart(tx, id, err);
        s.grant = null;
        s.in_flight = .{ .kind = .grant, .rpc_id = rpc_id, .intent_id = id };
        s.@"error" = null;
        setReceipt(tx, id, "pending", null);
        return;
    }
    if (eq(tag, "peer_intro_accept")) {
        const req = try h.decode(struct {
            target_runtime_id: []const u8,
            target_instance_id: ?[]const u8 = null,
            target_label: []const u8,
            grant_id: []const u8,
            pairing_token: []const u8,
            expires_at_ms: ?i64 = null,
            endpoints: []const Endpoint,
            force_reintroduce: bool = false,
        }, a, event);
        const rpc_id = rpc.request(tx, "peer.introduce.accept", .{
            .target_runtime_id = req.target_runtime_id,
            .target_instance_id = req.target_instance_id,
            .target_label = req.target_label,
            .grant_id = req.grant_id,
            .pairing_token = req.pairing_token,
            .expires_at_ms = req.expires_at_ms,
            .endpoints = req.endpoints,
            .force_reintroduce = req.force_reintroduce,
        }, .{ .mutation = false, .intent_id = id }) catch |err| return failStart(tx, id, err);
        s.accept = null;
        s.in_flight = .{ .kind = .accept, .rpc_id = rpc_id, .intent_id = id };
        s.@"error" = null;
        setReceipt(tx, id, "pending", null);
        return;
    }
}

pub fn pump(tx: *h.Transaction) E!void {
    const s = &tx.state.peer_intro;
    if (tx.state.lifecycle != .foreground or tx.state.rpc.phase != .ready) {
        if (s.grant != null) {
            s.grant = null;
            tx.changed = true;
        }
    }
    const flight = s.in_flight orelse return;
    const a = tx.allocator();
    const count = tx.state.rpc.results.len;
    for (0..count) |_| {
        const res = rpc.takeResult(tx).?;
        if (res.id != flight.rpc_id) {
            try appendResult(a, &tx.state.rpc.results, res);
            continue;
        }
        s.in_flight = null;
        if (res.@"error") |err| {
            s.@"error" = err;
            setReceipt(tx, flight.intent_id, "failed", err);
            tx.changed = true;
            return;
        }
        const payload = res.value orelse {
            const err: h.LocalError = .{ .domain = "protocol", .code = "invalid_response", .message = "Empty peer introduction response." };
            s.@"error" = err;
            setReceipt(tx, flight.intent_id, "failed", err);
            tx.changed = true;
            return;
        };
        switch (flight.kind) {
            .status => {
                const decoded = decodeStatus(a, flight.intent_id, payload) catch {
                    const err: h.LocalError = .{ .domain = "protocol", .code = "invalid_response", .message = "Malformed peer.introduce.status response." };
                    s.@"error" = err;
                    setReceipt(tx, flight.intent_id, "failed", err);
                    tx.changed = true;
                    return;
                };
                s.status = decoded;
                s.@"error" = null;
                setReceipt(tx, flight.intent_id, "succeeded", null);
                tx.changed = true;
            },
            .grant => {
                const decoded = decodeGrant(a, flight.intent_id, payload) catch {
                    const err: h.LocalError = .{ .domain = "protocol", .code = "invalid_response", .message = "Malformed peer.introduce.grant response." };
                    s.@"error" = err;
                    setReceipt(tx, flight.intent_id, "failed", err);
                    tx.changed = true;
                    return;
                };
                s.grant = decoded;
                s.@"error" = null;
                setReceipt(tx, flight.intent_id, "succeeded", null);
                tx.changed = true;
            },
            .accept => {
                const decoded = decodeAccept(a, flight.intent_id, payload) catch {
                    const err: h.LocalError = .{ .domain = "protocol", .code = "invalid_response", .message = "Malformed peer.introduce.accept response." };
                    s.@"error" = err;
                    setReceipt(tx, flight.intent_id, "failed", err);
                    tx.changed = true;
                    return;
                };
                s.accept = decoded;
                s.@"error" = null;
                setReceipt(tx, flight.intent_id, "succeeded", null);
                tx.changed = true;
            },
        }
        return;
    }
}

pub fn query(a: A, s: *const h.State, selector: []const u8) E!?V {
    if (!eq(selector, "peer_intro")) return null;
    const view: View = .{
        .supported = isSupported(s),
        .can_manage_devices = hasDeviceWrite(s),
        .origin = if (s.auth.pin) |pin| pin.origin else s.config.https_url,
        .spki_sha256 = if (s.auth.pin) |pin| pin.spki_sha256 else null,
        .loading = s.peer_intro.in_flight != null,
        .status = s.peer_intro.status,
        .grant = s.peer_intro.grant,
        .accept = s.peer_intro.accept,
        .@"error" = s.peer_intro.@"error",
    };
    return try h.parse(a, try h.encode(a, view));
}

pub fn scopes(before: *const h.State, after: *const h.State, host_changed: bool) []const []const u8 {
    if (host_changed) return &.{"peer_intro"};
    if (!@import("state_clone.zig").equal(State, before.peer_intro, after.peer_intro)) return &.{"peer_intro"};
    return &.{};
}

fn failStart(tx: *h.Transaction, id: []const u8, err: E) E!void {
    if (err == error.OutOfMemory) return err;
    const local: h.LocalError = .{ .domain = "transport", .code = "offline", .message = "Could not send peer introduction request.", .retryable = true };
    tx.state.peer_intro.@"error" = local;
    setReceipt(tx, id, "failed", local);
}

fn setReceipt(tx: *h.Transaction, id: []const u8, state: []const u8, err: ?h.LocalError) void {
    for (@constCast(tx.state.receipts)) |*r| if (eq(r.operation.intent_id, id)) {
        r.operation.state = state;
        r.operation.@"error" = err;
        tx.changed = true;
        return;
    };
}

fn appendResult(a: A, list: *[]const rpc.Result, item: rpc.Result) E!void {
    const next = try a.alloc(rpc.Result, list.len + 1);
    @memcpy(next[0..list.len], list.*);
    next[list.len] = item;
    list.* = next;
}

fn decodeStatus(a: A, intent_id: []const u8, payload: V) !Status {
    const Wire = struct {
        runtime_id: []const u8,
        instance_id: []const u8,
        label: []const u8,
        intro_authorized: bool = false,
        endpoints: []const Endpoint = &.{},
        paired_peers: []const PairedPeer = &.{},
        revoked_peers: []const RevokedPeer = &.{},
    };
    const w = try std.json.parseFromValueLeaky(Wire, a, payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    return .{
        .intent_id = intent_id,
        .runtime_id = w.runtime_id,
        .instance_id = w.instance_id,
        .label = w.label,
        .intro_authorized = w.intro_authorized,
        .endpoints = w.endpoints,
        .paired_peers = w.paired_peers,
        .revoked_peers = w.revoked_peers,
    };
}

fn decodeGrant(a: A, intent_id: []const u8, payload: V) !Grant {
    const Wire = struct {
        status: []const u8,
        runtime_id: []const u8,
        instance_id: ?[]const u8 = null,
        label: ?[]const u8 = null,
        grant_id: ?[]const u8 = null,
        pairing_token: ?[]const u8 = null,
        expires_at_ms: ?i64 = null,
        scopes: []const []const u8 = &.{},
        preset: ?[]const u8 = null,
        max_access_mode: ?[]const u8 = null,
        endpoints: []const Endpoint = &.{},
    };
    const w = try std.json.parseFromValueLeaky(Wire, a, payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    return .{
        .intent_id = intent_id,
        .status = w.status,
        .runtime_id = w.runtime_id,
        .instance_id = w.instance_id,
        .label = w.label,
        .grant_id = w.grant_id,
        .pairing_token = w.pairing_token,
        .expires_at_ms = w.expires_at_ms,
        .scopes = w.scopes,
        .preset = w.preset,
        .max_access_mode = w.max_access_mode,
        .endpoints = w.endpoints,
    };
}

fn decodeAccept(a: A, intent_id: []const u8, payload: V) !Accept {
    const Wire = struct {
        status: []const u8,
        runtime_id: []const u8,
        profile_id: ?[]const u8 = null,
        device_id: ?[]const u8 = null,
    };
    const w = try std.json.parseFromValueLeaky(Wire, a, payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    return .{
        .intent_id = intent_id,
        .status = w.status,
        .runtime_id = w.runtime_id,
        .profile_id = w.profile_id,
        .device_id = w.device_id,
    };
}
