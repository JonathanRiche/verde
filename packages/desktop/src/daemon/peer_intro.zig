//! Owner-authorized peer host introductions (`peer.introduce.v1`).
//!
//! Enables a trusted owner mobile device (holding `device:write` and uncapped
//! access on both Host A and Host B) to introduce A to B without copying the
//! phone's credential:
//!
//! 1. Phone queries `peer.introduce.status` on each host to see existing peer
//!    links, durable revocation tombstones, and advertised endpoints.
//! 2. Phone calls `peer.introduce.grant` on Target B, which verifies the phone
//!    is an uncapped owner device, checks B's inbound revocation tombstone for
//!    A, caps requested scopes to the phone's own scopes, and mints a short-
//!    lived single-use grant bound to A's `runtime_id`.
//! 3. Phone relays that one-time offer to Initiator A via `peer.introduce.accept`.
//!    A verifies the phone is an uncapped owner device, checks A's outbound
//!    revocation tombstone for B, directly exchanges the grant with B's
//!    `/api/access/pair/exchange` endpoint (Tailscale HTTPS today; transport-
//!    independent `endpoints[]` list for future hosted transports), verifies B's
//!    pinned `runtime_id`, stores A's own independent `device_credential` in A's
//!    credential store, and atomically saves the non-secret profile into A's
//!    `runtime-profiles.json`.

const std = @import("std");
const zqlite = @import("zqlite");
const headless = @import("headless");
const access_store = @import("access_store.zig");
const peer_intro_store = @import("peer_intro_store.zig");
const remote_hosts = @import("remote_hosts.zig");
const profile_mod = @import("../runtime/profile.zig");
const profile_store = @import("../runtime/profile_store.zig");
const credential_store = @import("../runtime/credential_store.zig");
const connection = @import("../runtime/connection.zig");

const access = headless.access_protocol;
const log = std.log.scoped(.peer_intro);

/// Short lifetime for a one-time peer-introduction grant (2 minutes).
pub const PEER_GRANT_TTL_SECONDS: u32 = 120;
pub const MAX_ENDPOINTS: usize = 8;

pub const PeerEndpoint = struct {
    kind: []const u8,
    https_url: []const u8,
    wss_url: ?[]const u8 = null,
    spki_sha256: ?[]const u8 = null,
};

pub const OwnerAuthError = error{
    MissingCallerDevice,
    OwnerAuthorityRequired,
    DeviceRevoked,
    InvalidScope,
    OutOfMemory,
};

pub const VerifiedOwner = struct {
    device_id: []u8,
    scope_mask: u16,
    intro_authorized: bool,

    pub fn deinit(self: *VerifiedOwner, allocator: std.mem.Allocator) void {
        allocator.free(self.device_id);
        self.* = undefined;
    }
};

/// Verifies that the gateway-authenticated caller device is an active, uncapped
/// owner device holding `device:write`. Narrowed presets (`Chat`, `Monitor`)
/// and supervised/guest devices (`max_access_mode != null`) fail closed.
/// Also checks durable host-owner opt-in (`intro_authorized`): a shared or legacy
/// Full pairing is NOT by itself consent for transitive introductions.
pub fn verifyOwnerDevice(
    allocator: std.mem.Allocator,
    conn: zqlite.Conn,
    params: std.json.Value,
) OwnerAuthError!VerifiedOwner {
    if (params != .object) return error.MissingCallerDevice;
    const raw_id = params.object.get("device_id") orelse return error.MissingCallerDevice;
    if (raw_id != .string) return error.MissingCallerDevice;
    access.validateDeviceId(raw_id.string) catch return error.MissingCallerDevice;

    var device = access_store.getDevice(allocator, conn, raw_id.string) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.DeviceRevoked,
    };
    defer device.deinit(allocator);

    // `access_store.getDevice` filters `where revoked_at_ms is null`, so any
    // returned record is guaranteed active.
    if (!access.scopeMaskContains(device.scope_mask, access.scopeBit(.device_write))) {
        return error.OwnerAuthorityRequired;
    }
    if (device.max_access_mode != null) {
        return error.OwnerAuthorityRequired;
    }
    if (device.preset) |preset| if (preset != .full) return error.OwnerAuthorityRequired;

    const intro_authorized = peer_intro_store.isDeviceAuthorized(conn, device.device_id) catch false;

    return .{
        .device_id = try allocator.dupe(u8, device.device_id),
        .scope_mask = device.scope_mask,
        .intro_authorized = intro_authorized,
    };
}

