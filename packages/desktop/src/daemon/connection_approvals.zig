//! Approvals for actions on connected accounts: one person's yes to one exact
//! action, used at most once. Separate from `chat.turn.approve`, which agents
//! may answer. Nothing asks for one yet, so users see no change.
//!
//! Only daemon code can make a request (`Approvals.ask`); no wire method does.
//! A person decides through `connection_approval_rpc.zig`, naming the digest
//! of the card they were shown.
//!
//!   pending -> approved -> running -> done | failed | unknown
//!   pending -> denied
//!   pending | approved -> expired | cancelled
//!
//! Each arrow is one conditional update inside a transaction, so a second
//! caller finds the row already moved, also from another thread or after a
//! restart. `running` is on disk before the action starts. A run that does not
//! report back ends as `unknown` and is never started again.
//!
//! What this cannot stop: in release 1 every program of this OS user can open
//! the daemon's local socket, and there nothing sets the desktop app apart. A
//! program that poses as the app can list and decide. Text that merely looks
//! alike (a Cyrillic letter, a similar address) is not caught either.
//!
//! The words on a card live in their own table and are removed from Verde's
//! store when the request ends: overwritten in the file and emptied from its
//! log. Copies the disk or file system keeps, such as snapshots, are out of
//! reach. Ids, digests, times and the outcome stay for `KEEP_ENDED_MS`.
//!
//! A card belongs to its chat. Once that chat is deleted or lives in another
//! workspace, its open requests end by themselves, whoever moved it.

const std = @import("std");
const zqlite = @import("zqlite");
const card_text = @import("connection_approval_text.zig");
const platform_runtime = @import("platform_runtime");
const schema = @import("../db/schema.zig");

const log = std.log.scoped(.connection_approvals);
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

const MINUTE_MS: i64 = 60 * std.time.ms_per_s;
const HOUR_MS: i64 = 60 * MINUTE_MS;

/// A card lives this long, waiting and approved time together.
pub const LIFETIME_MS: i64 = 24 * HOUR_MS;
/// A run that has not reported by now counts as lost. The gateway's own time
/// limit for one action must be well below this.
pub const RUN_LIMIT_MS: i64 = 15 * MINUTE_MS;
pub const MAX_WAIT_MS: i64 = 10 * MINUTE_MS;
pub const KEEP_ENDED_MS: i64 = 30 * 24 * HOUR_MS;
const MAX_KEPT_ENDED: i64 = 2_000;

/// Cards that may wait: of one chat, of all chats behind one `Starter`, and of
/// all chats that companions or other chats started. The totals leave out
/// chats the person started, so those always have room.
pub const MAX_PENDING_PER_CHAT: i64 = 5;
pub const MAX_PENDING_PER_STARTER: i64 = 10;
pub const MAX_PENDING_TOTAL: i64 = 25;
/// New cards within an hour, counted the same way.
pub const MAX_NEW_PER_CHAT: i64 = 20;
pub const MAX_NEW_PER_STARTER: i64 = 30;
pub const MAX_NEW_TOTAL: i64 = 60;
/// After this many denials within an hour a chat has to wait.
pub const MAX_DENIALS_PER_CHAT: i64 = 5;
/// The very same action may come back once after a denial, then not that day.
pub const MAX_SAME_DENIALS: i64 = 2;
/// How long a card warns that the same action already ran.
pub const WARN_BEFORE_MS: i64 = 24 * HOUR_MS;

pub const MAX_ACTION_BYTES: usize = 128 * 1024;
const ACTION_TEXT: card_text.Options = .{ .max_bytes = MAX_ACTION_BYTES, .max_marked_bytes = 512 * 1024, .multiline = true };
pub const MAX_SUMMARY_BYTES: usize = 500;
pub const MAX_LABEL_BYTES: usize = 200;
const MAX_ID_BYTES: usize = 256;
pub const MAX_CHAIN: usize = 8;
const MAX_CODE_BYTES: usize = 40;

/// A clock that went back further than this while the daemon was down hides how
/// old the open cards are.
pub const CLOCK_SLACK_MS: i64 = 5 * MINUTE_MS;
const CLOCK_SAVE_MS: i64 = 5 * MINUTE_MS;
pub const TICK_MS: i64 = MINUTE_MS;
const WAIT_SLICE_MS: i64 = std.time.ms_per_s;
const SCRUB_BUSY_MS: c_int = 50;

const COUNT = "select count(*) from connection_approvals";

const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists connection_approvals (
    \\ id text primary key,
    \\ connection_id text not null,
    \\ workspace_id text not null,
    \\ thread_id text not null,
    \\ starter text not null,
    \\ kind text not null,
    \\ action_sha256 text not null,
    \\ same_sha256 text not null,
    \\ shown_sha256 text not null,
    \\ state text not null check (state in ('pending','approved','running','done','failed','unknown','denied','expired','cancelled')),
    \\ created_at_ms integer not null,
    \\ created_tick integer not null,
    \\ expires_tick integer not null,
    \\ started_tick integer,
    \\ ended_at_ms integer,
    \\ ended_tick integer,
    \\ run_token text,
    \\ outcome text not null default ''
    \\);
    \\create index if not exists connection_approvals_state_idx on connection_approvals(state, expires_tick);
    \\create index if not exists connection_approvals_chat_idx on connection_approvals(workspace_id, thread_id, created_tick);
    \\create index if not exists connection_approvals_same_idx on connection_approvals(same_sha256, ended_tick);
    \\create table if not exists connection_approval_content (
    \\ id text primary key,
    \\ account_id blob not null,
    \\ account_label blob not null,
    \\ summary blob not null,
    \\ chain_json blob not null,
    \\ action blob not null
    \\);
    \\create table if not exists connection_approval_clock (
    \\ one integer primary key check (one = 1),
    \\ tick_ms integer not null,
    \\ wall_ms integer not null
    \\);
;

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
}

pub const Kind = enum { change, send, delete, share };

pub const State = enum {
    pending,
    approved,
    running,
    done,
    failed,
    /// Started, and nobody knows whether it happened.
    unknown,
    denied,
    expired,
    cancelled,

    pub fn ended(self: State) bool {
        return switch (self) {
            .pending, .approved, .running => false,
            .done, .failed, .unknown, .denied, .expired, .cancelled => true,
        };
    }
};

