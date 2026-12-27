//! `peer.introduce.v1` sans-IO client_core tests.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const peer_intro = @import("peer_intro.zig");
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const V = std.json.Value;

const config =
    \\{"api_version":1,"host_id":"peer-test","label":"Richetech","https_url":"https://richetech.tail.ts.net","wss_url":"wss://richetech.tail.ts.net/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":11}
;
const OWNER_SCOPES: []const []const u8 = &.{ "runtime:read", "chat:read", "chat:write", "device:read", "device:write" };
const GUEST_SCOPES: []const []const u8 = &.{ "runtime:read", "chat:read", "device:read" };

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
        tx.state.auth.profile_loaded = true;
        tx.state.auth.credential_loaded = true;
        tx.state.auth.pin = .{
            .origin = "https://richetech.tail.ts.net",
            .wss_url = "wss://richetech.tail.ts.net/ws",
            .spki_sha256 = "fixture-spki",
            .runtime_id = "11111111111111111111111111111111",
            .instance_id = "22222222222222222222222222222222",
        };
        tx.state.auth.credential = .{
            .runtime_id = "11111111111111111111111111111111",
            .device_id = "33333333333333333333333333333333",
            .device_credential = "secret-phone-credential-never-copied-000000000000000000000000000",
            .scopes = granted,
        };
        try rpc.attachBearer(&tx, "fixture-token", "11111111111111111111111111111111", "fixture-spki");
        tx.state.rpc.instance_id = "22222222222222222222222222222222";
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

    fn findCall(f: *Fixture, method: []const u8) !rpc.Call {
        for (f.host.state.rpc.calls) |c| if (h.eq(c.method, method)) return c;
        return error.MissingRequest;
    }

    fn replyResult(f: *Fixture, method: []const u8, result_json: []const u8) !void {
        const c = try f.findCall(method);
        const body = try std.fmt.allocPrint(f.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ c.id, result_json });
        try f.event("http_response", .{
            .effect_id = c.effect_id,
            .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}),
            .status = 200,
            .headers = .{},
            .body_base64 = try rpc.encodeBase64(f.a(), body),
            .@"error" = @as(?u8, null),
        });
    }

    fn queryPeerIntro(f: *Fixture) !V {
        const raw = try f.host.query("peer_intro", f.a());
        return p.get(try h.parse(f.a(), raw), "data");
    }
};

test "peer intro core: status, grant, clear_grant, and accept round-trip without copying phone credential" {
    var f = try Fixture.init(OWNER_SCOPES, &.{peer_intro.CAPABILITY});
    defer f.deinit();

    const initial = try f.queryPeerIntro();
    try expect(p.get(initial, "supported").bool);
    try expect(p.get(initial, "can_manage_devices").bool);
    try eql("https://richetech.tail.ts.net", p.s(initial, "origin"));
    try eql("fixture-spki", p.s(initial, "spki_sha256"));

    // 1. Status query (includes explicit host-side `intro_authorized`)
    try f.event("peer_intro_status", .{ .intent_id = "i-status" });
    try f.replyResult(peer_intro.METHOD_STATUS,
        \\{"runtime_id":"11111111111111111111111111111111","instance_id":"22222222222222222222222222222222","label":"Richetech","intro_authorized":true,"endpoints":[{"kind":"direct_https","https_url":"https://richetech.tail.ts.net"}],"paired_peers":[],"revoked_peers":[]}
    );
    const after_status = try f.queryPeerIntro();
    try eql("Richetech", p.s(p.get(after_status, "status"), "label"));
    try expect(p.get(p.get(after_status, "status"), "intro_authorized").bool);

    // 2. Grant mint
    try f.event("peer_intro_grant", .{
        .intent_id = "i-grant",
        .peer_runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .peer_label = "SLS",
        .preset = "full",
        .force_reintroduce = false,
    });
    const grant_call = try f.findCall(peer_intro.METHOD_GRANT);
    const grant_body = try @import("auth.zig").decode64(f.a(), grant_call.body_base64);
    // Phone credential must never appear in outbound peer.introduce RPCs.
    try expect(std.mem.indexOf(u8, grant_body, "secret-phone-credential") == null);

    try f.replyResult(peer_intro.METHOD_GRANT,
        \\{"status":"granted","runtime_id":"11111111111111111111111111111111","instance_id":"22222222222222222222222222222222","label":"Richetech","grant_id":"44444444444444444444444444444444","pairing_token":"5555555555555555555555555555555555555555555555555555555555555555","expires_at_ms":1790363311000,"scopes":["chat:read"],"preset":"full","endpoints":[{"kind":"direct_https","https_url":"https://richetech.tail.ts.net"}]}
    );
    const after_grant = try f.queryPeerIntro();
    try eql("granted", p.s(p.get(after_grant, "grant"), "status"));
    try eql("44444444444444444444444444444444", p.s(p.get(after_grant, "grant"), "grant_id"));

    // 3. Clear transient grant wipes the in-memory token immediately.
    try f.event("peer_intro_clear_grant", .{ .intent_id = "i-clear" });
    const after_clear = try f.queryPeerIntro();
    try expect(p.get(after_clear, "grant") == .null);

    // 4. Accept offer
    try f.event("peer_intro_accept", .{
        .intent_id = "i-accept",
        .target_runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .target_instance_id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        .target_label = "SLS",
        .grant_id = "44444444444444444444444444444444",
        .pairing_token = "5555555555555555555555555555555555555555555555555555555555555555",
        .expires_at_ms = @as(?i64, 1790363311000),
        .endpoints = &.{.{ .kind = "direct_https", .https_url = "https://sls.tail.ts.net" }},
        .force_reintroduce = false,
    });
    try f.replyResult(peer_intro.METHOD_ACCEPT,
        \\{"status":"paired","runtime_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","profile_id":"profile-sls","device_id":"66666666666666666666666666666666"}
    );
    const after_accept = try f.queryPeerIntro();
    try eql("paired", p.s(p.get(after_accept, "accept"), "status"));
    try eql("profile-sls", p.s(p.get(after_accept, "accept"), "profile_id"));
}

test "peer intro core: refuses guest/narrowed scopes and older hosts lacking capability" {
    // Guest phone lacking device:write -> supported=false, intent fails closed with zero RPCs.
    var guest = try Fixture.init(GUEST_SCOPES, &.{peer_intro.CAPABILITY});
    defer guest.deinit();
    const gv = try guest.queryPeerIntro();
    try expect(!p.get(gv, "supported").bool);
    try expect(!p.get(gv, "can_manage_devices").bool);
    try guest.event("peer_intro_status", .{ .intent_id = "i-guest" });
    try std.testing.expectError(error.MissingRequest, guest.findCall(peer_intro.METHOD_STATUS));

    // Older host lacking peer.introduce.v1 -> supported=false, zero RPCs.
    var old_host = try Fixture.init(OWNER_SCOPES, &.{"core.snapshot.v1"});
    defer old_host.deinit();
    const ov = try old_host.queryPeerIntro();
    try expect(!p.get(ov, "supported").bool);
    try expect(p.get(ov, "can_manage_devices").bool);
    try old_host.event("peer_intro_status", .{ .intent_id = "i-old" });
    try std.testing.expectError(error.MissingRequest, old_host.findCall(peer_intro.METHOD_STATUS));
}
