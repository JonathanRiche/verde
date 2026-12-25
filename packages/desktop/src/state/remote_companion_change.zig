//! Renaming or deleting a companion on a paired machine: one change at a time,
//! from the click until her machine has answered. Nothing is shown as done
//! before that, and a change that is refused or gets no answer says why.

const std = @import("std");
const roster_mod = @import("companion_roster.zig");
const outbox_mod = @import("remote_companion_outbox.zig");
const runtime_service_mod = @import("../runtime/service.zig");

const log = std.log.scoped(.remote_companion_change);
const Companion = roster_mod.Companion;
const RpcTicket = runtime_service_mod.RpcTicket;
const RpcCallResult = runtime_service_mod.RpcCallResult;

pub const Kind = enum { rename, delete };

const Pending = struct {
    kind: Kind,
    profile_id: roster_mod.Text(64) = .{},
    companion_id: roster_mod.Text(64) = .{},
    name: roster_mod.Name = .{},
    host_label: roster_mod.Name = .{},
    new_name: roster_mod.Name = .{},
    ticket: ?RpcTicket = null,
    next_try_ms: i64 = 0,
    give_up_ms: i64,
};

pub const Change = struct {
    pending: ?Pending = null,
    failure: ?Pending = null,
    failure_text: roster_mod.Text(256) = .{},

    /// Starts a change; `step` carries it out. False while the last one is
    /// still waiting for its answer.
    pub fn begin(self: *Change, entry: *const Companion, kind: Kind, new_name: []const u8, connected: bool, now_ms: i64) bool {
        if (self.pending != null) return false;
        var change: Pending = .{ .kind = kind, .name = entry.name, .give_up_ms = now_ms + outbox_mod.GIVE_UP_MS };
        change.profile_id.set(entry.profile_id.slice());
        change.companion_id.set(entry.id.slice());
        change.host_label.set(entry.hostLabelSlice());
        change.new_name.set(new_name);
        self.pending = change;
        if (!connected or !entry.host_online) self.fail("Not", "{s} is offline.", .{change.host_label.slice()});
        return true;
    }

    /// True while the change needs this connection's one request slot.
    pub fn needsProfile(self: *const Change, profile_id: []const u8) bool {
        return if (self.pending) |*change| change.profile_id.eql(profile_id) else false;
    }

    /// Moves the change on by at most one request. True once it has ended.
    /// `service` is duck-typed for tests.
    pub fn step(self: *Change, allocator: std.mem.Allocator, service: anytype, now_ms: i64) bool {
        const change = if (self.pending) |*value| value else return false;
        if (change.ticket) |ticket| {
            var result: RpcCallResult = (service.takeRpcResult(ticket) catch .canceled) orelse return false;
            defer result.deinit();
            self.takeAnswer(allocator, &result);
            return true;
        }
        if (now_ms < change.next_try_ms) return false;
        if (now_ms >= change.give_up_ms) {
            self.fail("Not", "{s} didn't answer.", .{change.host_label.slice()});
            return true;
        }
        const profile_id = change.profile_id.slice();
        const id = change.companion_id.slice();
        change.ticket = switch (change.kind) {
            .rename => service.beginRpc(profile_id, "companion.update", .{ .id = id, .name = change.new_name.slice() }),
            .delete => service.beginRpc(profile_id, "companion.delete", .{ .id = id }),
        } catch |err| {
            switch (@as(anyerror, err)) {
                // The connection's one request slot is shared with every reader.
                error.RuntimeRpcBusy, error.RuntimeRpcResultPending => {},
                else => change.next_try_ms = now_ms + outbox_mod.RETRY_MS,
            }
            return false;
        };
        return false;
    }

    /// The last failure, once. The text stays valid until the next one.
    pub fn takeFailure(self: *Change) ?struct { profile_id: roster_mod.Text(64), companion_id: roster_mod.Text(64), name: roster_mod.Name, text: []const u8 } {
        const change = self.failure orelse return null;
        self.failure = null;
        return .{ .profile_id = change.profile_id, .companion_id = change.companion_id, .name = change.name, .text = self.failure_text.slice() };
    }

    fn takeAnswer(self: *Change, allocator: std.mem.Allocator, result: *RpcCallResult) void {
        const change = &self.pending.?;
        const host = change.host_label.slice();
        const json = switch (result.*) {
            .response => |response| response.json,
            .failed => |failure| return if (failure == .permission_denied)
                self.fail("Not", "{s} doesn't let this device do that.", .{host})
            else
                self.fail("Maybe not", "{s} didn't answer.", .{host}),
            .canceled => return self.fail("Maybe not", "{s} didn't answer.", .{host}),
        };
        const Answer = struct { result: ?std.json.Value = null, @"error": ?struct { code: []const u8 = "", message: []const u8 = "" } = null };
        const parsed = std.json.parseFromSlice(Answer, allocator, json, .{ .ignore_unknown_fields = true }) catch
            return self.fail("Maybe not", "{s} sent an unreadable answer.", .{host});
        defer parsed.deinit();
        if (parsed.value.@"error") |refusal| {
            log.info("{s} refused by {s}: {s}: {s}", .{ @tagName(change.kind), change.profile_id.slice(), refusal.code, refusal.message });
            if (std.mem.eql(u8, refusal.code, "insufficient_scope") or std.mem.eql(u8, refusal.code, "forbidden"))
                return self.fail("Not", "{s} doesn't let this device do that.", .{host});
            if (roster_mod.errorText(refusal.code)) |text| return self.fail("Not", "{s}", .{text});
            return self.fail("Not", "{s} refused it: {s}", .{ host, if (refusal.message.len > 0) refusal.message else refusal.code });
        }
        if (parsed.value.result == null) return self.fail("Maybe not", "{s} sent an unreadable answer.", .{host});
        self.pending = null;
    }

    fn fail(self: *Change, comptime how: []const u8, comptime reason: []const u8, args: anytype) void {
        const change = self.pending.?;
        var buf: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        // The reason may not fit; its beginning still tells why.
        writer.print(how ++ " {s}: ", .{if (change.kind == .rename) "renamed" else "deleted"}) catch {};
        writer.print(reason, args) catch {};
        self.failure_text.set(writer.buffered());
        self.failure = change;
        self.pending = null;
    }
};

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

