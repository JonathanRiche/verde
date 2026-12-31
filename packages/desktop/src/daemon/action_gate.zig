//! What an agent in a supervised chat may do with Verde's own tools.
//!
//! Verde's tools act outside every agent's sandbox: they type into terminals,
//! click in the signed-in browser, start processes. So before each of them that
//! needs the person's yes Verde asks itself: about pages in daemon/page_yes.zig,
//! about everything else in daemon/tool_yes.zig. Where there is nobody to ask it
//! refuses, and says what the person can do. That an agent asks by itself counts
//! for nothing here: many skip it once the person allowed the tool for good.
//! Limits that hold for every supervised chat are here too: no pointer input,
//! no address that isn't a website, nothing on Verde's own pages, no lease or
//! terminal of somebody else's.
//!
//! - The daemon knows who calls (`toolCaller` in terminal/sessionizer.zig), and
//!   the desktop app, which does much of the work, doesn't. So the bridge asks
//!   here before a tool starts. No answer means no.
//! - A caller that can't be told apart counts as the most limited chat it could
//!   be. With no supervised chat at work nothing changes for anybody.
//! - What writes into another chat, answers for the person, picks a folder or
//!   names a parent is checked in the daemon, where it is done (`writesIntoChat`,
//!   `namesParent`).
//!
//! This holds back an agent that uses what Verde gives it. A program the agent
//! writes itself, talking to Verde's sockets as if it were the person, is not
//! covered. It needs a shell, which asks or is closed off in every agent but Pi.

const std = @import("std");
const provider_types = @import("../providers/types.zig");
const usage = @import("../providers/usage.zig");
const page_yes = @import("page_yes.zig");
const access_protocol = @import("headless").access_protocol;

pub const Chat = @import("caller_token.zig").Caller;

/// `{tool, arguments}` or, for the `verde` command, `{command}` in; `Answer` out.
pub const METHOD = "chat.tool.check";

/// The daemon puts this into the params: a supervised agent wrote this, and
/// nobody was asked. It may not end up with full access, also later. The value
/// is the folder that agent works in, or true when that isn't known.
pub const HELD = "_held_to_supervised";

pub const Caller = struct {
    /// It is a supervised chat's agent, or could be.
    supervised: bool = false,
    who: enum {
        /// The chat proved which one it is.
        chat,
        /// Nothing says which program calls.
        unplaced,
        /// The turn that this call belongs to has ended.
        over,
        /// The `verde` command, which never says.
        command,
    } = .chat,
    /// The chat, when it is known or there is only one it could be.
    chat: ?Chat = null,
    provider: ?provider_types.Provider = null,
    /// Where that chat works.
    folder: ?[]const u8 = null,
};

pub const Answer = struct {
    refusal: ?[]const u8 = null,
    /// The bridge leaves out what this chat may not see, and what lets a call
    /// skip the person.
    supervised: bool = false,
    /// Owner of the leases it takes.
    chat: ?[]const u8 = null,
    /// Comes before every script a tool runs in a page (`pageGuardAlloc`).
    page_guard: ?[]const u8 = null,
    /// The bridge asks the person before each page (daemon/page_yes.zig).
    page_yes: bool = false,
    /// The same for what isn't about a page (daemon/tool_yes.zig). False for
    /// something of its own; an older daemon doesn't say.
    asks: ?bool = null,
    /// The daemon makes this call itself when `verde mcp` hands it over
    /// (mcp/hand_over.zig). An older one doesn't say.
    hand_over: bool = false,
    /// For a command: it could come from work for a limited device.
    for_device: bool = false,

    /// What a command may tell of the user's browser.
    pub fn pages(self: Answer) Pages {
        return if (self.for_device) .nothing else if (self.supervised) .state else .all;
    }
};

pub const Pages = enum {
    all,
    /// What `isBrowserState` names, and nothing of a page or a site.
    state,
    nothing,
};

/// Reads the daemon's response to `METHOD`. Whatever isn't a clear answer is a
/// refusal.
pub fn readAnswer(arena: std.mem.Allocator, response: []const u8) error{OutOfMemory}!Answer {
    const unclear: Answer = .{ .refusal = UNCHECKED, .supervised = true };
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, response, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else unclear;
    if (root != .object) return unclear;
    if (root.object.get("error")) |failure|
        return if (std.mem.eql(u8, textOf(failure, "code") orelse "", "method_not_found")) .{ .refusal = OLDER_SERVICE, .supervised = true } else unclear;
    return std.json.parseFromValueLeaky(Answer, arena, root.object.get("result") orelse return unclear, .{ .ignore_unknown_fields = true }) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else unclear;
}

/// What a yes would be about.
const Act = enum {
    read_page,
    use_page,
    type_text,
    process,
    close_pane,
    publish,
    schedule,
    write_chat,
    answer,
    app,
    access,
    unknown,

    fn text(self: Act) struct { []const u8, []const u8 } {
        return switch (self) {
            .read_page => .{ "reading the user's browser", "paste the text here or attach a picture of the page" },
            .use_page => .{ "acting in the user's browser", "do this in the browser themselves" },
            .type_text => .{ "typing into a terminal", "type it there themselves" },
            .process => .{ "starting or stopping a process", "do that in Verde themselves" },
            .close_pane => .{ "closing a pane that this chat didn't open", "close it themselves" },
            .publish => .{ "publishing files on the internet", "publish them themselves" },
            .schedule => .{ "changing or running a schedule", "do that in Verde themselves" },
            .write_chat => .{ "writing into a chat that has full access", "send the message there themselves" },
            .answer => .{ "answering for the user", "answer themselves" },
            .app => .{ "changing something in the Verde app", "do that themselves" },
            .access => .{ "changing which devices can reach this computer", "do that in Verde themselves" },
            .unknown => .{ "this tool", "do this themselves" },
        };
    }
};

const Use = union(enum) {
    /// Harmless, its own, or checked in the daemon where it is done.
    run,
    ask: Act,
};

const Tool = struct { []const u8, Use };

