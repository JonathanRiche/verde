//! Resumable file downloads (docs/core-api.md §13). Policy lives here: what to
//! request, whether a response may be joined to the partial file, when to retry
//! and when to give up. The platform moves bytes into a private partial file and
//! writes nothing before `download_write`, so no file ever mixes two versions.
//!
//! Attempts are correlated by the entries below, not by `State.pending`: losing
//! or replacing the transport does not cancel a download that still gets bytes.
const std = @import("std");
const h = @import("host.zig");
const auth = @import("auth.zig");
const files = @import("files.zig");
const link = @import("link.zig");
const connection = @import("verde_remote").connection;
const V = std.json.Value;
const A = std.mem.Allocator;
const E = h.ApiError;
const eq = h.eq;

const SELECTOR = "downloads";
const RETRY_TIMER = "download_retry";
const PASS_KEY = "download_pass";
const PASS_PATH = "/api/file/pass";
pub const PASS_HEADER = "X-Verde-File-Pass";

/// Attempts that may run at once per host; later ones wait in `queue`.
pub const MAX_ACTIVE = 2;
pub const MAX_ENTRIES = 16;
/// No total limit: an attempt ends when nothing arrives for this long.
pub const IDLE_TIMEOUT_MS: u32 = 30_000;
/// Platforms report progress at most this often.
pub const PROGRESS_INTERVAL_MS: u32 = 250;
/// Automatic attempts in a row without real progress before giving up.
pub const MAX_RETRIES = 5;
/// Bytes one attempt must add to count as real progress.
pub const REAL_PROGRESS: i64 = 64 * 1024;
/// Dropped connections in a row before the host's own connection is re-checked.
const RECHECK_AFTER = 3;
/// Times the file may change under one download before giving up.
pub const MAX_RESTARTS = 5;
/// A pass this close to its expiry is replaced before use.
const PASS_MARGIN_MS = 60_000;

/// `app`: the platform's own connection, only while the core is in the
/// foreground. `system`: iOS's downloader, which outlives the app and
/// authenticates with a file pass instead of the short-lived bearer.
pub const Transport = enum { app, system };
pub const Status = enum { waiting, downloading, reconnecting, finished, failed, cancelled };
/// Why nothing is arriving: no network, host not connected, verde must be open, or other downloads run first.
pub const Waiting = enum { network, host, app, queue };
/// Why a `system` download runs as `app`: the host predates file passes, or this kind of file has none.
pub const Fallback = enum { host_too_old, not_supported };

/// `received` and `total` are bytes. `can_resume`: Retry continues from the
/// bytes already saved instead of starting over.
pub const Download = struct { download_id: []const u8, path: []const u8, state: Status, received: i64, total: ?i64 = null, transport: Transport, fallback: ?Fallback = null, waiting_for: ?Waiting = null, can_resume: bool = false, @"error": ?h.LocalError = null };
pub const View = struct { items: []const Download = &.{} };
/// What a platform saved from `download_write`, to continue after its process
/// ended. `attach`: an OS transfer that began at `received` still runs or has finished.
pub const Resume = struct { received: i64, total: ?i64 = null, validator: ?[]const u8 = null, attach: bool = false };

const Phase = enum { waiting, backoff, pass, requesting, receiving, stopping, finished, failed, cancelled };
const Next = enum { again, retry, restart, fail };
const Entry = struct {
    id: []const u8,
    path: []const u8,
    transport: Transport,
    fallback: ?Fallback = null,
    phase: Phase = .waiting,
    /// The host identity the bytes came from; another one discards them.
    identity: ?[]const u8 = null,
    /// The running attempt (or pass request), empty otherwise.
    effect_id: []const u8 = "",
    /// First byte the running attempt asked for.
    offset: i64 = 0,
    /// The running attempt was given `download_write`.
    accepted: bool = false,
    attach: bool = false,
    next: Next = .again,
    received: i64 = 0,
    total: ?i64 = null,
    validator: ?[]const u8 = null,
    /// Bytes have arrived before, so an interruption reads as "reconnecting".
    started: bool = false,
    retries: u8 = 0,
    restarts: u8 = 0,
    rechecked: bool = false,
    /// One fresh token (or pass) was already tried since the last accepted answer.
    auth_retried: bool = false,
    pass_auth_retried: bool = false,
    bearer: u64 = 0,
    pass: ?[]const u8 = null,
    pass_expires_ms: i64 = 0,
    retry_at_ms: i64 = 0,
    announced_ms: i64 = 0,
    @"error": ?h.LocalError = null,
};
pub const State = struct { entries: []const Entry = &.{} };

