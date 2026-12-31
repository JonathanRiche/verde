//! Durable, daemon-owned pairing grants and scoped device verifiers.
//!
//! The tables live in the runtime's identity-bound `state.sqlite`. Raw grant
//! tokens and device credentials are zeroed by their owners,
//! and never enter SQLite or this module's logs.

const std = @import("std");
const zqlite = @import("zqlite");
const headless = @import("headless");

const access = headless.access_protocol;
const device_client_info = @import("device_client_info.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Digest = [Sha256.digest_length]u8;

const GRANT_VERIFIER_DOMAIN: []const u8 = "verde-pairing-grant-v1";
const DEVICE_VERIFIER_DOMAIN: []const u8 = "verde-device-credential-v1";
const BUSY_TIMEOUT_MS: u32 = 2_000;
pub const DEFAULT_RETENTION_MS: i64 = 30 * std.time.ms_per_day;
pub const MAX_ACTIVE_PAIRING_GRANTS: i64 = 32;
pub const MAX_RETAINED_PAIRING_GRANTS: i64 = 4096;
pub const MAX_ACTIVE_DEVICES: i64 = 256;
pub const MAX_RETAINED_DEVICES: i64 = 1024;

pub const PruneResult = struct {
    grants_removed: usize,
    devices_removed: usize,
};

/// Create the identity-bound access tables without advertising a network
/// capability. Public exchange is enabled only when the gateway enforcement
/// slice is installed as a whole.
pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(ACCESS_SCHEMA);
    try migrateScopeConstraints(conn);
    try migratePresetColumns(conn);
    try migrateBrowserColumns(conn);
}

// Nullable columns preserve the exact authority of existing devices and grants.
fn migratePresetColumns(conn: zqlite.Conn) !void {
    inline for (.{ "runtime_pairing_grants", "runtime_devices", "runtime_connect_devices" }) |table| {
        inline for (.{ "preset", "max_access_mode" }) |column| {
            var row = try conn.row("select name from pragma_table_info('" ++ table ++ "') where name = ?1", .{column});
            if (row) |*found| found.deinit() else try conn.execNoArgs("alter table " ++ table ++ " add column " ++ column ++ " text");
        }
    }
}

/// What a browser let in by approval has besides (docs/web-sign-in.md). Empty
/// for every other device, which stays until it is revoked.
fn migrateBrowserColumns(conn: zqlite.Conn) !void {
    inline for (.{
        .{ "runtime_pairing_grants", "device_kind text" },
        .{ "runtime_pairing_grants", "device_ttl_ms integer" },
        .{ "runtime_pairing_grants", "approved_by text" },
        .{ "runtime_pairing_grants", "approved_by_device text" },
        .{ "runtime_devices", "kind text" },
        .{ "runtime_devices", "expires_at_ms integer" },
        .{ "runtime_devices", "approved_by text" },
        .{ "runtime_devices", "approved_by_device text" },
    }) |column| {
        const name = comptime column[1][0..std.mem.indexOfScalar(u8, column[1], ' ').?];
        var row = try conn.row("select name from pragma_table_info('" ++ column[0] ++ "') where name = ?1", .{@as([]const u8, name)});
        if (row) |*found| found.deinit() else try conn.execNoArgs("alter table " ++ column[0] ++ " add column " ++ column[1]);
    }
}

pub const DeviceKind = enum { browser };

/// True for a row of `runtime_devices` whose time isn't over. By the real
/// clock, so that no caller can forget to pass one.
const NOT_EXPIRED = "(expires_at_ms is null or expires_at_ms > cast((julianday('now') - 2440587.5) * 86400000 as integer))";

fn storedEnum(comptime T: type, value: ?[]const u8) !?T {
    return if (value) |text| std.meta.stringToEnum(T, text) orelse return error.AccessStoreCorrupt else null;
}
fn enumName(value: anytype) ?[]const u8 {
    return if (value) |tag| @tagName(tag) else null;
}

const ACCESS_SCHEMA =
    \\create table if not exists runtime_pairing_grants (
    \\    grant_id text primary key check(length(grant_id) = 32),
    \\    verifier blob not null check(length(verifier) = 32),
    \\    label text,
    \\    scopes integer not null check(scopes > 0 and scopes <= 2047),
    \\    preset text,
    \\    max_access_mode text,
    \\    created_at_ms integer not null,
    \\    expires_at_ms integer not null,
    \\    consumed_at_ms integer,
    \\    revoked_at_ms integer
    \\);
    \\create table if not exists runtime_pairing_retries (
    \\    grant_id text primary key references runtime_pairing_grants(grant_id) on delete cascade,
    \\    nonce_hash blob not null check(length(nonce_hash) = 32)
    \\);
    \\create table if not exists runtime_devices (
    \\    device_id text primary key check(length(device_id) = 32),
    \\    grant_id text not null unique references runtime_pairing_grants(grant_id),
    \\    credential_verifier blob not null check(length(credential_verifier) = 32),
    \\    label text not null,
    \\    scopes integer not null check(scopes > 0 and scopes <= 2047),
    \\    preset text,
    \\    max_access_mode text,
    \\    created_at_ms integer not null,
    \\    last_used_at_ms integer,
    \\    revoked_at_ms integer
    \\);
    \\create table if not exists runtime_connect_devices (
    \\    device_id text primary key check(length(device_id) = 32),
    \\    connect_grant_id text not null unique,
    \\    connect_device_id text not null,
    \\    device_key_thumbprint text not null,
    \\    issuer text not null,
    \\    credential_verifier blob not null check(length(credential_verifier) = 32),
    \\    label text not null,
    \\    scopes integer not null check(scopes > 0 and scopes <= 2047),
    \\    preset text,
    \\    max_access_mode text,
    \\    created_at_ms integer not null,
    \\    last_used_at_ms integer,
    \\    revoked_at_ms integer
    \\);
    \\create index if not exists runtime_pairing_grants_created
    \\    on runtime_pairing_grants(created_at_ms desc);
    \\create index if not exists runtime_devices_created
    \\    on runtime_devices(created_at_ms desc);
    \\create index if not exists runtime_connect_devices_created
    \\    on runtime_connect_devices(created_at_ms desc);
;

/// SQLite cannot alter CHECK constraints. Rebuild only the three legacy access
/// tables, preserving stored masks, credentials, ids, and pairing retry hashes.
fn migrateScopeConstraints(conn: zqlite.Conn) !void {
    const tables = [_][]const u8{ "runtime_pairing_grants", "runtime_devices", "runtime_connect_devices" };
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var definitions: [tables.len]?[]const u8 = @splat(null);
    var needed = false;
    for (tables, 0..) |name, index| {
        var row = (try conn.row("select sql from sqlite_master where type='table' and name=?1", .{name})).?;
        defer row.deinit();
        const sql = row.text(0);
        if (std.mem.indexOf(u8, sql, "scopes <= 255") == null) continue;
        const body = std.mem.indexOfScalar(u8, sql, '(') orelse return error.AccessStoreCorrupt;
        definitions[index] = try std.mem.replaceOwned(u8, allocator, sql[body..], "scopes <= 255", "scopes <= 2047");
        needed = true;
    }
    if (!needed) return;
    var fk_row = (try conn.row("pragma foreign_keys", .{})).?;
    const foreign_keys = fk_row.int(0) != 0;
    fk_row.deinit();
    // Must happen outside the transaction. Re-enable the caller's enforcement
    // after commit or rollback; foreign_key_check still runs before commit.
    try conn.execNoArgs("pragma foreign_keys=off");
    defer if (foreign_keys) conn.execNoArgs("pragma foreign_keys=on") catch {};
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    for (tables, definitions) |name, definition| {
        const body = definition orelse continue;
        const sql = try std.fmt.allocPrintSentinel(allocator, "create table {s}_scope_upgrade {s}; insert into {s}_scope_upgrade select * from {s}; drop table {s}; alter table {s}_scope_upgrade rename to {s};", .{ name, body, name, name, name, name, name }, 0);
        try conn.execNoArgs(sql);
    }
    // Recreate the indexes dropped with their tables. IF NOT EXISTS also keeps
    // this safe for mixed databases where only a subset needed migration.
    try conn.execNoArgs(ACCESS_SCHEMA);
    if (try conn.row("pragma foreign_key_check", .{})) |result| {
        var row = result;
        row.deinit();
        return error.AccessStoreCorrupt;
    }
    try conn.commit();
}

/// Raw grant material issued exactly once to a local administrator.
pub const IssuedPairingGrant = struct {
    preset: ?access.PairingPreset = null,
    max_access_mode: ?access.AccessMode = null,
    grant_id: [access.GRANT_ID_HEX_BYTES]u8,
    pairing_token: [access.SECRET_HEX_BYTES]u8,
    expires_at_ms: i64,
    scope_mask: u16,

    pub fn clear(self: *IssuedPairingGrant) void {
        std.crypto.secureZero(u8, self.pairing_token[0..]);
        self.* = undefined;
    }

    pub fn toProtocol(
        self: *const IssuedPairingGrant,
        runtime_id: []const u8,
        instance_id: []const u8,
        scope_names: []const []const u8,
    ) access.PairingGrantCreateResult {
        return .{
            .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
            .runtime_id = runtime_id,
            .instance_id = instance_id,
            .grant_id = self.grant_id[0..],
            .pairing_token = .{ .bytes = self.pairing_token[0..] },
            .expires_at_ms = self.expires_at_ms,
            .scopes = scope_names,
            .preset = self.preset,
            .max_access_mode = self.max_access_mode,
        };
    }
};

