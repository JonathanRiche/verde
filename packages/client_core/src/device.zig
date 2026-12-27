//! What this phone may do on the host, read with `device.self.get` whenever the
//! connection becomes ready. A phone paired with Chat access is limited to
//! supervised work, and the views leave out what the host refuses it anyway.
//! Until the host has answered, and when it can't, they show everything and the
//! host's refusal decides.
const std = @import("std");
const h = @import("host.zig");
const rpc = h.rpc;
const p = @import("projection.zig");
const E = h.ApiError;

const INTENT = "@device";

pub const State = struct {
    /// The pairing the answer is for; a new pairing starts unknown.
    device_id: []const u8 = "",
    supervised_only: bool = false,
    asked_id: []const u8 = "",
    due: bool = false,
    was_ready: bool = false,
    rpc_id: ?u64 = null,
    /// After a failed answer, when to ask again.
    ask_at: i64 = 0,
};
const ASK_AGAIN_MS = 30_000;

/// Whether the host only lets this phone do supervised work.
pub fn limited(state: *const h.State) bool {
    const credential = state.auth.credential orelse return false;
    return state.device.supervised_only and h.eq(state.device.device_id, credential.device_id);
}

pub fn pump(tx: *h.Transaction) E!void {
    const s = &tx.state.device;
    for (0..tx.state.rpc.results.len) |_| {
        const result = rpc.takeResult(tx).?;
        if (!h.eq(result.intent_id orelse "", INTENT)) {
            try append(tx.allocator(), &tx.state.rpc.results, result);
            continue;
        }
        // One from before a reconnect is left out.
        if (s.rpc_id == null or s.rpc_id.? != result.id) continue;
        s.rpc_id = null;
        if (result.@"error") |failure| {
            s.due = failure.retryable;
            s.ask_at = (tx.state.now_ms orelse 0) + ASK_AGAIN_MS;
            continue;
        }
        s.device_id = s.asked_id;
        s.supervised_only = h.eq(p.s(result.value orelse .null, "max_access_mode"), "supervised");
        tx.changed = true;
    }
    const ready = tx.state.rpc.phase == .ready;
    if (ready and !s.was_ready) {
        s.due = true;
        s.ask_at = 0;
        // An answer still on its way was asked before.
        s.rpc_id = null;
    }
    s.was_ready = ready;
    if (!s.due or (tx.state.now_ms orelse 0) < s.ask_at or !ready or tx.state.lifecycle != .foreground or !tx.state.network_available) return;
    const credential = tx.state.auth.credential orelse return;
    s.due = false;
    for (credential.scopes) |scope| {
        if (h.eq(scope, "device:read")) break;
    } else return;
    s.asked_id = credential.device_id;
    s.rpc_id = rpc.request(tx, "device.self.get", .{}, .{ .mutation = false, .intent_id = INTENT }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // Busy or between connections: asked again at the next pump.
        else => {
            s.due = true;
            return;
        },
    };
}

fn append(a: std.mem.Allocator, list: *[]const rpc.Result, item: rpc.Result) E!void {
    const next = try a.alloc(rpc.Result, list.len + 1);
    @memcpy(next[0..list.len], list.*);
    next[list.len] = item;
    list.* = next;
}
