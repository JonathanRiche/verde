//! Connection continuity: the background grace hold, the liveness check after
//! resuming from it, and the delayed connection notice the UI shows.
//!
//! A `background` while the connection is ready keeps it for `GRACE_MS`
//! instead of tearing it down, so a quick trip to another app resumes without
//! a reconnect. The hold ends with today's full background transition when its
//! timer fires, when the auth socket closes, on any transport invalidation
//! (network change, sign-out removal, shutdown) or on `background` with
//! `grace_ms: 0`. A held handle opens no new connections. Platforms see
//! `lifecycle: background` while holding.
const std = @import("std");
const h = @import("host.zig");
const auth = @import("auth.zig");
const E = h.ApiError;
const V = std.json.Value;
const eq = h.eq;

/// Longest background hold; platforms may ask for less, never more.
pub const GRACE_MS: u32 = 30_000;
/// A resumed socket must deliver a fresh frame within this time. The gateway
/// sends `core.changes` (a heartbeat when idle) at least every ~4 s.
pub const LIVENESS_MS: u32 = 10_000;
/// Frames delivered this soon after resuming may have been buffered while the
/// app was frozen, so they do not prove the socket is still alive.
pub const LIVENESS_SETTLE_MS: i64 = 1_500;
/// A foreground outage stays silent this long before `connection_notice`.
pub const NOTICE_MS: i64 = 2_000;
/// After this long without a connection the outage is lasting (`reconnecting`).
pub const LOST_MS: i64 = 15_000;

const GRACE_TIMER = "background_grace";
const LIVENESS_TIMER = "liveness";
const NOTICE_TIMER = "connection_notice";

pub const State = struct {
    /// Monotonic ms when the current grace hold began; null when not holding.
    grace_since_ms: ?i64 = null,
    grace_since_wall_ms: i64 = 0,
    grace_ms: u32 = 0,
    /// Set after resuming from a hold: a frame after this time proves liveness.
    verify_after_ms: ?i64 = null,
    /// The current auth socket has delivered at least one frame.
    frames_seen: bool = false,
    /// Monotonic ms when the current foreground outage began.
    outage_since_ms: ?i64 = null,
    notice: bool = false,
    lasting: bool = false,
};

pub fn holding(s: *const h.State) bool {
    return s.link.grace_since_ms != null;
}

pub fn ready(s: *const h.State) bool {
    return s.rpc.phase == .ready and s.rpc.bearer != null;
}

/// `ready`, `resuming` (a fresh foreground attempt), `reconnecting` (still
/// not connected after `LOST_MS`), `offline` (backgrounded, no network or not
/// paired) or `failed` (needs the user: repair, trust, update, a non-retryable error).
pub fn connection(s: *const h.State) []const u8 {
    if (ready(s)) return "ready";
    if (failed(s)) return "failed";
    const signed_in = eq(s.auth_state, "paired") or eq(s.auth_state, "loading");
    if (s.lifecycle != .foreground or !s.network_available or !signed_in) return "offline";
    if (s.link.lasting) return "reconnecting";
    return "resuming";
}

/// True once a foreground outage has lasted `NOTICE_MS`, or at once for a failure.
pub fn notice(s: *const h.State) bool {
    return s.link.notice or eq(connection(s), "failed");
}

fn failed(s: *const h.State) bool {
    if (s.auth.blocked or s.auth.proposal != null or s.rpc.update_required or s.rpc.phase == .awaiting_trust) return true;
    return if (s.host_error) |err| !err.retryable else false;
}

fn holdable(s: *const h.State) bool {
    return s.lifecycle == .foreground and ready(s) and s.network_available and !s.auth.blocked and eq(s.auth_state, "paired");
}

/// `background {grace_ms?}`: hold a ready connection, or end an existing hold when `grace_ms` is 0.
pub fn background(tx: *h.Transaction, event: V) E!void {
    const s = &tx.state;
    const l = &s.link;
    const requested: ?u32 = switch (event.object.get("grace_ms") orelse V.null) {
        .null => null,
        .integer => |n| if (n < 0 or n > std.math.maxInt(u32)) return error.InvalidArgument else @intCast(n),
        else => return error.InvalidArgument,
    };
    if (l.grace_since_ms != null) {
        if (requested == 0) try enterBackground(tx);
        return;
    }
    if (s.lifecycle != .foreground) return;
    const grace = @min(requested orelse GRACE_MS, GRACE_MS);
    if (grace == 0 or !holdable(s)) return enterBackground(tx);
    l.grace_since_ms = s.now_ms orelse 0;
    l.grace_since_wall_ms = s.wall_time_ms;
    l.grace_ms = grace;
    l.verify_after_ms = null;
    try cancelTimer(tx, LIVENESS_TIMER);
    try tx.setTimer(GRACE_TIMER, grace);
    tx.changed = true;
}

