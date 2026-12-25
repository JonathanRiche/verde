//! Resumable file downloads (docs/core-api.md §13). Policy lives here: what to
//! request, whether a response may be joined to the partial file, when to retry
//! and when to give up. The platform moves bytes into a private partial file and
//! writes nothing before `download_write`, so no file ever mixes two versions.
//!
//! Attempts are correlated by the entries below, not by `State.pending`: losing
//! or replacing the transport does not cancel a download that still gets bytes.
//!
//! `app` downloads are one stream resumed with Range. `system` downloads are cut
//! into slices, each a complete response fetched by its own task of the phone's
//! downloader, because that downloader may resume a Range request in the wrong
//! place and loses a whole task's bytes when it fails.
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
/// A slice response names its place and version only here, never in standard
/// headers the phone's downloader could resume by.
pub const SLICE_HEADER = "X-Verde-Slice";
pub const SLICE_ETAG_HEADER = "X-Verde-File-ETag";

/// Attempts that may run at once per host; later ones wait in `queue`.
pub const MAX_ACTIVE = 2;
/// Fewer than the gateway's passes per device, since each uses one.
pub const MAX_SYSTEM_ACTIVE = 4;
pub const MAX_ENTRIES = 16;
/// Slices are this long, or longer so that a file has at most `MAX_SLICES`.
pub const SLICE_BYTES: i64 = 8 * 1024 * 1024;
pub const MAX_SLICES = 64;
/// No total limit: an attempt ends when nothing arrives for this long.
pub const IDLE_TIMEOUT_MS: u32 = 30_000;
/// Platforms report progress at most this often.
pub const PROGRESS_INTERVAL_MS: u32 = 250;
/// Automatic attempts in a row without real progress before giving up.
pub const MAX_RETRIES = 5;
/// A slice given up after at least this long only waited its turn, and is asked for again after
/// about a second. One refused sooner waits longer each time, up to 30 s. (iOS was only seen to
/// repeat a waiting request by itself, but it may give one up, and a proxy may too.)
pub const LONG_WAIT_MS: i64 = 30_000;
/// In the background a refused slice is asked for again at once this often in a row.
pub const BACKGROUND_REPEATS = 3;
/// A `system` download ends when verde is open, nothing holds it back, and still
/// nothing has arrived from its host, for any `system` download, for this long.
pub const QUIET_LIMIT_MS: i64 = 5 * 60_000;
/// A host that is connected again ends the waits after free failures this often at most, so one
/// that comes and goes but sends no file isn't flooded.
const RELEASE_EVERY_MS: i64 = 60_000;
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
/// Bytes `start..end` of the file, `end` exclusive.
pub const Span = struct { start: i64, end: i64 };
/// What a platform saved to continue after its process ended. `app`: `received`
/// bytes from the start. `system`: the `saved` slices, and in `attached` those the
/// phone's downloader still runs or has finished without being heard.
pub const Resume = struct { received: i64 = 0, total: ?i64 = null, validator: ?[]const u8 = null, saved: []const Span = &.{}, attached: []const Span = &.{} };

const SliceState = enum { pending, running, stopping, saved };
const Slice = struct {
    start: i64,
    end: i64,
    state: SliceState = .pending,
    /// The running attempt, empty otherwise.
    effect_id: []const u8 = "",
    /// An OS task from an earlier process already fetches this one.
    attach: bool = false,
    accepted: bool = false,
    arrived: i64 = 0,
    /// Failures that count: see `retrySlice`.
    retries: u8 = 0,
    /// Failures in a row that don't, each soon after the slice was asked for.
    refusals: u8 = 0,
    retry_at_ms: i64 = 0,
    /// When the attempt began, by both clocks: the monotonic one may stand still while the phone sleeps.
    asked_ms: i64 = 0,
    asked_wall_ms: i64 = 0,
    /// Which pass the attempt carries.
    pass: u64 = 0,
};

