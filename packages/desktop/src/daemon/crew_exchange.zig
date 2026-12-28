//! Which rows of a companion's chat belong to an exchange with another chat (a
//! crew or another companion) rather than to the human. Clients fold those rows
//! into one line, and a turn that holds nothing else asks for no attention.
//!
//! The whole decision is here. Reading a transcript, the live turn and the end
//! of a turn all ask this module, and it only trusts what the daemon wrote: who
//! the turn's first message is from, how the turn ended, and where a later
//! message came from. Anything it cannot place counts as the human's, and then
//! the whole turn shows as usual.

const std = @import("std");
const zqlite = @import("zqlite");
const store_protocol = @import("headless").store_protocol;
const companions = @import("companions.zig");
const message_askers = @import("message_askers.zig");

const Allocator = std.mem.Allocator;
const Message = store_protocol.Message;
pub const Exchange = store_protocol.CrewExchange;

const AGENT = message_askers.AGENT;
const AGENT_TITLED = message_askers.AGENT_TITLED;
/// Opens a prompt that the daemon delivered for another chat.
const PARENT_FENCE = "<verde_parent_message";
/// Enough of a row's text to recognise a fence or the tool a call names.
const HEAD_BYTES = "256";

const Role = enum { user, assistant, other };

/// One row of a turn, in transcript order.
const Row = struct {
    message_id: []const u8 = "",
    role: Role,
    author: []const u8,
    /// The start of the text, without leading whitespace.
    head: []const u8,
    tool_call: bool = false,
    /// Kind of its `message_senders` row, "" without one.
    sender_kind: []const u8 = "",
};

const Marks = struct {
    /// Parallel to the rows.
    marked: []const bool,
    /// Last answer for the human, as an index into the rows.
    unmarked_answer: ?usize,
};

fn isCompanion(sender_kind: []const u8) bool {
    return std.mem.eql(u8, sender_kind, "companion") or std.mem.eql(u8, sender_kind, "remote_companion");
}

/// A message steered into a turn that provably came from another chat. A known
/// sender decides: a routine is the human's own standing request.
pub fn steerIsAutomatic(steer_id: []const u8, body: []const u8, sender_kind: []const u8) bool {
    if (sender_kind.len > 0) return isCompanion(sender_kind);
    return std.mem.startsWith(u8, steer_id, "child-event:") or
        std.mem.startsWith(u8, steer_id, "remote-child-event:") or
        std.mem.startsWith(u8, std.mem.trimStart(u8, body, &std.ascii.whitespace), PARENT_FENCE);
}

fn wakesTurn(author: []const u8) bool {
    return std.mem.eql(u8, author, "Background task completed") or std.mem.eql(u8, author, "Background task failed");
}

/// Marks the rows of a turn another chat started, or null when the human wrote
/// in it or it reports a blocker. Needs every row of the turn, whichever page is being read.
fn mark(arena: Allocator, turn_id: []const u8, user_message_id: []const u8, rows: []const Row) !?Marks {
    const steer_prefix = try std.fmt.allocPrint(arena, "turn:{s}:steer:", .{turn_id});
    const marked = try arena.alloc(bool, rows.len);
    @memset(marked, false);
    var reply: ?usize = null;
    var reply_settled = false;
    for (rows, 0..) |row, index| {
        if (row.message_id.len > 0 and std.mem.eql(u8, row.message_id, user_message_id)) {
            marked[index] = true;
        } else if (std.mem.startsWith(u8, row.message_id, steer_prefix)) {
            if (!steerIsAutomatic(row.message_id[steer_prefix.len..], row.head, row.sender_kind)) return null;
        } else switch (row.role) {
            .user => return null,
            .assistant => if (row.head.len > 0 and !reply_settled) {
                reply = index;
            },
            // The reply to the other chat comes before the first wake-up;
            // what the companion says after one is news for the human.
            .other => if (wakesTurn(row.author)) {
                reply_settled = reply_settled or reply != null;
            } else if (std.mem.eql(u8, store_protocol.toolRowName(row.head), "report_chat_blocked")) {
                return null;
            } else {
                marked[index] = store_protocol.foldsAsTool(row.author, row.head, row.tool_call);
            },
        }
    }
    if (reply) |index| marked[index] = true;
    var unmarked_answer: ?usize = null;
    for (rows, marked, 0..) |row, is_marked, index| {
        if (row.role == .assistant and row.head.len > 0 and !is_marked) unmarked_answer = index;
    }
    return .{ .marked = marked, .unmarked_answer = unmarked_answer };
}

