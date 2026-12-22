//! Companion change history (contract R10, "change-chip detail"). Every
//! self-modifying companion tool (`update_soul`, `update_user`, `remember`,
//! `forget`, `journal`, `update_profile`, `set_autonomy`, `set_scope`,
//! `add_rule` / `update_rule` / `remove_rule`, `create_skill` /
//! `update_skill` / `remove_skill`) writes one row at the moment it runs, holding that event's exact change: a bounded line diff for
//! files, or before/after values for fields. Rows are computed from the real
//! before/after, so later edits never change them. Forgotten memories are
//! redacted from every earlier row. The table lives in the daemon
//! `state.sqlite`, is created at store open and is purged with the companion.

const std = @import("std");
const zqlite = @import("zqlite");

pub const METHOD_GET = "companion.change.get";
pub const METHOD_FOR_TOOL = "companion.change.for_tool";

/// Both methods only read (paired `chat:read`).
pub const READ_METHODS = [_][]const u8{ METHOD_GET, METHOD_FOR_TOOL };

/// Rows per companion that keep their detail; older ones become `expired`.
pub const MAX_DETAILED_ROWS: usize = 500;
/// Rows per companion kept at all (tombstones included); older ones go.
pub const MAX_ROWS: usize = 2000;
/// Diff output bounds (hunks and hunk text bytes).
pub const MAX_HUNK_LINES: usize = 200;
pub const MAX_HUNK_BYTES: usize = 16 * 1024;
/// Above this many LCS cells the diff falls back to remove-all + add-all.
const MAX_LCS_CELLS: usize = 1 << 20;
const CONTEXT_LINES: usize = 1;

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists companion_changes (
    \\ id text primary key,
    \\ companion_id text not null,
    \\ workspace_id text not null,
    \\ thread_id text not null,
    \\ tool_call_id text,
    \\ turn_id text,
    \\ tool text not null,
    \\ target text not null,
    \\ op text not null,
    \\ summary text not null default '',
    \\ detail_json text not null,
    \\ created_at_ms integer not null,
    \\ redacted_at_ms integer,
    \\ redaction text
    \\);
    \\create index if not exists companion_changes_companion_idx on companion_changes(companion_id, created_at_ms);
    \\create index if not exists companion_changes_tool_call_idx on companion_changes(companion_id, tool_call_id);
;

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
}

/// Removes every change row of a companion. Caller owns the transaction.
pub fn purgeCompanion(conn: zqlite.Conn, companion_id: []const u8) !void {
    try conn.exec("delete from companion_changes where companion_id=?", .{companion_id});
}

// ---- model ----------------------------------------------------------------------

pub const Hunk = struct {
    /// "add" | "remove" | "context".
    kind: []const u8,
    text: []const u8,
    /// A `context` marker for skipped unchanged lines (text "…").
    gap: bool = false,

    pub fn jsonStringify(self: Hunk, s: anytype) !void {
        try s.beginObject();
        try s.objectField("kind");
        try s.write(self.kind);
        try s.objectField("text");
        try s.write(self.text);
        if (self.gap) {
            try s.objectField("gap");
            try s.write(true);
        }
        try s.endObject();
    }
};

pub const FileDetail = struct {
    /// Path relative to the companion folder, e.g. "SOUL.md".
    file: []const u8,
    hunks: []const Hunk,
    before_bytes: usize,
    after_bytes: usize,
    truncated: bool,

    pub fn added(self: FileDetail) usize {
        return countKind(self.hunks, "add");
    }

    pub fn removed(self: FileDetail) usize {
        return countKind(self.hunks, "remove");
    }
};

pub const Field = struct {
    name: []const u8,
    before: ?[]const u8 = null,
    after: ?[]const u8 = null,
};

pub const FieldsDetail = struct {
    fields: []const Field,
    /// "applied" | "pending" (the user still has to approve).
    state: []const u8 = "applied",
};

/// Where a change happened: the companion's thread and, when the live turn
/// shows it, the provider tool call and turn.
pub const Origin = struct {
    workspace_id: []const u8,
    thread_id: []const u8,
    tool_call_id: ?[]const u8 = null,
    turn_id: ?[]const u8 = null,
};

