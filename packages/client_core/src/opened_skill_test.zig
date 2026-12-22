//! Opening a skill from its chip: one at a time, stale answers, errors and sign-out.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const m = @import("opened_skill.zig");
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const V = std.json.Value;
const config =
    \\{"api_version":1,"host_id":"skills","label":"Skills","https_url":"https://host.example","wss_url":"wss://host.example/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":7}
;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    host: h.Host,
    serial: u64 = 1,

    fn init(scopes: []const []const u8) !Fixture {
        var host = try h.Host.init(std.testing.allocator, config);
        errdefer host.deinit();
        var tx = try h.Transaction.init(&host);
        defer tx.deinit();
        tx.state.lifecycle = .foreground;
        tx.state.network_available = true;
        tx.state.auth.profile_loaded = false;
        tx.state.auth.credential = .{ .runtime_id = "0123456789abcdef0123456789abcdef", .device_id = "fixture", .device_credential = "fixture", .scopes = scopes };
        try rpc.attachBearer(&tx, "fixture-token", "0123456789abcdef0123456789abcdef", "fixture-pin");
        tx.state.rpc.instance_id = "00112233445566778899aabbccddeeff";
        tx.state.rpc.phase = .ready;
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
    fn event(f: *Fixture, tag: []const u8, payload: anytype) !V {
        var v = try h.parseLimit(f.a(), try h.encode(f.a(), payload), h.MAX_HTTP_INPUT);
        if (v != .object) v = .{ .object = .empty };
        try v.object.put(f.a(), "type", .{ .string = tag });
        try v.object.put(f.a(), "api_version", .{ .integer = 1 });
        try v.object.put(f.a(), "now_ms", .{ .integer = 1 });
        try v.object.put(f.a(), "wall_time_ms", .{ .integer = 1790363191000 });
        return h.parseLimit(f.a(), try f.host.handle(try h.encode(f.a(), v), f.a()), h.MAX_HTTP_INPUT);
    }
    fn intent(f: *Fixture, tag: []const u8, payload: anytype) ![]const u8 {
        var v = try h.parseLimit(f.a(), try h.encode(f.a(), payload), h.MAX_HTTP_INPUT);
        if (v != .object) v = .{ .object = .empty };
        const id = try std.fmt.allocPrint(f.a(), "intent-{d}", .{f.serial});
        f.serial += 1;
        try v.object.put(f.a(), "intent_id", .{ .string = id });
        _ = try f.event(tag, v);
        return id;
    }
    fn calls(f: *Fixture) usize {
        var n: usize = 0;
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, "chat.skill.read")) {
            n += 1;
        };
        return n;
    }
    fn first(f: *Fixture) !rpc.Call {
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, "chat.skill.read")) return call;
        return error.MissingRequest;
    }
    fn params(f: *Fixture) !V {
        const bytes = try @import("auth.zig").decode64(f.a(), (try f.first()).body_base64);
        return p.get(try h.parse(f.a(), bytes), "params");
    }
    fn respond(f: *Fixture, body: []const u8) !void {
        const call = try f.first();
        _ = try f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = 200, .headers = .{}, .body_base64 = try rpc.encodeBase64(f.a(), body), .@"error" = @as(?u8, null) });
    }
    fn content(f: *Fixture, text: []const u8) !void {
        const call = try f.first();
        try f.respond(try h.encode(f.a(), .{ .jsonrpc = "2.0", .id = call.id, .result = .{ .name = "build", .path = "/s/build/SKILL.md", .content = text } }));
    }
    fn reject(f: *Fixture, code: []const u8) !void {
        const call = try f.first();
        try f.respond(try h.encode(f.a(), .{ .jsonrpc = "2.0", .id = call.id, .@"error" = .{ .code = code, .message = "rejected" } }));
    }
    fn skill(f: *Fixture) !?m.Skill {
        const q = try h.parse(f.a(), try f.host.query("opened_skill", f.a()));
        return (try std.json.parseFromValueLeaky(m.View, f.a(), p.get(q, "data"), .{})).skill;
    }
    fn receipt(f: *Fixture, id: []const u8) !h.Operation {
        for (f.host.state.receipts) |r| if (h.eq(r.operation.intent_id, id)) return r.operation;
        return error.MissingReceipt;
    }
};
const read_scopes: []const []const u8 = &.{"chat:read"};
const build = .{ .workspace_id = "ws", .thread_id = "t", .tool_call_id = "c1", .name = "build" };

