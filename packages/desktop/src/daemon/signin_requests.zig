//! Browsers that wait to be let in by a person (docs/web-sign-in.md). Bounded
//! and in memory only: a restart drops them, and the browser asks again. Pure,
//! with the caller's clock; the daemon guards it with a leaf lock, like
//! `pairing_requests.zig`.
//!
//! A request is answered once and handed out once, and only to who made it: the
//! browser's secret and Tailscale identity have to be the same.

const std = @import("std");
const headless = @import("headless");
const access = headless.access_protocol;
const signin = headless.signin_protocol;

/// Waiting ones, and answered ones kept a little so that the browser can read
/// the answer.
pub const CAPACITY: usize = 16;
pub const TOMBSTONE_MS: i64 = 60 * 1000;

pub const Error = error{
    InvalidSignIn,
    DuplicateSignIn,
    SignInQueueFull,
    TooManySignIns,
    UnknownSignIn,
    SignInNotPending,
    SignInCodeMismatch,
};

fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        fn of(value: []const u8) @This() {
            std.debug.assert(value.len <= capacity);
            var text: @This() = .{ .len = value.len };
            @memcpy(text.bytes[0..value.len], value);
            return text;
        }

        pub fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

pub const State = enum { pending, approved, denied, expired, delivered };

pub const Entry = struct {
    active: bool = false,
    state: State = .pending,
    request_id: [access.GRANT_ID_HEX_BYTES]u8 = undefined,
    secret_digest: [signin.SECRET_DIGEST_HEX_BYTES]u8 = undefined,
    match_code: [access.PAIR_MATCH_CODE_LEN]u8 = undefined,
    browser: Text(signin.MAX_BROWSER_BYTES) = .{},
    origin: Text(signin.MAX_ORIGIN_BYTES) = .{},
    requester_login: Text(access.MAX_REQUESTER_LOGIN_BYTES) = .{},
    requester_name: ?Text(access.MAX_DEVICE_LABEL_BYTES) = null,
    requester_address: Text(access.MAX_REQUESTER_ADDRESS_BYTES) = .{},
    remember: bool = false,
    created_at_ms: i64 = 0,
    /// Until it has to be answered, then until the grant has to be fetched.
    expires_at_ms: i64 = 0,
    finished_at_ms: i64 = 0,
    grant_id: [access.GRANT_ID_HEX_BYTES]u8 = undefined,
    pairing_token: [access.SECRET_HEX_BYTES]u8 = undefined,

    fn clear(self: *Entry) void {
        std.crypto.secureZero(u8, &self.pairing_token);
        self.* = .{};
    }

    fn finish(self: *Entry, state: State, now_ms: i64) void {
        std.crypto.secureZero(u8, &self.pairing_token);
        self.state = state;
        self.finished_at_ms = now_ms;
    }

    fn isFrom(self: *const Entry, request: signin.PollRequest) bool {
        const Digest = [signin.SECRET_DIGEST_HEX_BYTES]u8;
        if (request.secret_digest.len != signin.SECRET_DIGEST_HEX_BYTES) return false;
        return std.crypto.timing_safe.eql(Digest, self.secret_digest, request.secret_digest[0..signin.SECRET_DIGEST_HEX_BYTES].*) and
            std.mem.eql(u8, self.requester_login.slice(), request.requester_login);
    }

    fn record(self: *const Entry) signin.Record {
        return .{
            .request_id = &self.request_id,
            .browser = self.browser.slice(),
            .origin = self.origin.slice(),
            .requester_login = self.requester_login.slice(),
            .requester_name = if (self.requester_name) |*name| name.slice() else null,
            .requester_address = self.requester_address.slice(),
            .match_code = &self.match_code,
            .remember = self.remember,
            .created_at_ms = self.created_at_ms,
            .expires_at_ms = self.expires_at_ms,
        };
    }
};

/// What the gateway gets for an allowed request. `clear` it after the reply.
pub const Delivered = struct {
    grant_id: [access.GRANT_ID_HEX_BYTES]u8,
    pairing_token: [access.SECRET_HEX_BYTES]u8,
    browser: Text(signin.MAX_BROWSER_BYTES),
    remember: bool,

    pub fn clear(self: *Delivered) void {
        std.crypto.secureZero(u8, &self.pairing_token);
    }
};

pub const PollOutcome = union(enum) {
    /// No such request, or somebody else's.
    unknown,
    waiting: struct { status: signin.Status, expires_at_ms: i64 },
    approved: Delivered,
};