/// `companion.change.get` / `for_tool` result (`change`).
pub const Change = struct {
    id: []const u8,
    companion_id: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
    tool_call_id: ?[]const u8 = null,
    turn_id: ?[]const u8 = null,
    tool: []const u8,
    target: []const u8,
    op: []const u8,
    created_at_ms: i64,
    summary: []const u8,
    detail: ?std.json.Value = null,
    /// "redacted" | "expired".
    unavailable: ?[]const u8 = null,
    redacted_at_ms: ?i64 = null,
};

// ---- line diff ------------------------------------------------------------------

const Op = struct { kind: enum { equal, remove, add }, text: []const u8 };

fn splitLines(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (text.len == 0) return out.items;
    const body = if (text[text.len - 1] == '\n') text[0 .. text.len - 1] else text;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| try out.append(arena, std.mem.trimEnd(u8, line, "\r"));
    return out.items;
}

fn lineOps(arena: std.mem.Allocator, a: []const []const u8, b: []const []const u8) ![]const Op {
    var prefix: usize = 0;
    while (prefix < a.len and prefix < b.len and std.mem.eql(u8, a[prefix], b[prefix])) prefix += 1;
    var suffix: usize = 0;
    while (suffix < a.len - prefix and suffix < b.len - prefix and std.mem.eql(u8, a[a.len - 1 - suffix], b[b.len - 1 - suffix])) suffix += 1;
    const mid_a = a[prefix .. a.len - suffix];
    const mid_b = b[prefix .. b.len - suffix];

    var ops: std.ArrayList(Op) = .empty;
    for (a[0..prefix]) |line| try ops.append(arena, .{ .kind = .equal, .text = line });
    const n = mid_a.len;
    const m = mid_b.len;
    if (n > 0 and m > 0 and (n + 1) * (m + 1) <= MAX_LCS_CELLS) {
        // dp[i][j] = LCS length of mid_a[i..] and mid_b[j..].
        const width = m + 1;
        const dp = try arena.alloc(u32, (n + 1) * width);
        @memset(dp, 0);
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            var j: usize = m;
            while (j > 0) {
                j -= 1;
                dp[i * width + j] = if (std.mem.eql(u8, mid_a[i], mid_b[j]))
                    dp[(i + 1) * width + j + 1] + 1
                else
                    @max(dp[(i + 1) * width + j], dp[i * width + j + 1]);
            }
        }
        // Walk forward preferring removals, so a replace reads remove → add.
        i = 0;
        var j: usize = 0;
        while (i < n or j < m) {
            if (i < n and j < m and std.mem.eql(u8, mid_a[i], mid_b[j])) {
                try ops.append(arena, .{ .kind = .equal, .text = mid_a[i] });
                i += 1;
                j += 1;
            } else if (i < n and (j >= m or dp[(i + 1) * width + j] >= dp[i * width + j + 1])) {
                try ops.append(arena, .{ .kind = .remove, .text = mid_a[i] });
                i += 1;
            } else {
                try ops.append(arena, .{ .kind = .add, .text = mid_b[j] });
                j += 1;
            }
        }
    } else {
        for (mid_a) |line| try ops.append(arena, .{ .kind = .remove, .text = line });
        for (mid_b) |line| try ops.append(arena, .{ .kind = .add, .text = line });
    }
    for (a[a.len - suffix ..]) |line| try ops.append(arena, .{ .kind = .equal, .text = line });
    return ops.items;
}

