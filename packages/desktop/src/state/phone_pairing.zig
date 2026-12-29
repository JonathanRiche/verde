//! Owner-only local-daemon phone pairing. Secrets live only in this transient state.
const std = @import("std");
const headless = @import("headless");
const access = headless.access_protocol;
const daemon = @import("../daemon/client.zig");
const clock = @import("platform_runtime");
const loop_wakeup = @import("loop_wakeup");
const allocator = std.heap.page_allocator;

pub const PAIRING_PRESETS = access.PAIRING_PRESETS;

pub fn presetLabel(preset: ?access.PairingPreset) []const u8 {
    return if (preset) |value| switch (value) {
        .full => "Full",
        .chat => "Chat",
        .monitor => "Monitor",
    } else "Custom / legacy";
}

pub fn presetDescription(preset: access.PairingPreset) []const u8 {
    return switch (preset) {
        .full => "All permissions, including terminal, repository and process writes. No access-mode cap.",
        .chat => "Chat with supervised access; read terminals and repositories; receive push notifications.",
        .monitor => "Read-only chats, terminals, repositories and processes; receive push notifications.",
    };
}

pub fn accessModeLabel(mode: ?access.AccessMode) []const u8 {
    return if (mode) |value| switch (value) {
        .supervised => "Supervised",
        .full_access => "Full access",
    } else "No cap";
}

pub const Operation = enum { list, refresh, create, revoke };
/// Interval for silent background device-list checks while a QR code is visible
/// so a newly paired phone appears automatically without a Refresh button.
pub const QR_POLL_INTERVAL_MS: i64 = 2_000;

pub const RevokeGrantFn = *const fn (?*anyopaque, []const u8, []const u8) void;

const RevokeGrantJob = struct {
    arena: std.heap.ArenaAllocator,
    pref_path: []const u8,
    grant_id: []const u8,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),

    fn start(pref_path: []const u8, grant_id: []const u8) !*RevokeGrantJob {
        const job = try allocator.create(RevokeGrantJob);
        job.* = .{ .arena = .init(allocator), .pref_path = "", .grant_id = "" };
        errdefer job.destroy();
        const a = job.arena.allocator();
        job.pref_path = try a.dupe(u8, pref_path);
        job.grant_id = try a.dupe(u8, grant_id);
        job.thread = try std.Thread.spawn(.{}, worker, .{job});
        return job;
    }

    fn destroy(self: *RevokeGrantJob) void {
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn worker(self: *RevokeGrantJob) void {
        defer self.done.store(true, .release);
        const a = self.arena.allocator();
        var transport: daemon.HeadlessTransport = .{ .allocator = a, .pref_path = self.pref_path };
        var client = daemon.headlessClient(a, &transport);
        var response = client.call(access.METHOD_DAEMON_PAIRING_GRANT_REVOKE, access.PairingGrantRevokeRequest{
            .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
            .grant_id = self.grant_id,
        }) catch return;
        response.deinit();
    }
};

