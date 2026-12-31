//! Host router and discovery for companion access to paired remote Verde hosts.
//!
//! Machine A's daemon acts as a paired client of machine B's gateway using the
//! existing connection profiles, pinned `runtime_id`/`instance_id`, and OS
//! credential store (`runtime/service.zig`). Nothing here invents a parallel
//! trust path, widens access beyond what B grants A's device, or falls back
//! from a remote target to the local machine.

const Self = @This();

const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless");
const Service = @import("../runtime/service.zig");
const profiles = @import("../runtime/profile_store.zig");
const connection = @import("../runtime/connection.zig");
const manager_mod = @import("../runtime/manager.zig");
const pair_client = @import("../runtime/pair_client.zig");
const credential_store = @import("../runtime/credential_store.zig");
const secret_text = @import("secret_text.zig");

const access_protocol = headless.access_protocol;
const log = std.log.scoped(.remote_hosts);

/// Kill switch environment variable. `"0"` or `"false"` disables remote hosts.
pub const ENV_REMOTE_HOSTS = "VERDE_REMOTE_HOSTS";
/// Optional profile path override for hermetic test daemons.
pub const ENV_PROFILES_PATH = "VERDE_RUNTIME_PROFILES_PATH";

/// Metadata (`device.self.get` + `core.capabilities`) cache lifetime per host.
pub const ACCESS_CACHE_TTL_MS: u64 = 5 * 60 * 1000;
/// Profile document reload cadence.
pub const PROFILE_RELOAD_INTERVAL_MS: u64 = 30 * 1000;
/// Bounded wait for a foreground RPC call.
pub const DEFAULT_RPC_TIMEOUT_MS: u64 = 30 * 1000;
/// Bounded wait for `RuntimeRpcBusy` retry inside the router.
pub const BUSY_RETRY_BUDGET_MS: u64 = 15 * 1000;
/// Bounded initial connection wait on first lazy access when a host is connecting.
pub const INITIAL_CONNECT_WAIT_MS: u64 = 2 * 500;
/// Minimum interval between automatic auth re-probes from `readyServiceLocked`
/// for a paired profile in non-revoked `.failed` / `.authentication` state.
pub const AUTH_REPROBE_COOLDOWN_MS: u64 = 2_000;
/// Minimum interval between automatic protocol re-probes from `readyServiceLocked`
/// for a paired profile in `.failed` / `.protocol` state so upgraded or transiently
/// wedged hosts recover cleanly while genuinely incompatible peers stay rejected.
pub const PROTOCOL_REPROBE_COOLDOWN_MS: u64 = 5_000;
/// Minimum interval between idle background watcher polls per host.
pub const WATCHER_MIN_POLL_INTERVAL_MS: u64 = 2_000;
/// Pause between two looks at a call in flight. The shared lane is free meanwhile.
const POLL_INTERVAL_MS: u64 = 20;
/// Pause before asking a host again whose one RPC slot is taken.
const BUSY_RETRY_INTERVAL_MS: u64 = 50;
/// Longest one metadata RPC (`device.self.get`, `core.capabilities`) may take.
pub const META_RPC_TIMEOUT_MS: u64 = 10_000;
/// Longest a host listing waits for metadata. A slower host is listed without
/// it, and its refresh goes on while anything else uses the router.
pub const META_LIST_WAIT_MS: u64 = 2_500;
/// Pause before a failed metadata refresh is tried again.
pub const META_RETRY_DELAY_MS: u64 = 10_000;
/// Longest a bounded call waits behind earlier calls to the same host.
pub const QUEUE_WAIT_MS: u64 = 15_000;
/// Unreachable threshold before a remote crew row shows `unreachable`.
pub const UNREACHABLE_THRESHOLD_MS: i64 = 60 * 1000;

/// Stable structured error codes returned as MCP `isError` payloads.
pub const ErrorCode = enum {
    unknown_host,
    ambiguous_host,
    host_not_ready,
    host_offline,
    host_identity_changed,
    host_access_revoked,
    host_permission_denied,
    companion_restricted,
    companion_caller_required,
    remote_hosts_disabled,
    not_supported_on_host,

    pub fn wireName(self: ErrorCode) []const u8 {
        return @tagName(self);
    }

    pub fn defaultRetryable(self: ErrorCode) bool {
        return switch (self) {
            .host_offline => true,
            else => false,
        };
    }
};

pub const HostCandidate = struct {
    runtime_id: ?[]const u8 = null,
    profile_id: []const u8,
    label: []const u8,
};

pub const StructuredError = struct {
    code: ErrorCode,
    message: []const u8,
    retryable: bool = false,
    reason: ?[]const u8 = null,
    missing_scope: ?[]const u8 = null,
    candidates: []const HostCandidate = &.{},

    pub fn jsonStringify(self: StructuredError, s: anytype) !void {
        try s.beginObject();
        try s.objectField("ok");
        try s.write(false);
        try s.objectField("error");
        try s.beginObject();
        try s.objectField("code");
        try s.write(self.code.wireName());
        try s.objectField("message");
        try s.write(self.message);
        try s.objectField("retryable");
        try s.write(self.retryable);
        if (self.reason) |reason| {
            try s.objectField("reason");
            try s.write(reason);
        }
        if (self.missing_scope) |scope| {
            try s.objectField("missing_scope");
            try s.write(scope);
        }
        if (self.candidates.len > 0) {
            try s.objectField("candidates");
            try s.write(self.candidates);
        }
        try s.endObject();
        try s.endObject();
    }
};

/// Host descriptor attached to every remote tool result (`host: { runtime_id, label }`).
pub const HostTag = struct {
    runtime_id: []const u8,
    label: []const u8,
};

/// One row returned by `list_hosts`. Never contains credentials, tokens, or URLs.
pub const HostInfo = struct {
    local: bool = false,
    runtime_id: ?[]const u8 = null,
    instance_id: ?[]const u8 = null,
    profile_id: ?[]const u8 = null,
    label: []const u8,
    phase: []const u8,
    ready: bool,
    failure: ?[]const u8 = null,
    capabilities: []const []const u8 = &.{},
    scopes: []const []const u8 = &.{},
    preset: ?[]const u8 = null,
    max_access_mode: ?[]const u8 = null,
    usable_tools: []const []const u8 = &.{},
    restricted: bool = false,
};

/// Resolved non-local target ready for policy checks and RPC dispatch.
pub const ResolvedHost = struct {
    profile_id: []const u8,
    runtime_id: ?[]const u8,
    instance_id: ?[]const u8,
    label: []const u8,
    phase: []const u8,
    ready: bool,
    not_ready_reason: ?[]const u8 = null,
    offline: bool = false,
    identity_changed: bool = false,
    access_revoked: bool = false,
    capabilities: []const []const u8 = &.{},
    scopes: []const []const u8 = &.{},
    scope_mask: u16 = 0,
    access_known: bool = false,
    /// False until the host has answered `core.capabilities`; an empty list
    /// then means "not asked yet", not "supports nothing".
    capabilities_known: bool = false,
    /// The last metadata refresh got no answer although the host is connected.
    meta_failed: bool = false,
    preset: ?[]const u8 = null,
    max_access_mode: ?[]const u8 = null,
};

pub const HostSelection = union(enum) {
    local,
    remote: ResolvedHost,
    err: StructuredError,
};

/// Static RPC allowlist for daemon A's host router. Kept separate from
/// `web_runtime.allowedMethod` so neither surface silently widens the other.
pub const ALLOWED_RPC_METHODS = [_][]const u8{
    // Discovery, capabilities, and provider inventory on B
    "core.status",
    "core.capabilities",
    "device.self.get",
    "provider.models.list",
    "providers.status",
    // Machine status and usage of B itself. `machines.overview` and
    // `usage.overview` stay out: B's own machines are not A's to see.
    "host.metrics",
    "usage.summary",
    "providers.usage",
    // Covered read tools
    "workspace.list",
    "chat.thread.list",
    "chat.thread.get",
    "chat.message.list",
    "chat.message.search",
    "issue.list",
    "issue.view",
    "schedule.list",
    // Covered delegation, control, and watcher RPCs
    "chat.thread.upsert",
    "chat.turn.start",
    "chat.turn.tail",
    "chat.turn.list",
    "chat.turn.approve",
    "chat.turn.cancel",
    "chat.tasks.get",
    "chat.tasks.watch",
};

/// Returns true only when `method` is explicitly permitted by the host router.
pub fn isAllowedRpc(method: []const u8) bool {
    for (ALLOWED_RPC_METHODS) |allowed| {
        if (std.mem.eql(u8, method, allowed)) return true;
    }
    return false;
}

pub const CoveredTool = struct {
    name: []const u8,
    /// Scope required on B; null means local-only (e.g. `list_linked_chats`).
    required_scope: ?access_protocol.Scope,
    /// Required capability on B if the tool needs an optional feature.
    required_capability: ?[]const u8 = null,
};

/// Exactly the MCP tools that accept the optional `host` argument.
pub const COVERED_TOOLS = [_]CoveredTool{
    .{ .name = "list_workspaces", .required_scope = .repository_read },
    .{ .name = "list_chat_threads", .required_scope = .chat_read },
    .{ .name = "read_chat_thread", .required_scope = .chat_read },
    .{ .name = "open_chat", .required_scope = .chat_write },
    .{ .name = "send_chat_message", .required_scope = .chat_write },
    .{ .name = "tail_chat_turn", .required_scope = .chat_read },
    .{ .name = "approve_chat_turn", .required_scope = .chat_write },
    .{ .name = "stop_chat_turn", .required_scope = .chat_write },
    .{ .name = "list_linked_chats", .required_scope = null },
    .{ .name = "clear_linked_chats", .required_scope = null },
    .{ .name = "list_issues", .required_scope = .repository_read, .required_capability = headless.protocol.ISSUES_CAPABILITY },
    .{ .name = "read_issue", .required_scope = .repository_read, .required_capability = headless.protocol.ISSUES_CAPABILITY },
    .{ .name = "list_schedules", .required_scope = .chat_read },
};

pub fn findCoveredTool(tool_name: []const u8) ?CoveredTool {
    for (COVERED_TOOLS) |tool| {
        if (std.mem.eql(u8, tool.name, tool_name)) return tool;
    }
    return null;
}

pub fn isCoveredTool(tool_name: []const u8) bool {
    return findCoveredTool(tool_name) != null;
}

/// Returns the scope required on B for a covered tool (null if local-only or unknown).
pub fn toolRequiredScope(tool_name: []const u8) ?access_protocol.Scope {
    const tool = findCoveredTool(tool_name) orelse return null;
    return tool.required_scope;
}

/// Computes the list of remote-capable tools permitted by `scope_mask` (and optional capabilities).
pub fn usableToolsAlloc(
    allocator: std.mem.Allocator,
    scope_mask: u16,
    capabilities: []const []const u8,
) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    for (COVERED_TOOLS) |tool| {
        const req_scope = tool.required_scope orelse {
            try out.append(allocator, tool.name);
            continue;
        };
        if ((scope_mask & access_protocol.scopeBit(req_scope)) == 0) continue;
        if (tool.required_capability) |req_cap| {
            if (capabilities.len > 0 and !containsString(capabilities, req_cap)) continue;
        }
        try out.append(allocator, tool.name);
    }
    return out.toOwnedSlice(allocator);
}

pub fn containsString(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// Returns true when the feature kill switch allows remote hosts (default: true).
pub fn isEnvEnabled() bool {
    const raw = getenvSlice(ENV_REMOTE_HOSTS) orelse return true;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return true;
    return !std.mem.eql(u8, trimmed, "0") and !std.ascii.eqlIgnoreCase(trimmed, "false");
}

fn getenvSlice(name: []const u8) ?[]const u8 {
    if (builtin.os.tag == .windows) return null;
    var buf: [128]u8 = undefined;
    if (name.len >= buf.len) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    const value = std.c.getenv(buf[0..name.len :0]) orelse return null;
    return std.mem.sliceTo(value, 0);
}

/// Pure host selector resolution.
///
/// - `null`, `""`, or `"local"` selects `.local`.
/// - Any other value MUST match a paired host by exact `runtime_id`, exact
///   `profile_id`, or unique case-insensitive `label`.
/// - Errors NEVER fall back to `.local`.
pub fn resolveSelector(
    arena: std.mem.Allocator,
    hosts: []const ResolvedHost,
    raw_host: ?[]const u8,
) !HostSelection {
    const raw = raw_host orelse return .local;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "local")) return .local;

    // 1. Exact runtime_id match.
    for (hosts) |host| {
        if (host.runtime_id) |rid| {
            if (std.mem.eql(u8, rid, trimmed)) return .{ .remote = host };
        }
    }
    // 2. Exact profile_id match.
    for (hosts) |host| {
        if (std.mem.eql(u8, host.profile_id, trimmed)) return .{ .remote = host };
    }
    // 3. Case-insensitive label match (must be unique).
    var matches: std.ArrayList(ResolvedHost) = .empty;
    for (hosts) |host| {
        if (std.ascii.eqlIgnoreCase(host.label, trimmed)) {
            try matches.append(arena, host);
        }
    }
    if (matches.items.len == 1) return .{ .remote = matches.items[0] };
    if (matches.items.len > 1) {
        var candidates: std.ArrayList(HostCandidate) = .empty;
        for (matches.items) |m| {
            try candidates.append(arena, .{
                .runtime_id = m.runtime_id,
                .profile_id = m.profile_id,
                .label = m.label,
            });
        }
        return .{ .err = .{
            .code = .ambiguous_host,
            .message = try std.fmt.allocPrint(
                arena,
                "Multiple paired hosts match \"{s}\". Specify a runtime_id or profile_id from list_hosts.",
                .{trimmed},
            ),
            .retryable = false,
            .candidates = candidates.items,
        } };
    }
    return .{ .err = .{
        .code = .unknown_host,
        .message = try std.fmt.allocPrint(
            arena,
            "No paired host matches \"{s}\". Call list_hosts to see available machines.",
            .{trimmed},
        ),
        .retryable = false,
    } };
}

/// Validates that a resolved host is ready to accept an RPC call, returning a
/// structured error if not. Never falls back to local.
pub fn validateHostReady(arena: std.mem.Allocator, host: ResolvedHost) !?StructuredError {
    if (host.access_revoked) {
        return .{
            .code = .host_access_revoked,
            .message = try std.fmt.allocPrint(
                arena,
                "Access to host \"{s}\" was revoked. Re-pair this machine on {s} to restore access.",
                .{ host.label, host.label },
            ),
            .retryable = false,
        };
    }
    if (host.identity_changed) {
        return .{
            .code = .host_identity_changed,
            .message = try std.fmt.allocPrint(
                arena,
                "Host \"{s}\" presented a different runtime identity than pinned. Verify and re-trust the connection before calling it.",
                .{host.label},
            ),
            .retryable = false,
        };
    }
    if (host.offline) {
        return .{
            .code = .host_offline,
            .message = try std.fmt.allocPrint(
                arena,
                "Host \"{s}\" is currently offline or unreachable. Check that Verde is running there and retry.",
                .{host.label},
            ),
            .retryable = true,
        };
    }
    if (!host.ready) {
        const reason = host.not_ready_reason orelse "connecting";
        const message = if (std.mem.eql(u8, reason, "credential_unavailable"))
            try std.fmt.allocPrint(
                arena,
                "Host \"{s}\" is not ready because its device credential is unavailable to the background daemon. Open Verde on this computer to unlock the credential or re-pair with an OS keyring.",
                .{host.label},
            )
        else if (std.mem.eql(u8, reason, "identity_verification_required"))
            try std.fmt.allocPrint(
                arena,
                "Host \"{s}\" requires identity verification. Open Verde on this computer to trust the host's identity pin.",
                .{host.label},
            )
        else if (std.mem.eql(u8, reason, "unsupported"))
            try std.fmt.allocPrint(
                arena,
                "Host \"{s}\" uses an unsupported transport or protocol version.",
                .{host.label},
            )
        else if (std.mem.eql(u8, reason, "authentication_retry_required"))
            try std.fmt.allocPrint(
                arena,
                "Host \"{s}\" needs to refresh its session authentication and is not ready yet. Retry shortly.",
                .{host.label},
            )
        else if (std.mem.eql(u8, reason, "failed"))
            try std.fmt.allocPrint(
                arena,
                "Host \"{s}\" failed to connect and is not ready yet. Check the host connection and retry.",
                .{host.label},
            )
        else
            try std.fmt.allocPrint(
                arena,
                "Host \"{s}\" is still connecting and not ready yet. Try again shortly.",
                .{host.label},
            );
        return .{
            .code = .host_not_ready,
            .message = message,
            .retryable = std.mem.eql(u8, reason, "connecting") or
                std.mem.eql(u8, reason, "authentication_retry_required") or
                std.mem.eql(u8, reason, "failed"),
            .reason = reason,
        };
    }
    return null;
}

pub fn permissionDeniedError(
    arena: std.mem.Allocator,
    host_label: []const u8,
    missing_scope: access_protocol.Scope,
) !StructuredError {
    const scope_name = missing_scope.wireName();
    return .{
        .code = .host_permission_denied,
        .message = try std.fmt.allocPrint(
            arena,
            "Host \"{s}\" denied this action (missing scope \"{s}\"). You can change this device's access preset on {s}.",
            .{ host_label, scope_name, host_label },
        ),
        .retryable = false,
        .missing_scope = scope_name,
    };
}

pub fn companionCallerRequiredError() StructuredError {
    return .{
        .code = .companion_caller_required,
        .message = "Remote host access is available only to verified Verde companions.",
        .retryable = false,
    };
}

pub fn remoteHostsDisabledError() StructuredError {
    return .{
        .code = .remote_hosts_disabled,
        .message = "Remote host access is disabled (VERDE_REMOTE_HOSTS=0).",
        .retryable = false,
    };
}

pub fn companionRestrictedError(arena: std.mem.Allocator, message: []const u8) !StructuredError {
    return .{
        .code = .companion_restricted,
        .message = try arena.dupe(u8, message),
        .retryable = false,
    };
}

pub fn notSupportedOnHostError(arena: std.mem.Allocator, host_label: []const u8, feature: []const u8) !StructuredError {
    return .{
        .code = .not_supported_on_host,
        .message = try std.fmt.allocPrint(
            arena,
            "Host \"{s}\" does not advertise support for {s}. Update Verde on {s} to use this feature.",
            .{ host_label, feature, host_label },
        ),
        .retryable = false,
    };
}

