//! Who may answer a chat's paused tool request (`chat.turn.approve`). Approve
//! and deny follow the same rule.
//!
//! - A person may answer anything. The daemon cannot see who is on the other
//!   end of its socket, so a call that is not marked as an agent's (`via_mcp`,
//!   `via_agent`) and carries no `caller_token` counts as a person. The
//!   desktop, web and phone apps, including old ones, and paired machines
//!   passing on their person's answer send exactly that.
//! - An agent must prove which chat it is with a caller token this daemon
//!   minted, and may answer only for a chat it is proven to have started
//!   (chat_starters.zig), or for a turn on a paired machine that
//!   `remote_tasks` holds for its companion. It may never answer for its own
//!   chat. Links and task origins prove nothing: any agent can write them.
//! - A companion is one party across its conversations: its current one also
//!   answers for what an earlier one started. What a companion started, no
//!   other companion answers for, even on the same thread, and nobody once
//!   the companion is deleted.
//!
//! This holds back an agent using the tools Verde gives it, not a program
//! determined to pose as a person. Calls to the daemon's or the desktop's
//! socket without the marks pass as a person's, and so does whatever gets
//! past `platform/agent_origin.zig`.
//!
//! `REFUSAL` is the only answer a refused agent gets, whether the turn exists
//! or not, so it learns nothing about other chats.

const std = @import("std");
const caller_token = @import("caller_token.zig");
const Chat = caller_token.Caller;

pub const REFUSAL_CODE = "access_denied";
pub const REFUSAL =
    "You can't answer this tool request, so nothing changed. Only the person, or the chat that started the chat asking, can answer it, " ++
    "and an agent has to prove which chat it is with its caller token. If the request is still open, it is waiting for them.";

/// A chat, and the companion it is the current conversation of.
pub const Party = struct {
    chat: Chat,
    companion_id: ?[]const u8 = null,

    /// Whether `self` is the party that `starter` was.
    fn is(self: Party, starter: Party) bool {
        const companion = starter.companion_id orelse return self.chat.eql(starter.chat);
        // An earlier conversation may still be ending its own turn.
        const own = self.companion_id orelse return self.chat.eql(starter.chat);
        return std.mem.eql(u8, own, companion);
    }
};

pub const Caller = union(enum) {
    person,
    /// Marked as an agent without a token this daemon minted.
    unproven_agent,
    chat: Party,

    /// Strings live in `arena`. The companion is the caller's to fill in.
    pub fn fromParams(arena: std.mem.Allocator, params: std.json.ObjectMap) !Caller {
        const token = params.get("caller_token") orelse .null;
        if (token == .null and !marked(params, "via_mcp") and !marked(params, "via_agent")) return .person;
        if (token != .string) return .unproven_agent;
        return .{ .chat = .{ .chat = (try caller_token.verifyAlloc(arena, token.string)) orelse return .unproven_agent } };
    }

    /// Anything but absent, null or false marks an agent: a garbled mark must
    /// not turn an agent into a person.
    fn marked(params: std.json.ObjectMap, name: []const u8) bool {
        return switch (params.get(name) orelse .null) {
            .null => false,
            .bool => |value| value,
            else => true,
        };
    }
};

/// What the daemon knows about the turn asked about.
pub const Target = union(enum) {
    unknown,
    /// `starter` is null without proof, or when its companion is deleted.
    local: struct { chat: Chat, starter: ?Party },
    /// A turn on a paired machine, sent there by this companion.
    remote: struct { companion_id: []const u8 },
};

pub const Decision = enum { allowed, refused };

pub fn decide(caller: Caller, target: Target) Decision {
    const party = switch (caller) {
        .person => return .allowed,
        .unproven_agent => return .refused,
        .chat => |value| value,
    };
    const allowed = switch (target) {
        .unknown => false,
        // Its own chat first, whatever else is true.
        .local => |local| !party.chat.eql(local.chat) and if (local.starter) |starter| party.is(starter) else false,
        .remote => |remote| if (party.companion_id) |own| std.mem.eql(u8, own, remote.companion_id) else false,
    };
    return if (allowed) .allowed else .refused;
}

