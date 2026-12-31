//! Which Verde app a paired device runs, for troubleshooting
//! (`device.client_info.v1`). Each phone reports a small allowlisted record
//! (`device.client_info.report`) on connect and foreground; the gateway
//! injects the authenticated `device_id`, so a client can only describe
//! itself. The daemon keeps the latest record per device in
//! `device_client_info`, deleted with the device by triggers, and serves it
//! read-only to the local MCP bridge (`device.client_info.get`, the
//! companion's `get_client_info`). Nothing here accepts or returns
//! credentials, tokens, push send tokens, URLs or message content.

const std = @import("std");
const zqlite = @import("zqlite");

pub const METHOD_REPORT = "device.client_info.report";
pub const METHOD_GET = "device.client_info.get";

/// Encoded report params above this are rejected (the record is ~300 bytes).
pub const MAX_REPORT_BYTES: usize = 2048;
/// A report older than this is `stale` even when the device was not used since.
pub const STALE_AFTER_MS: i64 = 7 * std.time.ms_per_day;
/// The device authenticated this long after its last report: it is probably
/// running a build that no longer reports (or reports failed), so `stale`.
pub const STALE_USE_MARGIN_MS: i64 = std.time.ms_per_day;

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists device_client_info (
    \\ device_id text primary key,
    \\ platform text not null,
    \\ report_json text not null,
    \\ reported_at_ms integer not null
    \\);
    \\create trigger if not exists device_client_info_revoke after update of revoked_at_ms on runtime_devices
    \\ when new.revoked_at_ms is not null begin delete from device_client_info where device_id = new.device_id; end;
    \\create trigger if not exists device_client_info_connect_revoke after update of revoked_at_ms on runtime_connect_devices
    \\ when new.revoked_at_ms is not null begin delete from device_client_info where device_id = new.device_id; end;
    \\create trigger if not exists device_client_info_delete after delete on runtime_devices
    \\ begin delete from device_client_info where device_id = old.device_id; end;
    \\create trigger if not exists device_client_info_connect_delete after delete on runtime_connect_devices
    \\ begin delete from device_client_info where device_id = old.device_id; end;
;

pub const Platform = enum { android, ios };
pub const NotificationPermission = enum { granted, denied, not_determined, provisional };

/// Allowlisted troubleshooting settings; absent means the client did not say.
pub const Settings = struct {
    notification_permission: ?NotificationPermission = null,
    app_lock_enabled: ?bool = null,
    /// Android: background data/activity restricted for the app.
    background_restricted: ?bool = null,
    /// Android: battery optimization applies (the app is not exempt).
    battery_optimized: ?bool = null,
    companion_bubble: ?bool = null,
};

/// The stored, validated report (also its canonical JSON).
pub const Report = struct {
    platform: Platform,
    app_version: []const u8,
    build: []const u8,
    os_version: []const u8 = "",
    device_model: []const u8 = "",
    locale: []const u8 = "",
    settings: Settings = .{},
};

const Field = struct { name: []const u8, max: usize, class: TextClass, required: bool = false };
const TextClass = enum { version, label, locale };
const TEXT_FIELDS = [_]Field{
    .{ .name = "app_version", .max = 32, .class = .version, .required = true },
    .{ .name = "build", .max = 32, .class = .version, .required = true },
    .{ .name = "os_version", .max = 48, .class = .label },
    .{ .name = "device_model", .max = 64, .class = .label },
    .{ .name = "locale", .max = 35, .class = .locale },
};
const BOOL_SETTINGS = [_][]const u8{ "app_lock_enabled", "background_restricted", "battery_optimized", "companion_bubble" };

/// Why a report was refused; `field` is a static allowlisted name or "".
pub const Rejection = struct { field: []const u8 = "", reason: []const u8 = "" };

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
}