/// `requesting`, `receiving` and `stopping` belong to `app`; a `system` entry
/// stays `waiting` while its slices keep their own state.
const Phase = enum { waiting, backoff, requesting, receiving, stopping, finished, failed, cancelled };
const Next = enum { again, retry, wait, restart, fail };
const Entry = struct {
    id: []const u8,
    path: []const u8,
    transport: Transport,
    fallback: ?Fallback = null,
    phase: Phase = .waiting,
    /// The host identity the bytes came from; another one discards them.
    identity: ?[]const u8 = null,
    /// The running `app` attempt, empty otherwise.
    effect_id: []const u8 = "",
    /// `system`: the whole file in order, once its size is known.
    slices: []const Slice = &.{},
    /// `system`: since when something could have arrived; null while verde can't tell.
    /// `app`: since when a connected host has only said that it isn't available.
    quiet_since_ms: ?i64 = null,
    /// The pass request under way, empty otherwise.
    pass_id: []const u8 = "",
    /// First byte the running attempt asked for.
    offset: i64 = 0,
    /// The running attempt was given `download_write`.
    accepted: bool = false,
    next: Next = .again,
    received: i64 = 0,
    total: ?i64 = null,
    validator: ?[]const u8 = null,
    /// Bytes have arrived before, so an interruption reads as "reconnecting".
    started: bool = false,
    retries: u8 = 0,
    /// Free failures in a row of a pass request or an `app` attempt: see `retryFree`.
    refusals: u8 = 0,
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
pub const State = struct {
    entries: []const Entry = &.{},
    /// When something last arrived for any `system` download. They share the host's turns, so one
    /// that waits behind another isn't stuck.
    heard_ms: i64 = 0,
    /// verde was not in the foreground when `pump` last ran.
    away: bool = false,
    /// The host was connected, with a live socket or a ticket for one, when `pump` last ran.
    connected: bool = false,
    /// When a returning host last ended a wait.
    released_ms: ?i64 = null,
};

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
    if (eq(context, "resume")) return "received total validator saved attached";
    if (eq(context, "saved") or eq(context, "attached")) return "start end";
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
        e.total = saved.total;
        e.validator = saved.validator;
        if (e.transport == .app) {
            e.received = saved.received;
        } else if (try restored(tx.allocator(), saved)) |slices| {
            e.slices = slices;
            tally(&e);
        } else {
            // Nothing says which version these bytes are, or they contradict each other.
            forget(&e);
            _ = try tx.emit("download_delete", .{ .download_id = e.id, .restart = true });
        }
        e.started = e.received > 0;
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
    const e: ?*Entry, const slice: ?*Slice = find: for (@constCast(tx.state.downloads.entries)) |*item| {
        if (item.effect_id.len > 0 and eq(item.effect_id, id)) break .{ item, null };
        for (@constCast(item.slices)) |*part| if (part.effect_id.len > 0 and eq(part.effect_id, id)) break :find .{ item, part };
    } else .{ null, null };
    if (eq(tag, "download_response")) {
        const r = try h.decode(Response, tx.allocator(), value);
        if (r.status < 100 or r.status > 599) return error.InvalidArgument;
        const item = e orelse return;
        if (slice) |part| {
            if (part.state == .running and !part.accepted) try respondSlice(tx, item, part, r);
        } else if (item.phase == .requesting) try respond(tx, item, r);
        tx.changed = true;
        return;
    }
    const position = try h.integer(value, "position");
    if (position < 0) return error.InvalidArgument;
    if (eq(tag, "download_progress")) {
        const item = e orelse return;
        if (slice) |part| {
            if (part.state != .running or !part.accepted or position <= part.start or position > part.end) return;
            // Also when the OS began this slice again: bytes do arrive.
            hear(tx);
            if (position <= part.start + part.arrived) return;
            part.arrived = position - part.start;
            tally(item);
        } else {
            if (item.phase != .receiving or position <= item.received or position > item.total.?) return;
            item.received = position;
        }
        // Announced alone and at a bounded rate, so progress never re-reads chats or workspaces.
        const now = tx.state.now_ms orelse 0;
        if (now - item.announced_ms < PROGRESS_INTERVAL_MS / 2) return;
        item.announced_ms = now;
        tx.progressed = true;
        return;
    }
    const done = try h.decode(struct { @"error": ?h.TransportFailure }, tx.allocator(), value);
    const item = e orelse return;
    if (slice) |part| try finishSlice(tx, item, part, position, done.@"error") else try finishAttempt(tx, item, position, done.@"error");
    tx.changed = true;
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
            if (current != null and fingerprint(current.?) == e.bearer) {
                e.auth_retried = true;
                try auth.unauthorized(tx, false);
            }
            try stop(tx, e, .again, null);
        },
        // Our gateway never refuses a precondition here, but it could only mean another version.
        409, 412 => try stop(tx, e, .restart, null),
        502...504 => try stop(tx, e, .wait, unavailable()),
        408, 425, 429, 500, 505...599 => try stop(tx, e, .retry, unavailable()),
        403 => try stop(tx, e, .fail, failure("forbidden", "The host refused access to this file.", true)),
        404, 410 => {
            forget(e);
            try stop(tx, e, .fail, gone());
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
    e.refusals = 0;
    e.quiet_since_ms = null;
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
        .wait => try retryFree(tx, e, wanted.?),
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
            .tls => try fail(tx, e, untrusted()),
            .resource => try fail(tx, e, unsaved()),
            .server_unavailable => try retry(tx, e, unavailable(), false),
            .timeout => try retry(tx, e, stalled(), !accepted),
            .network, .cancelled => try retry(tx, e, failure("connection_lost", "The connection to the host kept dropping.", true), !accepted and failed.kind == .network),
        }
    }
}