// ---- Host metadata cache & revocation tracking ---------------------------------

const CachedHostMeta = struct {
    fetched_at_ms: u64 = 0,
    capabilities: std.ArrayList([]u8) = .empty,
    scopes: std.ArrayList([]u8) = .empty,
    scope_mask: u16 = 0,
    access_known: bool = false,
    capabilities_known: bool = false,
    /// Set while the last refresh got no answer; the next one waits until then.
    retry_after_ms: ?u64 = null,
    /// A listing already waited in vain for this host to connect. Further
    /// listings do not, until it has been ready again.
    connect_wait_spent: bool = false,
    preset: ?[]u8 = null,
    max_access_mode: ?[]u8 = null,
    device_id: ?[]u8 = null,
    revoked: bool = false,
    watcher_next_poll_ms: u64 = 0,
    watcher_failures: u8 = 0,
    last_auth_reprobe_ms: u64 = 0,
    last_protocol_reprobe_ms: ?u64 = null,

    fn deinit(self: *CachedHostMeta, allocator: std.mem.Allocator) void {
        for (self.capabilities.items) |item| allocator.free(item);
        self.capabilities.deinit(allocator);
        for (self.scopes.items) |item| allocator.free(item);
        self.scopes.deinit(allocator);
        if (self.preset) |value| allocator.free(value);
        if (self.max_access_mode) |value| allocator.free(value);
        if (self.device_id) |value| allocator.free(value);
        self.* = .{};
    }

    fn clearMetaKeepRevocation(self: *CachedHostMeta, allocator: std.mem.Allocator) void {
        for (self.capabilities.items) |item| allocator.free(item);
        self.capabilities.clearRetainingCapacity();
        for (self.scopes.items) |item| allocator.free(item);
        self.scopes.clearRetainingCapacity();
        self.scope_mask = 0;
        self.access_known = false;
        self.capabilities_known = false;
        self.retry_after_ms = null;
        if (self.preset) |value| allocator.free(value);
        self.preset = null;
        if (self.max_access_mode) |value| allocator.free(value);
        self.max_access_mode = null;
        self.fetched_at_ms = 0;
    }
};

const CachedCredential = struct {
    profile_id: []u8,
    credential: []u8,

    fn deinit(self: *CachedCredential, allocator: std.mem.Allocator) void {
        allocator.free(self.profile_id);
        std.crypto.secureZero(u8, self.credential);
        allocator.free(self.credential);
        self.* = undefined;
    }
};

// ---- Two-lane runtime router ----------------------------------------------------

pub const ClockFn = *const fn (?*anyopaque) u64;

pub const Config = struct {
    /// Explicit profile store path; null uses `VERDE_RUNTIME_PROFILES_PATH` or default.
    profile_path: ?[]const u8 = null,
    /// Injected runtime service dependencies (defaults to system transports & OS keyring).
    dependencies: Service.Dependencies = .{},
    /// Optional kill-switch override for unit tests.
    enabled_override: ?bool = null,
    /// Optional monotonic/wall clock override (ms) for deterministic backoff/timeout tests.
    clock_ctx: ?*anyopaque = null,
    clock_fn: ?ClockFn = null,
    /// Optional busy-retry budget override (ms) for fast unit tests.
    busy_retry_budget_ms: u64 = BUSY_RETRY_BUDGET_MS,
    /// Optional initial connect wait override (ms).
    initial_connect_wait_ms: u64 = INITIAL_CONNECT_WAIT_MS,
    /// Optional cooldown between automatic auth re-probes in `readyServiceLocked` (ms).
    auth_reprobe_cooldown_ms: u64 = AUTH_REPROBE_COOLDOWN_MS,
    /// Optional cooldown between automatic protocol re-probes in `readyServiceLocked` (ms).
    protocol_reprobe_cooldown_ms: u64 = PROTOCOL_REPROBE_COOLDOWN_MS,
    /// Optional RPC timeout override (ms).
    rpc_timeout_ms: u64 = DEFAULT_RPC_TIMEOUT_MS,
};

pub const LaneKind = enum { foreground, background };

/// FIFO ticket mutex for uncancelable router critical sections.
/// Later arrivals (whether foreground or background) cannot barge ahead of or
/// starve an already-enrolled waiter.
const FifoMutex = struct {
    next_ticket: std.atomic.Value(u32) = .init(0),
    serving: std.atomic.Value(u32) = .init(0),

    fn lock(self: *FifoMutex) void {
        const ticket = self.next_ticket.fetchAdd(1, .seq_cst);
        var current = self.serving.load(.seq_cst);
        if (current == ticket) return;
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        while (current != ticket) {
            io.futexWaitUncancelable(u32, &self.serving.raw, current);
            current = self.serving.load(.acquire);
        }
    }

    fn unlock(self: *FifoMutex) void {
        std.debug.assert(self.serving.load(.monotonic) != self.next_ticket.load(.monotonic));
        const prev = self.serving.fetchAdd(1, .seq_cst);
        const next = prev +% 1;
        if (self.next_ticket.load(.seq_cst) != next) {
            var threaded = std.Io.Threaded.init_single_threaded;
            // A futex wake need not pick the next ticket; wake all so the
            // waiter holding `next` is guaranteed to proceed.
            threaded.io().futexWake(u32, &self.serving.raw, std.math.maxInt(u32));
        }
    }
};

/// One RPC to one host as a state machine. It is advanced only under the lane
/// mutex and never sleeps there, so calls to other hosts go on in between.
/// Must not move while it is queued.
const CallTask = struct {
    profile_id: []const u8,
    expected_runtime_id: []const u8,
    expected_instance_id: ?[]const u8 = null,
    method: []const u8,
    params: std.json.Value,
    /// Bounds the call once it is first in line for its host. Null keeps the
    /// router's own busy-retry and RPC limits only.
    timeout_ms: ?u64 = null,

    next: ?*CallTask = null,
    state: State = .new,
    /// When a bounded call stops waiting behind earlier calls to its host.
    queue_deadline: u64 = 0,
    deadline: ?u64 = null,
    busy_deadline: u64 = 0,
    stale_bearer_retries: u8 = 0,
    auth_reprobe_count: u8 = 0,
    connecting_waits: u8 = 0,
    not_ready_retries: u8 = 0,
    result: ?TimedCallError!CallOutcome = null,

    const State = union(enum) {
        new,
        queued,
        /// First in line: look at the host and send, or wait for it.
        start,
        /// Retry from `start` at this time.
        paused: u64,
        settling: Settling,
        in_flight: struct { ticket: Service.RpcTicket, deadline: u64 },
        done,
    };

    /// Waiting for the host to connect, or to sign in again.
    const Settling = struct {
        until: u64,
        /// After a 401 on the call itself: when the host does not come back,
        /// the call fails instead of starting over.
        after_rejected_call: bool = false,
        reprobed: bool = false,
    };

    fn isDone(self: *const CallTask) bool {
        return self.state == .done;
    }

    fn takeResult(self: *CallTask) TimedCallError!CallOutcome {
        const result = self.result.?;
        self.result = null;
        return result;
    }
};

/// Calls to one host run one at a time in arrival order, which is what its one
/// general RPC slot allows. Calls to different hosts run side by side.
const HostQueue = struct {
    head: ?*CallTask = null,
    tail: ?*CallTask = null,
    depth: usize = 0,
    /// An RPC whose caller gave up. It holds the host's slot until its worker
    /// returns; only calls to this same host wait for that.
    abandoned: ?Service.RpcTicket = null,

    fn isIdle(self: *const HostQueue) bool {
        return self.head == null and self.abandoned == null;
    }
};

/// `device.self.get` then `core.capabilities` for one host. Owned by the lane
/// and advanced by whichever thread polls next, so nobody has to wait for it.
const MetaRefresh = struct {
    arena: std.heap.ArenaAllocator,
    profile_id: []const u8,
    runtime_id: []const u8,
    stage: enum { access, capabilities } = .access,
    task: CallTask,
    /// Listings wait for the answer until here, all of them together.
    awaited_until: u64,
    access: Access = .{},

    const Access = struct {
        known: bool = false,
        device_id: ?[]const u8 = null,
        preset: ?[]const u8 = null,
        max_access_mode: ?[]const u8 = null,
        scopes: []const []const u8 = &.{},
        scope_mask: u16 = 0,
    };

    fn destroy(self: *MetaRefresh, allocator: std.mem.Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }
};

const Lane = struct {
    /// Guards everything here, including all use of `service`. Held only for
    /// short steps, never while waiting for a host.
    mutex: FifoMutex = .{},
    service: ?Service = null,
    /// Keyed by `profile_id`; a host is listed only while it has calls or an
    /// abandoned RPC.
    hosts: std.StringHashMapUnmanaged(HostQueue) = .empty,
    /// Metadata refreshes under way, keyed by their own `profile_id`.
    refreshes: std.StringHashMapUnmanaged(*MetaRefresh) = .empty,
    profiles_refreshed_at: u64 = 0,

    fn deinit(self: *Lane, allocator: std.mem.Allocator) void {
        if (self.service) |*svc| svc.deinit();
        self.service = null;
        var hosts = self.hosts.keyIterator();
        while (hosts.next()) |key| allocator.free(key.*);
        self.hosts.deinit(allocator);
        self.hosts = .empty;
        var refreshes = self.refreshes.valueIterator();
        while (refreshes.next()) |refresh| refresh.*.destroy(allocator);
        self.refreshes.deinit(allocator);
        self.refreshes = .empty;
        self.profiles_refreshed_at = 0;
    }
};

pub const CallError = error{
    OutOfMemory,
    RemoteHostsDisabled,
    UnsupportedRemoteMethod,
    UnknownHost,
    HostNotReady,
    HostOffline,
    HostIdentityChanged,
    HostInstanceChanged,
    HostAccessRevoked,
    HostPermissionDenied,
    RemoteRequestCanceled,
};

/// What a bounded call can also end with.
pub const TimedCallError = CallError || error{
    /// The host is connected but did not answer in time.
    HostTimedOut,
    /// Earlier calls to this host took all the time; it was never asked.
    HostBusy,
};

pub const CallOutcome = struct {
    /// Raw JSON-RPC response text from B. Caller frees with allocator.
    json: []u8,
    /// Non-null when B returned a JSON-RPC error object.
    rpc_error_code: ?[]u8 = null,
    rpc_error_message: ?[]u8 = null,

    pub fn deinit(self: *CallOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.json);
        if (self.rpc_error_code) |v| allocator.free(v);
        if (self.rpc_error_message) |v| allocator.free(v);
        self.* = undefined;
    }
};

pub const FanOutTarget = struct {
    profile_id: []const u8,
    expected_runtime_id: []const u8,
    expected_instance_id: ?[]const u8 = null,
    method: []const u8,
    params: std.json.Value,
    /// Counts from when the call is first in line for its host.
    timeout_ms: u64,
};

/// Receives each answer as soon as it is there, on the thread in `fanOut` and
/// with no router lock held. Owns the outcome (router allocator).
pub const FanOutSink = struct {
    context: *anyopaque,
    on_result: *const fn (context: *anyopaque, index: usize, result: TimedCallError!CallOutcome) void,
};

/// One saved profile, without its address or credentials.
pub const SavedProfile = struct {
    profile_id: []const u8,
    label: []const u8,
    runtime_id: ?[]const u8 = null,
    /// Reached with an admin token over SSH, which only the desktop app opens.
    needs_app: bool = false,
};

pub const ListOptions = struct {
    force_reload: bool = false,
    /// Longest wait for connecting hosts; null uses the router's setting.
    connect_wait_ms: ?u64 = null,
    meta_wait_ms: u64 = META_LIST_WAIT_MS,
    /// Ends the waiting early, with whatever is known by then.
    cancel: ?*const std.atomic.Value(bool) = null,

    fn isCanceled(self: ListOptions) bool {
        const flag = self.cancel orelse return false;
        return flag.load(.acquire);
    }
};

