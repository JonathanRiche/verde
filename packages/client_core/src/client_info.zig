//! `device.client_info.v1`: tells the host which Verde app this is (platform,
//! version, build, OS, model class, locale) plus a few allowlisted
//! troubleshooting settings, so a companion can answer "is my phone on the
//! latest build?" or "why didn't I get a notification?".
//!
//! The platform sends a `client_info` event at start and on every foreground
//! (settings may have changed). The core keeps the latest sanitized record and
//! calls `device.client_info.report` whenever the connection becomes ready or
//! the app returns to the foreground, only when the host advertises the
//! capability. The gateway binds the report to the authenticated device; the
//! record never carries a device id, credential, token, URL or content.
//! Failures are silent: this is diagnostics, never user-facing state.
const std = @import("std");
const h = @import("host.zig");
const rpc = h.rpc;
const A = std.mem.Allocator;
const V = std.json.Value;
const E = h.ApiError;

pub const CAPABILITY = "device.client_info.v1";
pub const METHOD = "device.client_info.report";
const INTENT = "@client_info";

/// Sanitized record fields; booleans and the permission are optional
/// (null: the platform does not know or does not have the setting).
pub const State = struct {
    platform: []const u8 = "",
    app_version: []const u8 = "",
    build: []const u8 = "",
    os_version: []const u8 = "",
    device_model: []const u8 = "",
    locale: []const u8 = "",
    notification_permission: ?[]const u8 = null,
    app_lock_enabled: ?bool = null,
    background_restricted: ?bool = null,
    battery_optimized: ?bool = null,
    companion_bubble: ?bool = null,
    /// A report should go out at the next ready, advertised connection.
    due: bool = false,
    was_ready: bool = false,
    was_foreground: bool = false,
    rpc_id: ?u64 = null,
    /// This connection's report was answered, one way or the other.
    settled: bool = false,
    /// Reports the host took.
    accepted: u32 = 0,
};

const Class = enum { version, label, locale };
const PERMISSIONS = [_][]const u8{ "granted", "denied", "not_determined", "provisional" };

/// `client_info` event: validates the enums, sanitizes free text to the
/// host's allowlisted characters and bounds, and marks a report due.
pub fn set(tx: *h.Transaction, event: V) E!void {
    const Event = struct {
        platform: []const u8,
        app_version: []const u8,
        build: []const u8,
        os_version: []const u8 = "",
        device_model: []const u8 = "",
        locale: []const u8 = "",
        notification_permission: ?[]const u8 = null,
        app_lock_enabled: ?bool = null,
        background_restricted: ?bool = null,
        battery_optimized: ?bool = null,
        companion_bubble: ?bool = null,
    };
    const a = tx.allocator();
    const r = try h.decode(Event, a, event);
    if (!h.eq(r.platform, "android") and !h.eq(r.platform, "ios")) return error.InvalidArgument;
    if (r.notification_permission) |value| {
        for (PERMISSIONS) |known| {
            if (h.eq(value, known)) break;
        } else return error.InvalidArgument;
    }
    const s = &tx.state.client_info;
    s.platform = r.platform;
    s.app_version = try clean(a, r.app_version, 32, .version);
    s.build = try clean(a, r.build, 32, .version);
    if (s.app_version.len == 0 or s.build.len == 0) return error.InvalidArgument;
    s.os_version = try clean(a, r.os_version, 48, .label);
    s.device_model = try clean(a, r.device_model, 64, .label);
    s.locale = try clean(a, r.locale, 35, .locale);
    s.notification_permission = r.notification_permission;
    s.app_lock_enabled = r.app_lock_enabled;
    s.background_restricted = r.background_restricted;
    s.battery_optimized = r.battery_optimized;
    s.companion_bubble = r.companion_bubble;
    s.due = true;
}

/// Drains this module's result, then sends a due report when possible.
pub fn pump(tx: *h.Transaction) E!void {
    const s = &tx.state.client_info;
    const a = tx.allocator();
    if (s.rpc_id != null) {
        const count = tx.state.rpc.results.len;
        for (0..count) |_| {
            const result = rpc.takeResult(tx).?;
            if (result.intent_id == null or !h.eq(result.intent_id.?, INTENT)) {
                try append(a, &tx.state.rpc.results, result);
                continue;
            }
            // Diagnostics only: a refused or failed report is not retried
            // until the next connect or foreground.
            if (s.rpc_id.? == result.id) {
                s.rpc_id = null;
                s.settled = true;
                if (result.@"error" == null) s.accepted +%= 1;
            }
        }
    }
    const ready = tx.state.rpc.phase == .ready;
    const foreground = tx.state.lifecycle == .foreground;
    if ((ready and !s.was_ready) or (foreground and !s.was_foreground)) s.due = true;
    s.was_ready = ready;
    if (!ready) s.settled = false;
    s.was_foreground = foreground;
    if (!s.due or s.rpc_id != null or s.platform.len == 0) return;
    if (!ready or !foreground or !tx.state.network_available or !advertised(&tx.state)) return;
    if (!scoped(&tx.state, "device:read")) {
        s.due = false;
        return;
    }
    const params = .{
        .platform = s.platform,
        .app_version = s.app_version,
        .build = s.build,
        .os_version = s.os_version,
        .device_model = s.device_model,
        .locale = s.locale,
        .settings = .{
            .notification_permission = s.notification_permission,
            .app_lock_enabled = s.app_lock_enabled,
            .background_restricted = s.background_restricted,
            .battery_optimized = s.battery_optimized,
            .companion_bubble = s.companion_bubble,
        },
    };
    // Null settings are omitted: the host rejects unknown values, not absent ones.
    var value = try h.parse(a, try std.json.Stringify.valueAlloc(a, params, .{ .emit_null_optional_fields = false }));
    if (value.object.getPtr("settings")) |settings| if (settings.object.count() == 0) {
        _ = value.object.swapRemove("settings");
    };
    s.rpc_id = rpc.request(tx, "device.client_info.report", value, .{ .mutation = false, .intent_id = INTENT }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // Busy or between connections: stay due for the next pump.
        else => return,
    };
    s.due = false;
}

/// The host doesn't know yet that this is a phone: the report of this connection
/// is on its way. Never true for long, nor when no report will go out.
pub fn waiting(state: *const h.State) bool {
    const s = &state.client_info;
    return !s.settled and s.platform.len > 0 and advertised(state) and scoped(state, "device:read");
}

pub fn advertised(state: *const h.State) bool {
    for (state.rpc.runtime_capabilities) |name| if (h.eq(name, CAPABILITY)) return true;
    return false;
}

fn scoped(state: *const h.State, name: []const u8) bool {
    const credential = state.auth.credential orelse return false;
    for (credential.scopes) |s| if (h.eq(s, name)) return true;
    return false;
}

/// Drops characters the host would refuse and truncates to `max` bytes.
fn clean(a: A, text: []const u8, max: usize, class: Class) E![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (out.items.len >= max) break;
        const ok = std.ascii.isAlphanumeric(c) or switch (class) {
            .version => c == '.' or c == '-' or c == '_' or c == '+',
            .label => c == ' ' or c == '.' or c == '-' or c == '_' or c == '+' or c == '(' or c == ')' or c == ',' or c == '/',
            .locale => c == '-' or c == '_',
        };
        if (ok) try out.append(a, c);
    }
    return std.mem.trim(u8, out.items, " ");
}

fn append(a: A, list: *[]const rpc.Result, item: rpc.Result) E!void {
    const next = try a.alloc(rpc.Result, list.len + 1);
    @memcpy(next[0..list.len], list.*);
    next[list.len] = item;
    list.* = next;
}
