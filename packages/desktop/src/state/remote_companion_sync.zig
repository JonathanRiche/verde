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
/// Re-read cadence for the remote companion transcript on screen. The host
/// streams nothing to this client, so new turns (from mobile, routines, crew
/// notifications, or this desktop) appear by re-reading its newest page.
pub const ACTIVE_CHAT_REFRESH_MS: i64 = 3_000;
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
    slots: [MAX_ISOLATED_DRAFTS]DraftEntry = @as([MAX_ISOLATED_DRAFTS]DraftEntry, @splat(.{})),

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
    tool_call_id: roster_mod.Text(96) = .{},
    tool_call_kind: roster_mod.Text(32) = .{},
    tool_call_status: roster_mod.Text(32) = .{},
};

pub const MAX_REMOTE_MESSAGES: usize = 64;
pub const MAX_REMOTE_PROVIDERS: usize = 8;
pub const MAX_REMOTE_MODELS: usize = 32;

pub const RemoteProviderOption = struct {
    id: roster_mod.Text(32) = .{},
    label: roster_mod.Text(48) = .{},
    ready: bool = true,
};

pub const RemoteModelOption = struct {
    provider: roster_mod.Text(32) = .{},
    id: roster_mod.Text(96) = .{},
    label: roster_mod.Text(96) = .{},
};

/// Provider/model choices bound strictly to the currently selected remote Home machine.
pub const RemoteCreateCatalog = struct {
    host_id: roster_mod.Text(64) = .{},
    providers: [MAX_REMOTE_PROVIDERS]RemoteProviderOption = @as([MAX_REMOTE_PROVIDERS]RemoteProviderOption, @splat(.{})),
    provider_count: usize = 0,
    models: [MAX_REMOTE_MODELS]RemoteModelOption = @as([MAX_REMOTE_MODELS]RemoteModelOption, @splat(.{})),
    model_count: usize = 0,
    loading: bool = false,
    loaded: bool = false,
    error_message: roster_mod.Text(160) = .{},
    in_flight_providers: ?runtime_service_mod.RpcTicket = null,
    in_flight_models: ?runtime_service_mod.RpcTicket = null,

    pub fn resetFor(self: *RemoteCreateCatalog, host_id: []const u8) void {
        self.* = .{};
        self.host_id.set(host_id);
        self.loading = host_id.len > 0;
    }

    pub fn providerSlice(self: *const RemoteCreateCatalog) []const RemoteProviderOption {
        return self.providers[0..self.provider_count];
    }

    pub fn modelsForProvider(self: *const RemoteCreateCatalog, provider_id: []const u8, out: *[MAX_REMOTE_MODELS]RemoteModelOption) usize {
        var count: usize = 0;
        for (self.models[0..self.model_count]) |m| {
            if (m.provider.isEmpty() or m.provider.eql(provider_id)) {
                out[count] = m;
                count += 1;
            }
        }
        return count;
    }
};

pub const RemoteCreateOutcome = struct {
    finished: bool = false,
    succeeded: bool = false,
    host_id: roster_mod.Text(64) = .{},
    created_id: roster_mod.Text(64) = .{},
    error_message: roster_mod.Text(160) = .{},
};

pub const RemoteCreateRequest = struct {
    name: []const u8,
    look: []const u8,
    shape: []const u8,
    color: []const u8,
    autonomy: []const u8,
    provider: []const u8,
    model: []const u8,
    effort: []const u8 = "",
    speed: []const u8 = "",
};

const RemoteCreateJob = struct {
    host_id: roster_mod.Text(64) = .{},
    in_flight: ?runtime_service_mod.RpcTicket = null,
    outcome: RemoteCreateOutcome = .{},
};

