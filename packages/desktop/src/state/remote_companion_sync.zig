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
const outbox_mod = @import("remote_companion_outbox.zig");
const change_mod = @import("remote_companion_change.zig");
const needs_mod = @import("remote_needs.zig");
const features = @import("../daemon/features.zig");
const runtime_service_mod = @import("../runtime/service.zig");
const crew_exchanges = @import("crew_exchanges.zig");
const delegation_events = @import("delegation_events.zig");
const skill_uses = @import("skill_uses.zig");

const log = std.log.scoped(.remote_companion_sync);

pub const REFRESH_INTERVAL_MS: i64 = 10_000;
/// Cadence for refreshing remote workspaces + recent agent chats per paired host.
pub const CHAT_REFRESH_INTERVAL_MS: i64 = 30_000;
/// Cadence for a host's open questions and cards, and while it has none.
pub const NEEDS_REFRESH_MS: i64 = 10_000;
pub const NEEDS_IDLE_REFRESH_MS: i64 = 30_000;
/// Re-read cadence for the remote companion transcript on screen. The host
/// streams nothing to this client, so new turns (from mobile, routines, crew
/// notifications, or this desktop) appear by re-reading its newest page.
pub const ACTIVE_CHAT_REFRESH_MS: i64 = 3_000;
pub const BUSY_RETRY_MS: i64 = 350;
pub const CATALOG_GIVE_UP_MS: i64 = 20_000;
pub const MAX_REMOTE_PROFILES: usize = roster_mod.MAX_REMOTE_HOSTS;
pub const MAX_REMOTE_WORKSPACES_PER_HOST: usize = 64;
pub const MAX_REMOTE_CHATS_PER_HOST: usize = 48;

const EmptyParams = struct {};
const PollKind = enum { none, companions, questions, needs, workspaces, threads };
const CatalogPhase = enum { idle, providers_status, all_models, opencode_models, done, failed };

const ProfileTracker = struct {
    profile_id: roster_mod.Text(64) = .{},
    runtime_id: roster_mod.Text(64) = .{},
    instance_id: roster_mod.Text(64) = .{},
    label: roster_mod.Text(roster_mod.NAME_CAPACITY) = .{},
    was_ready: bool = false,
    in_flight: ?runtime_service_mod.RpcTicket = null,
    in_flight_kind: PollKind = .none,
    last_list_ms: i64 = 0,
    /// 0 = read as soon as the slot is free.
    next_questions_ms: i64 = 0,
    next_needs_ms: i64 = 0,
    last_chats_ms: i64 = 0,
    workspaces_ready: bool = false,
    chats_due: bool = false,
    next_retry_ms: i64 = 0,
    seen_this_tick: bool = false,
};

pub const RemoteWorkspace = struct {
    host_id: roster_mod.Text(64) = .{},
    workspace_id: roster_mod.Ref = .{},
    label: roster_mod.Text(96) = .{},
};

pub const RemoteChat = struct {
    host_id: roster_mod.Text(64) = .{},
    host_runtime_id: roster_mod.Text(64) = .{},
    host_label: roster_mod.Text(roster_mod.NAME_CAPACITY) = .{},
    workspace_id: roster_mod.Ref = .{},
    workspace_label: roster_mod.Text(96) = .{},
    thread_id: roster_mod.Ref = .{},
    title: roster_mod.Text(160) = .{},
    last_active_ms: i64 = 0,
    archived: bool = false,
    committed: bool = true,
};

pub const HostMatch = struct {
    profile_id: []const u8,
    runtime_id: []const u8,
    label: []const u8,
    online: bool,
};

pub const RemoteChatPreview = struct {
    host_id: roster_mod.Text(64) = .{},
    host_label: roster_mod.Text(roster_mod.NAME_CAPACITY) = .{},
    workspace_id: roster_mod.Ref = .{},
    thread_id: roster_mod.Ref = .{},
    title: roster_mod.Text(160) = .{},
    in_flight: ?runtime_service_mod.RpcTicket = null,
    ready_text: ?[:0]u8 = null,
    error_message: roster_mod.Text(160) = .{},
};

pub const RemoteMessage = struct {
    role: roster_mod.Text(16) = .{},
    author: roster_mod.Text(roster_mod.NAME_CAPACITY) = .{},
    body: roster_mod.Text(1024) = .{},
    tool_call_id: roster_mod.Text(96) = .{},
    tool_call_kind: roster_mod.Text(32) = .{},
    tool_call_status: roster_mod.Text(32) = .{},
    /// Its exchange with another chat, as the host marked it (key 0 = none).
    exchange: crew_exchanges.Exchange = .{},
    /// Verde's own "Delegated to Moss" row; `body` then holds no instruction.
    delegation: ?delegation_events.Event = null,
    updated_at_ms: ?i64 = null,
    skill_uses: [MAX_REMOTE_SKILL_USES]RemoteSkillUse = @as([MAX_REMOTE_SKILL_USES]RemoteSkillUse, @splat(.{})),
    skill_use_count: usize = 0,

    /// The row's skills; `out` holds the entries, the text stays here.
    pub fn skillUses(self: *const RemoteMessage, out: *[MAX_REMOTE_SKILL_USES]skill_uses.SkillUse) []const skill_uses.SkillUse {
        for (self.skill_uses[0..self.skill_use_count], out[0..self.skill_use_count]) |*use, *slot| {
            slot.* = .{ .name = use.name.slice(), .companion_id = use.companion_id.slice(), .open = @tagName(use.open) };
        }
        return out[0..self.skill_use_count];
    }
};

pub const MAX_REMOTE_SKILL_USES: usize = 8;

pub const RemoteSkillUse = struct {
    name: roster_mod.Text(128) = .{},
    companion_id: roster_mod.Text(64) = .{},
    open: skill_uses.Open = .none,
};

pub const MAX_REMOTE_MESSAGES: usize = 64;
pub const MAX_REMOTE_PROVIDERS: usize = 16;
pub const MAX_REMOTE_MODELS: usize = 256;
pub const MAX_REMOTE_MODEL_ID: usize = 96;

pub const RemoteProviderOption = struct {
    id: roster_mod.Text(32) = .{},
    label: roster_mod.Text(48) = .{},
    ready: bool = true,
};

pub const RemoteModelOption = struct {
    provider: roster_mod.Text(32) = .{},
    id: roster_mod.Text(MAX_REMOTE_MODEL_ID) = .{},
    label: roster_mod.Text(96) = .{},
};