/// Device credential returned after an atomic grant exchange or matching retry.
pub const IssuedDevice = struct {
    preset: ?access.PairingPreset = null,
    max_access_mode: ?access.AccessMode = null,
    device_id: [access.DEVICE_ID_HEX_BYTES]u8,
    device_credential: [access.SECRET_HEX_BYTES]u8,
    scope_mask: u16,

    pub fn clear(self: *IssuedDevice) void {
        std.crypto.secureZero(u8, self.device_credential[0..]);
        self.* = undefined;
    }

    pub fn toProtocol(
        self: *const IssuedDevice,
        runtime_id: []const u8,
        instance_id: []const u8,
        scope_names: []const []const u8,
    ) access.PairingGrantExchangeResult {
        return .{
            .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
            .runtime_id = runtime_id,
            .instance_id = instance_id,
            .device_id = self.device_id[0..],
            .device_credential = .{ .bytes = self.device_credential[0..] },
            .scopes = scope_names,
            .preset = self.preset,
            .max_access_mode = self.max_access_mode,
        };
    }
};

pub const OwnedPairingGrant = struct {
    preset: ?access.PairingPreset = null,
    max_access_mode: ?access.AccessMode = null,
    grant_id: []u8,
    label: ?[]u8,
    scope_mask: u16,
    created_at_ms: i64,
    expires_at_ms: i64,
    consumed_at_ms: ?i64,
    revoked_at_ms: ?i64,

    pub fn deinit(self: *OwnedPairingGrant, allocator: std.mem.Allocator) void {
        allocator.free(self.grant_id);
        if (self.label) |value| allocator.free(value);
        self.* = undefined;
    }
};

pub const OwnedPairingGrantList = struct {
    items: []OwnedPairingGrant,

    pub fn deinit(self: *OwnedPairingGrantList, allocator: std.mem.Allocator) void {
        for (self.items) |*item| item.deinit(allocator);
        allocator.free(self.items);
        self.* = undefined;
    }
};

pub const OwnedDevice = struct {
    preset: ?access.PairingPreset = null,
    max_access_mode: ?access.AccessMode = null,
    device_id: []u8,
    grant_id: ?[]u8,
    source: access.DeviceSource,
    source_id: ?[]u8,
    label: []u8,
    scope_mask: u16,
    created_at_ms: i64,
    last_used_at_ms: ?i64,
    revoked_at_ms: ?i64,

    pub fn deinit(self: *OwnedDevice, allocator: std.mem.Allocator) void {
        allocator.free(self.device_id);
        if (self.grant_id) |value| allocator.free(value);
        if (self.source_id) |value| allocator.free(value);
        allocator.free(self.label);
        self.* = undefined;
    }
};

pub const OwnedDeviceList = struct {
    items: []OwnedDevice,

    pub fn deinit(self: *OwnedDeviceList, allocator: std.mem.Allocator) void {
        for (self.items) |*item| item.deinit(allocator);
        allocator.free(self.items);
        self.* = undefined;
    }
};

/// Create a short-lived grant and persist only its domain-separated digest.
pub fn createPairingGrant(
    io: std.Io,
    conn: zqlite.Conn,
    request: access.PairingGrantCreateRequest,
    now_ms: i64,
) !IssuedPairingGrant {
    return createGrant(io, conn, request, null, now_ms);
}

pub const BrowserGrant = struct {
    /// How long the browser stays signed in once it is.
    ttl_ms: i64,
    /// The device that allowed it; null for this computer. The browser goes
    /// when that device does.
    approved_by: ?Approver,
};

pub const Approver = struct { device_id: []const u8, label: []const u8 };

/// The same, for a browser that a person let in.
pub fn createBrowserGrant(
    io: std.Io,
    conn: zqlite.Conn,
    request: access.PairingGrantCreateRequest,
    browser: BrowserGrant,
    now_ms: i64,
) !IssuedPairingGrant {
    if (browser.ttl_ms <= 0) return error.InvalidAccessTimestamp;
    if (browser.approved_by) |approver| {
        try access.validateDeviceId(approver.device_id);
        try access.validateDeviceLabel(approver.label);
    }
    return createGrant(io, conn, request, browser, now_ms);
}