test "opening a skill reads it by call and name and shows its text" {
    var f = try Fixture.init(read_scopes);
    defer f.deinit();
    try expect(try f.skill() == null);
    const id = try f.intent("skill_open", build);
    const again = try f.intent("skill_open", build);
    try expect(f.calls() == 1);
    const sent = try f.params();
    try eql("ws", p.s(sent, "workspace_id"));
    try eql("t", p.s(sent, "local_thread_id"));
    try eql("c1", p.s(sent, "tool_call_id"));
    try eql("build", p.s(sent, "name"));
    try expect(sent.object.count() == 4);
    try eql("loading", (try f.skill()).?.status);
    try f.content("# Build\n");
    const shown = (try f.skill()).?;
    try eql("ready", shown.status);
    try eql("# Build\n", shown.content.?);
    try eql("/s/build/SKILL.md", shown.path);
    for ([_][]const u8{ id, again }) |one| try eql("succeeded", (try f.receipt(one)).state);
    // Tapping it again reads the file as it is now.
    _ = try f.intent("skill_open", build);
    try expect(f.calls() == 1);
    try expect((try f.skill()).?.content == null);
    try eql("succeeded", (try f.receipt(try f.intent("skill_close", .{}))).state);
    try expect(try f.skill() == null);
    try f.content("late");
    try expect(try f.skill() == null);
}

test "only the last skill opened is shown, and refusals say why" {
    var f = try Fixture.init(read_scopes);
    defer f.deinit();
    const first = try f.intent("skill_open", .{ .workspace_id = "ws", .thread_id = "t", .tool_call_id = "c0", .name = "old" });
    const second = try f.intent("skill_open", build);
    try eql("closed", (try f.receipt(first)).@"error".?.code);
    try f.content("the first answer");
    try eql("loading", (try f.skill()).?.status);
    try eql("pending", (try f.receipt(second)).state);
    try f.reject("forbidden");
    const refused = (try f.skill()).?;
    try eql("failed", refused.status);
    try eql("build", refused.name);
    try eql("forbidden", refused.@"error".?.code);
    try expect(refused.content == null);
    try eql("failed", (try f.receipt(second)).state);
    for ([_][]const u8{ "not_found", "skill_too_large", "skill_unreadable" }) |code| {
        _ = try f.intent("skill_open", build);
        try f.reject(code);
        try eql(code, (try f.skill()).?.@"error".?.code);
    }
    _ = try f.intent("skill_open", build);
    const call = try f.first();
    try f.respond(try h.encode(f.a(), .{ .jsonrpc = "2.0", .id = call.id, .result = .{ .name = "build" } }));
    try eql("invalid_response", (try f.skill()).?.@"error".?.code);

    try eql("invalid_skill", (try f.receipt(try f.intent("skill_open", .{ .workspace_id = "ws", .thread_id = "t", .tool_call_id = "", .name = "build" }))).@"error".?.code);
    try expect(f.calls() == 0);
    // Signing out closes it.
    var tx = try h.Transaction.init(&f.host);
    defer tx.deinit();
    tx.state.auth.credential = null;
    try m.observe(&tx);
    try expect(tx.state.opened_skill.skill == null);
}

test "a phone without chat access cannot open skills" {
    var f = try Fixture.init(&.{"runtime:read"});
    defer f.deinit();
    try eql("insufficient_scope", (try f.receipt(try f.intent("skill_open", build))).@"error".?.code);
    try expect(f.calls() == 0 and try f.skill() == null);
}
