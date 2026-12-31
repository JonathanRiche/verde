//! Durable, device-bound sealed push outbox. Call storage APIs under the store mutex;
//! network delivery must run without either the store or daemon mutex held.
const std = @import("std");
const builtin = @import("builtin");
const zqlite = @import("zqlite");
const headless = @import("headless");
const access_store = @import("access_store.zig");
const seal = headless.push_seal;

/// Production push relay (verde-cloud `services/push-relay`, C-02). `push.relay_url` in the
/// config overrides it; an empty string turns sending off (rows stay queued).
pub const DEFAULT_RELAY_URL: []const u8 = "https://verde-push-prod.blinkx.workers.dev";
pub const MAX_PLAINTEXT_BYTES = 2560;
pub const MAX_ATTEMPTS = 8;
pub const PRIORITY_ORDINARY: i64 = 0;
pub const PRIORITY_DIRECT_COMPANION: i64 = 1;
/// Serve at most this many consecutive direct-companion pushes before giving
/// one fair delivery slot to due ordinary/crew traffic (prevents starvation
/// under sustained companion arrivals while still jumping ahead of crew bursts).
pub const MAX_CONSECUTIVE_PRIORITY: u8 = 3;
const MAX_PENDING_OUTBOX_ROWS: i64 = 4096;
const MAX_RELAY_BODY_BYTES = 4096;
// Include JSON quotes/escaping: the worst-case envelope plus the 64-byte
// collapse id and these field separators must still fit one 4 KiB body.
const MAX_TOKEN_JSON_BYTES = MAX_RELAY_BODY_BYTES - seal.envelopeLen(MAX_PLAINTEXT_BYTES) - 64 - "{\"send_token\":,\"ciphertext\":\"\",\"collapse_id\":\"\"}".len;
// A chat alert can survive a short outage. After a day its event remains in chat history.
const MAX_PENDING_AGE_MS = std.time.ms_per_day;
const RETENTION_MS = 7 * std.time.ms_per_day;

pub fn validateRelayUrl(value: []const u8) !void {
    if (value.len == 0) return;
    if (value.len > 2048) return error.InvalidPushRelayUrl;
    for (value) |c| if (c < 0x21 or c > 0x7e or c == '\\') return error.InvalidPushRelayUrl;
    const uri = std.Uri.parse(value) catch return error.InvalidPushRelayUrl;
    if (!std.mem.eql(u8, uri.scheme, "https") or uri.host == null or uri.host.?.isEmpty() or
        uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or
        (!uri.path.isEmpty() and !std.mem.eql(u8, uri.path.percent_encoded, "/"))) return error.InvalidPushRelayUrl;
}

/// Validate even when push is disabled: malformed config must never silently send elsewhere.
pub fn relayUrlFromConfig(root: std.json.Value) ![]const u8 {
    if (root != .object) return error.InvalidPushRelayUrl;
    const push = root.object.get("push") orelse return DEFAULT_RELAY_URL;
    if (push != .object) return error.InvalidPushRelayUrl;
    const url = push.object.get("relay_url") orelse return DEFAULT_RELAY_URL;
    if (url == .null) return DEFAULT_RELAY_URL;
    if (url != .string) return error.InvalidPushRelayUrl;
    try validateRelayUrl(url.string);
    return url.string;
}

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(
        \\create table if not exists device_push_registrations (
        \\ device_id text primary key, platform text not null, send_token text not null, public_key blob not null check(length(public_key)=32));
        \\create table if not exists device_push_outbox (
        \\ id integer primary key autoincrement, device_id text not null references device_push_registrations(device_id) on delete cascade,
        \\ kind text not null, dedupe_key text not null, sealed_payload text not null,
        \\ attempts integer not null default 0, next_attempt_at integer not null,
        \\ done integer not null default 0, created_at integer not null,
        \\ priority integer not null default 0,
        \\ unique(device_id, kind, dedupe_key));
        \\create index if not exists device_push_due on device_push_outbox(done, next_attempt_at);
        \\create trigger if not exists device_push_revoke after update of revoked_at_ms on runtime_devices
        \\ when new.revoked_at_ms is not null begin delete from device_push_registrations where device_id = new.device_id; end;
        \\create trigger if not exists device_push_connect_revoke after update of revoked_at_ms on runtime_connect_devices
        \\ when new.revoked_at_ms is not null begin delete from device_push_registrations where device_id = new.device_id; end;
        \\create trigger if not exists device_push_delete after delete on runtime_devices
        \\ begin delete from device_push_registrations where device_id = old.device_id; end;
        \\create trigger if not exists device_push_connect_delete after delete on runtime_connect_devices
        \\ begin delete from device_push_registrations where device_id = old.device_id; end;
    );
    // Existing databases created before `priority` gain the column in place
    // without a schema version bump.
    conn.execNoArgs("alter table device_push_outbox add column priority integer not null default 0") catch {};
    try conn.execNoArgs("create index if not exists device_push_due_priority on device_push_outbox(done, priority desc, next_attempt_at, id)");
}

pub fn register(conn: zqlite.Conn, allocator: std.mem.Allocator, io: std.Io, device_id: []const u8, platform: []const u8, token: []const u8, public_key: []const u8) !void {
    _ = try access_store.authorizeDevice(conn, device_id, &.{"device:write"});
    if ((!std.mem.eql(u8, platform, "android") and !std.mem.eql(u8, platform, "ios")) or token.len == 0 or token.len > MAX_TOKEN_JSON_BYTES - 2) return error.InvalidParams;
    for (token) |c| if (c < 0x21 or c > 0x7e) return error.InvalidParams;
    const encoded_token = try std.json.Stringify.valueAlloc(allocator, token, .{});
    defer {
        std.crypto.secureZero(u8, encoded_token);
        allocator.free(encoded_token);
    }
    if (encoded_token.len > MAX_TOKEN_JSON_BYTES) return error.InvalidParams;
    var key: [32]u8 = undefined;
    if (public_key.len != 43) return error.InvalidPublicKey;
    std.base64.url_safe_no_pad.Decoder.decode(&key, public_key) catch return error.InvalidPublicKey;
    var canonical: [43]u8 = undefined;
    if (!std.mem.eql(u8, std.base64.url_safe_no_pad.Encoder.encode(&canonical, &key), public_key)) return error.InvalidPublicKey;
    const probe = seal.seal(allocator, io, key, "") catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidPublicKey,
    };
    allocator.free(probe);
    if (try conn.row("select platform,send_token,public_key from device_push_registrations where device_id=?1", .{device_id})) |record| {
        var row = record;
        defer row.deinit();
        if (std.mem.eql(u8, row.text(0), platform) and std.mem.eql(u8, row.text(1), token) and std.mem.eql(u8, row.blob(2), &key)) return;
    }
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    // Token/key rotation discards ciphertext sealed for the previous installation.
    try unregister(conn, device_id);
    try conn.exec("insert into device_push_registrations values (?1, ?2, ?3, ?4)", .{ device_id, platform, token, zqlite.blob(&key) });
    try conn.commit();
}

pub fn unregister(conn: zqlite.Conn, device_id: []const u8) !void {
    try conn.exec("delete from device_push_registrations where device_id = ?1", .{device_id});
}

pub const Payload = struct {
    runtime_id: []const u8,
    workspace_id: []const u8 = "",
    thread_id: []const u8 = "",
    turn_id: []const u8 = "",
    /// The request an approval is about: a turn can ask more than once, and each
    /// one is a notification of its own. It is sealed without `turn_id`, so the
    /// request is named here or nowhere.
    approval: ?seal.Approval = null,
    kind: []const u8,
    title: []const u8,
    snippet: []const u8 = "",
    /// Set when the notification is about a companion's own thread or one of
    /// its crew chats; phones draw the avatar from these fields.
    companion: ?CompanionRef = null,
    /// Structured input needs a separate alert for each card within a turn.
    question_id: ?[]const u8 = null,
    quick_answers: ?[]const seal.QuickAnswer = null,
    /// The browser sign-in to open (docs/web-sign-in.md). Goes only to phones
    /// that may answer it.
    sign_in_request_id: ?[]const u8 = null,
    /// "companion" whenever `companion` is set: a tap opens that companion's
    /// chat (Companions tab), never the thread above, which for a crew push is
    /// the crew child (secondary info). Null for ordinary notifications.
    target: ?[]const u8 = null,
};

