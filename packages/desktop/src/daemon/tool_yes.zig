//! The person's yes before a supervised chat uses one of Verde's tools that acts
//! with the person's rights: terminals, processes, panes, links, schedules, and
//! messages into chats with full access. For the browser: daemon/page_yes.zig.
//!
//! - Verde asks whichever agent it is. An agent that asks by itself may have
//!   been told to stop asking, and Verde can't see that.
//! - Each yes counts for one call. An Enter right after an approved text for the
//!   same terminal belongs to that text.
//! - The bridge (cli/main.zig) looks up what a call would hit, asks here, and
//!   looks again before it goes on. A message is held in the daemon itself, and
//!   only the very request that was shown goes through (`digest`).

const std = @import("std");
const access_level = @import("access_level.zig");
const page_yes = @import("page_yes.zig");
const provider_types = @import("../providers/types.zig");

/// `Ask` in, `page_yes.Reply` out. For the bridge only, which then looks for the
/// answer and withdraws with `page_yes.METHOD`.
pub const METHOD = "chat.tool.yes";
/// Begins the id of every such request.
pub const CALL_ID = "verde-tool";
/// The error code of a message that waits for a yes. Its data is `Waits`, and
/// the same request once more is sent after the yes.
pub const NEEDED = "needs_yes";
pub const Waits = struct { turn_id: []const u8, call_id: []const u8 };

pub const Ask = struct {
    tool: []const u8,
    arguments: std.json.Value = .null,
    at: At = .{},
};

/// What the call would hit, as the bridge or the daemon found it.
pub const At = struct {
    workspace_id: []const u8 = "",
    workspace_name: []const u8 = "",
    /// Which terminal, chat or file it is, to tell it from another one.
    id: []const u8 = "",
    /// "terminal", "chat", "browser" or "file".
    kind: []const u8 = "",
    title: []const u8 = "",
    folder: []const u8 = "",
    command: ?[]const u8 = null,
    files: []const []const u8 = &.{},
    /// A saved schedule's target.
    target: std.json.Value = .null,

    /// Whether a yes for `self` is one for `now` too. A terminal's title changes
    /// with what runs in it.
    pub fn same(self: At, now: At) bool {
        for ([_][2][]const u8{ .{ self.workspace_id, now.workspace_id }, .{ self.id, now.id }, .{ self.kind, now.kind }, .{ self.command orelse "", now.command orelse "" } }) |pair|
            if (!std.mem.eql(u8, pair[0], pair[1])) return false;
        return self.command == null or std.mem.eql(u8, self.folder, now.folder);
    }
};

pub const CHANGED = "What this call is about changed while the user was asked, so nothing was done. Look again before you go on.";
pub const NOT_THERE = "Verde doesn't find what this call names, so the user wasn't asked and nothing was done.";
pub const PROCESS_CHANGED = "The command of this process changed after the user was asked, so it wasn't started. Look at the process again before you go on.";

/// An Enter that late isn't taken for a part of the text any more.
pub const ENTER_MS = 60_000;

/// Whether the key is an Enter and nothing else.
pub fn isEnter(arguments: std.json.Value) bool {
    if (arguments != .object) return false;
    for ([_][]const u8{ "ctrl", "alt", "shift", "super" }) |name| switch (arguments.object.get(name) orelse .null) {
        .null => {},
        .bool => |held| if (held) return false,
        else => return false,
    };
    const key = textOf(arguments, "key");
    const chord = textOf(arguments, "chord");
    if ((key == null) == (chord == null)) return false;
    return std.ascii.eqlIgnoreCase(key orelse chord.?, "enter");
}

/// Whether an Enter after this text sends it, and nothing did before.
pub fn leavesEnter(text: []const u8) bool {
    return std.mem.indexOfAny(u8, text, "\r\n") == null;
}

pub const Digest = [std.crypto.hash.sha2.Sha256.digest_length]u8;

/// Stands for a whole request.
pub fn digest(arena: std.mem.Allocator, method: []const u8, params: std.json.Value) error{OutOfMemory}!Digest {
    const text = try std.json.Stringify.valueAlloc(arena, params, .{});
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(method);
    hash.update("\x00");
    hash.update(text);
    return hash.finalResult();
}