/// Provider/model choices bound strictly to the currently selected remote Home machine.
pub const RemoteCreateCatalog = struct {
    host_id: roster_mod.Text(64) = .{},
    providers: [MAX_REMOTE_PROVIDERS]RemoteProviderOption = @as([MAX_REMOTE_PROVIDERS]RemoteProviderOption, @splat(.{})),
    provider_count: usize = 0,
    models: [MAX_REMOTE_MODELS]RemoteModelOption = @as([MAX_REMOTE_MODELS]RemoteModelOption, @splat(.{})),
    model_count: usize = 0,
    models_truncated: bool = false,
    loading: bool = false,
    loaded: bool = false,
    error_message: roster_mod.Text(160) = .{},
    opencode_error: roster_mod.Text(160) = .{},
    phase: CatalogPhase = .idle,
    next_try_ms: i64 = 0,
    give_up_ms: i64 = 0,
    in_flight: ?runtime_service_mod.RpcTicket = null,

    pub fn resetFor(self: *RemoteCreateCatalog, host_id: []const u8) void {
        self.* = .{};
        self.host_id.set(host_id);
        self.loading = host_id.len > 0;
    }

    pub fn needsProfile(self: *const RemoteCreateCatalog, profile_id: []const u8) bool {
        return self.loading and self.host_id.eql(profile_id);
    }

    pub fn hasProvider(self: *const RemoteCreateCatalog, provider_id: []const u8) bool {
        for (self.providers[0..self.provider_count]) |*p| {
            if (p.id.eql(provider_id)) return true;
        }
        return false;
    }

    pub fn providerSlice(self: *const RemoteCreateCatalog) []const RemoteProviderOption {
        return self.providers[0..self.provider_count];
    }

    pub fn modelCountForProvider(self: *const RemoteCreateCatalog, provider_id: []const u8) usize {
        var count: usize = 0;
        for (self.models[0..self.model_count]) |*m| {
            if (m.provider.eql(provider_id)) count += 1;
        }
        return count;
    }

    pub fn modelForProviderAt(self: *const RemoteCreateCatalog, provider_id: []const u8, index: usize) ?*const RemoteModelOption {
        var seen: usize = 0;
        for (self.models[0..self.model_count]) |*m| {
            if (!m.provider.eql(provider_id)) continue;
            if (seen == index) return m;
            seen += 1;
        }
        return null;
    }

    pub fn modelsForProvider(self: *const RemoteCreateCatalog, provider_id: []const u8, out: *[MAX_REMOTE_MODELS]RemoteModelOption) usize {
        var count: usize = 0;
        for (self.models[0..self.model_count]) |m| {
            if (m.provider.eql(provider_id)) {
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

const PendingCreateParams = struct {
    name: roster_mod.Text(64) = .{},
    look: roster_mod.Text(32) = .{},
    shape: roster_mod.Text(32) = .{},
    color: roster_mod.Text(16) = .{},
    autonomy: roster_mod.Text(32) = .{},
    provider: roster_mod.Text(32) = .{},
    model: roster_mod.Text(160) = .{},
    effort: roster_mod.Text(32) = .{},
    speed: roster_mod.Text(16) = .{},

    fn fromRequest(req: RemoteCreateRequest) PendingCreateParams {
        var out: PendingCreateParams = .{};
        out.name.set(req.name);
        out.look.set(req.look);
        out.shape.set(req.shape);
        out.color.set(req.color);
        out.autonomy.set(req.autonomy);
        out.provider.set(req.provider);
        out.model.set(req.model);
        out.effort.set(req.effort);
        out.speed.set(req.speed);
        return out;
    }
};

const UncertainCreate = struct {
    host_id: roster_mod.Text(64) = .{},
    name: roster_mod.Text(64) = .{},
};

const RemoteCreateJob = struct {
    host_id: roster_mod.Text(64) = .{},
    params: PendingCreateParams = .{},
    pending_send: bool = false,
    next_try_ms: i64 = 0,
    give_up_ms: i64 = 0,
    in_flight: ?runtime_service_mod.RpcTicket = null,
    outcome: RemoteCreateOutcome = .{},
    uncertain: ?UncertainCreate = null,

    pub fn isActive(self: *const RemoteCreateJob) bool {
        return self.pending_send or self.in_flight != null;
    }

    pub fn needsProfile(self: *const RemoteCreateJob, profile_id: []const u8) bool {
        return self.isActive() and self.host_id.eql(profile_id);
    }
};

pub const RemoteChatView = struct {
    host_id: roster_mod.Text(64) = .{},
    companion_id: roster_mod.Text(64) = .{},
    workspace_id: roster_mod.Ref = .{},
    thread_id: roster_mod.Ref = .{},
    messages: [MAX_REMOTE_MESSAGES]RemoteMessage = @as([MAX_REMOTE_MESSAGES]RemoteMessage, @splat(.{})),
    message_count: usize = 0,
    loading: bool = false,
    error_message: roster_mod.Text(160) = .{},
    in_flight_read: ?runtime_service_mod.RpcTicket = null,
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
/// Unsent text and messages on their way, for every remote companion.
outbox: outbox_mod.Outbox = .{},
/// A rename or delete waiting for its companion's machine.
change: change_mod.Change = .{},
/// Open questions and cards on every paired machine, and an answer to one.
needs: needs_mod.State = .{},
active_remote_chat: RemoteChatView = .{},
/// Bumped whenever `active_remote_chat` changes, so the panel rebuilds its
/// frame only when the remote transcript or its status actually moved.
active_chat_revision: u64 = 0,
create_catalog: RemoteCreateCatalog = .{},
create_job: RemoteCreateJob = .{},
/// Cached remote workspaces and recent agent chats across connected paired hosts.
remote_workspaces: std.ArrayListUnmanaged(RemoteWorkspace) = .empty,
remote_chats: std.ArrayListUnmanaged(RemoteChat) = .empty,
remote_chats_revision: u64 = 0,
remote_chat_preview: RemoteChatPreview = .{},

pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
    self.remote_workspaces.deinit(allocator);
    self.remote_chats.deinit(allocator);
    if (self.remote_chat_preview.ready_text) |text| allocator.free(text);
    self.outbox.deinit(allocator);
    self.needs.deinit();
    self.* = .{};
}

pub fn remoteChats(self: *const Self) []const RemoteChat {
    return self.remote_chats.items;
}

/// Resolves a mention's `host` token (`runtime_id`, `profile_id`, or `label`) to a tracked remote host.
pub fn findHostForMention(self: *const Self, host: []const u8) ?HostMatch {
    if (host.len == 0) return null;
    for (self.trackers[0..self.tracker_count]) |*t| {
        const matches = (!t.runtime_id.isEmpty() and std.mem.eql(u8, t.runtime_id.slice(), host)) or
            t.profile_id.eql(host) or
            (!t.label.isEmpty() and std.ascii.eqlIgnoreCase(t.label.slice(), host));
        if (!matches) continue;
        return .{
            .profile_id = t.profile_id.slice(),
            .runtime_id = t.runtime_id.slice(),
            .label = if (!t.label.isEmpty()) t.label.slice() else t.profile_id.slice(),
            .online = t.was_ready,
        };
    }
    return null;
}

/// The saved remote host whose canonical `runtime_id` is exactly this one,
/// preferring a connected route when several profiles reach the same machine.
pub fn findHostByRuntimeId(self: *const Self, runtime_id: []const u8) ?HostMatch {
    if (runtime_id.len == 0) return null;
    var found: ?HostMatch = null;
    for (self.trackers[0..self.tracker_count]) |*t| {
        if (!t.runtime_id.eql(runtime_id)) continue;
        if (found == null or t.was_ready) found = .{
            .profile_id = t.profile_id.slice(),
            .runtime_id = t.runtime_id.slice(),
            .label = if (!t.label.isEmpty()) t.label.slice() else t.profile_id.slice(),
            .online = t.was_ready,
        };
        if (t.was_ready) break;
    }
    return found;
}

/// Starts reading a remote agent chat's transcript (`chat.message.list`) for preview.
pub fn beginRemoteChatPreview(
    self: *Self,
    allocator: std.mem.Allocator,
    service: *runtime_service_mod,
    profile_id: []const u8,
    host_label: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
    title: []const u8,
) bool {
    if (self.remote_chat_preview.ready_text) |old| {
        allocator.free(old);
        self.remote_chat_preview.ready_text = null;
    }
    abandon(service, self.remote_chat_preview.in_flight);
    self.remote_chat_preview = .{};
    self.remote_chat_preview.host_id.set(profile_id);
    self.remote_chat_preview.host_label.set(host_label);
    self.remote_chat_preview.workspace_id.set(workspace_id);
    self.remote_chat_preview.thread_id.set(thread_id);
    self.remote_chat_preview.title.set(title);
    const ticket = service.beginRpc(profile_id, "chat.message.list", .{
        .workspace_id = workspace_id,
        .local_thread_id = thread_id,
        .limit = @as(u32, MAX_REMOTE_MESSAGES),
    }) catch {
        self.remote_chat_preview.error_message.set("Could not reach remote host to read that chat.");
        return false;
    };
    self.remote_chat_preview.in_flight = ticket;
    return true;
}

/// Consumes a completed remote chat preview transcript (caller owns returned slice).
pub fn takeRemoteChatPreviewText(self: *Self) ?[:0]u8 {
    const text = self.remote_chat_preview.ready_text orelse return null;
    self.remote_chat_preview.ready_text = null;
    return text;
}

/// Consumes any error message from a failed remote chat preview read.
pub fn takeRemoteChatPreviewError(self: *Self, out: *[160]u8) ?[]const u8 {
    if (self.remote_chat_preview.error_message.isEmpty()) return null;
    const msg = self.remote_chat_preview.error_message.slice();
    @memcpy(out[0..msg.len], msg);
    self.remote_chat_preview.error_message.set("");
    return out[0..msg.len];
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

    // 1. Collect any finished in-flight per-host RPCs (companion.list -> workspace.list -> chat.thread.list).
    for (self.trackers[0..self.tracker_count]) |*tracker| {
        tracker.seen_this_tick = false;
        const ticket = tracker.in_flight orelse continue;
        const maybe = service.takeRpcResult(ticket) catch |err| {
            log.debug("remote {s} take failed for {s}: {s}", .{ @tagName(tracker.in_flight_kind), tracker.profile_id.slice(), @errorName(err) });
            tracker.in_flight = null;
            tracker.in_flight_kind = .none;
            tracker.next_retry_ms = now_ms + BUSY_RETRY_MS;
            continue;
        };
        var result = maybe orelse continue;
        defer result.deinit();
        const kind = tracker.in_flight_kind;
        tracker.in_flight = null;
        tracker.in_flight_kind = .none;
        switch (result) {
            .response => |resp| switch (kind) {
                .companions => {
                    const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.json, .{}) catch continue;
                    defer parsed.deinit();
                    if (parsed.value == .object) {
                        if (parsed.value.object.get("result")) |val| {
                            if (val == .object) {
                                const json = std.json.Stringify.valueAlloc(allocator, val, .{}) catch continue;
                                defer allocator.free(json);
                                if (roster.applyRemoteHostList(
                                    allocator,
                                    tracker.profile_id.slice(),
                                    tracker.runtime_id.slice(),
                                    tracker.label.slice(),
                                    true,
                                    json,
                                )) {
                                    self.noteCompanionListApplied(tracker.profile_id.slice());
                                } else |err| {
                                    log.warn("ignoring unreadable remote companion.list from {s}: {s}", .{ tracker.profile_id.slice(), @errorName(err) });
                                }
                                if (tracker.last_chats_ms == 0 or now_ms - tracker.last_chats_ms >= CHAT_REFRESH_INTERVAL_MS) {
                                    tracker.chats_due = true;
                                }
                                changed = true;
                            }
                        }
                    }
                },
                .workspaces => {
                    self.applyRemoteWorkspacesJson(allocator, tracker.profile_id.slice(), resp.json);
                    tracker.workspaces_ready = true;
                    tracker.chats_due = true;
                    changed = true;
                },
                .questions, .needs => {
                    self.applyNeedsResponse(allocator, tracker, kind, resp.json);
                    changed = true;
                },
                .threads => {
                    self.applyRemoteThreadsJson(
                        allocator,
                        tracker.profile_id.slice(),
                        tracker.runtime_id.slice(),
                        tracker.label.slice(),
                        resp.json,
                    );
                    tracker.last_chats_ms = now_ms;
                    tracker.chats_due = false;
                    tracker.workspaces_ready = false;
                    changed = true;
                },
                .none => {},
            },
            .failed, .canceled => {
                if (kind == .workspaces or kind == .threads) {
                    tracker.chats_due = false;
                    tracker.workspaces_ready = false;
                    tracker.last_chats_ms = now_ms;
                }
                if (kind == .questions or kind == .needs) {
                    self.needs.noteFailed(tracker.profile_id.slice(), if (kind == .questions) .questions else .needs);
                    changed = true;
                }
            },
        }
    }

    // 2. Messages first: every reader below shares the one request slot per host.
    if (self.outbox.step(allocator, service, now_ms)) {
        // Show the host's transcript and roster as they are after it.
        self.active_remote_chat.last_read_ms = 0;
        if (self.findTracker(self.active_remote_chat.host_id.slice())) |t| t.last_list_ms = 0;
        self.active_chat_revision +%= 1;
        changed = true;
    }
    if (self.change.step(allocator, service, now_ms)) {
        // Show the companions as they are on her machine now.
        for (self.trackers[0..self.tracker_count]) |*t| t.last_list_ms = 0;
        changed = true;
    }
    if (self.needs.answer.step(allocator, service, now_ms)) {
        // Show what still waits on that machine now.
        for (self.trackers[0..self.tracker_count]) |*t| {
            t.last_list_ms = 0;
            t.next_questions_ms = 0;
            t.next_needs_ms = 0;
        }
        changed = true;
    }
    // Collect active remote companion chat reads and create catalog/create RPCs.
    if (self.pollActiveRemoteChat(allocator, service)) {
        self.active_chat_revision +%= 1;
        changed = true;
    }
    if (self.stepRemoteChatPreview(allocator, service)) changed = true;
    if (self.stepCreateCatalog(allocator, service, now_ms)) changed = true;
    if (self.stepCreateJob(allocator, service, roster, now_ms)) changed = true;

    self.needs.local_runtime_id.set(roster.local_runtime_id.slice());
    // 3. Reconcile snapshots from RuntimeService.
    const snapshots = service.snapshotsAlloc(allocator) catch return changed;
    defer allocator.free(snapshots);

    for (snapshots) |*snap| {
        if (isSnapshotRevoked(snap)) {
            if (self.removeTracker(snap.profile_id)) changed = true;
            self.purgeRemoteHostChats(snap.profile_id);
            self.needs.drop(snap.profile_id);
            roster.revokeRemoteHost(snap.profile_id);
            if (self.active_remote_chat.host_id.eql(snap.profile_id)) {
                self.active_remote_chat.error_message.set("Access to this device was revoked. Re-pair to continue.");
                self.active_remote_chat.loading = false;
                self.active_chat_revision +%= 1;
                changed = true;
            }
            if (self.create_catalog.host_id.eql(snap.profile_id)) {
                abandon(service, self.create_catalog.in_flight);
                self.failCreateCatalog("Access to this device was revoked. Re-pair to continue.");
                changed = true;
            }
            if (self.create_job.host_id.eql(snap.profile_id) and self.create_job.isActive()) {
                abandon(service, self.create_job.in_flight);
                self.create_job.in_flight = null;
                self.create_job.pending_send = false;
                var out: RemoteCreateOutcome = .{ .finished = true };
                out.host_id = self.create_job.host_id;
                out.error_message.set("Access to this device was revoked. Re-pair to continue.");
                self.create_job.outcome = out;
                changed = true;
            }
            if (self.create_job.uncertain) |unc| if (unc.host_id.eql(snap.profile_id)) {
                self.create_job.uncertain = null;
            };
            continue;
        }

        const tracker = self.ensureTracker(snap.profile_id) orelse continue;
        tracker.seen_this_tick = true;
        tracker.label.set(if (snap.label.len > 0) snap.label else snap.profile_id);
        // An offline machine has no live handshake: its pinned id still names it.
        const rt_id = if (snap.runtime) |rt| rt.runtime_id else service.runtime_manager.expectedRuntimeId(snap.profile_id) orelse "";
        const inst_id = if (snap.runtime) |rt| rt.instance_id else "";
        const instance_changed = inst_id.len > 0 and !tracker.instance_id.isEmpty() and !tracker.instance_id.eql(inst_id);
        if (rt_id.len > 0) tracker.runtime_id.set(rt_id);
        if (inst_id.len > 0) tracker.instance_id.set(inst_id);

        const ready = snap.execution_ready and snap.verified_runtime_matches_pin;
        self.needs.noteHost(snap.profile_id, .{
            .runtime_id = tracker.runtime_id.slice(),
            .label = tracker.label.slice(),
            .online = ready,
            .questions = advertises(service, snap.profile_id, .questions),
            .delegation = advertises(service, snap.profile_id, .companion_delegation),
        });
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
            tracker.chats_due = true;
            tracker.workspaces_ready = false;
            tracker.next_questions_ms = 0;
            tracker.next_needs_ms = 0;
            roster.setRemoteHostLoading(snap.profile_id, tracker.runtime_id.slice(), tracker.label.slice());
            roster.setRemoteHostAvailability(snap.profile_id, true);
            changed = true;
        }

        if (tracker.in_flight != null or now_ms < tracker.next_retry_ms or self.messageOrChangeWaits(snap.profile_id)) continue;

        const companions_due = just_reconnected or tracker.last_list_ms == 0 or (now_ms - tracker.last_list_ms >= REFRESH_INTERVAL_MS);
        if (companions_due) {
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
            tracker.in_flight_kind = .companions;
            tracker.last_list_ms = now_ms;
            continue;
        }

        if (needsDue(tracker, advertises(service, snap.profile_id, .questions), now_ms)) |kind| {
            const method = if (kind == .questions) "chat.question.list" else "companion.needs_you.list";
            tracker.in_flight = service.beginRpc(snap.profile_id, method, EmptyParams{}) catch |err| {
                tracker.next_retry_ms = now_ms + if (err == error.RuntimeRpcBusy) BUSY_RETRY_MS else REFRESH_INTERVAL_MS;
                continue;
            };
            tracker.in_flight_kind = kind;
            const wait = if (self.needs.isEmpty(snap.profile_id)) NEEDS_IDLE_REFRESH_MS else NEEDS_REFRESH_MS;
            (if (kind == .questions) &tracker.next_questions_ms else &tracker.next_needs_ms).* = now_ms + wait;
            continue;
        }

        const chats_due = tracker.chats_due or (tracker.last_chats_ms > 0 and now_ms - tracker.last_chats_ms >= CHAT_REFRESH_INTERVAL_MS);
        if (chats_due) {
            if (!tracker.workspaces_ready) {
                const ticket = service.beginRpc(snap.profile_id, "workspace.list", .{
                    .limit = @as(u32, MAX_REMOTE_WORKSPACES_PER_HOST),
                }) catch |err| switch (err) {
                    error.RuntimeRpcBusy => {
                        tracker.next_retry_ms = now_ms + BUSY_RETRY_MS;
                        continue;
                    },
                    else => {
                        tracker.chats_due = false;
                        tracker.last_chats_ms = now_ms;
                        continue;
                    },
                };
                tracker.in_flight = ticket;
                tracker.in_flight_kind = .workspaces;
            } else {
                const ticket = service.beginRpc(snap.profile_id, "chat.thread.list", .{
                    .workspace_id = "",
                    .recent_first = true,
                    .limit = @as(u32, MAX_REMOTE_CHATS_PER_HOST),
                }) catch |err| switch (err) {
                    error.RuntimeRpcBusy => {
                        tracker.next_retry_ms = now_ms + BUSY_RETRY_MS;
                        continue;
                    },
                    else => {
                        tracker.chats_due = false;
                        tracker.workspaces_ready = false;
                        tracker.last_chats_ms = now_ms;
                        continue;
                    },
                };
                tracker.in_flight = ticket;
                tracker.in_flight_kind = .threads;
            }
        }
    }

    // 4. Purge any tracker whose profile was removed from RuntimeService.
    var i: usize = 0;
    while (i < self.tracker_count) {
        if (!self.trackers[i].seen_this_tick) {
            const gone_id = self.trackers[i].profile_id;
            self.purgeRemoteHostChats(gone_id.slice());
            self.needs.drop(gone_id.slice());
            roster.revokeRemoteHost(gone_id.slice());
            _ = self.removeTrackerAt(i);
            changed = true;
        } else {
            i += 1;
        }
    }
    self.outbox.keepMachines(allocator, KnownMachines{ .service = service, .snapshots = snapshots }, KnownMachines.has);

    return changed;
}

/// The needs-you list to read next, if one is due.
fn needsDue(tracker: *const ProfileTracker, questions: bool, now_ms: i64) ?PollKind {
    if (questions and now_ms >= tracker.next_questions_ms) return .questions;
    return if (now_ms >= tracker.next_needs_ms) .needs else null;
}

/// What a host can do is its own handshake's word; this app's daemon says
/// nothing about it.
fn advertises(service: *runtime_service_mod, profile_id: []const u8, feature: features.Feature) bool {
    for (service.runtime_manager.entries.items) |*entry| {
        if (!std.mem.eql(u8, entry.owned_profile.id, profile_id)) continue;
        const metadata = entry.connection_state.metadata() orelse return false;
        for (metadata.runtime_capabilities) |capability| if (std.mem.eql(u8, capability, feature.capabilityName())) return true;
        return false;
    }
    return false;
}

fn applyNeedsResponse(self: *Self, allocator: std.mem.Allocator, tracker: *const ProfileTracker, kind: PollKind, raw_json: []const u8) void {
    const profile_id = tracker.profile_id.slice();
    const list: needs_mod.State.List = if (kind == .questions) .questions else .needs;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{}) catch return self.needs.noteFailed(profile_id, list);
    defer parsed.deinit();
    if (parsed.value != .object) return self.needs.noteFailed(profile_id, list);
    if (parseRpcError(parsed.value.object)) |refusal| {
        // An older host without the list has nothing here, which is no failure.
        if (features.isUnknownMethodCode(refusal.code)) self.needs.noteUnsupported(profile_id, list) else self.needs.noteFailed(profile_id, list);
        return;
    }
    const result = parsed.value.object.get("result") orelse return self.needs.noteFailed(profile_id, list);
    (if (list == .questions) self.needs.applyQuestions(profile_id, result) else self.needs.applyCards(profile_id, result)) catch |err| {
        log.warn("ignoring unreadable {s} from {s}: {s}", .{ @tagName(kind), profile_id, @errorName(err) });
        self.needs.noteFailed(profile_id, list);
    };
}

/// The paired machines, connected or not, by runtime id or (before the first
/// handshake) by profile id.
const KnownMachines = struct {
    service: *runtime_service_mod,
    snapshots: []const runtime_service_mod.Snapshot,

    fn has(self: KnownMachines, machine: []const u8) bool {
        for (self.snapshots) |*snap| {
            if (std.mem.eql(u8, snap.profile_id, machine)) return true;
            if (snap.runtime) |rt| if (std.mem.eql(u8, rt.runtime_id, machine)) return true;
            if (self.service.runtime_manager.expectedRuntimeId(snap.profile_id)) |id| if (std.mem.eql(u8, id, machine)) return true;
        }
        return false;
    }
};

/// User-initiated sends/changes/creates that go ahead of catalog steps too.
fn priorityWorkWaits(self: *const Self, profile_id: []const u8) bool {
    return self.outbox.needsProfile(profile_id) or
        self.change.needsProfile(profile_id) or
        self.needs.answer.needsProfile(profile_id) or
        self.create_job.needsProfile(profile_id);
}

/// What the person asked for goes before every background reader of the one request slot.
fn messageOrChangeWaits(self: *const Self, profile_id: []const u8) bool {
    return self.priorityWorkWaits(profile_id) or self.create_catalog.needsProfile(profile_id);
}

/// Lets go of a request nobody waits for any more. Its unread answer would
/// keep the host's one request slot taken, and every later message out.
fn abandon(service: *runtime_service_mod, ticket: ?runtime_service_mod.RpcTicket) void {
    if (ticket) |value| service.abandonRpc(value);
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
        abandon(service, self.active_remote_chat.in_flight_read);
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
    if (self.messageOrChangeWaits(entry.profile_id.slice()) or !activeReadDue(&self.active_remote_chat, now_ms)) return false;
    return self.beginActiveRead(service, now_ms);
}

fn activeReadDue(chat: *const RemoteChatView, now_ms: i64) bool {
    if (chat.in_flight_read != null) return false;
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

/// Sends a message to a companion on her own machine, never on this one. The
/// text stays in `box` (what the composer holds; empty for a button) until she
/// has it. False when it could not go out; `outbox.failure` says why.
pub fn sendRemotePrompt(
    self: *Self,
    allocator: std.mem.Allocator,
    entry: *const roster_mod.Companion,
    prompt: []const u8,
    box: []const u8,
    now_ms: i64,
) !bool {
    self.active_chat_revision +%= 1;
    return self.outbox.send(allocator, entry, prompt, box, now_ms);
}

/// Fetches provider & model choices strictly from the selected remote Home daemon,
/// one request at a time (`providers.status` -> `provider.models.list` -> OpenCode).
pub fn fetchCreateCatalog(self: *Self, service: *runtime_service_mod, profile_id: []const u8) void {
    self.beginCreateCatalog(service, profile_id, 0);
}

/// Abandons any in-flight remote catalog RPC and clears cached create-sheet catalog state.
pub fn clearCreateCatalog(self: *Self, service: ?*runtime_service_mod) void {
    if (service) |svc| abandon(svc, self.create_catalog.in_flight);
    self.create_catalog = .{};
}

fn beginCreateCatalog(self: *Self, service: anytype, profile_id: []const u8, now_ms: i64) void {
    if (self.create_catalog.in_flight) |ticket| service.abandonRpc(ticket);
    self.create_catalog.resetFor(profile_id);
    if (profile_id.len == 0) return;
    self.create_catalog.phase = .providers_status;
    self.create_catalog.give_up_ms = if (now_ms > 0) now_ms + CATALOG_GIVE_UP_MS else 0;
    if (!self.priorityWorkWaits(profile_id)) _ = self.trySendCatalogStep(service, now_ms);
}

fn failCreateCatalog(self: *Self, message: []const u8) void {
    self.create_catalog.in_flight = null;
    self.create_catalog.loading = false;
    self.create_catalog.phase = .failed;
    self.create_catalog.error_message.set(message);
}

fn finishOpencodeError(self: *Self, message: []const u8) void {
    self.create_catalog.in_flight = null;
    self.create_catalog.opencode_error.set(message);
    self.create_catalog.loading = false;
    self.create_catalog.loaded = true;
    self.create_catalog.phase = .done;
}

fn trySendCatalogStep(self: *Self, service: anytype, now_ms: i64) bool {
    const cat = &self.create_catalog;
    const profile_id = cat.host_id.slice();
    if (profile_id.len == 0) return false;
    const ticket_or_err = switch (cat.phase) {
        .providers_status => service.beginRpc(profile_id, "providers.status", EmptyParams{}),
        .all_models => service.beginRpc(profile_id, "provider.models.list", .{ .include_static = true }),
        .opencode_models => service.beginRpc(profile_id, "provider.models.list", .{
            .provider = "opencode",
            .project_path = ".",
        }),
        .idle, .done, .failed => return false,
    };
    if (ticket_or_err) |ticket| {
        cat.in_flight = ticket;
        cat.next_try_ms = 0;
        return false;
    } else |err| switch (@as(anyerror, err)) {
        error.RuntimeRpcBusy, error.RuntimeRpcResultPending => {
            cat.next_try_ms = if (now_ms > 0) now_ms + BUSY_RETRY_MS else 0;
            return false;
        },
        else => {
            if (cat.phase == .opencode_models and cat.model_count > 0) {
                self.finishOpencodeError("Could not load OpenCode models from that computer.");
            } else {
                self.failCreateCatalog("Selected home machine is not connected. Reconnect and try again.");
            }
            return true;
        },
    }
}

/// True when a prior `companion.create` for `name` on `profile_id` lost its
/// answer (or was canceled after leaving this device) and no fresh
/// `companion.list` has confirmed whether the daemon created it yet.
pub fn createAnswerUncertain(self: *const Self, profile_id: []const u8, name: []const u8) bool {
    const unc = self.create_job.uncertain orelse return false;
    return unc.host_id.eql(profile_id) and std.ascii.eqlIgnoreCase(unc.name.slice(), name);
}

/// Cancels an active remote create/catalog and clears the sheet's submitting flag.
pub fn cancelCreateSheet(self: *Self, state: anytype) void {
    self.cancelCreate(state.runtime_service);
    state.companion_controller.sheet.submitting = false;
}

/// Cancels any active create-sheet catalog fetch or pending/in-flight remote
/// create when the user leaves the create sheet.
pub fn cancelCreate(self: *Self, service: anytype) void {
    if (service) |svc| if (self.create_catalog.in_flight) |ticket| svc.abandonRpc(ticket);
    self.create_catalog = .{};
    if (self.create_job.in_flight) |ticket| {
        if (service) |svc| svc.abandonRpc(ticket);
        self.create_job.in_flight = null;
        self.create_job.pending_send = false;
        self.create_job.uncertain = .{ .host_id = self.create_job.host_id, .name = self.create_job.params.name };
        if (self.findTracker(self.create_job.host_id.slice())) |t| t.last_list_ms = 0;
        self.create_job.outcome = .{};
        return;
    }
    if (self.create_job.pending_send) {
        self.create_job.pending_send = false;
        self.create_job.host_id = .{};
        self.create_job.outcome = .{};
    }
}

fn noteCompanionListApplied(self: *Self, profile_id: []const u8) void {
    if (self.create_job.uncertain) |unc| if (unc.host_id.eql(profile_id)) {
        self.create_job.uncertain = null;
    };
}

/// Starts `companion.create` strictly on `profile_id` (never falls back to the local daemon).
pub fn beginCreateCompanion(self: *Self, service: *runtime_service_mod, profile_id: []const u8, req: RemoteCreateRequest) bool {
    return self.beginCreateCompanionWith(service, profile_id, req, 0);
}

fn beginCreateCompanionWith(self: *Self, service: anytype, profile_id: []const u8, req: RemoteCreateRequest, now_ms: i64) bool {
    if (profile_id.len == 0 or self.create_job.isActive() or self.createAnswerUncertain(profile_id, req.name)) return false;
    self.create_job.host_id.set(profile_id);
    self.create_job.params = PendingCreateParams.fromRequest(req);
    self.create_job.pending_send = false;
    self.create_job.next_try_ms = 0;
    self.create_job.give_up_ms = if (now_ms > 0) now_ms + CATALOG_GIVE_UP_MS else 0;
    self.create_job.in_flight = null;
    self.create_job.outcome = .{};
    switch (self.trySendCreateJob(service, now_ms)) {
        .sent, .busy => return true,
        .failed => {
            self.create_job.pending_send = false;
            self.create_job.host_id = .{};
            return false;
        },
    }
}

fn trySendCreateJob(self: *Self, service: anytype, now_ms: i64) enum { sent, busy, failed } {
    const p = &self.create_job.params;
    const ticket_or_err = service.beginRpc(self.create_job.host_id.slice(), "companion.create", .{
        .name = p.name.slice(),
        .look = p.look.slice(),
        .shape = p.shape.slice(),
        .color = p.color.slice(),
        .autonomy = p.autonomy.slice(),
        .provider = p.provider.slice(),
        .model = p.model.slice(),
        .effort = p.effort.slice(),
        .speed = p.speed.slice(),
    });
    if (ticket_or_err) |ticket| {
        self.create_job.in_flight = ticket;
        self.create_job.pending_send = false;
        self.create_job.next_try_ms = 0;
        return .sent;
    } else |err| return switch (@as(anyerror, err)) {
        error.RuntimeRpcBusy, error.RuntimeRpcResultPending => blk: {
            self.create_job.pending_send = true;
            self.create_job.next_try_ms = if (now_ms > 0) now_ms + BUSY_RETRY_MS else 0;
            break :blk .busy;
        },
        else => .failed,
    };
}

/// Consumes a completed remote `companion.create` outcome once.
pub fn takeCreateOutcome(self: *Self) ?RemoteCreateOutcome {
    if (!self.create_job.outcome.finished) return null;
    const out = self.create_job.outcome;
    self.create_job.outcome = .{};
    return out;
}

const RpcErrorInfo = struct {
    code: []const u8 = "",
    message: []const u8 = "",
};

fn parseRpcError(root: std.json.ObjectMap) ?RpcErrorInfo {
    const err_val = root.get("error") orelse return null;
    if (err_val != .object) return .{};
    return .{
        .code = if (err_val.object.get("code")) |c| (if (c == .string) c.string else "") else "",
        .message = if (err_val.object.get("message")) |m| (if (m == .string) m.string else "") else "",
    };
}

fn isUnknownMethodCode(code: []const u8) bool {
    return std.mem.eql(u8, code, "method_not_found") or std.mem.eql(u8, code, "unknown_method");
}

fn isPermissionErrorCode(code: []const u8) bool {
    return std.mem.eql(u8, code, "insufficient_scope") or std.mem.eql(u8, code, "forbidden");
}

fn opencodeErrorMessage(err_info: RpcErrorInfo) []const u8 {
    if (std.mem.eql(u8, err_info.message, "OpencodeServerUnavailable")) {
        return "OpenCode isn't running on that computer.";
    }
    if (std.mem.indexOf(u8, err_info.message, "not ready yet") != null) {
        return "OpenCode's model list isn't ready yet. Try again in a few seconds.";
    }
    return "Could not load OpenCode models from that computer.";
}

fn stepCreateCatalog(self: *Self, allocator: std.mem.Allocator, service: anytype, now_ms: i64) bool {
    const cat = &self.create_catalog;
    if (cat.phase == .idle or cat.phase == .done or cat.phase == .failed) return false;

    if (cat.in_flight) |ticket| {
        const maybe: ?runtime_service_mod.RpcCallResult = service.takeRpcResult(ticket) catch {
            if (cat.phase == .opencode_models and cat.model_count > 0) {
                self.finishOpencodeError("Connection dropped while loading OpenCode models.");
            } else {
                self.failCreateCatalog("Connection to selected home machine was lost. Try again.");
            }
            return true;
        };
        var res = maybe orelse return false;
        defer res.deinit();
        cat.in_flight = null;
        switch (res) {
            .response => |resp| self.handleCatalogResponse(allocator, service, resp.json, now_ms),
            .failed => |failure| {
                if (failure == .permission_denied) {
                    self.failCreateCatalog("Selected home machine doesn't let this device load provider options.");
                } else if (cat.phase == .opencode_models and cat.model_count > 0) {
                    self.finishOpencodeError("Could not load OpenCode models from that computer.");
                } else {
                    self.failCreateCatalog("Failed to load providers from selected home machine. Try again.");
                }
            },
            .canceled => {
                if (cat.phase == .opencode_models and cat.model_count > 0) {
                    self.finishOpencodeError("Connection dropped while loading OpenCode models.");
                } else {
                    self.failCreateCatalog("Connection to selected home machine was lost. Try again.");
                }
            },
        }
        return true;
    }

    if (cat.give_up_ms == 0) cat.give_up_ms = now_ms + CATALOG_GIVE_UP_MS;
    if (now_ms >= cat.give_up_ms) {
        if (cat.phase == .opencode_models and cat.model_count > 0) {
            self.finishOpencodeError("OpenCode models did not finish loading in time.");
        } else {
            self.failCreateCatalog("Selected home machine didn't answer in time. Try again.");
        }
        return true;
    }
    if (self.priorityWorkWaits(cat.host_id.slice()) or now_ms < cat.next_try_ms) return false;
    return self.trySendCatalogStep(service, now_ms);
}

fn handleCatalogResponse(self: *Self, allocator: std.mem.Allocator, service: anytype, raw_json: []const u8, now_ms: i64) void {
    const cat = &self.create_catalog;
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{}) catch {
        if (cat.phase == .opencode_models and cat.model_count > 0) {
            self.finishOpencodeError("Selected home machine returned unreadable OpenCode models.");
        } else {
            self.failCreateCatalog("Selected home machine returned an unreadable provider response.");
        }
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        self.failCreateCatalog("Selected home machine returned an unreadable provider response.");
        return;
    }
    if (parseRpcError(parsed.value.object)) |err_info| {
        if (isPermissionErrorCode(err_info.code)) {
            self.failCreateCatalog("Selected home machine doesn't let this device load provider options.");
        } else if (isUnknownMethodCode(err_info.code)) {
            if (cat.phase == .opencode_models and cat.model_count > 0) {
                self.finishOpencodeError("Update Verde on that computer to load OpenCode models.");
            } else {
                self.failCreateCatalog("Update Verde on the selected home machine to load its providers.");
            }
        } else if (cat.phase == .opencode_models) {
            self.finishOpencodeError(opencodeErrorMessage(err_info));
        } else if (cat.phase == .all_models) {
            self.failCreateCatalog("Could not load models from the selected home machine. Try again.");
        } else {
            self.failCreateCatalog("Could not load providers from the selected home machine. Try again.");
        }
        return;
    }

    switch (cat.phase) {
        .providers_status => {
            if (!self.parseProvidersStatusValue(parsed.value)) {
                self.failCreateCatalog("Selected home machine returned an incomplete provider list. Update Verde there.");
                return;
            }
            if (cat.provider_count == 0) {
                cat.loading = false;
                cat.loaded = true;
                cat.phase = .done;
                return;
            }
            cat.phase = .all_models;
            cat.give_up_ms = now_ms + CATALOG_GIVE_UP_MS;
            if (!self.priorityWorkWaits(cat.host_id.slice())) _ = self.trySendCatalogStep(service, now_ms);
        },
        .all_models => {
            if (!self.parseProviderModelsValue(parsed.value, null)) {
                self.failCreateCatalog("Selected home machine returned an incomplete model list. Update Verde there.");
                return;
            }
            if (cat.hasProvider("opencode")) {
                cat.phase = .opencode_models;
                cat.give_up_ms = now_ms + CATALOG_GIVE_UP_MS;
                if (!self.priorityWorkWaits(cat.host_id.slice())) _ = self.trySendCatalogStep(service, now_ms);
                return;
            }
            cat.loading = false;
            cat.loaded = true;
            cat.phase = .done;
        },
        .opencode_models => {
            _ = self.parseProviderModelsValue(parsed.value, "opencode");
            cat.loading = false;
            cat.loaded = true;
            cat.phase = .done;
        },
        .idle, .done, .failed => {},
    }
}

const LOST_CREATE_ANSWER_MSG = "Connection to selected home machine was lost before it answered. Wait a moment to check if it was created before trying again.";

fn finishCreateUncertain(self: *Self, out: *RemoteCreateOutcome, message: []const u8) bool {
    self.create_job.uncertain = .{ .host_id = self.create_job.host_id, .name = self.create_job.params.name };
    if (self.findTracker(self.create_job.host_id.slice())) |t| t.last_list_ms = 0;
    out.error_message.set(message);
    self.create_job.outcome = out.*;
    return true;
}

fn stepCreateJob(self: *Self, allocator: std.mem.Allocator, service: anytype, roster: *roster_mod, now_ms: i64) bool {
    var out: RemoteCreateOutcome = .{ .finished = true, .host_id = self.create_job.host_id };
    if (self.create_job.pending_send) {
        if (self.create_job.give_up_ms == 0) self.create_job.give_up_ms = now_ms + CATALOG_GIVE_UP_MS;
        if (now_ms < self.create_job.next_try_ms) return false;
        if (now_ms >= self.create_job.give_up_ms) {
            self.create_job.pending_send = false;
            out.error_message.set("Selected home machine didn't answer in time. Your form was preserved.");
            self.create_job.outcome = out;
            return true;
        }
        switch (self.trySendCreateJob(service, now_ms)) {
            .sent, .busy => return false,
            .failed => {
                self.create_job.pending_send = false;
                out.error_message.set("Selected home machine is not connected. Your form was preserved.");
                self.create_job.outcome = out;
                return true;
            },
        }
    }

    const ticket = self.create_job.in_flight orelse return false;
    const maybe: ?runtime_service_mod.RpcCallResult = service.takeRpcResult(ticket) catch {
        self.create_job.in_flight = null;
        return self.finishCreateUncertain(&out, LOST_CREATE_ANSWER_MSG);
    };
    var res = maybe orelse return false;
    defer res.deinit();
    self.create_job.in_flight = null;
    switch (res) {
        .response => |resp| {
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.json, .{}) catch
                return self.finishCreateUncertain(&out, "Selected home machine returned an unreadable create response.");
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parseRpcError(parsed.value.object)) |err_info| {
                    self.noteCompanionListApplied(self.create_job.host_id.slice());
                    if (isPermissionErrorCode(err_info.code)) {
                        out.error_message.set("Selected home machine doesn't let this device create companions.");
                    } else if (isUnknownMethodCode(err_info.code)) {
                        out.error_message.set("Update Verde on the selected home machine to create companions there.");
                    } else if (roster_mod.errorText(err_info.code)) |mapped| {
                        out.error_message.set(mapped);
                    } else {
                        out.error_message.set("Selected home machine couldn't create the companion.");
                    }
                    self.create_job.outcome = out;
                    return true;
                }
                if (parsed.value.object.get("result")) |val| if (val == .object) {
                    const result_json = std.json.Stringify.valueAlloc(allocator, val, .{}) catch
                        return self.finishCreateUncertain(&out, "Could not decode created companion.");
                    defer allocator.free(result_json);
                    if (roster.applyRemoteCreatedCompanion(allocator, self.create_job.host_id.slice(), result_json)) |created_id| {
                        out.created_id.set(created_id);
                    }
                    out.succeeded = true;
                    self.noteCompanionListApplied(self.create_job.host_id.slice());
                    if (self.findTracker(self.create_job.host_id.slice())) |t| t.last_list_ms = 0;
                    self.create_job.outcome = out;
                    return true;
                };
            }
            return self.finishCreateUncertain(&out, "Selected home machine returned an empty create response.");
        },
        .failed => |failure| {
            if (failure == .permission_denied) {
                self.noteCompanionListApplied(self.create_job.host_id.slice());
                out.error_message.set("Selected home machine doesn't let this device create companions.");
                self.create_job.outcome = out;
                return true;
            }
            return self.finishCreateUncertain(&out, LOST_CREATE_ANSWER_MSG);
        },
        .canceled => return self.finishCreateUncertain(&out, LOST_CREATE_ANSWER_MSG),
    }
}