fn createGrant(
    io: std.Io,
    conn: zqlite.Conn,
    request: access.PairingGrantCreateRequest,
    browser: ?BrowserGrant,
    now_ms: i64,
) !IssuedPairingGrant {
    try validateNow(now_ms);
    if (request.access_protocol_version != access.ACCESS_PROTOCOL_VERSION) {
        return error.IncompatibleAccessProtocol;
    }
    try access.validatePairingTtl(request.ttl_seconds);
    if (request.label) |label| try access.validateDeviceLabel(label);
    if (request.preset != null and request.scopes.len != 0) return error.DuplicateAccessScope;
    const preset: ?access.PairingPreset = if (request.scopes.len == 0) request.preset orelse .full else null;
    const scope_mask = try access.scopeMask(if (preset) |value| value.scopes() else request.scopes);
    const cap = if (preset) |value| value.maxAccessMode() orelse request.max_access_mode else request.max_access_mode;
    // A terminal and a process do what they are told without asking anybody.
    if (cap == .supervised and scope_mask & (access.scopeBit(.terminal_write) | access.scopeBit(.process_write)) != 0) return error.SupervisedDeviceRights;

    var issued: IssuedPairingGrant = .{
        .grant_id = try secureHex(access.GRANT_ID_BYTES, io),
        .pairing_token = try secureHex(access.SECRET_BYTES, io),
        .expires_at_ms = saturatingAdd(now_ms, @as(i64, request.ttl_seconds) * 1000),
        .scope_mask = scope_mask,
        .preset = preset,
        .max_access_mode = cap,
    };
    errdefer issued.clear();
    var verifier = secretVerifier(
        GRANT_VERIFIER_DOMAIN,
        issued.grant_id[0..],
        issued.pairing_token[0..],
    );
    defer std.crypto.secureZero(u8, verifier[0..]);

    try conn.execNoArgs("begin immediate");
    var transaction_open = true;
    defer if (transaction_open) conn.rollback();
    _ = try pruneLockedToLimits(
        conn,
        now_ms,
        DEFAULT_RETENTION_MS,
        MAX_RETAINED_PAIRING_GRANTS - 1,
        MAX_RETAINED_DEVICES,
    );
    if (try countRows(conn, "runtime_pairing_grants") >= MAX_RETAINED_PAIRING_GRANTS) {
        return error.PairingGrantRetentionLimitReached;
    }
    var active_row = (try conn.row(
        \\select count(*) from runtime_pairing_grants
        \\where consumed_at_ms is null and revoked_at_ms is null and expires_at_ms > ?1
    , .{now_ms})).?;
    const active_count = active_row.int(0);
    active_row.deinit();
    if (active_count >= MAX_ACTIVE_PAIRING_GRANTS) return error.TooManyActivePairingGrants;

    try conn.exec(
        \\insert into runtime_pairing_grants
        \\    (grant_id, verifier, label, scopes, created_at_ms, expires_at_ms, preset, max_access_mode,
        \\     device_kind, device_ttl_ms, approved_by, approved_by_device)
        \\values (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
    , .{
        issued.grant_id[0..],
        zqlite.blob(verifier[0..]),
        request.label,
        @as(i64, scope_mask),
        now_ms,
        issued.expires_at_ms,
        enumName(preset),
        enumName(cap),
        if (browser != null) @as(?[]const u8, @tagName(DeviceKind.browser)) else null,
        if (browser) |b| @as(?i64, b.ttl_ms) else null,
        if (browser) |b| if (b.approved_by) |approver| @as(?[]const u8, approver.label) else null else null,
        if (browser) |b| if (b.approved_by) |approver| @as(?[]const u8, approver.device_id) else null else null,
    });
    try conn.commit();
    transaction_open = false;
    return issued;
}

/// Consume a valid grant exactly once and atomically persist a new device
/// verifier. A matching nonce can recover that device until grant expiry.
/// Every invalid/expired/replayed grant returns the same error.
pub fn exchangePairingGrant(
    io: std.Io,
    conn: zqlite.Conn,
    request: access.PairingGrantExchangeRequest,
    now_ms: i64,
) !IssuedDevice {
    try validateNow(now_ms);
    if (request.access_protocol_version != access.ACCESS_PROTOCOL_VERSION) {
        return error.IncompatibleAccessProtocol;
    }
    access.validateGrantId(request.grant_id) catch return error.PairingGrantRejected;
    access.validateSecret(request.pairing_token.reveal()) catch return error.PairingGrantRejected;
    try access.validateDeviceLabel(request.device_label);
    if (request.client_nonce) |nonce| {
        access.validateGrantId(nonce) catch return error.PairingGrantRejected;
    }

    try conn.execNoArgs("begin immediate");
    var transaction_open = true;
    defer if (transaction_open) conn.rollback();
    var row = (try conn.row(
        \\select verifier, scopes, expires_at_ms, consumed_at_ms, revoked_at_ms, preset, max_access_mode
        \\from runtime_pairing_grants where grant_id = ?1
    , .{request.grant_id})) orelse return error.PairingGrantRejected;

    const stored_verifier = row.blob(0);
    const scope_mask = checkedScopeMask(row.int(1)) catch {
        row.deinit();
        return error.AccessStoreCorrupt;
    };
    const expires_at_ms = row.int(2);
    const consumed_at_ms = row.nullableInt(3);
    const revoked_at_ms = row.nullableInt(4);
    const preset = storedEnum(access.PairingPreset, row.nullableText(5)) catch |err| {
        row.deinit();
        return err;
    };
    const cap = storedEnum(access.AccessMode, row.nullableText(6)) catch |err| {
        row.deinit();
        return err;
    };
    var candidate = secretVerifier(
        GRANT_VERIFIER_DOMAIN,
        request.grant_id,
        request.pairing_token.reveal(),
    );
    defer std.crypto.secureZero(u8, candidate[0..]);
    if (stored_verifier.len != candidate.len or
        !std.crypto.timing_safe.eql(Digest, stored_verifier[0..@sizeOf(Digest)].*, candidate) or
        revoked_at_ms != null or now_ms >= expires_at_ms)
    {
        row.deinit();
        return error.PairingGrantRejected;
    }
    row.deinit();

    if (consumed_at_ms != null) {
        const nonce = request.client_nonce orelse return error.PairingGrantRejected;
        var retry = (try conn.row(
            \\select r.nonce_hash, d.device_id, d.credential_verifier, d.scopes
            \\from runtime_pairing_retries r join runtime_devices d on d.grant_id = r.grant_id
            \\where r.grant_id = ?1 and d.revoked_at_ms is null
        , .{request.grant_id})) orelse return error.PairingGrantRejected;
        defer retry.deinit();
        const nonce_hash = secretVerifier("verde-pairing-nonce-v1", request.grant_id, nonce);
        const stored_hash = retry.blob(0);
        if (stored_hash.len != nonce_hash.len or
            !std.crypto.timing_safe.eql(Digest, stored_hash[0..32].*, nonce_hash))
            return error.PairingGrantRejected;
        const device_id = retry.text(1);
        try access.validateDeviceId(device_id);
        var issued: IssuedDevice = .{
            .device_id = device_id[0..access.DEVICE_ID_HEX_BYTES].*,
            .device_credential = retryCredential(request, device_id),
            .scope_mask = try checkedScopeMask(retry.int(3)),
            .preset = preset,
            .max_access_mode = cap,
        };
        errdefer issued.clear();
        var verifier = secretVerifier(DEVICE_VERIFIER_DOMAIN, device_id, &issued.device_credential);
        defer std.crypto.secureZero(u8, &verifier);
        const stored = retry.blob(2);
        if (stored.len != verifier.len or
            !std.crypto.timing_safe.eql(Digest, stored[0..32].*, verifier))
            return error.PairingGrantRejected;
        try conn.commit();
        transaction_open = false;
        return issued;
    }

    // Capacity state is visible only after the one-time credential has been
    // proven. Invalid or replayed tokens retain one uniform rejection path and
    // cannot trigger retention maintenance.
    _ = try pruneLockedToLimits(
        conn,
        now_ms,
        DEFAULT_RETENTION_MS,
        MAX_RETAINED_PAIRING_GRANTS,
        MAX_RETAINED_DEVICES - 1,
    );
    if (try countAllDevices(conn) >= MAX_RETAINED_DEVICES) {
        return error.DeviceRetentionLimitReached;
    }
    const active_devices = try countActiveDevices(conn);
    if (active_devices >= MAX_ACTIVE_DEVICES) return error.TooManyActiveDevices;

    var issued: IssuedDevice = .{
        .device_id = try secureHex(access.DEVICE_ID_BYTES, io),
        .device_credential = try secureHex(access.SECRET_BYTES, io),
        .scope_mask = 0,
        .preset = preset,
        .max_access_mode = cap,
    };
    errdefer issued.clear();
    if (try deviceIdExists(conn, issued.device_id[0..])) return error.RandomCollision;
    if (request.client_nonce) |nonce| {
        issued.device_credential = retryCredential(request, &issued.device_id);
        const nonce_hash = secretVerifier("verde-pairing-nonce-v1", request.grant_id, nonce);
        try conn.exec(
            "insert into runtime_pairing_retries (grant_id, nonce_hash) values (?1, ?2)",
            .{ request.grant_id, zqlite.blob(&nonce_hash) },
        );
    }

    var device_verifier = secretVerifier(
        DEVICE_VERIFIER_DOMAIN,
        issued.device_id[0..],
        issued.device_credential[0..],
    );
    defer std.crypto.secureZero(u8, device_verifier[0..]);
    try conn.exec(
        \\insert into runtime_devices
        \\    (device_id, grant_id, credential_verifier, label, scopes, created_at_ms, preset, max_access_mode,
        \\     kind, expires_at_ms, approved_by, approved_by_device)
        \\select ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, device_kind, ?6 + device_ttl_ms, approved_by, approved_by_device
        \\from runtime_pairing_grants where grant_id = ?2
    , .{
        issued.device_id[0..],
        request.grant_id,
        zqlite.blob(device_verifier[0..]),
        request.device_label,
        @as(i64, scope_mask),
        now_ms,
        enumName(preset),
        enumName(cap),
    });
    try conn.exec(
        \\update runtime_pairing_grants set consumed_at_ms = ?2
        \\where grant_id = ?1 and consumed_at_ms is null and revoked_at_ms is null
    , .{ request.grant_id, now_ms });
    if (conn.changes() != 1) return error.PairingGrantRejected;
    try conn.commit();
    transaction_open = false;
    issued.scope_mask = scope_mask;
    return issued;
}

pub const ConnectDeviceInput = struct {
    connect_grant_id: []const u8,
    connect_device_id: []const u8,
    device_key_thumbprint: []const u8,
    issuer: []const u8,
    device_label: []const u8,
    scope_mask: u16,
    now_ms: i64,
};

/// Issue and insert one Connect-sourced local verifier inside the caller's
/// open transaction. The caller owns commit/rollback with grant consumption.
pub fn issueConnectDeviceLocked(
    io: std.Io,
    conn: zqlite.Conn,
    input: ConnectDeviceInput,
) !IssuedDevice {
    try validateNow(input.now_ms);
    try access.validateDeviceLabel(input.device_label);
    try access.validateScopeMask(input.scope_mask);
    _ = try pruneLockedToLimits(
        conn,
        input.now_ms,
        DEFAULT_RETENTION_MS,
        MAX_RETAINED_PAIRING_GRANTS,
        MAX_RETAINED_DEVICES - 1,
    );
    if (try countAllDevices(conn) >= MAX_RETAINED_DEVICES) return error.DeviceRetentionLimitReached;
    if (try countActiveDevices(conn) >= MAX_ACTIVE_DEVICES) return error.TooManyActiveDevices;

    var issued: IssuedDevice = .{
        .device_id = try secureHex(access.DEVICE_ID_BYTES, io),
        .device_credential = try secureHex(access.SECRET_BYTES, io),
        .scope_mask = input.scope_mask,
    };
    errdefer issued.clear();
    if (try deviceIdExists(conn, issued.device_id[0..])) return error.RandomCollision;
    var verifier = secretVerifier(
        DEVICE_VERIFIER_DOMAIN,
        issued.device_id[0..],
        issued.device_credential[0..],
    );
    defer std.crypto.secureZero(u8, verifier[0..]);
    try conn.exec(
        \\insert into runtime_connect_devices
        \\    (device_id, connect_grant_id, connect_device_id, device_key_thumbprint,
        \\     issuer, credential_verifier, label, scopes, created_at_ms)
        \\values (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
    , .{
        issued.device_id[0..],
        input.connect_grant_id,
        input.connect_device_id,
        input.device_key_thumbprint,
        input.issuer,
        zqlite.blob(verifier[0..]),
        input.device_label,
        @as(i64, input.scope_mask),
        input.now_ms,
    });
    return issued;
}

/// Verify a device credential in constant time, enforce scope subset, record
/// successful use, and return only the requested/granted mask. Keeping the
/// device's broader authorization private prevents a token adapter from
/// accidentally widening a least-privilege request.
pub fn authenticateDevice(
    conn: zqlite.Conn,
    device_id: []const u8,
    device_credential: []const u8,
    requested_scopes: []const []const u8,
    now_ms: i64,
) !u16 {
    try validateNow(now_ms);
    access.validateDeviceId(device_id) catch return error.DeviceAuthenticationRejected;
    access.validateSecret(device_credential) catch return error.DeviceAuthenticationRejected;
    const requested_mask = access.scopeMask(requested_scopes) catch
        return error.DeviceAuthenticationRejected;

    try conn.execNoArgs("begin immediate");
    var transaction_open = true;
    defer if (transaction_open) conn.rollback();
    var row = (try conn.row(
        \\select credential_verifier, scopes, revoked_at_ms, source from (
        \\    select credential_verifier, scopes, revoked_at_ms, 'pair' as source
        \\    from runtime_devices where device_id = ?1 and
    ++ " " ++ NOT_EXPIRED ++
        \\
        \\    union all
        \\    select credential_verifier, scopes, revoked_at_ms, 'connect' as source
        \\    from runtime_connect_devices where device_id = ?1
        \\)
    , .{device_id})) orelse return error.DeviceAuthenticationRejected;
    defer row.deinit();

    const stored_verifier = row.blob(0);
    const authorized_mask = try checkedScopeMask(row.int(1));
    const revoked_at_ms = row.nullableInt(2);
    const source = row.text(3);
    var candidate = secretVerifier(DEVICE_VERIFIER_DOMAIN, device_id, device_credential);
    defer std.crypto.secureZero(u8, candidate[0..]);
    if (stored_verifier.len != candidate.len or
        !std.crypto.timing_safe.eql(Digest, stored_verifier[0..@sizeOf(Digest)].*, candidate) or
        revoked_at_ms != null or
        !access.scopeMaskContains(authorized_mask, requested_mask))
    {
        return error.DeviceAuthenticationRejected;
    }

    if (std.mem.eql(u8, source, "pair")) {
        try conn.exec(
            "update runtime_devices set last_used_at_ms = ?2 where device_id = ?1 and revoked_at_ms is null",
            .{ device_id, now_ms },
        );
    } else if (std.mem.eql(u8, source, "connect")) {
        try conn.exec(
            "update runtime_connect_devices set last_used_at_ms = ?2 where device_id = ?1 and revoked_at_ms is null",
            .{ device_id, now_ms },
        );
    } else return error.AccessStoreCorrupt;
    if (conn.changes() != 1) return error.DeviceAuthenticationRejected;
    try conn.commit();
    transaction_open = false;
    return requested_mask;
}

/// Re-check an already authenticated device for every network operation.
/// This makes local revocation effective for short-lived access tokens and
/// WebSocket sessions without retaining the device credential in the gateway.
pub fn authorizeDevice(
    conn: zqlite.Conn,
    device_id: []const u8,
    required_scopes: []const []const u8,
) !u16 {
    access.validateDeviceId(device_id) catch return error.DeviceAuthorizationRejected;
    const required_mask = access.scopeMask(required_scopes) catch
        return error.DeviceAuthorizationRejected;
    var row = (try conn.row(
        \\select scopes, revoked_at_ms from (
        \\    select scopes, revoked_at_ms from runtime_devices where device_id = ?1 and
    ++ " " ++ NOT_EXPIRED ++
        \\
        \\    union all
        \\    select scopes, revoked_at_ms from runtime_connect_devices where device_id = ?1
        \\)
    ,
        .{device_id},
    )) orelse return error.DeviceAuthorizationRejected;
    defer row.deinit();
    const authorized_mask = try checkedScopeMask(row.int(0));
    if (row.nullableInt(1) != null or
        !access.scopeMaskContains(authorized_mask, required_mask))
    {
        return error.DeviceAuthorizationRejected;
    }
    return required_mask;
}

/// Revoke an unconsumed grant by deleting it; revoked grants are not retained.
/// Returns false when absent or already consumed.
pub fn revokePairingGrant(conn: zqlite.Conn, grant_id: []const u8, now_ms: i64) !bool {
    try access.validateGrantId(grant_id);
    try validateNow(now_ms);
    try conn.execNoArgs("begin immediate");
    var transaction_open = true;
    defer if (transaction_open) conn.rollback();
    try conn.exec(
        \\delete from runtime_pairing_grants
        \\where grant_id = ?1 and consumed_at_ms is null and revoked_at_ms is null
    , .{grant_id});
    const changed = conn.changes();
    // Foreign keys may be off on this connection; drop the retry row explicitly.
    if (changed == 1) try conn.exec("delete from runtime_pairing_retries where grant_id = ?1", .{grant_id});
    try conn.commit();
    transaction_open = false;
    return changed == 1;
}

/// Revoke a device by deleting its record and credential verifier outright;
/// revoked devices are not retained. Authentication of an unknown device id
/// fails closed exactly like a revoked one. Pair replay stays blocked by the
/// consumed grant; Connect replay by the bootstrap JWT's short expiry.
/// Browsers that the device let in go with it: whoever holds a lost phone may
/// have let in more than one.
/// No credential material is accepted here.
pub fn revokeDevice(conn: zqlite.Conn, device_id: []const u8, now_ms: i64) !bool {
    try access.validateDeviceId(device_id);
    try validateNow(now_ms);
    try conn.execNoArgs("begin immediate");
    var transaction_open = true;
    defer if (transaction_open) conn.rollback();
    try conn.exec("delete from runtime_devices where device_id = ?1", .{device_id});
    var changed = conn.changes();
    try conn.exec("delete from runtime_connect_devices where device_id = ?1", .{device_id});
    changed += conn.changes();
    if (changed > 0) {
        try conn.exec("delete from runtime_devices where kind = 'browser' and approved_by_device = ?1", .{device_id});
        try conn.exec("delete from runtime_pairing_grants where approved_by_device = ?1 and consumed_at_ms is null", .{device_id});
    }
    try conn.commit();
    transaction_open = false;
    return changed > 0;
}

/// List only non-secret grant metadata for local administration.
pub fn listPairingGrants(
    allocator: std.mem.Allocator,
    conn: zqlite.Conn,
    now_ms: i64,
) !OwnedPairingGrantList {
    _ = try prune(conn, now_ms, DEFAULT_RETENTION_MS);
    var items: std.ArrayList(OwnedPairingGrant) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }
    var rows = try conn.rows(
        \\select grant_id, label, scopes, created_at_ms, expires_at_ms,
        \\       consumed_at_ms, revoked_at_ms, preset, max_access_mode
        \\from runtime_pairing_grants order by created_at_ms desc, grant_id
    , .{});
    defer rows.deinit();
    while (rows.next()) |row| {
        const grant_id = row.text(0);
        try access.validateGrantId(grant_id);
        const label = row.nullableText(1);
        if (label) |value| try access.validateDeviceLabel(value);
        const owned_id = try allocator.dupe(u8, grant_id);
        errdefer allocator.free(owned_id);
        const owned_label = if (label) |value| try allocator.dupe(u8, value) else null;
        errdefer if (owned_label) |value| allocator.free(value);
        try items.append(allocator, .{
            .grant_id = owned_id,
            .label = owned_label,
            .scope_mask = try checkedScopeMask(row.int(2)),
            .created_at_ms = row.int(3),
            .expires_at_ms = row.int(4),
            .consumed_at_ms = row.nullableInt(5),
            .revoked_at_ms = row.nullableInt(6),
            .preset = try storedEnum(access.PairingPreset, row.nullableText(7)),
            .max_access_mode = try storedEnum(access.AccessMode, row.nullableText(8)),
        });
    }
    if (rows.err) |err| return err;
    return .{ .items = try items.toOwnedSlice(allocator) };
}

pub const OwnedSelfDevice = struct {
    preset: ?access.PairingPreset = null,
    max_access_mode: ?access.AccessMode = null,
    kind: ?DeviceKind = null,
    device_id: []u8,
    label: []u8,
    scope_mask: u16,
    created_at_ms: i64,
    last_used_at_ms: ?i64,

    pub fn deinit(self: *OwnedSelfDevice, allocator: std.mem.Allocator) void {
        allocator.free(self.device_id);
        allocator.free(self.label);
        self.* = undefined;
    }
};

/// Read one active device without exposing other devices or credential material.
pub fn getDevice(allocator: std.mem.Allocator, conn: zqlite.Conn, device_id: []const u8) !OwnedSelfDevice {
    try access.validateDeviceId(device_id);
    var row = (try conn.row(
        \\select label, scopes, created_at_ms, last_used_at_ms, preset, max_access_mode, kind from (
        \\ select device_id, label, scopes, created_at_ms, last_used_at_ms, revoked_at_ms, preset, max_access_mode, kind from runtime_devices where
    ++ " " ++ NOT_EXPIRED ++
        \\
        \\ union all
        \\ select device_id, label, scopes, created_at_ms, last_used_at_ms, revoked_at_ms, preset, max_access_mode, null from runtime_connect_devices
        \\) where device_id = ?1 and revoked_at_ms is null
    , .{device_id})) orelse return error.DeviceAuthorizationRejected;
    defer row.deinit();
    const owned_id = try allocator.dupe(u8, device_id);
    errdefer allocator.free(owned_id);
    const label = try allocator.dupe(u8, row.text(0));
    errdefer allocator.free(label);
    return .{
        .device_id = owned_id,
        .label = label,
        .scope_mask = try checkedScopeMask(row.int(1)),
        .created_at_ms = row.int(2),
        .last_used_at_ms = row.nullableInt(3),
        .preset = try storedEnum(access.PairingPreset, row.nullableText(4)),
        .max_access_mode = try storedEnum(access.AccessMode, row.nullableText(5)),
        .kind = try storedEnum(DeviceKind, row.nullableText(6)),
    };
}

pub const Browser = struct {
    device_id: []const u8,
    label: []const u8,
    preset: ?access.PairingPreset,
    created_at_ms: i64,
    last_used_at_ms: ?i64,
    expires_at_ms: i64,
    approved_by: ?[]const u8,
};

/// The browsers that are signed in by approval, newest first.
pub fn listBrowsers(arena: std.mem.Allocator, conn: zqlite.Conn, now_ms: i64) ![]const Browser {
    _ = try prune(conn, now_ms, DEFAULT_RETENTION_MS);
    var items: std.ArrayList(Browser) = .empty;
    var rows = try conn.rows(
        \\select device_id, label, preset, created_at_ms, last_used_at_ms, expires_at_ms, approved_by
        \\from runtime_devices where kind = 'browser' and revoked_at_ms is null and expires_at_ms > ?1
        \\order by created_at_ms desc, device_id
    , .{now_ms});
    defer rows.deinit();
    while (rows.next()) |row| try items.append(arena, .{
        .device_id = try arena.dupe(u8, row.text(0)),
        .label = try arena.dupe(u8, row.text(1)),
        .preset = try storedEnum(access.PairingPreset, row.nullableText(2)),
        .created_at_ms = row.int(3),
        .last_used_at_ms = row.nullableInt(4),
        .expires_at_ms = row.int(5),
        .approved_by = if (row.nullableText(6)) |text| try arena.dupe(u8, text) else null,
    });
    if (rows.err) |err| return err;
    return items.items;
}

/// Whether the device is a browser that was let in by approval.
pub fn isBrowser(conn: zqlite.Conn, device_id: []const u8) !bool {
    try access.validateDeviceId(device_id);
    var row = (try conn.row("select kind from runtime_devices where device_id = ?1", .{device_id})) orelse return false;
    defer row.deinit();
    return (try storedEnum(DeviceKind, row.nullableText(0))) == .browser;
}

/// The label of a device that may let a browser in, or null: one that says it is
/// a phone (`device_client_info.isReportedPhone`), with everything `full` gives
/// and no limit. No browser and no computer that a phone introduced, whatever
/// it says: on a computer an agent may be the one that asks.
pub fn signInApproverAlloc(allocator: std.mem.Allocator, conn: zqlite.Conn, device_id: []const u8) !?[]u8 {
    var device = getDevice(allocator, conn, device_id) catch |err| switch (err) {
        error.DeviceAuthorizationRejected, error.InvalidDeviceId => return null,
        else => return err,
    };
    defer device.deinit(allocator);
    if (device.kind != null or device.max_access_mode != null) return null;
    if (!access.scopeMaskContains(device.scope_mask, try access.scopeMask(access.PairingPreset.full.scopes()))) return null;
    if (!device_client_info.isReportedPhone(conn, device_id)) return null;
    if (try conn.row("select 1 from peer_devices where device_id = ?1", .{device_id})) |computer| {
        computer.deinit();
        return null;
    }
    return try allocator.dupe(u8, device.label);
}

/// List only non-secret device metadata for local administration.
pub fn listDevices(
    allocator: std.mem.Allocator,
    conn: zqlite.Conn,
    now_ms: i64,
) !OwnedDeviceList {
    _ = try prune(conn, now_ms, DEFAULT_RETENTION_MS);
    var items: std.ArrayList(OwnedDevice) = .empty;
    errdefer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }
    var rows = try conn.rows(
        \\select device_id, grant_id, label, scopes, created_at_ms,
        \\       last_used_at_ms, revoked_at_ms, preset, max_access_mode
        \\from runtime_devices order by created_at_ms desc, device_id
    , .{});
    defer rows.deinit();
    while (rows.next()) |row| {
        const device_id = row.text(0);
        const grant_id = row.text(1);
        const label = row.text(2);
        try access.validateDeviceId(device_id);
        try access.validateGrantId(grant_id);
        try access.validateDeviceLabel(label);
        const owned_device_id = try allocator.dupe(u8, device_id);
        errdefer allocator.free(owned_device_id);
        const owned_grant_id = try allocator.dupe(u8, grant_id);
        errdefer allocator.free(owned_grant_id);
        const owned_label = try allocator.dupe(u8, label);
        errdefer allocator.free(owned_label);
        try items.append(allocator, .{
            .device_id = owned_device_id,
            .grant_id = owned_grant_id,
            .source = .pair,
            .source_id = null,
            .label = owned_label,
            .scope_mask = try checkedScopeMask(row.int(3)),
            .created_at_ms = row.int(4),
            .last_used_at_ms = row.nullableInt(5),
            .revoked_at_ms = row.nullableInt(6),
            .preset = try storedEnum(access.PairingPreset, row.nullableText(7)),
            .max_access_mode = try storedEnum(access.AccessMode, row.nullableText(8)),
        });
    }
    if (rows.err) |err| return err;
    var connect_rows = try conn.rows(
        \\select device_id, connect_grant_id, label, scopes, created_at_ms,
        \\       last_used_at_ms, revoked_at_ms, preset, max_access_mode
        \\from runtime_connect_devices order by created_at_ms desc, device_id
    , .{});
    defer connect_rows.deinit();
    while (connect_rows.next()) |row| {
        const device_id = row.text(0);
        const source_id = row.text(1);
        const label = row.text(2);
        try access.validateDeviceId(device_id);
        try access.validateDeviceLabel(label);
        const owned_device_id = try allocator.dupe(u8, device_id);
        errdefer allocator.free(owned_device_id);
        const owned_source_id = try allocator.dupe(u8, source_id);
        errdefer allocator.free(owned_source_id);
        const owned_label = try allocator.dupe(u8, label);
        errdefer allocator.free(owned_label);
        try items.append(allocator, .{
            .device_id = owned_device_id,
            .grant_id = null,
            .source = .connect,
            .source_id = owned_source_id,
            .label = owned_label,
            .scope_mask = try checkedScopeMask(row.int(3)),
            .created_at_ms = row.int(4),
            .last_used_at_ms = row.nullableInt(5),
            .revoked_at_ms = row.nullableInt(6),
            .preset = try storedEnum(access.PairingPreset, row.nullableText(7)),
            .max_access_mode = try storedEnum(access.AccessMode, row.nullableText(8)),
        });
    }
    if (connect_rows.err) |err| return err;
    return .{ .items = try items.toOwnedSlice(allocator) };
}

