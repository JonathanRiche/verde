//! Auth fixtures assert only booleans for secret-bearing values so a failure
//! never prints credentials, pairing codes, tokens, or serialized effects.
const std = @import("std");
const h = @import("host.zig");
const auth = @import("auth.zig");
const V = std.json.Value;
const expect = std.testing.expect;
const runtime_id = &@as([32]u8, @splat('1'));
const instance_id = &@as([32]u8, @splat('2'));
const device_id = &@as([32]u8, @splat('3'));
const secret = &@as([64]u8, @splat('4'));
const pin = &@as([64]u8, @splat('5'));
const scopes = [_][]const u8{ "runtime:read", "chat:read", "terminal:read", "repository:read" };
const link = "https://verdeai.dev/pair?host=https%3A%2F%2Fhost.example&grant_id=" ++ &@as([32]u8, @splat('6')) ++ "#code=" ++ &@as([64]u8, @splat('7'));
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    host: h.Host,
    now: i64 = 1,
    fn init() !Fixture {
        return .{ .arena = .init(std.testing.allocator), .host = try h.Host.init(std.testing.allocator,
            \\{"api_version":1,"host_id":"phone","label":"Dev","https_url":null,"wss_url":null,"client_revision":1,"session_nonce":"00000000000000000000000000000000","jitter_seed":1}
        ) };
    }
    fn deinit(f: *Fixture) void {
        f.host.deinit();
        f.arena.deinit();
    }
    fn event(f: *Fixture, tag: []const u8, payload: anytype) !V {
        const a = f.arena.allocator();
        var value = try h.parse(a, try h.encode(a, payload));
        if (value == .array) value = .{ .object = .empty };
        try value.object.put(a, "api_version", .{ .integer = 1 });
        try value.object.put(a, "type", .{ .string = tag });
        try value.object.put(a, "now_ms", .{ .integer = f.now });
        try value.object.put(a, "wall_time_ms", .{ .integer = f.now });
        return h.parse(a, try f.host.handle(try h.encode(a, value), a));
    }
    fn loaded(f: *Fixture) !void {
        const batch = try f.event("start", .{ .foreground = true, .network_available = true });
        for (get(batch, "effects").array.items) |effect| {
            if (!h.eq(get(effect, "type").string, "secure_store_get")) continue;
            _ = try f.event("secure_store_value", .{ .effect_id = get(effect, "effect_id").string, .generation = get(effect, "generation").string, .key = get(effect, "key").string, .value_base64 = @as(?u8, null), .@"error" = @as(?u8, null) });
        }
    }
    fn pair(f: *Fixture) !V {
        return f.event("pair", .{ .intent_id = "pair", .link = link, .device_label = "Phone", .client_nonce = &@as([32]u8, @splat('8')) });
    }
    fn response(f: *Fixture, effect: V, status: u16, body: anytype) !V {
        return f.event("http_response", .{ .effect_id = get(effect, "effect_id").string, .generation = get(effect, "generation").string, .status = status, .headers = .{}, .body_base64 = try auth.encode64(f.arena.allocator(), try h.encode(f.arena.allocator(), body)), .@"error" = @as(?u8, null) });
    }
    fn lost(f: *Fixture, effect: V) !V {
        return f.event("http_response", .{ .effect_id = get(effect, "effect_id").string, .generation = get(effect, "generation").string, .status = @as(?u8, null), .headers = .{}, .body_base64 = @as(?u8, null), .@"error" = .{ .kind = "network", .code = "reset" } });
    }
    fn done(f: *Fixture, effect: V) !V {
        return f.event("secure_store_done", .{ .effect_id = get(effect, "effect_id").string, .generation = get(effect, "generation").string, .key = get(effect, "key").string, .@"error" = @as(?u8, null) });
    }
    fn fire(f: *Fixture, effect: V) !V {
        f.now += get(effect, "delay_ms").integer;
        return f.event("timer_fired", .{ .timer_id = get(effect, "timer_id").string, .generation = get(effect, "generation").string });
    }
    fn discovery(f: *Fixture, trusted: bool, idempotent: bool) !V {
        const probe = try find(try f.pair(), "tls_probe");
        const batch = try f.event("tls_peer", .{ .effect_id = get(probe, "effect_id").string, .generation = get(probe, "generation").string, .origin = "https://host.example", .spki_sha256 = pin, .system_trusted = trusted });
        if (!trusted) return batch;
        return f.response(try find(batch, "http_request"), 200, .{ .access_protocol_version = 1, .runtime_id = runtime_id, .instance_id = instance_id, .https_url = "https://host.example", .wss_url = "wss://host.example/ws", .capabilities = if (idempotent) &[_][]const u8{ "access.pair.v1", "access.pair.idempotent.v1" } else &[_][]const u8{"access.pair.v1"} });
    }
    fn exchange(f: *Fixture, idempotent: bool) !V {
        try f.loaded();
        _ = try f.discovery(true, idempotent);
        const proposal = f.host.state.auth.proposal.?;
        const wire = @import("wire.zig");
        const query = try f.host.query("hosts", f.arena.allocator());
        const typed = try std.json.parseFromSliceLeaky(wire.Query(wire.HostsView), f.arena.allocator(), query, .{});
        try expect(h.eq(typed.data.?.items[0].trust_proposal.?.id, proposal.id));
        const write = try find(try f.event("trust_decision", .{ .intent_id = "trust", .proposal_id = proposal.id, .accept = true }), "secure_store_put");
        try expect(f.host.state.auth.pin == null);
        return find(try f.done(write), "http_request");
    }
    fn credential(f: *Fixture, exchange_effect: V) !V {
        const write = try find(try f.response(exchange_effect, 200, .{ .access_protocol_version = 1, .runtime_id = runtime_id, .instance_id = instance_id, .device_id = device_id, .device_credential = secret, .scopes = scopes }), "secure_store_put");
        try expect(f.host.state.auth.token == null);
        return find(try f.done(write), "http_request");
    }
    fn token(f: *Fixture, effect: V) !V {
        return f.response(effect, 200, .{ .access_protocol_version = 1, .access_token = secret, .token_type = "Bearer", .expires_at_ms = f.now + 900000, .scopes = scopes });
    }
};
fn get(v: V, key: []const u8) V {
    return v.object.get(key).?;
}
fn find(batch: V, tag: []const u8) !V {
    for (get(batch, "effects").array.items) |effect| if (h.eq(get(effect, "type").string, tag)) return effect;
    return error.ExpectedEffectMissing;
}
fn no(batch: V, tag: []const u8) !void {
    for (get(batch, "effects").array.items) |effect| try expect(!h.eq(get(effect, "type").string, tag));
}
test "auth happy path persists before minting, ticket subprotocols, and refresh single flight" {
    var f = try Fixture.init();
    defer f.deinit();
    const exchange_effect = try f.exchange(true);
    const token_effect = try f.credential(exchange_effect);
    const batch = try f.token(token_effect);
    const refresh = try find(batch, "set_timer");
    try expect(get(refresh, "delay_ms").integer == 780000);
    const ticket_effect = try find(batch, "http_request");
    const socket = try find(try f.response(ticket_effect, 200, .{ .access_protocol_version = 1, .ticket = secret, .expires_at_ms = f.now + 30000 }), "ws_open");
    try expect(h.eq(get(socket, "url").string, "wss://host.example/ws"));
    try expect(h.eq(get(socket, "protocols").array.items[1].string, "verde.ticket." ++ secret));
    const refreshed = try find(try f.fire(refresh), "http_request");
    try expect(h.eq(get(refreshed, "url").string, "https://host.example/auth/access-token"));
    try no(try f.event("foreground", .{}), "http_request");
    _ = try f.token(refreshed);
    const query = try f.host.query("hosts", f.arena.allocator());
    try expect(std.mem.indexOf(u8, query, secret) == null);
    try expect(std.mem.indexOf(u8, query, &@as([64]u8, @splat('7'))) == null);
}
test "auth lost exchange response retries identical nonce and grant then succeeds" {
    var f = try Fixture.init();
    defer f.deinit();
    const first = try f.exchange(true);
    const timer = try find(try f.lost(first), "set_timer");
    const second = try find(try f.fire(timer), "http_request");
    try expect(h.eq(get(first, "body_base64").string, get(second, "body_base64").string));
    _ = try f.credential(second);
    try expect(f.host.state.auth.pair == null);
    try expect(h.eq(f.host.state.auth_state, "paired"));
    try no(try f.lost(first), "http_request");
}
test "auth revoked device retries one 401 then requires repair" {
    var f = try Fixture.init();
    defer f.deinit();
    const token_effect = try f.credential(try f.exchange(true));
    const retry_effect = try find(try f.response(token_effect, 401, .{}), "http_request");
    try no(try f.response(retry_effect, 401, .{}), "http_request");
    try expect(h.eq(f.host.state.auth_state, "repair_required"));
    try no(try f.event("foreground", .{}), "http_request");
}
test "auth refuses invalid system trust and unsafe automatic exchange retries" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.loaded();
    try no(try f.discovery(false, true), "http_request");
    var legacy = try Fixture.init();
    defer legacy.deinit();
    try no(try legacy.lost(try legacy.exchange(false)), "set_timer");
    try expect(legacy.host.state.auth.blocked);
}
test "auth pair parser accepts native and App Link, rejects query secrets and ambiguous inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try auth.parseLink(arena.allocator(), link);
    _ = try auth.parseLink(arena.allocator(), "verde://pair?host=https%3A%2F%2Fhost.example&grant_id=" ++ &@as([32]u8, @splat('6')) ++ "#code=" ++ &@as([64]u8, @splat('7')));
    const bad = [_][]const u8{ "https://evil.example/pair?host=x#code=x", "verde://pair?host=https://host.example&code=x#code=x", link ++ "&code=other", "verde://pair?host=http://host.example&grant_id=" ++ &@as([32]u8, @splat('6')) ++ "#code=" ++ &@as([64]u8, @splat('7')) };
    for (bad) |value| {
        const result = auth.parseLink(arena.allocator(), value);
        try expect(if (result) |_| false else |_| true);
    }
}

