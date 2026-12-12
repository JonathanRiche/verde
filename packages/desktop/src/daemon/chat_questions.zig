//! Structured decisions resolved in-place by a waiting ask_user call.
//! All operations run under the store mutex and allocate into a request arena.
const std = @import("std");
const zqlite = @import("zqlite");
const decisions = @import("companion_decisions.zig");
const companions = @import("companions.zig");
const form = @import("question_form.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const Card = struct {
    id: []const u8,
    thread_id: []const u8,
    workspace_id: []const u8,
    turn_id: []const u8,
    title: []const u8,
    status: []const u8,
    questions: Value,
    answers: ?Value = null,
};

pub const Entry = struct {
    card: Card,
    // Empty means the human is the respondent, including after escalation.
    companion_id: []const u8,
};

// The turn ledger is authoritative, including after cancellation or deletion.
// Only resolved forms outlive a terminal turn.
const select =
    \\select d.id,d.thread_id,t.workspace_id,d.turn_id,d.title,d.status,d.question,d.resolution_answer,d.companion_id
    \\from companion_decisions d join chat_turns t on t.turn_id=d.turn_id and t.local_thread_id=d.thread_id
    \\where d.origin_kind='question' and (d.status='resolved' or (d.status='open' and t.status='running'))
;

fn decode(arena: Allocator, bytes: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, bytes, .{ .allocate = .alloc_always });
}

fn read(arena: Allocator, row: anytype) !Entry {
    return .{
        .companion_id = try arena.dupe(u8, row.text(8)),
        .card = .{
            .id = try arena.dupe(u8, row.text(0)),
            .thread_id = try arena.dupe(u8, row.text(1)),
            .workspace_id = try arena.dupe(u8, row.text(2)),
            .turn_id = try arena.dupe(u8, row.text(3)),
            .title = try arena.dupe(u8, row.text(4)),
            .status = try arena.dupe(u8, row.text(5)),
            .questions = try decode(arena, row.text(6)),
            .answers = if (row.nullableText(7)) |bytes| try decode(arena, bytes) else null,
        },
    };
}

pub fn list(conn: zqlite.Conn, arena: Allocator, thread: ?[]const u8) ![]Card {
    var rows = if (thread) |id|
        try conn.rows(select ++ " and d.thread_id=? and (d.companion_id='' or d.status='resolved') order by d.rowid", .{id})
    else
        try conn.rows(select ++ " and d.status='open' and d.companion_id='' order by d.rowid desc", .{});
    defer rows.deinit();
    var cards: std.ArrayList(Card) = .empty;
    while (rows.next()) |row| try cards.append(arena, (try read(arena, row)).card);
    if (rows.err) |err| return err;
    return cards.items;
}

fn find(conn: zqlite.Conn, arena: Allocator, id: []const u8) !Entry {
    var row = (try conn.row(select ++ " and d.id=?", .{id})) orelse return error.ResourceNotFound;
    defer row.deinit();
    return read(arena, row);
}

pub fn required(params: Value, key: []const u8) ![]const u8 {
    const v = params.object.get(key) orelse return error.InvalidParams;
    if (v != .string or v.string.len == 0) return error.InvalidParams;
    return v.string;
}

pub fn get(conn: zqlite.Conn, arena: Allocator, params: Value) !Entry {
    const entry = try find(conn, arena, try required(params, "id"));
    if (!std.mem.eql(u8, entry.card.thread_id, try required(params, "thread_id")) or
        !std.mem.eql(u8, entry.card.turn_id, try required(params, "turn_id"))) return error.ResourceNotFound;
    return entry;
}

/// Follow visible delegation across workspaces, including a crew member's
/// own workers. When two different companions share a worker, neither can
/// decide unilaterally. The question goes to the human.
pub fn crewOwner(conn: zqlite.Conn, arena: Allocator, workspace: []const u8, thread: []const u8) !?struct { id: []const u8, thread_id: []const u8 } {
    if (std.mem.eql(u8, workspace, companions.HOME_WORKSPACE_ID)) return null;
    var row = (try conn.row(
        \\with recursive ancestors(ws,id) as (
        \\  select ?1,?2
        \\  union select coalesce(l.parent_workspace_id,l.workspace_id),l.parent_thread_id
        \\  from chat_links l join ancestors a on l.workspace_id=a.ws and l.local_thread_id=a.id
        \\  where l.hidden=0 and a.ws<>?3
        \\)
        \\select min(c.id),min(c.thread_id) from ancestors a join companions c on c.thread_id=a.id
        \\where a.ws=?3 having count(*)=1
    , .{ workspace, thread, companions.HOME_WORKSPACE_ID })) orelse return null;
    defer row.deinit();
    return .{ .id = try arena.dupe(u8, row.text(0)), .thread_id = try arena.dupe(u8, row.text(1)) };
}