/// Bound terminal audit history by age and count. Active grants/devices and
/// grants still referenced by retained devices are never pruned.
pub fn prune(conn: zqlite.Conn, now_ms: i64, retention_ms: i64) !PruneResult {
    try validateNow(now_ms);
    if (retention_ms < 0) return error.InvalidAccessRetention;
    try conn.execNoArgs("begin immediate");
    var transaction_open = true;
    defer if (transaction_open) conn.rollback();
    const result = try pruneLockedToLimits(
        conn,
        now_ms,
        retention_ms,
        MAX_RETAINED_PAIRING_GRANTS,
        MAX_RETAINED_DEVICES,
    );
    try conn.commit();
    transaction_open = false;
    return result;
}

fn pruneLockedToLimits(
    conn: zqlite.Conn,
    now_ms: i64,
    retention_ms: i64,
    grant_limit: i64,
    device_limit: i64,
) !PruneResult {
    if (grant_limit < 0 or device_limit < 0) return error.InvalidAccessRetention;
    const cutoff_ms = @max(@as(i64, 0), now_ms -| retention_ms);
    // Revoked records are never retained, regardless of age. Revocation now
    // deletes immediately; this also purges rows left by older builds.
    try conn.execNoArgs("delete from runtime_devices where revoked_at_ms is not null");
    var devices_removed = conn.changes();
    // A browser whose time is over leaves like a revoked one.
    try conn.exec("delete from runtime_devices where expires_at_ms <= ?1", .{now_ms});
    devices_removed += conn.changes();
    try conn.execNoArgs("delete from runtime_connect_devices where revoked_at_ms is not null");
    devices_removed += conn.changes();
    var device_excess = @max(@as(i64, 0), try countAllDevices(conn) - device_limit);
    if (device_excess > 0) {
        try conn.exec(
            \\delete from runtime_devices where device_id in (
            \\    select device_id from runtime_devices
            \\    where revoked_at_ms is not null
            \\    order by revoked_at_ms, created_at_ms, device_id
            \\    limit ?1
            \\)
        , .{device_excess});
        devices_removed += conn.changes();
        device_excess = @max(@as(i64, 0), try countAllDevices(conn) - device_limit);
    }
    if (device_excess > 0) {
        try conn.exec(
            \\delete from runtime_connect_devices where device_id in (
            \\    select device_id from runtime_connect_devices
            \\    where revoked_at_ms is not null
            \\    order by revoked_at_ms, created_at_ms, device_id
            \\    limit ?1
            \\)
        , .{device_excess});
        devices_removed += conn.changes();
    }
    try conn.exec(
        \\delete from runtime_pairing_grants
        \\where not exists (
        \\    select 1 from runtime_devices where runtime_devices.grant_id = runtime_pairing_grants.grant_id
        \\) and (
        \\    (consumed_at_ms is not null and consumed_at_ms <= ?1) or
        \\    revoked_at_ms is not null or
        \\    (consumed_at_ms is null and revoked_at_ms is null and expires_at_ms <= ?1)
        \\)
    , .{cutoff_ms});
    var grants_removed = conn.changes();
    const grant_excess = @max(@as(i64, 0), try countRows(conn, "runtime_pairing_grants") - grant_limit);
    if (grant_excess > 0) {
        try conn.exec(
            \\delete from runtime_pairing_grants where grant_id in (
            \\    select grant_id from runtime_pairing_grants
            \\    where not exists (
            \\        select 1 from runtime_devices
            \\        where runtime_devices.grant_id = runtime_pairing_grants.grant_id
            \\    ) and (
            \\        consumed_at_ms is not null or revoked_at_ms is not null or expires_at_ms <= ?1
            \\    )
            \\    order by coalesce(revoked_at_ms, consumed_at_ms, expires_at_ms),
            \\             created_at_ms, grant_id
            \\    limit ?2
            \\)
        , .{ now_ms, grant_excess });
        grants_removed += conn.changes();
    }
    // Also clean up without relying on the connection enabling foreign keys.
    try conn.exec(
        \\delete from runtime_pairing_retries where grant_id not in (
        \\    select grant_id from runtime_pairing_grants where expires_at_ms > ?1
        \\)
    , .{now_ms});
    return .{
        .grants_removed = grants_removed,
        .devices_removed = devices_removed,
    };
}

