//! Tool-time linked crew read. Runs off the render thread, independently of UI polling.
const Self = @This();
const std = @import("std");
const daemon = @import("../daemon/client.zig");
const wake = @import("loop_wakeup");

allocator: std.mem.Allocator,
worker: ?std.Thread = null,
done: std.atomic.Value(bool) = .init(false),
pref: []const u8 = "",
workspace: []const u8 = "",
parent: []const u8 = "",
companion: []const u8 = "",
call_id: []const u8 = "",
cached: []const u8 = "",
epoch: u64,
output: ?[]const u8 = null,

pub fn create(a: std.mem.Allocator, pref: []const u8, workspace: []const u8, parent: []const u8, companion: []const u8, call_id: []const u8, cached: []const u8, epoch: u64) !*Self {
    const job = try a.create(Self);
    job.* = .{ .allocator = a, .epoch = epoch };
    errdefer job.destroy();
    inline for (.{ "pref", "workspace", "parent", "companion", "call_id", "cached" }, .{ pref, workspace, parent, companion, call_id, cached }) |key, value| @field(job, key) = try a.dupe(u8, value);
    job.worker = try std.Thread.spawn(.{}, run, .{job});
    return job;
}

pub fn destroy(self: *Self) void {
    if (self.worker) |worker| worker.join();
    const a = self.allocator;
    inline for (.{ "pref", "workspace", "parent", "companion", "call_id", "cached" }) |key| a.free(@field(self, key));
    if (self.output) |value| a.free(value);
    a.destroy(self);
}

fn run(self: *Self) void {
    defer {
        self.done.store(true, .release);
        wake.notify();
    }
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var transport: daemon.HeadlessTransport = .{ .allocator = a, .pref_path = self.pref, .timeout_ms = 5_000 };
    var client = daemon.headlessClient(a, &transport);
    const output = read(a, &client, self.workspace, self.parent, self.companion, self.cached) catch return;
    self.output = std.json.Stringify.valueAlloc(self.allocator, output, .{}) catch null;
}

/// The ordinary status tool path, with an injectable RPC client for hermetic changing-crew tests.
pub fn read(a: std.mem.Allocator, client: anytype, workspace: []const u8, parent: []const u8, companion: []const u8, cached: []const u8) !std.json.Value {
    var response = try client.call("chat.links.list", .{ .workspace_id = workspace, .parent_thread_id = parent });
    defer response.deinit();
    if (response.response.err != null) return error.StatusUnavailable;
    const result = response.response.result orelse return error.StatusUnavailable;
    const links = field(result, "links");
    if (links != .array) return error.StatusUnavailable;
    var crew: std.json.Array = .init(a);
    for (links.array.items) |link| {
        const hidden = field(link, "hidden");
        if (hidden == .bool and hidden.bool) continue;
        if (link != .object or string(link, "workspace_id").len == 0 or string(link, "local_thread_id").len == 0 or string(link, "status").len == 0) return error.StatusUnavailable;
        // Copy before the RPC response arena is released; keep raw status and host/turn identity.
        const encoded = try std.json.Stringify.valueAlloc(a, link, .{});
        var row = (try std.json.parseFromSliceLeaky(std.json.Value, a, encoded, .{ .allocate = .alloc_always })).object;
        try row.put(a, "thread_id", row.get("local_thread_id") orelse .null);
        try row.put(a, "status_freshness", .{ .string = if (field(link, "host") == .null) "current_linked_turn" else "last_known_remote" });
        try crew.append(.{ .object = row });
    }
    var root = (try std.json.parseFromSliceLeaky(std.json.Value, a, cached, .{ .allocate = .alloc_always })).object;
    var needs: std.json.Array = .init(a);
    const old_needs = root.get("needs_you") orelse .null;
    if (old_needs == .array) for (old_needs.array.items) |item| {
        var superseded = false;
        for (crew.items) |link| {
            if (field(link, "host") != .null) continue;
            if (!std.mem.eql(u8, string(link, "workspace_id"), string(item, "workspace_id")) or
                !std.mem.eql(u8, string(link, "thread_id"), string(item, "thread_id"))) continue;
            superseded = true;
        }
        if (!superseded) try needs.append(item);
    };
    try root.put(a, "crew", .{ .array = crew });
    try root.put(a, "needs_you", .{ .array = needs });
    try root.put(a, "freshness", .{ .string = "fresh" });
    try root.put(a, "needs_you_freshness", .{ .string = "cached_attention; crew status is authoritative for linked chats" });
    try root.put(a, "companion_id", .{ .string = companion });
    try root.put(a, "home_workspace_id", .{ .string = workspace });
    try root.put(a, "parent_thread_id", .{ .string = parent });
    return .{ .object = root };
}