/// Reads this host's enabled remote-access HTTPS origin from `<pref_path>/remote-access.json`
/// (e.g. Tailscale Serve HTTPS origin) as a transport-agnostic `PeerEndpoint` list.
/// Future hosted/Connect transports append additional endpoint entries here
/// without changing trust, grant, or revocation contracts.
pub fn readLocalEndpointsAlloc(
    arena: std.mem.Allocator,
    io: std.Io,
    pref_path: []const u8,
) ![]PeerEndpoint {
    var out: std.ArrayList(PeerEndpoint) = .empty;
    if (pref_path.len == 0) return out.items;
    const path = try std.fs.path.join(arena, &.{ pref_path, "remote-access.json" });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024)) catch return out.items;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return out.items;
    if (parsed != .object) return out.items;
    const enabled = parsed.object.get("enabled") orelse .null;
    if (enabled != .bool or !enabled.bool) return out.items;
    const origin_val = parsed.object.get("origin") orelse return out.items;
    if (origin_val != .string) return out.items;
    const normalized = profile_mod.sanitizedRuntimeHttpsOriginAlloc(arena, origin_val.string) catch return out.items;
    const wss_url = try httpsToWssAlloc(arena, normalized);
    try out.append(arena, .{
        .kind = "direct_https",
        .https_url = normalized,
        .wss_url = wss_url,
        .spki_sha256 = null,
    });
    return out.items;
}

pub fn httpsToWssAlloc(arena: std.mem.Allocator, https_url: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, https_url, "https://")) return error.InvalidDirectUrl;
    const trimmed = std.mem.trimEnd(u8, https_url, "/");
    return std.fmt.allocPrint(arena, "wss://{s}/ws", .{trimmed["https://".len..]});
}

/// Selects the first supported endpoint (`direct_https` today; unknown future
/// transport kinds are skipped gracefully) and returns its normalized HTTPS origin.
pub fn selectSupportedEndpointAlloc(
    arena: std.mem.Allocator,
    endpoints_val: std.json.Value,
) !?PeerEndpoint {
    if (endpoints_val != .array) return error.InvalidEndpoints;
    if (endpoints_val.array.items.len == 0 or endpoints_val.array.items.len > MAX_ENDPOINTS) {
        return error.InvalidEndpoints;
    }
    for (endpoints_val.array.items) |item| {
        if (item != .object) continue;
        const kind = jsonString(item.object.get("kind") orelse .null) orelse continue;
        if (!std.mem.eql(u8, kind, "direct_https")) continue;
        const raw_url = jsonString(item.object.get("https_url") orelse .null) orelse continue;
        const normalized = profile_mod.sanitizedRuntimeHttpsOriginAlloc(arena, raw_url) catch continue;
        const wss = if (jsonString(item.object.get("wss_url") orelse .null)) |raw_wss| blk: {
            profile_mod.validateRuntimeEndpointPair(normalized, raw_wss) catch break :blk try httpsToWssAlloc(arena, normalized);
            break :blk try arena.dupe(u8, raw_wss);
        } else try httpsToWssAlloc(arena, normalized);
        const spki = if (jsonString(item.object.get("spki_sha256") orelse .null)) |raw_spki| blk: {
            if (raw_spki.len == 0) break :blk null;
            break :blk try arena.dupe(u8, raw_spki);
        } else null;
        return .{
            .kind = "direct_https",
            .https_url = normalized,
            .wss_url = wss,
            .spki_sha256 = spki,
        };
    }
    return null;
}

pub const PairedPeerSummary = struct {
    runtime_id: []const u8,
    profile_id: []const u8,
    label: []const u8,
    device_id: ?[]const u8 = null,
    revoked: bool = false,
};

pub const StatusPayload = struct {
    runtime_id: []const u8,
    instance_id: []const u8,
    label: []const u8,
    intro_authorized: bool = false,
    endpoints: []const PeerEndpoint,
    paired_peers: []const PairedPeerSummary,
    revoked_peers: []const peer_intro_store.RevocationRecord,
};