fn parseProvidersStatusValue(self: *Self, value: std.json.Value) bool {
    if (value != .object) return false;
    const root = value.object.get("result") orelse value;
    if (root != .object) return false;
    const items = root.object.get("providers") orelse return false;
    if (items != .array) return false;
    self.create_catalog.provider_count = 0;
    for (items.array.items) |item| {
        if (item != .object) continue;
        const id_val = item.object.get("provider") orelse continue;
        if (id_val != .string or id_val.string.len == 0) continue;
        if (item.object.get("surfaces")) |surfaces| if (surfaces == .object) {
            if (surfaces.object.get("native_chat")) |nc| if (nc == .bool and !nc.bool) continue;
        };
        if (!providerRowUsable(item.object)) continue;
        if (self.create_catalog.provider_count >= MAX_REMOTE_PROVIDERS) break;
        var opt: RemoteProviderOption = .{ .ready = true };
        opt.id.set(id_val.string);
        if (item.object.get("label")) |l| if (l == .string and l.string.len > 0) opt.label.set(l.string);
        if (opt.label.isEmpty()) opt.label.set(id_val.string);
        self.create_catalog.providers[self.create_catalog.provider_count] = opt;
        self.create_catalog.provider_count += 1;
    }
    return true;
}

fn providerRowUsable(row: std.json.ObjectMap) bool {
    if (row.get("state")) |s| if (s == .string) {
        if (std.mem.eql(u8, s.string, "missing") or std.mem.eql(u8, s.string, "unavailable")) return false;
    };
    if (row.get("authentication")) |auth| if (auth == .string) {
        if (std.mem.eql(u8, auth.string, "unauthenticated")) return false;
    };
    return if (row.get("installed")) |inst| inst == .bool and inst.bool else false;
}