pub const State = struct {
    opened: bool = false,
    /// Keeps today's default permissions (.full) for phone pairing.
    preset: access.PairingPreset = .full,
    notice: []const u8 = "Devices paired with this computer.",
    pending: ?*Job = null,
    devices_result: ?*Job = null,
    grant: ?*Job = null,
    /// Background pairing-grant revocations fired when a shown QR code is
    /// closed, replaced, or hidden by turning Remote connection off.
    revoke_jobs: [8]?*RevokeGrantJob = @splat(null),
    /// Optional test seam for intercepting grant revocations without a daemon.
    revoke_grant_ctx: ?*anyopaque = null,
    revoke_grant_fn: ?RevokeGrantFn = null,
    discard_grant: bool = false,
    last_second: i64 = -1,
    last_refresh_ms: i64 = 0,
    grant_created_at_ms: i64 = 0,
    list_failed: bool = false,
    confirm_revoke: ?usize = null,
    /// True after "Pair a phone" (or "New QR code") until Remote connection
    /// reports a freshly verified Ready origin and minting begins. Remembered
    /// while Remote connection is starting or Not working, and forgotten if
    /// the user closes the page or turns Remote connection off.
    awaiting_ready: bool = false,
    /// Set when the Machines page opens (which starts `.list`) so the Remote
    /// connection card triggers one verification check.
    page_opened_check: bool = false,
    /// Verified public origin from Remote connection.
    remote_host: [2048]u8 = @splat(0),
    remote_host_len: usize = 0,
    pref_path: [1024]u8 = @splat(0),
    pref_path_len: usize = 0,

    pub fn deinit(self: *State) void {
        if (self.pending) |job| {
            if (job.thread) |thread| thread.join();
            job.destroy();
        }
        if (self.devices_result) |job| job.destroy();
        self.clearGrantWithoutRevoke();
        for (&self.revoke_jobs) |*slot| {
            if (slot.*) |rjob| {
                if (rjob.thread) |thread| thread.join();
                rjob.destroy();
                slot.* = null;
            }
        }
        self.* = .{};
    }

    pub fn close(self: *State) void {
        self.opened = false;
        self.awaiting_ready = false;
        self.preset = .full;
        self.discard_grant = true;
        self.confirm_revoke = null;
        self.clearGrant();
        self.notice = "Devices paired with this computer.";
    }

    /// Opens the pairing panel and waits for Remote connection to reach Ready
    /// (after a fresh public-address check) before minting a QR code.
    pub fn openForPairing(self: *State, pref_path: []const u8) void {
        self.setPrefPath(pref_path);
        self.opened = true;
        self.awaiting_ready = true;
        self.discard_grant = false;
        self.confirm_revoke = null;
        self.preset = .full;
        self.clearGrant();
        // Clear any previously cached origin so only a fresh Ready origin triggers minting.
        self.remote_host_len = 0;
        self.notice = "Devices paired with this computer.";
    }

    pub fn takePageOpenedCheck(self: *State) bool {
        if (!self.page_opened_check) return false;
        self.page_opened_check = false;
        return true;
    }

    fn queueRevokeGrant(self: *State, grant_id: []const u8) void {
        if (grant_id.len == 0) return;
        const pref = self.pref_path[0..self.pref_path_len];
        if (self.revoke_grant_fn) |func| {
            func(self.revoke_grant_ctx, pref, grant_id);
            return;
        }
        if (pref.len == 0) return;
        self.reapFinishedRevokes();
        const rjob = RevokeGrantJob.start(pref, grant_id) catch return;
        for (&self.revoke_jobs) |*slot| {
            if (slot.* == null) {
                slot.* = rjob;
                return;
            }
        }
        if (rjob.thread) |thread| thread.join();
        rjob.destroy();
    }

    fn reapFinishedRevokes(self: *State) void {
        for (&self.revoke_jobs) |*slot| {
            if (slot.*) |rjob| {
                if (rjob.done.load(.acquire)) {
                    if (rjob.thread) |thread| thread.join();
                    rjob.destroy();
                    slot.* = null;
                }
            }
        }
    }

    pub fn clearGrant(self: *State) void {
        if (self.grant) |job| {
            if (job.grant_id) |gid| self.queueRevokeGrant(gid);
            job.destroy();
        }
        self.grant = null;
    }

    fn clearGrantWithoutRevoke(self: *State) void {
        if (self.grant) |job| job.destroy();
        self.grant = null;
    }

    pub fn devices(self: *const State) []const access.DeviceRecord {
        return if (self.devices_result) |job| job.devices else &.{};
    }

    pub fn activeHost(self: *const State) ?[]const u8 {
        return if (self.remote_host_len > 0) self.remote_host[0..self.remote_host_len] else null;
    }

    /// Follows Settings → Machines → Remote connection. Kept as a thin wrapper
    /// around `useRemoteAccessState` when ready and recheck origins are identical.
    pub fn useRemoteAccess(self: *State, origin: ?[]const u8) bool {
        return self.useRemoteAccessState(origin, origin);
    }

    /// Follows Settings → Machines → Remote connection. `ready_origin` is
    /// non-null only when Remote connection is verified Ready (gating any NEW
    /// QR code); `keep_grant_origin` stays non-null during a single transient
    /// background re-check miss so one missed check does not take an already
    /// displayed QR code away. Turning off, Funnel, or two consecutive misses
    /// pass null for both, revoking and hiding any active QR code immediately.
    pub fn useRemoteAccessState(self: *State, ready_origin: ?[]const u8, keep_grant_origin: ?[]const u8) bool {
        const effective_host = ready_origin orelse keep_grant_origin orelse "";
        if (effective_host.len > self.remote_host.len) return false;
        var changed = false;
        if (!std.mem.eql(u8, effective_host, self.remote_host[0..self.remote_host_len])) {
            if (self.pending != null) {
                if (effective_host.len == 0) {
                    self.discard_grant = true;
                    self.clearGrant();
                    changed = true;
                }
                return changed;
            }
            self.clearGrant();
            @memcpy(self.remote_host[0..effective_host.len], effective_host);
            self.remote_host_len = effective_host.len;
            changed = true;
        }
        const mint_host = ready_origin orelse "";
        if (mint_host.len > 0 and self.opened and self.awaiting_ready and self.pending == null and self.grant == null and self.pref_path_len > 0) {
            self.awaiting_ready = false;
            self.start(self.pref_path[0..self.pref_path_len], .create, null);
            return true;
        }
        return changed;
    }

    fn setPrefPath(self: *State, pref_path: []const u8) void {
        if (pref_path.len == 0 or pref_path.len > self.pref_path.len) return;
        const src_start = @intFromPtr(pref_path.ptr);
        const dst_start = @intFromPtr(&self.pref_path);
        const dst_end = dst_start + self.pref_path.len;
        if (src_start == dst_start) {
            self.pref_path_len = pref_path.len;
            return;
        }
        if (src_start > dst_start and src_start < dst_end) {
            std.mem.copyForwards(u8, self.pref_path[0..pref_path.len], pref_path);
        } else {
            @memcpy(self.pref_path[0..pref_path.len], pref_path);
        }
        self.pref_path_len = pref_path.len;
    }

    pub fn start(self: *State, pref_path: []const u8, operation: Operation, device_id: ?[]const u8) void {
        self.setPrefPath(pref_path);
        if (operation == .list) self.page_opened_check = true;
        if (self.pending != null) return;
        if (operation == .create and self.activeHost() == null) {
            self.notice = "Turn on Remote connection before pairing a phone.";
            return;
        }
        const job = Job.create(pref_path, operation, self.activeHost() orelse "", device_id, self.preset) catch {
            if (operation != .refresh) self.notice = "Couldn't start the pairing request.";
            return;
        };
        if (operation == .create) self.clearGrant();
        if (operation != .refresh) {
            self.discard_grant = false;
            self.confirm_revoke = null;
            self.notice = if (operation == .create) "Creating pairing code\u{2026}" else "Working\u{2026}";
        }
        self.pending = job;
    }

    /// Quietly refreshes the paired device list in the background without
    /// replacing the notice text or clearing an active QR code.
    pub fn startSilentRefresh(self: *State, pref_path: []const u8, now: i64) void {
        self.setPrefPath(pref_path);
        if (self.pending != null or pref_path.len == 0) return;
        self.last_refresh_ms = now;
        self.start(pref_path, .refresh, null);
    }

    pub fn onWindowFocusGained(self: *State, pref_path: []const u8, page_visible: bool, now: i64) void {
        if (!page_visible) return;
        self.startSilentRefresh(pref_path, now);
    }

    /// Called by the existing periodic Settings poll, never from the render path.
    pub fn poll(self: *State, now: i64, page_visible: bool) bool {
        var changed = false;
        self.reapFinishedRevokes();
        if (self.pending) |job| if (job.done.load(.acquire)) {
            if (job.thread) |thread| thread.join();
            self.pending = null;
            if (job.operation == .refresh) {
                self.last_refresh_ms = now;
                if (job.failed) {
                    job.destroy();
                } else {
                    const had_baseline = self.devices_result != null;
                    const paired_now = self.grant != null and hasNewlyPairedDevice(had_baseline, self.devices(), job.devices, self.grant_created_at_ms);
                    const list_changed = !deviceListsEqual(self.devices(), job.devices);
                    if (self.devices_result) |old| old.destroy();
                    self.devices_result = job;
                    self.list_failed = false;
                    if (paired_now) {
                        self.clearGrantWithoutRevoke();
                        self.opened = false;
                        self.awaiting_ready = false;
                        self.notice = "Device paired.";
                        changed = true;
                    } else if (list_changed) {
                        changed = true;
                    }
                }
            } else {
                changed = true;
                if (job.failed) {
                    self.list_failed = job.operation == .list or job.revoked;
                    self.notice = if (job.revoked)
                        "Device removed, but the list couldn't update."
                    else if (job.operation == .create)
                        "Couldn't create a pairing code. Try again."
                    else
                        "Couldn't load paired devices.";
                    job.destroy();
                } else if (job.operation == .create) {
                    if (self.discard_grant) {
                        if (job.grant_id) |gid| self.queueRevokeGrant(gid);
                        job.destroy();
                    } else {
                        self.grant = job;
                        self.grant_created_at_ms = now;
                        self.last_refresh_ms = now;
                        self.notice = "Devices paired with this computer.";
                    }
                } else {
                    if (self.devices_result) |old| old.destroy();
                    self.devices_result = job;
                    self.list_failed = false;
                    self.last_refresh_ms = now;
                    self.notice = if (job.operation == .revoke) "Device removed." else "Devices paired with this computer.";
                }
            }
        };
        if (self.grant) |job| {
            const second = @divFloor(now, 1000);
            if (second != self.last_second) {
                self.last_second = second;
                changed = true;
            }
            if (now >= job.expires_at_ms) {
                self.clearGrantWithoutRevoke();
                self.notice = "Pairing code expired.";
                changed = true;
            } else if (page_visible and self.pending == null and self.pref_path_len > 0 and now - self.last_refresh_ms >= QR_POLL_INTERVAL_MS) {
                self.startSilentRefresh(self.pref_path[0..self.pref_path_len], now);
            }
        }
        return changed;
    }
};