pub const Error = error{
    InvalidRequest,
    RequestTooLarge,
    TooManyWaiting,
    TooManyRequests,
    DeniedBefore,
    NotFound,
    DigestMismatch,
    NotPending,
    NotApproved,
    /// Access or account changed since the card was made; the request ended.
    NoLongerAllowed,
    /// Access and account could not be checked; the approval still stands.
    CheckFailed,
    NotRunning,
    StoreUnavailable,
    OutOfMemory,
};

/// Fixed wording for the agent or person who gets the error. Never contains
/// anything from the request.
pub fn describe(err: Error) []const u8 {
    return switch (err) {
        error.InvalidRequest => "The approval request is malformed.",
        error.RequestTooLarge => "The action is too large to show on an approval card.",
        error.TooManyWaiting => "Too many approvals are already waiting for the user. Wait until some are answered.",
        error.TooManyRequests => "Too many approvals were asked for in the last hour. Do not ask again now; tell the user what you want to do.",
        error.DeniedBefore => "The user already said no. Do not ask again now; tell the user what you want to do.",
        error.NotFound => "Approval not found.",
        error.DigestMismatch => "This is not what the card showed. Open the card again.",
        error.NotPending => "This approval was already answered or has ended.",
        error.NotApproved => "This approval cannot be used: it is not approved, was already used or has ended.",
        error.NoLongerAllowed => "This chat may no longer do this, or the connection now uses another account. The approval was cancelled and nothing was done.",
        error.CheckFailed => "Verde could not check the connection just now, so nothing was done. The approval still stands: try again in a minute, without asking the user again.",
        error.NotRunning => "This run already ended.",
        error.StoreUnavailable => "Approvals are unavailable right now.",
        error.OutOfMemory => "Out of memory.",
    };
}

pub const Chat = struct { workspace_id: []const u8, thread_id: []const u8 };

/// One companion between the chat and the person, the chat's own first.
pub const Link = struct { id: []const u8, name: []const u8 };

/// Who is behind a chat, as far as the daemon has proved it. Only limits
/// depend on it. Go up the chain of proven starters to its top: a chat opened
/// by a chat a crew opened still counts for that crew.
pub const Starter = union(enum) {
    /// The person opened this chat. Say so only on proof; no record of a
    /// starter is not one.
    person,
    /// Id of the companion that talks in this chat or stands at the top.
    companion: []const u8,
    /// The chat at the top, when no companion does.
    chat: Chat,
    /// Nobody knows. All such chats share one share.
    unproven,

    fn keyAlloc(self: Starter, arena: Allocator) ![]const u8 {
        switch (self) {
            .person, .unproven => return @tagName(self),
            .companion => |id| {
                if (!validId(id)) return error.InvalidRequest;
                return std.fmt.allocPrint(arena, "companion {s}", .{id});
            },
            .chat => |chat| {
                if (!validId(chat.workspace_id) or !validId(chat.thread_id)) return error.InvalidRequest;
                return std.fmt.allocPrint(arena, "chat {s} {s}", .{ chat.workspace_id, chat.thread_id });
            },
        }
    }
};

/// Everything here has to come from what the daemon knows about the caller and
/// the connection, not from fields an agent filled in. Only `summary` and
/// `action` describe what the agent wants, and both are shown.
pub const Ask = struct {
    connection_id: []const u8,
    /// The service's own stable id for the account; compared before running.
    account_id: []const u8,
    account_label: []const u8,
    kind: Kind,
    summary: []const u8,
    /// Canonical bytes of the whole action, exactly as they will be run.
    /// Must be UTF-8, because the card shows all of it.
    action: []const u8,
    chat: Chat,
    starter: Starter,
    chain: []const Link = &.{},
};

/// The same action ran for this chat within `WARN_BEFORE_MS` before the card:
/// `done`, or `unknown` when it may have.
pub const Before = struct { state: State, ended_at_ms: i64, age_ms: i64 };

pub const Id = [32]u8;

pub const Asked = struct {
    id: Id,
    state: State,
    /// The same action was already open for this chat, maybe described in
    /// other words; no new card.
    joined: bool,
    before: ?Before = null,
};

pub const Status = struct {
    state: State,
    /// Short machine code, "" while open.
    outcome: []const u8,
    expires_in_ms: i64,
};

pub const Item = struct {
    id: []const u8,
    connection_id: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
    kind: Kind,
    state: State,
    outcome: []const u8,
    created_at_ms: i64,
    age_ms: i64,
    expires_in_ms: i64,
    /// Null once the request ended.
    account_label: ?[]const u8 = null,
    summary: ?[]const u8 = null,
    chain: ?[]const Link = null,
    /// Not null: the card has to warn that this may be a repeat.
    before: ?Before = null,
};

/// Whatever draws a card shows only strings from here, as they are. It never
/// parses `action` itself, because what it resolved would be unmarked.
pub const Card = struct {
    item: Item,
    /// The values of a JSON action, resolved and then marked. Null when it is
    /// not JSON or can't be listed safely: show `action` instead.
    fields: ?[]const card_text.Field = null,
    /// The whole action with disguising characters marked, and the digest a
    /// decision must carry. Null once the request ended.
    action: ?[]const u8 = null,
    /// Characters in the whole action as it will run, so the card can say how
    /// long it is and that there is more below.
    action_length: ?usize = null,
    digest: ?[]const u8 = null,
    /// Characters were marked: the card should warn.
    marked: bool = false,
};

pub const Decision = enum { approve, deny };
pub const CancelReason = enum { chat, connection, agent };
/// Runs cannot be called back; `still_running` tells the caller there are some.
pub const Cancelled = struct { count: usize, still_running: usize };

/// What the check before a run gets to see.
pub const Subject = struct {
    connection_id: []const u8,
    account_id: []const u8,
    kind: Kind,
    chat: Chat,
    chain: []const Link,
    action: []const u8,
};

/// Asks again whether the chat still has access and the connection still
/// belongs to `account_id`. False means it certainly does not and cancels the
/// approval. An error, such as a network fault, only refuses this attempt.
/// Called without locks, so it may use the network.
pub const Recheck = struct {
    context: *anyopaque,
    check: *const fn (context: *anyopaque, subject: *const Subject) anyerror!bool,
};