pub const CompanionRef = struct {
    id: []const u8,
    name: []const u8,
    look: []const u8,
    shape: []const u8,
    color: []const u8,
    /// The thread is a crew chat under the companion, not its own thread.
    crew: bool = false,
    /// The companion's own chat (the tap target), in the Companions workspace.
    workspace_id: []const u8 = "",
    thread_id: []const u8 = "",
};

/// An agent's own id of 100 characters, and the mark that the daemon adds to a
/// request's (`approvalIdAlloc` in terminal/sessionizer.zig).
const MAX_ID_BYTES = 100 + 13;

/// `id` can go into a payload and into the phone's dedupe key.
fn shortId(id: []const u8) bool {
    if (id.len == 0 or id.len > MAX_ID_BYTES) return false;
    for (id) |c| if (c < 0x21 or c > 0x7e) return false;
    return true;
}

/// Trim whole UTF-8 codepoints, accounting for JSON escaping before sealing.
pub fn encodePayload(allocator: std.mem.Allocator, payload: Payload) ![]u8 {
    var bounded = payload;
    bounded.snippet = snippetPrefix(bounded.snippet);
    if (std.mem.eql(u8, bounded.kind, "approval_pending")) bounded.turn_id = "";
    if (bounded.approval) |approval| if (!shortId(approval.turn_id) or !shortId(approval.call_id)) {
        bounded.approval = null;
    };
    while (true) {
        // Approve belongs to the whole text only.
        if (bounded.approval) |*approval| {
            if (bounded.snippet.len != payload.snippet.len) approval.whole = false;
        }
        const bytes = try std.json.Stringify.valueAlloc(allocator, bounded, .{ .emit_null_optional_fields = false });
        if (bytes.len <= MAX_PLAINTEXT_BYTES) return bytes;
        const excess = bytes.len - MAX_PLAINTEXT_BYTES;
        allocator.free(bytes);
        // Drop buttons before truncating the question they would answer.
        if (bounded.quick_answers != null) {
            bounded.quick_answers = null;
            continue;
        }
        if (bounded.snippet.len > 0) bounded.snippet = trimBytes(bounded.snippet, excess) else if (bounded.title.len > 0) bounded.title = trimBytes(bounded.title, excess) else return error.PushPayloadTooLarge;
    }
}

/// A button submits the whole form. Never offer it on a partial answer.
fn quickAnswers(arena: std.mem.Allocator, questions: std.json.Value) !?[]const seal.QuickAnswer {
    if (questions.array.items.len != 1) return null;
    const q = questions.array.items[0].object;
    const kind = q.get("kind").?.string;
    if (!std.mem.eql(u8, kind, "single") and !std.mem.eql(u8, kind, "yes_no")) return null;
    const options = q.get("options").?.array.items;
    const choices = try arena.alloc(seal.QuickAnswer, @min(3, options.len));
    for (choices, options[0..choices.len]) |*choice, opt| {
        choice.* = .{ .id = q.get("id").?.string, .option_id = opt.object.get("id").?.string, .label = opt.object.get("label").?.string };
    }
    return choices;
}

/// Read the owning companion's preferences even after a crew question has
/// escalated. Only accept cards already projected onto their human destination.
pub fn enqueueQuestion(conn: zqlite.Conn, arena: std.mem.Allocator, io: std.Io, runtime_id: []const u8, card: @import("chat_questions.zig").Card, now_ms: i64, local_minute: ?u16) !void {
    const companions = @import("companions.zig");
    const direct = try companions.idForThread(conn, arena, card.workspace_id, card.thread_id);
    if (card.companion_id) |expected| {
        if (!std.mem.eql(u8, direct orelse return, expected)) return;
    }
    if (direct) |id| {
        const settings = try @import("companion_decisions.zig").getSettings(conn, arena, id, null);
        if (!settings.reminders_enabled or !settings.push_reminders_enabled or settings.inQuietHours(local_minute)) return;
    }
    var payload: Payload = .{
        .runtime_id = runtime_id,
        .workspace_id = card.workspace_id,
        .thread_id = card.thread_id,
        .turn_id = card.turn_id,
        .question_id = card.id,
        .kind = "input_needed",
        .title = card.title,
        .snippet = card.ask orelse card.questions.array.items[0].object.get("question").?.string,
        .quick_answers = try quickAnswers(arena, card.questions),
    };
    // Preserve normal fair-queue priority for direct companion alerts only.
    if (direct != null) try @import("companion_ops.zig").decoratePush(conn, arena, &payload);
    try enqueueAttention(conn, arena, io, payload, now_ms);
}

/// Fan out under the store mutex. Never persist unsealed notification content.
pub fn enqueueAttention(conn: zqlite.Conn, allocator: std.mem.Allocator, io: std.Io, payload: Payload, now_ms: i64) !void {
    const dedupe = if (payload.question_id) |id|
        try std.fmt.allocPrint(allocator, "question:{s}", .{id})
    else if (payload.sign_in_request_id) |id|
        try std.fmt.allocPrint(allocator, "sign_in:{s}", .{id})
    else if (payload.approval) |approval| blk: {
        // The id is the agent's own, of any length.
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(approval.call_id, &digest, .{});
        break :blk try std.fmt.allocPrint(allocator, "{s}:{s}:{x}", .{ approval.turn_id, payload.kind, digest[0..16] });
    } else try std.fmt.allocPrint(allocator, "{s}:{s}", .{ payload.turn_id, payload.kind });
    defer allocator.free(dedupe);
    // Only registered, unrevoked devices are eligible. Recent credential use is not a reliable
    // "looking at the app" signal (the app holds its socket for a while after it is backgrounded),
    // so the phone decides: it drops a push for the chat already on screen.
    var rows = try conn.rows(
        \\select r.device_id,d.scopes from device_push_registrations r join (
        \\ select device_id,revoked_at_ms,scopes from runtime_devices
        \\ union all select device_id,revoked_at_ms,scopes from runtime_connect_devices
        \\) d using(device_id) where d.revoked_at_ms is null
    , .{});
    defer rows.deinit();
    while (rows.next()) |row| {
        var device_payload = payload;
        if (payload.sign_in_request_id != null)
            allocator.free((try access_store.signInApproverAlloc(allocator, conn, row.text(0))) orelse continue);
        if (payload.question_id != null) {
            const access = headless.access_protocol;
            const scopes = row.int(1);
            if (scopes & access.scopeBit(.chat_read) == 0) continue;
            if (scopes & access.scopeBit(.chat_write) == 0) device_payload.quick_answers = null;
        }
        _ = try enqueue(conn, allocator, io, row.text(0), dedupe, device_payload, now_ms);
    }
    if (rows.err) |err| return err;
}

/// Notification preview text: Markdown flattened to plain prose (no `**`,
/// backticks, heading/quote/list markers, link targets) with runs of
/// whitespace collapsed to one space. The caller still caps the length.
pub fn plainPreviewAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var in_fence = false;
    while (lines.next()) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "```") or std.mem.startsWith(u8, line, "~~~")) {
            in_fence = !in_fence;
            continue;
        }
        // Block markers at the start of a line.
        while (line.len > 0 and (line[0] == '#' or line[0] == '>')) line = std.mem.trimStart(u8, line[1..], " ");
        if (line.len >= 2 and (line[0] == '-' or line[0] == '*' or line[0] == '+') and line[1] == ' ') line = line[2..];
        if (std.mem.indexOfScalar(u8, line, '.')) |dot| {
            if (dot > 0 and dot <= 3 and dot + 1 < line.len and line[dot + 1] == ' ' and allDigits(line[0..dot])) line = line[dot + 2 ..];
        }
        if (line.len == 0) continue;
        if (out.items.len > 0) try out.append(allocator, ' ');
        var i: usize = 0;
        while (i < line.len) {
            const c = line[i];
            if (c == '*' or c == '_' or c == '`' or c == '~') {
                // Emphasis/code markers: drop runs of them (keeps snake_case words intact).
                const word_inner = c == '_' and i > 0 and i + 1 < line.len and std.ascii.isAlphanumeric(line[i - 1]) and std.ascii.isAlphanumeric(line[i + 1]);
                if (!word_inner) {
                    i += 1;
                    continue;
                }
            }
            if (c == '!' and i + 1 < line.len and line[i + 1] == '[') {
                i += 1;
                continue;
            }
            if (c == '[') {
                // [label](target) → label
                if (std.mem.indexOfScalarPos(u8, line, i, ']')) |close| {
                    if (close + 1 < line.len and line[close + 1] == '(') {
                        if (std.mem.indexOfScalarPos(u8, line, close + 1, ')')) |end| {
                            try out.appendSlice(allocator, line[i + 1 .. close]);
                            i = end + 1;
                            continue;
                        }
                    }
                }
            }
            if (c == ' ' or c == '\t') {
                if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(allocator, ' ');
                i += 1;
                continue;
            }
            try out.append(allocator, c);
            i += 1;
        }
    }
    _ = &in_fence;
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
    return out.toOwnedSlice(allocator);
}