fn hasNewlyPairedDevice(
    had_baseline: bool,
    before: []const access.DeviceRecord,
    after: []const access.DeviceRecord,
    grant_created_at_ms: i64,
) bool {
    for (after) |dev| {
        if (dev.revoked_at_ms != null) continue;
        if (had_baseline) {
            if (!containsDevice(before, dev.device_id)) return true;
        } else {
            // Without a prior loaded list, never treat pre-existing devices as
            // newly paired: require a device created at or after this code.
            if (grant_created_at_ms > 0 and dev.created_at_ms >= grant_created_at_ms - 5_000) return true;
        }
    }
    return false;
}

fn containsDevice(devices: []const access.DeviceRecord, id: []const u8) bool {
    for (devices) |dev| if (std.mem.eql(u8, dev.device_id, id)) return true;
    return false;
}

fn deviceListsEqual(a: []const access.DeviceRecord, b: []const access.DeviceRecord) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x.device_id, y.device_id) or
            !std.mem.eql(u8, x.label, y.label) or
            x.revoked_at_ms != y.revoked_at_ms or
            x.last_used_at_ms != y.last_used_at_ms) return false;
    }
    return true;
}

pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    pref_path: []const u8,
    operation: Operation,
    preset: access.PairingPreset = .full,
    host: []const u8,
    device_id: ?[]const u8,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    failed: bool = false,
    revoked: bool = false,
    devices: []const access.DeviceRecord = &.{},
    device_response: ?headless.protocol.ParsedResponse = null,
    grant_id: ?[]u8 = null,
    link: ?[]u8 = null,
    qr: ?headless.qr.QrCode = null,
    expires_at_ms: i64 = 0,

    fn create(pref_path: []const u8, operation: Operation, host: []const u8, device_id: ?[]const u8, preset: access.PairingPreset) !*Job {
        const job = try allocator.create(Job);
        job.* = .{ .arena = .init(allocator), .pref_path = "", .operation = operation, .host = "", .device_id = null };
        job.preset = preset;
        errdefer job.destroy();
        const a = job.arena.allocator();
        job.pref_path = try a.dupe(u8, pref_path);
        job.host = try a.dupe(u8, host);
        if (device_id) |id| job.device_id = try a.dupe(u8, id);
        job.thread = try std.Thread.spawn(.{}, worker, .{job});
        return job;
    }

    fn destroy(self: *Job) void {
        if (self.link) |link| std.crypto.secureZero(u8, link);
        if (self.qr) |*qr| qr.wipe();
        if (self.device_response) |*response| response.deinit();
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn worker(self: *Job) void {
        self.run() catch {
            self.failed = true;
        };
        self.done.store(true, .release);
        loop_wakeup.notify();
    }

    fn run(self: *Job) !void {
        const a = self.arena.allocator();
        var transport: daemon.HeadlessTransport = .{ .allocator = a, .pref_path = self.pref_path };
        var client = daemon.headlessClient(a, &transport);
        try self.runClient(&client);
    }

    fn runClient(self: *Job, client: *headless.Client) !void {
        const a = self.arena.allocator();
        if (self.operation == .create) {
            // Omit scopes entirely: the daemon resolves the default preset (.full).
            var response = try client.call(access.METHOD_DAEMON_PAIRING_GRANT_CREATE, .{
                .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
                .preset = self.preset,
            });
            defer response.deinit();
            const value = response.response.result orelse return error.DaemonRequestFailed;
            // Wipe the parser's secret copy too, including on validation failure.
            defer if (value == .object) {
                if (value.object.get("pairing_token")) |token| {
                    if (token == .string) std.crypto.secureZero(u8, @constCast(token.string));
                }
            };
            const grant = try std.json.parseFromValueLeaky(access.PairingGrantCreateResult, a, value, .{ .ignore_unknown_fields = true });
            defer std.crypto.secureZero(u8, @constCast(grant.pairing_token.reveal()));
            if (grant.access_protocol_version != access.ACCESS_PROTOCOL_VERSION or grant.expires_at_ms <= clock.unixTimestampMs()) return error.InvalidGrant;
            try access.validateGrantId(grant.grant_id);
            try access.validateSecret(grant.pairing_token.reveal());
            self.grant_id = try a.dupe(u8, grant.grant_id);
            self.link = try appLinkAlloc(a, self.host, grant.grant_id, grant.pairing_token.reveal());
            self.qr = try headless.qr.encodeBytes(self.link.?, .{ .ecc = .medium, .max_version = 30 });
            self.expires_at_ms = grant.expires_at_ms;
            return;
        }
        if (self.operation == .revoke) {
            var response = try client.call(access.METHOD_DEVICE_REVOKE, access.DeviceRevokeRequest{
                .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
                .device_id = self.device_id.?,
            });
            defer response.deinit();
            const result = try client.decodeDeviceRevoke(&response);
            if (!result.revoked) return error.RevokeFailed;
            self.revoked = true;
        }
        var response = try client.call(access.METHOD_DEVICE_LIST, access.DeviceListRequest{ .access_protocol_version = access.ACCESS_PROTOCOL_VERSION });
        errdefer response.deinit();
        self.devices = (try client.decodeDeviceList(&response)).devices;
        self.device_response = response;
    }
};

