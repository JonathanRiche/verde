//! Workspace explorer fixture harness; no real repositories or network.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const V = std.json.Value;
const config =
    \\{"api_version":1,"host_id":"explore","label":"Explore","https_url":"https://host.example","wss_url":"wss://host.example/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":7}
;
const snapshot =
    \\{"store_revision":5,"snapshot":{"workspaces":[
    \\ {"workspace_id":"ws-1","label":"One","path":"/home/u/src/one","provider":"claude","archived":false,"threads":[{"local_thread_id":"thread","title":"Fixture","provider":"codex"}]}
    \\]}}
;
const read_scopes: []const []const u8 = &.{ "chat:read", "chat:write", "repository:read" };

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
        tx.state.sync.snapshot = try h.parse(tx.allocator(), snapshot);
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
    /// The oldest outstanding call for `method`.
    fn find(f: *Fixture, method: []const u8) !rpc.Call {
        for (f.host.state.rpc.calls) |call| if (h.eq(call.method, method)) return call;
        return error.MissingRequest;
    }
    fn params(f: *Fixture, method: []const u8) !V {
        const call = try f.find(method);
        const bytes = try @import("auth.zig").decode64Limit(f.a(), call.body_base64, h.MAX_HTTP_INPUT);
        return p.get(try h.parseLimit(f.a(), bytes, h.MAX_HTTP_INPUT), "params");
    }
    fn respond(f: *Fixture, call: rpc.Call, body: []const u8) !V {
        return f.event("http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(f.a(), "{d}", .{f.host.state.generation}), .status = 200, .headers = .{}, .body_base64 = try rpc.encodeBase64(f.a(), body), .@"error" = @as(?u8, null) });
    }
    fn replyJson(f: *Fixture, method: []const u8, result: []const u8) !V {
        const call = try f.find(method);
        return f.respond(call, try std.fmt.allocPrint(f.a(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ call.id, result }));
    }
    fn reject(f: *Fixture, method: []const u8, code: []const u8) !V {
        const call = try f.find(method);
        return f.respond(call, try h.encode(f.a(), .{ .jsonrpc = "2.0", .id = call.id, .@"error" = .{ .code = code, .message = "rejected" } }));
    }
    fn query(f: *Fixture, selector: []const u8) !V {
        const q = try h.parseLimit(f.a(), try f.host.query(selector, f.a()), h.MAX_HTTP_INPUT);
        try expect(p.get(q, "error") == .null);
        return p.get(q, "data");
    }
    fn receipt(f: *Fixture, id: []const u8) !h.Operation {
        for (f.host.state.receipts) |r| if (h.eq(r.operation.intent_id, id)) return r.operation;
        return error.MissingReceipt;
    }
};

fn announced(output: V, scope: []const u8) bool {
    for (p.rows(p.get(output, "effects"))) |effect| if (h.eq(p.s(effect, "type"), "state_changed")) {
        for (p.rows(p.get(effect, "scopes"))) |s| if (h.eq(p.str(s), scope)) return true;
    };
    return false;
}