/// Builds the `peer.introduce.status` payload for this host, reconciling any
/// user-deleted outbound peer profiles into durable revocation tombstones.
/// When `!intro_authorized`, returns empty peer/revocation lists so an
/// unauthorized shared full-access device never sees peer topology.
pub fn buildStatusAlloc(
    arena: std.mem.Allocator,
    io: std.Io,
    conn: zqlite.Conn,
    router: *remote_hosts.Router,
    pref_path: []const u8,
    local_runtime_id: []const u8,
    local_instance_id: []const u8,
    local_label: []const u8,
    intro_authorized: bool,
    now_ms: i64,
) !StatusPayload {
    const endpoints = try readLocalEndpointsAlloc(arena, io, pref_path);
    if (!intro_authorized) {
        return .{
            .runtime_id = local_runtime_id,
            .instance_id = local_instance_id,
            .label = local_label,
            .intro_authorized = false,
            .endpoints = endpoints,
            .paired_peers = &.{},
            .revoked_peers = &.{},
        };
    }

    const profile_path = try router.profilePathAlloc(arena);
    var loaded = try profile_store.loadAtPath(arena, io, profile_path);
    defer loaded.deinit(arena);

    var present_rids: std.ArrayList([]const u8) = .empty;
    var paired_peers: std.ArrayList(PairedPeerSummary) = .empty;
    for (loaded.items) |item| {
        if (item.access != .paired_device and item.access != .connect) continue;
        const rid = item.expected_runtime_id orelse continue;
        try present_rids.append(arena, rid);
        const dev_id: ?[]const u8 = switch (item.access) {
            .paired_device => |d| d.device_id,
            .connect => |c| c.device_id,
            else => null,
        };
        try paired_peers.append(arena, .{
            .runtime_id = try arena.dupe(u8, rid),
            .profile_id = try arena.dupe(u8, item.id),
            .label = try arena.dupe(u8, item.label),
            .device_id = if (dev_id) |d| try arena.dupe(u8, d) else null,
            .revoked = router.isHostRevoked(item.id),
        });
    }

    _ = try peer_intro_store.reconcileRemovedOutboundProfiles(conn, arena, present_rids.items, now_ms);
    const revocations = try peer_intro_store.listRevocationsAlloc(conn, arena);

    return .{
        .runtime_id = local_runtime_id,
        .instance_id = local_instance_id,
        .label = local_label,
        .intro_authorized = true,
        .endpoints = endpoints,
        .paired_peers = paired_peers.items,
        .revoked_peers = revocations,
    };
}

pub const GrantInput = struct {
    peer_runtime_id: []const u8,
    peer_label: []const u8,
    preset: ?access.PairingPreset = null,
    scopes: []const []const u8 = &.{},
    max_access_mode: ?access.AccessMode = null,
    force_reintroduce: bool = false,
};

pub fn parseGrantInput(arena: std.mem.Allocator, params: std.json.Value) !GrantInput {
    if (params != .object) return error.InvalidParams;
    const peer_rt = jsonString(params.object.get("peer_runtime_id") orelse .null) orelse return error.InvalidParams;
    connection.validateRuntimeId(peer_rt) catch return error.InvalidParams;
    const peer_label = jsonString(params.object.get("peer_label") orelse .null) orelse return error.InvalidParams;
    access.validateDeviceLabel(peer_label) catch return error.InvalidParams;

    var preset: ?access.PairingPreset = null;
    if (jsonString(params.object.get("preset") orelse .null)) |p| {
        preset = std.meta.stringToEnum(access.PairingPreset, p) orelse return error.InvalidParams;
    }

    var scopes: std.ArrayList([]const u8) = .empty;
    if (params.object.get("scopes")) |sc_val| {
        if (sc_val != .null) {
            if (sc_val != .array) return error.InvalidParams;
            for (sc_val.array.items) |item| {
                if (item != .string) return error.InvalidParams;
                _ = access.parseScope(item.string) catch return error.InvalidParams;
                try scopes.append(arena, item.string);
            }
        }
    }
    if (preset != null and scopes.items.len > 0) return error.InvalidParams;

    var max_mode: ?access.AccessMode = null;
    if (jsonString(params.object.get("max_access_mode") orelse .null)) |m| {
        max_mode = std.meta.stringToEnum(access.AccessMode, m) orelse return error.InvalidParams;
    }

    const force = jsonBool(params.object.get("force_reintroduce") orelse .null) orelse false;
    return .{
        .peer_runtime_id = peer_rt,
        .peer_label = peer_label,
        .preset = preset,
        .scopes = scopes.items,
        .max_access_mode = max_mode,
        .force_reintroduce = force,
    };
}

