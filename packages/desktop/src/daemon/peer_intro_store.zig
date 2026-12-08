//! Durable side tables for owner-authorized peer host introductions (`peer.introduce.v1`).
//!
//! Tracks:
//! - Short-lived grants issued for peer introductions (`peer_introduction_grants`)
//! - Active peer-introduced inbound devices (`peer_devices`)
//! - Outbound profiles created via peer introduction (`peer_outbound_profiles`)
//! - Durable revocation tombstones (`peer_revocations`) so intentional revocations
//!   or profile removals stick until an explicit owner-initiated `force_reintroduce`.
//!
//! All tables are additive side tables created at store open without bumping
//! the SQLite schema version. Raw secrets never enter SQLite.

const std = @import("std");
const zqlite = @import("zqlite");

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists peer_introduction_grants (
    \\ grant_id text primary key check(length(grant_id) = 32),
    \\ peer_runtime_id text not null check(length(peer_runtime_id) = 32),
    \\ introduced_by_device_id text not null check(length(introduced_by_device_id) = 32),
    \\ created_at_ms integer not null
    \\);
    \\create table if not exists peer_devices (
    \\ device_id text primary key check(length(device_id) = 32),
    \\ peer_runtime_id text not null check(length(peer_runtime_id) = 32),
    \\ introduced_by_device_id text not null check(length(introduced_by_device_id) = 32),
    \\ created_at_ms integer not null
    \\);
    \\create index if not exists peer_devices_runtime_idx on peer_devices(peer_runtime_id);
    \\create table if not exists peer_outbound_profiles (
    \\ target_runtime_id text primary key check(length(target_runtime_id) = 32),
    \\ profile_id text not null,
    \\ device_id text not null check(length(device_id) = 32),
    \\ introduced_by_device_id text not null check(length(introduced_by_device_id) = 32),
    \\ created_at_ms integer not null,
    \\ updated_at_ms integer not null
    \\);
    \\create table if not exists peer_revocations (
    \\ peer_runtime_id text not null check(length(peer_runtime_id) = 32),
    \\ direction text not null check(direction in ('inbound','outbound')),
    \\ reason text not null default '',
    \\ revoked_at_ms integer not null,
    \\ primary key (peer_runtime_id, direction)
    \\);
    \\create table if not exists peer_intro_authorizations (
    \\ device_id text primary key check(length(device_id) = 32),
    \\ authorized_at_ms integer not null,
    \\ revoked_at_ms integer
    \\);
    \\create table if not exists peer_intro_grant_authorizations (
    \\ grant_id text primary key check(length(grant_id) = 32),
    \\ created_at_ms integer not null
    \\);
;

pub const Direction = enum {
    inbound,
    outbound,

    pub fn wireName(self: Direction) []const u8 {
        return @tagName(self);
    }
};

pub const RevocationRecord = struct {
    peer_runtime_id: []const u8,
    direction: []const u8,
    reason: []const u8,
    revoked_at_ms: i64,
};

pub const OutboundProfile = struct {
    target_runtime_id: []const u8,
    profile_id: []const u8,
    device_id: []const u8,
    introduced_by_device_id: []const u8,
    created_at_ms: i64,
    updated_at_ms: i64,
};

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
}

/// Associates a freshly minted one-time pairing grant with the target peer
/// runtime_id and the owner mobile device that authorized it.
pub fn recordGrant(
    conn: zqlite.Conn,
    grant_id: []const u8,
    peer_runtime_id: []const u8,
    introduced_by_device_id: []const u8,
    now_ms: i64,
) !void {
    try conn.exec(
        \\insert or replace into peer_introduction_grants
        \\ (grant_id, peer_runtime_id, introduced_by_device_id, created_at_ms)
        \\values (?1, ?2, ?3, ?4)
    , .{ grant_id, peer_runtime_id, introduced_by_device_id, now_ms });
}

/// Records explicit host-owner opt-in on a pairing grant (`allow_peer_intro: true`)
/// so the resulting paired device is authorized for transitive peer introductions.
pub fn markGrantAllowsPeerIntro(
    conn: zqlite.Conn,
    grant_id: []const u8,
    now_ms: i64,
) !void {
    try conn.exec(
        \\insert or replace into peer_intro_grant_authorizations
        \\ (grant_id, created_at_ms)
        \\values (?1, ?2)
    , .{ grant_id, now_ms });
}