pub const Router = struct {
    allocator: std.mem.Allocator,
    threaded: std.Io.Threaded,
    config: Config = .{},
    owned_profile_path: ?[]u8 = null,
    /// Single shared `Service` lane so one `device_id` owns one bearer session
    /// on B's gateway (avoiding `PairCredentialManager` per-device slot eviction).
    /// `lane.mutex` uses FIFO ticket admission so neither newer foreground nor
    /// newer background arrivals can barge ahead of or starve older waiters.
    /// It is released between polls; order among calls to one host is kept by
    /// that host's `HostQueue`.
    lane: Lane = .{},
    cache_mutex: FifoMutex = .{},
    meta_by_profile: std.StringHashMapUnmanaged(CachedHostMeta) = .empty,
    /// Test/hermetic memory-only device credentials to hydrate whenever a lane initializes.
    injected_credentials: std.ArrayListUnmanaged(CachedCredential) = .empty,
    /// Counts how many times a lane actually initialized its Service (for lazy-start assertions).
    service_init_count: std.atomic.Value(u32) = .init(0),
    /// Counts total RPC calls dispatched to B (for zero-RPC / bounded-retry assertions).
    dispatched_rpc_count: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: std.mem.Allocator, config: Config) Router {
        return .{
            .allocator = allocator,
            .threaded = .init(allocator, .{}),
            .config = config,
        };
    }

    pub fn deinit(self: *Router) void {
        self.lane.deinit(self.allocator);
        var it = self.meta_by_profile.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.meta_by_profile.deinit(self.allocator);
        for (self.injected_credentials.items) |*cred| cred.deinit(self.allocator);
        self.injected_credentials.deinit(self.allocator);
        if (self.owned_profile_path) |path| self.allocator.free(path);
        self.threaded.deinit();
        self.* = undefined;
    }

    pub fn isEnabled(self: *const Router) bool {
        if (self.config.enabled_override) |override| return override;
        return isEnvEnabled();
    }

    pub fn nowMs(self: *Router) u64 {
        if (self.config.clock_fn) |clock_fn| return clock_fn(self.config.clock_ctx);
        return self.realNowMs();
    }

    fn realNowMs(self: *Router) u64 {
        return @intCast(std.Io.Clock.awake.now(self.threaded.io()).toMilliseconds());
    }

    /// Reconfigures the router before first use (or resets active lanes).
    /// Used by hermetic integration tests to inject temp profile store + backends.
    pub fn configureForTest(self: *Router, config: Config) !void {
        self.lane.mutex.lock();
        defer self.lane.mutex.unlock();
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();

        self.lane.deinit(self.allocator);
        var it = self.meta_by_profile.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.meta_by_profile.clearRetainingCapacity();
        if (self.owned_profile_path) |old| self.allocator.free(old);
        self.owned_profile_path = if (config.profile_path) |p| try self.allocator.dupe(u8, p) else null;
        self.config = config;
        self.config.profile_path = self.owned_profile_path;
        self.service_init_count.store(0, .release);
        self.dispatched_rpc_count.store(0, .release);
    }

    /// Injects a paired device credential into memory for hermetic tests
    /// (`durable_credentials = false`) without touching the OS keyring.
    pub fn hydrateDeviceCredential(self: *Router, profile_id: []const u8, credential: []const u8) !void {
        {
            self.cache_mutex.lock();
            defer self.cache_mutex.unlock();
            var replaced = false;
            for (self.injected_credentials.items) |*item| {
                if (std.mem.eql(u8, item.profile_id, profile_id)) {
                    std.crypto.secureZero(u8, item.credential);
                    self.allocator.free(item.credential);
                    item.credential = try self.allocator.dupe(u8, credential);
                    replaced = true;
                    break;
                }
            }
            if (!replaced) {
                const pid = try self.allocator.dupe(u8, profile_id);
                errdefer self.allocator.free(pid);
                const cred = try self.allocator.dupe(u8, credential);
                errdefer self.allocator.free(cred);
                try self.injected_credentials.append(self.allocator, .{ .profile_id = pid, .credential = cred });
            }
            if (self.meta_by_profile.getPtr(profile_id)) |meta| {
                meta.revoked = false;
                meta.clearMetaKeepRevocation(self.allocator);
            }
        }
        // Hydrate the shared lane if already initialized and enable the profile.
        {
            self.lane.mutex.lock();
            defer self.lane.mutex.unlock();
            if (self.lane.service) |*svc| {
                svc.runtime_manager.hydrateDeviceCredential(profile_id, credential) catch {};
                svc.runtime_manager.enable(profile_id, self.nowMs()) catch {};
            }
        }
    }

    /// Clears a host's revocation latch (e.g. after re-pair) and forces metadata refresh.
    pub fn invalidateHostCache(self: *Router, profile_id: []const u8, clear_revoked: bool) void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        if (self.meta_by_profile.getPtr(profile_id)) |meta| {
            if (clear_revoked) meta.revoked = false;
            meta.clearMetaKeepRevocation(self.allocator);
        }
    }

    /// Marks a host as `access_revoked` so no further RPCs are sent with the dead credential.
    pub fn markHostRevoked(self: *Router, profile_id: []const u8) void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const entry = self.ensureMetaEntryLocked(profile_id) catch return;
        entry.revoked = true;
        entry.clearMetaKeepRevocation(self.allocator);
    }

    pub fn isHostRevoked(self: *Router, profile_id: []const u8) bool {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const meta = self.meta_by_profile.get(profile_id) orelse return false;
        return meta.revoked;
    }

    /// Reads the profile JSON document without initializing any runtime Service
    /// or touching the OS credential store. Returns true iff at least one paired
    /// or connect profile exists on disk.
    pub fn hasAnyPairedProfileOnDisk(self: *Router) bool {
        if (!self.isEnabled()) return false;
        const path = self.resolveProfilePathAlloc() catch return false;
        defer self.allocator.free(path);
        var loaded = profiles.loadAtPath(self.allocator, self.threaded.io(), path) catch return false;
        defer loaded.deinit(self.allocator);
        for (loaded.items) |item| {
            if (item.access == .paired_device or item.access == .connect) return true;
        }
        return false;
    }

    /// Checks whether `profile_id` still exists in the profile store on disk
    /// without touching the OS credential store.
    pub fn hasProfileOnDisk(self: *Router, profile_id: []const u8) bool {
        const path = self.resolveProfilePathAlloc() catch return true;
        defer self.allocator.free(path);
        var loaded = profiles.loadAtPath(self.allocator, self.threaded.io(), path) catch return true;
        defer loaded.deinit(self.allocator);
        for (loaded.items) |item| {
            if (std.mem.eql(u8, item.id, profile_id)) return true;
        }
        return false;
    }

    /// Returns true if the cached capability list for `profile_id` includes `cap`.
    pub fn hostHasCapability(self: *Router, profile_id: []const u8, cap: []const u8) bool {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const meta = self.meta_by_profile.get(profile_id) orelse return false;
        for (meta.capabilities.items) |item| {
            if (std.mem.eql(u8, item, cap)) return true;
        }
        return false;
    }

    /// Ensures cached capabilities/scopes exist for `profile_id` on `lane_kind`
    /// if never fetched (e.g. after daemon restart before any foreground call).
    pub fn ensureHostMeta(self: *Router, lane_kind: LaneKind, profile_id: []const u8, expected_runtime_id: []const u8) void {
        if (!self.metaNeedsRefresh(profile_id, self.nowMs())) return;
        self.runMetaRefresh(self.lanePtr(lane_kind), profile_id, expected_runtime_id) catch {};
    }

    /// Exponential backoff delay (2s, 4s, 8s, 16s, 30s cap) matching reconnectDelayMs shape.
    pub fn watcherPollDelayMs(failures: u8) u64 {
        if (failures == 0) return WATCHER_MIN_POLL_INTERVAL_MS;
        const shift: u6 = @intCast(@min(failures, 4));
        return @min(WATCHER_MIN_POLL_INTERVAL_MS << shift, 30_000);
    }

    pub fn watcherShouldPoll(self: *Router, profile_id: []const u8, now: u64) bool {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const meta = self.meta_by_profile.get(profile_id) orelse return true;
        return now >= meta.watcher_next_poll_ms;
    }

    pub fn watcherNoteSuccess(self: *Router, profile_id: []const u8, now: u64) void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const entry = self.ensureMetaEntryLocked(profile_id) catch return;
        entry.watcher_failures = 0;
        entry.watcher_next_poll_ms = now + WATCHER_MIN_POLL_INTERVAL_MS;
    }

    pub fn watcherNoteFailure(self: *Router, profile_id: []const u8, now: u64) void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const entry = self.ensureMetaEntryLocked(profile_id) catch return;
        entry.watcher_failures = @min(entry.watcher_failures +| 1, 8);
        entry.watcher_next_poll_ms = now + watcherPollDelayMs(entry.watcher_failures);
    }

    fn ensureMetaEntryLocked(self: *Router, profile_id: []const u8) !*CachedHostMeta {
        if (self.meta_by_profile.getPtr(profile_id)) |existing| return existing;
        const owned_key = try self.allocator.dupe(u8, profile_id);
        errdefer self.allocator.free(owned_key);
        try self.meta_by_profile.put(self.allocator, owned_key, .{});
        return self.meta_by_profile.getPtr(owned_key).?;
    }

    /// Resolves the runtime profiles JSON path owned by this router.
    pub fn profilePathAlloc(self: *Router, allocator: std.mem.Allocator) ![]u8 {
        if (self.config.profile_path) |explicit| return allocator.dupe(u8, explicit);
        if (getenvSlice(ENV_PROFILES_PATH)) |env_path| {
            if (env_path.len > 0) return allocator.dupe(u8, env_path);
        }
        return profiles.pathAlloc(allocator);
    }

    /// Exchanges a one-time peer-introduction grant directly with target host B
    /// over B's HTTPS endpoint (or the injected `access_backend` in hermetic tests).
    pub fn exchangePeerGrantAlloc(
        self: *Router,
        allocator: std.mem.Allocator,
        https_url: []const u8,
        body: []const u8,
    ) pair_client.Error![]u8 {
        const backend = self.config.dependencies.access_backend;
        return backend.call(
            backend.context,
            allocator,
            .{ .direct_https = https_url },
            access_protocol.HTTP_PAIR_EXCHANGE_PATH,
            null,
            body,
        );
    }

    /// Persists a newly exchanged peer device credential in the OS keyring
    /// (when `durable_credentials == true`) or in memory (hermetic test mode)
    /// and hydrates any live `runtime.Service` lane.
    pub fn storeIntroducedPeerCredential(self: *Router, profile_id: []const u8, credential: []const u8) !void {
        if (self.config.dependencies.durable_credentials) {
            const io = self.threaded.io();
            var creds = credential_store.Store.init(self.allocator, io);
            defer creds.deinit();
            const ref = try credential_store.deviceRefAlloc(self.allocator, profile_id);
            defer self.allocator.free(ref);
            creds.put(ref, credential) catch |err| {
                log.warn("peer intro keyring store failed (falling back to memory): {s}", .{@errorName(err)});
            };
        }
        try self.hydrateDeviceCredential(profile_id, credential);
    }

    pub fn resolveProfilePathAlloc(self: *Router) ![]u8 {
        return self.profilePathAlloc(self.allocator);
    }

    fn lanePtr(self: *Router, _: LaneKind) *Lane {
        return &self.lane;
    }

    /// Must be called with `lane.mutex` held, and holds it only for as long as
    /// starting the service or reading the profiles takes: connecting hosts
    /// are waited for in `settleConnecting`.
    fn readyServiceLocked(self: *Router, lane: *Lane, force_reload: bool) !*Service {
        var just_initialized = false;
        if (lane.service == null) {
            const path = try self.resolveProfilePathAlloc();
            defer self.allocator.free(path);
            lane.service = try Service.init(self.allocator, self.threaded.io(), path, self.config.dependencies);
            lane.profiles_refreshed_at = self.nowMs();
            _ = self.service_init_count.fetchAdd(1, .acq_rel);
            just_initialized = true;
            // Apply any memory-injected credentials (hermetic test mode).
            self.applyInjectedCredentialsLocked(&lane.service.?);
        }
        const service = &lane.service.?;
        const now = self.nowMs();
        if (!just_initialized and (force_reload or now -| lane.profiles_refreshed_at > PROFILE_RELOAD_INTERVAL_MS)) {
            service.reloadProfiles() catch |err| {
                log.warn("remote hosts profile reload failed: {s}", .{@errorName(err)});
            };
            self.applyInjectedCredentialsLocked(service);
            lane.profiles_refreshed_at = now;
        }
        try service.poll(self.nowMs());
        self.reapAbandonedLocked(lane, service);
        _ = self.recoverAuthFailuresLocked(service);
        _ = self.recoverProtocolFailuresLocked(service);
        self.stepRefreshesLocked(lane, service);
        self.observeSettledSnapshotsLocked(service);
        return service;
    }

    /// One look at every connection and refresh, for loops that already
    /// started the service. Null when it went away meanwhile.
    fn pollLocked(self: *Router, lane: *Lane) ?*Service {
        const service = if (lane.service) |*service| service else return null;
        service.poll(self.nowMs()) catch {};
        self.reapAbandonedLocked(lane, service);
        self.stepRefreshesLocked(lane, service);
        return service;
    }

    fn pause(self: *Router) void {
        std.Io.sleep(self.threaded.io(), .fromMilliseconds(POLL_INTERVAL_MS), .awake) catch {};
    }

    /// Gives connecting hosts a short bounded time, so a listing shows freshly
    /// connected ones. The lane is free between polls, and a host that already
    /// used up its time is not waited for again until it has been ready.
    fn settleConnecting(self: *Router, lane: *Lane, wait_ms: u64, options: ListOptions) void {
        if (wait_ms == 0) return;
        const deadline = self.realNowMs() + wait_ms;
        while (true) {
            {
                lane.mutex.lock();
                defer lane.mutex.unlock();
                const service = self.pollLocked(lane) orelse return;
                const timed_out = self.realNowMs() >= deadline;
                const waiting = self.awaitedConnectingLocked(service, timed_out);
                if (!waiting or timed_out or options.isCanceled()) {
                    self.observeSettledSnapshotsLocked(service);
                    return;
                }
            }
            self.pause();
        }
    }

    /// Whether a host worth waiting for is still connecting; `spend` marks
    /// those as waited for in vain.
    fn awaitedConnectingLocked(self: *Router, service: *const Service, spend: bool) bool {
        const snaps = service.snapshotsAlloc(self.allocator) catch return false;
        defer self.allocator.free(snaps);
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        var waiting = false;
        for (snaps) |snap| {
            if (!isProfileConnecting(snap)) continue;
            const meta = self.ensureMetaEntryLocked(snap.profile_id) catch continue;
            if (meta.connect_wait_spent) continue;
            if (spend) meta.connect_wait_spent = true;
            waiting = true;
        }
        return waiting;
    }

    /// Frees the slots of hosts that have finished an RPC nobody waits for.
    fn reapAbandonedLocked(self: *Router, lane: *Lane, service: *Service) void {
        restart: while (true) {
            var it = lane.hosts.iterator();
            while (it.next()) |entry| {
                const ticket = entry.value_ptr.abandoned orelse continue;
                // An unknown ticket belonged to a profile that is gone.
                const result = service.takeRpcResult(ticket) catch {
                    entry.value_ptr.abandoned = null;
                    if (self.dropIdleHostLocked(lane, entry.key_ptr.*)) continue :restart;
                    continue;
                } orelse continue;
                var owned = result;
                owned.deinit();
                entry.value_ptr.abandoned = null;
                if (self.dropIdleHostLocked(lane, entry.key_ptr.*)) continue :restart;
            }
            return;
        }
    }

    fn dropIdleHostLocked(self: *Router, lane: *Lane, profile_id: []const u8) bool {
        const queue = lane.hosts.getPtr(profile_id) orelse return false;
        if (!queue.isIdle()) return false;
        const removed = lane.hosts.fetchRemove(profile_id) orelse return false;
        self.allocator.free(removed.key);
        return true;
    }

    fn applyInjectedCredentialsLocked(self: *Router, service: *Service) void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const now = self.nowMs();
        for (self.injected_credentials.items) |cred| {
            if (service.snapshot(cred.profile_id)) |snap| {
                if (!snap.device_credential_held or snap.credential_hydration != .loaded) {
                    service.runtime_manager.hydrateDeviceCredential(cred.profile_id, cred.credential) catch continue;
                    service.runtime_manager.enable(cred.profile_id, now) catch {};
                }
            }
        }
    }

    fn isProfileConnecting(snap: Service.Snapshot) bool {
        if (snap.phase == .connecting or snap.phase == .handshaking) return true;
        if (snap.phase == .ready and !snap.execution_ready and snap.failure == null and !snap.identity_pin_required) return true;
        return false;
    }

    /// True when a paired-device profile fell into a non-revoked `.failed` /
    /// `.authentication` state (for example after consecutive stale-bearer 401s
    /// from a co-resident desktop process on an older 1-slot gateway) while
    /// still holding a loaded device credential that can be re-probed safely.
    fn isRecoverableAuthFailure(snap: Service.Snapshot) bool {
        if (snap.access != .paired_device) return false;
        if (snap.phase != .failed) return false;
        if (snap.failure != .authentication) return false;
        if (!snap.manual_retry_available) return false;
        if (!snap.device_credential_held or snap.credential_hydration != .loaded) return false;
        if (snap.failure_reason) |reason| {
            if (reason != .authentication_required) return false;
        }
        return true;
    }

    fn recoverAuthFailuresLocked(self: *Router, service: *Service) bool {
        const snaps = service.snapshotsAlloc(self.allocator) catch return false;
        defer self.allocator.free(snaps);
        const now = self.nowMs();
        var reprobed = false;
        for (snaps) |snap| {
            if (snap.failure_reason != null and snap.failure_reason.? == .device_credential_revoked) {
                self.markHostRevoked(snap.profile_id);
                continue;
            }
            if (!isRecoverableAuthFailure(snap)) continue;
            if (self.isHostRevoked(snap.profile_id)) continue;
            if (!self.claimAuthReprobeWindow(snap.profile_id, now)) continue;
            service.retry(snap.profile_id, now) catch continue;
            reprobed = true;
        }
        return reprobed;
    }

    fn claimAuthReprobeWindow(self: *Router, profile_id: []const u8, now: u64) bool {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const entry = self.ensureMetaEntryLocked(profile_id) catch return false;
        if (entry.revoked) return false;
        if (entry.last_auth_reprobe_ms != 0 and now -| entry.last_auth_reprobe_ms < self.config.auth_reprobe_cooldown_ms) {
            return false;
        }
        entry.last_auth_reprobe_ms = now;
        return true;
    }

    /// True when a paired-device profile is in `.failed` / `.protocol` state
    /// while holding a loaded device credential. Re-probing on a bounded
    /// cooldown lets a peer recover after a transient protocol glitch or
    /// gateway upgrade while still running the full version handshake so
    /// genuinely incompatible protocol versions stay rejected.
    fn isRecoverableProtocolFailure(snap: Service.Snapshot) bool {
        if (snap.access != .paired_device) return false;
        if (snap.phase != .failed) return false;
        if (snap.failure != .protocol) return false;
        if (!snap.manual_retry_available) return false;
        if (!snap.device_credential_held or snap.credential_hydration != .loaded) return false;
        if (snap.failure_reason) |reason| {
            if (reason != .invalid_protocol_response and reason != .wrong_service) return false;
        }
        return true;
    }

    fn recoverProtocolFailuresLocked(self: *Router, service: *Service) bool {
        const snaps = service.snapshotsAlloc(self.allocator) catch return false;
        defer self.allocator.free(snaps);
        const now = self.nowMs();
        var reprobed = false;
        for (snaps) |snap| {
            if (!isRecoverableProtocolFailure(snap)) continue;
            if (self.isHostRevoked(snap.profile_id)) continue;
            if (!self.claimProtocolReprobeWindow(snap.profile_id, now)) continue;
            service.retry(snap.profile_id, now) catch continue;
            reprobed = true;
        }
        return reprobed;
    }

    fn claimProtocolReprobeWindow(self: *Router, profile_id: []const u8, now: u64) bool {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const entry = self.ensureMetaEntryLocked(profile_id) catch return false;
        if (entry.revoked) return false;
        if (entry.last_protocol_reprobe_ms) |prev| {
            if (now -| prev < self.config.protocol_reprobe_cooldown_ms) {
                return false;
            }
        }
        entry.last_protocol_reprobe_ms = now;
        return true;
    }

    fn observeSettledSnapshotsLocked(self: *Router, service: *const Service) void {
        const snaps = service.snapshotsAlloc(self.allocator) catch return;
        defer self.allocator.free(snaps);
        const now = self.nowMs();
        for (snaps) |snap| {
            if (snap.failure_reason != null and snap.failure_reason.? == .device_credential_revoked) {
                self.markHostRevoked(snap.profile_id);
            } else if (snap.execution_ready and snap.failure == null) {
                self.cache_mutex.lock();
                if (self.meta_by_profile.getPtr(snap.profile_id)) |meta| {
                    meta.last_auth_reprobe_ms = 0;
                    meta.last_protocol_reprobe_ms = null;
                    meta.connect_wait_spent = false;
                }
                self.cache_mutex.unlock();
            } else if (isRecoverableProtocolFailure(snap)) {
                self.cache_mutex.lock();
                if (self.ensureMetaEntryLocked(snap.profile_id)) |meta| {
                    if (meta.last_protocol_reprobe_ms == null) {
                        meta.last_protocol_reprobe_ms = now;
                    }
                } else |_| {}
                self.cache_mutex.unlock();
            }
        }
    }

    /// Forces a profile reload on the specified lane (used when profiles changed on disk).
    pub fn reloadProfiles(self: *Router, lane_kind: LaneKind) !void {
        const lane = self.lanePtr(lane_kind);
        {
            lane.mutex.lock();
            defer lane.mutex.unlock();
            _ = try self.readyServiceLocked(lane, true);
        }
        self.settleConnecting(lane, self.connectWaitMs(), .{});
    }

    /// A host that signs in again needs two round trips, not one.
    fn connectWaitMs(self: *const Router) u64 {
        if (self.config.initial_connect_wait_ms == 0) return 0;
        return @max(self.config.initial_connect_wait_ms, 1_500);
    }

    /// Lists all paired hosts on A, refreshing cached `device.self.get` and
    /// `core.capabilities` for ready hosts whose cache expired.
    ///
    /// Caller MUST have already verified companion identity and kill switch!
    pub fn listPairedHostsAlloc(self: *Router, arena: std.mem.Allocator, force_reload: bool) ![]ResolvedHost {
        return self.listHostsAlloc(arena, .{ .force_reload = force_reload });
    }

    /// `listPairedHostsAlloc` with the caller's own patience. All waiting
    /// happens with the lane free, so a slow host delays only this listing.
    pub fn listHostsAlloc(self: *Router, arena: std.mem.Allocator, options: ListOptions) ![]ResolvedHost {
        const lane = &self.lane;
        {
            lane.mutex.lock();
            defer lane.mutex.unlock();
            _ = try self.readyServiceLocked(lane, options.force_reload);
        }
        self.settleConnecting(lane, options.connect_wait_ms orelse self.connectWaitMs(), options);

        {
            lane.mutex.lock();
            defer lane.mutex.unlock();
            const service = self.pollLocked(lane) orelse return error.RuntimeNotExecutionReady;
            const snapshots = try service.snapshotsAlloc(self.allocator);
            defer self.allocator.free(snapshots);
            const now = self.nowMs();
            for (snapshots) |snap| {
                if (snap.access != .paired_device and snap.access != .connect) continue;
                // If the host's device_id changed (e.g. re-paired), clear its revocation latch.
                self.reconcileDeviceIdChange(snap.profile_id, snap.device_id);
                // Refresh metadata for ready, non-revoked hosts whose cache is stale.
                if (!snap.execution_ready or !snap.verified_runtime_matches_pin) continue;
                const runtime = snap.runtime orelse continue;
                if (self.isHostRevoked(snap.profile_id)) continue;
                if (self.metaNeedsRefresh(snap.profile_id, now)) self.startMetaRefreshLocked(lane, snap.profile_id, runtime.runtime_id) catch {};
            }
        }

        const meta_deadline = self.realNowMs() + options.meta_wait_ms;
        while (true) {
            {
                lane.mutex.lock();
                defer lane.mutex.unlock();
                const service = self.pollLocked(lane) orelse return error.RuntimeNotExecutionReady;
                const now = self.realNowMs();
                if (now >= meta_deadline or options.isCanceled() or !refreshAwaitedLocked(lane, now)) {
                    // The refreshes may have found a host revoked or gone.
                    self.observeSettledSnapshotsLocked(service);
                    const snapshots = try service.snapshotsAlloc(self.allocator);
                    defer self.allocator.free(snapshots);
                    var out: std.ArrayList(ResolvedHost) = .empty;
                    for (snapshots) |snap| {
                        // Only paired/connect profiles represent paired hosts.
                        if (snap.access != .paired_device and snap.access != .connect) continue;
                        try out.append(arena, try self.buildResolvedHost(arena, snap));
                    }
                    return out.items;
                }
            }
            self.pause();
        }
    }

    /// Hosts in the profile document, read without a connection, the keyring
    /// or the lane. For showing rows before anything has been asked.
    pub fn savedProfilesAlloc(self: *Router, arena: std.mem.Allocator) ![]SavedProfile {
        const path = try self.resolveProfilePathAlloc();
        defer self.allocator.free(path);
        var loaded = try profiles.loadAtPath(self.allocator, self.threaded.io(), path);
        defer loaded.deinit(self.allocator);
        var out: std.ArrayList(SavedProfile) = .empty;
        for (loaded.items) |item| {
            // A local profile is this machine.
            if (item.transport == .local_socket) continue;
            try out.append(arena, .{
                .profile_id = try arena.dupe(u8, item.id),
                .label = try arena.dupe(u8, item.label),
                .runtime_id = if (item.expected_runtime_id) |id| try arena.dupe(u8, id) else null,
                .needs_app = item.access == .admin_token,
            });
        }
        return out.items;
    }

    fn reconcileDeviceIdChange(self: *Router, profile_id: []const u8, current_device_id: ?[]const u8) void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const meta = self.meta_by_profile.getPtr(profile_id) orelse return;
        const new_id = current_device_id orelse return;
        if (meta.device_id) |old_id| {
            if (!std.mem.eql(u8, old_id, new_id)) {
                self.allocator.free(old_id);
                meta.device_id = self.allocator.dupe(u8, new_id) catch null;
                meta.revoked = false;
                meta.clearMetaKeepRevocation(self.allocator);
            }
        } else {
            meta.device_id = self.allocator.dupe(u8, new_id) catch null;
        }
    }

    fn metaNeedsRefresh(self: *Router, profile_id: []const u8, now: u64) bool {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const meta = self.meta_by_profile.get(profile_id) orelse return true;
        if (meta.revoked) return false;
        if (meta.retry_after_ms) |retry_after| if (now < retry_after) return false;
        if (meta.fetched_at_ms == 0) return true;
        return now -| meta.fetched_at_ms >= ACCESS_CACHE_TTL_MS;
    }

    fn buildResolvedHost(self: *Router, arena: std.mem.Allocator, snap: Service.Snapshot) !ResolvedHost {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const cached = self.meta_by_profile.get(snap.profile_id);

        // Only authoritative device-auth rejection (`device_credential_revoked`)
        // means the device was revoked on B. A generic bearer 401 (e.g. gateway
        // restart or a sibling local desktop process evicting the bearer slot on
        // an older 1-slot gateway) stays recoverable and never latches revoked.
        const revoked = (cached != null and cached.?.revoked) or
            (snap.failure_reason != null and snap.failure_reason.? == .device_credential_revoked);
        const identity_changed = snap.failure == .identity or
            (snap.failure_reason != null and snap.failure_reason.? == .identity_changed);
        const offline = !revoked and !identity_changed and
            (snap.failure == .network or snap.failure == .tunnel_spawn or snap.failure == .tunnel_readiness or snap.failure == .tunnel_wait or snap.failure == .tunnel_exited or (snap.failure_reason != null and (snap.failure_reason.? == .transport_offline or snap.failure_reason.? == .server_unavailable)));

        const is_connecting = isProfileConnecting(snap) or snap.phase == .reconnecting;
        const auth_retry_required = !revoked and !identity_changed and !offline and
            snap.phase == .failed and (snap.failure == .authentication or snap.failure == .rate_limited);

        const not_ready_reason: ?[]const u8 = if (revoked)
            "access_revoked"
        else if (identity_changed)
            "identity_changed"
        else if (snap.credential_hydration == .missing or snap.credential_hydration == .backend_unavailable or snap.credential_hydration == .invalid or snap.failure == .missing_credential)
            "credential_unavailable"
        else if (snap.identity_pin_required)
            "identity_verification_required"
        else if (snap.failure == .unsupported_transport or snap.failure == .protocol)
            "unsupported"
        else if (offline)
            "offline"
        else if (auth_retry_required)
            "authentication_retry_required"
        else if (is_connecting or !snap.execution_ready or !snap.verified_runtime_matches_pin)
            if (snap.phase == .failed) "failed" else "connecting"
        else
            null;

        const ready = snap.execution_ready and snap.verified_runtime_matches_pin and !revoked and !identity_changed and !offline and not_ready_reason == null;

        var caps: std.ArrayList([]const u8) = .empty;
        var scopes: std.ArrayList([]const u8) = .empty;
        var scope_mask: u16 = 0;
        var access_known = false;
        var capabilities_known = false;
        var meta_failed = false;
        var preset: ?[]const u8 = null;
        var max_access_mode: ?[]const u8 = null;

        if (cached) |meta| {
            for (meta.capabilities.items) |c| try caps.append(arena, try arena.dupe(u8, c));
            for (meta.scopes.items) |sc| try scopes.append(arena, try arena.dupe(u8, sc));
            scope_mask = meta.scope_mask;
            access_known = meta.access_known;
            capabilities_known = meta.capabilities_known;
            meta_failed = meta.retry_after_ms != null;
            if (meta.preset) |p| preset = try arena.dupe(u8, p);
            if (meta.max_access_mode) |m| max_access_mode = try arena.dupe(u8, m);
        }

        const phase_name: []const u8 = if (revoked) "access_revoked" else @tagName(snap.phase);

        return .{
            .profile_id = try arena.dupe(u8, snap.profile_id),
            .runtime_id = if (snap.runtime) |r| try arena.dupe(u8, r.runtime_id) else null,
            .instance_id = if (snap.runtime) |r| try arena.dupe(u8, r.instance_id) else null,
            .label = try arena.dupe(u8, snap.label),
            .phase = try arena.dupe(u8, phase_name),
            .ready = ready,
            .not_ready_reason = not_ready_reason,
            .offline = offline,
            .identity_changed = identity_changed,
            .access_revoked = revoked,
            .capabilities = caps.items,
            .scopes = scopes.items,
            .scope_mask = scope_mask,
            .access_known = access_known,
            .capabilities_known = capabilities_known,
            .meta_failed = meta_failed,
            .preset = preset,
            .max_access_mode = max_access_mode,
        };
    }

    /// Starts `device.self.get` and `core.capabilities` on B to refresh the
    /// host's cached effective access and capability list, or joins a refresh
    /// already under way.
    fn startMetaRefreshLocked(self: *Router, lane: *Lane, profile_id: []const u8, expected_runtime_id: []const u8) !void {
        if (lane.refreshes.contains(profile_id)) return;
        const refresh = try self.allocator.create(MetaRefresh);
        errdefer self.allocator.destroy(refresh);
        refresh.arena = .init(self.allocator);
        errdefer refresh.arena.deinit();
        const arena = refresh.arena.allocator();
        const owned_profile = try arena.dupe(u8, profile_id);
        const owned_runtime = try arena.dupe(u8, expected_runtime_id);
        refresh.* = .{
            .arena = refresh.arena,
            .profile_id = owned_profile,
            .runtime_id = owned_runtime,
            .task = self.metaTask(owned_profile, owned_runtime, access_protocol.METHOD_DEVICE_SELF_GET),
            // Nobody waits again for a host that was silent last time.
            .awaited_until = if (self.metaWasSilent(profile_id)) 0 else self.realNowMs() + META_LIST_WAIT_MS,
        };
        try lane.refreshes.put(self.allocator, owned_profile, refresh);
        if (lane.service) |*service| self.stepRefreshesLocked(lane, service);
    }

    fn metaWasSilent(self: *Router, profile_id: []const u8) bool {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const meta = self.meta_by_profile.get(profile_id) orelse return false;
        return meta.retry_after_ms != null;
    }

    fn refreshAwaitedLocked(lane: *const Lane, now: u64) bool {
        var it = lane.refreshes.valueIterator();
        while (it.next()) |refresh| if (now < refresh.*.awaited_until) return true;
        return false;
    }

    fn metaTask(self: *const Router, profile_id: []const u8, runtime_id: []const u8, method: []const u8) CallTask {
        return .{
            .profile_id = profile_id,
            .expected_runtime_id = runtime_id,
            .method = method,
            .params = .{ .object = .empty },
            .timeout_ms = @min(self.config.rpc_timeout_ms, META_RPC_TIMEOUT_MS),
        };
    }

    fn stepRefreshesLocked(self: *Router, lane: *Lane, service: *Service) void {
        restart: while (true) {
            var it = lane.refreshes.iterator();
            while (it.next()) |entry| {
                const refresh = entry.value_ptr.*;
                if (!self.stepRefreshLocked(lane, service, refresh)) continue;
                _ = lane.refreshes.remove(refresh.profile_id);
                refresh.destroy(self.allocator);
                continue :restart;
            }
            return;
        }
    }

    /// Returns true once the refresh is over, with its answers cached.
    fn stepRefreshLocked(self: *Router, lane: *Lane, service: *Service, refresh: *MetaRefresh) bool {
        while (true) {
            self.stepCallLocked(lane, service, &refresh.task);
            if (!refresh.task.isDone()) return false;
            if (refresh.task.takeResult()) |outcome_value| {
                var outcome = outcome_value;
                defer outcome.deinit(self.allocator);
                switch (refresh.stage) {
                    .access => if (outcome.rpc_error_code == null) {
                        refresh.access = readAccess(refresh.arena.allocator(), outcome.json) catch .{};
                    },
                    .capabilities => {
                        const capabilities: ?[]const []const u8 = if (outcome.rpc_error_code == null)
                            readCapabilities(refresh.arena.allocator(), outcome.json) catch null
                        else
                            null;
                        self.cacheMeta(refresh, capabilities) catch {};
                        return true;
                    },
                }
            } else |err| switch (err) {
                // The latch is set where the rejection was read.
                error.HostAccessRevoked => return true,
                // B refused: that is an answer too.
                error.HostPermissionDenied => {},
                error.HostTimedOut, error.HostBusy => {
                    self.noteSilentHost(refresh.profile_id);
                    return true;
                },
                // Not connected (any more): asked again once it is.
                else => return true,
            }
            if (refresh.stage == .capabilities) {
                self.cacheMeta(refresh, null) catch {};
                return true;
            }
            refresh.stage = .capabilities;
            refresh.task = self.metaTask(refresh.profile_id, refresh.runtime_id, "core.capabilities");
        }
    }

    /// Keeps what is known about the host; a silent host has not changed.
    fn noteSilentHost(self: *Router, profile_id: []const u8) void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const entry = self.ensureMetaEntryLocked(profile_id) catch return;
        entry.retry_after_ms = self.nowMs() + META_RETRY_DELAY_MS;
    }

    fn cacheMeta(self: *Router, refresh: *const MetaRefresh, capabilities: ?[]const []const u8) !void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const entry = try self.ensureMetaEntryLocked(refresh.profile_id);
        entry.clearMetaKeepRevocation(self.allocator);
        if (capabilities) |names| {
            for (names) |name| try appendOwned(self.allocator, &entry.capabilities, name);
            entry.capabilities_known = true;
        }
        const access = refresh.access;
        for (access.scopes) |name| try appendOwned(self.allocator, &entry.scopes, name);
        entry.scope_mask = access.scope_mask;
        entry.access_known = access.known;
        if (access.preset) |value| entry.preset = try self.allocator.dupe(u8, value);
        if (access.max_access_mode) |value| entry.max_access_mode = try self.allocator.dupe(u8, value);
        if (access.device_id) |value| {
            const owned = try self.allocator.dupe(u8, value);
            if (entry.device_id) |old| self.allocator.free(old);
            entry.device_id = owned;
        }
        entry.fetched_at_ms = self.nowMs();
    }

    /// Runs one host's refresh to its end, with the lane free between polls.
    fn runMetaRefresh(self: *Router, lane: *Lane, profile_id: []const u8, expected_runtime_id: []const u8) !void {
        {
            lane.mutex.lock();
            defer lane.mutex.unlock();
            _ = try self.readyServiceLocked(lane, false);
            try self.startMetaRefreshLocked(lane, profile_id, expected_runtime_id);
        }
        while (true) {
            {
                lane.mutex.lock();
                defer lane.mutex.unlock();
                _ = self.pollLocked(lane) orelse return;
                if (!lane.refreshes.contains(profile_id)) return;
            }
            self.pause();
        }
    }

    /// Forces an immediate refresh of `device.self.get` + `core.capabilities` for
    /// one host (e.g. on a stale-cache pre-check denial or authorization failure).
    pub fn refreshHostMeta(self: *Router, profile_id: []const u8, expected_runtime_id: []const u8) !void {
        try self.runMetaRefresh(&self.lane, profile_id, expected_runtime_id);
    }

    /// Executes an allowlisted JSON-RPC call against a paired host on the chosen lane.
    ///
    /// Re-verifies the pinned `runtime_id` (and optional `expected_instance_id`),
    /// checks the static allowlist, and performs bounded retry on `RuntimeRpcBusy`.
    /// Waits only behind earlier calls to the same host.
    pub fn call(
        self: *Router,
        lane_kind: LaneKind,
        profile_id: []const u8,
        expected_runtime_id: []const u8,
        expected_instance_id: ?[]const u8,
        method: []const u8,
        params: std.json.Value,
    ) CallError!CallOutcome {
        var tasks = [_]CallTask{.{
            .profile_id = profile_id,
            .expected_runtime_id = expected_runtime_id,
            .expected_instance_id = expected_instance_id,
            .method = method,
            .params = params,
        }};
        self.admit(&tasks[0]);
        self.runTasks(self.lanePtr(lane_kind), &tasks, null, null);
        return tasks[0].takeResult() catch |err| switch (err) {
            // Callers know a silent host as one that is offline.
            error.HostTimedOut, error.HostBusy => error.HostOffline,
            else => |other| other,
        };
    }

    /// `call` that gives up after `timeout_ms` once it is first in line for
    /// the host, and after `QUEUE_WAIT_MS` when it never gets there.
    pub fn callWithTimeout(
        self: *Router,
        lane_kind: LaneKind,
        profile_id: []const u8,
        expected_runtime_id: []const u8,
        expected_instance_id: ?[]const u8,
        method: []const u8,
        params: std.json.Value,
        timeout_ms: u64,
    ) TimedCallError!CallOutcome {
        var tasks = [_]CallTask{.{
            .profile_id = profile_id,
            .expected_runtime_id = expected_runtime_id,
            .expected_instance_id = expected_instance_id,
            .method = method,
            .params = params,
            .timeout_ms = timeout_ms,
        }};
        self.admit(&tasks[0]);
        self.runTasks(self.lanePtr(lane_kind), &tasks, null, null);
        return tasks[0].takeResult();
    }

    /// Asks several hosts side by side and hands over each answer as it comes.
    /// Targets for the same host run in the given order; once that host stays
    /// silent, its later targets end with `HostTimedOut` without being sent.
    /// Setting `cancel` ends the rest with `RemoteRequestCanceled`.
    pub fn fanOut(
        self: *Router,
        targets: []const FanOutTarget,
        sink: FanOutSink,
        cancel: ?*const std.atomic.Value(bool),
    ) error{OutOfMemory}!void {
        if (targets.len == 0) return;
        const tasks = try self.allocator.alloc(CallTask, targets.len);
        defer self.allocator.free(tasks);
        for (targets, tasks) |target, *task| {
            task.* = .{
                .profile_id = target.profile_id,
                .expected_runtime_id = target.expected_runtime_id,
                .expected_instance_id = target.expected_instance_id,
                .method = target.method,
                .params = target.params,
                .timeout_ms = target.timeout_ms,
            };
            self.admit(task);
        }
        self.runTasks(&self.lane, tasks, sink, cancel);
    }

    /// Ends a call that may not be made at all, before it touches the lane.
    fn admit(self: *Router, task: *CallTask) void {
        const refusal: ?CallError = if (!self.isEnabled())
            error.RemoteHostsDisabled
        else if (!isAllowedRpc(task.method))
            error.UnsupportedRemoteMethod
        else if (self.isHostRevoked(task.profile_id))
            error.HostAccessRevoked
        else
            null;
        if (refusal) |err| {
            task.result = err;
            task.state = .done;
        }
    }

    /// lock, poll, advance every call, unlock, sleep: until all are done. With
    /// a sink, results are handed over; otherwise they stay in the tasks.
    fn runTasks(self: *Router, lane: *Lane, tasks: []CallTask, sink: ?FanOutSink, cancel: ?*const std.atomic.Value(bool)) void {
        var started = false;
        while (true) {
            if (!allDone(tasks)) {
                lane.mutex.lock();
                defer lane.mutex.unlock();
                const service: ?*Service = if (started) self.pollLocked(lane) else self.readyServiceLocked(lane, false) catch |err| blk: {
                    if (err == error.OutOfMemory) self.finishAllLocked(lane, tasks, error.OutOfMemory);
                    break :blk null;
                };
                started = true;
                if (cancel) |flag| if (flag.load(.acquire)) self.finishAllLocked(lane, tasks, error.RemoteRequestCanceled);
                if (service) |ready| {
                    for (tasks, 0..) |*task, index| {
                        if (task.isDone()) continue;
                        self.stepCallLocked(lane, ready, task);
                        if (sink != null and task.isDone()) self.endSilentHostLocked(lane, tasks, index);
                    }
                } else self.finishAllLocked(lane, tasks, error.HostOffline);
            }
            if (sink) |out| for (tasks, 0..) |*task, index| {
                if (task.isDone() and task.result != null) out.on_result(out.context, index, task.takeResult());
            };
            if (allDone(tasks)) return;
            self.pause();
        }
    }

    fn allDone(tasks: []const CallTask) bool {
        for (tasks) |*task| if (!task.isDone()) return false;
        return true;
    }

    fn finishAllLocked(self: *Router, lane: *Lane, tasks: []CallTask, err: TimedCallError) void {
        for (tasks) |*task| if (!task.isDone()) self.giveUpLocked(lane, task, err);
    }

    fn endSilentHostLocked(self: *Router, lane: *Lane, tasks: []CallTask, index: usize) void {
        const result = tasks[index].result orelse return;
        _ = result catch |err| {
            if (err != error.HostTimedOut) return;
            for (tasks) |*task| {
                if (!task.isDone() and std.mem.eql(u8, task.profile_id, tasks[index].profile_id)) self.giveUpLocked(lane, task, err);
            }
        };
    }

    /// Ends a call from outside its own steps. An RPC in flight goes on alone.
    fn giveUpLocked(self: *Router, lane: *Lane, task: *CallTask, err: TimedCallError) void {
        if (task.state == .in_flight) self.abandonLocked(lane, task.profile_id, task.state.in_flight.ticket);
        self.finishLocked(lane, task, err);
    }

    fn abandonLocked(_: *Router, lane: *Lane, profile_id: []const u8, ticket: Service.RpcTicket) void {
        // The task that sent it is still queued, so its host is listed.
        const queue = lane.hosts.getPtr(profile_id) orelse {
            if (lane.service) |*service| service.abandonRpc(ticket);
            return;
        };
        std.debug.assert(queue.abandoned == null);
        queue.abandoned = ticket;
    }

    fn enqueueLocked(self: *Router, lane: *Lane, task: *CallTask) !void {
        const queue = lane.hosts.getPtr(task.profile_id) orelse blk: {
            const key = try self.allocator.dupe(u8, task.profile_id);
            errdefer self.allocator.free(key);
            try lane.hosts.put(self.allocator, key, .{});
            break :blk lane.hosts.getPtr(key).?;
        };
        if (queue.tail) |tail| tail.next = task else queue.head = task;
        queue.tail = task;
        queue.depth += 1;
    }

    /// Settles the call and lets the next one to the same host go.
    fn finishLocked(self: *Router, lane: *Lane, task: *CallTask, result: TimedCallError!CallOutcome) void {
        const was_queued = task.state != .new;
        task.result = result;
        task.state = .done;
        if (!was_queued) return;
        const queue = lane.hosts.getPtr(task.profile_id) orelse return;
        var previous: ?*CallTask = null;
        var cursor = queue.head;
        while (cursor) |current| : ({
            previous = current;
            cursor = current.next;
        }) {
            if (current != task) continue;
            if (previous) |before| before.next = task.next else queue.head = task.next;
            if (queue.tail == task) queue.tail = previous;
            queue.depth -= 1;
            break;
        }
        task.next = null;
        _ = self.dropIdleHostLocked(lane, task.profile_id);
    }

    /// Calls to one host that are running or waiting for their turn.
    pub fn queuedCalls(self: *Router, profile_id: []const u8) usize {
        self.lane.mutex.lock();
        defer self.lane.mutex.unlock();
        const queue = self.lane.hosts.get(profile_id) orelse return 0;
        return queue.depth;
    }

    /// Moves one call as far as it can go without waiting. The caller polled
    /// the service just before.
    fn stepCallLocked(self: *Router, lane: *Lane, service: *Service, task: *CallTask) void {
        while (true) {
            const now = self.realNowMs();
            switch (task.state) {
                .done => return,
                .new => {
                    self.enqueueLocked(lane, task) catch return self.finishLocked(lane, task, error.OutOfMemory);
                    task.queue_deadline = now + QUEUE_WAIT_MS;
                    task.state = .queued;
                },
                .queued => {
                    const queue = lane.hosts.getPtr(task.profile_id) orelse return self.finishLocked(lane, task, error.HostOffline);
                    if (queue.head != task) {
                        if (task.timeout_ms != null and now >= task.queue_deadline) self.finishLocked(lane, task, error.HostBusy);
                        return;
                    }
                    task.busy_deadline = now + self.config.busy_retry_budget_ms;
                    if (task.timeout_ms) |timeout_ms| task.deadline = now + timeout_ms;
                    task.state = .start;
                },
                .paused => |until| {
                    if (now < until) return;
                    task.state = .start;
                },
                .start => {
                    self.startCallLocked(lane, service, task, now);
                    if (task.state != .start) return;
                },
                .settling => {
                    self.settleCallLocked(lane, service, task, now);
                    if (task.state != .start) return;
                },
                .in_flight => return self.collectCallLocked(lane, service, task, now),
            }
        }
    }

    fn pastDeadline(task: *const CallTask, now: u64) bool {
        const deadline = task.deadline orelse return false;
        return now >= deadline;
    }

    /// When a wait inside the call ends at the latest.
    fn waitUntil(self: *const Router, task: *const CallTask, now: u64) u64 {
        const until = @min(task.busy_deadline, now + @max(self.config.initial_connect_wait_ms, 1_500));
        return if (task.deadline) |deadline| @min(until, deadline) else until;
    }

    fn revokedNow(self: *Router, snap: Service.Snapshot) bool {
        if (snap.failure_reason == null or snap.failure_reason.? != .device_credential_revoked) return false;
        self.markHostRevoked(snap.profile_id);
        return true;
    }

    fn startCallLocked(self: *Router, lane: *Lane, service: *Service, task: *CallTask, now: u64) void {
        if (lane.hosts.getPtr(task.profile_id)) |queue| if (queue.abandoned != null) {
            // An earlier RPC still holds this host's slot.
            if (pastDeadline(task, now) or now >= task.busy_deadline) return self.finishLocked(lane, task, error.HostTimedOut);
            task.state = .{ .paused = now + BUSY_RETRY_INTERVAL_MS };
            return;
        };

        const snap = service.snapshot(task.profile_id) orelse return self.finishLocked(lane, task, error.UnknownHost);
        if (self.revokedNow(snap)) return self.finishLocked(lane, task, error.HostAccessRevoked);
        const may_wait = now < task.busy_deadline and !pastDeadline(task, now);
        if (isRecoverableAuthFailure(snap) and task.auth_reprobe_count < 2 and may_wait) {
            // Non-revoked auth failure (e.g. sibling-process bearer eviction
            // on a 1-slot gateway): re-probe with the held device credential
            // to distinguish transient bearer churn from real revocation.
            task.auth_reprobe_count += 1;
            service.retry(task.profile_id, self.nowMs()) catch {};
            task.state = .{ .settling = .{ .until = self.waitUntil(task, now) } };
            return;
        }
        if (isProfileConnecting(snap) and task.connecting_waits < 3 and self.config.initial_connect_wait_ms > 0 and may_wait) {
            // Wait boundedly when the runtime is actively connecting, handshaking,
            // or completing an in-flight silent bearer re-mint (`phase=.ready`,
            // `!execution_ready`, `failure=null`) rather than failing immediately.
            task.connecting_waits += 1;
            task.state = .{ .settling = .{ .until = self.waitUntil(task, now) } };
            return;
        }
        if (snap.failure == .identity or (snap.failure_reason != null and snap.failure_reason.? == .identity_changed)) {
            return self.finishLocked(lane, task, error.HostIdentityChanged);
        }
        if (!snap.execution_ready or !snap.verified_runtime_matches_pin) {
            const offline = snap.failure == .network or snap.failure == .tunnel_spawn or snap.failure == .tunnel_readiness or
                snap.failure == .tunnel_wait or snap.failure == .tunnel_exited or snap.failure == .authentication;
            return self.finishLocked(lane, task, if (offline) error.HostOffline else error.HostNotReady);
        }
        const runtime = snap.runtime orelse return self.finishLocked(lane, task, error.HostNotReady);
        if (!std.mem.eql(u8, runtime.runtime_id, task.expected_runtime_id)) return self.finishLocked(lane, task, error.HostIdentityChanged);
        if (task.expected_instance_id) |expected| {
            if (expected.len > 0 and !std.mem.eql(u8, runtime.instance_id, expected)) return self.finishLocked(lane, task, error.HostInstanceChanged);
        }
        if (pastDeadline(task, now)) return self.finishLocked(lane, task, error.HostTimedOut);

        const ticket = service.beginRpc(task.profile_id, task.method, task.params) catch |err| switch (err) {
            error.OutOfMemory => return self.finishLocked(lane, task, error.OutOfMemory),
            error.RuntimeRpcBusy => {
                // A heartbeat, for example.
                if (now >= task.busy_deadline) return self.finishLocked(lane, task, error.HostOffline);
                task.state = .{ .paused = now + BUSY_RETRY_INTERVAL_MS };
                return;
            },
            error.UnknownRuntimeProfile => return self.finishLocked(lane, task, error.UnknownHost),
            error.RuntimeNotExecutionReady => {
                if (task.not_ready_retries < 3 and self.config.initial_connect_wait_ms > 0 and now < task.busy_deadline) {
                    task.not_ready_retries += 1;
                    task.state = .{ .paused = now + POLL_INTERVAL_MS };
                    return;
                }
                return self.finishLocked(lane, task, error.HostNotReady);
            },
            else => return self.finishLocked(lane, task, error.HostOffline),
        };
        _ = self.dispatched_rpc_count.fetchAdd(1, .acq_rel);
        const rpc_deadline = now + self.config.rpc_timeout_ms;
        task.state = .{ .in_flight = .{
            .ticket = ticket,
            .deadline = if (task.deadline) |deadline| @min(deadline, rpc_deadline) else rpc_deadline,
        } };
    }

    /// Watches a host that is connecting or signing in again.
    fn settleCallLocked(self: *Router, lane: *Lane, service: *Service, task: *CallTask, now: u64) void {
        const settling = &task.state.settling;
        const snap = service.snapshot(task.profile_id);
        if (snap) |current| {
            if (self.revokedNow(current)) return self.finishLocked(lane, task, error.HostAccessRevoked);
            if (current.execution_ready and current.failure == null) {
                task.state = .start;
                return;
            }
            if (now < settling.until) {
                if (settling.after_rejected_call and !settling.reprobed and isRecoverableAuthFailure(current)) {
                    // Second consecutive bearer 401 exhausted `recoverStaleBearer`;
                    // explicitly re-probe device auth to prove whether revoked.
                    settling.reprobed = true;
                    if (service.retry(task.profile_id, self.nowMs())) |_| return else |_| {}
                } else if (isProfileConnecting(current)) return;
            }
        }
        // Never falsely latch permanent revocation without authoritative
        // device-auth rejection; report retryable offline/auth churn.
        if (settling.after_rejected_call) return self.finishLocked(lane, task, error.HostOffline);
        task.state = .start;
    }

    fn collectCallLocked(self: *Router, lane: *Lane, service: *Service, task: *CallTask, now: u64) void {
        const flight = task.state.in_flight;
        const taken = service.takeRpcResult(flight.ticket) catch return self.finishLocked(lane, task, error.HostOffline);
        var result = taken orelse {
            if (now < flight.deadline) return;
            self.abandonLocked(lane, task.profile_id, flight.ticket);
            return self.finishLocked(lane, task, error.HostTimedOut);
        };
        defer result.deinit();
        const failure = switch (result) {
            .response => |response| return self.finishLocked(lane, task, self.parseCallOutcome(task.profile_id, response.json)),
            .canceled => return self.finishLocked(lane, task, error.RemoteRequestCanceled),
            .failed => |failure| failure,
        };
        switch (failure) {
            .permission_denied => {
                self.invalidateHostCache(task.profile_id, false);
                self.finishLocked(lane, task, error.HostPermissionDenied);
            },
            .authentication => {
                // A 401 on /api/rpc can mean a gateway restart or a sibling
                // local process (e.g. verde-gui) evicting this device's bearer
                // on an older 1-slot gateway. Re-mint and re-probe boundedly;
                // latch `host_access_revoked` ONLY on authoritative
                // `device_credential_revoked` from `/api/access/token`.
                var reprobed = false;
                const may_retry = task.stale_bearer_retries < 3 and now < task.busy_deadline and !pastDeadline(task, now);
                if (service.snapshot(task.profile_id)) |snap| {
                    if (self.revokedNow(snap)) return self.finishLocked(lane, task, error.HostAccessRevoked);
                    if (may_retry and isRecoverableAuthFailure(snap)) {
                        reprobed = true;
                        service.retry(task.profile_id, self.nowMs()) catch {};
                    }
                }
                if (!may_retry) return self.finishLocked(lane, task, error.HostOffline);
                task.stale_bearer_retries += 1;
                task.state = .{ .settling = .{
                    .until = self.waitUntil(task, now),
                    .after_rejected_call = true,
                    .reprobed = reprobed,
                } };
            },
            .identity => self.finishLocked(lane, task, error.HostIdentityChanged),
            .missing_credential, .unsupported_transport, .protocol => self.finishLocked(lane, task, error.HostNotReady),
            else => self.finishLocked(lane, task, error.HostOffline),
        }
    }

    fn parseCallOutcome(self: *Router, profile_id: []const u8, raw_json: []const u8) CallError!CallOutcome {
        const duped = try self.allocator.dupe(u8, raw_json);
        errdefer self.allocator.free(duped);

        var err_code: ?[]u8 = null;
        errdefer if (err_code) |v| self.allocator.free(v);
        var err_msg: ?[]u8 = null;
        errdefer if (err_msg) |v| self.allocator.free(v);

        if (std.json.parseFromSlice(std.json.Value, self.allocator, duped, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get("error")) |err_val| {
                    if (err_val == .object) {
                        if (jsonString(err_val.object.get("code") orelse .null)) |c| {
                            err_code = try self.allocator.dupe(u8, c);
                        }
                        if (jsonString(err_val.object.get("message") orelse .null)) |m| {
                            err_msg = try self.allocator.dupe(u8, m);
                        }
                    } else if (err_val == .string) {
                        err_code = try self.allocator.dupe(u8, err_val.string);
                    }
                }
            }
        } else |_| {}

        if (isRevocationErrorCode(err_code)) {
            self.markHostRevoked(profile_id);
            return error.HostAccessRevoked;
        }
        if (err_code) |code| {
            if (std.mem.eql(u8, code, "insufficient_scope") or std.mem.eql(u8, code, "forbidden")) {
                self.invalidateHostCache(profile_id, false);
            }
        }

        // An older machine shows its transcripts as they are.
        secret_text.hide(duped);
        if (err_msg) |text| secret_text.hide(text);
        return .{
            .json = duped,
            .rpc_error_code = err_code,
            .rpc_error_message = err_msg,
        };
    }

    /// Snapshots the currently known profile IDs on the background lane (for
    /// detecting removed profiles in the watcher).
    pub fn profileExistsOnDisk(self: *Router, profile_id: []const u8) bool {
        const io = self.threaded.io();
        const path = self.resolveProfilePathAlloc() catch return true;
        defer self.allocator.free(path);
        var loaded = profiles.loadAtPath(self.allocator, io, path) catch return true;
        defer loaded.deinit(self.allocator);
        for (loaded.items) |item| {
            if (std.mem.eql(u8, item.id, profile_id)) return true;
        }
        return false;
    }
};

