//! The `chat.subagent.open` call Verde keeps while it asks the user whether a
//! companion may work in a workspace (`companion_access_requests`).
//!
//! It is kept without the caller token and the chat key, which are worth
//! something to whoever reads the database. Beside the call stands what they
//! proved when it was made: which chat called (chat_starters.zig), and which
//! companion the opening message is from, and the most access the chat may get
//! (access_level.zig). Running it later proves nothing new.
//!
//! Both stand in the same JSON as the call. An older Verde that keeps a newer
//! call in the row replaces them with it, and one that runs the call ignores
//! them: the chat opens, without a proven starter and with "Agent" as sender.

const std = @import("std");
const Chat = @import("caller_token.zig").Caller;
const CHAT_KEY_FIELD = @import("chat_keys.zig").FIELD;
const access_level = @import("access_level.zig");

const FIELD = "_kept_caller";

pub const Caller = struct {
    /// Who provably made the call, and the companion it was then.
    proven: ?struct {
        workspace_id: []const u8,
        thread_id: []const u8,
        companion_id: ?[]const u8 = null,

        pub fn chat(self: @This()) Chat {
            return .{ .workspace_id = self.workspace_id, .thread_id = self.thread_id };
        }
    } = null,
    /// The companion whose good token came with the call.
    sender_companion_id: ?[]const u8 = null,
    /// The level the caller had when it asked.
    access: ?access_level.Limit = null,
};

pub const Open = struct {
    params: std.json.Value,
    caller: Caller,
};

/// The JSON to keep. Whatever the call itself says under `FIELD` is dropped.
pub fn packAlloc(arena: std.mem.Allocator, call: std.json.ObjectMap, caller: Caller) ![]const u8 {
    var kept = try call.clone(arena);
    for ([_][]const u8{ "caller_token", CHAT_KEY_FIELD }) |name| _ = kept.swapRemove(name);
    const raw = try std.json.Stringify.valueAlloc(arena, caller, .{});
    try kept.put(arena, FIELD, try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}));
    return std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = kept }, .{});
}

/// Null when it is not a call. One an older Verde kept proves nothing.
pub fn unpack(arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}!?Open {
    var params = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    if (params != .object) return null;
    const kept = params.object.fetchSwapRemove(FIELD) orelse return .{ .params = params, .caller = .{} };
    const caller = std.json.parseFromValueLeaky(Caller, arena, kept.value, .{ .ignore_unknown_fields = true }) catch |err|
        if (err == error.OutOfMemory) return error.OutOfMemory else Caller{};
    return .{ .params = params, .caller = caller };
}

test "a kept call holds who made it and none of the proof" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = (try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"workspace_id":"ws","prompt":"go","caller_token":"vct1.a","chat_key":"vck1_b","_kept_caller":{"proven":{"workspace_id":"x","thread_id":"forged"}}}
    , .{})).object;

    const raw = try packAlloc(arena, call, .{
        .proven = .{ .workspace_id = "home", .thread_id = "t", .companion_id = "cmp" },
        .sender_companion_id = "cmp",
        .access = .{ .level = .supervised, .reason = .opener },
    });
    for ([_][]const u8{ "vct1.", "vck1_", "forged" }) |gone| try testing.expect(std.mem.indexOf(u8, raw, gone) == null);
    const open = (try unpack(arena, raw)).?;
    try testing.expect(open.caller.proven.?.chat().eql(.{ .workspace_id = "home", .thread_id = "t" }));
    try testing.expectEqualStrings("cmp", open.caller.proven.?.companion_id.?);
    try testing.expectEqualStrings("cmp", open.caller.sender_companion_id.?);
    try testing.expectEqual(access_level.Limit{ .level = .supervised, .reason = .opener }, open.caller.access.?);
    try testing.expectEqual(2, open.params.object.count());
    try testing.expectEqualStrings("go", open.params.object.get("prompt").?.string);
    // The call that was packed is left as it was.
    try testing.expect(call.contains("caller_token"));

    // Nothing was proven, or it is a row from before this was kept, or broken.
    for ([_][]const u8{
        try packAlloc(arena, call, .{}),
        "{\"workspace_id\":\"ws\",\"prompt\":\"go\",\"caller_token\":\"vct1.a\"}",
        "{\"workspace_id\":\"ws\",\"prompt\":\"go\",\"_kept_caller\":7}",
        "{\"workspace_id\":\"ws\",\"prompt\":\"go\",\"_kept_caller\":{\"proven\":{\"thread_id\":\"t\"}}}",
    }) |text| {
        const old = (try unpack(arena, text)).?;
        try testing.expect(old.caller.proven == null and old.caller.sender_companion_id == null);
        try testing.expectEqualStrings("ws", old.params.object.get("workspace_id").?.string);
    }
    try testing.expect(try unpack(arena, "[]") == null);
    try testing.expect(try unpack(arena, "{") == null);
}
