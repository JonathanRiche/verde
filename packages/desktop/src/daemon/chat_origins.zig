//! Who is behind a chat, all the way up: its proven starter
//! (chat_starters.zig), that one's starter, and so on to a companion, a chat a
//! person opened, or `unproven`. Nothing uses it yet, so users see no change.
//!
//! Only what the daemon saw for itself counts. A chat nobody is recorded to
//! have started is `unproven`, never "a person's": an older app, a schedule and
//! an agent without a key all leave exactly that. Nothing calls
//! `recordPersonOpened` yet, so no chat is a person's today.
//!
//! A break in the chain (a starter that was deleted, a loop, too many steps)
//! makes the top `unproven`. The chain never closes over the gap, so whoever
//! stands above it is lost rather than replaced by somebody nearer. That holds for a
//! chat an older Verde moved too: it leaves the starter behind under the old
//! workspace, which is how `movedChatsLeaveNote` can tell. What nothing tells
//! is a chat opened while an older Verde ran: it has no record, like one the
//! person opened, and ends as `no_record`.
//!
//! Proven links are kept apart. They say which chat really linked a chat it did
//! not start, and end with the link. They never make it a starter, and
//! approval_policy.zig does not look at them.
//!
//! Side ledgers like `chat_starters`: no schema version bump, ignored by older
//! daemons, which still run the triggers and so still end links here.

const std = @import("std");
const zqlite = @import("zqlite");
const chat_starters = @import("chat_starters.zig");
const companions = @import("companions.zig");
const connection_approvals = @import("connection_approvals.zig");

const Allocator = std.mem.Allocator;
pub const Chat = chat_starters.Chat;

/// Starters above one chat. Agents open chats a few levels deep at most.
pub const MAX_DEPTH: usize = 16;

const TABLES_SQL: [:0]const u8 =
    \\create table if not exists chat_lost_starters (
    \\ workspace_id text not null,
    \\ local_thread_id text not null,
    \\ starter_companion_id text,
    \\ primary key(workspace_id, local_thread_id)
    \\);
    \\create table if not exists chat_person_opened (
    \\ workspace_id text not null,
    \\ local_thread_id text not null,
    \\ opened_at_ms integer not null,
    \\ primary key(workspace_id, local_thread_id)
    \\);
    \\create table if not exists chat_initiations (
    \\ workspace_id text not null,
    \\ local_thread_id text not null,
    \\ origin text not null,
    \\ recorded_at_ms integer not null,
    \\ primary key(workspace_id, local_thread_id)
    \\);
    \\create table if not exists companion_conversations (
    \\ workspace_id text not null,
    \\ local_thread_id text not null,
    \\ companion_id text not null,
    \\ primary key(workspace_id, local_thread_id)
    \\);
    \\create table if not exists chat_proven_links (
    \\ link_id text primary key,
    \\ workspace_id text not null,
    \\ local_thread_id text not null,
    \\ linker_workspace_id text not null,
    \\ linker_thread_id text not null,
    \\ linker_companion_id text,
    \\ linked_at_ms integer not null
    \\);
    \\create index if not exists chat_proven_links_chat_idx on chat_proven_links(workspace_id, local_thread_id);
;

/// A companion's conversations are all hers, also after the next one began.
/// A proven link ends however its link does.
const TRIGGERS_SQL: [:0]const u8 =
    "create trigger if not exists companion_conversation_first after insert on companions when new.thread_id<>'' " ++
    "begin insert or ignore into companion_conversations values('" ++ companions.HOME_WORKSPACE_ID ++ "',new.thread_id,new.id); end;" ++
    "create trigger if not exists companion_conversation_next after update of thread_id on companions when new.thread_id<>'' " ++
    "begin insert or ignore into companion_conversations values('" ++ companions.HOME_WORKSPACE_ID ++ "',new.thread_id,new.id); end;" ++
    "create trigger if not exists companion_conversation_end after delete on companions " ++
    "begin delete from companion_conversations where companion_id=old.id; end;" ++
    "insert or ignore into companion_conversations select '" ++ companions.HOME_WORKSPACE_ID ++ "',thread_id,id from companions where thread_id<>'';" ++
    "create trigger if not exists chat_proven_link_hidden after update of hidden on chat_links when new.hidden<>0 " ++
    "begin delete from chat_proven_links where link_id=new.link_id; end;" ++
    "create trigger if not exists chat_proven_link_deleted after delete on chat_links " ++
    "begin delete from chat_proven_links where link_id=old.link_id; end;";

/// `chat_starters.initialize` calls this: the two ledgers change together.
pub fn createTables(conn: zqlite.Conn) !void {
    try conn.execNoArgs(TABLES_SQL);
}

/// Call once the companion and link tables exist.
pub fn initialize(conn: zqlite.Conn) !void {
    try createTables(conn);
    try conn.execNoArgs(TRIGGERS_SQL);
    // An older daemon deletes chats without telling the ledgers.
    try chat_starters.forgetDeleted(conn);
}

// ---- the chain --------------------------------------------------------------

/// Why nobody is proven to stand at the top.
pub const Unproven = enum { no_record, starter_gone, companion_gone, loop, too_deep };

pub const Top = union(enum) {
    companion: struct { id: []const u8, name: []const u8 },
    /// The person opened the last chat of the chain themselves.
    person,
    unproven: Unproven,
};

pub const Chain = struct {
    chat: Chat,
    /// Its starter, that one's starter, and so on. What the break of a broken
    /// chain hides is missing at the end.
    starters: []const Chat,
    top: Top,

    /// The companion that owns the chat: she talks in it, or stands at its top.
    pub fn owner(self: Chain) ?[]const u8 {
        return if (self.top == .companion) self.top.companion.id else null;
    }

    /// For `connection_approvals.Ask.starter`.
    pub fn starter(self: Chain) connection_approvals.Starter {
        switch (self.top) {
            .companion => |companion| return .{ .companion = companion.id },
            .person => if (self.starters.len == 0) return .person,
            // Past a break somebody else stands above the last chat we know.
            .unproven => |reason| if (reason != .no_record or self.starters.len == 0) return .unproven,
        }
        const last = self.starters[self.starters.len - 1];
        return .{ .chat = .{ .workspace_id = last.workspace_id, .thread_id = last.thread_id } };
    }

    /// For `connection_approvals.Ask.chain`. At most one companion: nobody is
    /// above her but the person.
    pub fn companionsAlloc(self: Chain, arena: Allocator) ![]const connection_approvals.Link {
        if (self.top != .companion) return &.{};
        return arena.dupe(connection_approvals.Link, &.{.{ .id = self.top.companion.id, .name = self.top.companion.name }});
    }
};

/// Goes up from `chat` to its top. Caller holds the store mutex or a read
/// view. Strings live in `arena`.
pub fn chainOf(conn: zqlite.Conn, arena: Allocator, chat: Chat) !Chain {
    var starters: std.ArrayList(Chat) = .empty;
    const top = try climb(conn, arena, chat, &starters);
    return .{ .chat = chat, .starters = starters.items, .top = top };
}

