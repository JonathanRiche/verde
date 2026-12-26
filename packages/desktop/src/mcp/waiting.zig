//! A tool call that waits for a person (`ask_user`), and the client that waits
//! for it.
//!
//! A client that hears nothing gives up, some after a minute, so the transport
//! keeps telling it that the call goes on. One that did give up hangs up, or
//! cancels and stays connected. The wait must know, because it takes the answer
//! for its agent: taken for nobody, it would never reach the chat.

const std = @import("std");

/// Each waiting call keeps a thread and a connection of its own. Nothing else
/// draws on them; the bound is there for an agent that asks in a loop.
pub const MAX_WAITING = 128;
/// Below the shortest silence a client is known to bear (a minute), with room
/// for a daemon that takes its full timeout to answer in between.
const BEAT_MS = 10_000;
/// How soon a cancelled call or a closing daemon ends the wait.
const SLICE_MS = 200;

/// How long, in seconds, the agent waits for one of Verde's tools. Verde writes
/// it into its own registration, next to the setting that makes it true.
pub const LIMIT_HEADER = "X-Verde-Tool-Timeout";
/// Time to look at the question once more and to answer, also with a daemon
/// that takes its full timeout.
const LIMIT_MARGIN_MS = 10_000;

/// How long an agent waits when nothing says otherwise, whatever it is sent
/// meanwhile. Tried with Cursor 2026.12.15, Antigravity 1.6.3, Codex 0.179.0,
/// Muse 1.5.5, fx 0.0.20 and Node's `fetch`, which Pi's extension uses. Grok's
/// is from its documentation. The others wait as long as they hear something.
/// Antigravity's own file could raise its limit, but not for the server that a
/// chat brings along, which carries the chat's key.
fn usualLimitSeconds(client: []const u8) ?i64 {
    const limits = std.StaticStringMap(i64).initComptime(.{
        .{ "cursor", 60 },
        .{ "antigravity", 180 },
        .{ "codex", 300 },
        .{ "muse", 300 },
        .{ "pi", 300 },
        .{ "fx", 600 },
        .{ "grok", 6_000 },
    });
    return limits.get(client);
}

/// After which time a call must end by itself. `header` is what the client's
/// registration says (`LIMIT_HEADER`).
pub fn limitMs(client: []const u8, header: ?[]const u8) ?i64 {
    const named = if (header) |text| std.fmt.parseInt(u32, text, 10) catch null else null;
    // Nobody waits zero seconds: somebody edited the entry.
    const seconds = (if (named == 0) null else named) orelse usualLimitSeconds(client) orelse return null;
    const ms = @as(i64, seconds) * std.time.ms_per_s;
    return ms - @min(LIMIT_MARGIN_MS, @divTrunc(ms, 2));
}

pub const Waits = struct {
    mutex: std.Io.Mutex = .init,
    all: [MAX_WAITING]?*Wait = @splat(null),
    /// Set before the server ends its waits. It stays until each has ended, so
    /// nothing may take long any more.
    closing: std.atomic.Value(bool) = .init(false),

    /// `notifications/cancelled` from the client. `caller` is what proves who
    /// it is, "" when nothing does.
    pub fn cancelled(self: *Waits, io: std.Io, caller: []const u8, client: []const u8, params: std.json.Value) void {
        if (params != .object) return;
        const id = params.object.get("requestId") orelse return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.all) |entry| {
            const wait = entry orelse continue;
            if (!sameId(wait.id, id) or !std.mem.eql(u8, wait.caller, caller) or !std.mem.eql(u8, wait.client, client)) continue;
            // Clients count their requests from one, so without proof this may
            // be another one's. Its wait goes on, and the answer goes both ways.
            wait.set(if (caller.len == 0) .doubted else .gone);
        }
    }

    pub fn count(self: *Waits, io: std.Io) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var waiting: usize = 0;
        for (self.all) |entry| waiting += @intFromBool(entry != null);
        return waiting;
    }
};

