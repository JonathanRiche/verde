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

const Lane = struct {
    mutex: FifoMutex = .{},
    service: ?Service = null,
    abandoned: ?Service.RpcTicket = null,
    profiles_refreshed_at: u64 = 0,

    fn deinit(self: *Lane) void {
        if (self.service) |*svc| svc.deinit();
        self.service = null;
        self.abandoned = null;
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

pub const Router = struct {
    allocator: std.mem.Allocator,
    threaded: std.Io.Threaded,
    config: Config = .{},
    owned_profile_path: ?[]u8 = null,
    /// Single shared `Service` lane so one `device_id` owns one bearer session
    /// on B's gateway (avoiding `PairCredentialManager` per-device slot eviction).
    /// `lane.mutex` uses FIFO ticket admission so neither newer foreground nor
    /// newer background arrivals can barge ahead of or starve older waiters.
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
        self.lane.deinit();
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

        self.lane.deinit();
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
        const lane = self.lanePtr(lane_kind);
        lane.mutex.lock();
        defer lane.mutex.unlock();
        const service = self.readyServiceLocked(lane, false) catch return;
        self.refreshHostMetaLocked(service, lane, profile_id, expected_runtime_id) catch {};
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

    /// Must be called with `lane.mutex` held.
    fn readyServiceLocked(self: *Router, lane: *Lane, force_reload: bool) !*Service {
        const io = self.threaded.io();
        var just_initialized = false;
        if (lane.service == null) {
            const path = try self.resolveProfilePathAlloc();
            defer self.allocator.free(path);
            lane.service = try Service.init(self.allocator, io, path, self.config.dependencies);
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
        if (lane.abandoned) |ticket| {
            if (try service.takeRpcResult(ticket)) |result| {
                var owned = result;
                owned.deinit();
                lane.abandoned = null;
            }
        }
        const auth_reprobed = self.recoverAuthFailuresLocked(service);
        const protocol_reprobed = self.recoverProtocolFailuresLocked(service);
        const reprobed = auth_reprobed or protocol_reprobed;
        // Give connecting/reconnecting profiles a brief bounded wall-clock window
        // so list_hosts or a tool call observes freshly connected hosts promptly.
        if ((just_initialized or reprobed or anyProfileConnecting(service, self.allocator)) and self.config.initial_connect_wait_ms > 0) {
            const wait_ms = if (reprobed) @max(self.config.initial_connect_wait_ms, 1_500) else self.config.initial_connect_wait_ms;
            const wait_deadline = self.realNowMs() + wait_ms;
            while (self.realNowMs() < wait_deadline) {
                if (!anyProfileConnecting(service, self.allocator)) break;
                try std.Io.sleep(io, .fromMilliseconds(15), .awake);
                try service.poll(self.nowMs());
            }
        }
        self.observeSettledSnapshotsLocked(service);
        return service;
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

    fn anyProfileConnecting(service: *const Service, allocator: std.mem.Allocator) bool {
        const snaps = service.snapshotsAlloc(allocator) catch return false;
        defer allocator.free(snaps);
        for (snaps) |snap| {
            if (isProfileConnecting(snap)) return true;
        }
        return false;
    }

    /// Forces a profile reload on the specified lane (used when profiles changed on disk).
    pub fn reloadProfiles(self: *Router, lane_kind: LaneKind) !void {
        const lane = self.lanePtr(lane_kind);
        lane.mutex.lock();
        defer lane.mutex.unlock();
        _ = try self.readyServiceLocked(lane, true);
    }

    /// Lists all paired hosts on A, refreshing cached `device.self.get` and
    /// `core.capabilities` for ready hosts whose cache expired.
    ///
    /// Caller MUST have already verified companion identity and kill switch!
    pub fn listPairedHostsAlloc(self: *Router, arena: std.mem.Allocator, force_reload: bool) ![]ResolvedHost {
        const lane = &self.lane;
        lane.mutex.lock();
        defer lane.mutex.unlock();

        const service = try self.readyServiceLocked(lane, force_reload);
        const snapshots = try service.snapshotsAlloc(self.allocator);
        defer self.allocator.free(snapshots);

        // If any host's device_id changed (e.g. re-paired), clear its revocation latch.
        for (snapshots) |snap| {
            if (snap.access != .paired_device and snap.access != .connect) continue;
            self.reconcileDeviceIdChange(snap.profile_id, snap.device_id);
        }

        // Refresh metadata for ready, non-revoked paired hosts whose cache is stale.
        const now = self.nowMs();
        for (snapshots) |snap| {
            if (snap.access != .paired_device and snap.access != .connect) continue;
            if (!snap.execution_ready or !snap.verified_runtime_matches_pin) continue;
            const runtime = snap.runtime orelse continue;
            if (self.isHostRevoked(snap.profile_id)) continue;
            if (self.metaNeedsRefresh(snap.profile_id, now)) {
                self.refreshHostMetaLocked(service, lane, snap.profile_id, runtime.runtime_id) catch {};
            }
        }

        // Re-read snapshots after any metadata calls (which may have detected revocation/offline).
        const fresh_snapshots = try service.snapshotsAlloc(self.allocator);
        defer self.allocator.free(fresh_snapshots);

        var out: std.ArrayList(ResolvedHost) = .empty;
        for (fresh_snapshots) |snap| {
            // Only paired/connect profiles represent paired hosts.
            if (snap.access != .paired_device and snap.access != .connect) continue;
            try out.append(arena, try self.buildResolvedHost(arena, snap));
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
        var preset: ?[]const u8 = null;
        var max_access_mode: ?[]const u8 = null;

        if (cached) |meta| {
            for (meta.capabilities.items) |c| try caps.append(arena, try arena.dupe(u8, c));
            for (meta.scopes.items) |sc| try scopes.append(arena, try arena.dupe(u8, sc));
            scope_mask = meta.scope_mask;
            access_known = meta.access_known;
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
            .preset = preset,
            .max_access_mode = max_access_mode,
        };
    }

    /// Calls `device.self.get` and `core.capabilities` on B using the already-locked
    /// service to refresh the host's cached effective access and capability list.
    fn refreshHostMetaLocked(
        self: *Router,
        service: *Service,
        lane: *Lane,
        profile_id: []const u8,
        expected_runtime_id: []const u8,
    ) !void {
        var scratch_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_arena.deinit();
        const arena = scratch_arena.allocator();

        // 1. Fetch `device.self.get`
        var self_scopes: std.ArrayList([]const u8) = .empty;
        var self_scope_mask: u16 = 0;
        var self_access_known = false;
        var self_preset: ?[]const u8 = null;
        var self_max_mode: ?[]const u8 = null;
        var self_device_id: ?[]const u8 = null;

        if (self.rawCallServiceLocked(service, lane, profile_id, expected_runtime_id, null, access_protocol.METHOD_DEVICE_SELF_GET, .{ .object = .empty })) |outcome_val| {
            var outcome = outcome_val;
            defer outcome.deinit(self.allocator);
            if (isRevocationErrorCode(outcome.rpc_error_code)) {
                self.markHostRevoked(profile_id);
                return;
            }
            if (outcome.rpc_error_code == null) {
                if (std.json.parseFromSliceLeaky(std.json.Value, arena, outcome.json, .{})) |parsed| {
                    if (parsed == .object) {
                        if (parsed.object.get("result")) |res| {
                            if (res == .object) {
                                const device_obj = if (res.object.get("device")) |d| (if (d == .object) d.object else res.object) else res.object;
                                if (jsonString(device_obj.get("device_id") orelse .null)) |did| self_device_id = did;
                                if (jsonString(device_obj.get("preset") orelse .null)) |p| self_preset = p;
                                if (jsonString(device_obj.get("max_access_mode") orelse .null)) |m| self_max_mode = m;
                                if (device_obj.get("scopes")) |sc_val| {
                                    if (sc_val == .array) {
                                        for (sc_val.array.items) |item| {
                                            if (item == .string) {
                                                try self_scopes.append(arena, item.string);
                                                if (access_protocol.parseScope(item.string)) |parsed_scope| {
                                                    self_scope_mask |= access_protocol.scopeBit(parsed_scope);
                                                } else |_| {}
                                            }
                                        }
                                        self_access_known = true;
                                    }
                                }
                            }
                        }
                    }
                } else |_| {}
            }
        } else |err| {
            if (err == error.HostAccessRevoked) {
                self.markHostRevoked(profile_id);
                return;
            }
        }

        // 2. Fetch `core.capabilities`
        var caps: std.ArrayList([]const u8) = .empty;
        if (self.rawCallServiceLocked(service, lane, profile_id, expected_runtime_id, null, "core.capabilities", .{ .object = .empty })) |outcome_val| {
            var outcome = outcome_val;
            defer outcome.deinit(self.allocator);
            if (outcome.rpc_error_code == null) {
                if (std.json.parseFromSliceLeaky(std.json.Value, arena, outcome.json, .{})) |parsed| {
                    if (parsed == .object) {
                        if (parsed.object.get("result")) |res| {
                            if (res == .object) {
                                if (res.object.get("runtime_capabilities")) |rc| {
                                    if (rc == .array) {
                                        for (rc.array.items) |item| {
                                            if (item == .string) try caps.append(arena, item.string);
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else |_| {}
            }
        } else |_| {}

        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        const entry = try self.ensureMetaEntryLocked(profile_id);
        entry.clearMetaKeepRevocation(self.allocator);
        for (caps.items) |cap| try entry.capabilities.append(self.allocator, try self.allocator.dupe(u8, cap));
        for (self_scopes.items) |sc| try entry.scopes.append(self.allocator, try self.allocator.dupe(u8, sc));
        entry.scope_mask = self_scope_mask;
        entry.access_known = self_access_known;
        if (self_preset) |p| entry.preset = try self.allocator.dupe(u8, p);
        if (self_max_mode) |m| entry.max_access_mode = try self.allocator.dupe(u8, m);
        if (self_device_id) |did| {
            if (entry.device_id) |old| self.allocator.free(old);
            entry.device_id = try self.allocator.dupe(u8, did);
        }
        entry.fetched_at_ms = self.nowMs();
    }

    /// Forces an immediate refresh of `device.self.get` + `core.capabilities` for
    /// one host (e.g. on a stale-cache pre-check denial or authorization failure).
    pub fn refreshHostMeta(self: *Router, profile_id: []const u8, expected_runtime_id: []const u8) !void {
        const lane = &self.lane;
        lane.mutex.lock();
        defer lane.mutex.unlock();
        const service = try self.readyServiceLocked(lane, false);
        try self.refreshHostMetaLocked(service, lane, profile_id, expected_runtime_id);
    }

    /// Executes an allowlisted JSON-RPC call against a paired host on the chosen lane.
    ///
    /// Re-verifies the pinned `runtime_id` (and optional `expected_instance_id`),
    /// checks the static allowlist, and performs bounded retry on `RuntimeRpcBusy`.
    pub fn call(
        self: *Router,
        lane_kind: LaneKind,
        profile_id: []const u8,
        expected_runtime_id: []const u8,
        expected_instance_id: ?[]const u8,
        method: []const u8,
        params: std.json.Value,
    ) CallError!CallOutcome {
        if (!self.isEnabled()) return error.RemoteHostsDisabled;
        if (!isAllowedRpc(method)) return error.UnsupportedRemoteMethod;
        if (self.isHostRevoked(profile_id)) return error.HostAccessRevoked;

        const lane = self.lanePtr(lane_kind);
        lane.mutex.lock();
        defer lane.mutex.unlock();

        const service = self.readyServiceLocked(lane, false) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.HostOffline,
        };
        return self.rawCallServiceLocked(service, lane, profile_id, expected_runtime_id, expected_instance_id, method, params);
    }

    fn rawCallServiceLocked(
        self: *Router,
        service: *Service,
        lane: *Lane,
        profile_id: []const u8,
        expected_runtime_id: []const u8,
        expected_instance_id: ?[]const u8,
        method: []const u8,
        params: std.json.Value,
    ) CallError!CallOutcome {
        const io = self.threaded.io();
        const busy_deadline = self.realNowMs() + self.config.busy_retry_budget_ms;
        var stale_bearer_retries: u8 = 0;
        var auth_reprobe_count: u8 = 0;
        var connecting_waits: u8 = 0;
        var not_ready_retries: u8 = 0;

        call_loop: while (true) {
            if (lane.abandoned) |ticket| {
                if (service.takeRpcResult(ticket) catch null) |result| {
                    var owned = result;
                    owned.deinit();
                    lane.abandoned = null;
                }
            }
            if (lane.abandoned != null) {
                if (self.realNowMs() >= busy_deadline) return error.HostOffline;
                std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
                service.poll(self.nowMs()) catch {};
                continue;
            }

            const snap = service.snapshot(profile_id) orelse return error.UnknownHost;
            if (snap.failure_reason != null and snap.failure_reason.? == .device_credential_revoked) {
                self.markHostRevoked(profile_id);
                return error.HostAccessRevoked;
            }
            if (isRecoverableAuthFailure(snap) and auth_reprobe_count < 2 and self.realNowMs() < busy_deadline) {
                // Non-revoked auth failure (e.g. sibling-process bearer eviction
                // on a 1-slot gateway): re-probe with the held device credential
                // to distinguish transient bearer churn from real revocation.
                auth_reprobe_count += 1;
                service.retry(profile_id, self.nowMs()) catch {};
                const probe_deadline = @min(busy_deadline, self.realNowMs() + @max(self.config.initial_connect_wait_ms, 1_500));
                while (self.realNowMs() < probe_deadline) {
                    service.poll(self.nowMs()) catch {};
                    const post = service.snapshot(profile_id) orelse break;
                    if (post.failure_reason != null and post.failure_reason.? == .device_credential_revoked) {
                        self.markHostRevoked(profile_id);
                        return error.HostAccessRevoked;
                    }
                    if (post.execution_ready and post.failure == null) break;
                    if (!isProfileConnecting(post)) break;
                    std.Io.sleep(io, .fromMilliseconds(15), .awake) catch {};
                }
                continue;
            }
            if (isProfileConnecting(snap) and connecting_waits < 3 and self.config.initial_connect_wait_ms > 0 and self.realNowMs() < busy_deadline) {
                // Wait boundedly when the runtime is actively connecting, handshaking,
                // or completing an in-flight silent bearer re-mint (`phase=.ready`,
                // `!execution_ready`, `failure=null`) rather than failing immediately.
                connecting_waits += 1;
                const connect_deadline = @min(busy_deadline, self.realNowMs() + @max(self.config.initial_connect_wait_ms, 1_500));
                while (self.realNowMs() < connect_deadline) {
                    service.poll(self.nowMs()) catch {};
                    const post = service.snapshot(profile_id) orelse break;
                    if (post.failure_reason != null and post.failure_reason.? == .device_credential_revoked) {
                        self.markHostRevoked(profile_id);
                        return error.HostAccessRevoked;
                    }
                    if (post.execution_ready and post.failure == null) break;
                    if (!isProfileConnecting(post)) break;
                    std.Io.sleep(io, .fromMilliseconds(15), .awake) catch {};
                }
                continue;
            }
            if (snap.failure == .identity or (snap.failure_reason != null and snap.failure_reason.? == .identity_changed)) {
                return error.HostIdentityChanged;
            }
            if (!snap.execution_ready or !snap.verified_runtime_matches_pin) {
                if (snap.failure == .network or snap.failure == .tunnel_spawn or snap.failure == .tunnel_readiness or snap.failure == .tunnel_wait or snap.failure == .tunnel_exited or snap.failure == .authentication) {
                    return error.HostOffline;
                }
                return error.HostNotReady;
            }
            const runtime = snap.runtime orelse return error.HostNotReady;
            if (!std.mem.eql(u8, runtime.runtime_id, expected_runtime_id)) {
                return error.HostIdentityChanged;
            }
            if (expected_instance_id) |exp_inst| {
                if (exp_inst.len > 0 and !std.mem.eql(u8, runtime.instance_id, exp_inst)) {
                    return error.HostInstanceChanged;
                }
            }

            const ticket = service.beginRpc(profile_id, method, params) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.RuntimeRpcBusy => {
                    if (self.realNowMs() >= busy_deadline) return error.HostOffline;
                    std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
                    service.poll(self.nowMs()) catch {};
                    continue;
                },
                error.UnknownRuntimeProfile => return error.UnknownHost,
                error.RuntimeNotExecutionReady => {
                    if (not_ready_retries < 3 and self.config.initial_connect_wait_ms > 0 and self.realNowMs() < busy_deadline) {
                        not_ready_retries += 1;
                        std.Io.sleep(io, .fromMilliseconds(15), .awake) catch {};
                        service.poll(self.nowMs()) catch {};
                        continue;
                    }
                    return error.HostNotReady;
                },
                else => return error.HostOffline,
            };
            _ = self.dispatched_rpc_count.fetchAdd(1, .acq_rel);

            var pending = true;
            errdefer if (pending) {
                lane.abandoned = ticket;
            };
            const deadline = self.realNowMs() + self.config.rpc_timeout_ms;
            while (self.realNowMs() < deadline) {
                service.poll(self.nowMs()) catch {};
                const maybe_result = service.takeRpcResult(ticket) catch return error.HostOffline;
                if (maybe_result) |result| {
                    pending = false;
                    var owned = result;
                    defer owned.deinit();
                    return switch (owned) {
                        .response => |response| try self.parseCallOutcome(profile_id, response.json),
                        .failed => |failure| blk: {
                            switch (failure) {
                                .permission_denied => {
                                    self.invalidateHostCache(profile_id, false);
                                    break :blk error.HostPermissionDenied;
                                },
                                .authentication => {
                                    // A 401 on /api/rpc can mean a gateway restart or a sibling
                                    // local process (e.g. verde-gui) evicting this device's bearer
                                    // on an older 1-slot gateway. Re-mint and re-probe boundedly;
                                    // latch `host_access_revoked` ONLY on authoritative
                                    // `device_credential_revoked` from `/api/access/token`.
                                    if (stale_bearer_retries < 3 and self.realNowMs() < busy_deadline) {
                                        stale_bearer_retries += 1;
                                        var retried_this_attempt = false;
                                        if (service.snapshot(profile_id)) |cur| {
                                            if (cur.failure_reason != null and cur.failure_reason.? == .device_credential_revoked) {
                                                self.markHostRevoked(profile_id);
                                                return error.HostAccessRevoked;
                                            }
                                            if (isRecoverableAuthFailure(cur)) {
                                                retried_this_attempt = true;
                                                service.retry(profile_id, self.nowMs()) catch {};
                                            }
                                        }
                                        const remint_deadline = @min(busy_deadline, self.realNowMs() + @max(self.config.initial_connect_wait_ms, 1_500));
                                        while (self.realNowMs() < remint_deadline) {
                                            service.poll(self.nowMs()) catch {};
                                            const post = service.snapshot(profile_id) orelse break;
                                            if (post.failure_reason != null and post.failure_reason.? == .device_credential_revoked) {
                                                self.markHostRevoked(profile_id);
                                                return error.HostAccessRevoked;
                                            }
                                            if (post.execution_ready and post.failure == null) break;
                                            if (!retried_this_attempt and isRecoverableAuthFailure(post)) {
                                                // Second consecutive bearer 401 exhausted `recoverStaleBearer`;
                                                // explicitly re-probe device auth to prove whether revoked.
                                                retried_this_attempt = true;
                                                service.retry(profile_id, self.nowMs()) catch break;
                                                std.Io.sleep(io, .fromMilliseconds(15), .awake) catch {};
                                                continue;
                                            }
                                            if (!isProfileConnecting(post)) break;
                                            std.Io.sleep(io, .fromMilliseconds(15), .awake) catch {};
                                        }
                                        if (service.snapshot(profile_id)) |post| {
                                            if (post.failure_reason != null and post.failure_reason.? == .device_credential_revoked) {
                                                self.markHostRevoked(profile_id);
                                                return error.HostAccessRevoked;
                                            }
                                            if (post.execution_ready and post.failure == null) continue :call_loop;
                                        }
                                    }
                                    if (service.snapshot(profile_id)) |post| {
                                        if (post.failure_reason != null and post.failure_reason.? == .device_credential_revoked) {
                                            self.markHostRevoked(profile_id);
                                            break :blk error.HostAccessRevoked;
                                        }
                                    }
                                    // Never falsely latch permanent revocation without authoritative
                                    // device-auth rejection; report retryable offline/auth churn.
                                    break :blk error.HostOffline;
                                },
                                .identity => break :blk error.HostIdentityChanged,
                                .missing_credential, .unsupported_transport, .protocol => break :blk error.HostNotReady,
                                else => break :blk error.HostOffline,
                            }
                        },
                        .canceled => error.RemoteRequestCanceled,
                    };
                }
                std.Io.sleep(io, .fromMilliseconds(15), .awake) catch {};
            }
            return error.HostOffline;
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

    // 1. Park holder inside `workspace.list` while holding `router.lane.mutex`.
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
    const base_ticket = router.lane.mutex.next_ticket.load(.acquire);

    // 2. Enroll all 6 mixed background/foreground waiters in exact known arrival order.
    for (&waiters, 0..) |*slot, i| {
        slot.* = try std.Thread.spawn(.{}, Runner.runWaiter, .{ &router, prof.id, specs[i], &waiter_errs[i] });
        const expected_ticket = base_ticket +% @as(u32, @intCast(i + 1));
        while (router.lane.mutex.next_ticket.load(.acquire) != expected_ticket) {
            if (std.Io.Clock.awake.now(io).nanoseconds >= deadline) return error.Timeout;
            std.atomic.spinLoopHint();
        }
    }

    // 3. Start a continuous newer foreground/background barge-in contender before releasing the holder.
    barge_thread = try std.Thread.spawn(.{}, Runner.runBargeIn, .{ &router, prof.id, &barge_stop, &barge_done });
    const expected_barge_ticket = base_ticket +% @as(u32, @intCast(specs.len + 1));
    while (router.lane.mutex.next_ticket.load(.acquire) != expected_barge_ticket) {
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