const Start = struct { download_id: []const u8, path: []const u8, transport: Transport = .app, @"resume": ?Resume = null };
const intent_tags = [_][]const u8{ "download_start", "download_retry", "download_cancel", "download_dismiss" };
const event_tags = [_][]const u8{ "download_response", "download_progress", "download_done" };

pub fn owns(tag: []const u8) bool {
    return listed(&intent_tags, tag);
}

pub fn isEvent(tag: []const u8) bool {
    return listed(&event_tags, tag);
}

pub fn receiptFields(context: []const u8) ?[]const u8 {
    if (eq(context, "download_start")) return "download_id path transport resume";
    if (eq(context, "resume")) return "received total validator attach";
    if (owns(context)) return "download_id";
    return null;
}

pub fn validate(a: A, tag: []const u8, event_value: V) E!void {
    const id = try h.string(event_value, "download_id");
    if (id.len == 0 or id.len > 64) return error.InvalidArgument;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidArgument;
    if (!eq(tag, "download_start")) return;
    const r = try h.decode(Start, a, event_value);
    const saved = r.@"resume" orelse return;
    if (saved.received < 0 or (saved.total != null and saved.total.? < saved.received)) return error.InvalidArgument;
    if (saved.validator) |v| if (!headerSafe(v)) return error.InvalidArgument;
}

pub fn intent(tx: *h.Transaction, tag: []const u8, event_value: V) E!void {
    if (!owns(tag)) return;
    const id = try h.string(event_value, "intent_id");
    const download_id = try h.string(event_value, "download_id");
    if (eq(tag, "download_start")) return start(tx, id, try h.decode(Start, tx.allocator(), event_value));
    const e = find(tx, download_id) orelse return receipt(tx, id, failure("not_found", "This download is no longer here.", false));
    if (eq(tag, "download_cancel")) {
        // `cancelled` is final, also when it races with the last byte.
        if (e.phase != .cancelled) try discard(tx, e, .cancelled, null);
    } else if (eq(tag, "download_dismiss")) {
        if (!settled(e.*)) return receipt(tx, id, failure("busy", "This download is still running.", false));
        try remove(tx, e);
    } else {
        if (e.phase != .failed) return receipt(tx, id, failure("busy", "This download isn't waiting for a retry.", false));
        e.phase = .waiting;
        e.@"error" = null;
        clearBudget(e);
        e.restarts = 0;
    }
    receipt(tx, id, null);
}

fn start(tx: *h.Transaction, id: []const u8, r: Start) E!void {
    const s = &tx.state;
    const attachment = files.attachedVideo(r.path) != null;
    if (!attachment and !files.validPath(r.path)) return receipt(tx, id, failure("invalid_path", "This file link can't be downloaded.", false));
    if (!signedIn(s)) return receipt(tx, id, failure("unavailable", "This host isn't connected.", true));
    if (find(tx, r.download_id) != null) return receipt(tx, id, failure("busy", "This download already exists.", false));
    // Settled entries make room, oldest first; a finished file waits for the platform to take it.
    if (s.downloads.entries.len >= MAX_ENTRIES) {
        const old = for (@constCast(s.downloads.entries)) |*e| {
            if (e.phase == .failed or e.phase == .cancelled) break e;
        } else return receipt(tx, id, failure("busy", "Too many downloads. Wait for one to finish.", true));
        try remove(tx, old);
    }
    var e: Entry = .{ .id = r.download_id, .path = r.path, .transport = r.transport };
    // Passes cover workspace files only.
    if (e.transport == .system and attachment) {
        e.transport = .app;
        e.fallback = .not_supported;
    }
    if (r.@"resume") |saved| {
        e.received = saved.received;
        e.total = saved.total;
        e.validator = saved.validator;
        e.started = saved.received > 0;
        e.attach = saved.attach and e.transport == .system;
    }
    const old = s.downloads.entries;
    const next = try tx.allocator().alloc(Entry, old.len + 1);
    @memcpy(next[0..old.len], old);
    next[old.len] = e;
    s.downloads.entries = next;
    receipt(tx, id, null);
}

