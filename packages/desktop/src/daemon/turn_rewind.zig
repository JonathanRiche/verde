//! Turn rewind: checkpoint persistence and retention, and the preview /
//! apply / undo / crash-recovery flow behind `chat.rewind.*`
//! (headless/src/rewind_protocol.zig).
//!
//! File safety rules (see turn_checkpoints.zig): a file is written only when
//! its current content is exactly what this chat left; every write is atomic
//! and never through a link; the undo copy of every file is in the object
//! store and listed in a committed `chat_rewinds` row (`applying`) before the
//! first file is touched. On daemon start an `applying` row is rolled back
//! file by file (only files still holding what the rewind wrote), so an
//! interrupted rewind always ends in the pre-rewind state.
//! Every deletion, also in undo and recovery, checks right before it that the
//! path is not another spelling of a file that must stay.
//!
//! The SQLite store is reached through `Env.lock` / `Env.unlock` (the
//! daemon's store-service mutex); file IO and provider calls run with no
//! lock held. This module owns no locks.

const std = @import("std");
const zqlite = @import("zqlite");
const headless = @import("headless");

const checkpoint_store = @import("checkpoint_store.zig");
const turn_checkpoints = @import("turn_checkpoints.zig");
const git_changes = @import("git_changes.zig");

const protocol = headless.rewind_protocol;
const store_protocol = headless.store_protocol;
const Image = checkpoint_store.Image;
const log = std.log.scoped(.turn_rewind);

/// Retention: per chat the last `KEEP_TURNS` turns with checkpoints that are
/// younger than `KEEP_MS`; archived chats' after `ARCHIVED_KEEP_MS`; and a
/// global cap on object bytes, evicting the oldest turns first.
pub const KEEP_TURNS: usize = 50;
pub const KEEP_MS: i64 = 30 * std.time.ms_per_day;
pub const ARCHIVED_KEEP_MS: i64 = 7 * std.time.ms_per_day;
pub const MAX_STORE_BYTES: u64 = 2 * 1024 * 1024 * 1024;
/// Objects younger than this are never swept (in-flight captures).
pub const SWEEP_MIN_AGE_NS: i128 = std.time.ns_per_hour;
pub const RETENTION_INTERVAL_MS: i64 = std.time.ms_per_day;

pub const NOTE_AUTHOR = "Rewind";
pub const SYSTEM_ROLE_CODE: i64 = 2;
pub const USER_ROLE_CODE: i64 = 0;

pub const Error = error{
    OutOfMemory,
    StoreUnavailable,
    NotFound,
    /// Thread running, rewind in progress, or the chat changed since preview.
    Conflict,
    PlanExpired,
    ConversationUnsupported,
    ConversationForkFailed,
    UndoUnavailable,
    /// `chat.rewind.undo` named a rewind this chat never had.
    UnknownRewind,
    InvalidParams,
    /// Tests: the simulated daemon death in the middle of an apply.
    SimulatedCrash,
};

pub const ForkRequest = struct {
    provider: []const u8,
    cwd: []const u8,
    /// Provider session to fork.
    thread_id: []const u8,
    /// Provider id of the first removed user message (Claude: its uuid).
    target_ref: []const u8,
};

pub const ForkResult = union(enum) {
    /// New session that ends just before the target message.
    forked: []const u8,
    /// The target is the session's first message: start fresh.
    fresh,
    /// Nothing was changed; the reason is for logs.
    failed: []const u8,
};

pub const Env = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    store: checkpoint_store.Store,
    ctx: *anyopaque,
    lock: *const fn (*anyopaque) zqlite.Conn,
    unlock: *const fn (*anyopaque) void,
    /// Thread id of another chat whose running turn is editing the file.
    busy: ?*const fn (*anyopaque, std.mem.Allocator, []const u8, []const u8, []const u8, []const u8) ?[]const u8 = null,
    fork: ?*const fn (*anyopaque, std.mem.Allocator, ForkRequest) ForkResult = null,
    now_ms: i64,
    /// Tests: behave as if the daemon died after writing this many files.
    crash_after_files: ?usize = null,
    /// Tests: runs after the file phase, just before the transcript commit
    /// (a client state save racing the apply).
    before_transcript_commit: ?*const fn (*anyopaque) void = null,
};

// ---------------------------------------------------------------------------
// Capture persistence

/// `before_mode` of a file that certainly did not exist before
/// (`FileRecord.new_file`). Rows saved before that was known have 0.
const NEW_FILE_MODE: i64 = 1;

/// Insert one turn's checkpoint rows and mark the turn `captured`. Caller
/// holds the store lock.
pub fn saveCheckpoint(
    conn: zqlite.Conn,
    turn_id: []const u8,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    records: []const turn_checkpoints.FileRecord,
    now_ms: i64,
) !void {
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    for (records) |record| {
        const before_hex = checkpoint_store.hex(record.before.oid);
        const after_hex = checkpoint_store.hex(record.after.oid);
        const reason: ?[]const u8 = if (record.before.kind == .unrestorable)
            record.before.reason
        else if (record.after.kind == .unrestorable)
            record.after.reason
        else
            null;
        try conn.exec(
            \\insert or replace into chat_turn_checkpoints
            \\  (turn_id, workspace_id, local_thread_id, repo_root, path, base_head,
            \\   before_kind, before_oid, before_mode, after_kind, after_oid, after_mode,
            \\   attribution, unrestorable_reason, captured_at_ms)
            \\values (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)
        , .{
            turn_id,
            workspace_id,
            local_thread_id,
            record.root,
            record.path,
            record.base_head,
            @as(i64, @backingInt(record.before.kind)),
            if (record.before.kind == .blob) @as(?[]const u8, &before_hex) else null,
            if (record.new_file) NEW_FILE_MODE else @as(i64, record.before.mode),
            @as(i64, @backingInt(record.after.kind)),
            if (record.after.kind == .blob) @as(?[]const u8, &after_hex) else null,
            @as(i64, record.after.mode),
            @as(i64, @backingInt(record.attribution)),
            reason,
            now_ms,
        });
    }
    try conn.exec("update chat_turns set checkpoint_state = 'captured' where turn_id = ?1", .{turn_id});
    try conn.commit();
}

pub fn markNoCheckpoint(conn: zqlite.Conn, turn_id: []const u8) void {
    conn.exec("update chat_turns set checkpoint_state = 'none' where turn_id = ?1 and checkpoint_state is null", .{turn_id}) catch {};
}

pub fn setProviderTurnRef(conn: zqlite.Conn, turn_id: []const u8, ref: []const u8) !void {
    try conn.exec("update chat_turns set provider_turn_ref = ?2 where turn_id = ?1", .{ turn_id, ref });
}

/// A random RFC 4122 v4 uuid (Claude accepts it as a prompt's message uuid).
pub fn newUuid(io: std.Io) [36]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    var out: [36]u8 = undefined;
    const text = std.fmt.bytesToHex(bytes, .lower);
    @memcpy(out[0..8], text[0..8]);
    out[8] = '-';
    @memcpy(out[9..13], text[8..12]);
    out[13] = '-';
    @memcpy(out[14..18], text[12..16]);
    out[18] = '-';
    @memcpy(out[19..23], text[16..20]);
    out[23] = '-';
    @memcpy(out[24..36], text[20..32]);
    return out;
}

/// After a rewind the daemon, not the client, decides which provider session
/// the next turn resumes: a client that loaded the chat before the rewind
/// still holds the old session id (and may even write it back through a
/// thread upsert). The decision comes from the rewind ledger and the turn
/// ledger, never from `threads.provider_thread_id`. Returns `.keep` when the
/// chat was never rewound or the request is for another provider (a provider
/// switch starts its own session). Caller holds the store lock.
pub const ProviderThreadDecision = union(enum) {
    keep,
    use: ?[]const u8,
};

pub fn authoritativeProviderThread(
    arena: std.mem.Allocator,
    conn: zqlite.Conn,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    provider: []const u8,
) !ProviderThreadDecision {
    var rewind = (try conn.row(
        \\select state, prior_provider_thread_id, new_provider_thread_id, created_at_ms, updated_at_ms
        \\from chat_rewinds where workspace_id = ?1 and local_thread_id = ?2 and conversation = 1
        \\  and state in ('applied', 'undone', 'expired')
        \\order by updated_at_ms desc, created_at_ms desc limit 1
    , .{ workspace_id, local_thread_id })) orelse return .keep;
    defer rewind.deinit();
    var latest = (try conn.row(
        "select provider from chat_turns where workspace_id = ?1 and local_thread_id = ?2 order by started_at_ms desc limit 1",
        .{ workspace_id, local_thread_id },
    )) orelse return .keep;
    const same_provider = std.mem.eql(u8, latest.text(0), provider);
    latest.deinit();
    if (!same_provider) return .keep;

    const state = rewind.text(0);
    const undone = std.mem.eql(u8, state, "undone");
    const base: ?[]const u8 = if (undone) rewind.nullableText(1) else rewind.nullableText(2);
    // Turns that completed after the rewind (or its undo) carry the session
    // they actually ran on.
    const anchor = if (undone) rewind.int(4) else rewind.int(3);
    if (try conn.row(
        \\select provider_thread_id from chat_turns
        \\where workspace_id = ?1 and local_thread_id = ?2 and started_at_ms >= ?3
        \\  and status = 'completed' and provider_thread_id is not null and rewound_by is null
        \\order by started_at_ms desc limit 1
    , .{ workspace_id, local_thread_id, anchor })) |row| {
        defer row.deinit();
        return .{ .use = try arena.dupe(u8, row.text(0)) };
    }
    return .{ .use = if (base) |value| try arena.dupe(u8, value) else null };
}

/// The chat's next turn started: undo is no longer offered, so the moved
/// transcript rows go and the rewinds' undo copies become sweepable.
pub fn closeUndoWindow(conn: zqlite.Conn, workspace_id: []const u8, local_thread_id: []const u8, now_ms: i64) !void {
    try conn.exec(
        "delete from rewound_messages where rewind_id in (select rewind_id from chat_rewinds where workspace_id = ?1 and local_thread_id = ?2 and state = 'applied')",
        .{ workspace_id, local_thread_id },
    );
    try conn.exec(
        "update chat_rewinds set state = 'expired', updated_at_ms = ?3 where workspace_id = ?1 and local_thread_id = ?2 and state = 'applied'",
        .{ workspace_id, local_thread_id, now_ms },
    );
}

fn parseImage(kind_code: i64, oid_text: ?[]const u8, mode: i64, reason: ?[]const u8) Image {
    return switch (kind_code) {
        0 => .absent,
        1 => blk: {
            const oid = checkpoint_store.parseHex(oid_text orelse "") orelse break :blk Image.unrestorable("damaged checkpoint row");
            break :blk .blob(oid, @intCast(@max(mode, 0)));
        },
        else => .unrestorable(reason orelse "not restorable"),
    };
}

// ---------------------------------------------------------------------------
// Plans

pub const PlanFile = struct {
    root: []const u8,
    path: []const u8,
    status: turn_checkpoints.FileStatus,
    expected: Image,
    target: Image,
    /// A kept (earlier) turn of this chat also changed the file, so its claim
    /// stays (at the restored content) instead of being dropped.
    earlier_touch: bool,
    /// For a deletion: paths that must stay and could be the same file.
    others: []const []const u8 = &.{},
};

pub const Plan = struct {
    arena_state: std.heap.ArenaAllocator,
    id: []const u8,
    created_ms: i64,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    thread_row_id: i64,
    target_message_id: []const u8,
    target_sort_index: i64,
    target_turn_id: []const u8,
    target_started_at_ms: i64,
    turn_count: usize,
    removed_messages: usize,
    provider_thread_id: ?[]const u8,
    provider: []const u8,
    provider_turn_ref: ?[]const u8,
    cwd: []const u8,
    conversation_mode: protocol.ConversationMode,
    prompt_text: []const u8,
    files: []PlanFile,
    users: usize = 0,

    pub fn deinit(self: *Plan) void {
        self.arena_state.deinit();
    }

    pub fn findFile(self: *const Plan, root: []const u8, path: []const u8) ?*const PlanFile {
        for (self.files) |*file| {
            if (std.mem.eql(u8, file.root, root) and std.mem.eql(u8, file.path, path)) return file;
        }
        return null;
    }
};

/// Frozen previews, bounded like `git_changes.Reviews`.
pub const Plans = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(*Plan) = .empty,
    next_id: u64 = 1,

    pub fn init(allocator: std.mem.Allocator) Plans {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Plans) void {
        for (self.items.items) |plan| {
            plan.deinit();
            self.allocator.destroy(plan);
        }
        self.items.deinit(self.allocator);
    }

    /// Take ownership of `plan`, evicting expired and oldest unused plans.
    pub fn put(self: *Plans, plan: *Plan, now_ms: i64) !void {
        var i: usize = 0;
        while (i < self.items.items.len) {
            const existing = self.items.items[i];
            if (existing.users == 0 and (now_ms - existing.created_ms > protocol.PLAN_TTL_MS or self.items.items.len >= protocol.MAX_PLANS)) {
                existing.deinit();
                self.allocator.destroy(existing);
                _ = self.items.orderedRemove(i);
                continue;
            }
            i += 1;
        }
        try self.items.append(self.allocator, plan);
    }

    pub fn acquire(self: *Plans, id: []const u8, now_ms: i64) ?*Plan {
        for (self.items.items) |plan| {
            if (!std.mem.eql(u8, plan.id, id)) continue;
            if (now_ms - plan.created_ms > protocol.PLAN_TTL_MS) return null;
            plan.users += 1;
            return plan;
        }
        return null;
    }

    pub fn release(self: *Plans, plan: *Plan) void {
        _ = self;
        std.debug.assert(plan.users > 0);
        plan.users -= 1;
    }

    /// Forget a plan once applied (it describes a tree that no longer exists).
    pub fn remove(self: *Plans, plan: *Plan) void {
        for (self.items.items, 0..) |item, i| {
            if (item != plan) continue;
            if (plan.users != 0) return;
            plan.deinit();
            self.allocator.destroy(plan);
            _ = self.items.orderedRemove(i);
            return;
        }
    }
};

// ---------------------------------------------------------------------------
// Preview

const TurnRow = struct {
    turn_id: []const u8,
    started_at_ms: i64,
    provider: []const u8,
    provider_turn_ref: ?[]const u8,
    checkpoint_state: []const u8,
};

const LoadedRange = struct {
    thread_row_id: i64,
    provider_thread_id: ?[]const u8,
    cwd: []const u8,
    target_sort_index: i64,
    prompt_text: []const u8,
    removed_messages: usize,
    turns: []TurnRow,
    /// Records per turn, same order as `turns`.
    records: []const []const turn_checkpoints.FileRecord,
};

