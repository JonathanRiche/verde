//! D-10 management harness: thread/workspace intents against scripted daemon replies.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const chat = @import("chat.zig");
const manage = @import("manage.zig");
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const V = std.json.Value;
const config =
    \\{"api_version":1,"host_id":"manage","label":"Manage","https_url":"https://host.example","wss_url":"wss://host.example/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":7}
;
const snapshot =
    \\{"store_revision":5,"snapshot":{"workspaces":[
    \\ {"workspace_id":"ws-1","label":"One","path":"/home/u/src/one","provider":"claude","archived":false,"terminal_layout_json":"{\"keep\":true}","threads":[]},
    \\ {"workspace_id":"ws-closed","label":"Old","path":"/srv/old","archived":true,"threads":[]}
    \\]}}
;
const all_scopes: []const []const u8 = &.{ "chat:read", "chat:write", "runtime:read", "repository:read", "repository:write" };

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    host: h.Host,
    serial: u64 = 1,
    now: i64 = 1,

    fn init(scopes: []const []const u8, capabilities: []const []const u8) !Fixture {
        return initWith(scopes, capabilities, snapshot);
    }
    fn initWith(scopes: []const []const u8, capabilities: []const []const u8, snapshot_json: []const u8) !Fixture {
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
        tx.state.rpc.runtime_capabilities = capabilities;
        tx.state.sync.snapshot = try h.parse(tx.allocator(), snapshot_json);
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
    fn value(f: *Fixture, item: anytype) !V {
        return h.parseLimit(f.a(), try h.encode(f.a(), item), h.MAX_HTTP_INPUT);
    }
    fn event(f: *Fixture, tag: []const u8, payload: anytype) !V {
        var v = try f.value(payload);
        if (v != .object) v = .{ .object = .empty };
        try v.object.put(f.a(), "type", .{ .string = tag });
        try v.object.put(f.a(), "api_version", .{ .integer = 1 });
        try v.object.put(f.a(), "now_ms", .{ .integer = f.now });
        try v.object.put(f.a(), "wall_time_ms", .{ .integer = 1790363191000 + f.now });
        return h.parseLimit(f.a(), try f.host.handle(try h.encode(f.a(), v), f.a()), h.MAX_HTTP_INPUT);
    }
    /// Returns the intent ID it used.
    fn intent(f: *Fixture, tag: []const u8, payload: anytype) ![]const u8 {
        var v = try f.value(payload);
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
    /// Management calls first: a success also queues sync's own snapshot.
    fn find(f: *Fixture, method: []const u8) !rpc.Call {
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method) and call.intent_id != null and h.eq(call.intent_id.?, "@manage")) return call;
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method)) return call;
        return error.MissingRequest;
    }
    fn params(f: *Fixture, method: []const u8) !V {
        const call = try f.find(method);
        const bytes = try @import("auth.zig").decode64(f.a(), call.body_base64);
        return p.get(try h.parse(f.a(), bytes), "params");
    }
    fn respond(f: *Fixture, call: rpc.Call, body: []const u8) !void {
        _ = try f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = 200, .headers = .{}, .body_base64 = try rpc.encodeBase64(f.a(), body), .@"error" = @as(?u8, null) });
    }
    fn reply(f: *Fixture, method: []const u8, result: anytype) !void {
        const call = try f.find(method);
        try f.respond(call, try h.encode(f.a(), .{ .jsonrpc = "2.0", .id = call.id, .result = result }));
    }
    fn replyJson(f: *Fixture, method: []const u8, result: []const u8) !void {
        const call = try f.find(method);
        try f.respond(call, try std.fmt.allocPrint(f.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ call.id, result }));
    }
    fn reject(f: *Fixture, method: []const u8, code: []const u8, data: anytype) !void {
        const call = try f.find(method);
        try f.respond(call, try h.encode(f.a(), .{ .jsonrpc = "2.0", .id = call.id, .@"error" = .{ .code = code, .message = "rejected", .data = data } }));
    }
    fn view(f: *Fixture) !V {
        const q = try h.parse(f.a(), try f.host.query("manage", f.a()));
        try expect(p.get(q, "error") == .null);
        return p.get(q, "data");
    }
    fn job(f: *Fixture, id: []const u8) !V {
        for (p.rows(p.get(try f.view(), "operations"))) |row| if (h.eq(p.s(row, "intent_id"), id)) return row;
        return error.MissingJob;
    }
    fn receipt(f: *Fixture, id: []const u8) !h.Operation {
        for (f.host.state.receipts) |r| if (h.eq(r.operation.intent_id, id)) return r.operation;
        return error.MissingReceipt;
    }
    fn expectFailed(f: *Fixture, id: []const u8, code: []const u8) !void {
        const j = try f.job(id);
        try eql("failed", p.s(j, "state"));
        try eql(code, p.s(p.get(j, "error"), "code"));
        const r = try f.receipt(id);
        try eql("failed", r.state);
        try eql(code, r.@"error".?.code);
    }
};

