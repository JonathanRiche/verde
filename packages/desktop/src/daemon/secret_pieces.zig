//! Finds what is left of a secret whose beginning was cut off.
//!
//! A whole or shortened secret is known by its prefix (secret_text.zig). Its
//! end alone is just hexadecimal, so the daemon has to know what it gave out:
//! caller tokens (caller_token.zig) and chat keys (chat_keys.zig). Kept are
//! only hashes of short pieces, under a seed of this process.

const std = @import("std");
const Mutex = @import("../platform/fair_mutex.zig").Mutex;

const PROBE_LEN = 12;
const STRIDE = PROBE_LEN - 2;
/// Every piece this long holds a whole probe. What a shorter one leaves
/// unknown is still too much to guess.
const MIN_PIECE = PROBE_LEN + STRIDE - 1;

const Known = struct {
    /// Leaf lock: nothing else is taken while it is held.
    mutex: Mutex = .{},
    seed: ?u64 = null,
    /// Never freed: a few numbers per companion and running chat.
    probes: std.AutoHashMapUnmanaged(u64, void) = .empty,
};
var known: Known = .{};
const allocator = std.heap.page_allocator;

/// The hashes that stand for a lowercase hexadecimal secret of `len` bytes.
pub fn Probes(comptime len: usize) type {
    return [(len - PROBE_LEN) / STRIDE + 1]u64;
}

/// Starts looking for `secret`. Remembering it twice changes nothing.
pub fn remember(comptime len: usize, secret: *const [len]u8) Probes(len) {
    known.mutex.lock();
    defer known.mutex.unlock();
    const seed = known.seed orelse seed: {
        var bytes: [8]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().random(&bytes);
        known.seed = @bitCast(bytes);
        break :seed known.seed.?;
    };
    var probes: Probes(len) = undefined;
    for (&probes, 0..) |*probe, index| {
        probe.* = std.hash.Wyhash.hash(seed, secret[index * STRIDE ..][0..PROBE_LEN]);
        // This is a safety net: without memory for it, things go on.
        known.probes.put(allocator, probe.*, {}) catch {};
    }
    return probes;
}

/// Stops looking for a secret that is worth nothing any more.
pub fn forget(probes: []const u64) void {
    known.mutex.lock();
    defer known.mutex.unlock();
    for (probes) |probe| _ = known.probes.remove(probe);
}

/// Turns what is left in `text` of remembered secrets into asterisks.
pub fn hide(text: []u8) void {
    var at: usize = 0;
    while (at < text.len) {
        // Looking at every MIN_PIECE-th byte finds every long enough run.
        if (at + MIN_PIECE > text.len) return;
        var end = at + MIN_PIECE;
        while (end > at and isSecretByte(text[end - 1])) end -= 1;
        if (end > at) {
            at = end;
            continue;
        }
        end = at + MIN_PIECE;
        while (end < text.len and isSecretByte(text[end])) end += 1;
        if (holdsPiece(text[at..end])) @memset(text[at..end], '*');
        at = end;
    }
}

fn holdsPiece(run: []const u8) bool {
    known.mutex.lock();
    defer known.mutex.unlock();
    if (known.probes.count() == 0) return false;
    const seed = known.seed.?;
    for (0..run.len - PROBE_LEN + 1) |at|
        if (known.probes.contains(std.hash.Wyhash.hash(seed, run[at..][0..PROBE_LEN]))) return true;
    return false;
}

fn isSecretByte(byte: u8) bool {
    return switch (byte) {
        '0'...'9', 'a'...'f' => true,
        else => false,
    };
}

test "every long piece of a remembered secret is hidden until it is forgotten" {
    const testing = std.testing;
    var bytes: [32]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&bytes);
    const secret = std.fmt.bytesToHex(bytes, .lower);
    const probes = remember(secret.len, &secret);
    var buffer: [secret.len + 8]u8 = undefined;
    for (0..secret.len) |from| for (from + 1..secret.len + 1) |to| {
        const text = try std.fmt.bufPrint(&buffer, "x {s}\" y", .{secret[from..to]});
        hide(text);
        const hidden = std.mem.indexOfScalar(u8, text, '*') != null;
        try testing.expectEqual(to - from >= MIN_PIECE, hidden);
        if (hidden) try testing.expectEqual(to - from, std.mem.count(u8, text, "*"));
        try testing.expect(std.mem.startsWith(u8, text, "x ") and std.mem.endsWith(u8, text, "\" y"));
    };
    // Other hashes are left alone, and so is this one once it is worthless.
    var plain = "0123456789abcdef0123456789abcdef01234567".*;
    hide(&plain);
    try testing.expectEqualStrings("0123456789abcdef0123456789abcdef01234567", &plain);
    forget(&probes);
    var worthless = secret;
    hide(&worthless);
    try testing.expectEqualStrings(&secret, &worthless);
}