/// Validate report params (gateway-injected `device_id` aside) against the
/// allowlist. Unknown keys, wrong types, unknown enum values, oversized or
/// unexpected characters reject the whole report. Strings borrow `params`.
pub fn parseReport(params: std.json.Value, rejection: *Rejection) error{InvalidReport}!Report {
    if (params != .object) return reject(rejection, "", "params must be an object");
    var report: Report = .{ .platform = .android, .app_version = "", .build = "" };
    var have_platform = false;
    var it = params.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "device_id")) continue;
        if (std.mem.eql(u8, key, "platform")) {
            if (value != .string) return reject(rejection, "platform", "must be android or ios");
            report.platform = std.meta.stringToEnum(Platform, value.string) orelse return reject(rejection, "platform", "must be android or ios");
            have_platform = true;
            continue;
        }
        if (std.mem.eql(u8, key, "settings")) {
            report.settings = try parseSettings(value, rejection);
            continue;
        }
        const field = textField(key) orelse return reject(rejection, "", "field not allowed");
        if (value != .string) return reject(rejection, field.name, "must be a string");
        if (!validText(value.string, field.max, field.class)) return reject(rejection, field.name, "too long or has unsupported characters");
        if (std.mem.eql(u8, field.name, "app_version")) report.app_version = value.string;
        if (std.mem.eql(u8, field.name, "build")) report.build = value.string;
        if (std.mem.eql(u8, field.name, "os_version")) report.os_version = value.string;
        if (std.mem.eql(u8, field.name, "device_model")) report.device_model = value.string;
        if (std.mem.eql(u8, field.name, "locale")) report.locale = value.string;
    }
    if (!have_platform) return reject(rejection, "platform", "required");
    if (report.app_version.len == 0) return reject(rejection, "app_version", "required");
    if (report.build.len == 0) return reject(rejection, "build", "required");
    return report;
}

/// Store `report` as `device_id`'s latest. The caller authorized the device.
pub fn record(conn: zqlite.Conn, allocator: std.mem.Allocator, device_id: []const u8, report: Report, now_ms: i64) !void {
    const json = try std.json.Stringify.valueAlloc(allocator, report, .{ .emit_null_optional_fields = false });
    defer allocator.free(json);
    try conn.exec(
        "insert into device_client_info(device_id,platform,report_json,reported_at_ms) values(?,?,?,?) " ++
            "on conflict(device_id) do update set platform=excluded.platform,report_json=excluded.report_json,reported_at_ms=excluded.reported_at_ms",
        .{ device_id, @tagName(report.platform), json, now_ms },
    );
}

/// Whether `device_id` has reported itself as an Android or iOS phone.
/// Paired browsers and paired computers never report those platforms.
pub fn isReportedPhone(conn: zqlite.Conn, device_id: []const u8) bool {
    if (device_id.len == 0) return false;
    var row = (conn.row("select platform from device_client_info where device_id = ?1", .{device_id}) catch return false) orelse return false;
    defer row.deinit();
    const platform = row.text(0);
    return std.mem.eql(u8, platform, "android") or std.mem.eql(u8, platform, "ios");
}

pub const Status = enum { current, stale, unknown };

pub fn status(reported_at_ms: ?i64, last_used_at_ms: ?i64, now_ms: i64) Status {
    const reported = reported_at_ms orelse return .unknown;
    if (now_ms - reported > STALE_AFTER_MS) return .stale;
    if (last_used_at_ms) |used| if (used - reported > STALE_USE_MARGIN_MS) return .stale;
    return .current;
}

/// Who sent the latest human message of a conversation.
pub const Origin = union(enum) {
    /// A paired device, by gateway-stamped id (`remote_message_actors`).
    device: []const u8,
    /// This computer: the desktop app or the owner's web session.
    local,
    /// No human message yet, or this store predates provenance.
    none,
};

