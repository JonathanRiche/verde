//! What a paired device limited to supervised work may reach. Which methods and
//! fields it may use is decided per method in the protocol's own table
//! (headless access_protocol.zig, `LimitedUse`). Here that table is applied,
//! and what the kept fields name is checked: such a device works in the folders
//! of the workspaces open on this computer and can't bring in another one, for
//! which folder a supervised agent runs in decides what it may change without
//! asking.
const std = @import("std");
const zqlite = @import("zqlite");
const headless = @import("headless");
const access_level = @import("access_level.zig");
const approval_policy = @import("approval_policy.zig");
const companions = @import("companions.zig");
const harness = @import("../providers/harness.zig");
const store = @import("store.zig");
const workspace_files = @import("workspace_files.zig");

const access_protocol = headless.access_protocol;
const Field = access_protocol.LimitedField;

/// The daemon's own param on a request from such a device that changes something.
/// One that a client sends only limits itself.
pub const MARK = "_limited_device";

pub const UNKNOWN_WORKSPACE = "This workspace isn't open on this computer, and this device can't open new ones.";
pub const OUTSIDE_FOLDER = "This device can only work in the folders of a workspace that's open on this computer, and not in hidden ones.";
pub const REFUSED = access_protocol.LIMITED_REFUSAL;
pub const RAISE = access_protocol.LIMITED_RAISE;
pub const SHELL = access_protocol.LIMITED_SHELL;
pub const RESERVED_ID = access_protocol.LIMITED_RESERVED_ID;
pub const PICTURE = "This device can only send pictures it uploads, or ones in the workspace's folders.";
pub const OWN_TEXT = "This chat is working with full access. From this device you can pick one of the answers offered, or send your own words as a message.";
pub const NEVER_ASKS = "Verde can't make this chat's agent ask before it acts, so this device can't answer it. Use the computer.";
pub const DELEGATE = "This device can't hand a decision to a companion. Pick an answer, or use the computer.";
/// Instead of what a chat reports, where the chat it reports to has an agent
/// that never asks.
pub const REPORT = "This chat answered a message from a device that is limited to supervised work. Its answer isn't passed on, because this chat's agent can't be made to ask before it acts. The person can open the chat to read it.";
/// Verde's own requests (tool_yes.zig, page_yes.zig) are about things that such a
/// device may not do itself.
pub const OWN_REQUEST = "This device can't approve that. Answer it at the computer or on a device with full access.";
pub const COMPANION_FILES = "A companion's own files can't be changed from this device.";
/// Only pictures a client uploaded itself lie here, below Verde's data folder.
pub const PICTURE_FOLDERS = [_][]const u8{ "web-chat-images", "web-chat-files", headless.attachment_protocol.ATTACHMENT_STORE_DIR_NAME, "chat-attachments" };

/// What an agent hears that works for such a device. It can't do more than the
/// device, whose request to it is all the reason it has.
pub const AGENT_REFUSED = "This chat is working for a device that is limited to supervised work, so this isn't available to it. The user can do it on the computer.";
pub const AGENT_UNCLEAR = "A chat is working for a device that is limited to supervised work, and Verde can't tell whether this comes from that chat. Try again when it's done, or ask the user to do it.";
pub const AGENT_ANSWER = access_protocol.LIMITED_AGENT_ANSWER;
pub const ANSWERED_BY = access_protocol.ANSWERED_BY;

const OWN_IDS = access_protocol.OWN_MESSAGE_IDS;
/// Another computer sends its answers under such an ID; see `Saved.takes_decision`.
const DECISION_ID = "decision:";

pub fn isFrom(params: std.json.Value) bool {
    if (params != .object) return false;
    return switch (params.object.get(MARK) orelse .null) {
        .null => false,
        .bool => |set| set,
        else => true,
    };
}

/// The turns that work for such a device, by their ID, also ones that are still
/// to start. What they lead to is asked here: a turn resumed after a restart,
/// their report to another chat, what goes on when a question is answered.
const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists limited_device_turns (turn_id text primary key) without rowid;
;

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
}

/// Whether it wasn't known before.
pub fn remember(conn: zqlite.Conn, turn_id: []const u8) !bool {
    try conn.exec("insert or ignore into limited_device_turns(turn_id) values(?1)", .{turn_id});
    return conn.changes() > 0;
}

/// Only what `remember` just added, when nothing came of it.
pub fn forget(conn: zqlite.Conn, turn_id: []const u8) void {
    conn.exec("delete from limited_device_turns where turn_id = ?1", .{turn_id}) catch {};
}

/// True as well when it can't be read.
pub fn remembered(conn: zqlite.Conn, turn_id: []const u8) bool {
    const row = (conn.row("select 1 from limited_device_turns where turn_id = ?1", .{turn_id}) catch return true) orelse return false;
    row.deinit();
    return true;
}

/// Whether the last thing done in a chat was for such a device, so that what
/// wakes the chat to go on with it is for that device too.
pub fn lastWorkedFor(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) bool {
    const row = (conn.row(
        "select turn_id in (select turn_id from limited_device_turns) from chat_turns where workspace_id = ?1 and local_thread_id = ?2 order by started_at_ms desc limit 1",
        .{ workspace_id, thread_id },
    ) catch return true) orelse return false;
    defer row.deinit();
    return row.int(0) != 0;
}

/// Whether the agent of this chat asks before it acts once its turn is
/// supervised. A chat that isn't saved yet says so when its turn starts.
pub fn agentAsks(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) bool {
    const row = (conn.row(
        "select t.provider from threads t join workspaces w on w.id = t.workspace_id where w.workspace_id = ?1 and t.local_thread_id = ?2",
        .{ workspace_id, thread_id },
    ) catch return false) orelse return true;
    defer row.deinit();
    const provider = providerOf(row.nullableInt(0) orelse return false) orelse return false;
    return access_level.asksWhenSupervised(@tagName(provider));
}

/// Whether the answers to a question hold more than the choices it offers.
pub fn hasOwnText(params: std.json.Value) bool {
    const answers = params.object.get("answers") orelse return false;
    if (answers != .array) return false;
    for (answers.array.items) |answer| if (answer == .object) for ([_][]const u8{ "text", "other" }) |field| {
        if ((answer.object.get(field) orelse .null) != .null) return true;
    };
    return false;
}

/// What the store has for the workspace and chat a request names.
pub const Saved = struct {
    /// The workspace's own folder and those of its repositories here. Those of
    /// every workspace when the request names none.
    roots: []const []const u8 = &.{},
    chat_exists: bool = false,
    /// The folder saved with the chat itself.
    chat_folder: ?[]const u8 = null,
    provider: ?harness.Provider = null,
    /// Its repository, and the folder in it.
    chat_repository: ?[]const u8 = null,
    chat_repository_folder: ?[]const u8 = null,
    /// Where the repository that the request names lies on this computer.
    repository_root: ?[]const u8 = null,
    /// The agent's own conversation behind the chat.
    conversation: ?[]const u8 = null,
    /// The folders of the chats that have the conversation a command names;
    /// null for one without a folder of its own.
    conversation_folders: []const ?[]const u8 = &.{},
    /// Null is full access without saying so.
    access: ?access_level.Level = null,
    /// The pictures of the unsent message.
    pictures: []const []const u8 = &.{},
    /// The chat a companion talks in, saved or not.
    companion_chat: bool = false,
    /// The message ID is the one a decision on this computer goes on with.
    takes_decision: bool = false,
};

const Named = struct {
    workspace_id: ?[]const u8 = null,
    chat_id: ?[]const u8 = null,
    repository_id: ?[]const u8 = null,
    /// Below the repository.
    repository_folder: ?[]const u8 = null,
};

const SAVE = "chat.thread.upsert";
const COMMAND = "provider.slash.run";

