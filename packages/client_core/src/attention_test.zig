//! K-17: push decrypt (A-12 vectors, tamper, wrong key, version, dedupe),
//! attention transitions, push registration and sign-out wipe coverage.
const std = @import("std");
const h = @import("host.zig");
const push = @import("push.zig");
const attention = @import("attention.zig");
const chat = @import("chat.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const seal = @import("headless").push_seal;
const root = @import("root.zig");
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const V = std.json.Value;
const b64url = std.base64.url_safe_no_pad;

// A-12 fixed vector (packages/headless/src/push_seal.zig): RFC 7748 keys.
const vector_secret = hex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb");
const vector_public = hex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f");
const vector_plaintext = "{\"kind\":\"approval\",\"title\":\"Verde\",\"snippet\":\"Run the test suite?\"}";
const vector_envelope = "AYUg8AmJMKdUdIt93LQ-91oNvzoNJjga9OukqY6qm05qd-M-eyZ6GWfMt9YSx4uHlwgMPXIeysAPOHi25l4kjlcz6tr1W6wqWvY-MQG_75AKRw5qYyaAZ3xpLtSB4pcNUOA4dcXSA_j7kF6nIah4BhB5MPk";
const runtime_id = "0123456789abcdef0123456789abcdef";

fn hex(comptime text: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

/// The secure-store value the core writes for `vc/1/<host>/push`.
fn record(a: std.mem.Allocator, pair: seal.KeyPair, runtime: []const u8) ![]const u8 {
    var public_text: [43]u8 = undefined;
    var secret_text: [43]u8 = undefined;
    const bytes = try h.encode(a, push.Record{ .runtime_id = runtime, .public_key = b64url.Encoder.encode(&public_text, &pair.public_key), .secret_key = b64url.Encoder.encode(&secret_text, &pair.secret_key) });
    return rpc.encodeBase64(a, bytes);
}
fn request(a: std.mem.Allocator, envelope: []const u8, keys: []const push.OpenKey, recent: []const []const u8) ![]const u8 {
    return h.encode(a, .{ .api_version = 1, .envelope = envelope, .keys = keys, .recent = recent });
}
fn daemonPayload(a: std.mem.Allocator, kind: []const u8, runtime: []const u8, snippet: []const u8) ![]const u8 {
    // Same field set and JSON encoding as A-14 `push.encodePayload`.
    return h.encode(a, .{ .runtime_id = runtime, .workspace_id = "ws 1", .thread_id = "thread/1", .turn_id = "turn-1", .kind = kind, .title = "Fix the build", .snippet = snippet });
}

test "push open agrees with the A-12 daemon vector through the stored record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pair = seal.KeyPair.generateDeterministic(vector_secret);
    try expect(std.mem.eql(u8, &pair.public_key, &vector_public));
    const stored = try record(a, pair, runtime_id);
    // Cross-implementation decrypt: the record's secret opens the daemon vector.
    const bytes = try @import("auth.zig").decode64(a, stored);
    const parsed = push.parseRecord(a, bytes).?;
    var secret: [32]u8 = undefined;
    try b64url.Decoder.decode(&secret, parsed.secret_key);
    try eql(vector_plaintext, try seal.open(a, secret, vector_envelope));
    // The vector's plaintext predates A-14 (no runtime_id): opened, then rejected.
    const model = try push.open(a, try request(a, vector_envelope, &.{.{ .host_id = "home", .record_base64 = stored }}, &.{}));
    try expect(!model.opened and !model.update_required);
    try eql("invalid_payload", model.@"error".?);
    try eql(push.GENERIC_BODY, model.body);
}

test "push open rejects tamper, wrong key, newer version and foreign runtime generically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const device = seal.KeyPair.generateDeterministic(hex("3333333333333333333333333333333333333333333333333333333333333333"));
    const wrong = seal.KeyPair.generateDeterministic(hex("4444444444444444444444444444444444444444444444444444444444444444"));
    const keys = [_]push.OpenKey{.{ .host_id = "home", .record_base64 = try record(a, device, runtime_id) }};
    const envelope = try seal.seal(a, std.testing.io, device.public_key, try daemonPayload(a, "failed", runtime_id, "boom"));

    const tampered = try a.dupe(u8, envelope);
    tampered[60] = if (tampered[60] == 'A') 'B' else 'A';
    const cases = [_]struct { envelope: []const u8, keys: []const push.OpenKey, code: []const u8 }{
        .{ .envelope = tampered, .keys = &keys, .code = "authentication_failed" },
        .{ .envelope = envelope, .keys = &.{.{ .host_id = "home", .record_base64 = try record(a, wrong, runtime_id) }}, .code = "authentication_failed" },
        .{ .envelope = envelope, .keys = &.{}, .code = "no_key" },
        .{ .envelope = envelope, .keys = &.{.{ .host_id = "home", .record_base64 = "bm90IGEgcmVjb3Jk" }}, .code = "no_key" },
        .{ .envelope = "not base64!", .keys = &keys, .code = "invalid_envelope" },
        .{ .envelope = &@as([seal.MAX_ENVELOPE_LEN + 1]u8, @splat('A')), .keys = &keys, .code = "envelope_too_large" },
    };
    for (cases) |case| {
        const model = try push.open(a, try request(a, case.envelope, case.keys, &.{}));
        try expect(!model.opened and !model.update_required and model.host_id == null and model.dedupe_key == null);
        try eql(case.code, model.@"error".?);
        try eql(push.GENERIC_TITLE, model.title);
        try eql(push.GENERIC_BODY, model.body);
        try eql("verde://open", model.deep_link);
    }

    // A future envelope version asks for an app update.
    var raw: [512]u8 = undefined;
    const raw_len = try b64url.Decoder.calcSizeForSlice(envelope);
    try b64url.Decoder.decode(raw[0..raw_len], envelope);
    raw[0] = 2;
    var future: [700]u8 = undefined;
    const newer = try push.open(a, try request(a, b64url.Encoder.encode(&future, raw[0..raw_len]), &keys, &.{}));
    try expect(!newer.opened and newer.update_required);
    try eql("unsupported_version", newer.@"error".?);
    try eql(push.GENERIC_BODY, newer.body);

    // A payload for another runtime is not trusted even though it decrypts.
    const foreign = try push.open(a, try request(a, try seal.seal(a, std.testing.io, device.public_key, try daemonPayload(a, "completed", "ffffffffffffffffffffffffffffffff", "")), &keys, &.{}));
    try eql("invalid_payload", foreign.@"error".?);
    const garbage = try push.open(a, try request(a, try seal.seal(a, std.testing.io, device.public_key, "[1,2]"), &keys, &.{}));
    try eql("invalid_payload", garbage.@"error".?);

    // Request-shape errors are statuses, not models.
    try std.testing.expectError(error.UnsupportedVersion, push.open(a, "{\"api_version\":2,\"envelope\":\"\",\"keys\":[]}"));
    try std.testing.expectError(error.InvalidArgument, push.open(a, "{\"api_version\":1,\"envelope\":7,\"keys\":[]}"));
    try std.testing.expectError(error.InvalidArgument, push.open(a, "nope"));
}

