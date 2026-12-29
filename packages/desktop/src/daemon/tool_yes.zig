//! The person's yes before a supervised chat uses one of Verde's tools that acts
//! with the person's rights: terminals, processes, panes, links, schedules, and
//! messages into chats with full access. For the browser: daemon/page_yes.zig.
//!
//! - Verde asks whichever agent it is. An agent that asks by itself may have
//!   been told to stop asking, and Verde can't see that.
//! - Each yes counts for one call. An Enter right after an approved text for the
//!   same terminal belongs to that text.
//! - The bridge (cli/main.zig) looks up what a call would hit, asks here, and
//!   looks again before it goes on.
//! - What the daemon does itself needs more than the bridge's word: the turn
//!   remembers the yes, and only the very request that was shown uses it up
//!   (`askedRequest`, `sentRequest`, and `digest` for a message).
//! - A schedule has one yes, for every run it makes (`Schedule.covers`). The
//!   daemon looks it up for the card and compares it again before it acts.

const std = @import("std");
const access_level = @import("access_level.zig");
const page_yes = @import("page_yes.zig");
const schedules = @import("schedules.zig");
const provider_types = @import("../providers/types.zig");
const terminal_keys = @import("../terminal/key_chord.zig");

/// `Ask` in, `page_yes.Reply` out. For the bridge only, which then looks for the
/// answer and withdraws with `page_yes.METHOD`.
pub const METHOD = "chat.tool.yes";
/// Begins the id of every such request.
pub const CALL_ID = "verde-tool";
/// The error code of a message that waits for a yes. Its data is `Waits`, and
/// the same request once more is sent after the yes.
pub const NEEDED = "needs_yes";
pub const Waits = struct { turn_id: []const u8, call_id: []const u8 };

/// Whether a request is one of Verde's own, about a page or about its tools. An
/// agent's own request with such an id only counts as one too.
pub fn isOwn(call_id: []const u8) bool {
    return std.mem.startsWith(u8, call_id, CALL_ID) or std.mem.startsWith(u8, call_id, page_yes.CALL_ID);
}

/// For a request to stop something for good or for now, which every device may
/// do itself.
pub const STOP_ID = CALL_ID ++ "-stop";

/// Whether a device that is limited to supervised work can't say yes to it.
pub fn overLimited(call_id: []const u8) bool {
    return isOwn(call_id) and !std.mem.startsWith(u8, call_id, STOP_ID);
}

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
    /// What an agent that a process starts may write to besides.
    added_folders: []const []const u8 = &.{},
    command: ?[]const u8 = null,
    files: []const []const u8 = &.{},

    /// Whether a yes for `self` is one for `now` too. A terminal's title changes
    /// with what runs in it.
    pub fn same(self: At, now: At) bool {
        for ([_][2][]const u8{ .{ self.workspace_id, now.workspace_id }, .{ self.id, now.id }, .{ self.kind, now.kind }, .{ self.command orelse "", now.command orelse "" } }) |pair|
            if (!std.mem.eql(u8, pair[0], pair[1])) return false;
        if (self.command == null) return true;
        if (!std.mem.eql(u8, self.folder, now.folder) or self.added_folders.len != now.added_folders.len) return false;
        for (self.added_folders, now.added_folders) |mine, other| if (!std.mem.eql(u8, mine, other)) return false;
        return true;
    }
};

pub const CHANGED = "What this call is about changed while the user was asked, so nothing was done. Look again before you go on.";
pub const NOT_THERE = "Verde doesn't find what this call names, so the user wasn't asked and nothing was done.";
pub const PROCESS_CHANGED = "The command or the folders of this process changed after the user was asked, so it wasn't started. Look at the process again before you go on.";
pub const PROCESS_NOWHERE = "Verde can't tell which folder this process would run in, so the user wasn't asked and nothing was done. Check its cwd and the folders in verde.toml.";