/// `params` hold only what the table lists. Store mutex held.
pub fn load(arena: std.mem.Allocator, conn: zqlite.Conn, runtime_id: []const u8, method: []const u8, params: std.json.Value) !Saved {
    var named = namedIn(method, params);
    // A chat that moves may stay in its folder or go to one of its new workspace.
    if (std.mem.eql(u8, method, "chat.thread.move")) named.workspace_id = null;
    var saved: Saved = .{ .roots = try rootsAlloc(arena, conn, runtime_id, named.workspace_id) };
    if (named.workspace_id) |workspace_id| if (named.repository_id) |repository_id| {
        const row = try conn.row(
            \\select binding.root_path from workspace_repository_bindings binding
            \\ join workspace_repositories repository on repository.id = binding.repository_row_id
            \\ join workspaces workspace on workspace.id = repository.workspace_id
            \\ where workspace.archived = 0 and workspace.workspace_id = ?1 and repository.repository_id = ?2 and binding.runtime_id = ?3
        , .{ workspace_id, repository_id, runtime_id });
        if (row) |found| {
            defer found.deinit();
            saved.repository_root = try arena.dupe(u8, found.text(0));
        }
    };
    if (std.mem.eql(u8, method, COMMAND)) saved.conversation_folders = try conversationFoldersAlloc(arena, conn, params);
    if (params == .object) if (access_protocol.limitedMessageId(method, params.object)) |id| if (std.mem.startsWith(u8, id, DECISION_ID)) {
        const row = try conn.row("select 1 from companion_decisions where id = ?1", .{id[DECISION_ID.len..]});
        if (row) |found| found.deinit();
        saved.takes_decision = row != null;
    };
    const workspace_id = named.workspace_id orelse return saved;
    const chat_id = named.chat_id orelse return saved;
    saved.companion_chat = try companions.isCompanionThread(conn, workspace_id, chat_id);
    const row = (try conn.row(
        \\select t.cwd, t.provider, t.provider_thread_id, t.access_mode, t.draft_image_path, t.draft_images_json, t.repository_id, t.repository_cwd
        \\from threads t join workspaces w on w.id = t.workspace_id where w.workspace_id = ?1 and t.local_thread_id = ?2
    , .{ workspace_id, chat_id })) orelse return saved;
    defer row.deinit();
    saved.chat_exists = true;
    saved.chat_folder = try filledAlloc(arena, row.nullableText(0));
    saved.chat_repository = try filledAlloc(arena, row.nullableText(6));
    saved.chat_repository_folder = try filledAlloc(arena, row.nullableText(7));
    saved.provider = if (row.nullableInt(1)) |code| providerOf(code) else null;
    saved.conversation = try filledAlloc(arena, row.nullableText(2));
    saved.access = if (row.nullableInt(3)) |code| if (code == store.accessModeCode("full_access") catch unreachable) .full_access else .supervised else null;
    var pictures: std.ArrayList([]const u8) = .empty;
    if (try filledAlloc(arena, row.nullableText(4))) |path| try pictures.append(arena, path);
    if (try filledAlloc(arena, row.nullableText(5))) |json| {
        // A list that can't be read is of pictures this device didn't choose.
        const list = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch std.json.Value.null;
        if (list == .array) for (list.array.items) |picture| if (picturePath(picture)) |path| try pictures.append(arena, path);
    }
    saved.pictures = pictures.items;
    return saved;
}

/// The folders of an open workspace and of its repositories here, or of every
/// open one. The companions' own only counts by its name: it holds what they are
/// told to be. Store mutex held.
pub fn rootsAlloc(arena: std.mem.Allocator, conn: zqlite.Conn, runtime_id: []const u8, workspace_id: ?[]const u8) ![]const []const u8 {
    var roots: std.ArrayList([]const u8) = .empty;
    var rows = try conn.rows(
        \\with open as (select id, path from workspaces
        \\ where archived = 0 and case when ?1 is null then workspace_id is not ?3 else workspace_id = ?1 end)
        \\select path from open
        \\union select binding.root_path from workspace_repository_bindings binding
        \\ join workspace_repositories repository on repository.id = binding.repository_row_id
        \\ join open on open.id = repository.workspace_id
        \\ where binding.runtime_id = ?2
    , .{ workspace_id, runtime_id, companions.HOME_WORKSPACE_ID });
    defer rows.deinit();
    while (rows.next()) |row| try roots.append(arena, try arena.dupe(u8, row.text(0)));
    if (rows.err) |err| return err;
    return roots.items;
}

fn conversationFoldersAlloc(arena: std.mem.Allocator, conn: zqlite.Conn, params: std.json.Value) ![]const ?[]const u8 {
    if (params != .object) return &.{};
    const conversation = stringOf(params.object.get("thread_id")) orelse return &.{};
    const provider = store.providerCode(stringOf(params.object.get("provider")) orelse return &.{}) catch return &.{};
    var folders: std.ArrayList(?[]const u8) = .empty;
    var rows = try conn.rows(
        "select t.cwd from threads t join workspaces w on w.id = t.workspace_id where w.archived = 0 and t.provider = ?1 and t.provider_thread_id = ?2",
        .{ provider, conversation },
    );
    defer rows.deinit();
    while (rows.next()) |row| try folders.append(arena, try filledAlloc(arena, row.nullableText(0)));
    if (rows.err) |err| return err;
    return folders.items;
}

fn providerOf(code: i64) ?harness.Provider {
    for (std.enums.values(harness.Provider)) |provider| if (store.providerCode(@tagName(provider)) catch null == code) return provider;
    return null;
}

fn filledAlloc(arena: std.mem.Allocator, text: ?[]const u8) !?[]const u8 {
    const found = text orelse return null;
    return if (found.len == 0) null else try arena.dupe(u8, found);
}

/// Whether `prepare` has anything to do: most of what a device calls reads
/// something by its ID.
pub fn checks(method: []const u8, params: std.json.Value) bool {
    return switch (access_protocol.limitedUse(method)) {
        .as_granted => false,
        .read => for (FOLDER_FIELDS ++ [_][]const u8{"relative_cwd"}) |field| {
            if (params == .object and params.object.contains(field)) break true;
        } else false,
        .refused, .fields, .supervised => true,
    };
}

pub const AgentUse = enum { as_today, marked, refused };

/// What a chat's agent may do over Verde's tools and commands while the chat
/// works for a limited device: read, answer for itself, and have more work done
/// for the same device. All else is refused, also what isn't known here yet.
pub fn agentUse(method: []const u8, params: std.json.Value) AgentUse {
    for ([_][]const u8{
        // Notes and dates of a companion, which the user reads and can undo.
        "companion.memory.remember", "companion.journal.append", "companion.commitment.create",   "companion.commitment.update", "companion.snapshot.set",
        // Its own chat, and the ones that work for it.
        "chat.question.create",      "chat.question.get",        "chat.question.received",        "chat.question.release",       "chat.tasks.blocked",
        "chat.tasks.milestone",      "chat.tasks.retitle",       "chat.links.create",             "chat.links.clear",            "chat.thread.agent_review",
        "chat.message.react",        "chat.turn.cancel",         "chat.draft.set",                "chat.issue.link",             "chat.attachment.create",
        "chat.attachment.append",    "chat.attachment.commit",
        // Reading that no paired device does this way.
          "chat.attachment.video",         "chat.rewind.preview",         "chat.reasoning.check",
        "chat.private.filter",       "chat.tool.check",          "chat.page.yes",                 "chat.tool.yes",               "device.client_info.get",
        "remote.hosts.list",         "workspace.processes",      "workspace.checkCommand",        "process.inspect",             "process.wait",
        "process.logs",              "provider.auth.status",     "provider.integrations.inspect", "provider.thread.read",        "browser.history.query",
        // Whose turn it is at a shared thing, and what a connection needs.
        "lease.check",               "lease.acquire",            "lease.renew",                   "lease.release",               "workspace.acquireLease",
        "workspace.releaseLease",    "daemon.client.heartbeat",  "daemon.client.close",           "daemon.notifications",        "core.subscribe",
        "core.unsubscribe",          "surface.upsert",           "surface.clear",                 "surface.completion.observe",  "surface.commitProof.classify",
    }) |name| if (std.mem.eql(u8, method, name)) return .as_today;
    // Machines and usage, read-only. No paired device may call them, and the
    // daemon shows an agent only the machine it runs on.
    for ([_][]const u8{ "machines.overview", "usage.overview" }) |name| if (std.mem.eql(u8, method, name)) return .as_today;
    for ([_][]const u8{
        "chat.turn.start", "chat.turn.steer",    "chat.turn.mid_task_reply", "chat.followup", "chat.thread.upsert",
        "companion.ask",   "chat.subagent.open", "chat.tasks.resume",
    }) |name| if (std.mem.eql(u8, method, name)) return .marked;
    // Work that is started on another computer would lose the mark.
    if (std.mem.eql(u8, method, "remote.hosts.call")) {
        const tool = (if (params == .object) stringOf(params.object.get("tool")) else null) orelse return .refused;
        const reads = std.mem.startsWith(u8, tool, "list_") or std.mem.startsWith(u8, tool, "read_") or std.mem.eql(u8, tool, "tail_chat_turn");
        return if (reads or std.mem.eql(u8, tool, "stop_chat_turn")) .as_today else .refused;
    }
    // How a device looks after itself is no agent's to change.
    if (std.mem.startsWith(u8, method, "device.") or std.mem.startsWith(u8, method, "peer.")) return .refused;
    return if (access_protocol.limitedUse(method) == .read) .as_today else .refused;
}