test "auth denied trust and stale proposal never send secrets" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.loaded();
    _ = try f.discovery(true, true);
    // Copy: the proposal id borrows host state that the next event frees.
    const id = try f.arena.allocator().dupe(u8, f.host.state.auth.proposal.?.id);
    try no(try f.event("trust_decision", .{ .intent_id = "deny", .proposal_id = id, .accept = false }), "http_request");
    try no(try f.event("retry_connection", .{ .intent_id = "retry" }), "http_request");
    const result = f.event("trust_decision", .{ .intent_id = "stale", .proposal_id = id, .accept = true });
    try expect(if (result) |_| false else |err| err == error.InvalidArgument);
}

test "auth changed TLS pin requires durable retrust before credential reuse" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.credential(try f.exchange(true));
    _ = try f.event("background", .{});
    const probe = try find(try f.event("foreground", .{}), "tls_probe");
    const discover = try find(try f.event("tls_peer", .{ .effect_id = get(probe, "effect_id").string, .generation = get(probe, "generation").string, .origin = "https://host.example", .spki_sha256 = &@as([64]u8, @splat('9')), .system_trusted = true }), "http_request");
    const batch = try f.response(discover, 200, .{ .access_protocol_version = 1, .runtime_id = runtime_id, .instance_id = instance_id, .https_url = "https://host.example", .wss_url = "wss://host.example/ws", .capabilities = [_][]const u8{ "access.pair.v1", "access.pair.idempotent.v1" } });
    try no(batch, "http_request");
    try expect(f.host.state.auth.proposal != null);
    const write = try find(try f.event("trust_decision", .{ .intent_id = "retrust", .proposal_id = f.host.state.auth.proposal.?.id, .accept = true }), "secure_store_put");
    _ = try find(try f.done(write), "http_request");
}

