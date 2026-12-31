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
        tx.state.chat_index.loaded = true;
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
    /// Copies the call into the fixture arena: its slices borrow host state
    /// that later transactions free, and tests hold calls across events.
    fn find(f: *Fixture, method: []const u8) !rpc.Call {
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method)) return @import("state_clone.zig").clone(rpc.Call, f.a(), call);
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
    fn panel(f: *Fixture, selector: []const u8) !V {
        const q = try h.parse(f.a(), try f.host.query(selector, f.a()));
        try expect(p.get(q, "error") == .null);
        return p.get(q, "data");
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

// ---- Revision R2 ----

const r2 =
    \\{"revision":9,"active_id":"cmp_a","companions":[
    \\ {"id":"cmp_a","name":"Juniper","look":"sprout","workspace_id":"verde-companions","thread_id":"ta","provider":"claude","model":"opus","sort_index":1,"lead":true,"needs_you":2,"routines_freely":true,"budget":{"used":20,"limit":20}},
    \\ {"id":"cmp_b","name":"Moss","look":"moss","workspace_id":"verde-companions","thread_id":"tb","provider":"codex","model":"gpt-5","sort_index":2,"needs_you":-3}]}
;

fn loadedR2(f: *Fixture) !void {
    _ = try f.intent("companion_refresh", .{});
    _ = try f.reply("companion.list", r2);
}

test "R2 rows carry lead and needs_you; making a lead clears the others (no budget, R4)" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    var rows = try f.companions();
    try expect(p.yes(p.get(rows[0], "lead")));
    try expect(p.num(p.get(rows[0], "needs_you")).? == 2);
    // R4: a budget from an older daemon is ignored.
    try expect(p.get(rows[0], "budget") == .null);
    try expect(p.yes(p.get(rows[0], "routines_freely")));
    // Unreadable or missing values fall back to safe defaults.
    try expect(p.num(p.get(rows[1], "needs_you")).? == 0);
    const id = try f.intent("companion_update", .{ .id = "cmp_b", .lead = true, .routines_freely = false });
    const sent = try f.params("companion.update");
    try expect(p.get(sent, "routines_freely") == .bool and !p.get(sent, "routines_freely").bool);
    try expect(p.yes(p.get(sent, "lead")));
    try expect(p.get(sent, "budget_limit") == .null);
    _ = try f.reply("companion.update", "{\"revision\":10,\"companion\":{\"id\":\"cmp_b\",\"name\":\"Moss\",\"lead\":true,\"sort_index\":2}}");
    try eql("succeeded", (try f.receipt(id)).state);
    rows = try f.companions();
    try expect(!p.yes(p.get(rows[0], "lead")));
    try expect(p.yes(p.get(rows[1], "lead")));
}

test "the budget extend event is gone (R4)" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    try std.testing.expect(!companion.owns("companion_budget_extend"));
    try std.testing.expectError(error.InvalidArgument, f.intent("companion_budget_extend", .{ .id = "cmp_a" }));
    try expect(f.pending("companion.budget.extend") == 0);
}

test "activity reads newest first and pages older lines onto the end" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try eql("invalid_params", (try f.receipt(try f.intent("companion_activity_refresh", .{ .id = "cmp_a", .limit = @as(u32, 0) }))).@"error".?.code);
    const id = try f.intent("companion_activity_refresh", .{ .id = "cmp_a", .limit = @as(u32, 2) });
    // Coalesced with the read in flight.
    const again = try f.intent("companion_activity_refresh", .{ .id = "cmp_a", .limit = @as(u32, 2) });
    try eql("succeeded", (try f.receipt(again)).state);
    try expect(f.pending("companion.activity.list") == 1);
    var sent = try f.params("companion.activity.list");
    try eql("cmp_a", p.s(sent, "id"));
    try expect(p.num(p.get(sent, "limit")).? == 2);
    _ = try f.reply("companion.activity.list", "{\"events\":[{\"ts_ms\":30,\"kind\":\"wake\",\"summary\":\"Woke up\"},{\"ts_ms\":20,\"kind\":\"routine_run\",\"summary\":\"Nightly\",\"routine_id\":\"s1\",\"outcome\":\"ok\"}]}");
    try eql("succeeded", (try f.receipt(id)).state);
    var view = try f.panel("companion_activity");
    try expect(p.yes(p.get(view, "has_more")));
    try expect(p.rows(p.get(view, "events")).len == 2);
    _ = try f.intent("companion_activity_refresh", .{ .id = "cmp_a", .limit = @as(u32, 2), .before_ms = @as(i64, 20) });
    sent = try f.params("companion.activity.list");
    try expect(p.num(p.get(sent, "before_ms")).? == 20);
    _ = try f.reply("companion.activity.list", "{\"events\":[{\"ts_ms\":10,\"kind\":\"chat_opened\",\"summary\":\"Opened a chat\",\"workspace_id\":\"ws\",\"thread_id\":\"t9\"}]}");
    view = try f.panel("companion_activity");
    const events = p.rows(p.get(view, "events"));
    try expect(events.len == 3);
    try eql("wake", p.s(events[0], "kind"));
    try eql("chat_opened", p.s(events[2], "kind"));
    try eql("t9", p.s(events[2], "thread_id"));
    try expect(!p.yes(p.get(view, "has_more")));
    // Another companion never shows the previous one's lines.
    _ = try f.intent("companion_activity_refresh", .{ .id = "cmp_b" });
    view = try f.panel("companion_activity");
    try eql("cmp_b", p.s(view, "companion_id"));
    try expect(p.rows(p.get(view, "events")).len == 0);
}

test "memory reads every file, validates writes and re-reads after one" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    _ = try f.intent("companion_memory_refresh", .{ .id = "cmp_a" });
    _ = try f.reply("companion.memory.read", "{\"soul\":\"curious\",\"user\":\"likes tea\",\"memory\":\"- uses zig\",\"topics\":[{\"name\":\"verde\",\"body\":\"the app\"},{\"body\":\"no name\"}],\"journal\":[{\"date\":\"2026-12-02\",\"body\":\"shipped\"}]}");
    const view = try f.panel("companion_memory");
    try expect(p.yes(p.get(view, "loaded")));
    try eql("curious", p.s(view, "soul"));
    try eql("likes tea", p.s(view, "user"));
    try expect(p.rows(p.get(view, "topics")).len == 1);
    try eql("2026-12-02", p.s(p.rows(p.get(view, "journal"))[0], "date"));
    try eql("invalid_params", (try f.receipt(try f.intent("companion_memory_write", .{ .id = "cmp_a", .file = "../etc", .body = "x" }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_memory_write", .{ .id = "cmp_a", .file = "topics/a/b", .body = "x" }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_memory_write", .{ .id = "cmp_a", .file = "topics/Verde", .body = "x" }))).@"error".?.code);
    const big = try f.a().alloc(u8, @import("companion_panels.zig").MAX_MEMORY_BODY + 1);
    @memset(big, 'x');
    try eql("invalid_params", (try f.receipt(try f.intent("companion_memory_write", .{ .id = "cmp_a", .file = "memory", .body = big }))).@"error".?.code);
    try expect(f.pending("companion.memory.write") == 0);
    const id = try f.intent("companion_memory_write", .{ .id = "cmp_a", .file = "topics/verde", .body = "the best app" });
    const sent = try f.params("companion.memory.write");
    try eql("topics/verde", p.s(sent, "file"));
    try eql("the best app", p.s(sent, "body"));
    _ = try f.reply("companion.memory.write", "{\"ok\":true}");
    try eql("succeeded", (try f.receipt(id)).state);
    try expect(f.pending("companion.memory.read") == 1);
    // The re-read carries fingerprints, and a save names the one it started from.
    _ = try f.reply("companion.memory.read", "{\"soul\":\"curious\",\"user\":\"\",\"memory\":\"\",\"topics\":[{\"name\":\"verde\",\"body\":\"x\",\"fingerprint\":\"t1\"}],\"journal\":[],\"fingerprints\":{\"soul\":\"s1\",\"user\":\"u1\",\"memory\":\"m1\"}}");
    const read = try f.panel("companion_memory");
    try eql("s1", p.s(p.get(read, "fingerprints"), "soul"));
    try eql("t1", p.s(p.rows(p.get(read, "topics"))[0], "fingerprint"));
    const stale = try f.intent("companion_memory_write", .{ .id = "cmp_a", .file = "soul", .body = "mine", .expected_fingerprint = "s1" });
    try eql("s1", p.s(try f.params("companion.memory.write"), "expected_fingerprint"));
    _ = try f.fail("companion.memory.write", "memory_conflict");
    try eql("memory_conflict", (try f.receipt(stale)).@"error".?.code);
    try expect(f.pending("companion.memory.read") == 1);
    const undo = try f.intent("companion_memory_undo", .{ .id = "cmp_a", .memory_id = "0123456789abcdef" });
    try eql("0123456789abcdef", p.s(try f.params("companion.memory.undo"), "memory_id"));
    _ = try f.fail("companion.memory.undo", "not_found");
    try eql("not_found", (try f.receipt(undo)).@"error".?.code);
    // A missing memory line never removes the companion.
    try expect((try f.companions()).len == 2);
}

test "an approval card says when its text is cut, also from an older host" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    _ = try f.intent("companion_needs_you_refresh", .{});
    const long: [280]u8 = @splat('x');
    const row = struct {
        fn of(summary: []const u8, cut: ?bool) struct { kind: []const u8, companion_id: []const u8, turn_id: []const u8, call_id: []const u8, summary: []const u8, cut: ?bool } {
            return .{ .kind = "approval", .companion_id = "cmp_a", .turn_id = "t", .call_id = "c", .summary = summary, .cut = cut };
        }
    }.of;
    _ = try f.reply("companion.needs_you.list", try h.encode(f.a(), .{ .cards = .{
        row("make all", false),
        row("make …\nCut. Open the chat to read all of it.", true),
        row(&long, false),
        row(&long, null),
        row("make all", null),
    } }));
    const cards = p.rows(p.get(try f.panel("companion_needs_you"), "cards"));
    for (cards, [_]bool{ false, true, false, true, false }) |card, cut| {
        try expect(p.yes(p.get(card, "cut")) == cut);
        try expect(std.mem.endsWith(u8, p.s(card, "summary"), "Cut. Open the chat to read all of it.") == cut);
        try expect(std.mem.count(u8, p.s(card, "summary"), "Cut.") == @intFromBool(cut));
    }
}

test "needs-you cards keep their details; decisions are validated and re-read the cards" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    _ = try f.intent("companion_needs_you_refresh", .{});
    try expect(p.get(try f.params("companion.needs_you.list"), "id") == .null);
    _ = try f.reply("companion.needs_you.list",
        \\{"cards":[{"kind":"routine_proposal","companion_id":"cmp_a","schedule_id":"s7","title":"Nightly tests","schedule":"0 2 * * *","cron":"0 2 * * *"},
        \\ {"kind":"workspace_request","id":"r1","companion_id":"cmp_a","request_id":"r1","workspace_id":"cloud","workspace_label":"cloud","reason":"needs the API"},
        \\ {"kind":"","id":"skip"}]}
    );
    const cards = p.rows(p.get(try f.panel("companion_needs_you"), "cards"));
    try expect(cards.len == 2);
    try eql("s7", p.s(cards[0], "id"));
    try eql("r1", p.s(cards[1], "id"));
    try eql("needs the API", p.s(cards[1], "reason"));
    try eql("0 2 * * *", p.s(cards[0], "schedule"));
    const detail = try h.parse(f.a(), p.s(cards[0], "detail_json"));
    try eql("0 2 * * *", p.s(detail, "cron"));
    try eql("invalid_params", (try f.receipt(try f.intent("companion_access_resolve", .{ .id = "cmp_a", .request_id = "r1", .action = "always" }))).@"error".?.code);
    const allow = try f.intent("companion_access_resolve", .{ .id = "cmp_a", .request_id = "r1", .action = "add" });
    try eql("add", p.s(try f.params("companion.access.resolve"), "action"));
    const approve = try f.intent("companion_routine_resolve", .{ .id = "cmp_a", .schedule_id = "s7", .approve = true });
    const sent = try f.params("companion.routine.resolve");
    try eql("s7", p.s(sent, "schedule_id"));
    try expect(p.yes(p.get(sent, "approve")));
    try eql("cmp_a", p.rows(p.get(try f.view(), "busy_ids"))[0].string);
    _ = try f.reply("companion.access.resolve", "{\"revision\":10}");
    _ = try f.reply("companion.routine.resolve", "{\"revision\":11}");
    try eql("succeeded", (try f.receipt(allow)).state);
    try eql("succeeded", (try f.receipt(approve)).state);
    try expect(f.pending("companion.needs_you.list") == 1);
    try expect(f.pending("companion.list") == 1);
    // A per-companion filter replaces the global list.
    _ = try f.intent("companion_needs_you_refresh", .{ .id = "cmp_b" });
    try eql("cmp_b", p.s(try f.panel("companion_needs_you"), "companion_id"));
}