/// The bounded line diff of `before` → `after` (at most `MAX_HUNK_LINES`
/// hunks and `MAX_HUNK_BYTES` of text; `truncated` when clipped). Only up to
/// one unchanged line on each side of a change is kept; skipped unchanged
/// lines between kept ones become one `gap` context marker.
pub fn diffAlloc(arena: std.mem.Allocator, file: []const u8, before: []const u8, after: []const u8) !FileDetail {
    const ops = try lineOps(arena, try splitLines(arena, before), try splitLines(arena, after));
    const keep = try arena.alloc(bool, ops.len);
    @memset(keep, false);
    for (ops, 0..) |op, index| {
        if (op.kind == .equal) continue;
        keep[index] = true;
        const lo = index -| CONTEXT_LINES;
        const hi = @min(ops.len, index + CONTEXT_LINES + 1);
        for (lo..hi) |near| keep[near] = true;
    }
    var hunks: std.ArrayList(Hunk) = .empty;
    var bytes: usize = 0;
    var truncated = false;
    var skipped = false;
    for (ops, keep) |op, kept| {
        if (!kept) {
            skipped = true;
            continue;
        }
        if (skipped and hunks.items.len > 0) {
            if (hunks.items.len >= MAX_HUNK_LINES) {
                truncated = true;
                break;
            }
            try hunks.append(arena, .{ .kind = "context", .text = "…", .gap = true });
        }
        skipped = false;
        if (hunks.items.len >= MAX_HUNK_LINES or bytes >= MAX_HUNK_BYTES) {
            truncated = true;
            break;
        }
        var text = op.text;
        if (bytes + text.len > MAX_HUNK_BYTES) {
            text = clipUtf8(text, MAX_HUNK_BYTES - bytes);
            truncated = true;
        }
        bytes += text.len;
        try hunks.append(arena, .{
            .kind = switch (op.kind) {
                .equal => "context",
                .remove => "remove",
                .add => "add",
            },
            .text = text,
        });
        if (truncated) break;
    }
    return .{ .file = file, .hunks = hunks.items, .before_bytes = before.len, .after_bytes = after.len, .truncated = truncated };
}

fn clipUtf8(text: []const u8, cap: usize) []const u8 {
    if (text.len <= cap) return text;
    var end = cap;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

fn countKind(hunks: []const Hunk, kind: []const u8) usize {
    var count: usize = 0;
    for (hunks) |hunk| {
        if (!hunk.gap and std.mem.eql(u8, hunk.kind, kind)) count += 1;
    }
    return count;
}

/// "Added 3 lines to SOUL.md", "Removed 1 line from MEMORY.md", "Changed
/// USER.md (+2 −1)", "No change to SOUL.md".
pub fn fileSummaryAlloc(arena: std.mem.Allocator, detail: FileDetail) ![]const u8 {
    const plus = detail.added();
    const minus = detail.removed();
    const more: []const u8 = if (detail.truncated) "+" else "";
    if (plus == 0 and minus == 0) return std.fmt.allocPrint(arena, "No change to {s}", .{detail.file});
    if (minus == 0) return std.fmt.allocPrint(arena, "Added {d}{s} line{s} to {s}", .{ plus, more, plural(plus), detail.file });
    if (plus == 0) return std.fmt.allocPrint(arena, "Removed {d}{s} line{s} from {s}", .{ minus, more, plural(minus), detail.file });
    return std.fmt.allocPrint(arena, "Changed {s} (+{d} −{d}{s})", .{ detail.file, plus, minus, more });
}

fn plural(count: usize) []const u8 {
    return if (count == 1) "" else "s";
}

/// "Changed autonomy: steady → careful; routines_freely: off → on".
pub fn fieldsSummaryAlloc(arena: std.mem.Allocator, detail: FieldsDetail) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll(if (std.mem.eql(u8, detail.state, "pending")) "Asked to change " else "Changed ");
    for (detail.fields, 0..) |field, index| {
        if (index > 0) try out.writer.writeAll("; ");
        try out.writer.print("{s}: {s} → {s}", .{ field.name, clipUtf8(field.before orelse "—", 80), clipUtf8(field.after orelse "—", 80) });
    }
    return clipUtf8(out.written(), 280);
}

// ---- writes ---------------------------------------------------------------------

pub const Entry = struct {
    companion_id: []const u8,
    origin: Origin,
    tool: []const u8,
    target: []const u8,
    op: []const u8,
    summary: []const u8,
    detail_json: []const u8,
    /// Recorded already redacted (a `forget` row would show the text).
    redacted: bool = false,
};

