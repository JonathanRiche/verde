//! Owner side of pairing by approval: "lightning (j.riche64@) wants to
//! connect · Allow / Deny" on the machine being reached.
//!
//! The local daemon queues requests that arrive through Tailscale Serve and
//! publishes a `notification` change (`access.pairing.requests`) whenever the
//! set changes. The change-cursor thread raises `signalChanged`; this state
//! re-reads `daemon.access.pairing.request.list` on a worker thread and shows
//! the oldest unexpired request. The list is also read once at startup, so a
//! request that arrived while the app was closed still shows until it expires.
//!
//! A browser that signs in by approval (docs/web-sign-in.md) asks in the same
//! prompt, read from `access.signin.list`.

const std = @import("std");
const headless = @import("headless");
const access = headless.access_protocol;
const signin = headless.signin_protocol;
const daemon = @import("../daemon/client.zig");
const clock = @import("platform_runtime");
const loop_wakeup = @import("loop_wakeup");

const log = std.log.scoped(.native_pairing_approvals);
const allocator = std.heap.page_allocator;

pub const PRESETS = access.PAIRING_PRESETS;

/// Set from the change-cursor thread; consumed by the frame thread.
var change_signal: std.atomic.Value(bool) = .init(true);

/// True for the journal entry the daemon publishes on queue changes.
pub fn isChangeEntry(topic: []const u8, resource_id: []const u8) bool {
    return std.mem.eql(u8, topic, "notification") and
        (std.mem.eql(u8, resource_id, access.PAIRING_REQUEST_CHANGE_RESOURCE) or std.mem.eql(u8, resource_id, signin.CHANGE_RESOURCE));
}

pub fn signalChanged() void {
    change_signal.store(true, .release);
}

fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        pub fn set(self: *@This(), value: []const u8) void {
            const len = @min(value.len, capacity);
            @memcpy(self.bytes[0..len], value[0..len]);
            self.len = len;
        }

        pub fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

pub const Kind = enum { device, browser };

pub const Request = struct {
    kind: Kind = .device,
    request_id: [access.GRANT_ID_HEX_BYTES]u8 = undefined,
    device_label: Text(access.MAX_DEVICE_LABEL_BYTES) = .{},
    requester_login: Text(access.MAX_REQUESTER_LOGIN_BYTES) = .{},
    match_code: [access.PAIR_MATCH_CODE_LEN]u8 = undefined,
    created_at_ms: i64 = 0,
    expires_at_ms: i64 = 0,
    /// A browser only: its Tailscale address, and whether it wants to be kept.
    address: Text(access.MAX_REQUESTER_ADDRESS_BYTES) = .{},
    remember: bool = false,

    /// "lightning (j.riche64@) wants to connect", "Chrome on Android wants to sign in"
    pub fn headline(self: *const Request, buffer: []u8) []const u8 {
        if (self.kind == .browser) return std.fmt.bufPrint(buffer, "{s} wants to sign in", .{self.device_label.slice()}) catch self.device_label.slice();
        return std.fmt.bufPrint(buffer, "{s} ({s}) wants to connect", .{
            self.device_label.slice(),
            access.requesterLoginShort(self.requester_login.slice()),
        }) catch self.device_label.slice();
    }

    fn before(_: void, a: Request, b: Request) bool {
        return a.created_at_ms < b.created_at_ms;
    }
};

/// A browser that was let in, for its end date in the list of paired devices.
pub const Browser = struct { device_id: [access.DEVICE_ID_HEX_BYTES]u8, expires_at_ms: i64 };
const MAX_BROWSERS = 64;

/// The longest login with its address.
pub const MAX_IDENTITY_BYTES = access.MAX_REQUESTER_LOGIN_BYTES + access.MAX_REQUESTER_ADDRESS_BYTES;

pub const MAX_REQUESTS = access.MAX_PENDING_PAIR_REQUESTS + signin.MAX_PENDING;
const LIST_RETRY_MS: i64 = 5_000;
/// How long a request is up before it can be answered: a second click or key
/// press was meant for the one before it.
pub const SETTLE_MS: i64 = 500;