test "thread_create registers once, upserts a local draft thread and opens before sync lists it" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    const id = try f.intent("thread_create", .{ .workspace_id = "ws-1", .provider = "codex", .model = "gpt-5.5", .effort = "high", .access = null, .speed = null });
    try eql("pending", p.s(try f.job(id), "state"));
    try f.reply("daemon.client.register", .{ .client_id = "client-1" });
    const upsert = try f.params("chat.thread.upsert");
    try eql("ws-1", p.s(upsert, "workspace_id"));
    const thread = p.get(upsert, "thread");
    const thread_id = p.s(thread, "local_thread_id");
    try expect(std.mem.startsWith(u8, thread_id, "web-thread-"));
    try eql("New Chat", p.s(thread, "title"));
    try expect(p.get(thread, "committed") == .bool and !p.get(thread, "committed").bool);
    try eql("local", p.s(thread, "profile_id"));
    try eql("primary", p.s(thread, "repository_id"));
    try eql("codex", p.s(thread, "provider"));
    try eql("gpt-5.5", p.s(thread, "model_ref"));
    try eql("high", p.s(thread, "reasoning_effort"));
    try eql("full_access", p.s(thread, "access_mode"));
    try eql("client-1", p.s(p.get(upsert, "mutation"), "client_id"));
    try expect(std.mem.startsWith(u8, p.s(p.get(upsert, "mutation"), "request_key"), "mobile:"));
    // The daemon never sees the platform intent ID.
    try expect(std.mem.indexOf(u8, p.s(p.get(upsert, "mutation"), "request_key"), id) == null);
    try eql(thread_id, p.s(try f.job(id), "thread_id"));

    try f.reply("chat.thread.upsert", .{ .store_revision = 6, .applied = true });
    try eql("succeeded", p.s(try f.job(id), "state"));
    try eql("succeeded", (try f.receipt(id)).state);
    try expect(f.pending("core.snapshot") == 1);
    // Adopted into chat: the transcript selector resolves and thread_open pages.
    const selector = try chat.selectorFor(f.a(), "thread", "ws-1", thread_id);
    const thread_view = try h.parse(f.a(), try f.host.query(selector, f.a()));
    try eql("New Chat", p.s(p.get(p.get(thread_view, "data"), "thread"), "title"));
    const open = try f.intent("thread_open", .{ .workspace_id = "ws-1", .thread_id = thread_id });
    try expect(f.pending("chat.message.list") == 1);
    try eql("pending", (try f.receipt(open)).state);

    // The registered client is reused.
    const second = try f.intent("thread_create", .{ .workspace_id = "ws-1", .provider = "claude", .model = null, .effort = null, .access = "supervised", .speed = null });
    try expect(f.pending("daemon.client.register") == 0);
    const params = try f.params("chat.thread.upsert");
    try eql("supervised", p.s(p.get(params, "thread"), "access_mode"));
    try expect(!h.eq(p.s(p.get(params, "thread"), "local_thread_id"), thread_id));
    try eql("pending", p.s(try f.job(second), "state"));
}

test "thread_create rejects closed workspaces, bad selections and missing scope locally" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    try f.expectFailed(try f.intent("thread_create", .{ .workspace_id = "ws-closed", .provider = "codex" }), "workspace_archived");
    try f.expectFailed(try f.intent("thread_create", .{ .workspace_id = "missing", .provider = "codex" }), "workspace_unavailable");
    try f.expectFailed(try f.intent("thread_create", .{ .workspace_id = "ws-1", .provider = "nope" }), "invalid_selection");
    try f.expectFailed(try f.intent("thread_create", .{ .workspace_id = "ws-1", .provider = "codex", .model = "not-a-model" }), "invalid_selection");
    try expect(f.host.state.rpc.calls.len == 0);

    var g = try Fixture.init(&.{"chat:read"}, &.{});
    defer g.deinit();
    try g.expectFailed(try g.intent("thread_create", .{ .workspace_id = "ws-1", .provider = "codex" }), "insufficient_scope");
    try g.expectFailed(try g.intent("workspace_close", .{ .workspace_id = "ws-1" }), "insufficient_scope");
    try expect(!p.yes(p.get(try g.view(), "can_manage_workspaces")));
}

test "new_chat_select pre-fills the desktop's new-chat defaults and keeps explicit picks" {
    const configured =
        \\{"store_revision":5,"snapshot":{"workspaces":[
        \\ {"workspace_id":"ws-1","label":"One","path":"/home/u/src/one","provider":"claude","archived":false,"threads":[]}
        \\]},"config":{"chat":{"new_chat_provider":"codex","new_chat_defaults":[
        \\ {"provider":"codex","model":"gpt-5.5","reasoning":"high","fast":true},
        \\ {"provider":"claude","model":"claude-next","reasoning":"low","fast":false}
        \\]}}}
    ;
    var f = try Fixture.initWith(all_scopes, &.{}, configured);
    defer f.deinit();

    // Opening the sheet starts on the configured provider, not the workspace's.
    _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1" });
    try f.replyJson("provider.models.list", "{\"models\":[]}");
    var selection = p.get(p.get(try f.view(), "new_chat"), "selection");
    try eql("codex", p.s(selection, "provider"));
    try eql("gpt-5.5", p.s(selection, "model"));
    try eql("high", p.s(selection, "effort"));
    try eql("on", p.s(selection, "speed"));

    // An explicit "Default" pick on the same provider is not overwritten.
    _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1", .provider = "codex", .model = @as(?[]const u8, null) });
    selection = p.get(p.get(try f.view(), "new_chat"), "selection");
    try expect(p.get(selection, "model") == .null);

    // A remembered model that only the live list has is named from the start.
    _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1", .provider = "claude" });
    selection = p.get(p.get(try f.view(), "new_chat"), "selection");
    try eql("claude-next", p.s(selection, "model"));
    try f.replyJson("provider.models.list", "{\"models\":[{\"model_id\":\"claude-next\",\"model_name\":\"Next\"}]}");
    selection = p.get(p.get(try f.view(), "new_chat"), "selection");
    try eql("claude-next", p.s(selection, "model"));
    try eql("low", p.s(selection, "effort"));
}