pub const Result = enum { done, failed, unknown };

pub const Time = struct { wall_ms: i64, mono_ms: i64 };

pub const TimeSource = struct {
    context: ?*anyopaque = null,
    read: *const fn (?*anyopaque) Time = system,

    fn system(_: ?*anyopaque) Time {
        return .{
            .wall_ms = platform_runtime.unixTimestampMs(),
            .mono_ms = @intCast(platform_runtime.monotonicTimestampNs() / std.time.ns_per_ms),
        };
    }
};

/// Exclusive use of the store's writer connection. `open` returns null when
/// there is no store, or when `new_work` is set and the daemon is draining.
pub const Gate = struct {
    context: *anyopaque,
    open: *const fn (context: *anyopaque, new_work: bool) ?Opened,
    close: *const fn (context: *anyopaque, token: *anyopaque) void,

    pub const Opened = struct { conn: zqlite.Conn, token: *anyopaque };
};

/// Process state, guarded by the gate except for the atomics.
pub const Book = struct {
    clock: ?Clock = null,
    clock_saved_tick: i64 = 0,
    /// The clock went back while the daemon was down.
    clock_went_back: bool = false,
    /// Runs left over from an earlier process are settled.
    recovered: bool = false,
    /// Ended content may still be in the write-ahead log. True at the start,
    /// because an earlier process may have stopped before emptying it.
    scrub_due: std.atomic.Value(bool) = .init(true),
    /// Nothing is open, so the tick has nothing to do.
    idle: std.atomic.Value(bool) = .init(false),
    next_tick_ms: std.atomic.Value(i64) = .init(std.math.minInt(i64)),
    signal: std.atomic.Value(u32) = .init(0),

    fn announce(self: *Book) void {
        _ = self.signal.fetchAdd(1, .acq_rel);
        var threaded = std.Io.Threaded.init_single_threaded;
        threaded.io().futexWake(u32, &self.signal.raw, std.math.maxInt(u32));
    }
};

/// `tick` counts the milliseconds approvals have aged. It takes the larger
/// step of the wall clock and the monotonic clock and never goes back, so
/// setting the clock back cannot revive a card or keep one alive, and sleep and
/// downtime still count. A clock set forward ends cards early. While the
/// daemon is down only the wall clock counts: set back then by less than the
/// time that passed, it hides that much.
const Clock = struct { tick: i64, wall: i64, mono: i64 };