fn loadRange(arena: std.mem.Allocator, conn: zqlite.Conn, request: protocol.PreviewRequest) !LoadedRange {
    var thread = (try conn.row(
        "select t.id, t.provider_thread_id, coalesce(t.cwd, w.path) from threads t join workspaces w on w.id = t.workspace_id where w.workspace_id = ?1 and t.local_thread_id = ?2",
        .{ request.workspace_id, request.local_thread_id },
    )) orelse return error.NotFound;
    defer thread.deinit();
    const thread_row_id = thread.int(0);
    const provider_thread_id: ?[]const u8 = if (thread.nullableText(1)) |value| try arena.dupe(u8, value) else null;
    const cwd = try arena.dupe(u8, thread.text(2));

    // Verde wrote it for the user, so there is no message of theirs to edit.
    if (headless.delegation_event.parse(request.message_id) != null) return error.NotFound;
    var message = (try conn.row(
        "select sort_index, body from messages where thread_id = ?1 and message_id = ?2 and role = 0",
        .{ thread_row_id, request.message_id },
    )) orelse return error.NotFound;
    defer message.deinit();
    const target_sort_index = message.int(0);
    const body = message.text(1);
    const prompt_text = try arena.dupe(u8, body[0..@min(body.len, protocol.MAX_PROMPT_TEXT_BYTES)]);

    var count_row = (try conn.row("select count(*) from messages where thread_id = ?1 and sort_index >= ?2", .{ thread_row_id, target_sort_index })) orelse return error.StoreUnavailable;
    const removed_messages: usize = @intCast(count_row.int(0));
    count_row.deinit();

    var target = (try conn.row(
        "select started_at_ms from chat_turns where workspace_id = ?1 and local_thread_id = ?2 and user_message_id = ?3 and rewound_by is null order by started_at_ms limit 1",
        .{ request.workspace_id, request.local_thread_id, request.message_id },
    )) orelse return error.NotFound;
    const target_started = target.int(0);
    target.deinit();

    var turns: std.ArrayList(TurnRow) = .empty;
    {
        var rows = try conn.rows(
            \\select turn_id, started_at_ms, provider, provider_turn_ref, coalesce(checkpoint_state, '')
            \\from chat_turns where workspace_id = ?1 and local_thread_id = ?2
            \\  and started_at_ms >= ?3 and rewound_by is null
            \\order by started_at_ms, turn_id
        , .{ request.workspace_id, request.local_thread_id, target_started });
        defer rows.deinit();
        while (rows.next()) |row| {
            try turns.append(arena, .{
                .turn_id = try arena.dupe(u8, row.text(0)),
                .started_at_ms = row.int(1),
                .provider = try arena.dupe(u8, row.text(2)),
                .provider_turn_ref = if (row.nullableText(3)) |value| try arena.dupe(u8, value) else null,
                .checkpoint_state = try arena.dupe(u8, row.text(4)),
            });
        }
        if (rows.err) |err| return err;
    }
    if (turns.items.len == 0) return error.NotFound;

    const records = try arena.alloc([]const turn_checkpoints.FileRecord, turns.items.len);
    for (turns.items, records) |turn, *slot| {
        var list: std.ArrayList(turn_checkpoints.FileRecord) = .empty;
        var rows = try conn.rows(
            \\select repo_root, path, base_head, before_kind, before_oid, before_mode,
            \\       after_kind, after_oid, after_mode, attribution, unrestorable_reason
            \\from chat_turn_checkpoints where turn_id = ?1 order by repo_root, path
        , .{turn.turn_id});
        defer rows.deinit();
        while (rows.next()) |row| {
            const reason = row.nullableText(10);
            try list.append(arena, .{
                .root = try arena.dupe(u8, row.text(0)),
                .path = try arena.dupe(u8, row.text(1)),
                .base_head = if (row.nullableText(2)) |value| try arena.dupe(u8, value) else null,
                .before = parseImage(row.int(3), row.nullableText(4), row.int(5), if (reason) |r| try arena.dupe(u8, r) else null),
                .after = parseImage(row.int(6), row.nullableText(7), row.int(8), if (reason) |r| try arena.dupe(u8, r) else null),
                .attribution = std.enums.fromInt(git_changes.Attribution, row.int(9)) orelse git_changes.Attribution.unclear,
                .new_file = row.int(3) == 0 and row.int(5) == NEW_FILE_MODE,
            });
        }
        if (rows.err) |err| return err;
        slot.* = list.items;
    }
    return .{
        .thread_row_id = thread_row_id,
        .provider_thread_id = provider_thread_id,
        .cwd = cwd,
        .target_sort_index = target_sort_index,
        .prompt_text = prompt_text,
        .removed_messages = removed_messages,
        .turns = turns.items,
        .records = records,
    };
}

pub const PreviewOutcome = struct {
    plan: *Plan,
    /// Lives in the plan's arena.
    result: protocol.PreviewResult,
};

/// Freeze a plan for rewinding to `request.message_id`. The caller stores
/// the plan in `Plans`. Reads the store under the lock, then the files with
/// no lock held.
pub fn preview(env: *const Env, request: protocol.PreviewRequest) Error!PreviewOutcome {
    const plan = env.gpa.create(Plan) catch return error.OutOfMemory;
    errdefer env.gpa.destroy(plan);
    plan.* = undefined;
    plan.arena_state = .init(env.gpa);
    errdefer plan.arena_state.deinit();
    const arena = plan.arena_state.allocator();

    const range = blk: {
        const conn = env.lock(env.ctx);
        defer env.unlock(env.ctx);
        break :blk loadRange(arena, conn, request) catch |err| return mapError(err);
    };

    // Group the records by file, oldest turn first.
    var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(turn_checkpoints.FileRecord)) = .empty;
    var turns_without_checkpoint: u32 = 0;
    for (range.turns, range.records) |turn, records| {
        if (!std.mem.eql(u8, turn.checkpoint_state, "captured")) turns_without_checkpoint += 1;
        for (records) |record| {
            const key = std.fmt.allocPrint(arena, "{s}\x00{s}", .{ record.root, record.path }) catch return error.OutOfMemory;
            const entry = groups.getOrPut(arena, key) catch return error.OutOfMemory;
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            entry.value_ptr.append(arena, record) catch return error.OutOfMemory;
        }
    }

    // Which repositories moved HEAD since the first rewound turn.
    var committed: std.StringHashMapUnmanaged(void) = .empty;
    committedSince(arena, range, &committed) catch {};

    const candidates = arena.alloc(Candidate, groups.count()) catch return error.OutOfMemory;
    for (groups.values(), candidates) |history, *candidate| {
        const records = history.items;
        const root = records[0].root;
        const path = records[0].path;
        var current = turn_checkpoints.readCurrent(env.gpa, env.io, root, path);
        defer current.deinit(env.gpa);
        const busy_by: ?[]const u8 = if (env.busy) |busy| busy(env.ctx, arena, request.workspace_id, request.local_thread_id, root, path) else null;
        candidate.* = .{
            .root = root,
            .path = path,
            .base_head = records[0].base_head,
            .new_file = records[0].new_file,
            .busy_by = busy_by,
            .planned = turn_checkpoints.planFile(env.io, env.store, .{ .root = root, .path = path, .records = records }, current.image, busy_by),
        };
    }
    try checkDeletions(arena, candidates);
    try checkSpellings(env.io, arena, candidates);

    var files: std.ArrayList(PlanFile) = .empty;
    var listed: std.ArrayList(protocol.PreviewFile) = .empty;
    var already: u32 = 0;
    var omitted: u32 = 0;
    for (candidates) |candidate| {
        const root = candidate.root;
        const path = candidate.path;
        const busy_by = candidate.busy_by;
        const planned = candidate.planned;
        const earlier_touch = blk: {
            const conn = env.lock(env.ctx);
            defer env.unlock(env.ctx);
            break :blk earlierTouch(conn, request, range.turns[0].started_at_ms, root, path) catch false;
        };
        files.append(arena, .{
            .root = root,
            .path = path,
            .status = planned.status,
            .expected = planned.current,
            .target = planned.target,
            .earlier_touch = earlier_touch,
            .others = candidate.others,
        }) catch return error.OutOfMemory;
        if (planned.status == .already) {
            already += 1;
            continue;
        }
        if (listed.items.len >= protocol.MAX_PREVIEW_FILES) {
            omitted += 1;
            continue;
        }
        const other_chat: ?[]const u8 = if (busy_by) |thread_id| blk: {
            const conn = env.lock(env.ctx);
            defer env.unlock(env.ctx);
            break :blk threadTitle(arena, conn, request.workspace_id, thread_id);
        } else if (planned.status == .changed_since) blk: {
            const conn = env.lock(env.ctx);
            defer env.unlock(env.ctx);
            break :blk laterEditor(arena, conn, request, root, path);
        } else null;
        const key = std.fmt.allocPrint(arena, "{s}\x00{s}", .{ root, path }) catch return error.OutOfMemory;
        listed.append(arena, .{
            .root = root,
            .repo_name = std.fs.path.basename(root),
            .path = path,
            .status = mapStatus(planned.status),
            .action = if (planned.target.kind == .absent) .delete else if (planned.current.kind == .absent) .create else .write,
            .attribution = mapAttribution(planned.attribution),
            .default_selected = planned.default_selected,
            .selectable = planned.status == .restore,
            .reason = planned.reason,
            .other_chat = other_chat,
            .committed_since = committed.contains(key),
        }) catch return error.OutOfMemory;
    }

    const first = range.turns[0];
    var all_claude = true;
    for (range.turns) |turn| {
        if (!std.mem.eql(u8, turn.provider, "claude")) all_claude = false;
    }
    const mode: protocol.ConversationMode = if (all_claude and first.provider_turn_ref != null) .native else .unsupported;
    const conversation_note: []const u8 = if (!all_claude)
        "Rewinding the conversation is available for Claude chats for now."
    else if (first.provider_turn_ref == null)
        "This message was sent before Verde could rewind Claude's history."
    else
        "Claude continues from the earlier point.";

    var notes: std.ArrayList([]const u8) = .empty;
    if (turns_without_checkpoint != 0) notes.append(arena, "Some rewound turns have no saved file copies; their file changes stay as they are.") catch return error.OutOfMemory;
    if (files.items.len != 0) notes.append(arena, "Files ignored by git and folders outside git repositories are not tracked.") catch return error.OutOfMemory;

    const id = std.fmt.allocPrint(arena, "rewind-plan-{d}-{x}", .{ env.now_ms, randomU64(env.io) }) catch return error.OutOfMemory;
    plan.* = .{
        .arena_state = plan.arena_state,
        .id = id,
        .created_ms = env.now_ms,
        .workspace_id = arena.dupe(u8, request.workspace_id) catch return error.OutOfMemory,
        .local_thread_id = arena.dupe(u8, request.local_thread_id) catch return error.OutOfMemory,
        .thread_row_id = range.thread_row_id,
        .target_message_id = arena.dupe(u8, request.message_id) catch return error.OutOfMemory,
        .target_sort_index = range.target_sort_index,
        .target_turn_id = first.turn_id,
        .target_started_at_ms = first.started_at_ms,
        .turn_count = range.turns.len,
        .removed_messages = range.removed_messages,
        .provider_thread_id = range.provider_thread_id,
        .provider = first.provider,
        .provider_turn_ref = first.provider_turn_ref,
        .cwd = range.cwd,
        .conversation_mode = mode,
        .prompt_text = range.prompt_text,
        .files = files.items,
    };
    return .{ .plan = plan, .result = .{
        .plan_id = id,
        .removed_messages = @intCast(range.removed_messages),
        .removed_turns = @intCast(range.turns.len),
        .conversation_mode = mode,
        .conversation_note = conversation_note,
        .prompt_text = range.prompt_text,
        .files = listed.items,
        .already_count = already,
        .files_omitted = omitted,
        .turns_without_checkpoint = turns_without_checkpoint,
        .notes = notes.items,
    } };
}

/// One file of a preview before it is listed.
const Candidate = struct {
    root: []const u8,
    path: []const u8,
    /// HEAD when the oldest rewound turn that touched the file started.
    base_head: ?[]const u8,
    /// See `FileRecord.new_file`.
    new_file: bool,
    busy_by: ?[]const u8,
    planned: turn_checkpoints.Planned,
    /// See `PlanFile.others`.
    others: []const []const u8 = &.{},
};

/// Check every planned deletion against the commit its oldest turn started
/// from: a saved "did not exist" may come from a git lookup that failed. A
/// file that is in that commit is not offered; if git can't tell, the file is
/// offered but not ticked. Runs git; call with no locks held.
fn checkDeletions(arena: std.mem.Allocator, candidates: []Candidate) Error!void {
    var batches: std.StringArrayHashMapUnmanaged(std.ArrayList(*Candidate)) = .empty;
    for (candidates) |*candidate| {
        if (candidate.planned.status != .restore or candidate.planned.target.kind != .absent) continue;
        const base = candidate.base_head orelse {
            turn_checkpoints.doubtDeletion(&candidate.planned);
            continue;
        };
        const key = std.fmt.allocPrint(arena, "{s}\x00{s}", .{ candidate.root, base }) catch return error.OutOfMemory;
        const entry = batches.getOrPut(arena, key) catch return error.OutOfMemory;
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        entry.value_ptr.append(arena, candidate) catch return error.OutOfMemory;
    }
    if (batches.count() == 0) return;

    var git: ?git_changes.Git = git_changes.Git.init(arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    defer if (git) |*value| value.deinit();
    var gave_up = git == null;
    for (batches.values()) |batch| {
        const paths = arena.alloc([]const u8, batch.items.len) catch return error.OutOfMemory;
        for (batch.items, paths) |candidate, *path| path.* = candidate.path;
        var lookup: turn_checkpoints.TreeLookup = .{};
        if (!gave_up) {
            lookup = turn_checkpoints.treeEntries(arena, &git.?, batch.items[0].root, batch.items[0].base_head.?, paths) catch return error.OutOfMemory;
        }
        for (batch.items) |candidate| {
            if (gave_up or lookup.failed.contains(candidate.path)) {
                turn_checkpoints.doubtDeletion(&candidate.planned);
            } else if (lookup.entries.contains(candidate.path)) {
                candidate.planned.status = .unrestorable;
                candidate.planned.default_selected = false;
                candidate.planned.reason = "already in git before this chat's change, so it is kept";
            }
        }
        if (lookup.gave_up) gave_up = true;
    }
}

/// Don't offer a deletion that is, or may be, the same file on disk as another
/// path that must stay: one in the commit the oldest turn started from, one
/// these turns recorded, or one the folder lists. Asks git only where another
/// spelling can be the same file. Runs git; call with no locks held.
fn checkSpellings(io: std.Io, arena: std.mem.Allocator, candidates: []Candidate) Error!void {
    // Every path of a commit by root and commit; null when git didn't say.
    var commits: std.StringHashMapUnmanaged(?[]const []const u8) = .empty;
    // Git timed out or could not run; asking again would wait as long.
    var gave_up = false;
    for (candidates) |*candidate| {
        const planned = &candidate.planned;
        if (planned.status != .restore or planned.target.kind != .absent) continue;
        if (!turn_checkpoints.spellingMatters(io, candidate.root, candidate.path)) continue;

        var others: std.ArrayList([]const u8) = .empty;
        for (candidates) |other| {
            if (std.mem.eql(u8, other.root, candidate.root)) try appendOther(arena, &others, candidate.path, other.path);
        }
        var known = candidate.base_head != null or candidate.new_file;
        if (candidate.base_head) |base| {
            const key = std.fmt.allocPrint(arena, "{s}\x00{s}", .{ candidate.root, base }) catch return error.OutOfMemory;
            const entry = commits.getOrPut(arena, key) catch return error.OutOfMemory;
            if (!entry.found_existing) entry.value_ptr.* = if (gave_up) null else commitPaths(arena, candidate.root, base) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => blk: {
                    gave_up = true;
                    break :blk null;
                },
            };
            if (entry.value_ptr.*) |paths| {
                for (paths) |path| try appendOther(arena, &others, candidate.path, path);
            } else known = false;
        }
        candidate.others = others.items;
        const spelling = if (known) turn_checkpoints.otherSpelling(io, candidate.root, candidate.path, others.items) else .unknown;
        if (spelling == .none) continue;
        planned.status = .unrestorable;
        planned.default_selected = false;
        planned.reason = if (spelling == .same) turn_checkpoints.SAME_FILE_REASON else "could be a file from before under another spelling, so it is kept";
    }
}

fn appendOther(arena: std.mem.Allocator, others: *std.ArrayList([]const u8), path: []const u8, other: []const u8) Error!void {
    if (std.mem.eql(u8, other, path) or !turn_checkpoints.maybeSameName(other, path)) return;
    others.append(arena, other) catch return error.OutOfMemory;
}

/// Every path in `commit`, or null when git can't read it.
fn commitPaths(arena: std.mem.Allocator, root: []const u8, commit: []const u8) git_changes.Error!?[]const []const u8 {
    var git = try git_changes.Git.init(arena);
    defer git.deinit();
    const listed = try git.run(root, &.{ "ls-tree", "-r", "-z", "--name-only", "--full-tree", commit }, .{});
    if (!listed.ok()) return null;
    var paths: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, listed.stdout, 0);
    while (it.next()) |path| paths.append(arena, path) catch return error.OutOfMemory;
    return paths.items;
}

/// For an entry whose undo is a deletion: the rewind's other paths that could
/// be the same file.
fn entryOthers(arena: std.mem.Allocator, entries: []const UndoEntry, entry: UndoEntry) Error![]const []const u8 {
    var others: std.ArrayList([]const u8) = .empty;
    if (entry.undo().kind == .absent) for (entries) |other| {
        if (std.mem.eql(u8, other.root, entry.root)) try appendOther(arena, &others, entry.path, other.path);
    };
    return others.items;
}

fn earlierTouch(conn: zqlite.Conn, request: protocol.PreviewRequest, target_started: i64, root: []const u8, path: []const u8) !bool {
    var row = (try conn.row(
        \\select 1 from chat_turn_checkpoints c join chat_turns t on t.turn_id = c.turn_id
        \\where c.workspace_id = ?1 and c.local_thread_id = ?2 and c.repo_root = ?3 and c.path = ?4
        \\  and t.started_at_ms < ?5 and t.rewound_by is null limit 1
    , .{ request.workspace_id, request.local_thread_id, root, path, target_started })) orelse return false;
    row.deinit();
    return true;
}