pub fn isRevocationErrorCode(code: ?[]const u8) bool {
    const value = code orelse return false;
    return std.mem.eql(u8, value, "unauthorized") or
        std.mem.eql(u8, value, "device_revoked") or
        std.mem.eql(u8, value, "invalid_credentials") or
        std.mem.eql(u8, value, "authentication_rejected");
}

fn appendOwned(allocator: std.mem.Allocator, list: *std.ArrayList([]u8), text: []const u8) !void {
    const owned = try allocator.dupe(u8, text);
    errdefer allocator.free(owned);
    try list.append(allocator, owned);
}

/// The `result` object of a JSON-RPC answer, or null for any other shape.
fn resultObject(arena: std.mem.Allocator, json: []const u8) !?std.json.ObjectMap {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{ .allocate = .alloc_always });
    if (parsed != .object) return null;
    const result = parsed.object.get("result") orelse return null;
    return if (result == .object) result.object else null;
}

fn readAccess(arena: std.mem.Allocator, json: []const u8) !MetaRefresh.Access {
    const result = (try resultObject(arena, json)) orelse return .{};
    const device = if (result.get("device")) |value| (if (value == .object) value.object else result) else result;
    var access: MetaRefresh.Access = .{
        .device_id = jsonString(device.get("device_id") orelse .null),
        .preset = jsonString(device.get("preset") orelse .null),
        .max_access_mode = jsonString(device.get("max_access_mode") orelse .null),
    };
    const listed = device.get("scopes") orelse return access;
    if (listed != .array) return access;
    var scopes: std.ArrayList([]const u8) = .empty;
    for (listed.array.items) |item| {
        const name = jsonString(item) orelse continue;
        try scopes.append(arena, name);
        if (access_protocol.parseScope(name)) |scope| access.scope_mask |= access_protocol.scopeBit(scope) else |_| {}
    }
    access.scopes = scopes.items;
    access.known = true;
    return access;
}