pub const Approvals = struct {
    book: *Book,
    gate: Gate,
    time: TimeSource = .{},

    /// Makes a card, or joins the one this chat already has open for exactly
    /// the same action. That one keeps its first summary.
    pub fn ask(self: Approvals, request: Ask) Error!Asked {
        return self.askInner(request) catch |err| clean(err);
    }

    fn askInner(self: Approvals, request: Ask) !Asked {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const content = try Content.fromAsk(arena, request);
        const chat = request.chat;
        const action_sha = hexSha256(request.action);
        const same_sha = sameDigest(request.connection_id, request.kind, chat, content.account_id, &action_sha);
        const id = try randomHex();
        const shown_sha = shownDigest(&id, request.connection_id, request.kind, chat, content, &action_sha);
        const starter = try request.starter.keyAlloc(arena);

        var session = try Session.begin(self, true);
        errdefer session.abandon();
        const conn = session.conn;
        if (try session.findOpen(&same_sha)) |found| {
            try session.commit();
            return found;
        }
        const hour_ago = session.now - HOUR_MS;
        const in_chat = " where workspace_id=? and thread_id=? and ";
        const pending = "state='pending'";
        const recent = "created_tick>?";
        if (try count(conn, COUNT ++ in_chat ++ pending, .{ chat.workspace_id, chat.thread_id }) >= MAX_PENDING_PER_CHAT) return error.TooManyWaiting;
        if (try count(conn, COUNT ++ in_chat ++ "same_sha256=? and state='denied' and ended_tick>?", .{ chat.workspace_id, chat.thread_id, &same_sha, session.now - LIFETIME_MS }) >= MAX_SAME_DENIALS or
            try count(conn, COUNT ++ in_chat ++ "state='denied' and ended_tick>?", .{ chat.workspace_id, chat.thread_id, hour_ago }) >= MAX_DENIALS_PER_CHAT)
            return error.DeniedBefore;
        if (try count(conn, COUNT ++ in_chat ++ recent, .{ chat.workspace_id, chat.thread_id, hour_ago }) >= MAX_NEW_PER_CHAT) return error.TooManyRequests;
        if (request.starter != .person) {
            const behind = " where starter=? and ";
            if (try count(conn, COUNT ++ behind ++ pending, .{starter}) >= MAX_PENDING_PER_STARTER) return error.TooManyWaiting;
            if (try count(conn, COUNT ++ behind ++ recent, .{ starter, hour_ago }) >= MAX_NEW_PER_STARTER) return error.TooManyRequests;
        }
        // Chats nobody can place have a share of their own, so that crews can't
        // take it: one of them may be the person's.
        if (request.starter == .companion or request.starter == .chat) {
            const placed = " where starter not in ('person','unproven') and ";
            if (try count(conn, COUNT ++ placed ++ pending, .{}) >= MAX_PENDING_TOTAL) return error.TooManyWaiting;
            if (try count(conn, COUNT ++ placed ++ recent, .{hour_ago}) >= MAX_NEW_TOTAL) return error.TooManyRequests;
        }

        try conn.exec(
            \\insert into connection_approvals(id,connection_id,workspace_id,thread_id,starter,kind,action_sha256,same_sha256,shown_sha256,state,created_at_ms,created_tick,expires_tick)
            \\values(?,?,?,?,?,?,?,?,?,'pending',?,?,?)
        , .{ &id, request.connection_id, chat.workspace_id, chat.thread_id, starter, @tagName(request.kind), &action_sha, &same_sha, &shown_sha, session.wall, session.now, session.now + LIFETIME_MS });
        try conn.exec(
            "insert into connection_approval_content(id,account_id,account_label,summary,chain_json,action) values(?,?,?,?,?,?)",
            .{ &id, zqlite.blob(content.account_id), zqlite.blob(content.account_label), zqlite.blob(content.summary), zqlite.blob(content.chain_json), zqlite.blob(content.action) },
        );
        const before = try session.before(&same_sha, session.now);
        session.changed = true;
        try session.commit();
        return .{ .id = id, .state = .pending, .joined = false, .before = before };
    }

    /// Where a request stands, for the chat that asked. Strings live in
    /// `arena`. Works later too, until the ended row is pruned.
    pub fn collect(self: Approvals, arena: Allocator, id: []const u8, chat: Chat) Error!Status {
        return self.collectInner(arena, id, chat) catch |err| clean(err);
    }

    fn collectInner(self: Approvals, arena: Allocator, id: []const u8, chat: Chat) !Status {
        var session = try Session.begin(self, false);
        errdefer session.abandon();
        const row = try Row.load(session.conn, arena, id);
        try row.requireChat(chat);
        try session.commit();
        return .{ .state = row.state, .outcome = row.outcome, .expires_in_ms = @max(0, row.expires_tick - session.now) };
    }

    /// Waits until the person answered or the request ended, at most
    /// `timeout_ms`. Returns the state at that moment; `pending` means the time
    /// ran out and the caller can collect later. Call without holding locks.
    pub fn wait(self: Approvals, arena: Allocator, id: []const u8, chat: Chat, timeout_ms: i64) Error!Status {
        var threaded = std.Io.Threaded.init_single_threaded;
        const deadline = self.time.read(self.time.context).mono_ms + std.math.clamp(timeout_ms, 0, MAX_WAIT_MS);
        while (true) {
            const seen = self.book.signal.load(.acquire);
            const status = try self.collect(arena, id, chat);
            if (status.state != .pending and status.state != .running) return status;
            const left = deadline - self.time.read(self.time.context).mono_ms;
            if (left <= 0) return status;
            threaded.io().futexWaitTimeout(u32, &self.book.signal.raw, seen, .{ .duration = .{
                .raw = std.Io.Duration.fromMilliseconds(@min(left, WAIT_SLICE_MS)),
                .clock = .awake,
            } }) catch {};
        }
    }

    /// Takes an approval for its one run. At most one call ever succeeds for an
    /// id. Run `Run.action` as given, then call `Run.finish`; a run dropped
    /// without that ends as unknown. Call without holding locks.
    pub fn begin(self: Approvals, allocator: Allocator, id: []const u8, chat: Chat, recheck: Recheck) Error!Run {
        return self.beginInner(allocator, id, chat, recheck) catch |err| clean(err);
    }

    fn beginInner(self: Approvals, allocator: Allocator, id: []const u8, chat: Chat, recheck: Recheck) !Run {
        const arena_state = try allocator.create(std.heap.ArenaAllocator);
        arena_state.* = .init(allocator);
        errdefer {
            arena_state.deinit();
            allocator.destroy(arena_state);
        }
        const arena = arena_state.allocator();
        const token = try randomHex();
        const subject = try self.approvedSubject(arena, id, chat);

        // Outside the lock, and before the approval is used up: nothing has
        // happened yet if the daemon stops here.
        const allowed: ?bool = recheck.check(recheck.context, &subject) catch |err| failed: {
            note(err);
            break :failed null;
        };

        var session = try Session.begin(self, true);
        errdefer session.abandon();
        if (allowed == null) {
            const row = try Row.load(session.conn, arena, id);
            try session.commit();
            // It may have ended meanwhile.
            return if (row.state == .approved) error.CheckFailed else error.NotApproved;
        }
        if (allowed == false) {
            // Only if nobody else took it meanwhile: a started run stays.
            const dropped = try session.end("id=? and state='approved'", .{id}, .cancelled, "recheck_failed");
            try session.commit();
            return if (dropped > 0) error.NoLongerAllowed else error.NotApproved;
        }
        try session.conn.exec(
            "update connection_approvals set state='running', run_token=?, started_tick=? where id=? and state='approved' and run_token is null and expires_tick>?",
            .{ &token, session.now, id, session.now },
        );
        const taken = session.conn.changes() == 1;
        session.changed = session.changed or taken;
        try session.commit();
        if (!taken) return error.NotApproved;
        return .{
            .approvals = self,
            .arena = arena_state,
            .id = id[0..32].*,
            .token = token,
            .connection_id = subject.connection_id,
            .account_id = subject.account_id,
            .kind = subject.kind,
            .action = subject.action,
        };
    }

    fn approvedSubject(self: Approvals, arena: Allocator, id: []const u8, chat: Chat) !Subject {
        var session = try Session.begin(self, true);
        errdefer session.abandon();
        const row = try Row.load(session.conn, arena, id);
        try row.requireChat(chat);
        const content = if (row.state == .approved) try session.content(arena, &row) else null;
        // Also when refusing: this may have ended a request.
        try session.commit();
        const approved = content orelse return error.NotApproved;
        return .{
            .connection_id = row.connection_id,
            .account_id = approved.account_id,
            .kind = row.kind,
            .chat = .{ .workspace_id = row.workspace_id, .thread_id = row.thread_id },
            .chain = try approved.chain(arena),
            .action = approved.action,
        };
    }

    /// Withdraws one request of this chat that has not started.
    pub fn cancel(self: Approvals, id: []const u8, chat: Chat) Error!Cancelled {
        return self.cancelWhere("id=? and workspace_id=? and thread_id=?", .{ id, chat.workspace_id, chat.thread_id }, .agent) catch |err| clean(err);
    }

    /// For a chat whose access was turned off or lowered; do that first, so no
    /// new request slips in. A deleted or moved chat needs no call.
    pub fn cancelForChat(self: Approvals, chat: Chat) Error!Cancelled {
        return self.cancelWhere("workspace_id=? and thread_id=?", .{ chat.workspace_id, chat.thread_id }, .chat) catch |err| clean(err);
    }

    /// For a connection that was removed, signed out or signed in again, after
    /// that took effect.
    pub fn cancelForConnection(self: Approvals, connection_id: []const u8) Error!Cancelled {
        return self.cancelWhere("connection_id=?", .{connection_id}, .connection) catch |err| clean(err);
    }

    fn cancelWhere(self: Approvals, comptime where: []const u8, args: anytype, reason: CancelReason) !Cancelled {
        // Allowed while draining: withdrawing must not wait for a restart.
        var session = try Session.begin(self, false);
        errdefer session.abandon();
        const ended = try session.end(where ++ " and state in ('pending','approved')", args, .cancelled, @tagName(reason));
        const running = try count(session.conn, "select count(*) from connection_approvals where " ++ where ++ " and state='running'", args);
        try session.commit();
        return .{ .count = ended, .still_running = @intCast(running) };
    }

    /// Open requests, oldest first, without the action text.
    pub fn list(self: Approvals, arena: Allocator) Error![]const Item {
        return self.listInner(arena) catch |err| clean(err);
    }

    fn listInner(self: Approvals, arena: Allocator) ![]const Item {
        var session = try Session.begin(self, false);
        errdefer session.abandon();
        var ids: std.ArrayList([]const u8) = .empty;
        {
            var rows = try session.conn.rows("select id from connection_approvals where state in ('pending','approved','running') order by created_tick, rowid", .{});
            defer rows.deinit();
            while (rows.next()) |row| try ids.append(arena, try arena.dupe(u8, row.text(0)));
            if (rows.err) |err| return err;
        }
        var items: std.ArrayList(Item) = .empty;
        for (ids.items) |id| {
            const card = try session.card(arena, id);
            if (!card.item.state.ended()) try items.append(arena, card.item);
        }
        try session.commit();
        return items.items;
    }

    /// One card with everything the person must see before deciding.
    pub fn get(self: Approvals, arena: Allocator, id: []const u8) Error!Card {
        return self.getInner(arena, id) catch |err| clean(err);
    }

    fn getInner(self: Approvals, arena: Allocator, id: []const u8) !Card {
        var session = try Session.begin(self, false);
        errdefer session.abandon();
        const card = try session.card(arena, id);
        try session.commit();
        return card;
    }

    /// The person's answer to the card whose digest they were shown. The caller
    /// has to be sure a person is asking; see `connection_approval_rpc.zig`.
    pub fn decide(self: Approvals, id: []const u8, digest: []const u8, decision: Decision) Error!State {
        return self.decideInner(id, digest, decision) catch |err| clean(err);
    }

    fn decideInner(self: Approvals, id: []const u8, digest: []const u8, decision: Decision) !State {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena_state.deinit();
        var session = try Session.begin(self, true);
        errdefer session.abandon();
        const row = try Row.load(session.conn, arena_state.allocator(), id);
        var refusal: ?Error = null;
        if (row.state != .pending) {
            refusal = error.NotPending;
        } else if (!std.mem.eql(u8, row.shown_sha256, digest)) {
            refusal = error.DigestMismatch;
        } else switch (decision) {
            .approve => {
                try session.conn.exec(
                    "update connection_approvals set state='approved' where id=? and state='pending' and shown_sha256=? and expires_tick>?",
                    .{ id, digest, session.now },
                );
                if (session.conn.changes() != 1) return error.NotPending;
                session.changed = true;
            },
            .deny => if (try session.end("id=? and state='pending' and shown_sha256=?", .{ id, digest }, .denied, "denied") != 1) return error.NotPending,
        }
        // Also when refusing: `Session.begin` may just have ended the request.
        try session.commit();
        if (refusal) |err| return err;
        return if (decision == .approve) .approved else .denied;
    }

    /// Ends what ran out of time, also when nobody asks. Cheap when nothing is
    /// open, so the daemon's drain loop can call it every round.
    pub fn tick(self: Approvals) void {
        const mono = self.time.read(self.time.context).mono_ms;
        if (mono < self.book.next_tick_ms.load(.monotonic)) return;
        self.book.next_tick_ms.store(mono + TICK_MS, .monotonic);
        if (self.book.idle.load(.acquire) or self.neverUsed()) return;
        var session = Session.begin(self, false) catch return;
        session.commit() catch |err| {
            session.abandon();
            note(err);
        };
    }

    /// Whether the store has no request, not even an ended one. Then nothing
    /// is open and no words are left anywhere, so a daemon that never sees a
    /// connection does not write to the store for it.
    fn neverUsed(self: Approvals) bool {
        const opened = self.gate.open(self.gate.context, false) orelse return false;
        defer self.gate.close(self.gate.context, opened.token);
        const rows = count(opened.conn, "select exists(select 1 from connection_approvals)", .{}) catch return false;
        if (rows == 0) self.book.idle.store(true, .release);
        return rows == 0;
    }
};

