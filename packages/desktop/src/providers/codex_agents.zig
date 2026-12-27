//! A Codex sub-agent is a conversation of its own that names the one it works
//! for. This finds a chat's sub-agents among other conversations, also those
//! that work for one of its sub-agents.

const std = @import("std");

pub const Parent = union(enum) { thread: []const u8, none, unknown };

/// Whom a conversation works for. Older Codex versions name that in its source.
pub fn parentOf(thread: std.json.Value) Parent {
    if (string(thread, "parentThreadId")) |parent| return .{ .thread = parent };
    const source = field(thread, "source") orelse return .unknown;
    if (source == .string) return if (std.mem.eql(u8, source.string, "unknown")) .unknown else .none;
    const sub_agent = field(source, "subAgent") orelse return .none;
    const spawned = field(sub_agent, "thread_spawn") orelse return .unknown;
    return .{ .thread = string(spawned, "parent_thread_id") orelse return .unknown };
}

pub const Agent = struct { id: []const u8, parent: []const u8 };

/// The sub-agents in an answer to `thread/list`, which stays theirs.
pub fn listedAlloc(arena: std.mem.Allocator, result: std.json.Value) ![]const Agent {
    const data = field(result, "data") orelse return error.InvalidCodexList;
    if (data != .array) return error.InvalidCodexList;
    var agents: std.ArrayList(Agent) = .empty;
    for (data.array.items) |thread| switch (parentOf(thread)) {
        .thread => |parent| try agents.append(arena, .{ .id = string(thread, "id") orelse continue, .parent = parent }),
        .none, .unknown => {},
    };
    return agents.items;
}

/// Those that work for `chat`, a sub-agent after the one it works for.
pub fn belowAlloc(arena: std.mem.Allocator, agents: []const Agent, chat: []const u8) ![]const []const u8 {
    var below: std.ArrayList([]const u8) = .empty;
    var next: usize = 0;
    var above = chat;
    while (true) {
        for (agents) |agent| if (std.mem.eql(u8, agent.parent, above) and !contains(below.items, agent.id) and !std.mem.eql(u8, agent.id, chat))
            try below.append(arena, agent.id);
        if (next == below.items.len) return below.items;
        above = below.items[next];
        next += 1;
    }
}

pub fn contains(ids: []const []const u8, id: []const u8) bool {
    for (ids) |known| if (std.mem.eql(u8, known, id)) return true;
    return false;
}

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(name) else null;
}

fn string(value: std.json.Value, name: []const u8) ?[]const u8 {
    const present = field(value, name) orelse return null;
    return if (present == .string) present.string else null;
}

test "a chat's sub-agents are told from others, whichever way Codex names them" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const agents = try listedAlloc(arena, try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"data":[
        \\ {"id":"grandkid","source":{"subAgent":{"thread_spawn":{"parent_thread_id":"kid","depth":2}}}},
        \\ {"id":"kid","parentThreadId":"chat","source":{"subAgent":{}}},
        \\ {"id":"other","parentThreadId":"another chat"},
        \\ {"id":"a review","source":{"subAgent":"review"}},
        \\ {"id":"loop 1","parentThreadId":"loop 2"},{"id":"loop 2","parentThreadId":"loop 1"},
        \\ {"id":"chat","source":"appServer"},{"id":"new","source":"unknown"}
        \\],"nextCursor":null}
    , .{}));
    try std.testing.expectEqual(@as(usize, 5), agents.len);
    const below = try belowAlloc(arena, agents, "chat");
    try std.testing.expectEqual(@as(usize, 2), below.len);
    try std.testing.expectEqualStrings("kid", below[0]);
    try std.testing.expectEqualStrings("grandkid", below[1]);
    try std.testing.expectEqual(@as(usize, 1), (try belowAlloc(arena, agents, "loop 1")).len);
    try std.testing.expectEqual(@as(usize, 0), (try belowAlloc(arena, agents, "new")).len);
    try std.testing.expectError(error.InvalidCodexList, listedAlloc(arena, .null));
}
