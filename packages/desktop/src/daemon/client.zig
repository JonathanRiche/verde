//! Lightweight client transport for the persistent Verde daemon.
//!
//! Keep this module free of daemon stores, provider implementations, and PTY
//! ownership so desktop UI code can issue RPCs without compiling the server.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const headless = @import("headless");
const approval_policy = @import("approval_policy.zig");
const mcp_endpoint = @import("../mcp/endpoint.zig");
const platform_ipc = @import("../platform/ipc.zig");
const own_scope = @import("../platform/own_scope.zig");
const process_env = @import("../platform/env.zig");
const platform_runtime = @import("platform_runtime");
const request_caller = @import("request_caller.zig");
const runtime_log = @import("../runtime/log.zig");

const log = std.log.scoped(.daemon_client);

pub const SOCKET_NAME = "verde-sessionizer.sock";
pub const LIVE_SOCKET_NAME = "verde.sock";
pub const WINDOWS_PIPE_PREFIX = "\\\\.\\pipe\\verde-sessionizer-";
pub const SESSIONIZER_SOCKET_ENV_NAME = "VERDE_SESSIONIZER_SOCKET";
pub const SESSION_DAEMON_STORE_DIR_ENV_NAME = "VERDE_SESSION_DAEMON_STORE_DIR";
pub const PROTOCOL_VERSION = headless.session_protocol.PROTOCOL_VERSION;
pub const DEFAULT_COLS = headless.session_protocol.DEFAULT_COLS;
pub const DEFAULT_ROWS = headless.session_protocol.DEFAULT_ROWS;
pub const stableSessionId = headless.session_protocol.stableSessionId;

const MAX_MESSAGE_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_RESPONSE_BYTES: usize = MAX_MESSAGE_BYTES;
const REQUEST_TIMEOUT_MS: u32 = 5_000;
const SUBMIT_PROBE_TIMEOUT_MS: u32 = 250;
const REPLACEMENT_WAIT_MS: i64 = 5 * std.time.ms_per_s;
const REPLACEMENT_GONE_GRACE_MS: i64 = 1 * std.time.ms_per_s;
const REPLACEMENT_POLL_MS: i64 = 50;
const REPLACEMENT_BIND_WAIT_MS: i64 = 1 * std.time.ms_per_s;
const LEGACY_TERMINATION_GRACE_MS: i64 = 500;

/// Oldest session protocol this client keeps using while that daemon cannot
/// drain for an upgrade. Protocol 28 shipped in v0.1.113 through v0.1.130;
/// every RPC those daemons serve still accepts this client's requests
/// (request fields added since are optional and ignored there), and this
/// client decodes their replies with defaults for the newer fields. Features
/// that need newer RPCs are gated on `core.capabilities` instead. Raise this
/// when a release stops working against an older daemon.
pub const MIN_COMPATIBLE_DAEMON_PROTOCOL_VERSION: u32 = 28;
/// How long a refused upgrade is remembered before the next drain request.
/// Bounds both the cost of re-asking (one immediate refusal) and how long an
/// old daemon that just became idle keeps running before it is replaced.
pub const UPGRADE_RECHECK_INTERVAL_MS: i64 = 15 * std.time.ms_per_s;
/// Forced restart budget: ending sessions waits for each shell to exit, so
/// allow several rounds before giving up and reporting what still runs.
pub const RESTART_DEFAULT_TIMEOUT_MS: i64 = 30 * std.time.ms_per_s;
const RESTART_POLL_MS: i64 = 100;
const RESTART_GONE_GRACE_MS: i64 = 10 * std.time.ms_per_s;
const SESSION_KILL_REQUEST_TIMEOUT_MS: u32 = 15_000;
const MAX_VERSION_BYTES: usize = 32;

pub fn socketPath(allocator: std.mem.Allocator, pref_path: []const u8) ![]u8 {
    if (try endpointOverrideAlloc(allocator)) |override| return override;
    return defaultSocketPath(allocator, pref_path);
}

pub fn defaultSocketPath(allocator: std.mem.Allocator, pref_path: []const u8) ![]u8 {
    if (builtin.os.tag == .windows) return windowsPipeName(allocator, pref_path);
    return std.fs.path.join(allocator, &.{ pref_path, SOCKET_NAME });
}

fn endpointOverrideAlloc(allocator: std.mem.Allocator) !?[]u8 {
    const environ: std.process.Environ = if (builtin.os.tag == .windows)
        .{ .block = .global }
    else
        .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    const raw = environ.getAlloc(allocator, SESSIONIZER_SOCKET_ENV_NAME) catch |err| switch (err) {
        error.EnvironmentVariableMissing => return null,
        else => return err,
    };
    errdefer allocator.free(raw);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) {
        allocator.free(raw);
        return null;
    }
    if (trimmed.ptr == raw.ptr and trimmed.len == raw.len) return raw;
    const owned = try allocator.dupe(u8, trimmed);
    allocator.free(raw);
    return owned;
}

fn windowsPipeName(allocator: std.mem.Allocator, pref_path: []const u8) ![]u8 {
    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(allocator);
    var end = pref_path.len;
    while (end > 0 and (pref_path[end - 1] == '\\' or pref_path[end - 1] == '/')) : (end -= 1) {}
    for (pref_path[0..end]) |byte| {
        const canonical = if (byte == '/') '\\' else std.ascii.toLower(byte);
        try normalized.append(allocator, canonical);
    }
    const hash = std.hash.Wyhash.hash(0, normalized.items);
    return std.fmt.allocPrint(allocator, "{s}{x:0>16}", .{ WINDOWS_PIPE_PREFIX, hash });
}

pub const HeadlessTransport = struct {
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    timeout_ms: u32 = REQUEST_TIMEOUT_MS,
    /// Lets a long-poll owner abandon a parked request promptly (see
    /// `platform_ipc.Options.cancel`); set by another thread at shutdown.
    cancel: ?*const std.atomic.Value(bool) = null,

    /// What to do with a response, before anybody else sees it.
    pub const Then = union(enum) {
        take,
        /// Send the very same request once more.
        again,
        /// Allocated like the response.
        instead: []u8,
    };
    /// Set while a tool of an agent runs: a request may wait for the person's
    /// yes (daemon/tool_yes.zig).
    pub threadlocal var on_response: ?*const fn (allocator: std.mem.Allocator, response: []const u8) anyerror!Then = null;

    pub fn send(ctx: *anyopaque, request_json: []const u8) anyerror![]u8 {
        const self: *HeadlessTransport = @ptrCast(@alignCast(ctx));
        while (true) {
            const response = try self.sendOnce(request_json);
            const look = on_response orelse return response;
            errdefer self.allocator.free(response);
            switch (try look(self.allocator, response)) {
                .take => return response,
                .again => self.allocator.free(response),
                .instead => |other| {
                    self.allocator.free(response);
                    return other;
                },
            }
        }
    }

    fn sendOnce(self: *HeadlessTransport, request_json: []const u8) anyerror![]u8 {
        std.debug.assert(self.timeout_ms > 0);
        const endpoint = try socketPath(self.allocator, self.pref_path);
        defer self.allocator.free(endpoint);
        const marked = try request_caller.markedAlloc(self.allocator, request_json);
        defer request_caller.freeMarked(self.allocator, marked);
        return platform_ipc.requestAlloc(self.allocator, endpoint, marked orelse request_json, .{
            .max_message_bytes = MAX_MESSAGE_BYTES,
            .max_response_bytes = MAX_MESSAGE_BYTES,
            .timeout_ms = self.timeout_ms,
            .cancel = self.cancel,
        });
    }
};

pub fn headlessClient(allocator: std.mem.Allocator, transport: *HeadlessTransport) headless.Client {
    return headless.Client.init(allocator, transport, HeadlessTransport.send);
}

pub fn sendRequestJsonAlloc(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    request_json: []const u8,
) ![]u8 {
    return sendRequestJsonAllocWithTimeout(allocator, pref_path, request_json, REQUEST_TIMEOUT_MS);
}

pub fn sendRequestJsonAllocWithTimeout(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    request_json: []const u8,
    timeout_ms: u32,
) ![]u8 {
    std.debug.assert(timeout_ms > 0);
    const endpoint = try socketPath(allocator, pref_path);
    defer allocator.free(endpoint);
    const marked = try request_caller.markedAlloc(allocator, request_json);
    defer request_caller.freeMarked(allocator, marked);
    return platform_ipc.requestAlloc(allocator, endpoint, marked orelse request_json, .{
        .max_message_bytes = MAX_MESSAGE_BYTES,
        .max_response_bytes = MAX_MESSAGE_BYTES,
        .timeout_ms = timeout_ms,
    });
}

pub fn requestAlloc(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    method: []const u8,
    params: anytype,
    request_id: u64,
) ![]u8 {
    return requestAllocMaxResponse(allocator, pref_path, method, params, request_id, MAX_MESSAGE_BYTES);
}

pub fn requestAllocWithTimeout(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    method: []const u8,
    params: anytype,
    request_id: u64,
    timeout_ms: u32,
) ![]u8 {
    var transport: HeadlessTransport = .{
        .allocator = allocator,
        .pref_path = pref_path,
        .timeout_ms = timeout_ms,
    };
    var client = headlessClient(allocator, &transport);
    var call = try client.callAllocWithId(request_id, method, params);
    const response = call.takeResponse();
    call.deinit(allocator);
    return response;
}

pub fn requestAllocMaxResponse(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    method: []const u8,
    params: anytype,
    request_id: u64,
    max_response_bytes: usize,
) ![]u8 {
    std.debug.assert(max_response_bytes > 0 and max_response_bytes <= MAX_MESSAGE_BYTES);
    const result = try requestWithPeerAlloc(
        allocator,
        pref_path,
        method,
        params,
        request_id,
        max_response_bytes,
    );
    return result.response;
}

pub const ReusableRequestConnection = struct {
    pub fn deinit(self: *ReusableRequestConnection) void {
        self.* = .{};
    }

    pub fn requestAllocUsingBuffer(
        self: *ReusableRequestConnection,
        allocator: std.mem.Allocator,
        pref_path: []const u8,
        method: []const u8,
        params: anytype,
        request_id: u64,
        response_buffer: []u8,
    ) ![]u8 {
        _ = self;
        std.debug.assert(response_buffer.len > 0 and response_buffer.len <= MAX_MESSAGE_BYTES);
        return requestAllocMaxResponse(allocator, pref_path, method, params, request_id, response_buffer.len);
    }
};

const RequestResult = struct {
    response: []u8,
    authenticated_server_process_id: ?u32 = null,
};

const PeerTransport = struct {
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    max_response_bytes: usize,
    timeout_ms: u32 = REQUEST_TIMEOUT_MS,
    authenticated_server_process_id: ?u32 = null,

    fn send(ctx: *anyopaque, request_json: []const u8) anyerror![]u8 {
        const self: *PeerTransport = @ptrCast(@alignCast(ctx));
        const endpoint = try socketPath(self.allocator, self.pref_path);
        defer self.allocator.free(endpoint);
        const marked = try request_caller.markedAlloc(self.allocator, request_json);
        defer request_caller.freeMarked(self.allocator, marked);
        const result = try platform_ipc.requestWithPeerAlloc(self.allocator, endpoint, marked orelse request_json, .{
            .max_message_bytes = MAX_MESSAGE_BYTES,
            .max_response_bytes = self.max_response_bytes,
            .timeout_ms = self.timeout_ms,
        });
        self.authenticated_server_process_id = result.server_process_id;
        return result.response;
    }
};

fn requestWithPeerAlloc(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    method: []const u8,
    params: anytype,
    request_id: u64,
    max_response_bytes: usize,
) !RequestResult {
    var transport: PeerTransport = .{
        .allocator = allocator,
        .pref_path = pref_path,
        .max_response_bytes = max_response_bytes,
    };
    var client = headless.Client.init(allocator, &transport, PeerTransport.send);
    var call = try client.callAllocWithId(request_id, method, params);
    const response = call.takeResponse();
    call.deinit(allocator);
    return .{
        .response = response,
        .authenticated_server_process_id = transport.authenticated_server_process_id,
    };
}

