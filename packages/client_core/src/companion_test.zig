//! Companions v2 fixture harness (list/create/update/delete/set_active, live sync, crew,
//! transcripts); loopback-free, no daemon.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const companion = @import("companion.zig");
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const V = std.json.Value;
const config =
    \\{"api_version":1,"host_id":"buddy","label":"Buddy","https_url":"https://host.example","wss_url":"wss://host.example/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":7}
;
const all_scopes: []const []const u8 = &.{ "chat:read", "chat:write" };

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    host: h.Host,
    serial: u64 = 1,
    now: i64 = 1,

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
        try v.object.put(f.a(), "now_ms", .{ .integer = f.now });
        try v.object.put(f.a(), "wall_time_ms", .{ .integer = 1790363191000 + f.now });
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
    fn pending(f: *Fixture, method: []const u8) usize {
        var n: usize = 0;
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method)) {
            n += 1;
        };
        return n;
    }
    fn find(f: *Fixture, method: []const u8) !rpc.Call {
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method)) return call;
        return error.MissingRequest;
    }
    fn params(f: *Fixture, method: []const u8) !V {
        const call = try f.find(method);
        const bytes = try @import("auth.zig").decode64(f.a(), call.body_base64);
        return p.get(try h.parse(f.a(), bytes), "params");
    }
    fn respond(f: *Fixture, call: rpc.Call, body: []const u8) !V {
        return f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = 200, .headers = .{}, .body_base64 = try rpc.encodeBase64(f.a(), body), .@"error" = @as(?u8, null) });
    }
    fn reply(f: *Fixture, method: []const u8, result: []const u8) !V {
        const call = try f.find(method);
        return f.respond(call, try std.fmt.allocPrint(f.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ call.id, result }));
    }
    fn view(f: *Fixture) !V {
        const q = try h.parse(f.a(), try f.host.query("companion", f.a()));
        try expect(p.get(q, "error") == .null);
        return p.get(q, "data");
    }
    fn receipt(f: *Fixture, id: []const u8) !h.Operation {
        for (f.host.state.receipts) |r| if (h.eq(r.operation.intent_id, id)) return r.operation;
        return error.MissingReceipt;
    }
    fn fail(f: *Fixture, method: []const u8, code: []const u8) !V {
        const call = try f.find(method);
        return f.respond(call, try std.fmt.allocPrint(f.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":\"{s}\",\"message\":\"host text\"}}}}", .{ call.id, code }));
    }
    /// Delivers a `companions` change the way the sync feed does.
    fn topic(f: *Fixture) !void {
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        companion.topicChanged(&tx);
        try companion.pump(&tx);
        std.testing.allocator.free(try tx.commit(&f.host, std.testing.allocator));
    }
    fn companions(f: *Fixture) ![]const V {
        return p.rows(p.get(try f.view(), "companions"));
    }
};

const two =
    \\{"revision":4,"active_id":"cmp_b","companions":[
    \\ {"id":"cmp_b","name":"Wren","look":"wren","shape":"cube","color":"#AABBCC","scope":"selected","scope_workspace_ids":["ws1"],"autonomy":"careful","provider":"claude","model":"opus","thread_id":"tb","workspace_id":"verde-companions","orders":"be brief","sort_index":2,"created_at_ms":5,"updated_at_ms":6},
    \\ {"id":"cmp_a","name":"Cubby","look":"dragon","shape":"star","color":"purple","scope":"some","autonomy":"wild","sort_index":1,"future":true},
    \\ {"name":"no id"}]}
;

fn loaded(f: *Fixture) !void {
    const id = try f.intent("companion_refresh", .{});
    try eql("pending", (try f.receipt(id)).state);
    _ = try f.reply("companion.list", two);
    try eql("succeeded", (try f.receipt(id)).state);
}