/// The tools of Verde's MCP server. Many are done by the desktop app, which
/// can't tell for whom, so the bridge asks before it runs one that isn't
/// allowed here. `null` for a tool nobody decided about, which is refused.
pub fn agentMayUseTool(tool: []const u8) ?bool {
    // Read-only, and limited to this machine by the daemon.
    for ([_][]const u8{ "list_machines", "get_usage" }) |name| if (std.mem.eql(u8, tool, name)) return true;
    for ([_][]const u8{
        // Reading.
        "list_hosts",            "get_client_info",  "list_models",        "list_workspaces",     "list_chat_threads",   "read_chat_thread",
        "list_panes",            "get_chat_draft",   "list_linked_chats",  "tail_chat_turn",      "list_issues",         "read_issue",
        "list_schedules",        "list_surfaces",    "inspect_surface",    "read_surface_screen", "tail_surface_output", "list_processes",
        "inspect_process",       "wait_for_process", "tail_process_logs",  "runtime_pair_status", "list_links",          "check_command",
        "browser_status",        "list_decisions",
        // Its own chat, and work it hands on.
          "open_chat",          "present_chat",        "send_chat_message",   "queue_chat_followup",
        "stop_chat_turn",        "set_chat_draft",   "clear_linked_chats", "mark_reviewed",       "ask_user",            "report_chat_blocked",
        "report_chat_milestone", "react",            "acquire_lease",      "release_lease",       "notify_surface",      "clear_surface_attention",
        // A companion's notes.
        "remember",              "journal",          "commit",             "resolve_commitment",  "checkpoint",
    }) |name| if (std.mem.eql(u8, tool, name)) return true;
    for ([_][]const u8{
        // Terminals, processes and the browser act with the user's own rights.
        "write_surface_text",  "send_terminal_key",     "start_process",         "stop_process",      "restart_process",      "add_workspace_tab",
        "close_pane",          "open_browser",          "open_browser_tab",      "navigate_browser",  "restart_browser",      "reset_browser",
        "evaluate_browser_js", "browser_pointer_input", "click_browser_element", "type_browser_text",
        // Also looking at a page, where the user may be signed in.
        "inspect_browser_page", "capture_browser_screenshot",
        // Decisions of the user.
        "approve_chat_turn",   "answer_question",       "record_decision",       "update_decision",   "resolve_decision",     "pair_runtime",
        "publish_link",        "update_link",           "unpublish_link",        "request_workspace",
        // What runs later, and what a companion is told to be.
        "create_schedule",      "update_schedule",
        "delete_schedule",     "run_schedule",          "propose_routine",       "forget",            "update_soul",          "update_user",
        "update_profile",      "set_autonomy",          "set_scope",             "finish_setup",      "add_rule",             "update_rule",
        "remove_rule",         "create_skill",          "update_skill",          "remove_skill",
    }) |name| if (std.mem.eql(u8, tool, name)) return false;
    return null;
}

const FOLDER_FIELDS = [_][]const u8{ "project_path", "workspace_path", "cwd" };

/// Leaves in `params` only what the table lists for a limited device, and who
/// sent it, as the gateway knows. Returns why the call can't go on, or null when
/// it can. First of all: what is looked up later must be what is done.
pub fn trim(arena: std.mem.Allocator, method: []const u8, params: *std.json.Value) !?[]const u8 {
    switch (access_protocol.limitedUse(method)) {
        .refused => return REFUSED,
        .read, .as_granted => return null,
        .fields, .supervised => {},
    }
    if (params.* != .object) return null;
    const actor = params.object.get("_gateway_actor");
    params.* = .{ .object = switch (try access_protocol.limitedCall(arena, method, params.object)) {
        .refused => |text| return text,
        .passes => |kept| kept,
    } };
    if (actor) |device| try params.object.put(arena, "_gateway_actor", device);
    return null;
}

/// Checks what the fields left by `trim` name, puts back what stays as saved,
/// and marks the request. Returns why it can't go on, or null when it can.
/// `data_folder` is Verde's own.
pub fn prepare(arena: std.mem.Allocator, io: std.Io, data_folder: []const u8, method: []const u8, params: *std.json.Value, saved: Saved) !?[]const u8 {
    switch (access_protocol.limitedUse(method)) {
        .refused => return REFUSED,
        // Folders of a terminal or a process are part of the rights it has.
        .as_granted => return null,
        .read => return try folderRefusal(arena, io, method, params, saved),
        .fields, .supervised => {},
    }
    if (params.* != .object) return null;
    if (saved.takes_decision) return RESERVED_ID;
    if (try companionRefusal(method, params.*, saved)) |refusal| return refusal;
    if (try folderRefusal(arena, io, method, params, saved)) |refusal| return refusal;
    if (try agentRefusal(arena, io, method, params, saved)) |refusal| return refusal;
    if (try pictureRefusal(arena, io, data_folder, params, saved)) |refusal| return refusal;
    try params.object.put(arena, MARK, .{ .bool = true });
    return null;
}

/// The workspace of the companions holds what they are told to be, so a device
/// writes to them there and starts nothing else.
fn companionRefusal(method: []const u8, params: std.json.Value, saved: Saved) !?[]const u8 {
    const is = struct {
        fn is(id: ?[]const u8) bool {
            return std.mem.eql(u8, id orelse return false, companions.HOME_WORKSPACE_ID);
        }
    }.is;
    if (is(stringOf(params.object.get("target_workspace_id")))) return COMPANION_FILES;
    if (!is(namedIn(method, params).workspace_id)) return null;
    if (std.mem.eql(u8, method, "workspace.files.write") or std.mem.startsWith(u8, method, "git.changes.")) return COMPANION_FILES;
    const starts = std.mem.eql(u8, method, "chat.turn.start") or std.mem.eql(u8, method, "chat.thread.upsert");
    return if (starts and !saved.chat_exists and !saved.companion_chat) COMPANION_FILES else null;
}