const Turn = struct {
    exchange: Exchange,
    user_message_id: []const u8,
    completed: bool,
};

fn threadRow(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) !?i64 {
    var row = (try conn.row("select t.id from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=? and t.local_thread_id=?", .{ workspace_id, thread_id })) orelse return null;
    defer row.deinit();
    return row.int(0);
}

const Other = struct { name: []const u8 = "", thread_id: []const u8 = "" };

/// The chat a message came from: the one the daemon proved, else the parent the
/// message named. Both or neither: a name without its chat could belong to
/// a private one, and nobody could tell.
fn otherChat(conn: zqlite.Conn, arena: Allocator, message_id: []const u8, thread_id: []const u8, named_parent: []const u8) !Other {
    const chat = (try message_askers.find(conn, arena, message_id, .{ .workspace_id = companions.HOME_WORKSPACE_ID, .thread_id = thread_id })) orelse (try chatNamed(conn, arena, named_parent)) orelse return .{};
    return .{ .name = (try message_askers.nameOf(conn, arena, chat)) orelse return .{}, .thread_id = chat.thread_id };
}

/// A named parent comes without its workspace. Null when two chats have the id.
pub fn chatNamed(conn: zqlite.Conn, arena: Allocator, thread_id: []const u8) !?message_askers.Chat {
    if (thread_id.len == 0) return null;
    var row = (try conn.row("select min(w.workspace_id), count(*) from threads t join workspaces w on w.id=t.workspace_id where t.local_thread_id=?", .{thread_id})) orelse return null;
    defer row.deinit();
    if (row.int(1) != 1) return null;
    return .{ .workspace_id = try arena.dupe(u8, row.text(0)), .thread_id = thread_id };
}

/// The turn when another chat provably started it.
fn findTurn(conn: zqlite.Conn, arena: Allocator, thread_row: i64, thread_id: []const u8, turn_id: []const u8) !?Turn {
    var row = (try conn.row(
        \\select t.user_message_id, t.status, m.author, coalesce(s.kind,''), coalesce(s.name,''),
        \\ coalesce((select c.thread_id from companions c where c.id=s.companion_id),''),
        \\ coalesce(o.parent_thread_id,'')
        \\from chat_turns t
        \\join messages m on m.thread_id=?1 and m.message_id=t.user_message_id
        \\left join message_senders s on s.message_id=m.message_id
        \\left join chat_task_origins o on o.task_id=t.turn_id
        \\where t.turn_id=?2 and t.workspace_id=?3 and t.local_thread_id=?4 and m.role=0
    , .{ thread_row, turn_id, companions.HOME_WORKSPACE_ID, thread_id })) orelse return null;
    defer row.deinit();
    const author = row.text(2);
    const kind = row.text(3);
    const from_companion = isCompanion(kind);
    if (kind.len > 0 and !from_companion) return null;
    if (!from_companion and !std.mem.startsWith(u8, author, AGENT_TITLED) and !std.mem.eql(u8, author, AGENT)) return null;
    const other: Other = if (from_companion and row.text(4).len > 0)
        .{ .name = row.text(4), .thread_id = if (row.text(5).len > 0) row.text(5) else row.text(6) }
    else
        try otherChat(conn, arena, row.text(0), thread_id, row.text(6));
    return .{
        .exchange = .{
            .id = try arena.dupe(u8, turn_id),
            .name = try arena.dupe(u8, other.name),
            .thread_id = try arena.dupe(u8, other.thread_id),
        },
        .user_message_id = try arena.dupe(u8, row.text(0)),
        .completed = std.mem.eql(u8, row.text(1), "completed"),
    };
}