test "auth a held background resumes without probe, token or ticket; grace expiry reconnects from the probe" {
    var f = try Fixture.init();
    defer f.deinit();
    const batch = try f.token(try f.credential(try f.exchange(true)));
    _ = try find(try f.response(try find(batch, "http_request"), 200, .{ .access_protocol_version = 1, .ticket = secret, .expires_at_ms = f.now + 30000 }), "ws_open");
    f.host.state.rpc.phase = .ready;
    f.host.state.rpc.instance_id = instance_id;
    try expect(h.eq(f.host.state.auth_state, "paired"));
    const held = try f.event("background", .{});
    try no(held, "ws_close");
    try no(held, "http_cancel");
    f.now += 5000;
    const resumed = try f.event("foreground", .{});
    try no(resumed, "tls_probe");
    try no(resumed, "http_request");
    try expect(f.host.state.rpc.bearer != null and f.host.state.auth.token != null);
    _ = try find(try f.fire(try find(try f.event("background", .{}), "set_timer")), "ws_close");
    try expect(f.host.state.auth.token == null);
    _ = try find(try f.event("foreground", .{}), "tls_probe");
}

fn findUrl(batch: V, suffix: []const u8) !V {
    for (get(batch, "effects").array.items) |effect| {
        if (!h.eq(get(effect, "type").string, "http_request")) continue;
        if (std.mem.endsWith(u8, get(effect, "url").string, suffix)) return effect;
    }
    return error.ExpectedEffectMissing;
}
test "auth RPC 401 refresh retries the same envelope once then stops on another 401" {
    var f = try Fixture.init();
    defer f.deinit();
    const batch = try f.token(try f.credential(try f.exchange(true)));
    const rpc_effect = try findUrl(batch, "/api/rpc");
    const refresh = try findUrl(try f.response(rpc_effect, 401, .{}), "/auth/access-token");
    try expect(f.host.state.rpc.results.len == 0);
    try no(try f.event("foreground", .{}), "http_request");
    const retried = try findUrl(try f.token(refresh), "/api/rpc");
    try expect(h.eq(get(rpc_effect, "body_base64").string, get(retried, "body_base64").string));
    try no(try f.response(retried, 401, .{}), "http_request");
    try expect(h.eq(f.host.state.auth_state, "repair_required"));
    try expect(f.host.state.rpc.bearer == null);
    // A handshake call leaves no result: nobody would take it.
    try expect(f.host.state.rpc.results.len == 0);
    try expect(h.eq(f.host.state.host_error.?.code, "repair_required"));
}

// Establish auth through real events; handshake/snapshot behavior is covered by
// the RPC/sync harnesses. These tests isolate removal from those consumers.
fn readyForRemoval(f: *Fixture) !void {
    _ = try f.token(try f.credential(try f.exchange(true)));
    f.host.state.rpc.phase = .ready;
    f.host.state.rpc.instance_id = instance_id;
}
fn removal(f: *Fixture, tag: []const u8, id: []const u8) !V {
    return f.event(tag, .{ .intent_id = id, .host_id = "phone" });
}
fn revokeResponse(f: *Fixture, effect: V) !V {
    const request = try h.parse(f.arena.allocator(), try auth.decode64(f.arena.allocator(), get(effect, "body_base64").string));
    try expect(h.eq(get(request, "method").string, "device.self.revoke"));
    try expect(h.eq(get(get(request, "target"), "runtime_id").string, runtime_id));
    return f.response(effect, 200, .{ .jsonrpc = "2.0", .id = get(request, "id").integer, .result = .{ .access_protocol_version = 1, .revoked = true, .device_id = device_id } });
}
/// K-17: after the sync checkpoint, attention and push records go, then the
/// chat index is read and deleted (no chat records exist in these tests).
fn finishK17Records(f: *Fixture, sync_delete: V) !void {
    const attention = try find(try f.done(sync_delete), "secure_store_delete");
    try expect(std.mem.endsWith(u8, get(attention, "key").string, "/attention"));
    const push = try find(try f.done(attention), "secure_store_delete");
    try expect(std.mem.endsWith(u8, get(push, "key").string, "/push"));
    const index_read = try find(try f.done(push), "secure_store_get");
    try expect(std.mem.endsWith(u8, get(index_read, "key").string, "/chat_index"));
    try expect(h.eq(f.host.state.auth_state, "signing_out"));
    const batch = try f.event("secure_store_value", .{ .effect_id = get(index_read, "effect_id").string, .generation = get(index_read, "generation").string, .key = get(index_read, "key").string, .value_base64 = @as(?u8, null), .@"error" = @as(?u8, null) });
    const index_delete = try find(batch, "secure_store_delete");
    try expect(std.mem.endsWith(u8, get(index_delete, "key").string, "/chat_index"));
    try expect(h.eq(f.host.state.auth_state, "signing_out"));
    _ = try f.done(index_delete);
}
fn finishRemoval(f: *Fixture, first: V) !void {
    try expect(h.eq(f.host.state.auth_state, "signing_out"));
    try expect(f.host.state.auth.token == null and f.host.state.rpc.bearer == null);
    const second = try find(try f.done(first), "secure_store_delete");
    try expect(h.eq(f.host.state.auth_state, "signing_out"));
    const third = try find(try f.done(second), "secure_store_delete");
    try expect(std.mem.endsWith(u8, get(third, "key").string, "/sync"));
    try expect(h.eq(f.host.state.auth_state, "signing_out"));
    try finishK17Records(f, third);
    try expect(h.eq(f.host.state.auth_state, "signed_out"));
    try expect(f.host.state.auth.pin == null and f.host.state.auth.credential == null);
    try expect(f.host.state.config.https_url == null);
}
test "sign out correlates revoke then waits for both deletes and permits re-pair" {
    var f = try Fixture.init();
    defer f.deinit();
    try readyForRemoval(&f);
    const request = try findUrl(try removal(&f, "sign_out", "out"), "/api/rpc");
    try expect(h.eq(f.host.state.auth_state, "paired"));
    const batch = try revokeResponse(&f, request);
    _ = try find(batch, "cancel_timer");
    try finishRemoval(&f, try find(batch, "secure_store_delete"));
    // A new operation ID on the same profile can start a complete new pairing.
    const probe = try find(try f.event("pair", .{ .intent_id = "pair-again", .link = link, .device_label = "Phone", .client_nonce = &@as([32]u8, @splat('9')) }), "tls_probe");
    const discovery = try find(try f.event("tls_peer", .{ .effect_id = get(probe, "effect_id").string, .generation = get(probe, "generation").string, .origin = "https://host.example", .spki_sha256 = pin, .system_trusted = true }), "http_request");
    _ = try f.response(discovery, 200, .{ .access_protocol_version = 1, .runtime_id = runtime_id, .instance_id = instance_id, .https_url = "https://host.example", .wss_url = "wss://host.example/ws", .capabilities = .{"access.pair.v1"} });
    const write = try find(try f.event("trust_decision", .{ .intent_id = "trust-again", .proposal_id = f.host.state.auth.proposal.?.id, .accept = true }), "secure_store_put");
    _ = try f.credential(try find(try f.done(write), "http_request"));
    try expect(h.eq(f.host.state.auth_state, "paired"));
}
test "sign out offline and lost revoke remain unconfirmed until explicit forget" {
    for ([_]bool{ false, true }) |lost| {
        var f = try Fixture.init();
        defer f.deinit();
        try readyForRemoval(&f);
        if (!lost) _ = try f.event("network_changed", .{ .available = false, .network_id = "offline" });
        var batch = try removal(&f, "sign_out", "out");
        if (lost) batch = try f.lost(try findUrl(batch, "/api/rpc"));
        try no(batch, "secure_store_delete");
        try expect(h.eq(f.host.state.host_error.?.code, "sign_out_unconfirmed"));
        try expect(f.host.state.auth.credential != null);
        try finishRemoval(&f, try find(try removal(&f, "forget_host", "forget"), "secure_store_delete"));
    }
}