/// Whose conversation is continued, by which agent, and at what level. A device
/// names neither a conversation of its own choice nor an agent that never asks.
fn agentRefusal(arena: std.mem.Allocator, io: std.Io, method: []const u8, params: *std.json.Value, saved: Saved) !?[]const u8 {
    const saves = std.mem.eql(u8, method, SAVE);
    const runs = std.mem.eql(u8, method, COMMAND);
    const starts = std.mem.eql(u8, method, "chat.turn.start");
    const object = if (saves) object: {
        const thread = params.object.getPtr("thread") orelse return null;
        break :object &thread.object;
    } else &params.object;
    if (saves and stringOf(object.get("provider")) == null) if (saved.provider) |provider| try object.put(arena, "provider", .{ .string = @tagName(provider) });
    const provider = stringOf(object.get("provider"));
    const same_agent = if (saved.provider) |before| provider == null or std.mem.eql(u8, provider.?, @tagName(before)) else false;
    const conversation: []const u8 = if (runs) "thread_id" else "provider_thread_id";
    // An older app runs a command without naming the chat. Then it goes on only
    // with what a chat here has, in a folder the device may work in.
    const goes_on = if (runs and !saved.chat_exists) for (saved.conversation_folders) |folder| {
        if (folder == null or mayWorkIn(io, saved.roots, folder.?)) break true;
    } else false else false;
    if ((saves or object.contains(conversation)) and !goes_on)
        try object.put(arena, conversation, if (same_agent and saved.conversation != null) .{ .string = saved.conversation.? } else .null);
    if (saves) {
        const asked = (access_level.parse(stringOf(object.get(access_level.FIELD))) catch .supervised) orelse .full_access;
        const before = if (saved.chat_exists) saved.access orelse .full_access else .supervised;
        // Said, so that the app doesn't show a level the chat hasn't got. A new
        // chat, and a request without a level, just get what there is.
        if (saved.chat_exists and before == .supervised and asked == .full_access and stringOf(object.get(access_level.FIELD)) != null) return RAISE;
        // The null of a chat that has full access without saying so stays.
        try object.put(arena, access_level.FIELD, switch (access_level.lower(asked, before)) {
            .supervised => .{ .string = "supervised" },
            .full_access => if (saved.access != null) .{ .string = "full_access" } else .null,
        });
    } else if (access_protocol.limitedUse(method) == .supervised) try object.put(arena, access_level.FIELD, .{ .string = "supervised" });
    // A chat that has such an agent already may still be renamed and the like.
    if (starts or runs or (saves and !same_agent)) if (!access_level.asksWhenSupervised(provider orelse "")) return access_protocol.limitedAgentRefusal(provider);
    // What else stands there goes to the agent and is shown to nobody.
    if (object.get("orchestration_note")) |note| if (!std.mem.eql(u8, stringOf(note) orelse "", headless.protocol.VOICE_TURN_NOTE)) {
        _ = object.swapRemove("orchestration_note");
    };
    return null;
}

/// The pictures of a message are read back by anybody who may read the chat, so
/// a path has to be one the device could see anyway.
fn pictureRefusal(arena: std.mem.Allocator, io: std.Io, data_folder: []const u8, params: *std.json.Value, saved: Saved) !?[]const u8 {
    const Context = struct { arena: std.mem.Allocator, io: std.Io, data_folder: []const u8, saved: Saved };
    const context: Context = .{ .arena = arena, .io = io, .data_folder = data_folder, .saved = saved };
    const allowed = struct {
        fn all(from: Context, value: ?std.json.Value) !bool {
            const list = value orelse return true;
            if (list != .array) return try one(from, list);
            for (list.array.items) |picture| if (!try one(from, picture)) return false;
            return true;
        }
        fn one(from: Context, picture: std.json.Value) !bool {
            if (picture == .null) return true;
            const path = picturePath(picture) orelse return false;
            if (path.len == 0 or std.mem.startsWith(u8, path, headless.attachment_protocol.ATTACHMENT_REFERENCE_PREFIX)) return true;
            for (from.saved.pictures) |kept| if (std.mem.eql(u8, kept, path)) return true;
            if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return false;
            // By the file itself, which may be a link.
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const len = std.Io.Dir.realPathFileAbsolute(from.io, path, &buffer) catch return false;
            // Read back by nobody through `workspace.files` either.
            if (headless.git_files.belongsToGit(from.io, buffer[0..len])) return false;
            const real = std.fs.path.dirname(buffer[0..len]) orelse return false;
            if (inside(from.io, from.saved.roots, real)) return true;
            if (from.data_folder.len == 0) return false;
            for (PICTURE_FOLDERS) |name| {
                const upload = try std.fs.path.join(from.arena, &.{ from.data_folder, name });
                if (inside(from.io, &.{upload}, real)) return true;
            }
            return false;
        }
    };
    for ([_][]const u8{ "image_paths", "images" }) |field| if (!try allowed.all(context, params.object.get(field))) return PICTURE;
    const thread = params.object.get("thread") orelse return null;
    if (thread != .object) return null;
    for ([_][]const u8{ "draft_image", "draft_images" }) |field| if (!try allowed.all(context, thread.object.get(field))) return PICTURE;
    return null;
}

fn picturePath(picture: std.json.Value) ?[]const u8 {
    return if (picture == .object) stringOf(picture.object.get("path")) else stringOf(picture);
}

/// Why the request can't go on for the folder it works in; null when it can.
/// The folder of a chat that exists stays as saved, so it is put back into
/// `params` when the request saves the chat.
pub fn folderRefusal(arena: std.mem.Allocator, io: std.Io, method: []const u8, params: *std.json.Value, saved: Saved) !?[]const u8 {
    if (params.* != .object) return null;
    const starts = std.mem.eql(u8, method, "chat.turn.start");
    const saves = std.mem.eql(u8, method, SAVE);
    const changes_git = std.mem.startsWith(u8, method, "git.changes.") and access_protocol.limitedUse(method) == .fields;
    const named = namedIn(method, params.*);
    // Kept apart from a folder outside, which a person may solve differently.
    const works = starts or saves or changes_git or for ([_][]const u8{ COMMAND, "chat.followup", "chat.shell.run", "workspace.files.write" }) |name| {
        if (std.mem.eql(u8, method, name)) break true;
    } else false;
    if (works and saved.roots.len == 0 and named.workspace_id != null) return UNKNOWN_WORKSPACE;
    if ((starts or saves) and named.workspace_id == null) return UNKNOWN_WORKSPACE;
    if (saves) {
        const thread = params.object.getPtr("thread") orelse return null;
        if (thread.* != .object) return null;
        if (saved.chat_exists) {
            for ([_]struct { []const u8, ?[]const u8 }{
                .{ "cwd", saved.chat_folder },
                .{ "repository_id", saved.chat_repository },
                .{ "repository_cwd", saved.chat_repository_folder },
            }) |kept| if (kept[1] != null or thread.object.contains(kept[0]))
                try thread.object.put(arena, kept[0], if (kept[1]) |value| .{ .string = value } else .null);
            return null;
        }
        // It would count once the repository is here.
        if (named.repository_folder != null and saved.repository_root == null) return OUTSIDE_FOLDER;
        return fieldRefusal(io, thread.object, "cwd", saved) orelse try repositoryRefusal(arena, io, named, saved);
    }
    // The chat's own folder, where what it goes on with works.
    const empty_folder = isEmpty(params.object.get("project_path"));
    if ((starts and empty_folder) or std.mem.eql(u8, method, "chat.followup") or std.mem.eql(u8, method, COMMAND))
        if (saved.chat_folder) |folder| if (!mayWorkIn(io, saved.roots, folder)) return OUTSIDE_FOLDER;
    if (changes_git) {
        if (fieldRefusal(io, params.object, "root", saved)) |refusal| return refusal;
        // A commit names its repositories one by one.
        if (params.object.get("selections")) |list| if (list == .array) for (list.array.items) |one|
            if (one == .object) if (fieldRefusal(io, one.object, "root", saved)) |refusal| return refusal;
    }
    for (FOLDER_FIELDS) |field| {
        // The daemon fills it in from what is saved.
        if (starts and empty_folder and std.mem.eql(u8, field, "project_path")) continue;
        if (starts and std.mem.eql(u8, field, "cwd") and isEmpty(params.object.get(field))) continue;
        if (fieldRefusal(io, params.object, field, saved)) |refusal| return refusal;
    }
    return try repositoryRefusal(arena, io, named, saved);
}

fn isEmpty(value: ?std.json.Value) bool {
    return (stringOf(value) orelse return false).len == 0;
}

fn fieldRefusal(io: std.Io, object: std.json.ObjectMap, field: []const u8, saved: Saved) ?[]const u8 {
    const value = object.get(field) orelse return null;
    if (value == .null) return null;
    if (value != .string or !mayWorkIn(io, saved.roots, value.string)) return OUTSIDE_FOLDER;
    return null;
}