/// One approved action, being carried out by the holder.
pub const Run = struct {
    approvals: Approvals,
    arena: *std.heap.ArenaAllocator,
    id: Id,
    token: Id,
    connection_id: []const u8,
    /// The account the person approved. Compare it with the sign-in at the
    /// moment that is taken: it may have changed since the check.
    account_id: []const u8,
    kind: Kind,
    /// Exactly the bytes the person approved.
    action: []const u8,
    settled: bool = false,

    /// `failed` means it certainly did not happen; when in doubt use `unknown`.
    /// `code` is a short machine code (a-z, 0-9, _) and must not carry text
    /// from the action or the service.
    pub fn finish(self: *Run, result: Result, code: []const u8) Error!void {
        if (!validCode(code)) return error.InvalidRequest;
        self.settle(result, code) catch |err| return clean(err);
    }

    fn settle(self: *Run, result: Result, code: []const u8) !void {
        if (self.settled) return error.NotRunning;
        var session = try Session.begin(self.approvals, false);
        errdefer session.abandon();
        const state: State = switch (result) {
            .done => .done,
            .failed => .failed,
            .unknown => .unknown,
        };
        const ended = try session.end("id=? and state='running' and run_token=?", .{ &self.id, &self.token }, state, code);
        try session.commit();
        self.settled = true;
        if (ended != 1) return error.NotRunning;
    }

    pub fn deinit(self: *Run) void {
        // If even this write fails, the sweep or the next start does the same.
        if (!self.settled) self.settle(.unknown, "lost") catch |err| note(err);
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self.arena);
        self.* = undefined;
    }
};