pub const Queue = struct {
    entries: [CAPACITY]Entry = @splat(.{}),

    pub fn deinit(self: *Queue) void {
        for (&self.entries) |*entry| entry.clear();
    }

    pub fn submit(self: *Queue, request: signin.SubmitRequest, match_code: [access.PAIR_MATCH_CODE_LEN]u8, now_ms: i64) Error!*const Entry {
        validate(request, &match_code) catch return error.InvalidSignIn;
        _ = self.sweep(now_ms);
        var waiting: usize = 0;
        var from_requester: usize = 0;
        for (&self.entries) |*entry| {
            if (!entry.active) continue;
            if (std.mem.eql(u8, &entry.request_id, request.request_id)) return error.DuplicateSignIn;
            if (entry.state != .pending) continue;
            waiting += 1;
            if (std.mem.eql(u8, entry.requester_login.slice(), request.requester_login)) from_requester += 1;
        }
        if (from_requester >= signin.MAX_PENDING_PER_REQUESTER) return error.TooManySignIns;
        if (waiting >= signin.MAX_PENDING) return error.SignInQueueFull;
        const slot = self.freeSlot() orelse return error.SignInQueueFull;
        slot.* = .{
            .active = true,
            .request_id = request.request_id[0..access.GRANT_ID_HEX_BYTES].*,
            .secret_digest = request.secret_digest[0..signin.SECRET_DIGEST_HEX_BYTES].*,
            .match_code = match_code,
            .browser = .of(request.browser),
            .origin = .of(request.origin),
            .requester_login = .of(request.requester_login),
            .requester_name = if (request.requester_name) |name| .of(name) else null,
            .requester_address = .of(request.requester_address),
            .remember = request.remember,
            .created_at_ms = now_ms,
            .expires_at_ms = now_ms + signin.REQUEST_TTL_MS,
        };
        return slot;
    }

    fn validate(request: signin.SubmitRequest, match_code: []const u8) !void {
        try access.validatePairRequestId(request.request_id);
        try signin.validateSecretDigest(request.secret_digest);
        try signin.validateOrigin(request.origin);
        try access.validateDeviceLabel(request.browser);
        try access.validateRequesterLogin(request.requester_login);
        try access.validateMatchCode(match_code);
        if (request.requester_name) |name| try access.validateDeviceLabel(name);
        if (request.browser.len > signin.MAX_BROWSER_BYTES or request.requester_address.len == 0 or
            request.requester_address.len > access.MAX_REQUESTER_ADDRESS_BYTES) return error.InvalidSignIn;
    }

    /// The request a person is answering. To allow it, mint the grant and then
    /// call `allow`.
    pub fn answering(self: *Queue, request_id: []const u8, match_code: []const u8, now_ms: i64) Error!*Entry {
        _ = self.sweep(now_ms);
        const entry = self.find(request_id) orelse return error.UnknownSignIn;
        if (entry.state != .pending) return error.SignInNotPending;
        if (!std.mem.eql(u8, &entry.match_code, match_code)) return error.SignInCodeMismatch;
        return entry;
    }

    pub fn allow(entry: *Entry, grant_id: [access.GRANT_ID_HEX_BYTES]u8, pairing_token: *const [access.SECRET_HEX_BYTES]u8, remember: bool, grant_expires_at_ms: i64) void {
        std.debug.assert(entry.active and entry.state == .pending);
        entry.grant_id = grant_id;
        entry.pairing_token = pairing_token.*;
        entry.remember = entry.remember and remember;
        entry.expires_at_ms = grant_expires_at_ms;
        entry.state = .approved;
    }

    pub fn deny(entry: *Entry, now_ms: i64) void {
        entry.finish(.denied, now_ms);
    }

    /// The answer, for the browser that asked. An allowed one comes once.
    pub fn poll(self: *Queue, request: signin.PollRequest, now_ms: i64) PollOutcome {
        _ = self.sweep(now_ms);
        const entry = self.find(request.request_id) orelse return .unknown;
        if (!entry.isFrom(request)) return .unknown;
        switch (entry.state) {
            .pending => return .{ .waiting = .{ .status = .pending, .expires_at_ms = entry.expires_at_ms } },
            .denied => return .{ .waiting = .{ .status = .denied, .expires_at_ms = 0 } },
            .expired, .delivered => return .{ .waiting = .{ .status = .expired, .expires_at_ms = 0 } },
            .approved => {
                const delivered: Delivered = .{
                    .grant_id = entry.grant_id,
                    .pairing_token = entry.pairing_token,
                    .browser = entry.browser,
                    .remember = entry.remember,
                };
                entry.finish(.delivered, now_ms);
                return .{ .approved = delivered };
            },
        }
    }

    /// The browser doesn't want in any more. Names the grant that was already
    /// made for it, if any, which then has to go too.
    pub const Cancelled = struct { grant_id: ?[access.GRANT_ID_HEX_BYTES]u8 };
    pub fn cancel(self: *Queue, request: signin.PollRequest, now_ms: i64) ?Cancelled {
        _ = self.sweep(now_ms);
        const entry = self.find(request.request_id) orelse return null;
        if (!entry.isFrom(request)) return null;
        if (entry.state != .pending and entry.state != .approved) return null;
        const grant_id = if (entry.state == .approved) entry.grant_id else null;
        entry.finish(.expired, now_ms);
        return .{ .grant_id = grant_id };
    }

    /// Ends what is over. True when the person now sees fewer requests.
    pub fn sweep(self: *Queue, now_ms: i64) bool {
        var changed = false;
        for (&self.entries) |*entry| {
            if (!entry.active) continue;
            switch (entry.state) {
                .pending, .approved => if (now_ms >= entry.expires_at_ms) {
                    if (entry.state == .pending) changed = true;
                    entry.finish(.expired, now_ms);
                },
                .denied, .expired, .delivered => if (now_ms - entry.finished_at_ms >= TOMBSTONE_MS) entry.clear(),
            }
        }
        return changed;
    }

    /// Those that wait, oldest first. They point into the queue: copy them
    /// before the lock goes.
    pub fn pending(self: *Queue, now_ms: i64, out: *[signin.MAX_PENDING]signin.Record) []signin.Record {
        _ = self.sweep(now_ms);
        var count: usize = 0;
        for (&self.entries) |*entry| {
            if (!entry.active or entry.state != .pending or count == out.len) continue;
            out[count] = entry.record();
            count += 1;
        }
        std.mem.sort(signin.Record, out[0..count], {}, struct {
            fn older(_: void, a: signin.Record, b: signin.Record) bool {
                return a.created_at_ms < b.created_at_ms;
            }
        }.older);
        return out[0..count];
    }

    fn find(self: *Queue, request_id: []const u8) ?*Entry {
        for (&self.entries) |*entry| if (entry.active and std.mem.eql(u8, &entry.request_id, request_id)) return entry;
        return null;
    }

    fn freeSlot(self: *Queue) ?*Entry {
        for (&self.entries) |*entry| if (!entry.active) return entry;
        // An answered one rather than turn away one that waits.
        var oldest: ?*Entry = null;
        for (&self.entries) |*entry| {
            if (entry.state == .pending or entry.state == .approved) continue;
            if (oldest == null or entry.finished_at_ms < oldest.?.finished_at_ms) oldest = entry;
        }
        if (oldest) |entry| entry.clear();
        return oldest;
    }
};