/// Every tool of Verde's MCP server; a test fails for one that is missing.
/// What each may do was decided with the person who runs the project.
const TOOLS = [_]Tool{
    // Lists, and what a chat says about itself or its own work.
    .{ "list_hosts", .run },                             .{ "list_machines", .run },
    .{ "get_usage", .run },                              .{ "list_models", .run },
    .{ "list_workspaces", .run },                        .{ "list_chat_threads", .run },
    .{ "list_panes", .run },                             .{ "list_linked_chats", .run },
    .{ "list_issues", .run },                            .{ "list_schedules", .run },
    .{ "list_surfaces", .run },                          .{ "list_processes", .run },
    .{ "list_links", .run },                             .{ "list_decisions", .run },
    .{ "get_client_info", .run },                        .{ "runtime_pair_status", .run },
    .{ "check_command", .run },                          .{ "inspect_process", .run },
    .{ "wait_for_process", .run },                       .{ "ask_user", .run },
    .{ "report_chat_blocked", .run },                    .{ "report_chat_milestone", .run },
    .{ "react", .run },                                  .{ "mark_reviewed", .run },
    .{ "clear_linked_chats", .run },                     .{ "present_chat", .run },
    // Asks the person already.
    .{ "request_workspace", .run },
    // Only its own (`limitRefusal`).
                         .{ "acquire_lease", .run },
    .{ "release_lease", .run },                          .{ "notify_surface", .run },
    .{ "clear_surface_attention", .run },
    // Private things, as a supervised agent reads files without asking. The
    // browser's state without its pages (`isBrowserState`).
                   .{ "read_chat_thread", .run },
    .{ "tail_chat_turn", .run },                         .{ "get_chat_draft", .run },
    .{ "read_issue", .run },                             .{ "inspect_surface", .run },
    .{ "read_surface_screen", .run },                    .{ "tail_surface_output", .run },
    .{ "tail_process_logs", .run },                      .{ "browser_status", .run },
    // The signed-in browser.
    .{ "inspect_browser_page", .{ .ask = .read_page } }, .{ "capture_browser_screenshot", .{ .ask = .read_page } },
    .{ "click_browser_element", .{ .ask = .use_page } }, .{ "type_browser_text", .{ .ask = .use_page } },
    .{ "open_browser", .{ .ask = .use_page } },          .{ "open_browser_tab", .{ .ask = .use_page } },
    .{ "navigate_browser", .{ .ask = .use_page } },      .{ "restart_browser", .{ .ask = .use_page } },
    .{ "reset_browser", .{ .ask = .use_page } },         .{ "evaluate_browser_js", .{ .ask = .use_page } },
    .{ "browser_pointer_input", .{ .ask = .use_page } },
    // The user's rights, outside every sandbox.
    .{ "write_surface_text", .{ .ask = .type_text } },
    .{ "send_terminal_key", .{ .ask = .type_text } },    .{ "start_process", .{ .ask = .process } },
    .{ "restart_process", .{ .ask = .process } },        .{ "stop_process", .{ .ask = .process } },
    .{ "close_pane", .{ .ask = .close_pane } },          .{ "publish_link", .{ .ask = .publish } },
    .{ "update_link", .{ .ask = .publish } },            .{ "create_schedule", .{ .ask = .schedule } },
    .{ "update_schedule", .{ .ask = .schedule } },       .{ "run_schedule", .{ .ask = .schedule } },
    .{ "delete_schedule", .{ .ask = .schedule } },
    // An empty tab, and taking back what was published.
          .{ "add_workspace_tab", .run },
    .{ "unpublish_link", .run },
    // Checked where it is done: the level and folder of the other chat, and
    // that only the person approves.
                            .{ "open_chat", .run },
    .{ "send_chat_message", .run },                      .{ "queue_chat_followup", .run },
    .{ "stop_chat_turn", .run },                         .{ "set_chat_draft", .run },
    .{ "approve_chat_turn", .run },
    // For companions, about chats they look after.
                         .{ "answer_question", .run },
    // The person confirms in the app: the bridge drops the field that skips it.
    .{ "pair_runtime", .run },
    // A companion can only change herself, and it is listed and can be undone.
    // `propose_routine` shows a card unless the person let her make routines
    // freely. It is meant that way.
                              .{ "remember", .run },
    .{ "forget", .run },                                 .{ "journal", .run },
    .{ "commit", .run },                                 .{ "resolve_commitment", .run },
    .{ "checkpoint", .run },                             .{ "record_decision", .run },
    .{ "update_decision", .run },                        .{ "resolve_decision", .run },
    .{ "propose_routine", .run },                        .{ "finish_setup", .run },
    .{ "set_autonomy", .run },                           .{ "set_scope", .run },
    .{ "update_soul", .run },                            .{ "update_user", .run },
    .{ "update_profile", .run },                         .{ "add_rule", .run },
    .{ "update_rule", .run },                            .{ "remove_rule", .run },
    .{ "create_skill", .run },                           .{ "update_skill", .run },
    .{ "remove_skill", .run },
};

pub fn toolNames() [TOOLS.len][]const u8 {
    var names: [TOOLS.len][]const u8 = undefined;
    for (&names, TOOLS) |*name, tool| name.* = tool[0];
    return names;
}

/// Null for a tool nobody decided about, which counts as one to ask for.
pub fn toolUse(tool: []const u8) ?Use {
    for (TOOLS) |known| if (std.mem.eql(u8, known[0], tool)) return known[1];
    return null;
}

/// Tools that write into a chat. The daemon only lets them reach one with full
/// access when the agent asked first (`asksForTools`).
const WRITES_INTO_CHAT = [_][]const u8{ "open_chat", "send_chat_message", "queue_chat_followup", "set_chat_draft" };

/// Whether an agent that asks for itself (`asksForTools`) has to ask before
/// `tool`, also when the person has allowed it for good. To let Verde ask
/// before a tool instead, return false for it here; how the agent's own
/// question then goes away is described in `providers/grok_tool_hook.zig`.
pub fn agentMustAsk(tool: []const u8) bool {
    @setEvalBranchQuota(1_000_000);
    const use = toolUse(tool) orelse return true;
    // Verde asks itself.
    if (needsPageYes(tool) or needsToolYes(tool)) return false;
    if (use == .ask) return true;
    for (WRITES_INTO_CHAT) |name| if (std.mem.eql(u8, name, tool)) return true;
    return false;
}

/// The names of all tools with `agentMustAsk`.
pub const ASKED_TOOLS = names: {
    @setEvalBranchQuota(1_000_000);
    var names: []const []const u8 = &.{};
    for (TOOLS) |tool| if (agentMustAsk(tool[0])) {
        names = names ++ .{tool[0]};
    };
    break :names names;
};

/// Whether `tool` may run a script in a page.
pub fn runsInPage(tool: []const u8) bool {
    const use = toolUse(tool) orelse return true;
    return use == .ask and (use.ask == .read_page or use.ask == .use_page or use.ask == .unknown);
}

/// Whether the bridge has to ask the daemon before it runs `tool`: for a yes, or
/// because the answer or the arguments depend on who calls.
pub fn needsCheck(tool: []const u8) bool {
    const use = toolUse(tool) orelse return true;
    if (use == .ask) return true;
    for ([_][]const u8{ "browser_status", "acquire_lease", "release_lease", "notify_surface", "clear_surface_attention", "pair_runtime", "set_chat_draft" }) |name|
        if (std.mem.eql(u8, name, tool)) return true;
    return false;
}

/// What the `verde` command can do through the desktop app or the daemon, by the
/// method's name, and the tool an agent can use instead.
const Command = struct { []const u8, Act, ?[]const u8 };
const COMMANDS = [_]Command{
    // The desktop app.
    .{ "browser.open", .use_page, "open_browser" },                 .{ "browser.navigate", .use_page, "navigate_browser" },
    .{ "browser.tabOpen", .use_page, "open_browser_tab" },          .{ "browser.restart", .use_page, "restart_browser" },
    .{ "browser.reset", .use_page, "reset_browser" },               .{ "browser.eval", .use_page, "evaluate_browser_js" },
    .{ "browser.pointerDown", .use_page, "click_browser_element" }, .{ "browser.pointerMove", .use_page, "click_browser_element" },
    .{ "browser.pointerUp", .use_page, "click_browser_element" },   .{ "browser.pasteTextFocused", .use_page, "type_browser_text" },
    .{ "browser.status", .read_page, "browser_status" },            .{ "browser.screenshot", .read_page, "capture_browser_screenshot" },
    .{ "browser.copyFocused", .read_page, "inspect_browser_page" }, .{ "terminal.write", .type_text, "write_surface_text" },
    .{ "terminal.key", .type_text, "send_terminal_key" },           .{ "process.start", .process, "start_process" },
    .{ "process.stop", .process, "stop_process" },                  .{ "process.restart", .process, "restart_process" },
    .{ "stack.start", .process, "start_process" },                  .{ "stack.stop", .process, "stop_process" },
    .{ "stack.restart", .process, "restart_process" },              .{ "pane.close", .close_pane, "close_pane" },
    .{ "chat.send", .write_chat, "send_chat_message" },             .{ "chat.followup", .write_chat, "queue_chat_followup" },
    .{ "chat.draft.set", .write_chat, "set_chat_draft" },           .{ "chat.draft.append", .write_chat, "set_chat_draft" },
    .{ "chat.approve", .answer, "approve_chat_turn" },              .{ "runtime.pair", .app, "pair_runtime" },
    // Published by the command itself.
    .{ "links.publish", .publish, "publish_link" },
    // The daemon.
                    .{ "session.create", .type_text, null },
    .{ "session.write", .type_text, "write_surface_text" },         .{ "session.kill", .type_text, null },
    .{ "session.cleanup", .type_text, null },                       .{ "chat.shell.run", .type_text, null },
    .{ "schedule.create", .schedule, "create_schedule" },           .{ "schedule.update", .schedule, "update_schedule" },
    .{ "schedule.run", .schedule, "run_schedule" },                 .{ "schedule.delete", .schedule, "delete_schedule" },
    .{ "companion.ask", .write_chat, null },                        .{ "chat.tasks.resume", .write_chat, null },
    // Which devices get in, and which don't any more.
    .{ "daemon.access.pairing.create", .access, null },             .{ "daemon.access.pairing.revoke", .access, null },
    .{ "daemon.access.pairing.request.submit", .access, null },     .{ "daemon.access.peer_intro.authorize", .access, null },
    .{ "peer.introduce.grant", .access, null },                     .{ "peer.introduce.accept", .access, null },
    .{ "daemon.access.device.revoke", .access, null },              .{ "device.revoke", .access, null },
    .{ "device.self.revoke", .access, null },                       .{ "daemon.connect.login", .access, null },
    .{ "daemon.connect.link", .access, null },                      .{ "daemon.connect.unlink", .access, null },
    .{ "daemon.connect.logout", .access, null },
};