fn climb(conn: zqlite.Conn, arena: Allocator, chat: Chat, starters: *std.ArrayList(Chat)) !Top {
    var current = chat;
    while (true) {
        if (try companionTalkingIn(conn, arena, current)) |id| return companionTop(conn, arena, id);
        const start = (try chat_starters.starterOf(conn, arena, current)) orelse {
            if (try lostStarter(conn, arena, current)) |lost|
                return if (lost.companion_id) |id| companionTop(conn, arena, id) else .{ .unproven = .starter_gone };
            return if (try personOpened(conn, current)) .person else .{ .unproven = .no_record };
        };
        if (start.starter.eql(chat)) return .{ .unproven = .loop };
        for (starters.items) |seen| if (start.starter.eql(seen)) return .{ .unproven = .loop };
        if (starters.items.len == MAX_DEPTH) return .{ .unproven = .too_deep };
        try starters.append(arena, start.starter);
        // She stays the starter when the conversation it happened in is gone.
        if (start.companion_id) |id| return companionTop(conn, arena, id);
        if (try chat_starters.isNew(conn, start.starter)) return .{ .unproven = .starter_gone };
        current = start.starter;
    }
}

fn companionTop(conn: zqlite.Conn, arena: Allocator, id: []const u8) !Top {
    const companion = (try companions.find(conn, arena, id)) orelse return .{ .unproven = .companion_gone };
    return .{ .companion = .{ .id = companion.id, .name = companion.name } };
}

/// The companion whose conversation, current or earlier, `chat` is.
pub fn companionTalkingIn(conn: zqlite.Conn, arena: Allocator, chat: Chat) !?[]const u8 {
    var row = (try conn.row(
        "select companion_id from companion_conversations where workspace_id=? and local_thread_id=?",
        .{ chat.workspace_id, chat.thread_id },
    )) orelse return null;
    defer row.deinit();
    return try arena.dupe(u8, row.text(0));
}

fn personOpened(conn: zqlite.Conn, chat: Chat) !bool {
    var row = (try conn.row("select 1 from chat_person_opened where workspace_id=? and local_thread_id=?", .{ chat.workspace_id, chat.thread_id })) orelse return false;
    row.deinit();
    return true;
}

const Lost = struct { companion_id: ?[]const u8 };

fn lostStarter(conn: zqlite.Conn, arena: Allocator, chat: Chat) !?Lost {
    var row = (try conn.row(
        "select starter_companion_id from chat_lost_starters where workspace_id=? and local_thread_id=?",
        .{ chat.workspace_id, chat.thread_id },
    )) orelse return null;
    defer row.deinit();
    return .{ .companion_id = if (row.nullableText(0)) |id| try arena.dupe(u8, id) else null };
}

/// Records that the person opened `chat`. Only for a create call that a client
/// says came from the person's own New chat button, that carries no agent's
/// marks, and for a chat `chat_starters.isNew` reported. A chat somebody
/// started stays theirs.
pub fn recordPersonOpened(conn: zqlite.Conn, chat: Chat, now_ms: i64) !void {
    if (chat.workspace_id.len == 0 or chat.thread_id.len == 0) return error.InvalidParams;
    try conn.exec(
        \\insert or ignore into chat_person_opened(workspace_id,local_thread_id,opened_at_ms) select ?1,?2,?3
        \\where not exists(select 1 from chat_starters where workspace_id=?1 and local_thread_id=?2)
        \\ and not exists(select 1 from chat_lost_starters where workspace_id=?1 and local_thread_id=?2)
    , .{ chat.workspace_id, chat.thread_id, now_ms });
}

/// Records the durable initiation origin of `chat` once (first write wins).
/// `origin` is `"human"` for human-initiated chats, or an automated kind such
/// as `"agent"`, `"companion"`, `"remote_companion"`, `"mcp"`, `"schedule"`,
/// `"subagent"`, or `"automated"`. `"human"` is never recorded for a chat that
/// already has a starter or lost starter row.
pub fn recordInitiation(conn: zqlite.Conn, chat: Chat, origin: []const u8, now_ms: i64) !void {
    if (chat.workspace_id.len == 0 or chat.thread_id.len == 0 or origin.len == 0) return error.InvalidParams;
    if (std.mem.eql(u8, origin, "human")) {
        if (std.mem.eql(u8, chat.workspace_id, companions.HOME_WORKSPACE_ID) or isAutomatedThreadId(chat.thread_id)) return;
        try conn.exec(
            \\insert or ignore into chat_initiations(workspace_id,local_thread_id,origin,recorded_at_ms)
            \\select ?1,?2,'human',?3
            \\where not exists(select 1 from chat_starters where workspace_id=?1 and local_thread_id=?2)
            \\  and not exists(select 1 from chat_lost_starters where workspace_id=?1 and local_thread_id=?2)
        , .{ chat.workspace_id, chat.thread_id, now_ms });
        return;
    }
    try conn.exec(
        "insert or ignore into chat_initiations(workspace_id,local_thread_id,origin,recorded_at_ms) values(?1,?2,?3,?4)",
        .{ chat.workspace_id, chat.thread_id, origin, now_ms },
    );
}

/// Thread ID prefixes that are structurally automated (never human-initiated
/// unless explicitly recorded as `"human"` in `chat_initiations`).
pub fn isAutomatedThreadId(local_thread_id: []const u8) bool {
    return std.mem.startsWith(u8, local_thread_id, "companion-thread-") or
        std.mem.startsWith(u8, local_thread_id, "subagent:") or
        std.mem.startsWith(u8, local_thread_id, "schedule-thread-") or
        std.mem.startsWith(u8, local_thread_id, "remote-thread-") or
        std.mem.startsWith(u8, local_thread_id, "daemon-thread-");
}

/// True when `chat` has no prior turns and no prior user-role messages in SQLite
/// (excluding the message being staged right now), so a turn being staged is
/// genuinely its initiating turn.
pub fn hasNoPriorTurnsOrUserMessages(conn: zqlite.Conn, chat: Chat, exclude_message_id: ?[]const u8) !bool {
    if (chat.workspace_id.len == 0 or chat.thread_id.len == 0) return false;
    var row = (try conn.row(
        \\select not exists(select 1 from chat_turns where workspace_id=?1 and local_thread_id=?2)
        \\   and not exists(
        \\       select 1 from messages m
        \\       join threads t on t.id = m.thread_id
        \\       join workspaces w on w.id = t.workspace_id
        \\       where w.workspace_id=?1 and t.local_thread_id=?2 and m.role=0
        \\         and (?3 = '' or coalesce(m.message_id, '') <> ?3)
        \\   )
    , .{ chat.workspace_id, chat.thread_id, exclude_message_id orelse "" })) orelse return false;
    defer row.deinit();
    return row.int(0) != 0;
}