/// Keyboard focus inside the prompt, by identity.
pub const Focus = enum { none, presets, remember, deny, allow };

pub const State = struct {
    requests: [MAX_REQUESTS]Request = undefined,
    count: usize = 0,
    job: ?*Job = null,
    browsers: [MAX_BROWSERS]Browser = undefined,
    browser_count: usize = 0,
    /// This computer's name, as browsers are told it.
    host: Text(access.MAX_DEVICE_LABEL_BYTES) = .{},
    preset: access.PairingPreset = .full,
    /// Off, a browser that asked to be kept gets the short time.
    remember: bool = true,
    /// The request the person sees, and since when. Everything chosen above is
    /// for this one only.
    shown: ?[access.GRANT_ID_HEX_BYTES]u8 = null,
    shown_at_ms: i64 = 0,
    /// Request chosen explicitly from Needs you, kept in front while unexpired.
    preferred: ?[access.GRANT_ID_HEX_BYTES]u8 = null,
    focus: Focus = .none,
    focus_visible: bool = false,
    notice: []const u8 = "",
    /// Request id the last decision was sent for; hidden until the list
    /// refresh confirms it left the queue.
    deciding: ?[access.GRANT_ID_HEX_BYTES]u8 = null,
    /// A failed list read (daemon not up yet) is retried once this passes.
    retry_at_ms: ?i64 = null,
    /// Redraw once per second while a prompt shows its countdown.
    last_second: i64 = 0,

    pub fn deinit(self: *State) void {
        if (self.job) |job| job.abandon();
        self.job = null;
    }

    /// The prompt shown now: the explicitly focused request if still waiting,
    /// else the oldest unexpired request not being decided.
    pub fn current(self: *const State, now_ms: i64) ?*const Request {
        if (self.preferred) |wanted| {
            for (self.requests[0..self.count]) |*request| {
                if (request.expires_at_ms <= now_ms) continue;
                if (self.deciding) |id| if (std.mem.eql(u8, &id, &request.request_id)) continue;
                if (std.mem.eql(u8, &wanted, &request.request_id)) return request;
            }
        }
        for (self.requests[0..self.count]) |*request| {
            if (request.expires_at_ms <= now_ms) continue;
            if (self.deciding) |id| if (std.mem.eql(u8, &id, &request.request_id)) continue;
            return request;
        }
        return null;
    }

    /// Another request came up, however the one before it left: nothing that was
    /// chosen or focused goes over to it.
    fn present(self: *State, now_ms: i64) void {
        if (self.preferred) |wanted| {
            var still_waiting = false;
            for (self.requests[0..self.count]) |*request| {
                if (request.expires_at_ms <= now_ms) continue;
                if (self.deciding) |id| if (std.mem.eql(u8, &id, &request.request_id)) continue;
                if (std.mem.eql(u8, &wanted, &request.request_id)) still_waiting = true;
            }
            if (!still_waiting) self.preferred = null;
        }
        const id = if (self.current(now_ms)) |request| request.request_id else null;
        if (self.shown) |shown| {
            if (id) |next| if (std.mem.eql(u8, &shown, &next)) return;
        } else if (id == null) return;
        self.shown = id;
        self.shown_at_ms = now_ms;
        self.preset = .full;
        self.remember = true;
        self.focus = .none;
        self.notice = "";
    }

    /// The request that a click or key press now answers.
    fn answerable(self: *const State, now_ms: i64) ?*const Request {
        const request = self.current(now_ms) orelse return null;
        const shown = self.shown orelse return null;
        if (!std.mem.eql(u8, &shown, &request.request_id) or now_ms - self.shown_at_ms < SETTLE_MS) return null;
        return request;
    }

    pub fn open(self: *const State) bool {
        return self.current(clock.unixTimestampMs()) != null;
    }

    pub fn pendingCount(self: *const State, now_ms: i64) usize {
        var count: usize = 0;
        for (self.requests[0..self.count]) |*request| {
            if (request.expires_at_ms > now_ms) count += 1;
        }
        return count;
    }

    /// Distinct unexpired browser sign-in requests not currently being decided.
    pub fn pendingBrowserCount(self: *const State, now_ms: i64) usize {
        var count: usize = 0;
        for (self.requests[0..self.count], 0..) |_, index| {
            if (!self.isPendingBrowserAt(index, now_ms)) continue;
            count += 1;
        }
        return count;
    }

    pub fn isPendingBrowserAt(self: *const State, index: usize, now_ms: i64) bool {
        if (index >= self.count) return false;
        const request = &self.requests[index];
        if (request.kind != .browser or request.expires_at_ms <= now_ms) return false;
        if (self.deciding) |id| if (std.mem.eql(u8, &id, &request.request_id)) return false;
        for (self.requests[0..index]) |*earlier| {
            if (earlier.kind == .browser and earlier.expires_at_ms > now_ms and std.mem.eql(u8, &earlier.request_id, &request.request_id)) return false;
        }
        return true;
    }

    /// Brings a specific waiting browser sign-in request to the front of the
    /// human-only prompt without answering it.
    pub fn focusBrowserRequest(self: *State, request_id: [access.GRANT_ID_HEX_BYTES]u8, now_ms: i64) bool {
        for (self.requests[0..self.count], 0..) |*request, index| {
            if (!self.isPendingBrowserAt(index, now_ms)) continue;
            if (!std.mem.eql(u8, &request.request_id, &request_id)) continue;
            self.preferred = request_id;
            self.present(now_ms);
            return true;
        }
        return false;
    }

    /// When the access of this device ends, if it is a browser.
    pub fn browserEnd(self: *const State, device_id: []const u8) ?i64 {
        for (self.browsers[0..self.browser_count]) |*browser| if (std.mem.eql(u8, &browser.device_id, device_id)) return browser.expires_at_ms;
        return null;
    }

    /// Frame-thread poll: start a refresh when signaled, apply finished jobs,
    /// and drop requests whose two minutes ran out. Returns true on change.
    pub fn poll(self: *State, pref_path: []const u8, now_ms: i64) bool {
        var changed = false;
        var unanswered: ?struct { request_id: [access.GRANT_ID_HEX_BYTES]u8, preset: access.PairingPreset, remember: bool } = null;
        if (self.job) |job| if (job.finished()) {
            job.join();
            changed = true;
            self.job = null;
            if (job.failed) {
                if (job.operation == .decide) unanswered = .{ .request_id = job.request.request_id, .preset = job.preset, .remember = job.remember };
                if (job.operation == .list) self.retry_at_ms = now_ms + LIST_RETRY_MS;
                self.deciding = null;
            } else if (job.operation == .list) {
                self.browsers = job.browsers;
                self.browser_count = job.browser_count;
                self.host = job.host;
                self.apply(job.requests[0..job.count], job.now_ms, now_ms);
            } else {
                self.notice = "";
                // Re-read so the queue reflects the decision.
                signalChanged();
            }
            job.destroy();
        };
        if (self.retry_at_ms) |retry_at| if (now_ms >= retry_at) {
            self.retry_at_ms = null;
            signalChanged();
        };
        if (self.job == null and change_signal.swap(false, .acq_rel)) {
            self.job = Job.startList(pref_path) catch |err| blk: {
                log.warn("pairing request list failed to start: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        // Expiry is local: no daemon round trip is needed to hide a prompt.
        var kept: usize = 0;
        for (self.requests[0..self.count]) |request| {
            if (request.expires_at_ms <= now_ms) continue;
            self.requests[kept] = request;
            kept += 1;
        }
        if (kept != self.count) {
            self.count = kept;
            changed = true;
        }
        self.present(now_ms);
        // It comes back as the person left it.
        if (unanswered) |back| if (self.shown) |shown| if (std.mem.eql(u8, &shown, &back.request_id)) {
            self.preset = back.preset;
            self.remember = back.remember;
            self.notice = "Couldn't reach Verde on this machine. Try again.";
        };
        if (self.count > 0) {
            const second = @divFloor(now_ms, 1000);
            if (second != self.last_second) {
                self.last_second = second;
                changed = true;
            }
        }
        return changed;
    }

    /// Replace the list with a daemon snapshot. Expiry times are rebased from
    /// the daemon clock onto ours (same machine, but do not assume it).
    pub fn apply(self: *State, records: []const Request, daemon_now_ms: i64, now_ms: i64) void {
        const skew = now_ms - daemon_now_ms;
        self.count = @min(records.len, MAX_REQUESTS);
        for (records[0..self.count], 0..) |record, index| {
            self.requests[index] = record;
            self.requests[index].expires_at_ms = record.expires_at_ms + skew;
        }
        if (self.deciding) |id| {
            var still_listed = false;
            for (self.requests[0..self.count]) |request| {
                if (std.mem.eql(u8, &request.request_id, &id)) still_listed = true;
            }
            if (!still_listed) self.deciding = null;
        }
        self.present(now_ms);
    }

    /// Allow (with the chosen preset) or Deny the visible request.
    pub fn decide(self: *State, pref_path: []const u8, allow: bool) void {
        const request = self.answerable(clock.unixTimestampMs()) orelse return;
        if (self.job) |job| {
            // A list refresh is in flight; the decision supersedes its result.
            job.abandon();
            self.job = null;
        }
        self.job = Job.startDecide(pref_path, request, allow, self.preset, request.remember and self.remember) catch {
            self.notice = "Couldn't reach Verde on this machine. Try again.";
            return;
        };
        self.deciding = request.request_id;
        self.focus = .none;
    }

    pub fn selectPreset(self: *State, preset: access.PairingPreset) void {
        self.preset = preset;
    }

    /// Arrow keys inside the preset tab list.
    pub fn stepPreset(self: *State, forward: bool) void {
        const index = std.mem.indexOfScalar(access.PairingPreset, &PRESETS, self.preset) orelse 0;
        const next = if (forward) (index + 1) % PRESETS.len else (index + PRESETS.len - 1) % PRESETS.len;
        self.preset = PRESETS[next];
    }

    /// Tab order: presets (one stop), whether to keep a browser that asks for it,
    /// Deny, Allow.
    pub fn cycleFocus(self: *State, backwards: bool) void {
        const asks = if (self.current(clock.unixTimestampMs())) |request| request.remember else false;
        const order: []const Focus = if (asks) &.{ .presets, .remember, .deny, .allow } else &.{ .presets, .deny, .allow };
        const index = std.mem.indexOfScalar(Focus, order, self.focus) orelse if (backwards) 0 else order.len - 1;
        const next = if (backwards) (index + order.len - 1) % order.len else (index + 1) % order.len;
        self.focus = order[next];
        self.focus_visible = true;
    }
};

pub fn presetLabel(preset: access.PairingPreset) []const u8 {
    return switch (preset) {
        .full => "Full",
        .chat => "Chat",
        .monitor => "Monitor",
    };
}

pub fn presetDescription(preset: access.PairingPreset) []const u8 {
    return switch (preset) {
        .full => "Everything: chats, terminals, repositories and processes.",
        .chat => "Chat with supervised access; read terminals and repositories.",
        .monitor => "Read-only: watch chats, terminals, repositories and processes.",
    };
}

const Operation = enum { list, decide };
const Lifecycle = enum(u8) { running, finished, abandoned };

const Job = struct {
    operation: Operation,
    pref_path: []u8,
    /// What is decided, and how.
    request: Request = .{},
    remember: bool = false,
    allow: bool = false,
    preset: access.PairingPreset = .full,
    thread: ?std.Thread = null,
    lifecycle: std.atomic.Value(Lifecycle) = .init(.running),
    failed: bool = false,
    requests: [MAX_REQUESTS]Request = undefined,
    count: usize = 0,
    now_ms: i64 = 0,
    browsers: [MAX_BROWSERS]Browser = undefined,
    browser_count: usize = 0,
    host: Text(access.MAX_DEVICE_LABEL_BYTES) = .{},

    fn startList(pref_path: []const u8) !*Job {
        return start(.{ .operation = .list, .pref_path = undefined }, pref_path);
    }

    fn startDecide(pref_path: []const u8, request: *const Request, allow: bool, preset: access.PairingPreset, remember: bool) !*Job {
        return start(.{ .operation = .decide, .pref_path = undefined, .request = request.*, .allow = allow, .preset = preset, .remember = remember }, pref_path);
    }

    fn start(template: Job, pref_path: []const u8) !*Job {
        const job = try allocator.create(Job);
        errdefer allocator.destroy(job);
        job.* = template;
        job.pref_path = try allocator.dupe(u8, pref_path);
        errdefer allocator.free(job.pref_path);
        job.thread = try std.Thread.spawn(.{}, worker, .{job});
        return job;
    }

    fn join(self: *Job) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    fn destroy(self: *Job) void {
        allocator.free(self.pref_path);
        allocator.destroy(self);
    }

    fn finished(self: *Job) bool {
        return self.lifecycle.load(.acquire) == .finished;
    }

    /// Detach a running job; the worker frees it when the daemon call returns.
    /// Exactly one side wins the swap, so the job is freed exactly once.
    fn abandon(self: *Job) void {
        if (self.lifecycle.swap(.abandoned, .acq_rel) == .finished) {
            self.join();
            self.destroy();
        } else if (self.thread) |thread| thread.detach();
    }

    fn worker(self: *Job) void {
        self.run() catch |err| {
            log.warn("pairing request {s} failed: {s}", .{ @tagName(self.operation), @errorName(err) });
            self.failed = true;
        };
        if (self.lifecycle.swap(.finished, .acq_rel) == .abandoned) {
            self.destroy();
            return;
        }
        _ = loop_wakeup.notify();
    }

    fn run(self: *Job) !void {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var transport: daemon.HeadlessTransport = .{ .allocator = a, .pref_path = self.pref_path };
        var client = daemon.headlessClient(a, &transport);
        switch (self.operation) {
            .list => {
                var response = try client.call(access.METHOD_DAEMON_PAIRING_REQUEST_LIST, access.PairingRequestListRequest{
                    .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
                });
                defer response.deinit();
                const value = response.response.result orelse return error.DaemonRequestFailed;
                const result = try std.json.parseFromValueLeaky(access.PairingRequestListResult, a, value, .{ .ignore_unknown_fields = true });
                self.now_ms = result.now_ms;
                self.count = recordsToRequests(result.requests, &self.requests);
                var browsers = try client.call(signin.METHOD_LIST, access.PairingRequestListRequest{ .access_protocol_version = access.ACCESS_PROTOCOL_VERSION });
                defer browsers.deinit();
                // A daemon that is older than this app has none.
                const listed = std.json.parseFromValueLeaky(signin.ListResult, a, browsers.response.result orelse return, .{ .ignore_unknown_fields = true }) catch return;
                self.host.set(listed.host);
                self.count += browsersToRequests(listed.requests, self.requests[self.count..]);
                std.mem.sort(Request, self.requests[0..self.count], {}, Request.before);
                for (listed.browsers) |browser| {
                    if (self.browser_count == MAX_BROWSERS) break;
                    access.validateDeviceId(browser.device_id) catch continue;
                    self.browsers[self.browser_count] = .{ .device_id = browser.device_id[0..access.DEVICE_ID_HEX_BYTES].*, .expires_at_ms = browser.expires_at_ms };
                    self.browser_count += 1;
                }
            },
            .decide => {
                if (self.request.kind == .browser) {
                    var response = try client.call(signin.METHOD_DECIDE, signin.DecideRequest{
                        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
                        .request_id = &self.request.request_id,
                        .match_code = &self.request.match_code,
                        .allow = self.allow,
                        .remember = self.remember,
                        .preset = self.preset,
                    });
                    defer response.deinit();
                    if (response.response.result == null) {
                        const code = if (response.response.err) |err| err.code else "";
                        if (!std.mem.eql(u8, code, "sign_in_not_pending") and !std.mem.eql(u8, code, "unknown_sign_in")) return error.DaemonRequestFailed;
                    }
                    return;
                }
                var response = try client.call(access.METHOD_DAEMON_PAIRING_REQUEST_DECIDE, access.PairingRequestDecideRequest{
                    .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
                    .request_id = &self.request.request_id,
                    .allow = self.allow,
                    .preset = self.preset,
                });
                defer response.deinit();
                if (response.response.result == null) {
                    // Already decided or expired elsewhere: refresh shows the truth.
                    const code = if (response.response.err) |err| err.code else "";
                    if (!std.mem.eql(u8, code, "pairing_request_not_pending") and !std.mem.eql(u8, code, "unknown_pairing_request")) return error.DaemonRequestFailed;
                }
            },
        }
    }
};

/// Validate and copy daemon records; malformed entries are skipped.
pub fn recordsToRequests(records: []const access.PairingRequestRecord, out: []Request) usize {
    var count: usize = 0;
    for (records) |record| {
        if (count == out.len) break;
        if (record.status != .pending) continue;
        access.validatePairRequestId(record.request_id) catch continue;
        access.validateDeviceLabel(record.device_label) catch continue;
        access.validateRequesterLogin(record.requester_login) catch continue;
        access.validateMatchCode(record.match_code) catch continue;
        var request: Request = .{ .created_at_ms = record.created_at_ms, .expires_at_ms = record.expires_at_ms };
        @memcpy(&request.request_id, record.request_id);
        request.device_label.set(record.device_label);
        request.requester_login.set(record.requester_login);
        @memcpy(&request.match_code, record.match_code);
        out[count] = request;
        count += 1;
    }
    return count;
}

/// The same for browsers that ask to sign in.
pub fn browsersToRequests(records: []const signin.Record, out: []Request) usize {
    var count: usize = 0;
    for (records) |record| {
        if (count == out.len) break;
        access.validatePairRequestId(record.request_id) catch continue;
        access.validateDeviceLabel(record.browser) catch continue;
        access.validateRequesterLogin(record.requester_login) catch continue;
        access.validateMatchCode(record.match_code) catch continue;
        var request: Request = .{ .kind = .browser, .created_at_ms = record.created_at_ms, .expires_at_ms = record.expires_at_ms, .remember = record.remember };
        @memcpy(&request.request_id, record.request_id);
        request.device_label.set(record.browser);
        request.requester_login.set(record.requester_login);
        request.address.set(record.requester_address);
        @memcpy(&request.match_code, record.match_code);
        out[count] = request;
        count += 1;
    }
    return count;
}

test "a browser asks in the same prompt, and only one that wants to be kept has that stop" {
    const records = [_]signin.Record{
        .{ .request_id = "0123456789abcdef0123456789abcdef", .browser = "Chrome on Android", .origin = "https://a.example.ts.net", .requester_login = "j@example.com", .requester_address = "100.64.0.7", .match_code = "4F2K", .remember = true, .created_at_ms = 5, .expires_at_ms = std.math.maxInt(i64) },
        .{ .request_id = "0123456789abcdef0123456789abcdee", .browser = "bad\nname", .origin = "", .requester_login = "j@example.com", .requester_address = "", .match_code = "4F2K", .remember = false, .created_at_ms = 5, .expires_at_ms = 1 },
    };
    var requests: [MAX_REQUESTS]Request = undefined;
    try std.testing.expectEqual(@as(usize, 1), browsersToRequests(&records, &requests));
    var state: State = .{ .remember = false };
    defer state.deinit();
    state.apply(requests[0..1], 0, 0);
    try std.testing.expect(state.remember);
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Chrome on Android wants to sign in", state.requests[0].headline(&buffer));
    for ([_]Focus{ .presets, .remember, .deny, .allow, .presets }) |focus| {
        state.cycleFocus(false);
        try std.testing.expectEqual(focus, state.focus);
    }
    state.requests[0].remember = false;
    state.cycleFocus(false);
    try std.testing.expectEqual(Focus.deny, state.focus);
    try std.testing.expect(isChangeEntry("notification", signin.CHANGE_RESOURCE));
}

test "prompt shows the oldest unexpired request and hides it locally on expiry" {
    const records = [_]access.PairingRequestRecord{
        .{ .request_id = "0123456789abcdef0123456789abcdef", .device_label = "lightning", .requester_login = "j.riche64@example.com", .match_code = "4F2K", .created_at_ms = 0, .expires_at_ms = 120_000, .status = .pending },
        .{ .request_id = "fedcba9876543210fedcba9876543210", .device_label = "mini", .requester_login = "j.riche64@example.com", .match_code = "7XYZ", .created_at_ms = 10, .expires_at_ms = 130_000, .status = .pending },
        .{ .request_id = "not-hex", .device_label = "bad", .requester_login = "x@y", .match_code = "4F2K", .created_at_ms = 0, .expires_at_ms = 1, .status = .pending },
    };
    var requests: [MAX_REQUESTS]Request = undefined;
    const count = recordsToRequests(&records, &requests);
    try std.testing.expectEqual(@as(usize, 2), count);

    var state: State = .{};
    defer state.deinit();
    state.preset = .monitor;
    // Daemon clock 1s behind ours: expiry is rebased.
    state.apply(requests[0..count], 1_000, 2_000);
    try std.testing.expectEqual(access.PairingPreset.full, state.preset);
    const first = state.current(2_000).?;
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("lightning (j.riche64@) wants to connect", first.headline(&buffer));
    try std.testing.expectEqualStrings("4F2K", &first.match_code);
    try std.testing.expectEqual(@as(i64, 121_000), first.expires_at_ms);
    try std.testing.expectEqualStrings("mini", state.current(121_000).?.device_label.slice());
    try std.testing.expect(state.current(131_000) == null);
    try std.testing.expectEqual(@as(usize, 1), state.pendingCount(125_000));
}

test "a decision hides its request until the refreshed list drops it" {
    const records = [_]access.PairingRequestRecord{
        .{ .request_id = "0123456789abcdef0123456789abcdef", .device_label = "lightning", .requester_login = "j@example.com", .match_code = "4F2K", .created_at_ms = 0, .expires_at_ms = 120_000, .status = .pending },
    };
    var requests: [MAX_REQUESTS]Request = undefined;
    const count = recordsToRequests(&records, &requests);
    var state: State = .{};
    defer state.deinit();
    state.apply(requests[0..count], 0, 0);
    state.deciding = requests[0].request_id;
    try std.testing.expect(state.current(1) == null);
    state.apply(requests[0..count], 0, 0);
    try std.testing.expect(state.deciding != null);
    state.apply(&.{}, 0, 0);
    try std.testing.expect(state.deciding == null);
}

test "what was chosen for one request never answers the next" {
    var state: State = .{};
    defer state.deinit();
    var requests: [2]Request = .{
        .{ .request_id = @splat('a'), .created_at_ms = 0, .expires_at_ms = 10_000, .remember = true, .kind = .browser },
        .{ .request_id = @splat('b'), .created_at_ms = 1, .expires_at_ms = 60_000, .remember = true, .kind = .browser },
    };
    state.apply(&requests, 0, 0);
    // The second click of a double click, or a key that is still down.
    try std.testing.expect(state.answerable(SETTLE_MS - 1) == null);
    try std.testing.expectEqual(@as(u8, 'a'), state.answerable(SETTLE_MS).?.request_id[0]);
    // It is listed again: still the same one.
    state.preset = .monitor;
    state.apply(&requests, 1000, 1000);
    try std.testing.expectEqual(access.PairingPreset.monitor, state.preset);
    try std.testing.expect(state.answerable(1000) != null);

    // Its time ran out under the pointer.
    state.remember = false;
    state.focus = .allow;
    try std.testing.expect(state.answerable(10_000) == null);
    state.present(10_000);
    try std.testing.expectEqual(access.PairingPreset.full, state.preset);
    try std.testing.expect(state.remember);
    try std.testing.expectEqual(Focus.none, state.focus);
    try std.testing.expect(state.answerable(10_000 + SETTLE_MS - 1) == null);
    try std.testing.expectEqual(@as(u8, 'b'), state.answerable(10_000 + SETTLE_MS).?.request_id[0]);

    // An older one comes in front, or this one was answered.
    state.focus = .allow;
    state.deciding = requests[1].request_id;
    try std.testing.expect(state.answerable(20_000) == null);
    state.present(20_000);
    try std.testing.expectEqual(Focus.none, state.focus);
}

test "prompt keyboard order and preset arrows" {
    var state: State = .{};
    state.cycleFocus(false);
    try std.testing.expectEqual(Focus.presets, state.focus);
    state.cycleFocus(false);
    try std.testing.expectEqual(Focus.deny, state.focus);
    state.cycleFocus(false);
    try std.testing.expectEqual(Focus.allow, state.focus);
    state.cycleFocus(false);
    try std.testing.expectEqual(Focus.presets, state.focus);
    state.cycleFocus(true);
    try std.testing.expectEqual(Focus.allow, state.focus);
    try std.testing.expect(state.focus_visible);
    state.stepPreset(true);
    try std.testing.expectEqual(access.PairingPreset.chat, state.preset);
    state.stepPreset(false);
    state.stepPreset(false);
    try std.testing.expectEqual(access.PairingPreset.monitor, state.preset);
    try std.testing.expect(isChangeEntry("notification", access.PAIRING_REQUEST_CHANGE_RESOURCE));
    try std.testing.expect(!isChangeEntry("process", access.PAIRING_REQUEST_CHANGE_RESOURCE));
}

test "browser sign-in count excludes device pairings, expired, duplicate and deciding requests and focus brings the chosen one forward" {
    var state: State = .{};
    defer state.deinit();
    const id_a: [access.GRANT_ID_HEX_BYTES]u8 = @splat('a');
    const id_b: [access.GRANT_ID_HEX_BYTES]u8 = @splat('b');
    const id_dev: [access.GRANT_ID_HEX_BYTES]u8 = @splat('d');
    const requests = [_]Request{
        .{ .kind = .device, .request_id = id_dev, .created_at_ms = 1, .expires_at_ms = 60_000 },
        .{ .kind = .browser, .request_id = id_a, .created_at_ms = 2, .expires_at_ms = 10_000 },
        .{ .kind = .browser, .request_id = id_a, .created_at_ms = 3, .expires_at_ms = 10_000 },
        .{ .kind = .browser, .request_id = id_b, .created_at_ms = 4, .expires_at_ms = 60_000 },
    };
    state.apply(&requests, 0, 0);
    try std.testing.expectEqual(@as(usize, 2), state.pendingBrowserCount(1_000));
    try std.testing.expect(state.focusBrowserRequest(id_b, 1_000));
    try std.testing.expectEqualSlices(u8, &id_b, &state.current(1_000).?.request_id);
    // Settling timer still protects the newly focused request.
    try std.testing.expect(state.answerable(1_000 + SETTLE_MS - 1) == null);
    try std.testing.expect(state.answerable(1_000 + SETTLE_MS) != null);
    // Expiry drops id_a locally.
    try std.testing.expectEqual(@as(usize, 1), state.pendingBrowserCount(10_000));
    try std.testing.expect(!state.focusBrowserRequest(id_a, 10_000));
    // Deciding hides id_b from both count and prompt.
    state.deciding = id_b;
    try std.testing.expectEqual(@as(usize, 0), state.pendingBrowserCount(10_000));
    try std.testing.expect(!state.focusBrowserRequest(id_b, 10_000));
}