/// The origin of `thread_id`'s latest human turn or steer. Automated turns
/// (crew reports, routines, companion-sent prompts) are skipped. Strings
/// live in `arena`. Missing tables (older stores) degrade to `.none`.
pub fn currentOrigin(conn: zqlite.Conn, arena: std.mem.Allocator, workspace_id: []const u8, thread_id: []const u8) !Origin {
    if (!try tableExists(conn, "chat_turns")) return .none;
    const has_senders = try tableExists(conn, "message_senders");
    var turn_started: ?i64 = null;
    {
        const sql = if (has_senders)
            "select started_at_ms from chat_turns t where workspace_id=?1 and local_thread_id=?2 " ++ HUMAN_TURN_FILTER ++
                " and not exists (select 1 from message_senders s where s.message_id = t.user_message_id) order by started_at_ms desc limit 1"
        else
            "select started_at_ms from chat_turns t where workspace_id=?1 and local_thread_id=?2 " ++ HUMAN_TURN_FILTER ++ " order by started_at_ms desc limit 1";
        if (try conn.row(sql, .{ workspace_id, thread_id })) |row| {
            defer row.deinit();
            turn_started = row.int(0);
        }
    }
    if (try tableExists(conn, "remote_message_actors")) {
        if (try conn.row(
            "select device_id, created_at_ms from remote_message_actors where workspace_id=?1 and thread_id=?2 order by created_at_ms desc limit 1",
            .{ workspace_id, thread_id },
        )) |row| {
            defer row.deinit();
            // A later local turn wins over an older phone message.
            if (turn_started == null or row.int(1) >= turn_started.?) return .{ .device = try arena.dupe(u8, row.text(0)) };
        }
    }
    return if (turn_started != null) .local else .none;
}

const HUMAN_TURN_FILTER = "and turn_id not like 'child-event:%' and turn_id not like 'remote-child-event:%' and turn_id not like 'schedule:%' and turn_id not like 'decision-delegated:%'";

pub const Request = struct {
    all: bool = false,
    /// The verified caller's conversation (from its caller token), if any.
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
};

/// The JSON result of `device.client_info.get`, allocated in `arena`.
/// Never includes device ids, credentials, tokens or push send tokens.
pub fn getJson(conn: zqlite.Conn, arena: std.mem.Allocator, request: Request, now_ms: i64) ![]u8 {
    const origin: Origin = if (request.workspace_id != null and request.thread_id != null)
        try currentOrigin(conn, arena, request.workspace_id.?, request.thread_id.?)
    else
        .none;
    const origin_device: ?[]const u8 = switch (origin) {
        .device => |id| id,
        else => null,
    };
    const opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    if (request.all) {
        const devices = try listDevices(conn, arena, origin_device, null, now_ms);
        return std.json.Stringify.valueAlloc(arena, .{ .devices = devices, .note = if (devices.len == 0) @as(?[]const u8, "No phones or other devices are paired with this computer.") else null }, opts);
    }
    if (request.thread_id == null) return error.CallerRequired;
    switch (origin) {
        .device => |id| {
            const found = try listDevices(conn, arena, origin_device, id, now_ms);
            if (found.len == 0) return std.json.Stringify.valueAlloc(arena, .{ .origin = "device", .note = "The device that sent the latest message is no longer paired." }, opts);
            return std.json.Stringify.valueAlloc(arena, .{ .origin = "device", .device = found[0] }, opts);
        },
        .local => return std.json.Stringify.valueAlloc(arena, .{ .origin = "local", .note = "The latest message came from this computer (the desktop app or its web session), not a paired phone. Pass all: true to list paired devices." }, opts),
        .none => return std.json.Stringify.valueAlloc(arena, .{ .origin = "unknown", .note = "No message in this conversation has a recorded origin yet. Pass all: true to list paired devices." }, opts),
    }
}

pub const SettingsView = Settings;

pub const DeviceView = struct {
    label: []const u8,
    status: Status,
    /// Set on the device that sent this conversation's latest message.
    this_conversation: ?bool = null,
    platform: ?[]const u8 = null,
    app_version: ?[]const u8 = null,
    build: ?[]const u8 = null,
    os_version: ?[]const u8 = null,
    device_model: ?[]const u8 = null,
    locale: ?[]const u8 = null,
    settings: ?SettingsView = null,
    /// The daemon's own record: a push registration exists (never the token).
    push_registered: bool,
    reported_at: ?[]const u8 = null,
    last_used_at: ?[]const u8 = null,
    paired_at: []const u8,
};

