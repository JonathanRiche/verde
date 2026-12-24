//! Who may answer a chat's paused tool request (`chat.turn.approve`), and who
//! may stop a turn while it waits for that answer (`chat.turn.cancel`), which
//! ends the request too. Approve, deny and stop follow the same rule. A turn
//! that is not waiting anybody may stop.
//!
//! - A person may answer anything. The daemon cannot see who is on the other
//!   end of its socket, so a call that is not marked as an agent's (`via_mcp`,
//!   `via_agent`) and carries neither a `caller_token` nor a `chat_key` counts
//!   as a person. The desktop, web and phone apps, including old ones, and
//!   paired machines passing on their person's answer send exactly that.
//! - An agent must prove which chat it is with the key its running turn got
//!   (chat_keys.zig). A companion's caller token (caller_token.zig) is no proof
//!   by itself, since whoever read it can send it; it counts only during a turn
//!   of hers whose agent cannot carry a key. An agent may answer only for a
//!   chat it is proven to have started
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
//! or not, so it learns nothing about other chats. `WAITING_REFUSAL` says why a
//! stop was refused, to a caller that may watch the chat anyway.

const std = @import("std");
const Chat = @import("caller_token.zig").Caller;
const CHAT_KEY_FIELD = @import("chat_keys.zig").FIELD;

pub const REFUSAL_CODE = "access_denied";
pub const REFUSAL =
    "You can't answer this tool request or stop the chat that is asking, so nothing changed. Only the person, or the chat that started it, can do that, " ++
    "and Verde can't tell that you are that chat. If the request is still open, it is waiting for them.";
pub const WAITING_REFUSAL =
    "This chat is waiting for an approval, so it was not stopped. Only the person, or the chat that started it, can stop it now, " ++
    "and Verde can't tell that you are that chat.";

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
    /// Marked as an agent, without proof of which one.
    unproven_agent,
    chat: Party,
};

/// Whether the call is an agent's. Anything but absent, null or false is a
/// mark: a garbled one must not turn an agent into a person, and nor may a
/// token or key that proves nothing.
pub fn fromAgent(params: std.json.ObjectMap) bool {
    for ([_][]const u8{ "via_mcp", "via_agent", "caller_token", CHAT_KEY_FIELD }) |name| {
        switch (params.get(name) orelse .null) {
            .null => {},
            .bool => |value| if (value) return true,
            else => return true,
        }
    }
    return false;
}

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

test "a call is a person's only without any mark of an agent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parse = struct {
        fn call(a: std.mem.Allocator, raw: []const u8) !bool {
            return fromAgent((try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{})).object);
        }
    }.call;
    for ([_][]const u8{ "{}", "{\"via_mcp\":false,\"caller_token\":null,\"chat_key\":null}", "{\"_gateway_actor\":{\"device_id\":\"d\"}}" }) |raw|
        try std.testing.expect(!try parse(arena, raw));
    for ([_][]const u8{
        "{\"via_mcp\":true}",
        "{\"via_agent\":true}",
        "{\"via_mcp\":\"yes\"}",
        "{\"caller_token\":\"\"}",
        "{\"caller_token\":7}",
        "{\"chat_key\":\"\"}",
        "{\"chat_key\":\"vck1_dead\"}",
        "{\"via_mcp\":false,\"chat_key\":[]}",
    }) |raw| try std.testing.expect(try parse(arena, raw));
}
