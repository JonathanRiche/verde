//! K-17 index of per-thread chat records (K-10 drafts and follow-ups) so an
//! acknowledged sign-out can delete them. Chat records are keyed by a digest
//! and the secure store has no listing API, so the core records every digest
//! it may have written in `vc/1/<host_id>/chat_index`.
//!
//! A digest is indexed as soon as the thread's record is first read, which is
//! always before its first write. The index write is not awaited, so a process
//! death between the two writes can leave one record unindexed (auth.md).
const std = @import("std");
const h = @import("host.zig");
const chat = @import("chat.zig");
const rpc = h.rpc;
const V = std.json.Value;
const E = h.ApiError;
const eq = h.eq;

pub const RECORD = "chat_index";
pub const MAX = 4096;
/// A chat whose switch to Supervised hasn't reached the host. Its own record says so too, but is
/// only read when the chat is opened, and after a restart the switch must not wait for that.
pub const Unsaved = struct { workspace_id: []const u8, thread_id: []const u8 };
const Record = struct { version: u32 = 1, digests: []const []const u8 = &.{}, unsaved: []const Unsaved = &.{} };
pub const State = struct {
    digests: []const []const u8 = &.{},
    unsaved: []const Unsaved = &.{},
    loaded: bool = false,
    /// The last read failed; the next chat record or connection tries again.
    failed: bool = false,
    /// Something waits for what it says (`need`).
    wanted: bool = false,
    load_id: ?[]const u8 = null,
    save_id: ?[]const u8 = null,
    dirty: bool = false,
};

pub fn recordKey(tx: *h.Transaction) E![]const u8 {
    return std.fmt.allocPrint(tx.allocator(), "vc/1/{s}/" ++ RECORD, .{tx.state.config.host_id});
}
fn validDigest(d: []const u8) bool {
    if (d.len != 64) return false;
    for (d) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}
fn contains(list: []const []const u8, d: []const u8) bool {
    for (list) |item| if (eq(item, d)) return true;
    return false;
}
fn add(tx: *h.Transaction, list: *[]const []const u8, d: []const u8) E!bool {
    if (contains(list.*, d) or list.len >= MAX) return false;
    const next = try tx.allocator().alloc([]const u8, list.len + 1);
    @memcpy(next[0..list.len], list.*);
    next[list.len] = d;
    list.* = next;
    return true;
}

/// Digests of chat threads that may have a stored record right now.
pub fn live(tx: *h.Transaction) E![]const []const u8 {
    var out: []const []const u8 = &.{};
    for (tx.state.chat.threads) |*t| {
        if (!t.loaded and t.storage_id == null) continue;
        const key = try chat.recordKey(tx, t);
        _ = try add(tx, &out, key[std.mem.lastIndexOfScalar(u8, key, '/').? + 1 ..]);
    }
    return out;
}

fn knows(list: []const Unsaved, item: Unsaved) bool {
    for (list) |old| if (eq(old.workspace_id, item.workspace_id) and eq(old.thread_id, item.thread_id)) return true;
    return false;
}
fn append(tx: *h.Transaction, list: *[]const Unsaved, item: Unsaved) E!void {
    if (knows(list.*, item) or list.len >= 128) return;
    const next = try tx.allocator().alloc(Unsaved, list.len + 1);
    @memcpy(next[0..list.len], list.*);
    next[list.len] = item;
    list.* = next;
}
pub fn lists(state: *const h.State, workspace_id: []const u8, thread_id: []const u8) bool {
    return knows(state.chat_index.unsaved, .{ .workspace_id = workspace_id, .thread_id = thread_id });
}
/// Reads the index now instead of once the host's chats are listed.
pub fn need(tx: *h.Transaction) void {
    if (!tx.state.chat_index.loaded) tx.state.chat_index.wanted = true;
}
/// The chat is gone from the host.
pub fn forget(tx: *h.Transaction, gone: Unsaved) E!void {
    const s = &tx.state.chat_index;
    var next: []const Unsaved = &.{};
    for (s.unsaved) |item| if (!eq(item.workspace_id, gone.workspace_id) or !eq(item.thread_id, gone.thread_id)) try append(tx, &next, item);
    s.unsaved = next;
    s.dirty = true;
}
/// A chat that isn't loaded keeps its entry: only its record knows.
fn collect(tx: *h.Transaction) E!void {
    const s = &tx.state.chat_index;
    var next: []const Unsaved = &.{};
    for (s.unsaved) |item| {
        const settled = for (tx.state.chat.threads) |t| {
            if (eq(t.workspace_id, item.workspace_id) and eq(t.id, item.thread_id)) break (t.loaded or t.storage_id == null) and !t.saved.supervise;
        } else false;
        if (!settled) try append(tx, &next, item);
    }
    for (tx.state.chat.threads) |t| if (t.saved.supervise) try append(tx, &next, .{ .workspace_id = t.workspace_id, .thread_id = t.id });
    const same = next.len == s.unsaved.len and for (next) |item| {
        if (!knows(s.unsaved, item)) break false;
    } else true;
    if (same) return;
    s.unsaved = next;
    s.dirty = true;
}