fn allDigits(value: []const u8) bool {
    for (value) |c| if (!std.ascii.isDigit(c)) return false;
    return value.len > 0;
}

test "push preview flattens markdown and collapses whitespace" {
    const a = std.testing.allocator;
    const got = try plainPreviewAlloc(a, "**Android is ready to test.** It's on `Play`.\n\n- Item one\n1. Two\n## Heading\nSee [the run](https://x.y/z) and snake_case_name.");
    defer a.free(got);
    try std.testing.expectEqualStrings("Android is ready to test. It's on Play. Item one Two Heading See the run and snake_case_name.", got);
}

/// A character here is one Unicode codepoint; never split a UTF-8 sequence.
fn snippetPrefix(value: []const u8) []const u8 {
    var end: usize = 0;
    var count: usize = 0;
    while (end < value.len and count < 200) : (count += 1) {
        const len = std.unicode.utf8ByteSequenceLength(value[end]) catch break;
        if (end + len > value.len) break;
        _ = std.unicode.utf8Decode(value[end..][0..len]) catch break;
        end += len;
    }
    return value[0..end];
}

fn trimBytes(value: []const u8, amount: usize) []const u8 {
    var end = value.len - @min(value.len, amount);
    while (end > 0 and value[end] & 0xc0 == 0x80) : (end -= 1) {}
    return value[0..end];
}

/// Direct notifications for a durable companion (`companion != null` with
/// `crew == false`) outrank ordinary workspace and crew-child traffic in the
/// delivery queue.
pub fn payloadPriority(payload: Payload) i64 {
    if (payload.companion) |c| {
        if (!c.crew and c.id.len > 0) return PRIORITY_DIRECT_COMPANION;
    }
    return PRIORITY_ORDINARY;
}

/// Returns false for a duplicate; retain the newest 4096 completed keys for up to seven days.
/// Caller may use an arena; no plaintext ever enters SQLite.
pub fn enqueue(conn: zqlite.Conn, allocator: std.mem.Allocator, io: std.Io, device_id: []const u8, dedupe_key: []const u8, payload: Payload, now_ms: i64) !bool {
    if (dedupe_key.len == 0 or dedupe_key.len > 256 or payload.kind.len == 0 or payload.kind.len > 64) return error.InvalidParams;
    try expirePending(conn, now_ms);
    try conn.exec("delete from device_push_outbox where done=1 and created_at < ?1", .{now_ms - RETENTION_MS});
    if (try conn.row("select id from device_push_outbox where device_id=?1 and kind=?2 and dedupe_key=?3", .{ device_id, payload.kind, dedupe_key })) |r| {
        var row = r;
        row.deinit();
        return false;
    }
    const priority = payloadPriority(payload);
    var count = (try conn.row("select count(*) from device_push_outbox where done=0", .{})).?;
    const full = count.int(0) >= MAX_PENDING_OUTBOX_ROWS;
    count.deinit();
    if (full) {
        if (priority > PRIORITY_ORDINARY) {
            try conn.execNoArgs("delete from device_push_outbox where id=(select id from device_push_outbox where done=0 and priority=0 order by id asc limit 1)");
            if (conn.changes() == 0) return error.PushOutboxFull;
        } else {
            return error.PushOutboxFull;
        }
    }
    var row = (try conn.row("select public_key from device_push_registrations where device_id=?1", .{device_id})) orelse return error.PushNotRegistered;
    const key: [32]u8 = row.blob(0)[0..32].*;
    row.deinit();
    const plaintext = try encodePayload(allocator, payload);
    defer {
        std.crypto.secureZero(u8, plaintext);
        allocator.free(plaintext);
    }
    const ciphertext = try seal.seal(allocator, io, key, plaintext);
    defer allocator.free(ciphertext);
    try conn.exec("insert into device_push_outbox(device_id,kind,dedupe_key,sealed_payload,next_attempt_at,created_at,priority) values(?1,?2,?3,?4,?5,?5,?6)", .{ device_id, payload.kind, dedupe_key, ciphertext, now_ms, priority });
    return true;
}

// Retain expired event keys for the same deduplication window as delivered alerts.
fn expirePending(conn: zqlite.Conn, now_ms: i64) !void {
    try conn.exec("update device_push_outbox set done=1,sealed_payload='' where done=0 and created_at<=?1", .{now_ms - MAX_PENDING_AGE_MS});
    if (conn.changes() > 0) try trimCompleted(conn);
}

fn trimCompleted(conn: zqlite.Conn) !void {
    try conn.execNoArgs("delete from device_push_outbox where done=1 and id not in (select id from device_push_outbox where done=1 order by id desc limit 4096)");
}

pub const Delivery = struct {
    id: i64,
    send_token: []const u8,
    ciphertext: []const u8,
    collapse_id: [64]u8,
    priority: i64 = PRIORITY_ORDINARY,
};

/// Bounded fair-priority state owned by the sole sender thread.
pub const Scheduler = struct {
    consecutive_priority: u8 = 0,
};

const NEXT_PRIORITY_SQL =
    "select o.id,r.send_token,o.sealed_payload,o.kind,o.dedupe_key,o.created_at,o.priority " ++
    "from device_push_outbox o join device_push_registrations r using(device_id) " ++
    "where o.done=0 and o.priority>0 and o.next_attempt_at<=?1 order by o.priority desc, o.id asc limit 1";

const NEXT_ORDINARY_SQL =
    "select o.id,r.send_token,o.sealed_payload,o.kind,o.dedupe_key,o.created_at,o.priority " ++
    "from device_push_outbox o join device_push_registrations r using(device_id) " ++
    "where o.done=0 and o.priority=0 and o.next_attempt_at<=?1 order by o.id asc limit 1";

/// Strings belong to the supplied arena. Called by the sole sender, under the store mutex.
/// Prioritizes eligible direct-companion notifications over queued ordinary/crew traffic.
pub fn next(conn: zqlite.Conn, arena: std.mem.Allocator, now_ms: i64) !?Delivery {
    var stateless: Scheduler = .{};
    return nextScheduled(conn, arena, now_ms, &stateless);
}

/// Ends the part of an approval's key that is the same for the whole turn.
const APPROVAL_SUFFIX = ":approval_pending";

/// The part of a key that notifications replacing each other share: a turn's
/// new request takes the place of its earlier one.
fn collapseKey(kind: []const u8, key: []const u8) []const u8 {
    if (!std.mem.eql(u8, kind, "approval_pending")) return key;
    const at = std.mem.indexOf(u8, key, APPROVAL_SUFFIX) orelse return key;
    return key[0 .. at + APPROVAL_SUFFIX.len];
}

// Older daemons queued raw local and remote blockers. A sealed payload
// cannot be rewritten, but its durable task key identifies the private item.
// Approval requests have separate kinds. One whose key names no request is from
// a daemon before v0.1.139 and can have buttons: a request that still waits is
// asked, and queued, again. Those of v0.1.139 only open the chat, so they go out.
fn stillActionable(conn: zqlite.Conn, arena: std.mem.Allocator, kind: []const u8, key: []const u8, now_ms: i64) !bool {
    if (std.mem.eql(u8, kind, "blocked")) return false;
    if (std.mem.eql(u8, kind, "approval_pending")) return !std.mem.endsWith(u8, key, APPROVAL_SUFFIX);
    if (!std.mem.eql(u8, kind, "input_needed")) return true;
    const prefix = "question:";
    if (std.mem.startsWith(u8, key, prefix) and @import("companion_decisions.zig").validDecisionId(key[prefix.len..]))
        return questionStillOpen(conn, arena, key[prefix.len..], now_ms);
    const suffix = ":input_needed";
    if (!std.mem.endsWith(u8, key, suffix)) return true;
    const task = key[0 .. key.len - suffix.len];
    if (std.mem.startsWith(u8, task, "child-event:") or std.mem.startsWith(u8, task, "remote-child-event:")) return false;
    var row = (try conn.row("select 1 from chat_tasks where task_id=?", .{task})) orelse return true;
    row.deinit();
    return false;
}