test "ask validates, sends the chat context and records the chip" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_ask", .{ .id = "cmp_a", .text = "  ", .workspace_id = "ws", .thread_id = "t1" }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_ask", .{ .id = "cmp_a", .text = "hi", .workspace_id = "", .thread_id = "t1" }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_ask", .{ .id = "cmp_a", .text = "hi", .thread_id = "t1" }))).@"error".?.code);
    const id = try f.intent("companion_ask", .{ .id = "cmp_a", .text = "can you review this?", .workspace_id = "ws", .thread_id = "t1" });
    const sent = try f.params("companion.ask");
    try eql("can you review this?", p.s(sent, "text"));
    try eql("ws", p.s(p.get(sent, "context"), "workspace_id"));
    try eql("t1", p.s(p.get(sent, "context"), "thread_id"));
    _ = try f.reply("companion.ask", "{\"companion_id\":\"cmp_a\",\"workspace_id\":\"verde-companions\",\"thread_id\":\"ta\",\"status\":\"queued\"}");
    try eql("succeeded", (try f.receipt(id)).state);
    const asked = p.get(try f.panel("companion_crew_index"), "last_asked");
    try eql("cmp_a", p.s(asked, "companion_id"));
    try eql("t1", p.s(asked, "thread_id"));
    try eql("queued", p.s(asked, "status"));
    // Without a chat, no context is sent.
    _ = try f.intent("companion_ask", .{ .id = "cmp_a", .text = "status?" });
    try expect(p.get(try f.params("companion.ask"), "context") == .null);
}

test "crew rows and cards on another machine keep that machine; local ones have none" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    _ = try f.intent("companion_crew_index_refresh", .{});
    _ = try f.reply("companion.crew.list",
        \\{"crew":[{"companion_id":"cmp_a","workspace_id":"ws","thread_id":"local","status":"running"},{"companion_id":"cmp_a","workspace_id":"ws2","thread_id":"remote","status":"running","runtime_id":"rt-richetech","host_label":"Richetech"}]}
    );
    const crew = p.rows(p.get(try f.panel("companion_crew_index"), "crew"));
    try expect(p.get(crew[0], "host") == .null);
    try eql("rt-richetech", p.s(p.get(crew[1], "host"), "runtime_id"));
    try eql("Richetech", p.s(p.get(crew[1], "host"), "label"));
    _ = try f.intent("companion_needs_you_refresh", .{});
    _ = try f.reply("companion.needs_you.list",
        \\{"cards":[{"kind":"approval","id":"a1","workspace_id":"ws","thread_id":"local"},{"kind":"approval","id":"a2","workspace_id":"ws2","thread_id":"remote","runtime_id":"rt-richetech","host_label":"Richetech"}]}
    );
    const cards = p.rows(p.get(try f.panel("companion_needs_you"), "cards"));
    try expect(p.get(cards[0], "host") == .null);
    try eql("rt-richetech", p.s(p.get(cards[1], "host"), "runtime_id"));
}

test "a companions change re-reads every loaded panel and the crew" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    _ = try f.intent("companion_crew_index_refresh", .{});
    _ = try f.reply("companion.crew.list", "{\"crew\":[{\"companion_id\":\"cmp_a\",\"workspace_id\":\"ws\",\"thread_id\":\"c1\",\"title\":\"Fix CI\",\"status\":\"running\",\"attention\":true,\"updated_at_ms\":5},{\"companion_id\":\"cmp_a\"}]}");
    const crew = p.rows(p.get(try f.panel("companion_crew_index"), "crew"));
    try expect(crew.len == 1);
    try eql("needs_you", p.s(crew[0], "attention"));
    _ = try f.intent("companion_memory_refresh", .{ .id = "cmp_a" });
    _ = try f.reply("companion.memory.read", "{\"soul\":\"\"}");
    _ = try f.intent("companion_crew_refresh", .{ .workspace_id = "verde-companions", .thread_id = "ta" });
    _ = try f.reply("chat.links.list", "{\"links\":[]}");
    // Activity and needs-you were never opened: no reads for them.
    try f.topic();
    try expect(f.pending("companion.list") == 1);
    try expect(f.pending("companion.crew.list") == 1);
    try expect(f.pending("companion.memory.read") == 1);
    try expect(f.pending("chat.links.list") == 1);
    try expect(f.pending("companion.activity.list") == 0);
    try expect(f.pending("companion.needs_you.list") == 0);
}

test "memory file and access action rules" {
    const panels = @import("companion_panels.zig");
    try expect(panels.isValidMemoryFile("soul") and panels.isValidMemoryFile("user") and panels.isValidMemoryFile("memory") and panels.isValidMemoryFile("topics/rust-tips_2"));
    try expect(!panels.isValidMemoryFile("SOUL") and !panels.isValidMemoryFile("topics/") and !panels.isValidMemoryFile("topics/.hidden") and !panels.isValidMemoryFile("journal/x") and !panels.isValidMemoryFile("topics/Rust") and !panels.isValidMemoryFile("topics/a b"));
    try expect(panels.isValidAccessAction("allow_once") and panels.isValidAccessAction("add") and panels.isValidAccessAction("deny") and !panels.isValidAccessAction("allow"));
}

// ---- Revision R3 ----

test "effort and speed ride on create, update and brain switch, checked like the composer" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    // Without the host's model list only the shape is checked.
    try eql("invalid_params", (try f.receipt(try f.intent("companion_create", .{ .name = "Fern", .provider = "codex", .model = "gpt-5", .effort = "high!" }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_create", .{ .name = "Fern", .provider = "codex", .model = "gpt-5", .speed = "turbo" }))).@"error".?.code);
    try expect(f.pending("companion.create") == 0);
    _ = try f.intent("companion_create", .{ .name = "Fern", .provider = "codex", .model = "gpt-5", .effort = "high", .speed = "on" });
    var sent = try f.params("companion.create");
    try eql("high", p.s(sent, "effort"));
    try eql("fast", p.s(sent, "speed")); // the daemon's spelling
    _ = try f.reply("companion.create", "{\"revision\":10,\"companion\":{\"id\":\"cmp_c\",\"name\":\"Fern\",\"provider\":\"codex\",\"model\":\"gpt-5\",\"effort\":\"high\",\"speed\":\"fast\",\"sort_index\":3}}");
    const rows = try f.companions();
    try eql("high", p.s(rows[2], "effort"));
    try eql("on", p.s(rows[2], "speed"));
    try eql("", p.s(rows[0], "effort"));
    // With the host's model list loaded on a thread, the composer's catalog decides.
    {
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        tx.state.chat.threads = try tx.allocator().alloc(@import("chat.zig").Thread, 1);
        tx.state.chat.threads[0] = .{ .workspace_id = "verde-companions", .id = "tb", .cwd = "/fixture", .metadata = .{ .local_thread_id = "tb", .title = "Moss", .provider = "codex" }, .loaded = true, .dynamic_models = try h.parse(tx.allocator(), "{\"models\":[{\"model_id\":\"gpt-5\",\"codex_effort_values\":[\"low\",\"high\"]}]}") };
        std.testing.allocator.free(try tx.commit(&f.host, std.testing.allocator));
    }
    try eql("invalid_params", (try f.receipt(try f.intent("companion_update", .{ .id = "cmp_b", .effort = "max" }))).@"error".?.code);
    // "" is always the harness default.
    _ = try f.intent("companion_update", .{ .id = "cmp_b", .effort = "", .speed = "" });
    sent = try f.params("companion.update");
    try eql("", p.s(sent, "effort"));
    try expect(p.get(sent, "speed") == .string);
    try eql("", p.s(sent, "speed"));
    _ = try f.reply("companion.update", "{\"revision\":11,\"companion\":{\"id\":\"cmp_b\",\"name\":\"Moss\",\"provider\":\"codex\",\"model\":\"gpt-5\",\"speed\":\"standard\",\"sort_index\":2}}");
    try eql("off", p.s((try f.companions())[1], "speed"));
    _ = try f.intent("companion_update", .{ .id = "cmp_b", .speed = "on" });
    try eql("fast", p.s(try f.params("companion.update"), "speed"));
    _ = try f.intent("companion_brain_switch", .{ .companion_id = "cmp_b", .provider = "codex", .model = "gpt-5", .effort = "low", .speed = "off" });
    sent = try f.params("companion.brain.switch");
    try eql("low", p.s(sent, "effort"));
    try eql("standard", p.s(sent, "speed"));
}

// ---- Revision R5 ----

test "setup_state reads pending or done, and a self_change card resolves through its own event" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    _ = try f.intent("companion_refresh", .{});
    _ = try f.reply("companion.list", "{\"revision\":1,\"active_id\":\"\",\"companions\":[{\"id\":\"cmp_a\",\"name\":\"Juniper\",\"setup_state\":\"pending\",\"sort_index\":1},{\"id\":\"cmp_b\",\"name\":\"Moss\",\"sort_index\":2},{\"id\":\"cmp_c\",\"name\":\"Fern\",\"setup_state\":\"later\",\"sort_index\":3}]}");
    const rows = try f.companions();
    try eql("pending", p.s(rows[0], "setup_state"));
    try eql("done", p.s(rows[1], "setup_state"));
    try eql("done", p.s(rows[2], "setup_state"));
    _ = try f.intent("companion_needs_you_refresh", .{ .id = "cmp_a" });
    _ = try f.reply("companion.needs_you.list", "{\"cards\":[{\"kind\":\"self_change\",\"companion_id\":\"cmp_a\",\"request_id\":\"sc1\",\"title\":\"Juniper wants more autonomy\",\"reason\":\"to run nightly checks\",\"to\":\"autonomous\"}]}");
    const card = p.rows(p.get(try f.panel("companion_needs_you"), "cards"))[0];
    try eql("self_change", p.s(card, "kind"));
    try eql("sc1", p.s(card, "id"));
    try eql("to run nightly checks", p.s(card, "reason"));
    try eql("autonomous", p.s(try h.parse(f.a(), p.s(card, "detail_json")), "to"));
    try eql("invalid_params", (try f.receipt(try f.intent("companion_self_change_resolve", .{ .id = "cmp_a", .request_id = "", .approve = true }))).@"error".?.code);
    const id = try f.intent("companion_self_change_resolve", .{ .id = "cmp_a", .request_id = "sc1", .approve = false });
    const sent = try f.params("companion.self_change.resolve");
    try eql("sc1", p.s(sent, "request_id"));
    try expect(p.get(sent, "approve") == .bool and !p.get(sent, "approve").bool);
    _ = try f.reply("companion.self_change.resolve", "{\"revision\":2}");
    try eql("succeeded", (try f.receipt(id)).state);
    try expect(f.pending("companion.needs_you.list") == 1);
    try expect(f.pending("companion.list") == 1);
}

test "decision needs-you card reads metadata and snooze/dismiss updates through companion_decision_update" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    _ = try f.intent("companion_needs_you_refresh", .{ .id = "cmp_a" });
    _ = try f.reply("companion.needs_you.list",
        \\{"cards":[{"kind":"decision","id":"dec_0011223344556677","decision_id":"dec_0011223344556677","companion_id":"cmp_a","title":"Cut Play internal release","summary":"Publish v1.4 to Play internal now?","waiting_on":"Release chat paused","relevance":"Play review takes 2h","workspace_id":"ws1","thread_id":"t1"}]}
    );
    const card = p.rows(p.get(try f.panel("companion_needs_you"), "cards"))[0];
    try eql("decision", p.s(card, "kind"));
    try eql("dec_0011223344556677", p.s(card, "decision_id"));
    try eql("Release chat paused", p.s(card, "waiting_on"));
    try eql("Play review takes 2h", p.s(card, "relevance"));

    try eql("invalid_params", (try f.receipt(try f.intent("companion_decision_update", .{ .id = "cmp_a", .decision_id = "dec_0011223344556677", .action = "approve" }))).@"error".?.code);
    const snooze = try f.intent("companion_decision_update", .{ .id = "cmp_a", .decision_id = "dec_0011223344556677", .action = "snooze", .snooze_ms = @as(i64, 7_200_000) });
    const sent = try f.params("companion.decision.update");
    try eql("cmp_a", p.s(sent, "companion_id"));
    try eql("dec_0011223344556677", p.s(sent, "id"));
    try eql("snooze", p.s(sent, "action"));
    try expect(p.num(p.get(sent, "snooze_ms")).? == 7_200_000);
    _ = try f.reply("companion.decision.update", "{\"decision\":{\"id\":\"dec_0011223344556677\",\"status\":\"open\"}}");
    try eql("succeeded", (try f.receipt(snooze)).state);
    try expect(f.pending("companion.needs_you.list") == 1);
    try expect(f.pending("companion.list") == 1);
}

// ---- Revision R9 ----

const rule_list =
    \\{"rules":[
    \\ {"id":"rule_0000000000000002","companion_id":"cmp_a","scope":"thread","workspace_id":"ws1","thread_id":"t1","text":"no crew link here","no_link":true,"source":{"workspace_id":"verde-companions","thread_id":"ta","message_id":"m9"},"created_by":"companion","created_at_ms":20,"updated_at_ms":20},
    \\ {"id":"rule_0000000000000001","companion_id":"cmp_a","scope":"workspace","workspace_id":"ws1","thread_id":"ignored","text":"manual checks only","manual_only":true,"no_watch":true,"scope_label":"Richetech","created_by":"user","created_at_ms":10,"updated_at_ms":12},
    \\ {"text":"no id"}]}
;

fn rulesOf(f: *Fixture) ![]const V {
    return p.rows(p.get(try f.panel("companion_rules"), "rules"));
}

test "R9 rules load, sort by creation, read the source and re-read on a companions change" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    const id = try f.intent("companion_rules_load", .{ .companion_id = "cmp_a" });
    try eql("cmp_a", p.s(try f.params("companion.rule.list"), "companion_id"));
    // A second load coalesces with the read in flight.
    _ = try f.intent("companion_rules_load", .{ .companion_id = "cmp_a" });
    try expect(f.pending("companion.rule.list") == 1);
    _ = try f.reply("companion.rule.list", rule_list);
    try eql("succeeded", (try f.receipt(id)).state);
    const view = try f.panel("companion_rules");
    try expect(p.yes(p.get(view, "loaded")) and p.yes(p.get(view, "supported")));
    const rows = try rulesOf(&f);
    try expect(rows.len == 2);
    try eql("rule_0000000000000001", p.s(rows[0], "id"));
    try eql("workspace", p.s(rows[0], "scope"));
    try eql("", p.s(rows[0], "thread_id"));
    try expect(p.yes(p.get(rows[0], "manual_only")));
    try eql("Richetech", p.s(rows[0], "scope_label"));
    try eql("m9", p.s(p.get(rows[1], "source"), "message_id"));
    try eql("companion", p.s(rows[1], "created_by"));
    // Commitments were never opened: a change re-reads only the rules.
    try f.topic();
    try expect(f.pending("companion.rule.list") == 1);
    try expect(f.pending("companion.commitment.list") == 0);
}