test "file tree lists roots, then folders lazily by root id, hiding .git and coalescing repeats" {
    var f = try Fixture.init(read_scopes);
    defer f.deinit();
    const roots = try f.intent("workspace_files_list", .{ .workspace_id = "ws-1" });
    try eql("pending", (try f.receipt(roots)).state);
    const first = try f.params("workspace.files.list");
    try expect(first.object.get("root") == null and first.object.get("path") == null);
    _ = try f.intent("workspace_files_list", .{ .workspace_id = "ws-1" });
    try expect(f.pending("workspace.files.list") == 1);
    const out = try f.replyJson("workspace.files.list",
        \\{"roots":[{"id":"home","name":"one","path":"/home/u/src/one"},{"id":"verde-cloud","name":"verde-cloud","path":"/home/u/src/verde-cloud"},{"id":"../x","name":"bad"},{"id":"bare"}],"entries":[],"truncated":false}
    );
    try expect(announced(out, "workspace_files:ws-1"));
    try eql("succeeded", (try f.receipt(roots)).state);
    var view = try f.query("workspace_files:ws-1");
    try expect(p.yes(p.get(view, "loaded")));
    const listed = p.rows(p.get(view, "roots"));
    try expect(listed.len == 3);
    try eql("home", p.s(listed[0], "id"));
    try expect(p.yes(p.get(listed[0], "home")) and !p.yes(p.get(listed[1], "home")));
    try eql("bare", p.s(listed[2], "name"));
    try eql("", p.s(listed[2], "path"));

    const dir = try f.intent("workspace_files_list", .{ .workspace_id = "ws-1", .root = "home", .path = "" });
    const params = try f.params("workspace.files.list");
    try eql("home", p.s(params, "root"));
    try eql("", p.s(params, "path"));
    view = try f.query("workspace_files:ws-1");
    try expect(p.yes(p.get(p.rows(p.get(view, "dirs"))[0], "loading")));
    // The same folder in another root is a different directory.
    _ = try f.intent("workspace_files_list", .{ .workspace_id = "ws-1", .root = "home", .path = "" });
    try expect(f.pending("workspace.files.list") == 1);
    _ = try f.replyJson("workspace.files.list",
        \\{"root":"home","path":"","entries":[{"name":".git","path":".git","kind":"directory","size":0,"ignored":false,"symlink":false},{"name":"src","path":"src","kind":"directory","size":0,"ignored":false,"symlink":false},{"name":"zig-out","path":"zig-out","kind":"directory","size":0,"ignored":true,"symlink":false},{"name":"build.zig","path":"build.zig","kind":"file","size":120,"ignored":false,"symlink":false},{"name":"odd","path":"/etc/passwd","kind":"file"},{"name":"up","path":"../up","kind":"file"}],"truncated":true}
    );
    try eql("succeeded", (try f.receipt(dir)).state);
    view = try f.query("workspace_files:ws-1");
    const d = p.rows(p.get(view, "dirs"))[0];
    try eql("home", p.s(d, "root"));
    try expect(!p.yes(p.get(d, "loading")) and p.yes(p.get(d, "loaded")) and p.yes(p.get(d, "truncated")));
    const entries = p.rows(p.get(d, "entries"));
    try expect(entries.len == 3);
    try eql("src", p.s(entries[0], "path"));
    try expect(p.yes(p.get(entries[1], "ignored")));
    try expect(p.uint(p.get(entries[2], "size")).? == 120);

    const other = try f.intent("workspace_files_list", .{ .workspace_id = "ws-1", .root = "verde-cloud", .path = "src/" });
    try eql("verde-cloud", p.s(try f.params("workspace.files.list"), "root"));
    try eql("src", p.s(try f.params("workspace.files.list"), "path"));
    _ = try f.replyJson("workspace.files.list",
        \\{"root":"verde-cloud","path":"src","entries":[{"name":"a.ts","path":"src/a.ts","kind":"file","size":3}],"truncated":false}
    );
    try eql("succeeded", (try f.receipt(other)).state);
    view = try f.query("workspace_files:ws-1");
    try expect(p.rows(p.get(view, "dirs")).len == 2);
    try eql("src/a.ts", p.s(p.rows(p.get(p.rows(p.get(view, "dirs"))[1], "entries"))[0], "path"));

    for ([_][2][]const u8{ .{ "home", "../etc" }, .{ "home", "/home/u/src/one" }, .{ "../x", "" }, .{ "a/b", "" }, .{ "", "" }, .{ "home", "a\\b" } }) |c| {
        const bad = try f.intent("workspace_files_list", .{ .workspace_id = "ws-1", .root = c[0], .path = c[1] });
        try eql("invalid_path", (try f.receipt(bad)).@"error".?.code);
    }
    try expect(f.pending("workspace.files.list") == 0);

    const missing = try f.intent("workspace_files_list", .{ .workspace_id = "ws-1", .root = "home", .path = "gone" });
    _ = try f.reject("workspace.files.list", "not_found");
    try eql("not_found", (try f.receipt(missing)).@"error".?.code);
    view = try f.query("workspace_files:ws-1");
    try eql("not_found", p.s(p.get(p.rows(p.get(view, "dirs"))[2], "error"), "code"));
}