const testing = std.testing;
const ID_A = "0123456789abcdef0123456789abcdef";
const ID_B = "fedcba9876543210fedcba9876543210";
const GRANT = "00112233445566778899aabbccddeeff".*;
const TOKEN: [access.SECRET_HEX_BYTES]u8 = @splat('a');
const SECRET = &@as([64]u8, @splat('5'));
const CODE = "4F2K".*;

fn asks(id: []const u8, login: []const u8) signin.SubmitRequest {
    return .{
        .access_protocol_version = 1,
        .request_id = id,
        .secret_digest = SECRET,
        .browser = "Chrome on Android",
        .origin = "https://lightning.example.ts.net",
        .remember = true,
        .requester_login = login,
        .requester_name = "Jonathan",
        .requester_address = "100.64.0.7",
    };
}

fn polls(id: []const u8) signin.PollRequest {
    return .{ .access_protocol_version = 1, .request_id = id, .secret_digest = SECRET, .requester_login = "j@example.com" };
}

test "an allowed browser gets its grant once, and nobody else does" {
    var queue: Queue = .{};
    defer queue.deinit();
    _ = try queue.submit(asks(ID_A, "j@example.com"), CODE, 0);
    var out: [signin.MAX_PENDING]signin.Record = undefined;
    const shown = queue.pending(1, &out);
    try testing.expectEqual(1, shown.len);
    try testing.expectEqualStrings("Chrome on Android", shown[0].browser);
    try testing.expectEqualStrings("https://lightning.example.ts.net", shown[0].origin);

    try testing.expectError(error.SignInCodeMismatch, queue.answering(ID_A, "4F2M", 2));
    try testing.expectError(error.UnknownSignIn, queue.answering(ID_B, &CODE, 2));
    Queue.allow(try queue.answering(ID_A, &CODE, 2), GRANT, &TOKEN, true, 100_000);
    try testing.expectError(error.SignInNotPending, queue.answering(ID_A, &CODE, 3));
    try testing.expectEqual(0, queue.pending(3, &out).len);

    var other = polls(ID_A);
    other.secret_digest = &@as([64]u8, @splat('6'));
    try testing.expect(queue.poll(other, 4) == .unknown);
    other = polls(ID_A);
    other.requester_login = "k@example.com";
    try testing.expect(queue.poll(other, 4) == .unknown);

    var delivered = queue.poll(polls(ID_A), 5).approved;
    defer delivered.clear();
    try testing.expectEqualStrings(&TOKEN, &delivered.pairing_token);
    try testing.expect(delivered.remember);
    try testing.expectEqual(signin.Status.expired, queue.poll(polls(ID_A), 6).waiting.status);
    for (&queue.entries) |*entry| try testing.expect(!entry.active or std.mem.indexOf(u8, &entry.pairing_token, &TOKEN) == null);
}

