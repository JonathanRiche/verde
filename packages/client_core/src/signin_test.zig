//! Browser sign-in by approval: fixtures only, no daemon and no real codes.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const push = @import("push.zig");
const signin = @import("signin.zig");
const headless = @import("headless");
const seal = headless.push_seal;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const V = std.json.Value;

const RUNTIME = "11111111111111111111111111111111";
const INSTANCE = "22222222222222222222222222222222";
const FIRST = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const SECOND = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const BROWSER = "cccccccccccccccccccccccccccccccc";
const LIST = "access.signin.list";
const DECIDE = "access.signin.decide";
const REVOKE = "access.signin.revoke";
const config =
    \\{"api_version":1,"host_id":"signin","label":"Lightning","https_url":"https://host.example","wss_url":"wss://host.example/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":3}
;
const OWNER: []const []const u8 = &.{ "chat:read", "chat:write", "device:read", "device:write" };
const CAPABILITIES: []const []const u8 = &.{headless.signin_protocol.CAPABILITY};
/// The host's clock is a day ahead of the phone's.
const HOST_NOW: i64 = 1_790_086_400_000;
const PHONE_NOW: i64 = 1_790_000_000_000;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    host: h.Host,
    serial: u64 = 1,
    now: i64 = 1_000,

    fn init(granted: []const []const u8, capabilities: []const []const u8) !Fixture {
        var host = try h.Host.init(std.testing.allocator, config);
        errdefer host.deinit();
        var tx = try h.Transaction.init(&host);
        defer tx.deinit();
        tx.state.now_ms = 1_000;
        tx.state.lifecycle = .foreground;
        tx.state.network_available = true;
        tx.state.network_id = "wifi";
        tx.state.auth_state = "paired";
        tx.state.auth.credential = .{ .runtime_id = RUNTIME, .device_id = "fixture", .device_credential = "fixture", .scopes = granted };
        try rpc.attachBearer(&tx, "fixture-token", RUNTIME, "fixture-pin");
        tx.state.rpc.instance_id = INSTANCE;
        tx.state.rpc.phase = .ready;
        tx.state.rpc.runtime_capabilities = capabilities;
        const opened = try tx.emit("ws_open", .{});
        try tx.track(.socket, opened, "auth_socket");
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
        var v = try h.parse(f.a(), try h.encode(f.a(), payload));
        if (v != .object) v = .{ .object = .empty };
        try v.object.put(f.a(), "type", .{ .string = tag });
        try v.object.put(f.a(), "api_version", .{ .integer = 1 });
        try v.object.put(f.a(), "now_ms", .{ .integer = f.now });
        try v.object.put(f.a(), "wall_time_ms", .{ .integer = PHONE_NOW + f.now });
        _ = try f.host.handle(try h.encode(f.a(), v), f.a());
    }
    fn intent(f: *Fixture, tag: []const u8, payload: anytype) ![]const u8 {
        var v = try h.parse(f.a(), try h.encode(f.a(), payload));
        if (v != .object) v = .{ .object = .empty };
        const id = try std.fmt.allocPrint(f.a(), "intent-{d}", .{f.serial});
        f.serial += 1;
        try v.object.put(f.a(), "intent_id", .{ .string = id });
        try f.event(tag, v);
        return id;
    }
    fn decide(f: *Fixture, request_id: []const u8, code: []const u8, allow: bool, remember: bool, preset: []const u8) ![]const u8 {
        return f.intent("signin_decide", .{ .request_id = request_id, .match_code = code, .allow = allow, .remember = remember, .preset = preset });
    }
    fn count(f: *Fixture, method: []const u8) usize {
        var n: usize = 0;
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method)) {
            n += 1;
        };
        return n;
    }
    fn find(f: *Fixture, method: []const u8) !rpc.Call {
        // The newest: an older one may have been given up.
        var found: ?rpc.Call = null;
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method)) {
            found = call;
        };
        return found orelse error.MissingRequest;
    }
    fn params(f: *Fixture, method: []const u8) ![]const u8 {
        const bytes = try @import("auth.zig").decode64(f.a(), (try f.find(method)).body_base64);
        return h.encode(f.a(), p.get(try h.parse(f.a(), bytes), "params"));
    }
    fn respond(f: *Fixture, call: rpc.Call, body: []const u8) !void {
        try f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = 200, .headers = .{}, .body_base64 = try rpc.encodeBase64(f.a(), body), .@"error" = @as(?u8, null) });
    }
    fn reply(f: *Fixture, method: []const u8, result: []const u8) !void {
        const call = try f.find(method);
        try f.respond(call, try std.fmt.allocPrint(f.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ call.id, result }));
    }
    fn reject(f: *Fixture, method: []const u8, code: []const u8) !void {
        const call = try f.find(method);
        try f.respond(call, try h.encode(f.a(), .{ .jsonrpc = "2.0", .id = call.id, .@"error" = .{ .code = code, .message = "SECRET host text" } }));
    }
    fn lose(f: *Fixture, method: []const u8) !void {
        const call = try f.find(method);
        try f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = @as(?u16, null), .headers = .{}, .body_base64 = @as(?u8, null), .@"error" = .{ .kind = "timeout", .code = "timeout" } });
    }
    fn socket(f: *Fixture, text: []const u8) !void {
        for (f.host.state.pending) |item| if (item.kind == .socket)
            return f.event("ws_message", .{ .socket_id = item.id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{item.generation}), .text = text });
        return error.NoSocket;
    }
    fn change(f: *Fixture, topic: []const u8, resource: []const u8) !void {
        try f.socket(try std.fmt.allocPrint(f.a(), "{{\"jsonrpc\":\"2.0\",\"method\":\"core.changes\",\"params\":{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"entries\":[{{\"topic\":\"{s}\",\"resource_id\":\"{s}\",\"change_seq\":5}}],\"next_cursor\":5}}}}}}", .{ topic, resource }));
    }
    fn view(f: *Fixture) !signin.View {
        const q = try h.parse(f.a(), try f.host.query("signin", f.a()));
        return h.decode(signin.View, f.a(), p.get(q, "data"));
    }
    fn operation(f: *Fixture, id: []const u8) !h.Operation {
        for (f.host.state.receipts) |r| if (h.eq(r.operation.intent_id, id)) return r.operation;
        return error.MissingReceipt;
    }
    /// The first read after connecting.
    fn open(f: *Fixture, requests: []const u8) !void {
        try f.event("foreground", .{});
        try f.reply(LIST, try list(f.a(), requests));
    }
};