fn threadTitle(arena: std.mem.Allocator, conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) ?[]const u8 {
    var row = (conn.row(
        "select t.title from threads t join workspaces w on w.id = t.workspace_id where w.workspace_id = ?1 and t.local_thread_id = ?2",
        .{ workspace_id, thread_id },
    ) catch return null) orelse return null;
    defer row.deinit();
    const title = row.text(0);
    if (title.len == 0) return null;
    return arena.dupe(u8, title) catch null;
}

/// Title of another chat whose later turn changed the file.
fn laterEditor(arena: std.mem.Allocator, conn: zqlite.Conn, request: protocol.PreviewRequest, root: []const u8, path: []const u8) ?[]const u8 {
    var row = (conn.row(
        \\select local_thread_id from chat_turn_checkpoints
        \\where repo_root = ?1 and path = ?2 and not (workspace_id = ?3 and local_thread_id = ?4)
        \\order by captured_at_ms desc limit 1
    , .{ root, path, request.workspace_id, request.local_thread_id }) catch return null) orelse return null;
    defer row.deinit();
    const thread_id = arena.dupe(u8, row.text(0)) catch return null;
    return threadTitle(arena, conn, request.workspace_id, thread_id) orelse "another chat";
}

fn committedSince(arena: std.mem.Allocator, range: LoadedRange, out: *std.StringHashMapUnmanaged(void)) !void {
    var git = try git_changes.Git.init(arena);
    defer git.deinit();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (range.records) |records| for (records) |record| {
        if ((try seen.getOrPut(arena, record.root)).found_existing) continue;
        const base = record.base_head orelse continue;
        const head = (try git_changes.headOid(&git, record.root)) orelse continue;
        if (std.mem.eql(u8, base, head)) continue;
        for (try git_changes.changedBetween(&git, record.root, base, head)) |path| {
            try out.put(arena, try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ record.root, path }), {});
        }
    };
}

fn mapStatus(status: turn_checkpoints.FileStatus) protocol.FileStatus {
    return switch (status) {
        .restore => .restore,
        .already => .already,
        .changed_since => .changed_since,
        .busy => .busy,
        .other_chat => .other_chat,
        .unrestorable => .unrestorable,
    };
}

fn mapAttribution(value: git_changes.Attribution) protocol.Attribution {
    return switch (value) {
        .mine => .mine,
        .shared => .shared,
        .unclear => .unclear,
        .theirs => .theirs,
    };
}

fn randomU64(io: std.Io) u64 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return std.mem.readInt(u64, &bytes, .little);
}

fn mapError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotFound => error.NotFound,
        error.Conflict => error.Conflict,
        else => error.StoreUnavailable,
    };
}

// ---------------------------------------------------------------------------
// Apply

pub const UndoEntry = struct {
    root: []const u8,
    path: []const u8,
    written_kind: u8,
    written_oid: []const u8 = "",
    written_mode: u32 = 0,
    undo_kind: u8,
    undo_oid: []const u8 = "",
    undo_mode: u32 = 0,
    /// Attribution hash of the undo content (re-claimed on undo).
    undo_hash: u64 = 0,

    fn written(self: UndoEntry) Image {
        return entryImage(self.written_kind, self.written_oid, self.written_mode);
    }

    fn undo(self: UndoEntry) Image {
        return entryImage(self.undo_kind, self.undo_oid, self.undo_mode);
    }
};

fn entryImage(kind: u8, oid_text: []const u8, mode: u32) Image {
    return switch (kind) {
        0 => .absent,
        1 => if (checkpoint_store.parseHex(oid_text)) |oid| .blob(oid, mode) else .unrestorable("damaged undo record"),
        else => .unrestorable("not restorable"),
    };
}

fn undoEntry(arena: std.mem.Allocator, root: []const u8, path: []const u8, written_image: Image, undo_image: Image, undo_hash: u64) !UndoEntry {
    return .{
        .root = root,
        .path = path,
        .written_kind = @backingInt(written_image.kind),
        .written_oid = if (written_image.kind == .blob) try arena.dupe(u8, &checkpoint_store.hex(written_image.oid)) else "",
        .written_mode = written_image.mode,
        .undo_kind = @backingInt(undo_image.kind),
        .undo_oid = if (undo_image.kind == .blob) try arena.dupe(u8, &checkpoint_store.hex(undo_image.oid)) else "",
        .undo_mode = undo_image.mode,
        .undo_hash = undo_hash,
    };
}

/// One restored file, for the ledger.
pub const LedgerPath = git_changes.Ledger.RewindPath;

pub const ApplyOutcome = struct {
    arena_state: std.heap.ArenaAllocator,
    rewind_id: []const u8,
    restored: []const protocol.ApplyFile,
    skipped: []const protocol.SkippedFile,
    ledger_paths: []const LedgerPath,
    prompt_text: []const u8,
    store_revision: u64,
    provider_thread_changed: bool,
    /// Files only, and no file could be put back: nothing was recorded and
    /// the transcript is unchanged (`rewind_id` is empty).
    noop: bool = false,

    pub fn deinit(self: *ApplyOutcome) void {
        self.arena_state.deinit();
    }
};