pub const RemoteChatView = struct {
    host_id: roster_mod.Text(64) = .{},
    companion_id: roster_mod.Text(64) = .{},
    workspace_id: roster_mod.Ref = .{},
    thread_id: roster_mod.Ref = .{},
    messages: [MAX_REMOTE_MESSAGES]RemoteMessage = @as([MAX_REMOTE_MESSAGES]RemoteMessage, @splat(.{})),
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

trackers: [MAX_REMOTE_PROFILES]ProfileTracker = @as([MAX_REMOTE_PROFILES]ProfileTracker, @splat(.{})),
tracker_count: usize = 0,
drafts: DraftStore = .{},
active_remote_chat: RemoteChatView = .{},
/// Bumped whenever `active_remote_chat` changes, so the panel rebuilds its
/// frame only when the remote transcript or its status actually moved.
active_chat_revision: u64 = 0,
create_catalog: RemoteCreateCatalog = .{},
create_job: RemoteCreateJob = .{},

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

    // 2. Collect active remote companion chat reads/sends/mutations and create catalog/create RPCs.
    if (self.pollActiveRemoteChat(allocator, service, now_ms)) {
        self.active_chat_revision +%= 1;
        changed = true;
    }
    if (self.pollRemoteCreateCatalog(allocator, service)) changed = true;
    if (self.pollRemoteCreateJob(allocator, service, roster)) changed = true;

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
                self.active_chat_revision +%= 1;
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
    self.active_chat_revision +%= 1;
    if (!entry.host_online) {
        self.active_remote_chat.loading = false;
        self.active_remote_chat.error_message.set("This companion's home device is offline.");
        return true;
    }
    self.active_remote_chat.error_message.set("");
    if (self.beginActiveRead(service, now_ms)) self.active_remote_chat.loading = self.active_remote_chat.message_count == 0;
    return true;
}

/// Re-reads the open remote companion's newest transcript page on the
/// `ACTIVE_CHAT_REFRESH_MS` cadence (immediately after a send settles), so
/// turns the host commits keep appearing without reopening the companion.
/// The caller passes the companion on screen; a different one is ignored.
pub fn refreshActiveRemoteChat(
    self: *Self,
    service: *runtime_service_mod,
    entry: *const roster_mod.Companion,
    now_ms: i64,
) bool {
    if (!entry.is_remote or !entry.host_online) return false;
    if (!self.active_remote_chat.matches(entry.profile_id.slice(), entry.id.slice())) return false;
    if (!activeReadDue(&self.active_remote_chat, now_ms)) return false;
    return self.beginActiveRead(service, now_ms);
}

fn activeReadDue(chat: *const RemoteChatView, now_ms: i64) bool {
    if (chat.in_flight_read != null or chat.in_flight_send != null) return false;
    return chat.last_read_ms == 0 or now_ms - chat.last_read_ms >= ACTIVE_CHAT_REFRESH_MS;
}

fn beginActiveRead(self: *Self, service: *runtime_service_mod, now_ms: i64) bool {
    const chat = &self.active_remote_chat;
    if (chat.in_flight_read != null or chat.thread_id.isEmpty() or chat.host_id.isEmpty()) return false;
    const ws = if (chat.workspace_id.isEmpty()) roster_mod.HOME_WORKSPACE_ID else chat.workspace_id.slice();
    const ticket = service.beginRpc(chat.host_id.slice(), "chat.message.list", .{
        .workspace_id = ws,
        .local_thread_id = chat.thread_id.slice(),
        .limit = @as(u32, MAX_REMOTE_MESSAGES),
    }) catch return false;
    chat.in_flight_read = ticket;
    chat.last_read_ms = now_ms;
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
        self.active_chat_revision +%= 1;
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
        self.active_chat_revision +%= 1;
        return false;
    };
    self.active_remote_chat.in_flight_send = ticket;
    self.active_remote_chat.sending = true;
    self.active_remote_chat.error_message.set("");
    self.active_chat_revision +%= 1;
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

/// Fetches provider & model choices strictly from the selected remote Home daemon.
pub fn fetchCreateCatalog(
    self: *Self,
    service: *runtime_service_mod,
    profile_id: []const u8,
) void {
    self.create_catalog.resetFor(profile_id);
    if (profile_id.len == 0) return;
    if (service.beginRpc(profile_id, "providers.status", .{})) |ticket| {
        self.create_catalog.in_flight_providers = ticket;
    } else |_| {}
    if (service.beginRpc(profile_id, "provider.models.list", .{})) |ticket| {
        self.create_catalog.in_flight_models = ticket;
    } else |_| {}
    if (self.create_catalog.in_flight_providers == null and self.create_catalog.in_flight_models == null) {
        self.create_catalog.loading = false;
        self.create_catalog.error_message.set("Unable to reach selected home machine for provider options.");
    }
}