fn questionStillOpen(conn: zqlite.Conn, arena: std.mem.Allocator, id: []const u8, now_ms: i64) !bool {
    const decisions = @import("companion_decisions.zig");
    var row = (try conn.row("select origin_kind,companion_id from companion_decisions where id=?", .{id})) orelse return false;
    defer row.deinit();
    if (std.mem.eql(u8, row.text(0), "question")) return @import("chat_questions.zig").needsHuman(conn, arena, id, now_ms);
    const decision = (try decisions.findDecision(conn, arena, row.text(1), null, id)) orelse return false;
    return decision.isActive() and !decision.isSnoozedAt(now_ms) and decision.delegated_at_ms == null and !try decisions.isStaleCrew(conn, arena, decision);
}

/// Fair priority dequeue: serves direct companion pushes (`priority > 0`) ahead
/// of ordinary/crew pushes (`priority = 0`), while guaranteeing one ordinary
/// slot after `MAX_CONSECUTIVE_PRIORITY` consecutive priority deliveries when
/// ordinary work is due.
pub fn nextScheduled(conn: zqlite.Conn, arena: std.mem.Allocator, now_ms: i64, scheduler: *Scheduler) !?Delivery {
    while (true) {
        const prefer_ordinary = scheduler.consecutive_priority >= MAX_CONSECUTIVE_PRIORITY;
        const primary_sql = if (prefer_ordinary) NEXT_ORDINARY_SQL else NEXT_PRIORITY_SQL;
        const fallback_sql = if (prefer_ordinary) NEXT_PRIORITY_SQL else NEXT_ORDINARY_SQL;
        var row = (try conn.row(primary_sql, .{now_ms})) orelse
            (try conn.row(fallback_sql, .{now_ms})) orelse
            return null;
        if (row.int(5) <= now_ms - MAX_PENDING_AGE_MS) {
            row.deinit();
            try expirePending(conn, now_ms);
            continue;
        }
        // A retry may outlive the originating turn, its link or an answer.
        // Keep the dedupe key but discard the stale encrypted notification.
        const active = stillActionable(conn, arena, row.text(3), row.text(4), now_ms) catch |err| {
            row.deinit();
            return err;
        };
        if (!active) {
            const id = row.int(0);
            row.deinit();
            try complete(conn, id, 200, now_ms);
            continue;
        }
        defer row.deinit();
        const priority = row.int(6);
        if (priority > PRIORITY_ORDINARY) {
            if (scheduler.consecutive_priority < MAX_CONSECUTIVE_PRIORITY) {
                scheduler.consecutive_priority += 1;
            }
        } else {
            scheduler.consecutive_priority = 0;
        }
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(row.text(3));
        hash.update(&.{0});
        hash.update(collapseKey(row.text(3), row.text(4)));
        const digest = hash.finalResult();
        return .{
            .id = row.int(0),
            .send_token = try arena.dupe(u8, row.text(1)),
            .ciphertext = try arena.dupe(u8, row.text(2)),
            .collapse_id = std.fmt.bytesToHex(&digest, .lower),
            .priority = priority,
        };
    }
}

/// Null status is a transport failure. A stale response cannot delete a new registration.
pub fn complete(conn: zqlite.Conn, id: i64, status: ?u16, now_ms: i64) !void {
    if (status == 410) {
        try conn.exec("delete from device_push_registrations where device_id=(select device_id from device_push_outbox where id=?1)", .{id});
    } else if (status != null and status.? >= 200 and status.? < 300) {
        try conn.exec("update device_push_outbox set done=1, sealed_payload='' where id=?1", .{id});
        try trimCompleted(conn);
    } else {
        var row = (try conn.row("select attempts from device_push_outbox where id=?1", .{id})) orelse return;
        const attempts = row.int(0) + 1;
        row.deinit();
        if (attempts >= MAX_ATTEMPTS) {
            try conn.exec("delete from device_push_outbox where id=?1", .{id});
        } else {
            const delay: i64 = @as(i64, 1000) << @as(u6, @intCast(attempts - 1));
            try conn.exec("update device_push_outbox set attempts=?2,next_attempt_at=?3 where id=?1", .{ id, attempts, now_ms + delay });
        }
    }
}

/// No redirects, proxies, response bodies, or secret logging. One finite five-second request.
pub fn send(allocator: std.mem.Allocator, base_url: []const u8, delivery: Delivery) !u16 {
    if (base_url.len == 0) return error.RelayNotConfigured;
    // Plain HTTP exists only in test binaries, for ephemeral loopback fixtures.
    if (!(builtin.is_test and std.mem.startsWith(u8, base_url, "http://127.0.0.1:"))) try validateRelayUrl(base_url);
    const url = try std.fmt.allocPrint(allocator, "{s}/v1/send", .{std.mem.trimEnd(u8, base_url, "/")});
    defer allocator.free(url);
    const body = try std.json.Stringify.valueAlloc(allocator, .{ .send_token = delivery.send_token, .ciphertext = delivery.ciphertext, .collapse_id = &delivery.collapse_id }, .{});
    defer {
        std.crypto.secureZero(u8, body);
        allocator.free(body);
    }
    if (body.len > MAX_RELAY_BODY_BYTES) return error.PushPayloadTooLarge;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    var client: std.http.Client = .{ .allocator = allocator, .io = threaded.io() };
    defer client.deinit();
    const options: std.http.Client.FetchOptions = .{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .keep_alive = false,
        .redirect_behavior = .not_allowed,
        .headers = .{ .content_type = .{ .override = "application/json" } },
    };
    const Result = union(enum) { fetch: std.http.Client.FetchError!std.http.Client.FetchResult, timeout: std.Io.Cancelable!void };
    var buffer: [2]Result = undefined;
    var select = std.Io.Select(Result).init(threaded.io(), &buffer);
    select.async(.fetch, std.http.Client.fetch, .{ &client, options });
    select.async(.timeout, std.Io.sleep, .{ threaded.io(), std.Io.Duration.fromMilliseconds(5000), .awake });
    defer select.cancelDiscard();
    return switch (try select.await()) {
        .fetch => |result| @backingInt((try result).status),
        .timeout => error.PushRelayTimeout,
    };
}

test "push relay config accepts only HTTPS base URLs or an unset value" {
    for ([_][]const u8{ "", "https://relay.example", "https://relay.example/", "https://127.0.0.1:8443" }) |url| try validateRelayUrl(url);
    for ([_][]const u8{ "http://127.0.0.1:8080", "https://user@relay.example", "https://relay.example/v1/send", "https://relay.example//", "https://relay.example?x", "https://relay.example#x", "https:///", "https://relay.example/\\x" }) |url| try std.testing.expectError(error.InvalidPushRelayUrl, validateRelayUrl(url));
    var json = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"push\":{\"relay_url\":null}}", .{});
    defer json.deinit();
    try std.testing.expectEqualStrings(DEFAULT_RELAY_URL, try relayUrlFromConfig(json.value));
    try validateRelayUrl(DEFAULT_RELAY_URL);
    var off = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"push\":{\"relay_url\":\"\"}}", .{});
    defer off.deinit();
    try std.testing.expectEqualStrings("", try relayUrlFromConfig(off.value));
}