/// Explicitly grants or revokes transitive peer-introduction authority for a
/// paired device on this host. Legacy and shared full-access devices start
/// unauthorized (`false`) until explicitly authorized here.
pub fn setDeviceAuthorized(
    conn: zqlite.Conn,
    device_id: []const u8,
    authorized: bool,
    now_ms: i64,
) !void {
    if (authorized) {
        try conn.exec(
            \\insert or replace into peer_intro_authorizations
            \\ (device_id, authorized_at_ms, revoked_at_ms)
            \\values (?1, ?2, null)
        , .{ device_id, now_ms });
    } else {
        try conn.exec(
            \\insert into peer_intro_authorizations
            \\ (device_id, authorized_at_ms, revoked_at_ms)
            \\values (?1, ?2, ?2)
            \\on conflict(device_id) do update set revoked_at_ms = ?2
        , .{ device_id, now_ms });
    }
}

/// Returns true ONLY if the host owner has explicitly authorized `device_id`
/// for transitive peer introductions and not subsequently revoked it.
pub fn isDeviceAuthorized(conn: zqlite.Conn, device_id: []const u8) !bool {
    var row = (try conn.row(
        "select 1 from peer_intro_authorizations where device_id = ?1 and revoked_at_ms is null",
        .{device_id},
    )) orelse return false;
    row.deinit();
    return true;
}

/// Called after `access_store.exchangePairingGrant` succeeds on the target host.
/// Promotes any explicit `allow_peer_intro` grant opt-in to `peer_intro_authorizations`,
/// and if `grant_id` was minted by `peer.introduce.grant`, records the new device
/// in `peer_devices` and removes the consumed grant mapping.
pub fn onGrantExchanged(
    conn: zqlite.Conn,
    grant_id: []const u8,
    device_id: []const u8,
    now_ms: i64,
) !void {
    if (try conn.row(
        "select 1 from peer_intro_grant_authorizations where grant_id = ?1",
        .{grant_id},
    )) |auth_row| {
        auth_row.deinit();
        try setDeviceAuthorized(conn, device_id, true, now_ms);
        try conn.exec("delete from peer_intro_grant_authorizations where grant_id = ?1", .{grant_id});
    }

    var row = (try conn.row(
        "select peer_runtime_id, introduced_by_device_id from peer_introduction_grants where grant_id = ?1",
        .{grant_id},
    )) orelse return;
    var peer_rt_buf: [32]u8 = undefined;
    var intro_buf: [32]u8 = undefined;
    const peer_rt = row.text(0);
    const intro_by = row.text(1);
    if (peer_rt.len != 32 or intro_by.len != 32) {
        row.deinit();
        return;
    }
    @memcpy(&peer_rt_buf, peer_rt);
    @memcpy(&intro_buf, intro_by);
    row.deinit();

    try conn.exec(
        \\insert or replace into peer_devices
        \\ (device_id, peer_runtime_id, introduced_by_device_id, created_at_ms)
        \\values (?1, ?2, ?3, ?4)
    , .{ device_id, peer_rt_buf[0..], intro_buf[0..], now_ms });
    try conn.exec("delete from peer_introduction_grants where grant_id = ?1", .{grant_id});
    // A successful exchange clears any stale inbound revocation for that peer.
    try conn.exec(
        "delete from peer_revocations where peer_runtime_id = ?1 and direction = 'inbound'",
        .{peer_rt_buf[0..]},
    );
}

/// Called when a device is revoked on this host (`device.revoke` / `daemon.access.device.revoke`).
/// If the device belonged to a peer-introduced host, writes a durable `'inbound'`
/// revocation tombstone so automatic mobile introductions will not silently re-pair it.
pub fn onDeviceRevoked(
    conn: zqlite.Conn,
    device_id: []const u8,
    now_ms: i64,
) !bool {
    try conn.exec(
        "update peer_intro_authorizations set revoked_at_ms = ?2 where device_id = ?1 and revoked_at_ms is null",
        .{ device_id, now_ms },
    );
    var row = (try conn.row(
        "select peer_runtime_id from peer_devices where device_id = ?1",
        .{device_id},
    )) orelse return false;
    var peer_rt_buf: [32]u8 = undefined;
    const peer_rt = row.text(0);
    if (peer_rt.len != 32) {
        row.deinit();
        return false;
    }
    @memcpy(&peer_rt_buf, peer_rt);
    row.deinit();

    try recordRevocation(conn, peer_rt_buf[0..], .inbound, "device_revoked", now_ms);
    try conn.exec("delete from peer_devices where device_id = ?1", .{device_id});
    return true;
}