fn validateHost(host: []const u8) !void {
    for (host) |byte| if (byte <= 32 or byte == 127) return error.InvalidHost;
    const uri = std.Uri.parse(host) catch return error.InvalidHost;
    if (!std.mem.eql(u8, uri.scheme, "https") or uri.host == null or uri.host.?.isEmpty() or
        uri.user != null or uri.password != null or !uri.path.isEmpty() or uri.query != null or uri.fragment != null) return error.InvalidHost;
}

fn appLinkAlloc(a: std.mem.Allocator, host: []const u8, grant: []const u8, code: []const u8) ![]u8 {
    try validateHost(host);
    var encoded: std.Io.Writer.Allocating = .init(a);
    defer encoded.deinit();
    for (host) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~') {
            try encoded.writer.writeByte(byte);
        } else {
            const hex = "0123456789ABCDEF";
            try encoded.writer.writeAll(&.{ '%', hex[byte >> 4], hex[byte & 15] });
        }
    }
    return std.fmt.allocPrint(a, "https://verdeai.dev/pair?host={s}&grant_id={s}#code={s}", .{ encoded.written(), grant, code });
}

test "phone pairing encodes HTTPS origin and keeps code fragment-only" {
    const link = try appLinkAlloc(std.testing.allocator, "https://host.ts.net:8443", "grant", "secret");
    defer std.testing.allocator.free(link);
    try std.testing.expectEqualStrings("https://verdeai.dev/pair?host=https%3A%2F%2Fhost.ts.net%3A8443&grant_id=grant#code=secret", link);
    for ([_][]const u8{ "http://host", "https://u:p@host", "https://host/path", "https://host?code=x", "https://host/#code=x" }) |bad|
        try std.testing.expectError(error.InvalidHost, validateHost(bad));
}

