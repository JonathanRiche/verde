//! Whoever sends the desktop app a command for live control may do there what it
//! may do here. The app can't tell who that is, so it says which process sent
//! the command (ipc/sender_check.zig), and the daemon finds out the rest and
//! answers what goes. The app has no opinion of its own to pass on.
//!
//! No answer makes a person of the sender.

const std = @import("std");
const access_protocol = @import("headless").access_protocol;
const action_gate = @import("action_gate.zig");
const peer_process = @import("../platform/peer_process.zig");

/// `Asked` in, `Answer` out. Only for the app that holds the address for live
/// control.
pub const METHOD = access_protocol.METHOD_APP_SENDER;

pub const Asked = struct {
    /// Null when the system didn't say.
    process: ?peer_process.Process = null,
    /// There is one, and the app couldn't look at it.
    unreadable: ?bool = null,
    /// The command.
    method: []const u8,
    /// What the command says of its sender (`request_caller.FIELD`). It can only
    /// lower what goes, or tell apart the chats that one process serves.
    said: ?std.json.Value = null,
    /// What the app answered it, to have private chats blanked.
    response: ?[]const u8 = null,
};

/// Every field but the last two is always there.
pub const Answer = struct {
    /// False while the daemon doesn't know the app. It may be about to say hello.
    known: bool,
    /// An agent's, whoever started it.
    agent: bool,
    /// What the answer may tell of the user's browser.
    pages: action_gate.Pages,
    /// There are chats that this sender may not read.
    private: bool,
    /// Why nothing is done.
    refusal: ?[]const u8 = null,
    /// `Asked.response` without them.
    response: ?[]const u8 = null,
};

pub const Sender = struct {
    agent: bool,
    /// The chat, and whether it is supervised or can't be told from one that is.
    caller: action_gate.Caller = .{},
    /// It could be work for a limited device.
    for_device: bool = false,
    /// A `verde mcp` that doesn't say what it calls for.
    older_bridge: bool = false,
    /// It came through an app that a supervised chat's agent has started.
    in_agents_app: bool = false,
};

pub const OLDER_BRIDGE = "Verde was updated. Start this chat's agent again to use this tool.";
pub const AGENTS_APP = "This Verde was opened by a supervised chat. Close it and open Verde yourself.";

/// Why the app may not do this for `sender`, or null. In `arena` or static.
pub fn refusal(arena: std.mem.Allocator, sender: Sender, method: []const u8) error{OutOfMemory}!?[]const u8 {
    if (sender.agent) if (toolInstead(method)) |tool|
        return try std.fmt.allocPrint(arena, "The app would take this for the user's own, so nothing was done. Use Verde's tool {s} instead: a tool call says which chat it comes from.", .{tool});
    if (!sender.caller.supervised and !sender.for_device and !sender.in_agents_app) return null;
    const command = action_gate.appCommand(method) orelse return null;
    if (sender.in_agents_app) return AGENTS_APP;
    if (sender.older_bridge) return OLDER_BRIDGE;
    var caller = sender.caller;
    caller.supervised = true;
    if (caller.who == .command) return action_gate.commandRefusal(arena, caller, command);
    return try action_gate.unansweredRefusal(arena, caller, command);
}

pub fn pages(sender: Sender) action_gate.Pages {
    return (action_gate.Answer{ .supervised = sender.caller.supervised or sender.in_agents_app, .for_device = sender.for_device }).pages();
}

/// The tool for what no agent does through the app: it answers a card there as
/// the user, and a message waits there among the user's own.
fn toolInstead(method: []const u8) ?[]const u8 {
    for ([_][]const u8{ "chat.approve", "chat.followup" }) |name| if (std.mem.eql(u8, name, method)) return action_gate.appCommand(method).?.tool;
    return null;
}