fn list(a: std.mem.Allocator, requests: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"access_protocol_version":1,"now_ms":{d},"host":"Lightning","requests":[{s}],"browsers":[{{"device_id":"{s}","label":"Firefox on Linux","preset":"chat","created_at_ms":5,"last_used_at_ms":6,"expires_at_ms":7,"approved_by":"Pixel"}},{{"device_id":"not-an-id","label":"x","created_at_ms":1,"expires_at_ms":2}}]}}
    , .{ HOST_NOW, requests, BROWSER });
}
fn row(a: std.mem.Allocator, id: []const u8, code: []const u8, left_ms: i64, remember: bool) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"request_id":"{s}","browser":"Chrome on Android","origin":"https://host.example","requester_login":"sam@example.com","requester_address":"100.64.0.7","match_code":"{s}","remember":{},"created_at_ms":{d},"expires_at_ms":{d}}}
    , .{ id, code, remember, HOST_NOW + left_ms - 180_000, HOST_NOW + left_ms });
}

test "sign-ins are read on connect, on return and when the host says so" {
    var f = try Fixture.init(OWNER, CAPABILITIES);
    defer f.deinit();
    try f.event("foreground", .{});
    try eql("{\"access_protocol_version\":1}", try f.params(LIST));
    var view = try f.view();
    try eql("loading", view.state);
    try expect(!view.available);
    try f.reply(LIST, try list(f.a(), try row(f.a(), FIRST, "7KQ4", 60_000, true)));
    view = try f.view();
    try eql("ready", view.state);
    try expect(view.available);
    try eql("Lightning", view.host);
    try expect(view.requests.len == 1 and view.browsers.len == 1);
    try eql("Chrome on Android", view.requests[0].browser);
    try eql("sam@example.com", view.requests[0].requester_login);
    try eql("100.64.0.7", view.requests[0].requester_address);
    try eql("7KQ4", view.requests[0].match_code);
    // By this phone's clock, whatever the host's says.
    try std.testing.expectEqual(PHONE_NOW + f.now + 60_000, view.requests[0].expires_at_ms);
    try eql("chat", view.browsers[0].preset.?);
    try eql("Pixel", view.browsers[0].approved_by.?);

    // Another notification is none of its business.
    try f.change("notification", "access.pairing.requests");
    try expect(f.count(LIST) == 0);
    try f.change("notification", "access.signin.requests");
    try expect(f.count(LIST) == 1);
    // A change while one is on its way reads once more after it.
    try f.change("notification", "access.signin.requests");
    try expect(f.count(LIST) == 1);
    try f.reply(LIST, try list(f.a(), ""));
    try expect(f.count(LIST) == 1);
    try f.reply(LIST, try list(f.a(), try row(f.a(), SECOND, "2222", 60_000, false)));
    try expect(f.count(LIST) == 0);
    try eql(SECOND, (try f.view()).requests[0].request_id);

    // Back in the app: what is shown may be old until the list is read again.
    try f.event("background", .{});
    f.now += 1_000;
    try f.event("foreground", .{});
    try eql("loading", (try f.view()).state);
    try f.reply(LIST, try list(f.a(), ""));
    view = try f.view();
    try eql("ready", view.state);
    try expect(view.requests.len == 0);
}

