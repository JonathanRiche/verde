//! Live companion roster synchronization and authoritative remote-host chat
//! dispatch across all connected Verde daemons managed by `RuntimeService`.
//!
//! Pure state/transport glue: uses only `RuntimeService` (with its pinned
//! `runtime_id`/`instance_id` and `rpc.target.v1` routing) and
//! `companion_roster`. Never copies remote companion data into local daemon
//! storage, and never falls back to the local daemon when a remote host is
//! offline or revoked.

const Self = @This();

const std = @import("std");
const roster_mod = @import("companion_roster.zig");
const runtime_service_mod = @import("../runtime/service.zig");

const log = std.log.scoped(.remote_companion_sync);

pub const REFRESH_INTERVAL_MS: i64 = 10_000;
pub const BUSY_RETRY_MS: i64 = 350;
pub const MAX_REMOTE_PROFILES: usize = roster_mod.MAX_REMOTE_HOSTS;
pub const MAX_ISOLATED_DRAFTS: usize = roster_mod.MAX_UNIFIED_COMPANIONS;
pub const MAX_DRAFT_BYTES: usize = 8192;

const ProfileTracker = struct {
    profile_id: roster_mod.Text(64) = .{},
    runtime_id: roster_mod.Text(64) = .{},
    instance_id: roster_mod.Text(64) = .{},
    label: roster_mod.Text(roster_mod.NAME_CAPACITY) = .{},
    was_ready: bool = false,
    in_flight: ?runtime_service_mod.RpcTicket = null,
    last_list_ms: i64 = 0,
    next_retry_ms: i64 = 0,
    seen_this_tick: bool = false,
};

pub const DraftEntry = struct {
    host_id: roster_mod.Text(64) = .{},
    companion_id: roster_mod.Text(64) = .{},
    bytes: [MAX_DRAFT_BYTES]u8 = undefined,
    len: usize = 0,
    occupied: bool = false,

    pub fn text(self: *const DraftEntry) []const u8 {
        return self.bytes[0..@min(self.len, MAX_DRAFT_BYTES)];
    }

    pub fn setText(self: *DraftEntry, value: []const u8) void {
        const clipped = value[0..@min(value.len, MAX_DRAFT_BYTES)];
        @memcpy(self.bytes[0..clipped.len], clipped);
        self.len = clipped.len;
    }
};

/// Isolated per-(host_id, companion_id) draft store so switching between
/// identically named companions across hosts (or on the same host) never leaks
/// or discards unsent text.
pub const DraftStore = struct {
    slots: [MAX_ISOLATED_DRAFTS]DraftEntry = [_]DraftEntry{.{}} ** MAX_ISOLATED_DRAFTS,

    pub fn save(self: *DraftStore, host_id: []const u8, companion_id: []const u8, value: []const u8) void {
        if (host_id.len == 0 or companion_id.len == 0) return;
        for (&self.slots) |*slot| {
            if (slot.occupied and slot.host_id.eql(host_id) and slot.companion_id.eql(companion_id)) {
                if (value.len == 0) {
                    slot.occupied = false;
                    slot.len = 0;
                } else {
                    slot.setText(value);
                }
                return;
            }
        }
        if (value.len == 0) return;
        for (&self.slots) |*slot| {
            if (!slot.occupied) {
                slot.occupied = true;
                slot.host_id.set(host_id);
                slot.companion_id.set(companion_id);
                slot.setText(value);
                return;
            }
        }
        // Evict slot 0 if completely full.
        self.slots[0].occupied = true;
        self.slots[0].host_id.set(host_id);
        self.slots[0].companion_id.set(companion_id);
        self.slots[0].setText(value);
    }

    pub fn load(self: *const DraftStore, host_id: []const u8, companion_id: []const u8) []const u8 {
        if (host_id.len == 0 or companion_id.len == 0) return "";
        for (&self.slots) |*slot| {
            if (slot.occupied and slot.host_id.eql(host_id) and slot.companion_id.eql(companion_id)) {
                return slot.text();
            }
        }
        return "";
    }

    pub fn purgeHost(self: *DraftStore, host_id: []const u8) void {
        for (&self.slots) |*slot| {
            if (slot.occupied and slot.host_id.eql(host_id)) {
                slot.occupied = false;
                slot.len = 0;
            }
        }
    }
};