test "phone pairing waits for a verified Ready origin and clears QR when connection drops" {
    var state: State = .{};
    defer state.deinit();
    state.openForPairing("/tmp/nonexistent-verde-test");
    try std.testing.expect(state.opened);
    try std.testing.expect(state.awaiting_ready);
    try std.testing.expect(state.activeHost() == null);
    try std.testing.expect(!state.useRemoteAccess(null));
    try std.testing.expect(state.pending == null);

    // Once Remote connection becomes Ready, useRemoteAccess accepts the origin
    // and starts creating the grant.
    try std.testing.expect(state.useRemoteAccess("https://box.ts.net:8443"));
    try std.testing.expect(!state.awaiting_ready);
    try std.testing.expectEqualStrings("https://box.ts.net:8443", state.activeHost().?);
    if (state.pending) |job| {
        while (!job.done.load(.acquire)) clock.sleepMillis(2);
        _ = state.poll(clock.unixTimestampMs(), true);
    }
    // Dropping the Remote connection clears the cached origin.
    try std.testing.expect(state.useRemoteAccess(null));
    try std.testing.expect(state.activeHost() == null);
}

test "pair intent is remembered while Remote connection is Not working and forgotten on close or switch off" {
    var state: State = .{};
    defer state.deinit();
    state.openForPairing("/tmp/nonexistent-verde-test");
    try std.testing.expect(state.opened);
    try std.testing.expect(state.awaiting_ready);

    // Repeated null origins while Remote connection is Not working keep the
    // remembered pair intent intact without creating a grant early.
    try std.testing.expect(!state.useRemoteAccess(null));
    try std.testing.expect(state.opened);
    try std.testing.expect(state.awaiting_ready);
    try std.testing.expect(state.pending == null);

    // Closing the page (or turning the switch off) forgets the pair intent, so
    // a later Ready origin does not spontaneously open or mint a QR code.
    state.close();
    try std.testing.expect(!state.opened);
    try std.testing.expect(!state.awaiting_ready);
    try std.testing.expect(state.useRemoteAccess("https://box.ts.net"));
    try std.testing.expect(state.pending == null);
    try std.testing.expect(!state.opened);
}