test "a request leaves when its time is over, and a broken row never shows" {
    var f = try Fixture.init(OWNER, CAPABILITIES);
    defer f.deinit();
    const rows = try std.mem.join(f.a(), ",", &.{
        try row(f.a(), SECOND, "3333", 50_000, false),
        try row(f.a(), FIRST, "2222", 20_000, false),
        try row(f.a(), "dddddddddddddddddddddddddddddddd", "2222", 0, false),
        try row(f.a(), "DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD", "2222", 9_000, false),
        try row(f.a(), "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", "10OI", 9_000, false),
        "{\"request_id\":\"ffffffffffffffffffffffffffffffff\"}",
    });
    try f.open(rows);
    var view = try f.view();
    try expect(view.requests.len == 2);
    try eql(FIRST, view.requests[0].request_id);
    f.now += 20_000;
    for (f.host.state.pending) |item| if (item.kind == .timer and h.eq(item.purpose, "signin_expiry")) {
        try f.event("timer_fired", .{ .timer_id = item.id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{item.generation}) });
        break;
    } else {} else return error.NoExpiryTimer;
    view = try f.view();
    try expect(view.requests.len == 1);
    try eql(SECOND, view.requests[0].request_id);
    // Answering the one that ran out asks nobody and is no error.
    const late = try f.decide(FIRST, "2222", true, false, "full");
    try expect(f.count(DECIDE) == 0);
    try eql("succeeded", (try f.operation(late)).state);
    try eql("gone", (try f.view()).answer.?.outcome);
}

test "the host hears that this is a phone before it is asked, and a refusal from before counts for nothing" {
    const REPORT = @import("client_info.zig").METHOD;
    const both = &.{ headless.signin_protocol.CAPABILITY, @import("client_info.zig").CAPABILITY };
    const record = .{ .platform = "android", .app_version = "1.0", .build = "7" };
    {
        // Freshly paired: the report goes first and alone.
        var f = try Fixture.init(OWNER, both);
        defer f.deinit();
        try f.event("client_info", record);
        try f.event("foreground", .{});
        try expect(f.count(REPORT) == 1 and f.count(LIST) == 0);
        try f.change("notification", "access.signin.requests");
        try expect(f.count(LIST) == 0);
        try f.reply(REPORT, "{}");
        try expect(f.count(LIST) == 1);
        // A report that failed doesn't hold it back for ever.
        var g = try Fixture.init(OWNER, both);
        defer g.deinit();
        try g.event("client_info", record);
        try g.event("foreground", .{});
        try g.reject(REPORT, "internal");
        try expect(g.count(LIST) == 1);
    }
    // The record came late: asked again once the host took it, and then no more.
    var f = try Fixture.init(OWNER, both);
    defer f.deinit();
    try f.event("foreground", .{});
    try f.reject(LIST, "access_denied");
    try eql("denied", (try f.view()).state);
    try f.event("client_info", record);
    try expect(f.count(LIST) == 0);
    try f.reply(REPORT, "{}");
    try expect(f.count(LIST) == 1);
    try f.reply(LIST, try list(f.a(), try row(f.a(), FIRST, "7KQ4", 60_000, false)));
    try eql("ready", (try f.view()).state);

    var never = try Fixture.init(OWNER, both);
    defer never.deinit();
    try never.event("client_info", record);
    try never.event("foreground", .{});
    try never.reply(REPORT, "{}");
    try never.reject(LIST, "access_denied");
    try never.change("notification", "access.signin.requests");
    try expect(never.count(LIST) == 0);
    try eql("denied", (try never.view()).state);
}