test "new_chat_select pre-fills a remembered Claude `default` as the opus row with its effort" {
    const configured =
        \\{"store_revision":5,"snapshot":{"workspaces":[
        \\ {"workspace_id":"ws-1","label":"One","path":"/home/u/src/one","provider":"claude","archived":false,"threads":[]}
        \\]},"config":{"chat":{"new_chat_provider":"claude","new_chat_defaults":[
        \\ {"provider":"claude","model":"default","reasoning":"medium","fast":false}
        \\]}}}
    ;
    var f = try Fixture.initWith(all_scopes, &.{}, configured);
    defer f.deinit();
    _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1" });
    const selection = p.get(p.get(try f.view(), "new_chat"), "selection");
    try eql("opus", p.s(selection, "model"));
    try eql("medium", p.s(selection, "effort"));
}

const remembered_opus_4_6 =
    \\{"store_revision":5,"snapshot":{"workspaces":[
    \\ {"workspace_id":"ws-1","label":"One","path":"/home/u/src/one","provider":"claude","archived":false,"threads":[]}
    \\]},"config":{"chat":{"new_chat_provider":"claude","new_chat_defaults":[
    \\ {"provider":"claude","model":"claude-opus-4-6","reasoning":"max","fast":false}
    \\]}}}
;
const claude_live = "{\"model_id\":\"opus\",\"model_name\":\"Default (Opus 5.6)\",\"claude_effort_values\":[\"low\",\"high\"]}";
const claude_live_4_6 = "{\"models\":[" ++ claude_live ++ ",{\"model_id\":\"claude-opus-4-6\",\"model_name\":\"Opus 4.6\",\"claude_effort_values\":[\"low\",\"high\",\"max\"]}]}";

test "a remembered model is named and sent while the live list is still loading" {
    var f = try Fixture.initWith(all_scopes, &.{}, remembered_opus_4_6);
    defer f.deinit();
    _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1" });
    const early = p.get(try f.view(), "new_chat");
    const selection = p.get(early, "selection");
    try eql("claude-opus-4-6", p.s(selection, "model"));
    try eql("max", p.s(selection, "effort"));
    var listed = false;
    for (p.rows(p.get(p.get(early, "catalogs"), "models"))) |row| if (h.eq(p.s(row, "id"), "claude-opus-4-6")) {
        listed = true;
    };
    try expect(listed);

    // Start chat before the list arrives: the created chat holds the named model.
    _ = try f.intent("thread_create", .{ .workspace_id = "ws-1", .provider = "claude", .model = "claude-opus-4-6", .effort = "max" });
    try f.reply("daemon.client.register", .{ .client_id = "client-1" });
    try eql("claude-opus-4-6", p.s(p.get(try f.params("chat.thread.upsert"), "thread"), "model_ref"));

    try f.replyJson("provider.models.list", claude_live_4_6);
    const after = p.get(p.get(try f.view(), "new_chat"), "selection");
    try eql("claude-opus-4-6", p.s(after, "model"));
    try eql("max", p.s(after, "effort"));
}

test "a late live list never replaces a picked default" {
    for ([_]?[]const u8{ "opus", null }) |picked| {
        var f = try Fixture.initWith(all_scopes, &.{}, remembered_opus_4_6);
        defer f.deinit();
        _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1" });
        _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1", .provider = "claude", .model = picked });
        try f.replyJson("provider.models.list", claude_live_4_6);
        const selection = p.get(p.get(try f.view(), "new_chat"), "selection");
        try eql(picked orelse "", p.s(selection, "model"));
        try expect(p.get(selection, "effort") == .null);
    }
}

test "a remembered model the live list no longer has falls back to the provider default" {
    // Untouched, and with only the effort picked while the list was loading.
    for ([_]?[]const u8{ null, "high" }) |effort| {
        var f = try Fixture.initWith(all_scopes, &.{}, remembered_opus_4_6);
        defer f.deinit();
        _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1" });
        if (effort) |value| _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1", .provider = "claude", .model = "claude-opus-4-6", .effort = value });
        try eql("claude-opus-4-6", p.s(p.get(p.get(try f.view(), "new_chat"), "selection"), "model"));
        try f.replyJson("provider.models.list", "{\"models\":[" ++ claude_live ++ "]}");
        const chat_view = p.get(try f.view(), "new_chat");
        const selection = p.get(chat_view, "selection");
        try expect(p.get(selection, "model") == .null);
        try eql(effort orelse "", p.s(selection, "effort"));
        try expect(p.rows(p.get(p.get(chat_view, "catalogs"), "models")).len == 1);
        try f.expectFailed(try f.intent("thread_create", .{ .workspace_id = "ws-1", .provider = "claude", .model = "claude-opus-4-6" }), "invalid_selection");
    }
}