/// Optional side-table presence sampled once per list/snapshot query so
/// `isHumanInitiatedWithFlags` works in minimal test DBs without nested cursors.
pub const OriginTableFlags = struct {
    has_chat_initiations: bool = false,
    has_chat_starters: bool = false,
    has_chat_lost_starters: bool = false,
    has_chat_person_opened: bool = false,
    has_companion_conversations: bool = false,
    has_chat_turns: bool = false,
    has_chat_tasks: bool = false,
    has_chat_task_origins: bool = false,
    has_message_senders: bool = false,
    has_remote_message_actors: bool = false,
    has_messages: bool = false,

    pub fn detect(conn: zqlite.Conn) OriginTableFlags {
        return .{
            .has_chat_initiations = tableExists(conn, "chat_initiations"),
            .has_chat_starters = tableExists(conn, "chat_starters"),
            .has_chat_lost_starters = tableExists(conn, "chat_lost_starters"),
            .has_chat_person_opened = tableExists(conn, "chat_person_opened"),
            .has_companion_conversations = tableExists(conn, "companion_conversations"),
            .has_chat_turns = tableExists(conn, "chat_turns"),
            .has_chat_tasks = tableExists(conn, "chat_tasks"),
            .has_chat_task_origins = tableExists(conn, "chat_task_origins"),
            .has_message_senders = tableExists(conn, "message_senders"),
            .has_remote_message_actors = tableExists(conn, "remote_message_actors"),
            .has_messages = tableExists(conn, "messages"),
        };
    }
};

fn tableExists(conn: zqlite.Conn, name: []const u8) bool {
    var row = (conn.row("select 1 from sqlite_master where type='table' and name=?", .{name}) catch return false) orelse return false;
    row.deinit();
    return true;
}

fn hasChatRow(conn: zqlite.Conn, comptime sql: [:0]const u8, workspace_id: []const u8, local_thread_id: []const u8) bool {
    var row = (conn.row(sql, .{ workspace_id, local_thread_id }) catch return false) orelse return false;
    row.deinit();
    return true;
}

fn isSyntheticTurnId(turn_id: []const u8) bool {
    return std.mem.startsWith(u8, turn_id, "schedule:") or
        std.mem.startsWith(u8, turn_id, "child-event:") or
        std.mem.startsWith(u8, turn_id, "remote-child-event:") or
        std.mem.startsWith(u8, turn_id, "decision:") or
        std.mem.startsWith(u8, turn_id, "decision-delegated:");
}

fn isSyntheticMessageId(message_id: []const u8) bool {
    return std.mem.startsWith(u8, message_id, "turn:schedule:") or
        std.mem.startsWith(u8, message_id, "turn:child-event:") or
        std.mem.startsWith(u8, message_id, "turn:remote-child-event:") or
        std.mem.startsWith(u8, message_id, "turn:decision:") or
        std.mem.startsWith(u8, message_id, "turn:decision-delegated:");
}

pub fn isSyntheticPromptBody(body: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, body, " \t\r\n");
    return std.mem.startsWith(u8, trimmed, "<verde_parent_message") or
        std.mem.startsWith(u8, trimmed, "<verde_schedule");
}

fn hasAutomatedRemoteTurnActor(conn: zqlite.Conn, flags: OriginTableFlags, turn_id: []const u8) bool {
    if (turn_id.len == 0 or !flags.has_remote_message_actors) return false;
    if (conn.row("select 1 from remote_message_actors where turn_id=? and (on_behalf_kind<>'' or on_behalf_name<>'')", .{turn_id}) catch null) |row| {
        var r = row;
        r.deinit();
        return true;
    }
    return false;
}

fn hasAutomatedMessageSender(conn: zqlite.Conn, flags: OriginTableFlags, message_id: []const u8) bool {
    if (message_id.len == 0) return false;
    if (flags.has_message_senders) {
        if (conn.row("select 1 from message_senders where message_id=?", .{message_id}) catch null) |row| {
            var r = row;
            r.deinit();
            return true;
        }
    }
    if (flags.has_remote_message_actors) {
        if (conn.row("select 1 from remote_message_actors where message_id=? and (on_behalf_kind<>'' or on_behalf_name<>'')", .{message_id}) catch null) |row| {
            var r = row;
            r.deinit();
            return true;
        }
    }
    return false;
}

/// Durable classification of whether a chat was initiated by a human.
/// Checks structural exclusions, explicit write-once ledgers (`chat_starters`,
/// `chat_lost_starters`, `chat_initiations`, `chat_person_opened`), and
/// pre-upgrade durable evidence (first turn / first user-role message / legacy
/// CLI/MCP prefix) without mutating stored rows.
pub fn isHumanInitiated(conn: zqlite.Conn, workspace_id: []const u8, local_thread_id: []const u8, thread_row_id: ?i64) bool {
    return isHumanInitiatedWithFlags(conn, OriginTableFlags.detect(conn), workspace_id, local_thread_id, thread_row_id);
}

pub fn isHumanInitiatedWithFlags(
    conn: zqlite.Conn,
    flags: OriginTableFlags,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    thread_row_id: ?i64,
) bool {
    if (workspace_id.len == 0 or local_thread_id.len == 0) return false;
    if (std.mem.eql(u8, workspace_id, companions.HOME_WORKSPACE_ID)) return false;
    if (isAutomatedThreadId(local_thread_id)) return false;
    if (flags.has_companion_conversations and
        hasChatRow(conn, "select 1 from companion_conversations where workspace_id=?1 and local_thread_id=?2", workspace_id, local_thread_id))
        return false;
    if (flags.has_chat_starters and
        hasChatRow(conn, "select 1 from chat_starters where workspace_id=?1 and local_thread_id=?2", workspace_id, local_thread_id))
        return false;
    if (flags.has_chat_lost_starters and
        hasChatRow(conn, "select 1 from chat_lost_starters where workspace_id=?1 and local_thread_id=?2", workspace_id, local_thread_id))
        return false;
    if (flags.has_chat_initiations) {
        if (conn.row("select origin from chat_initiations where workspace_id=?1 and local_thread_id=?2", .{ workspace_id, local_thread_id }) catch null) |row| {
            var r = row;
            defer r.deinit();
            return std.mem.eql(u8, r.text(0), "human");
        }
    }
    if (flags.has_chat_person_opened and
        hasChatRow(conn, "select 1 from chat_person_opened where workspace_id=?1 and local_thread_id=?2", workspace_id, local_thread_id))
        return true;

    // Pre-upgrade durable evidence (threads created before `chat_initiations` existed).
    if (std.mem.startsWith(u8, local_thread_id, "cli-thread-")) return false;

    var checked_user_msg_buf: [256]u8 = undefined;
    var checked_user_msg_len: usize = 0;

    if (flags.has_chat_turns) {
        if (conn.row(
            "select turn_id, user_message_id from chat_turns where workspace_id=?1 and local_thread_id=?2 order by started_at_ms asc, rowid asc limit 1",
            .{ workspace_id, local_thread_id },
        ) catch null) |row| {
            var r = row;
            defer r.deinit();
            const first_turn_id = r.text(0);
            if (isSyntheticTurnId(first_turn_id)) return false;
            if (flags.has_chat_task_origins) {
                if (conn.row("select 1 from chat_task_origins where task_id=?", .{first_turn_id}) catch null) |orow| {
                    var o = orow;
                    o.deinit();
                    return false;
                }
            }
            if (flags.has_chat_tasks) {
                if (conn.row("select 1 from chat_tasks where task_id=? and owner<>'voice'", .{first_turn_id}) catch null) |krow| {
                    var k = krow;
                    k.deinit();
                    return false;
                }
            }
            if (r.nullableText(1)) |uid| {
                if (uid.len > 0) {
                    if (hasAutomatedMessageSender(conn, flags, uid)) return false;
                    if (uid.len <= checked_user_msg_buf.len) {
                        @memcpy(checked_user_msg_buf[0..uid.len], uid);
                        checked_user_msg_len = uid.len;
                    }
                } else if (hasAutomatedRemoteTurnActor(conn, flags, first_turn_id)) {
                    return false;
                }
            } else if (hasAutomatedRemoteTurnActor(conn, flags, first_turn_id)) {
                return false;
            }
        }
    }

    if (flags.has_messages) {
        const resolved_row_id: ?i64 = thread_row_id orelse blk: {
            var trow = (conn.row(
                "select t.id from threads t join workspaces w on w.id = t.workspace_id where w.workspace_id=?1 and t.local_thread_id=?2",
                .{ workspace_id, local_thread_id },
            ) catch null) orelse break :blk null;
            defer trow.deinit();
            break :blk trow.int(0);
        };
        if (resolved_row_id) |tid| {
            if (conn.row(
                "select author, body, message_id from messages where thread_id=?1 and role=0 order by sort_index asc limit 1",
                .{tid},
            ) catch null) |row| {
                var r = row;
                defer r.deinit();
                if (!std.mem.eql(u8, r.text(0), "You")) return false;
                if (isSyntheticPromptBody(r.text(1))) return false;
                if (r.nullableText(2)) |mid| {
                    if (isSyntheticMessageId(mid)) return false;
                    const already_checked = checked_user_msg_len > 0 and std.mem.eql(u8, mid, checked_user_msg_buf[0..checked_user_msg_len]);
                    if (!already_checked and hasAutomatedMessageSender(conn, flags, mid)) return false;
                }
            }
        }
    }

    return true;
}