/// Apply a frozen plan. The caller holds the daemon's per-thread rewind lock
/// (no turn can start) and pins `plan`.
pub fn apply(env: *const Env, plan: *const Plan, request: protocol.ApplyRequest) Error!ApplyOutcome {
    if (request.files.len > protocol.MAX_APPLY_FILES) return error.InvalidParams;
    if (request.conversation and plan.conversation_mode != .native) return error.ConversationUnsupported;
    var arena_state: std.heap.ArenaAllocator = .init(env.gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Select and capture undo copies (no lock).
    var skipped: std.ArrayList(protocol.SkippedFile) = .empty;
    var entries: std.ArrayList(UndoEntry) = .empty;
    var targets: std.ArrayList(*const PlanFile) = .empty;
    for (request.files) |file| {
        const planned = plan.findFile(file.root, file.path) orelse {
            skipped.append(arena, .{ .root = file.root, .path = file.path, .reason = "not_in_plan" }) catch return error.OutOfMemory;
            continue;
        };
        if (planned.status != .restore) {
            skipped.append(arena, .{ .root = planned.root, .path = planned.path, .reason = "not_restorable" }) catch return error.OutOfMemory;
            continue;
        }
        var current = turn_checkpoints.readCurrent(env.gpa, env.io, planned.root, planned.path);
        defer current.deinit(env.gpa);
        if (!Image.sameContent(current.image, planned.expected)) {
            skipped.append(arena, .{ .root = planned.root, .path = planned.path, .reason = "changed_since_preview" }) catch return error.OutOfMemory;
            continue;
        }
        var undo_hash: u64 = 0;
        if (current.bytes) |bytes| {
            _ = env.store.put(env.gpa, env.io, bytes) catch {
                skipped.append(arena, .{ .root = planned.root, .path = planned.path, .reason = "write_failed" }) catch return error.OutOfMemory;
                continue;
            };
            undo_hash = git_changes.contentHash(bytes);
        }
        entries.append(arena, undoEntry(arena, planned.root, planned.path, planned.target, current.image, undo_hash) catch return error.OutOfMemory) catch return error.OutOfMemory;
        targets.append(arena, planned) catch return error.OutOfMemory;
    }

    // A files-only rewind with nothing left to write changes nothing: no
    // ledger row, no note.
    if (!request.conversation and entries.items.len == 0) return noopOutcome(env, arena_state, plan, skipped.items);

    // 2. Write-ahead record, committed before anything changes.
    const rewind_id = std.fmt.allocPrint(arena, "rewind-{d}-{x}", .{ env.now_ms, randomU64(env.io) }) catch return error.OutOfMemory;
    const undo_json = std.json.Stringify.valueAlloc(arena, entries.items, .{}) catch return error.OutOfMemory;
    {
        const conn = env.lock(env.ctx);
        defer env.unlock(env.ctx);
        insertApplying(conn, plan, request.conversation, rewind_id, undo_json, env.now_ms) catch |err| return mapError(err);
    }

    // 3. Conversation: fork the provider session (destroys nothing).
    var new_provider_thread: ?[]const u8 = null;
    if (request.conversation) {
        if (plan.provider_thread_id) |provider_thread_id| {
            const fork = env.fork orelse {
                markFailed(env, rewind_id);
                return error.ConversationUnsupported;
            };
            const result = fork(env.ctx, arena, .{
                .provider = plan.provider,
                .cwd = plan.cwd,
                .thread_id = provider_thread_id,
                .target_ref = plan.provider_turn_ref orelse "",
            });
            switch (result) {
                .forked => |id| new_provider_thread = id,
                .fresh => new_provider_thread = null,
                .failed => |reason| {
                    log.warn("rewind conversation fork failed rewind_id={s} reason={s}", .{ rewind_id, reason });
                    markFailed(env, rewind_id);
                    return error.ConversationForkFailed;
                },
            }
        }
    }

    // 4. Files, each atomic and re-checked just before it is written.
    var restored: std.ArrayList(protocol.ApplyFile) = .empty;
    var written_entries: std.ArrayList(UndoEntry) = .empty;
    var ledger_paths: std.ArrayList(LedgerPath) = .empty;
    for (entries.items, targets.items, 0..) |entry, planned, index| {
        if (env.crash_after_files) |limit| if (index >= limit) return error.SimulatedCrash;
        var written_hash: u64 = 0;
        const outcome = turn_checkpoints.restoreFileHashed(env.gpa, env.io, env.store, entry.root, entry.path, entry.undo(), entry.written(), planned.others, &written_hash);
        switch (outcome) {
            .written => {
                restored.append(arena, .{ .root = entry.root, .path = entry.path }) catch return error.OutOfMemory;
                written_entries.append(arena, entry) catch return error.OutOfMemory;
                ledger_paths.append(arena, .{
                    .root = entry.root,
                    .path = entry.path,
                    .hash = written_hash,
                    .drop = !planned.earlier_touch or planned.target.kind == .absent,
                }) catch return error.OutOfMemory;
            },
            .changed => skipped.append(arena, .{ .root = entry.root, .path = entry.path, .reason = "changed_since_preview" }) catch return error.OutOfMemory,
            .unsafe_path => skipped.append(arena, .{ .root = entry.root, .path = entry.path, .reason = "unsafe_path" }) catch return error.OutOfMemory,
            .same_file => skipped.append(arena, .{ .root = entry.root, .path = entry.path, .reason = "not_restorable" }) catch return error.OutOfMemory,
            .missing_copy => skipped.append(arena, .{ .root = entry.root, .path = entry.path, .reason = "missing_copy" }) catch return error.OutOfMemory,
            .failed => skipped.append(arena, .{ .root = entry.root, .path = entry.path, .reason = "write_failed" }) catch return error.OutOfMemory,
        }
    }

    if (!request.conversation and restored.items.len == 0) {
        markFailed(env, rewind_id);
        return noopOutcome(env, arena_state, plan, skipped.items);
    }

    if (env.before_transcript_commit) |hook| hook(env.ctx);

    // 5. Transcript and provider session, one transaction.
    const note = noteText(arena, request.conversation, plan.turn_count, restored.items.len, skipped.items.len) catch return error.OutOfMemory;
    const final_json = std.json.Stringify.valueAlloc(arena, written_entries.items, .{}) catch return error.OutOfMemory;
    const revision = blk: {
        const conn = env.lock(env.ctx);
        defer env.unlock(env.ctx);
        break :blk commitApplied(conn, plan, request.conversation, rewind_id, new_provider_thread, note, final_json, env.now_ms) catch |err| {
            log.err("rewind commit failed rewind_id={s} err={s}", .{ rewind_id, @errorName(err) });
            return error.StoreUnavailable;
        };
    };
    return .{
        .arena_state = arena_state,
        .rewind_id = rewind_id,
        .restored = restored.items,
        .skipped = skipped.items,
        .ledger_paths = ledger_paths.items,
        .prompt_text = plan.prompt_text,
        .store_revision = revision,
        .provider_thread_changed = request.conversation,
    };
}

/// The caller's errdefer still owns `arena_state` if this fails.
fn noopOutcome(env: *const Env, arena_state: std.heap.ArenaAllocator, plan: *const Plan, skipped: []const protocol.SkippedFile) Error!ApplyOutcome {
    const revision = blk: {
        const conn = env.lock(env.ctx);
        defer env.unlock(env.ctx);
        var row = (conn.row("select store_revision from store_state where id = 1", .{}) catch return error.StoreUnavailable) orelse
            return error.StoreUnavailable;
        defer row.deinit();
        break :blk @as(u64, @intCast(row.int(0)));
    };
    return .{
        .arena_state = arena_state,
        .rewind_id = "",
        .restored = &.{},
        .skipped = skipped,
        .ledger_paths = &.{},
        .prompt_text = plan.prompt_text,
        .store_revision = revision,
        .provider_thread_changed = false,
        .noop = true,
    };
}

fn noteText(arena: std.mem.Allocator, conversation: bool, turns: usize, restored: usize, kept: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (conversation) {
        try out.print(arena, "Rewound {d} turn{s}", .{ turns, if (turns == 1) "" else "s" });
    } else {
        try out.appendSlice(arena, "Rewound files");
    }
    try out.print(arena, " \u{00B7} restored {d} file{s}", .{ restored, if (restored == 1) "" else "s" });
    if (kept != 0) try out.print(arena, " \u{00B7} {d} kept (changed since)", .{kept});
    return out.items;
}

fn insertApplying(conn: zqlite.Conn, plan: *const Plan, conversation: bool, rewind_id: []const u8, undo_json: []const u8, now_ms: i64) !void {
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    // The chat must be idle and exactly as previewed.
    if (try conn.row(
        "select 1 from chat_turns where workspace_id = ?1 and local_thread_id = ?2 and status in ('accepted', 'running', 'waiting_approval') limit 1",
        .{ plan.workspace_id, plan.local_thread_id },
    )) |row| {
        row.deinit();
        return error.Conflict;
    }
    if (try conn.row(
        "select 1 from chat_rewinds where workspace_id = ?1 and local_thread_id = ?2 and state = 'applying' limit 1",
        .{ plan.workspace_id, plan.local_thread_id },
    )) |row| {
        row.deinit();
        return error.Conflict;
    }
    var thread = (try conn.row("select provider_thread_id from threads where id = ?1", .{plan.thread_row_id})) orelse return error.NotFound;
    const same_session = optionalEql(thread.nullableText(0), plan.provider_thread_id);
    thread.deinit();
    if (!same_session) return error.Conflict;
    var message = (try conn.row("select sort_index from messages where thread_id = ?1 and message_id = ?2", .{ plan.thread_row_id, plan.target_message_id })) orelse return error.Conflict;
    const same_position = message.int(0) == plan.target_sort_index;
    message.deinit();
    if (!same_position) return error.Conflict;
    var count = (try conn.row(
        "select count(*) from chat_turns where workspace_id = ?1 and local_thread_id = ?2 and started_at_ms >= ?3 and rewound_by is null",
        .{ plan.workspace_id, plan.local_thread_id, plan.target_started_at_ms },
    )) orelse return error.StoreUnavailable;
    const same_turns = count.int(0) == @as(i64, @intCast(plan.turn_count));
    count.deinit();
    if (!same_turns) return error.Conflict;
    try conn.exec(
        \\insert into chat_rewinds (rewind_id, workspace_id, local_thread_id, target_turn_id, target_message_id,
        \\  target_sort_index, created_at_ms, updated_at_ms, state, conversation, prior_provider_thread_id, undo_json)
        \\values (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7, 'applying', ?8, ?9, ?10)
    , .{
        rewind_id,
        plan.workspace_id,
        plan.local_thread_id,
        plan.target_turn_id,
        plan.target_message_id,
        plan.target_sort_index,
        now_ms,
        @as(i64, @intFromBool(conversation)),
        plan.provider_thread_id,
        undo_json,
    });
    try conn.commit();
}

fn markFailed(env: *const Env, rewind_id: []const u8) void {
    const conn = env.lock(env.ctx);
    defer env.unlock(env.ctx);
    conn.exec("update chat_rewinds set state = 'failed', updated_at_ms = ?2 where rewind_id = ?1", .{ rewind_id, env.now_ms }) catch {};
}

const MESSAGE_COLUMNS = "thread_id, sort_index, role, author, body, image_path, image_mime, image_byte_size, extra_images_json, tool_call_id, tool_call_kind, tool_call_status, message_id, created_at_ms, updated_at_ms";
/// `MESSAGE_COLUMNS` with `sort_index` moved by the bound `?2`.
const SHIFTED_MESSAGE_COLUMNS = "thread_id, sort_index + ?2, role, author, body, image_path, image_mime, image_byte_size, extra_images_json, tool_call_id, tool_call_kind, tool_call_status, message_id, created_at_ms, updated_at_ms";

fn bumpRevision(conn: zqlite.Conn) !u64 {
    try conn.execNoArgs("update store_state set store_revision = store_revision + 1 where id = 1");
    var row = (try conn.row("select store_revision from store_state where id = 1", .{})) orelse return error.StoreUnavailable;
    defer row.deinit();
    return @intCast(row.int(0));
}

fn commitApplied(
    conn: zqlite.Conn,
    plan: *const Plan,
    conversation: bool,
    rewind_id: []const u8,
    new_provider_thread: ?[]const u8,
    note: []const u8,
    undo_json: []const u8,
    now_ms: i64,
) !u64 {
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    var note_buf: [256]u8 = undefined;
    const note_id = try std.fmt.bufPrint(&note_buf, "{s}:note", .{rewind_id});
    var note_sort = plan.target_sort_index;
    if (conversation) {
        try conn.exec(
            "insert into rewound_messages (rewind_id, " ++ MESSAGE_COLUMNS ++ ") select ?1, " ++ MESSAGE_COLUMNS ++ " from messages where thread_id = ?2 and sort_index >= ?3",
            .{ rewind_id, plan.thread_row_id, plan.target_sort_index },
        );
        try conn.exec("delete from messages where thread_id = ?1 and sort_index >= ?2", .{ plan.thread_row_id, plan.target_sort_index });
        try conn.exec("update threads set provider_thread_id = ?2 where id = ?1", .{ plan.thread_row_id, new_provider_thread });
        try conn.exec(
            "update chat_turns set rewound_by = ?1 where workspace_id = ?2 and local_thread_id = ?3 and started_at_ms >= ?4 and rewound_by is null",
            .{ rewind_id, plan.workspace_id, plan.local_thread_id, plan.target_started_at_ms },
        );
    } else {
        var row = (try conn.row("select coalesce(max(sort_index) + 1, 0) from messages where thread_id = ?1", .{plan.thread_row_id})) orelse return error.StoreUnavailable;
        note_sort = row.int(0);
        row.deinit();
    }
    try conn.exec(
        "insert into messages (thread_id, sort_index, role, author, body, message_id, created_at_ms, updated_at_ms) values (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7)",
        .{ plan.thread_row_id, note_sort, SYSTEM_ROLE_CODE, NOTE_AUTHOR, note, note_id, now_ms },
    );
    try conn.exec(
        "update chat_rewinds set state = 'applied', updated_at_ms = ?2, new_provider_thread_id = ?3, note_message_id = ?4, undo_json = ?5 where rewind_id = ?1",
        .{ rewind_id, now_ms, new_provider_thread, note_id, undo_json },
    );
    const revision = try bumpRevision(conn);
    try conn.commit();
    return revision;
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

// ---------------------------------------------------------------------------
// Undo and recovery

pub const UndoOutcome = struct {
    arena_state: std.heap.ArenaAllocator,
    restored: []const protocol.ApplyFile,
    kept: []const protocol.ApplyFile,
    ledger_paths: []const LedgerPath,
    store_revision: u64,

    pub fn deinit(self: *UndoOutcome) void {
        self.arena_state.deinit();
    }
};

const RewindRow = struct {
    thread_row_id: i64,
    state: []const u8,
    conversation: bool,
    target_sort_index: i64,
    created_at_ms: i64,
    prior_provider_thread_id: ?[]const u8,
    new_provider_thread_id: ?[]const u8,
    note_message_id: ?[]const u8,
    /// Where the note is now. Undo puts the rewound rows back from here, so
    /// a client write that renumbered the rows before the cut cannot make
    /// them collide with, or land away from, the rows around them.
    note_sort_index: ?i64,
    entries: []const UndoEntry,

    fn anchor(self: RewindRow) i64 {
        return self.note_sort_index orelse self.target_sort_index;
    }
};

fn loadRewind(arena: std.mem.Allocator, conn: zqlite.Conn, workspace_id: []const u8, local_thread_id: []const u8, rewind_id: []const u8) !RewindRow {
    var row = (try conn.row(
        \\select t.id, r.state, r.conversation, r.target_sort_index, r.created_at_ms,
        \\       r.prior_provider_thread_id, r.new_provider_thread_id, r.note_message_id, r.undo_json,
        \\       (select m.sort_index from messages m where m.thread_id = t.id and m.message_id = r.note_message_id)
        \\from chat_rewinds r
        \\join workspaces w on w.workspace_id = r.workspace_id
        \\join threads t on t.workspace_id = w.id and t.local_thread_id = r.local_thread_id
        \\where r.rewind_id = ?1 and r.workspace_id = ?2 and r.local_thread_id = ?3
    , .{ rewind_id, workspace_id, local_thread_id })) orelse return error.NotFound;
    defer row.deinit();
    const parsed = try std.json.parseFromSliceLeaky([]UndoEntry, arena, try arena.dupe(u8, row.text(8)), .{ .ignore_unknown_fields = true });
    return .{
        .thread_row_id = row.int(0),
        .state = try arena.dupe(u8, row.text(1)),
        .conversation = row.int(2) != 0,
        .target_sort_index = row.int(3),
        .created_at_ms = row.int(4),
        .prior_provider_thread_id = if (row.nullableText(5)) |v| try arena.dupe(u8, v) else null,
        .new_provider_thread_id = if (row.nullableText(6)) |v| try arena.dupe(u8, v) else null,
        .note_message_id = if (row.nullableText(7)) |v| try arena.dupe(u8, v) else null,
        .note_sort_index = row.nullableInt(9),
        .entries = parsed,
    };
}

/// Reverse an applied rewind. The caller holds the per-thread rewind lock.
pub fn undo(env: *const Env, request: protocol.UndoRequest) Error!UndoOutcome {
    var arena_state: std.heap.ArenaAllocator = .init(env.gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const rewind = blk: {
        const conn = env.lock(env.ctx);
        defer env.unlock(env.ctx);
        const rewind = loadRewind(arena, conn, request.workspace_id, request.local_thread_id, request.rewind_id) catch |err|
            return if (err == error.NotFound) error.UnknownRewind else mapError(err);
        if (!std.mem.eql(u8, rewind.state, "applied")) return error.UndoUnavailable;
        checkUndoable(conn, request, rewind) catch |err| return switch (err) {
            error.UndoUnavailable => error.UndoUnavailable,
            error.Conflict => error.Conflict,
            else => error.StoreUnavailable,
        };
        break :blk rewind;
    };

    var restored: std.ArrayList(protocol.ApplyFile) = .empty;
    var kept: std.ArrayList(protocol.ApplyFile) = .empty;
    var ledger_paths: std.ArrayList(LedgerPath) = .empty;
    for (rewind.entries) |entry| {
        const others = try entryOthers(arena, rewind.entries, entry);
        const outcome = turn_checkpoints.revertFile(env.gpa, env.io, env.store, entry.root, entry.path, entry.written(), entry.undo(), others);
        const file: protocol.ApplyFile = .{ .root = entry.root, .path = entry.path };
        if (outcome == .written) {
            restored.append(arena, file) catch return error.OutOfMemory;
            ledger_paths.append(arena, .{ .root = entry.root, .path = entry.path, .hash = entry.undo_hash, .drop = entry.undo_kind == 0 }) catch return error.OutOfMemory;
        } else {
            kept.append(arena, file) catch return error.OutOfMemory;
        }
    }

    const revision = blk: {
        const conn = env.lock(env.ctx);
        defer env.unlock(env.ctx);
        break :blk commitUndone(conn, request.rewind_id, rewind, env.now_ms) catch |err| {
            log.err("rewind undo commit failed rewind_id={s} err={s}", .{ request.rewind_id, @errorName(err) });
            return error.StoreUnavailable;
        };
    };
    return .{
        .arena_state = arena_state,
        .restored = restored.items,
        .kept = kept.items,
        .ledger_paths = ledger_paths.items,
        .store_revision = revision,
    };
}

fn checkUndoable(conn: zqlite.Conn, request: protocol.UndoRequest, rewind: RewindRow) !void {
    if (try conn.row(
        "select 1 from chat_turns where workspace_id = ?1 and local_thread_id = ?2 and (started_at_ms > ?3 or status in ('accepted', 'running', 'waiting_approval')) and rewound_by is null limit 1",
        .{ request.workspace_id, request.local_thread_id, rewind.created_at_ms },
    )) |row| {
        row.deinit();
        return error.UndoUnavailable;
    }
    if (!rewind.conversation) return;
    // Any transcript row added since (other than the note) would collide
    // with the rows coming back.
    if (try conn.row(
        "select 1 from messages where thread_id = ?1 and sort_index >= ?2 and (message_id is null or message_id != ?3) limit 1",
        .{ rewind.thread_row_id, rewind.anchor(), rewind.note_message_id orelse "" },
    )) |row| {
        row.deinit();
        return error.Conflict;
    }
}

fn commitUndone(conn: zqlite.Conn, rewind_id: []const u8, rewind: RewindRow, now_ms: i64) !u64 {
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    if (rewind.note_message_id) |note_id| {
        try conn.exec("delete from messages where thread_id = ?1 and message_id = ?2", .{ rewind.thread_row_id, note_id });
    }
    if (rewind.conversation) {
        try conn.exec(
            "insert into messages (" ++ MESSAGE_COLUMNS ++ ") select " ++ SHIFTED_MESSAGE_COLUMNS ++ " from rewound_messages where rewind_id = ?1 order by sort_index",
            .{ rewind_id, rewind.anchor() - rewind.target_sort_index },
        );
        try conn.exec("delete from rewound_messages where rewind_id = ?1", .{rewind_id});
        try conn.exec("update threads set provider_thread_id = ?2 where id = ?1", .{ rewind.thread_row_id, rewind.prior_provider_thread_id });
        try conn.exec("update chat_turns set rewound_by = null where rewound_by = ?1", .{rewind_id});
    }
    try conn.exec("update chat_rewinds set state = 'undone', updated_at_ms = ?2 where rewind_id = ?1", .{ rewind_id, now_ms });
    const revision = try bumpRevision(conn);
    try conn.commit();
    return revision;
}

pub const Recovery = struct {
    rolled_back: usize = 0,
    kept_files: usize = 0,
};

/// Daemon start: roll back every rewind that was interrupted between its
/// write-ahead record and its final commit. Only files that still hold what
/// the rewind wrote are put back; the transcript and provider session were
/// never changed (they change only in the final commit).
pub fn recover(env: *const Env) Recovery {
    var result: Recovery = .{};
    var arena_state: std.heap.ArenaAllocator = .init(env.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Pending = struct { rewind_id: []const u8, entries: []const UndoEntry };
    var pending: std.ArrayList(Pending) = .empty;
    {
        const conn = env.lock(env.ctx);
        defer env.unlock(env.ctx);
        var rows = conn.rows("select rewind_id, undo_json from chat_rewinds where state = 'applying'", .{}) catch return result;
        defer rows.deinit();
        while (rows.next()) |row| {
            const id = arena.dupe(u8, row.text(0)) catch return result;
            const entries = std.json.parseFromSliceLeaky([]UndoEntry, arena, arena.dupe(u8, row.text(1)) catch return result, .{ .ignore_unknown_fields = true }) catch &.{};
            pending.append(arena, .{ .rewind_id = id, .entries = entries }) catch return result;
        }
    }
    for (pending.items) |item| {
        for (item.entries) |entry| {
            const others = entryOthers(arena, item.entries, entry) catch return result;
            const outcome = turn_checkpoints.revertFile(env.gpa, env.io, env.store, entry.root, entry.path, entry.written(), entry.undo(), others);
            if (outcome != .written) {
                result.kept_files += 1;
                log.warn("interrupted rewind left a file alone rewind_id={s} path={s} outcome={s}", .{ item.rewind_id, entry.path, @tagName(outcome) });
            }
        }
        const conn = env.lock(env.ctx);
        defer env.unlock(env.ctx);
        conn.exec("update chat_rewinds set state = 'failed', updated_at_ms = ?2 where rewind_id = ?1", .{ item.rewind_id, env.now_ms }) catch continue;
        result.rolled_back += 1;
        log.info("interrupted rewind rolled back rewind_id={s}", .{item.rewind_id});
    }
    return result;
}

// ---------------------------------------------------------------------------
// Retention

pub const RetentionResult = struct {
    expired_turns: usize = 0,
    removed_objects: usize = 0,
    freed_bytes: u64 = 0,
    kept_bytes: u64 = 0,
};

/// Expire old checkpoints and sweep unreferenced objects. Locks the store
/// only for the SQL steps; the sweep runs with no lock held.
pub fn enforceRetention(env: *const Env, max_bytes: u64) RetentionResult {
    var result: RetentionResult = .{};
    {
        const conn = env.lock(env.ctx);
        defer env.unlock(env.ctx);
        result.expired_turns += expireByAge(conn, env.gpa, env.now_ms) catch 0;
    }
    var rounds: usize = 0;
    while (true) : (rounds += 1) {
        var live: std.AutoHashMapUnmanaged(checkpoint_store.Oid, void) = .empty;
        defer live.deinit(env.gpa);
        {
            const conn = env.lock(env.ctx);
            defer env.unlock(env.ctx);
            collectLive(conn, env.gpa, &live) catch return result;
        }
        const now_ns: i128 = std.Io.Clock.real.now(env.io).nanoseconds;
        const swept = env.store.sweep(env.io, &live, now_ns, SWEEP_MIN_AGE_NS);
        result.removed_objects += swept.removed;
        result.freed_bytes += swept.freed_bytes;
        result.kept_bytes = swept.kept_bytes;
        if (swept.kept_bytes <= max_bytes or rounds >= 8) break;
        const conn = env.lock(env.ctx);
        defer env.unlock(env.ctx);
        const expired = expireOldestFraction(conn, env.gpa) catch 0;
        if (expired == 0) break;
        result.expired_turns += expired;
    }
    return result;
}

fn expireTurn(conn: zqlite.Conn, turn_id: []const u8) !void {
    try conn.exec("delete from chat_turn_checkpoints where turn_id = ?1", .{turn_id});
    try conn.exec("update chat_turns set checkpoint_state = 'expired' where turn_id = ?1", .{turn_id});
}

fn expireByAge(conn: zqlite.Conn, gpa: std.mem.Allocator, now_ms: i64) !usize {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var doomed: std.ArrayList([]const u8) = .empty;
    {
        // Rank each chat's checkpointed turns newest first.
        var rows = try conn.rows(
            \\select c.turn_id, max(c.captured_at_ms) as at, c.workspace_id, c.local_thread_id,
            \\       coalesce((select t.archived from threads t join workspaces w on w.id = t.workspace_id
            \\                 where w.workspace_id = c.workspace_id and t.local_thread_id = c.local_thread_id), 0)
            \\from chat_turn_checkpoints c
            \\group by c.turn_id
            \\order by c.workspace_id, c.local_thread_id, at desc
        , .{});
        defer rows.deinit();
        var last_ws: []const u8 = "";
        var last_thread: []const u8 = "";
        var rank: usize = 0;
        while (rows.next()) |row| {
            const ws = row.text(2);
            const thread = row.text(3);
            if (!std.mem.eql(u8, ws, last_ws) or !std.mem.eql(u8, thread, last_thread)) {
                last_ws = try arena.dupe(u8, ws);
                last_thread = try arena.dupe(u8, thread);
                rank = 0;
            }
            rank += 1;
            const at = row.int(1);
            const archived = row.int(4) != 0;
            const too_old = now_ms - at > KEEP_MS or (archived and now_ms - at > ARCHIVED_KEEP_MS);
            if (rank > KEEP_TURNS or too_old) try doomed.append(arena, try arena.dupe(u8, row.text(0)));
        }
        if (rows.err) |err| return err;
    }
    if (doomed.items.len == 0) return 0;
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    for (doomed.items) |turn_id| try expireTurn(conn, turn_id);
    try conn.commit();
    return doomed.items.len;
}

fn expireOldestFraction(conn: zqlite.Conn, gpa: std.mem.Allocator) !usize {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var total_row = (try conn.row("select count(distinct turn_id) from chat_turn_checkpoints", .{})) orelse return 0;
    const total: usize = @intCast(total_row.int(0));
    total_row.deinit();
    if (total == 0) return 0;
    const count = @max(@as(usize, 1), total / 5);
    var doomed: std.ArrayList([]const u8) = .empty;
    {
        var rows = try conn.rows("select turn_id from chat_turn_checkpoints group by turn_id order by max(captured_at_ms) limit ?1", .{@as(i64, @intCast(count))});
        defer rows.deinit();
        while (rows.next()) |row| try doomed.append(arena, try arena.dupe(u8, row.text(0)));
        if (rows.err) |err| return err;
    }
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    for (doomed.items) |turn_id| try expireTurn(conn, turn_id);
    try conn.commit();
    return doomed.items.len;
}

fn collectLive(conn: zqlite.Conn, gpa: std.mem.Allocator, live: *std.AutoHashMapUnmanaged(checkpoint_store.Oid, void)) !void {
    {
        var rows = try conn.rows("select before_oid, after_oid from chat_turn_checkpoints", .{});
        defer rows.deinit();
        while (rows.next()) |row| {
            for ([_]?[]const u8{ row.nullableText(0), row.nullableText(1) }) |text| {
                const oid = checkpoint_store.parseHex(text orelse continue) orelse continue;
                try live.put(gpa, oid, {});
            }
        }
        if (rows.err) |err| return err;
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var rows = try conn.rows("select undo_json from chat_rewinds where state in ('applying', 'applied')", .{});
    defer rows.deinit();
    while (rows.next()) |row| {
        const entries = std.json.parseFromSliceLeaky([]UndoEntry, arena_state.allocator(), row.text(0), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
        for (entries) |entry| {
            for ([_][]const u8{ entry.written_oid, entry.undo_oid }) |text| {
                const oid = checkpoint_store.parseHex(text) orelse continue;
                try live.put(gpa, oid, {});
            }
        }
    }
    if (rows.err) |err| return err;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const daemon_store = @import("store.zig");
const rewind_schema = @import("../db/turn_rewind_schema.zig");

const Fixture = struct {
    repo: turn_checkpoints.TestRepo,
    db_tmp: testing.TmpDir,
    store: daemon_store.Store,
    ledger: git_changes.Ledger,
    fork_result: ForkResult = .{ .forked = "session-2" },
    fork_calls: usize = 0,
    fork_target: []const u8 = "",
    busy_path: ?[]const u8 = null,
    thread_row: i64 = 0,
    /// Rows a racing client state save carries (`before_transcript_commit`).
    racing_save: ?[]const store_protocol.Message = null,
    racing_error: ?anyerror = null,

    fn init() !?*Fixture {
        const self = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(self);
        self.repo = (try turn_checkpoints.TestRepo.init()) orelse {
            testing.allocator.destroy(self);
            return null;
        };
        errdefer self.repo.deinit();
        self.db_tmp = testing.tmpDir(.{});
        errdefer self.db_tmp.cleanup();
        const base = try self.db_tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(base);
        const db_path = try std.fs.path.join(testing.allocator, &.{ base, "state.sqlite" });
        defer testing.allocator.free(db_path);
        self.store = try daemon_store.Store.init(testing.allocator, db_path);
        errdefer self.store.deinit();
        try rewind_schema.migrate(self.store.conn);
        self.ledger = git_changes.Ledger.init(testing.allocator);
        self.fork_result = .{ .forked = "session-2" };
        self.fork_calls = 0;
        self.fork_target = "";
        self.busy_path = null;
        self.racing_save = null;
        self.racing_error = null;
        const conn = self.store.conn;
        try conn.exec("insert into workspaces (workspace_id, sort_index, label, path) values ('ws', 0, 'ws', ?1)", .{self.repo.root});
        try conn.exec(
            "insert into threads (workspace_id, sort_index, title, local_thread_id, provider, harness, provider_thread_id) values ((select id from workspaces where workspace_id = 'ws'), 0, 'Chat A', 'chat-a', 0, 0, 'session-1')",
            .{},
        );
        try conn.exec(
            "insert into threads (workspace_id, sort_index, title, local_thread_id, provider, harness) values ((select id from workspaces where workspace_id = 'ws'), 1, 'Chat B', 'chat-b', 0, 0)",
            .{},
        );
        var row = (try conn.row("select id from threads where local_thread_id = 'chat-a'", .{})).?;
        self.thread_row = row.int(0);
        row.deinit();
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.ledger.deinit();
        self.store.deinit();
        self.db_tmp.cleanup();
        self.repo.deinit();
        testing.allocator.destroy(self);
    }

    fn addMessage(self: *Fixture, sort_index: i64, role: i64, id: []const u8, body: []const u8) !void {
        try self.store.conn.exec(
            "insert into messages (thread_id, sort_index, role, author, body, message_id) values (?1, ?2, ?3, ?4, ?5, ?6)",
            .{ self.thread_row, sort_index, role, if (role == 0) "You" else "Claude", body, id },
        );
    }

    fn addTurn(self: *Fixture, turn_id: []const u8, thread: []const u8, message_id: []const u8, started: i64, ref: ?[]const u8) !void {
        try self.store.conn.exec(
            "insert into chat_turns (turn_id, workspace_id, local_thread_id, status, started_at_ms, provider, user_message_id, provider_turn_ref) values (?1, 'ws', ?2, 'completed', ?3, 'claude', ?4, ?5)",
            .{ turn_id, thread, started, message_id, ref },
        );
    }

    /// Run a simulated turn that applies `edit` and save its checkpoint.
    fn turn(self: *Fixture, turn_id: []const u8, thread: []const u8, edit: anytype) !void {
        var result = try turn_checkpoints.TestTurn.run(&self.repo, &self.ledger, turn_id, thread, edit);
        defer result.deinit();
        try saveCheckpoint(self.store.conn, turn_id, "ws", thread, result.records, 1000);
    }

    fn env(self: *Fixture) Env {
        return .{
            .gpa = testing.allocator,
            .io = testing.io,
            .store = self.repo.store,
            .ctx = self,
            .lock = lockFn,
            .unlock = unlockFn,
            .busy = busyFn,
            .fork = forkFn,
            .now_ms = 5000,
        };
    }

    fn lockFn(ctx: *anyopaque) zqlite.Conn {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        return self.store.conn;
    }

    fn unlockFn(_: *anyopaque) void {}

    fn busyFn(ctx: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8, _: []const u8, path: []const u8) ?[]const u8 {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        const busy = self.busy_path orelse return null;
        return if (std.mem.eql(u8, busy, path)) "chat-b" else null;
    }

    fn forkFn(ctx: *anyopaque, _: std.mem.Allocator, request: ForkRequest) ForkResult {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        self.fork_calls += 1;
        self.fork_target = request.target_ref;
        std.debug.assert(std.mem.eql(u8, request.thread_id, "session-1"));
        return self.fork_result;
    }

    fn bodies(self: *Fixture, arena: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var rows = try self.store.conn.rows("select sort_index, body from messages where thread_id = ?1 order by sort_index", .{self.thread_row});
        defer rows.deinit();
        while (rows.next()) |row| try out.print(arena, "{d}:{s}|", .{ row.int(0), row.text(1) });
        return out.items;
    }

    fn providerThread(self: *Fixture, arena: std.mem.Allocator) !?[]const u8 {
        var row = (try self.store.conn.row("select provider_thread_id from threads where id = ?1", .{self.thread_row})).?;
        defer row.deinit();
        return if (row.nullableText(0)) |value| try arena.dupe(u8, value) else null;
    }

    fn rewindState(self: *Fixture, arena: std.mem.Allocator) ![]const u8 {
        var row = (try self.store.conn.row("select state from chat_rewinds order by created_at_ms desc limit 1", .{})).?;
        defer row.deinit();
        return arena.dupe(u8, row.text(0));
    }
};

/// Chat A: turn 1 edits a.txt; turn 2 (the rewind target) edits a.txt and
/// b.txt, creates c.txt and deletes d.txt. Then the user edits b.txt.
fn seedTwoTurns(f: *Fixture) !void {
    try f.repo.write("a.txt", "a0\n");
    try f.repo.write("b.txt", "b0\n");
    try f.repo.write("d.txt", "d0\n");
    try f.repo.commitAll("base");
    try f.addMessage(0, 0, "m1", "first prompt");
    try f.addMessage(1, 1, "r1", "first reply");
    try f.addTurn("t1", "chat-a", "m1", 100, "uuid-1");
    const One = struct {
        pub fn apply(_: @This(), r: *turn_checkpoints.TestRepo) !void {
            try r.write("a.txt", "a1\n");
        }
    };
    try f.turn("t1", "chat-a", One{});
    try f.addMessage(2, 0, "m2", "second prompt");
    try f.addMessage(3, 1, "r2", "second reply");
    try f.addTurn("t2", "chat-a", "m2", 200, "uuid-2");
    const Two = struct {
        pub fn apply(_: @This(), r: *turn_checkpoints.TestRepo) !void {
            try r.write("a.txt", "a2\n");
            try r.write("b.txt", "b1\n");
            try r.write("c.txt", "c new\n");
            try r.remove("d.txt");
        }
    };
    try f.turn("t2", "chat-a", Two{});
    try f.repo.write("b.txt", "b1 plus the user's edit\n");
}

fn previewFile(result: protocol.PreviewResult, path: []const u8) ?protocol.PreviewFile {
    for (result.files) |file| if (std.mem.eql(u8, file.path, path)) return file;
    return null;
}

fn allFiles(f: *Fixture, arena: std.mem.Allocator, result: protocol.PreviewResult) ![]const protocol.ApplyFile {
    var out: std.ArrayList(protocol.ApplyFile) = .empty;
    for (result.files) |file| try out.append(arena, .{ .root = f.repo.root, .path = file.path });
    return out.items;
}

test "turn_rewind apply restores only safe files, cuts the conversation, and undo restores the exact prior state" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    try seedTwoTurns(f);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before_bodies = try f.bodies(arena);

    var env = f.env();
    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const outcome = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m2" });
    try plans.put(outcome.plan, env.now_ms);
    const result = outcome.result;
    try testing.expectEqual(@as(u32, 2), result.removed_messages);
    try testing.expectEqual(@as(u32, 1), result.removed_turns);
    try testing.expectEqual(protocol.ConversationMode.native, result.conversation_mode);
    try testing.expectEqualStrings("second prompt", result.prompt_text);
    try testing.expectEqual(protocol.FileStatus.restore, previewFile(result, "a.txt").?.status);
    try testing.expect(previewFile(result, "a.txt").?.default_selected);
    try testing.expectEqual(protocol.FileStatus.changed_since, previewFile(result, "b.txt").?.status);
    try testing.expect(!previewFile(result, "b.txt").?.selectable);
    try testing.expectEqual(protocol.FileAction.delete, previewFile(result, "c.txt").?.action);
    try testing.expectEqual(protocol.FileAction.create, previewFile(result, "d.txt").?.action);

    // Ask for everything, including the file changed since: it is refused.
    const plan = plans.acquire(result.plan_id, env.now_ms).?;
    var applied = try apply(&env, plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = result.plan_id,
        .conversation = true,
        .files = try allFiles(f, arena, result),
    });
    defer applied.deinit();
    plans.release(plan);
    try testing.expectEqual(@as(usize, 3), applied.restored.len);
    try testing.expectEqual(@as(usize, 1), applied.skipped.len);
    try testing.expectEqualStrings("b.txt", applied.skipped[0].path);
    try testing.expectEqual(@as(usize, 1), f.fork_calls);
    try testing.expectEqualStrings("uuid-2", f.fork_target);

    // Files: restored to before turn 2, the user's edit untouched.
    try testing.expectEqualStrings("a1\n", try f.repo.read("a.txt"));
    try testing.expectEqualStrings("b1 plus the user's edit\n", try f.repo.read("b.txt"));
    try testing.expect(!f.repo.exists("c.txt"));
    try testing.expectEqualStrings("d0\n", try f.repo.read("d.txt"));
    // Transcript cut at the message with a note; provider session forked.
    const after_bodies = try f.bodies(arena);
    try testing.expect(std.mem.startsWith(u8, after_bodies, "0:first prompt|1:first reply|2:Rewound 1 turn"));
    try testing.expectEqualStrings("session-2", (try f.providerThread(arena)).?);
    var rewound = (try f.store.conn.row("select rewound_by from chat_turns where turn_id = 't2'", .{})).?;
    try testing.expectEqualStrings(applied.rewind_id, rewound.text(0));
    rewound.deinit();
    // A stale client's chat.turn.start still resumes the forked session,
    // even after it wrote the old session back into the thread row.
    try f.store.conn.exec("update threads set provider_thread_id = 'session-1' where id = ?1", .{f.thread_row});
    switch (try authoritativeProviderThread(arena, f.store.conn, "ws", "chat-a", "claude")) {
        .use => |id| try testing.expectEqualStrings("session-2", id.?),
        .keep => return error.TestExpectedOverride,
    }
    try f.store.conn.exec("update threads set provider_thread_id = 'session-2' where id = ?1", .{f.thread_row});
    // A provider switch since the rewind keeps the client's value.
    try testing.expect(try authoritativeProviderThread(arena, f.store.conn, "ws", "chat-a", "codex") == .keep);

    // Undo: exactly the pre-rewind tree and transcript.
    var undone = try undo(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .rewind_id = applied.rewind_id });
    defer undone.deinit();
    try testing.expectEqual(@as(usize, 3), undone.restored.len);
    try testing.expectEqualStrings("a2\n", try f.repo.read("a.txt"));
    try testing.expectEqualStrings("c new\n", try f.repo.read("c.txt"));
    try testing.expect(!f.repo.exists("d.txt"));
    try testing.expectEqualStrings("b1 plus the user's edit\n", try f.repo.read("b.txt"));
    try testing.expectEqualStrings(before_bodies, try f.bodies(arena));
    try testing.expectEqualStrings("session-1", (try f.providerThread(arena)).?);
    try testing.expectEqualStrings("undone", try f.rewindState(arena));
    // After the undo the original session is the one to resume.
    switch (try authoritativeProviderThread(arena, f.store.conn, "ws", "chat-a", "claude")) {
        .use => |id| try testing.expectEqualStrings("session-1", id.?),
        .keep => return error.TestExpectedOverride,
    }
    // A second undo is refused.
    try testing.expectError(error.UndoUnavailable, undo(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .rewind_id = applied.rewind_id }));
}

test "turn_rewind interrupted apply rolls back to the pre-rewind state on recovery" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    try seedTwoTurns(f);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before_bodies = try f.bodies(arena);

    var env = f.env();
    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const outcome = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m2" });
    try plans.put(outcome.plan, env.now_ms);
    env.crash_after_files = 2;
    try testing.expectError(error.SimulatedCrash, apply(&env, outcome.plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = outcome.result.plan_id,
        .files = &.{
            .{ .root = f.repo.root, .path = "a.txt" },
            .{ .root = f.repo.root, .path = "c.txt" },
            .{ .root = f.repo.root, .path = "d.txt" },
        },
    }));
    // Half applied: the write-ahead row exists, two files were written.
    try testing.expectEqualStrings("applying", try f.rewindState(arena));
    try testing.expectEqualStrings("a1\n", try f.repo.read("a.txt"));
    try testing.expect(!f.repo.exists("c.txt"));
    try testing.expect(!f.repo.exists("d.txt"));
    // The user touched c.txt's spot before the daemon came back.
    try f.repo.write("c.txt", "user recreated this\n");

    env.crash_after_files = null;
    const recovered = recover(&env);
    try testing.expectEqual(@as(usize, 1), recovered.rolled_back);
    try testing.expectEqual(@as(usize, 1), recovered.kept_files);
    try testing.expectEqualStrings("failed", try f.rewindState(arena));
    try testing.expectEqualStrings("a2\n", try f.repo.read("a.txt"));
    try testing.expectEqualStrings("user recreated this\n", try f.repo.read("c.txt"));
    try testing.expect(!f.repo.exists("d.txt"));
    // Transcript and provider session were never changed.
    try testing.expectEqualStrings(before_bodies, try f.bodies(arena));
    try testing.expectEqualStrings("session-1", (try f.providerThread(arena)).?);
    // Recovery is idempotent.
    try testing.expectEqual(@as(usize, 0), recover(&env).rolled_back);
}

test "turn_rewind skips files changed after preview, refuses busy chats, and a failed fork changes nothing" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    try seedTwoTurns(f);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = f.env();
    var plans = Plans.init(testing.allocator);
    defer plans.deinit();

    // Another chat's running turn is editing a.txt: busy, not selectable.
    f.busy_path = "a.txt";
    const busy = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m2" });
    try plans.put(busy.plan, env.now_ms);
    try testing.expectEqual(protocol.FileStatus.busy, previewFile(busy.result, "a.txt").?.status);
    try testing.expectEqualStrings("Chat B", previewFile(busy.result, "a.txt").?.other_chat.?);
    f.busy_path = null;

    // The fork fails: nothing is written and the rewind is marked failed.
    const first = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m2" });
    try plans.put(first.plan, env.now_ms);
    f.fork_result = .{ .failed = "message not found" };
    try testing.expectError(error.ConversationForkFailed, apply(&env, first.plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = first.result.plan_id,
        .files = try allFiles(f, arena, first.result),
    }));
    try testing.expectEqualStrings("a2\n", try f.repo.read("a.txt"));
    try testing.expectEqualStrings("failed", try f.rewindState(arena));
    f.fork_result = .{ .forked = "session-2" };

    // a.txt changes between preview and apply: skipped.
    try f.repo.write("a.txt", "edited after preview\n");
    var applied = try apply(&env, first.plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = first.result.plan_id,
        .conversation = false,
        .files = &.{ .{ .root = f.repo.root, .path = "a.txt" }, .{ .root = f.repo.root, .path = "c.txt" } },
    });
    defer applied.deinit();
    try testing.expectEqual(@as(usize, 1), applied.restored.len);
    try testing.expectEqualStrings("changed_since_preview", applied.skipped[0].reason);
    try testing.expectEqualStrings("edited after preview\n", try f.repo.read("a.txt"));
    // Files only: the conversation stays and gets a note at the end.
    try testing.expect(std.mem.indexOf(u8, try f.bodies(arena), "3:second reply|4:Rewound files") != null);
    try testing.expectEqualStrings("session-1", (try f.providerThread(arena)).?);

    // A running turn blocks a new rewind.
    const again = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m2" });
    try plans.put(again.plan, env.now_ms);
    try f.store.conn.execNoArgs("insert into chat_turns (turn_id, workspace_id, local_thread_id, status, started_at_ms, provider) values ('t3', 'ws', 'chat-a', 'running', 300, 'claude')");
    try testing.expectError(error.Conflict, apply(&env, again.plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = again.result.plan_id,
        .files = &.{},
    }));
}