test "silent refresh updates paired devices and closes the QR code once a new phone pairs" {
    var state: State = .{};
    defer state.deinit();
    state.opened = true;
    const grant_job = try fixtureJob(.create);
    grant_job.expires_at_ms = 500_000;
    state.grant = grant_job;
    state.grant_created_at_ms = 100_000;

    // A silent refresh completes with one newly paired phone.
    const refresh_job = try fixtureJob(.refresh);
    const devs = try refresh_job.arena.allocator().alloc(access.DeviceRecord, 1);
    devs[0] = .{
        .device_id = "dev-phone-1",
        .label = "Anna's iPhone",
        .created_at_ms = 101_000,
        .last_used_at_ms = 101_000,
        .revoked_at_ms = null,
        .preset = .full,
        .max_access_mode = null,
        .scopes = &.{},
        .source = .pair,
    };
    refresh_job.devices = devs;
    state.pending = refresh_job;

    try std.testing.expect(state.poll(102_000, true));
    try std.testing.expect(state.grant == null);
    try std.testing.expect(!state.opened);
    try std.testing.expectEqual(@as(usize, 1), state.devices().len);
    try std.testing.expectEqualStrings("Anna's iPhone", state.devices()[0].label);
    try std.testing.expectEqualStrings("Device paired.", state.notice);
}