/// Platform reports for one attempt. An unknown or replaced attempt changes nothing.
pub fn event(tx: *h.Transaction, tag: []const u8, value: V) E!void {
    const id = try h.string(value, "effect_id");
    const e = for (@constCast(tx.state.downloads.entries)) |*item| {
        if (item.effect_id.len > 0 and item.phase != .pass and eq(item.effect_id, id)) break item;
    } else null;
    if (eq(tag, "download_response")) {
        const r = try h.decode(Response, tx.allocator(), value);
        if (r.status < 100 or r.status > 599) return error.InvalidArgument;
        if (e) |item| if (item.phase == .requesting) {
            try respond(tx, item, r);
            tx.changed = true;
        };
        return;
    }
    const position = try h.integer(value, "position");
    if (position < 0) return error.InvalidArgument;
    if (eq(tag, "download_progress")) {
        const item = e orelse return;
        if (item.phase != .receiving or position <= item.received or position > item.total.?) return;
        item.received = position;
        // Announced alone and at a bounded rate, so progress never re-reads chats or workspaces.
        const now = tx.state.now_ms orelse 0;
        if (now - item.announced_ms < PROGRESS_INTERVAL_MS / 2) return;
        item.announced_ms = now;
        tx.progressed = true;
        return;
    }
    const done = try h.decode(struct { @"error": ?h.TransportFailure }, tx.allocator(), value);
    if (e) |item| {
        try finishAttempt(tx, item, position, done.@"error");
        tx.changed = true;
    }
}

const Response = struct { status: u16, headers: []const struct { name: []const u8, value: []const u8 } };

/// A value that appears exactly once; anything else is no evidence at all.
fn header(r: Response, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (r.headers) |item| if (std.ascii.eqlIgnoreCase(item.name, name)) {
        if (found != null) return null;
        found = item.value;
    };
    return if (found) |value| std.mem.trim(u8, value, " \t") else null;
}

/// A strong ETag, else Last-Modified (all that older gateways send). A weak
/// ETag never proves equal bytes.
fn validatorOf(r: Response) ?[]const u8 {
    if (header(r, "etag")) |tag| if (tag.len > 2 and tag[0] == '"' and headerSafe(tag)) return tag;
    if (header(r, "last-modified")) |date| if (date.len > 0 and date[0] != '"' and headerSafe(date)) return date;
    return null;
}

/// The response names the same version as the partial file, by the same kind of validator.
fn sameVersion(e: Entry, r: Response) bool {
    const saved = e.validator orelse return false;
    const sent = header(r, if (saved[0] == '"') "etag" else "last-modified") orelse return false;
    return eq(saved, sent);
}

const Range = struct { start: i64, end: i64, total: i64 };

fn contentRange(r: Response) ?Range {
    const value = header(r, "content-range") orelse return null;
    if (!std.mem.startsWith(u8, value, "bytes ")) return null;
    const slash = std.mem.indexOfScalar(u8, value, '/') orelse return null;
    const total = size(value[slash + 1 ..]) orelse return null;
    const span = value[6..slash];
    // 416: `bytes */total`.
    if (eq(span, "*")) return .{ .start = 0, .end = 0, .total = total };
    const dash = std.mem.indexOfScalar(u8, span, '-') orelse return null;
    const first = size(span[0..dash]) orelse return null;
    const last = size(span[dash + 1 ..]) orelse return null;
    if (last < first or last >= total) return null;
    return .{ .start = first, .end = last + 1, .total = total };
}