// ---- proven links -----------------------------------------------------------

/// A chat that proved which one it is linked a chat it did not start.
pub const ProvenLink = struct {
    link_id: []const u8,
    linker: Chat,
    /// The companion whose conversation `linker` was.
    companion_id: ?[]const u8,
    linked_at_ms: i64,
};

/// After `linker`, proven to be the caller, linked `chat` under `parent`.
/// Records nothing unless the link stands and `parent` is the linker, or the
/// companion that is: naming another chat proves nothing about that one.
pub fn recordLink(conn: zqlite.Conn, arena: Allocator, linker: Chat, parent: Chat, chat: Chat, now_ms: i64) !void {
    const companion_id = try companionTalkingIn(conn, arena, linker);
    if (!parent.eql(linker)) {
        const own = companion_id orelse return;
        const other = (try companionTalkingIn(conn, arena, parent)) orelse return;
        if (!std.mem.eql(u8, own, other)) return;
    }
    if (try chat_starters.starterOf(conn, arena, chat)) |start| {
        if (start.starter.eql(linker)) return;
        if (companion_id) |own| if (start.companion_id) |started| if (std.mem.eql(u8, own, started)) return;
    }
    try conn.exec(
        \\insert or ignore into chat_proven_links(link_id,workspace_id,local_thread_id,linker_workspace_id,linker_thread_id,linker_companion_id,linked_at_ms)
        \\select link_id,?1,?2,?3,?4,?5,?6 from chat_links where workspace_id=?1 and local_thread_id=?2 and hidden=0
        \\ and coalesce(parent_workspace_id,workspace_id)=?7 and parent_thread_id=?8
    , .{ chat.workspace_id, chat.thread_id, linker.workspace_id, linker.thread_id, companion_id, now_ms, parent.workspace_id, parent.thread_id });
}

/// The proven links of `chat`, oldest first. Strings live in `arena`.
pub fn provenLinks(conn: zqlite.Conn, arena: Allocator, chat: Chat) ![]const ProvenLink {
    var rows = try conn.rows(
        "select link_id,linker_workspace_id,linker_thread_id,linker_companion_id,linked_at_ms from chat_proven_links where workspace_id=? and local_thread_id=? order by linked_at_ms,rowid",
        .{ chat.workspace_id, chat.thread_id },
    );
    defer rows.deinit();
    var links: std.ArrayList(ProvenLink) = .empty;
    while (rows.next()) |row| try links.append(arena, .{
        .link_id = try arena.dupe(u8, row.text(0)),
        .linker = .{ .workspace_id = try arena.dupe(u8, row.text(1)), .thread_id = try arena.dupe(u8, row.text(2)) },
        .companion_id = if (row.nullableText(3)) |id| try arena.dupe(u8, id) else null,
        .linked_at_ms = row.int(4),
    });
    if (rows.err) |err| return err;
    return links.items;
}

// ---- chats that move or go, called by chat_starters.zig -----------------------

/// What a row here says about a chat itself, keyed by (workspace_id, local_thread_id).
const KEYED = [_][]const u8{ "chat_lost_starters", "chat_person_opened", "companion_conversations", "chat_initiations", "chat_proven_links" };

/// A link does not survive a move, and neither does its proof.
pub fn move(conn: zqlite.Conn, from: Chat, to_workspace_id: []const u8) !void {
    inline for (KEYED[0..4]) |table| try conn.exec(
        "update or replace " ++ table ++ " set workspace_id=? where workspace_id=? and local_thread_id=?",
        .{ to_workspace_id, from.workspace_id, from.thread_id },
    );
    try forgetLinker(conn, from);
}

fn forgetLinker(conn: zqlite.Conn, chat: Chat) !void {
    try conn.exec(
        "delete from chat_proven_links where (workspace_id=?1 and local_thread_id=?2) or (linker_workspace_id=?1 and linker_thread_id=?2)",
        .{ chat.workspace_id, chat.thread_id },
    );
}

/// Before the `chat_starters` rows of a deleted chat go: what it started keeps
/// a note that somebody did.
pub fn starterLeaves(conn: zqlite.Conn, chat: Chat) !void {
    try conn.exec(
        \\insert or replace into chat_lost_starters select workspace_id,local_thread_id,starter_companion_id
        \\from chat_starters where starter_workspace_id=? and starter_thread_id=?
    , .{ chat.workspace_id, chat.thread_id });
}

pub fn forget(conn: zqlite.Conn, chat: Chat) !void {
    inline for (KEYED) |table| try conn.exec("delete from " ++ table ++ " where workspace_id=? and local_thread_id=?", .{ chat.workspace_id, chat.thread_id });
    try forgetLinker(conn, chat);
}