pub const AcceptInput = struct {
    target_runtime_id: []const u8,
    target_instance_id: ?[]const u8 = null,
    target_label: []const u8,
    grant_id: []const u8,
    pairing_token: []u8,
    expires_at_ms: ?i64 = null,
    endpoint: PeerEndpoint,
    force_reintroduce: bool = false,

    pub fn clearSecret(self: *AcceptInput) void {
        std.crypto.secureZero(u8, self.pairing_token);
    }
};

pub fn parseAcceptInput(arena: std.mem.Allocator, params: std.json.Value) !AcceptInput {
    if (params != .object) return error.InvalidParams;
    const target_rt = jsonString(params.object.get("target_runtime_id") orelse .null) orelse return error.InvalidParams;
    connection.validateRuntimeId(target_rt) catch return error.InvalidParams;
    const target_inst = if (jsonString(params.object.get("target_instance_id") orelse .null)) |inst| blk: {
        if (inst.len == 0) break :blk null;
        connection.validateRuntimeId(inst) catch return error.InvalidParams;
        break :blk inst;
    } else null;
    const target_label = jsonString(params.object.get("target_label") orelse .null) orelse return error.InvalidParams;
    access.validateDeviceLabel(target_label) catch return error.InvalidParams;
    const grant_id = jsonString(params.object.get("grant_id") orelse .null) orelse return error.InvalidParams;
    access.validateGrantId(grant_id) catch return error.InvalidParams;
    const raw_token = jsonString(params.object.get("pairing_token") orelse .null) orelse return error.InvalidParams;
    access.validateSecret(raw_token) catch return error.InvalidParams;
    const endpoints_val = params.object.get("endpoints") orelse return error.InvalidParams;
    const endpoint = (selectSupportedEndpointAlloc(arena, endpoints_val) catch return error.InvalidParams) orelse
        return error.UnsupportedTransport;
    const force = jsonBool(params.object.get("force_reintroduce") orelse .null) orelse false;
    const expires_at = if (params.object.get("expires_at_ms")) |v| switch (v) {
        .integer => |n| n,
        else => null,
    } else null;

    return .{
        .target_runtime_id = target_rt,
        .target_instance_id = target_inst,
        .target_label = target_label,
        .grant_id = grant_id,
        .pairing_token = try arena.dupe(u8, raw_token),
        .expires_at_ms = expires_at,
        .endpoint = endpoint,
        .force_reintroduce = force,
    };
}