test "push payload carries a compact companion object and stays inside the budget" {
    const a = std.testing.allocator;
    const companion: CompanionRef = .{ .id = "cmp_1", .name = "Juniper", .look = "cubby", .shape = "heart", .color = "#a1b2c3", .crew = true };
    const bytes = try encodePayload(a, .{ .runtime_id = "runtime", .kind = "done", .title = "Juniper · Fix CI", .snippet = &@as([4000]u8, @splat('x')), .companion = companion });
    defer a.free(bytes);
    try std.testing.expect(bytes.len <= MAX_PLAINTEXT_BYTES);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const object = parsed.value.object.get("companion").?.object;
    try std.testing.expectEqualStrings("cmp_1", object.get("id").?.string);
    try std.testing.expectEqualStrings("Juniper", object.get("name").?.string);
    try std.testing.expectEqualStrings("cubby", object.get("look").?.string);
    try std.testing.expectEqualStrings("heart", object.get("shape").?.string);
    try std.testing.expectEqualStrings("#a1b2c3", object.get("color").?.string);
    try std.testing.expect(object.get("crew").?.bool);
    try std.testing.expectEqualStrings("Juniper · Fix CI", parsed.value.object.get("title").?.string);
    // Ordinary chats carry no companion key at all.
    const plain = try encodePayload(a, .{ .runtime_id = "runtime", .kind = "done", .title = "Fix CI" });
    defer a.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "companion") == null);
}

test "push payload: a companion push targets the companion chat, keeping the crew child as secondary ids" {
    const a = std.testing.allocator;
    // A crew child's completion reported to its companion (R9.4).
    const companion: CompanionRef = .{ .id = "cmp_1", .name = "Juniper", .look = "cubby", .shape = "heart", .color = "#a1b2c3", .crew = true, .workspace_id = "verde-companions", .thread_id = "th_juniper" };
    const bytes = try encodePayload(a, .{ .runtime_id = "runtime", .workspace_id = "ws", .thread_id = "child", .turn_id = "t", .kind = "completed", .title = "Juniper · Astra review", .companion = companion, .target = "companion" });
    defer a.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("companion", root.get("target").?.string);
    try std.testing.expectEqualStrings("ws", root.get("workspace_id").?.string);
    try std.testing.expectEqualStrings("child", root.get("thread_id").?.string);
    const object = root.get("companion").?.object;
    try std.testing.expectEqualStrings("cmp_1", object.get("id").?.string);
    try std.testing.expectEqualStrings("verde-companions", object.get("workspace_id").?.string);
    try std.testing.expectEqualStrings("th_juniper", object.get("thread_id").?.string);
    // Ordinary chats have no target: phones keep the workspace/thread route.
    const plain = try encodePayload(a, .{ .runtime_id = "runtime", .workspace_id = "ws", .thread_id = "other", .kind = "done", .title = "Fix CI" });
    defer a.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "\"target\"") == null);
}

test "push payload truncates snippet then title with escaped UTF-8 inside budget" {
    const a = std.testing.allocator;
    const bytes = try encodePayload(a, .{ .runtime_id = "runtime", .kind = "done", .title = repeatString("é", 2000), .snippet = repeatString("\"\n", 2000) });
    defer a.free(bytes);
    try std.testing.expect(bytes.len <= MAX_PLAINTEXT_BYTES);
    var parsed = try std.json.parseFromSlice(Payload, a, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("", parsed.value.snippet);
    try std.testing.expect(std.unicode.utf8ValidateSlice(parsed.value.title));
    const key = seal.generateKeyPair(std.testing.io);
    const sealed = try seal.seal(a, std.testing.io, key.public_key, bytes);
    defer a.free(sealed);
    const opened = try seal.open(a, key.secret_key, sealed);
    defer a.free(opened);
    try std.testing.expectEqualStrings(bytes, opened);
    // Payload as delivered by APNs, including its fixed placeholder and collapse key.
    const wire = try std.json.Stringify.valueAlloc(a, .{ .aps = .{ .alert = "A Verde chat needs attention", .@"mutable-content" = 1 }, .ciphertext = sealed, .collapse_id = &@as([64]u8, @splat('0')) }, .{});
    defer a.free(wire);
    try std.testing.expect(wire.len < 4096);
}

const TestRelay = struct {
    listener: *std.Io.net.Server,
    status: std.http.Status,
    expected: Delivery,

    fn serve(self: TestRelay, io: std.Io) !void {
        const stream = try self.listener.accept(io);
        defer stream.close(io);
        var read_buf: [8192]u8 = undefined;
        var write_buf: [1024]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        var writer = stream.writer(io, &write_buf);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        try std.testing.expectEqualStrings("/v1/send", request.head.target);
        try std.testing.expectEqual(std.http.Method.POST, request.head.method);
        var body_buf: [8192]u8 = undefined;
        const body = try request.readerExpectNone(&body_buf).allocRemaining(std.testing.allocator, .limited(8192));
        defer std.testing.allocator.free(body);
        var parsed = try std.json.parseFromSlice(struct { send_token: []const u8, ciphertext: []const u8, collapse_id: []const u8 }, std.testing.allocator, body, .{});
        defer parsed.deinit();
        // Do not include sensitive actual values in assertion output.
        try std.testing.expect(std.mem.eql(u8, self.expected.send_token, parsed.value.send_token));
        try std.testing.expect(std.mem.eql(u8, self.expected.ciphertext, parsed.value.ciphertext));
        try std.testing.expectEqualStrings(&self.expected.collapse_id, parsed.value.collapse_id);
        try request.respond("", .{ .status = self.status, .keep_alive = false });
    }
};

fn testDelivery(delivery: Delivery, status: std.http.Status) !u16 {
    const a = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    defer a.free(url);
    const fixture: TestRelay = .{ .listener = &listener, .status = status, .expected = delivery };
    const Result = union(enum) { served: anyerror!void, timeout: std.Io.Cancelable!void };
    var buffer: [2]Result = undefined;
    var select = std.Io.Select(Result).init(io, &buffer);
    try select.concurrent(.served, TestRelay.serve, .{ fixture, io });
    select.async(.timeout, std.Io.sleep, .{ io, std.Io.Duration.fromMilliseconds(7000), .awake });
    defer select.cancelDiscard();
    const result = try send(a, url, delivery);
    switch (try select.await()) {
        .served => |served| try served,
        .timeout => return error.TestRelayTimeout,
    }
    return result;
}

/// Uses the real store and access grant flow, including migrations and revocation triggers.
pub fn createTestDevice(conn: zqlite.Conn) !access_store.IssuedDevice {
    const access = headless.access_protocol;
    var grant = try access_store.createPairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .label = "Push fixture",
        .ttl_seconds = 60,
        .scopes = &.{"device:write"},
    }, 1000);
    defer grant.clear();
    return access_store.exchangePairingGrant(std.testing.io, conn, .{
        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
        .grant_id = &grant.grant_id,
        .pairing_token = .{ .bytes = &grant.pairing_token },
        .device_label = "Phone",
    }, 2000);
}