/// One transaction on the store, with everything overdue already ended.
const Session = struct {
    approvals: Approvals,
    conn: zqlite.Conn,
    token: *anyopaque,
    /// Approval age clock, see `Clock`.
    now: i64 = 0,
    wall: i64 = 0,
    old_secure_delete: i64,
    old_synchronous: i64,
    in_transaction: bool = false,
    changed: bool = false,
    wiped: bool = false,

    fn begin(approvals: Approvals, new_work: bool) !Session {
        const gate = approvals.gate;
        const opened = gate.open(gate.context, new_work) orelse return error.StoreUnavailable;
        errdefer gate.close(gate.context, opened.token);
        const conn = opened.conn;
        var self: Session = .{
            .approvals = approvals,
            .conn = conn,
            .token = opened.token,
            .old_secure_delete = try count(conn, "pragma secure_delete", .{}),
            .old_synchronous = try count(conn, "pragma synchronous", .{}),
        };
        errdefer self.release();
        // Ended content is overwritten, not just unlinked. A commit survives a
        // power cut: a lost "running" would let the same approval run twice.
        try conn.execNoArgs("pragma secure_delete=on; pragma synchronous=full; begin immediate;");
        self.in_transaction = true;
        const book = approvals.book;
        const time = approvals.time.read(approvals.time.context);
        try advanceClock(book, conn, time);
        self.now = book.clock.?.tick;
        self.wall = time.wall_ms;
        if (!book.recovered) {
            // This process started none of these runs.
            _ = try self.end("state='running'", .{}, .unknown, "restarted");
            if (book.clock_went_back) _ = try self.end("state in ('pending','approved')", .{}, .expired, "clock_went_back");
        }
        // Here and not where chats are moved and deleted, so no such place can
        // be missed. A turn counts, as its chat may not be saved yet.
        _ = try self.end("state in ('pending','approved')" ++
            " and not exists (select 1 from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=connection_approvals.workspace_id and t.local_thread_id=connection_approvals.thread_id)" ++
            " and not exists (select 1 from chat_turns c where c.workspace_id=connection_approvals.workspace_id and c.local_thread_id=connection_approvals.thread_id)", .{}, .cancelled, "chat_gone");
        _ = try self.end("state in ('pending','approved') and expires_tick<=?", .{self.now}, .expired, "expired");
        _ = try self.end("state='running' and started_tick<=?", .{self.now - RUN_LIMIT_MS}, .unknown, "no_answer");
        return self;
    }

    fn findOpen(self: *Session, same_sha256: []const u8) !?Asked {
        const row = (try self.conn.row("select id, state, created_tick from connection_approvals where same_sha256=? and state in ('pending','approved','running') limit 1", .{same_sha256})) orelse return null;
        defer row.deinit();
        if (row.text(0).len != 32) return error.StoreUnavailable;
        return .{
            .id = row.text(0)[0..32].*,
            .state = std.meta.stringToEnum(State, row.text(1)) orelse return error.StoreUnavailable,
            .joined = true,
            .before = try self.before(same_sha256, row.int(2)),
        };
    }

    /// The last run of the same action before a card made at `created_tick`.
    /// Counted from the card, so its warning does not go away while it waits.
    fn before(self: *Session, same_sha256: []const u8, created_tick: i64) !?Before {
        const row = (try self.conn.row(
            "select state, ended_at_ms, ended_tick from connection_approvals where same_sha256=? and state in ('done','unknown') and ended_tick between ? and ? order by ended_tick desc, rowid desc limit 1",
            .{ same_sha256, created_tick - WARN_BEFORE_MS, created_tick },
        )) orelse return null;
        defer row.deinit();
        return .{
            .state = std.meta.stringToEnum(State, row.text(0)) orelse return error.StoreUnavailable,
            .ended_at_ms = row.int(1),
            .age_ms = self.now - row.int(2),
        };
    }

    /// Ends every row matching `where` and overwrites what its card said.
    fn end(self: *Session, comptime where: []const u8, args: anytype, state: State, outcome: []const u8) !usize {
        std.debug.assert(state.ended());
        try self.conn.exec(
            "update connection_approvals set state=?, outcome=?, ended_at_ms=?, ended_tick=?, run_token=null where " ++ where,
            .{ @tagName(state), outcome, self.wall, self.now } ++ args,
        );
        const ended = self.conn.changes();
        if (ended == 0) return 0;
        self.changed = true;
        self.wiped = true;
        const gone = " where id in (select id from connection_approvals where ended_tick is not null)";
        try self.conn.exec("update connection_approval_content set account_id=zeroblob(length(account_id)), account_label=zeroblob(length(account_label))," ++
            " summary=zeroblob(length(summary)), chain_json=zeroblob(length(chain_json)), action=zeroblob(length(action))" ++ gone, .{});
        try self.conn.exec("delete from connection_approval_content" ++ gone, .{});
        try self.conn.exec("delete from connection_approvals where ended_tick<=?", .{self.now - KEEP_ENDED_MS});
        try self.conn.exec("delete from connection_approvals where id in (select id from connection_approvals where ended_tick is not null order by ended_tick desc, rowid desc limit -1 offset ?)", .{MAX_KEPT_ENDED});
        return ended;
    }

    /// The words of an open request. If they no longer match the digest nobody
    /// may see or run them: the request is cancelled and this returns null.
    fn content(self: *Session, arena: Allocator, row: *const Row) !?Content {
        return Content.load(self.conn, arena, row) catch |err| {
            if (err != error.Damaged) return err;
            _ = try self.end("id=? and state in ('pending','approved')", .{row.id}, .cancelled, "damaged");
            return null;
        };
    }

    fn card(self: *Session, arena: Allocator, id: []const u8) !Card {
        var row = try Row.load(self.conn, arena, id);
        var found: ?Content = null;
        if (!row.state.ended()) {
            found = try self.content(arena, &row);
            if (found == null) row = try Row.load(self.conn, arena, id);
        }
        var item: Item = .{
            .id = row.id,
            .connection_id = row.connection_id,
            .workspace_id = row.workspace_id,
            .thread_id = row.thread_id,
            .kind = row.kind,
            .state = row.state,
            .outcome = row.outcome,
            .created_at_ms = row.created_at_ms,
            .age_ms = self.now - row.created_tick,
            .expires_in_ms = @max(0, row.expires_tick - self.now),
        };
        const shown = found orelse return .{ .item = item };
        item.account_label = shown.account_label;
        item.summary = shown.summary;
        item.chain = try shown.chain(arena);
        item.before = try self.before(row.same_sha256, row.created_tick);
        const action = try markedAction(arena, shown.action);
        const fields = try card_text.fieldsAlloc(arena, shown.action, ACTION_TEXT);
        return .{
            .item = item,
            .fields = if (fields) |listed| listed.items else null,
            .action = action.text,
            .action_length = std.unicode.utf8CountCodepoints(shown.action) catch return error.StoreUnavailable,
            .digest = row.shown_sha256,
            .marked = action.marks > 0 or (fields != null and fields.?.marks > 0) or hasMark(shown.account_label) or hasMark(shown.summary) or hasMark(shown.chain_json),
        };
    }

    fn commit(self: *Session) !void {
        const book = self.approvals.book;
        const save_clock = self.changed or self.now - book.clock_saved_tick >= CLOCK_SAVE_MS;
        if (save_clock) try self.conn.exec(
            "insert into connection_approval_clock(one,tick_ms,wall_ms) values(1,?,?) on conflict(one) do update set tick_ms=excluded.tick_ms, wall_ms=excluded.wall_ms",
            .{ self.now, self.wall },
        );
        const open = try count(self.conn, "select count(*) from connection_approvals where state in ('pending','approved','running')", .{});
        try self.conn.execNoArgs("commit");
        self.in_transaction = false;
        if (save_clock) book.clock_saved_tick = self.now;
        book.recovered = true;
        book.clock_went_back = false;
        if (self.wiped or book.scrub_due.load(.acquire)) book.scrub_due.store(!emptyLog(self.conn), .release);
        book.idle.store(open == 0 and !book.scrub_due.load(.acquire), .release);
        self.release();
        self.approvals.gate.close(self.approvals.gate.context, self.token);
        if (self.changed) book.announce();
    }

    /// For error paths; does nothing after a commit.
    fn abandon(self: *Session) void {
        if (!self.in_transaction) return;
        self.release();
        self.approvals.gate.close(self.approvals.gate.context, self.token);
    }

    /// The connection is shared with the rest of the store: leave it as found.
    fn release(self: *Session) void {
        if (self.in_transaction) self.conn.rollback();
        self.in_transaction = false;
        var buffer: [96]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(&buffer, "pragma secure_delete={d}; pragma synchronous={d};", .{ self.old_secure_delete, self.old_synchronous }, 0) catch unreachable;
        self.conn.execNoArgs(sql) catch |err| note(err);
    }
};