/// A chat that an older daemon moved left its starter behind under the old
/// workspace, and that row goes. Where a chat of that id lives now and has no
/// starter, somebody did start one: note that, so the chain is broken there
/// instead of ending at the chat. Not the starter itself: the id alone does not
/// prove that it is the same chat, and its owner may read a private one.
fn movedChatsLeaveNote(conn: zqlite.Conn) !void {
    const left = "select distinct s.local_thread_id from ({s}) s where not exists(select 1 from threads t join workspaces w on w.id=t.workspace_id" ++
        " where w.workspace_id=s.workspace_id and t.local_thread_id=s.local_thread_id)";
    // `cross join`: next to none are left, so look only for those.
    try conn.execNoArgs("insert or ignore into chat_lost_starters select w.workspace_id,t.local_thread_id,null from (" ++
        comptime std.fmt.comptimePrint(left, .{"select workspace_id,local_thread_id from chat_starters union select workspace_id,local_thread_id from chat_lost_starters"}) ++
            ") s cross join threads t on t.local_thread_id=s.local_thread_id join workspaces w on w.id=t.workspace_id " ++
            "where not exists(select 1 from chat_starters k where k.workspace_id=w.workspace_id and k.local_thread_id=t.local_thread_id)");
}

/// For a chat that somebody started who is not known any more.
pub fn recordLostStarter(conn: zqlite.Conn, chat: Chat) !void {
    try conn.exec(
        \\insert or ignore into chat_lost_starters(workspace_id,local_thread_id)
        \\select ?1,?2 where not exists(select 1 from chat_starters where workspace_id=?1 and local_thread_id=?2)
    , .{ chat.workspace_id, chat.thread_id });
}

/// `starterLeaves` for chats deleted in bulk.
pub fn deletedStartersLeave(conn: zqlite.Conn) !void {
    try movedChatsLeaveNote(conn);
    try conn.execNoArgs("insert or replace into chat_lost_starters select workspace_id,local_thread_id,starter_companion_id from chat_starters where " ++
        comptime chat_starters.goneSql("chat_starters", "starter_workspace_id", "starter_thread_id"));
}

/// `forget` for chats deleted in bulk.
pub fn forgetDeleted(conn: zqlite.Conn) !void {
    inline for (KEYED) |table| try conn.execNoArgs("delete from " ++ table ++ " where " ++ comptime chat_starters.goneSql(table, "workspace_id", "local_thread_id"));
    try conn.execNoArgs("delete from chat_proven_links where " ++ comptime chat_starters.goneSql("chat_proven_links", "linker_workspace_id", "linker_thread_id"));
}

// ---- tests ------------------------------------------------------------------

const chat_links = @import("chat_links.zig");

fn testChat(id: []const u8) Chat {
    return .{ .workspace_id = "ws", .thread_id = id };
}

fn testHome(id: []const u8) Chat {
    return .{ .workspace_id = companions.HOME_WORKSPACE_ID, .thread_id = id };
}

/// `starters` nearest first; `top` is a companion id, "person", or the reason.
fn expectChain(conn: zqlite.Conn, arena: Allocator, chat: Chat, starters: []const []const u8, top: []const u8) !void {
    const chain = try chainOf(conn, arena, chat);
    try std.testing.expectEqual(starters.len, chain.starters.len);
    for (starters, chain.starters) |expected, starter| try std.testing.expectEqualStrings(expected, starter.thread_id);
    try std.testing.expectEqualStrings(top, switch (chain.top) {
        .companion => |companion| companion.id,
        .person => "person",
        .unproven => |reason| @tagName(reason),
    });
}

test "the chain goes up to a companion, a person's chat, or nobody proven" {
    var env: companions.TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const arena = env.arena();
    const conn = env.store.conn;
    try env.addWorkspace("ws");
    const wren = (try env.create(.{ .name = "Wren" })).companion;
    for ([_][]const u8{ "crew", "worker", "mine", "mine-child", "old", "old-child" }) |id| try env.addThread("ws", id);
    try chat_starters.record(conn, testChat("crew"), .{ .starter = testHome(wren.thread_id), .companion_id = wren.id, .started_at_ms = 1 });
    try chat_starters.record(conn, testChat("worker"), .{ .starter = testChat("crew"), .started_at_ms = 2 });
    try chat_starters.record(conn, testChat("mine-child"), .{ .starter = testChat("mine"), .started_at_ms = 3 });
    try chat_starters.record(conn, testChat("old-child"), .{ .starter = testChat("old"), .started_at_ms = 3 });
    try recordPersonOpened(conn, testChat("mine"), 4);
    // Whoever started a chat stays its starter.
    try recordPersonOpened(conn, testChat("crew"), 4);
    // A link, and what a chat was told about its parent, count for nothing.
    try chat_links.link(conn, arena, "ws", "crew", "old");

    try expectChain(conn, arena, testHome(wren.thread_id), &.{}, wren.id);
    try expectChain(conn, arena, testChat("crew"), &.{wren.thread_id}, wren.id);
    try expectChain(conn, arena, testChat("worker"), &.{ "crew", wren.thread_id }, wren.id);
    try expectChain(conn, arena, testChat("mine"), &.{}, "person");
    try expectChain(conn, arena, testChat("mine-child"), &.{"mine"}, "person");
    try expectChain(conn, arena, testChat("old"), &.{}, "no_record");
    try expectChain(conn, arena, testChat("old-child"), &.{"old"}, "no_record");
    try expectChain(conn, arena, testChat("never-seen"), &.{}, "no_record");

    // As a connection's question needs it.
    const worker = try chainOf(conn, arena, testChat("worker"));
    try std.testing.expectEqualStrings(wren.id, worker.starter().companion);
    try std.testing.expectEqualStrings(wren.id, worker.owner().?);
    const links = try worker.companionsAlloc(arena);
    try std.testing.expectEqual(@as(usize, 1), links.len);
    try std.testing.expectEqualStrings("Wren", links[0].name);
    try std.testing.expect((try chainOf(conn, arena, testChat("mine"))).starter() == .person);
    for ([_][2][]const u8{ .{ "mine-child", "mine" }, .{ "old-child", "old" } }) |pair| {
        const child = try chainOf(conn, arena, testChat(pair[0]));
        try std.testing.expectEqualStrings(pair[1], child.starter().chat.thread_id);
        try std.testing.expect(child.owner() == null);
        try std.testing.expectEqual(@as(usize, 0), (try child.companionsAlloc(arena)).len);
    }
    try std.testing.expect((try chainOf(conn, arena, testChat("old"))).starter() == .unproven);
}

test "a companion keeps her crew through new conversations until she is deleted" {
    var env: companions.TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const arena = env.arena();
    try env.addWorkspace("ws");
    const wren = (try env.create(.{ .name = "Wren" })).companion;
    for ([_][]const u8{ "crew", "worker" }) |id| try env.addThread("ws", id);
    // Recorded before the companion column: only her conversation says who.
    try chat_starters.record(env.store.conn, testChat("crew"), .{ .starter = testHome(wren.thread_id), .started_at_ms = 1 });
    try chat_starters.record(env.store.conn, testChat("worker"), .{ .starter = testChat("crew"), .started_at_ms = 2 });
    const fresh = (try companions.newConversation(&env.store, std.testing.io, arena, env.pref, wren.id, 5)).companion;
    try std.testing.expect(!std.mem.eql(u8, wren.thread_id, fresh.thread_id));
    for (0..2) |_| {
        const conn = env.store.conn;
        try expectChain(conn, arena, testHome(wren.thread_id), &.{}, wren.id);
        try expectChain(conn, arena, testHome(fresh.thread_id), &.{}, wren.id);
        try expectChain(conn, arena, testChat("worker"), &.{ "crew", wren.thread_id }, wren.id);
        try env.restart();
    }
    const conn = env.store.conn;
    // Her earlier conversation goes, and she stays the one who started it.
    try conn.exec("update chat_starters set starter_companion_id=? where local_thread_id='crew'", .{wren.id});
    try chat_starters.forget(conn, testHome(wren.thread_id));
    try expectChain(conn, arena, testChat("worker"), &.{"crew"}, wren.id);
    _ = try companions.delete(&env.store, std.testing.io, arena, env.pref, wren.id);
    try expectChain(conn, arena, testChat("worker"), &.{"crew"}, "companion_gone");
    try std.testing.expect((try chainOf(conn, arena, testChat("worker"))).starter() == .unproven);
    try std.testing.expect(try companionTalkingIn(conn, arena, testHome(fresh.thread_id)) == null);
}