test "R9 rule add is optimistic, confirmed by the reply, and validated locally" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    _ = try f.intent("companion_rules_load", .{ .companion_id = "cmp_a" });
    _ = try f.reply("companion.rule.list", rule_list);
    // Local checks: scope, ids per scope, text.
    try eql("invalid_scope", (try f.receipt(try f.intent("companion_rule_upsert", .{ .companion_id = "cmp_a", .scope = "project", .text = "x" }))).@"error".?.code);
    try eql("invalid_scope", (try f.receipt(try f.intent("companion_rule_upsert", .{ .companion_id = "cmp_a", .scope = "workspace", .text = "x" }))).@"error".?.code);
    try eql("invalid_scope", (try f.receipt(try f.intent("companion_rule_upsert", .{ .companion_id = "cmp_a", .scope = "thread", .workspace_id = "ws1", .text = "x" }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_rule_upsert", .{ .companion_id = "cmp_a", .scope = "global", .text = "  " }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_rule_upsert", .{ .companion_id = "cmp_a", .scope = "global", .text = "two\nlines" }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_rule_upsert", .{ .companion_id = "cmp_a", .scope = "global", .text = &@as([501]u8, @splat('x')) }))).@"error".?.code);
    try eql("not_found", (try f.receipt(try f.intent("companion_rule_upsert", .{ .companion_id = "cmp_a", .id = "rule_missing", .scope = "global", .text = "x" }))).@"error".?.code);
    try eql("not_found", (try f.receipt(try f.intent("companion_rule_upsert", .{ .companion_id = "cmp_zz", .scope = "global", .text = "x" }))).@"error".?.code);
    try expect(f.pending("companion.rule.upsert") == 0);

    const id = try f.intent("companion_rule_upsert", .{ .companion_id = "cmp_a", .scope = "global", .text = " be brief ", .no_link = true, .source_message_id = "m1" });
    const sent = try f.params("companion.rule.upsert");
    try eql("be brief", p.s(sent, "text"));
    try expect(p.get(sent, "workspace_id") == .null and p.get(sent, "id") == .null);
    try expect(p.yes(p.get(sent, "no_link")) and p.get(sent, "manual_only") == .null);
    try eql("m1", p.s(sent, "source_message_id"));
    var rows = try rulesOf(&f);
    try expect(rows.len == 3);
    try expect(p.yes(p.get(rows[2], "pending")));
    try expect(std.mem.startsWith(u8, p.s(rows[2], "id"), "pending:"));
    try eql(p.s(rows[2], "id"), p.str(p.rows(p.get(try f.panel("companion_rules"), "busy_ids"))[0]));
    _ = try f.reply("companion.rule.upsert", "{\"rule\":{\"id\":\"rule_0000000000000003\",\"companion_id\":\"cmp_a\",\"scope\":\"global\",\"text\":\"be brief\",\"no_link\":true,\"created_by\":\"user\",\"created_at_ms\":30,\"updated_at_ms\":30}}");
    try eql("succeeded", (try f.receipt(id)).state);
    rows = try rulesOf(&f);
    try expect(rows.len == 3);
    try eql("rule_0000000000000003", p.s(rows[2], "id"));
    try expect(!p.yes(p.get(rows[2], "pending")));
    try expect(p.rows(p.get(try f.panel("companion_rules"), "busy_ids")).len == 0);
}

test "R9 rule edit and delete roll back when the daemon refuses" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    _ = try f.intent("companion_rules_load", .{ .companion_id = "cmp_a" });
    _ = try f.reply("companion.rule.list", rule_list);
    const edit = try f.intent("companion_rule_upsert", .{ .companion_id = "cmp_a", .id = "rule_0000000000000001", .scope = "global", .text = "anywhere now", .manual_only = false });
    var rows = try rulesOf(&f);
    try eql("anywhere now", p.s(rows[0], "text"));
    try eql("global", p.s(rows[0], "scope"));
    try eql("", p.s(rows[0], "workspace_id"));
    _ = try f.fail("companion.rule.upsert", "invalid_params");
    try eql("failed", (try f.receipt(edit)).state);
    rows = try rulesOf(&f);
    try eql("manual checks only", p.s(rows[0], "text"));
    try eql("ws1", p.s(rows[0], "workspace_id"));
    try expect(p.yes(p.get(rows[0], "manual_only")));

    const del = try f.intent("companion_rule_delete", .{ .companion_id = "cmp_a", .id = "rule_0000000000000002" });
    try expect((try rulesOf(&f)).len == 1);
    _ = try f.fail("companion.rule.delete", "internal");
    try eql("failed", (try f.receipt(del)).state);
    rows = try rulesOf(&f);
    try expect(rows.len == 2);
    try eql("rule_0000000000000002", p.s(rows[1], "id"));
    // Deleting a rule that is already gone succeeds.
    const gone = try f.intent("companion_rule_delete", .{ .companion_id = "cmp_a", .id = "rule_0000000000000002" });
    _ = try f.fail("companion.rule.delete", "not_found");
    try eql("succeeded", (try f.receipt(gone)).state);
    try expect((try rulesOf(&f)).len == 1);
}

test "R9 an older daemon or gateway hides rules and commitments (method_not_found, forbidden)" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    const id = try f.intent("companion_rules_load", .{ .companion_id = "cmp_a" });
    _ = try f.fail("companion.rule.list", "method_not_found");
    const op = try f.receipt(id);
    try eql("unsupported", op.@"error".?.code);
    try expect(!p.yes(p.get(try f.panel("companion_rules"), "supported")));
    // The companion list itself stays supported.
    try expect(p.yes(p.get(try f.view(), "supported")));
    try eql("unsupported", (try f.receipt(try f.intent("companion_rule_upsert", .{ .companion_id = "cmp_a", .scope = "global", .text = "x" }))).@"error".?.code);
    try expect(f.pending("companion.rule.upsert") == 0);
    _ = try f.intent("companion_commitments_load", .{ .companion_id = "cmp_a", .include_resolved = true });
    _ = try f.fail("companion.commitment.list", "forbidden");
    try expect(!p.yes(p.get(try f.panel("companion_commitments"), "supported")));
}

test "R9 commitments load with resolved items and Done/Drop update optimistically" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    _ = try f.intent("companion_commitments_load", .{ .companion_id = "cmp_a", .include_resolved = true });
    try expect(p.yes(p.get(try f.params("companion.commitment.list"), "include_resolved")));
    _ = try f.reply("companion.commitment.list", "{\"commitments\":[{\"id\":\"cmt_1\",\"companion_id\":\"cmp_a\",\"text\":\"send the user the Android release update\",\"status\":\"open\",\"workspace_id\":\"ws1\",\"created_at_ms\":5},{\"id\":\"cmt_0\",\"text\":\"old\",\"status\":\"done\",\"resolved_at_ms\":4},{\"id\":\"cmt_2\",\"status\":\"later\"}]}");
    var items = p.rows(p.get(try f.panel("companion_commitments"), "commitments"));
    try expect(items.len == 3);
    try eql("done", p.s(items[1], "status"));
    try eql("open", p.s(items[2], "status"));
    try eql("invalid_params", (try f.receipt(try f.intent("companion_commitment_update", .{ .companion_id = "cmp_a", .id = "cmt_1", .status = "finished" }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_commitment_update", .{ .companion_id = "cmp_a", .id = "cmt_1" }))).@"error".?.code);
    try eql("not_found", (try f.receipt(try f.intent("companion_commitment_update", .{ .companion_id = "cmp_a", .id = "cmt_9", .status = "done" }))).@"error".?.code);

    const done = try f.intent("companion_commitment_update", .{ .companion_id = "cmp_a", .id = "cmt_1", .status = "done" });
    try eql("done", p.s(try f.params("companion.commitment.update"), "status"));
    items = p.rows(p.get(try f.panel("companion_commitments"), "commitments"));
    try eql("done", p.s(items[0], "status"));
    try expect(p.yes(p.get(items[0], "pending")));
    _ = try f.fail("companion.commitment.update", "internal");
    try eql("failed", (try f.receipt(done)).state);
    items = p.rows(p.get(try f.panel("companion_commitments"), "commitments"));
    try eql("open", p.s(items[0], "status"));
    try expect(!p.yes(p.get(items[0], "pending")));

    const drop = try f.intent("companion_commitment_update", .{ .companion_id = "cmp_a", .id = "cmt_1", .status = "dropped" });
    _ = try f.reply("companion.commitment.update", "{\"commitment\":{\"id\":\"cmt_1\",\"text\":\"send the user the Android release update\",\"status\":\"dropped\",\"resolved_at_ms\":99}}");
    try eql("succeeded", (try f.receipt(drop)).state);
    items = p.rows(p.get(try f.panel("companion_commitments"), "commitments"));
    try eql("dropped", p.s(items[0], "status"));
    try expect(p.num(p.get(items[0], "resolved_at_ms")).? == 99);
    // A companions change re-reads with the same include_resolved.
    try f.topic();
    try expect(p.yes(p.get(try f.params("companion.commitment.list"), "include_resolved")));
}

// ---- R10 change-chip detail ----

const soul_change =
    \\{"change":{"id":"chg_00000000000000a1","companion_id":"cmp_a","workspace_id":"verde-companions","thread_id":"ta","tool_call_id":"call-1","turn_id":"turn-1","tool":"update_soul","target":"soul","op":"append","created_at_ms":40,"summary":"Added 2 lines to SOUL.md",
    \\ "detail":{"file":"SOUL.md","hunks":[{"kind":"context","text":"Curious."},{"kind":"add","text":""},{"kind":"add","text":"Loves tidy diffs."},{"kind":"context","text":"…","gap":true}],"before_bytes":20,"after_bytes":39,"truncated":false},"future":1}}
;

test "R10 change load reads the detail once, caches it across reopen and host changes" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loaded(&f);
    const id = try f.intent("companion_change_load", .{ .companion_id = "cmp_a", .change_id = "chg_00000000000000a1", .workspace_id = "verde-companions", .thread_id = "ta" });
    try eql("pending", (try f.receipt(id)).state);
    const sent = try f.params("companion.change.get");
    try eql("cmp_a", p.s(sent, "companion_id"));
    try eql("chg_00000000000000a1", p.s(sent, "change_id"));
    try eql("loading", p.s(try f.panel("companion_change:chg_00000000000000a1"), "state"));
    // A second tap coalesces with the read in flight.
    _ = try f.intent("companion_change_load", .{ .companion_id = "cmp_a", .change_id = "chg_00000000000000a1" });
    try expect(f.pending("companion.change.get") == 1);
    _ = try f.reply("companion.change.get", soul_change);
    try eql("succeeded", (try f.receipt(id)).state);
    var view = try f.panel("companion_change:chg_00000000000000a1");
    try eql("ready", p.s(view, "state"));
    const change = p.get(view, "change");
    try eql("update_soul", p.s(change, "tool"));
    try eql("SOUL.md", p.s(change, "file"));
    const hunks = p.rows(p.get(change, "hunks"));
    try expect(hunks.len == 4);
    try eql("add", p.s(hunks[2], "kind"));
    try eql("Loves tidy diffs.", p.s(hunks[2], "text"));
    try expect(p.yes(p.get(hunks[3], "gap")));

    // Reopening the sheet answers from the cache.
    const again = try f.intent("companion_change_load", .{ .companion_id = "cmp_a", .change_id = "chg_00000000000000a1" });
    try eql("succeeded", (try f.receipt(again)).state);
    try expect(f.pending("companion.change.get") == 0);
    // A companions change (another device, a forget) only marks it stale: the
    // cached detail stays while the next load re-reads.
    try f.topic();
    try expect(f.pending("companion.change.get") == 0);
    try eql("ready", p.s(try f.panel("companion_change:chg_00000000000000a1"), "state"));
    _ = try f.intent("companion_change_load", .{ .companion_id = "cmp_a", .change_id = "chg_00000000000000a1" });
    view = try f.panel("companion_change:chg_00000000000000a1");
    try eql("ready", p.s(view, "state"));
    try expect(p.yes(p.get(view, "refreshing")));
    // Redacted since: the forgotten text is gone from the cache too.
    _ = try f.reply("companion.change.get", "{\"change\":{\"id\":\"chg_00000000000000a1\",\"tool\":\"update_soul\",\"target\":\"soul\",\"op\":\"append\",\"created_at_ms\":40,\"unavailable\":\"redacted\",\"detail\":{\"hunks\":[{\"kind\":\"add\",\"text\":\"leak\"}]}}}");
    view = try f.panel("companion_change:chg_00000000000000a1");
    try eql("unavailable", p.s(view, "state"));
    try eql("redacted", p.s(view, "reason"));
    try expect(p.rows(p.get(p.get(view, "change"), "hunks")).len == 0);
}

test "R10 change load by tool call: legacy, unknown ids, unsupported hosts and fields" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loaded(&f);
    // No change id: looked up by tool call; none recorded → legacy.
    _ = try f.intent("companion_change_load", .{ .companion_id = "cmp_a", .tool_call_id = "call-old", .workspace_id = "verde-companions", .thread_id = "ta" });
    const by_tool = try f.params("companion.change.for_tool");
    try eql("call-old", p.s(by_tool, "tool_call_id"));
    try eql("ta", p.s(by_tool, "thread_id"));
    _ = try f.fail("companion.change.for_tool", "not_found");
    try eql("legacy", p.s(try f.panel("companion_change:tool:call-old"), "state"));
    // Without a change id or tool call there is nothing to ask: legacy at once.
    _ = try f.intent("companion_change_load", .{ .companion_id = "cmp_a" });
    try eql("legacy", p.s(try f.panel("companion_change:"), "state"));
    // A change id the host no longer has: unavailable.
    _ = try f.intent("companion_change_load", .{ .companion_id = "cmp_a", .change_id = "chg_00000000000000ff" });
    _ = try f.fail("companion.change.get", "not_found");
    const lost = try f.panel("companion_change:chg_00000000000000ff");
    try eql("unavailable", p.s(lost, "state"));
    try eql("not_found", p.s(lost, "reason"));
    // A host before R10.
    _ = try f.intent("companion_change_load", .{ .companion_id = "cmp_a", .change_id = "chg_00000000000000b2" });
    _ = try f.fail("companion.change.get", "method_not_found");
    const old = try f.panel("companion_change:chg_00000000000000b2");
    try eql("legacy", p.s(old, "state"));
    try eql("unsupported", p.s(old, "reason"));
    // Field changes and pending requests.
    _ = try f.intent("companion_change_load", .{ .companion_id = "cmp_a", .change_id = "chg_00000000000000c3" });
    _ = try f.reply("companion.change.get", "{\"change\":{\"id\":\"chg_00000000000000c3\",\"tool\":\"set_autonomy\",\"target\":\"autonomy\",\"op\":\"update\",\"created_at_ms\":5,\"summary\":\"Asked to change autonomy: steady → autonomous\",\"detail\":{\"fields\":[{\"name\":\"autonomy\",\"before\":\"steady\",\"after\":\"autonomous\"},{\"name\":\"note\"}],\"state\":\"pending\"}}}");
    const fields = try f.panel("companion_change:chg_00000000000000c3");
    try eql("ready", p.s(fields, "state"));
    try expect(p.yes(p.get(p.get(fields, "change"), "pending")));
    const rows = p.rows(p.get(p.get(fields, "change"), "fields"));
    try eql("autonomous", p.s(rows[0], "after"));
    try expect(p.get(rows[1], "before") == .null);
    // A transient failure is an error the next load retries.
    _ = try f.intent("companion_change_load", .{ .companion_id = "cmp_a", .change_id = "chg_00000000000000d4" });
    _ = try f.fail("companion.change.get", "store_unavailable");
    try eql("error", p.s(try f.panel("companion_change:chg_00000000000000d4"), "state"));
    _ = try f.intent("companion_change_load", .{ .companion_id = "cmp_a", .change_id = "chg_00000000000000d4" });
    try expect(f.pending("companion.change.get") == 1);
}

test "revocation clears cached companions immediately and reconnect re-syncs loaded roster" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loaded(&f);
    var view = try f.view();
    try expect(p.yes(p.get(view, "loaded")));
    try expect((try f.companions()).len == 2);

    // Reconnect (core.hello) automatically re-reads a loaded companion list so
    // off-device renames/removals sync cleanly without manual refresh.
    {
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        try @import("sync.zig").push(&tx, "{\"jsonrpc\":\"2.0\",\"method\":\"core.hello\",\"params\":{\"status_envelope\":{\"runtime_id\":\"0123456789abcdef0123456789abcdef\",\"instance_id\":\"00112233445566778899aabbccddeeff\"}}}");
        try companion.pump(&tx);
        std.testing.allocator.free(try tx.commit(&f.host, std.testing.allocator));
    }
    try expect(f.pending("companion.list") == 1);
    _ = try f.reply("companion.list", "{\"revision\":9,\"active_id\":\"cmp_a\",\"workspace_id\":\"verde-companions\",\"companions\":[{\"id\":\"cmp_a\",\"name\":\"Juniper Renamed\",\"look\":\"sprout\",\"thread_id\":\"ta\",\"sort_index\":0,\"created_at_ms\":1}]}");
    const renamed = try f.companions();
    try expect(renamed.len == 1);
    try eql("Juniper Renamed", p.s(renamed[0], "name"));

    // Remote revocation (repeated 401 -> repair_required) immediately clears
    // loaded companions so clients never expose stale companion access.
    {
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        try @import("auth.zig").unauthorized(&tx, true);
        companion.observe(&tx);
        std.testing.allocator.free(try tx.commit(&f.host, std.testing.allocator));
    }
    view = try f.view();
    try expect(!p.yes(p.get(view, "loaded")));
    try expect((try f.companions()).len == 0);
}

test "voice status crew refresh preserves turn and remote host identity across failed to running" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    _ = try f.intent("companion_crew_refresh", .{ .workspace_id = "verde-companions", .thread_id = "ta" });
    _ = try f.reply("chat.links.list", "{\"links\":[{\"workspace_id\":\"ws\",\"local_thread_id\":\"t\",\"status\":\"failed\",\"turn_id\":\"old\"}]}");
    const first = p.rows(p.get(p.get(try f.view(), "crew"), "links"));
    try eql("failed", p.s(first[0], "status"));
    _ = try f.intent("companion_crew_refresh", .{ .workspace_id = "verde-companions", .thread_id = "ta" });
    _ = try f.reply("chat.links.list", "{\"links\":[{\"workspace_id\":\"ws\",\"local_thread_id\":\"t\",\"status\":\"running\",\"turn_id\":\"new\"},{\"workspace_id\":\"ws\",\"local_thread_id\":\"t\",\"status\":\"failed\",\"host\":{\"runtime_id\":\"remote\",\"label\":\"Other host\"}}]}");
    const next = p.rows(p.get(p.get(try f.view(), "crew"), "links"));
    try eql("running", p.s(next[0], "status"));
    try eql("new", p.s(next[0], "turn_id"));
    try eql("failed", p.s(next[1], "status"));
    try eql("remote", p.s(p.get(next[1], "host"), "runtime_id"));
    _ = try f.intent("companion_crew_refresh", .{ .workspace_id = "verde-companions", .thread_id = "ta" });
    const earlier = try f.find("chat.links.list");
    const voice = try f.intent("companion_crew_refresh", .{ .workspace_id = "verde-companions", .thread_id = "ta", .fresh = true });
    try expect(f.pending("chat.links.list") == 2);
    _ = try f.respond(earlier, try std.fmt.allocPrint(f.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"links\":[]}}}}", .{earlier.id}));
    try expect(p.get(p.get(try f.view(), "crew"), "loading").bool);
    _ = try f.reply("chat.links.list", "{\"links\":[{\"workspace_id\":\"ws\",\"local_thread_id\":\"t\",\"status\":\"running\",\"turn_id\":\"newest\"}]}");
    try eql("succeeded", (try f.receipt(voice)).state);
    try eql("newest", p.s(p.rows(p.get(p.get(try f.view(), "crew"), "links"))[0], "turn_id"));
    const missing = try f.intent("companion_crew_refresh", .{ .workspace_id = "verde-companions", .thread_id = "ta" });
    _ = try f.reply("chat.links.list", "{}");
    try eql("failed", (try f.receipt(missing)).state);
    try eql("invalid_response", p.s(p.get(p.get(try f.view(), "crew"), "error"), "code"));
}