fn readCapabilities(arena: std.mem.Allocator, json: []const u8) !?[]const []const u8 {
    const result = (try resultObject(arena, json)) orelse return null;
    const listed = result.get("runtime_capabilities") orelse return null;
    if (listed != .array) return null;
    var names: std.ArrayList([]const u8) = .empty;
    for (listed.array.items) |item| if (jsonString(item)) |name| try names.append(arena, name);
    return names.items;
}

fn jsonString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

// ---- Tests ---------------------------------------------------------------------

test "remote hosts: static RPC allowlist accepts covered methods and refuses owner/config/terminal/shell methods" {
    // Covered discovery, reads, delegation, and control
    for ([_][]const u8{
        "core.status",
        "core.capabilities",
        "device.self.get",
        "provider.models.list",
        "providers.status",
        "host.metrics",
        "usage.summary",
        "providers.usage",
        "workspace.list",
        "chat.thread.list",
        "chat.thread.get",
        "chat.message.list",
        "issue.list",
        "issue.view",
        "schedule.list",
        "chat.thread.upsert",
        "chat.turn.start",
        "chat.turn.tail",
        "chat.turn.list",
        "chat.turn.approve",
        "chat.turn.cancel",
        "chat.tasks.get",
        "chat.tasks.watch",
    }) |allowed| {
        try std.testing.expect(isAllowedRpc(allowed));
    }

    // Refused methods (never callable through the companion host router)
    for ([_][]const u8{
        "config.commit.set",
        "access.pairing.create",
        "daemon.access.pairing.create",
        "daemon.access.device.revoke",
        "device.revoke",
        "device.self.revoke",
        "chat.shell.run",
        "session.create",
        "session.write",
        "workspace.attach",
        "workspace.close",
        "schedule.create",
        "schedule.delete",
        "git.changes.push",
        "git.changes.pr_merge",
        "companion.delete",
        "remote.hosts.list",
        // B would answer about machines A never paired with.
        "machines.overview",
        "usage.overview",
    }) |denied| {
        try std.testing.expect(!isAllowedRpc(denied));
    }
}