/// Inserts one row and applies retention. Returns its `chg_<16 hex>` id. A
/// tool call id another row already claimed is dropped, so `for_tool` stays
/// unambiguous. Caller holds the store mutex.
pub fn record(conn: zqlite.Conn, arena: std.mem.Allocator, entry: Entry, now_ms: i64) ![]const u8 {
    var bytes: [8]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&bytes);
    const id = try std.fmt.allocPrint(arena, "chg_{s}", .{std.fmt.bytesToHex(bytes, .lower)});
    var tool_call_id = entry.origin.tool_call_id;
    if (tool_call_id) |call| if (try claimed(conn, entry.companion_id, call)) {
        tool_call_id = null;
    };
    const redacted_at: ?i64 = if (entry.redacted) now_ms else null;
    const redaction: ?[]const u8 = if (entry.redacted) "forgotten" else null;
    try conn.exec(
        "insert into companion_changes(id,companion_id,workspace_id,thread_id,tool_call_id,turn_id,tool,target,op,summary,detail_json,created_at_ms,redacted_at_ms,redaction) values(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        .{ id, entry.companion_id, entry.origin.workspace_id, entry.origin.thread_id, tool_call_id, entry.origin.turn_id, entry.tool, entry.target, entry.op, entry.summary, if (entry.redacted) "{}" else entry.detail_json, now_ms, redacted_at, redaction },
    );
    try applyRetention(conn, entry.companion_id, now_ms);
    return id;
}

/// Records a file change (`before` → `after`).
pub fn recordFile(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, origin: Origin, tool: []const u8, target: []const u8, op: []const u8, file: []const u8, before: []const u8, after: []const u8, now_ms: i64) ![]const u8 {
    const detail = try diffAlloc(arena, file, before, after);
    return record(conn, arena, .{
        .companion_id = companion_id,
        .origin = origin,
        .tool = tool,
        .target = target,
        .op = op,
        .summary = try fileSummaryAlloc(arena, detail),
        .detail_json = try std.json.Stringify.valueAlloc(arena, detail, .{}),
    }, now_ms);
}

/// Records a skill change. Creating and removing say so in the summary: a
/// bare line count would read like an edit of a skill that is still there.
pub fn recordSkill(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, origin: Origin, tool: []const u8, op: SkillOp, name: []const u8, file: []const u8, before: []const u8, after: []const u8, now_ms: i64) ![]const u8 {
    const detail = try diffAlloc(arena, file, before, after);
    return record(conn, arena, .{
        .companion_id = companion_id,
        .origin = origin,
        .tool = tool,
        .target = "skill",
        .op = @tagName(op),
        .summary = switch (op) {
            .add => try std.fmt.allocPrint(arena, "Created the skill {s}", .{name}),
            .replace => try fileSummaryAlloc(arena, detail),
            .remove => try std.fmt.allocPrint(arena, "Removed the skill {s}", .{name}),
        },
        .detail_json = try std.json.Stringify.valueAlloc(arena, detail, .{}),
    }, now_ms);
}

pub const SkillOp = enum { add, replace, remove };

/// Records a field change. Null (no row) when no field changed.
pub fn recordFields(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, origin: Origin, tool: []const u8, target: []const u8, op: []const u8, detail: FieldsDetail, now_ms: i64) !?[]const u8 {
    var changed: std.ArrayList(Field) = .empty;
    for (detail.fields) |field| {
        const same = if (field.before != null and field.after != null) std.mem.eql(u8, field.before.?, field.after.?) else field.before == null and field.after == null;
        if (!same or std.mem.eql(u8, detail.state, "pending")) try changed.append(arena, field);
    }
    if (changed.items.len == 0) return null;
    const kept: FieldsDetail = .{ .fields = changed.items, .state = detail.state };
    return try record(conn, arena, .{
        .companion_id = companion_id,
        .origin = origin,
        .tool = tool,
        .target = target,
        .op = op,
        .summary = try fieldsSummaryAlloc(arena, kept),
        .detail_json = try std.json.Stringify.valueAlloc(arena, kept, .{ .emit_null_optional_fields = false }),
    }, now_ms);
}

fn claimed(conn: zqlite.Conn, companion_id: []const u8, tool_call_id: []const u8) !bool {
    var row = (try conn.row("select 1 from companion_changes where companion_id=? and tool_call_id=?", .{ companion_id, tool_call_id })) orelse return false;
    row.deinit();
    return true;
}

