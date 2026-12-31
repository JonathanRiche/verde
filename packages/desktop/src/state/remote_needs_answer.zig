//! One answer on its way to a paired machine: a question's answer or button, or
//! a companion card's button. It goes out once over the connection's one
//! request slot, like `remote_companion_change`; the card stays until the host
//! has taken it, and a refusal says why.

const std = @import("std");
const roster_mod = @import("companion_roster.zig");
const outbox_mod = @import("remote_companion_outbox.zig");
const questions = @import("questions.zig");
const runtime_service_mod = @import("../runtime/service.zig");

const log = std.log.scoped(.remote_needs);
const page = std.heap.page_allocator;
const RpcTicket = runtime_service_mod.RpcTicket;
const RpcCallResult = runtime_service_mod.RpcCallResult;
pub const Failure = questions.Failure;

const Pending = struct {
    profile_id: roster_mod.Text(64) = .{},
    /// The card's identity in the inbox.
    key: u64,
    method: []const u8,
    params: std.json.Parsed(std.json.Value),
    ticket: ?RpcTicket = null,
    next_try_ms: i64 = 0,
    give_up_ms: i64,
};

pub const Ended = struct {
    profile_id: roster_mod.Text(64),
    key: u64,
    /// Null when the host took it.
    failure: ?Failure = null,
};

pub const Answer = struct {
    pending: ?Pending = null,
    ended: ?Ended = null,

    pub fn deinit(self: *Answer) void {
        if (self.pending) |*pending| pending.params.deinit();
        self.* = .{};
    }

    /// `method` must outlive the request (a constant). `params_json` is copied.
    pub fn begin(self: *Answer, profile_id: []const u8, key: u64, method: []const u8, params_json: []const u8, now_ms: i64) !void {
        if (self.pending != null) return error.Busy;
        const params = try std.json.parseFromSlice(std.json.Value, page, params_json, .{ .allocate = .alloc_always });
        self.pending = .{ .key = key, .method = method, .params = params, .give_up_ms = now_ms + outbox_mod.GIVE_UP_MS };
        self.pending.?.profile_id.set(profile_id);
    }

    pub fn busy(self: *const Answer, key: u64) bool {
        return if (self.pending) |*pending| pending.key == key else false;
    }

    /// True while the answer needs this connection's one request slot.
    pub fn needsProfile(self: *const Answer, profile_id: []const u8) bool {
        return if (self.pending) |*pending| pending.profile_id.eql(profile_id) else false;
    }

    /// The machine was unpaired; nobody will answer.
    pub fn dropProfile(self: *Answer, profile_id: []const u8) void {
        if (self.needsProfile(profile_id)) self.end(.not_allowed);
    }

    /// Moves the answer on by at most one request. True once it has ended.
    /// `service` is duck-typed for tests.
    pub fn step(self: *Answer, allocator: std.mem.Allocator, service: anytype, now_ms: i64) bool {
        const pending = if (self.pending) |*value| value else return false;
        if (pending.ticket) |ticket| {
            var result: RpcCallResult = (service.takeRpcResult(ticket) catch .canceled) orelse return false;
            defer result.deinit();
            self.take(allocator, &result);
            return true;
        }
        if (now_ms < pending.next_try_ms) return false;
        if (now_ms >= pending.give_up_ms) {
            self.end(.failed);
            return true;
        }
        pending.ticket = service.beginRpc(pending.profile_id.slice(), pending.method, pending.params.value) catch |err| {
            switch (@as(anyerror, err)) {
                error.RuntimeRpcBusy, error.RuntimeRpcResultPending => {},
                else => pending.next_try_ms = now_ms + outbox_mod.RETRY_MS,
            }
            return false;
        };
        return false;
    }

    /// How the last answer ended, once.
    pub fn takeEnded(self: *Answer) ?Ended {
        defer self.ended = null;
        return self.ended;
    }

    fn take(self: *Answer, allocator: std.mem.Allocator, result: *RpcCallResult) void {
        const json = switch (result.*) {
            .response => |response| response.json,
            .failed => |failure| return self.end(if (failure == .permission_denied) .not_allowed else .uncertain),
            .canceled => return self.end(.uncertain),
        };
        const Reply = struct { result: ?std.json.Value = null, @"error": ?struct { code: []const u8 = "", message: []const u8 = "" } = null };
        const parsed = std.json.parseFromSlice(Reply, allocator, json, .{ .ignore_unknown_fields = true }) catch return self.end(.uncertain);
        defer parsed.deinit();
        if (parsed.value.@"error") |refusal| {
            log.info("{s} refused by {s}: {s}", .{ self.pending.?.method, self.pending.?.profile_id.slice(), refusal.code });
            return self.end(Failure.reasonFor(refusal.code, refusal.message));
        }
        self.end(if (parsed.value.result == null) .uncertain else null);
    }

    fn end(self: *Answer, reason: ?Failure.Reason) void {
        const pending = &self.pending.?;
        self.ended = .{ .profile_id = pending.profile_id, .key = pending.key, .failure = if (reason) |value| .{ .key = pending.key, .reason = value } else null };
        pending.params.deinit();
        self.pending = null;
    }
};

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