pub const RemoteMessage = struct {
    role: roster_mod.Text(16) = .{},
    author: roster_mod.Text(roster_mod.NAME_CAPACITY) = .{},
    body: roster_mod.Text(1024) = .{},
};

pub const MAX_REMOTE_MESSAGES: usize = 64;

pub const RemoteChatView = struct {
    host_id: roster_mod.Text(64) = .{},
    companion_id: roster_mod.Text(64) = .{},
    workspace_id: roster_mod.Ref = .{},
    thread_id: roster_mod.Ref = .{},
    messages: [MAX_REMOTE_MESSAGES]RemoteMessage = [_]RemoteMessage{.{}} ** MAX_REMOTE_MESSAGES,
    message_count: usize = 0,
    loading: bool = false,
    sending: bool = false,
    error_message: roster_mod.Text(160) = .{},
    in_flight_read: ?runtime_service_mod.RpcTicket = null,
    in_flight_send: ?runtime_service_mod.RpcTicket = null,
    in_flight_action: ?runtime_service_mod.RpcTicket = null,
    last_read_ms: i64 = 0,

    pub fn matches(self: *const RemoteChatView, host_id: []const u8, companion_id: []const u8) bool {
        return self.host_id.eql(host_id) and self.companion_id.eql(companion_id);
    }

    pub fn resetFor(self: *RemoteChatView, host_id: []const u8, companion_id: []const u8, workspace_id: []const u8, thread_id: []const u8) void {
        self.* = .{};
        self.host_id.set(host_id);
        self.companion_id.set(companion_id);
        self.workspace_id.set(workspace_id);
        self.thread_id.set(thread_id);
        self.loading = true;
    }
};

trackers: [MAX_REMOTE_PROFILES]ProfileTracker = [_]ProfileTracker{.{}} ** MAX_REMOTE_PROFILES,
tracker_count: usize = 0,
drafts: DraftStore = .{},
active_remote_chat: RemoteChatView = .{},

pub fn deinit(self: *Self) void {
    self.* = .{};
}

/// True when a runtime snapshot indicates revoked, unauthorized, identity-mismatched,
/// or disabled access that must immediately purge cached companions (no stale access).
pub fn isSnapshotRevoked(snap: *const runtime_service_mod.Snapshot) bool {
    if (!snap.desired_enabled) return true;
    if (snap.identity_pin_required) return true;
    if (snap.failure) |f| switch (f) {
        .authentication, .permission_denied, .identity, .missing_credential, .pairing_rejected => return true,
        else => {},
    };
    if (snap.failure_reason) |r| switch (r) {
        .device_credential_revoked,
        .permission_denied,
        .authentication_required,
        .session_authentication_required,
        .identity_changed,
        .credential_invalid,
        => return true,
        else => {},
    };
    return false;
}