pub fn foreground(tx: *h.Transaction) E!void {
    const s = &tx.state;
    const l = &s.link;
    if (l.grace_since_ms) |since| {
        const now = s.now_ms orelse since;
        const away_wall = s.wall_time_ms - l.grace_since_wall_ms;
        // A frozen or suspended app can miss the hold's timer. Wall time keeps
        // counting through device sleep; monotonic time may not.
        if (now - since > l.grace_ms or away_wall < 0 or away_wall > l.grace_ms) {
            try enterBackground(tx);
        } else {
            l.grace_since_ms = null;
            try cancelTimer(tx, GRACE_TIMER);
            if (l.frames_seen) {
                l.verify_after_ms = now + LIVENESS_SETTLE_MS;
                try tx.setTimer(LIVENESS_TIMER, LIVENESS_MS);
            }
            // The session was held, but its socket may be gone and its ticket requests failing.
            auth.restartWaits(tx);
            if (s.auth.retry != null and s.auth.pair == null) try auth.retryNow(tx);
            tx.changed = true;
            return;
        }
    }
    if (s.lifecycle != .foreground) {
        s.lifecycle = .foreground;
        auth.restartWaits(tx);
        // Returning from background after a recoverable failure or backoff starts
        // a clean probe right away instead of remaining stuck until force-close.
        if (auth.canRecoverPaired(s) and (s.auth.blocked or s.auth.retry != null or s.rpc.phase == .failed)) {
            try auth.resetForReconnect(tx);
        }
        tx.changed = true;
    } else if (auth.canRecoverPaired(s) and (s.auth.blocked or s.auth.retry != null or s.rpc.phase == .failed)) {
        // Explicit foreground signal while already foregrounded still wakes a stuck paired host.
        try auth.resetForReconnect(tx);
    }
}

/// The full background transition: drop auth, close transport, mark views stale.
pub fn enterBackground(tx: *h.Transaction) E!void {
    auth.suspendSession(tx);
    try tx.invalidateTransport();
    tx.state.stale = true;
    tx.state.lifecycle = .background;
    tx.changed = true;
}

/// Called at the end of every transport invalidation. Losing the transport
/// during a hold ends it: a backgrounded handle never reconnects on its own.
pub fn invalidated(tx: *h.Transaction) void {
    const l = &tx.state.link;
    l.verify_after_ms = null;
    l.frames_seen = false;
    if (l.grace_since_ms == null) return;
    l.grace_since_ms = null;
    auth.suspendSession(tx);
    tx.state.stale = true;
    tx.state.lifecycle = .background;
    tx.changed = true;
}

/// A frame on the auth socket.
pub fn frame(tx: *h.Transaction) E!void {
    const l = &tx.state.link;
    l.frames_seen = true;
    if (l.verify_after_ms) |after| if ((tx.state.now_ms orelse 0) >= after) {
        l.verify_after_ms = null;
        try cancelTimer(tx, LIVENESS_TIMER);
    };
}

/// Owned timers and the auth socket closing during a hold. Socket messages
/// never reach here; any socket completion is a close.
pub fn complete(tx: *h.Transaction, pending: h.Pending) E!bool {
    const l = &tx.state.link;
    switch (pending.kind) {
        .timer => {
            if (eq(pending.purpose, GRACE_TIMER)) {
                if (l.grace_since_ms != null) try enterBackground(tx);
                return true;
            }
            if (eq(pending.purpose, LIVENESS_TIMER)) {
                // No fresh frame: the socket died while we were away. Reconnect now.
                if (l.verify_after_ms != null) {
                    auth.suspendSession(tx);
                    try tx.invalidateTransport();
                    tx.state.stale = true;
                    tx.changed = true;
                }
                return true;
            }
            // `pump` advances the notice from the current time.
            return eq(pending.purpose, NOTICE_TIMER);
        },
        .socket => {
            if (l.grace_since_ms == null or !eq(pending.key, "auth_socket")) return false;
            try enterBackground(tx);
            return true;
        },
        else => return false,
    }
}

/// Runs after every event: tracks a foreground outage and raises the notice.
pub fn pump(tx: *h.Transaction) E!void {
    const s = &tx.state;
    const l = &s.link;
    const watching = s.lifecycle == .foreground and l.grace_since_ms == null and eq(s.auth_state, "paired") and !ready(s);
    if (!watching) {
        if (l.outage_since_ms != null) {
            const shown = l.notice or l.lasting;
            l.outage_since_ms = null;
            l.notice = false;
            l.lasting = false;
            try cancelTimer(tx, NOTICE_TIMER);
            if (shown) tx.changed = true;
        }
        return;
    }
    const now = s.now_ms orelse 0;
    const since = l.outage_since_ms orelse now;
    l.outage_since_ms = since;
    if (!l.notice and now - since >= NOTICE_MS) {
        l.notice = true;
        tx.changed = true;
    }
    if (l.notice and !l.lasting and now - since >= LOST_MS) {
        l.lasting = true;
        tx.changed = true;
    }
    if (l.lasting) return cancelTimer(tx, NOTICE_TIMER);
    // Re-armed here because transport invalidation cancels every timer.
    if (hasTimer(s, NOTICE_TIMER)) return;
    const due = since + if (l.notice) LOST_MS else NOTICE_MS;
    try tx.setTimer(NOTICE_TIMER, @intCast(due - now));
}

fn hasTimer(s: *const h.State, purpose: []const u8) bool {
    for (s.pending) |p| if (p.kind == .timer and eq(p.purpose, purpose)) return true;
    return false;
}

fn cancelTimer(tx: *h.Transaction, purpose: []const u8) E!void {
    var i: usize = 0;
    while (i < tx.state.pending.len) {
        const p = tx.state.pending[i];
        if (p.kind == .timer and eq(p.purpose, purpose)) {
            _ = try tx.emit("cancel_timer", .{ .timer_id = p.id });
            try tx.remove(i);
        } else i += 1;
    }
}