/// A form the companion showed in this turn that the human answered.
fn humanAnswered(conn: zqlite.Conn, turn_id: []const u8) !bool {
    var row = (try conn.row(
        "select 1 from companion_decisions where turn_id=? and origin_kind='question' and status='resolved' and topic_key not in ('crew','delegated') limit 1",
        .{turn_id},
    )) orelse return false;
    row.deinit();
    return true;
}

/// The exchange a turn that was just accepted belongs to, for its live tail.
pub fn forAcceptedTurn(conn: zqlite.Conn, arena: Allocator, workspace_id: []const u8, thread_id: []const u8, turn_id: []const u8) !?Exchange {
    if (!std.mem.eql(u8, workspace_id, companions.HOME_WORKSPACE_ID)) return null;
    const thread_row = (try threadRow(conn, workspace_id, thread_id)) orelse return null;
    return (try findTurn(conn, arena, thread_row, thread_id, turn_id) orelse return null).exchange;
}

pub const Ending = struct {
    /// The last answer in the turn that is for the human; null when every
    /// answer went to the other chat, which is no news for the human.
    answer: ?[]const u8,
};

/// How a completing turn that another chat started ends for the human, or null
/// when it is not such an exchange. `messages` are the turn's rows as they are
/// about to be stored.
pub fn ending(conn: zqlite.Conn, arena: Allocator, workspace_id: []const u8, thread_id: []const u8, turn_id: []const u8, messages: []const Message) !?Ending {
    if (!std.mem.eql(u8, workspace_id, companions.HOME_WORKSPACE_ID)) return null;
    const thread_row = (try threadRow(conn, workspace_id, thread_id)) orelse return null;
    const turn = (try findTurn(conn, arena, thread_row, thread_id, turn_id)) orelse return null;
    if (try humanAnswered(conn, turn_id)) return null;
    const rows = try arena.alloc(Row, messages.len);
    for (rows, messages) |*row, message| row.* = .{
        .message_id = message.message_id,
        .role = if (std.mem.eql(u8, message.role, "user")) .user else if (std.mem.eql(u8, message.role, "assistant")) .assistant else .other,
        .author = message.author,
        .head = std.mem.trimStart(u8, message.body, &std.ascii.whitespace),
        .tool_call = message.tool_call_kind != null,
        .sender_kind = try senderKind(conn, arena, message.message_id),
    };
    const marks = (try mark(arena, turn_id, turn.user_message_id, rows)) orelse return null;
    return .{ .answer = if (marks.unmarked_answer) |index| messages[index].body else null };
}

fn senderKind(conn: zqlite.Conn, arena: Allocator, message_id: []const u8) ![]const u8 {
    var row = (try conn.row("select kind from message_senders where message_id=?", .{message_id})) orelse return "";
    defer row.deinit();
    return try arena.dupe(u8, row.text(0));
}

/// The turn a stored row belongs to, from the id the daemon gave the row.
/// Steered and mid-task rows are never marked, so they have none here.
fn turnIdOf(message_id: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, message_id, "turn:")) return null;
    const rest = message_id["turn:".len..];
    if (std.mem.indexOf(u8, rest, ":steer:") != null or std.mem.indexOf(u8, rest, ":mid-task:") != null) return null;
    if (std.mem.lastIndexOf(u8, rest, ":msg:")) |end| return rest[0..end];
    return if (std.mem.endsWith(u8, rest, ":user")) rest[0 .. rest.len - ":user".len] else null;
}

/// The turn a client chose the first message's id for.
fn turnStartedBy(conn: zqlite.Conn, arena: Allocator, thread_id: []const u8, message: Message) !?[]const u8 {
    if (message.message_id.len == 0 or !std.mem.eql(u8, message.role, "user")) return null;
    if (message.sender == null and !std.mem.startsWith(u8, message.author, AGENT)) return null;
    var row = (try conn.row("select turn_id from chat_turns where workspace_id=? and local_thread_id=? and user_message_id=?", .{ companions.HOME_WORKSPACE_ID, thread_id, message.message_id })) orelse return null;
    defer row.deinit();
    return try arena.dupe(u8, row.text(0));
}

pub const Finished = struct {
    exchange: Exchange,
    /// Every answer went to the other chat.
    quiet: bool,
};