fn applyRetention(conn: zqlite.Conn, companion_id: []const u8, now_ms: i64) !void {
    try conn.exec(
        "delete from companion_changes where companion_id=?1 and id not in (select id from companion_changes where companion_id=?1 order by created_at_ms desc, rowid desc limit ?2)",
        .{ companion_id, @as(i64, @intCast(MAX_ROWS)) },
    );
    try conn.exec(
        "update companion_changes set detail_json='{}', redaction='expired', redacted_at_ms=?3 where companion_id=?1 and redaction is null and id not in (select id from companion_changes where companion_id=?1 order by created_at_ms desc, rowid desc limit ?2)",
        .{ companion_id, @as(i64, @intCast(MAX_DETAILED_ROWS)), now_ms },
    );
}

/// Redacts every unredacted row of the companion whose detail contains any
/// of `needles` (memory text or its `mem:<id>` marker). Returns the count.
pub fn redactMatching(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, needles: []const []const u8, now_ms: i64) !usize {
    var total: usize = 0;
    for (needles) |needle| {
        const trimmed = std.mem.trim(u8, needle, " \t\r\n");
        if (trimmed.len == 0) continue;
        // Match against the JSON-escaped form the detail stores.
        const quoted = try std.json.Stringify.valueAlloc(arena, trimmed, .{});
        const escaped = quoted[1 .. quoted.len - 1];
        try conn.exec(
            "update companion_changes set detail_json='{}', redaction='forgotten', redacted_at_ms=? where companion_id=? and (redaction is null or redaction='expired') and instr(detail_json, ?) > 0",
            .{ now_ms, companion_id, escaped },
        );
        total += conn.changes();
    }
    return total;
}

/// The remembered entry `<!-- mem:<id> -->` in `body`: its text and marker,
/// both redaction needles. Null when the id is not there.
pub fn memoryNeedles(arena: std.mem.Allocator, body: []const u8, memory_id: []const u8) !?[2][]const u8 {
    const marker = try std.fmt.allocPrint(arena, "mem:{s}", .{memory_id});
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, marker) orelse continue;
        const open = std.mem.lastIndexOf(u8, line[0..at], "<!--") orelse at;
        const text = std.mem.trim(u8, std.mem.trimStart(u8, std.mem.trim(u8, line[0..open], " \t"), "- "), " \t");
        return .{ text, marker };
    }
    return null;
}

/// Redaction needles for every remembered entry `before` has and `after`
/// lost (the user deleted or edited it from the Memory tab).
pub fn removedMemoryNeedles(arena: std.mem.Allocator, before: []const u8, after: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, before, '\n');
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, "<!-- mem:") orelse continue;
        const start = at + "<!-- ".len;
        if (line.len < start + "mem:".len + 16) continue;
        const marker = line[start .. start + "mem:".len + 16];
        if (std.mem.indexOf(u8, after, line) != null) continue;
        if (try memoryNeedles(arena, line, marker["mem:".len..])) |pair| {
            try out.append(arena, pair[0]);
            try out.append(arena, pair[1]);
        }
    }
    return out.items;
}

// ---- reads ----------------------------------------------------------------------

const COLUMNS = "id,companion_id,workspace_id,thread_id,tool_call_id,turn_id,tool,target,op,summary,detail_json,created_at_ms,redacted_at_ms,redaction";

fn decode(arena: std.mem.Allocator, row: zqlite.Row) !Change {
    const redaction = row.nullableText(13);
    const unavailable: ?[]const u8 = if (redaction) |value| (if (std.mem.eql(u8, value, "expired")) "expired" else "redacted") else null;
    var detail: ?std.json.Value = null;
    if (unavailable == null) {
        detail = std.json.parseFromSliceLeaky(std.json.Value, arena, row.text(10), .{ .allocate = .alloc_always }) catch null;
    }
    return .{
        .id = try arena.dupe(u8, row.text(0)),
        .companion_id = try arena.dupe(u8, row.text(1)),
        .workspace_id = try arena.dupe(u8, row.text(2)),
        .thread_id = try arena.dupe(u8, row.text(3)),
        .tool_call_id = if (row.nullableText(4)) |value| try arena.dupe(u8, value) else null,
        .turn_id = if (row.nullableText(5)) |value| try arena.dupe(u8, value) else null,
        .tool = try arena.dupe(u8, row.text(6)),
        .target = try arena.dupe(u8, row.text(7)),
        .op = try arena.dupe(u8, row.text(8)),
        .summary = try arena.dupe(u8, row.text(9)),
        .created_at_ms = row.int(11),
        .redacted_at_ms = row.nullableInt(12),
        .detail = detail,
        .unavailable = unavailable,
    };
}

