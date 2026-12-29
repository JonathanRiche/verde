//! Says on a request that an agent makes it, next to `params`.
//!
//! The marks in `params` (approval_policy.zig) each change what a method does,
//! so most reads never carried them. This one is only read by the checks on who
//! may read a private chat (chat_private.zig), who proved a link
//! (chat_origins.zig), and what Codex says of its call
//! (providers/codex_conversations.zig) and a command's shell of its turn
//! (platform/agent_origin.zig, platform/agent_runs.zig). Older daemons ignore
//! it, and it is never stored: it can hold the turn's chat key.

const std = @import("std");
const approval_policy = @import("approval_policy.zig");
const chat_keys = @import("chat_keys.zig");

pub const FIELD = "caller";

/// Asks the daemon to hide private chats in what the desktop app answered: to
/// the daemon the app is the person, so the app itself hides nothing.
/// `{response}` in, `{active, response}` out; without `response` only `active`.
/// Never an error for what the app has already done. `refusal` says why this
/// agent may not use the tools that only the person's own work may
/// (limited_device.zig); null when it may. `caller` is the chat this agent is
/// proven to be, `{workspace_id, thread_id}`, or null.
pub const METHOD_FILTER = "chat.private.filter";
pub const PRIVATE_TITLE = "Private chat";

/// Answers of these methods are not about chats.
pub fn answersNoChat(method: []const u8) bool {
    for ([_][]const u8{ "session.", "browser.", "workspace.files.", "workspace.directory.", "config." }) |family|
        if (std.mem.startsWith(u8, method, family)) return true;
    return false;
}

/// The daemon about itself: nothing of a chat, and clients that can't read it
/// take the daemon for gone.
pub fn isDaemonStatus(method: []const u8) bool {
    for ([_][]const u8{ "status", "core.status", "core.capabilities" }) |name| if (std.mem.eql(u8, method, name)) return true;
    return false;
}

pub const Agent = struct {
    caller_token: ?[]const u8 = null,
    chat_key: ?[]const u8 = null,
    /// Whether it calls a tool and doesn't run a command. Only tools carry keys.
    over_mcp: bool = false,
    /// OpenCode's own id of the conversation that calls. One server and one
    /// connection serve all its chats, so it has no key to show. It only tells
    /// its chats apart and proves nothing.
    opencode_session: ?[]const u8 = null,
    /// `codex_conversations.Call`, when Codex makes the call.
    codex_call: ?[]const u8 = null,
    /// What its process or a command's shell says of the turn it comes from. It
    /// proves nothing, so the daemon only ever gives less for it.
    agent_access: ?[]const u8 = null,
    /// The conversations that shell belongs to, separated by spaces.
    agent_conversations: ?[]const u8 = null,
    /// The number of the run it belongs to, or why it has none
    /// (platform/agent_runs.zig).
    agent_run: ?[]const u8 = null,
    /// Stands for what the daemon found out about the program behind a tool
    /// call, when it then asks itself (`caller_check.Ticket`).
    ticket: ?[]const u8 = null,

    /// What the desktop app gets to know and passes on to the daemon
    /// (daemon/app_sender.zig). The chat is shown by the process there.
    pub fn withoutProof(self: Agent) Agent {
        var said = self;
        said.caller_token = null;
        said.chat_key = null;
        said.ticket = null;
        return said;
    }
};

pub const OPENCODE_SESSION = "opencode_session";
pub const ACCESS_FIELD = "agent_access";
pub const CONVERSATIONS_FIELD = "agent_conversations";
pub const RUN_FIELD = "agent_run";
pub const TICKET_FIELD = "ticket";
/// What an agent says of itself without proving it.
pub const SAID_FIELDS = [_][]const u8{ "codex_call", OPENCODE_SESSION, ACCESS_FIELD, CONVERSATIONS_FIELD, RUN_FIELD };

/// The agent this thread is working for: the MCP bridge, and the CLI when an
/// agent runs it. Null for a person.
pub threadlocal var current: ?Agent = null;

/// `request_json` with the mark of the agent this thread works for, or null for
/// a person. Everything that carries a request to the daemon asks this. Free it
/// with `freeMarked`.
pub fn markedAlloc(allocator: std.mem.Allocator, request_json: []const u8) !?[]u8 {
    return if (current) |agent| try markAlloc(allocator, request_json, agent) else null;
}

