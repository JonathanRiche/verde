//! `device.client_info.v1`: the core reports the platform's sanitized record
//! once per ready connection or foreground, only to hosts that advertise it.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const client_info = @import("client_info.zig");
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const V = std.json.Value;
const config =
    \\{"api_version":1,"host_id":"info","label":"Info","https_url":"https://host.example","wss_url":"wss://host.example/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":7}
;
const scopes: []const []const u8 = &.{ "chat:read", "chat:write", "runtime:read", "device:read" };
const record = .{
    .platform = "android",
    .app_version = "0.9.3",
    .build = "93",
    .os_version = "Android 15 (API 35)",
    .device_model = "Pixel 9 \"Pro\" <script>",
    .locale = "en-US",
    .notification_permission = "granted",
    .app_lock_enabled = false,
    .companion_bubble = true,
};

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    host: h.Host,
    now: i64 = 1,

    fn init(granted: []const []const u8, capabilities: []const []const u8) !Fixture {
        var host = try h.Host.init(std.testing.allocator, config);
        errdefer host.deinit();
        var tx = try h.Transaction.init(&host);
        defer tx.deinit();
        tx.state.lifecycle = .foreground;
        tx.state.network_available = true;
        tx.state.auth.profile_loaded = false;
        tx.state.auth.credential = .{ .runtime_id = "0123456789abcdef0123456789abcdef", .device_id = "fixture", .device_credential = "fixture", .scopes = granted };
        try rpc.attachBearer(&tx, "fixture-token", "0123456789abcdef0123456789abcdef", "fixture-pin");
        tx.state.rpc.instance_id = "00112233445566778899aabbccddeeff";
        tx.state.rpc.phase = .ready;
        tx.state.rpc.runtime_capabilities = capabilities;
        const output = try tx.commit(&host, std.testing.allocator);
        std.testing.allocator.free(output);
        return .{ .arena = .init(std.testing.allocator), .host = host };
    }
    fn deinit(f: *Fixture) void {
        f.host.deinit();
        f.arena.deinit();
    }
    fn a(f: *Fixture) std.mem.Allocator {
        return f.arena.allocator();
    }
    fn event(f: *Fixture, tag: []const u8, payload: anytype) !void {
        var v = try h.parseLimit(f.a(), try h.encode(f.a(), payload), h.MAX_HTTP_INPUT);
        if (v != .object) v = .{ .object = .empty };
        try v.object.put(f.a(), "type", .{ .string = tag });
        try v.object.put(f.a(), "api_version", .{ .integer = 1 });
        try v.object.put(f.a(), "now_ms", .{ .integer = f.now });
        try v.object.put(f.a(), "wall_time_ms", .{ .integer = 1790363191000 + f.now });
        f.now += 1;
        _ = try f.host.handle(try h.encode(f.a(), v), f.a());
    }
    fn reports(f: *Fixture) usize {
        var n: usize = 0;
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, client_info.METHOD)) {
            n += 1;
        };
        return n;
    }
    fn reportCall(f: *Fixture) !rpc.Call {
        for (f.host.state.rpc.calls) |c| if (h.eq(c.method, client_info.METHOD)) return c;
        return error.MissingRequest;
    }
    fn params(f: *Fixture) !V {
        const c = try f.reportCall();
        const bytes = try @import("auth.zig").decode64(f.a(), c.body_base64);
        return p.get(try h.parse(f.a(), bytes), "params");
    }
    fn reply(f: *Fixture) !void {
        const c = try f.reportCall();
        const body = try std.fmt.allocPrint(f.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"accepted\":true}}}}", .{c.id});
        try f.event("http_response", .{ .effect_id = c.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = 200, .headers = .{}, .body_base64 = try rpc.encodeBase64(f.a(), body), .@"error" = @as(?u8, null) });
    }
};

test "client info is reported to an advertising host with a sanitized allowlisted record" {
    var f = try Fixture.init(scopes, &.{client_info.CAPABILITY});
    defer f.deinit();
    try f.event("client_info", record);
    try std.testing.expectEqual(@as(usize, 1), f.reports());
    const sent = try f.params();
    try eql("android", p.s(sent, "platform"));
    try eql("0.9.3", p.s(sent, "app_version"));
    try eql("Pixel 9 Pro script", p.s(sent, "device_model"));
    try eql("granted", p.s(p.get(sent, "settings"), "notification_permission"));
    try expect(p.get(p.get(sent, "settings"), "companion_bubble").bool);
    // Never a device id or an unset setting.
    try expect(p.get(sent, "device_id") == .null);
    try expect(p.get(p.get(sent, "settings"), "battery_optimized") == .null);

    // In flight: a second record waits, then goes out once the first finishes.
    try f.event("client_info", record);
    try std.testing.expectEqual(@as(usize, 1), f.reports());
    try f.reply();
    try std.testing.expectEqual(@as(usize, 1), f.reports());
    try f.reply();
    try std.testing.expectEqual(@as(usize, 0), f.reports());
    try expect(!f.host.state.client_info.due);

    // Returning to the foreground makes a report due again; it goes out once connected.
    try f.event("background", .{ .grace_ms = @as(u32, 0) });
    try std.testing.expectEqual(@as(usize, 0), f.reports());
    try f.event("foreground", .{});
    try expect(f.host.state.client_info.due or f.reports() == 1);
}

test "client info is not reported to older hosts or without device scope" {
    var old = try Fixture.init(scopes, &.{});
    defer old.deinit();
    try old.event("client_info", record);
    try std.testing.expectEqual(@as(usize, 0), old.reports());

    var narrow = try Fixture.init(&.{ "chat:read", "runtime:read" }, &.{client_info.CAPABILITY});
    defer narrow.deinit();
    try narrow.event("client_info", record);
    try std.testing.expectEqual(@as(usize, 0), narrow.reports());
}

test "client info rejects unknown platforms and permissions" {
    var f = try Fixture.init(scopes, &.{client_info.CAPABILITY});
    defer f.deinit();
    try std.testing.expectError(error.InvalidArgument, f.event("client_info", .{ .platform = "windows", .app_version = "1", .build = "1" }));
    try std.testing.expectError(error.InvalidArgument, f.event("client_info", .{ .platform = "ios", .app_version = "1", .build = "1", .notification_permission = "maybe" }));
    try std.testing.expectError(error.InvalidArgument, f.event("client_info", .{ .platform = "ios", .app_version = "!!", .build = "1" }));
    try std.testing.expectEqual(@as(usize, 0), f.reports());
}