test "push open dedupes against recently shown keys and exports through the C ABI" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const device = seal.KeyPair.generateDeterministic(hex("5555555555555555555555555555555555555555555555555555555555555555"));
    const keys = [_]push.OpenKey{.{ .host_id = "home", .record_base64 = try record(a, device, runtime_id) }};
    const envelope = try seal.seal(a, std.testing.io, device.public_key, try daemonPayload(a, "completed", runtime_id, "Ready"));
    const first = try push.open(a, try request(a, envelope, &keys, &.{"home:turn-0:completed"}));
    try expect(!first.duplicate);
    try eql("unread", first.attention.?);
    try eql("Ready", first.body);
    const again = try request(a, envelope, &keys, &.{ "x", first.dedupe_key.? });
    try expect((try push.open(a, again)).duplicate);

    var out: root.Buf = .{};
    try expect(root.vcPushOpen(again.ptr, again.len, &out) == 0);
    defer root.vcBufFree(out);
    const decoded = try std.json.parseFromSlice(push.Notification, std.testing.allocator, out.ptr.?[0..out.len], .{});
    defer decoded.deinit();
    try expect(decoded.value.duplicate and decoded.value.opened);
    try eql("home:turn-1:completed", decoded.value.dedupe_key.?);
    var bad: root.Buf = .{};
    try expect(root.vcPushOpen(null, 1, &bad) == 1 and bad.ptr == null);
}

fn entry(turn: []const u8, status: attention.Status, kind: ?attention.Kind) attention.Entry {
    return .{ .workspace_id = "ws", .thread_id = "t", .turn_id = turn, .status = status, .attention = kind, .since_ms = 5 };
}
test "attention transitions follow notify.ts advanceAttention" {
    try expect(attention.notificationStatus("waiting_approval", false) == .waiting);
    try expect(attention.notificationStatus("running", true) == .waiting);
    try expect(attention.notificationStatus("failed", false) == .@"error");
    try expect(attention.notificationStatus("blocked", false) == .working);
    try expect(attention.notificationStatus("blocked", true) == .waiting);
    try expect(attention.notificationStatus("aborted", false) == .idle);
    try expect(attention.notificationStatus("accepted", false) == .working);
    try expect(attention.notificationStatus("completed", false) == .done);
    try expect(attention.notificationStatus("", false) == .done);

    // Seeding is silent.
    try expect(!attention.advance(null, entry("a", .done, null), false).raised);
    // working → done/waiting/error raises; focused suppresses and clears.
    var r = attention.advance(entry("a", .working, null), entry("a", .done, null), false);
    try expect(r.raised and r.entry.attention == .unread);
    r = attention.advance(entry("a", .working, null), entry("a", .waiting, null), false);
    try expect(r.raised and r.entry.attention == .needs_approval);
    r = attention.advance(entry("a", .waiting, .needs_approval), entry("a", .@"error", null), false);
    try expect(r.raised and r.entry.attention == .failed);
    r = attention.advance(entry("a", .waiting, .needs_approval), entry("a", .done, null), false);
    try expect(r.raised and r.entry.attention == .unread);
    r = attention.advance(entry("a", .working, null), entry("a", .done, null), true);
    try expect(!r.raised and r.entry.attention == null);
    r = attention.advance(entry("a", .done, .unread), entry("a", .done, null), true);
    try expect(r.entry.attention == null);
    // Unchanged status keeps attention; working/idle clears it.
    r = attention.advance(entry("a", .done, .unread), entry("a", .done, null), false);
    try expect(!r.raised and r.entry.attention == .unread and r.entry.since_ms == 5);
    try expect(attention.advance(entry("a", .done, .unread), entry("b", .working, null), false).entry.attention == null);
    try expect(attention.advance(entry("a", .done, .unread), entry("a", .idle, null), false).entry.attention == null);
    // Legacy blocked flags expire even during the same turn.
    try expect(attention.advance(entry("a", .working, .blocked), entry("a", .working, null), false).entry.attention == null);
    try expect(attention.advance(entry("a", .working, .blocked), entry("b", .working, null), false).entry.attention == null);
    // A new turn already settled between polls still counts as observed work.
    r = attention.advance(entry("a", .done, null), entry("b", .done, null), false);
    try expect(r.raised and r.entry.attention == .unread);
    try expect(!attention.advance(entry("a", .done, null), entry("a", .done, null), false).raised);
    // An exchange with another chat neither raises attention nor clears an earlier unread mark.
    var crew = entry("b", .working, null);
    crew.crew = true;
    try expect(attention.advance(entry("a", .done, .unread), crew, false).entry.attention == .unread);
    crew.status = .done;
    r = attention.advance(entry("b", .working, null), crew, false);
    try expect(!r.raised and r.entry.attention == null);
    r = attention.advance(entry("b", .waiting, .needs_approval), crew, false);
    try expect(!r.raised and r.entry.attention == null);
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    host: h.Host,
    now: i64 = 1,
    serial: u64 = 1,
    fn init(scopes: []const []const u8) !Fixture {
        var host = try h.Host.init(std.testing.allocator,
            \\{"api_version":1,"host_id":"home","label":"Home","https_url":"https://host.example","wss_url":"wss://host.example/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":7}
        );
        errdefer host.deinit();
        var tx = try h.Transaction.init(&host);
        defer tx.deinit();
        tx.state.lifecycle = .foreground;
        tx.state.network_available = true;
        tx.state.auth.credential = .{ .runtime_id = runtime_id, .device_id = "device", .device_credential = "credential", .scopes = scopes };
        try rpc.attachBearer(&tx, "fixture-token", runtime_id, "fixture-pin");
        tx.state.rpc.instance_id = "00112233445566778899aabbccddeeff";
        tx.state.rpc.phase = .ready;
        std.testing.allocator.free(try tx.commit(&host, std.testing.allocator));
        return .{ .arena = .init(std.testing.allocator), .host = host };
    }
    fn deinit(f: *Fixture) void {
        f.host.deinit();
        f.arena.deinit();
    }
    fn a(f: *Fixture) std.mem.Allocator {
        return f.arena.allocator();
    }
    fn event(f: *Fixture, tag: []const u8, payload: anytype) anyerror!V {
        var v = try h.parse(f.a(), try h.encode(f.a(), payload));
        if (v != .object) v = .{ .object = .empty };
        try v.object.put(f.a(), "type", .{ .string = tag });
        try v.object.put(f.a(), "api_version", .{ .integer = 1 });
        f.now += 1;
        try v.object.put(f.a(), "now_ms", .{ .integer = f.now });
        try v.object.put(f.a(), "wall_time_ms", .{ .integer = 1790000000000 + f.now });
        return h.parseLimit(f.a(), try f.host.handle(try h.encode(f.a(), v), f.a()), h.MAX_HTTP_INPUT);
    }
    fn intent(f: *Fixture, tag: []const u8, payload: anytype) !V {
        var v = try h.parse(f.a(), try h.encode(f.a(), payload));
        if (v != .object) v = .{ .object = .empty };
        try v.object.put(f.a(), "intent_id", .{ .string = try std.fmt.allocPrint(f.a(), "intent-{d}", .{f.serial}) });
        f.serial += 1;
        return f.event(tag, v);
    }
    fn tick(f: *Fixture) !V {
        return f.event("foreground", .{});
    }
    fn answer(f: *Fixture, effect: V, value: ?[]const u8) anyerror!V {
        if (h.eq(p.s(effect, "type"), "secure_store_get")) {
            return f.event("secure_store_value", .{ .effect_id = p.s(effect, "effect_id"), .generation = p.s(effect, "generation"), .key = p.s(effect, "key"), .value_base64 = if (value) |bytes| try rpc.encodeBase64(f.a(), bytes) else null, .@"error" = @as(?u8, null) });
        }
        return f.event("secure_store_done", .{ .effect_id = p.s(effect, "effect_id"), .generation = p.s(effect, "generation"), .key = p.s(effect, "key"), .@"error" = @as(?u8, null) });
    }
};
fn find(batch: V, tag: []const u8, key_suffix: []const u8) ?V {
    for (p.rows(p.get(batch, "effects"))) |effect| {
        if (h.eq(p.s(effect, "type"), tag) and std.mem.endsWith(u8, p.s(effect, "key"), key_suffix)) return effect;
    }
    return null;
}
fn count(batch: V, tag: []const u8) usize {
    var n: usize = 0;
    for (p.rows(p.get(batch, "effects"))) |effect| {
        if (h.eq(p.s(effect, "type"), tag)) n += 1;
    }
    return n;
}