fn countRows(conn: zqlite.Conn, comptime table_name: []const u8) !i64 {
    var row = (try conn.row("select count(*) from " ++ table_name, .{})).?;
    defer row.deinit();
    const count = row.int(0);
    if (count < 0) return error.AccessStoreCorrupt;
    return count;
}

fn countAllDevices(conn: zqlite.Conn) !i64 {
    return try countRows(conn, "runtime_devices") + try countRows(conn, "runtime_connect_devices");
}

fn countActiveDevices(conn: zqlite.Conn) !i64 {
    var row = (try conn.row(
        \\select
        \\    (select count(*) from runtime_devices where revoked_at_ms is null and
    ++ " " ++ NOT_EXPIRED ++
        \\) +
        \\    (select count(*) from runtime_connect_devices where revoked_at_ms is null)
    , .{})).?;
    defer row.deinit();
    const count = row.int(0);
    if (count < 0) return error.AccessStoreCorrupt;
    return count;
}

fn deviceIdExists(conn: zqlite.Conn, device_id: []const u8) !bool {
    var row = (try conn.row(
        \\select exists(select 1 from runtime_devices where device_id = ?1) or
        \\       exists(select 1 from runtime_connect_devices where device_id = ?1)
    , .{device_id})).?;
    defer row.deinit();
    return row.int(0) != 0;
}