/// The error code when a schedule isn't what the person was asked about.
pub const SCHEDULE_CHANGED_CODE = "schedule_changed";
pub const SCHEDULE_CHANGED = "The schedule, or the access of its chat, changed after the user was asked, so nothing was done. Look at it again. If you call this tool once more, Verde asks the user about it as it is now.";

/// An Enter that late isn't taken for a part of the text any more.
pub const ENTER_MS = 60_000;
/// A call goes on as soon as it has its yes. After that long it won't come.
pub const REQUEST_MS = 60_000;

/// The daemon puts this into the params of a call that has used up a yes.
pub const TAKEN = "_yes";

pub fn isTaken(params: std.json.Value) bool {
    return params == .object and (params.object.get(TAKEN) orelse .null) != .null;
}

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

/// The request to the daemon that a yes to `ask` lets through, once. Null where
/// the app does it. `shown` stands for the schedule on the card.
pub fn askedRequest(arena: std.mem.Allocator, ask: Ask, shown: []const u8) error{OutOfMemory}!?Digest {
    if (scheduleAct(ask.tool)) |act| return try scheduleRequest(arena, act, ask.arguments, shown);
    const session = sessionOf(ask.arguments) orelse return null;
    if (std.mem.eql(u8, ask.tool, "write_surface_text")) return try terminalRequest(arena, session, textOf(ask.arguments, "text") orelse return null);
    if (!std.mem.eql(u8, ask.tool, "send_terminal_key")) return null;
    const keys = terminal_keys.encodeNamedKeyAlloc(arena, textOf(ask.arguments, "key"), textOf(ask.arguments, "chord"), .{
        .ctrl = holds(ask.arguments, "ctrl"),
        .alt = holds(ask.arguments, "alt"),
        .shift = holds(ask.arguments, "shift"),
        .super = holds(ask.arguments, "super"),
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return try terminalRequest(arena, session, keys);
}

/// The same for a request that has come. Null for one that no card is about.
pub fn sentRequest(arena: std.mem.Allocator, method: []const u8, params: std.json.Value) error{OutOfMemory}!?Digest {
    if (std.mem.eql(u8, method, "session.write")) return try terminalRequest(arena, textOf(params, "id") orelse return null, textOf(params, "text") orelse return null);
    const family = "schedule.";
    const act = if (std.mem.startsWith(u8, method, family)) std.meta.stringToEnum(schedules.Act, method[family.len..]) else null;
    return try scheduleRequest(arena, act orelse return null, params, textOf(params, "shown") orelse return null);
}

/// The daemon's terminal that a call names. Null for one in a pane, which the
/// app writes into.
pub fn sessionOf(arguments: std.json.Value) ?[]const u8 {
    return textOf(arguments, "session_id") orelse textOf(arguments, "session");
}

fn terminalRequest(arena: std.mem.Allocator, session: []const u8, text: []const u8) error{OutOfMemory}!Digest {
    var params: std.json.ObjectMap = .empty;
    try params.put(arena, "id", .{ .string = session });
    try params.put(arena, "text", .{ .string = text });
    return digest(arena, "session.write", .{ .object = params });
}

/// `shown` stands for what the schedule does. The rest is what else the bridge
/// passes on.
fn scheduleRequest(arena: std.mem.Allocator, act: schedules.Act, arguments: std.json.Value, shown: []const u8) error{OutOfMemory}!Digest {
    const names: []const []const u8 = switch (act) {
        .create, .update => &.{ "id", "name", "prompt", "target", "repeat", "enabled", "parent_thread_id", "parent_workspace_id", access_level.FIELD },
        .run, .delete => &.{"id"},
    };
    var params: std.json.ObjectMap = .empty;
    try params.put(arena, "shown", .{ .string = shown });
    if (arguments == .object) for (names) |name| {
        const value = arguments.object.get(name) orelse continue;
        if (value != .null) try params.put(arena, name, value);
    };
    return digest(arena, @tagName(act), .{ .object = params });
}

fn holds(arguments: std.json.Value, name: []const u8) bool {
    if (arguments != .object) return false;
    const held = arguments.object.get(name) orelse return false;
    return held == .bool and held.bool;
}

/// What the card says. Null for a tool this isn't about, and for schedules
/// (`scheduleCard`).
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
        if (!is(ask.tool, "stop_process")) {
            if (at.added_folders.len > 0) {
                var list: std.ArrayList(u8) = .empty;
                for (at.added_folders, 0..) |added, index| try list.print(arena, "{s}\"{s}\"", .{ if (index == 0) "" else ", ", added });
                try notes.append(arena, try print(arena, "The agent it starts may also write in {s}.", .{list.items}));
            }
            try notes.append(arena, "It runs with your rights, outside every sandbox.");
        }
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
        .{ .plain, &.{ "task_owner", "parent_thread_id", "parent_local_thread_id", "parent_workspace_id", "link", "caller_token", "chat_key", "via_agent", "via_mcp", "codex_call", "opencode_session", "agent_access", "agent_conversations", "agent_run", "on_behalf_of" } },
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

/// A schedule as a call would leave or use it.
pub const Schedule = struct {
    act: schedules.Act,
    /// As it was called before, where the call gives it another name.
    old_name: ?[]const u8 = null,
    name: []const u8,
    prompt: []const u8,
    /// Whether an edit changes the prompt.
    new_prompt: bool = false,
    /// In words, as "Every hour".
    times: []const u8,
    old_times: ?[]const u8 = null,
    repeats: bool,
    enabled: bool,
    was_enabled: bool,
    place: Place,
    old_place: ?Place = null,
    /// It pauses the schedule or deletes it, and does nothing else.
    stops: bool = false,

    pub const Place = struct {
        /// The agent of the chats it opens, null when it writes into one.
        opens: ?[]const u8 = null,
        model: ?[]const u8 = null,
        /// The chat it writes into, null when that isn't there any more.
        chat: ?[]const u8 = null,
        workspace: []const u8,
        /// "" when that isn't known.
        folder: []const u8 = "",
        full_access: bool,

        fn text(self: Place, arena: std.mem.Allocator, past: bool) error{OutOfMemory}![]const u8 {
            const start = if (past) "Until now it" else "It";
            if (self.opens) |agent| return std.fmt.allocPrint(arena, "{s} {s} a new {s} chat in workspace \"{s}\" for each run{s}{s}.", .{ start, if (past) "opened" else "opens", agent, self.workspace, if (self.model != null) ", with " else "", self.model orelse "" });
            const chat = self.chat orelse return std.fmt.allocPrint(arena, "{s} {s} into a chat that isn't there any more.", .{ start, if (past) "wrote" else "writes" });
            return std.fmt.allocPrint(arena, "{s} {s} into the chat \"{s}\" in workspace \"{s}\".", .{ start, if (past) "wrote" else "writes", chat, self.workspace });
        }

        fn level(self: Place) ?[]const u8 {
            if (self.opens != null) return if (self.full_access)
                "These chats have full access: they do what the prompt says without asking."
            else
                "These chats are supervised.";
            if (self.chat == null) return null;
            return if (self.full_access) "That chat has full access: it does what the prompt says without asking." else "That chat is supervised.";
        }
    };

    /// What one yes covers. There is one for the schedule, not one for each run.
    fn covers(self: Schedule) []const u8 {
        const writes = self.place.opens == null;
        return switch (self.act) {
            .run => "The yes counts for this one run.",
            .delete => "After that it doesn't run any more.",
            .create, .update => if (self.repeats)
                if (writes) "Every run writes this into the chat, without asking again." else "Every run opens a chat with this, without asking again."
            else if (writes)
                "The run writes this into the chat, without asking again."
            else
                "The run opens a chat with this, without asking again.",
        };
    }
};

pub fn scheduleCard(arena: std.mem.Allocator, schedule: Schedule, asker: page_yes.Asker) error{OutOfMemory}!provider_types.ApprovalDetails {
    const print = std.fmt.allocPrint;
    var notes: std.ArrayList([]const u8) = .empty;
    try notes.append(arena, try print(arena, "Schedule: \"{s}\".", .{schedule.old_name orelse schedule.name}));
    if (schedule.old_name != null) try notes.append(arena, try print(arena, "It gives that schedule a new name: \"{s}\".", .{schedule.name}));
    if (schedule.act == .update) try notes.append(arena, if (schedule.new_prompt) "This is its new prompt." else "Its prompt stays the same.");
    try notes.append(arena, try print(arena, "When: {s}.", .{schedule.times}));
    if (schedule.old_times) |times| try notes.append(arena, try print(arena, "Until now: {s}.", .{times}));
    if (!schedule.enabled)
        try notes.append(arena, if (schedule.was_enabled) "From now on it is paused." else "It is paused.")
    else if (!schedule.was_enabled)
        try notes.append(arena, "It was paused and runs again from now on.");
    try notes.append(arena, try schedule.place.text(arena, false));
    if (schedule.place.level()) |level| try notes.append(arena, level);
    if (schedule.place.folder.len > 0) try notes.append(arena, try print(arena, "It works in the folder \"{s}\".", .{schedule.place.folder}));
    if (schedule.old_place) |place| try notes.append(arena, try place.text(arena, true));
    try notes.append(arena, schedule.covers());
    if (asker.unproven) try notes.append(arena, UNPROVEN);
    const asks = switch (schedule.act) {
        .create => "wants to create a schedule",
        .update => "wants to change a schedule",
        .run => "wants to run a schedule now",
        .delete => "wants to delete a schedule",
    };
    return .{
        .agent = asker.agent,
        .kind = .command,
        .asks = asks,
        .command = schedule.prompt,
        .notes = notes.items,
        .push = try print(arena, "{s} (open to see more)", .{asks["wants to ".len..]}),
    };
}

/// Null for a tool that isn't about a schedule.
pub fn scheduleAct(tool: []const u8) ?schedules.Act {
    return if (std.mem.endsWith(u8, tool, "_schedule")) std.meta.stringToEnum(schedules.Act, tool[0 .. tool.len - "_schedule".len]) else null;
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

test "a yes lets one request through: the one its card showed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const T = struct {
        fn json(a: std.mem.Allocator, text: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
        }
        fn same(a: std.mem.Allocator, tool: []const u8, arguments: []const u8, shown: []const u8, method: []const u8, params: []const u8) !bool {
            const asked = (try askedRequest(a, .{ .tool = tool, .arguments = try json(a, arguments) }, shown)) orelse return false;
            const sent = (try sentRequest(a, method, try json(a, params))) orelse return false;
            return std.mem.eql(u8, &asked, &sent);
        }
    };
    const text = "{\"session_id\":\"s\",\"text\":\"ls\"}";
    const water = "{\"name\":\"Water\",\"prompt\":\"p\",\"repeat\":{\"every_minutes\":60}}";
    for ([_]struct { []const u8, []const u8, []const u8, []const u8, bool }{
        // The marks beside it change nothing.
        .{ "write_surface_text", text, "session.write", "{\"text\":\"ls\",\"id\":\"s\",\"via_mcp\":true}", true },
        .{ "write_surface_text", "{\"session\":\"s\",\"text\":\"ls\"}", "session.write", "{\"id\":\"s\",\"text\":\"ls\"}", true },
        .{ "write_surface_text", text, "session.write", "{\"id\":\"s\",\"text\":\"ls\\n\"}", false },
        .{ "write_surface_text", text, "session.write", "{\"id\":\"t\",\"text\":\"ls\"}", false },
        .{ "write_surface_text", text, "session.create", "{\"id\":\"s\",\"text\":\"ls\"}", false },
        .{ "write_surface_text", "{\"pane_id\":3,\"text\":\"ls\"}", "session.write", "{\"id\":\"s\",\"text\":\"ls\"}", false },
        .{ "send_terminal_key", "{\"session_id\":\"s\",\"key\":\"up\"}", "session.write", "{\"id\":\"s\",\"text\":\"\\u001b[A\"}", true },
        .{ "send_terminal_key", "{\"session_id\":\"s\",\"chord\":\"ctrl+c\"}", "session.write", "{\"id\":\"s\",\"text\":\"\\u0003\"}", true },
        .{ "send_terminal_key", "{\"session_id\":\"s\",\"key\":\"c\"}", "session.write", "{\"id\":\"s\",\"text\":\"\\u0003\"}", false },
        .{ "send_terminal_key", "{\"session_id\":\"s\",\"key\":\"no key\"}", "session.write", "{\"id\":\"s\",\"text\":\"no key\"}", false },
        .{ "create_schedule", water, "schedule.create", "{\"name\":\"Water\",\"prompt\":\"p\",\"repeat\":{\"every_minutes\":60},\"enabled\":null,\"created_by\":\"mcp\",\"shown\":\"as shown\"}", true },
        .{ "create_schedule", water, "schedule.create", "{\"name\":\"Wine\",\"prompt\":\"p\",\"repeat\":{\"every_minutes\":60},\"shown\":\"as shown\"}", false },
        .{ "create_schedule", water, "schedule.create", "{\"name\":\"Water\",\"prompt\":\"p\",\"repeat\":{\"every_minutes\":60}}", false },
        .{ "delete_schedule", "{\"id\":\"a\"}", "schedule.delete", "{\"id\":\"a\",\"shown\":\"as shown\"}", true },
        .{ "delete_schedule", "{\"id\":\"a\"}", "schedule.run", "{\"id\":\"a\",\"shown\":\"as shown\"}", false },
        .{ "delete_schedule", "{\"id\":\"a\"}", "schedule.delete", "{\"id\":\"b\",\"shown\":\"as shown\"}", false },
        .{ "delete_schedule", "{\"id\":\"a\"}", "schedule.delete", "{\"id\":\"a\",\"shown\":\"otherwise\"}", false },
        .{ "start_process", "{\"name\":\"web\"}", "process.start", "{\"process_id\":\"web\"}", false },
    }) |case| {
        errdefer std.debug.print("{s} {s}, {s} {s}\n", .{ case[0], case[1], case[2], case[3] });
        try std.testing.expectEqual(case[4], try T.same(arena, case[0], case[1], "as shown", case[2], case[3]));
    }
}

test "the card of a process says where it really runs and what its agent may write to" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const at: At = .{ .workspace_id = "ws", .workspace_name = "Site", .id = "web", .kind = "process", .title = "web", .command = "codex", .folder = "/w/api", .added_folders = &.{ "/w", "/x y" } };
    const place = "Process: \"web\" in workspace \"Site\", folder /w/api.";
    const added = "The agent it starts may also write in \"/w\", \"/x y\".";
    for ([_][]const u8{ "start_process", "restart_process", "stop_process" }) |tool| {
        const details = (try card(arena, .{ .tool = tool, .at = at }, .{ .agent = "Codex" })).?;
        try std.testing.expectEqualStrings(place, details.notes[0]);
        try std.testing.expectEqual(!std.mem.eql(u8, tool, "stop_process"), std.mem.eql(u8, details.notes[1], added));
    }
    var now = at;
    try std.testing.expect(at.same(now));
    now.added_folders = &.{ "/w", "/z" };
    try std.testing.expect(!at.same(now));
    now.added_folders = &.{};
    try std.testing.expect(!at.same(now));
}