/// Short owned copy of a daemon's release version string ("0.1.131").
pub const VersionText = struct {
    bytes: [MAX_VERSION_BYTES]u8 = undefined,
    len: u8 = 0,

    pub fn init(text: []const u8) VersionText {
        var value: VersionText = .{};
        if (text.len == 0 or text.len > MAX_VERSION_BYTES) return value;
        @memcpy(value.bytes[0..text.len], text);
        value.len = @intCast(text.len);
        return value;
    }

    pub fn slice(self: *const VersionText) ?[]const u8 {
        if (self.len == 0) return null;
        return self.bytes[0..self.len];
    }
};

const DaemonStatus = struct {
    protocol_version: u32,
    pid: ?usize = null,
    session_count: ?usize = null,
    chat_turn_count: ?usize = null,
    running_session_count: ?usize = null,
    keep_alive_turn_count: ?usize = null,
    /// Release that built the daemon; absent before protocol 29.
    server_version: VersionText = .{},
};

/// What an `invalid_state` prepareShutdown refusal reported as still running.
pub const BlockingWork = struct {
    running_sessions: usize = 0,
    keep_alive_turns: usize = 0,
    managed_processes: usize = 0,
    leases: usize = 0,
    registry_jobs: usize = 0,
    store_writes_in_flight: usize = 0,

    /// User-visible work that only ends when the user (or `force`) ends it.
    /// Registry jobs and store writes finish on their own within seconds.
    pub fn isDurable(self: BlockingWork) bool {
        return self.running_sessions != 0 or self.keep_alive_turns != 0 or
            self.managed_processes != 0 or self.leases != 0;
    }
};

const PrepareShutdownResult = struct {
    accepted: bool,
    safe_to_exit: bool,
    blocking: BlockingWork = .{},
    method_missing: bool = false,
    /// The endpoint is already owned by a different daemon process.
    owner_mismatch: bool = false,
};

fn parseDaemonStatus(allocator: std.mem.Allocator, response: []const u8) ?DaemonStatus {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const result = parsed.value.object.get("result") orelse return null;
    if (result != .object) return null;
    return .{
        .protocol_version = jsonU32(result.object.get("protocol_version") orelse .null) orelse return null,
        .pid = jsonUsize(result.object.get("pid") orelse .null),
        .session_count = jsonUsize(result.object.get("session_count") orelse .null),
        .chat_turn_count = jsonUsize(result.object.get("chat_turn_count") orelse .null),
        .running_session_count = jsonUsize(result.object.get("running_session_count") orelse .null),
        .keep_alive_turn_count = jsonUsize(result.object.get("keep_alive_turn_count") orelse .null),
        .server_version = .init(jsonString(result.object.get("server_version") orelse .null) orelse ""),
    };
}

fn parsePrepareShutdownResult(allocator: std.mem.Allocator, response: []const u8) ?PrepareShutdownResult {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    if (parsed.value.object.get("error")) |err_value| {
        if (err_value != .object) return null;
        const code = jsonString(err_value.object.get("code") orelse .null) orelse return null;
        if (std.mem.eql(u8, code, "method_not_found")) return .{
            .accepted = false,
            .safe_to_exit = false,
            .method_missing = true,
        };
        if (!std.mem.eql(u8, code, headless.registry.ERR_INVALID_STATE)) return null;
        const data = err_value.object.get("data") orelse return null;
        if (data != .object) return null;
        return .{
            .accepted = false,
            .safe_to_exit = false,
            .blocking = .{
                .running_sessions = jsonUsize(data.object.get("running_sessions") orelse .null) orelse 0,
                .keep_alive_turns = jsonUsize(data.object.get("turns") orelse .null) orelse 0,
                .managed_processes = jsonUsize(data.object.get("managed") orelse .null) orelse 0,
                .leases = jsonUsize(data.object.get("leases") orelse .null) orelse 0,
                .registry_jobs = jsonUsize(data.object.get("registry_jobs") orelse .null) orelse 0,
                .store_writes_in_flight = jsonUsize(data.object.get("store_writes_in_flight") orelse .null) orelse 0,
            },
        };
    }
    const result = parsed.value.object.get("result") orelse return null;
    if (result != .object) return null;
    return .{
        .accepted = jsonBool(result.object.get("accepted") orelse .null) orelse false,
        .safe_to_exit = jsonBool(result.object.get("safe_to_exit") orelse .null) orelse false,
        .owner_mismatch = jsonBool(result.object.get("owner_mismatch") orelse .null) orelse false,
        .blocking = .{
            .running_sessions = jsonUsize(result.object.get("running_sessions") orelse .null) orelse 0,
            .keep_alive_turns = jsonUsize(result.object.get("keep_alive_turns") orelse .null) orelse 0,
        },
    };
}

/// Why a reachable daemon should be replaced by this client's build.
pub const ReplacementReason = enum {
    /// Session protocol differs: the RPC surface changed.
    protocol,
    /// Same protocol, but the daemon is an older release than this client
    /// (daemon-side fixes, new capabilities, store migrations).
    release,
};

/// Pure upgrade trigger. Protocol mismatch always asks for replacement.
/// Release identity only counts when both sides are real releases and the
/// daemon is strictly older: dev builds all report 0.0.0, so they keep the
/// protocol-only behaviour, and an older client never tears down a newer
/// daemon of the same protocol (no ping-pong between two installs).
pub fn replacementReason(
    client_protocol: u32,
    client_version: []const u8,
    daemon_protocol: u32,
    daemon_version: ?[]const u8,
) ?ReplacementReason {
    if (daemon_protocol != client_protocol) return .protocol;
    const client = releaseVersion(client_version) orelse return null;
    const daemon = releaseVersion(daemon_version orelse return null) orelse return null;
    return if (daemon.order(client) == .lt) .release else null;
}

/// Parsed release version, or null for dev builds (0.0.0) and unparsable text.
/// Release builds embed the tag (`-Dversion=v0.1.131`), so a leading `v` is
/// accepted, as in the updater's comparison.
fn releaseVersion(text: []const u8) ?std.SemanticVersion {
    const bare = if (text.len > 1 and (text[0] == 'v' or text[0] == 'V')) text[1..] else text;
    const version = std.SemanticVersion.parse(bare) catch return null;
    if (version.major == 0 and version.minor == 0 and version.patch == 0) return null;
    return version;
}

/// Whether this client can keep working against a daemon of `daemon_protocol`
/// while that daemon cannot drain (see MIN_COMPATIBLE_DAEMON_PROTOCOL_VERSION).
pub fn daemonServesClient(daemon_protocol: u32, client_protocol: u32) bool {
    return daemon_protocol >= MIN_COMPATIBLE_DAEMON_PROTOCOL_VERSION and daemon_protocol <= client_protocol;
}

/// A replacement the old daemon refused because user work still runs on it.
/// This client keeps using that daemon and asks again after `next_check_ms`.
pub const PendingUpgrade = struct {
    reason: ReplacementReason,
    daemon_pid: ?usize,
    daemon_protocol: u32,
    daemon_version: VersionText = .{},
    blocking: BlockingWork = .{},
    since_ms: i64,
    next_check_ms: i64,
};

const SpinMutex = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *SpinMutex) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *SpinMutex) void {
        self.inner.unlock();
    }
};

/// Process-wide memory of a blocked upgrade, keyed by data directory. Every
/// client path (storage, terminals, chat submit, CLI) shares it so a refused
/// drain costs one immediate refusal per interval instead of a 5 s stall per
/// call, and the GUI can show one notice for it.
const UpgradeRegistry = struct {
    mutex: SpinMutex = .{},
    pref_hash: u64 = 0,
    pending: ?PendingUpgrade = null,
    /// A daemon this client spawned that still reports an older release
    /// (a stale sibling binary). Never release-replace it again: that would
    /// loop spawning the same old binary.
    stale_spawn_pid: ?usize = null,
};

var upgrade_registry: UpgradeRegistry = .{};

fn prefHash(pref_path: []const u8) u64 {
    return std.hash.Wyhash.hash(0x7665_7264_6575_7067, pref_path);
}

/// The blocked upgrade for this data directory, if any.
pub fn pendingUpgrade(pref_path: []const u8) ?PendingUpgrade {
    upgrade_registry.mutex.lock();
    defer upgrade_registry.mutex.unlock();
    if (upgrade_registry.pref_hash != prefHash(pref_path)) return null;
    return upgrade_registry.pending;
}

/// True when a blocked upgrade is due for its next drain request. Background
/// loops poll this so an old daemon is replaced soon after its work ends.
pub fn upgradeRecheckDue(pref_path: []const u8, now_ms: i64) bool {
    const pending = pendingUpgrade(pref_path) orelse return false;
    return now_ms >= pending.next_check_ms;
}

fn recordBlockedUpgrade(pref_path: []const u8, status: DaemonStatus, reason: ReplacementReason, blocking: BlockingWork, now_ms: i64) void {
    upgrade_registry.mutex.lock();
    const hash = prefHash(pref_path);
    const first = upgrade_registry.pref_hash != hash or upgrade_registry.pending == null or
        upgrade_registry.pending.?.daemon_pid != status.pid;
    const since_ms = if (first) now_ms else upgrade_registry.pending.?.since_ms;
    if (upgrade_registry.pref_hash != hash) upgrade_registry.stale_spawn_pid = null;
    upgrade_registry.pref_hash = hash;
    upgrade_registry.pending = .{
        .reason = reason,
        .daemon_pid = status.pid,
        .daemon_protocol = status.protocol_version,
        .daemon_version = status.server_version,
        .blocking = blocking,
        .since_ms = since_ms,
        .next_check_ms = now_ms + UPGRADE_RECHECK_INTERVAL_MS,
    };
    upgrade_registry.mutex.unlock();
    if (first) log.warn(
        "session daemon upgrade deferred: old daemon pid={?} protocol={d} version={s} still runs sessions={d} turns={d} processes={d}; using it until they finish (recheck every {d}s)",
        .{
            status.pid,                                                status.protocol_version,
            status.server_version.slice() orelse "unknown",            blocking.running_sessions,
            blocking.keep_alive_turns,                                 blocking.managed_processes,
            @divTrunc(UPGRADE_RECHECK_INTERVAL_MS, std.time.ms_per_s),
        },
    );
}

fn clearPendingUpgrade(pref_path: []const u8) void {
    upgrade_registry.mutex.lock();
    defer upgrade_registry.mutex.unlock();
    if (upgrade_registry.pref_hash != prefHash(pref_path)) return;
    if (upgrade_registry.pending != null) log.info("session daemon upgrade no longer pending", .{});
    upgrade_registry.pending = null;
}

/// A blocked upgrade for this exact daemon process that is not yet due.
fn upgradeRecheckDeferred(pref_path: []const u8, status: DaemonStatus, now_ms: i64) bool {
    const pending = pendingUpgrade(pref_path) orelse return false;
    if (pending.daemon_pid != status.pid) return false;
    return now_ms < pending.next_check_ms;
}

fn noteStaleSpawn(pref_path: []const u8, pid: ?usize) void {
    upgrade_registry.mutex.lock();
    defer upgrade_registry.mutex.unlock();
    const hash = prefHash(pref_path);
    if (upgrade_registry.pref_hash != hash) {
        upgrade_registry.pref_hash = hash;
        upgrade_registry.pending = null;
    }
    upgrade_registry.stale_spawn_pid = pid;
}

fn isStaleSpawn(pref_path: []const u8, pid: ?usize) bool {
    upgrade_registry.mutex.lock();
    defer upgrade_registry.mutex.unlock();
    if (upgrade_registry.pref_hash != prefHash(pref_path)) return false;
    const stale = upgrade_registry.stale_spawn_pid orelse return false;
    return pid != null and pid.? == stale;
}

/// Test isolation for the process-wide upgrade memory.
pub fn resetUpgradeStateForTesting() void {
    upgrade_registry.mutex.lock();
    defer upgrade_registry.mutex.unlock();
    upgrade_registry.pref_hash = 0;
    upgrade_registry.pending = null;
    upgrade_registry.stale_spawn_pid = null;
}

/// Test hook: make a remembered blocked upgrade due now.
pub fn expireUpgradeRecheckForTesting() void {
    upgrade_registry.mutex.lock();
    defer upgrade_registry.mutex.unlock();
    if (upgrade_registry.pending) |*pending| pending.next_check_ms = 0;
}

/// Starts a session daemon for `pref_path` (its endpoint and its log).
pub const SpawnFn = *const fn (allocator: std.mem.Allocator, pref_path: []const u8, exe_path: []const u8) anyerror!void;