/// What the desktop app only shows, or a command needs for itself. Anything it
/// can do that is in neither list is refused while a supervised chat works.
pub const APP_READS = [_][]const u8{
    "status",                 "capabilities",           "workspaces",                 "projects",            "panes",
    "active",                 "inspect",                "threads",                    "terminals",           "herdr.status",
    "surfaces",               "surface.list",           "surface.inspect",            "processes",           "workspace.identity",
    "chat.open.validate",     "chat.present",           "chat.status",                "chat.transcript",     "chat.draft.get",
    // Its own rule: the daemon stops the turn, or says who may.
    "chat.stop",              "palette.list",           "terminal.tail",              "terminal.screen",     "process.list",
    "process.inspect",        "process.logs",           "stack.status",               "workspace.processes", "workspace.checkCommand",
    "workspace.acquireLease", "workspace.releaseLease", "workspace.waitForResources", "runtime.pair.status", "tab.add",
    // What an agent's own terminal says about itself.
    "surface.clearAttention", "notification.create",    "notification.update",        "notification.clear",
};

pub const Commanded = struct { act: Act, tool: ?[]const u8 };

/// What an agent's `verde` command would do through this method of the daemon,
/// or null when it is free to.
pub fn daemonCommand(method: []const u8) ?Commanded {
    for (COMMANDS) |command| if (std.mem.eql(u8, command[0], method)) return .{ .act = command[1], .tool = command[2] };
    return null;
}

/// The same for a method of the desktop app, where an unknown one is not free.
pub fn appCommand(method: []const u8) ?Commanded {
    for (APP_READS) |name| if (std.mem.eql(u8, name, method)) return null;
    return daemonCommand(method) orelse .{ .act = .app, .tool = null };
}

/// A supervised agent would rename a chat with full access.
pub const RENAME = "That chat has full access, so a supervised chat can't give it another name. Nothing was changed or sent. Leave the title out, or let the user rename it.";

pub const REMOTE = "remote.hosts.call";
pub const DRAFT = "chat.draft.set";

/// Whether this daemon method puts an agent's words into a chat.
pub fn writesIntoChat(method: []const u8) bool {
    for ([_][]const u8{ "chat.turn.start", "chat.turn.steer", "chat.turn.mid_task_reply", "chat.followup", "chat.subagent.open", DRAFT, REMOTE }) |name|
        if (std.mem.eql(u8, name, method)) return true;
    return false;
}

/// The daemon puts this into the params of a message that joins a turn: an agent
/// sent it.
pub const FROM_AGENT = "_from_agent";

pub fn isFromAgent(params: std.json.Value) bool {
    return params == .object and (params.object.get(FROM_AGENT) orelse .null) != .null;
}

/// Whether what comes of a call reports to the chat it names as a parent.
pub fn namesParent(method: []const u8) bool {
    for ([_][]const u8{ "chat.thread.upsert", "chat.links.create", "chat.subagent.open", "chat.turn.start", "chat.turn.steer", "chat.followup", "schedule.create", "schedule.update" }) |name|
        if (std.mem.eql(u8, name, method)) return true;
    return false;
}

pub fn isHeld(params: std.json.Value) bool {
    if (params != .object) return false;
    const value = params.object.get(HELD) orelse return false;
    return value == .string or (value == .bool and value.bool);
}

/// The folder in `HELD`.
pub fn heldFolder(params: std.json.Value) ?[]const u8 {
    if (params != .object) return null;
    return switch (params.object.get(HELD) orelse .null) {
        .string => |folder| folder,
        else => null,
    };
}

/// An answer steers the chat that asked as much as a message does.
pub const ANSWER = "This answer wasn't given: the chat that asked has full access, and this one is supervised. The question is still open. Ask the user instead: call answer_question for it again with escalate=true and a short title, ask and why, and without answers.";
/// The user left this one to the companion.
pub const DELEGATED_ANSWER = "This answer wasn't given: the chat that asked has full access, and this one is supervised, so you can only pick from the answers the question offers. It is still open. Pick one of them, or give the question back to the user: call answer_question again with escalate=true and without answers.";

/// Only the app has all of it (`state.snapshot.replace`).
pub const WHOLE_STATE = "Only the Verde app itself saves its whole state, so nothing was changed. Use Verde's tools for what you want to change.";

/// To what Verde asks the user, where nobody else may answer.
pub const PERSONS_ANSWER = "Only the user can answer this, in Verde itself, so nothing was changed. It still waits for them.";

/// Answers that the app, the web and the phones give for the user. No tool and
/// no command does.
const PERSONS_ANSWERS = [_][]const u8{ "daemon.access.pairing.request.decide", "access.signin.list", "access.signin.decide", "access.signin.revoke" };

/// To what a new device does to get in, which Verde's gateway passes on.
pub const DEVICES_OWN = "Only the device that is being paired can do this, through Verde's gateway. Nothing was done.";

const DEVICES_CALLS = [_][]const u8{
    "daemon.access.pairing.exchange", "daemon.access.pairing.request.poll", "daemon.connect.bootstrap.consume",
    "daemon.access.signin.submit",    "daemon.access.signin.poll",          "daemon.access.signin.cancel",
};

/// To what the user changes in the app, on the web or on a phone.
pub const ONLY_APP = "Only the user can change this, in Verde itself, so nothing was changed. Tell them what you would change and why.";
/// To a companion's own tools, from anybody else.
pub const COMPANIONS_OWN = "Only the companion herself can do this, and Verde can't tell that it is her who calls. Nothing was changed. If you are her, pass your caller_token.";

pub const CompanionUse = enum {
    /// Changes nothing. For everybody.
    read,
    /// Hers. Her token says that it is her. For the app her id does.
    by_token,
    /// Hers too, named by her chat, which has to be the one that calls.
    by_chat,
    /// `daemonCommand` says who may.
    by_level,
    /// The user's answer to what she asks for.
    answer,
    /// No tool and no command does it.
    app,
};

/// Every companion method. One that isn't here is the app's until it is added.
pub const COMPANION_METHODS = [_]struct { []const u8, CompanionUse }{
    .{ "companion.list", .read },                      .{ "companion.activity.list", .read },
    .{ "companion.memory.read", .read },               .{ "companion.crew.list", .read },
    .{ "companion.needs_you.list", .read },            .{ "companion.rule.list", .read },
    .{ "companion.commitment.list", .read },           .{ "companion.snapshot.get", .read },
    .{ "companion.decision.list", .read },             .{ "companion.decision.settings.get", .read },
    .{ "companion.skill.list", .read },                .{ "companion.skill.read", .read },
    .{ "companion.change.get", .read },                .{ "companion.change.for_tool", .read },
    .{ "companion.file.list", .read },                 .{ "companion.rule.upsert", .by_token },
    .{ "companion.rule.delete", .by_token },           .{ "companion.commitment.create", .by_token },
    .{ "companion.commitment.update", .by_token },     .{ "companion.snapshot.set", .by_token },
    .{ "companion.decision.create", .by_token },       .{ "companion.decision.update", .by_token },
    .{ "companion.decision.resolve", .by_token },      .{ "companion.self.create_skill", .by_token },
    .{ "companion.self.update_skill", .by_token },     .{ "companion.self.remove_skill", .by_token },
    .{ "companion.memory.remember", .by_chat },        .{ "companion.memory.forget", .by_chat },
    .{ "companion.journal.append", .by_chat },         .{ "companion.routine.propose", .by_chat },
    .{ "companion.access.request", .by_chat },         .{ "companion.self.update_soul", .by_chat },
    .{ "companion.self.update_user", .by_chat },       .{ "companion.self.update_profile", .by_chat },
    .{ "companion.self.set_autonomy", .by_chat },      .{ "companion.self.set_scope", .by_chat },
    .{ "companion.self.finish_setup", .by_chat },      .{ "companion.ask", .by_level },
    .{ "companion.routine.resolve", .answer },         .{ "companion.access.resolve", .answer },
    .{ "companion.self_change.resolve", .answer },     .{ "companion.create", .app },
    .{ "companion.update", .app },                     .{ "companion.delete", .app },
    .{ "companion.set_active", .app },                 .{ "companion.new_conversation", .app },
    .{ "companion.memory.write", .app },               .{ "companion.memory.undo", .app },
    .{ "companion.skill.write", .app },                .{ "companion.skill.remove", .app },
    .{ "companion.decision.settings.set", .app },      .{ "companion.brain.switch", .app },
    .{ "companion.delegation.list", .read },           .{ "companion.decision.audit.list", .read },
    .{ "companion.delegation.upsert", .app },          .{ "companion.delegation.delete", .app },
    .{ "companion.decision.audit.record", .by_token },
};