test "push_register stores one key per host and registers the public key" {
    var f = try Fixture.init(&.{ "chat:read", "device:write" });
    defer f.deinit();
    const seed = @as([32]u8, @splat(9));
    const seed64 = try @import("auth.zig").encode64(f.a(), &seed);
    var batch = try f.intent("push_register", .{ .platform = "android", .send_token = "relay-send-token", .key_seed_base64 = seed64 });
    const get = find(batch, "secure_store_get", "/home/push").?;
    batch = try f.answer(get, null);
    const put = find(batch, "secure_store_put", "/home/push").?;
    const stored = try @import("auth.zig").decode64(f.a(), p.s(put, "value_base64"));
    try expect(std.mem.indexOf(u8, stored, "relay-send-token") == null);
    const parsed = push.parseRecord(f.a(), stored).?;
    const expected = seal.KeyPair.generateDeterministic(seed);
    var public_text: [43]u8 = undefined;
    try eql(b64url.Encoder.encode(&public_text, &expected.public_key), parsed.public_key);
    try eql(runtime_id, parsed.runtime_id);
    try expect(count(batch, "http_request") == 0);
    batch = try f.answer(put, null);
    const call = f.host.state.rpc.calls[f.host.state.rpc.calls.len - 1];
    try eql("device.push.register", call.method);
    const body = try h.parse(f.a(), try @import("auth.zig").decode64(f.a(), call.body_base64));
    try eql("android", p.s(p.get(body, "params"), "platform"));
    try eql("relay-send-token", p.s(p.get(body, "params"), "send_token"));
    try eql(parsed.public_key, p.s(p.get(body, "params"), "public_key"));
    try expect(f.host.state.push.send_token.len == 0 and f.host.state.push.seed_base64.len == 0);
    const reply = try h.encode(f.a(), .{ .jsonrpc = "2.0", .id = call.id, .result = .{ .accepted = true } });
    _ = try f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = 200, .headers = .{}, .body_base64 = try rpc.encodeBase64(f.a(), reply), .@"error" = @as(?u8, null) });
    try expect(operation(&f, "intent-1", "succeeded"));

    // The stored record opens what the daemon seals to the registered key.
    const envelope = try seal.seal(f.a(), std.testing.io, expected.public_key, try daemonPayload(f.a(), "completed", runtime_id, "All green"));
    const model = try push.open(f.a(), try request(f.a(), envelope, &.{.{ .host_id = "home", .record_base64 = p.s(put, "value_base64") }}, &.{}));
    try expect(model.opened);
    try eql("All green", model.body);

    // A token refresh reuses the stored key without rewriting it.
    batch = try f.intent("push_register", .{ .platform = "android", .send_token = "rotated", .key_seed_base64 = try @import("auth.zig").encode64(f.a(), &(@as([32]u8, @splat(7)))) });
    batch = try f.answer(find(batch, "secure_store_get", "/home/push").?, try @import("auth.zig").decode64(f.a(), p.s(put, "value_base64")));
    try expect(find(batch, "secure_store_put", "/push") == null);
    const again = try h.parse(f.a(), try @import("auth.zig").decode64(f.a(), f.host.state.rpc.calls[f.host.state.rpc.calls.len - 1].body_base64));
    try eql(parsed.public_key, p.s(p.get(again, "params"), "public_key"));

    // Invalid shapes never reach a receipt; missing scope fails the operation.
    try std.testing.expectError(error.InvalidArgument, f.intent("push_register", .{ .platform = "web", .send_token = "t", .key_seed_base64 = seed64 }));
    try std.testing.expectError(error.InvalidArgument, f.intent("push_register", .{ .platform = "ios", .send_token = "has space", .key_seed_base64 = seed64 }));
    try std.testing.expectError(error.InvalidArgument, f.intent("push_register", .{ .platform = "ios", .send_token = "t", .key_seed_base64 = "AAAA" }));
    var g = try Fixture.init(&.{"chat:read"});
    defer g.deinit();
    _ = try g.intent("push_register", .{ .platform = "ios", .send_token = "t", .key_seed_base64 = seed64 });
    try expect(operation(&g, "intent-1", "failed"));
}
fn operation(f: *Fixture, id: []const u8, state: []const u8) bool {
    for (f.host.state.receipts) |r| if (h.eq(r.operation.intent_id, id)) return h.eq(r.operation.state, state);
    return false;
}

fn storeEffect(batch: V) ?V {
    for (p.rows(p.get(batch, "effects"))) |effect| {
        if (std.mem.startsWith(u8, p.s(effect, "type"), "secure_store_")) return effect;
    }
    return null;
}