test "private blockers and duplicate decisions stay off human panels without hiding approvals" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    f.host.state.rpc.runtime_capabilities = &.{"chat.questions.v1"};
    _ = try f.intent("companion_needs_you_refresh", .{});
    _ = try f.reply("companion.needs_you.list",
        \\{"cards":[{"kind":"blocked","summary":"private reason"},{"kind":"decision","id":"dup"},{"kind":"approval","approval_id":"protected","call_id":"call"}]}
    );
    const cards = p.rows(p.get(try f.panel("companion_needs_you"), "cards"));
    try expect(cards.len == 1);
    try eql("protected", p.s(cards[0], "id"));
    try eql("call", p.s(cards[0], "call_id"));
    _ = try f.intent("companion_crew_index_refresh", .{});
    _ = try f.reply("companion.crew.list",
        \\{"crew":[{"companion_id":"cmp_a","workspace_id":"ws","thread_id":"child","status":"blocked","attention":true}]}
    );
    const row = p.rows(p.get(try f.panel("companion_crew_index"), "crew"))[0];
    try eql("blocked", p.s(row, "status"));
    try eql("Blocked", p.s(row, "status_label"));
    try eql("", p.s(row, "attention"));
    try expect(!p.yes(p.get(row, "needs_you")));
    _ = try f.intent("companion_crew_refresh", .{ .workspace_id = "verde-companions", .thread_id = "ta" });
    _ = try f.reply("chat.links.list",
        \\{"links":[{"workspace_id":"ws","local_thread_id":"child","status":"blocked","summary":"private reason"}]}
    );
    const link = p.rows(p.get(p.get(try f.view(), "crew"), "links"))[0];
    try eql("blocked", p.s(link, "status"));
    try eql("Blocked", p.s(link, "status_label"));
    try expect(!p.yes(p.get(link, "needs_you")));
    try eql("", p.s(link, "summary"));
    _ = try f.intent("companion_activity_refresh", .{ .id = "cmp_a" });
    _ = try f.reply("companion.activity.list",
        \\{"events":[{"kind":"crew_result","ts_ms":10,"thread_id":"child","summary":"private blocker","outcome":"blocked"},{"kind":"crew_result","ts_ms":9,"thread_id":"child","summary":"private failure","outcome":"failed"}]}
    );
    const events = p.rows(p.get(try f.panel("companion_activity"), "events"));
    try expect(events.len == 2 and p.num(p.get(events[1], "ts_ms")).? == 9);
    for (events) |event| {
        try eql("Crew update", p.s(event, "summary"));
        try eql("", p.s(event, "thread_id"));
        try eql("", p.s(event, "outcome"));
    }
}

test "CrewSummary counts, avatar ring, and label formatting use middle dot without em-dashes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const cases = [_]struct {
        working: u32,
        blocked: u32,
        needs_you: u32,
        done: u32,
        ring: companion.AvatarRing,
        label: []const u8,
    }{
        .{ .working = 0, .blocked = 0, .needs_you = 0, .done = 0, .ring = .none, .label = "" },
        .{ .working = 0, .blocked = 0, .needs_you = 0, .done = 3, .ring = .none, .label = "" },
        .{ .working = 1, .blocked = 0, .needs_you = 0, .done = 0, .ring = .working, .label = "1 crew working" },
        .{ .working = 4, .blocked = 0, .needs_you = 0, .done = 1, .ring = .working, .label = "4 crews working" },
        .{ .working = 2, .blocked = 1, .needs_you = 0, .done = 0, .ring = .working, .label = "3 crews working" },
        .{ .working = 0, .blocked = 1, .needs_you = 0, .done = 0, .ring = .working, .label = "1 crew working" },
        .{ .working = 0, .blocked = 0, .needs_you = 1, .done = 0, .ring = .needs_you, .label = "1 crew needs you" },
        .{ .working = 0, .blocked = 0, .needs_you = 2, .done = 1, .ring = .needs_you, .label = "2 crews need you" },
        .{ .working = 4, .blocked = 0, .needs_you = 1, .done = 0, .ring = .needs_you, .label = "4 crews working \u{00B7} 1 needs you" },
        .{ .working = 1, .blocked = 0, .needs_you = 2, .done = 0, .ring = .needs_you, .label = "1 crew working \u{00B7} 2 need you" },
        .{ .working = 0, .blocked = 1, .needs_you = 1, .done = 0, .ring = .needs_you, .label = "1 crew working \u{00B7} 1 needs you" },
    };

    for (cases) |tc| {
        var summary: companion.CrewSummary = .{
            .working_count = tc.working,
            .blocked_count = tc.blocked,
            .needs_you_count = tc.needs_you,
            .done_count = tc.done,
        };
        try companion.finalizeCrewSummary(a, &summary);
        try expect(summary.active_count == tc.working + tc.blocked + tc.needs_you);
        try expect(summary.avatar_ring == tc.ring);
        try eql(tc.label, summary.label);
        try expect(std.mem.indexOf(u8, summary.label, "\u{2014}") == null);
    }
}