/// Null for a method that isn't a companion's.
pub fn companionUse(method: []const u8) ?CompanionUse {
    if (!std.mem.startsWith(u8, method, "companion.")) return null;
    for (COMPANION_METHODS) |entry| if (std.mem.eql(u8, entry[0], method)) return entry[1];
    return .app;
}

/// To what goes to a provider's conversation past Verde's turns.
pub const VERDES_TURNS = "Only Verde itself can do this, so nothing was done. To write to a chat use send_chat_message, and to stop its turn stop_chat_turn.";

const PAST_TURNS = [_][]const u8{ "provider.thread.steer", "provider.thread.interrupt" };

/// What the user sets about the providers, and ends for them.
const PROVIDER_SETTINGS = [_][]const u8{ "provider.hooks.set", "provider.mcp.set", "provider.codex.background.terminate" };

/// Why no agent does this, whatever access its chat has. Null when one may.
pub fn agentRefusal(method: []const u8) ?[]const u8 {
    for (PERSONS_ANSWERS) |name| if (std.mem.eql(u8, name, method)) return PERSONS_ANSWER;
    for (DEVICES_CALLS) |name| if (std.mem.eql(u8, name, method)) return DEVICES_OWN;
    for (PAST_TURNS) |name| if (std.mem.eql(u8, name, method)) return VERDES_TURNS;
    for (PROVIDER_SETTINGS) |name| if (std.mem.eql(u8, name, method)) return ONLY_APP;
    return switch (companionUse(method) orelse return null) {
        .app => ONLY_APP,
        .answer => PERSONS_ANSWER,
        .read, .by_token, .by_chat, .by_level => null,
    };
}

pub const POINTER = "Clicking at a position isn't available in a supervised chat, because nobody could tell what it would hit. Name the element instead: find it with inspect_browser_page, then use click_browser_element.";
pub const ADDRESS = "A supervised chat can only open web addresses that start with http:// or https://. Nothing was opened.";
pub const NOT_WEB = "A supervised chat can only read and use pages on the web. This one isn't, so nothing was done.";
pub const OWN_PAGE = "This is one of Verde's own pages, where the browser counts as the user. A supervised chat can't open, read or use it, so nothing was done. Use Verde's other tools, or ask the user.";
pub const FORCE = "A supervised chat can't take a lease away from somebody else. Nothing was changed. Wait until it is released, or ask the user.";
pub const LEASE_OWNER = "A supervised chat can only take and release leases of its own. Leave owner out, or use this chat's thread ID. Nothing was changed.";
pub const LEASE_UNPLACED = "Verde can't tell which chat asks, and something supervised is running, so no lease was released. It ends by itself when its time is up.";
pub const SURFACE = "A supervised chat can't put a notice on a terminal or chat that isn't its own, or clear one there. Nothing was changed.";
pub const APPROVE = "This turn is supervised, so only the user can approve a tool request. It is still waiting for them. You can deny it or stop that chat.";
pub const DRAFT_PANE = "In a supervised chat, name the chat with workspace_id and local_thread_id instead of pane_id. Verde has to know which chat this text is for. Nothing was changed.";
pub const PARENT = "A supervised chat can't put a chat under another chat that has full access, because what the new one reports would go there. Nothing was done. Name your own chat as parent_thread_id, or leave it out.";
pub const FOLDER = "A supervised chat can only have work done in its own folder and in the folders of a workspace that's open on this computer, and not in hidden ones. This folder isn't one of them, or Verde doesn't know this workspace. Nothing was sent. The user can open that folder as a workspace, or send the message themselves.";
/// When it changed after the call was checked.
pub const RAISED = "This chat works with full access by now, so nothing was sent.";
/// From the bridge, when the daemon can't say.
pub const UNCHECKED = "Verde can't check right now whether this chat may do that, so nothing was done. Try again in a moment.";
pub const OLDER_SERVICE = "Verde was updated, but its background service is still the older version and can't check whether this chat may do that. Nothing was done. The user can update it with \"Restart background service\" in Verde's command palette. It ends work that is running.";

pub const Facts = struct {
    /// Where Verde itself answers (`isOwnPage`).
    own_pages: []const []const u8 = &.{},
    /// This computer's name, as in the address of its own pages.
    hostname: []const u8 = "",
    /// The caller started the chat that the pane shows.
    own_pane: bool = false,
};

/// Why `caller` may not make this call, or null. In `arena` or static.
pub fn toolRefusal(arena: std.mem.Allocator, caller: Caller, tool: []const u8, arguments: std.json.Value, facts: Facts) error{OutOfMemory}!?[]const u8 {
    if (!caller.supervised) return null;
    if (limitRefusal(caller, tool, arguments, facts)) |text| return text;
    const act: Act = switch (toolUse(tool) orelse Use{ .ask = .unknown }) {
        .run => return null,
        .ask => |act| act,
    };
    if (act == .close_pane and facts.own_pane) return null;
    // Verde asks, if there is a turn to ask in. There is no card for a tool that
    // nobody decided about.
    return if (canBeAsked(caller) and act != .unknown) null else try askRefusal(arena, caller, act, null);
}

fn isPageAct(act: Act) bool {
    return act == .read_page or act == .use_page;
}

/// Whether there is one chat whose person a card would reach. Which program
/// calls may still not be proven.
pub fn canBeAsked(caller: Caller) bool {
    return caller.chat != null and (caller.who == .chat or caller.who == .unplaced);
}

/// Whether the person has to say yes to what this tool does with a page.
pub fn needsPageYes(tool: []const u8) bool {
    const use = toolUse(tool) orelse return false;
    return use == .ask and isPageAct(use.ask);
}

/// Why there is nobody to ask about the browser.
pub fn pageRefusal(arena: std.mem.Allocator, caller: Caller, reads: bool) error{OutOfMemory}![]const u8 {
    return askRefusal(arena, caller, if (reads) .read_page else .use_page, null);
}

/// Whether the person has to say yes to what this tool does elsewhere.
pub fn needsToolYes(tool: []const u8) bool {
    const use = toolUse(tool) orelse return false;
    return use == .ask and !isPageAct(use.ask);
}

/// Whether the desktop app does the work of this tool and does it only for the
/// daemon when a supervised chat asks (`appCommand`).
pub fn actsInApp(tool: []const u8) bool {
    if (needsPageYes(tool)) return true;
    for ([_][]const u8{ "browser_status", "pair_runtime" }) |name| if (std.mem.eql(u8, name, tool)) return true;
    const use = toolUse(tool) orelse return false;
    return use == .ask and switch (use.ask) {
        .type_text, .process, .close_pane => true,
        else => false,
    };
}

/// Why there is nobody to ask about such a tool.
pub fn yesRefusal(arena: std.mem.Allocator, caller: Caller, tool: []const u8) error{OutOfMemory}![]const u8 {
    const use = toolUse(tool) orelse Use{ .ask = .unknown };
    return askRefusal(arena, caller, if (use == .ask) use.ask else .unknown, null);
}