test "paired host recovers from transient tls/cancelled failure on retry, foreground, and network change without force-close" {
    // 1) Transient TLS failure while paired: stops hammering immediately, then recovers on retry_connection.
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.token(try f.credential(try f.exchange(true)));
    _ = try f.event("background", .{});
    const probe1 = try find(try f.event("foreground", .{}), "tls_probe");
    const blocked_batch = try f.event("tls_peer", .{
        .effect_id = get(probe1, "effect_id").string,
        .generation = get(probe1, "generation").string,
        .origin = "https://host.example",
        .spki_sha256 = "",
        .system_trusted = false,
        .@"error" = .{ .kind = "tls", .code = "certificate" },
    });
    try no(blocked_batch, "tls_probe");
    try no(blocked_batch, "http_request");
    try expect(f.host.state.auth.blocked and h.eq(f.host.state.auth.phase, "failed"));
    // Explicit retry_connection re-probes from tls_probe (never sending credentials until verified).
    const probe2 = try find(try f.event("retry_connection", .{ .intent_id = "retry-tls" }), "tls_probe");
    try expect(!f.host.state.auth.blocked);
    const discover = try find(try f.event("tls_peer", .{
        .effect_id = get(probe2, "effect_id").string,
        .generation = get(probe2, "generation").string,
        .origin = "https://host.example",
        .spki_sha256 = pin,
        .system_trusted = true,
        .@"error" = @as(?u8, null),
    }), "http_request");
    const token_req = try find(try f.response(discover, 200, .{
        .access_protocol_version = 1,
        .runtime_id = runtime_id,
        .instance_id = instance_id,
        .https_url = "https://host.example",
        .wss_url = "wss://host.example/ws",
        .capabilities = .{"access.pair.v1"},
    }), "http_request");
    _ = try f.token(token_req);
    try expect(f.host.state.auth.token != null and !f.host.state.auth.blocked);

    // 2) Same recoverable failure also clears on background -> foreground AND on network route change.
    _ = try f.event("background", .{});
    const probe3 = try find(try f.event("foreground", .{}), "tls_probe");
    _ = try f.event("tls_peer", .{
        .effect_id = get(probe3, "effect_id").string,
        .generation = get(probe3, "generation").string,
        .origin = "https://host.example",
        .spki_sha256 = "",
        .system_trusted = false,
        .@"error" = .{ .kind = "tls", .code = "certificate" },
    });
    try expect(f.host.state.auth.blocked);
    _ = try f.event("background", .{});
    _ = try find(try f.event("foreground", .{}), "tls_probe");
    try expect(!f.host.state.auth.blocked);

    // Network route switch also unblocks a recoverable failure while staying in foreground.
    const probe4 = try find(try f.event("network_changed", .{ .available = true, .network_id = "net-2" }), "tls_probe");
    _ = try f.event("tls_peer", .{
        .effect_id = get(probe4, "effect_id").string,
        .generation = get(probe4, "generation").string,
        .origin = "https://host.example",
        .spki_sha256 = "",
        .system_trusted = false,
        .@"error" = .{ .kind = "tls", .code = "certificate" },
    });
    try expect(f.host.state.auth.blocked);
    _ = try find(try f.event("network_changed", .{ .available = true, .network_id = "net-3" }), "tls_probe");
    try expect(!f.host.state.auth.blocked);

    // 3) Cancelled core.status handshake schedules retry instead of permanently blocking.
    var g = try Fixture.init();
    defer g.deinit();
    const tok_batch = try g.token(try g.credential(try g.exchange(true)));
    const status_req = try findUrl(tok_batch, "/api/rpc");
    const cancelled_batch = try g.event("http_response", .{
        .effect_id = get(status_req, "effect_id").string,
        .generation = get(status_req, "generation").string,
        .status = @as(?u16, null),
        .headers = .{},
        .body_base64 = @as(?[]const u8, null),
        .@"error" = .{ .kind = "cancelled", .code = "cancelled" },
    });
    _ = try find(cancelled_batch, "set_timer");
    try expect(!g.host.state.auth.blocked and h.eq(g.host.state.auth.phase, "reconnecting"));

    // 4) Manual retry_connection while a paired host is stuck mid-probe/auth tears down the
    // hung transport and starts a fresh tls_probe immediately.
    var r = try Fixture.init();
    defer r.deinit();
    _ = try r.token(try r.credential(try r.exchange(true)));
    _ = try r.event("background", .{});
    const hung_probe = try find(try r.event("foreground", .{}), "tls_probe");
    const gen_before = r.host.state.generation;
    const retried = try r.event("retry_connection", .{ .intent_id = "retry-hung-probe" });
    const fresh_probe = try find(retried, "tls_probe");
    try expect(r.host.state.generation == gen_before + 1);
    try expect(!h.eq(get(hung_probe, "effect_id").string, get(fresh_probe, "effect_id").string));

    // 5) Already-paired host seeing a corrupt/proxy discovery body backs off instead of blocking.
    const disc_req = try find(try r.event("tls_peer", .{
        .effect_id = get(fresh_probe, "effect_id").string,
        .generation = get(fresh_probe, "generation").string,
        .origin = "https://host.example",
        .spki_sha256 = pin,
        .system_trusted = true,
        .@"error" = @as(?u8, null),
    }), "http_request");
    const proxy_html = try r.event("http_response", .{
        .effect_id = get(disc_req, "effect_id").string,
        .generation = get(disc_req, "generation").string,
        .status = 200,
        .headers = .{},
        .body_base64 = try auth.encode64(r.arena.allocator(), "<html>502</html>"),
        .@"error" = @as(?u8, null),
    });
    _ = try find(proxy_html, "set_timer");
    try expect(!r.host.state.auth.blocked and h.eq(r.host.state.auth.phase, "reconnecting"));
}