/// What the app can do that neither only shows something nor has a tool.
pub const OTHER_COMMANDS_FOR_TEST = [_][]const u8{
    "agent.open",                           "browser.back",                      "browser.blur",                       "browser.close",
    "browser.cutFocused",                   "browser.focus",                     "browser.forward",                    "browser.inspector.enable",
    "browser.inspector.disable",            "browser.inspector.toggle",          "browser.inspector.mode",             "browser.inspector.menuOpen",
    "browser.inspector.menuClose",          "browser.overlay.workspaceMenuOpen", "browser.overlay.workspaceMenuClose", "browser.overlay.sidebarMenuOpen",
    "browser.overlay.sidebarMenuClose",     "browser.overlay.composerMenuOpen",  "browser.overlay.composerMenuClose",  "browser.overlay.workspaceModalOpen",
    "browser.overlay.workspaceModalClose",  "browser.overlay.projectModalOpen",  "browser.overlay.projectModalClose",  "browser.overlay.threadModalOpen",
    "browser.overlay.threadModalClose",     "browser.overlay.imageModalOpen",    "browser.overlay.imageModalClose",    "browser.overlay.transcriptModalOpen",
    "browser.overlay.transcriptModalClose", "browser.owner",                     "browser.place",                      "browser.postJson",
    "browser.reload",                       "browser.selectAllFocused",          "browser.target",                     "browser.toggle",
    "browser.toolbarHit",                   "chat.open",                         "chat.open_subagent",                 "herdr.handoff",
    "herdr.open",                           "herdr.unlink",                      "palette.run",                        "pane.focus",
    "pane.maximize",                        "pane.move",                         "pane.resize",                        "pane.split",
    "surface.focus",                        "tab.select",                        "terminal.open",                      "workspace.archive",
    "workspace.close",                      "workspace.create",                  "workspace.rename",                   "workspace.reopen",
    "workspace.select",
};

test "each command of the app goes as far as whoever sent it" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const with_tool = [_][]const u8{
        "browser.open",        "browser.navigate",    "browser.tabOpen",   "browser.restart", "browser.reset",      "browser.eval",
        "browser.pointerDown", "browser.pointerMove", "browser.pointerUp", "browser.status",  "browser.screenshot", "browser.pasteTextFocused",
        "browser.copyFocused", "terminal.write",      "terminal.key",      "process.start",   "process.stop",       "process.restart",
        "stack.start",         "stack.stop",          "stack.restart",     "pane.close",      "chat.send",          "chat.draft.set",
        "chat.draft.append",   "runtime.pair",        "chat.approve",      "chat.followup",
    };
    try testing.expectEqual(124, action_gate.APP_READS.len + with_tool.len + OTHER_COMMANDS_FOR_TEST.len);
    const chat: action_gate.Chat = .{ .workspace_id = "ws", .thread_id = "c" };
    const supervised: action_gate.Caller = .{ .supervised = true, .chat = chat, .provider = .codex };
    const Sent = struct { []const u8, Sender, bool };
    for ([_]Sent{
        .{ "a program", .{ .agent = false }, false },
        .{ "an agent with full access", .{ .agent = true, .caller = .{ .chat = chat } }, false },
        .{ "a supervised agent", .{ .agent = true, .caller = supervised }, true },
        .{ "its command", .{ .agent = true, .caller = .{ .supervised = true, .who = .command } }, true },
        .{ "one that can't be told", .{ .agent = true, .caller = .{ .supervised = true, .who = .unplaced } }, true },
        .{ "one whose turn is over", .{ .agent = true, .caller = .{ .supervised = true, .who = .over, .chat = chat } }, true },
        .{ "work for a device", .{ .agent = true, .for_device = true, .caller = .{ .chat = chat } }, true },
        .{ "an agent's own app", .{ .agent = false, .in_agents_app = true }, true },
        .{ "an older bridge", .{ .agent = true, .older_bridge = true, .caller = supervised }, true },
    }) |sent| {
        const name, const sender, const limited = sent;
        for (&action_gate.APP_READS) |method| try testing.expect(try refusal(arena, sender, method) == null);
        for (with_tool ++ OTHER_COMMANDS_FOR_TEST) |method| {
            errdefer std.debug.print("{s}: {s}\n", .{ name, method });
            const text = try refusal(arena, sender, method);
            const answers_or_queues = sender.agent and (std.mem.eql(u8, method, "chat.approve") or std.mem.eql(u8, method, "chat.followup"));
            try testing.expectEqual(limited or answers_or_queues, text != null);
            if (answers_or_queues) try testing.expect(std.mem.indexOf(u8, text.?, action_gate.appCommand(method).?.tool.?) != null);
        }
        try testing.expect(try refusal(arena, sender, "not.a.command") == null or limited);
        try testing.expectEqual(@as(action_gate.Pages, if (sender.for_device) .nothing else if (limited) .state else .all), pages(sender));
    }
    const asks: Sender = .{ .agent = true, .caller = supervised };
    try testing.expect(std.mem.indexOf(u8, (try refusal(arena, asks, "terminal.write")).?, "write_surface_text") != null);
    try testing.expectEqualStrings(OLDER_BRIDGE, (try refusal(arena, .{ .agent = true, .caller = supervised, .older_bridge = true }, "terminal.write")).?);
    try testing.expectEqualStrings(AGENTS_APP, (try refusal(arena, .{ .agent = true, .caller = supervised, .older_bridge = true, .in_agents_app = true }, "palette.run")).?);
}