fn advanceClock(book: *Book, conn: zqlite.Conn, time: Time) !void {
    if (book.clock) |*clock| {
        const step = @max(time.mono_ms - clock.mono, time.wall_ms - clock.wall, 0);
        clock.* = .{ .tick = clock.tick + step, .wall = time.wall_ms, .mono = time.mono_ms };
        return;
    }
    var tick = time.wall_ms;
    if (try conn.row("select tick_ms, wall_ms from connection_approval_clock where one=1", .{})) |row| {
        defer row.deinit();
        const step = time.wall_ms - row.int(1);
        if (step < -CLOCK_SLACK_MS) book.clock_went_back = true;
        tick = row.int(0) + @max(step, 0);
        book.clock_saved_tick = row.int(0);
    }
    book.clock = .{ .tick = tick, .wall = time.wall_ms, .mono = time.mono_ms };
}

/// Ended content is also in the write-ahead log until that is emptied. False
/// when a reader is in the way; the next tick tries again.
fn emptyLog(conn: zqlite.Conn) bool {
    conn.busyTimeout(SCRUB_BUSY_MS) catch return false;
    defer conn.busyTimeout(schema.BUSY_TIMEOUT_MS) catch |err| note(err);
    const row = (conn.row("pragma wal_checkpoint(truncate)", .{}) catch return false) orelse return false;
    defer row.deinit();
    return row.int(0) == 0;
}

/// The words on a card. Labels and summary are stored as shown; the action is
/// stored as it will run and marked when read for a card.
const Content = struct {
    account_id: []const u8,
    account_label: []const u8,
    summary: []const u8,
    chain_json: []const u8,
    action: []const u8,

    fn fromAsk(arena: Allocator, request: Ask) !Content {
        for ([_][]const u8{ request.connection_id, request.account_id, request.chat.workspace_id, request.chat.thread_id }) |id|
            if (!validId(id)) return error.InvalidRequest;
        if (request.action.len == 0 or request.chain.len > MAX_CHAIN) return error.InvalidRequest;
        _ = try markedAction(arena, request.action);
        const links = try arena.alloc(Link, request.chain.len);
        for (links, request.chain) |*link, source| {
            if (!validId(source.id)) return error.InvalidRequest;
            link.* = .{ .id = source.id, .name = try oneLine(arena, source.name, MAX_LABEL_BYTES) };
        }
        return .{
            .account_id = request.account_id,
            .account_label = try oneLine(arena, request.account_label, MAX_LABEL_BYTES),
            .summary = try oneLine(arena, request.summary, MAX_SUMMARY_BYTES),
            .chain_json = try std.json.Stringify.valueAlloc(arena, links, .{}),
            .action = request.action,
        };
    }

    fn load(conn: zqlite.Conn, arena: Allocator, row: *const Row) !Content {
        const found = (try conn.row("select account_id,account_label,summary,chain_json,action from connection_approval_content where id=?", .{row.id})) orelse return error.Damaged;
        defer found.deinit();
        const self: Content = .{
            .account_id = try arena.dupe(u8, found.blob(0)),
            .account_label = try arena.dupe(u8, found.blob(1)),
            .summary = try arena.dupe(u8, found.blob(2)),
            .chain_json = try arena.dupe(u8, found.blob(3)),
            .action = try arena.dupe(u8, found.blob(4)),
        };
        const action_sha = hexSha256(self.action);
        const shown_sha = shownDigest(row.id, row.connection_id, row.kind, .{ .workspace_id = row.workspace_id, .thread_id = row.thread_id }, self, &action_sha);
        if (!std.mem.eql(u8, &shown_sha, row.shown_sha256)) return error.Damaged;
        return self;
    }

    fn chain(self: Content, arena: Allocator) ![]const Link {
        return std.json.parseFromSliceLeaky([]const Link, arena, self.chain_json, .{ .allocate = .alloc_always });
    }
};