test "push outbox delivers through loopback retries dedupes survives reopen and clears on revoke or 410" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const path = try std.fs.path.join(a, &.{ path_buffer[0..path_len], "push.sqlite" });
    defer a.free(path);
    const Store = @import("store.zig").Store;
    var store = try Store.init(a, path);
    var store_open = true;
    defer if (store_open) store.deinit();
    var device = try createTestDevice(store.conn);
    defer device.clear();
    const key = seal.generateKeyPair(std.testing.io);
    var key_buffer: [43]u8 = undefined;
    const public_key = std.base64.url_safe_no_pad.Encoder.encode(&key_buffer, &key.public_key);
    try std.testing.expectError(error.InvalidPublicKey, register(store.conn, a, std.testing.io, &device.device_id, "android", "fixture-token", &@as([43]u8, @splat('A'))));
    try std.testing.expectError(error.InvalidPublicKey, register(store.conn, a, std.testing.io, &device.device_id, "android", "fixture-token", "bad"));
    try register(store.conn, a, std.testing.io, &device.device_id, "android", "fixture-token", public_key);
    const payload: Payload = .{ .runtime_id = "fixture", .kind = "done", .title = "Test only" };
    try std.testing.expect(try enqueue(store.conn, a, std.testing.io, &device.device_id, "turn-1", payload, 3000));
    try std.testing.expect(!(try enqueue(store.conn, a, std.testing.io, &device.device_id, "turn-1", payload, 3000)));
    try register(store.conn, a, std.testing.io, &device.device_id, "android", "fixture-token", public_key);
    // A recovered queue can contain both an expired retry and a still-fresh alert.
    const old_time = 3000 - MAX_PENDING_AGE_MS;
    _ = try enqueue(store.conn, a, std.testing.io, &device.device_id, "expired", payload, old_time);
    try store.conn.exec("update device_push_outbox set attempts=1,next_attempt_at=?1 where dedupe_key='expired'", .{3000});
    store.deinit();
    store_open = false;
    store = try Store.init(a, path);
    store_open = true;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const first = (try next(store.conn, arena.allocator(), 3000)).?;
    try std.testing.expectError(error.RelayNotConfigured, send(a, "", first));
    var row = (try store.conn.row("select attempts from device_push_outbox where id=?1", .{first.id})).?;
    try std.testing.expectEqual(@as(i64, 0), row.int(0));
    row.deinit();
    const plaintext = try seal.open(a, key.secret_key, first.ciphertext);
    defer a.free(plaintext);
    try std.testing.expect(std.mem.indexOf(u8, plaintext, "Test only") != null);
    try complete(store.conn, first.id, try testDelivery(first, .service_unavailable), 3000);
    try std.testing.expect(try next(store.conn, arena.allocator(), 3999) == null);
    var expired = (try store.conn.row("select done,length(sealed_payload) from device_push_outbox where dedupe_key='expired'", .{})).?;
    try std.testing.expectEqual(@as(i64, 1), expired.int(0));
    try std.testing.expectEqual(@as(i64, 0), expired.int(1));
    expired.deinit();
    try std.testing.expect(!(try enqueue(store.conn, a, std.testing.io, &device.device_id, "expired", payload, 3999)));
    const retry = (try next(store.conn, arena.allocator(), 4000)).?;
    try std.testing.expectEqual(first.id, retry.id);
    try complete(store.conn, retry.id, try testDelivery(retry, .ok), 4000);
    try std.testing.expect(try next(store.conn, arena.allocator(), 4000) == null);
    try std.testing.expect(!(try enqueue(store.conn, a, std.testing.io, &device.device_id, "turn-1", payload, 4001)));
    _ = try enqueue(store.conn, a, std.testing.io, &device.device_id, "turn-2", payload, 5000);
    const gone = (try next(store.conn, arena.allocator(), 5000)).?;
    try complete(store.conn, gone.id, try testDelivery(gone, .gone), 5000);
    try std.testing.expectError(error.PushNotRegistered, enqueue(store.conn, a, std.testing.io, &device.device_id, "turn-3", payload, 5000));
    try register(store.conn, a, std.testing.io, &device.device_id, "ios", "new-fixture-token", public_key);
    _ = try enqueue(store.conn, a, std.testing.io, &device.device_id, "turn-4", payload, 6000);
    const stale = (try next(store.conn, arena.allocator(), 6000)).?;
    try register(store.conn, a, std.testing.io, &device.device_id, "ios", "rotated-fixture-token", public_key);
    _ = try enqueue(store.conn, a, std.testing.io, &device.device_id, "turn-5", payload, 6000);
    try complete(store.conn, stale.id, 410, 6000);
    const current = (try next(store.conn, arena.allocator(), 6000)).?;
    for (0..MAX_ATTEMPTS) |_| try complete(store.conn, current.id, null, 6000);
    try std.testing.expect(try next(store.conn, arena.allocator(), 1_000_000) == null);
    _ = try enqueue(store.conn, a, std.testing.io, &device.device_id, "turn-6", payload, 7000);
    try std.testing.expect(try access_store.revokeDevice(store.conn, &device.device_id, 8000));
    try std.testing.expect(try next(store.conn, arena.allocator(), 9000) == null);
    try std.testing.expectError(error.DeviceAuthorizationRejected, register(store.conn, a, std.testing.io, &device.device_id, "ios", "fixture-token", public_key));
    try std.testing.expectError(error.PushNotRegistered, enqueue(store.conn, a, std.testing.io, &device.device_id, "turn-7", payload, 9000));
    var connected = try access_store.issueConnectDeviceLocked(std.testing.io, store.conn, .{
        .connect_grant_id = "push-connect-grant",
        .connect_device_id = "push-connect-phone",
        .device_key_thumbprint = "fixture-thumbprint",
        .issuer = "https://fixture.test",
        .device_label = "Connect phone",
        .scope_mask = headless.access_protocol.scopeBit(.device_write),
        .now_ms = 9000,
    });
    defer connected.clear();
    try register(store.conn, a, std.testing.io, &connected.device_id, "ios", "fixture-connect-token", public_key);
    _ = try enqueue(store.conn, a, std.testing.io, &connected.device_id, "connect-turn", payload, 9000);
    try std.testing.expect(try access_store.revokeDevice(store.conn, &connected.device_id, 10000));
    try std.testing.expect(try next(store.conn, arena.allocator(), 10000) == null);
    try std.testing.expectError(error.PushNotRegistered, enqueue(store.conn, a, std.testing.io, &connected.device_id, "connect-turn-2", payload, 10000));
}

