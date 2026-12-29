//! Who runs a command that asks the daemon, `verde` or `verde-daemon`: a person
//! or an agent, and what the agent's shell says of the turn it comes from.

const std = @import("std");
const builtin = @import("builtin");
const agent_origin = @import("../platform/agent_origin.zig");
const agent_runs = @import("../platform/agent_runs.zig");
const request_caller = @import("request_caller.zig");

pub const Caller = struct { via_agent: bool, token: ?[]const u8 };

/// Whether `verde live chat approve` or `stop` runs for an agent, which must
/// then prove its chat like an MCP call does. A person at a prompt, in a script or over
/// SSH notices nothing. platform/agent_origin.zig lists what this misses.
pub fn caller(io: std.Io) Caller {
    const token = getenvSlice("VERDE_CALLER_TOKEN") orelse "";
    if (token.len > 0) return .{ .via_agent = true, .token = token };
    const marked = getenvSlice(agent_origin.ENV_NAME) != null;
    const at_prompt = std.Io.File.stdin().isTty(io) catch false;
    return .{ .via_agent = agent_origin.startedByAgent(marked, at_prompt), .token = null };
}

/// Tells the daemon when an agent runs this command, `verde` or `verde-daemon`,
/// and what its shell says of the turn it comes from.
pub fn markRequests(io: std.Io) void {
    const who = caller(io);
    if (who.via_agent) request_caller.current = agent(who.token);
}

threadlocal var shell_conversations: [512]u8 = undefined;

/// An agent's command, with what its shell says of the turn it comes from. The
/// slices stay good until this thread asks again.
pub fn agent(token: ?[]const u8) request_caller.Agent {
    var ids: std.Io.Writer = .fixed(&shell_conversations);
    for (agent_origin.CONVERSATION_ENV) |name| ids.print("{s} ", .{getenvSlice(name) orelse continue}) catch break;
    const number = getenvSlice(agent_runs.ENV_NAME) orelse "";
    return .{
        .caller_token = token,
        .agent_access = getenvSlice(agent_origin.ACCESS_ENV),
        .agent_conversations = if (ids.end > 0) ids.buffered() else null,
        // Without the mark it is an agent that a person started, or one whose
        // settings pass nothing on.
        .agent_run = if (number.len > 0) number else if (getenvSlice(agent_origin.ENV_NAME) != null) agent_runs.MARKED else null,
    };
}

test "an agent's command says what its shell knows of the turn" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const c = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    // The one who runs the tests may be an agent too.
    agent_origin.ownEnvironmentForTest();
    for (agent_origin.AGENT_ENV) |name| _ = c.unsetenv(name);
    const allocator = std.testing.allocator;
    const plain = try request_caller.markAlloc(allocator, "{}", agent(null));
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("{,\"caller\":{\"via_agent\":true}}", plain);

    _ = c.setenv(agent_origin.ACCESS_ENV, "supervised", 1);
    _ = c.setenv("CODEX_THREAD_ID", "kid", 1);
    _ = c.setenv("CODEX_SESSION_ID", "chat", 1);
    defer for (agent_origin.AGENT_ENV) |name| {
        _ = c.unsetenv(name);
    };
    const shell = agent(null);
    try std.testing.expectEqualStrings("supervised", shell.agent_access.?);
    try std.testing.expectEqualStrings("kid chat ", shell.agent_conversations.?);
    // The number of its run, or that it has none although Verde started it.
    try std.testing.expect(shell.agent_run == null);
    _ = c.setenv(agent_origin.ENV_NAME, "1", 1);
    try std.testing.expectEqualStrings(agent_runs.MARKED, agent(null).agent_run.?);
    _ = c.setenv(agent_runs.ENV_NAME, "vrn1_x", 1);
    try std.testing.expectEqualStrings("vrn1_x", agent(null).agent_run.?);
}

fn getenvSlice(name: [:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}