test "setPrefPath does not panic on self-aliasing from useRemoteAccess (line 138) or poll silent refresh (line 253)" {
    var state: State = .{};
    defer state.deinit();

    // Path 1 (line 138): openForPairing + useRemoteAccess calls self.start(self.pref_path[0..len], .create, null).
    state.openForPairing("/tmp/nonexistent-verde-alias-test");
    try std.testing.expect(state.useRemoteAccess("https://box.ts.net"));
    try std.testing.expectEqualStrings("/tmp/nonexistent-verde-alias-test", state.pref_path[0..state.pref_path_len]);
    if (state.pending) |job| {
        while (!job.done.load(.acquire)) clock.sleepMillis(2);
        _ = state.poll(10_000, true);
    }

    // Path 2 (line 253): while a QR code grant is visible and QR_POLL_INTERVAL_MS elapses,
    // poll calls self.startSilentRefresh(self.pref_path[0..len], now).
    const grant_job = try fixtureJob(.create);
    grant_job.expires_at_ms = 500_000;
    state.grant = grant_job;
    state.last_refresh_ms = 10_000;
    _ = state.poll(10_000 + QR_POLL_INTERVAL_MS, true);
    try std.testing.expect(state.pending != null);
    try std.testing.expectEqual(Operation.refresh, state.pending.?.operation);
    try std.testing.expectEqualStrings("/tmp/nonexistent-verde-alias-test", state.pref_path[0..state.pref_path_len]);
    if (state.pending) |job| {
        while (!job.done.load(.acquire)) clock.sleepMillis(2);
        _ = state.poll(10_000 + QR_POLL_INTERVAL_MS + 100, true);
    }
}

fn fixtureJob(operation: Operation) !*Job {
    const job = try allocator.create(Job);
    job.* = .{ .arena = .init(allocator), .pref_path = "", .operation = operation, .host = "", .device_id = null };
    job.done.store(true, .release);
    return job;
}

test "phone pairing local RPC grant uses default preset and builds an App Link and local QR" {
    const Fixture = struct {
        fn send(_: *anyopaque, request_json: []const u8) ![]u8 {
            var request = try headless.protocol.parseRequest(std.testing.allocator, request_json);
            defer request.deinit();
            try std.testing.expectEqualStrings(access.METHOD_DAEMON_PAIRING_GRANT_CREATE, request.request.method);
            const params = request.request.params.object;
            try std.testing.expectEqual(@as(usize, 2), params.count());
            try std.testing.expectEqualStrings("full", params.get("preset").?.string);
            try std.testing.expectEqual(@as(i64, 1), params.get("access_protocol_version").?.integer);
            try std.testing.expect(params.get("scopes") == null);
            return std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"access_protocol_version\":1,\"runtime_id\":\"" ++ &@as([32]u8, @splat('a')) ++ "\",\"instance_id\":\"" ++ &@as([32]u8, @splat('b')) ++ "\",\"grant_id\":\"" ++ &@as([32]u8, @splat('c')) ++ "\",\"pairing_token\":\"" ++ &@as([64]u8, @splat('d')) ++ "\",\"expires_at_ms\":{d},\"scopes\":[\"runtime:read\"]}}}}", .{clock.unixTimestampMs() + 60000});
        }
    };
    const job = try fixtureJob(.create);
    defer job.destroy();
    job.host = "https://fixture.ts.net";
    var dummy: u8 = 0;
    var client = headless.Client.init(allocator, &dummy, Fixture.send);
    try job.runClient(&client);
    try std.testing.expect(std.mem.startsWith(u8, job.link.?, "https://verdeai.dev/pair?host=https%3A%2F%2Ffixture.ts.net&grant_id="));
    try std.testing.expect(std.mem.endsWith(u8, job.link.?, "#code=" ++ &@as([64]u8, @splat('d'))));
    try std.testing.expectEqualStrings(&@as([32]u8, @splat('c')), job.grant_id.?);
    try std.testing.expect(job.qr != null and job.qr.?.size > 0);
}