test "remote hosts: covered tools scope mapping and usable_tools for Full, Chat, and Monitor presets" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(access_protocol.Scope.repository_read, toolRequiredScope("list_workspaces").?);
    try std.testing.expectEqual(access_protocol.Scope.repository_read, toolRequiredScope("list_issues").?);
    try std.testing.expectEqual(access_protocol.Scope.repository_read, toolRequiredScope("read_issue").?);
    try std.testing.expectEqual(access_protocol.Scope.chat_read, toolRequiredScope("list_chat_threads").?);
    try std.testing.expectEqual(access_protocol.Scope.chat_read, toolRequiredScope("read_chat_thread").?);
    try std.testing.expectEqual(access_protocol.Scope.chat_read, toolRequiredScope("tail_chat_turn").?);
    try std.testing.expectEqual(access_protocol.Scope.chat_read, toolRequiredScope("list_schedules").?);
    try std.testing.expectEqual(access_protocol.Scope.chat_write, toolRequiredScope("open_chat").?);
    try std.testing.expectEqual(access_protocol.Scope.chat_write, toolRequiredScope("send_chat_message").?);
    try std.testing.expectEqual(access_protocol.Scope.chat_write, toolRequiredScope("approve_chat_turn").?);
    try std.testing.expectEqual(access_protocol.Scope.chat_write, toolRequiredScope("stop_chat_turn").?);
    try std.testing.expect(toolRequiredScope("list_linked_chats") == null);
    try std.testing.expect(toolRequiredScope("clear_linked_chats") == null);
    try std.testing.expect(!isCoveredTool("open_browser"));
    try std.testing.expect(!isCoveredTool("pair_runtime"));
    try std.testing.expect(!isCoveredTool("present_chat"));
    try std.testing.expect(!isCoveredTool("queue_chat_followup"));

    const monitor_mask = try access_protocol.scopeMask(access_protocol.PairingPreset.monitor.scopes());
    const monitor_tools = try usableToolsAlloc(a, monitor_mask, &.{headless.protocol.ISSUES_CAPABILITY});
    defer a.free(monitor_tools);
    try std.testing.expect(containsString(monitor_tools, "list_workspaces"));
    try std.testing.expect(containsString(monitor_tools, "list_chat_threads"));
    try std.testing.expect(containsString(monitor_tools, "read_chat_thread"));
    try std.testing.expect(containsString(monitor_tools, "list_issues"));
    try std.testing.expect(containsString(monitor_tools, "list_schedules"));
    try std.testing.expect(!containsString(monitor_tools, "open_chat"));
    try std.testing.expect(!containsString(monitor_tools, "send_chat_message"));
    try std.testing.expect(!containsString(monitor_tools, "approve_chat_turn"));
    try std.testing.expect(!containsString(monitor_tools, "stop_chat_turn"));

    const full_mask = try access_protocol.scopeMask(access_protocol.PairingPreset.full.scopes());
    const full_tools = try usableToolsAlloc(a, full_mask, &.{headless.protocol.ISSUES_CAPABILITY});
    defer a.free(full_tools);
    try std.testing.expectEqual(COVERED_TOOLS.len, full_tools.len);

    // Without issues.v1 capability advertised, list_issues/read_issue are omitted.
    const no_issues_tools = try usableToolsAlloc(a, full_mask, &.{"chat.turns.v1"});
    defer a.free(no_issues_tools);
    try std.testing.expect(!containsString(no_issues_tools, "list_issues"));
    try std.testing.expect(!containsString(no_issues_tools, "read_issue"));
    try std.testing.expect(containsString(no_issues_tools, "open_chat"));
}

test "remote hosts: host selector resolution handles runtime_id, profile_id, label, ambiguity, local, and never falls back to local" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const hosts = [_]ResolvedHost{
        .{ .profile_id = "prof-1", .runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .instance_id = null, .label = "Lightning", .phase = "connected", .ready = true },
        .{ .profile_id = "prof-2", .runtime_id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .instance_id = null, .label = "BuildBox", .phase = "connected", .ready = true },
        .{ .profile_id = "prof-3", .runtime_id = "cccccccccccccccccccccccccccccccc", .instance_id = null, .label = "buildbox", .phase = "connected", .ready = true },
    };

    // Local cases
    try std.testing.expectEqual(HostSelection.local, try resolveSelector(arena, &hosts, null));
    try std.testing.expectEqual(HostSelection.local, try resolveSelector(arena, &hosts, ""));
    try std.testing.expectEqual(HostSelection.local, try resolveSelector(arena, &hosts, "   "));
    try std.testing.expectEqual(HostSelection.local, try resolveSelector(arena, &hosts, "local"));

    // Exact runtime_id
    switch (try resolveSelector(arena, &hosts, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")) {
        .remote => |h| try std.testing.expectEqualStrings("prof-1", h.profile_id),
        else => return error.TestUnexpectedResult,
    }
    // Exact profile_id
    switch (try resolveSelector(arena, &hosts, "prof-2")) {
        .remote => |h| try std.testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", h.runtime_id.?),
        else => return error.TestUnexpectedResult,
    }
    // Unique case-insensitive label
    switch (try resolveSelector(arena, &hosts, "lightning")) {
        .remote => |h| try std.testing.expectEqualStrings("prof-1", h.profile_id),
        else => return error.TestUnexpectedResult,
    }
    // Ambiguous label returns structured error listing both candidates, never .local
    switch (try resolveSelector(arena, &hosts, "BUILDBOX")) {
        .err => |e| {
            try std.testing.expectEqual(ErrorCode.ambiguous_host, e.code);
            try std.testing.expect(!e.retryable);
            try std.testing.expectEqual(@as(usize, 2), e.candidates.len);
        },
        else => return error.TestUnexpectedResult,
    }
    // Unknown host returns unknown_host, never .local
    switch (try resolveSelector(arena, &hosts, "does-not-exist")) {
        .err => |e| {
            try std.testing.expectEqual(ErrorCode.unknown_host, e.code);
            try std.testing.expect(!e.retryable);
        },
        else => return error.TestUnexpectedResult,
    }
    // Empty host list still rejects non-local selectors
    switch (try resolveSelector(arena, &.{}, "lightning")) {
        .err => |e| try std.testing.expectEqual(ErrorCode.unknown_host, e.code),
        else => return error.TestUnexpectedResult,
    }
}

test "remote hosts: router is lazy until first call and respects kill switch" {
    var router = Router.init(std.testing.allocator, .{
        .enabled_override = false,
        .dependencies = .{ .durable_credentials = false },
    });
    defer router.deinit();
    try std.testing.expect(!router.isEnabled());
    try std.testing.expectEqual(@as(u32, 0), router.service_init_count.load(.acquire));
    try std.testing.expectError(
        error.RemoteHostsDisabled,
        router.call(.foreground, "prof-1", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", null, "workspace.list", .{ .object = .empty }),
    );
    try std.testing.expectEqual(@as(u32, 0), router.service_init_count.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), router.dispatched_rpc_count.load(.acquire));
}

test "remote hosts: an answer that says this device is revoked ends the call and frees the answer once" {
    var router = Router.init(std.testing.allocator, .{ .dependencies = .{ .durable_credentials = false } });
    defer router.deinit();
    for ([_][]const u8{
        \\{"jsonrpc":"2.0","id":1,"error":{"code":"device_revoked","message":"This device was removed."}}
        ,
        \\{"jsonrpc":"2.0","id":1,"error":{"code":"unauthorized"}}
        ,
        \\{"jsonrpc":"2.0","id":1,"error":"invalid_credentials"}
    }, [_][]const u8{ "prof-1", "prof-2", "prof-3" }) |answer, profile_id| {
        try std.testing.expect(!router.isHostRevoked(profile_id));
        try std.testing.expectError(error.HostAccessRevoked, router.parseCallOutcome(profile_id, answer));
        try std.testing.expect(router.isHostRevoked(profile_id));
    }
}

test "remote hosts: validateHostReady reports actionable structured errors and never falls back" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cred_missing = ResolvedHost{
        .profile_id = "p1",
        .runtime_id = null,
        .instance_id = null,
        .label = "zod",
        .phase = "disconnected",
        .ready = false,
        .not_ready_reason = "credential_unavailable",
    };
    const e1 = (try validateHostReady(arena, cred_missing)).?;
    try std.testing.expectEqual(ErrorCode.host_not_ready, e1.code);
    try std.testing.expectEqualStrings("credential_unavailable", e1.reason.?);
    try std.testing.expect(!e1.retryable);

    const offline = ResolvedHost{
        .profile_id = "p2",
        .runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .instance_id = null,
        .label = "zod",
        .phase = "reconnecting",
        .ready = false,
        .offline = true,
    };
    const e2 = (try validateHostReady(arena, offline)).?;
    try std.testing.expectEqual(ErrorCode.host_offline, e2.code);
    try std.testing.expect(e2.retryable);

    const revoked = ResolvedHost{
        .profile_id = "p3",
        .runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .instance_id = null,
        .label = "zod",
        .phase = "access_revoked",
        .ready = false,
        .access_revoked = true,
    };
    const e3 = (try validateHostReady(arena, revoked)).?;
    try std.testing.expectEqual(ErrorCode.host_access_revoked, e3.code);
    try std.testing.expect(!e3.retryable);

    const id_changed = ResolvedHost{
        .profile_id = "p4",
        .runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .instance_id = null,
        .label = "zod",
        .phase = "failed",
        .ready = false,
        .identity_changed = true,
    };
    const e4 = (try validateHostReady(arena, id_changed)).?;
    try std.testing.expectEqual(ErrorCode.host_identity_changed, e4.code);
    try std.testing.expect(!e4.retryable);

    const auth_retry = ResolvedHost{
        .profile_id = "p5",
        .runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .instance_id = null,
        .label = "richetech",
        .phase = "failed",
        .ready = false,
        .not_ready_reason = "authentication_retry_required",
    };
    const e5 = (try validateHostReady(arena, auth_retry)).?;
    try std.testing.expectEqual(ErrorCode.host_not_ready, e5.code);
    try std.testing.expectEqualStrings("authentication_retry_required", e5.reason.?);
    try std.testing.expect(e5.retryable);
}

test "remote hosts: buildResolvedHost distinguishes failed auth retry from connecting" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var router = Router.init(std.testing.allocator, .{
        .enabled_override = true,
        .dependencies = .{ .durable_credentials = false },
    });
    defer router.deinit();

    const failed_auth_snap = Service.Snapshot{
        .profile_id = "prof-auth-fail",
        .label = "richetech",
        .transport = .direct_https,
        .access = .paired_device,
        .phase = .failed,
        .failure = .authentication,
        .retry_at_ms = null,
        .failure_reason = .authentication_required,
        .manual_retry_available = true,
        .local_port = null,
        .tunnel_lifecycle = .stopped,
        .tunnel_pid = null,
        .runtime = null,
        .identity_pin_required = false,
        .rpc_in_flight = false,
        .last_heartbeat_ms = null,
        .verified_runtime_matches_pin = true,
        .execution_ready = false,
        .device_credential_held = true,
        .credential_hydration = .loaded,
    };
    try std.testing.expect(Router.isRecoverableAuthFailure(failed_auth_snap));
    try std.testing.expect(!Router.isProfileConnecting(failed_auth_snap));
    const resolved_failed = try router.buildResolvedHost(arena, failed_auth_snap);
    try std.testing.expect(!resolved_failed.ready);
    try std.testing.expect(!resolved_failed.access_revoked);
    try std.testing.expectEqualStrings("failed", resolved_failed.phase);
    try std.testing.expectEqualStrings("authentication_retry_required", resolved_failed.not_ready_reason.?);

    var revoked_snap = failed_auth_snap;
    revoked_snap.failure_reason = .device_credential_revoked;
    try std.testing.expect(!Router.isRecoverableAuthFailure(revoked_snap));

    var session_auth_snap = failed_auth_snap;
    session_auth_snap.access = .connect;
    session_auth_snap.failure_reason = .session_authentication_required;
    try std.testing.expect(!Router.isRecoverableAuthFailure(session_auth_snap));

    const reminting_snap = Service.Snapshot{
        .profile_id = "prof-remint",
        .label = "richetech",
        .transport = .direct_https,
        .access = .paired_device,
        .phase = .ready,
        .failure = null,
        .retry_at_ms = null,
        .failure_reason = null,
        .local_port = null,
        .tunnel_lifecycle = .stopped,
        .tunnel_pid = null,
        .runtime = null,
        .identity_pin_required = false,
        .rpc_in_flight = false,
        .last_heartbeat_ms = null,
        .verified_runtime_matches_pin = true,
        .execution_ready = false,
        .device_credential_held = true,
        .credential_hydration = .loaded,
    };
    try std.testing.expect(Router.isProfileConnecting(reminting_snap));
    const resolved_remint = try router.buildResolvedHost(arena, reminting_snap);
    try std.testing.expect(!resolved_remint.ready);
    try std.testing.expectEqualStrings("connecting", resolved_remint.not_ready_reason.?);
}

test "remote hosts: FifoMutex admits enrolled waiters strictly in FIFO order under contention" {
    const Fixture = struct {
        mutex: FifoMutex = .{},
        order: [16]usize = undefined,
        count: usize = 0,

        fn run(self: *@This(), index: usize) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.order[self.count] = index;
            self.count += 1;
        }
    };
    var fixture: Fixture = .{};
    fixture.mutex.lock();
    var held = true;
    var workers: [16]?std.Thread = @splat(null);
    defer {
        if (held) fixture.mutex.unlock();
        for (workers) |worker| if (worker) |thread| thread.join();
    }
    const deadline = std.Io.Clock.awake.now(std.testing.io).nanoseconds + 5 * std.time.ns_per_s;
    for (&workers, 0..) |*worker, index| {
        worker.* = try std.Thread.spawn(.{}, Fixture.run, .{ &fixture, index });
        // Observe ticket enrollment deterministically rather than sleeping.
        while (fixture.mutex.next_ticket.load(.acquire) < index + 2) {
            if (std.Io.Clock.awake.now(std.testing.io).nanoseconds >= deadline) return error.Timeout;
            std.atomic.spinLoopHint();
        }
    }
    fixture.mutex.unlock();
    held = false;
    for (&workers) |*worker| {
        worker.*.?.join();
        worker.* = null;
    }
    try std.testing.expectEqual(workers.len, fixture.count);
    for (fixture.order, 0..) |value, index| try std.testing.expectEqual(index, value);
}

test "remote hosts: cache_mutex admits enrolled waiters strictly in FIFO order under contention" {
    var router = Router.init(std.testing.allocator, .{
        .enabled_override = true,
        .dependencies = .{ .durable_credentials = false },
    });
    defer router.deinit();

    const Fixture = struct {
        router: *Router,
        order: [12]usize = undefined,
        count: usize = 0,

        fn run(self: *@This(), index: usize) void {
            self.router.cache_mutex.lock();
            defer self.router.cache_mutex.unlock();
            self.order[self.count] = index;
            self.count += 1;
        }
    };
    var fixture: Fixture = .{ .router = &router };
    router.cache_mutex.lock();
    var held = true;
    var workers: [12]?std.Thread = @splat(null);
    defer {
        if (held) router.cache_mutex.unlock();
        for (workers) |worker| if (worker) |thread| thread.join();
    }
    const deadline = std.Io.Clock.awake.now(std.testing.io).nanoseconds + 5 * std.time.ns_per_s;
    for (&workers, 0..) |*worker, index| {
        worker.* = try std.Thread.spawn(.{}, Fixture.run, .{ &fixture, index });
        while (router.cache_mutex.next_ticket.load(.acquire) < index + 2) {
            if (std.Io.Clock.awake.now(std.testing.io).nanoseconds >= deadline) return error.Timeout;
            std.atomic.spinLoopHint();
        }
    }
    router.cache_mutex.unlock();
    held = false;
    for (&workers) |*worker| {
        worker.*.?.join();
        worker.* = null;
    }
    try std.testing.expectEqual(workers.len, fixture.count);
    for (fixture.order, 0..) |value, index| try std.testing.expectEqual(index, value);
}