test "sign out wipes chat drafts, push key, attention and the chat index" {
    var f = try Fixture.init(&.{"chat:read"});
    defer f.deinit();
    // One chat record indexed in a previous process, one live loaded thread.
    const indexed = repeatString("ab", 32);
    var tx = try h.Transaction.init(&f.host);
    var threads = try tx.allocator().alloc(chat.Thread, 1);
    threads[0] = .{ .workspace_id = "ws", .id = "t1", .metadata = .{ .local_thread_id = "t1", .title = "Fix build" }, .cwd = "/repo", .loaded = true };
    tx.state.chat.threads = threads;
    const live_key = try f.a().dupe(u8, try chat.recordKey(&tx, &threads[0]));
    f.a().free(try tx.commit(&f.host, f.a()));
    tx.deinit();
    // The index loads lazily and learns the live thread.
    var batch = try f.tick();
    const index_get = find(batch, "secure_store_get", "/home/chat_index").?;
    batch = try f.answer(index_get, try h.encode(f.a(), .{ .version = 1, .digests = &[_][]const u8{indexed} }));
    const index_put = find(batch, "secure_store_put", "/home/chat_index").?;
    const index_bytes = try @import("auth.zig").decode64(f.a(), p.s(index_put, "value_base64"));
    try expect(std.mem.indexOf(u8, index_bytes, indexed) != null and std.mem.indexOf(u8, index_bytes, live_key[live_key.len - 64 ..]) != null);
    _ = try f.answer(index_put, null);

    batch = try f.intent("forget_host", .{ .host_id = "home" });
    var deleted: std.ArrayList([]const u8) = .empty;
    var effect = storeEffect(batch).?;
    while (true) {
        try expect(h.eq(p.s(effect, "type"), "secure_store_delete"));
        try deleted.append(f.a(), p.s(effect, "key"));
        batch = try f.answer(effect, null);
        effect = storeEffect(batch) orelse break;
    }
    try eql("signed_out", f.host.state.auth_state);
    const want = [_][]const u8{ "vc/1/home/credential", "vc/1/home/profile", "vc/1/home/sync", "vc/1/home/attention", "vc/1/home/push", live_key, "vc/1/home/chat/" ++ indexed, "vc/1/home/chat_index" };
    try expect(deleted.items.len == want.len);
    for (want, deleted.items) |w, d| try eql(w, d);
    try expect(f.host.state.chat.threads.len == 0 and f.host.state.attention.entries.len == 0 and f.host.state.chat_index.digests.len == 0);
}

/// Sets the sync snapshot's turn for `ws`/`t` and the engine's loaded thread, then reads `selector`.
fn listed(f: *Fixture, selector: []const u8, sync_status: []const u8, live_status: []const u8, approval: bool, focused: bool) !V {
    var tx = try h.Transaction.init(&f.host);
    defer tx.deinit();
    tx.state.sync.snapshot = try h.parse(tx.allocator(), try h.encode(f.a(), .{
        .snapshot = .{ .workspaces = .{.{ .workspace_id = "ws", .label = "Repo", .path = "/repo", .threads = .{.{ .local_thread_id = "t", .title = "Rotate keys" }} }} },
        .turns = .{.{ .workspace_id = "ws", .local_thread_id = "t", .turn_id = "turn-1", .status = sync_status, .started_at_ms = 10 }},
    }));
    var threads = try tx.allocator().alloc(chat.Thread, 1);
    threads[0] = .{ .workspace_id = "ws", .id = "t", .metadata = .{ .local_thread_id = "t", .title = "Rotate keys" }, .cwd = "/repo", .loaded = true, .focused = focused, .turn = .{ .turn_id = "turn-1", .status = live_status, .started_at_ms = 10 }, .approval = if (approval) .{ .turn_id = "turn-1", .call_id = "call-1", .title = "Approve?", .body = "Run it" } else null };
    tx.state.chat.threads = threads;
    f.a().free(try tx.commit(&f.host, f.a()));
    const out = try h.parse(f.a(), try f.host.query(selector, f.a()));
    return p.get(out, "data");
}
/// Home's "needs you" panes, counted the way the apps badge them.
fn needsYou(home: V) usize {
    var n: usize = 0;
    for (p.rows(p.get(home, "items"))) |pane| {
        if (p.yes(p.get(pane, "attention")) or h.eq(p.s(pane, "status"), "waiting_approval")) n += 1;
    }
    return n;
}

test "needs-you clears as soon as an open chat's approval resolves or its turn completes" {
    var f = try Fixture.init(&.{"chat:read"});
    defer f.deinit();
    // Pending approval: sync and the open chat agree.
    var home = try listed(&f, "home", "waiting_approval", "waiting_approval", true, true);
    try expect(needsYou(home) == 1);
    // Approved in the open chat; sync still reports the approval wait.
    home = try listed(&f, "home", "waiting_approval", "running", false, true);
    try expect(needsYou(home) == 0);
    const pane = p.rows(p.get(home, "items"))[0];
    try eql("running", p.s(pane, "status"));
    try expect(p.yes(p.get(pane, "can_stop")));
    var workspaces = try listed(&f, "workspaces", "waiting_approval", "running", false, true);
    const ws = p.rows(p.get(workspaces, "items"))[0];
    try eql("running", p.s(p.rows(p.get(ws, "threads"))[0], "status"));
    try expect(!p.yes(p.get(p.rows(p.get(ws, "panes"))[0], "attention")));
    // The turn completed: the chat leaves Home and nothing needs the user.
    home = try listed(&f, "home", "waiting_approval", "completed", false, true);
    try expect(needsYou(home) == 0 and p.rows(p.get(home, "items")).len == 0);
    workspaces = try listed(&f, "workspaces", "running", "completed", false, false);
    try eql("completed", p.s(p.rows(p.get(p.rows(p.get(workspaces, "items"))[0], "threads"))[0], "status"));
    // An unfocused chat is not tailed: sync's newer approval wait still counts.
    home = try listed(&f, "home", "waiting_approval", "running", false, false);
    try expect(needsYou(home) == 1);
}

const Scene = struct { sync_status: []const u8 = "completed", live_status: []const u8 = "completed", approval: bool = false, kind: ?attention.Kind = null, links: []const @import("companion.zig").Link = &.{} };
/// One open chat "t" in workspace "ws" (plus "t2"), its attention entry and the companion crew.
fn scene(f: *Fixture, s: Scene) !void {
    var tx = try h.Transaction.init(&f.host);
    defer tx.deinit();
    tx.state.sync.snapshot = try h.parse(tx.allocator(), try h.encode(f.a(), .{
        .snapshot = .{ .workspaces = .{.{ .workspace_id = "ws", .label = "Repo", .path = "/repo", .threads = .{ .{ .local_thread_id = "t", .title = "Rotate keys" }, .{ .local_thread_id = "t2", .title = "Child" } } }} },
        .turns = .{.{ .workspace_id = "ws", .local_thread_id = "t", .turn_id = "turn-1", .status = s.sync_status, .started_at_ms = 10 }},
    }));
    var threads = try tx.allocator().alloc(chat.Thread, 1);
    threads[0] = .{ .workspace_id = "ws", .id = "t", .metadata = .{ .local_thread_id = "t", .title = "Rotate keys" }, .cwd = "/repo", .loaded = true, .focused = true, .turn = .{ .turn_id = "turn-1", .status = s.live_status, .started_at_ms = 10 }, .approval = if (s.approval) .{ .turn_id = "turn-1", .call_id = "call-1", .title = "Approve?", .body = "Run it" } else null };
    tx.state.chat.threads = threads;
    tx.state.attention.entries = if (s.kind) |kind| try tx.allocator().dupe(attention.Entry, &.{.{ .workspace_id = "ws", .thread_id = "t", .turn_id = "turn-1", .status = .done, .attention = kind, .since_ms = 5 }}) else &.{};
    tx.state.companion.view.crew.links = s.links;
    f.a().free(try tx.commit(&f.host, f.a()));
}
fn attentionView(f: *Fixture) !V {
    return p.get(try h.parse(f.a(), try f.host.query("attention", f.a())), "data");
}
fn homeNeeds(f: *Fixture) !usize {
    const home = p.get(try h.parse(f.a(), try f.host.query("home", f.a())), "data");
    var n: usize = 0;
    for (p.rows(p.get(home, "items"))) |pane| if (p.yes(p.get(pane, "needs_you"))) {
        n += 1;
    };
    return n;
}