/// The same for a command to the desktop app.
pub fn markedForAppAlloc(allocator: std.mem.Allocator, request_json: []const u8) !?[]u8 {
    return if (current) |agent| try markAlloc(allocator, request_json, agent.withoutProof()) else null;
}

pub fn freeMarked(allocator: std.mem.Allocator, marked: ?[]u8) void {
    const text = marked orelse return;
    std.crypto.secureZero(u8, text);
    allocator.free(text);
}

/// `request_json` with the mark of `agent`. Caller frees; it may hold a key.
pub fn markAlloc(allocator: std.mem.Allocator, request_json: []const u8, agent: Agent) ![]u8 {
    const end = std.mem.lastIndexOfScalar(u8, request_json, '}') orelse return error.InvalidRequest;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer {
        std.crypto.secureZero(u8, out.written());
        out.deinit();
    }
    try out.writer.writeAll(request_json[0..end]);
    try out.writer.writeAll(",\"" ++ FIELD ++ "\":");
    try std.json.Stringify.value(.{
        .via_agent = true,
        .via_mcp = if (agent.over_mcp) true else null,
        .caller_token = agent.caller_token,
        .chat_key = agent.chat_key,
        .opencode_session = agent.opencode_session,
        .codex_call = agent.codex_call,
        .agent_access = agent.agent_access,
        .agent_conversations = agent.agent_conversations,
        .agent_run = agent.agent_run,
        .ticket = agent.ticket,
    }, .{ .emit_null_optional_fields = false }, &out.writer);
    try out.writer.writeAll(request_json[end..]);
    return out.toOwnedSlice();
}

/// The marks of the agent behind a request, best proof first. Null means a
/// person. Anything in the field makes it an agent's, also when garbled.
pub fn marks(request: std.json.Value) ?Marks {
    const params = request.object.get("params") orelse .null;
    const own: ?std.json.ObjectMap = if (params == .object and approval_policy.fromAgent(params.object)) params.object else null;
    const field = request.object.get(FIELD) orelse .null;
    if (field == .null) return if (own) |object| .{ .first = object } else null;
    return .{ .first = if (field == .object) field.object else .empty, .second = own };
}

pub const Marks = struct {
    first: std.json.ObjectMap,
    second: ?std.json.ObjectMap = null,

    pub fn says(self: Marks, name: []const u8) bool {
        if ((self.first.get(name) orelse .null) != .null) return true;
        return if (self.second) |second| (second.get(name) orelse .null) != .null else false;
    }

    pub fn text(self: Marks, name: []const u8) ?[]const u8 {
        for ([_]?std.json.ObjectMap{ self.first, self.second }) |from| {
            const value = (from orelse continue).get(name) orelse continue;
            if (value == .string) return value.string;
        }
        return null;
    }
};

test "a request says whether an agent makes it" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plain = "{\"id\":1,\"method\":\"chat.thread.get\",\"params\":{\"a\":\"}\"}}";
    const parse = struct {
        fn run(a: std.mem.Allocator, text: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
        }
    }.run;
    try std.testing.expect(marks(try parse(arena, plain)) == null);

    const marked = try markAlloc(allocator, plain, .{ .chat_key = "k" });
    defer allocator.free(marked);
    const request = try parse(arena, marked);
    try std.testing.expectEqualStrings("}", request.object.get("params").?.object.get("a").?.string);
    try std.testing.expectEqualStrings("k", marks(request).?.first.get(chat_keys.FIELD).?.string);
    try std.testing.expect(marks(request).?.first.get("caller_token") == null);

    // The app gets no key.
    current = .{ .chat_key = "k", .caller_token = "t", .ticket = "n", .over_mcp = true, .agent_access = "supervised", .agent_run = "none" };
    defer current = null;
    const to_app = (try markedForAppAlloc(allocator, "{}")).?;
    defer freeMarked(allocator, to_app);
    try std.testing.expectEqualStrings("{,\"caller\":{\"via_agent\":true,\"via_mcp\":true,\"agent_access\":\"supervised\",\"agent_run\":\"none\"}}", to_app);
    current = null;
    try std.testing.expect(try markedForAppAlloc(allocator, "{}") == null);

    // The marks other calls carry in their params count too, and so does a garbled field.
    try std.testing.expect(marks(try parse(arena, "{\"params\":{\"via_mcp\":true}}")) != null);
    for ([_][]const u8{ "{\"caller\":true}", "{\"caller\":{}}", "{\"caller\":false}" }) |text| try std.testing.expect(marks(try parse(arena, text)) != null);
}