/// A slice is joined only as a complete 200 for exactly these bytes of this
/// version. Anything else, a 206 included, writes nothing.
fn respondSlice(tx: *h.Transaction, e: *Entry, slice: *Slice, r: Response) E!void {
    switch (r.status) {
        200 => {
            const plain = if (header(r, "content-encoding")) |coding| std.ascii.eqlIgnoreCase(coding, "identity") else true;
            const tag = header(r, SLICE_ETAG_HEADER);
            const place = header(r, SLICE_HEADER);
            if (tag != null and !eq(tag.?, e.validator.?)) return restart(tx, e);
            const wanted = try std.fmt.allocPrint(tx.allocator(), "{d}-{d}/{d}", .{ slice.start, slice.end, e.total.? });
            const length = if (header(r, "content-length")) |value| size(value) else null;
            if (!plain or tag == null or place == null or !eq(place.?, wanted) or length != slice.end - slice.start) {
                try stopSlice(tx, slice);
                return retrySlice(tx, e, slice, unusable(), true);
            }
            slice.accepted = true;
            hear(tx);
            e.started = true;
            e.auth_retried = false;
            _ = try tx.emit("download_write", .{
                .request_id = slice.effect_id,
                .download_id = e.id,
                .offset = slice.start,
                .truncate = false,
                .total = e.total.?,
                .validator = e.validator,
                .progress_interval_ms = PROGRESS_INTERVAL_MS,
            });
        },
        // Expired, or unknown to a restarted gateway. The slice waits for the next pass at no cost.
        401 => {
            try stopSlice(tx, slice);
            const current = e.pass orelse return;
            if (fingerprint(current) != slice.pass) return;
            if (e.auth_retried) return fail(tx, e, failure("unauthorized", "This phone's access was refused.", true));
            e.auth_retried = true;
            e.pass = null;
        },
        // The pass was issued for another version of the file.
        409, 412 => try restart(tx, e),
        206 => {
            try stopSlice(tx, slice);
            try retrySlice(tx, e, slice, unusable(), true);
        },
        408, 425, 429, 500, 502...599 => {
            try stopSlice(tx, slice);
            // An error of the file itself, or no more than "not now".
            try retrySlice(tx, e, slice, unavailable(), r.status == 500 or r.status >= 505);
        },
        403 => try fail(tx, e, failure("forbidden", "The host refused access to this file.", true)),
        404, 410 => {
            forget(e);
            try fail(tx, e, gone());
        },
        else => try fail(tx, e, unusable()),
    }
}

fn stopSlice(tx: *h.Transaction, slice: *Slice) E!void {
    _ = try tx.emit("download_stop", .{ .request_id = slice.effect_id });
    slice.state = .stopping;
}

fn finishSlice(tx: *h.Transaction, e: *Entry, slice: *Slice, position: i64, transport: ?h.TransportFailure) E!void {
    const whole = slice.accepted and transport == null and position == slice.end;
    const stopping = slice.state == .stopping;
    const broken = slice.accepted;
    slice.effect_id = "";
    slice.attach = false;
    slice.accepted = false;
    slice.arrived = 0;
    slice.state = if (whole) .saved else .pending;
    tally(e);
    if (whole) {
        hear(tx);
        return clearBudget(e);
    }
    if (stopping or settled(e.*)) return;
    const failed: h.TransportFailure = transport orelse .{ .kind = .network, .code = .reset };
    switch (failed.kind) {
        .tls => try fail(tx, e, untrusted()),
        .resource => try fail(tx, e, unsaved()),
        .server_unavailable => try retrySlice(tx, e, slice, unavailable(), broken),
        .timeout => try retrySlice(tx, e, slice, stalled(), broken),
        .network, .cancelled => try retrySlice(tx, e, slice, failure("connection_lost", "The connection to the host kept dropping.", true), broken),
    }
}

/// Like `retry`, for one slice: the others go on.
///
/// `counts`: the slice was accepted and then broke, its answer can't be used, or the host failed to
/// read the file (500). The first may cost a whole slice of mobile data, and none gets better by
/// waiting, so after `MAX_RETRIES` of one slice the download ends. Any saved slice resets every count.
///
/// Every other failure is free, however often it comes: most slices get nothing until it is their
/// turn, a proxy on the way or the OS might end that wait after a minute, and while the link is down
/// each request is refused at once. `quietTooLong` ends a download whose host sends nothing at all.
fn retrySlice(tx: *h.Transaction, e: *Entry, slice: *Slice, err: h.LocalError, counts: bool) E!void {
    if (gate(&tx.state, e.*) != null) return;
    const now = tx.state.now_ms orelse 0;
    var delay: i64 = undefined;
    if (counts) {
        slice.refusals = 0;
        slice.retries += 1;
        if (slice.retries > MAX_RETRIES) return fail(tx, e, err);
        delay = try backoff(tx, slice.retries);
    } else {
        const lasted = @max(now -| slice.asked_ms, tx.state.wall_time_ms -| slice.asked_wall_ms);
        if (lasted >= LONG_WAIT_MS) slice.refusals = 0;
        delay = try freeDelay(tx, &slice.refusals);
    }
    slice.retry_at_ms = now +| delay;
}