/// Active (non-revoked) devices of this runtime, newest first; one device
/// when `only` is set. Revoked rows are deleted on revocation, so they never
/// appear. Strings live in `arena`.
pub fn listDevices(conn: zqlite.Conn, arena: std.mem.Allocator, origin_device: ?[]const u8, only: ?[]const u8, now_ms: i64) ![]DeviceView {
    const sql = if (try tableExists(conn, "device_push_registrations"))
        listSql("exists(select 1 from device_push_registrations p where p.device_id = d.device_id)")
    else
        listSql("0");
    var rows = try conn.rows(sql, .{only});
    defer rows.deinit();
    var out: std.ArrayList(DeviceView) = .empty;
    while (rows.next()) |row| {
        const device_id = row.text(0);
        const last_used = row.nullableInt(3);
        const reported = row.nullableInt(5);
        var view: DeviceView = .{
            .label = try arena.dupe(u8, row.text(1)),
            .status = status(reported, last_used, now_ms),
            .this_conversation = if (origin_device) |id| (if (std.mem.eql(u8, id, device_id)) true else null) else null,
            .push_registered = row.int(6) != 0,
            .last_used_at = if (last_used) |ms| try isoAlloc(arena, ms) else null,
            .paired_at = try isoAlloc(arena, row.int(2)),
        };
        if (row.nullableText(4)) |json| {
            if (std.json.parseFromSliceLeaky(Report, arena, try arena.dupe(u8, json), .{ .ignore_unknown_fields = true, .allocate = .alloc_always })) |report| {
                view.platform = @tagName(report.platform);
                view.app_version = report.app_version;
                view.build = report.build;
                view.os_version = nonEmpty(report.os_version);
                view.device_model = nonEmpty(report.device_model);
                view.locale = nonEmpty(report.locale);
                view.settings = report.settings;
                view.reported_at = try isoAlloc(arena, reported.?);
            } else |_| view.status = .unknown;
        }
        try out.append(arena, view);
    }
    if (rows.err) |err| return err;
    return out.toOwnedSlice(arena);
}

fn listSql(comptime push_column: []const u8) []const u8 {
    return "select d.device_id, d.label, d.created_at_ms, d.last_used_at_ms, i.report_json, i.reported_at_ms, " ++ push_column ++
        " from (select device_id, label, created_at_ms, last_used_at_ms, revoked_at_ms from runtime_devices" ++
        " union all select device_id, label, created_at_ms, last_used_at_ms, revoked_at_ms from runtime_connect_devices) d" ++
        " left join device_client_info i on i.device_id = d.device_id" ++
        " where d.revoked_at_ms is null and (?1 is null or d.device_id = ?1) order by d.created_at_ms desc, d.device_id";
}

fn parseSettings(value: std.json.Value, rejection: *Rejection) error{InvalidReport}!Settings {
    if (value != .object) return reject(rejection, "settings", "must be an object");
    var settings: Settings = .{};
    var it = value.object.iterator();
    outer: while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const item = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "notification_permission")) {
            if (item != .string) return reject(rejection, "notification_permission", "must be granted, denied, not_determined or provisional");
            settings.notification_permission = std.meta.stringToEnum(NotificationPermission, item.string) orelse
                return reject(rejection, "notification_permission", "must be granted, denied, not_determined or provisional");
            continue;
        }
        inline for (BOOL_SETTINGS) |name| {
            if (std.mem.eql(u8, key, name)) {
                if (item != .bool) return reject(rejection, name, "must be a boolean");
                @field(settings, name) = item.bool;
                continue :outer;
            }
        }
        return reject(rejection, "settings", "setting not allowed");
    }
    return settings;
}

fn textField(key: []const u8) ?Field {
    for (TEXT_FIELDS) |field| if (std.mem.eql(u8, key, field.name)) return field;
    return null;
}

