//! A phone left connected to a busy computer for days: memory must stay flat, and nothing is
//! announced again when it did not change.
const std = @import("std");
const h = @import("host.zig");
const p = @import("projection.zig");
const rpc = @import("rpc.zig");
const sync = @import("sync.zig");
const expect = std.testing.expect;
const A = std.mem.Allocator;
const V = std.json.Value;
const config =
    \\{"api_version":1,"host_id":"soak","label":"Soak","https_url":"https://host.example","wss_url":"wss://host.example/ws","client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":7}
;
const WALL = 1700000050000;

/// Counts what the host still holds, over the testing allocator.
const Counter = struct {
    child: A,
    live: usize = 0,
    bytes: usize = 0,

    fn allocator(c: *Counter) A {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        const got = c.child.rawAlloc(len, alignment, ret) orelse return null;
        c.live += 1;
        c.bytes += len;
        return got;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) bool {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        if (!c.child.rawResize(memory, alignment, len, ret)) return false;
        c.bytes = c.bytes - memory.len + len;
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ret: usize) ?[*]u8 {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        const got = c.child.rawRemap(memory, alignment, len, ret) orelse return null;
        c.bytes = c.bytes - memory.len + len;
        return got;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const c: *Counter = @ptrCast(@alignCast(ctx));
        c.child.rawFree(memory, alignment, ret);
        c.live -= 1;
        c.bytes -= memory.len;
    }
};