fn parseProviderModelsValue(self: *Self, value: std.json.Value, forced_provider: ?[]const u8) bool {
    if (value != .object) return false;
    const root = value.object.get("result") orelse value;
    if (root != .object) return false;

    if (forced_provider) |pid| {
        const items = root.object.get("models") orelse return false;
        if (items != .array) return false;
        for (items.array.items) |item| {
            if (item != .object) continue;
            self.appendRemoteModelItem(pid, item.object);
        }
        return true;
    }

    const providers_val = root.object.get("providers") orelse return false;
    if (providers_val != .array) return false;
    self.create_catalog.model_count = 0;
    self.create_catalog.models_truncated = false;
    for (providers_val.array.items) |entry| {
        if (entry != .object) continue;
        const entry_provider = if (entry.object.get("provider")) |p| (if (p == .string) p.string else "") else "";
        if (entry_provider.len == 0 or std.mem.eql(u8, entry_provider, "opencode")) continue;
        if (!self.create_catalog.hasProvider(entry_provider)) continue;
        const models_val = entry.object.get("models") orelse continue;
        if (models_val != .array) continue;
        for (models_val.array.items) |item| {
            if (item != .object) continue;
            self.appendRemoteModelItem(entry_provider, item.object);
        }
    }
    return true;
}