test "file preview reads by root id with transport caps, keeps the newest and closes" {
    var f = try Fixture.init(read_scopes);
    defer f.deinit();
    const first = try f.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = "home", .path = "src/a.zig" });
    const params = try f.params("workspace.files.read");
    try eql("home", p.s(params, "root"));
    try eql("src/a.zig", p.s(params, "path"));
    try expect(p.uint(p.get(params, "max_bytes")).? == 524288);
    try expect(p.uint(p.get(params, "max_image_bytes")).? == 614400);
    const second = try f.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = "verde-cloud", .path = "logo.png" });
    var view = try f.query("workspace_file");
    try eql("logo.png", p.s(view, "path"));
    try expect(p.yes(p.get(view, "loading")));
    _ = try f.replyJson("workspace.files.read",
        \\{"root":"home","path":"src/a.zig","name":"a.zig","size":3,"kind":"text","encoding":"utf8","content":"abc","truncated":false}
    );
    try eql("superseded", (try f.receipt(first)).@"error".?.code);
    const out = try f.replyJson("workspace.files.read",
        \\{"root":"verde-cloud","path":"logo.png","name":"logo.png","size":4,"kind":"image","mime":"image/png","encoding":"base64","content":"iVBORw==","truncated":false}
    );
    try expect(announced(out, "workspace_file"));
    try eql("succeeded", (try f.receipt(second)).state);
    view = try f.query("workspace_file");
    try expect(!p.yes(p.get(view, "loading")));
    try eql("image", p.s(p.get(view, "result"), "kind"));
    try eql("iVBORw==", p.s(p.get(view, "result"), "content"));

    // A reply for a different file is rejected.
    const third = try f.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = "home", .path = "b.md" });
    _ = try f.replyJson("workspace.files.read",
        \\{"root":"home","path":"c.md","kind":"markdown","encoding":"utf8","content":"#"}
    );
    try eql("invalid_response", (try f.receipt(third)).@"error".?.code);

    for ([_][2][]const u8{ .{ "home", "" }, .{ "home", "../x" }, .{ "/home/u", "a" }, .{ "home", "/etc/passwd" } }) |c| {
        const bad = try f.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = c[0], .path = c[1] });
        try eql("invalid_path", (try f.receipt(bad)).@"error".?.code);
    }
    try expect(f.pending("workspace.files.read") == 0);

    _ = try f.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = "home", .path = "late.txt" });
    const close = try f.intent("workspace_preview_close", .{ .workspace_id = "ws-1" });
    try eql("succeeded", (try f.receipt(close)).state);
    view = try f.query("workspace_file");
    try eql("", p.s(view, "path"));
    try expect(p.get(view, "result") == .null);
    // The response still in flight lands nowhere.
    _ = try f.replyJson("workspace.files.read",
        \\{"root":"home","path":"late.txt","kind":"text","encoding":"utf8","content":"late"}
    );
    view = try f.query("workspace_file");
    try expect(p.get(view, "result") == .null);

    var g = try Fixture.init(read_scopes);
    defer g.deinit();
    _ = try g.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = "home", .path = "a" });
    _ = try g.reject("workspace.files.read", "method_not_found");
    try expect(!p.yes(p.get(try g.query("workspace_file"), "supported")));
    const again = try g.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = "home", .path = "a" });
    try eql("unsupported", (try g.receipt(again)).@"error".?.code);
}

test "workspace preview distinguishes a pending handshake from network loss" {
    for ([_]bool{ true, false }) |network| {
        var f = try Fixture.init(read_scopes);
        defer f.deinit();
        f.host.state.rpc.phase = .handshaking;
        f.host.state.network_available = network;
        const id = try f.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = "home", .path = "narration.mp3" });
        const op = try f.receipt(id);
        try eql(if (network) "connecting" else "offline", op.@"error".?.code);
        try expect(op.@"error".?.retryable);
        try expect(f.pending("workspace.files.read") == 0);
    }
}

const write_capabilities: []const []const u8 = &.{ "core.snapshot.v1", "workspace.files.write.v1" };
const hash_a = "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03";
const hash_b = "a948904f2f0f479b8f8197694b30184b0d2ed1c1cd2a1ec0fb85d299a192a447";