test "workspace_create asks the host to resolve the folder and adopts the id it returns" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    const id = try f.intent("workspace_create", .{ .path = " /home/u/src/two/ ", .label = null });
    try f.reply("daemon.client.register", .{ .client_id = "client-1" });
    try expect(f.pending("workspace.upsert") == 0);
    const params = try f.params("workspace.create");
    try eql("/home/u/src/two", p.s(params, "path"));
    try eql("", p.s(params, "label"));
    try eql("client-1", p.s(p.get(params, "mutation"), "client_id"));
    try expect(p.s(p.get(params, "mutation"), "request_key").len > 0);
    try expect(p.get(try f.job(id), "workspace_id") == .null);
    // The host canonicalizes (symlinks, duplicate spellings) and names the workspace.
    try f.reply("workspace.create", .{ .workspace_id = "host-ws-2", .path = "/data/src/two", .label = "two", .store_revision = 6 });
    const done = try f.job(id);
    try eql("succeeded", p.s(done, "state"));
    try eql("host-ws-2", p.s(done, "workspace_id"));
    try expect(f.pending("core.snapshot") == 1);

    // A label is forwarded; host errors (a missing folder) fail the operation.
    const missing = try f.intent("workspace_create", .{ .path = "/home/u/typo", .label = "  Mine  " });
    try eql("Mine", p.s(try f.params("workspace.create"), "label"));
    try f.reject("workspace.create", "not_found", null);
    try f.expectFailed(missing, "not_found");
    try expect(p.get(try f.job(missing), "workspace_id") == .null);
    const blank = try f.intent("workspace_create", .{ .path = "/home/u/three" });
    try f.reply("workspace.create", .{ .store_revision = 7 });
    try f.expectFailed(blank, "invalid_workspace");

    // A folder the host already lists is not created again; a closed one reopens.
    const listed = try f.intent("workspace_create", .{ .path = "/home/u/src/one/" });
    try eql("succeeded", p.s(try f.job(listed), "state"));
    try eql("ws-1", p.s(try f.job(listed), "workspace_id"));
    try expect(f.pending("workspace.create") == 0);
    const closed = try f.intent("workspace_create", .{ .path = "/srv/old" });
    try eql("ws-closed", p.s(try f.params("core.snapshot"), "workspace_id"));
    try f.replyJson("core.snapshot", snapshot);
    try expect(p.get(p.get(try f.params("workspace.upsert"), "workspace"), "archived").bool == false);
    try f.reply("workspace.upsert", .{ .store_revision = 8, .applied = true });
    try eql("succeeded", p.s(try f.job(closed), "state"));

    try f.expectFailed(try f.intent("workspace_create", .{ .path = "relative/dir" }), "invalid_path");
    try f.expectFailed(try f.intent("workspace_create", .{ .path = "/home/u/../etc" }), "invalid_path");
    try f.expectFailed(try f.intent("workspace_create", .{ .path = "/home/u/x", .label = "bad\nlabel" }), "invalid_label");
}

test "rename and reopen rewrite full metadata at the read revision and retry conflicts" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    const id = try f.intent("workspace_rename", .{ .workspace_id = "ws-1", .label = "  Renamed  " });
    try f.reply("daemon.client.register", .{ .client_id = "client-1" });
    try eql("ws-1", p.s(try f.params("core.snapshot"), "workspace_id"));
    try f.replyJson("core.snapshot", snapshot);
    var params = try f.params("workspace.upsert");
    try expect(p.uint(p.get(p.get(params, "mutation"), "expected_store_revision")).? == 5);
    const first_key = p.s(p.get(params, "mutation"), "request_key");
    var ws = p.get(params, "workspace");
    try eql("Renamed", p.s(ws, "label"));
    try eql("{\"keep\":true}", p.s(ws, "terminal_layout_json"));
    try eql("/home/u/src/one", p.s(ws, "path"));
    try expect(p.get(ws, "threads") == .null);

    try f.reject("workspace.upsert", "conflict", null);
    try expect(f.pending("core.snapshot") == 1);
    try f.replyJson("core.snapshot", "{\"store_revision\":7,\"workspaces\":[{\"workspace_id\":\"ws-1\",\"label\":\"Theirs\",\"path\":\"/home/u/src/one\"}]}");
    params = try f.params("workspace.upsert");
    try expect(p.uint(p.get(p.get(params, "mutation"), "expected_store_revision")).? == 7);
    try expect(!h.eq(first_key, p.s(p.get(params, "mutation"), "request_key")));
    ws = p.get(params, "workspace");
    try eql("Renamed", p.s(ws, "label"));
    try f.reply("workspace.upsert", .{ .store_revision = 8, .applied = true });
    try eql("succeeded", p.s(try f.job(id), "state"));

    // Persistent conflicts stop after three attempts with a typed error.
    const reopen = try f.intent("workspace_archive", .{ .workspace_id = "ws-closed", .archived = false });
    for (0..3) |_| {
        try f.replyJson("core.snapshot", snapshot);
        try expect(p.get(p.get(try f.params("workspace.upsert"), "workspace"), "archived").bool == false);
        try f.reject("workspace.upsert", "conflict", null);
    }
    try f.expectFailed(reopen, "conflict");
    try expect(f.pending("workspace.upsert") == 0);

    try f.expectFailed(try f.intent("workspace_rename", .{ .workspace_id = "ws-1", .label = "   " }), "invalid_label");
    const gone = try f.intent("workspace_archive", .{ .workspace_id = "missing", .archived = true });
    try f.replyJson("core.snapshot", snapshot);
    try f.expectFailed(gone, "workspace_unavailable");
}