/// The same for the `verde` command, which every running chat could have run.
pub fn commandRefusal(arena: std.mem.Allocator, caller: Caller, command: Commanded) error{OutOfMemory}!?[]const u8 {
    if (!caller.supervised) return null;
    return try askRefusal(arena, caller, command.act, command.tool);
}

/// Why a tool call that reached the daemon isn't done: it has no yes left there.
pub fn unansweredRefusal(arena: std.mem.Allocator, caller: Caller, command: Commanded) error{OutOfMemory}![]const u8 {
    const tool = command.tool orelse return askRefusal(arena, caller, command.act, null);
    if (!canBeAsked(caller)) return askRefusal(arena, caller, command.act, null);
    return std.fmt.allocPrint(arena, "The user hasn't said yes to exactly this, so nothing was done. Use Verde's tool {s}: Verde then asks the user, and each yes counts for one call.", .{tool});
}

/// Why a supervised agent's words don't go into a chat with full access.
pub fn writeRefusal(arena: std.mem.Allocator, caller: Caller) error{OutOfMemory}![]const u8 {
    return askRefusal(arena, caller, .write_chat, if (caller.who == .command) "send_chat_message" else null);
}

pub fn opensAddress(tool: []const u8) bool {
    for ([_][]const u8{ "open_browser", "open_browser_tab", "navigate_browser" }) |name| if (std.mem.eql(u8, name, tool)) return true;
    return false;
}

fn askRefusal(arena: std.mem.Allocator, caller: Caller, act: Act, tool: ?[]const u8) error{OutOfMemory}![]const u8 {
    const what, const instead = act.text();
    return switch (caller.who) {
        .chat => std.fmt.allocPrint(arena, "This turn is supervised, so {s} needs the user's yes, and Verde can't ask for that here. Nothing was done. The user can {s}, or give this chat full access and send a new message.", .{ what, instead }),
        .unplaced => std.fmt.allocPrint(arena, "Verde can't tell which program asks, and something supervised is running, so {s} needs the user's yes, and Verde can't ask for that here. Nothing was done. The user can {s}. If this chat is supervised, they can also give it full access and send a new message. If not, try again when that is done.", .{ what, instead }),
        .over => std.fmt.allocPrint(arena, "The turn that this call belongs to is over, so nobody could be asked about {s}. Nothing was done. The user can {s}, or send this chat a new message.", .{ what, instead }),
        .command => if (tool) |name|
            std.fmt.allocPrint(arena, "Verde can't tell which chat runs this command, and something supervised is running, so nothing was done. Use Verde's tool {s} instead: a tool call can say which chat it comes from. Or let the user {s}.", .{ name, instead })
        else
            std.fmt.allocPrint(arena, "Verde can't tell which chat runs this command, and something supervised is running, so nothing was done. Try again when that is done, or let the user {s}.", .{instead}),
    };
}

pub fn agentName(provider: ?provider_types.Provider) []const u8 {
    const known = provider orelse return "this agent";
    return if (known == .custom_acp) "this agent" else usage.providerLabel(known);
}

/// What no supervised chat may do, whether its agent asked or not.
fn limitRefusal(caller: Caller, tool: []const u8, arguments: std.json.Value, facts: Facts) ?[]const u8 {
    const is = struct {
        fn is(a: []const u8, names: []const []const u8) bool {
            for (names) |name| if (std.mem.eql(u8, a, name)) return true;
            return false;
        }
    }.is;
    if (is(tool, &.{"browser_pointer_input"})) return POINTER;
    if (opensAddress(tool)) {
        const url = textOf(arguments, "url") orelse return null;
        if (!isWebAddress(url)) return ADDRESS;
        if (isOwnPage(url, facts)) return OWN_PAGE;
        return null;
    }
    if (is(tool, &.{ "acquire_lease", "release_lease" })) {
        if (flag(arguments, "force")) return FORCE;
        const owner = textOf(arguments, "owner");
        const chat = caller.chat orelse
            // Taking one harms nobody.
            return if (is(tool, &.{"release_lease"})) LEASE_UNPLACED else null;
        if (owner) |name| if (!isOwnLease(name, chat.thread_id)) return LEASE_OWNER;
        return null;
    }
    if (is(tool, &.{ "notify_surface", "clear_surface_attention" })) {
        const named = textOf(arguments, "session_id") orelse textOf(arguments, "session") orelse return null;
        const chat = caller.chat orelse return SURFACE;
        return if (std.mem.eql(u8, named, chat.thread_id)) null else SURFACE;
    }
    if (is(tool, &.{"set_chat_draft"}) and textOf(arguments, "local_thread_id") == null) return DRAFT_PANE;
    return null;
}

/// `<thread>`, or `<thread>#<what for>` as `verde lease run` writes it.
fn isOwnLease(owner: []const u8, thread_id: []const u8) bool {
    if (!std.mem.startsWith(u8, owner, thread_id)) return false;
    return owner.len == thread_id.len or owner[thread_id.len] == '#';
}