pub const Wait = struct {
    io: std.Io,
    waits: *Waits,
    caller: []const u8,
    client: []const u8,
    id: std.json.Value,
    /// The client's `progressToken`: only with one may it be sent progress.
    token: ?std.json.Value,
    /// Tells the client that the call goes on. An error: it has hung up.
    beat: *const fn (wait: *Wait) anyerror!void,
    hungUp: *const fn (wait: *Wait) bool,
    /// See `limitMs`.
    limit_ms: ?i64 = null,
    /// What wants to know whether the reply reached the client.
    receipt: ?Receipt = null,
    state: std.atomic.Value(State) = .init(.wanted),
    began_at: ?std.Io.Timestamp = null,
    beats: u64 = 0,
    beat_at: ?std.Io.Timestamp = null,

    pub const State = enum(u8) {
        wanted,
        /// Perhaps cancelled. See `Waits.cancelled`.
        doubted,
        /// Nobody hears the result any more.
        gone,
        /// This server ends; its client is still there.
        closing,
    };

    pub const Receipt = struct {
        context: *anyopaque,
        run: *const fn (context: *anyopaque, received: bool) void,
    };

    /// Until `end`, which the transport calls once the reply is out, the client
    /// can still cancel.
    pub fn begin(self: *Wait) error{TooManyWaiting}!void {
        self.began_at = std.Io.Clock.awake.now(self.io);
        {
            self.waits.mutex.lockUncancelable(self.io);
            defer self.waits.mutex.unlock(self.io);
            for (&self.waits.all) |*entry| {
                if (entry.* != null) continue;
                entry.* = self;
                break;
            } else return error.TooManyWaiting;
        }
        self.tell();
    }

    pub fn end(self: *Wait) void {
        self.waits.mutex.lockUncancelable(self.io);
        defer self.waits.mutex.unlock(self.io);
        for (&self.waits.all) |*entry| {
            if (entry.* == self) entry.* = null;
        }
    }

    /// The transport's word on the reply. A client that may have cancelled counts
    /// as gone: better the answer twice than not at all.
    pub fn settle(self: *Wait, sent: bool) void {
        const receipt = self.receipt orelse return;
        self.receipt = null;
        receipt.run(receipt.context, sent and !self.is(.gone) and !self.is(.doubted));
    }

    /// Whether the client is about to give up, so that the call has to end now.
    pub fn runsOut(self: *const Wait) bool {
        const limit = self.limit_ms orelse return false;
        const began = self.began_at orelse return false;
        return began.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds() >= limit;
    }

    pub fn is(self: *const Wait, state: State) bool {
        return self.state.load(.acquire) == state;
    }

    /// Whether somebody still hears the result.
    pub fn wanted(self: *Wait) bool {
        if (self.is(.wanted) or self.is(.doubted)) {
            if (!self.hungUp(self)) return true;
            self.set(.gone);
        }
        return false;
    }

    /// Lets time pass, but not past the client's limit. False as soon as the
    /// wait is over.
    pub fn pause(self: *Wait, ms: i64) bool {
        var left = ms;
        while (left > 0) : (left -= SLICE_MS) {
            if (!self.wanted()) return false;
            if (self.runsOut()) break;
            std.Io.sleep(self.io, .fromMilliseconds(@min(left, SLICE_MS)), .awake) catch {
                self.set(.closing);
                return false;
            };
        }
        const now = std.Io.Clock.awake.now(self.io);
        if (self.beat_at.?.durationTo(now).toMilliseconds() >= BEAT_MS) self.tell();
        return self.wanted();
    }

    fn tell(self: *Wait) void {
        self.beat_at = std.Io.Clock.awake.now(self.io);
        self.beat(self) catch return self.set(.gone);
        self.beats += 1;
    }

    fn set(self: *Wait, state: State) void {
        // The first reason stays, except that a doubt can become certain.
        var before = self.state.load(.acquire);
        while (before == .wanted or before == .doubted) {
            before = self.state.cmpxchgWeak(before, state, .acq_rel, .acquire) orelse return;
        }
    }

    /// The next progress message, or null when the client asked for none.
    pub fn progressAlloc(self: *const Wait, allocator: std.mem.Allocator) !?[]u8 {
        return try std.json.Stringify.valueAlloc(allocator, .{
            .jsonrpc = "2.0",
            .method = "notifications/progress",
            .params = .{ .progressToken = self.token orelse return null, .progress = self.beats + 1 },
        }, .{});
    }
};

pub fn progressToken(params: std.json.Value) ?std.json.Value {
    if (params != .object) return null;
    const meta = params.object.get("_meta") orelse return null;
    if (meta != .object) return null;
    const token = meta.object.get("progressToken") orelse return null;
    return if (token == .string or token == .integer) token else null;
}