/// Polls all connected remote Verde daemons via `RuntimeService`, synchronizing
/// `companion.list` into `roster` on connect, reconnect, and periodic cadence,
/// and immediately purging revoked or removed hosts. Returns true if UI state
/// changed and needs a redraw.
pub fn poll(
    self: *Self,
    allocator: std.mem.Allocator,
    service: *runtime_service_mod,
    roster: *roster_mod,
    now_ms: i64,
) bool {
    var changed = false;

    // 1. Collect any finished in-flight companion.list RPCs.
    for (self.trackers[0..self.tracker_count]) |*tracker| {
        tracker.seen_this_tick = false;
        const ticket = tracker.in_flight orelse continue;
        const maybe = service.takeRpcResult(ticket) catch |err| {
            log.debug("remote companion.list take failed for {s}: {s}", .{ tracker.profile_id.slice(), @errorName(err) });
            tracker.in_flight = null;
            tracker.next_retry_ms = now_ms + BUSY_RETRY_MS;
            continue;
        };
        var result = maybe orelse continue;
        defer result.deinit();
        tracker.in_flight = null;
        switch (result) {
            .response => |resp| {
                const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.json, .{}) catch continue;
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (parsed.value.object.get("result")) |val| {
                        if (val == .object) {
                            const json = std.json.Stringify.valueAlloc(allocator, val, .{}) catch continue;
                            defer allocator.free(json);
                            roster.applyRemoteHostList(
                                allocator,
                                tracker.profile_id.slice(),
                                tracker.runtime_id.slice(),
                                tracker.label.slice(),
                                true,
                                json,
                            ) catch |err| {
                                log.warn("ignoring unreadable remote companion.list from {s}: {s}", .{ tracker.profile_id.slice(), @errorName(err) });
                            };
                            changed = true;
                        }
                    }
                }
            },
            .failed, .canceled => {},
        }
    }

    // 2. Collect active remote companion chat reads/sends/mutations.
    if (self.pollActiveRemoteChat(allocator, service, now_ms)) changed = true;

    // 3. Reconcile snapshots from RuntimeService.
    const snapshots = service.snapshotsAlloc(allocator) catch return changed;
    defer allocator.free(snapshots);

    for (snapshots) |*snap| {
        if (isSnapshotRevoked(snap)) {
            if (self.removeTracker(snap.profile_id)) changed = true;
            roster.revokeRemoteHost(snap.profile_id);
            self.drafts.purgeHost(snap.profile_id);
            if (self.active_remote_chat.host_id.eql(snap.profile_id)) {
                self.active_remote_chat.error_message.set("Access to this device was revoked. Re-pair to continue.");
                self.active_remote_chat.loading = false;
                self.active_remote_chat.sending = false;
                changed = true;
            }
            continue;
        }

        const tracker = self.ensureTracker(snap.profile_id) orelse continue;
        tracker.seen_this_tick = true;
        tracker.label.set(if (snap.label.len > 0) snap.label else snap.profile_id);
        const rt_id = if (snap.runtime) |rt| rt.runtime_id else "";
        const inst_id = if (snap.runtime) |rt| rt.instance_id else "";
        const instance_changed = inst_id.len > 0 and !tracker.instance_id.isEmpty() and !tracker.instance_id.eql(inst_id);
        if (rt_id.len > 0) tracker.runtime_id.set(rt_id);
        if (inst_id.len > 0) tracker.instance_id.set(inst_id);

        const ready = snap.execution_ready and snap.verified_runtime_matches_pin;
        if (!ready) {
            if (tracker.was_ready) {
                tracker.was_ready = false;
                roster.setRemoteHostAvailability(snap.profile_id, false);
                changed = true;
            }
            continue;
        }

        const just_reconnected = !tracker.was_ready or instance_changed;
        if (just_reconnected) {
            tracker.was_ready = true;
            roster.setRemoteHostLoading(snap.profile_id, tracker.runtime_id.slice(), tracker.label.slice());
            roster.setRemoteHostAvailability(snap.profile_id, true);
            changed = true;
        }

        const due = just_reconnected or tracker.last_list_ms == 0 or (now_ms - tracker.last_list_ms >= REFRESH_INTERVAL_MS);
        if (due and tracker.in_flight == null and now_ms >= tracker.next_retry_ms) {
            const ticket = service.beginRpc(snap.profile_id, "companion.list", .{}) catch |err| switch (err) {
                error.RuntimeRpcBusy => {
                    tracker.next_retry_ms = now_ms + BUSY_RETRY_MS;
                    continue;
                },
                else => {
                    tracker.next_retry_ms = now_ms + REFRESH_INTERVAL_MS;
                    continue;
                },
            };
            tracker.in_flight = ticket;
            tracker.last_list_ms = now_ms;
        }
    }

    // 4. Purge any tracker whose profile was removed from RuntimeService.
    var i: usize = 0;
    while (i < self.tracker_count) {
        if (!self.trackers[i].seen_this_tick) {
            const gone_id = self.trackers[i].profile_id;
            roster.revokeRemoteHost(gone_id.slice());
            self.drafts.purgeHost(gone_id.slice());
            _ = self.removeTrackerAt(i);
            changed = true;
        } else {
            i += 1;
        }
    }

    return changed;
}

/// Begins reading the authoritative message transcript for a remote companion.
pub fn openRemoteCompanion(
    self: *Self,
    service: *runtime_service_mod,
    entry: *const roster_mod.Companion,
    now_ms: i64,
) bool {
    if (!entry.is_remote) return false;
    const host_id = entry.profile_id.slice();
    if (host_id.len == 0) return false;
    if (!self.active_remote_chat.matches(host_id, entry.id.slice())) {
        self.active_remote_chat.resetFor(host_id, entry.id.slice(), entry.home_workspace_id.slice(), entry.thread_id.slice());
    }
    if (!entry.host_online) {
        self.active_remote_chat.loading = false;
        self.active_remote_chat.error_message.set("This companion's home device is offline.");
        return true;
    }
    self.active_remote_chat.error_message.set("");
    if (self.active_remote_chat.in_flight_read == null and !entry.thread_id.isEmpty()) {
        const ws = if (entry.home_workspace_id.isEmpty()) roster_mod.HOME_WORKSPACE_ID else entry.home_workspace_id.slice();
        if (service.beginRpc(host_id, "chat.message.list", .{
            .workspace_id = ws,
            .local_thread_id = entry.thread_id.slice(),
            .limit = @as(u32, 64),
        })) |ticket| {
            self.active_remote_chat.in_flight_read = ticket;
            self.active_remote_chat.last_read_ms = now_ms;
            self.active_remote_chat.loading = true;
        } else |_| {}
    }
    return true;
}