/// Stands in for the paired machine: counts the requests and gives one answer.
const FakeHost = struct {
    busy: usize = 0,
    answer: union(enum) { json: []const u8, failed: @FieldType(RpcCallResult, "failed"), gone },
    sent: usize = 0,

    pub fn beginRpc(self: *FakeHost, _: []const u8, _: []const u8, _: anytype) !RpcTicket {
        if (self.busy > 0) {
            self.busy -= 1;
            return error.RuntimeRpcBusy;
        }
        self.sent += 1;
        return .{ .id = 1 };
    }

    pub fn takeRpcResult(self: *FakeHost, _: RpcTicket) !?RpcCallResult {
        return switch (self.answer) {
            .json => |json| .{ .response = .{ .allocator = testing.allocator, .json = try testing.allocator.dupe(u8, json) } },
            .failed => |failure| .{ .failed = failure },
            .gone => error.UnknownRuntimeRpcTicket,
        };
    }
};

fn testCompanion() Companion {
    var entry: Companion = .{ .is_remote = true, .host_online = true };
    entry.id.set("cmp_fern");
    entry.name.set("Fern");
    entry.profile_id.set("prof");
    entry.host_label.set("Lightning");
    return entry;
}

test "a refused or unanswered change on a paired machine says why" {
    const fern = testCompanion();
    for ([_]struct { kind: Kind, host: FakeHost, text: []const u8 }{
        .{ .kind = .rename, .host = .{ .answer = .{ .json = "{\"error\":{\"code\":\"insufficient_scope\",\"message\":\"paired device lacks required scope\"}}" } }, .text = "Not renamed: Lightning doesn't let this device do that." },
        .{ .kind = .rename, .host = .{ .answer = .{ .json = "{\"error\":{\"code\":\"duplicate_name\",\"message\":\"x\"}}" } }, .text = "Not renamed: Another companion already uses that name." },
        .{ .kind = .delete, .host = .{ .answer = .{ .json = "{\"error\":{\"code\":\"companion_busy\",\"message\":\"x\"}}" } }, .text = "Not deleted: Wait for the companion's current turn to finish first." },
        .{ .kind = .delete, .host = .{ .answer = .{ .json = "{\"error\":{\"code\":\"odd\",\"message\":\"disk is full\"}}" } }, .text = "Not deleted: Lightning refused it: disk is full" },
        .{ .kind = .delete, .host = .{ .answer = .{ .failed = .permission_denied } }, .text = "Not deleted: Lightning doesn't let this device do that." },
        .{ .kind = .rename, .host = .{ .answer = .{ .failed = .network } }, .text = "Maybe not renamed: Lightning didn't answer." },
        .{ .kind = .delete, .host = .{ .answer = .gone }, .text = "Maybe not deleted: Lightning didn't answer." },
        .{ .kind = .rename, .host = .{ .busy = 99, .answer = .gone }, .text = "Not renamed: Lightning didn't answer." },
    }) |case| {
        var change: Change = .{};
        var host = case.host;
        try testing.expect(change.begin(&fern, case.kind, "Moss", true, 0));
        var now: i64 = 0;
        while (!change.step(testing.allocator, &host, now)) now += outbox_mod.RETRY_MS;
        try testing.expectEqualStrings(case.text, change.takeFailure().?.text);
        try testing.expect(change.takeFailure() == null);
        try testing.expect(change.begin(&fern, case.kind, "Moss", true, now));
    }
}

test "a change waits for the busy connection, goes out once and ends quietly when taken" {
    const fern = testCompanion();
    var change: Change = .{};
    var host: FakeHost = .{ .busy = 2, .answer = .{ .json = "{\"result\":{\"companion\":{\"id\":\"cmp_fern\"}}}" } };
    try testing.expect(change.begin(&fern, .rename, "Moss", true, 0));
    try testing.expect(!change.begin(&fern, .delete, "", true, 0));
    try testing.expect(change.needsProfile("prof"));
    while (!change.step(testing.allocator, &host, 0)) {}
    try testing.expectEqual(@as(usize, 1), host.sent);
    try testing.expect(change.takeFailure() == null);
    try testing.expect(!change.needsProfile("prof"));
}