test "links_open sends only the validated slug and returns the daemon's workspace and chat" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    const id = try f.intent("links_open", .{ .slug = "k7m2q9xw4t", .origin = "https://other.invalid" });
    const params = try f.params("links.open");
    try expect(params.object.count() == 1);
    try eql("k7m2q9xw4t", p.s(params, "slug"));
    try expect((try f.find("links.open")).mutation);
    try f.reply("links.open", .{ .workspace_id = "ws-link", .local_thread_id = "new-chat", .path = "/data/link", .url = "https://k7m2q9xw4t.verdeai.link/", .file_count = 6 });
    const job = try f.job(id);
    try eql("succeeded", p.s(job, "state"));
    try eql("ws-link", p.s(job, "workspace_id"));
    try eql("new-chat", p.s(job, "thread_id"));
    try expect(p.get(p.get(job, "opened_link"), "file_count").integer == 6);
    try expect(f.pending("workspace.create") == 0 and f.pending("chat.turn.start") == 0);
}

test "links_open rejects invalid slugs, missing scope and incomplete results" {
    for ([_][]const u8{ "k7m2q9xw4t", "my-portfolio-k3x9q2ab", "a-23456789" }) |slug| try expect(manage.validLinkSlug(slug));
    for ([_][]const u8{ "my-portfolio", "my-portfolio-k3x9q2a0", "My-site-k3x9q2ab", "-site-k3x9q2ab", "my--site-k3x9q2ab", "a.b-k3x9q2ab", "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx-k3x9q2ab" }) |slug| try expect(!manage.validLinkSlug(slug));
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    for ([_][]const u8{ "", "k7m2q9xw4", "k7m2q9xw4tt", "K7m2q9xw4t", "k7m2q9xw4l", "k7m2q9xw41" }) |slug| {
        try f.expectFailed(try f.intent("links_open", .{ .slug = slug }), "invalid_slug");
    }
    try expect(f.pending("links.open") == 0);
    const id = try f.intent("links_open", .{ .slug = "k7m2q9xw4t" });
    try f.reply("links.open", .{ .workspace_id = "missing-chat" });
    try f.expectFailed(id, "invalid_link_result");

    var limited = try Fixture.init(&.{"repository:write"}, &.{});
    defer limited.deinit();
    try limited.expectFailed(try limited.intent("links_open", .{ .slug = "k7m2q9xw4t" }), "insufficient_scope");
    try expect(limited.pending("links.open") == 0);

    var chat_only = try Fixture.init(&.{"chat:write"}, &.{});
    defer chat_only.deinit();
    try chat_only.expectFailed(try chat_only.intent("links_open", .{ .slug = "k7m2q9xw4t" }), "insufficient_scope");
    try expect(chat_only.pending("links.open") == 0);
}

test "links_open gives an update hint for older hosts and preserves daemon messages" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    for ([_][]const u8{ "unknown_method", "method_not_found", "forbidden", "not_found" }) |code| {
        const id = try f.intent("links_open", .{ .slug = "k7m2q9xw4t" });
        try f.reject("links.open", code, null);
        const job = try f.job(id);
        try eql("failed", p.s(job, "state"));
        try eql(if (h.eq(code, "not_found")) "rejected" else "Update Verde on your computer to open links", p.s(p.get(job, "error"), "message"));
    }
}

test "thread_pin toggles pinned state via chat.thread.upsert and retries conflicts" {
    var unsupported = try Fixture.init(&.{"chat:write"}, &.{});
    defer unsupported.deinit();
    const fail_id = try unsupported.intent("thread_pin", .{ .workspace_id = "ws-1", .thread_id = "t-1", .pinned = true });
    try eql("failed", p.s(try unsupported.job(fail_id), "state"));
    try eql("unsupported", p.s(p.get(try unsupported.job(fail_id), "error"), "code"));

    var f = try Fixture.init(&.{"chat:write"}, &.{"chat.pin.v1"});
    defer f.deinit();
    const pin_id = try f.intent("thread_pin", .{ .workspace_id = "ws-1", .thread_id = "t-1", .pinned = true });
    try f.reply("daemon.client.register", .{ .client_id = "c-1" });
    try f.reply("chat.thread.get", .{
        .store_revision = 4,
        .thread = .{
            .local_thread_id = "t-1",
            .title = "Pinned chat",
            .provider = "codex",
            .pinned = false,
            .tui_dock_id = 3,
            .draft_image = .{ .path = "/a.png", .mime = "image/png", .byte_size = 1 },
            .draft_images = .{
                .{ .path = "/a.png", .mime = "image/png", .byte_size = 1 },
                .{ .path = "/b.png", .mime = "image/png", .byte_size = 2 },
            },
            .field_of_a_newer_host = true,
        },
    });
    const upsert1 = try f.params("chat.thread.upsert");
    // The save replaces the row, so the computer's draft goes back with it.
    const saved = p.get(upsert1, "thread");
    try expect(p.num(p.get(saved, "tui_dock_id")) == 3);
    try eql("/a.png", p.s(p.get(saved, "draft_image"), "path"));
    try expect(p.rows(p.get(saved, "draft_images")).len == 2);
    try eql("/b.png", p.s(p.rows(p.get(saved, "draft_images"))[1], "path"));
    try expect(p.yes(p.get(p.get(upsert1, "thread"), "pinned")));
    try expect(p.num(p.get(p.get(upsert1, "thread"), "pinned_at_ms")) != null);
    try f.reject("chat.thread.upsert", "conflict", "stale revision");
    try f.reply("chat.thread.get", .{
        .store_revision = 5,
        .thread = .{ .local_thread_id = "t-1", .title = "Pinned chat", .provider = "codex", .pinned = false },
    });
    try f.reply("chat.thread.upsert", .{ .store_revision = 6, .applied = true });
    try eql("succeeded", p.s(try f.job(pin_id), "state"));

    const unpin_id = try f.intent("thread_pin", .{ .workspace_id = "ws-1", .thread_id = "t-1", .pinned = false });
    try f.reply("chat.thread.get", .{
        .store_revision = 6,
        .thread = .{ .local_thread_id = "t-1", .title = "Pinned chat", .provider = "codex", .pinned = true, .pinned_at_ms = 1000 },
    });
    const upsert2 = try f.params("chat.thread.upsert");
    // A host that leaves the draft's images out gets none back.
    try expect(p.get(p.get(upsert2, "thread"), "draft_image") == .null);
    try expect(p.rows(p.get(p.get(upsert2, "thread"), "draft_images")).len == 0);
    try expect(!p.yes(p.get(p.get(upsert2, "thread"), "pinned")));
    try expect(p.get(p.get(upsert2, "thread"), "pinned_at_ms") == .null);
    try f.reply("chat.thread.upsert", .{ .store_revision = 7, .applied = true });
    try eql("succeeded", p.s(try f.job(unpin_id), "state"));
}