/// One change of this companion by id; null when unknown (or another
/// companion's).
pub fn get(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, change_id: []const u8) !?Change {
    var row = (try conn.row("select " ++ COLUMNS ++ " from companion_changes where id=? and companion_id=?", .{ change_id, companion_id })) orelse return null;
    defer row.deinit();
    return try decode(arena, row);
}

/// The change a tool call made; null for calls without one (legacy).
pub fn forTool(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, workspace_id: []const u8, thread_id: []const u8, tool_call_id: []const u8) !?Change {
    var row = (try conn.row(
        "select " ++ COLUMNS ++ " from companion_changes where companion_id=? and workspace_id=? and thread_id=? and tool_call_id=? order by created_at_ms desc limit 1",
        .{ companion_id, workspace_id, thread_id, tool_call_id },
    )) orelse return null;
    defer row.deinit();
    return try decode(arena, row);
}

// ---- tests ----------------------------------------------------------------------

fn testKinds(arena: std.mem.Allocator, detail: FileDetail) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (detail.hunks) |hunk| {
        const tag: u8 = if (hunk.gap) '~' else switch (hunk.kind[0]) {
            'a' => '+',
            'r' => '-',
            else => ' ',
        };
        try out.append(arena, tag);
    }
    return out.items;
}

test "companion changes: append diff holds only the added lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const detail = try diffAlloc(arena, "SOUL.md", "# Juniper\nCalm.\nCurious.\n", "# Juniper\nCalm.\nCurious.\n\nLikes tidy diffs.\n");
    try std.testing.expectEqualStrings(" ++", try testKinds(arena, detail));
    try std.testing.expectEqualStrings("Curious.", detail.hunks[0].text);
    try std.testing.expectEqualStrings("", detail.hunks[1].text);
    try std.testing.expectEqualStrings("Likes tidy diffs.", detail.hunks[2].text);
    try std.testing.expectEqual(@as(usize, 0), detail.removed());
    try std.testing.expectEqualStrings("Added 2 lines to SOUL.md", try fileSummaryAlloc(arena, detail));
    try std.testing.expect(!detail.truncated);
}

test "companion changes: replace pairs removals with additions and marks gaps" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const detail = try diffAlloc(arena, "USER.md", "a\nb\nc\nd\ne\nf\ng\n", "a\nB\nc\nd\ne\nf\nG\n");
    try std.testing.expectEqualStrings(" -+ ~ -+", try testKinds(arena, detail));
    try std.testing.expectEqualStrings("b", detail.hunks[1].text);
    try std.testing.expectEqualStrings("B", detail.hunks[2].text);
    try std.testing.expectEqualStrings("Changed USER.md (+2 −2)", try fileSummaryAlloc(arena, detail));
    const whole = try diffAlloc(arena, "SOUL.md", "old one\nold two", "new");
    try std.testing.expectEqualStrings("--+", try testKinds(arena, whole));
}

test "companion changes: diff output is bounded and flagged truncated" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var body: std.Io.Writer.Allocating = .init(arena);
    for (0..500) |index| try body.writer.print("line {d}\n", .{index});
    const many = try diffAlloc(arena, "MEMORY.md", "", body.written());
    try std.testing.expect(many.truncated);
    try std.testing.expectEqual(MAX_HUNK_LINES, many.hunks.len);
    const long = try arena.alloc(u8, 40 * 1024);
    @memset(long, 'x');
    const wide = try diffAlloc(arena, "MEMORY.md", "", long);
    try std.testing.expect(wide.truncated);
    try std.testing.expectEqual(MAX_HUNK_BYTES, wide.hunks[0].text.len);
}