fn respond(tx: *h.Transaction, e: *Entry, r: Response) E!void {
    const plain = if (header(r, "content-encoding")) |coding| std.ascii.eqlIgnoreCase(coding, "identity") else true;
    switch (r.status) {
        200 => {
            const total = if (header(r, "content-length")) |value| size(value) else null;
            if (!plain or total == null) return stop(tx, e, .fail, unusable());
            // Not the range that was asked for: another version, or a host without ranges.
            if (e.offset > 0) {
                e.restarts += 1;
                if (e.restarts > MAX_RESTARTS) return stop(tx, e, .fail, changing());
            }
            e.total = total;
            e.validator = validatorOf(r);
            try accept(tx, e, 0);
        },
        206 => {
            const range = contentRange(r);
            if (e.offset == 0 or !plain) return stop(tx, e, .fail, unusable());
            const joins = range != null and range.?.start == e.offset and range.?.end == range.?.total and
                e.total != null and e.total.? == range.?.total and sameVersion(e.*, r);
            if (!joins) return stop(tx, e, .restart, null);
            try accept(tx, e, e.offset);
        },
        // Nothing left to send: either every byte is already here, or the file changed.
        416 => {
            const range = contentRange(r);
            if (range != null and e.received == range.?.total and e.total != null and e.total.? == range.?.total and sameVersion(e.*, r)) {
                return stop(tx, e, .again, null);
            }
            try stop(tx, e, .restart, null);
        },
        401 => {
            if (e.auth_retried) return stop(tx, e, .fail, failure("unauthorized", "This phone's access was refused.", true));
            // Refresh only the bearer this attempt used; another one may already have replaced it.
            const current = tx.state.rpc.bearer;
            if (e.transport == .system) {
                e.pass = null;
                e.auth_retried = true;
            } else if (current != null and fingerprint(current.?) == e.bearer) {
                e.auth_retried = true;
                try auth.unauthorized(tx, false);
            }
            try stop(tx, e, .again, null);
        },
        408, 425, 429, 500, 502...599 => try stop(tx, e, .retry, failure("server_unavailable", "The host couldn't send this file.", true)),
        403 => try stop(tx, e, .fail, failure("forbidden", "The host refused access to this file.", true)),
        404, 410 => {
            forget(e);
            try stop(tx, e, .fail, failure("not_found", "This file no longer exists on the host.", false));
        },
        413 => try stop(tx, e, .fail, failure("host_file_too_large", "This host only serves files up to 32 MB. Open it on your computer.", false)),
        else => try stop(tx, e, .fail, unusable()),
    }
}

fn accept(tx: *h.Transaction, e: *Entry, offset: i64) E!void {
    e.phase = .receiving;
    e.accepted = true;
    e.started = true;
    e.auth_retried = false;
    e.offset = offset;
    e.received = offset;
    e.announced_ms = tx.state.now_ms orelse 0;
    _ = try tx.emit("download_write", .{
        .request_id = e.effect_id,
        .download_id = e.id,
        .offset = offset,
        .truncate = true,
        .total = e.total.?,
        .validator = e.validator,
        .progress_interval_ms = PROGRESS_INTERVAL_MS,
    });
}

/// Asks the platform to end the attempt but keep its bytes; `next` runs on `download_done`.
fn stop(tx: *h.Transaction, e: *Entry, next: Next, err: ?h.LocalError) E!void {
    _ = try tx.emit("download_stop", .{ .request_id = e.effect_id });
    e.phase = .stopping;
    e.next = next;
    e.@"error" = err;
}

fn finishAttempt(tx: *h.Transaction, e: *Entry, position: i64, transport: ?h.TransportFailure) E!void {
    const stopping = e.phase == .stopping;
    const accepted = e.accepted;
    // Bytes saved without `download_write` are of unknown origin.
    if (!accepted and position > e.offset) forget(e) else e.received = position;
    e.effect_id = "";
    e.accepted = false;
    e.attach = false;
    const wanted = e.@"error";
    e.@"error" = null;
    if (e.received - e.offset >= REAL_PROGRESS) clearBudget(e);
    if (e.total) |total| {
        if (e.received > total) {
            forget(e);
            return retry(tx, e, changing(), false);
        }
        const restarting = stopping and (e.next == .restart or e.next == .fail);
        if (e.received == total and (accepted or e.received > 0) and !restarting) return complete(tx, e);
    }
    if (stopping) switch (e.next) {
        .again => e.phase = .waiting,
        .retry => try retry(tx, e, wanted.?, false),
        .restart => {
            forget(e);
            e.restarts += 1;
            if (e.restarts > MAX_RESTARTS) return fail(tx, e, changing());
            e.phase = .waiting;
        },
        .fail => try fail(tx, e, wanted.?),
    } else {
        const failed: h.TransportFailure = transport orelse .{ .kind = .network, .code = .reset };
        switch (failed.kind) {
            .tls => try fail(tx, e, failure("identity", "The host's identity couldn't be verified.", true)),
            .resource => try fail(tx, e, failure("storage_unavailable", "The phone couldn't save this file. Free up some space, then try again.", true)),
            .server_unavailable => try retry(tx, e, failure("server_unavailable", "The host couldn't send this file.", true), false),
            .timeout => try retry(tx, e, failure("timeout", "The host stopped sending data.", true), !accepted),
            .network, .cancelled => try retry(tx, e, failure("connection_lost", "The connection to the host kept dropping.", true), !accepted and failed.kind == .network),
        }
    }
}