fn validText(text: []const u8, max: usize, class: TextClass) bool {
    if (text.len > max) return false;
    for (text) |c| {
        const ok = std.ascii.isAlphanumeric(c) or switch (class) {
            .version => c == '.' or c == '-' or c == '_' or c == '+',
            .label => c == ' ' or c == '.' or c == '-' or c == '_' or c == '+' or c == '(' or c == ')' or c == ',' or c == '/',
            .locale => c == '-' or c == '_',
        };
        if (!ok) return false;
    }
    return true;
}

fn reject(rejection: *Rejection, field: []const u8, reason: []const u8) error{InvalidReport} {
    rejection.* = .{ .field = field, .reason = reason };
    return error.InvalidReport;
}

fn nonEmpty(text: []const u8) ?[]const u8 {
    return if (text.len == 0) null else text;
}

/// `2026-12-07T10:04:05Z`.
fn isoAlloc(arena: std.mem.Allocator, ms: i64) ![]const u8 {
    const secs: u64 = @intCast(@max(@as(i64, 0), @divFloor(ms, std.time.ms_per_s)));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u32, month_day.day_index) + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    });
}

fn tableExists(conn: zqlite.Conn, name: []const u8) !bool {
    var row = (try conn.row("select 1 from sqlite_master where type='table' and name=?", .{name})) orelse return false;
    row.deinit();
    return true;
}

// ---- Tests ----------------------------------------------------------------

const access_store = @import("access_store.zig");
const testing = std.testing;

const Fixture = struct {
    conn: zqlite.Conn,
    arena: std.heap.ArenaAllocator,

    fn init() !Fixture {
        const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
        errdefer conn.close();
        try access_store.initialize(conn);
        try @import("push.zig").initialize(conn);
        try initialize(conn);
        return .{ .conn = conn, .arena = std.heap.ArenaAllocator.init(testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.conn.close();
    }

    fn pair(self: *Fixture, label: []const u8, now_ms: i64) ![32]u8 {
        var grant = try access_store.createPairingGrant(testing.io, self.conn, .{ .access_protocol_version = 1, .preset = .full }, now_ms);
        defer grant.clear();
        var device = try access_store.exchangePairingGrant(testing.io, self.conn, .{
            .access_protocol_version = 1,
            .grant_id = &grant.grant_id,
            .pairing_token = .{ .bytes = &grant.pairing_token },
            .device_label = label,
        }, now_ms + 1);
        defer device.clear();
        return device.device_id;
    }

    fn parse(self: *Fixture, json: []const u8) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena.allocator(), json, .{});
    }
};

fn expectRejected(f: *Fixture, json: []const u8, field: []const u8) !void {
    var rejection: Rejection = .{};
    try testing.expectError(error.InvalidReport, parseReport(try f.parse(json), &rejection));
    try testing.expectEqualStrings(field, rejection.field);
}