/// Counts one more free failure in a row: about 1, 2, 4, 8 and 16 s, then 30 s.
fn freeDelay(tx: *h.Transaction, refusals: *u8) E!i64 {
    refusals.* +|= 1;
    return backoff(tx, refusals.* +| 1);
}

/// The computer isn't there right now: a pass request got no answer, or it or an `app` attempt got
/// 502, 503 or 504. A proxy answers so while verde restarts, and verde itself only for something that
/// passes. Costs no retry, like a slice that is refused.
///
/// `quietTooLong` ends a `system` download. An `app` one has the host's connection checked once, as
/// after dropped connections: when the host is really away, the download waits for it without a
/// limit. A host that is connected and still says this for `QUIET_LIMIT_MS` ends the download.
fn retryFree(tx: *h.Transaction, e: *Entry, err: h.LocalError) E!void {
    e.phase = .waiting;
    if (gate(&tx.state, e.*) != null) return;
    const now = tx.state.now_ms orelse 0;
    if (e.transport == .app) {
        const since = e.quiet_since_ms orelse now;
        if (now - since >= QUIET_LIMIT_MS) return fail(tx, e, err);
        e.quiet_since_ms = since;
        if (!e.rechecked and e.refusals +| 1 >= RECHECK_AFTER) return recheck(tx, e);
    }
    e.phase = .backoff;
    e.retry_at_ms = now +| try freeDelay(tx, &e.refusals);
}

/// The host's connection looks fine but its answers say otherwise: probe it. The download waits.
fn recheck(tx: *h.Transaction, e: *Entry) E!void {
    e.rechecked = true;
    auth.suspendSession(tx);
    try tx.invalidateTransport();
    tx.state.stale = true;
}

/// Everything that waits after a free failure may go now. The delays of failures that count stay.
/// Returns whether anything waited.
fn endFreeDelays(e: *Entry) bool {
    var waited = e.refusals > 0 and e.phase == .backoff;
    if (waited) e.phase = .waiting;
    e.refusals = 0;
    for (@constCast(e.slices)) |*slice| {
        if (slice.refusals > 0 and slice.state == .pending) {
            slice.retry_at_ms = 0;
            waited = true;
        }
        slice.refusals = 0;
    }
    return waited;
}

/// An answer or bytes of some slice arrived.
fn hear(tx: *h.Transaction) void {
    tx.state.downloads.heard_ms = tx.state.now_ms orelse 0;
}

/// Judged only while verde is open and the download could run. A suspended app hears nothing, so
/// silence says nothing there; the pass, valid for an hour, ends the repeats.
fn quietTooLong(s: *const h.State, e: *Entry) bool {
    if (s.lifecycle != .foreground or link.holding(s) or gate(s, e.*) != null) {
        e.quiet_since_ms = null;
        return false;
    }
    const now = s.now_ms orelse 0;
    if (e.quiet_since_ms == null) e.quiet_since_ms = now;
    return now >= quietUntil(s, e.*).?;
}

/// When the download ends if nothing arrives before.
fn quietUntil(s: *const h.State, e: Entry) ?i64 {
    if (e.transport != .system) return null;
    const since = e.quiet_since_ms orelse return null;
    return @max(since, s.downloads.heard_ms) +| QUIET_LIMIT_MS;
}

/// Another version of the file: nothing saved so far may stay, whichever tasks still run.
fn restart(tx: *h.Transaction, e: *Entry) E!void {
    forget(e);
    e.pass = null;
    e.restarts += 1;
    if (e.restarts > MAX_RESTARTS) return fail(tx, e, changing());
    _ = try tx.emit("download_delete", .{ .download_id = e.id, .restart = true });
}

fn backoff(tx: *h.Transaction, retries: u8) E!i64 {
    const jitter: u32 = @intCast((tx.state.config.jitter_seed +% tx.state.next_id) % (connection.RECONNECT_MAX_JITTER_MS + 1));
    return @intCast(connection.reconnectDelayMs(retries, jitter) catch return error.InvalidArgument);
}

/// The file cut into slices. `null` when the saved record can't be of one file.
fn restored(a: A, saved: Resume) E!?[]const Slice {
    const total = saved.total orelse return null;
    if (saved.validator == null) return null;
    const spans = saved.saved;
    if (spans.len + saved.attached.len > 2 * MAX_SLICES) return null;
    const known = try a.alloc(Slice, spans.len + saved.attached.len);
    for (spans, known[0..spans.len]) |span, *slice| slice.* = .{ .start = span.start, .end = span.end, .state = .saved };
    for (saved.attached, known[spans.len..]) |span, *slice| slice.* = .{ .start = span.start, .end = span.end, .attach = true };
    std.mem.sort(Slice, known, {}, struct {
        fn before(_: void, x: Slice, y: Slice) bool {
            return x.start < y.start;
        }
    }.before);
    return plan(a, total, known);
}