test "a phone that may not approve hides the feature and stops asking" {
    var f = try Fixture.init(OWNER, CAPABILITIES);
    defer f.deinit();
    try f.open(try row(f.a(), FIRST, "7KQ4", 60_000, false));
    try f.change("notification", "access.signin.requests");
    try f.reject(LIST, "access_denied");
    var view = try f.view();
    try eql("denied", view.state);
    try expect(!view.available and view.requests.len == 0 and view.browsers.len == 0 and view.@"error" == null);
    for (0..3) |_| {
        f.now += 60_000;
        try f.change("notification", "access.signin.requests");
    }
    try expect(f.count(LIST) == 0);
    // A new connection may ask once more, and stays hidden until it is told otherwise.
    try f.event("background", .{});
    f.now += 1_000;
    try f.event("foreground", .{});
    try expect(f.count(LIST) == 1);
    try eql("denied", (try f.view()).state);
    try f.reply(LIST, try list(f.a(), ""));
    try expect((try f.view()).available);

    // Without the scope, or with an older host, nothing is asked at all.
    var limited = try Fixture.init(&.{ "chat:read", "device:read" }, CAPABILITIES);
    defer limited.deinit();
    try limited.event("foreground", .{});
    try expect(limited.count(LIST) == 0);
    view = try limited.view();
    try eql("denied", view.state);
    var old = try Fixture.init(OWNER, &.{});
    defer old.deinit();
    try old.event("foreground", .{});
    try expect(old.count(LIST) == 0);
    view = try old.view();
    try eql("unsupported", view.state);
    try expect(!view.available);
}

test "a failed read is tried again later, not in a loop" {
    var f = try Fixture.init(OWNER, CAPABILITIES);
    defer f.deinit();
    try f.event("foreground", .{});
    try f.lose(LIST);
    var view = try f.view();
    try eql("failed", view.state);
    try expect(view.@"error" != null);
    try f.change("process", "x");
    try expect(f.count(LIST) == 0);
    _ = try f.intent("signin_refresh", .{});
    try eql("loading", (try f.view()).state);
    try expect(f.count(LIST) == 1);
    try f.lose(LIST);
    f.now += 30_000;
    try f.change("process", "x");
    try expect(f.count(LIST) == 1);
    try f.reply(LIST, try list(f.a(), ""));
    view = try f.view();
    try eql("ready", view.state);
    try expect(view.@"error" == null);
}