fn sameId(a: std.json.Value, b: std.json.Value) bool {
    return switch (a) {
        .integer => |number| b == .integer and b.integer == number,
        .string => |text| b == .string and std.mem.eql(u8, b.string, text),
        else => false,
    };
}

test "a cancelled call ends the wait of its own caller, and only a proven one" {
    const io = std.testing.io;
    const Client = struct {
        fn beat(_: *Wait) anyerror!void {}
        fn hungUp(_: *Wait) bool {
            return false;
        }
    };
    var waits: Waits = .{};
    const base: Wait = .{ .io = io, .waits = &waits, .caller = "key-a", .client = "cursor", .id = .{ .integer = 3 }, .token = null, .beat = Client.beat, .hungUp = Client.hungUp };
    var mine = base;
    var other = base;
    other.caller = "key-b";
    var unproven = base;
    unproven.caller = "";
    for ([_]*Wait{ &mine, &other, &unproven }) |wait| try wait.begin();
    var params = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"requestId\":3,\"reason\":\"x\"}", .{});
    defer params.deinit();
    var stranger = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"requestId\":\"3\"}", .{});
    defer stranger.deinit();
    waits.cancelled(io, "key-a", "cursor", stranger.value);
    waits.cancelled(io, "key-a", "cursor", .null);
    try std.testing.expect(mine.pause(1));
    waits.cancelled(io, "key-a", "cursor", params.value);
    try std.testing.expect(!mine.pause(1) and mine.is(.gone));
    try std.testing.expect(other.pause(1) and other.is(.wanted));
    waits.cancelled(io, "", "cursor", params.value);
    try std.testing.expect(unproven.pause(1) and unproven.is(.doubted));
    for ([_]*Wait{ &mine, &other, &unproven }) |wait| wait.end();
    try std.testing.expectEqual(0, waits.count(io));

    // Long before a client gives up it hears again that the call goes on.
    try mine.begin();
    mine.state = .init(.wanted);
    mine.token = .{ .string = "t" };
    const before = mine.beats;
    try std.testing.expect(mine.pause(1));
    try std.testing.expectEqual(before, mine.beats);
    mine.beat_at = std.Io.Clock.awake.now(io).subDuration(.fromMilliseconds(BEAT_MS));
    try std.testing.expect(mine.pause(1));
    try std.testing.expectEqual(before + 1, mine.beats);
    const progress = (try mine.progressAlloc(std.testing.allocator)).?;
    defer std.testing.allocator.free(progress);
    const expected = try std.fmt.allocPrint(std.testing.allocator, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{{\"progressToken\":\"t\",\"progress\":{d}}}}}", .{before + 2});
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, progress);
    try std.testing.expect(try unproven.progressAlloc(std.testing.allocator) == null);
    mine.end();

    // One too many is refused, and a finished one makes room.
    var many: [MAX_WAITING]Wait = @splat(base);
    for (&many) |*wait| try wait.begin();
    try std.testing.expectError(error.TooManyWaiting, mine.begin());
    many[7].end();
    try mine.begin();
}

test "a call ends before its client gives up, by what the registration says or else by its name" {
    const min = std.time.ms_per_min;
    for ([_]struct { []const u8, ?[]const u8, ?i64 }{
        // Nothing to fear from these while they hear something.
        .{ "claude", null, null },
        .{ "opencode", null, null },
        .{ "somebody", null, null },
        .{ "", null, null },
        .{ "cursor", null, 50_000 },
        .{ "antigravity", null, 170_000 },
        .{ "fx", null, 10 * min - 10_000 },
        // A block that an older Verde wrote names no limit, today's does.
        .{ "codex", null, 5 * min - 10_000 },
        .{ "codex", "86400", 24 * 60 * min - 10_000 },
        .{ "codex", "12", 6_000 },
        .{ "muse", "soon", 5 * min - 10_000 },
        .{ "codex", "0", 5 * min - 10_000 },
        .{ "claude", "0", null },
        .{ "grok", null, 100 * min - 10_000 },
        .{ "somebody", "30", 20_000 },
    }) |case| try std.testing.expectEqual(case[2], limitMs(case[0], case[1]));
}