fn chatState(f: *Fixture, selector: []const u8, thread_id: []const u8) ![]const u8 {
    const data = p.get(try h.parse(f.a(), try f.host.query(selector, f.a())), "data");
    if (h.eq(selector, "home")) {
        for (p.rows(p.get(data, "items"))) |pane| if (h.eq(p.s(pane, "thread_id"), thread_id)) return p.s(pane, "state");
        return "absent";
    }
    for (p.rows(p.get(data, "items"))) |w| for (p.rows(p.get(w, "threads"))) |t| if (h.eq(p.s(t, "thread_id"), thread_id)) return p.s(t, "state");
    return "absent";
}
fn listLen(v: V, key: []const u8) usize {
    return p.rows(p.get(v, key)).len;
}

test "one chat classifier: needs you > running > failed > unread > idle, each chat in one list" {
    var f = try Fixture.init(&.{"chat:read"});
    defer f.deinit();
    // A finished chat not opened yet is unread: never "needs you", listed in Recent.
    try scene(&f, .{ .kind = .unread });
    var v = try attentionView(&f);
    try expect(p.uint(p.get(v, "needs_you")).? == 0 and p.uint(p.get(v, "unread")).? == 1 and p.uint(p.get(v, "count")).? == 1);
    try eql("unread", try chatState(&f, "workspaces", "t"));
    try eql("t", p.s(p.rows(p.get(v, "unread_chats"))[0], "thread_id"));
    try expect(listLen(v, "recent") == 2 and try homeNeeds(&f) == 0);
    // An unacknowledged failure is listed under `failed`, not counted in the badge (desktop rule).
    try scene(&f, .{ .kind = .failed });
    v = try attentionView(&f);
    try expect(p.uint(p.get(v, "needs_you")).? == 0 and p.uint(p.get(v, "failed_count")).? == 1 and p.uint(p.get(v, "unread")).? == 0);
    try eql("t", p.s(p.rows(p.get(v, "failed"))[0], "thread_id"));
    try eql("failed", try chatState(&f, "workspaces", "t"));
    try eql("failed", try chatState(&f, "home", "t"));
    // Recent never repeats a chat shown under Failed: only "t2" is left.
    try expect(listLen(v, "recent") == 1);
    try eql("t2", p.s(p.rows(p.get(v, "recent"))[0], "thread_id"));
    // A pending approval needs the user even in the chat being viewed.
    try scene(&f, .{ .sync_status = "waiting_approval", .live_status = "waiting_approval", .approval = true });
    v = try attentionView(&f);
    try expect(p.uint(p.get(v, "needs_you")).? == 1 and p.uint(p.get(v, "running_count")).? == 0);
    try eql("needs_approval", p.s(p.rows(p.get(v, "needs"))[0], "kind"));
    try eql("needs_you", try chatState(&f, "home", "t"));
    try expect(try homeNeeds(&f) == 1);
    // Resolved in the open chat and still working: running, in Running only, not Recent.
    try scene(&f, .{ .sync_status = "waiting_approval", .live_status = "running", .kind = .failed });
    v = try attentionView(&f);
    try expect(p.uint(p.get(v, "needs_you")).? == 0 and p.uint(p.get(v, "running_count")).? == 1 and p.uint(p.get(v, "failed_count")).? == 0);
    try eql("running", p.s(p.rows(p.get(v, "running"))[0], "status"));
    try eql("running", try chatState(&f, "workspaces", "t"));
    try eql("running", try chatState(&f, "home", "t"));
    try expect(listLen(v, "recent") == 1);
    // Only a protected crew approval belongs in Needs you.
    try scene(&f, .{ .kind = .failed, .links = &.{
        .{ .link_id = "l1", .workspace_id = "ws", .local_thread_id = "t2", .status = "blocked" },
        .{ .link_id = "l2", .workspace_id = "ws", .local_thread_id = "t", .status = "waiting_approval" },
        .{ .link_id = "l3", .workspace_id = "ws", .local_thread_id = "t3", .status = "waiting_approval", .hidden = true },
        .{ .link_id = "l4", .workspace_id = "ws", .local_thread_id = "t4", .status = "failed" },
    } });
    v = try attentionView(&f);
    try expect(p.uint(p.get(v, "needs_you")).? == 1 and p.uint(p.get(v, "failed_count")).? == 0 and listLen(v, "recent") == 1);
    const needs = p.rows(p.get(v, "needs"));
    try eql("t", p.s(needs[0], "thread_id"));
    try eql("needs_approval", p.s(needs[0], "kind"));
    try eql("idle", try chatState(&f, "workspaces", "t2"));
    try scene(&f, .{ .kind = .failed, .links = &.{
        .{ .link_id = "l1", .workspace_id = "ws", .local_thread_id = "t", .status = "failed" },
    } });
    v = try attentionView(&f);
    try expect(listLen(v, "items") == 0 and listLen(v, "failed") == 0);
}