test "file preview says whether this device can edit the file" {
    const Case = struct { scopes: []const []const u8, caps: []const []const u8, reply: []const u8, can_edit: bool };
    const text_ok =
        \\{"root":"home","path":"a.zig","name":"a.zig","size":6,"kind":"text","encoding":"utf8","content":"hello\n","truncated":false,"sha256":"5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"}
    ;
    const cases = [_]Case{
        .{ .scopes = read_scopes, .caps = write_capabilities, .reply = text_ok, .can_edit = true },
        // No chat:write, or a host without the write capability.
        .{ .scopes = &.{ "chat:read", "repository:read" }, .caps = write_capabilities, .reply = text_ok, .can_edit = false },
        .{ .scopes = read_scopes, .caps = &.{"core.snapshot.v1"}, .reply = text_ok, .can_edit = false },
        // Truncated, hashless or image results are never editable.
        .{ .scopes = read_scopes, .caps = write_capabilities, .reply =
        \\{"root":"home","path":"a.zig","size":900000,"kind":"text","encoding":"utf8","content":"hel","truncated":true}
        , .can_edit = false },
        .{ .scopes = read_scopes, .caps = write_capabilities, .reply =
        \\{"root":"home","path":"a.zig","size":6,"kind":"text","encoding":"utf8","content":"hello\n","truncated":false}
        , .can_edit = false },
        .{ .scopes = read_scopes, .caps = write_capabilities, .reply =
        \\{"root":"home","path":"a.zig","size":4,"kind":"image","encoding":"base64","content":"iVBORw==","truncated":false,"sha256":"5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"}
        , .can_edit = false },
    };
    for (cases) |c| {
        var f = try Fixture.init(c.scopes);
        defer f.deinit();
        f.host.state.rpc.runtime_capabilities = c.caps;
        _ = try f.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = "home", .path = "a.zig" });
        _ = try f.replyJson("workspace.files.read", c.reply);
        try expect(p.yes(p.get(try f.query("workspace_file"), "can_edit")) == c.can_edit);
    }
}

test "file save sends the base hash and reports the new one" {
    var f = try Fixture.init(read_scopes);
    defer f.deinit();
    f.host.state.rpc.runtime_capabilities = write_capabilities;
    const id = try f.intent("workspace_file_save", .{ .workspace_id = "ws-1", .root = "home", .path = "src/a.zig", .content = "hello\n", .base_sha256 = hash_b });
    try eql("pending", (try f.receipt(id)).state);
    const params = try f.params("workspace.files.write");
    try eql("ws-1", p.s(params, "workspace_id"));
    try eql("home", p.s(params, "root"));
    try eql("src/a.zig", p.s(params, "path"));
    try eql("hello\n", p.s(params, "content"));
    try eql(hash_b, p.s(params, "base_sha256"));
    try expect((try f.find("workspace.files.write")).mutation);
    var view = try f.query("workspace_file_save");
    try expect(p.yes(p.get(view, "saving")));
    const out = try f.replyJson("workspace.files.write",
        \\{"root":"home","path":"src/a.zig","size":6,"sha256":"5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"}
    );
    try expect(announced(out, "workspace_file_save"));
    try eql("succeeded", (try f.receipt(id)).state);
    view = try f.query("workspace_file_save");
    try expect(!p.yes(p.get(view, "saving")));
    try eql(hash_a, p.s(p.get(view, "result"), "sha256"));
    try expect(p.uint(p.get(p.get(view, "result"), "size")).? == 6);

    // The host refuses a stale base: a typed conflict, nothing retried.
    const stale = try f.intent("workspace_file_save", .{ .workspace_id = "ws-1", .root = "home", .path = "src/a.zig", .content = "mine\n", .base_sha256 = hash_b });
    _ = try f.reject("workspace.files.write", "conflict");
    const op = try f.receipt(stale);
    try eql("conflict", op.@"error".?.code);
    try eql("This file changed on the computer.", op.@"error".?.message);
    try eql("conflict", p.s(p.get(try f.query("workspace_file_save"), "error"), "code"));
    try expect(f.pending("workspace.files.write") == 0);
}

