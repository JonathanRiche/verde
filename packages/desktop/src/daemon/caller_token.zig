//! Proven caller identity for Verde MCP tool calls (contract R6). The MCP
//! server cannot see which chat called it, so the daemon hands each companion
//! turn a token that only the daemon can mint: the calling thread's identity
//! plus an HMAC under a per-process secret. Tool calls carry it back (the
//! `X-Verde-Caller` header, `VERDE_CALLER_TOKEN` for stdio, or a
//! `caller_token` argument) and the daemon verifies it. A bare
//! `parent_thread_id` is never proof.
//!
//! The token is in the companion's prompt, so it says who a call is meant to
//! be from, not who sent it. What must not be done in her name also needs her
//! running turn's key (chat_keys.zig), where her agent can carry one. Verde
//! keeps tokens out of the text it stores and shows (secret_text.zig).

const std = @import("std");
const Mutex = @import("../platform/fair_mutex.zig").Mutex;

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
pub const PREFIX = "vct1.";
const MAC_HEX_LEN = 32;
pub const MAX_TOKEN_BYTES: usize = 1024;

var secret: [32]u8 = undefined;
/// 0 = unset, 1 = being filled, 2 = ready.
var secret_state = std.atomic.Value(u8).init(0);

const secret_once = struct {
    fn call() void {
        if (secret_state.load(.acquire) == 2) return;
        if (secret_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
            std.Io.Threaded.global_single_threaded.io().random(&secret);
            secret_state.store(2, .release);
            return;
        }
        while (secret_state.load(.acquire) != 2) std.atomic.spinLoopHint();
    }
};

/// One chat. Thread ids alone repeat across workspaces.
pub const Caller = struct {
    workspace_id: []const u8,
    thread_id: []const u8,

    pub fn eql(self: Caller, other: Caller) bool {
        return std.mem.eql(u8, self.workspace_id, other.workspace_id) and std.mem.eql(u8, self.thread_id, other.thread_id);
    }
};

/// `vct1.<b64url workspace>.<b64url thread>.<mac hex>`.
pub fn mintAlloc(allocator: std.mem.Allocator, workspace_id: []const u8, thread_id: []const u8) ![]u8 {
    secret_once.call();
    minted.remember(mac(&secret, workspace_id, thread_id));
    return mintWithSecret(allocator, &secret, workspace_id, thread_id);
}

/// The secret parts of the latest tokens, to find what is left of one whose
/// beginning was cut off (`hideMinted`). Only companions get tokens, so there
/// are far fewer than fit.
const Minted = struct {
    /// Leaf lock: nothing else is taken while it is held.
    mutex: Mutex = .{},
    tags: [256][MAC_HEX_LEN]u8 = undefined,
    len: usize = 0,
    next: usize = 0,

    fn remember(self: *Minted, tag: [MAC_HEX_LEN]u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.tags[0..self.len]) |known| if (std.mem.eql(u8, &known, &tag)) return;
        self.tags[self.next] = tag;
        self.next = (self.next + 1) % self.tags.len;
        self.len = @min(self.len + 1, self.tags.len);
    }

    /// Whether `run` holds a tag or a long piece of one.
    fn partIn(self: *Minted, run: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.tags[0..self.len]) |*tag| {
            // Every piece of MIN_PIECE holds one of these three.
            for ([_]usize{ 0, PROBE_LEN - 2, 2 * (PROBE_LEN - 2) }) |at|
                if (std.mem.indexOf(u8, run, tag[at..][0..PROBE_LEN]) != null) return true;
        }
        return false;
    }
};
var minted: Minted = .{};
const PROBE_LEN = 12;
/// What a shorter piece leaves unknown is still too much to guess.
const MIN_PIECE = 2 * PROBE_LEN - 3;

/// Turns what is left in `text` of the secret part of tokens this process
/// minted into asterisks.
pub fn hideMinted(text: []u8) void {
    var at: usize = 0;
    while (at < text.len) {
        // Looking at every MIN_PIECE-th byte finds every long enough run.
        if (at + MIN_PIECE > text.len) return;
        var end = at + MIN_PIECE;
        while (end > at and isTagByte(text[end - 1])) end -= 1;
        if (end > at) {
            at = end;
            continue;
        }
        end = at + MIN_PIECE;
        while (end < text.len and isTagByte(text[end])) end += 1;
        if (minted.partIn(text[at..end])) @memset(text[at..end], '*');
        at = end;
    }
}

fn isTagByte(byte: u8) bool {
    return switch (byte) {
        '0'...'9', 'a'...'f' => true,
        else => false,
    };
}

/// The calling thread, or null for a token this process did not mint.
pub fn verifyAlloc(allocator: std.mem.Allocator, token: []const u8) !?Caller {
    secret_once.call();
    return verifyWithSecret(allocator, &secret, token);
}

/// Tests only: a token from a daemon with another key, such as an earlier process.
pub fn mintWithKeyForTest(allocator: std.mem.Allocator, key: *const [32]u8, workspace_id: []const u8, thread_id: []const u8) ![]u8 {
    comptime std.debug.assert(@import("builtin").is_test);
    return mintWithSecret(allocator, key, workspace_id, thread_id);
}

/// Integration tests only: a test process and the daemon it spawned agree on
/// a key, so the test can mint tokens that daemon accepts. Only an executable
/// whose root declares itself an integration test can compile a call to this.
pub fn useIntegrationTestKey(key: [32]u8) void {
    comptime std.debug.assert(@hasDecl(@import("root"), "VERDE_INTEGRATION_TEST"));
    secret = key;
    secret_state.store(2, .release);
}