test "companion crew auto-loads on load and active switch, projects links, and refreshes via journal without timers" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    // Loading companion list automatically fetches chat.links.list once for the active companion (cmp_a -> ta).
    try expect(f.pending("chat.links.list") == 1);
    const auto_params = try f.params("chat.links.list");
    try eql("verde-companions", p.s(auto_params, "workspace_id"));
    try eql("ta", p.s(auto_params, "parent_thread_id"));

    // No polling timers are armed for crew visibility.
    for (f.host.state.pending) |pending| try expect(pending.kind != .timer);

    _ = try f.reply("chat.links.list",
        \\{"links":[
        \\ {"link_id":"l-done","workspace_id":"ws1","local_thread_id":"t-done","title":"Done task","provider":"codex","status":"completed","started_at_ms":100,"updated_at_ms":900},
        \\ {"link_id":"l-run","workspace_id":"ws1","local_thread_id":"t-run","title":"Run task","provider":"claude","status":"running","turn_id":"turn-run","created_at_ms":200,"updated_at_ms":500},
        \\ {"link_id":"l-blk","workspace_id":"ws2","local_thread_id":"t-blk","title":"Blocked task","provider":"claude","status":"blocked","summary":"secret","started_at_ms":300,"updated_at_ms":400},
        \\ {"link_id":"l-apr","workspace_id":"ws1","local_thread_id":"t-apr","title":"Approval task","provider":"codex","status":"waiting_approval","turn_id":"turn-apr","started_at_ms":400,"updated_at_ms":300}
        \\]}
    );
    const crew = p.get(try f.view(), "crew");
    try expect(p.yes(p.get(crew, "loaded")));
    const links = p.rows(p.get(crew, "links"));
    try expect(links.len == 4);
    // Sorted: needs_you -> blocked -> running -> done.
    try eql("t-apr", p.s(links[0], "local_thread_id"));
    try eql("Needs you", p.s(links[0], "status_label"));
    try expect(p.yes(p.get(links[0], "needs_you")));
    try expect(p.num(p.get(links[0], "started_at_ms")).? == 400);

    try eql("t-blk", p.s(links[1], "local_thread_id"));
    try eql("blocked", p.s(links[1], "status"));
    try eql("Blocked", p.s(links[1], "status_label"));
    try expect(!p.yes(p.get(links[1], "needs_you")));
    try eql("", p.s(links[1], "summary"));
    try expect(p.num(p.get(links[1], "started_at_ms")).? == 300);

    try eql("t-run", p.s(links[2], "local_thread_id"));
    try eql("Working", p.s(links[2], "status_label"));
    try expect(p.num(p.get(links[2], "started_at_ms")).? == 200);

    try eql("t-done", p.s(links[3], "local_thread_id"));
    try eql("Done", p.s(links[3], "status_label"));

    const summary = p.get(crew, "summary");
    try expect(p.num(p.get(summary, "working_count")).? == 1);
    try expect(p.num(p.get(summary, "blocked_count")).? == 1);
    try expect(p.num(p.get(summary, "needs_you_count")).? == 1);
    try expect(p.num(p.get(summary, "done_count")).? == 1);
    try expect(p.num(p.get(summary, "active_count")).? == 3);
    try eql("needs_you", p.s(summary, "avatar_ring"));
    try eql("2 crews working \u{00B7} 1 needs you", p.s(summary, "label"));

    // Live refresh via sync_delta child chat.turn event matching a crew child (no polling timer).
    {
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        tx.state.sync.nonce = "nonce-1";
        tx.state.sync.cursor = 10;
        tx.state.sync.delta.enabled = true;
        const delta_params = try h.parse(tx.allocator(),
            \\{"result":{"envelope":{"instance_nonce":"nonce-1"},"next_cursor":11,"entries":[{"change_seq":11,"topic":"chat.turn","resource_id":"turn-run","workspace_id":"ws1","store_revision":11}]}}
        );
        try @import("sync_delta.zig").changes(&tx, delta_params);
        try companion.pump(&tx);
        std.testing.allocator.free(try tx.commit(&f.host, std.testing.allocator));
    }
    try expect(f.pending("chat.links.list") == 1);
    for (f.host.state.pending) |pending| try expect(pending.kind != .timer);
    _ = try f.reply("chat.links.list", "{\"links\":[]}");
    const empty_summary = p.get(p.get(try f.view(), "crew"), "summary");
    try eql("none", p.s(empty_summary, "avatar_ring"));
    try eql("", p.s(empty_summary, "label"));

    // Switching active companion automatically fetches crew for the new companion (cmp_b -> tb).
    _ = try f.intent("companion_set_active", .{ .id = "cmp_b" });
    _ = try f.reply("companion.set_active", "{\"revision\":10,\"active_id\":\"cmp_b\"}");
    try expect(f.pending("chat.links.list") == 1);
    const switched_params = try f.params("chat.links.list");
    try eql("verde-companions", p.s(switched_params, "workspace_id"));
    try eql("tb", p.s(switched_params, "parent_thread_id"));
    for (f.host.state.pending) |pending| try expect(pending.kind != .timer);
}

test "companion_crew_index projects provider, started_at_ms, and per-companion summaries with avatar ring" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    _ = try f.reply("chat.links.list", "{\"links\":[]}");

    _ = try f.intent("companion_crew_index_refresh", .{});
    _ = try f.reply("companion.crew.list",
        \\{"crew":[
        \\ {"companion_id":"cmp_b","workspace_id":"ws2","thread_id":"b1","title":"Build","provider":"codex","status":"completed","created_at_ms":100,"updated_at_ms":200},
        \\ {"companion_id":"cmp_a","workspace_id":"ws1","thread_id":"a1","title":"Audit","provider":"claude","status":"running","attention":"running","created_at_ms":300,"updated_at_ms":400},
        \\ {"companion_id":"cmp_a","workspace_id":"ws1","thread_id":"a2","title":"Deploy","provider":"codex","status":"waiting_approval","attention":"approval","started_at_ms":350,"updated_at_ms":450}
        \\]}
    );

    const index = try f.panel("companion_crew_index");
    const crew = p.rows(p.get(index, "crew"));
    try expect(crew.len == 3);
    try eql("codex", p.s(crew[0], "provider"));
    try expect(p.num(p.get(crew[0], "started_at_ms")).? == 100);
    try eql("Done", p.s(crew[0], "status_label"));
    try expect(!p.yes(p.get(crew[0], "needs_you")));

    try eql("claude", p.s(crew[1], "provider"));
    try expect(p.num(p.get(crew[1], "started_at_ms")).? == 300);
    try eql("Working", p.s(crew[1], "status_label"));
    try expect(!p.yes(p.get(crew[1], "needs_you")));

    try eql("codex", p.s(crew[2], "provider"));
    try expect(p.num(p.get(crew[2], "started_at_ms")).? == 350);
    try eql("Needs you", p.s(crew[2], "status_label"));
    try expect(p.yes(p.get(crew[2], "needs_you")));

    const summaries = p.rows(p.get(index, "summaries"));
    try expect(summaries.len == 2);
    // Sorted by companion_id: cmp_a then cmp_b.
    try eql("cmp_a", p.s(summaries[0], "companion_id"));
    const sa = p.get(summaries[0], "summary");
    try expect(p.num(p.get(sa, "working_count")).? == 1);
    try expect(p.num(p.get(sa, "needs_you_count")).? == 1);
    try expect(p.num(p.get(sa, "active_count")).? == 2);
    try eql("needs_you", p.s(sa, "avatar_ring"));
    try eql("1 crew working \u{00B7} 1 needs you", p.s(sa, "label"));

    try eql("cmp_b", p.s(summaries[1], "companion_id"));
    const sb = p.get(summaries[1], "summary");
    try expect(p.num(p.get(sb, "done_count")).? == 1);
    try expect(p.num(p.get(sb, "active_count")).? == 0);
    try eql("none", p.s(sb, "avatar_ring"));
    try eql("", p.s(sb, "label"));

    // Child chat.thread change journal entry refreshes companion_crew_index too.
    {
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        tx.state.sync.nonce = "nonce-1";
        tx.state.sync.cursor = 20;
        tx.state.sync.delta.enabled = true;
        const delta_params = try h.parse(tx.allocator(),
            \\{"result":{"envelope":{"instance_nonce":"nonce-1"},"next_cursor":21,"entries":[{"change_seq":21,"topic":"chat.thread","resource_id":"a1","workspace_id":"ws1","store_revision":21}]}}
        );
        try @import("sync_delta.zig").changes(&tx, delta_params);
        try companion.pump(&tx);
        std.testing.allocator.free(try tx.commit(&f.host, std.testing.allocator));
    }
    try expect(f.pending("companion.crew.list") == 1);
    for (f.host.state.pending) |pending| try expect(pending.kind != .timer);
}

// ---- Skills ----

const skills_reply = "{\"skills\":[{\"name\":\"deploy\",\"description\":\"Ship it\",\"path\":\"/h/skills/deploy/SKILL.md\",\"legacy\":false,\"other_files\":2,\"fingerprint\":\"f1\",\"problem\":null},{\"name\":\"old\",\"legacy\":true,\"fingerprint\":null,\"problem\":\"too_large\"},{\"description\":\"no name\"}],\"total\":70}";
const deploy_reply = "{\"name\":\"deploy\",\"path\":\"/h/skills/deploy/SKILL.md\",\"legacy\":false,\"content\":\"v1\",\"fingerprint\":\"f1\"}";

fn setSkillsCapability(f: *Fixture, supported: bool) !void {
    var tx = try h.Transaction.init(&f.host);
    defer tx.deinit();
    tx.state.rpc.runtime_capabilities = if (supported) &.{"companion.skills.v1"} else &.{};
    std.testing.allocator.free(try tx.commit(&f.host, std.testing.allocator));
}

fn withSkills() !Fixture {
    var f = try Fixture.init(all_scopes);
    errdefer f.deinit();
    try setSkillsCapability(&f, true);
    try loadedR2(&f);
    _ = try f.intent("companion_skills_refresh", .{ .id = "cmp_a" });
    _ = try f.reply("companion.skill.list", skills_reply);
    return f;
}

fn openDeploy(f: *Fixture) !void {
    _ = try f.intent("companion_skill_open", .{ .id = "cmp_a", .name = "deploy" });
    _ = try f.reply("companion.skill.read", deploy_reply);
}

fn expectOpened(f: *Fixture, content: []const u8, fingerprint: []const u8) !void {
    const opened = p.get(try f.panel("companion_skills"), "opened");
    try eql(content, p.s(opened, "content"));
    try eql(fingerprint, p.s(opened, "fingerprint"));
}

test "skills on a host without the capability are unsupported and send nothing" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    const events = [_][]const u8{
        try f.intent("companion_skills_refresh", .{ .id = "cmp_a" }),
        try f.intent("companion_skill_open", .{ .id = "cmp_a", .name = "deploy" }),
        try f.intent("companion_skill_write", .{ .id = "cmp_a", .name = "deploy", .content = "x" }),
        try f.intent("companion_skill_remove", .{ .id = "cmp_a", .name = "deploy" }),
    };
    for (events) |id| try eql("unsupported", (try f.receipt(id)).@"error".?.code);
    try f.topic();
    for ([_][]const u8{ "list", "read", "write", "remove" }) |name| {
        try expect(f.pending(try std.fmt.allocPrint(f.a(), "companion.skill.{s}", .{name})) == 0);
    }
    const view = try f.panel("companion_skills");
    try expect(!p.yes(p.get(view, "supported")) and !p.yes(p.get(view, "loaded")));
    // Companions themselves still work there.
    try expect(p.yes(p.get(try f.view(), "supported")));
    try setSkillsCapability(&f, true);
    try expect(p.yes(p.get(try f.panel("companion_skills"), "supported")));
}

test "skills list, open, save and remove" {
    var f = try withSkills();
    defer f.deinit();
    var view = try f.panel("companion_skills");
    try expect(p.yes(p.get(view, "loaded")) and p.yes(p.get(view, "supported")));
    try eql("cmp_a", p.s(view, "companion_id"));
    const rows = p.rows(p.get(view, "skills"));
    try expect(rows.len == 2 and p.num(p.get(view, "total")).? == 70);
    try eql("f1", p.s(rows[0], "fingerprint"));
    try expect(p.num(p.get(rows[0], "other_files")).? == 2 and p.get(rows[0], "problem") == .null);
    try expect(p.get(rows[1], "fingerprint") == .null and p.yes(p.get(rows[1], "legacy")));
    try eql("too_large", p.s(rows[1], "problem"));
    try expect(p.get(view, "opened") == .null);

    const open = try f.intent("companion_skill_open", .{ .id = "cmp_a", .name = "deploy" });
    try expect(p.yes(p.get(p.get(try f.panel("companion_skills"), "opened"), "loading")));
    try eql("deploy", p.s(try f.params("companion.skill.read"), "name"));
    _ = try f.reply("companion.skill.read", deploy_reply);
    try eql("succeeded", (try f.receipt(open)).state);
    try expectOpened(&f, "v1", "f1");

    // Local checks first, then a save on the opened version.
    try eql("skill_name_invalid", (try f.receipt(try f.intent("companion_skill_open", .{ .id = "cmp_a", .name = "../x" }))).@"error".?.code);
    const big = try f.a().alloc(u8, @import("companion_panels.zig").MAX_SKILL_CONTENT + 1);
    @memset(big, 'x');
    try eql("skill_too_large", (try f.receipt(try f.intent("companion_skill_write", .{ .id = "cmp_a", .name = "deploy", .content = big }))).@"error".?.code);
    try expect(f.pending("companion.skill.write") == 0);
    const save = try f.intent("companion_skill_write", .{ .id = "cmp_a", .name = "deploy", .content = "v2", .expected_fingerprint = "f1" });
    const sent = try f.params("companion.skill.write");
    try eql("cmp_a", p.s(sent, "id"));
    try eql("v2", p.s(sent, "content"));
    try eql("f1", p.s(sent, "expected_fingerprint"));
    try expectOpened(&f, "v1", "f1");
    _ = try f.reply("companion.skill.write", "{\"revision\":12,\"name\":\"deploy\",\"fingerprint\":\"f2\"}");
    try eql("succeeded", (try f.receipt(save)).state);
    try expectOpened(&f, "v2", "f2");
    try expect(f.pending("companion.skill.list") == 1);
    _ = try f.reply("companion.skill.list", skills_reply);

    // Removing closes the open skill; one already gone counts as removed.
    const remove = try f.intent("companion_skill_remove", .{ .id = "cmp_a", .name = "deploy" });
    try eql("deploy", p.s(try f.params("companion.skill.remove"), "name"));
    _ = try f.reply("companion.skill.remove", "{\"revision\":13,\"name\":\"deploy\",\"legacy_remains\":false}");
    try eql("succeeded", (try f.receipt(remove)).state);
    view = try f.panel("companion_skills");
    try expect(p.get(view, "opened") == .null);
    try expect(f.pending("companion.skill.list") == 1);
    const again = try f.intent("companion_skill_remove", .{ .id = "cmp_a", .name = "deploy" });
    _ = try f.fail("companion.skill.remove", "skill_not_found");
    try eql("succeeded", (try f.receipt(again)).state);
    // Neither touched the companion itself.
    try expect((try f.companions()).len == 2);
}