test "client info report: allowlist, enums, bounds and sensitive keys" {
    var f = try Fixture.init();
    defer f.deinit();
    var rejection: Rejection = .{};
    const ok = try parseReport(try f.parse(
        \\{"device_id":"injected","platform":"android","app_version":"0.9.3","build":"93","os_version":"Android 15 (API 35)",
        \\ "device_model":"Pixel 9","locale":"en-US","settings":{"notification_permission":"granted","app_lock_enabled":true,
        \\ "background_restricted":false,"battery_optimized":true,"companion_bubble":false}}
    ), &rejection);
    try testing.expectEqual(Platform.android, ok.platform);
    try testing.expectEqualStrings("Pixel 9", ok.device_model);
    try testing.expectEqual(@as(?NotificationPermission, .granted), ok.settings.notification_permission);
    try testing.expectEqual(@as(?bool, true), ok.settings.app_lock_enabled);

    // Unknown and sensitive keys are refused, never stored.
    for ([_][]const u8{ "send_token", "token", "pair_code", "host_url", "clipboard", "push_token" }) |key| {
        const json = try std.fmt.allocPrint(f.arena.allocator(), "{{\"platform\":\"ios\",\"app_version\":\"1\",\"build\":\"1\",\"{s}\":\"x\"}}", .{key});
        try expectRejected(&f, json, "");
    }
    try expectRejected(&f, "{\"platform\":\"ios\",\"app_version\":\"1\",\"build\":\"1\",\"settings\":{\"send_token\":\"abc\"}}", "settings");
    try expectRejected(&f, "{\"platform\":\"ios\",\"app_version\":\"1\",\"build\":\"1\",\"settings\":{\"notification_permission\":\"maybe\"}}", "notification_permission");
    try expectRejected(&f, "{\"platform\":\"ios\",\"app_version\":\"1\",\"build\":\"1\",\"settings\":{\"app_lock_enabled\":\"yes\"}}", "app_lock_enabled");
    try expectRejected(&f, "{\"platform\":\"windows\",\"app_version\":\"1\",\"build\":\"1\"}", "platform");
    try expectRejected(&f, "{\"app_version\":\"1\",\"build\":\"1\"}", "platform");
    try expectRejected(&f, "{\"platform\":\"ios\",\"build\":\"1\"}", "app_version");
    try expectRejected(&f, "{\"platform\":\"ios\",\"app_version\":\"1\",\"build\":\"1\",\"device_model\":\"https://10.0.0.2:8443\"}", "device_model");
    try expectRejected(&f, "{\"platform\":\"ios\",\"app_version\":\"1 2\",\"build\":\"1\"}", "app_version");
    try expectRejected(&f, "{\"platform\":\"ios\",\"app_version\":\"1\",\"build\":\"1\",\"locale\":\"en US\"}", "locale");
    const long_model = try std.fmt.allocPrint(f.arena.allocator(), "{{\"platform\":\"ios\",\"app_version\":\"1\",\"build\":\"1\",\"device_model\":\"{s}\"}}", .{&@as([65]u8, @splat('x'))});
    try expectRejected(&f, long_model, "device_model");
    try expectRejected(&f, "{\"platform\":\"ios\",\"app_version\":1,\"build\":\"1\"}", "app_version");
}

test "client info store: status, staleness, revoke cleanup, unknown for silent devices" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const day = std.time.ms_per_day;
    const now: i64 = 100 * day;
    const phone = try f.pair("Pixel", now - 10 * day);
    const old = try f.pair("Old iPhone", now - 20 * day);
    var rejection: Rejection = .{};
    const report = try parseReport(try f.parse("{\"platform\":\"android\",\"app_version\":\"0.9.3\",\"build\":\"93\",\"settings\":{\"companion_bubble\":true}}"), &rejection);
    try record(f.conn, testing.allocator, &phone, report, now - 1000);
    const push_key = @import("headless").push_seal.generateKeyPair(testing.io);
    var key_buffer: [43]u8 = undefined;
    try @import("push.zig").register(f.conn, testing.allocator, testing.io, &phone, "android", "secret-send-token", std.base64.url_safe_no_pad.Encoder.encode(&key_buffer, &push_key.public_key));

    const devices = try listDevices(f.conn, a, null, null, now);
    try testing.expectEqual(@as(usize, 2), devices.len);
    try testing.expectEqualStrings("Pixel", devices[0].label);
    try testing.expectEqual(Status.current, devices[0].status);
    try testing.expectEqualStrings("0.9.3", devices[0].app_version.?);
    try testing.expect(devices[0].push_registered);
    try testing.expectEqual(@as(?bool, true), devices[0].settings.?.companion_bubble);
    // Never reported: an older client.
    try testing.expectEqualStrings("Old iPhone", devices[1].label);
    try testing.expectEqual(Status.unknown, devices[1].status);
    try testing.expect(devices[1].app_version == null);

    const json = try getJson(f.conn, a, .{ .all = true }, now);
    try testing.expect(std.mem.indexOf(u8, json, "secret-send-token") == null);
    try testing.expect(std.mem.indexOf(u8, json, &phone) == null);
    try testing.expect(std.mem.indexOf(u8, json, "\"status\":\"unknown\"") != null);

    // Staleness: old reports and use well after the last report.
    try testing.expectEqual(Status.stale, status(now - 8 * day, null, now));
    try testing.expectEqual(Status.stale, status(now - 3 * day, now - 1000, now));
    try testing.expectEqual(Status.current, status(now - 3 * day, now - 3 * day + 60_000, now));
    try testing.expectEqual(Status.unknown, status(null, now, now));

    // Revocation deletes the report with the device.
    try testing.expect(try access_store.revokeDevice(f.conn, &phone, now));
    var row = try f.conn.row("select count(*) from device_client_info", .{});
    defer if (row) |*r| r.deinit();
    try testing.expectEqual(@as(i64, 0), row.?.int(0));
    try testing.expectEqual(@as(usize, 1), (try listDevices(f.conn, a, null, null, now)).len);
    _ = old;
}