test "companion changes: record, get, redact, retention and purge" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const db_path = try std.fs.path.joinZ(std.testing.allocator, &.{ path_buf[0..len], "changes.sqlite" });
    defer std.testing.allocator.free(db_path);
    const conn = try zqlite.open(db_path, zqlite.OpenFlags.Create | zqlite.OpenFlags.ReadWrite);
    defer conn.close();
    try initialize(conn);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const origin: Origin = .{ .workspace_id = "verde-companions", .thread_id = "t1", .tool_call_id = "call-1", .turn_id = "turn-1" };

    const first = try recordFile(conn, arena, "cmp_a", origin, "remember", "memory", "add", "MEMORY.md", "# Memory\n\n", "# Memory\n\n- Likes tea <!-- mem:0123456789abcdef -->\n", 10);
    try std.testing.expect(std.mem.startsWith(u8, first, "chg_") and first.len == 4 + 16);
    // A second row for the same tool call does not claim it again.
    const second = try recordFile(conn, arena, "cmp_a", origin, "update_user", "user", "append", "USER.md", "", "Drinks tea daily.\n", 11);
    const by_tool = (try forTool(conn, arena, "cmp_a", "verde-companions", "t1", "call-1")).?;
    try std.testing.expectEqualStrings(first, by_tool.id);
    try std.testing.expect((try get(conn, arena, "cmp_a", second)).?.tool_call_id == null);
    try std.testing.expect((try get(conn, arena, "cmp_b", first)) == null);
    try std.testing.expect((try forTool(conn, arena, "cmp_a", "verde-companions", "t1", "legacy-call")) == null);

    const loaded = (try get(conn, arena, "cmp_a", first)).?;
    try std.testing.expect(loaded.unavailable == null);
    try std.testing.expectEqual(@as(usize, 2), loaded.detail.?.object.get("hunks").?.array.items.len);

    const fields = (try recordFields(conn, arena, "cmp_a", origin, "set_autonomy", "autonomy", "update", .{ .fields = &.{.{ .name = "autonomy", .before = "steady", .after = "careful" }} }, 12)).?;
    try std.testing.expectEqualStrings("Changed autonomy: steady → careful", (try get(conn, arena, "cmp_a", fields)).?.summary);
    try std.testing.expect((try recordFields(conn, arena, "cmp_a", origin, "set_autonomy", "autonomy", "update", .{ .fields = &.{.{ .name = "autonomy", .before = "steady", .after = "steady" }} }, 13)) == null);

    // Forgetting "Likes tea" redacts the remember row (by marker) only.
    const needles = (try memoryNeedles(arena, "- Likes tea <!-- mem:0123456789abcdef -->", "0123456789abcdef")).?;
    try std.testing.expectEqualStrings("Likes tea", needles[0]);
    try std.testing.expectEqual(@as(usize, 1), try redactMatching(conn, arena, "cmp_a", &.{needles[1]}, 20));
    const redacted = (try get(conn, arena, "cmp_a", first)).?;
    try std.testing.expectEqualStrings("redacted", redacted.unavailable.?);
    try std.testing.expect(redacted.detail == null);
    try std.testing.expect((try get(conn, arena, "cmp_a", second)).?.unavailable == null);
    const lost = try removedMemoryNeedles(arena, "x\n- Gone <!-- mem:fedcba9876543210 -->\n- Kept <!-- mem:0000000000000001 -->\n", "x\n- Kept <!-- mem:0000000000000001 -->\n");
    try std.testing.expectEqual(@as(usize, 2), lost.len);
    try std.testing.expectEqualStrings("Gone", lost[0]);

    // Retention: the oldest rows past MAX_DETAILED_ROWS become expired.
    for (0..MAX_DETAILED_ROWS) |index| {
        _ = try recordFile(conn, arena, "cmp_a", .{ .workspace_id = "verde-companions", .thread_id = "t1" }, "journal", "journal", "append", "journal/2026-12-07.md", "", "- note\n", 100 + @as(i64, @intCast(index)));
    }
    try std.testing.expectEqualStrings("expired", (try get(conn, arena, "cmp_a", second)).?.unavailable.?);

    try purgeCompanion(conn, "cmp_a");
    try std.testing.expect((try get(conn, arena, "cmp_a", fields)) == null);
}

test "companion changes: both RPCs are paired chat:read and never mutating" {
    const headless = @import("headless");
    const access = headless.access_protocol;
    for (READ_METHODS) |method| {
        try std.testing.expectEqual(access.scopeBit(.chat_read), access.requiredScopeMaskForRpc(method) orelse return error.PairedMethodUnreachable);
        try std.testing.expect(!headless.isMutatingMethod(method));
    }
}