/// Identity and process hooks for `ensureDaemonWithOptions`. Production uses
/// the defaults; tests substitute the spawn and the client identity.
pub const EnsureOptions = struct {
    spawn: SpawnFn = spawnDaemon,
    client_protocol: u32 = PROTOCOL_VERSION,
    client_version: []const u8 = build_options.version,
};

fn replacementReasonFor(pref_path: []const u8, options: EnsureOptions, status: DaemonStatus) ?ReplacementReason {
    const reason = replacementReason(
        options.client_protocol,
        options.client_version,
        status.protocol_version,
        status.server_version.slice(),
    ) orelse return null;
    if (reason == .release and isStaleSpawn(pref_path, status.pid)) return null;
    return reason;
}

/// Ensure a compatible daemon answers at `pref_path`, spawning or gracefully
/// replacing it as needed. A daemon that is present but saturated
/// (structured `invalid_state` + data.reason="busy", or a status request that
/// connects but is never served) yields `error.SessionDaemonBusy` at once:
/// spawning a second daemon cannot bind the held endpoint, and killing a
/// saturated one would drop live sessions, so the caller decides.
///
/// An older daemon (protocol or release, see `replacementReason`) is asked to
/// drain. When it refuses because terminals, turns or managed processes still
/// run on it, and its protocol still serves this client, this returns success
/// and the caller keeps using it: the refusal is remembered (`pendingUpgrade`)
/// and asked again only after UPGRADE_RECHECK_INTERVAL_MS, so callers never
/// stall on it. Nothing the user started is ended here.
pub fn ensureDaemon(allocator: std.mem.Allocator, pref_path: []const u8, exe_path: []const u8) !void {
    return ensureDaemonWithOptions(allocator, pref_path, exe_path, .{});
}

pub fn ensureDaemonWithOptions(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    exe_path: []const u8,
    options: EnsureOptions,
) !void {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var replacement_requested = false;

    if (requestWithPeerAlloc(allocator, pref_path, "status", .{}, 0, MAX_MESSAGE_BYTES)) |result| {
        defer allocator.free(result.response);
        if (isDaemonBusyResponse(allocator, result.response)) {
            logDaemonBusy(result.authenticated_server_process_id);
            return error.SessionDaemonBusy;
        }
        if (parseDaemonStatus(allocator, result.response)) |status| {
            const reason = replacementReasonFor(pref_path, options, status) orelse {
                clearPendingUpgrade(pref_path);
                return;
            };
            if (upgradeRecheckDeferred(pref_path, status, nowMs())) return;
            replacement_requested = true;
            var blocking: BlockingWork = .{};
            replaceIncompatibleDaemon(
                allocator,
                pref_path,
                io,
                status,
                result.authenticated_server_process_id,
                &blocking,
            ) catch |err| switch (err) {
                error.DaemonReplacementBlocked => {
                    if (!daemonServesClient(status.protocol_version, options.client_protocol)) return err;
                    recordBlockedUpgrade(pref_path, status, reason, blocking, nowMs());
                    return;
                },
                else => return err,
            };
        }
    } else |err| switch (err) {
        // Connected (the endpoint is held) but the status was never served.
        error.ConnectionTimedOut => {
            logDaemonBusy(null);
            return error.SessionDaemonBusy;
        },
        else => {},
    }

    if (replacement_requested) {
        clearPendingUpgrade(pref_path);
        try waitForReplacementBindSlot(allocator, pref_path, io);
    }
    try options.spawn(allocator, pref_path, exe_path);
    return waitForSpawnedDaemon(allocator, pref_path, io, options);
}

/// Background upgrade check: acts only when a daemon answers and needs
/// replacing (then behaves like `ensureDaemon`, including the deferred
/// refusal). Never spawns a daemon when none is running, so it is safe to
/// call from loops that do not own daemon startup.
pub fn checkDaemonUpgrade(allocator: std.mem.Allocator, pref_path: []const u8, exe_path: []const u8) !void {
    return checkDaemonUpgradeWithOptions(allocator, pref_path, exe_path, .{});
}

pub fn checkDaemonUpgradeWithOptions(allocator: std.mem.Allocator, pref_path: []const u8, exe_path: []const u8, options: EnsureOptions) !void {
    const response = statusProbeAlloc(allocator, pref_path, REQUEST_TIMEOUT_MS) catch return;
    defer allocator.free(response);
    const status = parseDaemonStatus(allocator, response) orelse return;
    if (replacementReasonFor(pref_path, options, status) == null) {
        clearPendingUpgrade(pref_path);
        return;
    }
    return ensureDaemonWithOptions(allocator, pref_path, exe_path, options);
}

/// Background recovery for a client that lost its daemon: starts one when
/// nothing holds the endpoint and returns whether it did. A daemon that is
/// there but slow, saturated or draining is left alone.
pub fn startDaemonIfGone(allocator: std.mem.Allocator, pref_path: []const u8, exe_path: []const u8) !bool {
    return startDaemonIfGoneWithOptions(allocator, pref_path, exe_path, .{});
}

pub fn startDaemonIfGoneWithOptions(allocator: std.mem.Allocator, pref_path: []const u8, exe_path: []const u8, options: EnsureOptions) !bool {
    if (statusProbeAlloc(allocator, pref_path, REQUEST_TIMEOUT_MS)) |response| {
        allocator.free(response);
        return false;
    } else |err| if (!isEndpointGoneError(err)) return false;
    try ensureDaemonWithOptions(allocator, pref_path, exe_path, options);
    return true;
}

