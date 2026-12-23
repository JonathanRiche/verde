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

pub const Caller = union(enum) {
    person,
    /// Marked as an agent without a token this daemon minted.
    unproven_agent,
    chat: Chat,

    /// Strings live in `arena`.
    pub fn fromParams(arena: std.mem.Allocator, params: std.json.ObjectMap) !Caller {
        const token = params.get("caller_token") orelse .null;
        if (token == .null and !marked(params, "via_mcp") and !marked(params, "via_agent")) return .person;
        if (token != .string) return .unproven_agent;
        return .{ .chat = (try caller_token.verifyAlloc(arena, token.string)) orelse return .unproven_agent };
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
    local: struct { chat: Chat, starter: ?Chat },
    /// A turn on a paired machine, sent there by the companion on this chat.
    remote: struct { sender: ?Chat },
};

pub const Decision = enum { allowed, refused };

pub fn decide(caller: Caller, target: Target) Decision {
    const chat = switch (caller) {
        .person => return .allowed,
        .unproven_agent => return .refused,
        .chat => |value| value,
    };
    const owner = switch (target) {
        .unknown => null,
        // First, whatever else is true.
        .local => |local| if (chat.eql(local.chat)) null else local.starter,
        .remote => |remote| remote.sender,
    } orelse return .refused;
    return if (chat.eql(owner)) .allowed else .refused;
}

test "only a person or the proven starter answers a tool request" {
    const child: Chat = .{ .workspace_id = "ws", .thread_id = "child" };
    const starter: Chat = .{ .workspace_id = "home", .thread_id = "starter" };
    const other: Chat = .{ .workspace_id = "home", .thread_id = "other" };
    const proven: Target = .{ .local = .{ .chat = child, .starter = starter } };
    const unproven: Target = .{ .local = .{ .chat = child, .starter = null } };
    const remote: Target = .{ .remote = .{ .sender = starter } };

    // A person answers anything; the daemon then says whether it exists.
    for ([_]Target{ proven, unproven, remote, .unknown }) |target| {
        try std.testing.expectEqual(Decision.allowed, decide(.person, target));
        try std.testing.expectEqual(Decision.refused, decide(.unproven_agent, target));
        // Its own request, and an unrelated one.
        try std.testing.expectEqual(Decision.refused, decide(.{ .chat = child }, target));
        try std.testing.expectEqual(Decision.refused, decide(.{ .chat = other }, target));
        // The starter's thread id in another workspace is another chat.
        try std.testing.expectEqual(Decision.refused, decide(.{ .chat = .{ .workspace_id = "ws", .thread_id = "starter" } }, target));
    }
    try std.testing.expectEqual(Decision.allowed, decide(.{ .chat = starter }, proven));
    try std.testing.expectEqual(Decision.allowed, decide(.{ .chat = starter }, remote));
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = starter }, unproven));
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = starter }, .unknown));
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = starter }, .{ .remote = .{ .sender = null } }));
    // Own chat first, even were the ledger to name it as its own starter.
    try std.testing.expectEqual(Decision.refused, decide(.{ .chat = child }, .{ .local = .{ .chat = child, .starter = child } }));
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
    try std.testing.expect(chat.chat.eql(.{ .workspace_id = "ws", .thread_id = "chat" }));
    // Another daemon process, so another key.
    const earlier = try caller_token.mintWithKeyForTest(arena, &@splat(9), "ws", "chat");
    try std.testing.expect(try parse(arena, try std.fmt.allocPrint(arena, "{{\"caller_token\":\"{s}\"}}", .{earlier})) == .unproven_agent);
}
