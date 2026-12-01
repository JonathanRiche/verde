//! Background grace, resume liveness and connection notice, with an injected clock.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const link = @import("link.zig");
const p = @import("projection.zig");
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const V = std.json.Value;
const config =
    \\{"api_version":1,"host_id":"link","label":"Link","https_url":"https://host.example","wss_url":"wss://host.example/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":7}
;
const heartbeat = "{\"jsonrpc\":\"2.0\",\"method\":\"core.changes\",\"params\":{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"entries\":[],\"next_cursor\":1}}}";

/// A paired, ready, foreground session with an open auth socket. Auth itself is
/// inert here (no stored profile), so reconnects show up as transport effects.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    host: h.Host,
    serial: u64 = 1,
    now: i64 = 1_000,
    wall: i64 = 1_790_000_000_000,

    fn init() !Fixture {
        var host = try h.Host.init(std.testing.allocator, config);
        errdefer host.deinit();
        var tx = try h.Transaction.init(&host);
        defer tx.deinit();
        tx.state.now_ms = 1_000;
        tx.state.lifecycle = .foreground;
        tx.state.network_available = true;
        tx.state.network_id = "wifi";
        tx.state.auth_state = "paired";
        tx.state.auth.credential = .{ .runtime_id = "0123456789abcdef0123456789abcdef", .device_id = "fixture", .device_credential = "fixture", .scopes = &.{"chat:read"} };
        try rpc.attachBearer(&tx, "fixture-token", "0123456789abcdef0123456789abcdef", "fixture-pin");
        tx.state.rpc.instance_id = "00112233445566778899aabbccddeeff";
        tx.state.rpc.phase = .ready;
        const socket = try tx.emit("ws_open", .{});
        try tx.track(.socket, socket, "auth_socket");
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
    fn wait(f: *Fixture, ms: i64) void {
        f.now += ms;
        f.wall += ms;
    }
    fn event(f: *Fixture, tag: []const u8, payload: anytype) ![]V {
        var v = try h.parse(f.a(), try h.encode(f.a(), payload));
        if (v != .object) v = .{ .object = .empty };
        try v.object.put(f.a(), "type", .{ .string = tag });
        try v.object.put(f.a(), "api_version", .{ .integer = 1 });
        try v.object.put(f.a(), "now_ms", .{ .integer = f.now });
        try v.object.put(f.a(), "wall_time_ms", .{ .integer = f.wall });
        const out = try h.parse(f.a(), try f.host.handle(try h.encode(f.a(), v), f.a()));
        return p.get(out, "effects").array.items;
    }
    fn pending(f: *Fixture, kind: h.PendingKind, purpose: []const u8) ?h.Pending {
        for (f.host.state.pending) |item| {
            if (item.kind != kind) continue;
            if (kind == .timer and !h.eq(item.purpose, purpose)) continue;
            if (kind == .socket and !h.eq(item.key, purpose)) continue;
            return item;
        }
        return null;
    }
    fn gen(f: *Fixture, item: h.Pending) ![]const u8 {
        return std.fmt.allocPrint(f.a(), "{d}", .{item.generation});
    }
    /// Advances both clocks to the timer's deadline and delivers it.
    fn fire(f: *Fixture, purpose: []const u8) ![]V {
        const timer = f.pending(.timer, purpose) orelse return error.MissingTimer;
        f.wait(timer.deadline - f.now);
        return f.event("timer_fired", .{ .timer_id = timer.id, .generation = try f.gen(timer) });
    }
    fn frame(f: *Fixture) ![]V {
        const socket = f.pending(.socket, "auth_socket") orelse return error.MissingSocket;
        return f.event("ws_message", .{ .socket_id = socket.id, .generation = try f.gen(socket), .text = heartbeat });
    }
    fn closed(f: *Fixture) ![]V {
        const socket = f.pending(.socket, "auth_socket") orelse return error.MissingSocket;
        return f.event("ws_closed", .{ .socket_id = socket.id, .generation = try f.gen(socket), .code = @as(?u16, 1006), .clean = false, .@"error" = .{ .kind = "network", .code = "reset" } });
    }
    fn hostView(f: *Fixture) !V {
        const q = try h.parse(f.a(), try f.host.query("hosts", f.a()));
        return p.get(p.get(q, "data"), "items").array.items[0];
    }
    fn expectView(f: *Fixture, lifecycle: []const u8, connection: []const u8, notice: bool) !void {
        const view = try f.hostView();
        try eql(lifecycle, p.s(view, "lifecycle"));
        try eql(connection, p.s(view, "connection"));
        try expect(p.yes(p.get(view, "connection_notice")) == notice);
    }
};