fn repositoryRefusal(arena: std.mem.Allocator, io: std.Io, named: Named, saved: Saved) !?[]const u8 {
    // The daemon says so itself when it isn't on this computer.
    const root = saved.repository_root orelse return null;
    const folder = try std.fs.path.join(arena, &.{ root, named.repository_folder orelse "" });
    return if (mayWorkIn(io, saved.roots, folder)) null else OUTSIDE_FOLDER;
}

/// What the request does its work on. Each ID is read in one place, the one
/// the daemon reads it from.
fn namedIn(method: []const u8, params: std.json.Value) Named {
    if (params != .object) return .{};
    const saves = std.mem.eql(u8, method, SAVE);
    const holder = if (saves) params.object.get("thread") orelse .null else params;
    if (holder != .object) return .{ .workspace_id = stringOf(params.object.get("workspace_id")) };
    const written = stringOf(holder.object.get(if (saves) "repository_cwd" else "relative_cwd"));
    const folder = if (written) |text| (if (text.len == 0) null else text) else null;
    return .{
        .workspace_id = stringOf(params.object.get("workspace_id")),
        .chat_id = stringOf(holder.object.get("local_thread_id")),
        .repository_id = stringOf(holder.object.get("repository_id")) orelse if (folder != null) headless.store_protocol.PRIMARY_REPOSITORY_ID else null,
        .repository_folder = folder,
    };
}

fn stringOf(value: ?std.json.Value) ?[]const u8 {
    const found = value orelse return null;
    return if (found == .string) found.string else null;
}

/// Whether an agent may work in `folder` for such a device, and the device
/// itself change what is there: an ordinary folder of one of `roots`.
pub fn mayWorkIn(io: std.Io, roots: []const []const u8, folder: []const u8) bool {
    return inAny(io, roots, folder, workspace_files.openToDevice);
}

/// By where the folder really is, so a link inside a workspace can't lead out
/// of it. A folder that isn't there is in none.
pub fn inside(io: std.Io, roots: []const []const u8, folder: []const u8) bool {
    return inAny(io, roots, folder, workspace_files.isBelow);
}

fn inAny(io: std.Io, roots: []const []const u8, folder: []const u8, allows: *const fn (std.Io, []const u8, []const u8) bool) bool {
    var folder_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real = realFolder(io, folder, &folder_buffer) orelse return false;
    for (roots) |root| {
        var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (allows(io, realFolder(io, root, &root_buffer) orelse continue, real)) return true;
    }
    return false;
}

fn realFolder(io: std.Io, path: []const u8, buffer: []u8) ?[]const u8 {
    if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return null;
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return null;
    defer dir.close(io);
    const len = dir.realPath(io, buffer) catch return null;
    return if (len == 0) null else buffer[0..len];
}

test "an agent that works for a limited device reads, answers for itself and hands on marked work" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (access_protocol.PAIRED_RPC_METHODS) |entry| {
        errdefer std.debug.print("method: {s}\n", .{entry.method});
        const use = agentUse(entry.method, .null);
        // Work a device may start only marked doesn't get past the mark here.
        if (entry.limited == .supervised) try std.testing.expect(use != .as_today);
        // Rights a device was given aren't given to agents.
        if (entry.limited == .as_granted) try std.testing.expectEqual(AgentUse.refused, use);
    }
    for ([_][]const u8{ "chat.shell.run", "chat.turn.approve", "chat.question.answer", "schedule.update", "device.self.revoke", "device.push.register", "a.method.of.tomorrow" }) |method|
        try std.testing.expectEqual(AgentUse.refused, agentUse(method, .null));
    for ([_]struct { []const u8, AgentUse }{
        .{ "{\"tool\":\"list_workspaces\"}", .as_today },
        .{ "{\"tool\":\"read_chat_thread\"}", .as_today },
        .{ "{\"tool\":\"stop_chat_turn\"}", .as_today },
        .{ "{\"tool\":\"send_chat_message\"}", .refused },
        .{ "{\"tool\":\"open_chat\"}", .refused },
        .{ "{\"tool\":\"approve_chat_turn\"}", .refused },
        .{ "{}", .refused },
        .{ "null", .refused },
    }) |case| try std.testing.expectEqual(case[1], agentUse("remote.hosts.call", try (TestCase{ .arena = arena }).parse(case[0])));
    try std.testing.expect(agentMayUseTool("a_tool_of_tomorrow") == null);
    // Machines and usage are read-only; an agent sees only this machine there.
    for ([_][]const u8{ "machines.overview", "usage.overview", "host.metrics", "usage.summary", "providers.usage" }) |method|
        try std.testing.expectEqual(AgentUse.as_today, agentUse(method, .null));
    for ([_][]const u8{ "list_machines", "get_usage" }) |tool| try std.testing.expectEqual(@as(?bool, true), agentMayUseTool(tool));
}

/// As the daemon asks, with `saved` for what it finds.
fn testAsks(arena: std.mem.Allocator, io: std.Io, data_folder: []const u8, method: []const u8, params: *std.json.Value, saved: Saved) !?[]const u8 {
    return try trim(arena, method, params) orelse try prepare(arena, io, data_folder, method, params, saved);
}

const TestCase = struct {
    arena: std.mem.Allocator,
    /// Verde's own folder, and a workspace beside it.
    data: []const u8 = "",
    saved: Saved = .{},

    fn parse(self: TestCase, raw: []const u8) !std.json.Value {
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena, raw, .{});
    }
    fn run(self: TestCase, method: []const u8, raw: []const u8) !struct { ?[]const u8, std.json.ObjectMap } {
        var params = try self.parse(raw);
        const refusal = try testAsks(self.arena, std.testing.io, self.data, method, &params, self.saved);
        return .{ refusal, params.object };
    }
    fn refuses(self: TestCase, expected: []const u8, method: []const u8, raw: []const u8) !void {
        errdefer std.debug.print("{s} {s}\n", .{ method, raw });
        const refusal = (try self.run(method, raw))[0] orelse return error.TestNotRefused;
        try std.testing.expectEqualStrings(expected, refusal);
    }
    fn passes(self: TestCase, method: []const u8, raw: []const u8) !std.json.ObjectMap {
        errdefer std.debug.print("{s} {s}\n", .{ method, raw });
        const refusal, const params = try self.run(method, raw);
        if (refusal) |text| std.debug.print("refused: {s}\n", .{text});
        try std.testing.expect(refusal == null);
        try std.testing.expect(isFrom(.{ .object = params }));
        return params;
    }
};