const Row = struct {
    id: []const u8,
    connection_id: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
    kind: Kind,
    state: State,
    same_sha256: []const u8,
    shown_sha256: []const u8,
    created_at_ms: i64,
    created_tick: i64,
    expires_tick: i64,
    outcome: []const u8,

    fn load(conn: zqlite.Conn, arena: Allocator, id: []const u8) !Row {
        const row = (try conn.row("select id,connection_id,workspace_id,thread_id,kind,state,same_sha256,shown_sha256,created_at_ms,created_tick,expires_tick,outcome from connection_approvals where id=?", .{id})) orelse return error.NotFound;
        defer row.deinit();
        return .{
            .id = try arena.dupe(u8, row.text(0)),
            .connection_id = try arena.dupe(u8, row.text(1)),
            .workspace_id = try arena.dupe(u8, row.text(2)),
            .thread_id = try arena.dupe(u8, row.text(3)),
            .kind = std.meta.stringToEnum(Kind, row.text(4)) orelse return error.StoreUnavailable,
            .state = std.meta.stringToEnum(State, row.text(5)) orelse return error.StoreUnavailable,
            .same_sha256 = try arena.dupe(u8, row.text(6)),
            .shown_sha256 = try arena.dupe(u8, row.text(7)),
            .created_at_ms = row.int(8),
            .created_tick = row.int(9),
            .expires_tick = row.int(10),
            .outcome = try arena.dupe(u8, row.text(11)),
        };
    }

    /// Another chat learns nothing, not even that the id exists.
    fn requireChat(self: *const Row, chat: Chat) !void {
        if (!std.mem.eql(u8, self.workspace_id, chat.workspace_id) or !std.mem.eql(u8, self.thread_id, chat.thread_id)) return error.NotFound;
    }
};

fn oneLine(arena: Allocator, value: []const u8, max_bytes: usize) ![]const u8 {
    if (value.len == 0) return error.InvalidRequest;
    return (try card_text.markAlloc(arena, value, .{ .max_bytes = max_bytes, .max_marked_bytes = max_bytes * 4 })).text;
}

fn hasMark(value: []const u8) bool {
    return std.mem.indexOf(u8, value, card_text.MARK_START) != null;
}

fn markedAction(arena: Allocator, action: []const u8) !card_text.Marked {
    return card_text.markAlloc(arena, action, ACTION_TEXT);
}

/// Two requests with the same value would do the same thing for the same chat.
/// Leaves out what an agent may word differently on a retry.
fn sameDigest(connection_id: []const u8, kind: Kind, chat: Chat, account_id: []const u8, action_sha256: []const u8) [64]u8 {
    return hexDigest(&.{
        "verde.connection.approval.same.v1",
        connection_id,
        account_id,
        @tagName(kind),
        chat.workspace_id,
        chat.thread_id,
        action_sha256,
    });
}

/// What a decision has to name: everything on the card. The id is part of it,
/// so an answer to one card never fits another, even for the same action.
fn shownDigest(id: []const u8, connection_id: []const u8, kind: Kind, chat: Chat, content: Content, action_sha256: []const u8) [64]u8 {
    return hexDigest(&.{
        "verde.connection.approval.shown.v1",
        id,
        connection_id,
        content.account_id,
        content.account_label,
        @tagName(kind),
        content.summary,
        chat.workspace_id,
        chat.thread_id,
        content.chain_json,
        action_sha256,
    });
}

/// SHA-256 over length-prefixed fields, so no two field lists share bytes.
fn hexDigest(fields: []const []const u8) [64]u8 {
    var hasher = Sha256.init(.{});
    for (fields) |value| {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, value.len, .big);
        hasher.update(&length);
        hasher.update(value);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn hexSha256(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn randomHex() !Id {
    var threaded = std.Io.Threaded.init_single_threaded;
    var bytes: [16]u8 = undefined;
    std.Io.randomSecure(threaded.io(), &bytes) catch return error.StoreUnavailable;
    return std.fmt.bytesToHex(bytes, .lower);
}

fn validId(value: []const u8) bool {
    if (value.len == 0 or value.len > MAX_ID_BYTES) return false;
    for (value) |byte| if (byte <= 0x20 or byte >= 0x7F) return false;
    return true;
}

fn validCode(value: []const u8) bool {
    if (value.len == 0 or value.len > MAX_CODE_BYTES) return false;
    for (value) |byte| if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '_') return false;
    return true;
}

fn count(conn: zqlite.Conn, sql: []const u8, args: anytype) !i64 {
    const row = (try conn.row(sql, args)) orelse return error.StoreUnavailable;
    defer row.deinit();
    return row.int(0);
}

/// Store errors become one error, so no database text reaches a caller.
fn clean(err: anyerror) Error {
    return switch (err) {
        error.InvalidRequest, error.InvalidText => error.InvalidRequest,
        error.RequestTooLarge, error.TextTooLong => error.RequestTooLarge,
        error.TooManyWaiting => error.TooManyWaiting,
        error.TooManyRequests => error.TooManyRequests,
        error.DeniedBefore => error.DeniedBefore,
        error.NotFound => error.NotFound,
        error.DigestMismatch => error.DigestMismatch,
        error.NotPending => error.NotPending,
        error.NotApproved => error.NotApproved,
        error.NoLongerAllowed => error.NoLongerAllowed,
        error.CheckFailed => error.CheckFailed,
        error.NotRunning => error.NotRunning,
        error.OutOfMemory => error.OutOfMemory,
        else => error.StoreUnavailable,
    };
}

/// The only log line of this module: an error name, never request data.
fn note(err: anyerror) void {
    log.warn("connection approvals: {s}", .{@errorName(err)});
}

test {
    _ = @import("connection_approvals_test.zig");
}