test "list sorts by sort_index, lowercases colors and reads unknown values as defaults" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loaded(&f);
    const view = try f.view();
    try expect(p.yes(p.get(view, "loaded")));
    try expect(p.yes(p.get(view, "can_edit")));
    try expect(p.num(p.get(view, "revision")).? == 4);
    try eql("cmp_b", p.s(view, "active_id"));
    const rows = try f.companions();
    try expect(rows.len == 2);
    try eql("cmp_a", p.s(rows[0], "id"));
    try eql("cubby", p.s(rows[0], "look"));
    try eql("cube", p.s(rows[0], "shape"));
    try eql("auto", p.s(rows[0], "color"));
    try eql("all", p.s(rows[0], "scope"));
    try eql("steady", p.s(rows[0], "autonomy"));
    try eql("wren", p.s(rows[1], "look"));
    try eql("#aabbcc", p.s(rows[1], "color"));
    try eql("selected", p.s(rows[1], "scope"));
    try eql("ws1", p.rows(p.get(rows[1], "scope_workspace_ids"))[0].string);
    try eql("careful", p.s(rows[1], "autonomy"));
    try eql("be brief", p.s(rows[1], "orders"));
    try eql("verde-companions", p.s(rows[1], "workspace_id"));
}

test "create validates locally, sends only given fields and shows the new companion" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loaded(&f);
    try eql("invalid_look", (try f.receipt(try f.intent("companion_create", .{ .name = "Fern", .provider = "claude", .model = "opus", .look = "dragon" }))).@"error".?.code);
    try eql("invalid_shape", (try f.receipt(try f.intent("companion_create", .{ .name = "Fern", .provider = "claude", .model = "opus", .shape = "star" }))).@"error".?.code);
    try eql("invalid_color", (try f.receipt(try f.intent("companion_create", .{ .name = "Fern", .provider = "claude", .model = "opus", .color = "#abc" }))).@"error".?.code);
    try eql("invalid_name", (try f.receipt(try f.intent("companion_create", .{ .name = "   ", .provider = "claude", .model = "opus" }))).@"error".?.code);
    try eql("duplicate_name", (try f.receipt(try f.intent("companion_create", .{ .name = "wREN", .provider = "claude", .model = "opus" }))).@"error".?.code);
    try eql("invalid_autonomy", (try f.receipt(try f.intent("companion_create", .{ .name = "Fern", .provider = "claude", .model = "opus", .autonomy = "wild" }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_create", .{ .name = "Fern", .provider = "", .model = "opus" }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_create", .{ .name = "Fern", .provider = "claude", .model = "  " }))).@"error".?.code);
    // A missing provider/model is not a valid event at all.
    try std.testing.expectError(error.InvalidArgument, f.intent("companion_create", .{ .name = "Fern" }));
    try expect(f.pending("companion.create") == 0);
    const id = try f.intent("companion_create", .{ .name = " Fern ", .provider = "claude", .model = "opus", .look = "cubby", .shape = "heart", .color = "#00FF7F" });
    try eql("pending", (try f.receipt(id)).state);
    try expect(p.yes(p.get(try f.view(), "saving")));
    const sent = try f.params("companion.create");
    try eql("Fern", p.s(sent, "name"));
    try eql("heart", p.s(sent, "shape"));
    try eql("#00ff7f", p.s(sent, "color"));
    try eql("claude", p.s(sent, "provider"));
    try eql("opus", p.s(sent, "model"));
    try expect(p.get(sent, "autonomy") == .null);
    try expect(p.get(sent, "scope") == .null);
    _ = try f.reply("companion.create", "{\"revision\":5,\"companion\":{\"id\":\"cmp_c\",\"name\":\"Fern\",\"look\":\"cubby\",\"shape\":\"heart\",\"color\":\"#00ff7f\",\"scope\":\"all\",\"autonomy\":\"steady\",\"thread_id\":\"tc\",\"sort_index\":3}}");
    try eql("succeeded", (try f.receipt(id)).state);
    const view = try f.view();
    try expect(!p.yes(p.get(view, "saving")));
    try expect(p.num(p.get(view, "revision")).? == 5);
    try eql("cmp_c", p.s(p.get(view, "last_created"), "companion_id"));
    const rows = try f.companions();
    try expect(rows.len == 3);
    try eql("cmp_c", p.s(rows[2], "id"));
}