/// What the card says. Null for a tool this isn't about.
pub fn card(arena: std.mem.Allocator, ask: Ask, asker: page_yes.Asker) error{OutOfMemory}!?provider_types.ApprovalDetails {
    const print = std.fmt.allocPrint;
    const is = struct {
        fn is(tool: []const u8, name: []const u8) bool {
            return std.mem.eql(u8, tool, name);
        }
    }.is;
    const at = ask.at;
    var notes: std.ArrayList([]const u8) = .empty;
    var details: provider_types.ApprovalDetails = .{ .agent = asker.agent, .kind = .tool };
    const place = if (at.workspace_name.len > 0) try print(arena, " in workspace \"{s}\"", .{at.workspace_name}) else "";
    const folder = if (at.folder.len == 0) "" else if (is(at.folder, ".")) ", in the workspace's folder" else try print(arena, ", folder {s}", .{at.folder});

    if (is(ask.tool, "write_surface_text")) {
        const text = textOf(ask.arguments, "text") orelse "";
        details.kind = .command;
        details.asks = "wants to type into a terminal";
        details.command = text;
        try notes.append(arena, try print(arena, "Terminal: \"{s}\"{s}{s}.", .{ at.title, place, folder }));
        try notes.append(arena, if (leavesEnter(text)) "An Enter right after it is part of this yes." else "It contains an Enter, so it can run right away.");
    } else if (is(ask.tool, "send_terminal_key")) {
        details.asks = "wants to press a key in a terminal";
        var keys: std.ArrayList(u8) = .empty;
        for ([_][]const u8{ "ctrl", "alt", "shift", "super" }) |name| if (ask.arguments == .object) {
            const held = ask.arguments.object.get(name) orelse continue;
            if (held == .bool and held.bool) try keys.print(arena, "{s}+", .{name});
        };
        try keys.appendSlice(arena, textOf(ask.arguments, "chord") orelse textOf(ask.arguments, "key") orelse "");
        details.name = try print(arena, "Press {s}", .{keys.items});
        try notes.append(arena, try print(arena, "Terminal: \"{s}\"{s}{s}.", .{ at.title, place, folder }));
    } else if (is(ask.tool, "start_process") or is(ask.tool, "restart_process") or is(ask.tool, "stop_process")) {
        details.kind = .command;
        details.asks = if (is(ask.tool, "start_process")) "wants to start a process" else if (is(ask.tool, "restart_process")) "wants to restart a process" else "wants to stop a process";
        details.command = at.command orelse "";
        try notes.append(arena, try print(arena, "Process: \"{s}\"{s}{s}.", .{ at.title, place, folder }));
        if (!is(ask.tool, "stop_process")) try notes.append(arena, "It runs with your rights, outside every sandbox.");
    } else if (is(ask.tool, "close_pane")) {
        details.asks = "wants to close a pane";
        details.name = if (at.title.len > 0) try print(arena, "Close the {s} \"{s}\"", .{ at.kind, at.title }) else try print(arena, "Close the {s}", .{at.kind});
        if (place.len > 0) try notes.append(arena, try print(arena, "It is{s}.", .{place}));
        if (is(at.kind, "terminal")) try notes.append(arena, "What runs in this terminal may end.");
    } else if (is(ask.tool, "publish_link") or is(ask.tool, "update_link")) {
        const update = is(ask.tool, "update_link");
        details.asks = if (update) "wants to replace files on the internet" else "wants to publish files on the internet";
        details.name = if (update) try print(arena, "Replace what {s} shows with {s}", .{ textOf(ask.arguments, "slug") orelse "", at.folder }) else try print(arena, "Publish {s}", .{at.folder});
        var input: std.json.ObjectMap = .empty;
        for ([_][]const u8{ "title", "name" }) |name| if (textOf(ask.arguments, name)) |text| try input.put(arena, name, .{ .string = text });
        var files: std.json.Array = .init(arena);
        for (at.files) |file| try files.append(.{ .string = file });
        try input.put(arena, "files", .{ .array = files });
        details.input = .{ .object = input };
        try notes.append(arena, try print(arena, "{d} {s}, as they are now. Anyone who has the address can open them for 24 hours.", .{ at.files.len, if (at.files.len == 1) "file" else "files" }));
    } else if (is(ask.tool, "create_schedule") or is(ask.tool, "update_schedule") or is(ask.tool, "run_schedule") or is(ask.tool, "delete_schedule")) {
        details.kind = .command;
        details.asks = if (is(ask.tool, "create_schedule"))
            "wants to create a schedule"
        else if (is(ask.tool, "update_schedule"))
            "wants to change a schedule"
        else if (is(ask.tool, "run_schedule"))
            "wants to run a schedule now"
        else
            "wants to delete a schedule";
        // What a run tells its agent. A change of anything else keeps it.
        details.command = textOf(ask.arguments, "prompt") orelse at.command orelse "";
        const name = textOf(ask.arguments, "name");
        if (at.title.len > 0) {
            try notes.append(arena, try print(arena, "Schedule: \"{s}\".", .{at.title}));
            if (textOf(ask.arguments, "prompt") != null) try notes.append(arena, "This is its new prompt.");
        } else try notes.append(arena, try print(arena, "Schedule: \"{s}\".", .{name orelse ""}));
        if (is(ask.tool, "create_schedule") or is(ask.tool, "update_schedule")) {
            var rest: std.json.ObjectMap = .empty;
            for ([_][]const u8{ "name", "repeat", "target", "enabled", access_level.FIELD }) |field| if (ask.arguments == .object) {
                const value = ask.arguments.object.get(field) orelse continue;
                if (value != .null) try rest.put(arena, field, value);
            };
            if (rest.count() > 0) details.input = .{ .object = rest };
        } else if (at.target != .null) {
            var rest: std.json.ObjectMap = .empty;
            try rest.put(arena, "target", at.target);
            details.input = .{ .object = rest };
        }
    } else return null;
    try notes.append(arena, "The yes counts for this one time.");
    if (asker.unproven) try notes.append(arena, UNPROVEN);
    details.notes = notes.items;
    // A lock screen can show it, and nobody says yes there without the rest.
    details.push = try print(arena, "{s} (open to see more)", .{details.asks.?["wants to ".len..]});
    return details;
}