test "a chain with a deleted chat in it is broken, never shorter" {
    var env: companions.TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const arena = env.arena();
    var conn = env.store.conn;
    try env.addWorkspace("ws");
    try env.addWorkspace("elsewhere");
    const wren = (try env.create(.{ .name = "Wren" })).companion;
    for ([_][]const u8{ "crew", "worker", "helper", "other", "other-child" }) |id| try env.addThread("ws", id);
    try chat_starters.record(conn, testChat("crew"), .{ .starter = testHome(wren.thread_id), .companion_id = wren.id, .started_at_ms = 1 });
    try chat_starters.record(conn, testChat("worker"), .{ .starter = testChat("crew"), .started_at_ms = 2 });
    try chat_starters.record(conn, testChat("helper"), .{ .starter = testChat("worker"), .started_at_ms = 3 });
    try chat_starters.record(conn, testChat("other-child"), .{ .starter = testChat("other"), .started_at_ms = 3 });

    // Moving the one in the middle breaks nothing.
    _ = try env.store.moveThread(.{
        .mutation = .{ .request_key = "move", .client_id = "test" },
        .workspace_id = "ws",
        .local_thread_id = "crew",
        .target_workspace_id = "elsewhere",
    });
    try expectChain(conn, arena, testChat("helper"), &.{ "worker", "crew", wren.thread_id }, wren.id);
    try std.testing.expectEqualStrings("elsewhere", (try chainOf(conn, arena, testChat("helper"))).starters[1].workspace_id);

    // Deleted one by one, and by a write of the whole state.
    try conn.execNoArgs("delete from threads where local_thread_id='crew'");
    // An older daemon deletes without a word: the row that names it stays
    // until this one opens the store again.
    try expectChain(conn, arena, testChat("helper"), &.{ "worker", "crew" }, "starter_gone");
    try env.restart();
    conn = env.store.conn;
    try expectChain(conn, arena, testChat("worker"), &.{}, "starter_gone");
    try expectChain(conn, arena, testChat("helper"), &.{"worker"}, "starter_gone");
    try std.testing.expect((try chainOf(conn, arena, testChat("helper"))).starter() == .unproven);
    try conn.execNoArgs("delete from threads where local_thread_id='other'");
    try chat_starters.forgetDeleted(conn);
    try expectChain(conn, arena, testChat("other-child"), &.{}, "starter_gone");

    // Not even when the person opens a chat under the old id, nor for the
    // chat below once it says a person opened it.
    try env.addThread("ws", "other");
    try recordPersonOpened(conn, testChat("other"), 9);
    try recordPersonOpened(conn, testChat("other-child"), 9);
    try expectChain(conn, arena, testChat("other"), &.{}, "person");
    try expectChain(conn, arena, testChat("other-child"), &.{}, "starter_gone");

    // A chat that is made again starts clean.
    try conn.execNoArgs("delete from threads where local_thread_id='other'");
    try chat_starters.forget(conn, testChat("other"));
    try conn.execNoArgs("delete from threads where local_thread_id='other-child'");
    try chat_starters.forgetDeleted(conn);
    for ([_][]const u8{ "other", "other-child" }) |id| try expectChain(conn, arena, testChat(id), &.{}, "no_record");
}

test "the chain stops at a loop and at its limit" {
    var env: companions.TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const arena = env.arena();
    const conn = env.store.conn;
    try env.addWorkspace("ws");
    for ([_][]const u8{ "a", "b", "c", "tail" }) |id| try env.addThread("ws", id);
    for ([_][2][]const u8{ .{ "a", "b" }, .{ "b", "c" }, .{ "c", "a" }, .{ "tail", "a" } }) |pair|
        try chat_starters.record(conn, testChat(pair[0]), .{ .starter = testChat(pair[1]), .started_at_ms = 1 });
    try expectChain(conn, arena, testChat("a"), &.{ "b", "c" }, "loop");
    try expectChain(conn, arena, testChat("tail"), &.{ "a", "b", "c" }, "loop");

    for (0..MAX_DEPTH + 2) |i| {
        const id = try std.fmt.allocPrint(arena, "n{d}", .{i});
        try env.addThread("ws", id);
        if (i > 0) try chat_starters.record(conn, testChat(id), .{ .starter = testChat(try std.fmt.allocPrint(arena, "n{d}", .{i - 1})), .started_at_ms = 1 });
    }
    try recordPersonOpened(conn, testChat("n0"), 1);
    const deepest = try chainOf(conn, arena, testChat(try std.fmt.allocPrint(arena, "n{d}", .{MAX_DEPTH})));
    try std.testing.expect(deepest.top == .person and deepest.starters.len == MAX_DEPTH);
    const deeper = try chainOf(conn, arena, testChat(try std.fmt.allocPrint(arena, "n{d}", .{MAX_DEPTH + 1})));
    try std.testing.expectEqual(Unproven.too_deep, deeper.top.unproven);
    try std.testing.expect(deeper.starter() == .unproven);
}