test "closing pairing panel or turning Remote connection off revokes the shown pairing grant" {
    const Recorder = struct {
        revoked: [4][64]u8 = undefined,
        lens: [4]usize = @splat(0),
        count: usize = 0,
        fn revoke(ctx: ?*anyopaque, _: []const u8, grant_id: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.count < self.revoked.len) {
                const n = @min(grant_id.len, self.revoked[self.count].len);
                @memcpy(self.revoked[self.count][0..n], grant_id[0..n]);
                self.lens[self.count] = n;
                self.count += 1;
            }
        }
    };
    var rec: Recorder = .{};
    var state: State = .{ .revoke_grant_ctx = &rec, .revoke_grant_fn = Recorder.revoke };
    defer state.deinit();
    state.setPrefPath("/tmp/nonexistent-verde-test");

    // 1. Closing the pairing panel revokes the shown code.
    const g1 = try fixtureJob(.create);
    g1.grant_id = try g1.arena.allocator().dupe(u8, "grant-close-0001");
    g1.expires_at_ms = 500_000;
    state.opened = true;
    state.grant = g1;
    state.close();
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expectEqualStrings("grant-close-0001", rec.revoked[0][0..rec.lens[0]]);

    // 2. Turning Remote connection off (null origin) revokes the shown code.
    const g2 = try fixtureJob(.create);
    g2.grant_id = try g2.arena.allocator().dupe(u8, "grant-off-0002");
    g2.expires_at_ms = 500_000;
    state.opened = true;
    state.grant = g2;
    @memcpy(state.remote_host[0.."https://box.ts.net".len], "https://box.ts.net");
    state.remote_host_len = "https://box.ts.net".len;
    try std.testing.expect(state.useRemoteAccessState(null, null));
    try std.testing.expectEqual(@as(usize, 2), rec.count);
    try std.testing.expectEqualStrings("grant-off-0002", rec.revoked[1][0..rec.lens[1]]);

    // 3. One missed background check (ready_origin == null, keep_grant_origin != null) does NOT revoke or hide the code!
    const g3 = try fixtureJob(.create);
    g3.grant_id = try g3.arena.allocator().dupe(u8, "grant-keep-0003");
    g3.expires_at_ms = 500_000;
    state.opened = true;
    state.grant = g3;
    @memcpy(state.remote_host[0.."https://box.ts.net".len], "https://box.ts.net");
    state.remote_host_len = "https://box.ts.net".len;
    try std.testing.expect(!state.useRemoteAccessState(null, "https://box.ts.net"));
    try std.testing.expect(state.grant != null);
    try std.testing.expectEqual(@as(usize, 2), rec.count);
}

test "silent refresh does not falsely claim Device paired when initial device list never loaded" {
    var state: State = .{};
    defer state.deinit();
    state.opened = true;
    // Notice devices_result == null (initial .list never completed).
    const grant_job = try fixtureJob(.create);
    grant_job.expires_at_ms = 900_000;
    state.grant = grant_job;
    state.grant_created_at_ms = 500_000;

    // Silent refresh returns an OLD device paired long before this QR code.
    const refresh_old = try fixtureJob(.refresh);
    const old_devs = try refresh_old.arena.allocator().alloc(access.DeviceRecord, 1);
    old_devs[0] = .{
        .device_id = "dev-old-phone",
        .label = "Old Phone",
        .created_at_ms = 10_000,
        .last_used_at_ms = 10_000,
        .revoked_at_ms = null,
        .preset = .full,
        .max_access_mode = null,
        .scopes = &.{},
        .source = .pair,
    };
    refresh_old.devices = old_devs;
    state.pending = refresh_old;

    _ = state.poll(502_000, true);
    // QR code MUST stay open and NOT say "Device paired."!
    try std.testing.expect(state.grant != null);
    try std.testing.expect(state.opened);
    try std.testing.expect(!std.mem.eql(u8, state.notice, "Device paired."));
    try std.testing.expectEqual(@as(usize, 1), state.devices().len);

    // Only when a genuinely new device appears does it close the QR and say "Device paired.".
    const refresh_new = try fixtureJob(.refresh);
    const new_devs = try refresh_new.arena.allocator().alloc(access.DeviceRecord, 2);
    new_devs[0] = old_devs[0];
    new_devs[1] = .{
        .device_id = "dev-new-phone",
        .label = "New Phone",
        .created_at_ms = 503_000,
        .last_used_at_ms = 503_000,
        .revoked_at_ms = null,
        .preset = .full,
        .max_access_mode = null,
        .scopes = &.{},
        .source = .pair,
    };
    refresh_new.devices = new_devs;
    state.pending = refresh_new;

    try std.testing.expect(state.poll(504_000, true));
    try std.testing.expect(state.grant == null);
    try std.testing.expect(!state.opened);
    try std.testing.expectEqualStrings("Device paired.", state.notice);
}