/// A paired phone reading its saved records, as after a cold launch; returns the first probe.
fn relaunched(f: *Fixture) !V {
    const a = f.arena.allocator();
    const records = [_][]const u8{
        try h.encode(a, .{ .version = 1, .origin = "https://host.example", .wss_url = "wss://host.example/ws", .spki_sha256 = pin, .runtime_id = runtime_id, .instance_id = instance_id }),
        try h.encode(a, .{ .version = 1, .runtime_id = runtime_id, .device_id = device_id, .device_credential = secret, .scopes = scopes }),
    };
    const batch = try f.event("start", .{ .foreground = true, .network_available = true });
    var last = batch;
    for (get(batch, "effects").array.items) |effect| {
        if (!h.eq(get(effect, "type").string, "secure_store_get")) continue;
        const key = get(effect, "key").string;
        const value: ?[]const u8 = if (std.mem.endsWith(u8, key, "/profile")) try auth.encode64(a, records[0]) else if (std.mem.endsWith(u8, key, "/credential")) try auth.encode64(a, records[1]) else null;
        last = try f.event("secure_store_value", .{ .effect_id = get(effect, "effect_id").string, .generation = get(effect, "generation").string, .key = key, .value_base64 = value, .@"error" = @as(?u8, null) });
    }
    return find(last, "tls_probe");
}
fn peer(f: *Fixture, probe: V, failure: ?struct { kind: []const u8, code: []const u8 }) !V {
    return f.event("tls_peer", .{ .effect_id = get(probe, "effect_id").string, .generation = get(probe, "generation").string, .origin = "https://host.example", .spki_sha256 = if (failure == null) pin else "", .system_trusted = failure == null, .@"error" = failure });
}
fn named(batch: V, purpose: []const u8) !V {
    for (get(batch, "effects").array.items) |effect| {
        if (h.eq(get(effect, "type").string, "set_timer") and h.eq(get(effect, "purpose").string, purpose)) return effect;
    }
    return error.ExpectedEffectMissing;
}
fn rpcResult(f: *Fixture, effect: V, body: anytype) !V {
    const call = try h.parse(f.arena.allocator(), try auth.decode64(f.arena.allocator(), get(effect, "body_base64").string));
    return f.response(effect, 200, .{ .jsonrpc = "2.0", .id = get(call, "id").integer, .result = body });
}

/// What both phones report for a connection that ends inside the TLS handshake; returns the timer
/// for the next try.
fn brokenOff(f: *Fixture, probe: V) !V {
    return named(try peer(f, probe, .{ .kind = "network", .code = "reset" }), "auth_retry");
}

test "a paired host is connected within 8 s of the network's return, without Retry or a network change" {
    // The longer outages are the ones the shared delay alone would answer 16 or 30 s late.
    for ([_]i64{ 15_000, 17_000, 20_000, 40_000, 170_000 }) |outage| try reconnects(outage);
}
fn reconnects(outage: i64) !void {
    var f = try Fixture.init();
    defer f.deinit();
    const began = f.now;
    var probe = try relaunched(&f);
    var probes: usize = 0;
    while (f.now - began < outage) : (probes += 1) {
        const timer = try brokenOff(&f, probe);
        try expect(!f.host.state.auth.blocked and f.host.state.host_error.?.retryable);
        probe = try find(try f.fire(timer), "tls_probe");
    }
    // The quick first tries stay, and there is no busy loop.
    if (outage == 15_000) try expect(probes >= 4 and probes <= 6);
    // The probe in flight is the first one after the outage, and everything after it answers at once.
    try expect(f.now - began - outage <= auth.QUICK_RETRY_MS);
    const signed_in = try signIn(&f, probe);
    _ = try find(try f.response(try findUrl(signed_in, "/auth/websocket-ticket"), 200, .{ .access_protocol_version = 1, .ticket = secret, .expires_at_ms = f.now + 30000 }), "ws_open");
    try shakeHands(&f, signed_in);
}

/// Answers a probe and everything up to the token. The batch asks for `core.status` and a ticket.
fn signIn(f: *Fixture, probe: V) !V {
    const discovery = try find(try peer(f, probe, null), "http_request");
    return f.token(try find(try discovered(f, discovery), "http_request"));
}
fn discovered(f: *Fixture, discovery: V) !V {
    return f.response(discovery, 200, .{ .access_protocol_version = 1, .runtime_id = runtime_id, .instance_id = instance_id, .https_url = "https://host.example", .wss_url = "wss://host.example/ws", .capabilities = .{"access.pair.v1"} });
}
/// Answers `core.status` with the least a host may say (the iOS test of a real broken handshake
/// sends the same) and returns the `core.capabilities` request.
fn statusOk(f: *Fixture, signed_in: V) !V {
    return findUrl(try rpcResult(f, try findUrl(signed_in, "/api/rpc"), .{ .runtime_id = runtime_id, .instance_id = instance_id, .server_version = "1.0", .headless_protocol_version = 1, .min_supported = 1, .max_supported = 1, .protocol_version = 26, .pid = 1, .session_count = 0, .chat_turn_count = 0, .capabilities = .{ .chat = true } }), "/api/rpc");
}
fn shakeHands(f: *Fixture, signed_in: V) !void {
    _ = try rpcResult(f, try statusOk(f, signed_in), .{ .runtime_id = runtime_id, .instance_id = instance_id, .headless_protocol_version = 1, .min_supported = 1, .max_supported = 1, .capabilities = .{ .chat = true } });
    try expect(h.link.ready(&f.host.state) and f.host.state.host_error == null);
}