test "only a decision with the shown code and choices is sent, once" {
    var f = try Fixture.init(OWNER, CAPABILITIES);
    defer f.deinit();
    const rows = try std.mem.join(f.a(), ",", &.{ try row(f.a(), FIRST, "7KQ4", 60_000, true), try row(f.a(), SECOND, "2222", 90_000, false) });
    try f.open(rows);
    // Reading, refreshing and receiving changes never answer.
    try f.change("notification", "access.signin.requests");
    try f.reply(LIST, try list(f.a(), rows));
    _ = try f.intent("signin_refresh", .{});
    try f.reply(LIST, try list(f.a(), rows));
    try expect(f.count(DECIDE) == 0);

    const allow = try f.decide(FIRST, "7KQ4", true, true, "chat");
    try eql("{\"access_protocol_version\":1,\"request_id\":\"" ++ FIRST ++ "\",\"match_code\":\"7KQ4\",\"allow\":true,\"remember\":true,\"preset\":\"chat\"}", try f.params(DECIDE));
    try eql("pending", (try f.operation(allow)).state);
    try eql(FIRST, (try f.view()).busy_ids[0]);
    const twice = try f.decide(FIRST, "7KQ4", false, false, "full");
    try eql("busy", (try f.operation(twice)).@"error".?.code);
    try expect(f.count(DECIDE) == 1);
    // A list asked for before the answer must not bring the request back.
    try f.change("notification", "access.signin.requests");
    var early = try f.find(LIST);
    early.effect_id = try f.a().dupe(u8, early.effect_id);
    try f.reply(DECIDE, "{\"access_protocol_version\":1,\"request_id\":\"" ++ FIRST ++ "\",\"status\":\"approved\"}");
    try eql("succeeded", (try f.operation(allow)).state);
    var view = try f.view();
    try eql("allowed", view.answer.?.outcome);
    try eql(allow, view.answer.?.intent_id);
    try expect(view.busy_ids.len == 0 and view.requests.len == 1);
    try f.respond(early, try std.fmt.allocPrint(f.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ early.id, try list(f.a(), rows) }));
    try expect((try f.view()).requests.len == 1);

    // `remember` can't be added to a browser that didn't ask, nor to a denial.
    const deny = try f.decide(SECOND, "2222", false, true, "full");
    try eql("{\"access_protocol_version\":1,\"request_id\":\"" ++ SECOND ++ "\",\"match_code\":\"2222\",\"allow\":false,\"remember\":false,\"preset\":\"full\"}", try f.params(DECIDE));
    try f.reply(DECIDE, "{\"access_protocol_version\":1,\"request_id\":\"" ++ SECOND ++ "\",\"status\":\"denied\"}");
    view = try f.view();
    try eql("denied", view.answer.?.outcome);
    try eql(deny, view.answer.?.intent_id);
    try expect(view.requests.len == 0);

    try std.testing.expectError(error.InvalidArgument, f.decide(FIRST, "7kq4", true, false, "full"));
    try std.testing.expectError(error.InvalidArgument, f.decide(FIRST, "7KQ4", true, false, "owner"));
    try std.testing.expectError(error.InvalidArgument, f.decide("x", "7KQ4", true, false, "full"));
}

test "late, refused and unconfirmed answers are told apart" {
    var f = try Fixture.init(OWNER, CAPABILITIES);
    defer f.deinit();
    const rows = try row(f.a(), FIRST, "7KQ4", 60_000, false);
    try f.open(rows);
    for ([_][]const u8{ "unknown_sign_in", "sign_in_not_pending" }) |code| {
        const id = try f.decide(FIRST, "7KQ4", true, false, "full");
        try f.reject(DECIDE, code);
        const operation = try f.operation(id);
        try eql("succeeded", operation.state);
        try expect(operation.@"error" == null);
        const view = try f.view();
        try eql("gone", view.answer.?.outcome);
        try eql(id, view.answer.?.intent_id);
        try expect(view.requests.len == 0 and view.@"error" == null);
        try f.reply(LIST, try list(f.a(), rows));
    }
    const wrong = try f.decide(FIRST, "7KQ4", true, false, "full");
    try f.reject(DECIDE, "sign_in_code_mismatch");
    try eql("sign_in_code_mismatch", (try f.operation(wrong)).@"error".?.code);
    try expect((try f.view()).requests.len == 1);
    try f.reply(LIST, try list(f.a(), rows));

    const lost = try f.decide(FIRST, "7KQ4", true, false, "full");
    try f.lose(DECIDE);
    var failed = try f.operation(lost);
    try eql("failed", failed.state);
    try eql("unconfirmed", failed.@"error".?.code);
    // It is not sent again by itself.
    try expect(f.count(DECIDE) == 0 and f.count(LIST) == 1);
    try f.reply(LIST, try list(f.a(), rows));

    const refused = try f.decide(FIRST, "7KQ4", true, false, "full");
    try f.reject(DECIDE, "access_denied");
    failed = try f.operation(refused);
    try eql("access_denied", failed.@"error".?.code);
    // The host's own words are never passed on.
    try expect(std.mem.indexOf(u8, failed.@"error".?.message, "SECRET") == null);
    try eql("denied", (try f.view()).state);
    try eql("failed", (try f.operation(try f.decide(FIRST, "7KQ4", true, false, "full"))).state);
    try expect(f.count(DECIDE) == 0);
}