fn mac(key: *const [32]u8, workspace_id: []const u8, thread_id: []const u8) [MAC_HEX_LEN]u8 {
    var out: [HmacSha256.mac_length]u8 = undefined;
    var hmac = HmacSha256.init(key);
    hmac.update(workspace_id);
    hmac.update(&.{0});
    hmac.update(thread_id);
    hmac.final(&out);
    return std.fmt.bytesToHex(out[0 .. MAC_HEX_LEN / 2].*, .lower);
}

const encoder = std.base64.url_safe_no_pad.Encoder;
const decoder = std.base64.url_safe_no_pad.Decoder;

fn mintWithSecret(allocator: std.mem.Allocator, key: *const [32]u8, workspace_id: []const u8, thread_id: []const u8) ![]u8 {
    const ws = try allocator.alloc(u8, encoder.calcSize(workspace_id.len));
    defer allocator.free(ws);
    _ = encoder.encode(ws, workspace_id);
    const thread = try allocator.alloc(u8, encoder.calcSize(thread_id.len));
    defer allocator.free(thread);
    _ = encoder.encode(thread, thread_id);
    const tag = mac(key, workspace_id, thread_id);
    return std.fmt.allocPrint(allocator, PREFIX ++ "{s}.{s}.{s}", .{ ws, thread, &tag });
}

fn verifyWithSecret(allocator: std.mem.Allocator, key: *const [32]u8, raw: []const u8) !?Caller {
    const token = std.mem.trim(u8, raw, " \t\r\n");
    if (token.len > MAX_TOKEN_BYTES or !std.mem.startsWith(u8, token, PREFIX)) return null;
    var parts = std.mem.splitScalar(u8, token[PREFIX.len..], '.');
    const ws_part = parts.next() orelse return null;
    const thread_part = parts.next() orelse return null;
    const tag = parts.next() orelse return null;
    if (parts.next() != null or tag.len != MAC_HEX_LEN) return null;
    const workspace_id = decode(allocator, ws_part) catch return null;
    errdefer allocator.free(workspace_id);
    const thread_id = decode(allocator, thread_part) catch {
        allocator.free(workspace_id);
        return null;
    };
    const expected = mac(key, workspace_id, thread_id);
    if (workspace_id.len == 0 or thread_id.len == 0 or !std.crypto.timing_safe.eql([MAC_HEX_LEN]u8, expected, tag[0..MAC_HEX_LEN].*)) {
        allocator.free(workspace_id);
        allocator.free(thread_id);
        return null;
    }
    return .{ .workspace_id = workspace_id, .thread_id = thread_id };
}

fn decode(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, try decoder.calcSizeForSlice(text));
    errdefer allocator.free(out);
    try decoder.decode(out, text);
    return out;
}

test "what is left of a minted token is hidden, other hex is not" {
    const a = std.testing.allocator;
    const token = try mintAlloc(a, "verde-companions", "companion-thread-hidden");
    defer a.free(token);
    const tag = token[token.len - MAC_HEX_LEN ..];
    for (0..MAC_HEX_LEN) |start| for (start + 1..MAC_HEX_LEN + 1) |end| {
        const piece = tag[start..end];
        for ([_][2][]const u8{ .{ "", "" }, .{ "head ", "\" tail" }, .{ "xyz", "g 0123456789" } }) |around| {
            const text = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ around[0], piece, around[1] });
            defer a.free(text);
            hideMinted(text);
            const kept = std.mem.indexOf(u8, text, piece) != null;
            try std.testing.expectEqual(piece.len < MIN_PIECE, kept);
            try std.testing.expect(std.mem.startsWith(u8, text, around[0]) and std.mem.endsWith(u8, text, around[1]));
        }
    };
    var plain = "commit 89abcdef0123456789abcdef0123456789abcdef and 00000000-0000-4000-8000-000000000000".*;
    const before = plain;
    hideMinted(&plain);
    try std.testing.expectEqualStrings(&before, &plain);
}

test "caller tokens round-trip and reject forgeries" {
    const a = std.testing.allocator;
    const token = try mintAlloc(a, "verde-companions", "companion-thread-1");
    defer a.free(token);
    const caller = (try verifyAlloc(a, token)).?;
    defer a.free(caller.workspace_id);
    defer a.free(caller.thread_id);
    try std.testing.expectEqualStrings("verde-companions", caller.workspace_id);
    try std.testing.expectEqualStrings("companion-thread-1", caller.thread_id);

    // Another key, a swapped thread, a bad tag, junk: all refused.
    const other_key = @as([32]u8, @splat(7));
    const foreign = try mintWithSecret(a, &other_key, "verde-companions", "companion-thread-1");
    defer a.free(foreign);
    try std.testing.expect((try verifyAlloc(a, foreign)) == null);
    const swapped = try mintWithSecret(a, &other_key, "verde-companions", "child");
    defer a.free(swapped);
    const forged = try std.fmt.allocPrint(a, "{s}{s}", .{ swapped[0 .. swapped.len - MAC_HEX_LEN], token[token.len - MAC_HEX_LEN ..] });
    defer a.free(forged);
    try std.testing.expect((try verifyAlloc(a, forged)) == null);
    for ([_][]const u8{ "", "vct1.", "vct1.a.b.c", "companion-thread-1", "vct1.x.y.zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz.extra" }) |junk| {
        try std.testing.expect((try verifyAlloc(a, junk)) == null);
    }
}