/// Polls a freshly spawned daemon until it answers with this client's protocol.
fn waitForSpawnedDaemon(allocator: std.mem.Allocator, pref_path: []const u8, io: std.Io, options: EnsureOptions) !void {
    var attempts: usize = 0;
    var last_probe_error: anyerror = error.NoDaemonStatus;
    while (attempts < 250) : (attempts += 1) {
        if (requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| {
            defer allocator.free(response);
            if (isDaemonBusyResponse(allocator, response)) {
                logDaemonBusy(null);
                return error.SessionDaemonBusy;
            }
            if (parseDaemonStatus(allocator, response)) |status| {
                if (status.protocol_version == options.client_protocol) {
                    if (replacementReasonFor(pref_path, options, status) == .release) {
                        log.warn(
                            "spawned session daemon reports older release {s} than this client {s}; keeping it (stale verde-daemon binary beside this executable?)",
                            .{ status.server_version.slice() orelse "unknown", options.client_version },
                        );
                        noteStaleSpawn(pref_path, status.pid);
                    }
                    return;
                }
                last_probe_error = error.IncompatibleDaemonProtocol;
            } else {
                last_probe_error = error.InvalidDaemonStatus;
            }
        } else |err| {
            last_probe_error = err;
        }
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    log.warn("session daemon unavailable after {d} status attempts last_probe_error={s}", .{ attempts, @errorName(last_probe_error) });
    return error.SessionDaemonUnavailable;
}

/// The transport's saturation reply (`platform_ipc` accept-queue overflow) or
/// any handler's structured busy error: `invalid_state` + data.reason="busy".
fn isDaemonBusyResponse(allocator: std.mem.Allocator, response: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch return false;
    defer parsed.deinit();
    return isBusyReply(parsed.value);
}

/// `isDaemonBusyResponse` for an already parsed reply. The desktop app's live
/// endpoint shares the transport and answers the same way.
pub fn isBusyReply(reply: std.json.Value) bool {
    if (reply != .object) return false;
    const err_value = reply.object.get("error") orelse return false;
    if (err_value != .object) return false;
    const code = jsonString(err_value.object.get("code") orelse .null) orelse return false;
    if (!std.mem.eql(u8, code, headless.registry.ERR_INVALID_STATE)) return false;
    const data = err_value.object.get("data") orelse return false;
    if (data != .object) return false;
    const reason = jsonString(data.object.get("reason") orelse .null) orelse return false;
    return std.mem.eql(u8, reason, "busy");
}

fn logDaemonBusy(server_process_id: ?u32) void {
    if (server_process_id) |pid| {
        log.warn("session daemon pid={d} is running but saturated (all transport workers busy); not spawning or replacing it. Retry shortly, or quit Verde and stop that process to replace it", .{pid});
    } else {
        log.warn("session daemon is running but not serving requests (transport saturated); not spawning or replacing it. Retry shortly, or quit Verde and stop the verde-daemon process to replace it", .{});
    }
}

/// Event-thread variant: bounded at SUBMIT_PROBE_TIMEOUT_MS unless a daemon
/// replacement is needed. A remembered blocked upgrade for this daemon never
/// re-runs the drain here, even when its recheck is due; background callers
/// (storage, the change-cursor loop) own that so Enter never waits on it.
pub fn ensureDaemonInteractive(allocator: std.mem.Allocator, pref_path: []const u8, exe_path: []const u8) !void {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const budget_deadline_ms = nowMs() + SUBMIT_PROBE_TIMEOUT_MS;

    if (statusProbeAlloc(allocator, pref_path, SUBMIT_PROBE_TIMEOUT_MS)) |response| {
        defer allocator.free(response);
        if (parseDaemonStatus(allocator, response)) |status| {
            if (replacementReasonFor(pref_path, .{}, status) == null) return;
            if (pendingUpgrade(pref_path)) |pending| {
                if (pending.daemon_pid == status.pid) return;
            }
            return ensureDaemon(allocator, pref_path, exe_path);
        }
        return;
    } else |err| switch (err) {
        error.ConnectionTimedOut => return,
        else => {},
    }

    try spawnDaemon(allocator, pref_path, exe_path);
    while (nowMs() <= budget_deadline_ms) {
        if (statusProbeAlloc(allocator, pref_path, SUBMIT_PROBE_TIMEOUT_MS)) |response| {
            defer allocator.free(response);
            if (parseDaemonStatus(allocator, response)) |status| {
                if (status.protocol_version == PROTOCOL_VERSION) return;
            }
        } else |_| {}
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    return error.SessionDaemonStarting;
}

fn statusProbeAlloc(allocator: std.mem.Allocator, pref_path: []const u8, timeout_ms: u32) ![]u8 {
    var transport: PeerTransport = .{
        .allocator = allocator,
        .pref_path = pref_path,
        .max_response_bytes = MAX_MESSAGE_BYTES,
        .timeout_ms = timeout_ms,
    };
    var client = headless.Client.init(allocator, &transport, PeerTransport.send);
    var call = try client.callAllocWithId(0, "status", .{});
    const response = call.takeResponse();
    call.deinit(allocator);
    return response;
}

fn replaceIncompatibleDaemon(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    io: std.Io,
    status: DaemonStatus,
    authenticated_server_process_id: ?u32,
    blocking: *BlockingWork,
) !void {
    const deadline_ms = nowMs() + REPLACEMENT_WAIT_MS;
    var saw_method = false;
    blocking.* = .{
        .running_sessions = status.running_session_count orelse status.session_count orelse 0,
        .keep_alive_turns = status.keep_alive_turn_count orelse status.chat_turn_count orelse 0,
    };

    while (nowMs() <= deadline_ms) {
        if (requestAlloc(allocator, pref_path, "daemon.prepareShutdown", .{}, 0)) |response| {
            defer allocator.free(response);
            if (parsePrepareShutdownResult(allocator, response)) |prepared| {
                if (prepared.method_missing) {
                    try terminateLegacyDaemon(allocator, pref_path, status, authenticated_server_process_id, io);
                    return;
                }
                saw_method = true;
                blocking.* = prepared.blocking;
                if (prepared.accepted and prepared.safe_to_exit) {
                    if (waitForDaemonGone(allocator, pref_path, io, nowMs() + REPLACEMENT_GONE_GRACE_MS)) return;
                    return error.DaemonReplacementTimeout;
                }
                // Terminals, turns and managed processes end only when the
                // user ends them; polling the rest of the window would just
                // stall the caller. Store writes and registry jobs settle in
                // moments, so those keep polling within the deadline.
                if (!prepared.accepted and prepared.blocking.isDurable()) break;
            }
        } else |err| {
            if (isEndpointGoneError(err)) return;
        }
        std.Io.sleep(io, .fromMilliseconds(REPLACEMENT_POLL_MS), .awake) catch {};
    }
    if (!saw_method) {
        try terminateLegacyDaemon(allocator, pref_path, status, authenticated_server_process_id, io);
        return;
    }
    log.info(
        "session daemon replacement blocked live_sessions={d} keep_alive_turns={d} managed={d} protocol={d}",
        .{ blocking.running_sessions, blocking.keep_alive_turns, blocking.managed_processes, status.protocol_version },
    );
    return error.DaemonReplacementBlocked;
}

fn terminateLegacyDaemon(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    status: DaemonStatus,
    authenticated_server_process_id: ?u32,
    io: std.Io,
) !void {
    if (daemonProcessIdForReplacement(status.pid, authenticated_server_process_id)) |pid| terminateDaemonProcess(pid);
    if (waitForDaemonGone(allocator, pref_path, io, nowMs() + LEGACY_TERMINATION_GRACE_MS)) return;
    if (builtin.os.tag != .windows) {
        if (daemonProcessIdForReplacement(status.pid, authenticated_server_process_id)) |pid| {
            if (legacyPidStillOwnsEndpoint(allocator, pref_path, pid)) {
                forceTerminateDaemonProcess(pid);
                if (waitForDaemonGone(allocator, pref_path, io, nowMs() + REPLACEMENT_GONE_GRACE_MS)) return;
            }
        }
    }
    return error.LegacyDaemonTerminationTimeout;
}

fn waitForReplacementBindSlot(allocator: std.mem.Allocator, pref_path: []const u8, io: std.Io) !void {
    if (builtin.os.tag == .windows) return;
    const endpoint = try socketPath(allocator, pref_path);
    defer allocator.free(endpoint);
    const deadline_ms = nowMs() + REPLACEMENT_BIND_WAIT_MS;
    while (nowMs() <= deadline_ms) {
        var guard = platform_ipc.UnixEndpointGuard.acquire(allocator, io, endpoint) catch |err| switch (err) {
            error.EndpointInUse => {
                std.Io.sleep(io, .fromMilliseconds(REPLACEMENT_POLL_MS), .awake) catch {};
                continue;
            },
            else => return err,
        };
        const reclaim_result = guard.reclaimStaleEndpoint();
        guard.deinit();
        reclaim_result catch |err| switch (err) {
            error.EndpointInUse => {
                std.Io.sleep(io, .fromMilliseconds(REPLACEMENT_POLL_MS), .awake) catch {};
                continue;
            },
        };
        return;
    }
    return error.SessionDaemonUnavailable;
}

fn legacyPidStillOwnsEndpoint(allocator: std.mem.Allocator, pref_path: []const u8, expected_pid: usize) bool {
    const response = requestAlloc(allocator, pref_path, "status", .{}, 0) catch return false;
    defer allocator.free(response);
    const status = parseDaemonStatus(allocator, response) orelse return false;
    return status.pid == expected_pid;
}

fn isEndpointGoneError(err: anyerror) bool {
    return switch (err) {
        error.ConnectionRefused, error.FileNotFound => true,
        else => false,
    };
}

fn waitForDaemonGone(allocator: std.mem.Allocator, pref_path: []const u8, io: std.Io, deadline_ms: i64) bool {
    while (nowMs() <= deadline_ms) {
        if (requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| {
            allocator.free(response);
        } else |err| {
            if (isEndpointGoneError(err)) return true;
        }
        std.Io.sleep(io, .fromMilliseconds(REPLACEMENT_POLL_MS), .awake) catch {};
    }
    return false;
}

pub const RestartOptions = struct {
    /// End running terminal sessions, chat turns and managed processes first.
    force: bool = false,
    /// Set when an agent asks: it ends a turn that waits for an approval only
    /// if it could answer the request. Else nothing is restarted and the report
    /// is `refused`. A turn that already waits is found before anything is
    /// ended; one that starts to wait later, after what the report counts.
    agent: ?struct { caller_token: ?[]const u8 = null } = null,
    timeout_ms: i64 = RESTART_DEFAULT_TIMEOUT_MS,
    ensure: EnsureOptions = .{},
};

pub const RestartReport = struct {
    /// Null when no daemon was running (the restart only started one).
    previous_pid: ?usize = null,
    previous_protocol: ?u32 = null,
    previous_version: VersionText = .{},
    /// What still ran at the last refusal. Non-empty with `restarted = false`
    /// means the restart was refused (no force) or timed out (force).
    blocking: BlockingWork = .{},
    ended_sessions: usize = 0,
    cancelled_turns: usize = 0,
    stopped_processes: bool = false,
    restarted: bool = false,
    /// An agent may not end a turn that waits (`RestartOptions.agent`).
    refused: bool = false,

    pub fn endedAnything(self: RestartReport) bool {
        return self.ended_sessions != 0 or self.cancelled_turns != 0 or self.stopped_processes;
    }
};

/// Replaces the running daemon with this build's daemon at the first safe
/// moment, or now with `force`. Without `force` nothing is ended: a daemon
/// with running terminals, turns or managed processes refuses and the report
/// says what blocks it. With `force` this ends that work through the daemon's
/// own RPCs (`session.kill`, `chat.turn.cancel`, `daemon.stop` force) — all
/// served by protocol 28 daemons too — so shells get their normal hangup,
/// turns are recorded as stopped, and the drain then persists the store
/// before the old daemon releases the endpoint. The process is never
/// signalled.
pub fn restartDaemon(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    exe_path: []const u8,
    options: RestartOptions,
) !RestartReport {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    var report: RestartReport = .{};

    const status = blk: {
        const result = requestWithPeerAlloc(allocator, pref_path, "status", .{}, 0, MAX_MESSAGE_BYTES) catch |err| {
            if (!isEndpointGoneError(err)) return err;
            try ensureDaemonWithOptions(allocator, pref_path, exe_path, options.ensure);
            report.restarted = true;
            return report;
        };
        defer allocator.free(result.response);
        if (isDaemonBusyResponse(allocator, result.response)) return error.SessionDaemonBusy;
        break :blk parseDaemonStatus(allocator, result.response) orelse return error.InvalidDaemonStatus;
    };
    report.previous_pid = status.pid;
    report.previous_protocol = status.protocol_version;
    report.previous_version = status.server_version;
    const pid = status.pid orelse return error.InvalidDaemonStatus;

    const deadline_ms = nowMs() + options.timeout_ms;
    var gone = false;
    while (nowMs() <= deadline_ms) {
        const response = requestAlloc(allocator, pref_path, "daemon.prepareShutdown", .{ .expected_pid = pid }, 0) catch |err| {
            if (isEndpointGoneError(err)) {
                gone = true;
                break;
            }
            std.Io.sleep(io, .fromMilliseconds(RESTART_POLL_MS), .awake) catch {};
            continue;
        };
        defer allocator.free(response);
        const prepared = parsePrepareShutdownResult(allocator, response) orelse {
            std.Io.sleep(io, .fromMilliseconds(RESTART_POLL_MS), .awake) catch {};
            continue;
        };
        // Another client already replaced the daemon we meant to restart.
        if (prepared.owner_mismatch) {
            gone = true;
            break;
        }
        // Pre-v19 daemons cannot drain; ensureDaemon's legacy path owns them.
        if (prepared.method_missing) return error.DaemonRestartUnsupported;
        if (prepared.accepted and prepared.safe_to_exit) {
            if (!waitForDaemonGone(allocator, pref_path, io, nowMs() + RESTART_GONE_GRACE_MS)) return error.DaemonReplacementTimeout;
            gone = true;
            break;
        }
        report.blocking = prepared.blocking;
        if (options.force) {
            endDaemonWork(allocator, pref_path, prepared.blocking, options, &report) catch |err| switch (err) {
                error.TurnStopRefused => {
                    report.refused = true;
                    return report;
                },
            };
        } else if (prepared.blocking.isDurable()) {
            return report;
        }
        std.Io.sleep(io, .fromMilliseconds(RESTART_POLL_MS), .awake) catch {};
    }
    if (!gone) return report;
    report.blocking = .{};
    clearPendingUpgrade(pref_path);
    // A racing client may already own the endpoint; ensureDaemon finds it.
    waitForReplacementBindSlot(allocator, pref_path, io) catch {};
    try ensureDaemonWithOptions(allocator, pref_path, exe_path, options.ensure);
    report.restarted = true;
    return report;
}

/// One forced-restart round: ends what the last refusal reported. A person may
/// have typed it in one of the terminals, and is gone with that: turns come
/// after them, so that chats go on when nothing is restarted. For an agent
/// turns come first, and those that wait for an approval before the others,
/// because only they can be refused.
fn endDaemonWork(allocator: std.mem.Allocator, pref_path: []const u8, blocking: BlockingWork, options: RestartOptions, report: *RestartReport) error{TurnStopRefused}!void {
    if (options.agent == null and blocking.running_sessions != 0) report.ended_sessions += killRunningSessions(allocator, pref_path);
    if (blocking.keep_alive_turns != 0) {
        for ([_][]const u8{ "waiting_approval", "running" }) |status|
            try cancelTurns(allocator, pref_path, status, options, report);
    }
    if (options.agent != null and blocking.running_sessions != 0) report.ended_sessions += killRunningSessions(allocator, pref_path);
    if (blocking.managed_processes != 0 and stopManagedProcesses(allocator, pref_path)) report.stopped_processes = true;
}

fn killRunningSessions(allocator: std.mem.Allocator, pref_path: []const u8) usize {
    const response = requestAlloc(allocator, pref_path, "session.list", .{}, 0) catch return 0;
    defer allocator.free(response);
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch return 0;
    defer parsed.deinit();
    const sessions = resultArray(parsed.value, "sessions") orelse return 0;
    var ended: usize = 0;
    for (sessions) |session| {
        if (session != .object) continue;
        if (!(jsonBool(session.object.get("running") orelse .null) orelse false)) continue;
        const id = jsonString(session.object.get("id") orelse .null) orelse continue;
        // session.kill waits for the shell to exit (escalating to SIGKILL),
        // so it gets a longer deadline than an ordinary request.
        const kill = requestAllocWithTimeout(allocator, pref_path, "session.kill", .{ .id = id, .preserve_program_resume = true }, 0, SESSION_KILL_REQUEST_TIMEOUT_MS) catch continue;
        defer allocator.free(kill);
        if (responseIsOk(allocator, kill)) ended += 1;
    }
    return ended;
}

fn cancelTurns(allocator: std.mem.Allocator, pref_path: []const u8, wanted: []const u8, options: RestartOptions, report: *RestartReport) error{TurnStopRefused}!void {
    const response = requestAlloc(allocator, pref_path, "chat.turn.list", .{}, 0) catch return;
    defer allocator.free(response);
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch return;
    defer parsed.deinit();
    const turns = resultArray(parsed.value, "turns") orelse return;
    for (turns) |turn| {
        if (turn != .object) continue;
        const status = jsonString(turn.object.get("status") orelse .null) orelse continue;
        if (!std.mem.eql(u8, status, wanted)) continue;
        const turn_id = jsonString(turn.object.get("turn_id") orelse .null) orelse continue;
        const cancel = requestAlloc(allocator, pref_path, "chat.turn.cancel", .{
            .turn_id = turn_id,
            .via_agent = options.agent != null,
            .caller_token = if (options.agent) |agent| agent.caller_token else null,
        }, 0) catch continue;
        defer allocator.free(cancel);
        if (responseIsOk(allocator, cancel)) report.cancelled_turns += 1 else if (responseHasError(allocator, cancel, approval_policy.REFUSAL_CODE)) return error.TurnStopRefused;
    }
}

/// `daemon.stop` with `force` stops every managed process; it needs a
/// registered (short-lived) client to act as.
fn stopManagedProcesses(allocator: std.mem.Allocator, pref_path: []const u8) bool {
    const register = requestAlloc(allocator, pref_path, headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false }, 0) catch return false;
    defer allocator.free(register);
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, register, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const result = parsed.value.object.get("result") orelse return false;
    if (result != .object) return false;
    const client_id = jsonString(result.object.get("client_id") orelse .null) orelse return false;
    const stop = requestAlloc(allocator, pref_path, headless.registry.METHOD_DAEMON_STOP, .{ .client_id = client_id, .force = true }, 0) catch return false;
    defer allocator.free(stop);
    return responseIsOk(allocator, stop);
}

fn resultArray(value: std.json.Value, field: []const u8) ?[]const std.json.Value {
    if (value != .object) return null;
    const result = value.object.get("result") orelse return null;
    if (result != .object) return null;
    const items = result.object.get(field) orelse return null;
    if (items != .array) return null;
    return items.array.items;
}

fn responseIsOk(allocator: std.mem.Allocator, response: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    return parsed.value.object.get("result") != null and parsed.value.object.get("error") == null;
}

fn responseHasError(allocator: std.mem.Allocator, response: []const u8, code: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, response, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const failure = parsed.value.object.get("error") orelse return false;
    if (failure != .object) return false;
    return std.mem.eql(u8, jsonString(failure.object.get("code") orelse .null) orelse return false, code);
}

fn daemonProcessIdForReplacement(reported_process_id: ?usize, authenticated_server_process_id: ?u32) ?usize {
    if (builtin.os.tag == .windows) {
        return if (authenticated_server_process_id) |process_id| @as(usize, process_id) else null;
    }
    return reported_process_id;
}

pub fn spawnDaemon(allocator: std.mem.Allocator, pref_path: []const u8, exe_path: []const u8) !void {
    const daemon_exe = try daemonExecutablePath(allocator, exe_path);
    defer allocator.free(daemon_exe);
    if (builtin.os.tag == .windows) return spawnWindowsDaemon(allocator, daemon_exe);
    return spawnPosixDaemon(allocator, pref_path, daemon_exe);
}

/// Where a spawned daemon's stdio goes. Whoever starts it (the GUI, a CLI
/// command, `verde daemon restart`, an upgrade's replacement), the daemon
/// outlives the launcher: it must never hold the launcher's terminal or
/// pipes (a CLI command's captured output would not end while the daemon
/// lives) and always writes to the GUI's log.
pub const DaemonStdio = struct {
    /// Appended to (stdout and stderr); null: the log could not be readied,
    /// so both go to the null device rather than to the launcher.
    log_path: ?[:0]const u8,
    /// Read side; never the launcher's input.
    null_device: [:0]const u8 = "/dev/null",
};

/// The log path is `runtime_log.stderrLogPathAlloc`; the folder is created
/// and the log rotated past its cap first, as the GUI does at start.
pub fn daemonStdioAlloc(allocator: std.mem.Allocator, pref_path: []const u8) DaemonStdio {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const path = runtime_log.prepareStderrLog(threaded.io(), allocator, pref_path) catch |err| {
        log.warn("session daemon log unavailable under {s}: {s}; its output is discarded", .{ pref_path, @errorName(err) });
        return .{ .log_path = null };
    };
    defer allocator.free(path);
    return .{ .log_path = allocator.dupeSentinel(u8, path, 0) catch null };
}

/// fork + setsid + exec `daemon_exe __session-daemon` with `DaemonStdio`.
/// On Linux the child waits before exec until it is in its own systemd scope,
/// so neither it nor anything it starts ends with the launcher's unit.
pub fn spawnPosixDaemon(allocator: std.mem.Allocator, pref_path: []const u8, daemon_exe: []const u8) !void {
    comptime std.debug.assert(builtin.os.tag != .windows);
    const daemon_exe_z = try allocator.dupeSentinel(u8, daemon_exe, 0);
    defer allocator.free(daemon_exe_z);
    const stdio = daemonStdioAlloc(allocator, pref_path);
    defer if (stdio.log_path) |path| allocator.free(path);

    // Opened before fork (close-on-exec), so the child only dup2s: stdout
    // and stderr append to the log like the GUI's own stderr (`O_APPEND`
    // keeps every writer at the end), stdin reads nothing.
    const null_fd = std.c.open(stdio.null_device.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    defer if (null_fd >= 0) {
        _ = std.c.close(null_fd);
    };
    const log_fd: c_int = if (stdio.log_path) |path|
        std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(c_uint, 0o644))
    else
        -1;
    defer if (log_fd >= 0) {
        _ = std.c.close(log_fd);
    };
    const out_fd = if (log_fd >= 0) log_fd else null_fd;

    // Holds the child between fork and exec. Released by a byte rather than
    // by closing: another thread's fork may still hold a copy of the pipe.
    var gate: [2]std.c.fd_t = undefined;
    if (std.c.pipe(&gate) != 0) return error.PipeFailed;
    for (gate) |fd| _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    defer for (gate) |fd| {
        _ = std.c.close(fd);
    };

    const fork_result = std.c.fork();
    if (fork_result < 0) return error.ForkFailed;
    if (fork_result == 0) {
        _ = std.c.setsid();
        // End of file instead of a byte means the launcher died: start anyway.
        _ = std.c.close(gate[1]);
        var released: [1]u8 = undefined;
        while (std.c.read(gate[0], &released, 1) < 0 and std.c.errno(-1) == .INTR) {}
        if (null_fd >= 0) _ = std.c.dup2(null_fd, std.c.STDIN_FILENO);
        if (out_fd >= 0) {
            _ = std.c.dup2(out_fd, std.c.STDOUT_FILENO);
            _ = std.c.dup2(out_fd, std.c.STDERR_FILENO);
        }
        var child_argv: [3:null]?[*:0]const u8 = .{ daemon_exe_z.ptr, "__session-daemon", null };
        _ = std.c.execve(daemon_exe_z.ptr, &child_argv, std.c.environ);
        std.c._exit(127);
    }
    _ = own_scope.moveToOwnScope(allocator, fork_result, .daemon) catch |err|
        log.warn("session daemon stays in its launcher's systemd unit: {s}", .{@errorName(err)});
    _ = std.c.write(gate[1], "1", 1);
}

fn spawnWindowsDaemon(allocator: std.mem.Allocator, daemon_exe: []const u8) !void {
    comptime std.debug.assert(builtin.os.tag == .windows);
    const windows = std.os.windows;
    const command_line = try windowsCreateCommandLine(allocator, &.{ daemon_exe, "__session-daemon" });
    defer allocator.free(command_line);
    const command_line_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, command_line);
    defer allocator.free(command_line_w);
    const application_w = try std.unicode.wtf8ToWtf16LeAllocZ(allocator, daemon_exe);
    defer allocator.free(application_w);
    var env_map = try process_env.buildAugmentedEnvMap(allocator);
    defer env_map.deinit();
    const environment = try env_map.createWindowsBlock(allocator, .{});
    defer environment.deinit(allocator);

    var startup_info: windows.STARTUPINFOW = std.mem.zeroes(windows.STARTUPINFOW);
    startup_info.cb = @sizeOf(windows.STARTUPINFOW);
    var process_info: windows.PROCESS.INFORMATION = undefined;
    const creation_flags: windows.CreateProcessFlags = .{
        .create_unicode_environment = true,
        .create_no_window = true,
    };
    if (!windows.kernel32.CreateProcessW(
        application_w.ptr,
        command_line_w.ptr,
        null,
        null,
        .FALSE,
        creation_flags,
        environment.slice.ptr,
        null,
        &startup_info,
        &process_info,
    ).toBool()) {
        const last_error = windows.GetLastError();
        log.warn("CreateProcessW for the session daemon failed: win32 error {d} ({s}), env block {d} units; retrying with the inherited environment", .{ @backingInt(last_error), @tagName(last_error), environment.slice.len });
        if (!windows.kernel32.CreateProcessW(
            application_w.ptr,
            command_line_w.ptr,
            null,
            null,
            .FALSE,
            creation_flags,
            null,
            null,
            &startup_info,
            &process_info,
        ).toBool()) {
            const retry_error = windows.GetLastError();
            log.warn("CreateProcessW retry failed: win32 error {d} ({s})", .{ @backingInt(retry_error), @tagName(retry_error) });
            return windows.unexpectedError(retry_error);
        }
    }
    windows.CloseHandle(process_info.hThread);
    windows.CloseHandle(process_info.hProcess);
}

fn windowsCreateCommandLine(allocator: std.mem.Allocator, argv: []const []const u8) ![:0]u8 {
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    defer buffer.deinit();
    const writer = &buffer.writer;
    for (argv, 0..) |arg, arg_index| {
        if (arg_index > 0) try writer.writeByte(' ');
        if (arg.len > 0 and std.mem.indexOfAny(u8, arg, " \t\n\"") == null) {
            try writer.writeAll(arg);
            continue;
        }
        try writer.writeByte('"');
        var backslashes: usize = 0;
        for (arg) |byte| switch (byte) {
            '\\' => backslashes += 1,
            '"' => {
                try writer.splatByteAll('\\', backslashes * 2 + 1);
                try writer.writeByte('"');
                backslashes = 0;
            },
            else => {
                try writer.splatByteAll('\\', backslashes);
                try writer.writeByte(byte);
                backslashes = 0;
            },
        };
        try writer.splatByteAll('\\', backslashes * 2);
        try writer.writeByte('"');
    }
    return buffer.toOwnedSliceSentinel(0);
}

pub fn daemonExecutablePath(allocator: std.mem.Allocator, exe_path: []const u8) ![]u8 {
    if (std.mem.indexOfAny(u8, exe_path, "/\\") != null or (exe_path.len >= 2 and exe_path[1] == ':')) {
        return siblingDaemonPathAlloc(allocator, exe_path);
    }
    return resolveDaemonOnPathAlloc(allocator);
}

fn siblingDaemonPathAlloc(allocator: std.mem.Allocator, executable: []const u8) ![]u8 {
    const executable_dir = if (builtin.os.tag == .windows)
        std.fs.path.dirnameWindows(executable)
    else
        std.fs.path.dirnamePosix(executable) orelse std.fs.path.dirname(executable);
    const directory = executable_dir orelse return resolveDaemonOnPathAlloc(allocator);
    const daemon_name = if (builtin.os.tag == .windows) "verde-daemon.exe" else "verde-daemon";
    const direct = if (builtin.os.tag == .windows)
        try std.fs.path.resolveWindows(allocator, &.{ directory, daemon_name })
    else
        try std.fs.path.join(allocator, &.{ directory, daemon_name });

    if (builtin.os.tag != .windows or executableExists(direct)) return direct;
    defer allocator.free(direct);
    // Assembled Windows archives place app/Verde.exe beside bin/verde-daemon.exe.
    const packaged = try std.fs.path.resolveWindows(allocator, &.{ directory, "..", "bin", daemon_name });
    if (executableExists(packaged)) return packaged;
    allocator.free(packaged);
    return resolveDaemonOnPathAlloc(allocator);
}

fn resolveDaemonOnPathAlloc(allocator: std.mem.Allocator) ![]u8 {
    const daemon_name = if (builtin.os.tag == .windows) "verde-daemon.exe" else "verde-daemon";
    if (builtin.os.tag == .windows) {
        var env_map = try process_env.buildAugmentedEnvMap(allocator);
        defer env_map.deinit();
        return process_env.resolveExecutableInEnvMapAlloc(allocator, &env_map, daemon_name) catch
            allocator.dupe(u8, daemon_name);
    }
    const path_ptr = std.c.getenv("PATH") orelse return allocator.dupe(u8, daemon_name);
    var iterator = std.mem.splitScalar(u8, std.mem.span(path_ptr), ':');
    while (iterator.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try std.fs.path.join(allocator, &.{ dir, daemon_name });
        defer allocator.free(candidate);
        const candidate_z = try allocator.dupeSentinel(u8, candidate, 0);
        defer allocator.free(candidate_z);
        if (std.c.access(candidate_z.ptr, std.c.X_OK) == 0) return allocator.dupe(u8, candidate);
    }
    return allocator.dupe(u8, daemon_name);
}

fn executableExists(path: []const u8) bool {
    if (builtin.os.tag == .windows) {
        var threaded = std.Io.Threaded.init_single_threaded;
        std.Io.Dir.accessAbsolute(threaded.io(), path, .{}) catch return false;
        return true;
    }
    const path_z = std.heap.smp_allocator.dupeSentinel(u8, path, 0) catch return false;
    defer std.heap.smp_allocator.free(path_z);
    return std.c.access(path_z.ptr, std.c.X_OK) == 0;
}

fn terminateDaemonProcess(pid: usize) void {
    if (builtin.os.tag == .windows) {
        _ = terminateWindowsProcess(@intCast(pid));
        return;
    }
    std.posix.kill(@intCast(pid), std.posix.SIG.TERM) catch {};
}

fn forceTerminateDaemonProcess(pid: usize) void {
    if (builtin.os.tag == .windows) {
        _ = terminateWindowsProcess(@intCast(pid));
        return;
    }
    std.posix.kill(@intCast(pid), std.posix.SIG.KILL) catch {};
}

fn terminateWindowsProcess(pid: u32) bool {
    comptime std.debug.assert(builtin.os.tag == .windows);
    const windows = std.os.windows;
    const process = OpenProcess(0x00100001, .FALSE, pid) orelse return false;
    defer windows.CloseHandle(process);
    if (TerminateProcess(process, 1) == .FALSE) return false;
    _ = WaitForSingleObject(process, 2_000);
    return true;
}

pub fn mcpTokenZAlloc(allocator: std.mem.Allocator, pref_path: []const u8) !?[:0]u8 {
    if (pref_path.len == 0) return null;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    var endpoint = try mcp_endpoint.load(allocator, threaded.io(), pref_path) orelse return null;
    defer endpoint.deinit(allocator);
    return @as(?[:0]u8, try allocator.dupeSentinel(u8, endpoint.token, 0));
}

pub const EffectiveStoreDirectory = struct {
    path: []u8,
    overridden: bool,
};

pub fn effectiveStoreDirectoryFromRaw(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    raw_override: ?[]const u8,
) !EffectiveStoreDirectory {
    const raw = raw_override orelse return .{
        .path = try allocator.dupe(u8, pref_path),
        .overridden = false,
    };
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .{
        .path = try allocator.dupe(u8, pref_path),
        .overridden = false,
    };
    return .{
        .path = try allocator.dupe(u8, trimmed),
        .overridden = true,
    };
}

pub fn effectiveStoreDirectory(allocator: std.mem.Allocator, pref_path: []const u8) !EffectiveStoreDirectory {
    const environ: std.process.Environ = if (builtin.os.tag == .windows)
        .{ .block = .global }
    else
        .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
    const raw = environ.getAlloc(allocator, SESSION_DAEMON_STORE_DIR_ENV_NAME) catch |err| switch (err) {
        error.EnvironmentVariableMissing => return effectiveStoreDirectoryFromRaw(allocator, pref_path, null),
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidWtf8 => return effectiveStoreDirectoryFromRaw(allocator, pref_path, null),
    };
    defer allocator.free(raw);
    return effectiveStoreDirectoryFromRaw(allocator, pref_path, raw);
}

pub fn nowMs() i64 {
    return platform_runtime.unixTimestampMs();
}

pub fn monotonicNowMs() i64 {
    const milliseconds = platform_runtime.monotonicTimestampNs() / std.time.ns_per_ms;
    return @intCast(@min(milliseconds, @as(u64, std.math.maxInt(i64))));
}

fn jsonString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn jsonU32(value: std.json.Value) ?u32 {
    const integer = switch (value) {
        .integer => |number| number,
        else => return null,
    };
    if (integer < 0 or integer > std.math.maxInt(u32)) return null;
    return @intCast(integer);
}

fn jsonUsize(value: std.json.Value) ?usize {
    const integer = switch (value) {
        .integer => |number| number,
        else => return null,
    };
    if (integer < 0) return null;
    return std.math.cast(usize, integer);
}

fn jsonBool(value: std.json.Value) ?bool {
    return switch (value) {
        .bool => |flag| flag,
        else => null,
    };
}

const windows_api = if (builtin.os.tag == .windows) std.os.windows else struct {
    pub const HANDLE = *anyopaque;
    pub const BOOL = enum(i32) { FALSE = 0, TRUE = 1 };
    pub const DWORD = u32;
    pub const UINT = u32;
};
extern "kernel32" fn TerminateProcess(process: windows_api.HANDLE, exit_code: windows_api.UINT) callconv(.winapi) windows_api.BOOL;
extern "kernel32" fn OpenProcess(desired_access: windows_api.DWORD, inherit_handle: windows_api.BOOL, process_id: windows_api.DWORD) callconv(.winapi) ?windows_api.HANDLE;
extern "kernel32" fn WaitForSingleObject(handle: windows_api.HANDLE, milliseconds: windows_api.DWORD) callconv(.winapi) windows_api.DWORD;

test "ensureDaemon reports a saturated daemon as busy without spawning a duplicate" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    // The endpoint must come from the temporary pref path, never a live daemon.
    if (std.c.getenv(SESSIONIZER_SOCKET_ENV_NAME) != null) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    // Short private pref dir: the cache-rooted testing tmpDir exceeds the
    // Unix socket path limit.
    var random_bytes: [8]u8 = undefined;
    std.testing.io.random(&random_bytes);
    const pref_path = try std.fmt.allocPrint(allocator, "/tmp/verde-ensure-{x}", .{std.mem.readInt(u64, &random_bytes, .little)});
    defer allocator.free(pref_path);
    try std.Io.Dir.createDirAbsolute(std.testing.io, pref_path, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, pref_path) catch {};
    const endpoint = try defaultSocketPath(allocator, pref_path);
    defer allocator.free(endpoint);

    // Stand-in for a daemon whose worker pool and accept queue are full: every
    // connection gets the transport's own overflow reply.
    const address = try std.Io.net.UnixAddress.init(endpoint);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const Saturated = struct {
        fn run(server: *std.Io.net.Server, stop: *std.atomic.Value(bool)) void {
            var thread_io = std.Io.Threaded.init_single_threaded;
            while (!stop.load(.acquire)) {
                const stream = server.accept(thread_io.io()) catch return;
                platform_ipc.rejectBusyUnix(thread_io.io(), stream);
            }
        }
    };
    var stop = std.atomic.Value(bool).init(false);
    const server_thread = try std.Thread.spawn(.{}, Saturated.run, .{ &listener, &stop });
    defer {
        stop.store(true, .release);
        // Wake the blocked accept so the thread observes `stop`.
        if (requestAlloc(allocator, pref_path, "status", .{}, 0)) |response| allocator.free(response) else |_| {}
        server_thread.join();
    }

    const started = nowMs();
    // A spawn attempt would fail differently (no daemon binary here) and the
    // old path then polled for 5 s before SessionDaemonUnavailable.
    try std.testing.expectError(
        error.SessionDaemonBusy,
        ensureDaemon(allocator, pref_path, "/nonexistent/verde-test/verde"),
    );
    try std.testing.expect(nowMs() - started < 2_000);
}

test "daemon busy replies are recognized only with the structured busy reason" {
    const allocator = std.testing.allocator;
    try std.testing.expect(isDaemonBusyResponse(allocator, platform_ipc.BUSY_RESPONSE));
    try std.testing.expect(isDaemonBusyResponse(allocator,
        \\{"jsonrpc":"2.0","id":0,"error":{"code":"invalid_state","message":"folder browsing is busy","data":{"reason":"busy"}}}
    ));
    try std.testing.expect(!isDaemonBusyResponse(allocator,
        \\{"jsonrpc":"2.0","id":0,"error":{"code":"invalid_state","message":"draining","data":{"reason":"draining"}}}
    ));
    try std.testing.expect(!isDaemonBusyResponse(allocator,
        \\{"jsonrpc":"2.0","id":0,"result":{"protocol_version":1}}
    ));
}

test "replacement trigger: protocol always, release only when both are releases and the daemon is older" {
    // Protocol mismatch in either direction asks for replacement.
    try std.testing.expectEqual(ReplacementReason.protocol, replacementReason(29, "0.1.131", 28, null).?);
    try std.testing.expectEqual(ReplacementReason.protocol, replacementReason(29, "0.0.0", 28, "0.1.130").?);
    // Same protocol: an older release daemon is replaced by a newer release client.
    try std.testing.expectEqual(ReplacementReason.release, replacementReason(29, "0.1.132", 29, "0.1.131").?);
    // Same release, newer daemon, or unknown daemon release: keep it.
    try std.testing.expect(replacementReason(29, "0.1.131", 29, "0.1.131") == null);
    try std.testing.expect(replacementReason(29, "0.1.131", 29, "0.1.132") == null);
    try std.testing.expect(replacementReason(29, "0.1.131", 29, null) == null);
    // Dev builds (0.0.0) on either side never trigger a release replacement,
    // so a dev GUI and a release daemon (or the reverse) cannot fight.
    try std.testing.expect(replacementReason(29, "0.0.0", 29, "0.1.131") == null);
    try std.testing.expect(replacementReason(29, "0.1.131", 29, "0.0.0") == null);
    try std.testing.expect(replacementReason(29, "0.0.0", 29, "0.0.0") == null);
    try std.testing.expect(replacementReason(29, "0.1.131", 29, "garbage") == null);
    // Release builds report the tag with its `v` (`-Dversion=v0.1.131`).
    try std.testing.expectEqual(ReplacementReason.release, replacementReason(29, "v0.1.132", 29, "v0.1.131").?);
    try std.testing.expect(replacementReason(29, "v0.1.131", 29, "v0.1.131") == null);
    try std.testing.expect(replacementReason(29, "v0.1.131", 29, "v0.1.132") == null);
    try std.testing.expect(replacementReason(29, "v0.0.0", 29, "v0.1.131") == null);
}

test "an old daemon keeps serving this client only from the audited protocol floor up" {
    try std.testing.expect(daemonServesClient(MIN_COMPATIBLE_DAEMON_PROTOCOL_VERSION, PROTOCOL_VERSION));
    try std.testing.expect(daemonServesClient(PROTOCOL_VERSION, PROTOCOL_VERSION));
    try std.testing.expect(!daemonServesClient(MIN_COMPATIBLE_DAEMON_PROTOCOL_VERSION - 1, PROTOCOL_VERSION));
    // A newer daemon is not "an old daemon we can keep using".
    try std.testing.expect(!daemonServesClient(PROTOCOL_VERSION + 1, PROTOCOL_VERSION));
}

test "prepareShutdown refusals distinguish user work from transient store work" {
    const allocator = std.testing.allocator;
    const sessions = parsePrepareShutdownResult(allocator,
        \\{"jsonrpc":"2.0","id":0,"error":{"code":"invalid_state","message":"x","data":{"running_sessions":2,"managed":1,"turns":3,"leases":0,"registry_jobs":0}}}
    ).?;
    try std.testing.expect(!sessions.accepted);
    try std.testing.expectEqual(@as(usize, 2), sessions.blocking.running_sessions);
    try std.testing.expectEqual(@as(usize, 1), sessions.blocking.managed_processes);
    try std.testing.expectEqual(@as(usize, 3), sessions.blocking.keep_alive_turns);
    try std.testing.expect(sessions.blocking.isDurable());
    const store = parsePrepareShutdownResult(allocator,
        \\{"jsonrpc":"2.0","id":0,"error":{"code":"invalid_state","message":"x","data":{"store_writes_in_flight":1}}}
    ).?;
    try std.testing.expect(!store.blocking.isDurable());
    const mismatch = parsePrepareShutdownResult(allocator,
        \\{"jsonrpc":"2.0","id":0,"result":{"accepted":false,"safe_to_exit":false,"owner_mismatch":true,"pid":7}}
    ).?;
    try std.testing.expect(mismatch.owner_mismatch);
    const status = parseDaemonStatus(allocator,
        \\{"jsonrpc":"2.0","id":0,"result":{"protocol_version":29,"server_version":"0.1.131","pid":9}}
    ).?;
    try std.testing.expectEqualStrings("0.1.131", status.server_version.slice().?);
    const old_status = parseDaemonStatus(allocator,
        \\{"jsonrpc":"2.0","id":0,"result":{"protocol_version":28,"pid":9}}
    ).?;
    try std.testing.expect(old_status.server_version.slice() == null);
}

/// Loopback stand-in for a session daemon of a chosen identity, served by the
/// real transport. Never a real process: its pid is above Linux pid_max, so
/// no code path can signal anything if a test goes wrong.
const FakeDaemon = struct {
    allocator: std.mem.Allocator,
    endpoint: []u8,
    protocol: u32,
    version: []const u8,
    pid: usize,
    running_sessions: std.atomic.Value(u32) = .init(0),
    running_turns: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    prepare_calls: std.atomic.Value(u32) = .init(0),
    kill_calls: std.atomic.Value(u32) = .init(0),
    /// Turns still running when the terminals were ended.
    turns_at_kill: std.atomic.Value(u32) = .init(0),
    cancel_calls: std.atomic.Value(u32) = .init(0),
    /// The running turn waits for an approval no agent here may answer.
    turn_waits: std.atomic.Value(bool) = .init(false),
    /// When the running turn is cancelled another one starts to wait like that.
    next_turn_waits: std.atomic.Value(bool) = .init(false),
    /// The chat key an agent's mark on the last request had; "" for a person's.
    asked_by_buf: [32]u8 = undefined,
    asked_by: []const u8 = "",
    asked: usize = 0,
    thread: ?std.Thread = null,

    const UNSIGNALLABLE_PID_BASE: usize = 2_000_000_000;

    fn init(allocator: std.mem.Allocator, pref_path: []const u8, protocol: u32, version: []const u8, pid_offset: usize) !FakeDaemon {
        return .{
            .allocator = allocator,
            .endpoint = try defaultSocketPath(allocator, pref_path),
            .protocol = protocol,
            .version = version,
            .pid = UNSIGNALLABLE_PID_BASE + pid_offset,
        };
    }

    fn start(self: *FakeDaemon) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        var threaded = std.Io.Threaded.init_single_threaded;
        const deadline = nowMs() + 2_000;
        while (nowMs() < deadline) {
            if (platform_ipc.unixEndpointAcceptsConnections(threaded.io(), self.endpoint)) return;
            std.Io.sleep(threaded.io(), .fromMilliseconds(5), .awake) catch {};
        }
        return error.FakeDaemonDidNotBind;
    }

    fn run(self: *FakeDaemon) void {
        platform_ipc.serve(self.allocator, self.endpoint, .{
            .context = self,
            .should_stop = shouldStop,
            .handle_request = handle,
        }, .{ .max_message_bytes = MAX_MESSAGE_BYTES }) catch {};
    }

    fn deinit(self: *FakeDaemon) void {
        self.stop.store(true, .release);
        if (self.thread) |thread| {
            platform_ipc.wake(self.allocator, self.endpoint, .{ .timeout_ms = 250 });
            thread.join();
        }
        self.allocator.free(self.endpoint);
    }

    fn shouldStop(context: *anyopaque) bool {
        const self: *FakeDaemon = @ptrCast(@alignCast(context));
        return self.stop.load(.acquire);
    }

    fn handle(context: *anyopaque, request: []u8) anyerror![]u8 {
        const self: *FakeDaemon = @ptrCast(@alignCast(context));
        defer self.allocator.free(request);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, request, .{});
        defer parsed.deinit();
        const id = parsed.value.object.get("id") orelse .null;
        const id_number: i64 = if (id == .integer) id.integer else 0;
        const method = parsed.value.object.get("method").?.string;
        const params = parsed.value.object.get("params") orelse .null;
        self.asked += 1;
        const marks: ?request_caller.Marks = request_caller.marks(parsed.value);
        const key = if (marks) |found| found.first.get("chat_key") orelse .null else .null;
        self.asked_by = if (key == .string) std.fmt.bufPrint(&self.asked_by_buf, "{s}", .{key.string}) catch "" else "";
        const sessions = self.running_sessions.load(.acquire);
        const turns = self.running_turns.load(.acquire);
        if (std.mem.eql(u8, method, "status")) {
            if (self.version.len == 0) return std.fmt.allocPrint(self.allocator,
                \\{{"jsonrpc":"2.0","id":{d},"result":{{"protocol_version":{d},"pid":{d},"running_session_count":{d},"keep_alive_turn_count":{d}}}}}
            , .{ id_number, self.protocol, self.pid, sessions, turns });
            return std.fmt.allocPrint(self.allocator,
                \\{{"jsonrpc":"2.0","id":{d},"result":{{"protocol_version":{d},"server_version":"{s}","pid":{d},"running_session_count":{d},"keep_alive_turn_count":{d}}}}}
            , .{ id_number, self.protocol, self.version, self.pid, sessions, turns });
        }
        if (std.mem.eql(u8, method, "daemon.prepareShutdown")) {
            _ = self.prepare_calls.fetchAdd(1, .acq_rel);
            const expected_pid: ?i64 = if (params == .object) blk: {
                const expected = params.object.get("expected_pid") orelse break :blk null;
                break :blk if (expected == .integer) expected.integer else -1;
            } else null;
            if (expected_pid != null and expected_pid.? != @as(i64, @intCast(self.pid))) return std.fmt.allocPrint(self.allocator,
                \\{{"jsonrpc":"2.0","id":{d},"result":{{"accepted":false,"safe_to_exit":false,"owner_mismatch":true,"pid":{d}}}}}
            , .{ id_number, self.pid });
            if (sessions != 0 or turns != 0) return std.fmt.allocPrint(self.allocator,
                \\{{"jsonrpc":"2.0","id":{d},"error":{{"code":"invalid_state","message":"busy","data":{{"running_sessions":{d},"managed":0,"turns":{d},"leases":0,"registry_jobs":0}}}}}}
            , .{ id_number, sessions, turns });
            self.stop.store(true, .release);
            return std.fmt.allocPrint(self.allocator,
                \\{{"jsonrpc":"2.0","id":{d},"result":{{"accepted":true,"safe_to_exit":true,"running_sessions":0,"keep_alive_turns":0}}}}
            , .{id_number});
        }
        if (std.mem.eql(u8, method, "session.list")) return std.fmt.allocPrint(self.allocator,
            \\{{"jsonrpc":"2.0","id":{d},"result":{{"sessions":[{{"id":"verde:test:shell","running":{s}}}]}}}}
        , .{ id_number, if (sessions != 0) "true" else "false" });
        if (std.mem.eql(u8, method, "session.kill")) {
            _ = self.kill_calls.fetchAdd(1, .acq_rel);
            self.turns_at_kill.store(turns, .release);
            self.running_sessions.store(0, .release);
            return std.fmt.allocPrint(self.allocator,
                \\{{"jsonrpc":"2.0","id":{d},"result":{{"accepted":true}}}}
            , .{id_number});
        }
        if (std.mem.eql(u8, method, "chat.turn.list")) return std.fmt.allocPrint(self.allocator,
            \\{{"jsonrpc":"2.0","id":{d},"result":{{"turns":[{{"turn_id":"turn-1","status":"{s}"}}]}}}}
        , .{ id_number, if (turns == 0) "completed" else if (self.turn_waits.load(.acquire)) "waiting_approval" else "running" });
        if (std.mem.eql(u8, method, "chat.turn.cancel")) {
            _ = self.cancel_calls.fetchAdd(1, .acq_rel);
            if (self.turn_waits.load(.acquire) and approval_policy.fromAgent(params.object)) return std.fmt.allocPrint(self.allocator,
                \\{{"jsonrpc":"2.0","id":{d},"error":{{"code":"{s}","message":"no"}}}}
            , .{ id_number, approval_policy.REFUSAL_CODE });
            if (self.next_turn_waits.swap(false, .acq_rel)) self.turn_waits.store(true, .release) else self.running_turns.store(0, .release);
            return std.fmt.allocPrint(self.allocator,
                \\{{"jsonrpc":"2.0","id":{d},"result":{{"accepted":true}}}}
            , .{id_number});
        }
        return std.fmt.allocPrint(self.allocator,
            \\{{"jsonrpc":"2.0","id":{d},"error":{{"code":"method_not_found","message":"{s}"}}}}
        , .{ id_number, method });
    }
};