fn appendRemoteModelItem(self: *Self, outer_provider: []const u8, item: std.json.ObjectMap) void {
    const id_val = item.get("model_id") orelse return;
    if (id_val != .string or id_val.string.len == 0) return;
    const row_provider_id = if (item.get("provider_id")) |p| (if (p == .string) p.string else "") else "";

    // OpenCode returns raw model_id values that may themselves contain "/"; always join provider_id/model_id.
    var qualified_buf: [MAX_REMOTE_MODEL_ID]u8 = undefined;
    const final_id: []const u8 = if (std.mem.eql(u8, outer_provider, "opencode") and row_provider_id.len > 0)
        std.fmt.bufPrint(&qualified_buf, "{s}/{s}", .{ row_provider_id, id_val.string }) catch return
    else
        id_val.string;
    if (final_id.len == 0 or final_id.len > MAX_REMOTE_MODEL_ID) return;

    if (self.create_catalog.model_count >= MAX_REMOTE_MODELS) {
        self.create_catalog.models_truncated = true;
        return;
    }
    var opt: RemoteModelOption = .{};
    opt.provider.set(outer_provider);
    opt.id.set(final_id);
    if (item.get("model_name")) |n| if (n == .string and n.string.len > 0) opt.label.set(n.string);
    if (opt.label.isEmpty()) opt.label.set(final_id);
    self.create_catalog.models[self.create_catalog.model_count] = opt;
    self.create_catalog.model_count += 1;
}

fn pollActiveRemoteChat(
    self: *Self,
    allocator: std.mem.Allocator,
    service: *runtime_service_mod,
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
                                self.noteDeliveredMessages(allocator, val);
                            }
                        }
                    } else |_| {}
                },
                .failed, .canceled => {},
            }
            changed = true;
        }
    }
    return changed;
}

/// A message whose answer was lost shows up in the transcript: it arrived.
fn noteDeliveredMessages(self: *Self, allocator: std.mem.Allocator, val: std.json.Value) void {
    if (val != .object) return;
    const rows = val.object.get("messages") orelse return;
    if (rows != .array) return;
    for (rows.array.items) |row| {
        if (row != .object) continue;
        const id = row.object.get("message_id") orelse continue;
        if (id == .string) _ = self.outbox.noteTranscriptMessage(allocator, id.string);
    }
}

fn messageBodyText(obj: std.json.ObjectMap) []const u8 {
    if (obj.get("body")) |b| if (b == .string and b.string.len > 0) return b.string;
    if (obj.get("content")) |c| if (c == .string and c.string.len > 0) return c.string;
    return "";
}

/// A row Verde wrote when the user left a decision to a companion.
fn rowDelegation(row: std.json.ObjectMap, body: []const u8) ?delegation_events.Event {
    const id = row.get("message_id") orelse return null;
    if (id != .string) return null;
    delegation_events.noteJson(id.string, row.get("system_event"));
    return delegation_events.get(id.string, body);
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
        const body_text = messageBodyText(item.object);
        out.delegation = rowDelegation(item.object, body_text);
        if (body_text.len > 0 and out.delegation == null) out.body.set(body_text);
        if (item.object.get("tool_call_id")) |v| if (v == .string) out.tool_call_id.set(v.string);
        if (item.object.get("tool_call_kind")) |v| if (v == .string) out.tool_call_kind.set(v.string);
        if (item.object.get("tool_call_status")) |v| if (v == .string) out.tool_call_status.set(v.string);
        if (crew_exchanges.parse(item.object.get("crew_exchange"))) |exchange| out.exchange = exchange;
        if (item.object.get("updated_at_ms")) |v| if (v == .integer) {
            out.updated_at_ms = v.integer;
        };
        applyRemoteSkillUses(&out, item.object);
        self.active_remote_chat.messages[self.active_remote_chat.message_count] = out;
        self.active_remote_chat.message_count += 1;
    }
}

fn applyRemoteSkillUses(out: *RemoteMessage, row: std.json.ObjectMap) void {
    const list = row.get("skill_uses") orelse return;
    if (list != .array) return;
    const call_id = if (row.get("tool_call_id")) |value| (if (value == .string) value.string else "") else "";
    for (list.array.items) |entry| {
        if (out.skill_use_count == out.skill_uses.len) return;
        const use = skill_uses.view(entry) orelse continue;
        const slot = &out.skill_uses[out.skill_use_count];
        slot.* = .{ .open = skill_uses.openKind(use) };
        slot.name.set(use.name);
        slot.companion_id.set(use.companion_id);
        // A shortened name or id would ask the host for something else.
        if (!slot.name.eql(use.name) or !slot.companion_id.eql(use.companion_id) or !out.tool_call_id.eql(call_id)) slot.open = .none;
        out.skill_use_count += 1;
    }
}