test "turn_rewind undo never clobbers later edits and closes when the next turn starts" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    try seedTwoTurns(f);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = f.env();
    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const first = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m2" });
    try plans.put(first.plan, env.now_ms);
    var applied = try apply(&env, first.plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = first.result.plan_id,
        .files = try allFiles(f, arena, first.result),
    });
    defer applied.deinit();
    try f.repo.write("a.txt", "user kept going after the rewind\n");
    var undone = try undo(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .rewind_id = applied.rewind_id });
    defer undone.deinit();
    try testing.expectEqual(@as(usize, 1), undone.kept.len);
    try testing.expectEqualStrings("a.txt", undone.kept[0].path);
    try testing.expectEqualStrings("user kept going after the rewind\n", try f.repo.read("a.txt"));

    // Rewind again, then the next turn starts: undo is gone for good.
    const second = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m2" });
    try plans.put(second.plan, env.now_ms);
    var again = try apply(&env, second.plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = second.result.plan_id,
        .files = &.{},
    });
    defer again.deinit();
    try closeUndoWindow(f.store.conn, "ws", "chat-a", 6000);
    try testing.expectError(error.UndoUnavailable, undo(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .rewind_id = again.rewind_id }));
    var count = (try f.store.conn.row("select count(*) from rewound_messages", .{})).?;
    defer count.deinit();
    try testing.expectEqual(@as(i64, 0), count.int(0));
}