test "a proven link says who linked, ends with the link, and starts nothing" {
    var env: companions.TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const arena = env.arena();
    const conn = env.store.conn;
    try env.addWorkspace("ws");
    try env.addWorkspace("elsewhere");
    const wren = (try env.create(.{ .name = "Wren" })).companion;
    for ([_][]const u8{ "boss", "peer", "own", "third" }) |id| try env.addThread("ws", id);
    try chat_starters.record(conn, testChat("own"), .{ .starter = testChat("boss"), .started_at_ms = 1 });
    const count = struct {
        fn of(c: zqlite.Conn, a: Allocator, id: []const u8) !usize {
            return (try provenLinks(c, a, testChat(id))).len;
        }
    }.of;

    // No link, no proof.
    try recordLink(conn, arena, testChat("boss"), testChat("boss"), testChat("peer"), 5);
    try std.testing.expectEqual(@as(usize, 0), try count(conn, arena, "peer"));
    try chat_links.link(conn, arena, "ws", "boss", "peer");
    try chat_links.link(conn, arena, "ws", "boss", "own");
    // Nor for one that names somebody else as the parent, nor for its own chat.
    try recordLink(conn, arena, testChat("third"), testChat("boss"), testChat("peer"), 5);
    try recordLink(conn, arena, testChat("boss"), testChat("boss"), testChat("own"), 5);
    for ([_][]const u8{ "peer", "own" }) |id| try std.testing.expectEqual(@as(usize, 0), try count(conn, arena, id));

    try recordLink(conn, arena, testChat("boss"), testChat("boss"), testChat("peer"), 6);
    try recordLink(conn, arena, testChat("boss"), testChat("boss"), testChat("peer"), 7);
    const link = (try provenLinks(conn, arena, testChat("peer")))[0];
    try std.testing.expect(link.linker.eql(testChat("boss")) and link.companion_id == null);
    try std.testing.expectEqual(@as(i64, 6), link.linked_at_ms);
    // It is no starter, and the chain does not know it.
    try std.testing.expect(try chat_starters.starterOf(conn, arena, testChat("peer")) == null);
    try expectChain(conn, arena, testChat("peer"), &.{}, "no_record");

    // Taken away and put back by somebody unproven: the proof stays gone.
    try chat_links.clear(conn, "ws", "boss", link.link_id, false);
    try std.testing.expectEqual(@as(usize, 0), try count(conn, arena, "peer"));
    try chat_links.link(conn, arena, "ws", "boss", "peer");
    try std.testing.expectEqual(@as(usize, 0), try count(conn, arena, "peer"));

    // A companion links from the conversation she is in, also under an earlier one.
    const fresh = (try companions.newConversation(&env.store, std.testing.io, arena, env.pref, wren.id, 8)).companion;
    try chat_links.linkAcross(conn, arena, companions.HOME_WORKSPACE_ID, wren.thread_id, "ws", "peer");
    try recordLink(conn, arena, testHome(fresh.thread_id), testHome(wren.thread_id), testChat("peer"), 9);
    try std.testing.expectEqualStrings(wren.id, (try provenLinks(conn, arena, testChat("peer")))[0].companion_id.?);

    // A move ends the link, and so the proof; a deleted linker's goes too.
    _ = try env.store.moveThread(.{
        .mutation = .{ .request_key = "move", .client_id = "test" },
        .workspace_id = "ws",
        .local_thread_id = "peer",
        .target_workspace_id = "elsewhere",
    });
    try std.testing.expect(try conn.row("select 1 from chat_proven_links", .{}) == null);
    try chat_links.link(conn, arena, "ws", "boss", "third");
    try recordLink(conn, arena, testChat("boss"), testChat("boss"), testChat("third"), 10);
    try std.testing.expectEqual(@as(usize, 1), try count(conn, arena, "third"));
    try env.restart();
    try std.testing.expectEqual(@as(usize, 1), try count(env.store.conn, arena, "third"));
    try env.store.conn.execNoArgs("delete from threads where local_thread_id='boss'");
    try chat_starters.forgetDeleted(env.store.conn);
    try std.testing.expectEqual(@as(usize, 0), try count(env.store.conn, arena, "third"));
}

test "a chat an older Verde moved ends the chain as unproven, not as its top" {
    var env: companions.TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const arena = env.arena();
    try env.addWorkspace("ws");
    try env.addWorkspace("ws2");
    const wren = (try env.create(.{ .name = "Wren" })).companion;
    for ([_][]const u8{ "crew", "worker", "plain", "later", "talked", "elder" }) |id| try env.addThread("ws", id);
    var conn = env.store.conn;
    try chat_starters.record(conn, testChat("crew"), .{ .starter = testHome(wren.thread_id), .companion_id = wren.id, .started_at_ms = 1 });
    try chat_starters.record(conn, testChat("worker"), .{ .starter = testChat("crew"), .started_at_ms = 2 });
    try chat_starters.record(conn, testChat("talked"), .{ .starter = testChat("crew"), .started_at_ms = 2 });
    try chat_starters.record(conn, testChat("elder"), .{ .starter = testChat("gone"), .started_at_ms = 2 });
    try chat_starters.forgetDeleted(conn);
    try expectChain(conn, arena, testChat("elder"), &.{}, "starter_gone");
    // "talked" has turns that an old release leaves in the old workspace.
    try conn.execNoArgs("insert into chat_turns(turn_id,workspace_id,local_thread_id,status,started_at_ms,provider) values('t','ws','talked','completed',1,'codex')");

    // It knows the chat and not the ledgers. Then this one starts again, twice.
    for ([_][]const u8{ "ws2", "ws", "ws2" }) |to| {
        try conn.exec("update threads set workspace_id=(select id from workspaces where workspace_id=?) where local_thread_id in ('crew','plain','talked','elder')", .{to});
        for (0..2) |_| {
            try env.restart();
            conn = env.store.conn;
        }
        const now = struct {
            fn at(workspace_id: []const u8, id: []const u8) Chat {
                return .{ .workspace_id = workspace_id, .thread_id = id };
            }
        }.at;
        for ([_][]const u8{ "crew", "talked", "elder" }) |id| if (!(std.mem.eql(u8, to, "ws") and std.mem.eql(u8, id, "talked")))
            try expectChain(conn, arena, now(to, id), &.{}, "starter_gone");
        try expectChain(conn, arena, testChat("worker"), &.{}, "starter_gone");
        // Nobody was known to have started this one before either.
        try expectChain(conn, arena, now(to, "plain"), &.{}, "no_record");
    }
    // What it opens from now on does not end at it.
    try chat_starters.record(conn, testChat("later"), .{ .starter = .{ .workspace_id = "ws2", .thread_id = "crew" }, .started_at_ms = 3 });
    try expectChain(conn, arena, testChat("later"), &.{"crew"}, "starter_gone");
    try std.testing.expect((try chainOf(conn, arena, testChat("later"))).starter() == .unproven);
    // It stays so in a move by this version, and a chat with a starter of its
    // own is left alone.
    try chat_starters.move(conn, .{ .workspace_id = "ws2", .thread_id = "crew" }, "ws");
    try expectChain(conn, arena, testChat("crew"), &.{}, "starter_gone");
    try expectChain(conn, arena, testChat("later"), &.{"crew"}, "starter_gone");
}