/// The "new" daemon a test's spawn hook brings up (spawn hooks take no context).
var fake_spawn_target: ?*FakeDaemon = null;
var fake_spawn_count: std.atomic.Value(u32) = .init(0);

fn fakeSpawn(allocator: std.mem.Allocator, pref_path: []const u8, exe_path: []const u8) anyerror!void {
    _ = pref_path;
    _ = allocator;
    _ = exe_path;
    _ = fake_spawn_count.fetchAdd(1, .acq_rel);
    const target = fake_spawn_target orelse return error.NoFakeSpawnTarget;
    try target.start();
}

const UpgradeFixture = struct {
    pref_path: []u8,

    fn init(allocator: std.mem.Allocator) !UpgradeFixture {
        if (std.c.getenv(SESSIONIZER_SOCKET_ENV_NAME) != null) return error.SkipZigTest;
        resetUpgradeStateForTesting();
        fake_spawn_target = null;
        fake_spawn_count.store(0, .release);
        // Short private pref dir: the cache-rooted tmpDir exceeds the Unix
        // socket path limit. Never the user's data directory.
        var random_bytes: [8]u8 = undefined;
        std.testing.io.random(&random_bytes);
        const pref_path = try std.fmt.allocPrint(allocator, "/tmp/verde-upgrade-{x}", .{std.mem.readInt(u64, &random_bytes, .little)});
        errdefer allocator.free(pref_path);
        try std.Io.Dir.createDirAbsolute(std.testing.io, pref_path, .default_dir);
        return .{ .pref_path = pref_path };
    }

    fn deinit(self: *UpgradeFixture, allocator: std.mem.Allocator) void {
        std.Io.Dir.cwd().deleteTree(std.testing.io, self.pref_path) catch {};
        allocator.free(self.pref_path);
        resetUpgradeStateForTesting();
        fake_spawn_target = null;
    }
};