pub fn recordRevocation(
    conn: zqlite.Conn,
    peer_runtime_id: []const u8,
    direction: Direction,
    reason: []const u8,
    now_ms: i64,
) !void {
    try conn.exec(
        \\insert or replace into peer_revocations
        \\ (peer_runtime_id, direction, reason, revoked_at_ms)
        \\values (?1, ?2, ?3, ?4)
    , .{ peer_runtime_id, direction.wireName(), reason, now_ms });
}

pub fn clearRevocation(
    conn: zqlite.Conn,
    peer_runtime_id: []const u8,
    direction: Direction,
) !void {
    try conn.exec(
        "delete from peer_revocations where peer_runtime_id = ?1 and direction = ?2",
        .{ peer_runtime_id, direction.wireName() },
    );
}

pub fn isRevoked(
    conn: zqlite.Conn,
    peer_runtime_id: []const u8,
    direction: Direction,
) !bool {
    var row = (try conn.row(
        "select 1 from peer_revocations where peer_runtime_id = ?1 and direction = ?2",
        .{ peer_runtime_id, direction.wireName() },
    )) orelse return false;
    row.deinit();
    return true;
}

pub fn recordOutboundProfile(
    conn: zqlite.Conn,
    target_runtime_id: []const u8,
    profile_id: []const u8,
    device_id: []const u8,
    introduced_by_device_id: []const u8,
    now_ms: i64,
) !void {
    try conn.exec(
        \\insert into peer_outbound_profiles
        \\ (target_runtime_id, profile_id, device_id, introduced_by_device_id, created_at_ms, updated_at_ms)
        \\values (?1, ?2, ?3, ?4, ?5, ?5)
        \\on conflict(target_runtime_id) do update set
        \\ profile_id = excluded.profile_id,
        \\ device_id = excluded.device_id,
        \\ introduced_by_device_id = excluded.introduced_by_device_id,
        \\ updated_at_ms = excluded.updated_at_ms
    , .{ target_runtime_id, profile_id, device_id, introduced_by_device_id, now_ms });
    try clearRevocation(conn, target_runtime_id, .outbound);
}

/// Checks every tracked outbound peer profile against the runtime IDs and
/// profile IDs currently present in `runtime-profiles.json`. Any tracked peer
/// whose profile was deleted by the user (via desktop UI or `verde runtime remove`)
/// becomes a durable `'outbound'` revocation tombstone so it is not silently re-added.
pub fn reconcileRemovedOutboundProfiles(
    conn: zqlite.Conn,
    arena: std.mem.Allocator,
    present_runtime_ids: []const []const u8,
    now_ms: i64,
) !usize {
    var tracked: std.ArrayList([]const u8) = .empty;
    {
        var rows = try conn.rows("select target_runtime_id from peer_outbound_profiles", .{});
        defer rows.deinit();
        while (rows.next()) |row| {
            try tracked.append(arena, try arena.dupe(u8, row.text(0)));
        }
        if (rows.err) |err| return err;
    }

    var tombstoned: usize = 0;
    for (tracked.items) |target_rid| {
        var still_present = false;
        for (present_runtime_ids) |rid| {
            if (std.mem.eql(u8, rid, target_rid)) {
                still_present = true;
                break;
            }
        }
        if (!still_present) {
            try recordRevocation(conn, target_rid, .outbound, "profile_removed", now_ms);
            try conn.exec("delete from peer_outbound_profiles where target_runtime_id = ?1", .{target_rid});
            tombstoned += 1;
        }
    }
    return tombstoned;
}

pub fn listRevocationsAlloc(conn: zqlite.Conn, arena: std.mem.Allocator) ![]RevocationRecord {
    var out: std.ArrayList(RevocationRecord) = .empty;
    var rows = try conn.rows(
        "select peer_runtime_id, direction, reason, revoked_at_ms from peer_revocations order by revoked_at_ms desc, peer_runtime_id asc",
        .{},
    );
    defer rows.deinit();
    while (rows.next()) |row| {
        try out.append(arena, .{
            .peer_runtime_id = try arena.dupe(u8, row.text(0)),
            .direction = try arena.dupe(u8, row.text(1)),
            .reason = try arena.dupe(u8, row.text(2)),
            .revoked_at_ms = row.int(3),
        });
    }
    if (rows.err) |err| return err;
    return out.items;
}