/// Starts `companion.create` strictly on `profile_id` (never falls back to the local daemon).
pub fn beginCreateCompanion(
    self: *Self,
    service: *runtime_service_mod,
    profile_id: []const u8,
    req: RemoteCreateRequest,
) bool {
    self.create_job = .{};
    self.create_job.host_id.set(profile_id);
    const ticket = service.beginRpc(profile_id, "companion.create", .{
        .name = req.name,
        .look = req.look,
        .shape = req.shape,
        .color = req.color,
        .autonomy = req.autonomy,
        .provider = req.provider,
        .model = req.model,
        .effort = req.effort,
        .speed = req.speed,
    }) catch {
        return false;
    };
    self.create_job.in_flight = ticket;
    return true;
}

/// Consumes a completed remote `companion.create` outcome once.
pub fn takeCreateOutcome(self: *Self) ?RemoteCreateOutcome {
    if (!self.create_job.outcome.finished) return null;
    const out = self.create_job.outcome;
    self.create_job.outcome = .{};
    return out;
}

fn pollRemoteCreateCatalog(
    self: *Self,
    allocator: std.mem.Allocator,
    service: *runtime_service_mod,
) bool {
    var changed = false;
    if (self.create_catalog.in_flight_providers) |ticket| {
        if (service.takeRpcResult(ticket) catch null) |res_const| {
            var res = res_const;
            defer res.deinit();
            self.create_catalog.in_flight_providers = null;
            switch (res) {
                .response => |resp| self.applyProvidersStatusJson(allocator, resp.json),
                .failed, .canceled => self.create_catalog.error_message.set("Failed to load providers from selected home machine."),
            }
            changed = true;
        }
    }
    if (self.create_catalog.in_flight_models) |ticket| {
        if (service.takeRpcResult(ticket) catch null) |res_const| {
            var res = res_const;
            defer res.deinit();
            self.create_catalog.in_flight_models = null;
            switch (res) {
                .response => |resp| self.applyProviderModelsJson(allocator, resp.json),
                .failed, .canceled => {},
            }
            changed = true;
        }
    }
    if (changed and self.create_catalog.in_flight_providers == null and self.create_catalog.in_flight_models == null) {
        self.create_catalog.loading = false;
        self.create_catalog.loaded = true;
    }
    return changed;
}

fn pollRemoteCreateJob(
    self: *Self,
    allocator: std.mem.Allocator,
    service: *runtime_service_mod,
    roster: *roster_mod,
) bool {
    const ticket = self.create_job.in_flight orelse return false;
    const res_const = (service.takeRpcResult(ticket) catch null) orelse return false;
    var res = res_const;
    defer res.deinit();
    self.create_job.in_flight = null;
    var out: RemoteCreateOutcome = .{ .finished = true };
    out.host_id = self.create_job.host_id;
    switch (res) {
        .response => |resp| {
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.json, .{}) catch {
                out.error_message.set("Selected home machine returned an unreadable create response.");
                self.create_job.outcome = out;
                return true;
            };
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get("error")) |err_val| {
                    if (err_val == .object) {
                        if (err_val.object.get("message")) |m| if (m == .string and m.string.len > 0) {
                            out.error_message.set(m.string);
                        };
                    }
                    if (out.error_message.isEmpty()) out.error_message.set("Selected home machine refused to create companion.");
                    self.create_job.outcome = out;
                    return true;
                }
                if (parsed.value.object.get("result")) |val| {
                    if (val == .object) {
                        const result_json = std.json.Stringify.valueAlloc(allocator, val, .{}) catch {
                            out.error_message.set("Could not decode created companion.");
                            self.create_job.outcome = out;
                            return true;
                        };
                        defer allocator.free(result_json);
                        if (roster.applyRemoteCreatedCompanion(allocator, self.create_job.host_id.slice(), result_json)) |created_id| {
                            out.succeeded = true;
                            out.created_id.set(created_id);
                        } else {
                            out.succeeded = true;
                        }
                        if (self.findTracker(self.create_job.host_id.slice())) |t| t.last_list_ms = 0;
                        self.create_job.outcome = out;
                        return true;
                    }
                }
            }
            out.error_message.set("Selected home machine returned an empty create response.");
        },
        .failed => {
            out.error_message.set("Selected home machine is unreachable.");
        },
        .canceled => {
            out.error_message.set("Connection to selected home machine was lost.");
        },
    }
    self.create_job.outcome = out;
    return true;
}