/// Upserts a paired direct-HTTPS profile for `target_runtime_id` into `profile_path`
/// under `profile_store.acquireExclusiveAtPath`. Returns the saved `profile_id`.
pub fn upsertPeerProfileAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    profile_path: []const u8,
    target_runtime_id: []const u8,
    target_instance_id: []const u8,
    target_label: []const u8,
    endpoint: PeerEndpoint,
    device_id: []const u8,
) ![]u8 {
    var lock = try profile_store.acquireExclusiveAtPath(allocator, io, profile_path);
    defer lock.deinit();

    var loaded = try profile_store.loadAtPath(allocator, io, profile_path);
    defer loaded.deinit(allocator);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Reuse an existing profile id pinned to this runtime_id (e.g. re-pair / endpoint update).
    var existing_index: ?usize = null;
    for (loaded.items, 0..) |item, idx| {
        if (item.expected_runtime_id) |rid| {
            if (std.mem.eql(u8, rid, target_runtime_id)) {
                existing_index = idx;
                break;
            }
        }
    }

    const profile_id: []u8 = if (existing_index) |idx|
        try arena.dupe(u8, loaded.items[idx].id)
    else blk: {
        var rand_bytes: [16]u8 = undefined;
        io.randomSecure(&rand_bytes) catch io.random(&rand_bytes);
        break :blk try std.fmt.allocPrint(arena, "profile-{s}", .{std.fmt.bytesToHex(rand_bytes, .lower)});
    };

    const credential_ref = try credential_store.deviceRefAlloc(arena, profile_id);
    const new_profile: profile_mod.Profile = .{
        .id = profile_id,
        .label = try arena.dupe(u8, target_label),
        .desired_enabled = true,
        .expected_runtime_id = try arena.dupe(u8, target_runtime_id),
        .expected_instance_id = if (target_instance_id.len > 0) try arena.dupe(u8, target_instance_id) else null,
        .transport = .{
            .direct_https = .{
                .https_url = try arena.dupe(u8, endpoint.https_url),
                .wss_url = if (endpoint.wss_url) |w| try arena.dupe(u8, w) else null,
                .spki_sha256 = if (endpoint.spki_sha256) |sp| try arena.dupe(u8, sp) else null,
            },
        },
        .access = .{
            .paired_device = .{
                .device_id = try arena.dupe(u8, device_id),
                .credential_ref = credential_ref,
            },
        },
    };

    var updated: std.ArrayList(profile_mod.Profile) = .empty;
    for (loaded.items, 0..) |item, idx| {
        if (existing_index != null and existing_index.? == idx) {
            try updated.append(arena, new_profile);
        } else {
            try updated.append(arena, item);
        }
    }
    if (existing_index == null) {
        try updated.append(arena, new_profile);
    }

    try profile_store.saveAtPath(allocator, io, profile_path, updated.items);
    return allocator.dupe(u8, profile_id);
}

/// Looks up whether `profile_path` already contains a paired profile for `target_runtime_id`.
pub const ExistingPeerProfile = struct {
    profile_id: []const u8,
    device_id: ?[]const u8,
};

pub fn findExistingPeerProfile(
    arena: std.mem.Allocator,
    io: std.Io,
    profile_path: []const u8,
    target_runtime_id: []const u8,
) !?ExistingPeerProfile {
    var loaded = profile_store.loadAtPath(arena, io, profile_path) catch return null;
    defer loaded.deinit(arena);
    for (loaded.items) |item| {
        if (item.access != .paired_device and item.access != .connect) continue;
        const rid = item.expected_runtime_id orelse continue;
        if (!std.mem.eql(u8, rid, target_runtime_id)) continue;
        const raw_dev_id: ?[]const u8 = switch (item.access) {
            .paired_device => |d| d.device_id,
            .connect => |c| c.device_id,
            else => null,
        };
        const dev_id: ?[]const u8 = if (raw_dev_id) |d| try arena.dupe(u8, d) else null;
        return .{
            .profile_id = try arena.dupe(u8, item.id),
            .device_id = dev_id,
        };
    }
    return null;
}

/// Returns all paired `expected_runtime_id`s currently saved in `profile_path`.
pub fn listPresentPeerRuntimeIdsAlloc(
    arena: std.mem.Allocator,
    io: std.Io,
    profile_path: []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var loaded = profile_store.loadAtPath(arena, io, profile_path) catch return out.items;
    defer loaded.deinit(arena);
    for (loaded.items) |item| {
        if (item.access != .paired_device and item.access != .connect) continue;
        if (item.expected_runtime_id) |rid| {
            try out.append(arena, try arena.dupe(u8, rid));
        }
    }
    return out.items;
}

fn jsonString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

fn jsonBool(value: std.json.Value) ?bool {
    return switch (value) {
        .bool => |b| b,
        else => null,
    };
}

// ---- Tests ---------------------------------------------------------------------