/// The exchange a stored turn was, or null when it was none.
pub fn forFinishedTurn(conn: zqlite.Conn, arena: Allocator, workspace_id: []const u8, thread_id: []const u8, turn_id: []const u8) !?Finished {
    if (!std.mem.eql(u8, workspace_id, companions.HOME_WORKSPACE_ID)) return null;
    const thread_row = (try threadRow(conn, workspace_id, thread_id)) orelse return null;
    const turn = (try findTurn(conn, arena, thread_row, thread_id, turn_id)) orelse return null;
    const loaded = (try load(conn, arena, thread_row, turn_id, turn)) orelse return null;
    return .{ .exchange = loaded.exchange, .quiet = loaded.quiet };
}

const Loaded = struct { exchange: Exchange, quiet: bool, marked: std.StringHashMapUnmanaged(void) };

fn load(conn: zqlite.Conn, arena: Allocator, thread_row: i64, turn_id: []const u8, turn: Turn) !?Loaded {
    if (!turn.completed or try humanAnswered(conn, turn_id)) return null;
    // ';' follows ':', so this range is every id that starts with "turn:<id>:".
    // The unary plus keeps SQLite on the id index instead of the whole chat.
    var stored = try conn.rows(
        "select m.message_id, m.role, m.author, m.tool_call_kind is not null," ++
            " substr(ltrim(m.body, char(9,10,11,12,13,32)), 1, " ++ HEAD_BYTES ++ ")," ++
            " coalesce((select s.kind from message_senders s where s.message_id=m.message_id),'')" ++
            " from messages m where m.thread_id=? and m.message_id>=? and m.message_id<? order by +m.sort_index",
        .{ thread_row, try std.fmt.allocPrint(arena, "turn:{s}:", .{turn_id}), try std.fmt.allocPrint(arena, "turn:{s};", .{turn_id}) },
    );
    defer stored.deinit();
    var rows: std.ArrayList(Row) = .empty;
    while (stored.next()) |row| try rows.append(arena, .{
        .message_id = try arena.dupe(u8, row.text(0)),
        .role = switch (row.int(1)) {
            0 => .user,
            1 => .assistant,
            else => .other,
        },
        .author = try arena.dupe(u8, row.text(2)),
        .tool_call = row.int(3) != 0,
        .head = try arena.dupe(u8, row.text(4)),
        .sender_kind = try arena.dupe(u8, row.text(5)),
    });
    if (stored.err) |err| return err;
    const marks = (try mark(arena, turn_id, turn.user_message_id, rows.items)) orelse return null;
    var marked: std.StringHashMapUnmanaged(void) = .empty;
    try marked.put(arena, turn.user_message_id, {});
    for (rows.items, marks.marked) |row, is_marked| if (is_marked) try marked.put(arena, row.message_id, {});
    return .{ .exchange = turn.exchange, .quiet = marks.unmarked_answer == null, .marked = marked };
}

/// Sets `crew_exchange` on the rows of a page that belong to one. Each turn on
/// the page is judged by all its stored rows, so the marks are the same on
/// every page. `allocator` owns the messages; release the marks with `free`.
pub fn annotate(allocator: Allocator, conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8, messages: []Message) !void {
    if (messages.len == 0 or !std.mem.eql(u8, workspace_id, companions.HOME_WORKSPACE_ID)) return;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const thread_row = (try threadRow(conn, workspace_id, thread_id)) orelse return;
    var turns: std.StringHashMapUnmanaged(?struct { Turn, ?Loaded }) = .empty;
    for (messages) |*message| {
        const turn_id = turnIdOf(message.message_id) orelse (try turnStartedBy(conn, arena, thread_id, message.*)) orelse continue;
        const entry = try turns.getOrPut(arena, turn_id);
        if (!entry.found_existing) {
            entry.value_ptr.* = null;
            if (try findTurn(conn, arena, thread_row, thread_id, turn_id)) |turn| {
                entry.value_ptr.* = .{ turn, try load(conn, arena, thread_row, turn_id, turn) };
            }
        }
        const turn, const loaded = entry.value_ptr.* orelse continue;
        if (loaded) |found| if (found.marked.contains(message.message_id)) {
            message.crew_exchange = try dupe(allocator, found.exchange);
        };
        // Stored roles are read by author, which makes an agent's message look
        // like an answer (db/types.zig). This one is known to have started the
        // turn, also while that still runs: clients keep the role they read.
        // Companions are known by their sender instead.
        const from_agent = std.mem.eql(u8, message.author, AGENT) or std.mem.startsWith(u8, message.author, AGENT_TITLED);
        if (from_agent and std.mem.eql(u8, message.message_id, turn.user_message_id) and !std.mem.eql(u8, message.role, "user")) {
            const role = try allocator.dupe(u8, "user");
            allocator.free(message.role);
            message.role = role;
        }
    }
}