const UNPROVEN = "Verde can't tell which program asks. It may be another one than this chat's.";

pub const Message = struct {
    /// "" for one on another computer.
    chat_title: []const u8 = "",
    /// The name the chat gets with it.
    new_title: ?[]const u8 = null,
    workspace_name: []const u8 = "",
    computer: ?[]const u8 = null,
    text: []const u8,
    /// It is only put into the chat's text field.
    draft: bool = false,
    /// What comes with the text, such as pictures, or a setting that isn't the
    /// chat's.
    besides: ?std.json.Value = null,
    /// Where it works for this message, when that isn't the chat's own folder.
    folders: []const []const u8 = &.{},
    own_folder: []const u8 = "",
    /// A field of the request that the card can't explain. Nobody says yes then.
    unknown: ?[]const u8 = null,
};

/// What a field of a message is to the person who is asked about it.
pub const Field = enum {
    /// It changes nothing in what the chat does, or the card says it in words.
    plain,
    /// Always on the card.
    shown,
    /// On the card when the chat has another.
    setting,
    folder,
    /// The agent's own conversation behind the chat. Another one can't be shown.
    conversation,
};

/// Null for a field nobody has decided about.
pub fn fieldOf(name: []const u8) ?Field {
    const lists = [_]struct { Field, []const []const u8 }{
        // Which message and chat, the text and the name.
        .{ .plain, &.{ "turn_id", "steer_id", "message_id", "mutation", "workspace_id", "local_thread_id", "host", "prompt", "text", "append", "thread_title", "rename_to", "title" } },
        // Who sends it and hears of it, which Verde checks itself.
        .{ .plain, &.{ "task_owner", "parent_thread_id", "parent_local_thread_id", "parent_workspace_id", "link", "caller_token", "chat_key", "via_agent", "via_mcp", "codex_call", "opencode_session", "agent_access", "agent_conversations", "on_behalf_of" } },
        // How it is delivered. The chat's own level counts, whatever is named.
        .{ .plain, &.{ "access_mode", "harness", "reasoning_changed", "require_provider_ready", "followup_if_queued", "_from_agent", "_held_to_supervised" } },
        .{ .shown, &.{ "image_paths", "images", "attachments", "files", "reply_to", "issue", "cursor_model_params_json" } },
        .{ .setting, &.{ "provider", "model", "model_ref", "reasoning_effort", "reasoning_variant", "opencode_reasoning_variant", "fast_mode" } },
        .{ .folder, &.{ "project_path", "cwd", "repository_id", "relative_cwd" } },
        .{ .conversation, &.{"provider_thread_id"} },
    };
    for (lists) |list| for (list[1]) |known| if (std.mem.eql(u8, known, name)) return list[0];
    return null;
}