test "a skill changed on the host never replaces the open copy by itself" {
    var f = try withSkills();
    defer f.deinit();
    try openDeploy(&f);
    // The change re-reads the list only; its new fingerprint is the hint.
    try f.topic();
    try expect(f.pending("companion.skill.list") == 1 and f.pending("companion.skill.read") == 0);
    _ = try f.reply("companion.skill.list", "{\"skills\":[{\"name\":\"deploy\",\"fingerprint\":\"f9\"}],\"total\":1}");
    try expectOpened(&f, "v1", "f1");
    try eql("f9", p.s(p.rows(p.get(try f.panel("companion_skills"), "skills"))[0], "fingerprint"));
    // Gone from the host: still there to copy from.
    try f.topic();
    _ = try f.reply("companion.skill.list", "{\"skills\":[],\"total\":0}");
    try expectOpened(&f, "v1", "f1");

    // Saving on the old version conflicts and keeps the user's base.
    const save = try f.intent("companion_skill_write", .{ .id = "cmp_a", .name = "deploy", .content = "mine", .expected_fingerprint = "f1" });
    _ = try f.fail("companion.skill.write", "skill_conflict");
    const refused = (try f.receipt(save)).@"error".?;
    try eql("skill_conflict", refused.code);
    try expect(std.mem.indexOf(u8, refused.message, "host text") == null and std.mem.indexOf(u8, refused.message, "Reload") != null);
    try expectOpened(&f, "v1", "f1");
    try expect(f.pending("companion.skill.list") == 1);

    // Opening it again is the reload; a failed one keeps the text.
    _ = try f.intent("companion_skill_open", .{ .id = "cmp_a", .name = "deploy" });
    try expectOpened(&f, "v1", "f1");
    _ = try f.fail("companion.skill.read", "skill_not_found");
    try expectOpened(&f, "v1", "f1");
    try eql("skill_not_found", p.s(p.get(p.get(try f.panel("companion_skills"), "opened"), "error"), "code"));
    _ = try f.intent("companion_skill_open", .{ .id = "cmp_a", .name = "deploy" });
    // A save that lands while a reload runs leaves the open copy to the reload.
    _ = try f.intent("companion_skill_write", .{ .id = "cmp_a", .name = "deploy", .content = "forced" });
    try expect(p.get(try f.params("companion.skill.write"), "expected_fingerprint") == .null);
    _ = try f.reply("companion.skill.write", "{\"revision\":14,\"name\":\"deploy\",\"fingerprint\":\"f3\"}");
    try expectOpened(&f, "v1", "f1");
    _ = try f.reply("companion.skill.read", "{\"name\":\"deploy\",\"content\":\"forced\",\"fingerprint\":\"f3\"}");
    try expectOpened(&f, "forced", "f3");
    try expect(p.get(p.get(try f.panel("companion_skills"), "opened"), "error") == .null);
}

test "late skill replies never replace the companion or skill on screen" {
    var f = try withSkills();
    defer f.deinit();
    // Another skill was opened before the first one arrived.
    const first = try f.intent("companion_skill_open", .{ .id = "cmp_a", .name = "deploy" });
    const late_skill = try f.find("companion.skill.read");
    _ = try f.intent("companion_skill_open", .{ .id = "cmp_a", .name = "old" });
    try eql("succeeded", (try f.receipt(first)).state);
    const body = struct {
        fn of(fx: *Fixture, call: rpc.Call, result: []const u8) ![]const u8 {
            return std.fmt.allocPrint(fx.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ call.id, result });
        }
    }.of;
    _ = try f.respond(late_skill, try body(&f, late_skill, deploy_reply));
    var opened = p.get(try f.panel("companion_skills"), "opened");
    try eql("old", p.s(opened, "name"));
    try eql("", p.s(opened, "content"));
    try expect(p.yes(p.get(opened, "loading")));

    // Another companion was chosen while its list, skill and save were on their way.
    _ = try f.intent("companion_skills_refresh", .{ .id = "cmp_a" });
    const late_list = try f.find("companion.skill.list");
    const late_open = try f.find("companion.skill.read");
    const save = try f.intent("companion_skill_write", .{ .id = "cmp_a", .name = "old", .content = "mine" });
    _ = try f.intent("companion_skill_open", .{ .id = "cmp_b", .name = "old" });
    try expect(f.pending("companion.skill.read") == 2);
    _ = try f.respond(late_list, try body(&f, late_list, skills_reply));
    try eql("companion.skill.read", late_open.method);
    _ = try f.respond(late_open, try body(&f, late_open, deploy_reply));
    _ = try f.reply("companion.skill.write", "{\"revision\":15,\"name\":\"old\",\"fingerprint\":\"f5\"}");
    try eql("succeeded", (try f.receipt(save)).state);
    const view = try f.panel("companion_skills");
    try eql("cmp_b", p.s(view, "companion_id"));
    try expect(!p.yes(p.get(view, "loaded")) and p.rows(p.get(view, "skills")).len == 0);
    opened = p.get(view, "opened");
    try eql("old", p.s(opened, "name"));
    try eql("", p.s(opened, "content"));
}

/// The open companion's chat was just switched to Supervised.
fn switched(f: *Fixture) !void {
    try loaded(f);
    var tx = try h.Transaction.init(&f.host);
    defer tx.deinit();
    tx.state.chat.threads = try tx.allocator().dupe(@import("chat.zig").Thread, &.{.{ .workspace_id = "verde-companions", .id = "tb", .cwd = "", .loaded = true, .saved = .{ .supervise = true, .selection = .{ .access = "supervised" } }, .metadata = .{ .local_thread_id = "tb", .title = "Companion", .access_mode = "full_access" } }});
    f.a().free(try tx.commit(&f.host, f.a()));
}

test "New conversation waits for a switch to Supervised, and says so when the host refused it" {
    for ([_]bool{ true, false }) |saved| {
        var f = try Fixture.init(all_scopes);
        defer f.deinit();
        try switched(&f);
        const id = try f.intent("companion_new_conversation", .{ .id = "cmp_b" });
        // Neither twice, nor past it with a question.
        try eql("busy", (try f.receipt(try f.intent("companion_new_conversation", .{ .id = "cmp_b" }))).@"error".?.code);
        try eql("busy", (try f.receipt(try f.intent("companion_ask", .{ .id = "cmp_b", .text = "status?" }))).@"error".?.code);
        _ = try f.reply("daemon.client.register", "{\"client_id\":\"client\"}");
        _ = try f.reply("core.snapshot", "{\"store_revision\":4,\"snapshot\":{\"workspaces\":[{\"workspace_id\":\"verde-companions\",\"threads\":[{\"local_thread_id\":\"tb\",\"title\":\"Companion\",\"access_mode\":\"full_access\"}]}]}}");
        try eql("supervised", p.s(p.get(try f.params("chat.thread.upsert"), "thread"), "access_mode"));
        try expect(f.pending("companion.new_conversation") == 0 and f.pending("companion.ask") == 0);
        if (saved) {
            _ = try f.reply("chat.thread.upsert", "{\"store_revision\":5}");
            try expect(f.pending("companion.new_conversation") == 1);
        } else {
            _ = try f.fail("chat.thread.upsert", "invalid_params");
            try expect(f.pending("companion.new_conversation") == 0);
            try eql("Couldn't switch to Supervised, so this chat still has Full access.", (try f.receipt(id)).@"error".?.message);
        }
    }
}

test "New conversation doesn't start long after the tap, or before the phone knows of a waiting switch" {
    {
        var f = try Fixture.init(all_scopes);
        defer f.deinit();
        try switched(&f);
        const id = try f.intent("companion_new_conversation", .{ .id = "cmp_b" });
        f.now += 16_000;
        _ = try f.event("timer_fired", .{ .timer_id = "unrelated", .generation = "0" });
        try eql("busy", (try f.receipt(id)).@"error".?.code);
    }
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loaded(&f);
    f.host.state.chat_index.loaded = false;
    _ = try f.intent("companion_new_conversation", .{ .id = "cmp_b" });
    try expect(f.pending("companion.new_conversation") == 0);
    const read = for (f.host.state.pending) |pending| {
        if (h.eq(pending.id, f.host.state.chat_index.load_id.?)) break pending;
    } else return error.MissingStorage;
    _ = try f.event("secure_store_value", .{ .effect_id = read.id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{read.generation}), .key = read.key, .value_base64 = @as(?[]const u8, null), .@"error" = @as(?u8, null) });
    _ = try f.event("timer_fired", .{ .timer_id = "unrelated", .generation = "0" });
    try expect(f.pending("companion.new_conversation") == 1);
}

// ---- Shared files ----

const files_scopes: []const []const u8 = &.{ "chat:read", "chat:write", "repository:read" };

fn setFilesCapability(f: *Fixture, supported: bool) !void {
    var tx = try h.Transaction.init(&f.host);
    defer tx.deinit();
    tx.state.rpc.runtime_capabilities = if (supported) &.{"companion.files.v1"} else &.{};
    std.testing.allocator.free(try tx.commit(&f.host, std.testing.allocator));
}

fn withFiles() !Fixture {
    var f = try Fixture.init(files_scopes);
    errdefer f.deinit();
    try setFilesCapability(&f, true);
    try loadedR2(&f);
    return f;
}

/// A page of minimal rows `<prefix><from>`..`<prefix><to-1>`.
fn filesPage(f: *Fixture, prefix: []const u8, from: usize, to: usize, cursor: ?[]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(f.a(), "{\"files\":[");
    for (from..to) |i| try out.appendSlice(f.a(), try std.fmt.allocPrint(f.a(), "{s}{{\"key\":\"{s}{d}\",\"kind\":\"path\",\"name\":\"{s}{d}.md\",\"state\":\"available\"}}", .{ if (i == from) "" else ",", prefix, i, prefix, i }));
    try out.appendSlice(f.a(), "],\"next_cursor\":");
    try out.appendSlice(f.a(), if (cursor) |text| try std.fmt.allocPrint(f.a(), "\"{s}\"}}", .{text}) else "null}");
    return out.items;
}

fn expectFiles(f: *Fixture, keys: []const []const u8, has_more: bool) !V {
    const view = try f.panel("companion_files");
    const rows = p.rows(p.get(view, "files"));
    try expect(rows.len == keys.len);
    for (rows, keys) |row, key| try eql(key, p.s(row, "key"));
    try expect(p.yes(p.get(view, "has_more")) == has_more);
    return view;
}