/// Backs off, or gives up once the budget is spent. Time without a usable
/// connection costs nothing: `pump` holds the download until the host is back.
fn retry(tx: *h.Transaction, e: *Entry, err: h.LocalError, unreachable_host: bool) E!void {
    e.phase = .waiting;
    if (gate(&tx.state, e.*) != null) return;
    e.retries += 1;
    // The host's connection looks fine but new ones fail: probe it, and wait for the answer.
    if (unreachable_host and !e.rechecked and e.retries >= RECHECK_AFTER and e.transport == .app) {
        clearBudget(e);
        e.rechecked = true;
        auth.suspendSession(tx);
        try tx.invalidateTransport();
        tx.state.stale = true;
        return;
    }
    if (e.retries > MAX_RETRIES) return fail(tx, e, err);
    // The OS paces its own downloader, and a suspended app may never see a timer.
    if (tx.state.lifecycle != .foreground) return;
    const jitter: u32 = @intCast((tx.state.config.jitter_seed +% tx.state.next_id) % (connection.RECONNECT_MAX_JITTER_MS + 1));
    const delay = connection.reconnectDelayMs(e.retries, jitter) catch return error.InvalidArgument;
    e.phase = .backoff;
    e.retry_at_ms = (tx.state.now_ms orelse 0) +| @as(i64, @intCast(delay));
}

fn fail(tx: *h.Transaction, e: *Entry, err: h.LocalError) E!void {
    e.phase = .failed;
    e.@"error" = err;
    // Nothing to continue from: don't leave a useless file behind.
    if (!resumable(e.*)) {
        forget(e);
        _ = try tx.emit("download_delete", .{ .download_id = e.id });
    }
    tx.changed = true;
}

fn complete(tx: *h.Transaction, e: *Entry) void {
    e.phase = .finished;
    e.@"error" = null;
    e.pass = null;
    tx.changed = true;
}

/// Runs after every event: ends downloads whose host or access is gone, then
/// starts whatever may run.
pub fn pump(tx: *h.Transaction) E!void {
    const s = &tx.state;
    if (s.downloads.entries.len == 0) return;
    if (s.lifecycle == .stopped) {
        for (@constCast(s.downloads.entries)) |*e| if (streaming(e.*)) try stop(tx, e, .again, null);
        return;
    }
    if (eq(s.auth_state, "signing_out") or eq(s.auth_state, "signed_out") or eq(s.auth_state, "unpaired")) return wipe(tx);
    const refused = eq(s.auth_state, "repair_required");
    const current = try identity(tx);
    for (@constCast(s.downloads.entries)) |*e| {
        if (refused) {
            if (!settled(e.*) or e.phase == .finished) try discard(tx, e, .failed, failure("unauthorized", "This phone is no longer paired with the host.", false));
            continue;
        }
        if (current) |now| {
            if (e.identity == null) e.identity = now;
            if (!eq(e.identity.?, now)) {
                try discard(tx, e, .failed, failure("identity", "The host's identity changed.", false));
                continue;
            }
        }
        if (e.phase == .pass and !tracked(s, e.effect_id)) {
            e.phase = .waiting;
            e.effect_id = "";
        }
        // The platform's own connection pauses in the background, and while trust in the host is
        // unsettled. Every byte stays; the OS downloader keeps running by itself.
        if (e.transport == .app and streaming(e.*) and (s.lifecycle == .background or s.auth.blocked or s.auth.proposal != null)) try stop(tx, e, .again, null);
        if (e.phase == .backoff and (gate(s, e.*) != null or (s.now_ms orelse 0) >= e.retry_at_ms)) e.phase = .waiting;
    }
    var active: usize = 0;
    for (s.downloads.entries) |e| active += @intFromBool(streaming(e) or e.phase == .stopping or e.phase == .pass);
    for (@constCast(s.downloads.entries)) |*e| {
        if (e.phase != .waiting) continue;
        if (e.received > 0 and e.total != null and e.received == e.total.? and e.validator != null and !e.attach) {
            complete(tx, e);
            continue;
        }
        // The OS already runs this one, so it needs neither a slot nor a connection.
        if (e.attach) {
            try send(tx, e);
        } else if (active < MAX_ACTIVE and gate(s, e.*) == null) {
            try begin(tx, e);
            active += @intFromBool(e.phase != .waiting);
        }
    }
    var due: ?i64 = null;
    for (s.downloads.entries) |e| if (e.phase == .backoff) {
        due = @min(due orelse e.retry_at_ms, e.retry_at_ms);
    };
    // Re-armed here because transport invalidation cancels every timer.
    if (due) |at| {
        for (s.pending) |p| if (p.kind == .timer and eq(p.purpose, RETRY_TIMER) and p.deadline <= at) return;
        try tx.setTimer(RETRY_TIMER, @intCast(@max(0, at - (s.now_ms orelse 0))));
    }
}