test "remote hosts: mixed foreground and background Router calls preserve FIFO fairness under barge-in contention" {
    const profile_mod = @import("../runtime/profile.zig");
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const TEST_RUNTIME_ID = "11111111111111111111111111111111";
    const TEST_INSTANCE_ID = "22222222222222222222222222222222";
    const TEST_DEVICE_ID = "33333333333333333333333333333333";
    const TEST_CREDENTIAL = &@as([access_protocol.SECRET_HEX_BYTES]u8, @splat('a'));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &path_buf);
    const profiles_path = try std.fs.path.join(allocator, &.{ path_buf[0..dir_len], "profiles.json" });
    defer allocator.free(profiles_path);

    var prof = try profile_mod.Profile.createPairedDirect(allocator, io, "FairPeer", "https://fair.test", null);
    defer prof.deinit(allocator);
    try prof.setPairedDevice(allocator, TEST_DEVICE_ID, "verde-runtime/test/fair");
    try prof.setExpectedIdentity(allocator, TEST_RUNTIME_ID, TEST_INSTANCE_ID);
    prof.desired_enabled = true;
    try profiles.saveAtPath(allocator, io, profiles_path, &.{prof});

    const FakeBackend = struct {
        hold_holder: std.atomic.Value(bool) = .init(false),
        holder_entered: std.atomic.Value(bool) = .init(false),
        release_holder: std.atomic.Value(bool) = .init(false),
        order_mutex: FifoMutex = .{},
        order_len: usize = 0,
        order_tags: [64]u8 = @splat(0),

        fn retain(_: ?*anyopaque) void {}
        fn release(_: ?*anyopaque) void {}

        fn accessCall(
            _: ?*anyopaque,
            alloc: std.mem.Allocator,
            _: manager_mod.TransportTarget,
            path: []const u8,
            _: ?[]const u8,
            _: []const u8,
        ) pair_client.Error![]u8 {
            if (!std.mem.eql(u8, path, access_protocol.HTTP_ACCESS_TOKEN_PATH)) return error.ProtocolRejected;
            return std.json.Stringify.valueAlloc(alloc, .{
                .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
                .token_type = access_protocol.ACCESS_TOKEN_TYPE,
                .access_token = &@as([access_protocol.SECRET_HEX_BYTES]u8, @splat('b')),
                .expires_at_ms = @as(i64, 9_999_999_999_999),
                .scopes = &[_][]const u8{ "repository:read", "chat:read", "chat:write" },
            }, .{}) catch return error.OutOfMemory;
        }

        fn rpcCall(
            raw_ctx: ?*anyopaque,
            alloc: std.mem.Allocator,
            _: manager_mod.TransportTarget,
            _: []const u8,
            raw_body: []const u8,
        ) connection.TransportError![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            var parsed = headless.parseRequest(alloc, raw_body) catch return error.ProtocolRejected;
            defer parsed.deinit();
            const method = parsed.request.method;
            const req_id = parsed.request.id;

            if (std.mem.eql(u8, method, "core.status")) {
                const status = headless.StatusResult{
                    .runtime_id = TEST_RUNTIME_ID,
                    .instance_id = TEST_INSTANCE_ID,
                    .server_version = "1.0.0",
                    .protocol = .{ .major = headless.protocol.RUNTIME_PROTOCOL_MAJOR, .minor = 4 },
                    .runtime_capabilities = &.{ "rpc.target.v1", "chat.turns.v1" },
                    .limits = .{
                        .max_request_bytes = 65_536,
                        .max_response_bytes = 131_072,
                        .max_attachment_bytes = 1_048_576,
                        .max_parked_wait_ms = 9_000,
                        .default_page_items = 25,
                        .max_page_items = 75,
                    },
                    .headless_protocol_version = headless.HEADLESS_PROTOCOL_VERSION,
                    .min_supported = headless.MIN_SUPPORTED_PROTOCOL_VERSION,
                    .max_supported = headless.MAX_SUPPORTED_PROTOCOL_VERSION,
                    .protocol_version = 26,
                    .pid = 42,
                    .session_count = 0,
                    .chat_turn_count = 0,
                    .capabilities = headless.Capabilities.phase1(),
                };
                return headless.encodeOkResponse(alloc, req_id, status) catch return error.OutOfMemory;
            }
            if (std.mem.eql(u8, method, access_protocol.METHOD_DEVICE_SELF_GET)) {
                return headless.encodeOkResponse(alloc, req_id, .{
                    .device = .{
                        .device_id = TEST_DEVICE_ID,
                        .preset = "full",
                        .max_access_mode = "autonomous",
                        .scopes = &[_][]const u8{ "repository:read", "chat:read", "chat:write" },
                    },
                }) catch return error.OutOfMemory;
            }
            if (std.mem.eql(u8, method, "core.capabilities")) {
                return headless.encodeOkResponse(alloc, req_id, .{
                    .runtime_capabilities = &[_][]const u8{ "rpc.target.v1", "chat.turns.v1" },
                }) catch return error.OutOfMemory;
            }

            if (std.mem.eql(u8, method, "workspace.list") and self.hold_holder.swap(false, .acq_rel)) {
                self.holder_entered.store(true, .release);
                var threaded = std.Io.Threaded.init_single_threaded;
                const wait_deadline = std.Io.Clock.awake.now(threaded.io()).nanoseconds + 5 * std.time.ns_per_s;
                while (!self.release_holder.load(.acquire)) {
                    if (std.Io.Clock.awake.now(threaded.io()).nanoseconds >= wait_deadline) return error.RequestTimedOut;
                    std.atomic.spinLoopHint();
                }
            } else if (parsed.request.params == .object) {
                const tag_str = jsonString(parsed.request.params.object.get("turn_id") orelse .null) orelse
                    jsonString(parsed.request.params.object.get("workspace_id") orelse .null);
                if (tag_str) |ts| if (ts.len > 0) {
                    self.order_mutex.lock();
                    defer self.order_mutex.unlock();
                    if (self.order_len < self.order_tags.len) {
                        self.order_tags[self.order_len] = ts[0];
                        self.order_len += 1;
                    }
                };
            }

            return headless.encodeOkResponse(alloc, req_id, .{ .ok = true }) catch return error.OutOfMemory;
        }
    };

    var backend: FakeBackend = .{};
    var router = Router.init(allocator, .{
        .profile_path = profiles_path,
        .enabled_override = true,
        .initial_connect_wait_ms = 2_000,
        .busy_retry_budget_ms = 5_000,
        .rpc_timeout_ms = 5_000,
        .dependencies = .{
            .rpc_backend = .{
                .context = &backend,
                .call = FakeBackend.rpcCall,
                .retain_context = FakeBackend.retain,
                .release_context = FakeBackend.release,
            },
            .access_backend = .{
                .context = &backend,
                .call = FakeBackend.accessCall,
                .retain_context = FakeBackend.retain,
                .release_context = FakeBackend.release,
            },
            .durable_credentials = false,
        },
    });
    defer router.deinit();
    try router.hydrateDeviceCredential(prof.id, TEST_CREDENTIAL);

    // Warm the lane so the paired profile is execution_ready before contention begins.
    {
        var warm_arena = std.heap.ArenaAllocator.init(allocator);
        defer warm_arena.deinit();
        const hosts = try router.listPairedHostsAlloc(warm_arena.allocator(), false);
        try std.testing.expectEqual(@as(usize, 1), hosts.len);
        try std.testing.expect(hosts[0].ready);
    }

    const WorkerSpec = struct {
        lane: LaneKind,
        method: []const u8,
        param_key: []const u8,
        tag: []const u8,
    };
    // Mixed arrival order: older background watcher (`0`) followed by foreground (`1`),
    // background (`2`), and newer foreground calls (`3`, `4`, `5`).
    const specs = [_]WorkerSpec{
        .{ .lane = .background, .method = "chat.turn.tail", .param_key = "turn_id", .tag = "0" },
        .{ .lane = .foreground, .method = "chat.thread.list", .param_key = "workspace_id", .tag = "1" },
        .{ .lane = .background, .method = "chat.turn.tail", .param_key = "turn_id", .tag = "2" },
        .{ .lane = .foreground, .method = "chat.thread.list", .param_key = "workspace_id", .tag = "3" },
        .{ .lane = .foreground, .method = "chat.thread.list", .param_key = "workspace_id", .tag = "4" },
        .{ .lane = .foreground, .method = "chat.thread.list", .param_key = "workspace_id", .tag = "5" },
    };

    const Runner = struct {
        fn runHolder(r: *Router, pid: []const u8, err_out: *?anyerror) void {
            var out = r.call(.foreground, pid, TEST_RUNTIME_ID, TEST_INSTANCE_ID, "workspace.list", .{ .object = .empty }) catch |err| {
                err_out.* = err;
                return;
            };
            out.deinit(r.allocator);
        }

        fn runWaiter(r: *Router, pid: []const u8, spec: WorkerSpec, err_out: *?anyerror) void {
            var arena_state = std.heap.ArenaAllocator.init(r.allocator);
            defer arena_state.deinit();
            var map: std.json.ObjectMap = .empty;
            map.put(arena_state.allocator(), spec.param_key, .{ .string = spec.tag }) catch |err| {
                err_out.* = err;
                return;
            };
            var out = r.call(spec.lane, pid, TEST_RUNTIME_ID, TEST_INSTANCE_ID, spec.method, .{ .object = map }) catch |err| {
                err_out.* = err;
                return;
            };
            out.deinit(r.allocator);
        }

        fn runBargeIn(r: *Router, pid: []const u8, stop: *std.atomic.Value(bool), done_count: *std.atomic.Value(u32)) void {
            var iter: u32 = 0;
            while (!stop.load(.acquire) and iter < 16) : (iter += 1) {
                var arena_state = std.heap.ArenaAllocator.init(r.allocator);
                defer arena_state.deinit();
                var map: std.json.ObjectMap = .empty;
                map.put(arena_state.allocator(), "workspace_id", .{ .string = "B" }) catch break;
                const lane: LaneKind = if (iter % 2 == 0) .foreground else .background;
                var out = r.call(lane, pid, TEST_RUNTIME_ID, TEST_INSTANCE_ID, "chat.thread.list", .{ .object = map }) catch break;
                out.deinit(r.allocator);
                _ = done_count.fetchAdd(1, .acq_rel);
            }
        }
    };

    const deadline = std.Io.Clock.awake.now(io).nanoseconds + 5 * std.time.ns_per_s;

    // 1. Park holder inside `workspace.list` at the head of its host's queue.
    backend.hold_holder.store(true, .release);
    var holder_err: ?anyerror = null;
    var holder_thread: ?std.Thread = try std.Thread.spawn(.{}, Runner.runHolder, .{ &router, prof.id, &holder_err });
    var barge_stop: std.atomic.Value(bool) = .init(false);
    var barge_done: std.atomic.Value(u32) = .init(0);
    var barge_thread: ?std.Thread = null;
    var waiters: [specs.len]?std.Thread = @splat(null);
    var waiter_errs: [specs.len]?anyerror = @splat(null);
    defer {
        backend.release_holder.store(true, .release);
        barge_stop.store(true, .release);
        if (holder_thread) |t| t.join();
        for (waiters) |w| if (w) |t| t.join();
        if (barge_thread) |t| t.join();
    }

    while (!backend.holder_entered.load(.acquire)) {
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline) return error.Timeout;
        std.atomic.spinLoopHint();
    }
    // Calls to one host line up in that host's queue; the lane itself is free.
    try std.testing.expectEqual(@as(usize, 1), router.queuedCalls(prof.id));

    // 2. Enroll all 6 mixed background/foreground waiters in exact known arrival order.
    for (&waiters, 0..) |*slot, i| {
        slot.* = try std.Thread.spawn(.{}, Runner.runWaiter, .{ &router, prof.id, specs[i], &waiter_errs[i] });
        while (router.queuedCalls(prof.id) != i + 2) {
            if (std.Io.Clock.awake.now(io).nanoseconds >= deadline) return error.Timeout;
            std.atomic.spinLoopHint();
        }
    }

    // 3. Start a continuous newer foreground/background barge-in contender before releasing the holder.
    barge_thread = try std.Thread.spawn(.{}, Runner.runBargeIn, .{ &router, prof.id, &barge_stop, &barge_done });
    while (router.queuedCalls(prof.id) != specs.len + 2) {
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline) return error.Timeout;
        std.atomic.spinLoopHint();
    }

    // 4. Release the holder and join all enrolled waiters + barge-in contender.
    backend.release_holder.store(true, .release);
    holder_thread.?.join();
    holder_thread = null;
    if (holder_err) |err| return err;

    for (&waiters, 0..) |*slot, i| {
        slot.*.?.join();
        slot.* = null;
        if (waiter_errs[i]) |err| return err;
    }
    barge_stop.store(true, .release);
    barge_thread.?.join();
    barge_thread = null;

    // Every older enrolled waiter (`0`..`5`) MUST have been admitted in exact FIFO
    // order before any newer barge-in call (`B`).
    backend.order_mutex.lock();
    defer backend.order_mutex.unlock();
    try std.testing.expect(backend.order_len >= specs.len);
    for (specs, 0..) |spec, i| {
        try std.testing.expectEqual(spec.tag[0], backend.order_tags[i]);
    }
}

test "remote hosts: incompatible protocol stays rejected, upgraded peer auto-recovers after cooldown, and oversized user RPC never wedges host" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const profile_mod = @import("../runtime/profile.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(tmp_path);
    const profiles_path = try std.fs.path.join(allocator, &.{ tmp_path, "runtime-profiles.json" });
    defer allocator.free(profiles_path);

    const TEST_RUNTIME_ID = "0123456789abcdef0123456789abcdef";
    const TEST_INSTANCE_ID = "fedcba9876543210fedcba9876543210";
    const TEST_DEVICE_ID = "abcdef0123456789abcdef0123456789";
    const TEST_CREDENTIAL = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    var prof = try profile_mod.Profile.createPairedDirect(allocator, io, "richetech", "https://richetech.tail.test", null);
    defer prof.deinit(allocator);
    try prof.setPairedDevice(allocator, TEST_DEVICE_ID, "verde-runtime/proto/device");
    try prof.setExpectedIdentity(allocator, TEST_RUNTIME_ID, TEST_INSTANCE_ID);
    prof.desired_enabled = true;
    try profiles.saveAtPath(allocator, io, profiles_path, &.{prof});

    const TestClock = struct {
        now_ms: std.atomic.Value(u64) = .init(10_000),
        fn now(ctx: ?*anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return self.now_ms.load(.acquire);
        }
        fn advance(self: *@This(), delta: u64) void {
            _ = self.now_ms.fetchAdd(delta, .acq_rel);
        }
    };
    var clock: TestClock = .{};

    const ProtoBackend = struct {
        protocol_major: std.atomic.Value(u32) = .init(99),
        oversize_next_tail: std.atomic.Value(bool) = .init(false),
        status_calls: std.atomic.Value(u32) = .init(0),

        fn retain(_: ?*anyopaque) void {}
        fn release(_: ?*anyopaque) void {}

        fn accessCall(
            _: ?*anyopaque,
            alloc: std.mem.Allocator,
            _: manager_mod.TransportTarget,
            path: []const u8,
            _: ?[]const u8,
            _: []const u8,
        ) pair_client.Error![]u8 {
            if (!std.mem.eql(u8, path, access_protocol.HTTP_ACCESS_TOKEN_PATH)) return error.ProtocolRejected;
            return std.json.Stringify.valueAlloc(alloc, .{
                .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
                .access_token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                .token_type = access_protocol.ACCESS_TOKEN_TYPE,
                .expires_at_ms = @as(i64, 4_102_444_800_000),
                .scopes = &access_protocol.DEFAULT_SCOPE_NAMES,
            }, .{}) catch return error.OutOfMemory;
        }

        fn rpcCall(
            raw_ctx: ?*anyopaque,
            alloc: std.mem.Allocator,
            _: manager_mod.TransportTarget,
            _: []const u8,
            raw_body: []const u8,
        ) connection.TransportError![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            var parsed = headless.parseRequest(alloc, raw_body) catch return error.ProtocolRejected;
            defer parsed.deinit();
            const method = parsed.request.method;
            if (std.mem.eql(u8, method, "core.status")) {
                _ = self.status_calls.fetchAdd(1, .acq_rel);
                const status: headless.StatusResult = .{
                    .runtime_id = TEST_RUNTIME_ID,
                    .instance_id = TEST_INSTANCE_ID,
                    .server_version = "0.0.0",
                    .protocol = .{ .major = self.protocol_major.load(.acquire), .minor = 0 },
                    .runtime_capabilities = &.{ "rpc.target.v1", "chat.turns.v1" },
                    .limits = .{},
                    .headless_protocol_version = headless.HEADLESS_PROTOCOL_VERSION,
                    .min_supported = headless.MIN_SUPPORTED_PROTOCOL_VERSION,
                    .max_supported = headless.MAX_SUPPORTED_PROTOCOL_VERSION,
                    .protocol_version = 29,
                    .pid = 42,
                    .session_count = 1,
                    .chat_turn_count = 0,
                    .capabilities = headless.Capabilities.phase1(),
                };
                return headless.encodeOkResponse(alloc, parsed.request.id, status) catch return error.OutOfMemory;
            }
            if (std.mem.eql(u8, method, "chat.turn.tail") and self.oversize_next_tail.swap(false, .acq_rel)) {
                const big = alloc.alloc(u8, headless.protocol.RUNTIME_MAX_MESSAGE_BYTES + 128) catch return error.OutOfMemory;
                @memset(big, 'z');
                return big;
            }
            return headless.encodeOkResponse(alloc, parsed.request.id, .{ .workspaces = &[_]u8{} }) catch return error.OutOfMemory;
        }
    };

    var backend: ProtoBackend = .{};
    var router = Router.init(allocator, .{
        .profile_path = profiles_path,
        .clock_ctx = &clock,
        .clock_fn = TestClock.now,
        .enabled_override = true,
        .initial_connect_wait_ms = 500,
        .protocol_reprobe_cooldown_ms = 1_000,
        .rpc_timeout_ms = 2_000,
        .dependencies = .{
            .rpc_backend = .{
                .context = &backend,
                .call = ProtoBackend.rpcCall,
                .retain_context = ProtoBackend.retain,
                .release_context = ProtoBackend.release,
            },
            .access_backend = .{
                .context = &backend,
                .call = ProtoBackend.accessCall,
                .retain_context = ProtoBackend.retain,
                .release_context = ProtoBackend.release,
            },
            .durable_credentials = false,
        },
    });
    defer router.deinit();
    try router.hydrateDeviceCredential(prof.id, TEST_CREDENTIAL);

    // 1. Genuinely incompatible major version (99) is rejected as host_not_ready / unsupported (non-retryable).
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const hosts = try router.listPairedHostsAlloc(arena, false);
        try std.testing.expectEqual(@as(usize, 1), hosts.len);
        try std.testing.expect(!hosts[0].ready);
        try std.testing.expectEqualStrings("unsupported", hosts[0].not_ready_reason.?);
        const err = (try validateHostReady(arena, hosts[0])).?;
        try std.testing.expectEqual(ErrorCode.host_not_ready, err.code);
        try std.testing.expectEqualStrings("unsupported", err.reason.?);
        try std.testing.expect(!err.retryable);
    }
    const calls_after_initial = backend.status_calls.load(.acquire);
    try std.testing.expect(calls_after_initial >= 1);

    // 2. Within cooldown, incompatible peer is not hammered and stays rejected.
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const hosts = try router.listPairedHostsAlloc(arena_state.allocator(), false);
        try std.testing.expect(!hosts[0].ready);
        try std.testing.expectEqualStrings("unsupported", hosts[0].not_ready_reason.?);
        try std.testing.expectEqual(calls_after_initial, backend.status_calls.load(.acquire));
    }

    // 3. Past cooldown while STILL incompatible (major=99): re-probe runs and STILL rejects it!
    clock.advance(1_500);
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const hosts = try router.listPairedHostsAlloc(arena_state.allocator(), false);
        try std.testing.expect(!hosts[0].ready);
        try std.testing.expectEqualStrings("unsupported", hosts[0].not_ready_reason.?);
        try std.testing.expect(backend.status_calls.load(.acquire) > calls_after_initial);
    }

    // 4. Peer upgrades to compatible protocol major=1; after cooldown, router auto-recovers!
    backend.protocol_major.store(headless.protocol.RUNTIME_PROTOCOL_MAJOR, .release);
    clock.advance(1_500);
    {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const hosts = try router.listPairedHostsAlloc(arena_state.allocator(), false);
        try std.testing.expect(hosts[0].ready);
        try std.testing.expect(hosts[0].not_ready_reason == null);
    }

    // 5. An oversized user RPC (> 1 MiB) returns `response_too_large` and MUST NOT wedge host!
    backend.oversize_next_tail.store(true, .release);
    var big_out = try router.call(.background, prof.id, TEST_RUNTIME_ID, TEST_INSTANCE_ID, "chat.turn.tail", .{ .object = .empty });
    defer big_out.deinit(allocator);
    try std.testing.expectEqualStrings("response_too_large", big_out.rpc_error_code.?);

    var next_out = try router.call(.foreground, prof.id, TEST_RUNTIME_ID, TEST_INSTANCE_ID, "workspace.list", .{ .object = .empty });
    defer next_out.deinit(allocator);
    try std.testing.expect(next_out.rpc_error_code == null);
}