pub const Created = struct {
    entry: Entry,
    inserted: bool,
    companion_thread: ?[]const u8 = null,
};

pub fn create(conn: zqlite.Conn, arena: Allocator, params: Value, now: i64) !Created {
    const thread = try required(params, "thread_id");
    const turn = try required(params, "turn_id");
    const title = std.mem.trim(u8, try required(params, "title"), &std.ascii.whitespace);
    if (title.len == 0 or title.len > decisions.MAX_TITLE_BYTES or std.mem.indexOfAny(u8, title, "\r\n\x00") != null) return error.InvalidParams;
    const workspace = blk: {
        var row = (try conn.row("select workspace_id from chat_turns where turn_id=? and local_thread_id=? and status='running'", .{ turn, thread })) orelse return error.ResourceNotFound;
        defer row.deinit();
        break :blk try arena.dupe(u8, row.text(0));
    };
    const questions = try form.normalize(arena, params);
    const encoded = try std.json.Stringify.valueAlloc(arena, questions, .{});
    if (try conn.row(select ++ " and d.thread_id=? and d.turn_id=? and d.status='open' and d.title=? and d.question=?", .{ thread, turn, title, encoded })) |row| {
        defer row.deinit();
        return .{ .entry = try read(arena, row), .inserted = false };
    }
    const owner = try crewOwner(conn, arena, workspace, thread);
    const id = try decisions.mintId(arena);
    try conn.exec(
        \\insert into companion_decisions(id,companion_id,origin_kind,title,question,workspace_id,thread_id,turn_id,blocking,created_at_ms,updated_at_ms)
        \\values (?,?,'question',?,?,?,?,?,1,?,?)
    , .{ id, if (owner) |parent| parent.id else "", title, encoded, workspace, thread, turn, now, now });
    return .{ .entry = try find(conn, arena, id), .inserted = true, .companion_thread = if (owner) |parent| parent.thread_id else null };
}

/// A companion can finish or lose its crew link without calling answer_question.
/// The waiting tool's next poll hands the still-open form to the human.
pub fn needsFallback(conn: zqlite.Conn, arena: Allocator, entry: Entry) !bool {
    if (entry.companion_id.len == 0 or entry.card.answers != null) return false;
    const parent = (try crewOwner(conn, arena, entry.card.workspace_id, entry.card.thread_id)) orelse return true;
    if (!std.mem.eql(u8, parent.id, entry.companion_id)) return true;
    var row = (try conn.row(
        "select 1 from chat_turns where workspace_id=? and local_thread_id=? and status in ('accepted','running','waiting_approval') limit 1",
        .{ companions.HOME_WORKSPACE_ID, parent.thread_id },
    )) orelse return true;
    row.deinit();
    return false;
}

pub fn escalate(conn: zqlite.Conn, entry: Entry, now: i64) !void {
    try conn.exec("update companion_decisions set companion_id='',updated_at_ms=? where id=? and status='open' and companion_id=? and companion_id<>''", .{ now, entry.card.id, entry.companion_id });
    if (conn.changes() != 1) return error.InvalidState;
}

pub fn answer(conn: zqlite.Conn, arena: Allocator, params: Value, caller: ?[]const u8, now: i64) !Entry {
    const entry = try find(conn, arena, try required(params, "id"));
    if (!std.mem.eql(u8, entry.companion_id, caller orelse "")) return error.AccessDenied;
    if (caller) |id| {
        const owner = (try crewOwner(conn, arena, entry.card.workspace_id, entry.card.thread_id)) orelse return error.AccessDenied;
        if (!std.mem.eql(u8, owner.id, id)) return error.AccessDenied;
    }
    const escalate_value = params.object.get("escalate") orelse Value{ .bool = false };
    if (escalate_value != .bool) return error.InvalidParams;
    if (escalate_value.bool) {
        if (caller == null or (params.object.get("answers") orelse .null) != .null) return error.InvalidParams;
        try escalate(conn, entry, now);
    } else {
        const answers = params.object.get("answers") orelse return error.InvalidParams;
        try form.validateAnswers(arena, entry.card.questions, answers);
        for (answers.array.items) |*answer_item| {
            if (!answer_item.object.contains("selected")) try answer_item.object.put(arena, "selected", .{ .array = .init(arena) });
        }
        const encoded = try std.json.Stringify.valueAlloc(arena, answers, .{});
        if (entry.card.answers) |previous| {
            if (std.mem.eql(u8, encoded, try std.json.Stringify.valueAlloc(arena, previous, .{}))) return entry;
            return error.InvalidState;
        }
        try conn.exec("update companion_decisions set status='resolved',resolution_answer=?,resolved_at_ms=?,updated_at_ms=? where id=? and status='open' and companion_id=?", .{ encoded, now, now, entry.card.id, entry.companion_id });
        if (conn.changes() != 1) return error.InvalidState;
    }
    return find(conn, arena, entry.card.id);
}