test "client info origin: phone turn, later local turn, steer and automation" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const now: i64 = 50 * std.time.ms_per_day;
    const phone = try f.pair("Pixel", now - 1000);
    try f.conn.execNoArgs(
        \\create table chat_turns (turn_id text primary key, workspace_id text not null, local_thread_id text not null, started_at_ms integer not null, user_message_id text);
        \\create table message_senders (message_id text primary key);
        \\create table remote_message_actors (message_id text primary key, workspace_id text not null, thread_id text not null, turn_id text not null default '', device_id text not null, created_at_ms integer not null);
    );
    try testing.expect((try currentOrigin(f.conn, a, "ws", "t")) == .none);
    try testing.expectError(error.CallerRequired, getJson(f.conn, a, .{}, now));

    // A phone-started turn.
    try f.conn.exec("insert into chat_turns values('turn-1','ws','t',?,'m1')", .{now - 500});
    try f.conn.exec("insert into remote_message_actors values('m1','ws','t','turn-1',?,?)", .{ phone[0..], now - 500 });
    var origin = try currentOrigin(f.conn, a, "ws", "t");
    try testing.expectEqualStrings(&phone, origin.device);
    const one = try getJson(f.conn, a, .{ .workspace_id = "ws", .thread_id = "t" }, now);
    try testing.expect(std.mem.indexOf(u8, one, "\"origin\":\"device\"") != null);
    try testing.expect(std.mem.indexOf(u8, one, "\"label\":\"Pixel\"") != null);
    try testing.expect(std.mem.indexOf(u8, one, "\"status\":\"unknown\"") != null);

    // Crew reports and routines do not change the origin.
    try f.conn.exec("insert into chat_turns values('child-event:x','ws','t',?,'m2')", .{now - 400});
    try f.conn.exec("insert into chat_turns values('turn-c','ws','t',?,'m3')", .{now - 300});
    try f.conn.execNoArgs("insert into message_senders values('m3')");
    origin = try currentOrigin(f.conn, a, "ws", "t");
    try testing.expect(origin == .device);

    // A later desktop turn wins; a later phone steer wins again.
    try f.conn.exec("insert into chat_turns values('turn-2','ws','t',?,'m4')", .{now - 200});
    try testing.expect((try currentOrigin(f.conn, a, "ws", "t")) == .local);
    try f.conn.exec("insert into remote_message_actors values('turn:turn-2:steer:s','ws','t','turn-2',?,?)", .{ phone[0..], now - 100 });
    origin = try currentOrigin(f.conn, a, "ws", "t");
    try testing.expect(origin == .device);
    const all = try getJson(f.conn, a, .{ .all = true, .workspace_id = "ws", .thread_id = "t" }, now);
    try testing.expect(std.mem.indexOf(u8, all, "\"this_conversation\":true") != null);
}

test "client info origin degrades to none without provenance tables" {
    var f = try Fixture.init();
    defer f.deinit();
    try testing.expect((try currentOrigin(f.conn, f.arena.allocator(), "ws", "t")) == .none);
    const json = try getJson(f.conn, f.arena.allocator(), .{ .workspace_id = "ws", .thread_id = "t" }, 1000);
    try testing.expect(std.mem.indexOf(u8, json, "\"origin\":\"unknown\"") != null);
}