/// A changed network leaves the platform's connections on a dead route: end
/// them now, and `pump` continues when the host is connected again.
pub fn networkChanged(tx: *h.Transaction) E!void {
    for (@constCast(tx.state.downloads.entries)) |*e| {
        if (e.transport == .app and streaming(e.*)) try stop(tx, e, .again, null);
    }
}

/// The retry timer (handled by `pump`) and pass answers.
pub fn timerOrPass(tx: *h.Transaction, p: h.Pending, value: V) E!bool {
    if (p.kind == .timer) return eq(p.purpose, RETRY_TIMER);
    if (p.kind != .http or !eq(p.key, PASS_KEY)) return false;
    const e = for (@constCast(tx.state.downloads.entries)) |*item| {
        if (item.phase == .pass and eq(item.effect_id, p.id)) break item;
    } else return true;
    e.phase = .waiting;
    e.effect_id = "";
    tx.changed = true;
    const err = try h.field(value, "error");
    if (err != .null) {
        if (eq(try h.string(err, "kind"), "tls")) {
            try fail(tx, e, failure("identity", "The host's identity couldn't be verified.", true));
        } else try retry(tx, e, failure("connection_lost", "The connection to the host kept dropping.", true), true);
        return true;
    }
    switch (try h.integer(value, "status")) {
        200 => {
            const issued = readPass(tx, value) catch |failed| {
                if (failed == error.OutOfMemory) return error.OutOfMemory;
                try fail(tx, e, unusable());
                return true;
            };
            e.pass = issued.pass;
            e.pass_expires_ms = tx.state.wall_time_ms +| issued.expires_in_ms;
            e.pass_auth_retried = false;
        },
        // Gateways without passes have no such route: continue over the app's own connection.
        404, 405 => {
            e.transport = .app;
            e.fallback = .host_too_old;
        },
        401 => {
            const bearer = tx.state.rpc.bearer;
            if (e.pass_auth_retried) {
                try fail(tx, e, failure("unauthorized", "This phone's access was refused.", true));
            } else if (bearer != null and fingerprint(bearer.?) == e.bearer) {
                e.pass_auth_retried = true;
                try auth.unauthorized(tx, false);
            }
        },
        403 => try fail(tx, e, failure("forbidden", "The host refused access to this file.", true)),
        429, 500...599 => try retry(tx, e, failure("server_unavailable", "The host couldn't send this file.", true), false),
        else => try fail(tx, e, unusable()),
    }
    return true;
}

/// The lifetime is relative: the phone's clock may be hours off the host's.
const Pass = struct { pass: []const u8, expires_in_ms: i64 };

fn readPass(tx: *h.Transaction, value: V) E!Pass {
    const a = tx.allocator();
    const body = try auth.decode64(a, try h.string(value, "body_base64"));
    const issued = try h.decode(Pass, a, try h.parse(a, body));
    if (issued.pass.len == 0 or issued.pass.len > 256 or !headerSafe(issued.pass) or issued.expires_in_ms <= PASS_MARGIN_MS) return error.InvalidArgument;
    return issued;
}

fn begin(tx: *h.Transaction, e: *Entry) E!void {
    const a = tx.allocator();
    if (e.received > 0 and !resumable(e.*)) forget(e);
    if (e.transport == .system and !passReady(&tx.state, e.*)) {
        const origin = tx.state.config.https_url.?;
        const bearer = tx.state.rpc.bearer.?;
        const id = try tx.emit("http_request", .{
            .method = "POST",
            .url = try std.fmt.allocPrint(a, "{s}{s}", .{ std.mem.trimEnd(u8, origin, "/"), PASS_PATH }),
            .headers = .{
                .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{bearer}) },
                .{ .name = "Content-Type", .value = "application/json" },
            },
            .body_base64 = try auth.encode64(a, try h.encode(a, .{ .path = e.path })),
            .timeout_ms = @as(u32, 15_000),
            .max_response_bytes = @as(u32, 4096),
            .tls = .{ .origin = origin, .spki_sha256 = pinOf(&tx.state).? },
        });
        try tx.track(.http, id, PASS_KEY);
        e.phase = .pass;
        e.effect_id = id;
        e.bearer = fingerprint(bearer);
        tx.changed = true;
        return;
    }
    try send(tx, e);
}