/// Cuts what `known` leaves open. The cut depends on the size alone, so it is
/// the same again after a relaunch.
fn plan(a: A, total: i64, known: []const Slice) E!?[]const Slice {
    if (total == 0) {
        if (known.len > 1 or (known.len == 1 and (known[0].start != 0 or known[0].end != 0))) return null;
        return if (known.len == 1) known else try a.dupe(Slice, &.{.{ .start = 0, .end = 0 }});
    }
    const step = @max(SLICE_BYTES, @divFloor(total - 1, MAX_SLICES) + 1);
    var slices: std.ArrayList(Slice) = .empty;
    var at: i64 = 0;
    for (0..known.len + 1) |i| {
        const until = if (i < known.len) known[i].start else total;
        if (until < at) return null;
        while (at < until) : (at = slices.items[slices.items.len - 1].end) try slices.append(a, .{ .start = at, .end = @min(at +| step, until) });
        if (i == known.len) break;
        if (known[i].end <= known[i].start or known[i].end > total) return null;
        try slices.append(a, known[i]);
        at = known[i].end;
    }
    return slices.items;
}

/// Saved plus arriving bytes. A slice that fails gives its bytes back.
fn tally(e: *Entry) void {
    e.received = 0;
    for (e.slices) |slice| e.received += if (slice.state == .saved) slice.end - slice.start else slice.arrived;
}

/// Backs off, or gives up once the budget is spent. Time without a usable
/// connection costs nothing: `pump` holds the download until the host is back.
fn retry(tx: *h.Transaction, e: *Entry, err: h.LocalError, unreachable_host: bool) E!void {
    e.phase = .waiting;
    if (gate(&tx.state, e.*) != null) return;
    e.refusals = 0;
    e.retries += 1;
    if (unreachable_host and !e.rechecked and e.retries >= RECHECK_AFTER and e.transport == .app) return recheck(tx, e);
    // Slices the OS still fetches need no new pass, so their download goes on.
    if (busy(e.*)) e.retries = @min(e.retries, MAX_RETRIES);
    if (e.retries > MAX_RETRIES) return fail(tx, e, err);
    e.phase = .backoff;
    e.retry_at_ms = (tx.state.now_ms orelse 0) +| try backoff(tx, e.retries);
}

fn fail(tx: *h.Transaction, e: *Entry, err: h.LocalError) E!void {
    e.phase = .failed;
    e.@"error" = err;
    e.pass_id = "";
    e.quiet_since_ms = null;
    if (e.slices.len > 0) {
        for (@constCast(e.slices)) |*slice| {
            if (slice.state == .running) try stopSlice(tx, slice);
            slice.arrived = 0;
            slice.retry_at_ms = 0;
        }
        tally(e);
    }
    // Nothing to continue from: don't leave a useless file behind.
    if (!resumable(e.*)) {
        forget(e);
        _ = try tx.emit("download_delete", .{ .download_id = e.id, .restart = err.retryable });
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
    // The OS keeps its own tasks after this process; the next one attaches to them.
    if (s.lifecycle == .stopped) {
        for (@constCast(s.downloads.entries)) |*e| if (streaming(e.*)) try stop(tx, e, .again, null);
        return;
    }
    if (eq(s.auth_state, "signing_out") or eq(s.auth_state, "signed_out") or eq(s.auth_state, "unpaired")) return wipe(tx);
    const away = s.lifecycle != .foreground;
    const connected = link.ready(s) and !s.auth.need_ticket;
    if (away and !s.downloads.away) {
        // verde may be suspended soon and see no timer: the OS gets every slice that waits for one.
        for (@constCast(s.downloads.entries)) |*e| _ = endFreeDelays(e);
    } else if (connected and !s.downloads.connected) {
        // A host that is back answers now, so nothing sits out a delay from the drop.
        const clock = s.now_ms orelse 0;
        if (clock - (s.downloads.released_ms orelse clock -| RELEASE_EVERY_MS) >= RELEASE_EVERY_MS) {
            for (@constCast(s.downloads.entries)) |*e| {
                if (endFreeDelays(e)) s.downloads.released_ms = clock;
            }
        }
    }
    s.downloads.away = away;
    s.downloads.connected = connected;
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
        // The limit for `app` is for a host that is connected.
        if (e.transport == .app and gate(s, e.*) != null) e.quiet_since_ms = null;
        // Lost with the transport.
        if (e.pass_id.len > 0 and !tracked(s, e.pass_id)) e.pass_id = "";
        // The platform's own connection pauses in the background, and while trust in the host is
        // unsettled. Every byte stays; the OS downloader keeps running by itself.
        if (streaming(e.*) and (s.lifecycle == .background or s.auth.blocked or s.auth.proposal != null)) try stop(tx, e, .again, null);
        if (e.phase == .backoff and (gate(s, e.*) != null or (s.now_ms orelse 0) >= e.retry_at_ms)) e.phase = .waiting;
    }
    var active: usize = 0;
    var system: usize = 0;
    for (s.downloads.entries) |e| {
        active += @intFromBool(streaming(e) or e.phase == .stopping);
        system += @intFromBool(!settled(e) and (busy(e) or e.pass_id.len > 0));
    }
    for (@constCast(s.downloads.entries)) |*e| {
        if (settled(e.*)) continue;
        if (e.transport == .system) {
            try pumpSystem(tx, e, &system);
            continue;
        }
        if (e.phase != .waiting) continue;
        if (e.received > 0 and e.total != null and e.received == e.total.? and e.validator != null) {
            complete(tx, e);
        } else if (active < MAX_ACTIVE and gate(s, e.*) == null) {
            try send(tx, e);
            active += 1;
        }
    }
    var due: ?i64 = null;
    const now = s.now_ms orelse 0;
    for (s.downloads.entries) |e| {
        if (e.phase == .backoff) due = @min(due orelse e.retry_at_ms, e.retry_at_ms);
        if (settled(e)) continue;
        if (quietUntil(s, e)) |at| due = @min(due orelse at, at);
        for (e.slices) |slice| if (slice.state == .pending and slice.retry_at_ms > now) {
            due = @min(due orelse slice.retry_at_ms, slice.retry_at_ms);
        };
    }
    // Re-armed here because transport invalidation cancels every timer.
    if (due) |at| {
        for (s.pending) |p| if (p.kind == .timer and eq(p.purpose, RETRY_TIMER) and p.deadline <= at) return;
        try tx.setTimer(RETRY_TIMER, @intCast(@max(0, at - (s.now_ms orelse 0))));
    }
}