test "file save overwrite re-reads the current hash, then saves over it" {
    var f = try Fixture.init(read_scopes);
    defer f.deinit();
    f.host.state.rpc.runtime_capabilities = write_capabilities;
    const id = try f.intent("workspace_file_save", .{ .workspace_id = "ws-1", .root = "home", .path = "a.md", .content = "mine\n", .overwrite = true });
    try expect(f.pending("workspace.files.write") == 0);
    try eql("a.md", p.s(try f.params("workspace.files.read"), "path"));
    // The hash read never touches the preview on screen.
    _ = try f.replyJson("workspace.files.read",
        \\{"root":"home","path":"a.md","size":6,"kind":"markdown","encoding":"utf8","content":"hello\n","truncated":false,"sha256":"5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"}
    );
    try expect(p.get(try f.query("workspace_file"), "result") == .null);
    try eql("pending", (try f.receipt(id)).state);
    const params = try f.params("workspace.files.write");
    try eql(hash_a, p.s(params, "base_sha256"));
    try eql("mine\n", p.s(params, "content"));
    _ = try f.replyJson("workspace.files.write",
        \\{"root":"home","path":"a.md","size":5,"sha256":"a948904f2f0f479b8f8197694b30184b0d2ed1c1cd2a1ec0fb85d299a192a447"}
    );
    try eql("succeeded", (try f.receipt(id)).state);

    // The file became too large (truncated read): nothing is written.
    const big = try f.intent("workspace_file_save", .{ .workspace_id = "ws-1", .root = "home", .path = "a.md", .content = "mine\n", .overwrite = true });
    _ = try f.replyJson("workspace.files.read",
        \\{"root":"home","path":"a.md","size":900000,"kind":"markdown","encoding":"utf8","content":"he","truncated":true}
    );
    try eql("not_editable", (try f.receipt(big)).@"error".?.code);
    try expect(f.pending("workspace.files.write") == 0);
}

test "file save refuses without chat:write, on old hosts and for bad input" {
    var f = try Fixture.init(&.{ "chat:read", "repository:read" });
    defer f.deinit();
    f.host.state.rpc.runtime_capabilities = write_capabilities;
    const denied = try f.intent("workspace_file_save", .{ .workspace_id = "ws-1", .root = "home", .path = "a", .content = "x", .base_sha256 = hash_a });
    try eql("scope_denied", (try f.receipt(denied)).@"error".?.code);

    var g = try Fixture.init(read_scopes);
    defer g.deinit();
    const old = try g.intent("workspace_file_save", .{ .workspace_id = "ws-1", .root = "home", .path = "a", .content = "x", .base_sha256 = hash_a });
    try eql("unsupported", (try g.receipt(old)).@"error".?.code);
    g.host.state.rpc.runtime_capabilities = write_capabilities;
    const Bad = struct { root: []const u8 = "home", path: []const u8 = "a", content: []const u8 = "x", base_sha256: ?[]const u8 = hash_a, code: []const u8 };
    const big = try g.a().alloc(u8, 2 * 1024 * 1024 + 1);
    @memset(big, 'a');
    for ([_]Bad{
        .{ .path = "../a", .code = "invalid_path" },
        .{ .root = "/home/u", .code = "invalid_path" },
        .{ .path = "", .code = "invalid_path" },
        .{ .content = "a\x00b", .code = "not_text" },
        .{ .content = big, .code = "too_large" },
        .{ .base_sha256 = null, .code = "not_editable" },
        .{ .base_sha256 = "ABC", .code = "not_editable" },
    }) |c| {
        const bad = try g.intent("workspace_file_save", .{ .workspace_id = "ws-1", .root = c.root, .path = c.path, .content = c.content, .base_sha256 = c.base_sha256 });
        try eql(c.code, (try g.receipt(bad)).@"error".?.code);
    }
    try expect(g.pending("workspace.files.write") == 0);

    // A daemon that predates the method: unsupported from then on.
    const first = try g.intent("workspace_file_save", .{ .workspace_id = "ws-1", .root = "home", .path = "a", .content = "x", .base_sha256 = hash_a });
    _ = try g.reject("workspace.files.write", "method_not_found");
    try eql("unsupported", (try g.receipt(first)).@"error".?.code);
    try expect(!p.yes(p.get(try g.query("workspace_file_save"), "supported")));
    const again = try g.intent("workspace_file_save", .{ .workspace_id = "ws-1", .root = "home", .path = "a", .content = "x", .base_sha256 = hash_a });
    try eql("unsupported", (try g.receipt(again)).@"error".?.code);
}