pub fn applyProvidersStatusJson(self: *Self, allocator: std.mem.Allocator, raw_json: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const root = parsed.value.object.get("result") orelse parsed.value;
    if (root != .object) return;
    const items = root.object.get("providers") orelse return;
    if (items != .array) return;
    self.create_catalog.provider_count = 0;
    for (items.array.items) |item| {
        if (self.create_catalog.provider_count >= MAX_REMOTE_PROVIDERS) break;
        if (item != .object) continue;
        const id_val = item.object.get("id") orelse item.object.get("provider") orelse continue;
        if (id_val != .string or id_val.string.len == 0) continue;
        var ready = true;
        if (item.object.get("available")) |a| if (a == .bool) {
            ready = a.bool;
        };
        if (item.object.get("ready")) |r| if (r == .bool) {
            ready = r.bool;
        };
        if (!ready) continue;
        var opt: RemoteProviderOption = .{ .ready = true };
        opt.id.set(id_val.string);
        if (item.object.get("label")) |l| if (l == .string and l.string.len > 0) opt.label.set(l.string);
        if (opt.label.isEmpty()) opt.label.set(id_val.string);
        self.create_catalog.providers[self.create_catalog.provider_count] = opt;
        self.create_catalog.provider_count += 1;
    }
}

pub fn applyProviderModelsJson(self: *Self, allocator: std.mem.Allocator, raw_json: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const root = parsed.value.object.get("result") orelse parsed.value;
    if (root != .object) return;
    const items = root.object.get("models") orelse return;
    if (items != .array) return;
    self.create_catalog.model_count = 0;
    for (items.array.items) |item| {
        if (self.create_catalog.model_count >= MAX_REMOTE_MODELS) break;
        if (item != .object) continue;
        const id_val = item.object.get("id") orelse item.object.get("model") orelse continue;
        if (id_val != .string or id_val.string.len == 0) continue;
        var opt: RemoteModelOption = .{};
        opt.id.set(id_val.string);
        if (item.object.get("provider")) |p| if (p == .string) opt.provider.set(p.string);
        if (item.object.get("label")) |l| if (l == .string and l.string.len > 0) opt.label.set(l.string);
        if (opt.label.isEmpty()) opt.label.set(id_val.string);
        self.create_catalog.models[self.create_catalog.model_count] = opt;
        self.create_catalog.model_count += 1;
        // Also ensure provider is listed if providers.status wasn't populated yet.
        if (!opt.provider.isEmpty() and self.create_catalog.provider_count < MAX_REMOTE_PROVIDERS) {
            var known = false;
            for (self.create_catalog.providers[0..self.create_catalog.provider_count]) |*p| {
                if (p.id.eql(opt.provider.slice())) {
                    known = true;
                    break;
                }
            }
            if (!known) {
                var p_opt: RemoteProviderOption = .{ .ready = true };
                p_opt.id = opt.provider;
                p_opt.label.set(opt.provider.slice());
                self.create_catalog.providers[self.create_catalog.provider_count] = p_opt;
                self.create_catalog.provider_count += 1;
            }
        }
    }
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
        if (item.object.get("tool_call_id")) |v| if (v == .string) out.tool_call_id.set(v.string);
        if (item.object.get("tool_call_kind")) |v| if (v == .string) out.tool_call_kind.set(v.string);
        if (item.object.get("tool_call_status")) |v| if (v == .string) out.tool_call_status.set(v.string);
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

test "the open remote companion transcript re-reads on its cadence and right after a send" {
    var chat: RemoteChatView = .{};
    chat.resetFor("prof-lightning", "cmp_j", "verde-companions", "th-lightning");
    // Never read yet (or a send just settled): read now.
    try std.testing.expect(activeReadDue(&chat, 1_000));
    chat.last_read_ms = 1_000;
    try std.testing.expect(!activeReadDue(&chat, 1_000 + ACTIVE_CHAT_REFRESH_MS - 1));
    try std.testing.expect(activeReadDue(&chat, 1_000 + ACTIVE_CHAT_REFRESH_MS));
    // Never stacks a read on an in-flight read or send.
    chat.in_flight_send = .{ .id = 1 };
    try std.testing.expect(!activeReadDue(&chat, 1_000 + ACTIVE_CHAT_REFRESH_MS));
    chat.in_flight_send = null;
    chat.in_flight_read = .{ .id = 2 };
    try std.testing.expect(!activeReadDue(&chat, 1_000 + ACTIVE_CHAT_REFRESH_MS));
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