test "push open passes the companion avatar through and degrades unknown values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const device = seal.KeyPair.generateDeterministic(hex("5555555555555555555555555555555555555555555555555555555555555555"));
    const keys = [_]push.OpenKey{.{ .host_id = "home", .record_base64 = try record(a, device, runtime_id) }};
    const Case = struct { companion: ?[]const u8, expect_id: ?[]const u8 = null, look: []const u8 = "cubby", shape: []const u8 = "cube", color: []const u8 = "auto", crew: bool = false };
    const cases = [_]Case{
        .{ .companion = "{\"id\":\"cmp_a\",\"name\":\"Juniper\",\"look\":\"wren\",\"shape\":\"heart\",\"color\":\"#AABBCC\",\"crew\":true}", .expect_id = "cmp_a", .look = "wren", .shape = "heart", .color = "#aabbcc", .crew = true },
        .{ .companion = "{\"id\":\"cmp_b\",\"name\":\"Moss\",\"look\":\"dragon\",\"shape\":7,\"color\":\"purple\",\"crew\":\"yes\"}", .expect_id = "cmp_b" },
        .{ .companion = "{\"name\":\"No id\"}" },
        .{ .companion = "\"cmp_c\"" },
        .{ .companion = null },
    };
    for (cases) |case| {
        const payload = if (case.companion) |c|
            try std.fmt.allocPrint(a, "{{\"runtime_id\":\"{s}\",\"workspace_id\":\"verde-companions\",\"thread_id\":\"t1\",\"turn_id\":\"turn-9\",\"kind\":\"completed\",\"title\":\"Juniper · Fix CI\",\"snippet\":\"Juniper reacted 👍\",\"companion\":{s}}}", .{ runtime_id, c })
        else
            try daemonPayload(a, "completed", runtime_id, "done");
        const model = try push.open(a, try request(a, try seal.seal(a, std.testing.io, device.public_key, payload), &keys, &.{}));
        try expect(model.opened);
        if (case.expect_id) |id| {
            const c = model.companion.?;
            try eql(id, c.id);
            try eql(case.look, @tagName(c.look));
            try eql(case.shape, @tagName(c.shape));
            try eql(case.color, c.color);
            try expect(c.crew == case.crew);
            // The daemon's title is shown as is.
            try eql("Juniper · Fix CI", model.title);
            // So is a reaction: no "Finished" in front, the emoji whole.
            try eql("Juniper reacted 👍", model.body);
        } else try expect(model.companion == null);
    }
    // The generic (unopened) model never carries one.
    try expect(push.generic("no_key").companion == null);
}

/// Comptime replacement for the `**` string repetition removed in Zig 0.17.
fn repeatString(comptime s: []const u8, comptime n: usize) *const [s.len * n:0]u8 {
    const repeated = comptime blk: {
        @setEvalBranchQuota(1000 + 2 * n);
        var buf: [s.len * n:0]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        break :blk buf;
    };
    return &repeated;
}

test "structured question push opens its form without offering an unstructured reply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const device = seal.KeyPair.generateDeterministic(hex("5555555555555555555555555555555555555555555555555555555555555555"));
    const keys = [_]push.OpenKey{.{ .host_id = "home", .record_base64 = try record(a, device, runtime_id) }};
    const payload = try h.encode(a, .{ .runtime_id = runtime_id, .kind = "input_needed", .workspace_id = "ws", .thread_id = "chat", .turn_id = "turn", .question_id = "second", .quick_answers = .{.{ .id = "inner", .option_id = "yes", .label = "Yes" }} });
    const envelope = try seal.seal(a, std.testing.io, device.public_key, payload);
    const model = try push.open(a, try request(a, envelope, &keys, &.{"home:first:question"}));
    try expect(!model.duplicate and model.actions.len == 1);
    try eql("open", model.actions[0]);
    try eql("second", model.question_id.?);
    try eql("yes", model.quick_answers.?[0].option_id);
    try eql("home:second:question", model.dedupe_key.?);
    try eql("blocked", model.attention.?);
}

test "each request of a turn is a notification of its own, and names what its buttons answer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const device = seal.KeyPair.generateDeterministic(hex("5555555555555555555555555555555555555555555555555555555555555555"));
    const keys = [_]push.OpenKey{.{ .host_id = "home", .record_base64 = try record(a, device, runtime_id) }};
    const Case = struct { payload: struct { kind: []const u8, turn_id: []const u8 = "", approval: ?seal.Approval = null }, call: ?[]const u8 = null, key: []const u8, actions: []const []const u8 };
    for ([_]Case{
        .{ .payload = .{ .kind = "approval_pending", .approval = .{ .turn_id = "turn", .call_id = "2", .whole = true } }, .call = "2", .key = "home:turn:approval_pending:2", .actions = &.{ "open", "approve", "deny" } },
        // Something is missing in the text.
        .{ .payload = .{ .kind = "approval_pending", .approval = .{ .turn_id = "turn", .call_id = "2" } }, .call = "2", .key = "home:turn:approval_pending:2", .actions = &.{ "open", "deny" } },
        // An older host names no request.
        .{ .payload = .{ .kind = "approval_pending", .turn_id = "turn" }, .key = "home:turn:approval_pending", .actions = &.{"open"} },
        .{ .payload = .{ .kind = "completed", .turn_id = "turn", .approval = .{ .turn_id = "other", .call_id = "2", .whole = true } }, .key = "home:turn:completed", .actions = &.{ "open", "reply" } },
    }) |case| {
        const payload = try h.encode(a, .{ .runtime_id = runtime_id, .kind = case.payload.kind, .workspace_id = "ws", .thread_id = "chat", .turn_id = case.payload.turn_id, .approval = case.payload.approval });
        const envelope = try seal.seal(a, std.testing.io, device.public_key, payload);
        const model = try push.open(a, try request(a, envelope, &keys, &.{"home:turn:approval_pending:1"}));
        try expect(!model.duplicate);
        try eql(case.key, model.dedupe_key.?);
        try eql("turn", model.turn_id.?);
        if (case.call) |id| try eql(id, model.call_id.?) else try expect(model.call_id == null);
        try expect(model.actions.len == case.actions.len);
        for (case.actions, model.actions) |wanted, action| try eql(wanted, action);
    }
}

test "private blocker and stale crew pushes never return text, navigation or quick responses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const device = seal.KeyPair.generateDeterministic(hex("5555555555555555555555555555555555555555555555555555555555555555"));
    const keys = [_]push.OpenKey{.{ .host_id = "home", .record_base64 = try record(a, device, runtime_id) }};
    for ([_][]const u8{
        try daemonPayload(a, "input_needed", runtime_id, "private reason"),
        try h.encode(a, .{ .runtime_id = runtime_id, .kind = "input_needed", .workspace_id = "ws", .thread_id = "child", .question_id = "old", .snippet = "private reason", .companion = .{ .id = "cmp", .crew = true } }),
        try h.encode(a, .{ .runtime_id = runtime_id, .kind = "failed", .snippet = "private reason", .companion = .{ .id = "cmp", .crew = true } }),
    }) |raw| {
        const envelope = try seal.seal(a, std.testing.io, device.public_key, raw);
        const model = try push.open(a, try request(a, envelope, &keys, &.{}));
        try expect(model.duplicate and !model.opened);
        try expect(model.question_id == null and model.quick_answers == null and model.thread_id == null);
        try eql(push.GENERIC_BODY, model.body);
    }
}

test "old blocked entries are discarded on load" {
    var f = try Fixture.init(&.{"chat:read"});
    defer f.deinit();
    try scene(&f, .{});
    const batch = try f.event("push_received", .{ .workspace_id = "ws", .thread_id = "other", .turn_id = "turn", .kind = "input_needed" });
    try expect(count(batch, "notify") == 0);
    const get = find(batch, "secure_store_get", "/home/attention").?;
    const loaded = try f.answer(get,
        \\{"version":1,"entries":[{"workspace_id":"ws","thread_id":"unlinked","turn_id":"stale","attention":"blocked","status":"working","since_ms":1}]}
    );
    try expect(find(loaded, "secure_store_put", "/home/attention") != null);
    const view = try attentionView(&f);
    try expect(listLen(view, "items") == 0 and listLen(view, "needs") == 0);
}