fn count(effects: []V, tag: []const u8) usize {
    var n: usize = 0;
    for (effects) |e| {
        if (h.eq(p.s(e, "type"), tag)) n += 1;
    }
    return n;
}
fn timerSet(effects: []V, purpose: []const u8) ?i64 {
    for (effects) |e| if (h.eq(p.s(e, "type"), "set_timer") and h.eq(p.s(e, "purpose"), purpose)) return p.get(e, "delay_ms").integer;
    return null;
}
fn expectTornDown(f: *Fixture, effects: []V, generation: u64) !void {
    try expect(count(effects, "ws_close") == 1);
    try expect(f.host.state.generation == generation + 1);
    try expect(f.host.state.rpc.bearer == null);
    try expect(!link.holding(&f.host.state));
    try expect(f.pending(.timer, "background_grace") == null);
}

test "a short background holds the ready socket and resumes without a reconnect" {
    var f = try Fixture.init();
    defer f.deinit();
    const generation = f.host.state.generation;
    const held = try f.event("background", .{});
    try expect(count(held, "ws_close") == 0 and count(held, "http_cancel") == 0);
    try expect(timerSet(held, "background_grace").? == link.GRACE_MS);
    try f.expectView("background", "ready", false);
    // The held session neither reconnects nor refreshes on its own.
    f.wait(5_000);
    try expect(count(try f.frame(), "http_request") == 0);
    const resumed = try f.event("foreground", .{});
    try expect(count(resumed, "ws_close") == 0 and count(resumed, "cancel_timer") == 1);
    try expect(f.host.state.generation == generation);
    try expect(f.host.state.rpc.bearer != null and f.host.state.lifecycle == .foreground);
    try f.expectView("foreground", "ready", false);
}

test "grace expiry closes the socket exactly like an immediate background" {
    var f = try Fixture.init();
    defer f.deinit();
    const generation = f.host.state.generation;
    _ = try f.event("background", .{});
    const expired = try f.fire("background_grace");
    try expectTornDown(&f, expired, generation);
    try expect(f.host.state.lifecycle == .background and f.host.state.stale);
    try f.expectView("background", "offline", false);
    // Foreground then starts a fresh connection (auth is inert in this fixture).
    _ = try f.event("foreground", .{});
    try f.expectView("foreground", "resuming", false);
}

test "a resume after the device slept past the grace reconnects even if the timer never fired" {
    var f = try Fixture.init();
    defer f.deinit();
    var generation = f.host.state.generation;
    _ = try f.event("background", .{});
    // iOS uptime pauses in sleep: only wall time shows the 60 s away.
    f.now += 3_000;
    f.wall += 60_000;
    try expectTornDown(&f, try f.event("foreground", .{}), generation);
    try expect(f.host.state.lifecycle == .foreground);

    var g = try Fixture.init();
    defer g.deinit();
    generation = g.host.state.generation;
    _ = try g.event("background", .{});
    // A frozen process: monotonic time passed the deadline but the timer was not delivered.
    g.now += 31_000;
    g.wall += 31_000;
    try expectTornDown(&g, try g.event("foreground", .{}), generation);

    var c = try Fixture.init();
    defer c.deinit();
    generation = c.host.state.generation;
    _ = try c.event("background", .{});
    // A wall clock set backwards cannot prove a short absence.
    c.now += 1_000;
    c.wall -= 5_000;
    try expectTornDown(&c, try c.event("foreground", .{}), generation);
}

test "socket close, network change, shutdown and sign-out end the hold without reconnecting" {
    {
        var f = try Fixture.init();
        defer f.deinit();
        _ = try f.event("background", .{});
        const effects = try f.closed();
        try expect(count(effects, "http_request") == 0 and count(effects, "ws_open") == 0);
        try expect(f.host.state.auth.retry == null and f.pending(.timer, "auth_retry") == null);
        try expect(!link.holding(&f.host.state) and f.pending(.timer, "background_grace") == null);
        try f.expectView("background", "offline", false);
    }
    {
        var f = try Fixture.init();
        defer f.deinit();
        const generation = f.host.state.generation;
        _ = try f.event("background", .{});
        try expectTornDown(&f, try f.event("network_changed", .{ .available = true, .network_id = "cell" }), generation);
        try expect(f.host.state.lifecycle == .background);
    }
    {
        var f = try Fixture.init();
        defer f.deinit();
        _ = try f.event("background", .{});
        const effects = try f.event("shutdown", .{});
        try expect(count(effects, "ws_close") == 1 and count(effects, "cancel_timer") == 1);
        try expect(f.host.state.lifecycle == .stopped and f.host.state.pending.len == 0);
    }
    {
        var f = try Fixture.init();
        defer f.deinit();
        _ = try f.event("background", .{});
        const effects = try f.event("forget_host", .{ .intent_id = "forget", .host_id = "link" });
        try expect(count(effects, "ws_close") == 1);
        try expect(!link.holding(&f.host.state) and f.host.state.lifecycle == .background);
        try eql("signing_out", f.host.state.auth_state);
    }
}