/// Whether the browser takes this for a page on the web. One without a scheme
/// gets `https://`.
pub fn isWebAddress(url: []const u8) bool {
    const trimmed = std.mem.trim(u8, url, &std.ascii.whitespace);
    for (trimmed) |byte| if (std.ascii.isControl(byte)) return false;
    // A browser skips more slashes, so the site would be read wrongly here.
    for ([_][]const u8{ "http://", "https://" }) |scheme| if (std.ascii.startsWithIgnoreCase(trimmed, scheme))
        return trimmed.len > scheme.len and std.mem.indexOfScalar(u8, "/\\?#", trimmed[scheme.len]) == null;
    if (std.mem.startsWith(u8, trimmed, "\\")) return false;
    // The app opens these as they are (`hasUriScheme`), a number behind the
    // colon or not.
    for ([_][]const u8{ "about:", "data:", "file:", "blob:", "javascript:", "mailto:" }) |scheme| if (std.ascii.startsWithIgnoreCase(trimmed, scheme)) return false;
    if (std.mem.indexOf(u8, trimmed, "://") != null) return false;
    // `host:port` is one, any other scheme is not.
    const end = std.mem.indexOfAny(u8, trimmed, "/?#") orelse trimmed.len;
    const colon = std.mem.indexOfScalar(u8, trimmed[0..end], ':') orelse return end > 0;
    const port = trimmed[colon + 1 .. end];
    if (colon == 0 or port.len == 0) return false;
    for (port) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

pub const GATEWAY_PORT = 7420;

/// Whether Verde itself answers at `url`: on this computer, or at one of
/// `facts.own_pages`, this computer's other addresses and those of paired ones.
/// `pageGuardAlloc` looks again in the page, after every redirect.
pub fn isOwnPage(url: []const u8, facts: Facts) bool {
    const asked = Site.parse(url) orelse return false;
    if (asked.port == GATEWAY_PORT and isThisComputer(asked.host, facts.hostname)) return true;
    for (facts.own_pages) |page| {
        const own = Site.parse(page) orelse continue;
        if (asked.port == own.port and std.ascii.eqlIgnoreCase(asked.host, own.host)) return true;
        // Its own gateway, however this computer is called there.
        if (asked.port == own.port and isThisComputer(own.host, facts.hostname) and isThisComputer(asked.host, facts.hostname)) return true;
    }
    return false;
}

/// A script for the start of every script of a supervised chat's tools. It
/// throws where Verde itself answers, by the same addresses as `isOwnPage`, for
/// whatever is served there. Verde's pages at an address nobody knows about say
/// themselves what they are. The browser writes numbers and names in one form.
pub fn pageGuardAlloc(arena: std.mem.Allocator, facts: Facts) error{OutOfMemory}![]const u8 {
    var sites: std.ArrayList([]const u8) = .empty;
    var ports: std.ArrayList([]const u8) = .empty;
    try ports.append(arena, std.fmt.comptimePrint("{d}", .{GATEWAY_PORT}));
    for (facts.own_pages) |page| {
        const own = Site.parse(page) orelse continue;
        try sites.append(arena, try std.ascii.allocLowerString(arena, try std.fmt.allocPrint(arena, "{s}:{d}", .{ own.host, own.port })));
        if (isThisComputer(own.host, facts.hostname)) try ports.append(arena, try std.fmt.allocPrint(arena, "{d}", .{own.port}));
    }
    var script: std.Io.Writer.Allocating = .init(arena);
    const w = &script.writer;
    writeGuard(w, sites.items, ports.items, try std.ascii.allocLowerString(arena, facts.hostname)) catch return error.OutOfMemory;
    return script.written();
}

fn writeGuard(w: *std.Io.Writer, sites: []const []const u8, ports: []const []const u8, hostname: []const u8) !void {
    try w.print("{{const say=(text,code)=>{{throw Object.assign(new Error(text),{{code}})}},own=()=>say({f},'verde_page');", .{std.json.fmt(OWN_PAGE, .{})});
    try w.print("if(!/^(https?|about):$/.test(location.protocol))say({f},'not_a_web_page');", .{std.json.fmt(NOT_WEB, .{})});
    try w.print("const host=location.hostname.replace(/\\.$/,''),port=location.port||(location.protocol==='https:'?'443':'80'),name={f};", .{std.json.fmt(hostname, .{})});
    try w.print("if({f}.includes(host+':'+port))own();", .{std.json.fmt(sites, .{})});
    try w.print("if({f}.includes(port)&&(/^(localhost|.*\\.localhost|[\\d.]+|\\[.*\\])$/.test(host)||name&&(host===name||host.startsWith(name+'.'))))own();", .{std.json.fmt(ports, .{})});
    try w.writeAll("if(document.querySelector('meta[name=\"application-name\"][content=\"Verde\"]')||document.title==='Sign in to Verde')own();}");
}

/// Where this computer's gateways said they answer (`GatewayHere`). Whoever has
/// said nothing for a while is gone.
pub const Gateways = struct {
    const STAYS_MS = 4 * access_protocol.GATEWAY_HERE_EVERY_MS;
    const Entry = struct { port: u16 = 0, origin: [300]u8 = undefined, origin_len: usize = 0, said_ms: i64 = 0 };

    entries: [8]Entry = @splat(.{}),

    pub fn note(self: *Gateways, here: access_protocol.GatewayHere, now_ms: i64) void {
        var slot = &self.entries[0];
        for (&self.entries) |*entry| {
            if (entry.port == here.port) {
                slot = entry;
                break;
            }
            if (entry.port == 0 or entry.said_ms < slot.said_ms) slot = entry;
        }
        slot.* = .{ .port = here.port, .said_ms = now_ms };
        const origin = here.https_origin orelse return;
        if (origin.len > slot.origin.len) return;
        @memcpy(slot.origin[0..origin.len], origin);
        slot.origin_len = origin.len;
    }

    pub fn addTo(self: *const Gateways, arena: std.mem.Allocator, pages: *std.ArrayList([]const u8), now_ms: i64) error{OutOfMemory}!void {
        for (&self.entries) |*entry| {
            if (entry.port == 0 or now_ms - entry.said_ms > STAYS_MS) continue;
            try pages.append(arena, try std.fmt.allocPrint(arena, "http://localhost:{d}", .{entry.port}));
            if (entry.origin_len > 0) try pages.append(arena, try arena.dupe(u8, entry.origin[0..entry.origin_len]));
        }
    }
};

pub const Site = struct {
    host: []const u8,
    port: u16,

    pub fn parse(url: []const u8) ?Site {
        const trimmed = std.mem.trim(u8, url, &std.ascii.whitespace);
        const at = std.mem.indexOf(u8, trimmed, "://");
        const secure = at == null or !std.ascii.eqlIgnoreCase(trimmed[0..at.?], "http");
        const rest = if (at) |index| trimmed[index + 3 ..] else trimmed;
        // A browser reads `\` as `/`.
        var authority = rest[0 .. std.mem.indexOfAny(u8, rest, "/\\?#") orelse rest.len];
        if (std.mem.lastIndexOfScalar(u8, authority, '@')) |index| authority = authority[index + 1 ..];
        if (authority.len == 0) return null;
        const default: u16 = if (secure) 443 else 80;
        const host_end = if (authority[0] == '[') (std.mem.indexOfScalar(u8, authority, ']') orelse return null) + 1 else std.mem.indexOfScalar(u8, authority, ':') orelse authority.len;
        const port_text = std.mem.trimStart(u8, authority[host_end..], ":");
        return .{
            .host = std.mem.trimEnd(u8, authority[0..host_end], "."),
            .port = if (port_text.len == 0) default else std.fmt.parseInt(u16, port_text, 10) catch return null,
        };
    }
};

fn isThisComputer(host: []const u8, hostname: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.ascii.endsWithIgnoreCase(host, ".localhost")) return true;
    if (host.len > 0 and host[0] == '[') return true;
    // Other spellings that a browser turns into a plain name.
    for (host) |byte| if (byte == '%' or !std.ascii.isAscii(byte)) return true;
    // Every number counts, also `127.1`, `0` or one in the local network: only
    // Verde's own port is asked about here.
    for (host) |byte| {
        if (!std.ascii.isHex(byte) and byte != '.' and byte != 'x' and byte != 'X') break;
    } else if (host.len > 0 and std.ascii.isDigit(host[0])) return true;
    if (hostname.len == 0 or !std.ascii.startsWithIgnoreCase(host, hostname)) return false;
    return host.len == hostname.len or host[hostname.len] == '.';
}

/// What a supervised chat may read of the answer of a browser tool: the state,
/// the pane and how many tabs there are. The rest holds titles and addresses of
/// all tabs, and what other chats' scripts returned.
pub fn isBrowserState(field: []const u8) bool {
    for ([_][]const u8{
        "accepted",         "runtime_kind",         "presentation_kind",   "runtime_initialized", "capabilities", "status",
        "visible",          "presentation",         "suspended",           "workspace_index",     "workspace_id", "pane_id",
        "active_tab_index", "tab_index",            "tab_count",           "activated",           "loaded",       "load_state",
        "recovery",         "moved_from_workspace", "web_process_failure",
    }) |name| if (std.mem.eql(u8, name, field)) return true;
    return false;
}

/// `browser`, the browser as the desktop app describes it, without the rest.
pub fn browserStateOnly(arena: std.mem.Allocator, browser: std.json.ObjectMap) error{OutOfMemory}!std.json.ObjectMap {
    var state: std.json.ObjectMap = .empty;
    if (browser.get("tabs")) |tabs| if (tabs == .array) try state.put(arena, "tab_count", .{ .integer = @intCast(tabs.array.items.len) });
    for (browser.keys(), browser.values()) |name, value| if (isBrowserState(name)) try state.put(arena, name, value);
    return state;
}

/// What the desktop app answered to a method in `APP_READS`, for an agent that
/// may be told `pages`. Null when there is nothing to leave out.
pub fn withoutPagesAlloc(allocator: std.mem.Allocator, method: []const u8, response: []const u8, pages: Pages) !?[]u8 {
    if (pages == .all) return null;
    const asks = std.mem.indexOf(u8, response, "\"" ++ page_yes.CALL_ID) != null;
    const browses = tellsOfPages(method);
    if (!asks and !browses) return null;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try std.json.parseFromSliceLeaky(std.json.Value, arena, response, .{ .parse_numbers = false });
    if (root != .object) return error.InvalidResponse;
    if (asks) try page_yes.hideQuestions(arena, &root);
    if (browses) if (root.object.getPtr("result")) |result| {
        if (result.* != .object) return error.InvalidResponse;
        if (result.object.getPtr("browser")) |browser| {
            if (pages == .nothing or browser.* != .object) {
                _ = result.object.orderedRemove("browser");
            } else browser.* = .{ .object = try browserStateOnly(arena, browser.object) };
        }
    };
    return try std.json.Stringify.valueAlloc(allocator, root, .{});
}

/// Whether the answer of this method in `APP_READS` holds the browser's state.
pub fn tellsOfPages(method: []const u8) bool {
    return std.mem.eql(u8, method, "status");
}

/// A workspace's saved layout (state/workspace_layout.zig) in an answer.
pub const LAYOUT = "workspace_layout_json";