test "every method a limited device may use passes on only the fields the table lists" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const T = struct {
        /// A value the checks of `prepare` have nothing against.
        fn value(a: std.mem.Allocator, field: Field) !std.json.Value {
            if (field.values) |values| {
                const first = values[0 .. std.mem.indexOfScalar(u8, values, '|') orelse values.len];
                if (std.mem.eql(u8, first, "true")) return .{ .bool = true };
                if (std.mem.eql(u8, first, "false")) return .{ .bool = false };
                return .{ .string = first };
            }
            for (FOLDER_FIELDS ++ [_][]const u8{ "root", "image_paths", "images", "draft_image", "draft_images", "repository_cwd" }) |name|
                if (std.mem.eql(u8, field.name, name)) return .null;
            if (std.mem.eql(u8, field.name, "provider")) return .{ .string = "codex" };
            if (std.mem.eql(u8, field.name, ANSWERED_BY)) return .{ .string = "person" };
            return .{ .string = try std.fmt.allocPrint(a, "sent-{s}", .{field.name}) };
        }
        fn put(a: std.mem.Allocator, params: *std.json.ObjectMap, field: Field, sent: std.json.Value) !void {
            const name = field.object orelse return params.put(a, field.name, sent);
            const inner = try params.getOrPut(a, name);
            if (!inner.found_existing) inner.value_ptr.* = .{ .object = .empty };
            try inner.value_ptr.object.put(a, field.name, sent);
        }
        fn get(params: std.json.ObjectMap, field: Field) ?std.json.Value {
            const name = field.object orelse return params.get(field.name);
            return (params.get(name) orelse return null).object.get(field.name);
        }
        fn count(params: std.json.ObjectMap) usize {
            var total: usize = 0;
            for (params.values()) |one| total += if (one == .object) one.object.count() else 1;
            return total;
        }
        fn all(a: std.mem.Allocator, fields: []const []const u8) !std.json.Value {
            var params: std.json.ObjectMap = .empty;
            for (fields) |written| {
                const field = Field.parse(written);
                try put(a, &params, field, try value(a, field));
            }
            return .{ .object = params };
        }
    };
    // Somewhere to work, for the methods that need one.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const saved: Saved = .{ .roots = &.{buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)]} };

    for (access_protocol.PAIRED_RPC_METHODS) |entry| {
        errdefer std.debug.print("method: {s}\n", .{entry.method});
        const fields, const starts = switch (entry.limited) {
            .fields => |list| .{ list, false },
            .supervised => |list| .{ list, true },
            .refused => {
                var params: std.json.Value = .{ .object = .empty };
                try std.testing.expect(checks(entry.method, params));
                try std.testing.expectEqualStrings(REFUSED, (try testAsks(arena, std.testing.io, "", entry.method, &params, saved)).?);
                continue;
            },
            .read, .as_granted => {
                // Passed on as sent.
                var params = try (TestCase{ .arena = arena }).parse("{\"anything\":1,\"_gateway_actor\":{\"device_id\":\"d\"}}");
                try std.testing.expect(!checks(entry.method, params));
                try std.testing.expectEqual(null, try testAsks(arena, std.testing.io, "", entry.method, &params, saved));
                try std.testing.expect(!isFrom(params));
                try std.testing.expectEqual(@as(usize, 2), params.object.count());
                continue;
            },
        };
        var params = try T.all(arena, fields);
        try std.testing.expect(checks(entry.method, params));
        // What no table entry names, among it every field that says who asks.
        const extra = [_][]const u8{
            "a_field_of_tomorrow", "link",               "caller_token", "via_mcp",      "test_stub", "queued_delivery",
            "_verde_delivery",     "_queued_file_lines", "files",        "launch_token", MARK,        "automatic",
        };
        for (extra) |name| try params.object.put(arena, name, .{ .string = "sent" });
        try params.object.put(arena, "_gateway_actor", .{ .object = .empty });
        for (params.object.values()) |*one| if (one.* == .object and one.object.count() > 0) try one.object.put(arena, "a_field_of_tomorrow", .{ .bool = true });
        const refusal = try testAsks(arena, std.testing.io, "", entry.method, &params, saved);
        if (refusal) |text| {
            std.debug.print("refused: {s}\n", .{text});
            return error.TestUnexpectedResult;
        }
        try std.testing.expect(params.object.get(MARK).?.bool);
        try std.testing.expect(params.object.get("via_agent").?.bool);
        try std.testing.expect(params.object.get("_gateway_actor").? == .object);
        for (extra) |name| if (!std.mem.eql(u8, name, MARK)) try std.testing.expect(params.object.get(name) == null);
        for (fields) |written| {
            const field = Field.parse(written);
            errdefer std.debug.print("field: {s}\n", .{written});
            const kept = T.get(params.object, field);
            if (std.mem.eql(u8, field.name, "orchestration_note")) {
                try std.testing.expect(kept == null);
                continue;
            }
            try std.testing.expect(kept != null);
            if (std.mem.eql(u8, field.name, access_level.FIELD)) try std.testing.expectEqualStrings("supervised", kept.?.string);
            const values = field.values orelse continue;
            // Another value, or none, refuses the call or loses the field.
            for ([_]std.json.Value{ .{ .string = "something else" }, .{ .bool = std.mem.eql(u8, values, "false") }, .null }) |other| {
                var again = try T.all(arena, fields);
                try T.put(arena, &again.object, field, other);
                const answer = try testAsks(arena, std.testing.io, "", entry.method, &again, saved);
                if (field.must) {
                    try std.testing.expectEqualStrings(REFUSED, answer.?);
                } else {
                    try std.testing.expectEqual(null, answer);
                    try std.testing.expect(T.get(again.object, field) == null);
                }
            }
        }
        // Nothing else is left, but for the level of what starts work.
        if (!std.mem.eql(u8, entry.method, "chat.thread.upsert")) {
            var expected: usize = fields.len + 2;
            if (starts) expected += 1;
            for (fields) |written| {
                const name = Field.parse(written).name;
                if (std.mem.eql(u8, name, "orchestration_note") or (starts and std.mem.eql(u8, name, access_level.FIELD))) expected -= 1;
            }
            try std.testing.expectEqual(expected, T.count(params.object));
        }
        // What starts work is said to be supervised, whatever was sent.
        if (starts and !std.mem.eql(u8, entry.method, "chat.thread.upsert")) {
            var bare = try T.all(arena, fields);
            _ = bare.object.swapRemove(access_level.FIELD);
            try std.testing.expectEqual(null, try testAsks(arena, std.testing.io, "", entry.method, &bare, saved));
            try std.testing.expectEqualStrings("supervised", bare.object.get(access_level.FIELD).?.string);
        }
    }
    // One that isn't in the table at all.
    try std.testing.expect(checks("some.new.method", .null));
}

