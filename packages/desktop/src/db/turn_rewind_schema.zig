//! Additive turn-rewind persistence (see daemon/turn_rewind.zig).
//!
//! - `chat_turn_checkpoints`: per turn, per changed file, the before/after
//!   copies (blob ids in the daemon's private `checkpoints.git`) and the
//!   attribution decided when the turn ended.
//! - `chat_rewinds`: one row per rewind. `undo_json` lists every file the
//!   rewind is about to write with the copy it replaces; it is committed
//!   before the first file is touched (state `applying`).
//! - `rewound_messages`: transcript rows a rewind moved out of `messages`,
//!   kept for Undo until the chat's next turn.
//! - `chat_turns.provider_turn_ref` (Claude: the uuid Verde gave the prompt),
//!   `rewound_by`, and `checkpoint_state` (null: none yet, `captured`,
//!   `none`, `expired`).

const std = @import("std");
const zqlite = @import("zqlite");

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists chat_turn_checkpoints (
    \\    turn_id text not null,
    \\    workspace_id text not null,
    \\    local_thread_id text not null,
    \\    repo_root text not null,
    \\    path text not null,
    \\    base_head text,
    \\    before_kind integer not null check (before_kind in (0, 1, 2)),
    \\    before_oid text,
    \\    before_mode integer not null default 0,
    \\    after_kind integer not null check (after_kind in (0, 1, 2)),
    \\    after_oid text,
    \\    after_mode integer not null default 0,
    \\    attribution integer not null check (attribution in (0, 1, 2, 3)),
    \\    unrestorable_reason text,
    \\    captured_at_ms integer not null,
    \\    primary key (turn_id, repo_root, path)
    \\);
    \\create index if not exists chat_turn_checkpoints_path_idx
    \\    on chat_turn_checkpoints(repo_root, path);
    \\create index if not exists chat_turn_checkpoints_thread_idx
    \\    on chat_turn_checkpoints(workspace_id, local_thread_id, captured_at_ms);
    \\create table if not exists chat_rewinds (
    \\    rewind_id text primary key,
    \\    workspace_id text not null,
    \\    local_thread_id text not null,
    \\    target_turn_id text not null,
    \\    target_message_id text not null,
    \\    target_sort_index integer not null,
    \\    created_at_ms integer not null,
    \\    updated_at_ms integer not null,
    \\    state text not null check (state in ('applying', 'applied', 'undone', 'failed', 'expired')),
    \\    conversation integer not null default 0 check (conversation in (0, 1)),
    \\    prior_provider_thread_id text,
    \\    new_provider_thread_id text,
    \\    note_message_id text,
    \\    undo_json text not null
    \\);
    \\create index if not exists chat_rewinds_thread_idx
    \\    on chat_rewinds(workspace_id, local_thread_id, created_at_ms);
    \\create index if not exists chat_rewinds_state_idx on chat_rewinds(state);
    \\create table if not exists rewound_messages (
    \\    rewind_id text not null references chat_rewinds(rewind_id) on delete cascade,
    \\    thread_id integer not null references threads(id) on delete cascade,
    \\    sort_index integer not null,
    \\    role integer not null,
    \\    author text not null,
    \\    body text not null,
    \\    image_path text,
    \\    image_mime text,
    \\    image_byte_size integer,
    \\    extra_images_json text,
    \\    tool_call_id text,
    \\    tool_call_kind integer,
    \\    tool_call_status integer,
    \\    message_id text,
    \\    created_at_ms integer,
    \\    updated_at_ms integer,
    \\    primary key (rewind_id, sort_index)
    \\);
;

/// Apply the turn-rewind schema. Idempotent.
pub fn migrate(conn: zqlite.Conn) !void {
    try ensureColumn(conn, "chat_turns", "provider_turn_ref", "alter table chat_turns add column provider_turn_ref text");
    try ensureColumn(conn, "chat_turns", "rewound_by", "alter table chat_turns add column rewound_by text");
    try ensureColumn(
        conn,
        "chat_turns",
        "checkpoint_state",
        "alter table chat_turns add column checkpoint_state text check (checkpoint_state is null or checkpoint_state in ('captured', 'none', 'expired'))",
    );
    try conn.execNoArgs(SCHEMA_SQL);
}

fn ensureColumn(conn: zqlite.Conn, table_name: []const u8, column_name: []const u8, alter_sql: [*:0]const u8) !void {
    var pragma_buf: [128]u8 = undefined;
    const pragma_sql = try std.fmt.bufPrint(&pragma_buf, "pragma table_info({s})", .{table_name});
    var rows = try conn.rows(pragma_sql, .{});
    defer rows.deinit();
    while (rows.next()) |row| {
        if (std.mem.eql(u8, row.text(1), column_name)) return;
    }
    if (rows.err) |err| return err;
    try conn.execNoArgs(alter_sql);
}