const test_client: EnsureOptions = .{ .spawn = fakeSpawn, .client_protocol = 29, .client_version = "0.1.131" };

test "an idle old daemon is replaced by this client's daemon" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try UpgradeFixture.init(allocator);
    defer fixture.deinit(allocator);
    var old = try FakeDaemon.init(allocator, fixture.pref_path, 28, "", 1);
    defer old.deinit();
    var new = try FakeDaemon.init(allocator, fixture.pref_path, 29, "0.1.131", 2);
    defer new.deinit();
    try old.start();
    fake_spawn_target = &new;

    try ensureDaemonWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", test_client);
    try std.testing.expectEqual(@as(u32, 1), old.prepare_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), fake_spawn_count.load(.acquire));
    try std.testing.expect(pendingUpgrade(fixture.pref_path) == null);
    // The replacement is current: the next call neither drains nor spawns.
    try ensureDaemonWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", test_client);
    try std.testing.expectEqual(@as(u32, 0), new.prepare_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), fake_spawn_count.load(.acquire));
}

test "a blocked upgrade keeps the old daemon in use without stalls, then upgrades when its work ends" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try UpgradeFixture.init(allocator);
    defer fixture.deinit(allocator);
    var old = try FakeDaemon.init(allocator, fixture.pref_path, 28, "", 1);
    defer old.deinit();
    var new = try FakeDaemon.init(allocator, fixture.pref_path, 29, "0.1.131", 2);
    defer new.deinit();
    old.running_sessions.store(1, .release);
    try old.start();
    fake_spawn_target = &new;

    // Refused drain: success, no spawn, no 5 s wait, nothing ended.
    const started = nowMs();
    try ensureDaemonWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", test_client);
    try std.testing.expect(nowMs() - started < 1_000);
    try std.testing.expectEqual(@as(u32, 1), old.prepare_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), old.kill_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), fake_spawn_count.load(.acquire));
    const pending = pendingUpgrade(fixture.pref_path).?;
    try std.testing.expectEqual(ReplacementReason.protocol, pending.reason);
    try std.testing.expectEqual(@as(u32, 28), pending.daemon_protocol);
    try std.testing.expectEqual(@as(usize, 1), pending.blocking.running_sessions);
    try std.testing.expect(!upgradeRecheckDue(fixture.pref_path, nowMs()));

    // Every later call inside the interval is a single status round trip.
    for (0..5) |_| try ensureDaemonWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", test_client);
    try std.testing.expectEqual(@as(u32, 1), old.prepare_calls.load(.acquire));

    // Due again while the terminal still runs: one more refusal, still usable.
    expireUpgradeRecheckForTesting();
    try std.testing.expect(upgradeRecheckDue(fixture.pref_path, nowMs()));
    try ensureDaemonWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", test_client);
    try std.testing.expectEqual(@as(u32, 2), old.prepare_calls.load(.acquire));
    try std.testing.expect(pendingUpgrade(fixture.pref_path) != null);

    // The terminal ended; the next due check drains and replaces.
    old.running_sessions.store(0, .release);
    expireUpgradeRecheckForTesting();
    try ensureDaemonWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", test_client);
    try std.testing.expectEqual(@as(u32, 1), fake_spawn_count.load(.acquire));
    try std.testing.expect(pendingUpgrade(fixture.pref_path) == null);
}