/// Removes stale unconsumed grant metadata older than 1 hour.
pub fn pruneExpiredGrants(conn: zqlite.Conn, now_ms: i64) !void {
    const cutoff = now_ms - 60 * 60 * 1000;
    try conn.exec("delete from peer_introduction_grants where created_at_ms < ?1", .{cutoff});
}

// ---- Tests ---------------------------------------------------------------------

test "peer intro store: grant exchange records peer device and revocation sticks until cleared" {
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);

    const grant_id = "11111111111111111111111111111111";
    const peer_rt = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const phone_dev = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const peer_dev = "cccccccccccccccccccccccccccccccc";

    try recordGrant(conn, grant_id, peer_rt, phone_dev, 1_000);
    try onGrantExchanged(conn, grant_id, peer_dev, 1_500);
    try std.testing.expect(!(try isRevoked(conn, peer_rt, .inbound)));

    // Revoking the peer's device records an inbound revocation tombstone.
    try std.testing.expect(try onDeviceRevoked(conn, peer_dev, 2_000));
    try std.testing.expect(try isRevoked(conn, peer_rt, .inbound));
    // Revoking an unknown/non-peer device returns false.
    try std.testing.expect(!(try onDeviceRevoked(conn, phone_dev, 2_100)));

    // Clearing the tombstone (force_reintroduce) unblocks future introductions.
    try clearRevocation(conn, peer_rt, .inbound);
    try std.testing.expect(!(try isRevoked(conn, peer_rt, .inbound)));
}

test "peer intro store: removing an outbound peer profile tombstones that peer" {
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target_rt = "dddddddddddddddddddddddddddddddd";
    const dev_id = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee";
    const phone_dev = "ffffffffffffffffffffffffffffffff";

    try recordOutboundProfile(conn, target_rt, "profile-target", dev_id, phone_dev, 1_000);
    try std.testing.expectEqual(@as(usize, 0), try reconcileRemovedOutboundProfiles(conn, arena, &.{target_rt}, 2_000));
    try std.testing.expect(!(try isRevoked(conn, target_rt, .outbound)));

    // Profile removed from disk -> automatically tombstoned.
    try std.testing.expectEqual(@as(usize, 1), try reconcileRemovedOutboundProfiles(conn, arena, &.{}, 3_000));
    try std.testing.expect(try isRevoked(conn, target_rt, .outbound));

    const revocations = try listRevocationsAlloc(conn, arena);
    try std.testing.expectEqual(@as(usize, 1), revocations.len);
    try std.testing.expectEqualStrings(target_rt, revocations[0].peer_runtime_id);
    try std.testing.expectEqualStrings("outbound", revocations[0].direction);
    try std.testing.expectEqualStrings("profile_removed", revocations[0].reason);
}

test "peer intro store: positive host authorization fails closed for legacy full devices and promotes opted-in grants" {
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);

    const legacy_dev = "11111111111111111111111111111111";
    const optin_grant = "22222222222222222222222222222222";
    const optin_dev = "33333333333333333333333333333333";

    // Legacy / shared Full device has no row -> unauthorized.
    try std.testing.expect(!(try isDeviceAuthorized(conn, legacy_dev)));

    // Explicit owner authorization enables it; revoking disables it.
    try setDeviceAuthorized(conn, legacy_dev, true, 1_000);
    try std.testing.expect(try isDeviceAuthorized(conn, legacy_dev));
    try setDeviceAuthorized(conn, legacy_dev, false, 2_000);
    try std.testing.expect(!(try isDeviceAuthorized(conn, legacy_dev)));

    // Grant marked allow_peer_intro promotes on exchange, and device revoke clears it.
    try markGrantAllowsPeerIntro(conn, optin_grant, 3_000);
    try onGrantExchanged(conn, optin_grant, optin_dev, 3_500);
    try std.testing.expect(try isDeviceAuthorized(conn, optin_dev));
    _ = try onDeviceRevoked(conn, optin_dev, 4_000);
    try std.testing.expect(!(try isDeviceAuthorized(conn, optin_dev)));
}