test "peer intro: verifyOwnerDevice accepts uncapped Full device and rejects Chat/Monitor/supervised guests" {
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try access_store.initialize(conn);
    try peer_intro_store.initialize(conn);

    // 1. Owner Full device (device:write, uncapped) -> accepted.
    var full_grant = try access_store.createPairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .preset = .full,
        .label = "Owner Phone",
    }, 1_000);
    defer full_grant.clear();
    var full_dev = try access_store.exchangePairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .grant_id = &full_grant.grant_id,
        .pairing_token = .{ .bytes = &full_grant.pairing_token },
        .device_label = "Owner Phone",
    }, 1_100);
    defer full_dev.clear();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ok_params: std.json.ObjectMap = .empty;
    try ok_params.put(arena, "device_id", .{ .string = &full_dev.device_id });
    var verified = try verifyOwnerDevice(std.testing.allocator, conn, .{ .object = ok_params });
    defer verified.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(&full_dev.device_id, verified.device_id);

    // 2. Narrowed Chat preset (lacks device:write) -> rejected fail-closed.
    var chat_grant = try access_store.createPairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .preset = .chat,
        .label = "Guest Phone",
    }, 1_200);
    defer chat_grant.clear();
    var chat_dev = try access_store.exchangePairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .grant_id = &chat_grant.grant_id,
        .pairing_token = .{ .bytes = &chat_grant.pairing_token },
        .device_label = "Guest Phone",
    }, 1_300);
    defer chat_dev.clear();

    var chat_params: std.json.ObjectMap = .empty;
    try chat_params.put(arena, "device_id", .{ .string = &chat_dev.device_id });
    try std.testing.expectError(error.OwnerAuthorityRequired, verifyOwnerDevice(std.testing.allocator, conn, .{ .object = chat_params }));

    // Monitor has device:write, for its notifications.
    var monitor_grant = try access_store.createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = access.ACCESS_PROTOCOL_VERSION, .preset = .monitor }, 1_320);
    defer monitor_grant.clear();
    var monitor_dev = try access_store.exchangePairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .grant_id = &monitor_grant.grant_id,
        .pairing_token = .{ .bytes = &monitor_grant.pairing_token },
        .device_label = "Monitor",
    }, 1_340);
    defer monitor_dev.clear();
    var monitor_params: std.json.ObjectMap = .empty;
    try monitor_params.put(arena, "device_id", .{ .string = &monitor_dev.device_id });
    try std.testing.expectError(error.OwnerAuthorityRequired, verifyOwnerDevice(std.testing.allocator, conn, .{ .object = monitor_params }));

    // 3. Supervised/capped device even with device:write -> rejected fail-closed.
    var sup_grant = try access_store.createPairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .scopes = &.{"device:write"},
        .max_access_mode = .supervised,
        .label = "Supervised Guest",
    }, 1_400);
    defer sup_grant.clear();
    var sup_dev = try access_store.exchangePairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .grant_id = &sup_grant.grant_id,
        .pairing_token = .{ .bytes = &sup_grant.pairing_token },
        .device_label = "Supervised Guest",
    }, 1_500);
    defer sup_dev.clear();

    var sup_params: std.json.ObjectMap = .empty;
    try sup_params.put(arena, "device_id", .{ .string = &sup_dev.device_id });
    try std.testing.expectError(error.OwnerAuthorityRequired, verifyOwnerDevice(std.testing.allocator, conn, .{ .object = sup_params }));
}

test "peer intro: endpoint selection skips unknown future transports and validates direct_https" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\[
        \\  {"kind":"hosted_relay_v2","https_url":"https://relay.verdeai.dev/r/abc"},
        \\  {"kind":"direct_https","https_url":"http://insecure.example.com"},
        \\  {"kind":"direct_https","https_url":"https://runtime.example.ts.net/"}
        \\]
    , .{});
    const chosen = (try selectSupportedEndpointAlloc(arena, parsed)).?;
    try std.testing.expectEqualStrings("direct_https", chosen.kind);
    try std.testing.expectEqualStrings("https://runtime.example.ts.net", chosen.https_url);
    try std.testing.expectEqualStrings("wss://runtime.example.ts.net/ws", chosen.wss_url.?);
}

test "peer intro: buildStatusAlloc propagates corrupt profile store error instead of revoking peers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);
    const bad_profiles = try std.fs.path.join(std.testing.allocator, &.{ base, "profiles.json" });
    defer std.testing.allocator.free(bad_profiles);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = bad_profiles, .data = "{not valid json" });

    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try peer_intro_store.initialize(conn);

    var router = remote_hosts.Router.init(std.testing.allocator, .{
        .profile_path = bad_profiles,
        .dependencies = .{ .durable_credentials = false },
    });
    defer router.deinit();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const res = buildStatusAlloc(
        arena_state.allocator(),
        std.testing.io,
        conn,
        &router,
        base,
        "rt_local",
        "inst_local",
        "Local",
        true,
        1_000,
    );
    try std.testing.expect(std.meta.isError(res));
}