fn pumpSystem(tx: *h.Transaction, e: *Entry, active: *usize) E!void {
    const s = &tx.state;
    var missing = e.slices.len == 0;
    var ready = missing;
    for (@constCast(e.slices)) |*slice| {
        // The OS already runs these, so they need neither a pass nor a connection.
        if (slice.state == .pending and slice.attach) try fetchSlice(tx, e, slice);
        missing = missing or slice.state != .saved;
        ready = ready or sendable(s, slice.*);
    }
    if (!missing) return complete(tx, e);
    if (quietTooLong(s, e)) return fail(tx, e, stalled());
    if (!ready or e.phase != .waiting or e.pass_id.len > 0 or gate(s, e.*) != null) return;
    if (!busy(e.*)) {
        if (active.* >= MAX_SYSTEM_ACTIVE) {
            e.quiet_since_ms = null;
            return;
        }
        active.* += 1;
    }
    if (e.slices.len == 0 or !passReady(s, e.*)) return requestPass(tx, e);
    // All at once: the OS delays tasks that are created in the background.
    for (@constCast(e.slices)) |*slice| if (sendable(s, slice.*)) try fetchSlice(tx, e, slice);
}

/// A suspended app may never see a timer, so in the background nothing waits for its delay, except
/// a slice that was refused several times in a row: asking at once forever would be a busy loop.
/// That one goes once `LONG_WAIT_MS` have passed on the clock that also runs while the phone sleeps.
fn sendable(s: *const h.State, slice: Slice) bool {
    if (slice.state != .pending) return false;
    return slice.retry_at_ms <= (s.now_ms orelse 0) or (s.lifecycle != .foreground and (slice.refusals <= BACKGROUND_REPEATS or s.wall_time_ms -| slice.asked_wall_ms >= LONG_WAIT_MS));
}

/// A changed network leaves the platform's connections on a dead route: end
/// them now, and `pump` continues when the host is connected again.
pub fn networkChanged(tx: *h.Transaction) E!void {
    for (@constCast(tx.state.downloads.entries)) |*e| {
        if (streaming(e.*)) try stop(tx, e, .again, null);
    }
}