test "turn_rewind writes are never claimed by another chat's running turn" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    try seedTwoTurns(f);
    // Chat B starts a turn and edits its own file while A rewinds.
    var start_b = try f.repo.snapshot();
    defer start_b.deinit();
    try f.ledger.beginTurn("tb", &start_b, .{ .workspace_id = "ws", .thread_id = "chat-b", .cwd = f.repo.root });
    try f.repo.write("b-own.txt", "chat b\n");
    f.ledger.recordHints("tb", &.{"b-own.txt"});

    var env = f.env();
    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const first = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m2" });
    try plans.put(first.plan, env.now_ms);
    var applied = try apply(&env, first.plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = first.result.plan_id,
        .conversation = false,
        .files = &.{ .{ .root = f.repo.root, .path = "a.txt" }, .{ .root = f.repo.root, .path = "d.txt" } },
    });
    defer applied.deinit();
    try f.ledger.applyRewind(applied.rewind_id, .{ .workspace_id = "ws", .thread_id = "chat-a", .cwd = f.repo.root }, applied.ledger_paths, 6000);

    var b_turn = try turn_checkpoints.TestTurn.finish(&f.repo, &f.ledger, "tb", "chat-b", &start_b);
    defer b_turn.deinit();
    for (f.ledger.claims.items) |claim| {
        if (!std.mem.eql(u8, claim.thread_id, "chat-b")) continue;
        try testing.expect(!std.mem.eql(u8, claim.path, "a.txt"));
        try testing.expect(!std.mem.eql(u8, claim.path, "d.txt"));
    }
    var b_claims_own = false;
    for (f.ledger.claims.items) |claim| {
        if (std.mem.eql(u8, claim.thread_id, "chat-b") and std.mem.eql(u8, claim.path, "b-own.txt")) b_claims_own = true;
    }
    try testing.expect(b_claims_own);
    // A keeps its claim on a.txt (turn 1 still changed it) at the restored content.
    var a_claim: ?git_changes.Claim = null;
    for (f.ledger.claims.items) |claim| {
        if (std.mem.eql(u8, claim.thread_id, "chat-a") and std.mem.eql(u8, claim.path, "a.txt")) a_claim = claim;
    }
    try testing.expectEqual(git_changes.contentHash("a1\n"), a_claim.?.hash);
}

test "turn_rewind retention keeps the last turns per chat, sweeps the rest, and honours the byte cap" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    const conn = f.store.conn;
    var turn_ids: [KEEP_TURNS + 3][16]u8 = undefined;
    var oids: [KEEP_TURNS + 3]checkpoint_store.Oid = undefined;
    for (&turn_ids, &oids, 0..) |*id_buf, *oid, i| {
        const id = try std.fmt.bufPrint(id_buf, "turn-{d:0>4}", .{i});
        var content_buf: [32]u8 = undefined;
        oid.* = try f.repo.store.put(testing.allocator, testing.io, try std.fmt.bufPrint(&content_buf, "content {d}\n", .{i}));
        try conn.exec("insert into chat_turns (turn_id, workspace_id, local_thread_id, status, started_at_ms, provider) values (?1, 'ws', 'chat-a', 'completed', ?2, 'claude')", .{ id, @as(i64, @intCast(i)) });
        const record: turn_checkpoints.FileRecord = .{ .root = f.repo.root, .path = "f.txt", .base_head = null, .before = .absent, .after = .blob(oid.*, 0o644), .attribution = .mine };
        try saveCheckpoint(conn, id, "ws", "chat-a", &.{record}, 1000 + @as(i64, @intCast(i)));
    }
    // Age every object so the sweep may remove unreferenced ones.
    for (oids) |oid| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const hex_text = checkpoint_store.hex(oid);
        const path = try std.fmt.bufPrint(&buf, "{s}/objects/{s}/{s}", .{ f.repo.store_root, hex_text[0..2], hex_text[2..] });
        const old: std.Io.Timestamp = .{ .nanoseconds = std.Io.Clock.real.now(testing.io).nanoseconds - 3 * std.time.ns_per_hour };
        try std.Io.Dir.cwd().setTimestamps(testing.io, path, .{ .modify_timestamp = .{ .new = old } });
    }
    var env = f.env();
    env.now_ms = 2000;
    const kept = enforceRetention(&env, MAX_STORE_BYTES);
    try testing.expectEqual(@as(usize, 3), kept.expired_turns);
    try testing.expectEqual(@as(usize, 3), kept.removed_objects);
    try testing.expect(!f.repo.store.has(testing.io, oids[0]));
    try testing.expect(f.repo.store.has(testing.io, oids[KEEP_TURNS + 2]));
    var state = (try conn.row("select checkpoint_state from chat_turns where turn_id = 'turn-0000'", .{})).?;
    try testing.expectEqualStrings("expired", state.text(0));
    state.deinit();

    // 30 days later everything is expired.
    env.now_ms = 1000 + KEEP_MS + 100;
    const aged = enforceRetention(&env, MAX_STORE_BYTES);
    try testing.expectEqual(@as(usize, KEEP_TURNS), aged.expired_turns);

    // The byte cap evicts oldest turns first.
    const cap_a = try f.repo.store.put(testing.allocator, testing.io, "cap a\n");
    const cap_b = try f.repo.store.put(testing.allocator, testing.io, "cap b\n");
    try saveCheckpoint(conn, "turn-0051", "ws", "chat-a", &.{.{ .root = f.repo.root, .path = "g.txt", .base_head = null, .before = .absent, .after = .blob(cap_a, 0o644), .attribution = .mine }}, 9_000_000_000);
    try saveCheckpoint(conn, "turn-0052", "ws", "chat-a", &.{.{ .root = f.repo.root, .path = "g.txt", .base_head = null, .before = .absent, .after = .blob(cap_b, 0o644), .attribution = .mine }}, 9_000_000_001);
    env.now_ms = 9_000_000_002;
    const capped = enforceRetention(&env, 0);
    try testing.expectEqual(@as(usize, 2), capped.expired_turns);
    var oldest = (try conn.row("select checkpoint_state from chat_turns where turn_id = 'turn-0051'", .{})) orelse return error.TestExpectedRow;
    oldest.deinit();
}

test "turn_rewind schema migration upgrades a v19 store with existing data" {
    const schema = @import("../db/schema.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(base);
    const db_path = try std.fs.path.joinZ(testing.allocator, &.{ base, "state.sqlite" });
    defer testing.allocator.free(db_path);
    {
        var conn = try zqlite.open(db_path, zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
        defer conn.close();
        try schema.initializeToVersion(conn, 19);
        try conn.exec("insert into workspaces (workspace_id, sort_index, label, path) values ('v19-ws', 0, 'V19', '/v19')", .{});
        try conn.exec("insert into threads (workspace_id, sort_index, title, local_thread_id, provider, harness, provider_thread_id) values ((select id from workspaces where workspace_id = 'v19-ws'), 0, 'Old chat', 'old', 0, 0, 'claude-session')", .{});
        try conn.exec("insert into messages (thread_id, sort_index, role, author, body, message_id) values ((select id from threads where local_thread_id = 'old'), 0, 0, 'You', 'hello', 'm-old')", .{});
        try conn.exec("insert into chat_turns (turn_id, workspace_id, local_thread_id, status, started_at_ms, provider, user_message_id) values ('old-turn', 'v19-ws', 'old', 'completed', 1, 'claude', 'm-old')", .{});
        try testing.expect(!try schema.testHasColumn(conn, "chat_turns", "provider_turn_ref"));
    }
    var store = try daemon_store.Store.init(testing.allocator, db_path);
    defer store.deinit();
    var version = (try store.conn.row("pragma user_version", .{})).?;
    try testing.expect(version.int(0) >= 20);
    version.deinit();
    for ([_][]const u8{ "provider_turn_ref", "rewound_by", "checkpoint_state" }) |column| {
        try testing.expect(try schema.testHasColumn(store.conn, "chat_turns", column));
    }
    for ([_][]const u8{ "chat_turn_checkpoints", "chat_rewinds", "rewound_messages" }) |table| {
        var row = (try store.conn.row("select 1 from sqlite_master where type = 'table' and name = ?1", .{table})) orelse return error.TestMissingTable;
        row.deinit();
    }
    // Existing rows survive and read as "no checkpoint".
    var turn = (try store.conn.row("select checkpoint_state, provider_turn_ref, rewound_by from chat_turns where turn_id = 'old-turn'", .{})).?;
    try testing.expect(turn.nullableText(0) == null and turn.nullableText(1) == null and turn.nullableText(2) == null);
    turn.deinit();
    var message = (try store.conn.row("select body from messages where message_id = 'm-old'", .{})).?;
    try testing.expectEqualStrings("hello", message.text(0));
    message.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    // Never rewound: the client's provider session is kept.
    try testing.expect(try authoritativeProviderThread(arena_state.allocator(), store.conn, "v19-ws", "old", "claude") == .keep);
    // The migration is idempotent.
    try rewind_schema.migrate(store.conn);
}

// ---------------------------------------------------------------------------
// A rewind is authoritative over client state saves (`state.snapshot.replace`)

/// Chat A as the daemon commits it: two committed turns with daemon-minted
/// reply ids and timestamps on every row.
fn seedCommittedTurns(f: *Fixture) !void {
    try seedTwoTurns(f);
    const conn = f.store.conn;
    try conn.execNoArgs("update messages set message_id = 'turn:t1:msg:1' where message_id = 'r1'");
    try conn.execNoArgs("update messages set message_id = 'turn:t2:msg:1' where message_id = 'r2'");
    try conn.execNoArgs("update messages set created_at_ms = 1000 + sort_index * 10, updated_at_ms = 1001 + sort_index * 10");
    try conn.execNoArgs("update chat_turns set committed_store_revision = 1");
}

/// Every row of chat A with its id and timestamps, in order.
fn rowDump(f: *Fixture, arena: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rows = try f.store.conn.rows(
        "select sort_index, coalesce(message_id, '-'), body, coalesce(created_at_ms, -1), coalesce(updated_at_ms, -1) from messages where thread_id = ?1 order by sort_index",
        .{f.thread_row},
    );
    defer rows.deinit();
    while (rows.next()) |row| try out.print(arena, "{d}:{s}:{s}:{d}:{d}|", .{ row.int(0), row.text(1), row.text(2), row.int(3), row.int(4) });
    if (rows.err) |err| return err;
    return out.items;
}

fn storedRow(id: []const u8, role: []const u8, body: []const u8, sort_index: i64) store_protocol.Message {
    return .{
        .message_id = id,
        .role = role,
        .author = if (std.mem.eql(u8, role, "user")) "You" else "Claude",
        .body = body,
        .created_at_ms = 1000 + sort_index * 10,
        .updated_at_ms = 1001 + sort_index * 10,
    };
}

/// The transcript a client loaded before the rewind.
const pre_rewind_rows = [_]store_protocol.Message{
    storedRow("m1", "user", "first prompt", 0),
    storedRow("turn:t1:msg:1", "assistant", "first reply", 1),
    storedRow("m2", "user", "second prompt", 2),
    storedRow("turn:t2:msg:1", "assistant", "second reply", 3),
};

/// A client state save built from an old view of chat A, sent under the
/// current store revision (the guard a stale GUI projection still passes).
fn staleSave(
    f: *Fixture,
    key: []const u8,
    offset: usize,
    rows: []const store_protocol.Message,
    provider_thread_id: ?[]const u8,
    with_other_chat: bool,
) !void {
    const revision = try f.store.storeRevision();
    const threads = [_]store_protocol.Thread{
        .{ .local_thread_id = "chat-a", .title = "Chat A", .provider = "claude", .provider_thread_id = provider_thread_id, .message_offset = offset, .messages = rows },
        .{ .local_thread_id = "chat-b", .title = "Chat B", .provider = "claude" },
    };
    const workspaces = [_]store_protocol.Workspace{.{
        .workspace_id = "ws",
        .label = "ws",
        .path = f.repo.root,
        .threads = if (with_other_chat) threads[0..] else threads[0..1],
    }};
    _ = try f.store.applyMutation(.{ .snapshot_replace = .{
        .mutation = .{ .request_key = key, .expected_store_revision = revision, .client_id = "stale-client" },
        .snapshot = .{ .store_revision = revision, .workspaces = &workspaces },
    } });
}

fn applyConversationRewind(f: *Fixture, env: *Env, plans: *Plans, arena: std.mem.Allocator) !ApplyOutcome {
    const outcome = try preview(env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m2" });
    try plans.put(outcome.plan, env.now_ms);
    const plan = plans.acquire(outcome.result.plan_id, env.now_ms).?;
    defer plans.release(plan);
    return apply(env, plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = outcome.result.plan_id,
        .conversation = true,
        .files = try allFiles(f, arena, outcome.result),
    });
}

fn racingSaveHook(ctx: *anyopaque) void {
    const self: *Fixture = @ptrCast(@alignCast(ctx));
    const rows = self.racing_save orelse return;
    staleSave(self, "racing-save", 0, rows, "session-1", true) catch |err| {
        self.racing_error = err;
    };
}

test "turn_rewind stale client saves cannot undo a rewind's cut, note or session, and Undo restores exactly" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    try seedCommittedTurns(f);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try rowDump(f, arena);

    var env = f.env();
    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    var applied = try applyConversationRewind(f, &env, &plans, arena);
    defer applied.deinit();
    const cut = try rowDump(f, arena);
    try testing.expect(std.mem.startsWith(u8, cut, "0:m1:first prompt:1000:1001|1:turn:t1:msg:1:first reply:1010:1011|2:rewind-"));
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, cut, "|"));
    const note_id = try std.fmt.allocPrint(arena, "{s}:note", .{applied.rewind_id});
    const note: store_protocol.Message = .{ .message_id = note_id, .role = "system", .author = NOTE_AUTHOR, .body = "Rewound 1 turn \u{00B7} restored 3 files \u{00B7} 1 kept (changed since)", .created_at_ms = 5000, .updated_at_ms = 5000 };

    // The pre-rewind transcript, full, with every other chat.
    try staleSave(f, "stale-full", 0, &pre_rewind_rows, "session-1", true);
    try testing.expectEqualStrings(cut, try rowDump(f, arena));
    try testing.expectEqualStrings("session-2", (try f.providerThread(arena)).?);
    // The rewound rows without ids or timestamps, this chat only.
    const anonymous = [_]store_protocol.Message{
        pre_rewind_rows[0],
        pre_rewind_rows[1],
        .{ .role = "user", .author = "You", .body = "second prompt" },
        .{ .role = "assistant", .author = "Claude", .body = "second reply" },
    };
    try staleSave(f, "stale-anonymous", 0, &anonymous, "session-1", false);
    try testing.expectEqualStrings(cut, try rowDump(f, arena));
    // A bounded tail that starts at the rewound message.
    try staleSave(f, "stale-tail", 2, pre_rewind_rows[2..], "session-1", true);
    try testing.expectEqualStrings(cut, try rowDump(f, arena));
    // The GUI's own merge of the refresh: the note in the prompt's place,
    // the later rewound rows kept after it, and a new row past the cut.
    const merged = [_]store_protocol.Message{
        pre_rewind_rows[0],
        pre_rewind_rows[1],
        note,
        pre_rewind_rows[3],
        .{ .message_id = "gui-local-1", .role = "system", .author = "Verde", .body = "added after the rewind" },
    };
    try staleSave(f, "stale-merged", 0, &merged, "session-1", true);
    try testing.expectEqualStrings(cut, try rowDump(f, arena));
    // A save that does not carry the note keeps it where it is.
    try staleSave(f, "stale-no-note", 0, pre_rewind_rows[0..2], "session-1", true);
    try testing.expectEqualStrings(cut, try rowDump(f, arena));
    try testing.expectEqualStrings("session-2", (try f.providerThread(arena)).?);

    // Undo: exactly the pre-rewind transcript (ids, order, timestamps).
    var undone = try undo(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .rewind_id = applied.rewind_id });
    defer undone.deinit();
    try testing.expectEqualStrings(before, try rowDump(f, arena));
    try testing.expectEqualStrings("session-1", (try f.providerThread(arena)).?);

    // Stale saves after the undo: the cut view neither re-cuts nor brings
    // the note back, and the full view duplicates nothing.
    const cut_view = [_]store_protocol.Message{ pre_rewind_rows[0], pre_rewind_rows[1], note };
    try staleSave(f, "after-undo-cut", 0, &cut_view, "session-2", true);
    try testing.expectEqualStrings(before, try rowDump(f, arena));
    try testing.expectEqualStrings("session-1", (try f.providerThread(arena)).?);
    try staleSave(f, "after-undo-full", 0, &pre_rewind_rows, "session-1", true);
    try testing.expectEqualStrings(before, try rowDump(f, arena));
}