/// Sends a user prompt directly to the remote companion's authoritative home
/// daemon via `chat.turn.start`. Refuses offline/revoked hosts (no local fallback).
pub fn sendRemotePrompt(
    self: *Self,
    service: *runtime_service_mod,
    entry: *const roster_mod.Companion,
    prompt: []const u8,
) bool {
    if (!entry.is_remote or prompt.len == 0) return false;
    if (!entry.host_online) {
        self.active_remote_chat.error_message.set("Cannot send: this companion's home device is offline.");
        return false;
    }
    const host_id = entry.profile_id.slice();
    if (host_id.len == 0 or entry.thread_id.isEmpty()) return false;
    const ws = if (entry.home_workspace_id.isEmpty()) roster_mod.HOME_WORKSPACE_ID else entry.home_workspace_id.slice();
    const ticket = service.beginRpc(host_id, "chat.turn.start", .{
        .workspace_id = ws,
        .local_thread_id = entry.thread_id.slice(),
        .prompt = prompt,
    }) catch {
        self.active_remote_chat.error_message.set("Could not reach the companion's home device.");
        return false;
    };
    self.active_remote_chat.in_flight_send = ticket;
    self.active_remote_chat.sending = true;
    self.active_remote_chat.error_message.set("");
    self.drafts.save(entry.hostIdSlice(), entry.id.slice(), "");
    return true;
}

/// Routes a remote companion rename (`companion.update`) to its authoritative home daemon.
pub fn renameRemoteCompanion(
    self: *Self,
    service: *runtime_service_mod,
    entry: *const roster_mod.Companion,
    new_name: []const u8,
) bool {
    if (!entry.is_remote or !entry.host_online or new_name.len == 0) return false;
    const host_id = entry.profile_id.slice();
    if (host_id.len == 0) return false;
    const ticket = service.beginRpc(host_id, "companion.update", .{
        .id = entry.id.slice(),
        .name = new_name,
    }) catch return false;
    self.active_remote_chat.in_flight_action = ticket;
    return true;
}

/// Routes a remote companion delete (`companion.delete`) to its authoritative home daemon.
pub fn deleteRemoteCompanion(
    self: *Self,
    service: *runtime_service_mod,
    entry: *const roster_mod.Companion,
) bool {
    if (!entry.is_remote or !entry.host_online) return false;
    const host_id = entry.profile_id.slice();
    if (host_id.len == 0) return false;
    const ticket = service.beginRpc(host_id, "companion.delete", .{
        .id = entry.id.slice(),
    }) catch return false;
    self.active_remote_chat.in_flight_action = ticket;
    return true;
}

fn pollActiveRemoteChat(
    self: *Self,
    allocator: std.mem.Allocator,
    service: *runtime_service_mod,
    now_ms: i64,
) bool {
    var changed = false;
    if (self.active_remote_chat.in_flight_read) |ticket| {
        if (service.takeRpcResult(ticket) catch null) |res_const| {
            var res = res_const;
            defer res.deinit();
            self.active_remote_chat.in_flight_read = null;
            self.active_remote_chat.loading = false;
            switch (res) {
                .response => |resp| {
                    if (std.json.parseFromSlice(std.json.Value, allocator, resp.json, .{})) |parsed| {
                        defer parsed.deinit();
                        if (parsed.value == .object) {
                            if (parsed.value.object.get("result")) |val| {
                                self.applyRemoteMessages(val);
                            }
                        }
                    } else |_| {}
                },
                .failed, .canceled => {},
            }
            changed = true;
        }
    }
    if (self.active_remote_chat.in_flight_send) |ticket| {
        if (service.takeRpcResult(ticket) catch null) |res_const| {
            var res = res_const;
            defer res.deinit();
            self.active_remote_chat.in_flight_send = null;
            self.active_remote_chat.sending = false;
            self.active_remote_chat.last_read_ms = 0;
            // Re-read the remote host's companion list + messages shortly.
            if (self.findTracker(self.active_remote_chat.host_id.slice())) |t| t.last_list_ms = 0;
            _ = now_ms;
            changed = true;
        }
    }
    if (self.active_remote_chat.in_flight_action) |ticket| {
        if (service.takeRpcResult(ticket) catch null) |res_const| {
            var res = res_const;
            defer res.deinit();
            self.active_remote_chat.in_flight_action = null;
            if (self.findTracker(self.active_remote_chat.host_id.slice())) |t| t.last_list_ms = 0;
            changed = true;
        }
    }
    return changed;
}