test "a blocked old daemon below the protocol floor still fails loudly" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try UpgradeFixture.init(allocator);
    defer fixture.deinit(allocator);
    var old = try FakeDaemon.init(allocator, fixture.pref_path, MIN_COMPATIBLE_DAEMON_PROTOCOL_VERSION - 1, "", 1);
    defer old.deinit();
    old.running_sessions.store(1, .release);
    try old.start();
    const started = nowMs();
    try std.testing.expectError(
        error.DaemonReplacementBlocked,
        ensureDaemonWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", test_client),
    );
    try std.testing.expect(nowMs() - started < 1_000);
    try std.testing.expect(pendingUpgrade(fixture.pref_path) == null);
}

test "release identity: dev builds, same and newer releases never drain the daemon" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try UpgradeFixture.init(allocator);
    defer fixture.deinit(allocator);
    var daemon = try FakeDaemon.init(allocator, fixture.pref_path, 29, "0.1.131", 1);
    defer daemon.deinit();
    try daemon.start();
    const clients = [_][]const u8{ "0.0.0", "0.1.131", "0.1.130" };
    for (clients) |client_version| {
        for (0..3) |_| try ensureDaemonWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", .{
            .spawn = fakeSpawn,
            .client_protocol = 29,
            .client_version = client_version,
        });
    }
    try std.testing.expectEqual(@as(u32, 0), daemon.prepare_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), fake_spawn_count.load(.acquire));
}