test "input pushes do not duplicate cards or overwrite approvals before sync" {
    var f = try Fixture.init(&.{"chat:read"});
    defer f.deinit();
    _ = try f.event("push_received", .{ .workspace_id = "ws", .thread_id = "t2", .turn_id = "turn", .kind = "approval_pending" });
    _ = try f.event("push_received", .{ .workspace_id = "ws", .thread_id = "t2", .turn_id = "turn", .kind = "input_needed" });
    _ = try f.event("push_received", .{ .workspace_id = "ws", .thread_id = "other", .turn_id = "", .kind = "input_needed" });
    const needs = p.rows(p.get(try attentionView(&f), "needs"));
    try expect(needs.len == 1);
    try eql("needs_approval", p.s(needs[0], "kind"));
}

test "only human-initiated chats raise unread badges and notifications while preserving active, recent, and approvals" {
    var f = try Fixture.init(&.{"chat:read"});
    defer f.deinit();
    const setSnap = struct {
        fn run(fx: *Fixture, raw: []const u8) !void {
            var tx = try h.Transaction.init(&fx.host);
            defer tx.deinit();
            tx.state.sync.snapshot = try h.parse(tx.allocator(), raw);
            fx.a().free(try tx.commit(&fx.host, fx.a()));
        }
    }.run;
    const snap1 =
        \\{"store_revision":1,"change_cursor":1,"envelope":{"instance_nonce":"n1","registry_revision":1},
        \\"snapshot":{"store_revision":1,"workspaces":[{"workspace_id":"ws","label":"Verde","path":"/repo","open":true,"threads":[
        \\{"local_thread_id":"web-thread-human","title":"Human chat","provider":"codex","harness":"local_cli","open":true,"archived":false,"committed":true,"last_activity_at":100,"human_initiated":true},
        \\{"local_thread_id":"t-agent-explicit","title":"Agent explicit","provider":"codex","harness":"local_cli","open":true,"archived":false,"committed":true,"last_activity_at":100,"human_initiated":false},
        \\{"local_thread_id":"cli-thread-legacy","title":"Legacy MCP","provider":"codex","harness":"local_cli","open":true,"archived":false,"committed":true,"last_activity_at":100},
        \\{"local_thread_id":"cli-thread-approval","title":"Legacy approval","provider":"codex","harness":"local_cli","open":true,"archived":false,"committed":true,"last_activity_at":100}
        \\]}]},
        \\"turns":[
        \\{"turn_id":"turn-h","workspace_id":"ws","local_thread_id":"web-thread-human","status":"running","started_at_ms":100000},
        \\{"turn_id":"turn-a","workspace_id":"ws","local_thread_id":"t-agent-explicit","status":"running","started_at_ms":100000},
        \\{"turn_id":"turn-l","workspace_id":"ws","local_thread_id":"cli-thread-legacy","status":"running","started_at_ms":100000},
        \\{"turn_id":"turn-p","workspace_id":"ws","local_thread_id":"cli-thread-approval","status":"waiting_approval","started_at_ms":100000}
        \\],"sessions":[],"processes":[],"leases":[]}
    ;
    try setSnap(&f, snap1);
    const get_batch = try f.tick();
    if (find(get_batch, "secure_store_get", "/home/attention")) |get| {
        // Seed a stale persisted unread entry for an automated chat to verify refresh cleans it.
        _ = try f.answer(get,
            \\{"version":1,"entries":[{"workspace_id":"ws","thread_id":"cli-thread-legacy","turn_id":"old-turn","attention":"unread","status":"done","since_ms":50}]}
        );
    }
    const mid = try attentionView(&f);
    // All 3 running chats stay Active; approval stays in Needs you.
    try expect(p.num(p.get(mid, "running_count")).? == 3);
    try expect(p.num(p.get(mid, "needs_you")).? == 1);
    try expect(p.num(p.get(mid, "unread")).? == 0);

    // Complete all three running turns; approval remains waiting_approval.
    const snap2 =
        \\{"store_revision":2,"change_cursor":2,"envelope":{"instance_nonce":"n1","registry_revision":1},
        \\"snapshot":{"store_revision":2,"workspaces":[{"workspace_id":"ws","label":"Verde","path":"/repo","open":true,"threads":[
        \\{"local_thread_id":"web-thread-human","title":"Human chat","provider":"codex","harness":"local_cli","open":true,"archived":false,"committed":true,"last_activity_at":200,"human_initiated":true},
        \\{"local_thread_id":"t-agent-explicit","title":"Agent explicit","provider":"codex","harness":"local_cli","open":true,"archived":false,"committed":true,"last_activity_at":200,"human_initiated":false},
        \\{"local_thread_id":"cli-thread-legacy","title":"Legacy MCP","provider":"codex","harness":"local_cli","open":true,"archived":false,"committed":true,"last_activity_at":200},
        \\{"local_thread_id":"cli-thread-approval","title":"Legacy approval","provider":"codex","harness":"local_cli","open":true,"archived":false,"committed":true,"last_activity_at":100}
        \\]}]},
        \\"turns":[
        \\{"turn_id":"turn-h","workspace_id":"ws","local_thread_id":"web-thread-human","status":"completed","started_at_ms":100000,"finished_at_ms":200000},
        \\{"turn_id":"turn-a","workspace_id":"ws","local_thread_id":"t-agent-explicit","status":"completed","started_at_ms":100000,"finished_at_ms":200000},
        \\{"turn_id":"turn-l","workspace_id":"ws","local_thread_id":"cli-thread-legacy","status":"completed","started_at_ms":100000,"finished_at_ms":200000},
        \\{"turn_id":"turn-p","workspace_id":"ws","local_thread_id":"cli-thread-approval","status":"waiting_approval","started_at_ms":100000}
        \\],"sessions":[],"processes":[],"leases":[]}
    ;
    try setSnap(&f, snap2);
    const done_batch = try f.tick();
    // Only the human-initiated chat triggers a completed notification.
    try expect(count(done_batch, "notify") == 1);
    const done_view = try attentionView(&f);
    try expect(p.num(p.get(done_view, "unread")).? == 1);
    try expect(listLen(done_view, "unread_chats") == 1);
    try eql("web-thread-human", p.s(p.rows(p.get(done_view, "unread_chats"))[0], "thread_id"));
    // All 3 settled chats remain in Done/recent history with accurate human_initiated flags.
    try expect(listLen(done_view, "recent") == 3);
    try expect(p.num(p.get(done_view, "needs_you")).? == 1);
    // Completed push for a legacy automated thread is ignored for unread.
    _ = try f.event("push_received", .{ .workspace_id = "ws", .thread_id = "cli-thread-legacy", .turn_id = "turn-l2", .kind = "completed" });
    _ = try f.event("push_received", .{ .workspace_id = "ws", .thread_id = "daemon-thread-1", .turn_id = "turn-d1", .kind = "completed" });
    try expect(p.num(p.get(try attentionView(&f), "unread")).? == 1);
}