test "only a person or the proven starter answers a tool request" {
    const child: Chat = .{ .workspace_id = "ws", .thread_id = "child" };
    const starter: Chat = .{ .workspace_id = "home", .thread_id = "starter" };
    const other: Chat = .{ .workspace_id = "home", .thread_id = "other" };
    const proven: Target = .{ .local = .{ .chat = child, .starter = .{ .chat = starter } } };
    const unproven: Target = .{ .local = .{ .chat = child, .starter = null } };
    const remote: Target = .{ .remote = .{ .companion_id = "cmp" } };

    // A person answers anything; the daemon then says whether it exists.
    for ([_]Target{ proven, unproven, remote, .unknown }) |target| {
        try std.testing.expectEqual(Decision.allowed, decide(.person, target));
        try std.testing.expectEqual(Decision.refused, decide(.unproven_agent, target));
        // Its own request, and an unrelated one.
        try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .chat = child } }, target));
        try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .chat = other } }, target));
        // The starter's thread id in another workspace is another chat.
        try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .chat = .{ .workspace_id = "ws", .thread_id = "starter" } } }, target));
    }
    try std.testing.expectEqual(Decision.allowed, decide(.{ .chat = .{ .chat = starter } }, proven));
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .chat = starter } }, unproven));
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .chat = starter } }, .unknown));
    // Own chat first, even were the ledger to name it as its own starter.
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .chat = child } }, .{ .local = .{ .chat = child, .starter = .{ .chat = child } } }));
}

test "a companion answers for what its earlier conversations started" {
    const child: Chat = .{ .workspace_id = "ws", .thread_id = "child" };
    const earlier: Chat = .{ .workspace_id = "home", .thread_id = "earlier" };
    const current: Chat = .{ .workspace_id = "home", .thread_id = "current" };
    const started: Target = .{ .local = .{ .chat = child, .starter = .{ .chat = earlier, .companion_id = "juniper" } } };
    try std.testing.expectEqual(Decision.allowed, decide(.{ .chat = .{ .chat = current, .companion_id = "juniper" } }, started));
    // Its earlier conversation no longer belongs to a companion.
    try std.testing.expectEqual(Decision.allowed, decide(.{ .chat = .{ .chat = earlier } }, started));
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .chat = current } }, started));
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .chat = current, .companion_id = "otto" } }, started));
    // The very thread, now another companion's.
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .chat = earlier, .companion_id = "otto" } }, started));
    // An ordinary chat has no other conversations.
    const ordinary: Target = .{ .local = .{ .chat = child, .starter = .{ .chat = earlier } } };
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .chat = current, .companion_id = "juniper" } }, ordinary));

    const remote: Target = .{ .remote = .{ .companion_id = "juniper" } };
    try std.testing.expectEqual(Decision.allowed, decide(.{ .chat = .{ .chat = current, .companion_id = "juniper" } }, remote));
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .chat = current, .companion_id = "otto" } }, remote));
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .chat = earlier } }, remote));
}

test "a call is a person's only without a token and without an agent mark" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = struct {
        fn call(a: std.mem.Allocator, raw: []const u8) !Caller {
            return Caller.fromParams(a, (try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{})).object);
        }
    }.call;
    for ([_][]const u8{ "{}", "{\"via_mcp\":false,\"caller_token\":null}", "{\"_gateway_actor\":{\"device_id\":\"d\"}}" }) |raw|
        try std.testing.expect(try parse(arena, raw) == .person);
    for ([_][]const u8{
        "{\"via_mcp\":true}",
        "{\"via_agent\":true}",
        "{\"via_mcp\":\"yes\"}",
        "{\"caller_token\":\"\"}",
        "{\"caller_token\":7}",
        "{\"via_mcp\":true,\"caller_token\":\"vct1.Zm9v.YmFy.00000000000000000000000000000000\"}",
    }) |raw| try std.testing.expect(try parse(arena, raw) == .unproven_agent);

    const token = try caller_token.mintAlloc(arena, "ws", "chat");
    const chat = try parse(arena, try std.fmt.allocPrint(arena, "{{\"caller_token\":\"{s}\"}}", .{token}));
    try std.testing.expect(chat.chat.chat.eql(.{ .workspace_id = "ws", .thread_id = "chat" }));
    // Another daemon process, so another key.
    const earlier = try caller_token.mintWithKeyForTest(arena, &@splat(9), "ws", "chat");
    try std.testing.expect(try parse(arena, try std.fmt.allocPrint(arena, "{{\"caller_token\":\"{s}\"}}", .{earlier})) == .unproven_agent);
}