test "a limited device names neither a message of Verde's own nor another conversation, level or agent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const roots: []const []const u8 = &.{buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)]};
    const new: TestCase = .{ .arena = arena, .saved = .{ .roots = roots } };
    var chat = new;
    chat.saved.chat_exists = true;
    chat.saved.provider = .codex;
    chat.saved.conversation = "own";
    chat.saved.access = .supervised;

    for (OWN_IDS) |prefix| {
        try new.refuses(RESERVED_ID, "chat.turn.start", try std.fmt.allocPrint(arena, "{{\"turn_id\":\"{s}1\",\"workspace_id\":\"ws\",\"provider\":\"codex\"}}", .{prefix}));
        try new.refuses(RESERVED_ID, "chat.turn.steer", try std.fmt.allocPrint(arena, "{{\"turn_id\":\"t\",\"steer_id\":\"{s}1\"}}", .{prefix}));
        try new.refuses(RESERVED_ID, "chat.followup", try std.fmt.allocPrint(arena, "{{\"steer_id\":\"{s}1\"}}", .{prefix}));
    }
    // A turn that Verde started is answered, stopped and written into like any.
    for (OWN_IDS ++ [_][]const u8{DECISION_ID}) |prefix| {
        for ([_][]const u8{ "chat.turn.approve", "chat.turn.cancel", "chat.turn.consume" }) |method|
            _ = try chat.passes(method, try std.fmt.allocPrint(arena, "{{\"turn_id\":\"{s}1\",\"call_id\":\"c\"}}", .{prefix}));
        for ([_][]const u8{ "chat.turn.steer", "chat.turn.mid_task_reply" }) |method|
            _ = try chat.passes(method, try std.fmt.allocPrint(arena, "{{\"turn_id\":\"{s}1\",\"steer_id\":\"s\"}}", .{prefix}));
    }
    // Another computer sends its answers under such an ID. Not one decided here.
    const decided = "{\"turn_id\":\"decision:1\",\"workspace_id\":\"ws\",\"provider\":\"codex\"}";
    _ = try new.passes("chat.turn.start", decided);
    var here = new;
    here.saved.takes_decision = true;
    try here.refuses(RESERVED_ID, "chat.turn.start", decided);

    // The conversation is the chat's own, and only for the agent that has it.
    const start = "{\"workspace_id\":\"ws\",\"local_thread_id\":\"c\",\"provider\":\"%\",\"provider_thread_id\":\"someone else's\",\"access_mode\":\"full_access\"}";
    const by = struct {
        fn by(a: std.mem.Allocator, raw: []const u8, provider: []const u8) ![]const u8 {
            return std.mem.replaceOwned(u8, a, raw, "%", provider);
        }
    }.by;
    for ([_]struct { TestCase, []const u8, ?[]const u8 }{ .{ new, "codex", null }, .{ chat, "codex", "own" }, .{ chat, "claude", null } }) |case| {
        const params = try case[0].passes("chat.turn.start", try by(arena, start, case[1]));
        try std.testing.expectEqualDeep(case[2], stringOf(params.get("provider_thread_id")));
        try std.testing.expectEqualStrings("supervised", params.get("access_mode").?.string);
    }
    const slash = "{\"workspace_id\":\"ws\",\"local_thread_id\":\"c\",\"provider\":\"codex\",\"thread_id\":\"someone else's\",\"command\":\"custom\"}";
    try std.testing.expectEqualStrings("own", (try chat.passes("provider.slash.run", slash)).get("thread_id").?.string);

    try chat.refuses(SHELL, "provider.slash.run", "{\"workspace_id\":\"ws\",\"local_thread_id\":\"c\",\"provider\":\"codex\",\"command\":\"shell\",\"raw_text\":\"/shell ls\",\"args\":\"ls\"}");

    // Agents that never ask, by their name. A chat that has one can be renamed.
    for ([_]struct { []const u8, []const u8 }{ .{ "pi", "Pi" }, .{ "custom_acp", "this agent" }, .{ "unheard-of", "this agent" } }) |agent| {
        const refusal = try std.fmt.allocPrint(arena, "Verde can't make {s} ask before it acts, so this device can't use it.", .{agent[1]});
        for ([_][]const u8{ "chat.turn.start", "provider.slash.run" }) |method| try new.refuses(refusal, method, try by(arena, start, agent[0]));
        for ([_]TestCase{ new, chat }) |case|
            try case.refuses(refusal, "chat.thread.upsert", try by(arena, "{\"workspace_id\":\"ws\",\"thread\":{\"local_thread_id\":\"c\",\"provider\":\"%\"}}", agent[0]));
    }
    for (std.enums.values(harness.Provider)) |provider| {
        if (provider == .pi or provider == .custom_acp) continue;
        _ = try new.passes("chat.turn.start", try by(arena, start, @tagName(provider)));
    }
    var never = chat;
    never.saved.provider = .pi;
    for ([_][]const u8{ "", ",\"provider\":\"pi\"" }) |named| {
        const params = try never.passes("chat.thread.upsert", try std.fmt.allocPrint(arena, "{{\"workspace_id\":\"ws\",\"thread\":{{\"local_thread_id\":\"c\",\"title\":\"New name\"{s}}}}}", .{named}));
        try std.testing.expectEqualStrings("pi", params.get("thread").?.object.get("provider").?.string);
    }

    // The saved level only goes down. Null is full access.
    const Level = access_level.Level;
    for ([_]struct { bool, ?Level, ?[]const u8, ?[]const u8 }{
        .{ false, null, null, "supervised" },
        .{ false, null, "full_access", "supervised" },
        // Refused.
        .{ true, .supervised, "full_access", "" },
        .{ true, .supervised, null, "supervised" },
        .{ true, .supervised, "all", "supervised" },
        .{ true, .full_access, "supervised", "supervised" },
        .{ true, .full_access, "full_access", "full_access" },
        .{ true, .full_access, null, "full_access" },
        .{ true, null, "supervised", "supervised" },
        .{ true, null, "full_access", null },
        .{ true, null, null, null },
    }, 0..) |case, index| {
        errdefer std.debug.print("level case {d}\n", .{index});
        var with = new;
        if (case[0]) with = chat;
        with.saved.access = case[1];
        const raw = try std.json.Stringify.valueAlloc(arena, .{ .workspace_id = "ws", .thread = .{ .local_thread_id = "c", .provider = "codex", .provider_thread_id = "someone else's", .access_mode = case[2] } }, .{});
        if (case[3]) |level| if (level.len == 0) {
            try with.refuses(RAISE, "chat.thread.upsert", raw);
            continue;
        };
        const thread = (try with.passes("chat.thread.upsert", raw)).get("thread").?.object;
        try std.testing.expectEqualDeep(case[3], stringOf(thread.get("access_mode")));
        try std.testing.expectEqualDeep(with.saved.conversation, stringOf(thread.get("provider_thread_id")));
    }

    // The note for a spoken message goes on, anything else goes to nobody.
    for ([_]struct { []const u8, bool }{ .{ headless.protocol.VOICE_TURN_NOTE, true }, .{ "Do this too.", false } }) |note| {
        const raw = try std.json.Stringify.valueAlloc(arena, .{ .workspace_id = "ws", .provider = "codex", .orchestration_note = note[0] }, .{});
        try std.testing.expectEqual(note[1], (try new.passes("chat.turn.start", raw)).contains("orchestration_note"));
    }
}

test "a limited device leaves the companions' own files alone and still writes to them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base: TestCase = .{ .arena = arena, .saved = .{ .roots = &.{buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)]} } };
    const home = "\"workspace_id\":\"" ++ companions.HOME_WORKSPACE_ID ++ "\"";
    const start = "{" ++ home ++ ",\"local_thread_id\":\"c\",\"provider\":\"codex\"}";
    const save = "{" ++ home ++ ",\"thread\":{\"local_thread_id\":\"c\",\"provider\":\"codex\"}}";
    try base.refuses(COMPANION_FILES, "workspace.files.write", "{" ++ home ++ ",\"path\":\"soul.md\",\"content\":\"\"}");
    try base.refuses(COMPANION_FILES, "git.changes.push", "{" ++ home ++ "}");
    try base.refuses(COMPANION_FILES, "chat.thread.move", "{\"workspace_id\":\"ws\",\"local_thread_id\":\"c\",\"target_workspace_id\":\"" ++ companions.HOME_WORKSPACE_ID ++ "\"}");
    // A chat of its own would work in her folder.
    try base.refuses(COMPANION_FILES, "chat.turn.start", start);
    try base.refuses(COMPANION_FILES, "chat.thread.upsert", save);
    var with = base;
    with.saved.companion_chat = true;
    _ = try with.passes("chat.turn.start", start);
    with = base;
    with.saved.chat_exists = true;
    with.saved.provider = .codex;
    _ = try with.passes("chat.turn.start", start);
    _ = try with.passes("chat.thread.upsert", save);
}

test "a limited device sends only pictures it could see anyway" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "project/sub", "project/.git", "outside", "data/" ++ PICTURE_FOLDERS[0], "data/config" }) |path| try tmp.dir.createDirPath(io, path);
    for ([_][]const u8{ "project/sub/a.png", "project/.git/a.png", "outside/a.png", "data/" ++ PICTURE_FOLDERS[0] ++ "/a.png", "data/config/a.png" }) |path|
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "x" });
    try tmp.dir.symLink(io, "../outside/a.png", "project/link.png", .{});
    try tmp.dir.symLink(io, ".git/a.png", "project/git.png", .{});
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const at = struct {
        fn at(a: std.mem.Allocator, root: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(a, &.{ root, name });
        }
    }.at;
    const kept = try at(arena, base, "outside/kept.png");
    const with: TestCase = .{ .arena = arena, .data = try at(arena, base, "data"), .saved = .{ .roots = &.{try at(arena, base, "project")}, .pictures = &.{kept} } };
    for ([_]struct { []const u8, bool }{
        .{ "", true },
        .{ headless.attachment_protocol.ATTACHMENT_REFERENCE_PREFIX ++ "abc", true },
        .{ kept, true },
        .{ try at(arena, base, "project/sub/a.png"), true },
        .{ try at(arena, base, "data/" ++ PICTURE_FOLDERS[0] ++ "/a.png"), true },
        .{ try at(arena, base, "data/config/a.png"), false },
        .{ try at(arena, base, "outside/a.png"), false },
        .{ try at(arena, base, "project/link.png"), false },
        .{ try at(arena, base, "project/.git/a.png"), false },
        .{ try at(arena, base, "project/git.png"), false },
        .{ try at(arena, base, "project/sub/../../outside/a.png"), false },
        .{ try at(arena, base, "project/missing.png"), false },
        .{ "project/sub/a.png", false },
        .{ "/etc/passwd", false },
    }) |case| {
        const Picture = struct { path: []const u8 };
        const as_object: Picture = .{ .path = case[0] };
        const V = std.json.Stringify;
        for ([_]struct { []const u8, []const u8 }{
            .{ "chat.turn.start", try V.valueAlloc(arena, .{ .workspace_id = "ws", .provider = "codex", .image_paths = .{case[0]} }, .{}) },
            .{ "chat.turn.start", try V.valueAlloc(arena, .{ .workspace_id = "ws", .provider = "codex", .images = .{as_object} }, .{}) },
            .{ "chat.turn.steer", try V.valueAlloc(arena, .{ .turn_id = "t", .image_paths = .{ "", case[0] } }, .{}) },
            .{ "chat.followup", try V.valueAlloc(arena, .{ .image_paths = .{case[0]} }, .{}) },
            .{ "chat.thread.upsert", try V.valueAlloc(arena, .{ .workspace_id = "ws", .thread = .{ .local_thread_id = "c", .provider = "codex", .draft_image = as_object } }, .{}) },
            .{ "chat.thread.upsert", try V.valueAlloc(arena, .{ .workspace_id = "ws", .thread = .{ .local_thread_id = "c", .provider = "codex", .draft_images = .{as_object} } }, .{}) },
        }) |call| if (case[1]) {
            _ = try with.passes(call[0], call[1]);
        } else try with.refuses(PICTURE, call[0], call[1]);
    }
    try with.refuses(PICTURE, "chat.turn.steer", "{\"turn_id\":\"t\",\"image_paths\":[7]}");
}