fn applyRemoteMessages(self: *Self, val: std.json.Value) void {
    if (val != .object) return;
    const msgs = val.object.get("messages") orelse return;
    if (msgs != .array) return;
    self.active_remote_chat.message_count = 0;
    for (msgs.array.items) |item| {
        if (self.active_remote_chat.message_count >= MAX_REMOTE_MESSAGES) break;
        if (item != .object) continue;
        var out: RemoteMessage = .{};
        if (item.object.get("role")) |r| if (r == .string) out.role.set(r.string);
        if (item.object.get("author")) |a| if (a == .string) out.author.set(a.string);
        if (item.object.get("content")) |c| if (c == .string) out.body.set(c.string);
        if (out.body.isEmpty()) {
            if (item.object.get("body")) |b| if (b == .string) out.body.set(b.string);
        }
        self.active_remote_chat.messages[self.active_remote_chat.message_count] = out;
        self.active_remote_chat.message_count += 1;
    }
}

fn findTracker(self: *Self, profile_id: []const u8) ?*ProfileTracker {
    for (self.trackers[0..self.tracker_count]) |*t| {
        if (t.profile_id.eql(profile_id)) return t;
    }
    return null;
}

fn ensureTracker(self: *Self, profile_id: []const u8) ?*ProfileTracker {
    if (self.findTracker(profile_id)) |t| return t;
    if (self.tracker_count >= MAX_REMOTE_PROFILES) return null;
    const t = &self.trackers[self.tracker_count];
    t.* = .{};
    t.profile_id.set(profile_id);
    self.tracker_count += 1;
    return t;
}

fn removeTracker(self: *Self, profile_id: []const u8) bool {
    for (self.trackers[0..self.tracker_count], 0..) |*t, idx| {
        if (t.profile_id.eql(profile_id)) return self.removeTrackerAt(idx);
    }
    return false;
}

fn removeTrackerAt(self: *Self, idx: usize) bool {
    if (idx >= self.tracker_count) return false;
    var j = idx;
    while (j + 1 < self.tracker_count) : (j += 1) {
        self.trackers[j] = self.trackers[j + 1];
    }
    self.tracker_count -= 1;
    self.trackers[self.tracker_count] = .{};
    return true;
}

test "isolated draft store separates identically named companions across hosts and purges revoked hosts" {
    var store: DraftStore = .{};
    store.save("local", "cmp_j", "Draft for local Juniper");
    store.save("prof-lightning", "cmp_j", "Draft for Lightning Juniper");
    store.save("prof-sls", "cmp_j", "Draft for SLS Juniper");

    try std.testing.expectEqualStrings("Draft for local Juniper", store.load("local", "cmp_j"));
    try std.testing.expectEqualStrings("Draft for Lightning Juniper", store.load("prof-lightning", "cmp_j"));
    try std.testing.expectEqualStrings("Draft for SLS Juniper", store.load("prof-sls", "cmp_j"));

    // Clearing one companion's draft never affects the other hosts' drafts.
    store.save("prof-lightning", "cmp_j", "");
    try std.testing.expectEqualStrings("", store.load("prof-lightning", "cmp_j"));
    try std.testing.expectEqualStrings("Draft for local Juniper", store.load("local", "cmp_j"));
    try std.testing.expectEqualStrings("Draft for SLS Juniper", store.load("prof-sls", "cmp_j"));

    // Revoking SLS purges SLS drafts while keeping local intact.
    store.purgeHost("prof-sls");
    try std.testing.expectEqualStrings("", store.load("prof-sls", "cmp_j"));
    try std.testing.expectEqualStrings("Draft for local Juniper", store.load("local", "cmp_j"));
}