fn send(tx: *h.Transaction, e: *Entry) E!void {
    const a = tx.allocator();
    const Header = @import("wire.zig").Header;
    var url: []const u8 = "";
    var headers: std.ArrayList(Header) = .empty;
    const origin = tx.state.config.https_url orelse "";
    if (!e.attach) {
        url = try files.downloadUrl(a, origin, e.path);
        if (e.transport == .system) {
            try headers.append(a, .{ .name = PASS_HEADER, .value = e.pass.? });
        } else {
            const bearer = tx.state.rpc.bearer.?;
            e.bearer = fingerprint(bearer);
            try headers.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{bearer}) });
        }
        try headers.append(a, .{ .name = "Accept-Encoding", .value = "identity" });
        if (e.received > 0) {
            try headers.append(a, .{ .name = "Range", .value = try std.fmt.allocPrint(a, "bytes={d}-", .{e.received}) });
            try headers.append(a, .{ .name = "If-Range", .value = e.validator.? });
        }
    }
    e.effect_id = try tx.emit("download_fetch", .{
        .download_id = e.id,
        .transport = e.transport,
        .attach = e.attach,
        .url = url,
        .headers = headers.items,
        .offset = e.received,
        .end = @as(?i64, null),
        .idle_timeout_ms = IDLE_TIMEOUT_MS,
        .tls = .{ .origin = origin, .spki_sha256 = pinOf(&tx.state) orelse "" },
    });
    e.phase = .requesting;
    e.accepted = false;
    e.offset = e.received;
    tx.changed = true;
}

/// Null when an attempt may start now; otherwise what it waits for.
fn gate(s: *const h.State, e: Entry) ?Waiting {
    if (!s.network_available) return .network;
    if (e.transport == .system and passReady(s, e)) return if (s.config.https_url == null or pinOf(s) == null or s.auth.blocked) .host else null;
    // A background hold keeps what is open but starts nothing new.
    if (s.lifecycle != .foreground or link.holding(s)) return .app;
    if (s.config.https_url == null or s.auth.blocked or s.auth.proposal != null or s.rpc.bearer == null or s.rpc.spki_sha256 == null or !signedIn(s)) return .host;
    return null;
}

fn signedIn(s: *const h.State) bool {
    return eq(s.auth_state, "paired") or eq(s.auth_state, "loading");
}

fn pinOf(s: *const h.State) ?[]const u8 {
    return s.rpc.spki_sha256 orelse if (s.auth.pin) |pin| pin.spki_sha256 else null;
}

fn passReady(s: *const h.State, e: Entry) bool {
    return e.pass != null and e.pass_expires_ms -| PASS_MARGIN_MS > s.wall_time_ms;
}

/// What a re-pair or an accepted new key must not carry bytes across.
fn identity(tx: *h.Transaction) E!?[]const u8 {
    const pin = tx.state.auth.pin orelse return null;
    return try std.fmt.allocPrint(tx.allocator(), "{s}:{s}", .{ pin.runtime_id, pin.spki_sha256 });
}

fn streaming(e: Entry) bool {
    return e.phase == .requesting or e.phase == .receiving;
}

fn settled(e: Entry) bool {
    return e.phase == .finished or e.phase == .failed or e.phase == .cancelled;
}

fn resumable(e: Entry) bool {
    return e.received > 0 and e.validator != null and e.total != null;
}

fn clearBudget(e: *Entry) void {
    e.retries = 0;
    e.rechecked = false;
    e.auth_retried = false;
    e.pass_auth_retried = false;
}

/// The next attempt starts at zero; its `download_write` truncates the file.
fn forget(e: *Entry) void {
    e.received = 0;
    e.total = null;
    e.validator = null;
}