/// That layout without which sites its browsers show and have shown.
pub fn layoutWithoutPagesAlloc(arena: std.mem.Allocator, layout: []const u8) error{OutOfMemory}![]const u8 {
    var root = std.json.parseFromSliceLeaky(std.json.Value, arena, layout, .{ .parse_numbers = false }) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else "{}";
    if (root != .object) return "{}";
    const panes = root.object.getPtr("panes") orelse return layout;
    if (panes.* != .array) return "{}";
    for (panes.array.items) |*pane| {
        const kind = textOf(pane.*, "kind") orelse "";
        for ([_][]const u8{ "chat", "terminal", "file" }) |other| {
            if (std.mem.eql(u8, kind, other)) break;
        } else if (pane.* == .object) {
            // Where the pane is, and no text but its kind.
            var place: std.json.ObjectMap = .empty;
            for (pane.object.keys(), pane.object.values()) |name, value| switch (value) {
                .string, .array, .object => if (std.mem.eql(u8, name, "kind")) try place.put(arena, name, value),
                else => try place.put(arena, name, value),
            };
            pane.* = .{ .object = place };
        } else pane.* = .null;
    }
    return std.json.Stringify.valueAlloc(arena, root, .{});
}

/// Does that for every layout in `value`.
pub fn cutLayouts(arena: std.mem.Allocator, value: *std.json.Value) error{OutOfMemory}!void {
    switch (value.*) {
        .array => |items| for (items.items) |*item| try cutLayouts(arena, item),
        .object => |*object| for (object.keys(), object.values()) |name, *item| {
            if (item.* == .string and std.mem.eql(u8, name, LAYOUT)) {
                item.* = .{ .string = try layoutWithoutPagesAlloc(arena, item.string) };
            } else try cutLayouts(arena, item);
        },
        else => {},
    }
}

fn textOf(arguments: std.json.Value, name: []const u8) ?[]const u8 {
    if (arguments != .object) return null;
    const value = arguments.object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn flag(arguments: std.json.Value, name: []const u8) bool {
    if (arguments != .object) return false;
    return switch (arguments.object.get(name) orelse .null) {
        .null => false,
        .bool => |set| set,
        else => true,
    };
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "a tool that needs a yes is refused where nobody was asked, with what the person can do" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const none: std.json.Value = .null;
    const over: Caller = .{ .supervised = true, .who = .over, .chat = .{ .workspace_id = "ws", .thread_id = "c" }, .provider = .codex };
    try testing.expectEqualStrings(
        "The turn that this call belongs to is over, so nobody could be asked about typing into a terminal. Nothing was done. The user can type it there themselves, or send this chat a new message.",
        (try toolRefusal(arena, over, "write_surface_text", none, .{})).?,
    );
    // Where there is a turn, Verde asks there, whichever agent it is.
    for (std.enums.values(provider_types.Provider)) |provider| {
        const asked: Caller = .{ .supervised = true, .chat = over.chat, .provider = provider };
        for (TOOLS) |tool| if (needsToolYes(tool[0])) {
            try testing.expect(needsCheck(tool[0]) and !needsPageYes(tool[0]));
            try testing.expect(try toolRefusal(arena, asked, tool[0], none, .{}) == null);
        };
        // Nobody decided about it yet.
        try testing.expect(try toolRefusal(arena, asked, "a_tool_of_tomorrow", none, .{}) != null);
    }
    try testing.expect(try toolRefusal(arena, .{}, "write_surface_text", none, .{}) == null);
    for ([_][]const u8{ "browser_status", "read_surface_screen", "ask_user", "open_chat" }) |tool| try testing.expect(try toolRefusal(arena, over, tool, none, .{}) == null);
    try testing.expect(needsCheck("a_tool_of_tomorrow") and needsCheck("start_process") and needsCheck("browser_status") and !needsCheck("list_panes"));
    // What it opened it may close.
    try testing.expect(try toolRefusal(arena, over, "close_pane", none, .{}) != null);
    try testing.expect(try toolRefusal(arena, over, "close_pane", none, .{ .own_pane = true }) == null);

    // Every way to say it, for every act: complete, and with nothing left open.
    for (std.enums.values(Act)) |act| for ([_]Caller{ .{ .supervised = true }, .{ .supervised = true, .who = .unplaced }, over, .{ .supervised = true, .who = .command } }) |caller| {
        const text = try askRefusal(arena, caller, act, if (caller.who == .command) "start_process" else null);
        try testing.expect(std.mem.indexOf(u8, text, act.text()[1]) != null and std.mem.endsWith(u8, text, "."));
        try testing.expect(std.mem.indexOf(u8, text, "othing was done") != null);
    };
}

test "an agent asks before what writes into a chat, and not before what is harmless or what Verde asks about" {
    for ([_][]const u8{ "send_chat_message", "open_chat", "a_tool_of_tomorrow" }) |tool| try testing.expect(agentMustAsk(tool));
    // Verde asks about those.
    for ([_][]const u8{ "write_surface_text", "start_process", "click_browser_element", "open_browser", "create_schedule", "publish_link" }) |tool| try testing.expect(!agentMustAsk(tool));
    for ([_][]const u8{ "list_panes", "browser_status", "ask_user", "report_chat_milestone", "acquire_lease", "read_chat_thread" }) |tool| try testing.expect(!agentMustAsk(tool));
    for (WRITES_INTO_CHAT) |tool| try testing.expect(toolUse(tool) != null);
    var count: usize = 0;
    for (TOOLS) |tool| {
        if (agentMustAsk(tool[0])) count += 1;
    }
    try testing.expectEqual(count, ASKED_TOOLS.len);
}

test "what no supervised chat may do, also when its agent asks" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const own: Caller = .{ .supervised = true, .chat = .{ .workspace_id = "ws", .thread_id = "c-1" }, .provider = .claude };
    const unplaced: Caller = .{ .supervised = true, .who = .unplaced };
    for ([_]struct { Caller, []const u8, []const u8, ?[]const u8 }{
        .{ own, "browser_pointer_input", "{}", POINTER },
        .{ own, "open_browser", "{}", null },
        .{ own, "open_browser", "{\"url\":\"https://example.com/a?b\"}", null },
        .{ own, "open_browser_tab", "{\"url\":\"file:///etc/passwd\"}", ADDRESS },
        .{ own, "navigate_browser", "{\"url\":\"http://localhost:7420/\"}", OWN_PAGE },
        .{ own, "acquire_lease", "{\"resource\":\"db\"}", null },
        .{ own, "acquire_lease", "{\"owner\":\"c-1#db\"}", null },
        .{ own, "acquire_lease", "{\"owner\":\"c-10\"}", LEASE_OWNER },
        .{ own, "release_lease", "{\"owner\":\"other\"}", LEASE_OWNER },
        .{ own, "acquire_lease", "{\"force\":true}", FORCE },
        .{ own, "acquire_lease", "{\"force\":\"yes\"}", FORCE },
        .{ own, "acquire_lease", "{\"force\":false}", null },
        .{ unplaced, "acquire_lease", "{}", null },
        .{ unplaced, "release_lease", "{\"lease_id\":\"l\"}", LEASE_UNPLACED },
        .{ own, "notify_surface", "{\"session_id\":\"c-1\"}", null },
        .{ own, "notify_surface", "{\"session_id\":\"c-2\"}", SURFACE },
        .{ own, "clear_surface_attention", "{\"session\":\"c-2\"}", SURFACE },
        .{ unplaced, "notify_surface", "{\"session_id\":\"c-1\"}", SURFACE },
        .{ own, "set_chat_draft", "{\"pane_id\":3}", DRAFT_PANE },
        .{ own, "set_chat_draft", "{\"workspace_id\":\"ws\",\"local_thread_id\":\"c-2\"}", null },
    }) |case| {
        errdefer std.debug.print("{s} {s}\n", .{ case[1], case[2] });
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, case[2], .{});
        try testing.expectEqualDeep(case[3], try toolRefusal(arena, case[0], case[1], arguments, .{}));
        try testing.expect(needsCheck(case[1]));
        // With full access all of it stays as it is.
        try testing.expect(try toolRefusal(arena, .{}, case[1], arguments, .{}) == null);
    }
}