/// Several paired hosts behind one fake transport. Each answers at once unless
/// a method is held on it, which is how a host that accepts a request and then
/// says nothing looks from here. Also used by the tests in fleet.zig.
pub const FakeFleet = struct {
    const HOSTS: usize = 3;
    const CREDENTIAL = &@as([access_protocol.SECRET_HEX_BYTES]u8, @splat('a'));

    const Host = struct {
        /// Methods this host never answers while `held` is set.
        held: std.atomic.Value(bool) = .init(false),
        held_method: []const u8 = "host.metrics",
        entered: std.atomic.Value(u32) = .init(0),
        calls: std.atomic.Value(u32) = .init(0),
        offline: std.atomic.Value(bool) = .init(false),
        capabilities: []const []const u8 = &.{ "rpc.target.v1", "chat.turns.v1", "host.metrics.v1" },
    };

    hosts: [HOSTS]Host = @splat(.{}),
    profile_ids: [HOSTS][]u8 = undefined,
    path: []u8 = undefined,
    tmp: std.testing.TmpDir = undefined,

    fn runtimeId(index: usize) []const u8 {
        return ([HOSTS][]const u8{ &@as([32]u8, @splat('1')), &@as([32]u8, @splat('2')), &@as([32]u8, @splat('3')) })[index];
    }

    pub fn setUp(self: *FakeFleet, router: *Router, timeout_ms: u64) !void {
        const profile_mod = @import("../runtime/profile.zig");
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const folder = try self.tmp.dir.realPathFileAlloc(io, ".", allocator);
        defer allocator.free(folder);
        self.path = try std.fs.path.join(allocator, &.{ folder, "profiles.json" });
        errdefer allocator.free(self.path);

        var saved: [HOSTS]profile_mod.Profile = undefined;
        var count: usize = 0;
        defer for (saved[0..count]) |*item| item.deinit(allocator);
        for (&saved, 0..) |*item, index| {
            const label = ([HOSTS][]const u8{ "alpha", "bravo", "charlie" })[index];
            const url = ([HOSTS][]const u8{ "https://h0.test", "https://h1.test", "https://h2.test" })[index];
            item.* = try profile_mod.Profile.createPairedDirect(allocator, io, label, url, null);
            count += 1;
            try item.setPairedDevice(allocator, &@as([32]u8, @splat('d')), "verde-runtime/test/fleet");
            try item.setExpectedIdentity(allocator, runtimeId(index), &@as([32]u8, @splat('e')));
            item.desired_enabled = true;
        }
        try profiles.saveAtPath(allocator, io, self.path, &saved);

        router.* = Router.init(allocator, .{
            .profile_path = self.path,
            .enabled_override = true,
            .initial_connect_wait_ms = 2_000,
            .busy_retry_budget_ms = 5_000,
            .rpc_timeout_ms = timeout_ms,
            .dependencies = .{
                .rpc_backend = .{ .context = self, .call = rpcCall, .retain_context = keep, .release_context = keep },
                .access_backend = .{ .context = self, .call = accessCall, .retain_context = keep, .release_context = keep },
                .durable_credentials = false,
            },
        });
        errdefer router.deinit();
        for (&self.profile_ids, &saved) |*id, *item| {
            id.* = try allocator.dupe(u8, item.id);
            try router.hydrateDeviceCredential(item.id, CREDENTIAL);
        }
    }

    /// Releases every held request first, so no worker outlives the test.
    pub fn tearDown(self: *FakeFleet, router: *Router) void {
        for (&self.hosts) |*host| host.held.store(false, .release);
        router.deinit();
        for (self.profile_ids) |id| std.testing.allocator.free(id);
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn keep(_: ?*anyopaque) void {}

    fn hostIndex(target: manager_mod.TransportTarget) usize {
        const url = target.httpsUrl().?;
        return url["https://h".len] - '0';
    }

    fn accessCall(_: ?*anyopaque, alloc: std.mem.Allocator, _: manager_mod.TransportTarget, path: []const u8, _: ?[]const u8, _: []const u8) pair_client.Error![]u8 {
        if (!std.mem.eql(u8, path, access_protocol.HTTP_ACCESS_TOKEN_PATH)) return error.ProtocolRejected;
        return std.json.Stringify.valueAlloc(alloc, .{
            .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
            .token_type = access_protocol.ACCESS_TOKEN_TYPE,
            .access_token = &@as([access_protocol.SECRET_HEX_BYTES]u8, @splat('b')),
            .expires_at_ms = @as(i64, 9_999_999_999_999),
            .scopes = &[_][]const u8{ "runtime:read", "chat:read" },
        }, .{}) catch return error.OutOfMemory;
    }

    fn rpcCall(raw: ?*anyopaque, alloc: std.mem.Allocator, target: manager_mod.TransportTarget, _: []const u8, body: []const u8) connection.TransportError![]u8 {
        const self: *FakeFleet = @ptrCast(@alignCast(raw.?));
        const index = hostIndex(target);
        const host = &self.hosts[index];
        if (host.offline.load(.acquire)) return error.NetworkUnavailable;
        var parsed = headless.parseRequest(alloc, body) catch return error.ProtocolRejected;
        defer parsed.deinit();
        const method = parsed.request.method;
        const id = parsed.request.id;
        if (std.mem.eql(u8, method, "core.status")) return headless.encodeOkResponse(alloc, id, headless.StatusResult{
            .runtime_id = runtimeId(index),
            .instance_id = &@as([32]u8, @splat('e')),
            .server_version = "1.0.0",
            .protocol = .{ .major = headless.protocol.RUNTIME_PROTOCOL_MAJOR, .minor = 4 },
            .runtime_capabilities = &.{ "rpc.target.v1", "chat.turns.v1" },
            .limits = .{},
            .headless_protocol_version = headless.HEADLESS_PROTOCOL_VERSION,
            .min_supported = headless.MIN_SUPPORTED_PROTOCOL_VERSION,
            .max_supported = headless.MAX_SUPPORTED_PROTOCOL_VERSION,
            .protocol_version = 26,
            .pid = 42,
            .session_count = 0,
            .chat_turn_count = 0,
            .capabilities = headless.Capabilities.phase1(),
        }) catch return error.OutOfMemory;
        _ = host.calls.fetchAdd(1, .acq_rel);
        if (std.mem.eql(u8, method, host.held_method)) {
            _ = host.entered.fetchAdd(1, .acq_rel);
            var threaded = std.Io.Threaded.init_single_threaded;
            const give_up = std.Io.Clock.awake.now(threaded.io()).nanoseconds + 20 * std.time.ns_per_s;
            while (host.held.load(.acquire)) {
                if (std.Io.Clock.awake.now(threaded.io()).nanoseconds >= give_up) return error.RequestTimedOut;
                std.Io.sleep(threaded.io(), .fromMilliseconds(2), .awake) catch {};
            }
        }
        if (std.mem.eql(u8, method, access_protocol.METHOD_DEVICE_SELF_GET)) return headless.encodeOkResponse(alloc, id, .{ .device = .{
            .device_id = &@as([32]u8, @splat('d')),
            .preset = "monitor",
            .scopes = &[_][]const u8{ "runtime:read", "chat:read" },
        } }) catch return error.OutOfMemory;
        if (std.mem.eql(u8, method, "core.capabilities")) return headless.encodeOkResponse(alloc, id, .{ .runtime_capabilities = host.capabilities }) catch return error.OutOfMemory;
        return headless.encodeOkResponse(alloc, id, .{
            .host = runtimeId(index),
            .method = method,
            // Enough to read as `host.metrics`.
            .runtime_id = runtimeId(index),
            .sampled_at_ms = 1,
            .os = "linux",
            .arch = "x86_64",
        }) catch return error.OutOfMemory;
    }

    fn waitEntered(self: *FakeFleet, index: usize, count: u32) !void {
        const deadline = std.Io.Clock.awake.now(std.testing.io).nanoseconds + 5 * std.time.ns_per_s;
        while (self.hosts[index].entered.load(.acquire) < count) {
            if (std.Io.Clock.awake.now(std.testing.io).nanoseconds >= deadline) return error.Timeout;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
    }

    fn callOnce(self: *FakeFleet, router: *Router, index: usize, method: []const u8, timeout_ms: u64) !void {
        var outcome = try router.callWithTimeout(.foreground, self.profile_ids[index], runtimeId(index), null, method, .{ .object = .empty }, timeout_ms);
        defer outcome.deinit(std.testing.allocator);
        try std.testing.expect(outcome.rpc_error_code == null);
        try std.testing.expect(std.mem.indexOf(u8, outcome.json, runtimeId(index)) != null);
    }

    fn warm(router: *Router) !void {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        for (try router.listPairedHostsAlloc(arena_state.allocator(), false)) |host| {
            try std.testing.expect(host.ready and host.capabilities_known and !host.meta_failed);
        }
    }
};

fn elapsedMs(since: i96) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(std.testing.io).nanoseconds - since, std.time.ns_per_ms));
}

test "remote hosts: a silent host does not hold up calls or listings of other hosts" {
    var fleet: FakeFleet = .{};
    var router: Router = undefined;
    try fleet.setUp(&router, 8_000);
    defer fleet.tearDown(&router);
    try FakeFleet.warm(&router);

    const Hung = struct {
        fn run(f: *FakeFleet, r: *Router, out: *?anyerror) void {
            f.callOnce(r, 0, "host.metrics", 6_000) catch |err| {
                out.* = err;
            };
        }
    };
    fleet.hosts[0].held.store(true, .release);
    var hung_error: ?anyerror = null;
    var hung: ?std.Thread = try std.Thread.spawn(.{}, Hung.run, .{ &fleet, &router, &hung_error });
    defer if (hung) |thread| {
        fleet.hosts[0].held.store(false, .release);
        thread.join();
    };
    try fleet.waitEntered(0, 1);

    const started = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    // A companion's call to a healthy host, on both kinds of lane.
    var companion = try router.call(.foreground, fleet.profile_ids[1], FakeFleet.runtimeId(1), null, "workspace.list", .{ .object = .empty });
    companion.deinit(std.testing.allocator);
    var watcher = try router.call(.background, fleet.profile_ids[2], FakeFleet.runtimeId(2), null, "chat.turn.tail", .{ .object = .empty });
    watcher.deinit(std.testing.allocator);
    // The listing a companion's call starts with.
    try FakeFleet.warm(&router);
    try std.testing.expect(elapsedMs(started) < 2_000);
    // The silent call was still out the whole time.
    try std.testing.expectEqual(@as(usize, 1), router.queuedCalls(fleet.profile_ids[0]));

    fleet.hosts[0].held.store(false, .release);
    hung.?.join();
    hung = null;
    try std.testing.expectEqual(@as(?anyerror, null), hung_error);
}

test "remote hosts: a call that gave up blocks only its own host, until that answer is dropped" {
    var fleet: FakeFleet = .{};
    var router: Router = undefined;
    try fleet.setUp(&router, 8_000);
    defer fleet.tearDown(&router);
    try FakeFleet.warm(&router);

    // Two hosts at once: each keeps its own abandoned RPC.
    for ([_]usize{ 0, 1 }) |index| {
        fleet.hosts[index].held.store(true, .release);
        try std.testing.expectError(error.HostTimedOut, fleet.callOnce(&router, index, "host.metrics", 80));
    }
    router.lane.mutex.lock();
    try std.testing.expectEqual(@as(usize, 2), router.lane.hosts.count());
    for ([_]usize{ 0, 1 }) |index| try std.testing.expect(router.lane.hosts.get(fleet.profile_ids[index]).?.abandoned != null);
    router.lane.mutex.unlock();

    const started = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    try fleet.callOnce(&router, 2, "workspace.list", 5_000);
    try std.testing.expect(elapsedMs(started) < 2_000);
    // Its one slot is still taken, so the same host is not asked again.
    const asked = fleet.hosts[0].calls.load(.acquire);
    try std.testing.expectError(error.HostTimedOut, fleet.callOnce(&router, 0, "workspace.list", 80));
    try std.testing.expectEqual(asked, fleet.hosts[0].calls.load(.acquire));

    // Host 0 answers late: that answer is dropped and the next call goes through.
    fleet.hosts[0].held.store(false, .release);
    try fleet.callOnce(&router, 0, "workspace.list", 5_000);
    router.lane.mutex.lock();
    defer router.lane.mutex.unlock();
    try std.testing.expectEqual(@as(?HostQueue, null), router.lane.hosts.get(fleet.profile_ids[0]));
    try std.testing.expect(router.lane.hosts.get(fleet.profile_ids[1]).?.abandoned != null);
}

test "remote hosts: fan-out hands over healthy answers while another host is silent or offline" {
    var fleet: FakeFleet = .{};
    var router: Router = undefined;
    try fleet.setUp(&router, 8_000);
    defer fleet.tearDown(&router);
    try FakeFleet.warm(&router);

    const Collected = struct {
        order: [5]usize = undefined,
        count: usize = 0,
        errors: [5]?anyerror = @splat(null),
        first_ms: i64 = 0,
        started: i96,

        fn onResult(raw: *anyopaque, index: usize, result: TimedCallError!CallOutcome) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.count == 0) self.first_ms = elapsedMs(self.started);
            self.order[self.count] = index;
            self.count += 1;
            var outcome = result catch |err| {
                self.errors[index] = err;
                return;
            };
            outcome.deinit(std.testing.allocator);
        }
    };
    fleet.hosts[0].held.store(true, .release);
    fleet.hosts[2].offline.store(true, .release);
    var got: Collected = .{ .started = std.Io.Clock.awake.now(std.testing.io).nanoseconds };
    const empty: std.json.Value = .{ .object = .empty };
    try router.fanOut(&.{
        .{ .profile_id = fleet.profile_ids[0], .expected_runtime_id = FakeFleet.runtimeId(0), .method = "host.metrics", .params = empty, .timeout_ms = 400 },
        // Behind the silent one on the same host.
        .{ .profile_id = fleet.profile_ids[0], .expected_runtime_id = FakeFleet.runtimeId(0), .method = "usage.summary", .params = empty, .timeout_ms = 5_000 },
        .{ .profile_id = fleet.profile_ids[1], .expected_runtime_id = FakeFleet.runtimeId(1), .method = "host.metrics", .params = empty, .timeout_ms = 400 },
        .{ .profile_id = fleet.profile_ids[2], .expected_runtime_id = FakeFleet.runtimeId(2), .method = "host.metrics", .params = empty, .timeout_ms = 400 },
        .{ .profile_id = fleet.profile_ids[1], .expected_runtime_id = FakeFleet.runtimeId(1), .method = "machines.overview", .params = empty, .timeout_ms = 400 },
    }, .{ .context = &got, .on_result = Collected.onResult }, null);
    try std.testing.expect(elapsedMs(got.started) < 3_000);
    try std.testing.expectEqual(@as(usize, 5), got.count);
    try std.testing.expect(got.first_ms < 400);
    try std.testing.expectEqual(@as(?anyerror, error.HostTimedOut), got.errors[0]);
    try std.testing.expectEqual(@as(?anyerror, error.HostTimedOut), got.errors[1]);
    try std.testing.expectEqual(@as(?anyerror, null), got.errors[2]);
    try std.testing.expectEqual(@as(?anyerror, error.HostOffline), got.errors[3]);
    try std.testing.expectEqual(@as(?anyerror, error.UnsupportedRemoteMethod), got.errors[4]);

    // A caller that shuts down does not wait for the silent host.
    const canceled: std.atomic.Value(bool) = .init(true);
    got = .{ .started = std.Io.Clock.awake.now(std.testing.io).nanoseconds };
    try router.fanOut(&.{
        .{ .profile_id = fleet.profile_ids[0], .expected_runtime_id = FakeFleet.runtimeId(0), .method = "host.metrics", .params = empty, .timeout_ms = 60_000 },
    }, .{ .context = &got, .on_result = Collected.onResult }, &canceled);
    try std.testing.expectEqual(@as(?anyerror, error.RemoteRequestCanceled), got.errors[0]);
    try std.testing.expect(elapsedMs(got.started) < 2_000);
}

test "remote hosts: a host silent about its capabilities is listed as unknown and delays only one listing" {
    var fleet: FakeFleet = .{};
    fleet.hosts[0].held_method = "core.capabilities";
    fleet.hosts[0].held.store(true, .release);
    var router: Router = undefined;
    try fleet.setUp(&router, 8_000);
    defer fleet.tearDown(&router);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try router.listPairedHostsAlloc(arena, false);
    try std.testing.expect(first[0].ready and !first[0].capabilities_known);
    try std.testing.expect(first[1].capabilities_known and first[2].capabilities_known);
    const started = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    const second = try router.listPairedHostsAlloc(arena, false);
    try std.testing.expect(!second[0].capabilities_known);
    try std.testing.expect(elapsedMs(started) < 1_000);

    // Any later use of the router picks the late answer up.
    fleet.hosts[0].held.store(false, .release);
    const deadline = std.Io.Clock.awake.now(std.testing.io).nanoseconds + 5 * std.time.ns_per_s;
    while (!router.hostHasCapability(fleet.profile_ids[0], "host.metrics.v1")) {
        if (std.Io.Clock.awake.now(std.testing.io).nanoseconds >= deadline) return error.Timeout;
        _ = try router.listPairedHostsAlloc(arena, false);
    }

    const saved = try router.savedProfilesAlloc(arena);
    try std.testing.expectEqual(@as(usize, 3), saved.len);
    try std.testing.expectEqualStrings("alpha", saved[0].label);
    try std.testing.expectEqualStrings(FakeFleet.runtimeId(0), saved[0].runtime_id.?);
    try std.testing.expect(!saved[0].needs_app);
}