test "create refuses a ninth companion" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    _ = try f.intent("companion_refresh", .{});
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(f.a(), "{\"revision\":1,\"active_id\":\"\",\"companions\":[");
    for (0..companion.MAX_COMPANIONS) |i| try list.print(f.a(), "{s}{{\"id\":\"c{d}\",\"name\":\"N{d}\",\"sort_index\":{d}}}", .{ if (i == 0) "" else ",", i, i, i });
    try list.appendSlice(f.a(), "]}");
    _ = try f.reply("companion.list", list.items);
    try eql("too_many_companions", (try f.receipt(try f.intent("companion_create", .{ .name = "Extra", .provider = "claude", .model = "opus" }))).@"error".?.code);
}

test "update sends the revision; a stale one fails and re-reads the list" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loaded(&f);
    try eql("not_found", (try f.receipt(try f.intent("companion_update", .{ .id = "cmp_zz", .name = "X" }))).@"error".?.code);
    try eql("invalid_scope", (try f.receipt(try f.intent("companion_update", .{ .id = "cmp_a", .scope = "some" }))).@"error".?.code);
    try eql("duplicate_name", (try f.receipt(try f.intent("companion_update", .{ .id = "cmp_a", .name = "wren" }))).@"error".?.code);
    // Renaming to its own name in another case is fine.
    const id = try f.intent("companion_update", .{ .id = "cmp_a", .revision = @as(i64, 4), .name = "CUBBY", .scope = "selected", .scope_workspace_ids = &[_][]const u8{ "ws1", "ws2" }, .sort_index = @as(i64, 9) });
    try eql("pending", (try f.receipt(id)).state);
    try eql("cmp_a", p.rows(p.get(try f.view(), "busy_ids"))[0].string);
    const sent = try f.params("companion.update");
    try expect(p.num(p.get(sent, "revision")).? == 4);
    try eql("selected", p.s(sent, "scope"));
    try expect(p.rows(p.get(sent, "scope_workspace_ids")).len == 2);
    try expect(p.num(p.get(sent, "sort_index")).? == 9);
    try expect(p.get(sent, "look") == .null);
    _ = try f.fail("companion.update", "stale_revision");
    try eql("stale_revision", (try f.receipt(id)).@"error".?.code);
    try expect(f.pending("companion.list") == 1);
    try expect(p.rows(p.get(try f.view(), "busy_ids")).len == 0);
}

test "delete and set_active apply the daemon's answer" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loaded(&f);
    const active = try f.intent("companion_set_active", .{ .id = "cmp_a" });
    _ = try f.reply("companion.set_active", "{\"revision\":5,\"active_id\":\"cmp_a\"}");
    try eql("succeeded", (try f.receipt(active)).state);
    try eql("cmp_a", p.s(try f.view(), "active_id"));
    const gone = try f.intent("companion_delete", .{ .id = "cmp_a" });
    _ = try f.reply("companion.delete", "{\"revision\":6}");
    try eql("succeeded", (try f.receipt(gone)).state);
    const view = try f.view();
    try eql("", p.s(view, "active_id"));
    try expect(p.num(p.get(view, "revision")).? == 6);
    try expect((try f.companions()).len == 1);
    // Deleting one that is already gone is still a success.
    const again = try f.intent("companion_delete", .{ .id = "cmp_b" });
    _ = try f.fail("companion.delete", "not_found");
    try eql("succeeded", (try f.receipt(again)).state);
    try expect((try f.companions()).len == 0);
}