test "only addresses on the web are opened, and none where Verde itself answers" {
    for ([_][]const u8{ "https://a.b", "HTTP://a.b/c", "example.com", "example.com/x:y", "localhost:3000/a", " https://a.b " }) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        try testing.expect(isWebAddress(url));
    }
    for ([_][]const u8{ "", "https://", "file:///a", "FILE:/a", "javascript:alert(1)", "data:text/html,x", "about:blank", "view-source:https://a.b", "chrome://version", "java\nscript:x", ":80", "https:///localhost:7420", "http:/\\localhost:7420", "http://\\localhost:7420", "\\localhost:7420", "file:1", "Data:1", "javascript:1", "example.com/a://b" }) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        try testing.expect(!isWebAddress(url));
    }
    const facts: Facts = .{ .hostname = "desk", .own_pages = &.{ "https://box.ts.net", "http://192.168.1.9:7420/", "https://desk.ts.net:8443" } };
    for ([_][]const u8{
        "http://127.0.0.1:7420",      "localhost:7420/chat",    "http://LOCALHOST.:7420",       "http://a.localhost:7420", "http://[::1]:7420/x",
        "http://127.1:7420",          "http://0:7420",          "http://0x7f000001:7420",       "http://2130706433:7420",  "http://10.0.0.4:7420",
        "http://desk:7420",           "http://desk.local:7420", "https://BOX.ts.net/a",         "https://box.ts.net:443",  "http://user@127.0.0.1:7420/",
        "https://desk.ts.net:8443/a", "https://desk:8443",      "http://127.0.0.1:7420\\@a.b/", "http://%6cocalhost:7420",
    }) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        try testing.expect(isOwnPage(url, facts));
    }
    for ([_][]const u8{ "http://localhost:3000", "https://example.com", "http://example.com:7420", "http://box.ts.net:3000", "http://desktop:7420", "http://a.b/?u=http://localhost:7420" }) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        try testing.expect(!isOwnPage(url, facts));
    }
}

test "a page's own check knows the same addresses, and a gateway that is gone is forgotten" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var gateways: Gateways = .{};
    gateways.note(.{ .port = 7500, .https_origin = "https://Desk.tail.ts.net" }, 1_000);
    gateways.note(.{ .port = 7501 }, 1_000);
    gateways.note(.{ .port = 7501, .https_origin = "https://verde.example:8443" }, 100_000);
    var pages: std.ArrayList([]const u8) = .empty;
    try gateways.addTo(arena, &pages, 100_000);
    const facts: Facts = .{ .hostname = "Desk", .own_pages = pages.items };
    for ([_][]const u8{ "http://127.0.0.1:7500", "https://desk.tail.ts.net/icon.png", "http://desk.local:7501/x", "https://verde.example:8443" }) |url| try testing.expect(isOwnPage(url, facts));
    for ([_][]const u8{ "http://localhost:3000", "https://verde.example", "http://example.com:7500" }) |url| try testing.expect(!isOwnPage(url, facts));
    const guard = try pageGuardAlloc(arena, facts);
    for ([_][]const u8{ "\"desk.tail.ts.net:443\"", "\"verde.example:8443\"", "[\"7420\",\"7501\",\"7500\",\"443\"]", "name=\"desk\"", OWN_PAGE, NOT_WEB }) |part| {
        errdefer std.debug.print("{s} is missing in {s}\n", .{ part, guard });
        try testing.expect(std.mem.indexOf(u8, guard, part) != null);
    }
    pages.clearRetainingCapacity();
    try gateways.addTo(arena, &pages, 1_000 + Gateways.STAYS_MS + 1);
    try testing.expectEqual(@as(usize, 2), pages.items.len);
    // More than there is room for: the ones that spoke last stay.
    for (0..20) |n| gateways.note(.{ .port = @intCast(8_000 + n) }, @intCast(200_000 + n));
    pages.clearRetainingCapacity();
    try gateways.addTo(arena, &pages, 200_020);
    try testing.expectEqual(gateways.entries.len, pages.items.len);
    try testing.expect(isOwnPage("http://localhost:8019", .{ .own_pages = pages.items }) and !isOwnPage("http://localhost:8011", .{ .own_pages = pages.items }));
    // Every tool that runs a script in a page gets the check.
    for ([_][]const u8{ "evaluate_browser_js", "inspect_browser_page", "capture_browser_screenshot", "click_browser_element", "type_browser_text", "open_browser", "a_tool_of_tomorrow" }) |tool| try testing.expect(runsInPage(tool));
    try testing.expect(!runsInPage("start_process") and !runsInPage("list_panes"));
}

test "without a clear answer a tool isn't used" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, ?[]const u8, bool }{
        .{ "{\"ok\":true,\"result\":{\"refusal\":null,\"supervised\":false,\"chat\":null}}", null, false },
        .{ "{\"ok\":true,\"result\":{\"supervised\":true,\"of_tomorrow\":1}}", null, true },
        .{ "{\"ok\":true,\"result\":{\"refusal\":\"no\",\"supervised\":true}}", "no", true },
        .{ "{\"ok\":false,\"error\":{\"code\":\"method_not_found\"}}", OLDER_SERVICE, true },
        .{ "{\"ok\":false,\"error\":{\"code\":\"internal\"}}", UNCHECKED, true },
        .{ "{\"ok\":false,\"error\":7}", UNCHECKED, true },
        .{ "{\"ok\":true}", UNCHECKED, true },
        .{ "{\"ok\":true,\"result\":{\"refusal\":7}}", UNCHECKED, true },
        .{ "[]", UNCHECKED, true },
        .{ "", UNCHECKED, true },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        const answer = try readAnswer(arena, case[0]);
        try testing.expectEqualDeep(case[1], answer.refusal);
        try testing.expectEqual(case[2], answer.supervised);
    }
}

test "a saved layout keeps its panes and says nothing of the browser's sites" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const layout =
        \\{"v":3,"scroll_x":0.5,"panes":[{"id":1,"kind":"chat","thread":0},{"id":2,"kind":"browser","active_tab":0,"tabs":[{"url":"https://tulip.example","title":"tulip","history":["https://tulip.example/a"]}],"new_field":"tulip","docked_tab":1},{"id":3,"kind":"file","path":"/a"},{"id":4,"kind":"of_tomorrow","text":"tulip"}],"root":null}
    ;
    const cut =
        \\{"v":3,"scroll_x":0.5,"panes":[{"id":1,"kind":"chat","thread":0},{"id":2,"kind":"browser","active_tab":0,"docked_tab":1},{"id":3,"kind":"file","path":"/a"},{"id":4,"kind":"of_tomorrow"}],"root":null}
    ;
    try testing.expectEqualStrings(cut, try layoutWithoutPagesAlloc(arena, layout));
    for ([_][]const u8{ "tulip", "[\"tulip\"]", "{\"panes\":{\"tulip\":1}}" }) |garbled| try testing.expectEqualStrings("{}", try layoutWithoutPagesAlloc(arena, garbled));
    var answer: std.json.Value = .{ .object = .empty };
    try answer.object.put(arena, LAYOUT, .{ .string = layout });
    try cutLayouts(arena, &answer);
    try testing.expectEqualStrings(cut, answer.object.get(LAYOUT).?.string);
}

test "the verde command says what it can't do for a supervised chat, and which tool can" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(appCommand("panes") == null and daemonCommand("chat.thread.get") == null);
    // The app may learn something new before anybody decides about it.
    try testing.expect(appCommand("a.method.of.tomorrow") != null and daemonCommand("a.method.of.tomorrow") == null);
    const caller: Caller = .{ .supervised = true, .who = .command };
    try testing.expectEqualStrings(
        "Verde can't tell which chat runs this command, and something supervised is running, so nothing was done. Use Verde's tool start_process instead: a tool call can say which chat it comes from. Or let the user do that in Verde themselves.",
        (try commandRefusal(arena, caller, appCommand("process.start").?)).?,
    );
    try testing.expect(try commandRefusal(arena, .{ .who = .command }, appCommand("process.start").?) == null);
    for (COMMANDS) |command| {
        for (APP_READS) |name| try testing.expect(!std.mem.eql(u8, name, command[0]));
        if (command[2]) |tool| try testing.expect(toolUse(tool) != null);
    }
}