const Phone = struct {
    host: h.Host,
    a: A,
    now: i64 = 1,
    round: usize = 0,
    chats: usize,
    /// Every view announced so far, by selector.
    announced: std.StringArrayHashMapUnmanaged(usize) = .empty,

    fn init(gpa: A, a: A, chats: usize) !Phone {
        var f: Phone = .{ .host = try h.Host.init(gpa, config), .a = a, .chats = chats };
        errdefer f.host.deinit();
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        tx.state.lifecycle = .foreground;
        tx.state.network_available = true;
        tx.state.wall_time_ms = WALL;
        tx.state.auth_state = "paired";
        tx.state.auth.credential = .{ .runtime_id = "0123456789abcdef0123456789abcdef", .device_id = "fixture", .device_credential = "fixture", .scopes = &.{ "chat:read", "chat:write" } };
        try rpc.attachBearer(&tx, "fixture-token", "0123456789abcdef0123456789abcdef", "fixture-pin");
        tx.state.rpc.instance_id = "00112233445566778899aabbccddeeff";
        tx.state.rpc.phase = .ready;
        tx.state.rpc.full_resync = true;
        try sync.pump(&tx);
        gpa.free(try tx.commit(&f.host, gpa));
        return f;
    }

    fn event(f: *Phone, scratch: A, tag: []const u8, payload: anytype) !void {
        var v = try h.parseLimit(scratch, try h.encode(scratch, payload), h.MAX_HTTP_INPUT);
        if (v != .object) v = .{ .object = .empty };
        try v.object.put(scratch, "type", .{ .string = tag });
        try v.object.put(scratch, "api_version", .{ .integer = 1 });
        try v.object.put(scratch, "now_ms", .{ .integer = f.now });
        try v.object.put(scratch, "wall_time_ms", .{ .integer = WALL + f.now });
        try f.took(scratch, try f.host.handle(try h.encode(scratch, v), scratch));
    }
    /// Reads every announced view, as both apps do.
    fn took(f: *Phone, scratch: A, output: []const u8) !void {
        for (p.rows(p.get(try h.parseLimit(scratch, output, h.MAX_HTTP_INPUT), "effects"))) |effect| {
            if (!h.eq(p.s(effect, "type"), "state_changed")) continue;
            for (p.rows(p.get(effect, "scopes"))) |scope| {
                _ = try f.host.query(scope.string, scratch);
                const slot = try f.announced.getOrPut(f.a, scope.string);
                if (!slot.found_existing) {
                    slot.key_ptr.* = try f.a.dupe(u8, scope.string);
                    slot.value_ptr.* = 0;
                }
                slot.value_ptr.* += 1;
            }
        }
    }
    fn seen(f: *Phone, selector: []const u8) usize {
        return f.announced.get(selector) orelse 0;
    }
    /// Answers the computer's side of every outstanding request.
    fn settle(f: *Phone, scratch: A) !void {
        while (f.host.state.rpc.calls.len > 0) {
            const call = try @import("state_clone.zig").clone(rpc.Call, scratch, f.host.state.rpc.calls[0]);
            const body = if (h.eq(call.method, "core.snapshot"))
                @embedFile("fixtures/sync/snapshot.json")
            else if (h.eq(call.method, "chat.thread.list"))
                try f.threads(scratch)
            else if (h.eq(call.method, "chat.question.list"))
                "{\"items\":[]}"
            else if (h.eq(call.method, "companion.list"))
                "{\"revision\":4,\"active_id\":\"a\",\"companions\":[{\"id\":\"a\",\"name\":\"Wren\",\"thread_id\":\"ta\",\"workspace_id\":\"verde-companions\"}]}"
            else if (h.eq(call.method, "chat.links.list"))
                try std.fmt.allocPrint(scratch, "{{\"links\":[{{\"link_id\":\"l\",\"workspace_id\":\"fixture-ws\",\"local_thread_id\":\"agent\",\"title\":\"Agent\",\"status\":\"completed\",\"updated_at_ms\":{d}}}]}}", .{f.now})
            else
                "";
            const envelope = if (body.len > 0)
                try std.fmt.allocPrint(scratch, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ call.id, body })
            else
                try std.fmt.allocPrint(scratch, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":\"method_not_found\",\"message\":\"\"}}}}", .{call.id});
            try f.event(scratch, "http_response", .{ .effect_id = call.effect_id, .generation = try std.fmt.allocPrint(scratch, "{d}", .{f.host.state.generation}), .status = 200, .headers = .{}, .body_base64 = try rpc.encodeBase64(scratch, envelope), .@"error" = @as(?u8, null) });
        }
    }
    /// The chat list as it is now: one chat is new each round, the oldest one is gone, titles move on.
    fn threads(f: *Phone, scratch: A) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(scratch, "{\"threads\":[");
        for (0..f.chats) |i| try out.print(scratch, "{s}{{\"local_thread_id\":\"chat-{d:0>10}\",\"title\":\"A chat with a longer title {d:0>10}\",\"workspace_id\":\"fixture-ws\",\"open\":true,\"committed\":true,\"provider\":\"codex\",\"cwd\":\"/home/someone/development/project\",\"last_activity_at\":1700000000}}", .{ if (i == 0) "" else ",", f.round + i, f.round * 7 });
        try out.print(scratch, "],\"next_cursor\":null,\"store_revision\":{d}}}", .{f.round + 1});
        return out.items;
    }
    /// The computer says something changed; the phone reads the lists again.
    fn changed(f: *Phone, scratch: A) !void {
        f.round += 1;
        var tx = try h.Transaction.init(&f.host);
        defer tx.deinit();
        tx.state.now_ms = f.now;
        tx.state.wall_time_ms = WALL + f.now;
        const cursor = f.host.state.sync.cursor.? + 1;
        try sync.push(&tx, try std.fmt.allocPrint(scratch, "{{\"jsonrpc\":\"2.0\",\"method\":\"core.changes\",\"params\":{{\"id\":1,\"result\":{{\"entries\":[{{\"change_seq\":{d},\"topic\":\"chat.thread\",\"resource_id\":\"*\",\"workspace_id\":null,\"store_revision\":{d},\"registry_revision\":null}}],\"next_cursor\":{d},\"journal_floor_seq\":0,\"expired\":false,\"heartbeat\":false}}}}}}", .{ cursor, f.round + 1, cursor }));
        try sync.pump(&tx);
        try f.took(scratch, try tx.commit(&f.host, scratch));
        try f.settle(scratch);
    }
    /// The app's two regular checks.
    fn check(f: *Phone, scratch: A) !void {
        const id = try std.fmt.allocPrint(scratch, "check-{d}", .{f.now});
        try f.event(scratch, "companion_refresh", .{ .intent_id = id });
        try f.settle(scratch);
        const list = try std.fmt.allocPrint(scratch, "questions-{d}", .{f.now});
        try f.event(scratch, "question_list", .{ .intent_id = list, .thread_id = @as(?[]const u8, null) });
        try f.settle(scratch);
        _ = try f.host.query(try std.fmt.allocPrint(scratch, "questions:{s}", .{list}), scratch);
    }
};

test "memory stays flat while a busy computer keeps changing its lists" {
    var counter: Counter = .{ .child = std.testing.allocator };
    var names = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer names.deinit();
    var f = try Phone.init(counter.allocator(), names.allocator(), 60);
    defer f.host.deinit();
    var warm: Counter = undefined;
    const rounds = 400;
    for (0..rounds) |i| {
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        if (i == 0) try f.settle(scratch.allocator());
        f.now += 8000;
        try f.changed(scratch.allocator());
        try f.check(scratch.allocator());
        if (i == rounds / 2) warm = counter;
    }
    try expect(f.round == rounds and f.seen("workspaces") >= rounds);
    try expect(counter.live <= warm.live + 2);
    try expect(counter.bytes <= warm.bytes + warm.bytes / 10);
}

test "regular checks of an unchanged computer do not announce its lists again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f = try Phone.init(std.testing.allocator, a, 5);
    defer f.host.deinit();
    try f.settle(a);
    f.now += 8000;
    try f.check(a);
    const before = f.seen("workspaces");
    for (0..10) |_| {
        f.now += 8000;
        try f.check(a);
    }
    for ([_][]const u8{ "home", "workspaces", "attention", "manage" }) |selector| try std.testing.expectEqual(before, f.seen(selector));
}