/// For a message into a chat with full access.
pub fn messageCard(arena: std.mem.Allocator, message: Message, asker: page_yes.Asker) error{OutOfMemory}!provider_types.ApprovalDetails {
    const print = std.fmt.allocPrint;
    var notes: std.ArrayList([]const u8) = .empty;
    const where = if (message.computer) |computer| try print(arena, " on {s}", .{computer}) else if (message.workspace_name.len > 0) try print(arena, " in workspace \"{s}\"", .{message.workspace_name}) else "";
    try notes.append(arena, try print(arena, "Chat: \"{s}\"{s}.", .{ message.chat_title, where }));
    if (message.new_title) |title| try notes.append(arena, try print(arena, "It gives that chat a new name: \"{s}\".", .{title}));
    for (message.folders) |folder| try notes.append(arena, try print(arena, "For this message it works in another folder: \"{s}\".", .{folder}));
    if (message.folders.len > 0) try notes.append(arena, try print(arena, "That chat's own folder: \"{s}\".", .{message.own_folder}));
    try notes.append(arena, if (message.draft)
        "It is put into that chat's text field and not sent. That chat has full access."
    else
        "That chat has full access: it does what the message says without asking.");
    try notes.append(arena, "The yes counts for this one message.");
    if (asker.unproven) try notes.append(arena, UNPROVEN);
    return .{
        .agent = asker.agent,
        .kind = .command,
        .asks = if (message.draft) "wants to write a draft into a chat with full access" else "wants to send a message to a chat with full access",
        .command = message.text,
        .input = message.besides,
        .notes = notes.items,
        .missing = if (message.unknown) |field| try print(arena, "Verde can't say what \"{s}\" in this message does, so you can only say no here.", .{field}) else null,
        .push = "write into a chat with full access (open to see more)",
    };
}

fn textOf(arguments: std.json.Value, name: []const u8) ?[]const u8 {
    if (arguments != .object) return null;
    const value = arguments.object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

test "an Enter is only an Enter, and only what it is about makes two calls the same" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { []const u8, bool }{
        .{ "{\"key\":\"enter\"}", true },                   .{ "{\"chord\":\"Enter\"}", true },
        .{ "{\"key\":\"enter\",\"ctrl\":false}", true },    .{ "{\"key\":\"enter\",\"ctrl\":true}", false },
        .{ "{\"key\":\"enter\",\"shift\":\"no\"}", false }, .{ "{\"chord\":\"ctrl+enter\"}", false },
        .{ "{\"key\":\"enter\",\"chord\":\"up\"}", false }, .{ "{\"key\":\"tab\"}", false },
        .{ "{}", false },                                   .{ "null", false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], isEnter(try std.json.parseFromSliceLeaky(std.json.Value, arena, case[0], .{})));
    }
    try std.testing.expect(leavesEnter("make") and !leavesEnter("make\n") and !leavesEnter("a\rb"));

    const terminal: At = .{ .workspace_id = "ws", .id = "s-1", .kind = "terminal", .title = "zsh", .folder = "/a" };
    var now = terminal;
    now.title = "make";
    now.folder = "/b";
    try std.testing.expect(terminal.same(now));
    now.id = "s-2";
    try std.testing.expect(!terminal.same(now));
    const process: At = .{ .workspace_id = "ws", .id = "web", .kind = "process", .command = "run", .folder = "/a" };
    for ([_]struct { []const u8, []const u8, bool }{ .{ "run", "/a", true }, .{ "run it", "/a", false }, .{ "run", "/b", false } }) |case| {
        now = process;
        now.command = case[0];
        now.folder = case[1];
        try std.testing.expectEqual(case[2], process.same(now));
    }
}