test "turn_rewind a client save racing the apply leaves the planned cut and an undoable rewind" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    try seedCommittedTurns(f);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try rowDump(f, arena);

    // The racing save drops the first reply and adds a row of its own.
    const racing = [_]store_protocol.Message{
        pre_rewind_rows[0],
        pre_rewind_rows[2],
        pre_rewind_rows[3],
        .{ .message_id = "gui-local-2", .role = "system", .author = "Verde", .body = "racing row" },
    };
    f.racing_save = &racing;
    var env = f.env();
    env.before_transcript_commit = racingSaveHook;
    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    var applied = try applyConversationRewind(f, &env, &plans, arena);
    defer applied.deinit();
    if (f.racing_error) |err| return err;
    const cut = try rowDump(f, arena);
    try testing.expect(std.mem.startsWith(u8, cut, "0:m1:first prompt:1000:1001|1:turn:t1:msg:1:first reply:1010:1011|2:rewind-"));
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, cut, "|"));
    var moved = (try f.store.conn.row("select group_concat(message_id, ',') from (select message_id from rewound_messages order by sort_index)", .{})).?;
    try testing.expectEqualStrings("m2,turn:t2:msg:1", moved.text(0));
    moved.deinit();
    try testing.expectEqualStrings("session-2", (try f.providerThread(arena)).?);

    var undone = try undo(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .rewind_id = applied.rewind_id });
    defer undone.deinit();
    try testing.expectEqualStrings(before, try rowDump(f, arena));
}

test "turn_rewind a chat whose rewound rows were already written back stays as it is" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    try seedCommittedTurns(f);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = f.env();
    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    var applied = try applyConversationRewind(f, &env, &plans, arena);
    defer applied.deinit();
    // What an older daemon let a stale save do: the rewound reply back
    // after the note, without timestamps; then the next turn closed Undo.
    try f.store.conn.exec(
        "insert into messages (thread_id, sort_index, role, author, body, message_id) values (?1, 3, 1, 'Claude', 'second reply', 'turn:t2:msg:1')",
        .{f.thread_row},
    );
    try testing.expectError(error.Conflict, undo(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .rewind_id = applied.rewind_id }));
    try closeUndoWindow(f.store.conn, "ws", "chat-a", 6000);
    const damaged = try rowDump(f, arena);

    // Saves carrying the damaged view, or omitting the resurrected row,
    // change nothing and fail nothing.
    var note_row = (try f.store.conn.row("select message_id, body from messages where thread_id = ?1 and sort_index = 2", .{f.thread_row})).?;
    const note: store_protocol.Message = .{ .message_id = try arena.dupe(u8, note_row.text(0)), .role = "system", .author = NOTE_AUTHOR, .body = try arena.dupe(u8, note_row.text(1)), .created_at_ms = 5000, .updated_at_ms = 5000 };
    note_row.deinit();
    const resurrected: store_protocol.Message = .{ .message_id = "turn:t2:msg:1", .role = "assistant", .author = "Claude", .body = "second reply" };
    const view = [_]store_protocol.Message{ pre_rewind_rows[0], pre_rewind_rows[1], note, resurrected };
    try staleSave(f, "damaged-full", 0, &view, "session-2", true);
    try testing.expectEqualStrings(damaged, try rowDump(f, arena));
    try staleSave(f, "damaged-short", 0, view[0..3], "session-2", true);
    try testing.expectEqualStrings(damaged, try rowDump(f, arena));
    try testing.expectError(error.UndoUnavailable, undo(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .rewind_id = applied.rewind_id }));
}

test "turn_rewind a files-only rewind that restores nothing records nothing, and undo names unknown rewinds" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    try seedTwoTurns(f);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const before = try f.bodies(arena);
    var env = f.env();
    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const first = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m2" });
    try plans.put(first.plan, env.now_ms);

    // Only a file that is not restorable: nothing to write at all.
    var refused = try apply(&env, first.plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = first.result.plan_id,
        .conversation = false,
        .files = &.{.{ .root = f.repo.root, .path = "b.txt" }},
    });
    defer refused.deinit();
    try testing.expect(refused.noop);
    try testing.expectEqualStrings("", refused.rewind_id);
    try testing.expectEqual(@as(usize, 1), refused.skipped.len);
    var count = (try f.store.conn.row("select count(*) from chat_rewinds", .{})).?;
    try testing.expectEqual(@as(i64, 0), count.int(0));
    count.deinit();

    // Every ticked file changed after the preview: no rewind row, no note,
    // and the store revision is untouched.
    const revision = try f.store.storeRevision();
    try f.repo.write("a.txt", "edited after preview\n");
    var changed = try apply(&env, first.plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = first.result.plan_id,
        .conversation = false,
        .files = &.{.{ .root = f.repo.root, .path = "a.txt" }},
    });
    defer changed.deinit();
    try testing.expect(changed.noop);
    try testing.expectEqual(revision, changed.store_revision);
    try testing.expectEqualStrings(before, try f.bodies(arena));
    count = (try f.store.conn.row("select count(*) from chat_rewinds where state in ('applying', 'applied')", .{})).?;
    try testing.expectEqual(@as(i64, 0), count.int(0));
    count.deinit();

    try testing.expectError(error.UnknownRewind, undo(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .rewind_id = "rewind-0-none" }));
}

/// Make git run through a shell script that first tries `rule` (a `case`
/// branch over the whole command line) and passes everything else on.
fn fakeGit(f: *Fixture, arena: std.mem.Allocator, rule: []const u8) !void {
    git_changes.test_git = .{};
    var real = try git_changes.Git.init(arena);
    defer real.deinit();
    const path = try std.fs.path.join(arena, &.{ f.repo.store_root, "fake-git" });
    std.Io.Dir.cwd().deleteFile(testing.io, path) catch {};
    const script = try std.fmt.allocPrint(arena, "#!/bin/sh\ncase \" $* \" in {s} ;; esac\nexec '{s}' \"$@\"\n", .{ rule, real.executable });
    try checkpoint_store.writeSynced(testing.io, path, script, 0o755);
    git_changes.test_git = .{ .executable = path, .slow_command = "ls-tree", .slow_timeout_ms = 200 };
}

/// One turn in a repository with `a.txt`, `b.txt` and `keep.txt`: edits
/// `a.txt`, commits an edit of `b.txt`, creates `new.txt`. The fake git, if
/// any, is gone once the turn's own work is done when `only_at_start`.
const OneTurn = struct {
    only_at_start: bool = false,

    pub fn apply(self: @This(), r: *turn_checkpoints.TestRepo) !void {
        const fake = git_changes.test_git;
        git_changes.test_git = .{};
        try r.write("a.txt", "a1\n");
        try r.write("b.txt", "b1\n");
        _ = try r.git(&.{ "add", "b.txt" });
        _ = try r.git(&.{ "commit", "-q", "-m", "turn" });
        try r.write("new.txt", "made by the chat\n");
        if (!self.only_at_start) git_changes.test_git = fake;
    }

    fn seed(f: *Fixture) !void {
        try f.repo.write("a.txt", "a0\n");
        try f.repo.write("b.txt", "b0\n");
        try f.repo.write("keep.txt", "never touched\n");
        try f.repo.commitAll("base");
        try f.addMessage(0, 0, "m1", "prompt");
        try f.addTurn("t1", "chat-a", "m1", 100, "uuid-1");
    }
};

/// Preview going back to the first message, then apply every listed file.
fn rewindAll(f: *Fixture, arena: std.mem.Allocator, plans: *Plans) !protocol.PreviewResult {
    return rewindFiles(f, arena, plans, false);
}

fn rewindFiles(f: *Fixture, arena: std.mem.Allocator, plans: *Plans, only_ticked: bool) !protocol.PreviewResult {
    var env = f.env();
    const outcome = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m1" });
    try plans.put(outcome.plan, env.now_ms);
    var chosen: std.ArrayList(protocol.ApplyFile) = .empty;
    for (outcome.result.files) |file| {
        if (file.default_selected or !only_ticked) try chosen.append(arena, .{ .root = f.repo.root, .path = file.path });
    }
    var applied = try apply(&env, outcome.plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = outcome.result.plan_id,
        .conversation = false,
        .files = chosen.items,
    });
    applied.deinit();
    return outcome.result;
}

fn expectNotOffered(result: protocol.PreviewResult, path: []const u8) !void {
    const file = previewFile(result, path) orelse return error.TestFileNotListed;
    try testing.expectEqual(protocol.FileStatus.unrestorable, file.status);
    try testing.expect(!file.selectable and !file.default_selected);
    try testing.expect(file.reason.len != 0);
}

/// Save a turn's checkpoint while git's file lookup breaks as `rule` says,
/// then go back: no file may be lost.
fn expectFilesKept(rule: []const u8) !void {
    defer git_changes.test_git = .{};
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try OneTurn.seed(f);
    try fakeGit(f, arena, rule);
    try f.turn("t1", "chat-a", OneTurn{});
    git_changes.test_git = .{};

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const result = try rewindAll(f, arena, &plans);
    try testing.expectEqualStrings("a1\n", try f.repo.read("a.txt"));
    try testing.expectEqualStrings("b1\n", try f.repo.read("b.txt"));
    try testing.expectEqualStrings("made by the chat\n", try f.repo.read("new.txt"));
    try expectNotOffered(result, "a.txt");
    try expectNotOffered(result, "b.txt");
    try expectNotOffered(result, "new.txt");
}

test "turn_rewind keeps files whose lookup in git failed while the checkpoint was saved" {
    try expectFilesKept("*' ls-tree '*) exit 128");
}

test "turn_rewind keeps files whose lookup in git timed out while the checkpoint was saved" {
    try expectFilesKept("*' ls-tree '*) exec sleep 20");
}

test "turn_rewind keeps every file when the last commit could not be read at the start of the turn" {
    defer git_changes.test_git = .{};
    for ([_][]const u8{ "*'HEAD^{commit}'*) exit 1", "*'HEAD^{commit}'*) kill -9 $$" }) |rule| {
        const f = (try Fixture.init()) orelse return error.SkipZigTest;
        defer f.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try OneTurn.seed(f);
        try fakeGit(f, arena, rule);
        try f.turn("t1", "chat-a", OneTurn{ .only_at_start = true });

        var plans = Plans.init(testing.allocator);
        defer plans.deinit();
        const result = try rewindAll(f, arena, &plans);
        try testing.expectEqualStrings("a1\n", try f.repo.read("a.txt"));
        try testing.expectEqualStrings("b1\n", try f.repo.read("b.txt"));
        try testing.expectEqualStrings("never touched\n", try f.repo.read("keep.txt"));
        try testing.expectEqualStrings("made by the chat\n", try f.repo.read("new.txt"));
        try expectNotOffered(result, "a.txt");
        try expectNotOffered(result, "new.txt");
        // Not every file of the repository counts as changed by the turn.
        try testing.expect(previewFile(result, "keep.txt") == null);
    }
}

/// A saved turn whose records claim `a.txt` and `b.txt` did not exist before,
/// as versions wrote that read a failed lookup that way.
fn seedWrongRecords(f: *Fixture) !void {
    try OneTurn.seed(f);
    try f.turn("t1", "chat-a", OneTurn{});
    try f.store.conn.exec("update chat_turn_checkpoints set before_kind = 0, before_oid = null, before_mode = 0 where path in ('a.txt', 'b.txt')", .{});
}

fn expectOfferedUnticked(result: protocol.PreviewResult, path: []const u8) !void {
    const file = previewFile(result, path) orelse return error.TestFileNotListed;
    try testing.expectEqual(protocol.FileStatus.restore, file.status);
    try testing.expect(file.selectable and !file.default_selected);
    try testing.expect(file.reason.len != 0);
}

/// Git can't say what was there before. Where letter case matters the file is
/// offered unticked; elsewhere it could be a renamed one and is not offered.
fn expectNotSure(f: *Fixture, result: protocol.PreviewResult, path: []const u8) !void {
    try f.repo.write(".git/CaseProbe", "");
    if (f.repo.exists(".git/caseprobe")) return expectNotOffered(result, path);
    try expectOfferedUnticked(result, path);
}

test "turn_rewind does not delete a file an old record wrongly calls new" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try seedWrongRecords(f);

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const result = try rewindAll(f, arena, &plans);
    try testing.expectEqualStrings("a1\n", try f.repo.read("a.txt"));
    try testing.expectEqualStrings("b1\n", try f.repo.read("b.txt"));
    try expectNotOffered(result, "a.txt");
    try expectNotOffered(result, "b.txt");
    // The file the turn really created is still ticked and removed.
    const created = previewFile(result, "new.txt").?;
    try testing.expectEqual(protocol.FileAction.delete, created.action);
    try testing.expect(created.selectable and created.default_selected);
    try testing.expect(!f.repo.exists("new.txt"));
}

test "turn_rewind offers deletions unticked when the commit the turn started from is missing" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    try seedWrongRecords(f);
    try f.store.conn.exec("update chat_turn_checkpoints set base_head = '1111111111111111111111111111111111111111'", .{});
    var env = f.env();
    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const outcome = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m1" });
    try plans.put(outcome.plan, env.now_ms);
    for ([_][]const u8{ "a.txt", "b.txt", "new.txt" }) |path| try expectNotSure(f, outcome.result, path);
}

test "turn_rewind offers deletions unticked when git hangs during the preview" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    defer git_changes.test_git = .{};
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try seedWrongRecords(f);
    try fakeGit(f, arena_state.allocator(), "*' ls-tree '*) exec sleep 20");
    var env = f.env();
    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const outcome = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m1" });
    try plans.put(outcome.plan, env.now_ms);
    for ([_][]const u8{ "a.txt", "b.txt", "new.txt" }) |path| try expectNotSure(f, outcome.result, path);
}