pub fn applyRemoteWorkspacesJson(self: *Self, allocator: std.mem.Allocator, profile_id: []const u8, raw_json: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const root = parsed.value.object.get("result") orelse parsed.value;
    if (root != .object) return;
    const workspaces = root.object.get("workspaces") orelse return;
    if (workspaces != .array) return;

    var write: usize = 0;
    for (self.remote_workspaces.items) |ws| {
        if (ws.host_id.eql(profile_id)) continue;
        self.remote_workspaces.items[write] = ws;
        write += 1;
    }
    self.remote_workspaces.items.len = write;

    var added: usize = 0;
    for (workspaces.array.items) |item| {
        if (added >= MAX_REMOTE_WORKSPACES_PER_HOST) break;
        if (item != .object) continue;
        const wid_val = item.object.get("workspace_id") orelse continue;
        if (wid_val != .string or wid_val.string.len == 0) continue;
        if (item.object.get("archived")) |a| if (a == .bool and a.bool) continue;
        var ws: RemoteWorkspace = .{};
        ws.host_id.set(profile_id);
        ws.workspace_id.set(wid_val.string);
        if (item.object.get("label")) |l| if (l == .string and l.string.len > 0) ws.label.set(l.string);
        if (ws.label.isEmpty()) ws.label.set(wid_val.string);
        self.remote_workspaces.append(allocator, ws) catch break;
        added += 1;
    }
}

pub fn applyRemoteThreadsJson(
    self: *Self,
    allocator: std.mem.Allocator,
    profile_id: []const u8,
    runtime_id: []const u8,
    host_label: []const u8,
    raw_json: []const u8,
) void {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const root = parsed.value.object.get("result") orelse parsed.value;
    if (root != .object) return;
    const threads = root.object.get("threads") orelse return;
    if (threads != .array) return;

    var write: usize = 0;
    for (self.remote_chats.items) |chat| {
        if (chat.host_id.eql(profile_id)) continue;
        self.remote_chats.items[write] = chat;
        write += 1;
    }
    self.remote_chats.items.len = write;

    var added: usize = 0;
    for (threads.array.items) |item| {
        if (added >= MAX_REMOTE_CHATS_PER_HOST) break;
        if (item != .object) continue;
        const tid_val = item.object.get("local_thread_id") orelse continue;
        const wid_val = item.object.get("workspace_id") orelse continue;
        if (tid_val != .string or tid_val.string.len == 0) continue;
        if (wid_val != .string or wid_val.string.len == 0) continue;
        if (std.mem.eql(u8, wid_val.string, roster_mod.HOME_WORKSPACE_ID)) continue;
        if (std.mem.startsWith(u8, tid_val.string, "subagent:")) continue;
        const archived = if (item.object.get("archived")) |v| v == .bool and v.bool else false;
        const committed = if (item.object.get("committed")) |v| (if (v == .bool) v.bool else true) else true;
        if (archived or !committed) continue;

        var chat: RemoteChat = .{
            .archived = false,
            .committed = true,
        };
        chat.host_id.set(profile_id);
        chat.host_runtime_id.set(if (runtime_id.len > 0) runtime_id else profile_id);
        chat.host_label.set(if (host_label.len > 0) host_label else profile_id);
        chat.workspace_id.set(wid_val.string);
        chat.workspace_label.set(self.remoteWorkspaceLabel(profile_id, wid_val.string));
        chat.thread_id.set(tid_val.string);
        if (item.object.get("title")) |t| if (t == .string and t.string.len > 0) chat.title.set(t.string);
        if (chat.title.isEmpty()) chat.title.set("New chat");
        if (item.object.get("last_activity_at")) |ts| if (ts == .integer and ts.integer > 0) {
            chat.last_active_ms = normalizeTimestampMs(ts.integer);
        };
        self.remote_chats.append(allocator, chat) catch break;
        added += 1;
    }
    self.remote_chats_revision +%= 1;
}

fn remoteWorkspaceLabel(self: *const Self, profile_id: []const u8, workspace_id: []const u8) []const u8 {
    for (self.remote_workspaces.items) |*ws| {
        if (ws.host_id.eql(profile_id) and ws.workspace_id.eql(workspace_id)) {
            return if (!ws.label.isEmpty()) ws.label.slice() else workspace_id;
        }
    }
    return workspace_id;
}

fn purgeRemoteHostChats(self: *Self, profile_id: []const u8) void {
    var w_write: usize = 0;
    for (self.remote_workspaces.items) |ws| {
        if (ws.host_id.eql(profile_id)) continue;
        self.remote_workspaces.items[w_write] = ws;
        w_write += 1;
    }
    self.remote_workspaces.items.len = w_write;

    var c_write: usize = 0;
    const before = self.remote_chats.items.len;
    for (self.remote_chats.items) |chat| {
        if (chat.host_id.eql(profile_id)) continue;
        self.remote_chats.items[c_write] = chat;
        c_write += 1;
    }
    self.remote_chats.items.len = c_write;
    if (c_write != before) self.remote_chats_revision +%= 1;
}

fn stepRemoteChatPreview(self: *Self, allocator: std.mem.Allocator, service: anytype) bool {
    const ticket = self.remote_chat_preview.in_flight orelse return false;
    const maybe: ?runtime_service_mod.RpcCallResult = service.takeRpcResult(ticket) catch null;
    var res = maybe orelse return false;
    defer res.deinit();
    self.remote_chat_preview.in_flight = null;
    switch (res) {
        .response => |resp| {
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.json, .{}) catch {
                self.remote_chat_preview.error_message.set("Remote host returned an unreadable transcript.");
                return true;
            };
            defer parsed.deinit();
            // A refusal (chat deleted, no access) is not an empty chat.
            if (parsed.value != .object or parsed.value.object.get("result") == null) {
                self.remote_chat_preview.error_message.set("Could not load transcript from remote host.");
                return true;
            }
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(allocator);
            const title = if (!self.remote_chat_preview.title.isEmpty()) self.remote_chat_preview.title.slice() else self.remote_chat_preview.thread_id.slice();
            const host_label = if (!self.remote_chat_preview.host_label.isEmpty()) self.remote_chat_preview.host_label.slice() else self.remote_chat_preview.host_id.slice();
            buf.print(allocator, "{s} · {s}\n", .{ title, host_label }) catch return true;
            buf.appendSlice(allocator, "----------------------------------------\n\n") catch return true;
            var wrote_any = false;
            if (parsed.value == .object) {
                if (parsed.value.object.get("result")) |val| if (val == .object) {
                    if (val.object.get("messages")) |msgs| if (msgs == .array) {
                        for (msgs.array.items) |item| {
                            if (item != .object) continue;
                            const role = if (item.object.get("role")) |r| (if (r == .string) r.string else "") else "";
                            const author = if (item.object.get("author")) |a| (if (a == .string) a.string else "") else "";
                            const body = messageBodyText(item.object);
                            if (body.len == 0) continue;
                            if (rowDelegation(item.object, body)) |event| {
                                const line = delegation_events.labelAlloc(allocator, event, event.phase, "") catch break;
                                defer allocator.free(line);
                                buf.print(allocator, "{s}\n\n", .{line}) catch break;
                                wrote_any = true;
                                continue;
                            }
                            const speaker = if (author.len > 0) author else if (std.mem.eql(u8, role, "user")) "You" else if (std.mem.eql(u8, role, "assistant")) "Assistant" else "System";
                            buf.print(allocator, "{s}:\n{s}\n\n", .{ speaker, body }) catch break;
                            wrote_any = true;
                        }
                    };
                };
            }
            if (!wrote_any) {
                buf.appendSlice(allocator, "(No messages in this remote chat yet.)\n") catch {};
            }
            if (self.remote_chat_preview.ready_text) |old| allocator.free(old);
            self.remote_chat_preview.ready_text = allocator.dupeSentinel(u8, buf.items, 0) catch null;
        },
        .failed, .canceled => {
            self.remote_chat_preview.error_message.set("Could not load transcript from remote host.");
        },
    }
    return true;
}

pub fn normalizeTimestampMs(raw: i64) i64 {
    if (raw <= 0) return 0;
    if (raw < 1_000_000_000_000) return raw * std.time.ms_per_s;
    return raw;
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
    // Never stacks a read on an in-flight read.
    chat.in_flight_read = .{ .id = 2 };
    try std.testing.expect(!activeReadDue(&chat, 1_000 + ACTIVE_CHAT_REFRESH_MS));
}

test "a chat's machine matches by canonical runtime id only, connected route first" {
    var sync: Self = .{};
    const rows = [_]struct { id: []const u8, runtime: []const u8, label: []const u8, ready: bool }{
        .{ .id = "prof-old", .runtime = "rt-rich", .label = "Richetech", .ready = false },
        .{ .id = "prof-new", .runtime = "rt-rich", .label = "Richetech LAN", .ready = true },
        .{ .id = "prof-mac", .runtime = "rt-mac", .label = "rt-zod", .ready = false },
        .{ .id = "prof-unpinned", .runtime = "", .label = "New", .ready = false },
    };
    for (rows) |row| {
        const tracker = sync.ensureTracker(row.id).?;
        tracker.runtime_id.set(row.runtime);
        tracker.label.set(row.label);
        tracker.was_ready = row.ready;
    }
    try std.testing.expectEqualStrings("prof-new", sync.findHostByRuntimeId("rt-rich").?.profile_id);
    try std.testing.expect(!sync.findHostByRuntimeId("rt-mac").?.online);
    // Neither a label nor a profile id stands in for the runtime id.
    try std.testing.expect(sync.findHostByRuntimeId("rt-zod") == null);
    try std.testing.expect(sync.findHostByRuntimeId("prof-mac") == null);
    try std.testing.expect(sync.findHostByRuntimeId("") == null);
}

test "remote workspace and thread list caching filters companions/subagents/archived and purges on host removal" {
    const allocator = std.testing.allocator;
    var sync: Self = .{};
    defer sync.deinit(allocator);

    sync.applyRemoteWorkspacesJson(allocator, "prof-mac",
        \\{"result":{"workspaces":[
        \\  {"workspace_id":"ws_infra","label":"Infra","archived":false},
        \\  {"workspace_id":"ws_old","label":"Old","archived":true}
        \\]}}
    );
    sync.applyRemoteThreadsJson(allocator, "prof-mac", "rt-mac", "Mac mini",
        \\{"result":{"threads":[
        \\  {"workspace_id":"ws_infra","local_thread_id":"th_1","title":"Fix pins","archived":false,"committed":true,"last_activity_at":1700000200},
        \\  {"workspace_id":"verde-companions","local_thread_id":"ct_1","title":"Moss","archived":false,"committed":true,"last_activity_at":1700000300},
        \\  {"workspace_id":"ws_infra","local_thread_id":"subagent:abc","title":"Child","archived":false,"committed":true,"last_activity_at":1700000400},
        \\  {"workspace_id":"ws_infra","local_thread_id":"th_arch","title":"Archived","archived":true,"committed":true,"last_activity_at":1700000500}
        \\]}}
    );

    const chats = sync.remoteChats();
    try std.testing.expectEqual(@as(usize, 1), chats.len);
    try std.testing.expectEqualStrings("ws_infra", chats[0].workspace_id.slice());
    try std.testing.expectEqualStrings("Infra", chats[0].workspace_label.slice());
    try std.testing.expectEqualStrings("th_1", chats[0].thread_id.slice());
    try std.testing.expectEqualStrings("Fix pins", chats[0].title.slice());
    try std.testing.expectEqualStrings("rt-mac", chats[0].host_runtime_id.slice());
    try std.testing.expectEqualStrings("Mac mini", chats[0].host_label.slice());
    try std.testing.expectEqual(@as(i64, 1700000200000), chats[0].last_active_ms);

    sync.purgeRemoteHostChats("prof-mac");
    try std.testing.expectEqual(@as(usize, 0), sync.remoteChats().len);
}