/// The retry timer (handled by `pump`) and pass answers.
pub fn timerOrPass(tx: *h.Transaction, p: h.Pending, value: V) E!bool {
    if (p.kind == .timer) return eq(p.purpose, RETRY_TIMER);
    if (p.kind != .http or !eq(p.key, PASS_KEY)) return false;
    const e = for (@constCast(tx.state.downloads.entries)) |*item| {
        if (item.pass_id.len > 0 and eq(item.pass_id, p.id)) break item;
    } else return true;
    e.pass_id = "";
    tx.changed = true;
    const err = try h.field(value, "error");
    if (err != .null) {
        const kind = try h.string(err, "kind");
        if (eq(kind, "tls")) {
            try fail(tx, e, untrusted());
        } else if (eq(kind, "resource")) {
            // The phone's own trouble, not a lost request.
            try retry(tx, e, failure("connection_lost", "The connection to the host kept dropping.", true), false);
        } else try retryFree(tx, e, failure("connection_lost", "The connection to the host kept dropping.", true));
        return true;
    }
    const status = try h.integer(value, "status");
    if (status < 502 or status > 504) {
        // The host itself answered, which ends the silence. The slices get their own five minutes.
        e.quiet_since_ms = null;
        e.refusals = 0;
    }
    switch (status) {
        200 => {
            const issued = readPass(tx, value) catch |failed| {
                if (failed == error.OutOfMemory) return error.OutOfMemory;
                try fail(tx, e, unusable());
                return true;
            };
            if (e.slices.len > 0 and (e.total.? != issued.size or !eq(e.validator.?, issued.etag))) {
                try restart(tx, e);
                if (e.phase == .failed) return true;
            }
            if (e.slices.len == 0) {
                e.total = issued.size;
                e.validator = issued.etag;
                e.slices = (try plan(tx.allocator(), issued.size, &.{})).?;
            }
            e.pass = issued.pass;
            e.pass_expires_ms = tx.state.wall_time_ms +| issued.expires_in_ms;
            e.retries = 0;
            e.pass_auth_retried = false;
        },
        404, 405 => if (try missingFile(tx, value)) {
            forget(e);
            try fail(tx, e, gone());
        } else {
            // Gateways without passes have no such route. The app's own connection takes over:
            // the access token never goes to the OS's downloader.
            if (e.slices.len > 0) _ = try tx.emit("download_delete", .{ .download_id = e.id, .restart = true });
            forget(e);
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
        502...504 => try retryFree(tx, e, unavailable()),
        408, 425, 429, 500, 505...599 => try retry(tx, e, unavailable(), false),
        else => try fail(tx, e, unusable()),
    }
    return true;
}

/// The lifetime is relative: the phone's clock may be hours off the host's.
const Pass = struct { pass: []const u8, expires_in_ms: i64, size: i64, etag: []const u8 };

fn readPass(tx: *h.Transaction, value: V) E!Pass {
    const a = tx.allocator();
    const body = try auth.decode64(a, try h.string(value, "body_base64"));
    const issued = try h.decode(Pass, a, try h.parse(a, body));
    if (issued.pass.len == 0 or !headerSafe(issued.pass) or issued.expires_in_ms <= PASS_MARGIN_MS) return error.InvalidArgument;
    if (issued.size < 0 or issued.etag.len <= 2 or issued.etag[0] != '"' or !headerSafe(issued.etag)) return error.InvalidArgument;
    return issued;
}

/// A gateway with passes says why there is none; one without has no such route.
fn missingFile(tx: *h.Transaction, value: V) E!bool {
    const a = tx.allocator();
    const encoded = try h.field(value, "body_base64");
    if (encoded != .string) return false;
    const body = auth.decode64(a, encoded.string) catch |err| return if (err == error.OutOfMemory) err else false;
    const answer = h.parse(a, body) catch |err| return if (err == error.OutOfMemory) err else false;
    if (answer != .object) return false;
    const code = answer.object.get("error") orelse return false;
    return code == .string and eq(code.string, "file_not_found");
}

fn requestPass(tx: *h.Transaction, e: *Entry) E!void {
    const a = tx.allocator();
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
    e.pass_id = id;
    e.bearer = fingerprint(bearer);
    tx.changed = true;
}

/// One slice as its own request. It carries the pass and never the access
/// token, and no Range: the slice is in the URL.
fn fetchSlice(tx: *h.Transaction, e: *Entry, slice: *Slice) E!void {
    const a = tx.allocator();
    const Header = @import("wire.zig").Header;
    const origin = tx.state.config.https_url orelse "";
    const pass = if (slice.attach) "" else e.pass.?;
    slice.effect_id = try tx.emit("download_fetch", .{
        .download_id = e.id,
        .transport = e.transport,
        .attach = slice.attach,
        .url = if (slice.attach) "" else try std.fmt.allocPrint(a, "{s}&from={d}&to={d}", .{ try files.downloadUrl(a, origin, e.path), slice.start, slice.end }),
        .headers = if (slice.attach) &[_]Header{} else &[_]Header{ .{ .name = PASS_HEADER, .value = pass }, .{ .name = "Accept-Encoding", .value = "identity" } },
        .offset = slice.start,
        .end = slice.end,
        .total = e.total,
        .validator = e.validator,
        .idle_timeout_ms = IDLE_TIMEOUT_MS,
        .tls = .{ .origin = origin, .spki_sha256 = pinOf(&tx.state) orelse "" },
    });
    slice.state = .running;
    slice.asked_ms = tx.state.now_ms orelse 0;
    slice.asked_wall_ms = tx.state.wall_time_ms;
    slice.pass = fingerprint(pass);
    slice.retry_at_ms = 0;
    tx.changed = true;
}

/// The `app` stream: the rest of the file from the last saved byte.
fn send(tx: *h.Transaction, e: *Entry) E!void {
    const a = tx.allocator();
    const Header = @import("wire.zig").Header;
    if (e.received > 0 and !resumable(e.*)) forget(e);
    const origin = tx.state.config.https_url.?;
    const bearer = tx.state.rpc.bearer.?;
    var headers: std.ArrayList(Header) = .empty;
    try headers.append(a, .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{bearer}) });
    try headers.append(a, .{ .name = "Accept-Encoding", .value = "identity" });
    if (e.received > 0) {
        try headers.append(a, .{ .name = "Range", .value = try std.fmt.allocPrint(a, "bytes={d}-", .{e.received}) });
        try headers.append(a, .{ .name = "If-Range", .value = e.validator.? });
    }
    e.effect_id = try tx.emit("download_fetch", .{
        .download_id = e.id,
        .transport = e.transport,
        .attach = false,
        .url = try files.downloadUrl(a, origin, e.path),
        .headers = headers.items,
        .offset = e.received,
        .end = @as(?i64, null),
        .total = @as(?i64, null),
        .validator = @as(?[]const u8, null),
        .idle_timeout_ms = IDLE_TIMEOUT_MS,
        .tls = .{ .origin = origin, .spki_sha256 = pinOf(&tx.state).? },
    });
    e.bearer = fingerprint(bearer);
    e.phase = .requesting;
    e.accepted = false;
    e.offset = e.received;
    tx.changed = true;
}