/// An owned copy (release with `free`).
pub fn dupe(allocator: Allocator, exchange: Exchange) !Exchange {
    const id = try allocator.dupe(u8, exchange.id);
    errdefer allocator.free(id);
    const name = try allocator.dupe(u8, exchange.name);
    errdefer allocator.free(name);
    return .{ .id = id, .name = name, .thread_id = try allocator.dupe(u8, exchange.thread_id) };
}

pub fn free(allocator: Allocator, exchange: Exchange) void {
    allocator.free(exchange.id);
    allocator.free(exchange.name);
    allocator.free(exchange.thread_id);
}

test "crew exchange rule marks the reply before a wake-up and nothing the human must see" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = [_]Row{
        .{ .message_id = "turn:t:user", .role = .user, .author = "Agent", .head = "Ready?" },
        .{ .message_id = "turn:t:msg:1", .role = .assistant, .author = "Claude", .head = "Checking." },
        .{ .message_id = "turn:t:msg:2", .role = .other, .author = "Ran command", .head = "ls" },
        .{ .message_id = "turn:t:steer:child-event:x:2", .role = .other, .author = "Steering current turn", .head = "[update]" },
        .{ .message_id = "turn:t:msg:4", .role = .other, .author = "MCP tool", .head = "Tool:\nverde.ask_user\n\nInput:\n{", .tool_call = true },
        .{ .message_id = "turn:t:msg:5", .role = .other, .author = "MCP tool", .head = "Input:\nverde.commit\nmessage: ask_user", .tool_call = true },
        .{ .message_id = "turn:t:msg:6", .role = .assistant, .author = "Claude", .head = "Go ahead." },
        .{ .message_id = "turn:t:msg:7", .role = .other, .author = "Background task completed", .head = "build" },
        .{ .message_id = "turn:t:msg:8", .role = .assistant, .author = "Claude", .head = "The build is done." },
    };
    const marks = (try mark(arena, "t", "turn:t:user", &rows)).?;
    try std.testing.expectEqualSlices(bool, &.{ true, false, true, false, false, true, true, false, false }, marks.marked);
    try std.testing.expectEqual(@as(?usize, 8), marks.unmarked_answer);

    var human = rows;
    human[3].message_id = "turn:t:steer:gui-steer:1";
    try std.testing.expect(try mark(arena, "t", "turn:t:user", &human) == null);
    human[3].sender_kind = "companion";
    try std.testing.expect(try mark(arena, "t", "turn:t:user", &human) != null);
    // A routine is the human's own request, so its answer is for them.
    human[3].sender_kind = "routine";
    try std.testing.expect(try mark(arena, "t", "turn:t:user", &human) == null);
    human[3].message_id = "turn:t:mid-task:1:user";
    human[3].role = .user;
    try std.testing.expect(try mark(arena, "t", "turn:t:user", &human) == null);

    // A turn that reports a blocker shows in full, however the provider names the call.
    for ([_][]const u8{ "Tool:\nverde.report_chat_blocked\n\nInput:\n{", "Input:\nverde.report_chat_blocked\nreason: x", "Tool:\nMCP Tool report_chat_blocked\n\nInput:\n{" }) |head| {
        var blocked = rows;
        blocked[5].head = head;
        try std.testing.expect(try mark(arena, "t", "turn:t:user", &blocked) == null);
    }
    try std.testing.expect(!store_protocol.foldsAsTool("Ran command", "Tool:\nMCP Tool record_decision\n\nInput:\n{", true));
    try std.testing.expect(store_protocol.foldsAsTool("Ran command", "rg -n ask_user src", false));
}