test "push outbox prioritizes direct companion notifications with fair progress and preserves deduplication" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(path);
    const db = try std.fs.path.join(a, &.{ path, "state.sqlite" });
    defer a.free(db);
    var store = try @import("store.zig").Store.init(a, db);
    defer store.deinit();

    // Simulate an older database whose `device_push_outbox` predates the `priority` column.
    try store.conn.execNoArgs("drop table device_push_outbox");
    try store.conn.execNoArgs(
        \\create table device_push_outbox (
        \\ id integer primary key autoincrement, device_id text not null references device_push_registrations(device_id) on delete cascade,
        \\ kind text not null, dedupe_key text not null, sealed_payload text not null,
        \\ attempts integer not null default 0, next_attempt_at integer not null,
        \\ done integer not null default 0, created_at integer not null,
        \\ unique(device_id, kind, dedupe_key));
    );

    var grant = try access_store.createPairingGrant(std.testing.io, store.conn, .{ .access_protocol_version = 1, .scopes = &.{"device:write"} }, 1000);
    defer grant.clear();
    var device = try access_store.exchangePairingGrant(std.testing.io, store.conn, .{ .access_protocol_version = 1, .grant_id = &grant.grant_id, .pairing_token = .{ .bytes = &grant.pairing_token }, .device_label = "SM-F976W" }, 1000);
    defer device.clear();
    const key = seal.generateKeyPair(std.testing.io);
    var key_buf: [43]u8 = undefined;
    const public_key = std.base64.url_safe_no_pad.Encoder.encode(&key_buf, &key.public_key);
    try register(store.conn, a, std.testing.io, &device.device_id, "android", "fixture-token", public_key);

    // Pre-existing legacy pending row before migration.
    const legacy_ct = try seal.seal(a, std.testing.io, key.public_key, "{\"runtime_id\":\"r\",\"kind\":\"completed\",\"title\":\"Legacy\"}");
    defer a.free(legacy_ct);
    try store.conn.exec(
        "insert into device_push_outbox(device_id,kind,dedupe_key,sealed_payload,next_attempt_at,created_at) values(?1,'completed','ord-legacy',?2,1000,1000)",
        .{ &device.device_id, legacy_ct },
    );

    // In-place additive migration adds `priority` (default 0) and preserves legacy rows.
    try initialize(store.conn);

    const direct_companion: CompanionRef = .{ .id = "cmp_juniper", .name = "Juniper", .look = "cubby", .shape = "heart", .color = "#a1b2c3", .crew = false, .workspace_id = "verde-companions", .thread_id = "companion-thread-1" };
    const crew_companion: CompanionRef = .{ .id = "cmp_juniper", .name = "Juniper", .look = "cubby", .shape = "heart", .color = "#a1b2c3", .crew = true, .workspace_id = "verde-companions", .thread_id = "companion-thread-1" };

    // Queue ordinary and crew-child rows first, then sustained direct companion rows.
    const ordinary_payload: Payload = .{ .runtime_id = "r", .kind = "completed", .title = "Plain chat" };
    const crew_payload: Payload = .{ .runtime_id = "r", .kind = "failed", .title = "Juniper · Crew fail", .companion = crew_companion, .target = "companion" };
    const direct_payload: Payload = .{ .runtime_id = "r", .kind = "completed", .title = "Juniper", .companion = direct_companion, .target = "companion" };

    try std.testing.expectEqual(PRIORITY_ORDINARY, payloadPriority(ordinary_payload));
    try std.testing.expectEqual(PRIORITY_ORDINARY, payloadPriority(crew_payload));
    try std.testing.expectEqual(PRIORITY_DIRECT_COMPANION, payloadPriority(direct_payload));

    try std.testing.expect(try enqueue(store.conn, a, std.testing.io, &device.device_id, "ord-1", ordinary_payload, 1001));
    try std.testing.expect(try enqueue(store.conn, a, std.testing.io, &device.device_id, "crew-1", crew_payload, 1002));
    try std.testing.expect(try enqueue(store.conn, a, std.testing.io, &device.device_id, "ord-2", ordinary_payload, 1003));
    for ([_][]const u8{ "comp-1", "comp-2", "comp-3", "comp-4", "comp-5" }, 0..) |dk, i| {
        try std.testing.expect(try enqueue(store.conn, a, std.testing.io, &device.device_id, dk, direct_payload, 1010 + @as(i64, @intCast(i))));
    }
    // Deduplication preserved for both priority and ordinary entries.
    try std.testing.expect(!(try enqueue(store.conn, a, std.testing.io, &device.device_id, "comp-1", direct_payload, 1020)));
    try std.testing.expect(!(try enqueue(store.conn, a, std.testing.io, &device.device_id, "ord-1", ordinary_payload, 1020)));

    // Drain with fair scheduler: 3 direct companion pushes first, then 1 ordinary
    // (legacy row) for bounded fair progress, then remaining 2 direct companion
    // pushes, then remaining ordinary/crew rows in FIFO order.
    var scheduler: Scheduler = .{};
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const expected_priorities = [_]i64{
        PRIORITY_DIRECT_COMPANION,
        PRIORITY_DIRECT_COMPANION,
        PRIORITY_DIRECT_COMPANION,
        PRIORITY_ORDINARY, // fair slot after MAX_CONSECUTIVE_PRIORITY (3)
        PRIORITY_DIRECT_COMPANION,
        PRIORITY_DIRECT_COMPANION,
        PRIORITY_ORDINARY,
        PRIORITY_ORDINARY,
        PRIORITY_ORDINARY,
    };
    var ord_ids: std.ArrayList(i64) = .empty;
    defer ord_ids.deinit(a);
    for (expected_priorities, 0..) |want_prio, idx| {
        const item = (try nextScheduled(store.conn, arena.allocator(), 2000, &scheduler)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(want_prio, item.priority);
        if (want_prio == PRIORITY_ORDINARY) try ord_ids.append(a, item.id);
        try complete(store.conn, item.id, 202, 2000 + @as(i64, @intCast(idx)));
    }
    try std.testing.expect((try nextScheduled(store.conn, arena.allocator(), 2050, &scheduler)) == null);
    // Ordinary rows drained strictly in FIFO id order (legacy -> ord-1 -> crew-1 -> ord-2).
    try std.testing.expectEqual(@as(usize, 4), ord_ids.items.len);
    for (1..ord_ids.items.len) |i| try std.testing.expect(ord_ids.items[i - 1] < ord_ids.items[i]);

    // Completed keys remain deduplicated after delivery.
    try std.testing.expect(!(try enqueue(store.conn, a, std.testing.io, &device.device_id, "comp-1", direct_payload, 2100)));

    // Sustained priority arrivals with no ordinary rows due stream uninterrupted,
    // and a failed priority delivery backs off without blocking other due rows.
    for ([_][]const u8{ "solo-1", "solo-2", "solo-3", "solo-4" }, 0..) |dk, i| {
        try std.testing.expect(try enqueue(store.conn, a, std.testing.io, &device.device_id, dk, direct_payload, 3000 + @as(i64, @intCast(i))));
    }
    const fail_first = (try nextScheduled(store.conn, arena.allocator(), 3100, &scheduler)).?;
    try complete(store.conn, fail_first.id, 503, 3100); // backs off to 4100ms
    for (0..3) |_| {
        const next_ok = (try nextScheduled(store.conn, arena.allocator(), 3100, &scheduler)).?;
        try std.testing.expect(next_ok.id != fail_first.id);
        try complete(store.conn, next_ok.id, 202, 3100);
    }
    // Original backed-off priority row retries once its backoff elapses.
    const retried = (try nextScheduled(store.conn, arena.allocator(), 4200, &scheduler)).?;
    try std.testing.expectEqual(fail_first.id, retried.id);
    try complete(store.conn, retried.id, 202, 4200);
}

/// Comptime replacement for the `**` string repetition removed in Zig 0.17.
fn repeatString(comptime s: []const u8, comptime n: usize) *const [s.len * n:0]u8 {
    const repeated = comptime blk: {
        @setEvalBranchQuota(1000 + 2 * n);
        var buf: [s.len * n:0]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        break :blk buf;
    };
    return &repeated;
}