test "truncated preview above 512 KiB offers full-source read and safe edit up to 2 MiB" {
    var f = try Fixture.init(read_scopes);
    defer f.deinit();
    f.host.state.rpc.runtime_capabilities = write_capabilities;

    // 1) Initial preview read at 512 KiB cap returns truncated=true: can_edit=false, can_load_full=true.
    _ = try f.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = "home", .path = "large.html" });
    try expect(p.uint(p.get(try f.params("workspace.files.read"), "max_bytes")).? == 512 * 1024);
    _ = try f.replyJson("workspace.files.read",
        \\{"root":"home","path":"large.html","size":700000,"kind":"text","encoding":"utf8","content":"<html>preview","truncated":true}
    );
    const preview = try f.query("workspace_file");
    try expect(!p.yes(p.get(preview, "can_edit")));
    try expect(p.yes(p.get(preview, "can_load_full")));

    // 2) Full-source read (`full: true`) uses 2 MiB max_bytes and large_payload (8 MiB response cap).
    const full_len: usize = 600 * 1024;
    const full_body = try f.a().alloc(u8, full_len);
    @memset(full_body, 'x');
    _ = try f.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = "home", .path = "large.html", .full = true });
    try expect(p.uint(p.get(try f.params("workspace.files.read"), "max_bytes")).? == 2 * 1024 * 1024);
    const full_reply = try std.fmt.allocPrint(
        f.a(),
        "{{\"root\":\"home\",\"path\":\"large.html\",\"size\":{d},\"kind\":\"text\",\"encoding\":\"utf8\",\"content\":\"{s}\",\"truncated\":false,\"sha256\":\"{s}\"}}",
        .{ full_len, full_body, hash_a },
    );
    _ = try f.replyJson("workspace.files.read", full_reply);
    const full_view = try f.query("workspace_file");
    try expect(p.yes(p.get(full_view, "can_edit")));
    try expect(!p.yes(p.get(full_view, "can_load_full")));

    // 3) Saving complete > 512 KiB source succeeds with base_sha256 guard.
    const save_id = try f.intent("workspace_file_save", .{ .workspace_id = "ws-1", .root = "home", .path = "large.html", .content = full_body, .base_sha256 = hash_a });
    try eql(hash_a, p.s(try f.params("workspace.files.write"), "base_sha256"));
    _ = try f.replyJson("workspace.files.write",
        \\{"root":"home","path":"large.html","size":614400,"sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}
    );
    try eql("succeeded", (try f.receipt(save_id)).state);

    // 4) Files larger than 2 MiB never advertise can_load_full.
    _ = try f.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = "home", .path = "huge.log" });
    _ = try f.replyJson("workspace.files.read",
        \\{"root":"home","path":"huge.log","size":3000000,"kind":"text","encoding":"utf8","content":"head","truncated":true}
    );
    const huge = try f.query("workspace_file");
    try expect(!p.yes(p.get(huge, "can_edit")));
    try expect(!p.yes(p.get(huge, "can_load_full")));

    // 5) Read-only device (no chat:write) never advertises can_load_full.
    var ro = try Fixture.init(&.{ "chat:read", "repository:read" });
    defer ro.deinit();
    ro.host.state.rpc.runtime_capabilities = write_capabilities;
    _ = try ro.intent("workspace_file_read", .{ .workspace_id = "ws-1", .root = "home", .path = "large.svg" });
    _ = try ro.replyJson("workspace.files.read",
        \\{"root":"home","path":"large.svg","size":700000,"kind":"text","mime":"image/svg+xml","encoding":"utf8","content":"<svg>","truncated":true}
    );
    const ro_view = try ro.query("workspace_file");
    try expect(!p.yes(p.get(ro_view, "can_edit")));
    try expect(!p.yes(p.get(ro_view, "can_load_full")));
}

test "signing out clears a pending file save and its content" {
    var f = try Fixture.init(read_scopes);
    defer f.deinit();
    f.host.state.rpc.runtime_capabilities = write_capabilities;
    // Without a snapshot no stored attention is read, which would hold the sign-out back.
    f.host.state.sync.snapshot = .null;

    // Overwrite save starts without listing files or opening a preview, populating only save state.
    _ = try f.intent("workspace_file_save", .{ .workspace_id = "ws-1", .root = "home", .path = "notes.txt", .content = "pending draft\n", .overwrite = true });
    try expect(p.yes(p.get(try f.query("workspace_file_save"), "saving")));
    try eql("pending draft\n", f.host.state.explorer.save_content);
    try expect(f.host.state.explorer.requests.len == 1);

    _ = try f.intent("forget_host", .{ .host_id = "explore" });
    const after = try f.query("workspace_file_save");
    try expect(!p.yes(p.get(after, "saving")));
    try eql("", p.s(after, "workspace_id"));
    try eql("", p.s(after, "path"));
    try expect(f.host.state.explorer.save_content.len == 0);
    try expect(f.host.state.explorer.save_id == null);
    try expect(f.host.state.explorer.requests.len == 0);
}