test "nothing is sent while offline, and signing out forgets it all" {
    var f = try Fixture.init(OWNER, CAPABILITIES);
    defer f.deinit();
    try f.open(try row(f.a(), FIRST, "7KQ4", 60_000, false));
    try f.event("network_changed", .{ .available = false, .network_id = "none" });
    const id = try f.decide(FIRST, "7KQ4", true, false, "full");
    try eql("offline", (try f.operation(id)).@"error".?.code);
    try expect(f.count(DECIDE) == 0);
    _ = try f.intent("forget_host", .{ .host_id = "signin" });
    const view = try f.view();
    try expect(!view.available and view.requests.len == 0 and view.browsers.len == 0 and view.host.len == 0);
}

test "removing a browser" {
    var f = try Fixture.init(OWNER, CAPABILITIES);
    defer f.deinit();
    try f.open("");
    const id = try f.intent("signin_revoke", .{ .device_id = BROWSER });
    try eql("{\"access_protocol_version\":1,\"device_id\":\"" ++ BROWSER ++ "\"}", try f.params(REVOKE));
    try eql(BROWSER, (try f.view()).busy_ids[0]);
    // False means that it was gone already.
    try f.reply(REVOKE, "{\"access_protocol_version\":1,\"revoked\":false,\"device_id\":\"" ++ BROWSER ++ "\"}");
    try eql("succeeded", (try f.operation(id)).state);
    try expect((try f.view()).browsers.len == 0 and f.count(LIST) == 1);
    try f.reply(LIST, try list(f.a(), ""));
    const again = try f.intent("signin_revoke", .{ .device_id = BROWSER });
    try f.reject(REVOKE, "store_busy");
    try eql("failed", (try f.operation(again)).state);
    try expect((try f.view()).browsers.len == 1);
    try std.testing.expectError(error.InvalidArgument, f.intent("signin_revoke", .{ .device_id = "everything" }));
}

test "the link names one paired computer and one request, or nothing" {
    const a = std.testing.allocator;
    const hosts = [_]signin.LinkHost{ .{ .host_id = "new" }, .{ .host_id = "home", .runtime_id = RUNTIME } };
    const good = "verde://signin?runtime_id=" ++ RUNTIME ++ "&request_id=" ++ FIRST;
    for ([_][]const u8{ good, "verde://signin?request_id=" ++ FIRST ++ "&runtime_id=" ++ RUNTIME }) |text| {
        const link = signin.resolveLink(.{ .link = text, .hosts = &hosts });
        try eql("ok", link.status);
        try eql("home", link.host_id.?);
        try eql(FIRST, link.request_id.?);
    }
    const unknown = signin.resolveLink(.{ .link = "verde://signin?runtime_id=" ++ SECOND ++ "&request_id=" ++ FIRST, .hosts = &hosts });
    try eql("unknown_host", unknown.status);
    try expect(unknown.host_id == null and unknown.request_id == null);
    for ([_][]const u8{
        "",
        "verde://signin",
        "verde://signin?runtime_id=" ++ RUNTIME,
        "verde://signin?request_id=" ++ FIRST,
        good ++ "&allow=true",
        good ++ "#code=7KQ4",
        good ++ "&",
        good ++ " ",
        "verde://signin?runtime_id=" ++ RUNTIME ++ "&runtime_id=" ++ RUNTIME,
        "verde://signin?runtime_id=" ++ RUNTIME ++ "&request_ID=" ++ FIRST,
        "verde://signin?runtime_id=" ++ RUNTIME ++ "&request_id=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        "verde://signin?runtime_id=" ++ RUNTIME ++ "&request_id=" ++ FIRST[0..31],
        "verde://signin?runtime_id=" ++ RUNTIME ++ "&request_id=" ++ FIRST[0..29] ++ "%61",
        "VERDE://signin?runtime_id=" ++ RUNTIME ++ "&request_id=" ++ FIRST,
        "verde://signin/?runtime_id=" ++ RUNTIME ++ "&request_id=" ++ FIRST[0..31],
        "https://verdeai.dev/signin?runtime_id=" ++ RUNTIME ++ "&request_id=" ++ FIRST,
        "verde://pair?runtime_id=" ++ RUNTIME ++ "&request_id=" ++ FIRST,
    }) |text| try eql("invalid", signin.resolveLink(.{ .link = text, .hosts = &hosts }).status);

    // The way the apps ask.
    const selector = "{\"utility\":\"signin_link\",\"link\":\"" ++ good ++ "\",\"hosts\":[{\"host_id\":\"home\",\"runtime_id\":\"" ++ RUNTIME ++ "\"}]}";
    const out = try @import("rendering.zig").renderQueryJson(a, selector);
    defer a.free(out);
    try eql("{\"api_version\":1,\"revision\":\"0\",\"data\":{\"status\":\"ok\",\"host_id\":\"home\",\"request_id\":\"" ++ FIRST ++ "\"},\"error\":null}", out);
}