test "grace_ms 0 skips or ends the hold; a session that is not ready is never held" {
    var f = try Fixture.init();
    defer f.deinit();
    var generation = f.host.state.generation;
    try expectTornDown(&f, try f.event("background", .{ .grace_ms = 0 }), generation);

    var g = try Fixture.init();
    defer g.deinit();
    generation = g.host.state.generation;
    _ = try g.event("background", .{ .grace_ms = 5_000 });
    try expect(link.holding(&g.host.state));
    // A repeated background (the platform deduplicates, but be safe) keeps the hold.
    const again = try g.event("background", .{});
    try expect(count(again, "ws_close") == 0 and link.holding(&g.host.state));
    try expectTornDown(&g, try g.event("background", .{ .grace_ms = 0 }), generation);
    try std.testing.expectError(error.InvalidArgument, g.event("background", .{ .grace_ms = -1 }));

    var c = try Fixture.init();
    defer c.deinit();
    {
        var tx = try h.Transaction.init(&c.host);
        defer tx.deinit();
        tx.state.rpc.phase = .handshaking;
        _ = try tx.commit(&c.host, c.a());
    }
    generation = c.host.state.generation;
    try expectTornDown(&c, try c.event("background", .{}), generation);
}

test "a resumed socket must show a fresh frame or it reconnects" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.frame();
    _ = try f.event("background", .{});
    f.wait(20_000);
    const resumed = try f.event("foreground", .{});
    try expect(timerSet(resumed, "liveness").? == link.LIVENESS_MS);
    // A frame buffered while the app was frozen arrives at once; it proves nothing.
    try expect(count(try f.frame(), "cancel_timer") == 0);
    const generation = f.host.state.generation;
    const dead = try f.fire("liveness");
    try expect(count(dead, "ws_close") == 1 and f.host.state.generation == generation + 1);
    try expect(f.host.state.lifecycle == .foreground and f.host.state.rpc.bearer == null);

    var g = try Fixture.init();
    defer g.deinit();
    _ = try g.frame();
    _ = try g.event("background", .{});
    g.wait(1_000);
    _ = try g.event("foreground", .{});
    g.wait(link.LIVENESS_SETTLE_MS);
    const alive = try g.frame();
    try expect(count(alive, "cancel_timer") == 1 and g.pending(.timer, "liveness") == null);
    try expect(g.host.state.rpc.bearer != null);

    // No frame was ever seen (an older gateway without heartbeats): no watchdog.
    var c = try Fixture.init();
    defer c.deinit();
    _ = try c.event("background", .{});
    c.wait(1_000);
    try expect(timerSet(try c.event("foreground", .{}), "liveness") == null);
}

test "the connection notice waits 2 s, turns lasting at 15 s and clears when ready" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.event("background", .{ .grace_ms = 0 });
    f.wait(60_000);
    const back = try f.event("foreground", .{});
    try expect(timerSet(back, "connection_notice").? == link.NOTICE_MS);
    try f.expectView("foreground", "resuming", false);
    // Transport invalidation cancels every timer; the notice keeps its original deadline.
    f.wait(500);
    const moved = try f.event("network_changed", .{ .available = true, .network_id = "cell" });
    try expect(timerSet(moved, "connection_notice").? == link.NOTICE_MS - 500);
    _ = try f.fire("connection_notice");
    try f.expectView("foreground", "resuming", true);
    _ = try f.fire("connection_notice");
    try expect(f.now - f.host.state.link.outage_since_ms.? == link.LOST_MS);
    try f.expectView("foreground", "reconnecting", true);
    try expect(f.pending(.timer, "connection_notice") == null);
    {
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        try rpc.attachBearer(&tx, "fixture-token", "0123456789abcdef0123456789abcdef", "fixture-pin");
        tx.state.rpc.phase = .ready;
        _ = try tx.commit(&f.host, f.a());
    }
    _ = try f.event("foreground", .{});
    try f.expectView("foreground", "ready", false);
    try expect(f.host.state.link.outage_since_ms == null);

    // A failure that needs the user is shown at once.
    var g = try Fixture.init();
    defer g.deinit();
    {
        var tx = try h.Transaction.init(&g.host);
        defer tx.deinit();
        tx.state.rpc.phase = .failed;
        tx.state.rpc.update_required = true;
        _ = try tx.commit(&g.host, g.a());
    }
    try g.expectView("foreground", "failed", true);
    // Offline in the foreground is not ready either, and is noticed after the delay.
    var o = try Fixture.init();
    defer o.deinit();
    _ = try o.event("network_changed", .{ .available = false, .network_id = "" });
    try o.expectView("foreground", "offline", false);
    _ = try o.fire("connection_notice");
    try o.expectView("foreground", "offline", true);
}