test "a remote companion's rows keep the skills they opened, and a cut id is never sent back" {
    const sync = try std.testing.allocator.create(Self);
    defer std.testing.allocator.destroy(sync);
    sync.* = .{};
    const long_id: [200]u8 = @splat('x');
    const json = try std.fmt.allocPrint(std.testing.allocator,
        \\{{"messages":[{{"role":"system","author":"Read","body":"a","tool_call_id":"c1","skill_uses":[{{"name":"tiny","path":"/p","open":"file"}},{{"name":"mail","companion_id":"cmp_r","open":"companion"}}]}},
        \\{{"role":"system","author":"Read","body":"b","tool_call_id":"{s}","skill_uses":[{{"name":"tiny","open":"file"}}]}},
        \\{{"role":"system","author":"Read","body":"c","tool_call_id":"c3"}}]}}
    , .{&long_id});
    defer std.testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    applyRemoteMessages(sync, parsed.value);
    var buf: [MAX_REMOTE_SKILL_USES]skill_uses.SkillUse = undefined;
    const uses = sync.active_remote_chat.messages[0].skillUses(&buf);
    try std.testing.expectEqual(@as(usize, 2), uses.len);
    try std.testing.expectEqualStrings("tiny", uses[0].name);
    try std.testing.expectEqual(skill_uses.Open.file, skill_uses.openKind(uses[0]));
    try std.testing.expectEqualStrings("cmp_r", uses[1].companion_id);
    try std.testing.expectEqual(skill_uses.Open.none, sync.active_remote_chat.messages[1].skill_uses[0].open);
    try std.testing.expectEqual(@as(usize, 0), sync.active_remote_chat.messages[2].skill_use_count);
}

test "remote chat preview reads daemon body field even when content is null or empty" {
    const allocator = std.testing.allocator;
    const FakePreview = struct {
        json: []const u8,
        pub fn takeRpcResult(self: *@This(), _: runtime_service_mod.RpcTicket) !?runtime_service_mod.RpcCallResult {
            return .{ .response = .{ .allocator = allocator, .json = try allocator.dupe(u8, self.json) } };
        }
    };
    const sync = try allocator.create(Self);
    defer {
        sync.deinit(allocator);
        allocator.destroy(sync);
    }
    sync.* = .{};
    sync.remote_chat_preview.host_id.set("prof-b");
    sync.remote_chat_preview.title.set("Deploy");
    sync.remote_chat_preview.in_flight = .{ .id = 1 };
    var fake: FakePreview = .{ .json =
        \\{"jsonrpc":"2.0","id":1,"result":{"messages":[
        \\  {"role":"user","author":"You","body":"Ship the fix","content":null},
        \\  {"role":"assistant","author":"Claude","body":"Done.","content":""}
        \\]}}
    };
    try std.testing.expect(sync.stepRemoteChatPreview(allocator, &fake));
    const preview = sync.takeRemoteChatPreviewText() orelse return error.TestExpectedEqual;
    defer allocator.free(preview);
    try std.testing.expect(std.mem.indexOf(u8, preview, "You:\nShip the fix") != null);
    try std.testing.expect(std.mem.indexOf(u8, preview, "Claude:\nDone.") != null);
}

const FakeSlotService = struct {
    const RecordedCall = struct {
        profile_id: roster_mod.Text(64) = .{},
        method: roster_mod.Text(48) = .{},
        params_json: []u8,
    };
    const ScriptedReply = union(enum) {
        json: []const u8,
        failed: @FieldType(runtime_service_mod.RpcCallResult, "failed"),
        canceled,
    };

    allocator: std.mem.Allocator,
    active_ticket: ?u64 = null,
    next_ticket_id: u64 = 1,
    busy_rejects: usize = 0,
    abandoned_count: usize = 0,
    calls: std.ArrayListUnmanaged(RecordedCall) = .empty,
    replies: []const ScriptedReply = &.{},
    reply_index: usize = 0,

    fn deinit(self: *FakeSlotService) void {
        for (self.calls.items) |call| self.allocator.free(call.params_json);
        self.calls.deinit(self.allocator);
    }

    pub fn beginRpc(self: *FakeSlotService, profile_id: []const u8, method: []const u8, params: anytype) !runtime_service_mod.RpcTicket {
        if (self.active_ticket != null) return error.RuntimeRpcBusy;
        if (self.busy_rejects > 0) {
            self.busy_rejects -= 1;
            return error.RuntimeRpcBusy;
        }
        const params_json = try std.json.Stringify.valueAlloc(self.allocator, params, .{});
        errdefer self.allocator.free(params_json);
        var call: RecordedCall = .{ .params_json = params_json };
        call.profile_id.set(profile_id);
        call.method.set(method);
        try self.calls.append(self.allocator, call);
        const id = self.next_ticket_id;
        self.next_ticket_id += 1;
        self.active_ticket = id;
        return .{ .id = id };
    }

    pub fn takeRpcResult(self: *FakeSlotService, ticket: runtime_service_mod.RpcTicket) !?runtime_service_mod.RpcCallResult {
        if (self.active_ticket == null or self.active_ticket.? != ticket.id) return error.UnknownRuntimeRpcTicket;
        if (self.reply_index >= self.replies.len) return null;
        const reply = self.replies[self.reply_index];
        self.reply_index += 1;
        self.active_ticket = null;
        return switch (reply) {
            .json => |json| .{ .response = .{ .allocator = self.allocator, .json = try self.allocator.dupe(u8, json) } },
            .failed => |f| .{ .failed = f },
            .canceled => .canceled,
        };
    }

    pub fn abandonRpc(self: *FakeSlotService, ticket: runtime_service_mod.RpcTicket) void {
        if (self.active_ticket != null and self.active_ticket.? == ticket.id) self.active_ticket = null;
        self.abandoned_count += 1;
    }
};

test "remote create catalog loads status, static models, and opencode one request at a time" {
    const allocator = std.testing.allocator;
    const sync = try allocator.create(Self);
    defer {
        sync.deinit(allocator);
        allocator.destroy(sync);
    }
    sync.* = .{};

    // 10 providers: amp has native_chat=false (excluded), all 9 others fit (> old cap of 8).
    const status_json =
        \\{"jsonrpc":"2.0","id":1,"result":{"providers":[
        \\  {"provider":"codex","label":"Codex","surfaces":{"native_chat":true},"installed":true,"state":"unknown","authentication":"unknown"},
        \\  {"provider":"claude","label":"Claude","surfaces":{"native_chat":true},"installed":true,"state":"unknown","authentication":"unknown"},
        \\  {"provider":"cursor","label":"Cursor","surfaces":{"native_chat":true},"installed":true,"state":"unknown","authentication":"unknown"},
        \\  {"provider":"opencode","label":"OpenCode","surfaces":{"native_chat":true},"installed":true,"state":"unknown","authentication":"unknown"},
        \\  {"provider":"amp","label":"Amp","surfaces":{"native_chat":false},"installed":true,"state":"unknown","authentication":"unknown"},
        \\  {"provider":"pi","label":"Pi","surfaces":{"native_chat":true},"installed":true,"state":"unknown","authentication":"unknown"},
        \\  {"provider":"fx","label":"FX","surfaces":{"native_chat":true},"installed":true,"state":"unknown","authentication":"unknown"},
        \\  {"provider":"grok","label":"Grok","surfaces":{"native_chat":true},"installed":true,"state":"unknown","authentication":"unknown"},
        \\  {"provider":"muse","label":"Muse","surfaces":{"native_chat":true},"installed":true,"state":"unknown","authentication":"unknown"},
        \\  {"provider":"antigravity","label":"Antigravity","surfaces":{"native_chat":true},"installed":true,"state":"unknown","authentication":"unknown"}
        \\]}}
    ;

    // 40 codex models (>32) + an overlong id (skipped) + a stale static opencode row (skipped).
    var all_models: std.ArrayList(u8) = .empty;
    defer all_models.deinit(allocator);
    const overlong: [110]u8 = @splat('z');
    try all_models.appendSlice(allocator, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"source\":\"static_catalog\",\"providers\":[{\"provider\":\"codex\",\"models\":[");
    for (0..40) |idx| {
        if (idx > 0) try all_models.append(allocator, ',');
        try all_models.print(allocator, "{{\"provider_id\":\"codex\",\"model_id\":\"gpt-test-{d}\",\"model_name\":\"GPT {d}\"}}", .{ idx, idx });
    }
    try all_models.print(allocator, ",{{\"provider_id\":\"codex\",\"model_id\":\"{s}\",\"model_name\":\"Too Long\"}}]}},{{\"provider\":\"opencode\",\"models\":[{{\"provider_id\":\"opencode\",\"model_id\":\"stale/old\",\"model_name\":\"Stale\"}}]}}]}}}}", .{&overlong});

    // Realistic raw OpenCode answer (including a slash model_id under openrouter).
    const opencode_json =
        \\{"jsonrpc":"2.0","id":3,"result":{"provider":"opencode","models":[
        \\  {"provider_id":"openrouter","model_id":"anthropic/claude-opus-4-6","model_name":"Claude Opus 4.6"},
        \\  {"provider_id":"openai","model_id":"gpt-5.4","model_name":"GPT-5.4"}
        \\]}}
    ;

    var fake: FakeSlotService = .{ .allocator = allocator, .replies = &.{
        .{ .json = status_json },
        .{ .json = all_models.items },
        .{ .json = opencode_json },
    } };
    defer fake.deinit();

    sync.beginCreateCatalog(&fake, "prof-b", 1_000);
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try std.testing.expectEqualStrings("providers.status", fake.calls.items[0].method.slice());
    try std.testing.expectEqualStrings("{}", fake.calls.items[0].params_json);

    try std.testing.expect(sync.stepCreateCatalog(allocator, &fake, 1_100));
    try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
    try std.testing.expect(std.mem.indexOf(u8, fake.calls.items[1].params_json, "\"include_static\":true") != null);
    try std.testing.expectEqual(@as(usize, 9), sync.create_catalog.provider_count);
    try std.testing.expect(!sync.create_catalog.hasProvider("amp"));

    try std.testing.expect(sync.stepCreateCatalog(allocator, &fake, 1_200));
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    try std.testing.expect(std.mem.indexOf(u8, fake.calls.items[2].params_json, "\"provider\":\"opencode\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, fake.calls.items[2].params_json, "include_static") == null);

    try std.testing.expect(sync.stepCreateCatalog(allocator, &fake, 1_300));
    try std.testing.expect(!sync.create_catalog.loading and sync.create_catalog.loaded);
    try std.testing.expectEqual(@as(usize, 40), sync.create_catalog.modelCountForProvider("codex"));
    try std.testing.expectEqual(@as(usize, 2), sync.create_catalog.modelCountForProvider("opencode"));
    try std.testing.expectEqualStrings("openrouter/anthropic/claude-opus-4-6", sync.create_catalog.modelForProviderAt("opencode", 0).?.id.slice());
    try std.testing.expectEqualStrings("openai/gpt-5.4", sync.create_catalog.modelForProviderAt("opencode", 1).?.id.slice());
}

test "remote create catalog retries busy slot, holds for waiting work, and abandons on switch" {
    const allocator = std.testing.allocator;
    const sync = try allocator.create(Self);
    defer {
        sync.deinit(allocator);
        allocator.destroy(sync);
    }
    sync.* = .{};

    var fake: FakeSlotService = .{
        .allocator = allocator,
        .busy_rejects = 1,
        .replies = &.{
            .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"providers\":[{\"provider\":\"claude\",\"label\":\"Claude\",\"surfaces\":{\"native_chat\":true},\"installed\":true,\"state\":\"unknown\",\"authentication\":\"unknown\"}]}}" },
            .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"source\":\"static_catalog\",\"providers\":[{\"provider\":\"claude\",\"models\":[{\"provider_id\":\"claude\",\"model_id\":\"opus\",\"model_name\":\"Opus\"}]}]}}" },
        },
    };
    defer fake.deinit();

    // Busy slot retries on next poll.
    sync.beginCreateCatalog(&fake, "prof-a", 1_000);
    try std.testing.expect(sync.create_catalog.in_flight == null and sync.create_catalog.loading);
    _ = sync.stepCreateCatalog(allocator, &fake, 1_000 + BUSY_RETRY_MS);
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);

    // Switching hosts abandons prof-a's ticket before starting prof-b.
    sync.beginCreateCatalog(&fake, "prof-b", 2_000);
    try std.testing.expectEqual(@as(usize, 1), fake.abandoned_count);
    try std.testing.expectEqualStrings("prof-b", fake.calls.items[1].profile_id.slice());

    // Hold next catalog step while a pending change wants prof-b's slot.
    var entry: roster_mod.Companion = .{ .is_remote = true, .host_online = true };
    entry.id.set("cmp_1");
    entry.profile_id.set("prof-b");
    try std.testing.expect(sync.change.begin(&entry, .rename, "Oak", true, 2_050));
    try std.testing.expect(sync.stepCreateCatalog(allocator, &fake, 2_100));
    try std.testing.expectEqual(@as(usize, 2), fake.calls.items.len);
    try std.testing.expect(sync.create_catalog.in_flight == null);
    try std.testing.expect(!sync.stepCreateCatalog(allocator, &fake, 2_200));

    // Once priority work clears, step 2 proceeds and completes.
    sync.change = .{};
    _ = sync.stepCreateCatalog(allocator, &fake, 2_300);
    try std.testing.expectEqual(@as(usize, 3), fake.calls.items.len);
    try std.testing.expect(sync.stepCreateCatalog(allocator, &fake, 2_400));
    try std.testing.expect(sync.create_catalog.loaded and sync.create_catalog.model_count == 1);
}