test "thread_review gates on chat.review.v1 and sends chat.thread.review ack and undo" {
    var unsupported = try Fixture.init(&.{"chat:write"}, &.{});
    defer unsupported.deinit();
    const fail_id = try unsupported.intent("thread_review", .{ .workspace_id = "ws-1", .thread_id = "t-1", .reviewed_at_ms = 5000 });
    try eql("failed", p.s(try unsupported.job(fail_id), "state"));
    try eql("unsupported", p.s(p.get(try unsupported.job(fail_id), "error"), "code"));

    var f = try Fixture.init(&.{"chat:write"}, &.{"chat.review.v1"});
    defer f.deinit();
    const ack_id = try f.intent("thread_review", .{ .workspace_id = "ws-1", .thread_id = "t-1", .reviewed_at_ms = 5000 });
    try f.reply("daemon.client.register", .{ .client_id = "c-1" });
    const req1 = try f.params("chat.thread.review");
    try eql("ws-1", p.s(req1, "workspace_id"));
    try eql("t-1", p.s(req1, "local_thread_id"));
    try expect(p.num(p.get(req1, "reviewed_at_ms")) == 5000);
    try f.reply("chat.thread.review", .{ .store_revision = 8, .applied = true });
    try eql("succeeded", p.s(try f.job(ack_id), "state"));

    const undo_id = try f.intent("thread_review", .{ .workspace_id = "ws-1", .thread_id = "t-1", .reviewed_at_ms = null });
    const req2 = try f.params("chat.thread.review");
    try expect(p.get(req2, "reviewed_at_ms") == .null);
    try f.reply("chat.thread.review", .{ .store_revision = 9, .applied = true });
    try eql("succeeded", p.s(try f.job(undo_id), "state"));
}

fn noWorkspaceId(a: std.mem.Allocator, generation: u8) ![]const u8 {
    var key: [32]u8 = undefined;
    return std.fmt.allocPrint(a, "{x}", .{std.hash.Wyhash.hash(0, p.noWorkspaceKey(&key, generation))});
}

test "No workspace creates the host's managed workspace on first use, then starts the chat in it" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    // The sheet works before the workspace exists; models list from a folder the host knows.
    _ = try f.intent("new_chat_select", .{ .workspace_id = p.NO_WORKSPACE, .provider = "claude" });
    try eql("/home/u/src", p.s(try f.params("provider.models.list"), "project_path"));
    try f.replyJson("provider.models.list", "{\"models\":[]}");
    const sheet = p.get(try f.view(), "new_chat");
    try eql(p.NO_WORKSPACE, p.s(sheet, "workspace_id"));
    try expect(p.yes(p.get(sheet, "can_create")));

    const id = try f.intent("thread_create", .{ .workspace_id = p.NO_WORKSPACE, .provider = "claude" });
    try f.reply("daemon.client.register", .{ .client_id = "client-1" });
    try expect(f.pending("chat.thread.upsert") == 0);
    var create = try f.params("workspace.create");
    try eql("", p.s(create, "path"));
    try eql("No workspace", p.s(create, "label"));
    try eql("verde:no-workspace", p.s(p.get(create, "mutation"), "request_key"));
    // A removed "No workspace" left its key's receipt: the next generation creates a fresh one.
    try f.reject("workspace.create", "conflict", null);
    create = try f.params("workspace.create");
    try eql("verde:no-workspace:1", p.s(p.get(create, "mutation"), "request_key"));
    const created = try noWorkspaceId(f.a(), 1);
    try f.reply("workspace.create", .{ .workspace_id = created, .path = "/data/workspaces/workspace-3", .label = "No workspace", .store_revision = 6 });
    const upsert = try f.params("chat.thread.upsert");
    try eql(created, p.s(upsert, "workspace_id"));
    try eql("primary", p.s(p.get(upsert, "thread"), "repository_id"));
    try eql("pending", p.s(try f.job(id), "state"));
    try f.reply("chat.thread.upsert", .{ .store_revision = 7, .applied = true });
    const done = try f.job(id);
    try eql("succeeded", p.s(done, "state"));
    try eql(created, p.s(done, "workspace_id"));
    try expect(std.mem.startsWith(u8, p.s(done, "thread_id"), "web-thread-"));

    // Without repository:write the workspace cannot be created.
    var g = try Fixture.init(&.{ "chat:read", "chat:write", "runtime:read" }, &.{});
    defer g.deinit();
    try g.expectFailed(try g.intent("thread_create", .{ .workspace_id = p.NO_WORKSPACE, .provider = "codex" }), "insufficient_scope");
    try expect(g.host.state.rpc.calls.len == 0);
}