const FakeHost = struct {
    busy: usize = 0,
    reply: union(enum) { json: []const u8, failed: @FieldType(RpcCallResult, "failed"), gone },
    sent: usize = 0,
    params: [512]u8 = undefined,
    params_len: usize = 0,

    pub fn beginRpc(self: *FakeHost, _: []const u8, method: []const u8, params: anytype) !RpcTicket {
        if (self.busy > 0) {
            self.busy -= 1;
            return error.RuntimeRpcBusy;
        }
        self.sent += 1;
        var writer: std.Io.Writer = .fixed(&self.params);
        try writer.print("{s} ", .{method});
        try std.json.Stringify.value(params, .{}, &writer);
        self.params_len = writer.buffered().len;
        return .{ .id = 1 };
    }

    pub fn takeRpcResult(self: *FakeHost, _: RpcTicket) !?RpcCallResult {
        return switch (self.reply) {
            .json => |json| .{ .response = .{ .allocator = testing.allocator, .json = try testing.allocator.dupe(u8, json) } },
            .failed => |failure| .{ .failed = failure },
            .gone => error.UnknownRuntimeRpcTicket,
        };
    }
};

test "a paired machine's answer goes out once and its refusal says why" {
    const params = "{\"id\":\"dec\",\"action\":\"delegate\",\"remember\":{\"runtime_id\":\"\",\"workspace_id\":\"w\",\"decision_type\":\"map-size\"}}";
    for ([_]struct { host: FakeHost, want: ?Failure.Reason }{
        .{ .host = .{ .busy = 3, .reply = .{ .json = "{\"result\":{\"id\":\"dec\"}}" } }, .want = null },
        .{ .host = .{ .reply = .{ .json = "{\"error\":{\"code\":\"scope_changed\",\"message\":\"x\"}}" } }, .want = .scope_changed },
        .{ .host = .{ .reply = .{ .json = "{\"error\":{\"code\":\"invalid_state\",\"message\":\"question closed\"}}" } }, .want = .already_answered },
        .{ .host = .{ .reply = .{ .json = "{\"error\":{\"code\":\"access_denied\",\"message\":\"not the assigned respondent\"}}" } }, .want = .already_answered },
        .{ .host = .{ .reply = .{ .json = "{\"error\":{\"code\":\"access_denied\",\"message\":\"Only a device with full access can do that.\"}}" } }, .want = .not_allowed },
        .{ .host = .{ .reply = .{ .failed = .network } }, .want = .uncertain },
        .{ .host = .{ .reply = .gone }, .want = .uncertain },
        .{ .host = .{ .busy = 999, .reply = .gone }, .want = .failed },
    }) |case| {
        var answer: Answer = .{};
        defer answer.deinit();
        var host = case.host;
        try answer.begin("prof", 7, "chat.question.answer", params, 0);
        try testing.expectError(error.Busy, answer.begin("prof", 8, "chat.question.answer", params, 0));
        try testing.expect(answer.busy(7) and !answer.busy(8) and answer.needsProfile("prof"));
        var now: i64 = 0;
        while (!answer.step(testing.allocator, &host, now)) now += outbox_mod.RETRY_MS;
        const ended = answer.takeEnded().?;
        try testing.expectEqual(@as(u64, 7), ended.key);
        try testing.expectEqual(case.want, if (ended.failure) |failure| failure.reason else null);
        try testing.expect(answer.takeEnded() == null and !answer.needsProfile("prof"));
        if (case.want != .failed) {
            try testing.expectEqual(@as(usize, 1), host.sent);
            try testing.expectEqualStrings("chat.question.answer " ++ params, host.params[0..host.params_len]);
        }
    }
}