test "any number of failed or interrupted handshakes leaves room for a good one" {
    for ([_]bool{ true, false }) |interrupted| {
        var f = try Fixture.init();
        defer f.deinit();
        var probe = try relaunched(&f);
        for (0..300) |round| {
            const signed_in = try signIn(&f, probe);
            // By turns in `core.status` and in `core.capabilities`.
            const open = if (round % 2 == 0) try findUrl(signed_in, "/api/rpc") else try statusOk(&f, signed_in);
            if (interrupted) {
                _ = try f.event("background", .{ .grace_ms = 0 });
                probe = try find(try f.event("foreground", .{}), "tls_probe");
            } else {
                probe = try find(try f.fire(try named(try f.response(open, 503, .{}), "auth_retry")), "tls_probe");
            }
            try expect(f.host.state.rpc.results.len == 0);
        }
        try shakeHands(&f, try signIn(&f, probe));
    }
}

test "a proxy that answers 502 everywhere never ends the pairing, and verde keeps trying by itself" {
    const Step = enum { discovery, token, ticket, rpc };
    for ([_]u16{ 502, 503, 504 }) |status| for (std.enums.values(Step)) |step| {
        var f = try Fixture.init();
        defer f.deinit();
        var probe = try relaunched(&f);
        const began = f.now;
        var signed_in: V = undefined;
        var ticket: ?V = null;
        var tries: usize = 0;
        while (f.now - began < 10 * 60_000) : (tries += 1) {
            var refused: V = undefined;
            if (ticket) |open| {
                refused = open;
            } else {
                refused = try find(try peer(&f, probe, null), "http_request");
                if (step != .discovery) refused = try find(try discovered(&f, refused), "http_request");
                if (step == .ticket or step == .rpc) {
                    signed_in = try f.token(refused);
                    refused = try findUrl(signed_in, if (step == .rpc) "/api/rpc" else "/auth/websocket-ticket");
                }
            }
            const timer = try named(try f.response(refused, status, .{ .proxy = "Bad Gateway" }), "auth_retry");
            try expect(get(timer, "delay_ms").integer <= 30_500);
            try expect(h.eq(f.host.state.auth_state, "paired") and !f.host.state.auth.blocked);
            try expect(f.host.state.auth.credential != null and f.host.state.host_error.?.retryable);
            const next = try f.fire(timer);
            switch (step) {
                .ticket => ticket = try findUrl(next, "/auth/websocket-ticket"),
                // The session's own checks are still good; only the token is asked for again.
                .token => {
                    refused = try findUrl(next, "/auth/access-token");
                    probe = refused;
                    ticket = refused;
                },
                else => probe = try find(next, "tls_probe"),
            }
        }
        try expect(tries >= 20);
        // The computer is back.
        switch (step) {
            .discovery, .rpc => try shakeHands(&f, try signIn(&f, probe)),
            .token => try shakeHands(&f, try f.token(probe)),
            .ticket => {
                _ = try find(try f.response(ticket.?, 200, .{ .access_protocol_version = 1, .ticket = secret, .expires_at_ms = f.now + 30000 }), "ws_open");
                try shakeHands(&f, signed_in);
            },
        }
    };
}

test "a real 403 for a ticket or the handshake stops verde until something changes" {
    for ([_][]const u8{ "/auth/websocket-ticket", "/api/rpc" }) |url| {
        var f = try Fixture.init();
        defer f.deinit();
        const signed_in = try signIn(&f, try relaunched(&f));
        const batch = try f.response(try findUrl(signed_in, url), 403, .{ .ok = false, .@"error" = "insufficient_scope" });
        try expect(if (named(batch, "auth_retry")) |_| false else |_| true);
        try no(batch, "http_request");
        try expect(f.host.state.auth.blocked and f.host.state.auth.retry == null);
        try expect(h.eq(f.host.state.auth_state, "paired") and f.host.state.auth.credential != null);
        const probe = try find(try f.event("retry_connection", .{ .intent_id = "retry" }), "tls_probe");
        try shakeHands(&f, try signIn(&f, probe));
    }
}

test "a live session survives a proxy that refuses its websocket and its new token" {
    var f = try Fixture.init();
    defer f.deinit();
    const signed_in = try signIn(&f, try relaunched(&f));
    try shakeHands(&f, signed_in);
    const refresh = try named(signed_in, "auth_refresh");
    var ticket = try findUrl(signed_in, "/auth/websocket-ticket");
    // What a phone reports when the upgrade is answered with a 502.
    for (0..20) |_| {
        const opened = try find(try f.response(ticket, 200, .{ .access_protocol_version = 1, .ticket = secret, .expires_at_ms = f.now + 30000 }), "ws_open");
        const timer = try named(try f.event("ws_closed", .{ .socket_id = get(opened, "effect_id").string, .generation = get(opened, "generation").string, .code = @as(?u16, null), .clean = false, .@"error" = .{ .kind = "network", .code = "unknown" } }), "auth_retry");
        ticket = try findUrl(try f.fire(timer), "/auth/websocket-ticket");
    }
    f.now += get(refresh, "delay_ms").integer;
    var mint = try findUrl(try f.event("timer_fired", .{ .timer_id = get(refresh, "timer_id").string, .generation = get(refresh, "generation").string }), "/auth/access-token");
    for (0..20) |_| mint = try findUrl(try f.fire(try named(try f.response(mint, 502, .{}), "auth_retry")), "/auth/access-token");
    try expect(h.eq(f.host.state.auth_state, "paired") and !f.host.state.auth.blocked);
    _ = try findUrl(try f.token(mint), "/auth/websocket-ticket");
    try expect(h.link.ready(&f.host.state) and f.host.state.host_error == null);
}