/// Parse a stored index value; corrupt input yields no digests.
pub fn parse(tx: *h.Transaction, value_base64: V) E![]const []const u8 {
    return (try read(tx, value_base64)).digests;
}
fn read(tx: *h.Transaction, value_base64: V) E!Record {
    if (value_base64 != .string) return .{};
    const bytes = @import("auth.zig").decode64(tx.allocator(), value_base64.string) catch |err| {
        if (err == error.OutOfMemory) return err;
        return .{};
    };
    const record = std.json.parseFromSliceLeaky(Record, tx.allocator(), bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{};
    };
    if (record.version != 1) return .{};
    var out: []const []const u8 = &.{};
    for (record.digests) |d| if (validDigest(d)) {
        _ = try add(tx, &out, d);
    };
    return .{ .digests = out, .unsaved = record.unsaved };
}

pub fn pump(tx: *h.Transaction) E!void {
    const s = &tx.state.chat_index;
    if (tx.state.auth.removal.wiping or tx.state.lifecycle == .stopped) return;
    for (try live(tx)) |d| if (try add(tx, &s.digests, d)) {
        s.dirty = true;
    };
    try collect(tx);
    if (!s.loaded) {
        if (tx.state.rpc.phase != .ready) s.failed = false;
        // Read once the host's chats are listed as well: a switch to Supervised may still have to be sent.
        if (s.load_id == null and (s.dirty or s.wanted or (!s.failed and tx.state.rpc.phase == .ready and tx.state.sync.has_catalog))) {
            const key = try recordKey(tx);
            const id = try tx.emit("secure_store_get", .{ .key = key });
            try tx.track(.store_get, id, key);
            s.load_id = id;
            s.wanted = false;
        }
        return;
    }
    if (s.dirty and s.save_id == null) {
        const key = try recordKey(tx);
        const bytes = try h.encode(tx.allocator(), Record{ .digests = s.digests, .unsaved = s.unsaved });
        const id = try tx.emit("secure_store_put", .{ .key = key, .value_base64 = try rpc.encodeBase64(tx.allocator(), bytes) });
        try tx.track(.store_put, id, key);
        s.save_id = id;
        s.dirty = false;
    }
}

pub fn complete(tx: *h.Transaction, pending: h.Pending, event: V) E!bool {
    const s = &tx.state.chat_index;
    if (s.save_id != null and eq(s.save_id.?, pending.id)) {
        s.save_id = null;
        if ((try h.field(event, "error")) != .null) s.dirty = true;
        return true;
    }
    if (s.load_id == null or !eq(s.load_id.?, pending.id)) return false;
    s.load_id = null;
    // An unreadable index must not be overwritten with a partial list; retry
    // the read when the next chat record appears instead of on every event.
    if ((try h.field(event, "error")) != .null) {
        s.dirty = false;
        s.failed = true;
        return true;
    }
    s.loaded = true;
    const stored = try read(tx, try h.field(event, "value_base64"));
    for (stored.digests) |d| {
        _ = try add(tx, &s.digests, d);
    }
    for (stored.unsaved) |item| {
        try append(tx, &s.unsaved, item);
        // Its record was read before this, and failed or doesn't say so.
        for (tx.state.chat.threads, 0..) |t, i| if (eq(t.workspace_id, item.workspace_id) and eq(t.id, item.thread_id) and (t.loaded or t.storage_id == null)) try chat.superviseFromIndex(tx, i);
    }
    return true;
}