test "No workspace reuses the listed workspace, reopens a closed one, and is flagged in the workspace list" {
    const listed = comptime std.fmt.comptimePrint("{x}", .{std.hash.Wyhash.hash(0, "verde:no-workspace")});
    const rows =
        \\{"store_revision":5,"snapshot":{"workspaces":[
        \\ {"workspace_id":"ws-1","label":"One","path":"/home/u/src/one","archived":false,"threads":[]},
        \\ {"workspace_id":"
    ++ listed ++
        \\","label":"No workspace","path":"/data/workspaces/workspace-1","archived":
    ;
    const json = rows ++ "false,\"threads\":[]}]}}";
    const closed_json = rows ++ "true,\"threads\":[]}]}}";
    var f = try Fixture.initWith(all_scopes, &.{}, json);
    defer f.deinit();
    var g = try Fixture.initWith(all_scopes, &.{}, closed_json);
    defer g.deinit();
    try expect(p.isNoWorkspace(listed) and !p.isNoWorkspace("ws-1"));

    const workspaces = p.get(p.get(try h.parse(f.a(), try f.host.query("workspaces", f.a())), "data"), "items");
    for (p.rows(workspaces)) |w| try expect(p.yes(p.get(w, "no_workspace")) == h.eq(p.s(w, "workspace_id"), listed));

    const id = try f.intent("thread_create", .{ .workspace_id = p.NO_WORKSPACE, .provider = "codex" });
    try f.reply("daemon.client.register", .{ .client_id = "client-1" });
    try expect(f.pending("workspace.create") == 0);
    try eql(listed, p.s(try f.params("chat.thread.upsert"), "workspace_id"));
    try eql(listed, p.s(try f.job(id), "workspace_id"));

    const reopen = try g.intent("thread_create", .{ .workspace_id = p.NO_WORKSPACE, .provider = "codex" });
    try g.reply("daemon.client.register", .{ .client_id = "client-1" });
    try eql(listed, p.s(try g.params("core.snapshot"), "workspace_id"));
    try g.replyJson("core.snapshot", closed_json);
    const ws_upsert = try g.params("workspace.upsert");
    try expect(p.get(p.get(ws_upsert, "workspace"), "archived").bool == false);
    const ws_key = p.s(p.get(ws_upsert, "mutation"), "request_key");
    try g.reply("workspace.upsert", .{ .store_revision = 6, .applied = true });
    const thread_upsert = try g.params("chat.thread.upsert");
    try eql(listed, p.s(thread_upsert, "workspace_id"));
    try expect(!h.eq(ws_key, p.s(p.get(thread_upsert, "mutation"), "request_key")));
    try g.reply("chat.thread.upsert", .{ .store_revision = 7, .applied = true });
    try eql("succeeded", p.s(try g.job(reopen), "state"));
}

test "a phone paired with Chat access isn't offered what the host refuses it" {
    const chat_scopes: []const []const u8 = &.{ "chat:read", "chat:write", "runtime:read", "repository:read", "device:read" };
    var f = try Fixture.init(chat_scopes, &.{});
    defer f.deinit();
    const pi: struct { workspace_id: []const u8 = "ws-1", provider: []const u8 = "pi" } = .{};
    _ = try f.intent("new_chat_select", pi);
    // Not known yet: everything as before.
    var chat_view = p.get(try f.view(), "new_chat");
    for (p.rows(p.get(chat_view, "providers"))) |row| try expect(p.yes(p.get(row, "enabled")));
    try expect(p.rows(p.get(p.get(chat_view, "catalogs"), "access")).len == 2 and p.yes(p.get(chat_view, "can_create")));

    try f.reply("device.self.get", .{ .device_id = "fixture", .preset = "chat", .max_access_mode = "supervised" });
    chat_view = p.get(try f.view(), "new_chat");
    for (p.rows(p.get(chat_view, "providers"))) |row| {
        const blocked = h.eq(p.s(row, "id"), "pi");
        try expect(p.yes(p.get(row, "enabled")) != blocked);
        if (blocked) try eql("Never asks before it acts", p.s(row, "reason"));
    }
    try expect(!p.yes(p.get(chat_view, "can_create")));
    try eql("agent_not_usable", p.s(p.get(chat_view, "error"), "code"));
    try eql("supervised", p.s(p.get(chat_view, "selection"), "access"));
    const levels = p.rows(p.get(p.get(chat_view, "catalogs"), "access"));
    try expect(levels.len == 1);
    try eql("supervised", p.s(levels[0], "id"));

    // A new chat starts supervised, whatever an older view still had.
    _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1", .provider = "claude" });
    try expect(p.yes(p.get(p.get(try f.view(), "new_chat"), "can_create")));
    _ = try f.intent("thread_create", .{ .workspace_id = "ws-1", .provider = "claude", .access = "full_access" });
    try f.reply("daemon.client.register", .{ .client_id = "client" });
    try eql("supervised", p.s(p.get(try f.params("chat.thread.upsert"), "thread"), "access_mode"));
}

test "a new chat of a phone paired with Chat access doesn't start on an agent that never asks" {
    var f = try Fixture.initWith(all_scopes, &.{},
        \\{"store_revision":5,"config":{"chat":{"new_chat_provider":"pi"}},"snapshot":{"workspaces":[{"workspace_id":"ws-1","label":"One","path":"/one","provider":"pi","archived":false,"threads":[]}]}}
    );
    defer f.deinit();
    _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1" });
    try eql("pi", f.host.state.manage.selection.provider.?);
    f.host.state.manage.chat_workspace = null;
    f.host.state.device = .{ .device_id = "fixture", .supervised_only = true, .was_ready = true };
    _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1" });
    try eql("codex", f.host.state.manage.selection.provider.?);
}

test "what the phone may do is asked at every connection, and is unknown after pairing again" {
    var f = try Fixture.init(&.{ "chat:read", "chat:write", "device:read" }, &.{});
    defer f.deinit();
    const device = h.device;
    _ = try f.event("client_info", .{ .platform = "android", .app_version = "1", .build = "1" });
    // Too busy to answer: asked again later, not at once.
    try f.reject("device.self.get", "store_busy", null);
    try expect(f.pending("device.self.get") == 0);
    f.now += 30_000;
    _ = try f.event("client_info", .{ .platform = "android", .app_version = "1", .build = "1" });
    // Open screens hear of it.
    const call = try f.find("device.self.get");
    const batch = try f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = 200, .headers = .{}, .body_base64 = try rpc.encodeBase64(f.a(), try h.encode(f.a(), .{ .jsonrpc = "2.0", .id = call.id, .result = .{ .device_id = "fixture", .max_access_mode = "supervised" } })), .@"error" = @as(?u8, null) });
    try expect(std.mem.indexOf(u8, try h.encode(f.a(), batch), "\"manage\"") != null);
    try expect(device.limited(&f.host.state) and f.pending("device.self.get") == 0);
    // A failed answer changes nothing, the next one counts.
    for ([_]bool{ true, false }) |fails| {
        f.host.state.rpc.phase = .handshaking;
        _ = try f.event("client_info", .{ .platform = "android", .app_version = "1", .build = "1" });
        f.host.state.rpc.phase = .ready;
        _ = try f.event("client_info", .{ .platform = "android", .app_version = "1", .build = "1" });
        try expect(f.pending("device.self.get") == 1);
        if (fails) try f.reject("device.self.get", "store_busy", null) else try f.reply("device.self.get", .{ .device_id = "fixture", .max_access_mode = "full_access" });
        try expect(device.limited(&f.host.state) == fails);
    }
    f.host.state.device.supervised_only = true;
    try expect(device.limited(&f.host.state));
    f.host.state.auth.credential.?.device_id = "paired again";
    try expect(!device.limited(&f.host.state));
}

test "signing out clears the listed folder, the new-chat choice and the device introduction" {
    var f = try Fixture.init(all_scopes, &.{});
    defer f.deinit();
    // Without a snapshot no stored attention is read, which would hold the sign-out back.
    f.host.state.sync.snapshot = .null;
    f.host.state.manage.directory = .{ .path = "/home/u/private", .supported = true };
    f.host.state.manage.chat_workspace = "ws-1";
    f.host.state.manage.selection = .{ .provider = "claude" };
    f.host.state.peer_intro.status = .{ .intent_id = "status", .runtime_id = "r", .instance_id = "i", .label = "Old computer" };
    _ = try f.intent("forget_host", .{ .host_id = "manage" });
    try eql("signing_out", f.host.state.auth_state);
    try eql("", f.host.state.manage.directory.path);
    try expect(f.host.state.manage.chat_workspace == null);
    try expect(f.host.state.peer_intro.status == null);
}

test "a new chat from the phone follows the host's new_chat_access default" {
    // Host advertises supervised default: Claude starts supervised, Pi stays full_access.
    {
        var f = try Fixture.initWith(all_scopes, &.{},
            \\{"store_revision":5,"config":{"chat":{"new_chat_provider":"claude","new_chat_access":"supervised"}},"snapshot":{"workspaces":[{"workspace_id":"ws-1","label":"One","path":"/one","archived":false,"threads":[]}]}}
        );
        defer f.deinit();

        _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1" });
        try eql("supervised", f.host.state.manage.selection.access.?);
        _ = try f.intent("thread_create", .{ .workspace_id = "ws-1", .provider = "claude" });
        try f.reply("daemon.client.register", .{ .client_id = "client-1" });
        try eql("supervised", p.s(p.get(try f.params("chat.thread.upsert"), "thread"), "access_mode"));
        try f.reply("chat.thread.upsert", .{ .store_revision = 6, .applied = true });

        // Explicit user switch to full_access on the phone is honoured.
        _ = try f.intent("thread_create", .{ .workspace_id = "ws-1", .provider = "claude", .access = "full_access" });
        try eql("full_access", p.s(p.get(try f.params("chat.thread.upsert"), "thread"), "access_mode"));
        try f.reply("chat.thread.upsert", .{ .store_revision = 7, .applied = true });

        // Pi cannot ask first, so it never starts supervised.
        _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1", .provider = "pi" });
        try eql("full_access", f.host.state.manage.selection.access.?);
        _ = try f.intent("thread_create", .{ .workspace_id = "ws-1", .provider = "pi" });
        try eql("full_access", p.s(p.get(try f.params("chat.thread.upsert"), "thread"), "access_mode"));
        try f.reply("chat.thread.upsert", .{ .store_revision = 8, .applied = true });
    }

    // Older host without new_chat_access keeps full_access.
    {
        var f = try Fixture.init(all_scopes, &.{});
        defer f.deinit();
        _ = try f.intent("new_chat_select", .{ .workspace_id = "ws-1", .provider = "claude" });
        try eql("full_access", f.host.state.manage.selection.access.?);
    }
}