test "new conversation swaps in the fresh thread; a busy companion keeps its old one" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loaded(&f);
    const busy = try f.intent("companion_new_conversation", .{ .id = "cmp_b" });
    try eql("pending", (try f.receipt(busy)).state);
    try eql("cmp_b", p.s(try f.params("companion.new_conversation"), "id"));
    _ = try f.fail("companion.new_conversation", "companion_busy");
    try eql("companion_busy", (try f.receipt(busy)).@"error".?.code);
    try eql("tb", p.s((try f.companions())[1], "thread_id"));
    _ = try f.reply("companion.list", two);
    const id = try f.intent("companion_new_conversation", .{ .id = "cmp_b" });
    _ = try f.reply("companion.new_conversation", "{\"revision\":5,\"companion\":{\"id\":\"cmp_b\",\"name\":\"Wren\",\"look\":\"wren\",\"workspace_id\":\"verde-companions\",\"thread_id\":\"tb2\",\"sort_index\":2}}");
    try eql("succeeded", (try f.receipt(id)).state);
    const rows = try f.companions();
    try expect(rows.len == 2);
    try eql("tb2", p.s(rows[1], "thread_id"));
    try eql("verde-companions", p.s(rows[1], "workspace_id"));
    try expect(p.num(p.get(try f.view(), "revision")).? == 5);
}

test "provider and model can change but never be cleared; brain switch always carries a model" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loaded(&f);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_update", .{ .id = "cmp_b", .model = "" }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_update", .{ .id = "cmp_b", .provider = " " }))).@"error".?.code);
    try expect(f.pending("companion.update") == 0);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_brain_switch", .{ .companion_id = "cmp_b", .provider = "codex", .model = "" }))).@"error".?.code);
    try std.testing.expectError(error.InvalidArgument, f.intent("companion_brain_switch", .{ .companion_id = "cmp_b", .provider = "codex" }));
    try expect(f.pending("companion.brain.switch") == 0);
    const id = try f.intent("companion_brain_switch", .{ .companion_id = "cmp_b", .provider = "codex", .model = "gpt-5" });
    const sent = try f.params("companion.brain.switch");
    try eql("codex", p.s(sent, "provider"));
    try eql("gpt-5", p.s(sent, "model"));
    _ = try f.fail("companion.brain.switch", "invalid_params");
    try eql("invalid_params", (try f.receipt(id)).@"error".?.code);
    try eql("failed", p.s(p.get(try f.view(), "brain_switch"), "status"));
}

test "selected scope needs at least one workspace" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loaded(&f);
    // cmp_a has none yet; cmp_b already has ws1.
    try eql("invalid_scope", (try f.receipt(try f.intent("companion_update", .{ .id = "cmp_a", .scope = "selected" }))).@"error".?.code);
    try eql("invalid_scope", (try f.receipt(try f.intent("companion_update", .{ .id = "cmp_b", .scope = "selected", .scope_workspace_ids = &[_][]const u8{} }))).@"error".?.code);
    try expect(f.pending("companion.update") == 0);
    _ = try f.intent("companion_update", .{ .id = "cmp_b", .scope = "selected" });
    try expect(f.pending("companion.update") == 1);
}

test "a companions change re-reads a loaded list, once, and ignores older answers" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    // Nothing loaded yet: the topic is not a reason to read.
    try f.topic();
    try expect(f.pending("companion.list") == 0);
    try loaded(&f);
    try f.topic();
    try expect(f.pending("companion.list") == 1);
    // A second change while the read is in flight waits for it.
    try f.topic();
    try expect(f.pending("companion.list") == 1);
    _ = try f.reply("companion.list", "{\"revision\":7,\"active_id\":\"\",\"companions\":[{\"id\":\"cmp_n\",\"name\":\"New\",\"look\":\"pup\"}]}");
    try expect(f.pending("companion.list") == 1);
    _ = try f.reply("companion.list", "{\"revision\":6,\"active_id\":\"\",\"companions\":[]}");
    const view = try f.view();
    try expect(p.num(p.get(view, "revision")).? == 7);
    try eql("pup", p.s((try f.companions())[0], "look"));
    try expect(f.pending("companion.list") == 0);
}