fn checkedScopeMask(value: i64) !u16 {
    if (value <= 0 or value > std.math.maxInt(u16)) return error.AccessStoreCorrupt;
    const mask: u16 = @intCast(value);
    access.validateScopeMask(mask) catch return error.AccessStoreCorrupt;
    return mask;
}

fn validateNow(now_ms: i64) !void {
    if (now_ms < 0) return error.InvalidAccessTimestamp;
}

fn saturatingAdd(base: i64, delta: i64) i64 {
    return std.math.add(i64, base, delta) catch std.math.maxInt(i64);
}

fn secureHex(comptime byte_len: usize, io: std.Io) ![byte_len * 2]u8 {
    var entropy: [byte_len]u8 = undefined;
    defer std.crypto.secureZero(u8, entropy[0..]);
    try std.Io.randomSecure(io, entropy[0..]);
    return std.fmt.bytesToHex(entropy, .lower);
}

// Reconstruct only while the client still proves both original secrets. Neither
// the grant verifier nor the stored nonce hash can derive a device credential.
fn retryCredential(request: access.PairingGrantExchangeRequest, device_id: []const u8) [access.SECRET_HEX_BYTES]u8 {
    var mac = std.crypto.auth.hmac.sha2.HmacSha256.init(request.pairing_token.reveal());
    defer std.crypto.secureZero(u8, std.mem.asBytes(&mac));
    mac.update("verde-pairing-retry-credential-v1\x00");
    mac.update(request.grant_id);
    mac.update(device_id);
    mac.update(request.client_nonce.?);
    var digest: Digest = undefined;
    defer std.crypto.secureZero(u8, &digest);
    mac.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn secretVerifier(domain: []const u8, id: []const u8, secret: []const u8) Digest {
    var hash = Sha256.init(.{});
    hash.update(domain);
    hash.update("\x00");
    hash.update(id);
    hash.update("\x00");
    hash.update(secret);
    var digest: Digest = undefined;
    hash.final(&digest);
    return digest;
}

test "pairing grant exchange is one-time, scoped, revocable, and verifier-only" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const path = try std.fs.path.joinZ(
        std.testing.allocator,
        &.{ path_buffer[0..path_len], "access.sqlite" },
    );
    defer std.testing.allocator.free(path);
    const conn = try zqlite.open(
        path,
        zqlite.OpenFlags.Create | zqlite.OpenFlags.NoFollow | zqlite.OpenFlags.EXResCode,
    );
    defer conn.close();
    try conn.busyTimeout(BUSY_TIMEOUT_MS);
    try conn.execNoArgs("pragma foreign_keys = on");
    try initialize(conn);

    var grant = try createPairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .label = "Test laptop",
        .ttl_seconds = 60,
        .scopes = &.{ "runtime:read", "chat:read", "chat:write" },
    }, 1_000);
    defer grant.clear();
    try std.testing.expectEqual(@as(usize, access.SECRET_HEX_BYTES), grant.pairing_token.len);

    var verifier_row = (try conn.row(
        "select verifier from runtime_pairing_grants where grant_id = ?1",
        .{grant.grant_id[0..]},
    )).?;
    defer verifier_row.deinit();
    try std.testing.expectEqual(@as(usize, @sizeOf(Digest)), verifier_row.blob(0).len);
    try std.testing.expect(!std.mem.eql(u8, verifier_row.blob(0), grant.pairing_token[0..@sizeOf(Digest)]));

    const exchange_request: access.PairingGrantExchangeRequest = .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .grant_id = grant.grant_id[0..],
        .pairing_token = .{ .bytes = grant.pairing_token[0..] },
        .device_label = "Test laptop",
    };
    var device = try exchangePairingGrant(std.testing.io, conn, exchange_request, 2_000);
    defer device.clear();
    try std.testing.expectError(
        error.PairingGrantRejected,
        exchangePairingGrant(std.testing.io, conn, exchange_request, 2_001),
    );

    var nonce_replay = exchange_request;
    nonce_replay.client_nonce = &@as([32]u8, @splat('c'));
    try std.testing.expectError(error.PairingGrantRejected, exchangePairingGrant(std.testing.io, conn, nonce_replay, 2_002));

    const requested_mask = try access.scopeMask(&.{ "runtime:read", "chat:write" });
    const granted_mask = try authenticateDevice(
        conn,
        device.device_id[0..],
        device.device_credential[0..],
        &.{ "runtime:read", "chat:write" },
        3_000,
    );
    try std.testing.expect(device.scope_mask != requested_mask);
    try std.testing.expectEqual(requested_mask, granted_mask);
    try std.testing.expectEqual(
        try access.scopeMask(&.{"runtime:read"}),
        try authorizeDevice(conn, device.device_id[0..], &.{"runtime:read"}),
    );
    try std.testing.expectError(
        error.DeviceAuthorizationRejected,
        authorizeDevice(conn, device.device_id[0..], &.{"terminal:write"}),
    );
    try std.testing.expectError(
        error.DeviceAuthenticationRejected,
        authenticateDevice(
            conn,
            device.device_id[0..],
            &@as([access.SECRET_HEX_BYTES]u8, @splat('0')),
            &.{"runtime:read"},
            3_001,
        ),
    );
    try std.testing.expectError(
        error.DeviceAuthenticationRejected,
        authenticateDevice(
            conn,
            device.device_id[0..],
            device.device_credential[0..],
            &.{"terminal:write"},
            3_002,
        ),
    );

    var grants = try listPairingGrants(std.testing.allocator, conn, 3_100);
    defer grants.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), grants.items.len);
    try std.testing.expect(grants.items[0].consumed_at_ms != null);
    var devices = try listDevices(std.testing.allocator, conn, 3_100);
    defer devices.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), devices.items.len);
    try std.testing.expectEqualStrings("Test laptop", devices.items[0].label);

    try std.testing.expect(try revokeDevice(conn, device.device_id[0..], 4_000));
    try std.testing.expect(!(try revokeDevice(conn, device.device_id[0..], 4_001)));
    try std.testing.expectError(
        error.DeviceAuthorizationRejected,
        authorizeDevice(conn, device.device_id[0..], &.{"runtime:read"}),
    );
    try std.testing.expectError(
        error.DeviceAuthenticationRejected,
        authenticateDevice(
            conn,
            device.device_id[0..],
            device.device_credential[0..],
            &.{"runtime:read"},
            4_002,
        ),
    );
}

test "pairing nonce recovers a lost response across connections only within TTL" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const path = try std.fs.path.joinZ(std.testing.allocator, &.{ path_buffer[0..path_len], "access.sqlite" });
    defer std.testing.allocator.free(path);
    const flags = zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode;
    const conn = try zqlite.open(path, flags);
    defer conn.close();
    try initialize(conn);
    try conn.execNoArgs("drop table runtime_pairing_retries");
    try initialize(conn); // Upgrade a database with the original access tables.
    var grant = try createPairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .ttl_seconds = 60,
        .scopes = &.{"runtime:read"},
    }, 1_000);
    defer grant.clear();
    var request: access.PairingGrantExchangeRequest = .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .grant_id = &grant.grant_id,
        .pairing_token = .{ .bytes = &grant.pairing_token },
        .device_label = "Phone",
        .client_nonce = "0123456789abcdef0123456789abcdef",
    };
    var first = try exchangePairingGrant(std.testing.io, conn, request, 2_000);
    defer first.clear();
    const reopened = try zqlite.open(path, flags);
    defer reopened.close();
    // Reconstruct from durable verifiers, with no gateway/daemon memory cache.
    request.device_label = "Retry label must not change the original device";
    var retry = try exchangePairingGrant(std.testing.io, reopened, request, 60_999);
    defer retry.clear();
    try std.testing.expectEqualSlices(u8, &first.device_id, &retry.device_id);
    try std.testing.expectEqualSlices(u8, &first.device_credential, &retry.device_credential);
    try std.testing.expectEqual(first.scope_mask, retry.scope_mask);
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "runtime_devices"));
    var devices = try listDevices(std.testing.allocator, conn, 60_999);
    defer devices.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Phone", devices.items[0].label);
    _ = try authenticateDevice(conn, &retry.device_id, &retry.device_credential, &.{"runtime:read"}, 60_999);
    var row = (try conn.row("select nonce_hash from runtime_pairing_retries", .{})).?;
    try std.testing.expectEqual(@as(usize, 32), row.blob(0).len);
    try std.testing.expect(!std.mem.eql(u8, row.blob(0), request.client_nonce.?));
    row.deinit();
    try std.testing.expectError(error.PairingGrantRejected, exchangePairingGrant(std.testing.io, conn, request, 61_000));
    const original_nonce = request.client_nonce;
    request.client_nonce = &@as([32]u8, @splat('f'));
    try std.testing.expectError(error.PairingGrantRejected, exchangePairingGrant(std.testing.io, conn, request, 3_000));
    request.client_nonce = null;
    try std.testing.expectError(error.PairingGrantRejected, exchangePairingGrant(std.testing.io, conn, request, 3_000));
    request.client_nonce = original_nonce;
    request.pairing_token = .{ .bytes = &@as([access.SECRET_HEX_BYTES]u8, @splat('0')) };
    try std.testing.expectError(error.PairingGrantRejected, exchangePairingGrant(std.testing.io, conn, request, 3_000));
    request.pairing_token = .{ .bytes = &grant.pairing_token };
    try std.testing.expect(try revokeDevice(conn, &first.device_id, 3_000));
    try std.testing.expectError(error.PairingGrantRejected, exchangePairingGrant(std.testing.io, conn, request, 3_001));
    _ = try prune(conn, 61_000, DEFAULT_RETENTION_MS);
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "runtime_pairing_retries"));
}