test "files: first page, later pages, no duplicates across pages" {
    var f = try withFiles();
    defer f.deinit();
    const first = try f.intent("companion_files_refresh", .{ .id = "cmp_a", .shared_by = "" });
    try eql("pending", (try f.receipt(first)).state);
    var params = try f.params("companion.file.list");
    try eql("cmp_a", p.s(params, "id"));
    try expect(p.num(p.get(params, "limit")).? == 40 and params.object.get("shared_by") == null and params.object.get("cursor") == null);
    var view = try f.panel("companion_files");
    try expect(p.yes(p.get(view, "loading")) and !p.yes(p.get(view, "loaded")) and !p.yes(p.get(view, "loading_more")));
    // Asking again, or for more, while the first page is on its way sends nothing.
    _ = try f.intent("companion_files_refresh", .{ .id = "cmp_a", .shared_by = "" });
    _ = try f.intent("companion_files_more", .{ .id = "cmp_a" });
    try expect(f.pending("companion.file.list") == 1);
    _ = try f.reply("companion.file.list",
        \\{"files":[
        \\ {"key":"/w/a.md","kind":"path","name":"a.md","path":"/w/a.md","mime":"text/markdown","size":12,"shared_by":"companion","sender_name":"","shared_at_ms":90,"earlier":false,"workspace_id":"w","local_thread_id":"t","message_id":"m1","image_index":null,"attachment_id":"","state":"available"},
        \\ {"key":"m0#1","kind":"image","name":"b.png","path":"","mime":"image/png","size":null,"shared_by":"other","sender_name":"Wren","shared_at_ms":null,"earlier":true,"workspace_id":"w","local_thread_id":"t0","message_id":"m0","image_index":1,"attachment_id":"","state":"missing"},
        \\ {"key":"","name":"no key"},{"key":"nameless"}],"next_cursor":"c1"}
    );
    try eql("succeeded", (try f.receipt(first)).state);
    view = try expectFiles(&f, &.{ "/w/a.md", "m0#1" }, true);
    try expect(p.yes(p.get(view, "loaded")) and p.yes(p.get(view, "supported")) and !p.yes(p.get(view, "loading")));
    const rows = p.rows(p.get(view, "files"));
    try expect(p.num(p.get(rows[0], "size")).? == 12 and p.num(p.get(rows[0], "shared_at_ms")).? == 90 and p.get(rows[0], "image_index") == .null);
    try expect(p.get(rows[1], "size") == .null and p.get(rows[1], "shared_at_ms") == .null and p.yes(p.get(rows[1], "earlier")) and p.num(p.get(rows[1], "image_index")).? == 1);
    try eql("Wren", p.s(rows[1], "sender_name"));

    _ = try f.intent("companion_files_more", .{ .id = "cmp_a" });
    _ = try f.intent("companion_files_more", .{ .id = "cmp_a" });
    try expect(f.pending("companion.file.list") == 1);
    params = try f.params("companion.file.list");
    try eql("c1", p.s(params, "cursor"));
    view = try expectFiles(&f, &.{ "/w/a.md", "m0#1" }, true);
    try expect(p.yes(p.get(view, "loading_more")) and !p.yes(p.get(view, "loading")));
    _ = try f.reply("companion.file.list", "{\"files\":[{\"key\":\"/w/a.md\",\"name\":\"a.md\"},{\"key\":\"/w/c.md\",\"name\":\"c.md\"},{\"key\":\"/w/c.md\",\"name\":\"c.md\"}],\"next_cursor\":\"c2\"}");
    view = try expectFiles(&f, &.{ "/w/a.md", "m0#1", "/w/c.md" }, true);
    try expect(!p.yes(p.get(view, "loading_more")));
    // A page that adds nothing still leads to the next one.
    _ = try f.intent("companion_files_more", .{ .id = "cmp_a" });
    _ = try f.reply("companion.file.list", "{\"files\":[],\"next_cursor\":\"c3\"}");
    _ = try expectFiles(&f, &.{ "/w/a.md", "m0#1", "/w/c.md" }, true);
    // The last page; asking for more then sends nothing.
    _ = try f.intent("companion_files_more", .{ .id = "cmp_a" });
    try eql("c3", p.s(try f.params("companion.file.list"), "cursor"));
    _ = try f.reply("companion.file.list", "{\"files\":[],\"next_cursor\":null}");
    _ = try expectFiles(&f, &.{ "/w/a.md", "m0#1", "/w/c.md" }, false);
    const done = try f.intent("companion_files_more", .{ .id = "cmp_a" });
    try eql("succeeded", (try f.receipt(done)).state);
    // Refreshing keeps the rows until the reply; a companions change doesn't refresh.
    try f.topic();
    try expect(f.pending("companion.file.list") == 0);
    _ = try f.intent("companion_files_refresh", .{ .id = "cmp_a", .shared_by = "" });
    _ = try expectFiles(&f, &.{ "/w/a.md", "m0#1", "/w/c.md" }, false);
    _ = try f.reply("companion.file.list", try filesPage(&f, "n", 0, 2, null));
    _ = try expectFiles(&f, &.{ "n0", "n1" }, false);
}

test "files: a cursor that does not advance ends the list" {
    var f = try withFiles();
    defer f.deinit();
    _ = try f.intent("companion_files_refresh", .{ .id = "cmp_a" });
    _ = try f.reply("companion.file.list", try filesPage(&f, "a", 0, 1, "same"));
    _ = try f.intent("companion_files_more", .{ .id = "cmp_a" });
    _ = try f.reply("companion.file.list", try filesPage(&f, "a", 0, 1, "same"));
    _ = try expectFiles(&f, &.{"a0"}, false);
}

test "files: late replies for another filter, companion or page are dropped" {
    var f = try withFiles();
    defer f.deinit();
    const body = struct {
        fn of(fx: *Fixture, call: rpc.Call, result: []const u8) ![]const u8 {
            return std.fmt.allocPrint(fx.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ call.id, result });
        }
    }.of;
    _ = try f.intent("companion_files_refresh", .{ .id = "cmp_a", .shared_by = "" });
    _ = try f.reply("companion.file.list", try filesPage(&f, "a", 0, 2, "c1"));
    // The filter changes while the first filter's next page loads.
    const more = try f.intent("companion_files_more", .{ .id = "cmp_a" });
    const late_more = try f.find("companion.file.list");
    const user = try f.intent("companion_files_refresh", .{ .id = "cmp_a", .shared_by = "user" });
    try eql("succeeded", (try f.receipt(more)).state);
    var view = try expectFiles(&f, &.{}, false);
    try eql("user", p.s(view, "shared_by"));
    try expect(p.yes(p.get(view, "loading")) and !p.yes(p.get(view, "loading_more")) and !p.yes(p.get(view, "loaded")));
    _ = try f.respond(late_more, try body(&f, late_more, try filesPage(&f, "late", 0, 1, "x")));
    _ = try expectFiles(&f, &.{}, false);
    try eql("pending", (try f.receipt(user)).state);
    try eql("user", p.s(try f.params("companion.file.list"), "shared_by"));
    // Then another companion is opened.
    const late_user = try f.find("companion.file.list");
    _ = try f.intent("companion_files_refresh", .{ .id = "cmp_b", .shared_by = "companion" });
    _ = try f.respond(late_user, try body(&f, late_user, try filesPage(&f, "late", 0, 1, "x")));
    view = try expectFiles(&f, &.{}, false);
    try eql("cmp_b", p.s(view, "companion_id"));
    try expect(p.yes(p.get(view, "loading")));
    _ = try f.reply("companion.file.list", try filesPage(&f, "b", 0, 1, "c9"));
    _ = try expectFiles(&f, &.{"b0"}, true);
    // More for a companion no longer shown sends nothing.
    _ = try f.intent("companion_files_more", .{ .id = "cmp_a" });
    try expect(f.pending("companion.file.list") == 0);
    // A refresh overtakes a later page of the same list.
    _ = try f.intent("companion_files_more", .{ .id = "cmp_b" });
    const late_page = try f.find("companion.file.list");
    _ = try f.intent("companion_files_refresh", .{ .id = "cmp_b", .shared_by = "companion" });
    _ = try f.respond(late_page, try body(&f, late_page, try filesPage(&f, "late", 0, 1, null)));
    view = try expectFiles(&f, &.{"b0"}, true);
    try expect(p.yes(p.get(view, "loading")) and !p.yes(p.get(view, "loading_more")));
    _ = try f.reply("companion.file.list", try filesPage(&f, "new", 0, 1, null));
    _ = try expectFiles(&f, &.{"new0"}, false);
}

test "files need the capability, the scope and a known filter" {
    var f = try withFiles();
    defer f.deinit();
    try eql("invalid_params", (try f.receipt(try f.intent("companion_files_refresh", .{ .id = "cmp_a", .shared_by = "other" }))).@"error".?.code);
    try setFilesCapability(&f, false);
    for ([_][]const u8{ "companion_files_refresh", "companion_files_more" }) |tag| {
        const err = (try f.receipt(try f.intent(tag, .{ .id = "cmp_a" }))).@"error".?;
        try eql("unsupported", err.code);
        try eql("Update Verde on this machine to see shared files.", err.message);
    }
    try expect(f.pending("companion.file.list") == 0);
    try expect(!p.yes(p.get(try f.panel("companion_files"), "supported")));
    // Companions themselves still work there.
    try expect(p.yes(p.get(try f.view(), "supported")));

    var narrow = try Fixture.init(all_scopes);
    defer narrow.deinit();
    try setFilesCapability(&narrow, true);
    try loadedR2(&narrow);
    try eql("insufficient_scope", (try narrow.receipt(try narrow.intent("companion_files_refresh", .{ .id = "cmp_a" }))).@"error".?.code);
    try expect(narrow.pending("companion.file.list") == 0);
    try eql("insufficient_scope", p.s(p.get(try narrow.panel("companion_files"), "error"), "code"));
}

test "files: a failed page keeps the rows and can be retried" {
    var f = try withFiles();
    defer f.deinit();
    const first = try f.intent("companion_files_refresh", .{ .id = "cmp_a" });
    _ = try f.fail("companion.file.list", "not_found");
    try eql("failed", (try f.receipt(first)).state);
    var view = try expectFiles(&f, &.{}, false);
    try eql("not_found", p.s(p.get(view, "error"), "code"));
    try expect(!p.yes(p.get(view, "loaded")) and !p.yes(p.get(view, "loading")));
    // The error goes away as soon as the retry starts.
    _ = try f.intent("companion_files_refresh", .{ .id = "cmp_a" });
    try expect(p.get(try f.panel("companion_files"), "error") == .null);
    _ = try f.reply("companion.file.list", try filesPage(&f, "a", 0, 2, "c1"));
    _ = try f.intent("companion_files_more", .{ .id = "cmp_a" });
    _ = try f.fail("companion.file.list", "store_busy");
    view = try expectFiles(&f, &.{ "a0", "a1" }, true);
    try eql("The host couldn't list shared files.", p.s(p.get(view, "error"), "message"));
    try expect(p.yes(p.get(view, "loaded")) and !p.yes(p.get(view, "loading_more")));
    _ = try f.intent("companion_files_more", .{ .id = "cmp_a" });
    try eql("c1", p.s(try f.params("companion.file.list"), "cursor"));
    _ = try f.reply("companion.file.list", try filesPage(&f, "a", 2, 3, null));
    view = try expectFiles(&f, &.{ "a0", "a1", "a2" }, false);
    try expect(p.get(view, "error") == .null);
    // An unreadable reply is an error too, and says nothing about companions as a whole.
    _ = try f.intent("companion_files_refresh", .{ .id = "cmp_a" });
    _ = try f.reply("companion.file.list", "{}");
    try eql("invalid_response", p.s(p.get(try f.panel("companion_files"), "error"), "code"));
    _ = try f.intent("companion_files_refresh", .{ .id = "cmp_a" });
    _ = try f.fail("companion.file.list", "method_not_found");
    try expect(p.yes(p.get(try f.view(), "supported")));
}

test "files stop at 1000 rows" {
    var f = try withFiles();
    defer f.deinit();
    _ = try f.intent("companion_files_refresh", .{ .id = "cmp_a" });
    _ = try f.reply("companion.file.list", try filesPage(&f, "a", 0, 990, "c1"));
    _ = try f.intent("companion_files_more", .{ .id = "cmp_a" });
    _ = try f.reply("companion.file.list", try filesPage(&f, "b", 0, 40, "c2"));
    const view = try f.panel("companion_files");
    const rows = p.rows(p.get(view, "files"));
    try expect(rows.len == @import("companion_panels.zig").MAX_FILES);
    try eql("b9", p.s(rows[999], "key"));
    try expect(!p.yes(p.get(view, "has_more")));
}

// ---- Needs-you counts ----

test "companions and needs-you carry open question counts, or none on an older host" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    for (try f.companions()) |row| try expect(p.num(p.get(row, "questions_open")).? == 0);
    _ = try f.intent("companion_needs_you_refresh", .{});
    _ = try f.reply("companion.needs_you.list", "{\"cards\":[]}");
    try expect(p.get(try f.panel("companion_needs_you"), "counts") == .null);

    _ = try f.intent("companion_refresh", .{});
    _ = try f.reply("companion.list", "{\"revision\":20,\"companions\":[{\"id\":\"cmp_a\",\"name\":\"Moss\",\"needs_you\":1,\"questions_open\":3},{\"id\":\"cmp_b\",\"name\":\"Wren\",\"questions_open\":-1}]}");
    const rows = try f.companions();
    try expect(p.num(p.get(rows[0], "questions_open")).? == 3 and p.num(p.get(rows[0], "needs_you")).? == 1);
    try expect(p.num(p.get(rows[1], "questions_open")).? == 0);
    _ = try f.intent("companion_needs_you_refresh", .{});
    _ = try f.reply("companion.needs_you.list", "{\"cards\":[],\"counts\":{\"approvals\":1,\"requests\":2,\"decisions\":3,\"questions\":4,\"total\":10,\"later\":9}}");
    const counts = p.get(try f.panel("companion_needs_you"), "counts");
    inline for (.{ "approvals", "requests", "decisions", "questions", "total" }, .{ 1, 2, 3, 4, 10 }) |name, n| try expect(p.num(p.get(counts, name)).? == n);
}

// ---- "Let <companion> decide" ----

const delegation_list =
    \\{"items":[
    \\ {"id":"dlg_1","companion_id":"cmp_a","runtime_id":"","workspace_id":"ws1","workspace_label":"Shovel Builder","decision_type":"gameplay-defaults","label":"gameplay defaults","enabled":true,"revision":3,"source_decision_id":"dec_1","created_at_ms":10,"updated_at_ms":12},
    \\ {"id":"dlg_2","companion_id":"cmp_a","runtime_id":"rt9","workspace_id":"ws2","decision_type":"ui-copy","label":"ui copy","enabled":false,"revision":1,"created_at_ms":20,"updated_at_ms":20,"future":1},
    \\ {"label":"no id"}]}
;

fn delegating(f: *Fixture, yes: bool) !void {
    var tx = try h.Transaction.init(&f.host);
    defer tx.deinit();
    tx.state.rpc.runtime_capabilities = if (yes) &.{"companion.delegation.v1"} else &.{};
    std.testing.allocator.free(try tx.commit(&f.host, std.testing.allocator));
}