/// Null when an attempt may start now; otherwise what it waits for.
fn gate(s: *const h.State, e: Entry) ?Waiting {
    if (!s.network_available) return .network;
    // The pass is only good for slices. Without any, a new pass is asked for, and that needs the host.
    if (e.transport == .system and e.slices.len > 0 and passReady(s, e)) return if (s.config.https_url == null or pinOf(s) == null or s.auth.blocked) .host else null;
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

/// `system`: the OS holds at least one of its tasks.
fn busy(e: Entry) bool {
    for (e.slices) |slice| if (slice.state == .running or slice.state == .stopping) return true;
    return false;
}

fn settled(e: Entry) bool {
    return e.phase == .finished or e.phase == .failed or e.phase == .cancelled;
}

fn resumable(e: Entry) bool {
    return e.received > 0 and e.validator != null and e.total != null;
}

fn clearBudget(e: *Entry) void {
    _ = endFreeDelays(e);
    e.quiet_since_ms = null;
    e.retries = 0;
    e.rechecked = false;
    e.auth_retried = false;
    e.pass_auth_retried = false;
    for (@constCast(e.slices)) |*slice| {
        slice.retries = 0;
        // The gateway has room for the next one now.
        slice.retry_at_ms = 0;
    }
}

/// The next attempt starts at zero; an `app` one's `download_write` truncates the file.
fn forget(e: *Entry) void {
    e.slices = &.{};
    e.received = 0;
    e.total = null;
    e.validator = null;
}

/// Ends an entry for good: `download_delete` also stops running attempts.
fn discard(tx: *h.Transaction, e: *Entry, phase: Phase, err: ?h.LocalError) E!void {
    _ = try tx.emit("download_delete", .{ .download_id = e.id, .restart = false });
    forget(e);
    e.phase = phase;
    e.effect_id = "";
    e.pass_id = "";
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
            else => if (!e.started) .waiting else if (running(e) and s.network_available) .downloading else .reconnecting,
        };
        item.* = .{
            .download_id = e.id,
            .path = e.path,
            .state = state,
            .received = e.received,
            .total = e.total,
            .transport = e.transport,
            .fallback = e.fallback,
            .waiting_for = waitingFor(s, e),
            .can_resume = e.phase == .failed and resumable(e),
            .@"error" = if (e.phase == .failed) e.@"error" else null,
        };
    }
    return .{ .items = items };
}

fn waitingFor(s: *const h.State, e: Entry) ?Waiting {
    if (e.phase != .waiting and e.phase != .stopping) return null;
    if (running(e)) return if (s.network_available) null else .network;
    if (gate(s, e)) |reason| return reason;
    if (e.phase == .stopping or busy(e) or e.pass_id.len > 0) return null;
    // All that is missing backs off after a failure.
    if (e.slices.len > 0) for (e.slices) |slice| {
        if (sendable(s, slice)) break;
    } else return null;
    return .queue;
}

fn running(e: Entry) bool {
    for (e.slices) |slice| if (slice.state == .running) return true;
    return false;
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

fn gone() h.LocalError {
    return failure("not_found", "This file no longer exists on the host.", false);
}

fn untrusted() h.LocalError {
    return failure("identity", "The host's identity couldn't be verified.", true);
}

fn unsaved() h.LocalError {
    return failure("storage_unavailable", "The phone couldn't save this file. Free up some space, then try again.", true);
}

fn stalled() h.LocalError {
    return failure("timeout", "The host stopped sending data.", true);
}

fn unavailable() h.LocalError {
    return failure("server_unavailable", "The host couldn't send this file.", true);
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