test "expired or revoked grants fail closed without creating devices" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const path = try std.fs.path.joinZ(
        std.testing.allocator,
        &.{ path_buffer[0..path_len], "access.sqlite" },
    );
    defer std.testing.allocator.free(path);
    const conn = try zqlite.open(path, zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs("pragma foreign_keys = on");
    try initialize(conn);

    var expired = try createPairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .ttl_seconds = 1,
        .scopes = &.{"runtime:read"},
    }, 10_000);
    defer expired.clear();
    const expired_request: access.PairingGrantExchangeRequest = .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .grant_id = expired.grant_id[0..],
        .pairing_token = .{ .bytes = expired.pairing_token[0..] },
        .device_label = "Expired device",
    };
    try std.testing.expectError(
        error.PairingGrantRejected,
        exchangePairingGrant(std.testing.io, conn, expired_request, 11_000),
    );

    var revoked = try createPairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .ttl_seconds = 60,
        .scopes = &.{"runtime:read"},
    }, 20_000);
    defer revoked.clear();
    try std.testing.expect(try revokePairingGrant(conn, revoked.grant_id[0..], 20_001));
    try std.testing.expect(!(try revokePairingGrant(conn, revoked.grant_id[0..], 20_002)));
    const revoked_request: access.PairingGrantExchangeRequest = .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .grant_id = revoked.grant_id[0..],
        .pairing_token = .{ .bytes = revoked.pairing_token[0..] },
        .device_label = "Revoked device",
    };
    try std.testing.expectError(
        error.PairingGrantRejected,
        exchangePairingGrant(std.testing.io, conn, revoked_request, 20_003),
    );
    var count_row = (try conn.row("select count(*) from runtime_devices", .{})).?;
    defer count_row.deinit();
    try std.testing.expectEqual(@as(i64, 0), count_row.int(0));
}

test "revocation deletes immediately while pruning bounds terminal audit history" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const path = try std.fs.path.joinZ(
        std.testing.allocator,
        &.{ path_buffer[0..path_len], "access.sqlite" },
    );
    defer std.testing.allocator.free(path);
    const conn = try zqlite.open(path, zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs("pragma foreign_keys = on");
    try initialize(conn);

    var consumed = try createPairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .ttl_seconds = 60,
        .scopes = &.{"runtime:read"},
    }, 1_000);
    defer consumed.clear();
    var device = try exchangePairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .grant_id = consumed.grant_id[0..],
        .pairing_token = .{ .bytes = consumed.pairing_token[0..] },
        .device_label = "Retained device",
    }, 1_100);
    defer device.clear();
    try std.testing.expect(try revokeDevice(conn, device.device_id[0..], 2_000));
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "runtime_devices"));

    var revoked = try createPairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .ttl_seconds = 60,
        .scopes = &.{"runtime:read"},
    }, 1_000);
    defer revoked.clear();
    try std.testing.expect(try revokePairingGrant(conn, revoked.grant_id[0..], 2_000));
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "runtime_pairing_grants"));

    var expired = try createPairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .ttl_seconds = 1,
        .scopes = &.{"runtime:read"},
    }, 1_000);
    defer expired.clear();

    // Legacy builds kept revoked rows; pruning purges them regardless of age.
    try conn.exec(
        "insert into runtime_devices (device_id, grant_id, credential_verifier, label, scopes, created_at_ms, last_used_at_ms, revoked_at_ms) values (?1, ?2, zeroblob(32), 'Legacy', 1, 1000, null, 2998)",
        .{ "30000000000000000000000000000001", consumed.grant_id[0..] },
    );

    // The consumed grant (now unreferenced) ages out at cutoff 1_999; the expired one does not yet.
    const before_cutoff = try prune(conn, 2_999, 1_000);
    try std.testing.expectEqual(@as(usize, 1), before_cutoff.devices_removed);
    try std.testing.expectEqual(@as(usize, 1), before_cutoff.grants_removed);
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "runtime_devices"));
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "runtime_pairing_grants"));

    const at_cutoff = try prune(conn, 3_000, 1_000);
    try std.testing.expectEqual(@as(usize, 0), at_cutoff.devices_removed);
    try std.testing.expectEqual(@as(usize, 1), at_cutoff.grants_removed);
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "runtime_devices"));
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "runtime_pairing_grants"));

    var active = try createPairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .ttl_seconds = 60,
        .scopes = &.{"runtime:read"},
    }, 100_000);
    defer active.clear();
    const active_prune = try prune(conn, 100_000, 0);
    try std.testing.expectEqual(@as(usize, 0), active_prune.devices_removed);
    try std.testing.expectEqual(@as(usize, 0), active_prune.grants_removed);
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "runtime_pairing_grants"));
}

test "push scope migration preserves legacy credentials retries and masks while accepting opt-in scopes" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const path = try std.fs.path.joinZ(a, &.{ buffer[0..len], "legacy.sqlite" });
    defer a.free(path);
    const conn = try zqlite.open(path, zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs("pragma foreign_keys=on");
    const legacy_sql = try std.mem.replaceOwned(u8, a, ACCESS_SCHEMA, "scopes <= 2047", "scopes <= 255");
    defer a.free(legacy_sql);
    const legacy_z = try a.dupeSentinel(u8, legacy_sql, 0);
    defer a.free(legacy_z);
    try conn.execNoArgs(legacy_z);
    try migrateBrowserColumns(conn); // Written with today's statements.
    var grant = try createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = access.ACCESS_PROTOCOL_VERSION, .ttl_seconds = 60, .scopes = &.{"runtime:read"} }, 1000);
    defer grant.clear();
    const request: access.PairingGrantExchangeRequest = .{ .access_protocol_version = access.ACCESS_PROTOCOL_VERSION, .grant_id = &grant.grant_id, .pairing_token = .{ .bytes = &grant.pairing_token }, .device_label = "Legacy", .client_nonce = &@as([32]u8, @splat('a')) };
    var device = try exchangePairingGrant(std.testing.io, conn, request, 2000);
    defer device.clear();
    var connect_device = try issueConnectDeviceLocked(std.testing.io, conn, .{ .connect_grant_id = "legacy-grant", .connect_device_id = "remote-phone", .device_key_thumbprint = "thumbprint", .issuer = "https://fixture.test", .device_label = "Legacy Connect", .scope_mask = access.scopeBit(.runtime_read), .now_ms = 2000 });
    defer connect_device.clear();
    try initialize(conn);
    try initialize(conn); // Upgrade is idempotent.
    try std.testing.expectEqual(access.scopeBit(.runtime_read), try authenticateDevice(conn, &device.device_id, &device.device_credential, &.{"runtime:read"}, 3000));
    try std.testing.expectEqual(access.scopeBit(.runtime_read), try authenticateDevice(conn, &connect_device.device_id, &connect_device.device_credential, &.{"runtime:read"}, 3000));
    try std.testing.expectError(error.DeviceAuthorizationRejected, authorizeDevice(conn, &device.device_id, &.{"device:write"}));
    var retried = try exchangePairingGrant(std.testing.io, conn, request, 3000);
    defer retried.clear();
    try std.testing.expect(std.mem.eql(u8, &device.device_credential, &retried.device_credential));
    try std.testing.expectEqualStrings(&device.device_id, &retried.device_id);
    var opted = try createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = access.ACCESS_PROTOCOL_VERSION, .ttl_seconds = 60, .scopes = &access.ALL_SCOPE_NAMES }, 4000);
    defer opted.clear();
    var opted_device = try exchangePairingGrant(std.testing.io, conn, .{ .access_protocol_version = access.ACCESS_PROTOCOL_VERSION, .grant_id = &opted.grant_id, .pairing_token = .{ .bytes = &opted.pairing_token }, .device_label = "Opted in" }, 5000);
    defer opted_device.clear();
    try std.testing.expectEqual(access.scopeBit(.device_write), try authorizeDevice(conn, &opted_device.device_id, &.{"device:write"}));
    var opted_connect = try issueConnectDeviceLocked(std.testing.io, conn, .{ .connect_grant_id = "new-grant", .connect_device_id = "new-phone", .device_key_thumbprint = "new-thumbprint", .issuer = "https://fixture.test", .device_label = "Connect opted in", .scope_mask = try access.scopeMask(&access.ALL_SCOPE_NAMES), .now_ms = 5000 });
    defer opted_connect.clear();
    try std.testing.expectEqual(access.scopeBit(.device_write), try authorizeDevice(conn, &opted_connect.device_id, &.{"device:write"}));
    try std.testing.expectError(error.ConstraintCheck, conn.exec("update runtime_devices set scopes=2048 where device_id=?1", .{&opted_device.device_id}));
    try std.testing.expectError(error.ConstraintCheck, conn.exec("update runtime_connect_devices set scopes=2048 where device_id=?1", .{&opted_connect.device_id}));
    try std.testing.expectError(error.ConstraintCheck, conn.exec("update runtime_pairing_grants set scopes=2048 where grant_id=?1", .{&opted.grant_id}));
    var fk = (try conn.row("pragma foreign_keys", .{})).?;
    defer fk.deinit();
    try std.testing.expectEqual(@as(i64, 1), fk.int(0));
    try std.testing.expect(try conn.row("pragma foreign_key_check", .{}) == null);
}