fn field(v: std.json.Value, key: []const u8) std.json.Value {
    return if (v == .object) v.object.get(key) orelse .null else .null;
}
fn string(v: std.json.Value, key: []const u8) []const u8 {
    const value = field(v, key);
    return if (value == .string) value.string else "";
}

const Fixture = struct {
    value: std.json.Value,
    unavailable: bool = false,
    calls: usize = 0,
    const Reply = struct {
        response: struct { result: ?std.json.Value, err: ?u8 = null },
        fn deinit(_: *Reply) void {}
    };
    fn call(self: *Fixture, method: []const u8, params: anytype) !Reply {
        try std.testing.expectEqualStrings("chat.links.list", method);
        try std.testing.expectEqualStrings("home", params.workspace_id);
        try std.testing.expectEqualStrings("companion-thread", params.parent_thread_id);
        self.calls += 1;
        if (self.unavailable) return error.Offline;
        return .{ .response = .{ .result = self.value } };
    }
};

test "voice status tool reads changing crew on the same thread and retains historical failures and host scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"links":[{"link_id":"l","workspace_id":"ws","local_thread_id":"t","status":"failed","turn_id":"old"},
        \\{"workspace_id":"ws","local_thread_id":"old1","status":"failed"},
        \\{"workspace_id":"ws","local_thread_id":"old2","status":"failed"},
        \\{"workspace_id":"ws","local_thread_id":"old3","status":"failed"},
        \\{"workspace_id":"ws","local_thread_id":"t","status":"failed","host":{"runtime_id":"remote"}}]}
    , .{});
    var fixture: Fixture = .{ .value = old };
    const cached = "{\"needs_you\":[{\"workspace_id\":\"ws\",\"thread_id\":\"t\",\"status\":\"Failed\"},{\"workspace_id\":\"other\",\"thread_id\":\"t\"}]}";
    const first = try read(a, &fixture, "home", "companion-thread", "companion-id", cached);
    try std.testing.expectEqualStrings("failed", string(first.object.get("crew").?.array.items[0], "status"));
    // Same live voice session, same link, newer turn. Never infer status from the old attention event.
    var newer = old;
    try newer.object.get("links").?.array.items[0].object.put(a, "status", .{ .string = "running" });
    try newer.object.get("links").?.array.items[0].object.put(a, "turn_id", .{ .string = "new" });
    fixture.value = newer;
    const second = try read(a, &fixture, "home", "companion-thread", "companion-id", cached);
    const crew = second.object.get("crew").?.array.items;
    try std.testing.expectEqualStrings("running", string(crew[0], "status"));
    try std.testing.expectEqualStrings("new", string(crew[0], "turn_id"));
    for (crew[1..]) |row| try std.testing.expectEqualStrings("failed", string(row, "status"));
    try std.testing.expectEqual(@as(usize, 1), second.object.get("needs_you").?.array.items.len);
    try std.testing.expectEqualStrings("companion-id", string(second, "companion_id"));
    try std.testing.expectEqualStrings("remote", string(field(crew[4], "host"), "runtime_id"));
    try std.testing.expectEqual(@as(usize, 2), fixture.calls);
    fixture.value = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"links\":[{\"workspace_id\":\"ws\",\"local_thread_id\":\"t\",\"status\":\"failed\",\"host\":{\"runtime_id\":\"remote\"}}]}", .{});
    const remote_only = try read(a, &fixture, "home", "companion-thread", "companion-id", cached);
    try std.testing.expectEqual(@as(usize, 2), remote_only.object.get("needs_you").?.array.items.len);
    fixture.unavailable = true;
    try std.testing.expectError(error.Offline, read(a, &fixture, "home", "companion-thread", "companion-id", cached));
    fixture.unavailable = false;
    fixture.value = .null;
    try std.testing.expectError(error.StatusUnavailable, read(a, &fixture, "home", "companion-thread", "companion-id", cached));
    fixture.value = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"links\":[]}", .{});
    const empty = try read(a, &fixture, "home", "companion-thread", "companion-id", "{\"needs_you\":[]}");
    try std.testing.expectEqual(@as(usize, 0), empty.object.get("crew").?.array.items.len);
    try std.testing.expectEqualStrings("fresh", string(empty, "freshness"));
}