test "validation helpers and the catalog follow the contract" {
    try expect(companion.isValidLook("cubby") and companion.isValidLook("pup") and !companion.isValidLook("vireo") and !companion.isValidLook(""));
    try expect(companion.isValidShape("house") and !companion.isValidShape("pentagon"));
    try expect(companion.isValidColor("auto") and companion.isValidColor("original") and companion.isValidColor("#0a0B0c"));
    try expect(!companion.isValidColor("#abc") and !companion.isValidColor("0a0b0c0") and !companion.isValidColor("#0a0b0g") and !companion.isValidColor("Auto"));
    try expect(companion.keyRole(.wren) == .accent and companion.keyRole(.cap) == .danger and companion.keyRole(.leo) == .warning);
    try expect(companion.catalog.looks[0].id == .cubby and companion.catalog.looks.len == 9);
    try eql("Pentagon", companion.catalog.shapes[11].label);
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    const q = try h.parse(f.a(), try f.host.query("companion_catalog", f.a()));
    const data = p.get(q, "data");
    try eql("cubby", p.s(data, "default_look"));
    try eql("danger", p.s(p.rows(p.get(data, "looks"))[4], "key_role"));
}

const Line = companion.TranscriptMessage;

test "transcript save registers once, appends each line with a stable request key and clips long bodies" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    const long = try f.a().alloc(u8, companion.MAX_TRANSCRIPT_BODY + 100);
    @memset(long, 'x');
    const lines = [_]Line{
        .{ .key = "0", .role = "system", .author = "Live", .body = "Live voice · xAI Grok", .created_at_ms = 10 },
        .{ .key = "1", .role = "user", .author = "You (voice)", .body = "  ", .created_at_ms = 11 },
        .{ .key = "2", .role = "assistant", .author = "Moss (voice)", .body = long, .created_at_ms = 12 },
    };
    const id = try f.intent("companion_transcript_save", .{ .workspace_id = "ws", .thread_id = "t1", .session_id = "s1", .messages = lines });
    try eql("pending", (try f.receipt(id)).state);
    _ = try f.reply("daemon.client.register", "{\"client_id\":\"phone\"}");
    var sent = try f.params("chat.message.append");
    try eql("live:s1:0", p.s(p.get(sent, "mutation"), "request_key"));
    try eql("phone", p.s(p.get(sent, "mutation"), "client_id"));
    try eql("t1", p.s(sent, "thread_id"));
    try eql("live:s1:0", p.s(p.get(sent, "message"), "message_id"));
    try eql("system", p.s(p.get(sent, "message"), "role"));
    try expect(p.num(p.get(p.get(sent, "message"), "updated_at_ms")).? == 10);
    _ = try f.reply("chat.message.append", "{\"store_revision\":5,\"applied\":true}");
    // The blank line is skipped; the long one is clipped with an ellipsis.
    sent = try f.params("chat.message.append");
    try eql("live:s1:2", p.s(p.get(sent, "message"), "message_id"));
    const body = p.s(p.get(sent, "message"), "body");
    try expect(body.len <= companion.MAX_TRANSCRIPT_BODY);
    try expect(std.mem.endsWith(u8, body, "\u{2026}"));
    try expect(f.pending("chat.message.append") == 1);
    _ = try f.reply("chat.message.append", "{\"store_revision\":6,\"applied\":true}");
    try eql("succeeded", (try f.receipt(id)).state);
    try expect(f.host.state.companion.saves.len == 0);
    // A retry of the same lines reuses the same request keys (the daemon deduplicates), without re-registering.
    _ = try f.intent("companion_transcript_save", .{ .workspace_id = "ws", .thread_id = "t1", .session_id = "s1", .messages = lines[0..1] });
    try expect(f.pending("daemon.client.register") == 0);
    try eql("live:s1:0", p.s(p.get(try f.params("chat.message.append"), "mutation"), "request_key"));
}