test "push open suppresses legacy automated completed pushes while keeping human, companion, and approval pushes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const device = seal.KeyPair.generateDeterministic(hex("5555555555555555555555555555555555555555555555555555555555555555"));
    const keys = [_]push.OpenKey{.{ .host_id = "home", .record_base64 = try record(a, device, runtime_id) }};
    // Automated completed pushes from older hosts are suppressed (including crew children).
    for ([_][]const u8{ "cli-thread-1", "schedule-thread-1", "remote-thread-1", "daemon-thread-1", "subagent:1" }) |tid| {
        const raw = try h.encode(a, .{ .runtime_id = runtime_id, .workspace_id = "ws", .thread_id = tid, .turn_id = "t1", .kind = "completed", .title = "Auto", .snippet = "Done" });
        const env = try seal.seal(a, std.testing.io, device.public_key, raw);
        const model = try push.open(a, try request(a, env, &keys, &.{}));
        try expect(!model.opened and model.duplicate);
    }
    {
        const raw = try h.encode(a, .{ .runtime_id = runtime_id, .workspace_id = "ws", .thread_id = "cli-thread-crew", .turn_id = "t1c", .kind = "completed", .title = "Juniper", .snippet = "Crew done", .companion = .{ .id = "cmp", .name = "Juniper", .crew = true } });
        const env = try seal.seal(a, std.testing.io, device.public_key, raw);
        const model = try push.open(a, try request(a, env, &keys, &.{}));
        try expect(!model.opened and model.duplicate);
    }
    // Automated approval push is preserved.
    {
        const raw = try h.encode(a, .{ .runtime_id = runtime_id, .workspace_id = "ws", .thread_id = "cli-thread-1", .turn_id = "t2", .kind = "approval_pending", .title = "Auto", .snippet = "Approve?" });
        const env = try seal.seal(a, std.testing.io, device.public_key, raw);
        const model = try push.open(a, try request(a, env, &keys, &.{}));
        try expect(model.opened and !model.duplicate);
        try eql("approval_pending", model.kind);
    }
    // Direct companion completed push is preserved.
    {
        const raw = try h.encode(a, .{ .runtime_id = runtime_id, .workspace_id = "verde-companions", .thread_id = "companion-thread-1", .turn_id = "t3", .kind = "completed", .title = "Juniper", .snippet = "Hi", .companion = .{ .id = "cmp", .name = "Juniper", .crew = false } });
        const env = try seal.seal(a, std.testing.io, device.public_key, raw);
        const model = try push.open(a, try request(a, env, &keys, &.{}));
        try expect(model.opened and !model.duplicate);
        try eql("completed", model.kind);
    }
    // Human chat completed push is preserved.
    {
        const raw = try h.encode(a, .{ .runtime_id = runtime_id, .workspace_id = "ws", .thread_id = "web-thread-1", .turn_id = "t4", .kind = "completed", .title = "Human", .snippet = "Done" });
        const env = try seal.seal(a, std.testing.io, device.public_key, raw);
        const model = try push.open(a, try request(a, env, &keys, &.{}));
        try expect(model.opened and !model.duplicate);
        try eql("completed", model.kind);
    }
}

test "remote crew approvals stay off this host's needs and via_agent marks only parents with a listed waiting child" {
    var f = try Fixture.init(&.{"chat:read"});
    defer f.deinit();
    {
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        tx.state.sync.snapshot = try h.parse(tx.allocator(), try h.encode(f.a(), .{
            .snapshot = .{ .workspaces = .{.{ .workspace_id = "ws", .label = "Repo", .path = "/repo", .threads = .{
                .{ .local_thread_id = "parent_dedup", .title = "Parent dedup" },
                .{ .local_thread_id = "child_waiting", .title = "Child waiting" },
                .{ .local_thread_id = "parent_own", .title = "Parent own approval" },
                .{ .local_thread_id = "parent_unlisted_child", .title = "Parent unlisted child" },
            } }} },
            .turns = .{
                .{ .workspace_id = "ws", .local_thread_id = "parent_dedup", .turn_id = "u1", .status = "running", .started_at_ms = 10 },
                .{ .workspace_id = "ws", .local_thread_id = "child_waiting", .turn_id = "u2", .status = "waiting_approval", .started_at_ms = 10 },
                .{ .workspace_id = "ws", .local_thread_id = "parent_own", .turn_id = "u3", .status = "waiting_approval", .started_at_ms = 10 },
                .{ .workspace_id = "ws", .local_thread_id = "parent_unlisted_child", .turn_id = "u4", .status = "running", .started_at_ms = 10 },
            },
        }));
        tx.state.companion.view.crew.links = &.{
            // Crew approval running on another machine must never appear as a local need on this host.
            .{ .link_id = "remote-crew", .workspace_id = "ws", .local_thread_id = "crew_remote", .status = "waiting_approval", .host = .{ .runtime_id = "rt-other", .label = "Other" } },
            // Local crew approval still counts.
            .{ .link_id = "local-crew", .workspace_id = "ws", .local_thread_id = "crew_local", .status = "waiting_approval" },
        };
        tx.state.chat.orchestration = &.{
            .{ .workspace_id = "ws", .thread_id = "parent_dedup", .view = .{ .approval_count = 1, .links = &.{
                .{ .link_id = "a1", .workspace_id = "ws", .local_thread_id = "child_waiting", .status = "waiting_approval" },
            } } },
            .{ .workspace_id = "ws", .thread_id = "parent_own", .view = .{ .approval_count = 1, .links = &.{
                .{ .link_id = "a2", .workspace_id = "ws", .local_thread_id = "child_waiting", .status = "waiting_approval" },
            } } },
            .{ .workspace_id = "ws", .thread_id = "parent_unlisted_child", .view = .{ .approval_count = 1, .links = &.{
                .{ .link_id = "a3", .workspace_id = "ws", .local_thread_id = "child_missing", .status = "waiting_approval" },
            } } },
        };
        f.a().free(try tx.commit(&f.host, f.a()));
    }
    const v = try attentionView(&f);
    const needs = p.rows(p.get(v, "needs"));
    var seen_remote = false;
    var seen_local = false;
    var dedup_via: ?bool = null;
    var own_via: ?bool = null;
    var unlisted_via: ?bool = null;
    for (needs) |need| {
        const tid = p.s(need, "thread_id");
        if (h.eq(tid, "crew_remote")) seen_remote = true;
        if (h.eq(tid, "crew_local")) seen_local = true;
        if (h.eq(tid, "parent_dedup")) dedup_via = p.yes(p.get(need, "via_agent"));
        if (h.eq(tid, "parent_own")) own_via = p.yes(p.get(need, "via_agent"));
        if (h.eq(tid, "parent_unlisted_child")) unlisted_via = p.yes(p.get(need, "via_agent"));
    }
    try expect(!seen_remote and seen_local);
    try expect(dedup_via == true);
    try expect(own_via == false);
    try expect(unlisted_via == false);
}