test "remote create catalog maps daemon errors and older daemons without raw error names" {
    const allocator = std.testing.allocator;
    const sync = try allocator.create(Self);
    defer {
        sync.deinit(allocator);
        allocator.destroy(sync);
    }
    sync.* = .{};

    // OpenCode raw @errorName is never shown to the user; "not ready yet" gets a clear message.
    const status_oc = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"providers\":[{\"provider\":\"codex\",\"label\":\"Codex\",\"surfaces\":{\"native_chat\":true},\"installed\":true,\"state\":\"unknown\",\"authentication\":\"unknown\"},{\"provider\":\"opencode\",\"label\":\"OpenCode\",\"surfaces\":{\"native_chat\":true},\"installed\":true,\"state\":\"unknown\",\"authentication\":\"unknown\"}]}}";
    const static_codex = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"source\":\"static_catalog\",\"providers\":[{\"provider\":\"codex\",\"models\":[{\"provider_id\":\"codex\",\"model_id\":\"gpt-5.4\",\"model_name\":\"GPT-5.4\"}]}]}}";

    var oc_down: FakeSlotService = .{ .allocator = allocator, .replies = &.{
        .{ .json = status_oc },
        .{ .json = static_codex },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":\"internal_error\",\"message\":\"OpencodeServerUnavailable\"}}" },
    } };
    defer oc_down.deinit();
    sync.beginCreateCatalog(&oc_down, "prof-b", 1_000);
    try std.testing.expect(sync.stepCreateCatalog(allocator, &oc_down, 1_100));
    try std.testing.expect(sync.stepCreateCatalog(allocator, &oc_down, 1_200));
    try std.testing.expect(sync.stepCreateCatalog(allocator, &oc_down, 1_300));
    try std.testing.expect(!sync.create_catalog.loading and sync.create_catalog.loaded);
    try std.testing.expectEqualStrings("OpenCode isn't running on that computer.", sync.create_catalog.opencode_error.slice());

    var oc_warming: FakeSlotService = .{ .allocator = allocator, .replies = &.{
        .{ .json = status_oc },
        .{ .json = static_codex },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":\"internal_error\",\"message\":\"OpenCode's model list is not ready yet; ask again in a few seconds\"}}" },
    } };
    defer oc_warming.deinit();
    sync.beginCreateCatalog(&oc_warming, "prof-b", 2_000);
    try std.testing.expect(sync.stepCreateCatalog(allocator, &oc_warming, 2_100));
    try std.testing.expect(sync.stepCreateCatalog(allocator, &oc_warming, 2_200));
    try std.testing.expect(sync.stepCreateCatalog(allocator, &oc_warming, 2_300));
    try std.testing.expectEqualStrings("OpenCode's model list isn't ready yet. Try again in a few seconds.", sync.create_catalog.opencode_error.slice());

    var oc_other: FakeSlotService = .{ .allocator = allocator, .replies = &.{
        .{ .json = status_oc },
        .{ .json = static_codex },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":\"internal_error\",\"message\":\"PermissionDenied\"}}" },
    } };
    defer oc_other.deinit();
    sync.beginCreateCatalog(&oc_other, "prof-b", 2_500);
    try std.testing.expect(sync.stepCreateCatalog(allocator, &oc_other, 2_600));
    try std.testing.expect(sync.stepCreateCatalog(allocator, &oc_other, 2_700));
    try std.testing.expect(sync.stepCreateCatalog(allocator, &oc_other, 2_800));
    try std.testing.expectEqualStrings("Could not load OpenCode models from that computer.", sync.create_catalog.opencode_error.slice());

    // Unknown method and missing fields stop loading with clear errors.
    var older: FakeSlotService = .{ .allocator = allocator, .replies = &.{
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":\"method_not_found\",\"message\":\"unknown\"}}" },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}" },
    } };
    defer older.deinit();
    sync.beginCreateCatalog(&older, "prof-old", 3_000);
    try std.testing.expect(sync.stepCreateCatalog(allocator, &older, 3_100));
    try std.testing.expect(!sync.create_catalog.loading);
    try std.testing.expect(std.mem.indexOf(u8, sync.create_catalog.error_message.slice(), "Update Verde") != null);

    sync.beginCreateCatalog(&older, "prof-bad", 4_000);
    try std.testing.expect(sync.stepCreateCatalog(allocator, &older, 4_100));
    try std.testing.expect(!sync.create_catalog.loading and !sync.create_catalog.error_message.isEmpty());
}

test "remote companion create queues on busy slot, refuses duplicate submits, and maps daemon errors" {
    const allocator = std.testing.allocator;
    const sync = try allocator.create(Self);
    defer {
        sync.deinit(allocator);
        allocator.destroy(sync);
    }
    sync.* = .{};
    const roster = try allocator.create(roster_mod);
    defer allocator.destroy(roster);
    roster.* = roster_mod.init();
    try roster.applyRemoteHostList(allocator, "prof-b", "rt-b", "Lightning", true, "{\"revision\":1,\"companions\":[]}");

    var fake: FakeSlotService = .{ .allocator = allocator, .busy_rejects = 1, .replies = &.{
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":\"duplicate_name\",\"message\":\"raw\"}}" },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":\"insufficient_scope\",\"message\":\"denied\"}}" },
        .{ .json = "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"revision\":2,\"companion\":{\"id\":\"cmp_new\",\"name\":\"Cedar\",\"look\":\"sprout\",\"shape\":\"cube\",\"color\":\"auto\",\"scope\":\"all\",\"autonomy\":\"steady\",\"thread_id\":\"ct_1\",\"workspace_id\":\"verde-companions\"}}}" },
    } };
    defer fake.deinit();

    const req: RemoteCreateRequest = .{ .name = "Cedar", .look = "sprout", .shape = "cube", .color = "auto", .autonomy = "steady", .provider = "codex", .model = "gpt-5.4" };

    // Queues on busy slot and refuses duplicate submits.
    try std.testing.expect(sync.beginCreateCompanionWith(&fake, "prof-b", req, 1_000));
    try std.testing.expect(sync.create_job.pending_send and sync.priorityWorkWaits("prof-b"));
    try std.testing.expect(!sync.beginCreateCompanionWith(&fake, "prof-b", req, 1_050));

    try std.testing.expect(!sync.stepCreateJob(allocator, &fake, roster, 1_000 + BUSY_RETRY_MS));
    try std.testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try std.testing.expect(!sync.beginCreateCompanionWith(&fake, "prof-b", req, 1_300));

    try std.testing.expect(sync.stepCreateJob(allocator, &fake, roster, 1_400));
    const dup = sync.takeCreateOutcome() orelse return error.TestExpectedEqual;
    try std.testing.expect(!dup.succeeded and std.mem.eql(u8, dup.error_message.slice(), "Another companion already uses that name."));

    try std.testing.expect(sync.beginCreateCompanionWith(&fake, "prof-b", req, 2_000));
    try std.testing.expect(sync.stepCreateJob(allocator, &fake, roster, 2_100));
    const perm = sync.takeCreateOutcome() orelse return error.TestExpectedEqual;
    try std.testing.expect(!perm.succeeded and std.mem.eql(u8, perm.error_message.slice(), "Selected home machine doesn't let this device create companions."));

    try std.testing.expect(sync.beginCreateCompanionWith(&fake, "prof-b", req, 3_000));
    try std.testing.expect(sync.stepCreateJob(allocator, &fake, roster, 3_100));
    const ok = sync.takeCreateOutcome() orelse return error.TestExpectedEqual;
    try std.testing.expect(ok.succeeded and std.mem.eql(u8, ok.created_id.slice(), "cmp_new"));
    try std.testing.expect(roster.indexForIdentity("prof-b", "cmp_new") != null);
}

test "remote companion create refuses blind resend after a lost answer until companion list confirms" {
    const allocator = std.testing.allocator;
    const sync = try allocator.create(Self);
    defer {
        sync.deinit(allocator);
        allocator.destroy(sync);
    }
    sync.* = .{};
    const tracker = sync.ensureTracker("prof-b").?;
    tracker.last_list_ms = 9_999;

    const roster = try allocator.create(roster_mod);
    defer allocator.destroy(roster);
    roster.* = roster_mod.init();
    try roster.applyRemoteHostList(allocator, "prof-b", "rt-b", "Lightning", true, "{\"revision\":1,\"companions\":[]}");

    var fake: FakeSlotService = .{ .allocator = allocator, .replies = &.{.canceled} };
    defer fake.deinit();
    const req: RemoteCreateRequest = .{ .name = "Cedar", .look = "sprout", .shape = "cube", .color = "auto", .autonomy = "steady", .provider = "codex", .model = "gpt-5.4" };

    try std.testing.expect(sync.beginCreateCompanionWith(&fake, "prof-b", req, 1_000));
    try std.testing.expect(sync.stepCreateJob(allocator, &fake, roster, 1_100));
    const lost = sync.takeCreateOutcome() orelse return error.TestExpectedEqual;
    try std.testing.expect(!lost.succeeded and std.mem.indexOf(u8, lost.error_message.slice(), "lost before it answered") != null);
    try std.testing.expectEqual(@as(i64, 0), tracker.last_list_ms);
    try std.testing.expect(sync.createAnswerUncertain("prof-b", "cedar"));
    try std.testing.expect(!sync.beginCreateCompanionWith(&fake, "prof-b", req, 1_200));

    // Fresh companion.list clears uncertainty; cancel while in flight frees slot and marks uncertain again.
    sync.noteCompanionListApplied("prof-b");
    try std.testing.expect(!sync.createAnswerUncertain("prof-b", "Cedar"));
    try std.testing.expect(sync.beginCreateCompanionWith(&fake, "prof-b", req, 2_000));
    sync.cancelCreate(@as(?*FakeSlotService, &fake));
    try std.testing.expectEqual(@as(usize, 1), fake.abandoned_count);
    try std.testing.expect(fake.active_ticket == null and sync.createAnswerUncertain("prof-b", "Cedar"));
}