test "a computer that stays off is tried less often after three minutes, until something changes" {
    var f = try Fixture.init();
    defer f.deinit();
    var probe = try relaunched(&f);
    const began = f.now;
    // Each wait is the listed one plus at most 500 ms, except that the cap includes its jitter.
    for ([_]i64{ 500, 1_000, 2_000, 4_000 }) |base| probe = try waits(&f, probe, base, base + 500);
    while (f.now - began < auth.QUICK_RETRY_FOR_MS) probe = try waits(&f, probe, 7_500, 8_000);
    for (0..100) |_| probe = try waits(&f, probe, 30_000, 30_000);
    // Another network, a return to verde and Retry all start again with the quick tries.
    probe = try find(try f.event("network_changed", .{ .available = true, .network_id = "other" }), "tls_probe");
    for ([_]i64{ 500, 1_000, 2_000, 4_000 }) |base| probe = try waits(&f, probe, base, base + 500);
    probe = try waits(&f, probe, 7_500, 8_000);
    f.now += auth.QUICK_RETRY_FOR_MS;
    probe = try waits(&f, probe, 16_000, 16_500);
    _ = try brokenOff(&f, probe);
    _ = try f.event("background", .{});
    probe = try waits(&f, try find(try f.event("foreground", .{}), "tls_probe"), 500, 1_000);
    f.now += auth.QUICK_RETRY_FOR_MS;
    _ = try brokenOff(&f, probe);
    probe = try find(try f.event("retry_connection", .{ .intent_id = "again" }), "tls_probe");
    _ = try waits(&f, probe, 500, 1_000);
}

test "pairing keeps the shared delay" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.loaded();
    var probe = try find(try f.pair(), "tls_probe");
    for ([_]i64{ 500, 1_000, 2_000, 4_000 }) |base| probe = try waits(&f, probe, base, base + 500);
    // Another network means a try at once, but unlike for a paired host no new start of the waits.
    probe = try find(try f.event("network_changed", .{ .available = true, .network_id = "other" }), "tls_probe");
    for ([_]i64{ 8_000, 16_000 }) |base| probe = try waits(&f, probe, base, base + 500);
    _ = try waits(&f, probe, 30_000, 30_000);
}

test "coming back within the hold tries a missing socket at once, with the quick waits" {
    // The timer for the next try is still armed, or it fired during the hold and did nothing.
    for ([_]bool{ false, true }) |fired| {
        var f = try Fixture.init();
        defer f.deinit();
        const signed_in = try signIn(&f, try relaunched(&f));
        try shakeHands(&f, signed_in);
        // The session works, but no ticket for a socket comes through.
        var ticket = try findUrl(signed_in, "/auth/websocket-ticket");
        var timer = try named(try f.lost(ticket), "auth_retry");
        const began = f.now;
        while (f.now - began < 4 * 60_000) {
            ticket = try findUrl(try f.fire(timer), "/auth/websocket-ticket");
            timer = try named(try f.lost(ticket), "auth_retry");
        }
        try expect(get(timer, "delay_ms").integer == 30_000);
        const generation = f.host.state.generation;
        if (fired) f.now += 29_000;
        _ = try f.event("background", .{});
        if (fired) {
            f.now += 1_000;
            try no(try f.event("timer_fired", .{ .timer_id = get(timer, "timer_id").string, .generation = get(timer, "generation").string }), "http_request");
        }
        f.now += 2_000;
        const back = try f.event("foreground", .{});
        // What still works stays; only the ticket is asked for again.
        try no(back, "tls_probe");
        try expect(f.host.state.generation == generation and h.link.ready(&f.host.state));
        ticket = try findUrl(back, "/auth/websocket-ticket");
        try expect(get(try named(try f.lost(ticket), "auth_retry"), "delay_ms").integer <= 1_000);
    }
}

test "a download asks for its pass as soon as the host's ticket comes through again" {
    var f = try Fixture.init();
    defer f.deinit();
    const signed_in = try signIn(&f, try relaunched(&f));
    const opened = try find(try f.response(try findUrl(signed_in, "/auth/websocket-ticket"), 200, .{ .access_protocol_version = 1, .ticket = secret, .expires_at_ms = f.now + 30000 }), "ws_open");
    try shakeHands(&f, signed_in);
    var ask = try findUrl(try f.event("download_start", .{ .intent_id = "i1", .download_id = "s1", .path = "/home/u/a.apk", .transport = "system" }), "/api/file/pass");
    // The link is gone, but the session still counts as connected.
    const retry = try named(try f.event("ws_closed", .{ .socket_id = get(opened, "effect_id").string, .generation = get(opened, "generation").string, .code = @as(?u16, null), .clean = false, .@"error" = .{ .kind = "network", .code = "reset" } }), "auth_retry");
    const began = f.now;
    var timer = try named(try f.lost(ask), "download_retry");
    while (f.now - began < 60_000) {
        ask = try findUrl(try f.fire(timer), "/api/file/pass");
        timer = try named(try f.lost(ask), "download_retry");
    }
    const ticket = try findUrl(try f.fire(retry), "/auth/websocket-ticket");
    try expect(h.link.ready(&f.host.state));
    const back = try f.response(ticket, 200, .{ .access_protocol_version = 1, .ticket = secret, .expires_at_ms = f.now + 30000 });
    _ = try find(back, "ws_open");
    _ = try findUrl(back, "/api/file/pass");
}

/// Fails this probe and returns the next, which must come after a wait in this range.
fn waits(f: *Fixture, probe: V, least: i64, most: i64) !V {
    const timer = try brokenOff(f, probe);
    const delay = get(timer, "delay_ms").integer;
    try expect(delay >= least and delay <= most);
    return find(try f.fire(timer), "tls_probe");
}

test "a refused certificate stays refused: no retry from the probe or any request" {
    for ([_][]const u8{ "certificate", "pin_mismatch" }) |code| {
        var f = try Fixture.init();
        defer f.deinit();
        const batch = try peer(&f, try relaunched(&f), .{ .kind = "tls", .code = code });
        try no(batch, "tls_probe");
        try expect(if (named(batch, "auth_retry")) |_| false else |_| true);
        try expect(f.host.state.auth.blocked and !f.host.state.host_error.?.retryable);

        var g = try Fixture.init();
        defer g.deinit();
        const discovery = try find(try peer(&g, try relaunched(&g), null), "http_request");
        const refused = try g.event("http_response", .{ .effect_id = get(discovery, "effect_id").string, .generation = get(discovery, "generation").string, .status = @as(?u8, null), .headers = .{}, .body_base64 = @as(?u8, null), .@"error" = .{ .kind = "tls", .code = code } });
        try expect(if (named(refused, "auth_retry")) |_| false else |_| true);
        try expect(g.host.state.auth.blocked and !g.host.state.host_error.?.retryable);
    }
}