test "isHumanInitiated distinguishes human starts from automated, synthetic, remote, and legacy threads" {
    var env: companions.TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    try env.addWorkspace("ws");
    try env.addWorkspace("ws2");
    const wren = (try env.create(.{ .name = "Wren" })).companion;

    // 1. Companion's own thread is never human-initiated.
    try std.testing.expect(!isHumanInitiated(conn, companions.HOME_WORKSPACE_ID, wren.thread_id, null));

    // 2. Human-started chat recorded explicitly stays human even after later agent/companion/link/task activity.
    try env.addThread("ws", "chat-human-1");
    try recordInitiation(conn, testChat("chat-human-1"), "human", 10);
    try recordInitiation(conn, testChat("chat-human-1"), "agent", 20); // first write wins
    try conn.execNoArgs("insert into chat_tasks(task_id,workspace_id,local_thread_id,owner,created_at_ms,updated_at_ms) values('later-task','ws','chat-human-1','verde',20,20)");
    try conn.exec("insert into chat_task_origins(task_id,parent_thread_id) values('later-task',?)", .{wren.thread_id});
    try std.testing.expect(isHumanInitiated(conn, "ws", "chat-human-1", null));

    // Move preserves human initiation.
    _ = try env.store.moveThread(.{
        .mutation = .{ .request_key = "move-human", .client_id = "test" },
        .workspace_id = "ws",
        .local_thread_id = "chat-human-1",
        .target_workspace_id = "ws2",
    });
    try std.testing.expect(isHumanInitiated(conn, "ws2", "chat-human-1", null));

    // 3. Unlinked MCP / agent / schedule / remote-companion chats stay automated even if later human replies.
    for ([_][2][]const u8{
        .{ "t-mcp", "mcp" },
        .{ "t-agent", "agent" },
        .{ "t-sched", "schedule" },
        .{ "t-remote-cmp", "remote_companion" },
    }) |pair| {
        try env.addThread("ws", pair[0]);
        try recordInitiation(conn, testChat(pair[0]), pair[1], 10);
        try recordInitiation(conn, testChat(pair[0]), "human", 20);
        try std.testing.expect(!isHumanInitiated(conn, "ws", pair[0], null));
    }

    // 4. Structural prefixes (schedule-thread-, remote-thread-, subagent:, companion-thread-).
    for ([_][]const u8{ "schedule-thread-1", "remote-thread-1", "subagent:1", "companion-thread-1" }) |id| {
        try std.testing.expect(!isHumanInitiated(conn, "ws", id, null));
    }

    // 5. Legacy pre-upgrade chats (no chat_initiations row):
    // 5a. Legacy cli-thread-* (MCP/CLI) without chat_person_opened is excluded.
    try env.addThread("ws", "cli-thread-legacy-unlinked");
    try std.testing.expect(!isHumanInitiated(conn, "ws", "cli-thread-legacy-unlinked", null));

    // 5b. Legacy chat-* with human first turn + later agent task stays human.
    try env.addThread("ws", "chat-legacy-mixed");
    try conn.execNoArgs("insert into chat_turns(turn_id,workspace_id,local_thread_id,status,started_at_ms,provider,user_message_id) values('gui:ws:chat-legacy-mixed:1','ws','chat-legacy-mixed','completed',10,'codex','gui-m1')");
    try conn.execNoArgs("insert into chat_turns(turn_id,workspace_id,local_thread_id,status,started_at_ms,provider,user_message_id) values('cli-turn-2','ws','chat-legacy-mixed','completed',20,'codex','m2')");
    try conn.execNoArgs("insert into chat_tasks(task_id,workspace_id,local_thread_id,owner,created_at_ms,updated_at_ms) values('cli-turn-2','ws','chat-legacy-mixed','verde',20,20)");
    try conn.execNoArgs("insert into messages(thread_id,sort_index,role,author,body,message_id) values((select id from threads where local_thread_id='chat-legacy-mixed'),0,0,'You','Help me debug','gui-m1')");
    try conn.execNoArgs("insert into messages(thread_id,sort_index,role,author,body,message_id) values((select id from threads where local_thread_id='chat-legacy-mixed'),1,0,'Juniper','Follow-up','m2')");
    try std.testing.expect(isHumanInitiated(conn, "ws", "chat-legacy-mixed", null));

    // 5c. Legacy web-thread-* from human phone (remote_message_actors with empty on_behalf_*) stays human.
    try env.addThread("ws", "web-thread-phone");
    try conn.execNoArgs("insert into chat_turns(turn_id,workspace_id,local_thread_id,status,started_at_ms,provider,user_message_id) values('mobile:dev:1','ws','web-thread-phone','completed',10,'codex','mobile:dev:1:user')");
    try conn.execNoArgs("insert into remote_message_actors(message_id,workspace_id,thread_id,turn_id,device_id,on_behalf_kind,on_behalf_name,origin_runtime_id,origin_label,created_at_ms) values('mobile:dev:1:user','ws','web-thread-phone','mobile:dev:1','phone-1','','','','',10)");
    try conn.execNoArgs("insert into messages(thread_id,sort_index,role,author,body,message_id) values((select id from threads where local_thread_id='web-thread-phone'),0,0,'You','Hello from phone','mobile:dev:1:user')");
    try std.testing.expect(isHumanInitiated(conn, "ws", "web-thread-phone", null));

    // 5d. Legacy thread with synthetic user role (author != 'You' or <verde_parent_message> or remote companion on_behalf_name) is excluded.
    try env.addThread("ws", "web-thread-synth-author");
    try conn.execNoArgs("insert into messages(thread_id,sort_index,role,author,body,message_id) values((select id from threads where local_thread_id='web-thread-synth-author'),0,0,'Agent','Run checks','m-synth-1')");
    try std.testing.expect(!isHumanInitiated(conn, "ws", "web-thread-synth-author", null));

    try env.addThread("ws", "web-thread-synth-env");
    try conn.execNoArgs("insert into messages(thread_id,sort_index,role,author,body,message_id) values((select id from threads where local_thread_id='web-thread-synth-env'),0,0,'You','<verde_parent_message from_thread=\"x\">hi</verde_parent_message>','m-synth-2')");
    try std.testing.expect(!isHumanInitiated(conn, "ws", "web-thread-synth-env", null));

    try env.addThread("ws", "web-thread-remote-cmp");
    try conn.execNoArgs("insert into chat_turns(turn_id,workspace_id,local_thread_id,status,started_at_ms,provider,user_message_id) values('remote-1','ws','web-thread-remote-cmp','completed',10,'codex','rm-1')");
    try conn.execNoArgs("insert into remote_message_actors(message_id,workspace_id,thread_id,turn_id,device_id,on_behalf_kind,on_behalf_name,origin_runtime_id,origin_label,created_at_ms) values('rm-1','ws','web-thread-remote-cmp','remote-1','host-a','companion','Juniper','rt-a','Host A',10)");
    try std.testing.expect(!isHumanInitiated(conn, "ws", "web-thread-remote-cmp", null));

    // 5e. Legacy synthetic decision / decision-delegated first turn (even with role=0, author='You') is excluded.
    try env.addThread("ws", "web-thread-decision-delegated");
    try conn.execNoArgs("insert into chat_turns(turn_id,workspace_id,local_thread_id,status,started_at_ms,provider,user_message_id) values('decision-delegated:dec_1:100','ws','web-thread-decision-delegated','completed',10,'codex','turn:decision-delegated:dec_1:100:user')");
    try conn.execNoArgs("insert into messages(thread_id,sort_index,role,author,body,message_id) values((select id from threads where local_thread_id='web-thread-decision-delegated'),0,0,'You','Decide for me','turn:decision-delegated:dec_1:100:user')");
    try std.testing.expect(!isHumanInitiated(conn, "ws", "web-thread-decision-delegated", null));

    try env.addThread("ws", "web-thread-decision-msg-only");
    try conn.execNoArgs("insert into messages(thread_id,sort_index,role,author,body,message_id) values((select id from threads where local_thread_id='web-thread-decision-msg-only'),0,0,'You','Decision answer','turn:decision:dec_2:user')");
    try std.testing.expect(!isHumanInitiated(conn, "ws", "web-thread-decision-msg-only", null));
}