test "denied, late and cancelled requests stay closed" {
    var queue: Queue = .{};
    defer queue.deinit();
    _ = try queue.submit(asks(ID_A, "j@example.com"), CODE, 0);
    Queue.deny(try queue.answering(ID_A, &CODE, 1), 1);
    try testing.expectEqual(signin.Status.denied, queue.poll(polls(ID_A), 2).waiting.status);
    try testing.expectError(error.SignInNotPending, queue.answering(ID_A, &CODE, 3));

    _ = try queue.submit(asks(ID_B, "j@example.com"), CODE, 10);
    try testing.expectError(error.SignInNotPending, queue.answering(ID_B, &CODE, 10 + signin.REQUEST_TTL_MS));
    try testing.expectEqual(signin.Status.expired, queue.poll(polls(ID_B), 11 + signin.REQUEST_TTL_MS).waiting.status);
    _ = queue.sweep(10 + signin.REQUEST_TTL_MS + TOMBSTONE_MS);
    for (&queue.entries) |*entry| try testing.expect(!entry.active);

    // Cancelled by its browser only, before and after the answer.
    _ = try queue.submit(asks(ID_A, "j@example.com"), CODE, 0);
    var other = polls(ID_A);
    other.secret_digest = &@as([64]u8, @splat('6'));
    try testing.expectEqual(null, queue.cancel(other, 1));
    Queue.allow(try queue.answering(ID_A, &CODE, 2), GRANT, &TOKEN, true, 100_000);
    try testing.expectEqualStrings(&GRANT, &queue.cancel(polls(ID_A), 3).?.grant_id.?);
    try testing.expectEqual(signin.Status.expired, queue.poll(polls(ID_A), 4).waiting.status);
}

test "remember is the browser's wish and the person's to refuse" {
    for ([_][3]bool{ .{ true, true, true }, .{ true, false, false }, .{ false, true, false } }) |case| {
        var queue: Queue = .{};
        defer queue.deinit();
        var request = asks(ID_A, "j@example.com");
        request.remember = case[0];
        _ = try queue.submit(request, CODE, 0);
        Queue.allow(try queue.answering(ID_A, &CODE, 1), GRANT, &TOKEN, case[1], 100);
        var delivered = queue.poll(polls(ID_A), 2).approved;
        defer delivered.clear();
        try testing.expectEqual(case[2], delivered.remember);
    }
}

test "few wait at once, and bad requests don't" {
    var queue: Queue = .{};
    defer queue.deinit();
    var id: [32]u8 = undefined;
    var login: [32]u8 = undefined;
    for (0..signin.MAX_PENDING) |index| {
        _ = try queue.submit(asks(try std.fmt.bufPrint(&id, "{x:0>32}", .{index}), try std.fmt.bufPrint(&login, "u{d}@example.com", .{index / 2})), CODE, 0);
    }
    try testing.expectError(error.TooManySignIns, queue.submit(asks(ID_A, "u0@example.com"), CODE, 0));
    try testing.expectError(error.SignInQueueFull, queue.submit(asks(ID_A, "new@example.com"), CODE, 0));
    try testing.expectError(error.DuplicateSignIn, queue.submit(asks(try std.fmt.bufPrint(&id, "{x:0>32}", .{0}), "new@example.com"), CODE, 0));

    const fields = .{ .request_id = "short", .secret_digest = "short", .browser = "a\nb", .origin = "http://x", .requester_login = "a b", .requester_address = "" };
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        var bad = asks(ID_B, "j@example.com");
        @field(bad, name) = @field(fields, name);
        var empty: Queue = .{};
        try testing.expectError(error.InvalidSignIn, empty.submit(bad, CODE, 0));
    }
}