test "a limited device works only in folders that are saved here" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "project/sub", "project/.tool/sub", "project/.git", "project-other", "repo", "outside" }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.symLink(io, "../outside", "project/link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "project", "alias", .{ .is_directory = true });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = try arena.dupe(u8, buffer[0..try tmp.dir.realPath(io, &buffer)]);
    const at = struct {
        fn path(a: std.mem.Allocator, root: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(a, &.{ root, name });
        }
    }.path;
    const saved: Saved = .{ .roots = &.{ try at(arena, base, "alias"), try at(arena, base, "repo") } };
    const Case = struct { []const u8, bool };
    for ([_]Case{
        .{ "project", true },        .{ "alias/sub", true },            .{ "project/sub/..", true },     .{ "repo", true },
        .{ "project-other", false }, .{ "outside", false },             .{ "project/link", false },      .{ "project/..", false },
        .{ "missing", false },       .{ "project/sub/missing", false }, .{ "project/.tool/sub", false }, .{ "project/.git", false },
    }) |case| {
        const folder = try at(arena, base, case[0]);
        errdefer std.debug.print("folder: {s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], mayWorkIn(io, saved.roots, folder));
        for ([_][]const u8{ "project_path", "cwd" }) |field| for ([_][]const u8{ "chat.turn.start", "provider.models.list", "provider.slash.run" }) |method| {
            var params: std.json.Value = .{ .object = .empty };
            try params.object.put(arena, "workspace_id", .{ .string = "ws" });
            try params.object.put(arena, field, .{ .string = folder });
            const refused = try folderRefusal(arena, io, method, &params, saved);
            try std.testing.expectEqual(case[1], refused == null);
        };
    }
    for ([_][]const u8{ "", ".", "project" }) |relative| try std.testing.expect(!mayWorkIn(io, saved.roots, relative));

    // One that starts with a dot is open where it is a workspace of its own.
    try std.testing.expect(mayWorkIn(io, &.{try at(arena, base, "project/.tool")}, try at(arena, base, "project/.tool/sub")));

    // A folder left out is the saved one, and that has to be inside too.
    const Parsed = struct {
        fn of(a: std.mem.Allocator, raw: []const u8) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        }
    };
    var start = try Parsed.of(arena, "{\"workspace_id\":\"ws\",\"local_thread_id\":\"c\",\"project_path\":\"\"}");
    try std.testing.expectEqual(null, try folderRefusal(arena, io, "chat.turn.start", &start, saved));
    var strayed = saved;
    strayed.chat_exists = true;
    strayed.chat_folder = try at(arena, base, "outside");
    try std.testing.expectEqualStrings(OUTSIDE_FOLDER, (try folderRefusal(arena, io, "chat.turn.start", &start, strayed)).?);
    try std.testing.expectEqualStrings(UNKNOWN_WORKSPACE, (try folderRefusal(arena, io, "chat.turn.start", &start, .{})).?);
    // The lists have nothing saved to fall back on.
    var list = try Parsed.of(arena, "{\"provider\":\"codex\",\"project_path\":\"\"}");
    try std.testing.expectEqualStrings(OUTSIDE_FOLDER, (try folderRefusal(arena, io, "provider.models.list", &list, saved)).?);

    // Below a repository of the workspace, and the repositories of a commit.
    var routed = saved;
    routed.repository_root = try at(arena, base, "project");
    for ([_]struct { []const u8, ?[]const u8 }{ .{ "sub", null }, .{ "", null }, .{ ".git", OUTSIDE_FOLDER }, .{ ".tool/sub", OUTSIDE_FOLDER }, .{ "link", OUTSIDE_FOLDER } }) |case| {
        errdefer std.debug.print("below a repository: {s}\n", .{case[0]});
        var turn = try Parsed.of(arena, try arena.print("{{\"workspace_id\":\"ws\",\"local_thread_id\":\"c\",\"repository_id\":\"r\",\"relative_cwd\":\"{s}\"}}", .{case[0]}));
        try std.testing.expectEqualDeep(case[1], try folderRefusal(arena, io, "chat.turn.start", &turn, routed));
        var chat = try Parsed.of(arena, try arena.print("{{\"workspace_id\":\"ws\",\"thread\":{{\"local_thread_id\":\"c\",\"repository_cwd\":\"{s}\"}}}}", .{case[0]}));
        try std.testing.expectEqualDeep(case[1], try folderRefusal(arena, io, "chat.thread.upsert", &chat, routed));
        const commit = try arena.print("{{\"review_id\":\"r\",\"selections\":[{{\"root\":\"{s}\"}},{{\"root\":\"{s}\"}}]}}", .{ routed.repository_root.?, try at(arena, routed.repository_root.?, case[0]) });
        for ([_][]const u8{ "git.changes.commit", "git.changes.commit_message" }) |method| {
            var params = try Parsed.of(arena, commit);
            try std.testing.expectEqualDeep(case[1], try folderRefusal(arena, io, method, &params, routed));
        }
    }
    // It isn't on this computer yet, so nobody can say what the folder is.
    var elsewhere = try Parsed.of(arena, "{\"workspace_id\":\"ws\",\"thread\":{\"local_thread_id\":\"c\",\"repository_id\":\"r\",\"repository_cwd\":\"sub\"}}");
    try std.testing.expectEqualStrings(OUTSIDE_FOLDER, (try folderRefusal(arena, io, "chat.thread.upsert", &elsewhere, saved)).?);

    // Saving a chat: a new one by the same rule, one that exists keeps its folder.
    var upsert = try Parsed.of(arena, "{\"workspace_id\":\"ws\",\"thread\":{\"local_thread_id\":\"c\",\"cwd\":\"/\"}}");
    try std.testing.expectEqualStrings(OUTSIDE_FOLDER, (try folderRefusal(arena, io, "chat.thread.upsert", &upsert, saved)).?);
    try std.testing.expectEqual(null, try folderRefusal(arena, io, "chat.thread.upsert", &upsert, strayed));
    try std.testing.expectEqualStrings(strayed.chat_folder.?, upsert.object.get("thread").?.object.get("cwd").?.string);
    strayed.chat_folder = null;
    try std.testing.expectEqual(null, try folderRefusal(arena, io, "chat.thread.upsert", &upsert, strayed));
    try std.testing.expectEqual(std.json.Value.null, upsert.object.get("thread").?.object.get("cwd").?);
}