fn withDelegations() !Fixture {
    var f = try Fixture.init(all_scopes);
    errdefer f.deinit();
    try delegating(&f, true);
    try loadedR2(&f);
    _ = try f.intent("companion_delegations", .{ .companion_id = "cmp_a" });
    _ = try f.reply("companion.delegation.list", delegation_list);
    return f;
}

fn delegationsOf(f: *Fixture) ![]const V {
    return p.rows(p.get(try f.panel("companion_delegations"), "items"));
}

test "delegation preferences load per companion or for all and re-read on a companions change" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try delegating(&f, true);
    try loadedR2(&f);
    const id = try f.intent("companion_delegations", .{ .companion_id = "cmp_a" });
    try eql("cmp_a", p.s(try f.params("companion.delegation.list"), "companion_id"));
    _ = try f.intent("companion_delegations", .{ .companion_id = "cmp_a" });
    try expect(f.pending("companion.delegation.list") == 1);
    _ = try f.reply("companion.delegation.list", delegation_list);
    try eql("succeeded", (try f.receipt(id)).state);
    const view = try f.panel("companion_delegations");
    try expect(p.yes(p.get(view, "loaded")) and p.yes(p.get(view, "supported")) and !p.yes(p.get(view, "loading")));
    const rows = try delegationsOf(&f);
    try expect(rows.len == 2);
    try eql("Shovel Builder", p.s(rows[0], "workspace_label"));
    try eql("dec_1", p.s(rows[0], "source_decision_id"));
    try expect(p.yes(p.get(rows[0], "enabled")) and !p.yes(p.get(rows[1], "enabled")));
    try eql("rt9", p.s(rows[1], "runtime_id"));
    // The log was never opened, so a change re-reads only the preferences.
    try f.topic();
    try expect(f.pending("companion.delegation.list") == 1 and f.pending("companion.decision.audit.list") == 0);
    // Everyone's: the one companion's rows leave the screen first.
    _ = try f.intent("companion_delegations", .{});
    try expect((try delegationsOf(&f)).len == 0);
    try expect(p.get(try f.params("companion.delegation.list"), "companion_id") == .null or f.pending("companion.delegation.list") == 2);
}

test "delegation preferences are checked, shown at once, confirmed and rolled back" {
    var f = try withDelegations();
    defer f.deinit();
    const Bad = struct { []const u8, []const u8, []const u8 };
    for ([_]Bad{ .{ "", "ui-copy", "scope_required" }, .{ "ws1", "ui", "invalid_decision_type" }, .{ "ws1", "UI copy", "invalid_decision_type" }, .{ "ws1", "ui--copy", "invalid_decision_type" }, .{ "ws1", "ui-", "invalid_decision_type" } }) |bad| {
        const id = try f.intent("companion_delegation_upsert", .{ .companion_id = "cmp_a", .workspace_id = bad[0], .decision_type = bad[1] });
        try eql(bad[2], (try f.receipt(id)).@"error".?.code);
    }
    try eql("invalid_params", (try f.receipt(try f.intent("companion_delegation_upsert", .{ .companion_id = "cmp_a", .workspace_id = "ws1", .decision_type = "ui-copy", .label = "two\nlines" }))).@"error".?.code);
    try eql("not_found", (try f.receipt(try f.intent("companion_delegation_upsert", .{ .companion_id = "cmp_zz", .workspace_id = "ws1", .decision_type = "ui-copy" }))).@"error".?.code);
    try eql("not_found", (try f.receipt(try f.intent("companion_delegation_upsert", .{ .companion_id = "cmp_a", .id = "dlg_9", .workspace_id = "ws1", .decision_type = "ui-copy" }))).@"error".?.code);
    try expect(f.pending("companion.delegation.upsert") == 0);

    // Adding.
    const add = try f.intent("companion_delegation_upsert", .{ .companion_id = "cmp_a", .workspace_id = "ws3", .decision_type = "level-names" });
    var sent = try f.params("companion.delegation.upsert");
    try eql("level-names", p.s(sent, "decision_type"));
    try expect(p.get(sent, "id") == .null and p.get(sent, "revision") == .null and p.get(sent, "label") == .null and p.get(sent, "enabled") == .null);
    var rows = try delegationsOf(&f);
    try expect(rows.len == 3 and p.yes(p.get(rows[2], "pending")));
    try eql(p.s(rows[2], "id"), p.str(p.rows(p.get(try f.panel("companion_delegations"), "busy_ids"))[0]));
    _ = try f.reply("companion.delegation.upsert", "{\"item\":{\"id\":\"dlg_3\",\"companion_id\":\"cmp_a\",\"workspace_id\":\"ws3\",\"decision_type\":\"level-names\",\"label\":\"level names\",\"enabled\":true,\"revision\":1}}");
    try eql("succeeded", (try f.receipt(add)).state);
    rows = try delegationsOf(&f);
    try expect(rows.len == 3 and !p.yes(p.get(rows[2], "pending")));
    try eql("dlg_3", p.s(rows[2], "id"));

    // Switching off names the revision that was on screen, and nothing else overtakes it.
    const off = try f.intent("companion_delegation_upsert", .{ .companion_id = "cmp_a", .id = "dlg_1", .workspace_id = "ws1", .decision_type = "gameplay-defaults", .enabled = false });
    sent = try f.params("companion.delegation.upsert");
    try expect(p.num(p.get(sent, "revision")).? == 3 and p.get(sent, "enabled") == .bool);
    rows = try delegationsOf(&f);
    try expect(!p.yes(p.get(rows[0], "enabled")));
    try eql("Shovel Builder", p.s(rows[0], "workspace_label"));
    try eql("busy", (try f.receipt(try f.intent("companion_delegation_upsert", .{ .companion_id = "cmp_a", .id = "dlg_1", .workspace_id = "ws1", .decision_type = "gameplay-defaults", .enabled = true }))).@"error".?.code);
    _ = try f.fail("companion.delegation.upsert", "conflict");
    try eql("conflict", (try f.receipt(off)).@"error".?.code);
    try expect(p.yes(p.get((try delegationsOf(&f))[0], "enabled")));
    // It changed elsewhere, so the list is read again.
    try expect(f.pending("companion.delegation.list") == 1);
    _ = try f.reply("companion.delegation.list", delegation_list);

    for ([_][]const u8{ "invalid_decision_type", "scope_required" }) |code| {
        const refused = try f.intent("companion_delegation_upsert", .{ .companion_id = "cmp_a", .workspace_id = "ws1", .decision_type = "release-notes" });
        _ = try f.fail("companion.delegation.upsert", code);
        try eql(code, (try f.receipt(refused)).@"error".?.code);
        try expect(!h.eq("host text", (try f.receipt(refused)).@"error".?.message));
        try expect((try delegationsOf(&f)).len == 2);
        _ = try f.reply("companion.delegation.list", delegation_list);
    }
}

test "removing a delegation preference rolls back on failure and tolerates one already gone" {
    var f = try withDelegations();
    defer f.deinit();
    const del = try f.intent("companion_delegation_delete", .{ .companion_id = "cmp_a", .id = "dlg_1" });
    try eql("dlg_1", p.s(try f.params("companion.delegation.delete"), "id"));
    try expect((try delegationsOf(&f)).len == 1);
    _ = try f.fail("companion.delegation.delete", "internal");
    try eql("failed", (try f.receipt(del)).state);
    try expect((try delegationsOf(&f)).len == 2);
    // A read that started before the removal doesn't bring it back.
    const gone = try f.intent("companion_delegation_delete", .{ .companion_id = "cmp_a", .id = "dlg_1" });
    _ = try f.reply("companion.delegation.list", delegation_list);
    try expect((try delegationsOf(&f)).len == 1);
    _ = try f.reply("companion.delegation.delete", "{\"deleted\":false}");
    try eql("succeeded", (try f.receipt(gone)).state);
    try expect((try delegationsOf(&f)).len == 1);
}

fn auditPage(f: *Fixture, from: usize, count: usize, more: bool) ![]const u8 {
    var items: std.ArrayList(V) = .empty;
    for (0..count) |i| {
        const n = from - i;
        try items.append(f.a(), try h.parse(f.a(), try h.encode(f.a(), .{ .id = try f.a().print("aud_{d}", .{n}), .companion_id = "cmp_a", .event = "decided_autonomy", .title = "Pick a name", .summary = "Short one", .created_at_ms = n })));
    }
    return h.encode(f.a(), .{ .items = items.items, .has_more = more });
}

test "the decision log pages without gaps and keeps older pages on a re-read" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try delegating(&f, true);
    try loadedR2(&f);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_decision_audit", .{ .limit = 101 }))).@"error".?.code);
    try eql("invalid_params", (try f.receipt(try f.intent("companion_decision_audit", .{ .before_ms = 5 }))).@"error".?.code);
    const first = try f.intent("companion_decision_audit", .{ .companion_id = "cmp_a", .limit = 3 });
    try expect(p.num(p.get(try f.params("companion.decision.audit.list"), "limit")).? == 3);
    _ = try f.reply("companion.decision.audit.list", try auditPage(&f, 20, 3, true));
    try eql("succeeded", (try f.receipt(first)).state);
    var view = try f.panel("companion_decision_audit");
    try expect(p.yes(p.get(view, "has_more")) and p.yes(p.get(view, "supported")));
    try eql("Short one", p.s(p.rows(p.get(view, "items"))[0], "summary"));
    // A page that doesn't follow what is shown would leave a gap.
    try eql("invalid_params", (try f.receipt(try f.intent("companion_decision_audit", .{ .companion_id = "cmp_a", .before_ms = 11, .before_id = "aud_11" }))).@"error".?.code);
    _ = try f.intent("companion_decision_audit", .{ .companion_id = "cmp_a", .before_ms = 18, .before_id = "aud_18", .limit = 3 });
    const sent = try f.params("companion.decision.audit.list");
    try eql("aud_18", p.s(sent, "before_id"));
    try expect(p.num(p.get(sent, "before_ms")).? == 18);
    _ = try f.reply("companion.decision.audit.list", try auditPage(&f, 17, 3, false));
    view = try f.panel("companion_decision_audit");
    try expect(p.rows(p.get(view, "items")).len == 6 and !p.yes(p.get(view, "has_more")));
    // Two new decisions: they come first and the older page stays, still complete.
    try f.topic();
    _ = try f.reply("companion.decision.audit.list", try auditPage(&f, 22, 4, true));
    view = try f.panel("companion_decision_audit");
    const items = p.rows(p.get(view, "items"));
    try expect(items.len == 8 and !p.yes(p.get(view, "has_more")));
    for (items, 0..) |item, i| try expect(p.num(p.get(item, "created_at_ms")).? == 22 - @as(i64, @intCast(i)));
    // Too many new ones to join up: start over rather than hide a gap.
    try f.topic();
    _ = try f.reply("companion.decision.audit.list", try auditPage(&f, 90, 4, true));
    view = try f.panel("companion_decision_audit");
    try expect(p.rows(p.get(view, "items")).len == 4 and p.yes(p.get(view, "has_more")));
}

test "a host without delegation preferences gets no request and says so" {
    var f = try Fixture.init(all_scopes);
    defer f.deinit();
    try loadedR2(&f);
    const intents = .{
        .{ "companion_delegations", .{ .companion_id = "cmp_a" } },
        .{ "companion_delegation_upsert", .{ .companion_id = "cmp_a", .workspace_id = "ws1", .decision_type = "ui-copy" } },
        .{ "companion_delegation_delete", .{ .companion_id = "cmp_a", .id = "dlg_1" } },
        .{ "companion_decision_audit", .{ .companion_id = "cmp_a" } },
    };
    inline for (intents) |item| {
        const err = (try f.receipt(try f.intent(item[0], item[1]))).@"error".?;
        try eql("unsupported", err.code);
    }
    for (f.host.state.rpc.calls) |call| try expect(std.mem.find(u8, call.method, "delegation") == null and std.mem.find(u8, call.method, "audit") == null);
    for ([_][]const u8{ "companion_delegations", "companion_decision_audit" }) |selector| {
        const view = try f.panel(selector);
        try expect(!p.yes(p.get(view, "supported")) and !p.yes(p.get(view, "loaded")));
        try expect(p.yes(p.get(try f.view(), "supported")));
    }
    // A host that names the capability but answers otherwise ends up the same.
    try delegating(&f, true);
    try expect(p.yes(p.get(try f.panel("companion_delegations"), "supported")));
    const id = try f.intent("companion_delegations", .{});
    _ = try f.fail("companion.delegation.list", "method_not_found");
    try eql("unsupported", (try f.receipt(id)).@"error".?.code);
    try expect(!p.yes(p.get(try f.panel("companion_delegations"), "supported")));
    try expect(p.yes(p.get(try f.view(), "supported")));
}

test "a phone that may only read or do supervised work can't let companions decide" {
    var f = try Fixture.init(&.{"chat:read"});
    defer f.deinit();
    try delegating(&f, true);
    try eql("insufficient_scope", (try f.receipt(try f.intent("companion_delegation_delete", .{ .companion_id = "cmp_a", .id = "dlg_1" }))).@"error".?.code);
    var g = try withDelegations();
    defer g.deinit();
    g.host.state.device = .{ .device_id = "fixture", .supervised_only = true };
    try eql("insufficient_scope", (try g.receipt(try g.intent("companion_delegation_upsert", .{ .companion_id = "cmp_a", .workspace_id = "ws1", .decision_type = "level-names" }))).@"error".?.code);
    // Taking authority away stays possible.
    try eql("pending", (try g.receipt(try g.intent("companion_delegation_delete", .{ .companion_id = "cmp_a", .id = "dlg_1" }))).state);
}