test "turn_rewind offers a created file unticked in a repository without commits" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try f.repo.write("mine.txt", "the user's file\n");
    try f.addMessage(0, 0, "m1", "prompt");
    try f.addTurn("t1", "chat-a", "m1", 100, "uuid-1");
    const Edit = struct {
        pub fn apply(_: @This(), r: *turn_checkpoints.TestRepo) !void {
            try r.write("mine.txt", "edited by the chat\n");
            try r.write("new.txt", "made by the chat\n");
        }
    };
    try f.turn("t1", "chat-a", Edit{});

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const result = try rewindAll(f, arena, &plans);
    try testing.expect(previewFile(result, "mine.txt").?.default_selected);
    try testing.expectEqualStrings("the user's file\n", try f.repo.read("mine.txt"));
    const created = previewFile(result, "new.txt").?;
    try testing.expect(created.selectable and !created.default_selected);
    try testing.expect(!f.repo.exists("new.txt"));
}

/// A committed `.gitignore` with `rules`, and the turn the tests go back from.
fn seedIgnoring(f: *Fixture, rules: []const u8) !void {
    try f.repo.write(".gitignore", rules);
    try f.repo.commitAll("base");
    try f.addMessage(0, 0, "m1", "prompt");
    try f.addTurn("t1", "chat-a", "m1", 100, "uuid-1");
}

fn deleteRepoDir(r: *turn_checkpoints.TestRepo, path: []const u8) !void {
    try std.Io.Dir.cwd().deleteTree(testing.io, try std.fs.path.join(r.arena_state.allocator(), &.{ r.root, path }));
}

test "turn_rewind keeps a file that was ignored when the turn removed the rule" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try seedIgnoring(f, "*.env\n");
    try f.repo.write("secret.env", "KEY=1\n");
    const Edit = struct {
        pub fn apply(_: @This(), r: *turn_checkpoints.TestRepo) !void {
            try r.write("late.env", "made by the chat\n");
            try r.write("new.txt", "made by the chat\n");
            try r.write(".gitignore", "\n");
        }
    };
    try f.turn("t1", "chat-a", Edit{});

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const result = try rewindAll(f, arena, &plans);
    try testing.expectEqualStrings("KEY=1\n", try f.repo.read("secret.env"));
    try expectNotOffered(result, "secret.env");
    try testing.expectEqualStrings("*.env\n", try f.repo.read(".gitignore"));
    // What the turn made is still ticked and removed, whatever the old rule.
    for ([_][]const u8{ "late.env", "new.txt" }) |path| {
        try testing.expect(previewFile(result, path).?.default_selected);
        try testing.expect(!f.repo.exists(path));
    }
}

test "turn_rewind keeps ignored files the turn committed or a private exclude rule covered" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try seedIgnoring(f, "*.env\n");
    try f.repo.write(".git/info/exclude", "notes.txt\n");
    try f.repo.write("secret.env", "KEY=1\n");
    try f.repo.write("notes.txt", "my notes\n");
    const Edit = struct {
        pub fn apply(_: @This(), r: *turn_checkpoints.TestRepo) !void {
            _ = try r.git(&.{ "add", "-f", "secret.env" });
            _ = try r.git(&.{ "commit", "-q", "-m", "turn" });
            try r.write(".git/info/exclude", "\n");
        }
    };
    try f.turn("t1", "chat-a", Edit{});

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const result = try rewindAll(f, arena, &plans);
    try testing.expectEqualStrings("KEY=1\n", try f.repo.read("secret.env"));
    try testing.expectEqualStrings("my notes\n", try f.repo.read("notes.txt"));
    try expectNotOffered(result, "secret.env");
    try expectNotOffered(result, "notes.txt");
}

test "turn_rewind does not tick files from folders git had not looked into" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r = &f.repo;
    // A submodule, a repository inside an ignored folder, an untracked one.
    for ([_][]const u8{ "sub", "private/nested", "loose" }) |path| {
        try r.write(try std.fmt.allocPrint(arena, "{s}/file.txt", .{path}), "the user's\n");
        _ = try r.git(&.{ "-C", path, "init", "-q", "-b", "main" });
    }
    _ = try r.git(&.{ "-C", "sub", "add", "file.txt" });
    _ = try r.git(&.{ "-C", "sub", "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "sub" });
    try r.write("private/deep/key.txt", "the user's\n");
    try r.write(".gitignore", "private/\n");
    _ = try r.git(&.{ "add", ".gitignore", "sub" });
    _ = try r.git(&.{ "commit", "-q", "-m", "base" });
    try f.addMessage(0, 0, "m1", "prompt");
    try f.addTurn("t1", "chat-a", "m1", 100, "uuid-1");
    const Edit = struct {
        pub fn apply(_: @This(), repo: *turn_checkpoints.TestRepo) !void {
            _ = try repo.git(&.{ "rm", "-q", "--cached", "sub" });
            for ([_][]const u8{ "sub/.git", "private/nested/.git", "loose/.git" }) |path| try deleteRepoDir(repo, path);
            try repo.write(".gitignore", "\n");
            try repo.write("made/new.txt", "made by the chat\n");
        }
    };
    try f.turn("t1", "chat-a", Edit{});

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const result = try rewindFiles(f, arena, &plans, true);
    for ([_][]const u8{ "sub/file.txt", "private/nested/file.txt", "private/deep/key.txt", "loose/file.txt" }) |path| {
        try testing.expectEqualStrings("the user's\n", try r.read(path));
        try expectOfferedUnticked(result, path);
    }
    try testing.expect(!r.exists("made/new.txt"));
}

test "turn_rewind does not tick a created file when git could not list ignored files" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    defer git_changes.test_git = .{};
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try OneTurn.seed(f);
    try fakeGit(f, arena, "*' --ignored'*) exit 128");
    try f.turn("t1", "chat-a", OneTurn{});
    git_changes.test_git = .{};

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const result = try rewindFiles(f, arena, &plans, true);
    try expectOfferedUnticked(result, "new.txt");
    try testing.expect(f.repo.exists("new.txt"));
    // The rest of the turn is tracked as before.
    try testing.expectEqualStrings("a0\n", try f.repo.read("a.txt"));
}

test "turn_rewind does not tick created files of checkpoints saved before ignored files were known" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try OneTurn.seed(f);
    try f.turn("t1", "chat-a", OneTurn{});
    try f.store.conn.exec("update chat_turn_checkpoints set before_mode = 0 where before_kind = 0", .{});

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const result = try rewindFiles(f, arena_state.allocator(), &plans, true);
    try expectOfferedUnticked(result, "new.txt");
    try testing.expect(f.repo.exists("new.txt"));
}

/// Give a file another spelling the way a disk that ignores letter case does
/// it: afterwards both names are the same file. Where case matters, a hard
/// link stands in for that.
fn respell(r: *turn_checkpoints.TestRepo, from: []const u8, to: []const u8) !void {
    const arena = r.arena_state.allocator();
    const cwd = std.Io.Dir.cwd();
    const old = try std.fs.path.join(arena, &.{ r.root, from });
    const new = try std.fs.path.join(arena, &.{ r.root, to });
    const middle = try std.fmt.allocPrint(arena, "{s}.respell", .{old});
    try std.Io.Dir.rename(cwd, old, cwd, middle, testing.io);
    if (std.fs.path.dirname(new)) |folder| try cwd.createDirPath(testing.io, folder);
    try std.Io.Dir.rename(cwd, middle, cwd, new, testing.io);
    if (!r.exists(from)) try std.Io.Dir.hardLink(cwd, new, cwd, old, testing.io, .{});
}

/// `respell` for a tracked file, staged like `git mv`.
fn respellTracked(r: *turn_checkpoints.TestRepo, from: []const u8, to: []const u8) !void {
    _ = try r.git(&.{ "rm", "-q", "--cached", from });
    try respell(r, from, to);
    _ = try r.git(&.{ "add", to });
}

fn seedRespelling(f: *Fixture) !void {
    try f.addMessage(0, 0, "m1", "prompt");
    try f.addTurn("t1", "chat-a", "m1", 100, "uuid-1");
}

test "turn_rewind keeps a tracked file a turn renamed only by letter case" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try f.repo.write("Foo.txt", "content\n");
    try f.repo.write("Dir/a.txt", "in a folder\n");
    try f.repo.write("\u{00C4}.txt", "not ascii\n");
    try f.repo.commitAll("base");
    try seedRespelling(f);
    const Edit = struct {
        pub fn apply(_: @This(), r: *turn_checkpoints.TestRepo) !void {
            try respellTracked(r, "Foo.txt", "foo.txt");
            try respellTracked(r, "\u{00C4}.txt", "\u{00E4}.txt");
            try respellTracked(r, "Dir/a.txt", "dir/a.txt");
            try r.write("new.txt", "made by the chat\n");
        }
    };
    try f.turn("t1", "chat-a", Edit{});

    // A record saved before ignored files were known goes the same way.
    for ([_]bool{ false, true }) |old_record| {
        if (old_record) try f.store.conn.exec("update chat_turn_checkpoints set before_mode = 0 where before_kind = 0", .{});
        var plans = Plans.init(testing.allocator);
        defer plans.deinit();
        const result = try rewindAll(f, arena, &plans);
        for ([_][]const u8{ "foo.txt", "\u{00E4}.txt", "dir/a.txt" }, [_][]const u8{ "content\n", "not ascii\n", "in a folder\n" }) |path, content| {
            try testing.expectEqualStrings(content, try f.repo.read(path));
            try expectNotOffered(result, path);
        }
        // What the turn made goes, on a disk of either kind.
        try testing.expect(!f.repo.exists("new.txt"));
        try f.repo.write("new.txt", "made by the chat\n");
    }
}

test "turn_rewind keeps an untracked file a turn renamed only by letter case" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try f.repo.write(".gitignore", "Secret.*\n");
    try f.repo.commitAll("base");
    try f.repo.write("Notes.txt", "the user's\n");
    try f.repo.write("Secret.env", "KEY=1\n");
    try seedRespelling(f);
    const Edit = struct {
        pub fn apply(_: @This(), r: *turn_checkpoints.TestRepo) !void {
            try respell(r, "Notes.txt", "notes.txt");
            try respell(r, "Secret.env", "secret.env");
            try r.write(".gitignore", "\n");
        }
    };
    try f.turn("t1", "chat-a", Edit{});

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const result = try rewindAll(f, arena, &plans);
    try testing.expectEqualStrings("the user's\n", try f.repo.read("notes.txt"));
    try testing.expectEqualStrings("KEY=1\n", try f.repo.read("secret.env"));
    try expectNotOffered(result, "notes.txt");
    try expectNotOffered(result, "secret.env");
}

test "turn_rewind restores the content of a file a turn edited and renamed by letter case" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The new name sorts first, so its deletion would come before the restore.
    try f.repo.write("foo.txt", "v0\n");
    try f.repo.commitAll("base");
    try seedRespelling(f);
    const Edit = struct {
        pub fn apply(_: @This(), r: *turn_checkpoints.TestRepo) !void {
            try r.write("foo.txt", "v1\n");
            try respellTracked(r, "foo.txt", "Foo.txt");
        }
    };
    try f.turn("t1", "chat-a", Edit{});

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    _ = try rewindAll(f, arena, &plans);
    try testing.expectEqualStrings("v0\n", try f.repo.read("foo.txt"));
}

test "turn_rewind checks for another spelling again when it deletes" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try f.repo.write("gone.txt", "deleted by the chat\n");
    try f.repo.commitAll("base");
    try seedRespelling(f);
    const Edit = struct {
        pub fn apply(_: @This(), r: *turn_checkpoints.TestRepo) !void {
            try r.remove("gone.txt");
            try r.write("new.txt", "made by the chat\n");
        }
    };
    try f.turn("t1", "chat-a", Edit{});

    var env = f.env();
    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const outcome = try preview(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .message_id = "m1" });
    try plans.put(outcome.plan, env.now_ms);
    try testing.expect(previewFile(outcome.result, "new.txt").?.default_selected);
    // The user renames the file while the preview is open.
    try respell(&f.repo, "new.txt", "New.txt");
    var applied = try apply(&env, outcome.plan, .{
        .workspace_id = "ws",
        .local_thread_id = "chat-a",
        .plan_id = outcome.result.plan_id,
        .conversation = false,
        .files = try allFiles(f, arena, outcome.result),
    });
    defer applied.deinit();
    try testing.expectEqualStrings("made by the chat\n", try f.repo.read("new.txt"));
    try testing.expectEqual(@as(usize, 1), applied.skipped.len);

    // Undo would delete the file the rewind put back, now renamed.
    try testing.expectEqualStrings("deleted by the chat\n", try f.repo.read("gone.txt"));
    try respell(&f.repo, "gone.txt", "Gone.txt");
    var undone = try undo(&env, .{ .workspace_id = "ws", .local_thread_id = "chat-a", .rewind_id = applied.rewind_id });
    defer undone.deinit();
    try testing.expectEqualStrings("deleted by the chat\n", try f.repo.read("gone.txt"));
    try testing.expectEqual(@as(usize, 1), undone.kept.len);
}

test "turn_rewind treats names that differ by letter case as two files where they are" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try f.repo.write("Foo.txt", "content\n");
    try f.repo.write("Both.txt", "the user's\n");
    if (f.repo.exists("foo.txt")) return error.SkipZigTest;
    try f.repo.commitAll("base");
    try seedRespelling(f);
    const Edit = struct {
        pub fn apply(_: @This(), r: *turn_checkpoints.TestRepo) !void {
            _ = try r.git(&.{ "mv", "Foo.txt", "foo.txt" });
            try r.write("both.txt", "made by the chat\n");
        }
    };
    try f.turn("t1", "chat-a", Edit{});

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const result = try rewindFiles(f, arena, &plans, true);
    try testing.expect(previewFile(result, "foo.txt").?.default_selected);
    try testing.expect(!f.repo.exists("foo.txt") and !f.repo.exists("both.txt"));
    try testing.expectEqualStrings("content\n", try f.repo.read("Foo.txt"));
    try testing.expectEqualStrings("the user's\n", try f.repo.read("Both.txt"));
}

test "turn_rewind does not delete when git can't list the names a file could share" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    defer git_changes.test_git = .{};
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try f.repo.write("a.txt", "a\n");
    try f.repo.commitAll("base");
    try seedRespelling(f);
    const Edit = struct {
        pub fn apply(_: @This(), r: *turn_checkpoints.TestRepo) !void {
            try r.write("new.txt", "made by the chat\n");
            // A second name somewhere: the file could be one that must stay.
            const cwd = std.Io.Dir.cwd();
            const new = try std.fs.path.join(r.arena_state.allocator(), &.{ r.root, "new.txt" });
            const outside = try std.fs.path.join(r.arena_state.allocator(), &.{ r.store_root, "other-name" });
            try std.Io.Dir.hardLink(cwd, new, cwd, outside, testing.io, .{});
        }
    };
    try f.turn("t1", "chat-a", Edit{});
    try fakeGit(f, arena, "*' --name-only '*) exit 128");

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const unsure = try rewindAll(f, arena, &plans);
    try expectNotOffered(unsure, "new.txt");
    try testing.expect(f.repo.exists("new.txt"));
    // Once git answers, a second name elsewhere is no reason to keep it.
    git_changes.test_git = .{};
    const sure = try rewindAll(f, arena, &plans);
    try testing.expect(previewFile(sure, "new.txt").?.default_selected);
    try testing.expect(!f.repo.exists("new.txt"));
}

test "turn_rewind keeps a file after a real git mv on a disk that ignores letter case" {
    const f = (try Fixture.init()) orelse return error.SkipZigTest;
    defer f.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try f.repo.write("Foo.txt", "content\n");
    if (!f.repo.exists("foo.txt")) return error.SkipZigTest;
    try f.repo.write("Dir/a.txt", "in a folder\n");
    try f.repo.commitAll("base");
    try seedRespelling(f);
    const Edit = struct {
        pub fn apply(_: @This(), r: *turn_checkpoints.TestRepo) !void {
            _ = try r.git(&.{ "mv", "Foo.txt", "foo.txt" });
            _ = try r.git(&.{ "mv", "Dir/a.txt", "dir/A.txt" });
            _ = try r.git(&.{ "commit", "-q", "-m", "turn" });
            try r.write("new.txt", "made by the chat\n");
        }
    };
    try f.turn("t1", "chat-a", Edit{});

    var plans = Plans.init(testing.allocator);
    defer plans.deinit();
    const result = try rewindAll(f, arena, &plans);
    try testing.expectEqualStrings("content\n", try f.repo.read("foo.txt"));
    try testing.expectEqualStrings("in a folder\n", try f.repo.read("Dir/a.txt"));
    try expectNotOffered(result, "foo.txt");
    try testing.expect(previewFile(result, "new.txt").?.default_selected);
    try testing.expect(!f.repo.exists("new.txt"));
}