test "an accepted host is kept while its save waits for the phone to be unlocked" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.loaded();
    _ = try f.discovery(true, true);
    const write = try find(try f.event("trust_decision", .{ .intent_id = "trust", .proposal_id = f.host.state.auth.proposal.?.id, .accept = true }), "secure_store_put");
    _ = try f.event("secure_store_done", .{ .effect_id = get(write, "effect_id").string, .generation = get(write, "generation").string, .key = get(write, "key").string, .@"error" = .{ .code = "locked" } });
    try expect(f.host.state.host_error.?.retryable and f.host.state.auth.pin == null);
    _ = try f.event("background", .{});
    _ = try f.event("foreground", .{});
    const again = try find(try f.event("retry_connection", .{ .intent_id = "retry" }), "secure_store_put");
    try expect(h.eq(get(write, "value_base64").string, get(again, "value_base64").string));
    // The host is checked again before the pairing code leaves the phone.
    const batch = try f.done(again);
    _ = try find(batch, "tls_probe");
    try no(batch, "http_request");
    try expect(h.eq(f.host.state.auth.pin.?.spki_sha256, pin));
}

test "sign out removes the credential even when another record's removal is answered late" {
    var f = try Fixture.init();
    defer f.deinit();
    try readyForRemoval(&f);
    const request = try findUrl(try removal(&f, "sign_out", "out"), "/api/rpc");
    // While the computer answers, sync gives up on a saved copy that has grown too large.
    var tx = try h.Transaction.init(&f.host);
    defer tx.deinit();
    const a = tx.allocator();
    const pad = try a.alloc(u8, h.sync.delta.CHECKPOINT_MAX + 1);
    @memset(pad, 'x');
    var snapshot: std.json.ObjectMap = .empty;
    try snapshot.put(a, "pad", .{ .string = pad });
    tx.state.rpc.runtime_capabilities = &.{h.sync.delta.CAPABILITY};
    tx.state.sync.snapshot = .{ .object = snapshot };
    tx.state.sync.has_catalog = true;
    tx.state.sync.cursor = 1;
    tx.state.sync.nonce = "nonce";
    tx.state.sync.delta.loaded = true;
    tx.state.sync.delta.instance_id = instance_id;
    try h.sync.delta.persist(&tx);
    const late = try find(try h.parse(f.arena.allocator(), try tx.commit(&f.host, f.arena.allocator())), "secure_store_delete");
    try expect(std.mem.endsWith(u8, get(late, "key").string, "/sync"));

    const first = try find(try revokeResponse(&f, request), "secure_store_delete");
    try expect(std.mem.endsWith(u8, get(first, "key").string, "/credential"));
    try no(try f.done(late), "secure_store_delete");
    // The phone locks before the credential is gone: the retry has to remove that one.
    _ = try f.event("secure_store_done", .{ .effect_id = get(first, "effect_id").string, .generation = get(first, "generation").string, .key = get(first, "key").string, .@"error" = .{ .code = "locked" } });
    try expect(h.eq(f.host.state.host_error.?.code, "sign_out_delete_failed"));
    const again = try find(try f.event("retry_connection", .{ .intent_id = "unlocked" }), "secure_store_delete");
    try expect(std.mem.endsWith(u8, get(again, "key").string, "/credential"));
    try finishRemoval(&f, again);
}

test "a paired host whose changed identity was not trusted stays off until the person retries" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.credential(try f.exchange(true));
    _ = try f.event("background", .{});
    const other = &@as([64]u8, @splat('9'));
    const identity = .{ .access_protocol_version = 1, .runtime_id = runtime_id, .instance_id = instance_id, .https_url = "https://host.example", .wss_url = "wss://host.example/ws", .capabilities = .{"access.pair.v1"} };
    var probe = try find(try f.event("foreground", .{}), "tls_probe");
    for (0..2) |round| {
        const discover = try find(try f.event("tls_peer", .{ .effect_id = get(probe, "effect_id").string, .generation = get(probe, "generation").string, .origin = "https://host.example", .spki_sha256 = other, .system_trusted = true }), "http_request");
        try no(try f.response(discover, 200, identity), "http_request");
        const id = try f.arena.allocator().dupe(u8, f.host.state.auth.proposal.?.id);
        const denied = try f.event("trust_decision", .{ .intent_id = if (round == 0) "deny" else "deny-again", .proposal_id = id, .accept = false });
        try no(denied, "tls_probe");
        try no(denied, "http_request");
        try expect(h.eq(f.host.state.host_error.?.code, "trust_denied"));
        try expect(h.eq(f.host.state.auth.pin.?.spki_sha256, pin) and f.host.state.auth.token == null);
        // Coming back or changing networks is not a new decision.
        _ = try f.event("background", .{});
        try no(try f.event("foreground", .{}), "tls_probe");
        try no(try f.event("network_changed", .{ .available = true, .network_id = if (round == 0) "wifi" else "cell" }), "tls_probe");
        // The phones reconnect by themselves from "failed" or "reconnecting", not from here.
        try expect(h.eq(f.host.state.auth.phase, "disabled") and h.eq(f.host.state.host_error.?.code, "trust_denied"));
        probe = try find(try f.event("retry_connection", .{ .intent_id = if (round == 0) "retry" else "retry-again" }), "tls_probe");
        try expect(f.host.state.host_error == null);
    }
    // With the identity it was paired with, the host connects again without a question.
    const discover = try find(try f.event("tls_peer", .{ .effect_id = get(probe, "effect_id").string, .generation = get(probe, "generation").string, .origin = "https://host.example", .spki_sha256 = pin, .system_trusted = true }), "http_request");
    _ = try findUrl(try f.response(discover, 200, identity), "/auth/access-token");
    try expect(f.host.state.auth.proposal == null);
}