test "preset column migration keeps legacy masks and new defaults persist caps" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const path = try std.fs.path.joinZ(a, &.{ buffer[0..len], "presets.sqlite" });
    defer a.free(path);
    const conn = try zqlite.open(path, zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    const old = try std.mem.replaceOwned(u8, a, ACCESS_SCHEMA, "    preset text,\n    max_access_mode text,\n", "");
    defer a.free(old);
    const old_z = try a.dupeSentinel(u8, old, 0);
    defer a.free(old_z);
    try conn.execNoArgs(old_z);
    try conn.exec("insert into runtime_pairing_grants (grant_id, verifier, scopes, created_at_ms, expires_at_ms) values (?1, ?2, 255, 1000, 60000)", .{ &@as([32]u8, @splat('a')), zqlite.blob(&(@as([32]u8, @splat(1)))) });
    try conn.exec("insert into runtime_devices (device_id, grant_id, credential_verifier, label, scopes, created_at_ms) values (?1, ?2, ?3, 'Legacy', 255, 2000)", .{ &@as([32]u8, @splat('b')), &@as([32]u8, @splat('a')), zqlite.blob(&(@as([32]u8, @splat(2)))) });
    try initialize(conn);
    try initialize(conn);
    var old_device = try getDevice(a, conn, &@as([32]u8, @splat('b')));
    defer old_device.deinit(a);
    try std.testing.expectEqual(@as(u16, 255), old_device.scope_mask);
    try std.testing.expect(old_device.preset == null and old_device.max_access_mode == null);
    var full = try createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = 1 }, 3000);
    defer full.clear();
    try std.testing.expectEqual(@as(?access.PairingPreset, .full), full.preset);
    try std.testing.expectEqual(try access.scopeMask(&access.ALL_SCOPE_NAMES), full.scope_mask);
    try std.testing.expect(full.max_access_mode == null);
    var custom = try createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = 1, .scopes = access.PairingPreset.chat.scopes(), .max_access_mode = .supervised }, 4000);
    defer custom.clear();
    try std.testing.expect(custom.preset == null);
    var device = try exchangePairingGrant(std.testing.io, conn, .{ .access_protocol_version = 1, .grant_id = &custom.grant_id, .pairing_token = .{ .bytes = &custom.pairing_token }, .device_label = "Custom capped" }, 5000);
    defer device.clear();
    const reopened = try zqlite.open(path, zqlite.OpenFlags.EXResCode);
    defer reopened.close();
    var stored = try getDevice(a, reopened, &device.device_id);
    defer stored.deinit(a);
    try std.testing.expectEqual(@as(?access.AccessMode, .supervised), stored.max_access_mode);
    try std.testing.expect(stored.preset == null);
    try std.testing.expectError(error.DuplicateAccessScope, createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = 1, .preset = .chat, .scopes = &access.ALL_SCOPE_NAMES }, 6000));
}

test "a device limited to supervised work is given no terminal and no processes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const path = try std.fs.path.joinZ(std.testing.allocator, &.{ buffer[0..len], "rights.sqlite" });
    defer std.testing.allocator.free(path);
    const conn = try zqlite.open(path, zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);
    for ([_][]const []const u8{ &.{ "chat:write", "terminal:write" }, &.{"process:write"}, &access.ALL_SCOPE_NAMES }) |scopes| {
        try std.testing.expectError(error.SupervisedDeviceRights, createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = 1, .scopes = scopes, .max_access_mode = .supervised }, 1000));
        var full = try createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = 1, .scopes = scopes, .max_access_mode = .full_access }, 1000);
        full.clear();
    }
    try std.testing.expectError(error.SupervisedDeviceRights, createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = 1, .preset = .full, .max_access_mode = .supervised }, 1000));
    var chat = try createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = 1, .preset = .chat }, 1000);
    chat.clear();
}

test "pairing defaults: new pairings default to Full, explicit presets preserved, existing devices unchanged" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const path = try std.fs.path.joinZ(a, &.{ buffer[0..len], "t16_defaults.sqlite" });
    defer a.free(path);
    const conn = try zqlite.open(path, zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);

    // 1. Default grant without explicit preset or scopes produces Full device.
    var default_grant = try createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = 1 }, 1000);
    defer default_grant.clear();
    try std.testing.expectEqual(@as(?access.PairingPreset, .full), default_grant.preset);
    try std.testing.expectEqual(try access.scopeMask(access.PairingPreset.full.scopes()), default_grant.scope_mask);
    try std.testing.expect(default_grant.max_access_mode == null);
    var default_dev = try exchangePairingGrant(std.testing.io, conn, .{
        .access_protocol_version = 1,
        .grant_id = &default_grant.grant_id,
        .pairing_token = .{ .bytes = &default_grant.pairing_token },
        .device_label = "Default Laptop",
    }, 1100);
    defer default_dev.clear();
    try std.testing.expectEqual(@as(?access.PairingPreset, .full), default_dev.preset);

    // 2. Explicit Chat and Monitor presets are preserved with exact scopes/caps.
    var chat_grant = try createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = 1, .preset = .chat }, 1200);
    defer chat_grant.clear();
    try std.testing.expectEqual(@as(?access.PairingPreset, .chat), chat_grant.preset);
    try std.testing.expectEqual(@as(?access.AccessMode, .supervised), chat_grant.max_access_mode);

    var monitor_grant = try createPairingGrant(std.testing.io, conn, .{ .access_protocol_version = 1, .preset = .monitor }, 1300);
    defer monitor_grant.clear();
    try std.testing.expectEqual(@as(?access.PairingPreset, .monitor), monitor_grant.preset);
    try std.testing.expectEqual(try access.scopeMask(access.PairingPreset.monitor.scopes()), monitor_grant.scope_mask);
    var monitor_dev = try exchangePairingGrant(std.testing.io, conn, .{
        .access_protocol_version = 1,
        .grant_id = &monitor_grant.grant_id,
        .pairing_token = .{ .bytes = &monitor_grant.pairing_token },
        .device_label = "Monitor Phone",
    }, 1400);
    defer monitor_dev.clear();

    // 3. Reopening the store preserves the narrower device without widening.
    const reopened = try zqlite.open(path, zqlite.OpenFlags.EXResCode);
    defer reopened.close();
    try initialize(reopened);
    var stored_monitor = try getDevice(a, reopened, &monitor_dev.device_id);
    defer stored_monitor.deinit(a);
    try std.testing.expectEqual(@as(?access.PairingPreset, .monitor), stored_monitor.preset);
    try std.testing.expectEqual(try access.scopeMask(access.PairingPreset.monitor.scopes()), stored_monitor.scope_mask);
    try std.testing.expect((stored_monitor.scope_mask & access.scopeBit(.chat_write)) == 0);
}

test "a database from before browsers takes them, and they end by their date or with who let them in" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &buffer);
    const path = try std.fs.path.joinZ(a, &.{ buffer[0..len], "browsers.sqlite" });
    defer a.free(path);
    const conn = try zqlite.open(path, zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(ACCESS_SCHEMA);
    const phone: [32]u8 = @splat('b');
    try conn.exec("insert into runtime_pairing_grants (grant_id, verifier, scopes, created_at_ms, expires_at_ms) values (?1, ?2, 255, 1000, 60000)", .{ &@as([32]u8, @splat('a')), zqlite.blob(&(@as([32]u8, @splat(1)))) });
    try conn.exec("insert into runtime_devices (device_id, grant_id, credential_verifier, label, scopes, created_at_ms) values (?1, ?2, ?3, 'Phone', 255, 2000)", .{ &phone, &@as([32]u8, @splat('a')), zqlite.blob(&(@as([32]u8, @splat(2)))) });
    try initialize(conn);
    try initialize(conn);
    try std.testing.expect(!try isBrowser(conn, &phone));
    _ = try authorizeDevice(conn, &phone, &.{"chat:read"});

    var row = (try conn.row("select cast((julianday('now') - 2440587.5) * 86400000 as integer)", .{})).?;
    const now_ms = row.int(0);
    row.deinit();
    const Enter = struct {
        fn browser(c: zqlite.Conn, approver: ?Approver, ttl_ms: i64, at_ms: i64) !IssuedDevice {
            var grant = try createBrowserGrant(std.testing.io, c, .{ .access_protocol_version = 1, .preset = .full }, .{ .ttl_ms = ttl_ms, .approved_by = approver }, at_ms);
            defer grant.clear();
            return exchangePairingGrant(std.testing.io, c, .{ .access_protocol_version = 1, .grant_id = &grant.grant_id, .pairing_token = .{ .bytes = &grant.pairing_token }, .device_label = "Chrome on Android" }, at_ms);
        }
    };
    var by_phone = try Enter.browser(conn, .{ .device_id = &phone, .label = "Phone" }, 60_000, now_ms);
    defer by_phone.clear();
    var by_computer = try Enter.browser(conn, null, 60_000, now_ms);
    defer by_computer.clear();
    var over = try Enter.browser(conn, null, 1, now_ms - 60_000);
    defer over.clear();
    try std.testing.expect(try isBrowser(conn, &by_phone.device_id));
    try std.testing.expectError(error.DeviceAuthorizationRejected, authorizeDevice(conn, &over.device_id, &.{"chat:read"}));
    // Its own way out ends no other browser.
    try std.testing.expect(try revokeDevice(conn, &by_computer.device_id, now_ms));
    _ = try authorizeDevice(conn, &by_phone.device_id, &.{"chat:read"});
    // An approval that wasn't used yet goes too.
    var unused = try createBrowserGrant(std.testing.io, conn, .{ .access_protocol_version = 1, .preset = .full }, .{ .ttl_ms = 60_000, .approved_by = .{ .device_id = &phone, .label = "Phone" } }, now_ms);
    defer unused.clear();
    try std.testing.expect(try revokeDevice(conn, &phone, now_ms));
    try std.testing.expectError(error.DeviceAuthorizationRejected, authorizeDevice(conn, &by_phone.device_id, &.{"chat:read"}));
    try std.testing.expectError(error.PairingGrantRejected, exchangePairingGrant(std.testing.io, conn, .{ .access_protocol_version = 1, .grant_id = &unused.grant_id, .pairing_token = .{ .bytes = &unused.pairing_token }, .device_label = "Chrome on Android" }, now_ms));
}