test "a newer release replaces an older same-protocol daemon, but never loops on a stale sibling binary" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try UpgradeFixture.init(allocator);
    defer fixture.deinit(allocator);
    var old = try FakeDaemon.init(allocator, fixture.pref_path, 29, "0.1.131", 1);
    defer old.deinit();
    // The "replacement" is the same stale release (an un-updated verde-daemon).
    var stale = try FakeDaemon.init(allocator, fixture.pref_path, 29, "0.1.131", 2);
    defer stale.deinit();
    try old.start();
    fake_spawn_target = &stale;
    const newer_client: EnsureOptions = .{ .spawn = fakeSpawn, .client_protocol = 29, .client_version = "0.1.132" };

    try ensureDaemonWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", newer_client);
    try std.testing.expectEqual(@as(u32, 1), old.prepare_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), fake_spawn_count.load(.acquire));
    for (0..3) |_| try ensureDaemonWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", newer_client);
    try std.testing.expectEqual(@as(u32, 0), stale.prepare_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), fake_spawn_count.load(.acquire));
}

test "restart reports blocking work without force and ends it with force" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try UpgradeFixture.init(allocator);
    defer fixture.deinit(allocator);
    var old = try FakeDaemon.init(allocator, fixture.pref_path, 28, "", 1);
    defer old.deinit();
    var new = try FakeDaemon.init(allocator, fixture.pref_path, 29, "0.1.131", 2);
    defer new.deinit();
    old.running_sessions.store(1, .release);
    old.running_turns.store(1, .release);
    try old.start();
    fake_spawn_target = &new;

    const refused = try restartDaemon(allocator, fixture.pref_path, "/nonexistent/verde", .{ .ensure = test_client, .timeout_ms = 5_000 });
    try std.testing.expect(!refused.restarted);
    try std.testing.expectEqual(@as(usize, 1), refused.blocking.running_sessions);
    try std.testing.expectEqual(@as(usize, 1), refused.blocking.keep_alive_turns);
    try std.testing.expectEqual(@as(u32, 0), old.kill_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), fake_spawn_count.load(.acquire));

    const forced = try restartDaemon(allocator, fixture.pref_path, "/nonexistent/verde", .{ .force = true, .ensure = test_client, .timeout_ms = 5_000 });
    try std.testing.expect(forced.restarted);
    try std.testing.expectEqual(@as(usize, 1), forced.ended_sessions);
    try std.testing.expectEqual(@as(usize, 1), forced.cancelled_turns);
    try std.testing.expectEqual(@as(u32, 28), forced.previous_protocol.?);
    try std.testing.expectEqual(@as(u32, 1), fake_spawn_count.load(.acquire));
    try std.testing.expect(pendingUpgrade(fixture.pref_path) == null);
    // Typed in one of the terminals it ends itself there, not the chats too.
    try std.testing.expectEqual(@as(u32, 1), old.turns_at_kill.load(.acquire));
}

test "a forced restart by an agent leaves a chat that waits for an approval alone" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try UpgradeFixture.init(allocator);
    defer fixture.deinit(allocator);
    var old = try FakeDaemon.init(allocator, fixture.pref_path, 28, "", 1);
    defer old.deinit();
    var new = try FakeDaemon.init(allocator, fixture.pref_path, 29, "0.1.131", 2);
    defer new.deinit();
    old.running_sessions.store(1, .release);
    old.running_turns.store(1, .release);
    old.turn_waits.store(true, .release);
    try old.start();
    fake_spawn_target = &new;

    const refused = try restartDaemon(allocator, fixture.pref_path, "/nonexistent/verde", .{ .force = true, .agent = .{}, .ensure = test_client, .timeout_ms = 5_000 });
    try std.testing.expect(refused.refused and !refused.restarted and !refused.endedAnything());
    // Nothing else was ended for a restart that does not happen.
    try std.testing.expectEqual(@as(u32, 0), old.kill_calls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), old.running_turns.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), fake_spawn_count.load(.acquire));

    // The person's restart ends it, as before.
    const forced = try restartDaemon(allocator, fixture.pref_path, "/nonexistent/verde", .{ .force = true, .ensure = test_client, .timeout_ms = 5_000 });
    try std.testing.expect(forced.restarted and forced.cancelled_turns == 1 and forced.ended_sessions == 1);
}

test "a forced restart refused part-way says what it already ended" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try UpgradeFixture.init(allocator);
    defer fixture.deinit(allocator);
    var old = try FakeDaemon.init(allocator, fixture.pref_path, 28, "", 1);
    defer old.deinit();
    old.running_sessions.store(1, .release);
    old.running_turns.store(1, .release);
    // Another chat runs too, and asks for an approval once this one ended.
    old.next_turn_waits.store(true, .release);
    try old.start();

    const report = try restartDaemon(allocator, fixture.pref_path, "/nonexistent/verde", .{ .force = true, .agent = .{}, .ensure = test_client, .timeout_ms = 5_000 });
    try std.testing.expect(report.refused and !report.restarted and report.endedAnything());
    try std.testing.expectEqual(@as(usize, 1), report.cancelled_turns);
    try std.testing.expectEqual(@as(usize, 1), report.ended_sessions);
    try std.testing.expectEqual(@as(u32, 1), old.running_turns.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), fake_spawn_count.load(.acquire));
}

test "the background upgrade check never starts a daemon, and upgrades an idle old one" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try UpgradeFixture.init(allocator);
    defer fixture.deinit(allocator);
    // Nothing running: no spawn (storage owns startup).
    try checkDaemonUpgradeWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", test_client);
    try std.testing.expectEqual(@as(u32, 0), fake_spawn_count.load(.acquire));

    var old = try FakeDaemon.init(allocator, fixture.pref_path, 28, "", 1);
    defer old.deinit();
    var new = try FakeDaemon.init(allocator, fixture.pref_path, 29, "0.1.131", 2);
    defer new.deinit();
    try old.start();
    fake_spawn_target = &new;
    try checkDaemonUpgradeWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", test_client);
    try std.testing.expectEqual(@as(u32, 1), fake_spawn_count.load(.acquire));
    // Current daemon: nothing to do.
    try checkDaemonUpgradeWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", test_client);
    try std.testing.expectEqual(@as(u32, 0), new.prepare_calls.load(.acquire));
}

test "a client that lost its daemon starts one, and leaves a present one alone" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try UpgradeFixture.init(allocator);
    defer fixture.deinit(allocator);
    var daemon = try FakeDaemon.init(allocator, fixture.pref_path, 29, "0.1.131", 1);
    defer daemon.deinit();
    fake_spawn_target = &daemon;

    try std.testing.expect(try startDaemonIfGoneWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", test_client));
    try std.testing.expectEqual(@as(u32, 1), fake_spawn_count.load(.acquire));
    try std.testing.expect(!try startDaemonIfGoneWithOptions(allocator, fixture.pref_path, "/nonexistent/verde", test_client));
    try std.testing.expectEqual(@as(u32, 1), fake_spawn_count.load(.acquire));
}

test "a spawned daemon's stdio is the GUI log under its pref path, else the null device" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const stdio = daemonStdioAlloc(std.testing.allocator, root);
    defer if (stdio.log_path) |path| std.testing.allocator.free(path);
    const expected = try std.fs.path.join(std.testing.allocator, &.{ root, "logs", "verde.stderr.log" });
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, stdio.log_path.?);
    try std.testing.expectEqualStrings("/dev/null", stdio.null_device);
    // The folder exists for the open that follows.
    var logs = try tmp.dir.openDir(std.testing.io, "logs", .{});
    logs.close(std.testing.io);

    // No usable pref path: nothing is opened under it, output is discarded.
    const missing = try std.fs.path.join(std.testing.allocator, &.{ root, "missing", "pref" });
    defer std.testing.allocator.free(missing);
    const fallback = daemonStdioAlloc(std.testing.allocator, missing);
    try std.testing.expect(fallback.log_path == null);
}

test "a spawned daemon appends to the GUI log and never keeps the launcher's stdio" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    try tmp.dir.createDirPath(io, "logs");
    try tmp.dir.writeFile(io, .{ .sub_path = "logs/verde.stderr.log", .data = "earlier session\n" });
    // Stands in for verde-daemon: reports its argument on both streams and
    // whatever its stdin holds.
    try tmp.dir.writeFile(io, .{ .sub_path = "fake-daemon", .data = "#!/bin/sh\necho \"out:$1\"\necho \"err:$1\" >&2\necho \"unit:$(cat /proc/self/cgroup 2>/dev/null)\"\nif read line; then echo \"stdin:$line\"; fi\necho done\n" });
    const script = try std.fs.path.joinZ(std.testing.allocator, &.{ root, "fake-daemon" });
    defer std.testing.allocator.free(script);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(script.ptr, 0o755));

    try spawnPosixDaemon(std.testing.allocator, root, script);
    var buffer: [2048]u8 = undefined;
    const deadline = nowMs() + 10_000;
    const contents = while (true) {
        const text = try tmp.dir.readFile(io, "logs/verde.stderr.log", &buffer);
        if (std.mem.indexOf(u8, text, "done\n") != null) break text;
        if (nowMs() > deadline) return error.TestDaemonOutputMissing;
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    };
    try std.testing.expect(std.mem.startsWith(u8, contents, "earlier session\n"));
    try std.testing.expect(std.mem.indexOf(u8, contents, "out:__session-daemon\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents, "err:__session-daemon\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, contents, "stdin:") == null);
    // Moved before exec: nothing it runs is ever in the launcher's unit.
    if (own_scope.available(std.testing.allocator)) {
        try std.testing.expect(std.mem.indexOf(u8, contents, "/verde-daemon-") != null);
    }
}

test "every way to ask the daemon says whether an agent asks" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try UpgradeFixture.init(allocator);
    defer fixture.deinit(allocator);
    var daemon = try FakeDaemon.init(allocator, fixture.pref_path, 29, "", 1);
    defer daemon.deinit();
    try daemon.start();
    const pref_path = fixture.pref_path;
    const raw = "{\"id\":1,\"method\":\"chat.thread.get\",\"params\":{}}";
    defer request_caller.current = null;
    for ([_][]const u8{ "", "vck1_own", "" }) |key| {
        request_caller.current = if (key.len > 0) .{ .chat_key = key } else null;
        for (0..7) |way| {
            const before = daemon.asked;
            _ = switch (way) {
                0 => try requestAlloc(arena, pref_path, "chat.thread.get", .{}, 1),
                1 => try requestAllocWithTimeout(arena, pref_path, "chat.thread.get", .{}, 1, 5_000),
                2 => try requestAllocMaxResponse(arena, pref_path, "chat.thread.get", .{}, 1, 4096),
                3 => try sendRequestJsonAlloc(arena, pref_path, raw),
                4 => try sendRequestJsonAllocWithTimeout(arena, pref_path, raw, 5_000),
                5 => blk: {
                    var connection: ReusableRequestConnection = .{};
                    var scratch: [4096]u8 = undefined;
                    break :blk try connection.requestAllocUsingBuffer(arena, pref_path, "chat.thread.get", .{}, 1, &scratch);
                },
                else => blk: {
                    var transport: HeadlessTransport = .{ .allocator = arena, .pref_path = pref_path };
                    break :blk try HeadlessTransport.send(&transport, raw);
                },
            };
            errdefer std.debug.print("way {d}\n", .{way});
            try std.testing.expectEqual(before + 1, daemon.asked);
            try std.testing.expectEqualStrings(key, daemon.asked_by);
        }
    }
}