test "a sign-in push offers Open and nothing else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pair = std.crypto.dh.X25519.KeyPair.generateDeterministic(@splat(7));
    const b64 = std.base64.url_safe_no_pad.Encoder;
    var public: [43]u8 = undefined;
    var secret: [43]u8 = undefined;
    const record = try rpc.encodeBase64(a, try h.encode(a, push.Record{ .runtime_id = RUNTIME, .public_key = b64.encode(&public, &pair.public_key), .secret_key = b64.encode(&secret, &pair.secret_key) }));
    const open = struct {
        fn open(arena_a: std.mem.Allocator, key: [32]u8, stored: []const u8, payload: []const u8, recent: []const []const u8) !push.Notification {
            const envelope = try seal.seal(arena_a, std.testing.io, key, payload);
            return push.open(arena_a, try h.encode(arena_a, push.OpenRequest{ .api_version = 1, .envelope = envelope, .keys = &.{.{ .host_id = "home", .record_base64 = stored }}, .recent = recent }));
        }
    }.open;
    // Everything another kind could turn into a button or a detail is ignored.
    const payload = "{\"runtime_id\":\"" ++ RUNTIME ++ "\",\"kind\":\"sign_in\",\"title\":\"Sign in to Verde on lightning?\",\"snippet\":\"code 7KQ4 from 100.64.0.7\",\"sign_in_request_id\":\"" ++ FIRST ++ "\",\"workspace_id\":\"w\",\"thread_id\":\"t\",\"turn_id\":\"turn\",\"approval\":{\"turn_id\":\"turn\",\"call_id\":\"call\",\"whole\":true}}";
    const model = try open(a, pair.public_key, record, payload, &.{});
    try expect(model.opened and !model.duplicate);
    try eql("sign_in", model.kind);
    try expect(model.actions.len == 1);
    try eql("open", model.actions[0]);
    try eql("home", model.host_id.?);
    try eql(FIRST, model.sign_in_request_id.?);
    try eql("verde://signin?runtime_id=" ++ RUNTIME ++ "&request_id=" ++ FIRST, model.deep_link);
    try eql("Sign in to Verde on lightning?", model.title);
    try expect(std.mem.indexOf(u8, model.body, "7KQ4") == null and std.mem.indexOf(u8, model.body, "100.64") == null);
    try expect(model.thread_id == null and model.call_id == null and model.quick_answers == null and model.attention == null);
    try expect((try open(a, pair.public_key, record, payload, &.{model.dedupe_key.?})).duplicate);
    // Without a proper request there is nothing to open.
    for ([_][]const u8{ "", ",\"sign_in_request_id\":\"nope\"" }) |id| {
        const bad = try open(a, pair.public_key, record, try std.fmt.allocPrint(a, "{{\"runtime_id\":\"" ++ RUNTIME ++ "\",\"kind\":\"sign_in\",\"title\":\"x\"{s}}}", .{id}), &.{});
        try expect(!bad.opened);
        try eql("invalid_payload", bad.@"error".?);
    }
}