test "push outbox separately seals each structured question in one turn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    var store = try @import("store.zig").Store.init(a, try std.fs.path.join(a, &.{ path, "state.sqlite" }));
    defer store.deinit();
    var device = try createTestDevice(store.conn);
    defer device.clear();
    const key = seal.generateKeyPair(std.testing.io);
    var buf: [43]u8 = undefined;
    try register(store.conn, a, std.testing.io, &device.device_id, "ios", "fixture-token", std.base64.url_safe_no_pad.Encoder.encode(&buf, &key.public_key));
    try enqueueAttention(store.conn, a, std.testing.io, .{ .runtime_id = "runtime", .kind = "input_needed", .title = "Private", .question_id = "no-read" }, 3000);
    try std.testing.expect(try next(store.conn, a, 3000) == null);
    const access = headless.access_protocol;
    try store.conn.exec("update runtime_devices set scopes=? where device_id=?", .{ @as(i64, access.scopeBit(.device_write) | access.scopeBit(.chat_read) | access.scopeBit(.chat_write)), &device.device_id });
    const questions = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\[{"id":"prompt","question":"Continue?","kind":"yes_no","options":[{"id":"yes","label":"Yes"},{"id":"no","label":"No"}]}]
    , .{});
    for ([_][]const u8{ "first", "first", "second" }) |id| {
        try enqueueQuestion(store.conn, a, std.testing.io, "runtime", .{
            .id = id,
            .turn_id = "turn",
            .thread_id = "thread",
            .workspace_id = "workspace",
            .title = "Question",
            .status = "open",
            .questions = questions,
        }, 3000, null);
    }
    for ([_][]const u8{ "first", "second" }) |id| {
        const delivery = (try next(store.conn, a, 3000)).?;
        const plaintext = try seal.open(a, key.secret_key, delivery.ciphertext);
        const payload = try std.json.parseFromSliceLeaky(Payload, a, plaintext, .{});
        try std.testing.expectEqualStrings(id, payload.question_id.?);
        try std.testing.expectEqualStrings("yes", payload.quick_answers.?[0].option_id);
        try std.testing.expectEqualStrings("No", payload.quick_answers.?[1].label);
        try complete(store.conn, delivery.id, 200, 3000);
    }
    try std.testing.expect(try next(store.conn, a, 3000) == null);

    const companions = @import("companions.zig");
    const decisions = @import("companion_decisions.zig");
    const companion = (try companions.create(&store, std.testing.io, a, path, .{ .name = "Fixture", .provider = "codex", .model = "gpt-5" }, 1)).companion;
    _ = try decisions.setSettings(store.conn, a, companion.id, null, .{ .quiet_hours_enabled = true }, 3000);
    const card: @import("chat_questions.zig").Card = .{
        .id = "companion",
        .turn_id = "turn",
        .thread_id = companion.thread_id,
        .workspace_id = companions.HOME_WORKSPACE_ID,
        .title = "Question",
        .status = "open",
        .questions = questions,
    };
    try enqueueQuestion(store.conn, a, std.testing.io, "runtime", card, 3000, 23 * 60);
    try std.testing.expect(try next(store.conn, a, 3000) == null);
    _ = try decisions.setSettings(store.conn, a, companion.id, null, .{ .push_reminders_enabled = false }, 3000);
    try enqueueQuestion(store.conn, a, std.testing.io, "runtime", card, 3000, 12 * 60);
    try std.testing.expect(try next(store.conn, a, 3000) == null);
    _ = try decisions.setSettings(store.conn, a, companion.id, null, .{ .push_reminders_enabled = true }, 3000);
    try enqueueQuestion(store.conn, a, std.testing.io, "runtime", card, 3000, 12 * 60);
    const direct = (try next(store.conn, a, 3000)).?;
    try std.testing.expectEqual(PRIORITY_DIRECT_COMPANION, direct.priority);
    try complete(store.conn, direct.id, 200, 3000);

    // A stale retry must not alert after the user has delegated. The current
    // companion receives the handoff in its own wait, without starting a turn.
    const forms = @import("chat_questions.zig");
    try store.conn.exec("insert into chat_turns(turn_id,workspace_id,local_thread_id,status,started_at_ms,provider,user_message_id) values('direct',?,?,'running',1,'codex','context')", .{ companions.HOME_WORKSPACE_ID, companion.thread_id });
    const raw = try std.json.Stringify.valueAlloc(a, .{
        .thread_id = companion.thread_id,
        .turn_id = "direct",
        .title = "Plan",
        .ask = "Start today?",
        .why = "We need a date.",
        .questions = .{.{ .id = "go", .kind = "yes_no", .question = "Start?" }},
    }, .{});
    var params = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    const form = (try forms.create(store.conn, a, params, 3001)).entry.card;
    try std.testing.expectEqualStrings("context", form.context_message_id.?);
    try std.testing.expectEqualStrings(companion.id, form.companion_id.?);
    try enqueueQuestion(store.conn, a, std.testing.io, "runtime", form, 3001, 12 * 60);
    const attempt = (try next(store.conn, a, 3001)).?;
    const contents = try seal.open(a, key.secret_key, attempt.ciphertext);
    const alert = try std.json.parseFromSliceLeaky(Payload, a, contents, .{});
    try std.testing.expectEqualStrings("Start today?", alert.snippet);
    try std.testing.expectEqualStrings(companion.thread_id, alert.thread_id);
    try complete(store.conn, attempt.id, 503, 3001);
    try params.object.put(a, "id", .{ .string = form.id });
    try params.object.put(a, "action", .{ .string = "delegate" });
    _ = try forms.answer(store.conn, a, params, null, 3002);
    const waiting = try forms.get(store.conn, a, params, 3002);
    try std.testing.expectEqualStrings("delegated", waiting.card.status);
    try std.testing.expect(!try forms.claimDelivery(store.conn, waiting, 3003));
    try std.testing.expect(try next(store.conn, a, 100000) == null);
    try std.testing.expectEqual(0, (try forms.list(store.conn, a, null)).len);

    // Simulate old sealed local/remote blockers alongside protected approvals
    // and an ordinary unlinked chat that is still waiting for its user.
    try @import("chat_links.zig").createTask(store.conn, "crew", "ws", "child", "verde", 1);
    for ([_][]const u8{ "input_needed", "blocked", "approval_pending", "waiting_approval", "input_needed" }, 0..) |kind, i| {
        try enqueueAttention(store.conn, a, std.testing.io, .{
            .runtime_id = "runtime",
            .turn_id = if (i == 4) "ordinary" else "crew",
            .approval = if (i == 2) .{ .turn_id = "crew", .call_id = "1" } else null,
            .kind = kind,
            .title = "Attention",
        }, 100001);
    }
    for ([_][]const u8{ "approval_pending", "waiting_approval", "input_needed" }) |kind| {
        const event = (try next(store.conn, a, 100001)).?;
        const clear = try seal.open(a, key.secret_key, event.ciphertext);
        const notice = try std.json.parseFromSliceLeaky(Payload, a, clear, .{});
        try std.testing.expectEqualStrings(kind, notice.kind);
        try complete(store.conn, event.id, 200, 100001);
    }
    try std.testing.expect(try next(store.conn, a, 100001) == null);

    // What an older daemon left in the queue. The first names no request and is
    // dropped; v0.1.139 names one in the key only, and that one goes out.
    const older: Payload = .{ .runtime_id = "runtime", .turn_id = "asks", .kind = "approval_pending", .title = "Attention" };
    try enqueueAttention(store.conn, a, std.testing.io, older, 100002);
    try std.testing.expect(try enqueue(store.conn, a, std.testing.io, &device.device_id, "asks:approval_pending:rpc-int:0#0123456789ab", older, 100002));
    // Each request of a turn alerts once, not only the first.
    const fits = repeatString("x", MAX_ID_BYTES);
    const long = fits ++ "x";
    for ([_][]const u8{ "1", "2", "2", fits, long, long, long ++ "y" }) |id| try enqueueAttention(store.conn, a, std.testing.io, .{
        .runtime_id = "runtime",
        .turn_id = "asks",
        .approval = .{ .turn_id = "asks", .call_id = id },
        .kind = "approval_pending",
        .title = "Attention",
    }, 100002);
    // An id that doesn't fit is left out. That notification only opens the chat.
    // Each one replaces the turn's earlier one, also an older daemon's.
    var earlier: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("approval_pending\x00asks:approval_pending", &earlier, .{});
    for ([_]?[]const u8{ null, "1", "2", fits, null, null }) |id| {
        const event = (try next(store.conn, a, 100002)).?;
        try std.testing.expectEqualStrings(&std.fmt.bytesToHex(earlier, .lower), &event.collapse_id);
        const notice = try std.json.parseFromSliceLeaky(Payload, a, try seal.open(a, key.secret_key, event.ciphertext), .{});
        try std.testing.expectEqualStrings("", notice.turn_id);
        if (id) |wanted| {
            try std.testing.expectEqualStrings(wanted, notice.approval.?.call_id);
            try std.testing.expectEqualStrings("asks", notice.approval.?.turn_id);
        } else try std.testing.expect(notice.approval == null);
        try complete(store.conn, event.id, 200, 100002);
    }
    try std.testing.expect(try next(store.conn, a, 100002) == null);
}

test "an approval notification offers Approve only with the whole text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base: Payload = .{ .runtime_id = "runtime", .turn_id = "turn", .kind = "approval_pending", .title = "Build", .snippet = "make all", .approval = .{ .turn_id = "turn", .call_id = "1", .whole = true } };
    const Case = struct { title: []const u8 = "Build", snippet: []const u8 = "make all", whole: bool = true, shown: bool };
    for ([_]Case{
        .{ .shown = true },
        .{ .whole = false, .shown = false },
        .{ .snippet = repeatString("a", 4000), .shown = false },
        .{ .snippet = repeatString("\x01", 190), .title = repeatString("\x01", 4000), .shown = false },
    }) |case| {
        var payload = base;
        payload.title = case.title;
        payload.snippet = case.snippet;
        payload.approval.?.whole = case.whole;
        const sealed = try std.json.parseFromSliceLeaky(Payload, a, try encodePayload(a, payload), .{});
        try std.testing.expectEqual(case.shown, sealed.approval.?.whole);
        try std.testing.expectEqualStrings("", sealed.turn_id);
    }
    // Other notifications keep their turn.
    const done = try std.json.parseFromSliceLeaky(Payload, a, try encodePayload(a, .{ .runtime_id = "runtime", .turn_id = "turn", .kind = "completed", .title = "Build" }), .{});
    try std.testing.expectEqualStrings("turn", done.turn_id);
}

test "push question actions require a complete single-choice form and fit the relay budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const choices = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\[{"id":"color","kind":"single","options":[{"id":"red","label":"Red"},{"id":"blue","label":"Blue"}]}]
    , .{});
    const actions = (try quickAnswers(a, choices)).?;
    try std.testing.expectEqualStrings("blue", actions[1].option_id);
    var multi = choices;
    try multi.array.items[0].object.put(a, "kind", .{ .string = "multi" });
    try std.testing.expect(try quickAnswers(a, multi) == null);
    try multi.array.append(.null);
    try std.testing.expect(try quickAnswers(a, multi) == null);
    const oversized: seal.QuickAnswer = .{ .id = "color", .option_id = "red", .label = repeatString("\x01", 160) };
    const bytes = try encodePayload(a, .{
        .runtime_id = "r",
        .kind = "input_needed",
        .question_id = "card",
        .title = "Colors",
        .snippet = "Choose a color",
        .quick_answers = &.{ oversized, oversized, oversized },
    });
    const decoded = try std.json.parseFromSliceLeaky(Payload, a, bytes, .{});
    try std.testing.expect(decoded.quick_answers == null);
    try std.testing.expectEqualStrings("Choose a color", decoded.snippet);
}