/// Ends an entry for good: `download_delete` also stops a running attempt.
fn discard(tx: *h.Transaction, e: *Entry, phase: Phase, err: ?h.LocalError) E!void {
    _ = try tx.emit("download_delete", .{ .download_id = e.id });
    forget(e);
    e.phase = phase;
    e.effect_id = "";
    e.pass = null;
    e.@"error" = err;
    tx.changed = true;
}

fn remove(tx: *h.Transaction, e: *Entry) E!void {
    try discard(tx, e, .cancelled, null);
    const old = tx.state.downloads.entries;
    const index = (@intFromPtr(e) - @intFromPtr(old.ptr)) / @sizeOf(Entry);
    const next = try tx.allocator().alloc(Entry, old.len - 1);
    @memcpy(next[0..index], old[0..index]);
    @memcpy(next[index..], old[index + 1 ..]);
    tx.state.downloads.entries = next;
}

fn wipe(tx: *h.Transaction) E!void {
    for (@constCast(tx.state.downloads.entries)) |*e| try discard(tx, e, .cancelled, null);
    tx.state.downloads = .{};
}

pub fn query(a: A, s: *const h.State, selector: []const u8) E!?V {
    if (!eq(selector, SELECTOR)) return null;
    return try h.parse(a, try h.encode(a, try view(a, s)));
}

pub fn scopes(a: A, before: *const h.State, after: *const h.State) E![]const []const u8 {
    if (before.downloads.entries.len == 0 and after.downloads.entries.len == 0) return &.{};
    const old = try view(a, before);
    const new = try view(a, after);
    return if (@import("state_clone.zig").equal(View, old, new)) &.{} else &.{SELECTOR};
}

fn view(a: A, s: *const h.State) E!View {
    const items = try a.alloc(Download, s.downloads.entries.len);
    for (s.downloads.entries, items) |e, *item| {
        const state: Status = switch (e.phase) {
            .receiving => .downloading,
            .finished => .finished,
            .failed => .failed,
            .cancelled => .cancelled,
            else => if (e.started) .reconnecting else .waiting,
        };
        item.* = .{
            .download_id = e.id,
            .path = e.path,
            .state = state,
            .received = e.received,
            .total = e.total,
            .transport = e.transport,
            .fallback = e.fallback,
            .waiting_for = if (e.phase == .waiting or e.phase == .stopping) gate(s, e) orelse if (e.phase == .waiting) .queue else null else null,
            .can_resume = e.phase == .failed and resumable(e),
            .@"error" = if (e.phase == .failed) e.@"error" else null,
        };
    }
    return .{ .items = items };
}

fn find(tx: *h.Transaction, id: []const u8) ?*Entry {
    for (@constCast(tx.state.downloads.entries)) |*e| if (eq(e.id, id)) return e;
    return null;
}

fn tracked(s: *const h.State, id: []const u8) bool {
    for (s.pending) |p| if (p.kind == .http and eq(p.id, id)) return true;
    return false;
}

fn listed(tags: []const []const u8, tag: []const u8) bool {
    for (tags) |item| if (eq(item, tag)) return true;
    return false;
}

/// Tells a replaced bearer from the current one without keeping a second copy.
fn fingerprint(bearer: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bearer);
}

fn headerSafe(value: []const u8) bool {
    if (value.len == 0 or value.len > 256) return false;
    for (value) |c| if (c < 0x20 or c >= 0x7f) return false;
    return true;
}

fn size(value: []const u8) ?i64 {
    if (value.len == 0) return null;
    for (value) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, value, 10) catch null;
}

fn unusable() h.LocalError {
    return failure("invalid_response", "The host's answer couldn't be used.", true);
}

fn changing() h.LocalError {
    return failure("file_changed", "This file keeps changing on the host.", true);
}

fn failure(code: []const u8, message: []const u8, retryable: bool) h.LocalError {
    return .{ .domain = "file", .code = code, .message = message, .retryable = retryable, .delivery = null };
}

/// The intent only starts, retries or ends something; its outcome is in `downloads`.
fn receipt(tx: *h.Transaction, id: []const u8, err: ?h.LocalError) void {
    for (@constCast(tx.state.receipts)) |*r| if (eq(r.operation.intent_id, id)) {
        r.operation.state = if (err == null) "succeeded" else "failed";
        r.operation.@"error" = err;
        if (r.operation.@"error") |*e| e.intent_id = id;
    };
    tx.changed = true;
}
