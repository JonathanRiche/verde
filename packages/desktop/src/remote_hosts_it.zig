//! Hermetic two-daemon integration scenario (`VERDE_IT_SCENARIO=remote_hosts`)
//! covering acceptance criteria T1 through T19 from the companion remote hosts plan.
//!
//! Spawns two completely isolated in-process Verde daemons (A = origin, B = destination),
//! each with its own temporary directory, SQLite store, stub provider (`chat_stub_mode = true`),
//! and Unix-socket IPC listener. Never touches the user's running daemon, database,
//! profile store, or OS keyring (`durable_credentials = false`).
//!
//! A pairs to B through B's real `daemon.access.pairing.create` + `daemon.access.pairing.exchange`
//! RPCs, and routes calls through a `GatewayBridge` executing the production
//! `access_protocol.requiredScopeMaskForRpc` fail-closed scope table, B's real
//! `daemon.access.device.authorize` (revocation + scope + `max_access_mode` enforcement),
//! supervised clamping, and gateway-owned `_gateway_actor` stamping (`access.actor.v1`).

const std = @import("std");
const headless = @import("headless");
const platform_ipc = @import("platform/ipc.zig");
const platform_runtime = @import("platform_runtime");
const sessionizer = @import("terminal/sessionizer.zig");
const cli_main = @import("cli/main.zig");
const mcp_http = @import("mcp/http_server.zig");
const caller_token = @import("daemon/caller_token.zig");
const access_store = @import("daemon/access_store.zig");
const remote_hosts = @import("daemon/remote_hosts.zig");
const remote_hosts_store = @import("daemon/remote_hosts_store.zig");
const profile = @import("runtime/profile.zig");
const profile_store = @import("runtime/profile_store.zig");
const manager_mod = @import("runtime/manager.zig");
const connection = @import("runtime/connection.zig");
const RuntimeService = @import("runtime/service.zig");
const companion_roster = @import("state/companion_roster.zig");
const RemoteCompanionSync = @import("state/remote_companion_sync.zig");
const remote_companion_change = @import("state/remote_companion_change.zig");
const pair_client = @import("runtime/pair_client.zig");
const zqlite = @import("zqlite");
const paired_clients = @import("web_gateway_paired_clients");

const access_protocol = headless.access_protocol;
const gateway_auth = paired_clients.auth;
const EMPTY_OBJ: struct {} = .{};

// ---- Injectable test clock (for T8 unreachable threshold) -----------------------

const TestClock = struct {
    now_ms: std.atomic.Value(u64),

    fn init(initial_ms: u64) TestClock {
        return .{ .now_ms = .init(initial_ms) };
    }

    fn now(ctx: ?*anyopaque) u64 {
        const self: *TestClock = @ptrCast(@alignCast(ctx.?));
        return self.now_ms.load(.acquire);
    }

    fn advance(self: *TestClock, delta_ms: u64) void {
        _ = self.now_ms.fetchAdd(delta_ms, .acq_rel);
    }
};

// ---- In-process isolated daemon runner ------------------------------------------

const DaemonRunner = struct {
    allocator: std.mem.Allocator,
    pref_path: []u8,
    stop_requested: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    daemon_ptr: std.atomic.Value(?*sessionizer.Daemon) = .init(null),
    configure_ctx: ?*anyopaque = null,
    configure_fn: ?sessionizer.TestDaemonConfigureFn = null,
    thread: ?std.Thread = null,

    fn start(
        allocator: std.mem.Allocator,
        pref_path: []const u8,
        configure_ctx: ?*anyopaque,
        configure_fn: ?sessionizer.TestDaemonConfigureFn,
    ) !*DaemonRunner {
        const self = try allocator.create(DaemonRunner);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .pref_path = try allocator.dupe(u8, pref_path),
            .configure_ctx = configure_ctx,
            .configure_fn = configure_fn,
        };
        errdefer allocator.free(self.pref_path);
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
        errdefer {
            self.stop_requested.store(true, .release);
            if (self.thread) |thread| thread.join();
            self.thread = null;
        }
        const deadline = platform_runtime.unixTimestampMs() + 15_000;
        while (!self.ready.load(.acquire)) {
            if (self.failed.load(.acquire)) return error.TestDaemonStartFailed;
            if (platform_runtime.unixTimestampMs() >= deadline) return error.TestDaemonStartTimeout;
            platform_runtime.sleepMillis(5);
        }
        return self;
    }

    fn threadMain(self: *DaemonRunner) void {
        sessionizer.runDaemonForTest(
            self.allocator,
            self.pref_path,
            &self.stop_requested,
            self,
            onConfigure,
            .{ .context = self, .notify = onReady },
        ) catch |err| {
            std.debug.print("remote_hosts_it daemon failed ({s}): {s}\n", .{ self.pref_path, @errorName(err) });
            self.failed.store(true, .release);
        };
    }

    fn onConfigure(raw: *anyopaque, daemon_instance: *sessionizer.Daemon) !void {
        const self: *DaemonRunner = @ptrCast(@alignCast(raw));
        self.daemon_ptr.store(daemon_instance, .release);
        if (self.configure_fn) |cfg| {
            try cfg(self.configure_ctx.?, daemon_instance);
        }
    }

    fn onReady(raw: *anyopaque) !void {
        const self: *DaemonRunner = @ptrCast(@alignCast(raw));
        self.ready.store(true, .release);
    }

    fn daemon(self: *DaemonRunner) *sessionizer.Daemon {
        return self.daemon_ptr.load(.acquire).?;
    }

    fn stopAndDestroy(self: *DaemonRunner) void {
        self.stop_requested.store(true, .release);
        if (sessionizer.defaultSocketPath(self.allocator, self.pref_path)) |endpoint| {
            defer self.allocator.free(endpoint);
            platform_ipc.wake(self.allocator, endpoint, .{
                .max_message_bytes = 8 * 1024 * 1024,
                .max_response_bytes = 8 * 1024 * 1024,
                .timeout_ms = 5_000,
            });
        } else |_| {}
        if (self.thread) |t| t.join();
        self.thread = null;
        self.allocator.free(self.pref_path);
        self.allocator.destroy(self);
    }
};

const DirectEndpointTransport = struct {
    allocator: std.mem.Allocator,
    endpoint: []const u8,

    fn send(ctx: *anyopaque, request_json: []const u8) anyerror![]u8 {
        const self: *DirectEndpointTransport = @ptrCast(@alignCast(ctx));
        return platform_ipc.requestAlloc(self.allocator, self.endpoint, request_json, .{
            .max_message_bytes = 8 * 1024 * 1024,
            .max_response_bytes = 8 * 1024 * 1024,
            .timeout_ms = 15_000,
        });
    }

    fn client(self: *DirectEndpointTransport) headless.Client {
        return headless.Client.init(self.allocator, self, send);
    }
};

// ---- Production-policy GatewayBridge (A -> B) -----------------------------------
// Executes the REAL production `packages/web_app/src/paired_clients.zig`
// (`Manager.forward`: device authorization, supervised clamping + durable notice,
// `_gateway_actor` strip & stamp, `device.self.*` scoping, gateway-owned client_id)
// and `packages/web_app/src/auth.zig` (`PairCredentialManager`) against Daemon B.

const GatewayBridge = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    daemon_b_pref: []const u8,
    mutex: std.Io.Mutex = .init,
    pair_creds: gateway_auth.PairCredentialManager,
    paired_manager: paired_clients.Manager = .{},
    last_bearer: [128]u8 = @splat(0),
    last_bearer_len: usize = 0,

    // Observability counters
    rpc_to_b_count: std.atomic.Value(u64) = .init(0),
    /// The approvals among them. A watched task polls B all the time.
    approvals_to_b_count: std.atomic.Value(u64) = .init(0),
    /// The last of them says an agent gave it.
    last_approval_by_agent: std.atomic.Value(bool) = .init(false),
    last_turn_start_access_mode: [64]u8 = @splat(0),
    last_turn_start_access_mode_len: usize = 0,
    last_turn_start_had_on_behalf_of: std.atomic.Value(bool) = .init(false),

    // Fault injection toggles for T8, T9, T11, T13, P5
    offline: std.atomic.Value(bool) = .init(false),
    drop_next_turn_start_response: std.atomic.Value(bool) = .init(false),
    strip_new_capabilities: std.atomic.Value(bool) = .init(false),
    evict_bearer_once_on_rpc: std.atomic.Value(bool) = .init(false),
    evict_bearer_rpc_remaining: std.atomic.Value(u32) = .init(0),
    access_delay_ms: std.atomic.Value(u32) = .init(0),
    rpc_delay_ms: std.atomic.Value(u32) = .init(0),
    return_403_on_scope_denial: std.atomic.Value(bool) = .init(false),
    override_protocol_major: std.atomic.Value(u32) = .init(0),
    oversize_next_unbounded_thread_get: std.atomic.Value(bool) = .init(false),
    tail_calls_without_max_bytes: std.atomic.Value(u32) = .init(0),
    tail_calls_with_max_bytes: std.atomic.Value(u32) = .init(0),
    override_runtime_id: ?[]const u8 = null,
    override_instance_id: ?[]const u8 = null,

    fn init(allocator: std.mem.Allocator, io: std.Io, daemon_b_pref: []const u8) !GatewayBridge {
        return .{
            .allocator = allocator,
            .io = io,
            .daemon_b_pref = daemon_b_pref,
            .pair_creds = try gateway_auth.PairCredentialManager.init(.{}),
        };
    }

    fn deinit(self: *GatewayBridge) void {
        self.pair_creds.deinit();
    }

    fn retain(_: ?*anyopaque) void {}
    fn release(_: ?*anyopaque) void {}

    fn dependencies(self: *GatewayBridge) manager_mod.Dependencies {
        return .{
            .rpc_backend = .{
                .context = self,
                .call = rpcCall,
                .retain_context = retain,
                .release_context = release,
            },
            .access_backend = .{
                .context = self,
                .call = accessCall,
                .retain_context = retain,
                .release_context = release,
            },
            .durable_credentials = false,
        };
    }

    fn sendToDaemonBAlloc(self: *GatewayBridge, allocator: std.mem.Allocator, request_json: []const u8) ![]u8 {
        const endpoint = try sessionizer.defaultSocketPath(allocator, self.daemon_b_pref);
        defer allocator.free(endpoint);
        return platform_ipc.requestAlloc(allocator, endpoint, request_json, .{
            .max_message_bytes = 8 * 1024 * 1024,
            .max_response_bytes = 8 * 1024 * 1024,
            .timeout_ms = 15_000,
        });
    }

    /// Adapter passed to production `paired_clients.Manager.forward` so every
    /// forwarded JSON-RPC call hits Daemon B over Unix IPC while recording
    /// wire observability and applying hermetic fault hooks.
    const DaemonBAdapter = struct {
        bridge: *GatewayBridge,
        allocator: std.mem.Allocator,

        pub const CallResult = struct {
            json: []u8,
        };

        pub fn callRaw(self: *DaemonBAdapter, request_json: []const u8) !CallResult {
            var arena_state = std.heap.ArenaAllocator.init(self.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            var method: []const u8 = "";
            var req_id: std.json.Value = .null;
            if (std.json.parseFromSlice(std.json.Value, arena, request_json, .{})) |parsed| {
                if (parsed.value == .object) {
                    method = jsonStr(parsed.value.object.get("method")) orelse "";
                    req_id = parsed.value.object.get("id") orelse .null;
                    if (std.mem.eql(u8, method, "chat.turn.tail")) {
                        if (parsed.value.object.get("params")) |p| {
                            if (p == .object and p.object.get("max_bytes") != null) {
                                _ = self.bridge.tail_calls_with_max_bytes.fetchAdd(1, .acq_rel);
                            } else {
                                _ = self.bridge.tail_calls_without_max_bytes.fetchAdd(1, .acq_rel);
                            }
                        } else {
                            _ = self.bridge.tail_calls_without_max_bytes.fetchAdd(1, .acq_rel);
                        }
                    }
                    if (std.mem.eql(u8, method, "chat.thread.get") and self.bridge.oversize_next_unbounded_thread_get.load(.acquire)) {
                        const has_last_n = if (parsed.value.object.get("params")) |p|
                            (p == .object and (p.object.get("last_n") != null or p.object.get("message_limit") != null))
                        else
                            false;
                        if (!has_last_n and self.bridge.oversize_next_unbounded_thread_get.swap(false, .acq_rel)) {
                            const big = try self.allocator.alloc(u8, headless.protocol.RUNTIME_MAX_MESSAGE_BYTES + 256);
                            @memset(big, 'x');
                            return .{ .json = big };
                        }
                    }
                    if (std.mem.eql(u8, method, "chat.turn.start")) {
                        if (parsed.value.object.get("params")) |p| {
                            if (p == .object) {
                                const mode_seen = jsonStr(p.object.get("access_mode")) orelse "full_access";
                                self.bridge.mutex.lockUncancelable(self.bridge.io);
                                const n = @min(mode_seen.len, self.bridge.last_turn_start_access_mode.len);
                                @memcpy(self.bridge.last_turn_start_access_mode[0..n], mode_seen[0..n]);
                                self.bridge.last_turn_start_access_mode_len = n;
                                self.bridge.mutex.unlock(self.bridge.io);
                                self.bridge.last_turn_start_had_on_behalf_of.store(p.object.contains("on_behalf_of"), .release);
                            }
                        }
                    }
                    // If `override_instance_id` is set and the request target carries an older instance_id,
                    // reject with `runtime_identity_mismatch` just like B does after state recreation.
                    if (self.bridge.override_instance_id) |new_inst| {
                        if (parsed.value.object.get("target")) |t| {
                            if (t == .object) {
                                if (jsonStr(t.object.get("instance_id"))) |req_inst| {
                                    if (!std.mem.eql(u8, req_inst, new_inst)) {
                                        return .{ .json = try std.json.Stringify.valueAlloc(self.allocator, .{
                                            .jsonrpc = "2.0",
                                            .id = req_id,
                                            .@"error" = .{
                                                .code = headless.protocol.ERR_RUNTIME_IDENTITY_MISMATCH,
                                                .message = "runtime instance changed",
                                            },
                                        }, .{}) };
                                    }
                                }
                            }
                        }
                    }
                }
            } else |_| {}

            const raw_resp = try self.bridge.sendToDaemonBAlloc(self.allocator, request_json);

            // T9 fault hook: drop response to `chat.turn.start` ONCE AFTER B started the turn!
            if (std.mem.eql(u8, method, "chat.turn.start") and self.bridge.drop_next_turn_start_response.swap(false, .acq_rel)) {
                self.allocator.free(raw_resp);
                return error.ConnectionClosed;
            }

            // Rewrite `core.status` / `core.capabilities` for T11 / T13 / P7 fault tests when armed.
            const proto_override = self.bridge.override_protocol_major.load(.acquire);
            if ((std.mem.eql(u8, method, "core.status") and (proto_override != 0 or self.bridge.override_runtime_id != null or self.bridge.override_instance_id != null or self.bridge.strip_new_capabilities.load(.acquire))) or
                (std.mem.eql(u8, method, "core.capabilities") and self.bridge.strip_new_capabilities.load(.acquire)))
            {
                defer self.allocator.free(raw_resp);
                var rparsed = std.json.parseFromSlice(std.json.Value, arena, raw_resp, .{ .allocate = .alloc_always }) catch return .{ .json = try self.allocator.dupe(u8, raw_resp) };
                if (rparsed.value == .object) {
                    if (rparsed.value.object.getPtr("result")) |res| {
                        if (res.* == .object) {
                            if (proto_override != 0 and std.mem.eql(u8, method, "core.status")) {
                                if (res.object.getPtr("protocol")) |proto| {
                                    if (proto.* == .object) {
                                        try proto.object.put(arena, "major", .{ .integer = @intCast(proto_override) });
                                    }
                                }
                            }
                            if (self.bridge.override_runtime_id) |rid| {
                                try res.object.put(arena, "runtime_id", .{ .string = rid });
                            }
                            if (self.bridge.override_instance_id) |iid| {
                                try res.object.put(arena, "instance_id", .{ .string = iid });
                            }
                            if (self.bridge.strip_new_capabilities.load(.acquire)) {
                                if (res.object.getPtr("runtime_capabilities")) |rc| {
                                    if (rc.* == .array) {
                                        var filtered: std.json.Array = .init(arena);
                                        for (rc.array.items) |item| {
                                            if (item == .string and (std.mem.eql(u8, item.string, headless.protocol.COMPANION_REMOTE_HOSTS_CAPABILITY) or
                                                std.mem.eql(u8, item.string, headless.protocol.ACCESS_ACTOR_CAPABILITY) or
                                                std.mem.eql(u8, item.string, headless.protocol.CHAT_OPENER_ACCESS_CAPABILITY) or
                                                std.mem.eql(u8, item.string, headless.protocol.CHAT_HELD_SUPERVISED_CAPABILITY)))
                                            {
                                                continue;
                                            }
                                            try filtered.append(item);
                                        }
                                        rc.* = .{ .array = filtered };
                                    }
                                }
                            }
                        }
                    }
                }
                return .{ .json = try std.json.Stringify.valueAlloc(self.allocator, rparsed.value, .{}) };
            }

            return .{ .json = raw_resp };
        }
    };

    /// Implements `POST /auth/access-token` using B's real `daemon.access.device.authenticate`
    /// RPC and production `gateway_auth.PairCredentialManager.issueAccessToken`.
    fn accessCall(
        raw_ctx: ?*anyopaque,
        allocator: std.mem.Allocator,
        _: manager_mod.TransportTarget,
        path: []const u8,
        authorization: ?[]const u8,
        body: []const u8,
    ) pair_client.Error![]u8 {
        const self: *GatewayBridge = @ptrCast(@alignCast(raw_ctx.?));
        if (self.offline.load(.acquire)) return error.NetworkUnavailable;
        const delay_ms = self.access_delay_ms.load(.acquire);
        if (delay_ms > 0) self.io.sleep(.fromMilliseconds(delay_ms), .awake) catch {};
        if (std.mem.eql(u8, path, access_protocol.HTTP_PAIR_EXCHANGE_PATH)) {
            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const parsed_body = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return error.ProtocolRejected;
            const ex_req = std.json.Stringify.valueAlloc(arena, .{
                .jsonrpc = "2.0",
                .id = 1,
                .method = access_protocol.METHOD_DAEMON_PAIRING_EXCHANGE,
                .params = parsed_body,
            }, .{}) catch return error.OutOfMemory;
            const ex_resp = self.sendToDaemonBAlloc(arena, ex_req) catch return error.NetworkUnavailable;
            const ex_parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, ex_resp, .{}) catch return error.ProtocolRejected;
            if (ex_parsed != .object) return error.ProtocolRejected;
            if (ex_parsed.object.get("error") != null) return error.AuthenticationRequired;
            const res = ex_parsed.object.get("result") orelse return error.ProtocolRejected;
            return std.json.Stringify.valueAlloc(allocator, res, .{}) catch return error.OutOfMemory;
        }
        if (!std.mem.eql(u8, path, access_protocol.HTTP_ACCESS_TOKEN_PATH)) return error.ProtocolRejected;
        const auth_header = authorization orelse return error.AuthenticationRequired;
        const prefix = access_protocol.DEVICE_AUTHORIZATION_SCHEME ++ " ";
        if (!std.mem.startsWith(u8, auth_header, prefix)) return error.AuthenticationRequired;
        const rest = auth_header[prefix.len..];
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return error.AuthenticationRequired;
        const device_id = rest[0..dot];
        const device_credential = rest[dot + 1 ..];

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        if (access_protocol.parseAccessTokenRequest(arena, body)) |_| {} else |_| {}

        // Authenticate against B's REAL `daemon.access.device.authenticate`.
        const auth_req = std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .id = 1,
            .method = access_protocol.METHOD_DAEMON_DEVICE_AUTHENTICATE,
            .params = .{
                .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
                .device_id = device_id,
                .device_credential = device_credential,
                .requested_scopes = &[_][]const u8{"runtime:read"},
            },
        }, .{}) catch return error.OutOfMemory;
        const auth_resp = self.sendToDaemonBAlloc(arena, auth_req) catch return error.NetworkUnavailable;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, auth_resp, .{}) catch return error.ProtocolRejected;
        if (parsed != .object or parsed.object.get("error") != null) return error.AuthenticationRequired;

        // Fetch the device's full granted scopes from B's REAL `daemon.access.device.list`.
        const list_req = std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .id = 2,
            .method = access_protocol.METHOD_DAEMON_DEVICE_LIST,
            .params = access_protocol.DeviceListRequest{ .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION },
        }, .{}) catch return error.OutOfMemory;
        const list_resp = self.sendToDaemonBAlloc(arena, list_req) catch return error.NetworkUnavailable;
        const list_parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, list_resp, .{}) catch return error.ProtocolRejected;
        var granted_scopes: std.ArrayList([]const u8) = .empty;
        var granted_mask: u16 = 0;
        if (list_parsed == .object) {
            if (list_parsed.object.get("result")) |res| {
                if (res == .object) {
                    if (res.object.get("devices")) |devs| {
                        if (devs == .array) {
                            for (devs.array.items) |dev| {
                                if (dev != .object) continue;
                                const did = jsonStr(dev.object.get("device_id")) orelse continue;
                                if (!std.mem.eql(u8, did, device_id)) continue;
                                if (dev.object.get("scopes")) |sc_arr| {
                                    if (sc_arr == .array) {
                                        for (sc_arr.array.items) |sc_val| {
                                            if (sc_val == .string) {
                                                granted_scopes.append(arena, sc_val.string) catch return error.OutOfMemory;
                                                if (access_protocol.parseScope(sc_val.string)) |sc| {
                                                    granted_mask |= access_protocol.scopeBit(sc);
                                                } else |_| {}
                                            }
                                        }
                                    }
                                }
                                break;
                            }
                        }
                    }
                }
            }
        }
        const now_mono = gateway_auth.nowMillis(self.io);
        const now_unix = platform_runtime.unixTimestampMs();
        var issued = self.pair_creds.issueAccessToken(self.io, device_id, granted_mask, now_mono, now_unix) catch return error.AuthenticationRequired;
        defer issued.clear();

        self.mutex.lockUncancelable(self.io);
        const blen = @min(issued.value.len, self.last_bearer.len);
        @memcpy(self.last_bearer[0..blen], issued.value[0..blen]);
        self.last_bearer_len = blen;
        self.mutex.unlock(self.io);

        return std.json.Stringify.valueAlloc(allocator, .{
            .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
            .access_token = issued.value[0..],
            .token_type = "Bearer",
            .expires_at_ms = issued.expires_at_ms,
            .scopes = granted_scopes.items,
        }, .{}) catch return error.OutOfMemory;
    }

    /// Implements `POST /api/rpc` using production `gateway_auth.PairCredentialManager`,
    /// `access_protocol.requiredScopeMaskForRpc`, B's real `daemon.access.device.authorize`,
    /// and production `paired_clients.Manager.forward`.
    fn rpcCall(
        raw_ctx: ?*anyopaque,
        allocator: std.mem.Allocator,
        _: manager_mod.TransportTarget,
        bearer: []const u8,
        raw_body: []const u8,
    ) connection.TransportError![]u8 {
        const self: *GatewayBridge = @ptrCast(@alignCast(raw_ctx.?));
        if (self.offline.load(.acquire)) return error.NetworkUnavailable;
        const delay_ms = self.rpc_delay_ms.load(.acquire);
        if (delay_ms > 0) self.io.sleep(.fromMilliseconds(delay_ms), .awake) catch {};

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // 1. Validate bearer via production `PairCredentialManager`.
        // Optional fault: simulate sibling local process (`verde-gui`) evicting the
        // bearer slot on an older 1-slot gateway right before a foreground RPC.
        if (self.evict_bearer_once_on_rpc.swap(false, .acq_rel)) {
            return error.AuthenticationRequired;
        }
        while (true) {
            const rem = self.evict_bearer_rpc_remaining.load(.acquire);
            if (rem == 0) break;
            if (self.evict_bearer_rpc_remaining.cmpxchgWeak(rem, rem - 1, .acq_rel, .acquire) == null) {
                return error.AuthenticationRequired;
            }
        }
        const now_mono = gateway_auth.nowMillis(self.io);
        const claims = (self.pair_creds.validateAccessToken(self.io, bearer, now_mono) catch return error.AuthenticationRequired) orelse return error.AuthenticationRequired;

        // 2. Parse JSON-RPC method & id.
        var parsed = std.json.parseFromSlice(std.json.Value, arena, raw_body, .{ .allocate = .alloc_always }) catch return error.ProtocolRejected;
        if (parsed.value != .object) return error.ProtocolRejected;
        const root = &parsed.value.object;
        const method = jsonStr(root.get("method")) orelse return error.ProtocolRejected;
        const req_id = root.get("id") orelse .null;

        // 3. Production fail-closed `PAIRED_RPC_METHODS` scope table check!
        const required_mask = access_protocol.requiredScopeMaskForRpc(method) orelse {
            if (self.return_403_on_scope_denial.load(.acquire)) return error.PermissionDenied;
            return std.json.Stringify.valueAlloc(allocator, .{
                .jsonrpc = "2.0",
                .id = req_id,
                .@"error" = .{ .code = "forbidden", .message = "method is not exposed to paired clients" },
            }, .{}) catch return error.OutOfMemory;
        };
        if (!access_protocol.scopeMaskContains(claims.scope_mask, required_mask)) {
            if (self.return_403_on_scope_denial.load(.acquire)) return error.PermissionDenied;
            return std.json.Stringify.valueAlloc(allocator, .{
                .jsonrpc = "2.0",
                .id = req_id,
                .@"error" = .{ .code = "insufficient_scope", .message = "paired device lacks required scope" },
            }, .{}) catch return error.OutOfMemory;
        }
        const req_scope_names = access_protocol.scopeNamesAlloc(arena, required_mask) catch return error.OutOfMemory;

        // 4. Production `daemon.access.device.authorize` on B (revocation + durable scope check).
        const authz_req = std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .id = 0,
            .method = access_protocol.METHOD_DAEMON_DEVICE_AUTHORIZE,
            .params = access_protocol.DeviceAuthorizeRequest{
                .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
                .device_id = &claims.device_id,
                .required_scopes = req_scope_names,
            },
        }, .{}) catch return error.OutOfMemory;
        const authz_raw = self.sendToDaemonBAlloc(arena, authz_req) catch return error.NetworkUnavailable;
        const authz_parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, authz_raw, .{}) catch return error.ProtocolRejected;
        if (authz_parsed != .object) return error.ProtocolRejected;
        if (authz_parsed.object.get("error")) |err_val| {
            const code = if (err_val == .object) (jsonStr(err_val.object.get("code")) orelse "forbidden") else "forbidden";
            const msg = if (err_val == .object) (jsonStr(err_val.object.get("message")) orelse "denied") else "denied";
            if (std.mem.eql(u8, code, "authentication_rejected") or std.mem.eql(u8, code, "device_revoked") or std.mem.eql(u8, code, "resource_not_found")) {
                self.pair_creds.clearDeviceCredentials(self.io, &claims.device_id) catch {};
                var close_adapter: DaemonBAdapter = .{ .bridge = self, .allocator = allocator };
                self.paired_manager.closeDevice(allocator, self.io, &close_adapter, &claims.device_id) catch {};
                return error.AuthenticationRequired;
            }
            return std.json.Stringify.valueAlloc(allocator, .{
                .jsonrpc = "2.0",
                .id = req_id,
                .@"error" = .{ .code = code, .message = msg },
            }, .{}) catch return error.OutOfMemory;
        }

        // Count every RPC that reached B past authorization.
        _ = self.rpc_to_b_count.fetchAdd(1, .acq_rel);
        if (std.mem.eql(u8, method, "chat.turn.approve")) {
            _ = self.approvals_to_b_count.fetchAdd(1, .acq_rel);
            const params = root.get("params") orelse .null;
            const by = if (params == .object) jsonStr(params.object.get("answered_by")) else null;
            self.last_approval_by_agent.store(std.mem.eql(u8, by orelse return error.ProtocolRejected, "agent"), .release);
        }

        // 5. Route through the REAL production `paired_clients.Manager.forward`!
        var adapter: DaemonBAdapter = .{ .bridge = self, .allocator = allocator };
        return self.paired_manager.forward(allocator, self.io, claims, raw_body, &adapter) catch |err| switch (err) {
            error.ConnectionClosed => return error.ConnectionClosed,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NetworkUnavailable,
        };
    }

    fn lastBearer(self: *GatewayBridge, buf: []u8) []const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const n = @min(self.last_bearer_len, buf.len);
        @memcpy(buf[0..n], self.last_bearer[0..n]);
        return buf[0..n];
    }

    fn lastAccessMode(self: *GatewayBridge, buf: []u8) []const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const n = @min(self.last_turn_start_access_mode_len, buf.len);
        @memcpy(buf[0..n], self.last_turn_start_access_mode[0..n]);
        return buf[0..n];
    }
};

// ---- Helpers --------------------------------------------------------------------

fn jsonObjField(v: ?std.json.Value, key: []const u8) ?std.json.Value {
    const val = v orelse return null;
    if (val != .object) return null;
    return val.object.get(key);
}

fn jsonStr(v: ?std.json.Value) ?[]const u8 {
    const val = v orelse return null;
    return if (val == .string) val.string else null;
}

fn jsonBool(v: ?std.json.Value) ?bool {
    const val = v orelse return null;
    return if (val == .bool) val.bool else null;
}

fn jsonInt(v: ?std.json.Value) ?i64 {
    const val = v orelse return null;
    return if (val == .integer) val.integer else null;
}

const McpCallResult = struct {
    is_error: bool,
    payload: std.json.Value,
    raw_text: []const u8,
};

fn callMcpTool(
    arena: std.mem.Allocator,
    io: std.Io,
    tool_name: []const u8,
    arguments: anytype,
    caller_tok: ?[]const u8,
) !McpCallResult {
    const body = try std.json.Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = 1,
        .method = "tools/call",
        .params = .{
            .name = tool_name,
            .arguments = arguments,
        },
    }, .{ .emit_null_optional_fields = false });
    const ctx: mcp_http.RequestContext = .{
        .protocol_version = mcp_http.MODERN_PROTOCOL_VERSION,
        .client_name = "remote-hosts-it",
        .owner = "remote-hosts-it",
        .caller_token = caller_tok,
    };
    const reply = (try cli_main.handleMcpHttpRequest(arena, io, body, ctx)) orelse return error.McpNoReply;
    const outer = try std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{});
    if (jsonObjField(outer, "error")) |rpc_err| {
        return .{ .is_error = true, .payload = rpc_err, .raw_text = reply };
    }
    const res = jsonObjField(outer, "result") orelse return error.McpMissingResult;
    var is_err = jsonBool(jsonObjField(res, "isError")) orelse false;
    const content = jsonObjField(res, "content") orelse return error.McpMissingContent;
    if (content != .array or content.array.items.len == 0) return error.McpEmptyContent;
    const text = jsonStr(jsonObjField(content.array.items[0], "text")) orelse return error.McpMissingText;
    const parsed_text = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch std.json.Value{ .string = text };
    if (jsonObjField(parsed_text, "error") != null) is_err = true;
    if (jsonBool(jsonObjField(parsed_text, "ok"))) |ok_v| if (!ok_v) {
        is_err = true;
    };
    const payload = if (!is_err) (jsonObjField(parsed_text, "result") orelse parsed_text) else parsed_text;
    return .{ .is_error = is_err, .payload = payload, .raw_text = text };
}

/// A turn of the companion's own on A, open until `releaseCompanion`.
/// Its agent carries no key, so her caller token counts while it runs.
fn holdCompanionAtWork(io: std.Io, client: *headless.Client, thread_id: []const u8, turn_id: []const u8) !void {
    return holdCompanionAtWorkWith(io, client, thread_id, turn_id, "full_access");
}

fn holdCompanionAtWorkWith(io: std.Io, client: *headless.Client, thread_id: []const u8, turn_id: []const u8, access_mode: []const u8) !void {
    var started = try client.call("chat.turn.start", .{ .turn_id = turn_id, .workspace_id = "verde-companions", .local_thread_id = thread_id, .project_path = "/tmp", .thread_title = "Juniper", .provider = "opencode", .harness = "local_cli", .prompt = "orchestration approval", .access_mode = access_mode });
    if (!started.response.isOk()) return error.CompanionTurnNotStarted;
    const deadline = platform_runtime.unixTimestampMs() + 10_000;
    while (true) {
        const tail = try client.call("chat.turn.tail", .{ .turn_id = turn_id });
        if (tail.response.isOk()) if (std.mem.eql(u8, jsonStr(jsonObjField(tail.response.result, "status")) orelse "", "waiting_approval")) return;
        if (platform_runtime.unixTimestampMs() >= deadline) return error.CompanionTurnNotPaused;
        try io.sleep(.fromMilliseconds(15), .awake);
    }
}

fn releaseCompanion(io: std.Io, client: *headless.Client, turn_id: []const u8) !void {
    const answered = try client.call("chat.turn.approve", .{ .turn_id = turn_id, .call_id = "orch-approval", .decision = "approve" });
    if (!answered.response.isOk()) return error.CompanionTurnNotReleased;
    try waitTurnTerminalOnClient(io, client, turn_id);
}

/// Waits until the companion has no turn and no news on the way that would
/// start one: while she is at work her token alone is proof. News first, since
/// it counts as delivered only once its turn is on record.
fn waitCompanionIdle(io: std.Io, conn_a: zqlite.Conn, thread_id: []const u8) !void {
    const deadline = platform_runtime.unixTimestampMs() + 10_000;
    for ([_][]const u8{
        "select count(*) from remote_deliveries d join remote_links l on l.link_id=d.link_id where l.parent_workspace_id='verde-companions' and l.parent_thread_id=? and l.delivery_enabled=1 and d.delivered<>1",
        "select count(*) from chat_turns where workspace_id='verde-companions' and local_thread_id=? and status in ('accepted','running','waiting_approval')",
    }) |query| while (true) {
        var row = (try conn_a.row(query, .{thread_id})).?;
        const count = row.int(0);
        row.deinit();
        if (count == 0) break;
        if (platform_runtime.unixTimestampMs() >= deadline) return error.CompanionNeverIdle;
        try io.sleep(.fromMilliseconds(15), .awake);
    };
}

/// The JSON-RPC reply to a `tasks/cancel`, which is not a tool call.
fn callTaskCancel(arena: std.mem.Allocator, io: std.Io, task_id: []const u8, caller_tok: ?[]const u8) !std.json.Value {
    const body = try std.json.Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = 1,
        .method = "tasks/cancel",
        .params = .{
            .taskId = task_id,
            ._meta = .{
                .@"io.modelcontextprotocol/protocolVersion" = mcp_http.MODERN_PROTOCOL_VERSION,
                .@"io.modelcontextprotocol/clientCapabilities" = .{ .extensions = .{ .@"io.modelcontextprotocol/tasks" = .{} } },
            },
        },
    }, .{});
    const reply = (try cli_main.handleMcpHttpRequest(arena, io, body, .{
        .protocol_version = mcp_http.MODERN_PROTOCOL_VERSION,
        .client_name = "remote-hosts-it",
        .owner = "remote-hosts-it",
        .caller_token = caller_tok,
    })) orelse return error.McpNoReply;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{});
}

/// The level B saved with a chat; null when it has none, which is full access.
fn savedAccessOnB(conn_b: zqlite.Conn, opened: McpCallResult) !?i64 {
    const id = jsonStr(jsonObjField(opened.payload, "local_thread_id")) orelse return error.NoThreadId;
    var row = (try conn_b.row("select access_mode from threads where local_thread_id=?", .{id})) orelse return error.NoThreadOnB;
    defer row.deinit();
    return row.nullableInt(0);
}

fn chatCountOnB(conn_b: zqlite.Conn) !i64 {
    var row = (try conn_b.row("select count(*) from threads", .{})) orelse return error.NoCount;
    defer row.deinit();
    return row.int(0);
}

fn errorCodeOf(res: McpCallResult) ?[]const u8 {
    if (jsonStr(jsonObjField(res.payload, "code"))) |c| return c;
    if (jsonObjField(res.payload, "error")) |e| {
        if (jsonStr(jsonObjField(e, "code"))) |c| return c;
    }
    return null;
}

const PairedDeviceCreds = struct {
    device_id: []const u8,
    device_credential: []const u8,
};

fn pairDeviceOnB(
    arena: std.mem.Allocator,
    client_b: *headless.Client,
    label: []const u8,
    preset: ?access_protocol.PairingPreset,
) !PairedDeviceCreds {
    var created = try client_b.call(access_protocol.METHOD_DAEMON_PAIRING_GRANT_CREATE, access_protocol.PairingGrantCreateRequest{
        .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
        .label = label,
        .preset = preset,
    });
    if (!created.response.isOk()) return error.PairCreateFailed;
    const grant_id = try arena.dupe(u8, jsonStr(jsonObjField(created.response.result, "grant_id")).?);
    const pairing_token = try arena.dupe(u8, jsonStr(jsonObjField(created.response.result, "pairing_token")).?);

    var exchanged = try client_b.call(access_protocol.METHOD_DAEMON_PAIRING_EXCHANGE, .{
        .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
        .grant_id = grant_id,
        .pairing_token = pairing_token,
        .device_label = label,
    });
    if (!exchanged.response.isOk()) return error.PairExchangeFailed;
    const device_id = try arena.dupe(u8, jsonStr(jsonObjField(exchanged.response.result, "device_id")).?);
    const device_credential = try arena.dupe(u8, jsonStr(jsonObjField(exchanged.response.result, "device_credential")).?);
    return .{ .device_id = device_id, .device_credential = device_credential };
}

fn savePairedProfile(
    allocator: std.mem.Allocator,
    io: std.Io,
    profiles_path: []const u8,
    label: []const u8,
    device_id: []const u8,
    runtime_id: []const u8,
    instance_id: []const u8,
) ![]u8 {
    var p = try profile.Profile.createPairedDirect(allocator, io, label, "https://lightning.test", null);
    defer p.deinit(allocator);
    const cred_ref = try std.fmt.allocPrint(allocator, "verde-runtime/{s}/device", .{device_id});
    defer allocator.free(cred_ref);
    try p.setPairedDevice(allocator, device_id, cred_ref);
    try p.setExpectedIdentity(allocator, runtime_id, instance_id);
    p.desired_enabled = true;
    const id = try allocator.dupe(u8, p.id);
    errdefer allocator.free(id);
    try profile_store.saveAtPath(allocator, io, profiles_path, &.{p});
    return id;
}

fn waitTurnTerminalOnClient(io: std.Io, client: *headless.Client, turn_id: []const u8) !void {
    const deadline = platform_runtime.unixTimestampMs() + 10_000;
    while (true) {
        var tail = try client.call("chat.turn.tail", .{ .turn_id = turn_id });
        if (tail.response.isOk()) {
            const st = jsonStr(jsonObjField(tail.response.result, "status")) orelse "";
            if (std.mem.eql(u8, st, "completed") or std.mem.eql(u8, st, "failed") or std.mem.eql(u8, st, "aborted")) return;
        }
        if (platform_runtime.unixTimestampMs() >= deadline) return error.WaitTurnTerminalTimeout;
        try io.sleep(.fromMilliseconds(15), .awake);
    }
}

fn waitRemoteTaskState(
    io: std.Io,
    daemon_a: *sessionizer.Daemon,
    conn_a: zqlite.Conn,
    turn_id: []const u8,
    wanted_state: []const u8,
) !void {
    const deadline = platform_runtime.unixTimestampMs() + 10_000;
    while (true) {
        _ = sessionizer.runRemoteWatcherTick(daemon_a, true) catch 0;
        var row = try conn_a.row("select state from remote_tasks where turn_id=?", .{turn_id});
        if (row) |*r| {
            const st = r.text(0);
            const matched = std.mem.eql(u8, st, wanted_state);
            r.deinit();
            if (matched) return;
        }
        if (platform_runtime.unixTimestampMs() >= deadline) {
            std.debug.print("timeout waiting for remote_tasks turn_id={s} state={s}\n", .{ turn_id, wanted_state });
            return error.WaitRemoteTaskStateTimeout;
        }
        try io.sleep(.fromMilliseconds(20), .awake);
    }
}

fn waitDeliveryCount(io: std.Io, conn_a: zqlite.Conn, task_id: []const u8, status: []const u8, expected: i64) !void {
    const deadline = platform_runtime.unixTimestampMs() + 10_000;
    while (true) {
        var row = (try conn_a.row("select count(*) from remote_deliveries where task_id=? and status=? and delivered=1", .{ task_id, status })).?;
        const count = row.int(0);
        row.deinit();
        if (count == expected) return;
        if (platform_runtime.unixTimestampMs() >= deadline) {
            std.debug.print("timeout waiting for delivery task={s} status={s} got={d} want={d}\n", .{ task_id, status, count, expected });
            return error.WaitDeliveryCountTimeout;
        }
        try io.sleep(.fromMilliseconds(20), .awake);
    }
}

/// The desktop's own side of a paired machine: its connection, its roster and
/// the messages its companion panel sends.
const DesktopClient = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    service: RuntimeService,
    sync: RemoteCompanionSync = .{},
    roster: companion_roster = .{},
    last_turn_id: companion_roster.Text(64) = .{},

    fn create(allocator: std.mem.Allocator, io: std.Io, profiles_path: []const u8, bridge: *GatewayBridge, device: PairedDeviceCreds, runtime_id: []const u8, instance_id: []const u8) !*DesktopClient {
        const profile_id = try savePairedProfile(allocator, io, profiles_path, "lightning", device.device_id, runtime_id, instance_id);
        defer allocator.free(profile_id);
        const self = try allocator.create(DesktopClient);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .service = try RuntimeService.init(allocator, io, profiles_path, bridge.dependencies()) };
        errdefer self.service.deinit();
        try self.service.runtime_manager.hydrateDeviceCredential(profile_id, device.device_credential);
        try self.service.enable(profile_id, @intCast(std.Io.Clock.awake.now(io).toMilliseconds()));
        return self;
    }

    fn destroy(self: *DesktopClient) void {
        self.sync.deinit(self.allocator);
        self.service.deinit();
        self.allocator.destroy(self);
    }

    fn poll(self: *DesktopClient) !void {
        try self.service.poll(@intCast(std.Io.Clock.awake.now(self.io).toMilliseconds()));
        _ = self.sync.poll(self.allocator, &self.service, &self.roster, platform_runtime.unixTimestampMs());
    }

    fn companion(self: *DesktopClient, id: []const u8) !*const companion_roster.Companion {
        const deadline = platform_runtime.unixTimestampMs() + 10_000;
        while (platform_runtime.unixTimestampMs() < deadline) {
            try self.poll();
            for (self.roster.items()) |*entry| if (entry.is_remote and entry.host_online and entry.id.eql(id)) return entry;
            try self.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.DesktopCompanionNotListed;
    }

    /// Types `text`, presses Enter and waits until the message is settled.
    /// Returns why it was not sent, or null.
    fn send(self: *DesktopClient, id: []const u8, text: []const u8) !?[]const u8 {
        const outbox = &self.sync.outbox;
        {
            const entry = try self.companion(id);
            try outbox.setDraft(self.allocator, entry, text);
            if (!try self.sync.sendRemotePrompt(self.allocator, entry, text, text, platform_runtime.unixTimestampMs())) return error.DesktopDidNotSend;
            self.last_turn_id = outbox.messages.items[0].turn_id;
        }
        const deadline = platform_runtime.unixTimestampMs() + 40_000;
        while (platform_runtime.unixTimestampMs() < deadline) {
            try self.poll();
            for (self.roster.items()) |*entry| {
                if (entry.is_remote and entry.id.eql(id) and !outbox.isSending(entry)) return outbox.failure(entry);
            }
            try self.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.DesktopStillSending;
    }

    /// Renames or deletes, and waits for the answer. Returns why it was
    /// refused, or null once the desktop shows B's companions again.
    fn change(self: *DesktopClient, id: []const u8, kind: remote_companion_change.Kind, name: []const u8) !?[]const u8 {
        if (!self.sync.change.begin(try self.companion(id), kind, name, true, platform_runtime.unixTimestampMs())) return error.DesktopDidNotChange;
        const deadline = platform_runtime.unixTimestampMs() + 40_000;
        while (platform_runtime.unixTimestampMs() < deadline) {
            try self.poll();
            if (self.sync.change.pending == null) return if (self.sync.change.takeFailure()) |failure| failure.text else null;
            try self.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.DesktopStillChanging;
    }

    fn draft(self: *DesktopClient, id: []const u8) ![]const u8 {
        return self.sync.outbox.draft(try self.companion(id));
    }

    fn profileId(self: *DesktopClient) ![]const u8 {
        const deadline = platform_runtime.unixTimestampMs() + 10_000;
        while (platform_runtime.unixTimestampMs() < deadline) {
            try self.poll();
            if (self.sync.tracker_count > 0 and self.sync.trackers[0].was_ready) {
                return self.sync.trackers[0].profile_id.slice();
            }
            try self.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.DesktopProfileNotReady;
    }

    fn fetchCreateCatalog(self: *DesktopClient, profile_id: []const u8) !void {
        self.sync.fetchCreateCatalog(&self.service, profile_id);
        const deadline = platform_runtime.unixTimestampMs() + 15_000;
        while (platform_runtime.unixTimestampMs() < deadline) {
            try self.poll();
            if (!self.sync.create_catalog.loading) return;
            try self.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.DesktopCreateCatalogTimeout;
    }

    fn createCompanion(
        self: *DesktopClient,
        profile_id: []const u8,
        req: RemoteCompanionSync.RemoteCreateRequest,
    ) !RemoteCompanionSync.RemoteCreateOutcome {
        if (!self.sync.beginCreateCompanion(&self.service, profile_id, req)) return error.DesktopCreateNotStarted;
        const deadline = platform_runtime.unixTimestampMs() + 20_000;
        while (platform_runtime.unixTimestampMs() < deadline) {
            try self.poll();
            if (self.sync.takeCreateOutcome()) |outcome| return outcome;
            try self.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.DesktopCreateTimeout;
    }
};

/// How often B's transcript has this text as a person's message.
fn sentOnB(conn_b: zqlite.Conn, thread_id: []const u8, text: []const u8) !i64 {
    var row = (try conn_b.row("select count(*) from messages m join threads t on t.id=m.thread_id where t.local_thread_id=? and m.role=0 and m.body=?", .{ thread_id, text })).?;
    defer row.deinit();
    return row.int(0);
}

fn companionCountByName(conn: zqlite.Conn, name: []const u8) !i64 {
    var row = (try conn.row("select count(*) from companions where name=?", .{name})).?;
    defer row.deinit();
    return row.int(0);
}

const RouterConfigureCtx = struct {
    profiles_path: []const u8,
    bridge: *GatewayBridge,
    clock: *TestClock,
    hydrate_profile_id: ?[]const u8 = null,
    hydrate_credential: ?[]const u8 = null,

    fn configure(raw: *anyopaque, daemon: *sessionizer.Daemon) !void {
        const self: *RouterConfigureCtx = @ptrCast(@alignCast(raw));
        try daemon.remote_hosts.configureForTest(.{
            .profile_path = self.profiles_path,
            .dependencies = self.bridge.dependencies(),
            .clock_ctx = self.clock,
            .clock_fn = TestClock.now,
            .busy_retry_budget_ms = 2_000,
            .initial_connect_wait_ms = 2_000,
            .rpc_timeout_ms = 10_000,
        });
        if (self.hydrate_profile_id) |pid| {
            if (self.hydrate_credential) |cred| {
                try daemon.remote_hosts.hydrateDeviceCredential(pid, cred);
            }
        }
    }
};

// ---- Main scenario entry point --------------------------------------------------

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const EnvOverride = struct {
    name: [:0]const u8,
    saved: ?[:0]u8 = null,

    fn set(allocator: std.mem.Allocator, name: [:0]const u8, value: []const u8) !EnvOverride {
        const saved: ?[:0]u8 = if (std.c.getenv(name.ptr)) |p| try allocator.dupeSentinel(u8, std.mem.span(p), 0) else null;
        errdefer if (saved) |s| allocator.free(s);
        const val_z = try allocator.dupeSentinel(u8, value, 0);
        defer allocator.free(val_z);
        if (setenv(name.ptr, val_z.ptr, 1) != 0) return error.SetEnvFailed;
        return .{ .name = name, .saved = saved };
    }

    fn restore(self: EnvOverride, allocator: std.mem.Allocator) void {
        if (self.saved) |s| {
            _ = setenv(self.name.ptr, s.ptr, 1);
            allocator.free(s);
        } else {
            _ = unsetenv(self.name.ptr);
        }
    }
};

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: []const u8,
    installEndpointFn: *const fn (std.mem.Allocator, []const u8) anyerror!void,
) !void {
    if (setenv(sessionizer.SESSION_DAEMON_CHAT_STUB_ENV_NAME, "1", 1) != 0) return error.SetEnvFailed;
    defer _ = unsetenv(sessionizer.SESSION_DAEMON_CHAT_STUB_ENV_NAME);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Isolate HOME, XDG folders, and PATH before any daemon thread starts so
    // providers.status / provider.models.list never touch a real OpenCode,
    // sign-in state, or user CLI on the host machine.
    const test_home = try std.fs.path.join(arena, &.{ root_dir, "test-home" });
    const xdg_state = try std.fs.path.join(arena, &.{ root_dir, "xdg-state" });
    const xdg_config = try std.fs.path.join(arena, &.{ root_dir, "xdg-config" });
    const xdg_cache = try std.fs.path.join(arena, &.{ root_dir, "xdg-cache" });
    const xdg_data = try std.fs.path.join(arena, &.{ root_dir, "xdg-data" });
    const fake_bin = try std.fs.path.join(arena, &.{ root_dir, "fake-bin" });
    for ([_][]const u8{ test_home, xdg_state, xdg_config, xdg_cache, xdg_data, fake_bin }) |dir| {
        try std.Io.Dir.cwd().createDirPath(io, dir);
    }
    const fake_codex = try std.fs.path.join(arena, &.{ fake_bin, "codex" });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = fake_codex,
        .data = "#!/bin/sh\necho codex 0.0.1\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    const env_home = try EnvOverride.set(allocator, "HOME", test_home);
    defer env_home.restore(allocator);
    const env_state = try EnvOverride.set(allocator, "XDG_STATE_HOME", xdg_state);
    defer env_state.restore(allocator);
    const env_config = try EnvOverride.set(allocator, "XDG_CONFIG_HOME", xdg_config);
    defer env_config.restore(allocator);
    const env_cache = try EnvOverride.set(allocator, "XDG_CACHE_HOME", xdg_cache);
    defer env_cache.restore(allocator);
    const env_data = try EnvOverride.set(allocator, "XDG_DATA_HOME", xdg_data);
    defer env_data.restore(allocator);
    const env_path = try EnvOverride.set(allocator, "PATH", fake_bin);
    defer env_path.restore(allocator);

    const pref_a = try std.fs.path.join(arena, &.{ root_dir, "daemon-a" });
    const pref_b = try std.fs.path.join(arena, &.{ root_dir, "daemon-b" });
    const profiles_path = try std.fs.path.join(arena, &.{ root_dir, "runtime_profiles.json" });
    try std.Io.Dir.cwd().createDirPath(io, pref_a);
    try std.Io.Dir.cwd().createDirPath(io, pref_b);
    try profile_store.saveAtPath(allocator, io, profiles_path, &.{});

    // Point `cli_main.handleMcpHttpRequest` at Daemon A's isolated socket.
    try installEndpointFn(allocator, pref_a);

    var clock = TestClock.init(1_000_000);
    var bridge = try GatewayBridge.init(allocator, io, pref_b);
    defer bridge.deinit();

    // Start isolated Daemon B first.
    var runner_b = try DaemonRunner.start(allocator, pref_b, null, null);
    defer runner_b.stopAndDestroy();

    // Start isolated Daemon A with hermetic router config (zero profiles initially!).
    var cfg_ctx: RouterConfigureCtx = .{
        .profiles_path = profiles_path,
        .bridge = &bridge,
        .clock = &clock,
    };
    var runner_a = try DaemonRunner.start(allocator, pref_a, &cfg_ctx, RouterConfigureCtx.configure);
    var active_runner_a: ?*DaemonRunner = runner_a;
    defer if (active_runner_a) |r| r.stopAndDestroy();

    const endpoint_a = try sessionizer.defaultSocketPath(arena, pref_a);
    const endpoint_b = try sessionizer.defaultSocketPath(arena, pref_b);
    var transport_a: DirectEndpointTransport = .{ .allocator = arena, .endpoint = endpoint_a };
    var client_a = transport_a.client();
    var transport_b: DirectEndpointTransport = .{ .allocator = arena, .endpoint = endpoint_b };
    var client_b = transport_b.client();

    // Get B's runtime identity and seed B's workspace + repo binding + readable thread.
    var status_b = try client_b.call("core.status", EMPTY_OBJ);
    if (!status_b.response.isOk()) return error.RemoteItStatusB;
    const b_status = try client_b.decodeStatus(&status_b);
    const b_runtime_id = try arena.dupe(u8, b_status.runtime_id);
    const b_instance_id = try arena.dupe(u8, b_status.instance_id);

    var reg_b = try client_b.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    const cid_b = (try client_b.decodeClientRegister(&reg_b)).client_id;
    _ = try client_b.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
        .mutation = .{ .request_key = "it-ws-b", .client_id = cid_b },
        .workspace = .{ .workspace_id = "ws-b", .label = "Remote Project", .path = pref_b },
    });
    _ = try client_b.call(headless.store.METHOD_WORKSPACE_REPOSITORY_UPSERT, headless.store.WorkspaceRepositoryUpsertRequest{
        .mutation = .{ .request_key = "it-repo-b", .client_id = cid_b },
        .workspace_id = "ws-b",
        .repository = .{ .repository_id = "primary", .label = "Primary" },
    });
    _ = try client_b.call(headless.store.METHOD_WORKSPACE_REPOSITORY_BINDING_UPSERT, headless.store.WorkspaceRepositoryBindingUpsertRequest{
        .mutation = .{ .request_key = "it-bind-b", .client_id = cid_b },
        .workspace_id = "ws-b",
        .repository_id = "primary",
        .binding = .{ .runtime_id = b_runtime_id, .root_path = pref_b },
    });
    _ = try client_b.call(headless.store.METHOD_CHAT_THREAD_UPSERT, headless.store.ThreadUpsertRequest{
        .mutation = .{ .request_key = "it-thr-b-read", .client_id = cid_b },
        .workspace_id = "ws-b",
        .thread = .{ .local_thread_id = "thread-b-read", .title = "Remote History Thread", .provider = "codex", .harness = "local_cli" },
    });
    _ = try client_b.call(headless.store.METHOD_CHAT_MESSAGE_APPEND, headless.store.MessageAppendRequest{
        .mutation = .{ .request_key = "it-msg-b-read", .client_id = cid_b },
        .workspace_id = "ws-b",
        .thread_id = "thread-b-read",
        .message = .{ .message_id = "msg-b-1", .role = "assistant", .author = "Codex", .body = "Remote B transcript sentinel" },
    });

    // Seed Daemon A with a local workspace having the SAME workspace_id `ws-b` (for T15!),
    // a plain non-companion thread (for T17c!), and a real companion Juniper!
    var reg_a = try client_a.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    const cid_a = (try client_a.decodeClientRegister(&reg_a)).client_id;
    _ = try client_a.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
        .mutation = .{ .request_key = "it-ws-a-shadow", .client_id = cid_a },
        .workspace = .{ .workspace_id = "ws-b", .label = "Local Shadow Workspace", .path = pref_a },
    });
    _ = try client_a.call(headless.store.METHOD_CHAT_THREAD_UPSERT, headless.store.ThreadUpsertRequest{
        .mutation = .{ .request_key = "it-thr-a-plain", .client_id = cid_a },
        .workspace_id = "ws-b",
        .thread = .{ .local_thread_id = "plain-thread", .title = "Plain Local Chat", .provider = "codex", .harness = "local_cli" },
    });
    var cmp_created = try client_a.call("companion.create", .{
        .name = "Juniper",
        .provider = "codex",
        .model = "gpt-5",
    });
    if (!cmp_created.response.isOk()) return error.RemoteItCompanionCreate;
    const cmp_obj = jsonObjField(cmp_created.response.result, "companion").?;
    const cmp_id = try arena.dupe(u8, jsonStr(jsonObjField(cmp_obj, "id")).?);
    const cmp_thread = try arena.dupe(u8, jsonStr(jsonObjField(cmp_obj, "thread_id")).?);
    // Wait for Juniper's onboarding kickoff turn to finish so her thread is idle.
    try waitTurnTerminalOnClient(io, &client_a, try std.fmt.allocPrint(arena, "onboard:{s}", .{cmp_id}));

    const cmp_token = try caller_token.mintAlloc(arena, "verde-companions", cmp_thread);
    const plain_token = try caller_token.mintAlloc(arena, "ws-b", "plain-thread");

    // Open direct read-only SQLite handles for assertions on A and B.
    const db_a_path = try std.fs.path.joinZ(arena, &.{ pref_a, "state.sqlite" });
    const db_b_path = try std.fs.path.joinZ(arena, &.{ pref_b, "state.sqlite" });
    const conn_a = try zqlite.open(db_a_path, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
    defer conn_a.close();
    const conn_b = try zqlite.open(db_b_path, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
    defer conn_b.close();

    // =========================================================================
    // T13a: Zero paired hosts -> list_hosts local-only, 0 service inits / keyring touches
    // =========================================================================
    {
        const local_ws = try callMcpTool(arena, io, "list_workspaces", EMPTY_OBJ, null);
        if (local_ws.is_error) return error.T13LocalWsFailed;
        if (runner_a.daemon().remote_hosts.service_init_count.load(.acquire) != 0) return error.T13UnexpectedServiceInit;

        const empty_hosts = try callMcpTool(arena, io, "list_hosts", EMPTY_OBJ, cmp_token);
        if (empty_hosts.is_error) return error.T13ListHostsFailed;
        const hosts_arr = jsonObjField(empty_hosts.payload, "hosts").?.array.items;
        if (hosts_arr.len != 1 or !(jsonBool(jsonObjField(hosts_arr[0], "local")) orelse false)) return error.T13ExpectedLocalOnly;
        std.debug.print("remote_hosts_it: PASS T13a (zero paired hosts lazy start)\n", .{});
    }

    // =========================================================================
    // Pair A to B (Full default!) & T1: Discovery
    // =========================================================================
    const full_creds = try pairDeviceOnB(arena, &client_b, "Origin A Full", null);
    const profile_id = try savePairedProfile(allocator, io, profiles_path, "lightning", full_creds.device_id, b_runtime_id, b_instance_id);
    defer allocator.free(profile_id);
    cfg_ctx.hydrate_profile_id = profile_id;
    cfg_ctx.hydrate_credential = full_creds.device_credential;
    try runner_a.daemon().remote_hosts.hydrateDeviceCredential(profile_id, full_creds.device_credential);
    try runner_a.daemon().remote_hosts.reloadProfiles(.foreground);
    try runner_a.daemon().remote_hosts.reloadProfiles(.background);

    {
        const hosts_res = try callMcpTool(arena, io, "list_hosts", EMPTY_OBJ, cmp_token);
        if (hosts_res.is_error) return error.T1ListHostsFailed;
        // Never leak credentials or tokens in list_hosts output.
        if (std.mem.indexOf(u8, hosts_res.raw_text, full_creds.device_credential) != null) return error.T1CredentialLeaked;
        const hosts_arr = jsonObjField(hosts_res.payload, "hosts").?.array.items;
        if (hosts_arr.len != 2) return error.T1ExpectedTwoHosts;
        const h = hosts_arr[1];
        if (!std.mem.eql(u8, jsonStr(jsonObjField(h, "runtime_id")).?, b_runtime_id)) return error.T1RuntimeIdMismatch;
        if (!std.mem.eql(u8, jsonStr(jsonObjField(h, "label")).?, "lightning")) return error.T1LabelMismatch;
        if (!(jsonBool(jsonObjField(h, "ready")) orelse false)) {
            std.debug.print("remote_hosts_it: T1HostNotReady payload={s}\n", .{hosts_res.raw_text});
            return error.T1HostNotReady;
        }
        if (jsonObjField(h, "usable_tools").?.array.items.len != 13) {
            std.debug.print("remote_hosts_it: T1UsableToolsCount payload={s}\n", .{hosts_res.raw_text});
            return error.T1UsableToolsCount;
        }
        std.debug.print("remote_hosts_it: PASS T1 (discovery)\n", .{});
    }

    // =========================================================================
    // T17: Companion-only enforcement (all 4 refused caller shapes + 0 RPCs to B)
    // =========================================================================
    {
        const rpcs_before = bridge.rpc_to_b_count.load(.acquire);
        // (a) No caller token
        const no_tok = try callMcpTool(arena, io, "list_workspaces", .{ .host = "lightning" }, null);
        if (!no_tok.is_error or !std.mem.eql(u8, errorCodeOf(no_tok) orelse "", "companion_caller_required")) return error.T17NoTokenNotRefused;
        const no_tok_hosts = try callMcpTool(arena, io, "list_hosts", EMPTY_OBJ, null);
        if (no_tok_hosts.is_error or jsonObjField(no_tok_hosts.payload, "hosts").?.array.items.len != 1) return error.T17NoTokenSawRemoteHost;

        // (b) Forged / foreign token
        const forged = try callMcpTool(arena, io, "list_workspaces", .{ .host = "lightning" }, "vct1.Zm9v.YmFy.00000000000000000000000000000000");
        if (!forged.is_error or !std.mem.eql(u8, errorCodeOf(forged) orelse "", "companion_caller_required")) return error.T17ForgedNotRefused;

        // (c) Valid token for non-companion thread
        const non_cmp = try callMcpTool(arena, io, "open_chat", .{ .host = "lightning", .workspace_id = "ws-b", .provider = "codex" }, plain_token);
        if (!non_cmp.is_error or !std.mem.eql(u8, errorCodeOf(non_cmp) orelse "", "companion_caller_required")) return error.T17NonCompanionNotRefused;

        // (d) Bare parent_thread_id naming companion thread (no token)
        const bare_parent = try callMcpTool(arena, io, "open_chat", .{ .host = "lightning", .workspace_id = "ws-b", .provider = "codex", .parent_thread_id = cmp_thread }, null);
        if (!bare_parent.is_error or !std.mem.eql(u8, errorCodeOf(bare_parent) orelse "", "companion_caller_required")) return error.T17BareParentNotRefused;

        // Assert ZERO RPCs reached B and ZERO remote_tasks rows written.
        if (bridge.rpc_to_b_count.load(.acquire) != rpcs_before) return error.T17RpcReachedB;
        var rt_cnt = (try conn_a.row("select count(*) from remote_tasks", .{})).?;
        const rt_n = rt_cnt.int(0);
        rt_cnt.deinit();
        if (rt_n != 0) return error.T17RemoteTasksWritten;

        // Direct chat.turn.approve for a turn_id NOT in remote_tasks must NOT forward to B.
        var bad_approve = try client_a.call("chat.turn.approve", .{ .turn_id = "not-a-remote-turn", .call_id = "c1", .decision = "approve" });
        if (bad_approve.response.isOk()) return error.T17NonRemoteApproveSucceeded;
        if (bridge.rpc_to_b_count.load(.acquire) != rpcs_before) return error.T17NonRemoteApproveReachedB;

        std.debug.print("remote_hosts_it: PASS T17 (companion-only gate)\n", .{});
    }

    // =========================================================================
    // T2: Remote reads match direct queries to B and carry host.runtime_id
    // =========================================================================
    {
        const ws_res = try callMcpTool(arena, io, "list_workspaces", .{ .host = "lightning" }, cmp_token);
        if (ws_res.is_error) return error.T2ListWorkspacesFailed;
        if (!std.mem.eql(u8, jsonStr(jsonObjField(jsonObjField(ws_res.payload, "host"), "runtime_id")).?, b_runtime_id)) return error.T2WsMissingHostTag;
        if (std.mem.indexOf(u8, ws_res.raw_text, "Remote Project") == null) return error.T2WsMissingRemoteProject;
        if (std.mem.indexOf(u8, ws_res.raw_text, "Local Shadow Workspace") != null) return error.T2WsReturnedLocal;

        const thr_res = try callMcpTool(arena, io, "list_chat_threads", .{ .host = b_runtime_id, .workspace_id = "ws-b" }, cmp_token);
        if (thr_res.is_error) return error.T2ListThreadsFailed;
        if (!std.mem.eql(u8, jsonStr(jsonObjField(jsonObjField(thr_res.payload, "host"), "runtime_id")).?, b_runtime_id)) return error.T2ThreadsMissingHostTag;
        if (std.mem.indexOf(u8, thr_res.raw_text, "thread-b-read") == null) return error.T2ThreadsMissingRemoteThread;

        const read_res = try callMcpTool(arena, io, "read_chat_thread", .{ .host = "lightning", .workspace_id = "ws-b", .local_thread_id = "thread-b-read" }, cmp_token);
        if (read_res.is_error) return error.T2ReadThreadFailed;
        if (std.mem.indexOf(u8, read_res.raw_text, "Remote B transcript sentinel") == null) return error.T2ReadMissingContent;
        if (!std.mem.eql(u8, jsonStr(jsonObjField(jsonObjField(read_res.payload, "host"), "runtime_id")).?, b_runtime_id)) return error.T2ReadMissingHostTag;
        std.debug.print("remote_hosts_it: PASS T2 (remote reads)\n", .{});
    }

    // =========================================================================
    // T15: No local fallback (unknown host and offline B, even with same ws-b on A)
    // =========================================================================
    {
        const unk = try callMcpTool(arena, io, "list_chat_threads", .{ .host = "does-not-exist", .workspace_id = "ws-b" }, cmp_token);
        if (!unk.is_error or !std.mem.eql(u8, errorCodeOf(unk) orelse "", "unknown_host")) return error.T15UnknownHostFellBack;
        if (std.mem.indexOf(u8, unk.raw_text, "plain-thread") != null) return error.T15UnknownHostReturnedLocal;

        bridge.offline.store(true, .release);
        const off = try callMcpTool(arena, io, "list_chat_threads", .{ .host = "lightning", .workspace_id = "ws-b" }, cmp_token);
        bridge.offline.store(false, .release);
        clock.advance(60_000);
        if (!off.is_error or !std.mem.eql(u8, errorCodeOf(off) orelse "", "host_offline")) return error.T15OfflineFellBack;
        if (std.mem.indexOf(u8, off.raw_text, "plain-thread") != null) return error.T15OfflineReturnedLocal;
        std.debug.print("remote_hosts_it: PASS T15 (no local fallback)\n", .{});
    }

    // =========================================================================
    // T3: Delegation completes + Crew + T14 Audit & destination attribution
    // =========================================================================
    const remote_thread_t3 = blk: {
        const opened = try callMcpTool(arena, io, "open_chat", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .provider = "codex",
            .parent_thread_id = cmp_thread,
        }, cmp_token);
        if (opened.is_error) {
            std.debug.print("remote_hosts_it: T3OpenChatFailed payload={s}\n", .{opened.raw_text});
            return error.T3OpenChatFailed;
        }
        if (!std.mem.eql(u8, jsonStr(jsonObjField(jsonObjField(opened.payload, "host"), "runtime_id")).?, b_runtime_id)) return error.T3OpenMissingHost;
        break :blk try arena.dupe(u8, jsonStr(jsonObjField(opened.payload, "local_thread_id")).?);
    };
    // Verify A did NOT create `remote_thread_t3` locally.
    {
        var check_local = try client_a.call(headless.store.METHOD_CHAT_THREAD_GET, .{ .workspace_id = "ws-b", .local_thread_id = remote_thread_t3 });
        if (check_local.response.isOk()) return error.T3CreatedLocallyOnA;
    }
    // Reject A-local project_path on remote send_chat_message.
    {
        const bad_path = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .prompt = "should fail",
            .project_path = "/tmp/local-a-path",
        }, cmp_token);
        if (!bad_path.is_error) return error.T3ProjectPathNotRejected;
    }
    const turn_t3_sent = "remote-it-t3-turn";
    const turn_t3 = try remote_hosts_store.derivedTurnId(arena, cmp_id, turn_t3_sent);
    {
        const sent = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = turn_t3_sent,
            .title = "Fix flaky test",
            .prompt = "hello remote delegation",
        }, cmp_token);
        if (sent.is_error) {
            std.debug.print("remote_hosts_it: T3SendFailed payload={s}\n", .{sent.raw_text});
            return error.T3SendFailed;
        }
        // The reply names the id B knows the turn by, never the one she picked.
        if (!std.mem.eql(u8, jsonStr(jsonObjField(sent.payload, "turn_id")) orelse "", turn_t3)) return error.T3TurnIdNotDerived;
        try waitTurnTerminalOnClient(io, &client_b, turn_t3);
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, turn_t3, "completed");
        try waitDeliveryCount(io, conn_a, turn_t3, "completed", 1);

        // Verify companion.crew.list on A shows remote row with runtime_id + host_label + done.
        var crew_resp = try client_a.call("companion.crew.list", EMPTY_OBJ);
        if (!crew_resp.response.isOk()) return error.T3CrewListFailed;
        const crew_items = jsonObjField(crew_resp.response.result, "crew").?.array.items;
        var found_crew = false;
        for (crew_items) |item| {
            if (std.mem.eql(u8, jsonStr(jsonObjField(item, "thread_id")) orelse "", remote_thread_t3)) {
                if (!std.mem.eql(u8, jsonStr(jsonObjField(item, "runtime_id")) orelse "", b_runtime_id)) return error.T3CrewRuntimeId;
                if (!std.mem.eql(u8, jsonStr(jsonObjField(item, "host_label")) orelse "", "lightning")) return error.T3CrewHostLabel;
                if (!std.mem.eql(u8, jsonStr(jsonObjField(item, "attention")) orelse "", "done")) return error.T3CrewNotDone;
                found_crew = true;
            }
        }
        if (!found_crew) return error.T3CrewRowMissing;

        // Verify parent companion thread received the delivery naming "lightning".
        var parent_msgs = try client_a.call(headless.store.METHOD_CHAT_MESSAGE_LIST, headless.store.MessageListRequest{
            .workspace_id = "verde-companions",
            .local_thread_id = cmp_thread,
            .limit = 50,
        });
        if (!parent_msgs.response.isOk()) return error.T3ParentThreadReadFailed;
        const parent_json = try std.json.Stringify.valueAlloc(arena, parent_msgs.response.result.?, .{});
        if (std.mem.indexOf(u8, parent_json, "on lightning completed") == null) return error.T3DeliveryMissingHostName;

        std.debug.print("remote_hosts_it: PASS T3 (delegation completes + Crew)\n", .{});
    }

    // =========================================================================
    // T14: Audit on A (allowed + denied, no secrets) & attribution on B (access.actor.v1)
    // =========================================================================
    {
        // A's companion activity log must contain allowed & denied `remote` entries without secrets.
        var act = try client_a.call("companion.activity.list", .{ .id = cmp_id, .limit = 100 });
        if (!act.response.isOk()) return error.T14ActivityListFailed;
        const act_json = try std.json.Stringify.valueAlloc(arena, act.response.result.?, .{});
        if (std.mem.indexOf(u8, act_json, "\"kind\":\"remote\"") == null) return error.T14NoRemoteAuditEntry;
        if (std.mem.indexOf(u8, act_json, "\"outcome\":\"ok\"") == null) return error.T14NoAllowedAudit;
        if (std.mem.indexOf(u8, act_json, "unknown_host") == null) return error.T14NoDeniedAudit;
        if (std.mem.indexOf(u8, act_json, full_creds.device_credential) != null) return error.T14CredentialInAudit;
        if (std.mem.indexOf(u8, act_json, cmp_token) != null) return error.T14TokenInAudit;

        // B's `message_senders` & `remote_message_actors` must carry Juniper display attribution & A's device_id.
        {
            var sender_row = (try conn_b.row(
                "select kind, name from message_senders where workspace_id='ws-b' and thread_id=? limit 1",
                .{remote_thread_t3},
            )) orelse return error.T14MissingMessageSenderOnB;
            defer sender_row.deinit();
            if (!std.mem.eql(u8, sender_row.text(0), "remote_companion")) return error.T14SenderKindMismatch;
            if (!std.mem.startsWith(u8, sender_row.text(1), "Juniper on ")) return error.T14SenderNameMismatch;
        }
        {
            var actor_row = (try conn_b.row(
                "select device_id, on_behalf_name from remote_message_actors where workspace_id='ws-b' and thread_id=? limit 1",
                .{remote_thread_t3},
            )) orelse return error.T14MissingRemoteActorOnB;
            defer actor_row.deinit();
            if (!std.mem.eql(u8, actor_row.text(0), full_creds.device_id)) return error.T14DeviceIdMismatch;
            if (!std.mem.eql(u8, actor_row.text(1), "Juniper")) return error.T14OnBehalfNameMismatch;
        }

        // Spoofed `_gateway_actor` from a paired caller is overwritten by the gateway with real device_id.
        const spoof_rpc = try std.json.Stringify.valueAlloc(arena, .{
            .jsonrpc = "2.0",
            .id = 99,
            .method = "chat.turn.start",
            .params = .{
                .turn_id = "t14-spoof-turn",
                .workspace_id = "ws-b",
                .repository_id = "primary",
                .local_thread_id = remote_thread_t3,
                .prompt = "spoof check",
                .thread_title = "Fix flaky test",
                .provider = "codex",
                .harness = "local_cli",
                ._gateway_actor = .{ .device_id = "spoofed-device-id" },
            },
        }, .{});
        var bearer_buf: [128]u8 = undefined;
        const bearer_b = try arena.dupe(u8, bridge.lastBearer(&bearer_buf));
        const spoof_resp = try GatewayBridge.rpcCall(&bridge, arena, .{ .direct_https = "https://lightning.test" }, bearer_b, spoof_rpc);
        _ = spoof_resp;
        try waitTurnTerminalOnClient(io, &client_b, "t14-spoof-turn");
        var spoof_row = (try conn_b.row("select device_id from remote_message_actors where turn_id='t14-spoof-turn'", .{})) orelse return error.T14SpoofActorMissing;
        defer spoof_row.deinit();
        if (!std.mem.eql(u8, spoof_row.text(0), full_creds.device_id)) return error.T14SpoofNotOverwritten;

        std.debug.print("remote_hosts_it: PASS T14 (audit + access.actor.v1)\n", .{});
    }

    // =========================================================================
    // T4: Approval via MCP `approve_chat_turn`, direct `chat.turn.approve`, and Deny
    // =========================================================================
    {
        // 4a: Approve via MCP `approve_chat_turn` (by turn_id alone!)
        const t4a_sent = "remote-it-t4a";
        const t4a = try remote_hosts_store.derivedTurnId(arena, cmp_id, t4a_sent);
        const s4a = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t4a_sent,
            .prompt = "orchestration approval",
        }, cmp_token);
        if (s4a.is_error) return error.T4aSendFailed;
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t4a, "waiting_approval");
        const cards_4a = try client_a.call("companion.needs_you.list", .{ .id = cmp_id });
        const cards_4a_json = try std.json.Stringify.valueAlloc(arena, cards_4a.response.result.?, .{});
        if (std.mem.indexOf(u8, cards_4a_json, "lightning") == null or std.mem.indexOf(u8, cards_4a_json, "orch-approval") == null) return error.T4aNeedsYouMissing;

        // Only the companion that sent the turn may answer it: not a chat with
        // no token, a plain chat, or another companion, by turn id or by host.
        // None of them reach B.
        {
            const approvals_before = bridge.approvals_to_b_count.load(.acquire);
            const other_token = try caller_token.mintAlloc(arena, "verde-companions", "companion-thread-not-this-one");
            for ([_]?[]const u8{ null, plain_token, other_token }) |token| {
                const refused = try callMcpTool(arena, io, "approve_chat_turn", .{ .turn_id = t4a, .call_id = "orch-approval", .decision = "approve" }, token);
                if (!refused.is_error or !std.mem.eql(u8, errorCodeOf(refused) orelse "", "access_denied")) return error.T4aWrongCallerNotRefused;
                const by_host = try callMcpTool(arena, io, "approve_chat_turn", .{ .host = "lightning", .turn_id = t4a, .call_id = "orch-approval", .decision = "approve" }, token);
                if (!by_host.is_error) return error.T4aWrongCallerByHostNotRefused;
            }
            if (bridge.approvals_to_b_count.load(.acquire) != approvals_before) return error.T4aRefusedApprovalReachedB;
        }
        // She may use the id she picked as well as the one she got back.
        // Her token proves nothing while she is not at work: it may be a copy.
        // It does during a turn of hers with an agent that carries no key.
        {
            try waitCompanionIdle(io, conn_a, cmp_thread);
            const approvals_before = bridge.approvals_to_b_count.load(.acquire);
            const idle = try callMcpTool(arena, io, "approve_chat_turn", .{ .turn_id = t4a, .call_id = "orch-approval", .decision = "approve" }, cmp_token);
            const idle_by_host = try callMcpTool(arena, io, "approve_chat_turn", .{ .host = "lightning", .turn_id = t4a, .call_id = "orch-approval", .decision = "approve" }, cmp_token);
            if (!idle.is_error or !idle_by_host.is_error) return error.T4aIdleTokenNotRefused;
            if (bridge.approvals_to_b_count.load(.acquire) != approvals_before) return error.T4aRefusedApprovalReachedB;
        }
        try holdCompanionAtWork(io, &client_a, cmp_thread, "juniper-works-1");
        // Even then a turn Verde has no task for is not hers.
        {
            const approvals_before = bridge.approvals_to_b_count.load(.acquire);
            const untracked = try callMcpTool(arena, io, "approve_chat_turn", .{ .host = "lightning", .turn_id = "turn-of-a-person-on-b", .call_id = "c1", .decision = "approve" }, cmp_token);
            if (!untracked.is_error or !std.mem.eql(u8, errorCodeOf(untracked) orelse "", "access_denied")) return error.T4aUntrackedTurnNotRefused;
            if (bridge.approvals_to_b_count.load(.acquire) != approvals_before) return error.T4aRefusedApprovalReachedB;
        }
        const appr_mcp = try callMcpTool(arena, io, "approve_chat_turn", .{
            .turn_id = t4a_sent,
            .call_id = "orch-approval",
            .decision = "approve",
        }, cmp_token);
        if (bridge.approvals_to_b_count.load(.acquire) == 0) return error.T4aApprovalCounterBroken;
        if (appr_mcp.is_error) return error.T4aApproveMcpFailed;
        if (!bridge.last_approval_by_agent.load(.acquire)) return error.T4aApprovalNotNamedAnAgents;
        try releaseCompanion(io, &client_a, "juniper-works-1");
        try waitTurnTerminalOnClient(io, &client_b, t4a);
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t4a, "completed");
        try waitDeliveryCount(io, conn_a, t4a, "completed", 1);

        // 4b: Approve via direct daemon RPC `chat.turn.approve` (non-MCP user answering needs-you card!)
        const t4b_sent = "remote-it-t4b";
        const t4b = try remote_hosts_store.derivedTurnId(arena, cmp_id, t4b_sent);
        const s4b = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t4b_sent,
            .prompt = "orchestration approval",
        }, cmp_token);
        if (s4b.is_error) return error.T4bSendFailed;
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t4b, "waiting_approval");
        var appr_rpc = try client_a.call("chat.turn.approve", .{ .turn_id = t4b, .call_id = "orch-approval", .decision = "approve" });
        if (!appr_rpc.response.isOk()) return error.T4bApproveRpcFailed;
        if (bridge.last_approval_by_agent.load(.acquire)) return error.T4bApprovalNotNamedAPersons;
        try waitTurnTerminalOnClient(io, &client_b, t4b);
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t4b, "completed");
        try waitDeliveryCount(io, conn_a, t4b, "completed", 1);

        // 4c: Deny works too
        const t4c_sent = "remote-it-t4c";
        const t4c = try remote_hosts_store.derivedTurnId(arena, cmp_id, t4c_sent);
        const s4c = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t4c_sent,
            .prompt = "orchestration approval",
        }, cmp_token);
        if (s4c.is_error) return error.T4cSendFailed;
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t4c, "waiting_approval");
        try holdCompanionAtWork(io, &client_a, cmp_thread, "juniper-works-2");
        const deny_mcp = try callMcpTool(arena, io, "approve_chat_turn", .{
            .turn_id = t4c,
            .call_id = "orch-approval",
            .decision = "deny",
        }, cmp_token);
        if (deny_mcp.is_error) return error.T4cDenyFailed;
        if (!bridge.last_approval_by_agent.load(.acquire)) return error.T4cDenyNotNamedAnAgents;
        try releaseCompanion(io, &client_a, "juniper-works-2");
        try waitTurnTerminalOnClient(io, &client_b, t4c);
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t4c, "completed");
        const tail_4c = try client_b.call("chat.turn.tail", .{ .turn_id = t4c });
        const tail_4c_json = try std.json.Stringify.valueAlloc(arena, tail_4c.response.result.?, .{});
        if (std.mem.indexOf(u8, tail_4c_json, "stub-denied") == null) return error.T4cDenyNotDeliveredToStub;

        // 4d: What a third computer passed on through A stays an agent's.
        const t4d_sent = "remote-it-t4d";
        const t4d = try remote_hosts_store.derivedTurnId(arena, cmp_id, t4d_sent);
        const s4d = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t4d_sent,
            .prompt = "orchestration approval",
        }, cmp_token);
        if (s4d.is_error) return error.T4dSendFailed;
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t4d, "waiting_approval");
        bridge.last_approval_by_agent.store(false, .release);
        var passed_on = try client_a.call("chat.turn.approve", .{ .turn_id = t4d, .call_id = "orch-approval", .decision = "approve", .answered_by = "agent" });
        if (!passed_on.response.isOk()) return error.T4dApproveFailed;
        if (!bridge.last_approval_by_agent.load(.acquire)) return error.T4dApprovalNotNamedAnAgents;
        try waitTurnTerminalOnClient(io, &client_b, t4d);
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t4d, "completed");

        std.debug.print("remote_hosts_it: PASS T4 (approval MCP + direct RPC + deny + passed on)\n", .{});
    }

    // =========================================================================
    // T4d: `tasks/cancel` is an agent's call: without her token it stops nothing on B
    // =========================================================================
    {
        const t4d_sent = "remote-it-t4d-cancel";
        const t4d = try remote_hosts_store.derivedTurnId(arena, cmp_id, t4d_sent);
        const sent = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t4d_sent,
            .prompt = "orchestration approval",
        }, cmp_token);
        if (sent.is_error) return error.T4dSendFailed;
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t4d, "waiting_approval");
        for ([_]?[]const u8{ null, plain_token }) |token| {
            const stop = try callMcpTool(arena, io, "stop_chat_turn", .{ .turn_id = t4d }, token);
            if (!stop.is_error) return error.T4dStopNotRefused;
            const canceled = try callTaskCancel(arena, io, t4d, token);
            if (jsonObjField(canceled, "error") == null) return error.T4dTaskCancelNotRefused;
        }
        const paused = try client_b.call("chat.turn.tail", .{ .turn_id = t4d });
        if (!std.mem.eql(u8, jsonStr(jsonObjField(paused.response.result, "status")) orelse "", "waiting_approval")) return error.T4dTurnOnBWasStopped;

        // The companion that sent it needs the proof an answer takes: without
        // a turn of her own her token is not enough, whichever way she asks.
        try waitCompanionIdle(io, conn_a, cmp_thread);
        const by_turn = try callMcpTool(arena, io, "stop_chat_turn", .{ .turn_id = t4d }, cmp_token);
        const by_host = try callMcpTool(arena, io, "stop_chat_turn", .{ .host = "lightning", .turn_id = t4d }, cmp_token);
        for ([_]McpCallResult{ by_turn, by_host }) |stop|
            if (!stop.is_error or !std.mem.eql(u8, errorCodeOf(stop) orelse "", "access_denied")) return error.T4dUnprovenStopNotRefused;
        if (jsonObjField(try callTaskCancel(arena, io, t4d, cmp_token), "error") == null) return error.T4dUnprovenTaskCancelNotRefused;
        // B judges a stop marked as an agent's itself, should A's news be old.
        const marked = try client_b.call("chat.turn.cancel", .{ .turn_id = t4d, .via_agent = true });
        if (marked.response.isOk()) return error.T4dMarkedStopNotRefusedOnB;
        const waiting = try client_b.call("chat.turn.tail", .{ .turn_id = t4d });
        if (!std.mem.eql(u8, jsonStr(jsonObjField(waiting.response.result, "status")) orelse "", "waiting_approval")) return error.T4dTurnOnBWasStopped;

        try holdCompanionAtWork(io, &client_a, cmp_thread, "juniper-works-stop");
        const own = try callTaskCancel(arena, io, t4d, cmp_token);
        if (jsonObjField(own, "error") != null) return error.T4dOwnTaskCancelRefused;
        try waitTurnTerminalOnClient(io, &client_b, t4d);
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t4d, "canceled");

        // The same by `host`; and while it only runs her token does, as ever.
        for ([_][]const u8{ "orchestration approval", "slow steer target" }, [_][]const u8{ "waiting_approval", "running" }, [_][]const u8{ "remote-it-t4d-host", "remote-it-t4d-running" }) |prompt, state, id| {
            const next = try callMcpTool(arena, io, "send_chat_message", .{ .host = "lightning", .workspace_id = "ws-b", .local_thread_id = remote_thread_t3, .parent_thread_id = cmp_thread, .turn_id = id, .prompt = prompt }, cmp_token);
            if (next.is_error) return error.T4dSendFailed;
            const turn_id = jsonStr(jsonObjField(next.payload, "turn_id")) orelse return error.T4dSendFailed;
            try waitRemoteTaskState(io, runner_a.daemon(), conn_a, turn_id, state);
            if (std.mem.eql(u8, state, "running")) try releaseCompanion(io, &client_a, "juniper-works-stop");
            const stop = try callMcpTool(arena, io, "stop_chat_turn", .{ .host = "lightning", .turn_id = turn_id }, cmp_token);
            if (stop.is_error) return error.T4dHostStopRefused;
            try waitTurnTerminalOnClient(io, &client_b, turn_id);
            try waitRemoteTaskState(io, runner_a.daemon(), conn_a, turn_id, "canceled");
        }
        // A lost touch with it (`lost` is final here): B is asked, whichever
        // way she names the turn, and only one that waits is left alone.
        const write_a = try zqlite.open(db_a_path, zqlite.OpenFlags.ReadWrite | zqlite.OpenFlags.EXResCode);
        defer write_a.close();
        try write_a.busyTimeout(5_000);
        for ([_][]const u8{ "orchestration approval", "slow steer target", "slow steer target" }, [_][]const u8{ "waiting_approval", "running", "running" }, [_][]const u8{ "remote-it-t4d-lost-waits", "remote-it-t4d-lost-runs", "remote-it-t4d-lost-runs-host" }, 0..) |prompt, state, id, index| {
            const next = try callMcpTool(arena, io, "send_chat_message", .{ .host = "lightning", .workspace_id = "ws-b", .local_thread_id = remote_thread_t3, .parent_thread_id = cmp_thread, .turn_id = id, .prompt = prompt }, cmp_token);
            if (next.is_error) return error.T4dSendFailed;
            const turn_id = jsonStr(jsonObjField(next.payload, "turn_id")) orelse return error.T4dSendFailed;
            try waitRemoteTaskState(io, runner_a.daemon(), conn_a, turn_id, state);
            if (index == 0) try waitCompanionIdle(io, conn_a, cmp_thread);
            try write_a.exec("update remote_tasks set state='lost' where turn_id=?", .{turn_id});
            const by_id = try callMcpTool(arena, io, "stop_chat_turn", .{ .turn_id = turn_id }, if (index == 2) null else cmp_token);
            if (index == 1) {
                if (by_id.is_error) return error.T4dLostStopRefused;
            } else if (!by_id.is_error) return error.T4dLostStopNotRefused;
            if (index == 0 and !std.mem.eql(u8, errorCodeOf(by_id) orelse "", "access_denied")) return error.T4dLostStopNotRefused;
            if (index != 1) {
                const named = try callMcpTool(arena, io, "stop_chat_turn", .{ .host = "lightning", .turn_id = turn_id }, cmp_token);
                if (named.is_error != (index == 0)) return error.T4dLostHostStop;
            }
            if (index == 0) {
                const kept = try client_b.call("chat.turn.tail", .{ .turn_id = turn_id });
                if (!std.mem.eql(u8, jsonStr(jsonObjField(kept.response.result, "status")) orelse "", "waiting_approval")) return error.T4dTurnOnBWasStopped;
                _ = try client_b.call("chat.turn.cancel", .{ .turn_id = turn_id });
            }
            try waitTurnTerminalOnClient(io, &client_b, turn_id);
        }
        // During a turn of her own she may stop the one that waits, too.
        {
            const next = try callMcpTool(arena, io, "send_chat_message", .{ .host = "lightning", .workspace_id = "ws-b", .local_thread_id = remote_thread_t3, .parent_thread_id = cmp_thread, .turn_id = "remote-it-t4d-lost-at-work", .prompt = "orchestration approval" }, cmp_token);
            if (next.is_error) return error.T4dSendFailed;
            const turn_id = jsonStr(jsonObjField(next.payload, "turn_id")) orelse return error.T4dSendFailed;
            try waitRemoteTaskState(io, runner_a.daemon(), conn_a, turn_id, "waiting_approval");
            try waitCompanionIdle(io, conn_a, cmp_thread);
            try holdCompanionAtWork(io, &client_a, cmp_thread, "juniper-works-lost");
            try write_a.exec("update remote_tasks set state='lost' where turn_id=?", .{turn_id});
            const stop = try callMcpTool(arena, io, "stop_chat_turn", .{ .turn_id = turn_id }, cmp_token);
            if (stop.is_error) return error.T4dLostStopAtWorkRefused;
            try waitTurnTerminalOnClient(io, &client_b, turn_id);
            try releaseCompanion(io, &client_a, "juniper-works-lost");
        }
        std.debug.print("remote_hosts_it: PASS T4d (tasks/cancel needs the companion)\n", .{});
    }

    // =========================================================================
    // T4e: Naming a person's turn on B in a send does not make it the companion's
    // =========================================================================
    {
        const person_turn = "persons-own-turn-on-b";
        const person_chat = "persons-chat";
        var started = try client_b.call("chat.turn.start", .{ .turn_id = person_turn, .workspace_id = "ws-b", .repository_id = "primary", .local_thread_id = person_chat, .prompt = "orchestration approval", .thread_title = "Person's chat", .provider = "codex", .harness = "local_cli" });
        if (!started.response.isOk()) return error.T4ePersonTurnNotStarted;
        const deadline = platform_runtime.unixTimestampMs() + 10_000;
        while (true) {
            var tail = try client_b.call("chat.turn.tail", .{ .turn_id = person_turn });
            if (tail.response.isOk()) if (std.mem.eql(u8, jsonStr(jsonObjField(tail.response.result, "status")) orelse "", "waiting_approval")) break;
            if (platform_runtime.unixTimestampMs() >= deadline) return error.T4ePersonTurnNotPaused;
            try io.sleep(.fromMilliseconds(15), .awake);
        }

        // She is at work, so nothing but the turn itself stands in the way.
        try holdCompanionAtWork(io, &client_a, cmp_thread, "juniper-works-3");
        // A has no record of it, so it asks B, which waits. (Once she has
        // sent something under this id, the id means her own turn to her.)
        const stop = try callMcpTool(arena, io, "stop_chat_turn", .{ .host = "lightning", .turn_id = person_turn }, cmp_token);
        if (!stop.is_error or !std.mem.eql(u8, errorCodeOf(stop) orelse "", "access_denied")) return error.T4eStoppedPersonsTurn;
        if (std.mem.indexOf(u8, stop.raw_text, "is waiting for an approval") == null) return error.T4eRefusalText;
        // One that only runs she stops, as any chat here; one B does not have is not found.
        _ = try client_b.call("chat.turn.start", .{ .turn_id = "persons-running-turn", .workspace_id = "ws-b", .repository_id = "primary", .local_thread_id = "persons-other-chat", .prompt = "slow steer target", .thread_title = "Person's other chat", .provider = "codex", .harness = "local_cli" });
        const running = try callMcpTool(arena, io, "stop_chat_turn", .{ .host = "lightning", .turn_id = "persons-running-turn" }, cmp_token);
        if (running.is_error) return error.T4eRunningStopRefused;
        try waitTurnTerminalOnClient(io, &client_b, "persons-running-turn");
        const stopped = try client_b.call("chat.turn.tail", .{ .turn_id = "persons-running-turn" });
        if (!std.mem.eql(u8, jsonStr(jsonObjField(stopped.response.result, "status")) orelse "", "aborted")) return error.T4eRunningNotStopped;
        const missing = try callMcpTool(arena, io, "stop_chat_turn", .{ .host = "lightning", .turn_id = "no-such-turn-on-b" }, cmp_token);
        if (!missing.is_error or !std.mem.eql(u8, errorCodeOf(missing) orelse "", "not_found")) return error.T4eMissingTurn;
        // Into the person's own chat and into one of hers, twice each: a retry claims nothing either.
        for ([_][]const u8{ person_chat, remote_thread_t3 }) |thread| for (0..2) |_| {
            const claim = try callMcpTool(arena, io, "send_chat_message", .{ .host = "lightning", .workspace_id = "ws-b", .local_thread_id = thread, .parent_thread_id = cmp_thread, .turn_id = person_turn, .prompt = "hi" }, cmp_token);
            if (!claim.is_error and std.mem.eql(u8, jsonStr(jsonObjField(claim.payload, "turn_id")) orelse "", person_turn)) return error.T4eClaimedPersonsTurn;
            const by_host = try callMcpTool(arena, io, "approve_chat_turn", .{ .host = "lightning", .turn_id = person_turn, .call_id = "orch-approval", .decision = "approve" }, cmp_token);
            const by_turn = try callMcpTool(arena, io, "approve_chat_turn", .{ .turn_id = person_turn, .call_id = "orch-approval", .decision = "approve" }, cmp_token);
            if (!by_host.is_error or !by_turn.is_error) return error.T4eApprovedPersonsTurn;
        };
        try releaseCompanion(io, &client_a, "juniper-works-3");
        var claimed = (try conn_a.row("select count(*) from remote_tasks where turn_id=?", .{person_turn})).?;
        defer claimed.deinit();
        if (claimed.int(0) != 0) return error.T4ePersonsTurnTracked;
        // Nothing she sent answered B's request: it still waits for the person.
        const still = try client_b.call("chat.turn.tail", .{ .turn_id = person_turn });
        if (!std.mem.eql(u8, jsonStr(jsonObjField(still.response.result, "status")) orelse "", "waiting_approval")) return error.T4ePersonTurnAnswered;
        const own_turn = try remote_hosts_store.derivedTurnId(arena, cmp_id, person_turn);
        _ = try client_b.call("chat.turn.cancel", .{ .turn_id = person_turn });
        try waitTurnTerminalOnClient(io, &client_b, person_turn);
        waitTurnTerminalOnClient(io, &client_b, own_turn) catch {
            _ = try client_b.call("chat.turn.cancel", .{ .turn_id = own_turn });
        };
        std.debug.print("remote_hosts_it: PASS T4e (a person's turn on B cannot be claimed)\n", .{});
    }

    // =========================================================================
    // T5: Blocked + follow-up resume
    // =========================================================================
    {
        const t5_sent = "remote-it-t5-blocked";
        const t5 = try remote_hosts_store.derivedTurnId(arena, cmp_id, t5_sent);
        const s5 = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t5_sent,
            .prompt = "slow steer target",
        }, cmp_token);
        if (s5.is_error) return error.T5SendFailed;
        var blk_resp = try client_b.call("chat.tasks.blocked", .{ .task_id = t5, .reason = "Need API contract decision" });
        if (!blk_resp.response.isOk()) return error.T5ReportBlockedFailed;
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t5, "blocked");
        try waitDeliveryCount(io, conn_a, t5, "blocked", 1);
        try waitTurnTerminalOnClient(io, &client_b, t5);

        // Follow-up send resumes the remote thread and completes.
        const t5_resume_sent = "remote-it-t5-resume";
        const t5_resume = try remote_hosts_store.derivedTurnId(arena, cmp_id, t5_resume_sent);
        const s5r = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t5_resume_sent,
            .prompt = "proceed with option A",
        }, cmp_token);
        if (s5r.is_error) return error.T5ResumeFailed;
        try waitTurnTerminalOnClient(io, &client_b, t5_resume);
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t5_resume, "completed");
        std.debug.print("remote_hosts_it: PASS T5 (blocked + resume)\n", .{});
    }

    // =========================================================================
    // T9: Idempotent retry when `chat.turn.start` response drops once
    // =========================================================================
    {
        const t9_sent = "remote-it-t9-idem";
        const t9 = try remote_hosts_store.derivedTurnId(arena, cmp_id, t9_sent);
        bridge.drop_next_turn_start_response.store(true, .release);
        const first_try = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t9_sent,
            .prompt = "idempotent payload t9",
        }, cmp_token);
        if (!first_try.is_error or !std.mem.eql(u8, errorCodeOf(first_try) orelse "", "host_offline")) return error.T9DropDidNotSurfaceOffline;

        // Advance injectable clock past reconnect backoff after the dropped connection.
        clock.advance(60_000);

        // Retry with the exact same `turn_id`!
        const retry = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t9_sent,
            .prompt = "idempotent payload t9",
        }, cmp_token);
        if (retry.is_error) return error.T9RetryFailed;
        try waitTurnTerminalOnClient(io, &client_b, t9);
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t9, "completed");

        var b_turns = (try conn_b.row("select count(*) from chat_turns where turn_id=?", .{t9})).?;
        const b_turn_cnt = b_turns.int(0);
        b_turns.deinit();
        if (b_turn_cnt != 1) return error.T9DuplicateTurnOnB;

        var b_msgs = (try conn_b.row("select count(*) from messages where body='idempotent payload t9'", .{})).?;
        const b_msg_cnt = b_msgs.int(0);
        b_msgs.deinit();
        if (b_msg_cnt != 1) return error.T9DuplicateUserMessageOnB;

        std.debug.print("remote_hosts_it: PASS T9 (idempotent retry)\n", .{});
    }

    // =========================================================================
    // T8: Offline mid-task -> unreachable after 60s (injectable clock) -> reconnect single delivery + fast-fail send
    // =========================================================================
    {
        const t8_sent = "remote-it-t8-offline";
        const t8 = try remote_hosts_store.derivedTurnId(arena, cmp_id, t8_sent);
        const s8 = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t8_sent,
            .prompt = "slow remote task",
        }, cmp_token);
        if (s8.is_error) return error.T8SendFailed;

        // Take B's gateway offline while t8 runs.
        bridge.offline.store(true, .release);
        _ = try sessionizer.runRemoteWatcherTick(runner_a.daemon(), true);
        clock.advance(30_000);
        _ = try sessionizer.runRemoteWatcherTick(runner_a.daemon(), true);
        {
            var r = (try conn_a.row("select state from remote_tasks where turn_id=?", .{t8})).?;
            const st = try arena.dupe(u8, r.text(0));
            r.deinit();
            if (std.mem.eql(u8, st, "unreachable")) return error.T8UnreachableTooEarly;
        }
        clock.advance(35_000);
        _ = try sessionizer.runRemoteWatcherTick(runner_a.daemon(), true);
        {
            var r = (try conn_a.row("select state from remote_tasks where turn_id=?", .{t8})).?;
            const st = try arena.dupe(u8, r.text(0));
            r.deinit();
            if (!std.mem.eql(u8, st, "unreachable")) return error.T8NotUnreachableAfter60s;
            var dc = (try conn_a.row("select count(*) from remote_deliveries where task_id=?", .{t8})).?;
            const d_n = dc.int(0);
            dc.deinit();
            if (d_n != 0) return error.T8UnreachableSpammedDelivery;
        }

        // She has no turn of her own, so her stop needs to know what t8 is
        // doing. Neither way of asking says it waits: B can't be reached.
        for ([_]McpCallResult{
            try callMcpTool(arena, io, "stop_chat_turn", .{ .turn_id = t8 }, cmp_token),
            try callMcpTool(arena, io, "stop_chat_turn", .{ .host = "lightning", .turn_id = t8 }, cmp_token),
        }) |stop| {
            if (!stop.is_error or !std.mem.eql(u8, errorCodeOf(stop) orelse "", "host_offline")) return error.T8StopDidNotSayOffline;
            if (std.mem.indexOf(u8, stop.raw_text, "retry") == null) return error.T8StopDidNotSayRetry;
        }

        // Send while offline fails fast with `host_offline` and leaves NO row in remote_tasks!
        const t8_fastfail_sent = "remote-it-t8-fastfail";
        const t8_fastfail = try remote_hosts_store.derivedTurnId(arena, cmp_id, t8_fastfail_sent);
        const ff = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t8_fastfail_sent,
            .prompt = "offline send",
        }, cmp_token);
        if (!ff.is_error or !std.mem.eql(u8, errorCodeOf(ff) orelse "", "host_offline")) return error.T8SendDidNotFastFail;
        var ff_row = (try conn_a.row("select count(*) from remote_tasks where turn_id=?", .{t8_fastfail})).?;
        const ff_cnt = ff_row.int(0);
        ff_row.deinit();
        if (ff_cnt != 0) return error.T8OfflineSendQueuedTask;

        // Wait for t8 to finish on B, bring gateway back online -> reconciles and delivers EXACTLY ONCE.
        try waitTurnTerminalOnClient(io, &client_b, t8);
        bridge.offline.store(false, .release);
        clock.advance(60_000);
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t8, "completed");
        try waitDeliveryCount(io, conn_a, t8, "completed", 1);

        std.debug.print("remote_hosts_it: PASS T8 (offline, unreachable, fast-fail, reconnect)\n", .{});
    }

    // =========================================================================
    // T10: Daemon A restart mid-task -> watcher resumes and delivers once
    // =========================================================================
    {
        const t10_sent = "remote-it-t10-restart";
        const t10 = try remote_hosts_store.derivedTurnId(arena, cmp_id, t10_sent);
        const s10 = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t10_sent,
            .prompt = "orchestration approval",
        }, cmp_token);
        if (s10.is_error) return error.T10SendFailed;

        // Stop Daemon A completely while `t10` is still active on B!
        runner_a.stopAndDestroy();
        active_runner_a = null;

        // Restart Daemon A2 on the exact same `pref_a`!
        runner_a = try DaemonRunner.start(allocator, pref_a, &cfg_ctx, RouterConfigureCtx.configure);
        active_runner_a = runner_a;

        // Approve `t10` on B via A2 -> A2's watcher reconciles and delivers EXACTLY ONCE!
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t10, "waiting_approval");
        var appr_10 = try client_a.call("chat.turn.approve", .{ .turn_id = t10, .call_id = "orch-approval", .decision = "approve" });
        if (!appr_10.response.isOk()) return error.T10ApproveAfterRestartFailed;
        try waitTurnTerminalOnClient(io, &client_b, t10);
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t10, "completed");
        try waitDeliveryCount(io, conn_a, t10, "completed", 1);

        std.debug.print("remote_hosts_it: PASS T10 (daemon A restart recovery)\n", .{});
    }

    // =========================================================================
    // T13b: Older B without `companion.remote_hosts.v1` or `access.actor.v1`
    // =========================================================================
    {
        bridge.strip_new_capabilities.store(true, .release);
        runner_a.daemon().remote_hosts.invalidateHostCache(profile_id, false);
        const ws_old = try callMcpTool(arena, io, "list_workspaces", .{ .host = "lightning" }, cmp_token);
        if (ws_old.is_error) return error.T13bReadFailed;

        const t13b_sent = "remote-it-t13b-oldb";
        const t13b = try remote_hosts_store.derivedTurnId(arena, cmp_id, t13b_sent);
        bridge.last_turn_start_had_on_behalf_of.store(true, .release);
        const s13b = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t13b_sent,
            .prompt = "older B delegation",
        }, cmp_token);
        if (s13b.is_error) return error.T13bSendFailed;
        if (bridge.last_turn_start_had_on_behalf_of.load(.acquire)) return error.T13bSentOnBehalfOfToOlderB;
        try waitTurnTerminalOnClient(io, &client_b, t13b);
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t13b, "completed");
        try waitDeliveryCount(io, conn_a, t13b, "completed", 1);

        bridge.strip_new_capabilities.store(false, .release);
        runner_a.daemon().remote_hosts.invalidateHostCache(profile_id, false);
        std.debug.print("remote_hosts_it: PASS T13b (older B compatibility)\n", .{});
    }

    // =========================================================================
    // T13c: A chat she opens on B gets the level of her running turn, never more
    // =========================================================================
    {
        const OpenArgs = struct { host: []const u8 = "lightning", workspace_id: []const u8 = "ws-b", provider: []const u8 = "codex", access_mode: ?[]const u8 = null };
        const old_host = "is too old to keep it that way. Update Verde on lightning.";

        try holdCompanionAtWorkWith(io, &client_a, cmp_thread, "juniper-works-supervised", "supervised");
        // B is too old to hold the chat's own chats to it: nothing is opened.
        bridge.strip_new_capabilities.store(true, .release);
        runner_a.daemon().remote_hosts.invalidateHostCache(profile_id, false);
        const before = try chatCountOnB(conn_b);
        const refused = try callMcpTool(arena, io, "open_chat", OpenArgs{}, cmp_token);
        if (!refused.is_error or !std.mem.eql(u8, errorCodeOf(refused) orelse "", "not_supported_on_host") or std.mem.indexOf(u8, refused.raw_text, old_host) == null) {
            std.debug.print("T13c old host: {s}\n", .{refused.raw_text});
            return error.T13cOldHostNotRefused;
        }
        // Updated since: A asks B again, and need not be told.
        bridge.strip_new_capabilities.store(false, .release);
        for ([_]OpenArgs{ .{ .access_mode = "full_access" }, .{ .provider = "opencode" } }) |args| {
            const more = try callMcpTool(arena, io, "open_chat", args, cmp_token);
            if (!more.is_error or !std.mem.eql(u8, errorCodeOf(more) orelse "", "access_denied")) return error.T13cMoreNotRefused;
        }
        if (try chatCountOnB(conn_b) != before) return error.T13cRefusalLeftAChat;
        const supervised = try callMcpTool(arena, io, "open_chat", OpenArgs{}, cmp_token);
        if (supervised.is_error or !std.mem.eql(u8, jsonStr(jsonObjField(supervised.payload, "access_mode")) orelse "", "supervised") or jsonObjField(supervised.payload, "access_note") == null) {
            std.debug.print("T13c supervised: {s}\n", .{supervised.raw_text});
            return error.T13cNotSupervised;
        }
        if (try savedAccessOnB(conn_b, supervised) != 1) return error.T13cNotSupervisedOnB;
        try releaseCompanion(io, &client_a, "juniper-works-supervised");

        // With full access nothing changes, on an older B either. The request
        // is also the one an older A sends, which B takes as before.
        try holdCompanionAtWork(io, &client_a, cmp_thread, "juniper-works-full");
        for ([_]bool{ false, true }) |old| {
            bridge.strip_new_capabilities.store(old, .release);
            runner_a.daemon().remote_hosts.invalidateHostCache(profile_id, false);
            const full = try callMcpTool(arena, io, "open_chat", OpenArgs{}, cmp_token);
            if (full.is_error or !std.mem.eql(u8, jsonStr(jsonObjField(full.payload, "access_mode")) orelse "", "full_access")) {
                std.debug.print("T13c full: {s}\n", .{full.raw_text});
                return error.T13cNotFull;
            }
            if (try savedAccessOnB(conn_b, full) != null) return error.T13cLevelWritten;
        }
        bridge.strip_new_capabilities.store(false, .release);
        runner_a.daemon().remote_hosts.invalidateHostCache(profile_id, false);
        const less = try callMcpTool(arena, io, "open_chat", OpenArgs{ .access_mode = "supervised" }, cmp_token);
        if (less.is_error or try savedAccessOnB(conn_b, less) != 1) return error.T13cAskedForLess;
        // A message keeps that level, also in a chat too long to read at once.
        // Without knowing it, nothing is sent: B would give the chat full access.
        {
            var mode_buf: [64]u8 = undefined;
            const less_thread = jsonStr(jsonObjField(less.payload, "local_thread_id")).?;
            const sent_id = "remote-it-t13c-less";
            bridge.oversize_next_unbounded_thread_get.store(true, .release);
            const sent = try callMcpTool(arena, io, "send_chat_message", .{ .host = "lightning", .workspace_id = "ws-b", .local_thread_id = less_thread, .parent_thread_id = cmp_thread, .turn_id = sent_id, .prompt = "hello" }, cmp_token);
            bridge.oversize_next_unbounded_thread_get.store(false, .release);
            if (sent.is_error or !std.mem.eql(u8, bridge.lastAccessMode(&mode_buf), "supervised")) {
                std.debug.print("T13c send: {s}\n", .{sent.raw_text});
                return error.T13cMessageLostItsLevel;
            }
            // The reply waits for her to be free.
            try releaseCompanion(io, &client_a, "juniper-works-full");
            const sent_turn = try remote_hosts_store.derivedTurnId(arena, cmp_id, sent_id);
            try waitTurnTerminalOnClient(io, &client_b, sent_turn);
            try waitRemoteTaskState(io, runner_a.daemon(), conn_a, sent_turn, "completed");
            try waitDeliveryCount(io, conn_a, sent_turn, "completed", 1);
            if (try savedAccessOnB(conn_b, less) != 1) return error.T13cMessageRaisedTheChat;
            const chats = try chatCountOnB(conn_b);
            const unknown = try callMcpTool(arena, io, "send_chat_message", .{ .host = "lightning", .workspace_id = "ws-b", .local_thread_id = "no-such-chat", .prompt = "hello" }, cmp_token);
            if (!unknown.is_error or std.mem.indexOf(u8, unknown.raw_text, "Nothing was sent: lightning could not read this chat") == null) {
                std.debug.print("T13c unknown chat: {s}\n", .{unknown.raw_text});
                return error.T13cSentWithoutALevel;
            }
            if (try chatCountOnB(conn_b) != chats) return error.T13cSentWithoutALevel;
        }
        std.debug.print("remote_hosts_it: PASS T13c (a chat opened on B gets its opener's access)\n", .{});
    }

    // =========================================================================
    // T19: The desktop's companion panel sends to a companion on B
    // =========================================================================
    {
        var made = try client_b.call("companion.create", .{ .name = "Fern", .provider = "codex", .model = "gpt-5-codex", .effort = "high", .speed = "fast" });
        if (!made.response.isOk()) return error.T19CompanionCreate;
        const fern = jsonObjField(made.response.result, "companion").?;
        const fern_id = try arena.dupe(u8, jsonStr(jsonObjField(fern, "id")).?);
        const fern_thread = try arena.dupe(u8, jsonStr(jsonObjField(fern, "thread_id")).?);
        try waitTurnTerminalOnClient(io, &client_b, try std.fmt.allocPrint(arena, "onboard:{s}", .{fern_id}));
        const readFern = struct {
            fn settings(a: std.mem.Allocator, conn: zqlite.Conn, thread_id: []const u8) ![]const u8 {
                var row = (try conn.row("select provider, model_ref, reasoning_effort, fast_mode, access_mode, cwd from threads where local_thread_id=?", .{thread_id})).?;
                defer row.deinit();
                return std.fmt.allocPrint(a, "{d}|{s}|{s}|{?d}|{?d}|{s}", .{ row.int(0), row.text(1), row.text(2), row.nullableInt(3), row.nullableInt(4), row.text(5) });
            }
        }.settings;
        _ = try client_b.call(headless.store.METHOD_CHAT_THREAD_UPSERT, .{
            .mutation = .{ .request_key = "it-fern-supervised", .client_id = cid_b },
            .workspace_id = "verde-companions",
            .thread = .{ .local_thread_id = fern_thread, .title = "Fern", .provider = "codex", .harness = "local_cli", .model_ref = "gpt-5-codex", .reasoning_effort = "high", .fast_mode = "on", .access_mode = "supervised", .cwd = jsonStr(jsonObjField(fern, "memory_dir")) orelse pref_b },
        });
        const before = try readFern(arena, conn_b, fern_thread);

        const desktop_profiles = try std.fs.path.join(arena, &.{ root_dir, "desktop_profiles.json" });
        const device = try pairDeviceOnB(arena, &client_b, "Desktop", null);
        const desktop = try DesktopClient.create(allocator, io, desktop_profiles, &bridge, device, b_runtime_id, b_instance_id);
        defer desktop.destroy();

        if (try desktop.send(fern_id, "hello Fern")) |why| {
            std.debug.print("T19 delivery: {s}\n", .{why});
            return error.T19NotDelivered;
        }
        if ((try desktop.draft(fern_id)).len != 0) return error.T19BoxNotEmptied;
        try waitTurnTerminalOnClient(io, &client_b, desktop.last_turn_id.slice());
        var mode_buf: [64]u8 = undefined;
        if (!std.mem.eql(u8, bridge.lastAccessMode(&mode_buf), "supervised")) return error.T19LostItsLevel;
        if (try sentOnB(conn_b, fern_thread, "hello Fern") != 1) return error.T19NotInTranscript;
        const after = try readFern(arena, conn_b, fern_thread);
        if (!std.mem.eql(u8, before, after)) {
            std.debug.print("T19 settings: {s} became {s}\n", .{ before, after });
            return error.T19ChangedHerSettings;
        }

        // The answer is lost on the way back: it arrives once all the same.
        bridge.drop_next_turn_start_response.store(true, .release);
        if (try desktop.send(fern_id, "only once")) |why| {
            std.debug.print("T19 lost answer: {s}\n", .{why});
            return error.T19LostAnswerNotSettled;
        }
        try waitTurnTerminalOnClient(io, &client_b, desktop.last_turn_id.slice());
        if (try sentOnB(conn_b, fern_thread, "only once") != 1) return error.T19SentTwice;

        // B refuses a device that may only watch: the text stays, with the reason.
        const watch_profiles = try std.fs.path.join(arena, &.{ root_dir, "desktop_watch_profiles.json" });
        const watcher = try pairDeviceOnB(arena, &client_b, "Watching desktop", .monitor);
        const watch = try DesktopClient.create(allocator, io, watch_profiles, &bridge, watcher, b_runtime_id, b_instance_id);
        defer watch.destroy();
        const why = try watch.send(fern_id, "not allowed") orelse return error.T19RefusalNotReported;
        if (!std.mem.eql(u8, why, "Not sent: lightning doesn't let this device send messages.")) {
            std.debug.print("T19 refusal: {s}\n", .{why});
            return error.T19RefusalReason;
        }
        if (!std.mem.eql(u8, try watch.draft(fern_id), "not allowed")) return error.T19RefusalLostTheText;
        if (try sentOnB(conn_b, fern_thread, "not allowed") != 0) return error.T19RefusedYetSent;

        // Nor may it rename or delete her; the other desktop may.
        for ([_]remote_companion_change.Kind{ .rename, .delete }, [_][]const u8{
            "Not renamed: lightning doesn't let this device do that.",
            "Not deleted: lightning doesn't let this device do that.",
        }) |kind, expected| {
            const told = try watch.change(fern_id, kind, "Moss") orelse return error.T19ChangeRefusalNotReported;
            if (!std.mem.eql(u8, told, expected)) {
                std.debug.print("T19 change refusal: {s}\n", .{told});
                return error.T19ChangeRefusalReason;
            }
            if (!(try watch.companion(fern_id)).name.eql("Fern")) return error.T19ShowsRefusedChange;
        }
        if (try desktop.change(fern_id, .rename, "Moss")) |told| {
            std.debug.print("T19 rename: {s}\n", .{told});
            return error.T19NotRenamed;
        }
        const renamed_by = platform_runtime.unixTimestampMs() + 10_000;
        while (!(try desktop.companion(fern_id)).name.eql("Moss")) {
            if (platform_runtime.unixTimestampMs() > renamed_by) return error.T19RenameNotShown;
        }
        if (try desktop.change(fern_id, .delete, "")) |told| {
            std.debug.print("T19 delete: {s}\n", .{told});
            return error.T19NotDeleted;
        }

        // Desktop fetches B's provider/model catalog and creates a companion on B (never on A).
        {
            const desktop_profile = try desktop.profileId();
            try desktop.fetchCreateCatalog(desktop_profile);
            if (!desktop.sync.create_catalog.loaded or !desktop.sync.create_catalog.error_message.isEmpty()) {
                std.debug.print("T19 catalog error: {s}\n", .{desktop.sync.create_catalog.error_message.slice()});
                return error.T19CreateCatalogFailed;
            }
            if (!desktop.sync.create_catalog.hasProvider("codex")) return error.T19CatalogMissingCodex;
            const codex_model = desktop.sync.create_catalog.modelForProviderAt("codex", 0) orelse return error.T19CatalogMissingCodexModels;

            const created = try desktop.createCompanion(desktop_profile, .{
                .name = "Cedar",
                .look = "sprout",
                .shape = "cube",
                .color = "auto",
                .autonomy = "steady",
                .provider = "codex",
                .model = codex_model.id.slice(),
            });
            if (!created.succeeded or created.created_id.isEmpty()) {
                std.debug.print("T19 create failed: {s}\n", .{created.error_message.slice()});
                return error.T19RemoteCreateFailed;
            }
            const cedar_id = created.created_id.slice();
            try waitTurnTerminalOnClient(io, &client_b, try std.fmt.allocPrint(arena, "onboard:{s}", .{cedar_id}));
            if (!(try desktop.companion(cedar_id)).name.eql("Cedar")) return error.T19CreatedNotListed;
            if (try companionCountByName(conn_b, "Cedar") != 1) return error.T19NotPersistedOnB;
            if (try companionCountByName(conn_a, "Cedar") != 0) return error.T19LeakedToLocalA;

            const dup = try desktop.createCompanion(desktop_profile, .{
                .name = "Cedar",
                .look = "sprout",
                .shape = "cube",
                .color = "auto",
                .autonomy = "steady",
                .provider = "codex",
                .model = codex_model.id.slice(),
            });
            if (dup.succeeded or !std.mem.eql(u8, dup.error_message.slice(), "Another companion already uses that name.")) {
                std.debug.print("T19 duplicate error: {s}\n", .{dup.error_message.slice()});
                return error.T19DuplicateNotMapped;
            }

            const watch_profile = try watch.profileId();
            const denied = try watch.createCompanion(watch_profile, .{
                .name = "Bramble",
                .look = "moss",
                .shape = "cube",
                .color = "auto",
                .autonomy = "steady",
                .provider = "codex",
                .model = codex_model.id.slice(),
            });
            if (denied.succeeded or !std.mem.eql(u8, denied.error_message.slice(), "Selected home machine doesn't let this device create companions.")) {
                std.debug.print("T19 monitor create refusal: {s}\n", .{denied.error_message.slice()});
                return error.T19MonitorCreateNotRefused;
            }
            if (try companionCountByName(conn_b, "Bramble") != 0) return error.T19MonitorCreatedOnB;

            if (try desktop.change(cedar_id, .delete, "")) |told| {
                std.debug.print("T19 cedar cleanup: {s}\n", .{told});
                return error.T19CedarNotDeleted;
            }
            std.debug.print("remote_hosts_it: PASS T19b (the desktop fetches B's catalog and creates on B)\n", .{});
        }
        std.debug.print("remote_hosts_it: PASS T19 (the desktop's companion panel sends to B)\n", .{});
    }

    // =========================================================================
    // T18: User-configured `host_access` via `companion.update` AND `set_scope` + self-widening card
    // =========================================================================
    {
        // 18a: `companion.update` sets host_access="none" -> reflected in companion.list, list_hosts, and refuses calls
        var upd_none = try client_a.call("companion.update", .{ .id = cmp_id, .host_access = "none" });
        if (!upd_none.response.isOk()) return error.T18UpdateNoneFailed;
        const list_cmp = try client_a.call("companion.list", EMPTY_OBJ);
        const list_cmp_json = try std.json.Stringify.valueAlloc(arena, list_cmp.response.result.?, .{});
        if (std.mem.indexOf(u8, list_cmp_json, "\"host_access\":\"none\"") == null) return error.T18ListMissingHostAccess;

        const rpcs_before = bridge.rpc_to_b_count.load(.acquire);
        const h_none = try callMcpTool(arena, io, "list_hosts", EMPTY_OBJ, cmp_token);
        if (h_none.is_error or jsonObjField(h_none.payload, "hosts").?.array.items.len != 1) return error.T18ListHostsNotFiltered;
        const denied_none = try callMcpTool(arena, io, "list_workspaces", .{ .host = "lightning" }, cmp_token);
        if (!denied_none.is_error or !std.mem.eql(u8, errorCodeOf(denied_none) orelse "", "companion_restricted")) return error.T18CallNotRestricted;
        if (bridge.rpc_to_b_count.load(.acquire) != rpcs_before) return error.T18RestrictedReachedB;

        // Restore to `all` via `companion.update`.
        var upd_all = try client_a.call("companion.update", .{ .id = cmp_id, .host_access = "all" });
        if (!upd_all.response.isOk()) return error.T18UpdateAllFailed;

        // 18b: Conversational narrowing via `set_scope` applies immediately.
        const narrow = try callMcpTool(arena, io, "set_scope", .{
            .thread_id = cmp_thread,
            .host_access = "none",
            .reason = "User asked to stay local only",
        }, cmp_token);
        if (narrow.is_error or !std.mem.eql(u8, jsonStr(jsonObjField(narrow.payload, "state")) orelse "", "applied")) return error.T18NarrowNotApplied;
        const blocked_after_narrow = try callMcpTool(arena, io, "list_workspaces", .{ .host = "lightning" }, cmp_token);
        if (!blocked_after_narrow.is_error or !std.mem.eql(u8, errorCodeOf(blocked_after_narrow) orelse "", "companion_restricted")) return error.T18NarrowDidNotBlock;

        // 18c: Self-widening via `set_scope` creates approval card and does NOT apply until approved!
        const widen = try callMcpTool(arena, io, "set_scope", .{
            .thread_id = cmp_thread,
            .host_access = "all",
            .reason = "Need lightning for builds",
        }, cmp_token);
        if (widen.is_error or !std.mem.eql(u8, jsonStr(jsonObjField(widen.payload, "state")) orelse "", "pending")) return error.T18WidenNotPending;
        const req_id = jsonStr(jsonObjField(widen.payload, "request_ids").?.array.items[0]).?;
        // Still refused before approval!
        const still_blocked = try callMcpTool(arena, io, "list_workspaces", .{ .host = "lightning" }, cmp_token);
        if (!still_blocked.is_error or !std.mem.eql(u8, errorCodeOf(still_blocked) orelse "", "companion_restricted")) return error.T18WidenAppliedBeforeApproval;
        // Approve the self_change card -> access restored!
        var resolved_sc = try client_a.call("companion.self_change.resolve", .{ .id = cmp_id, .request_id = req_id, .approve = true });
        if (!resolved_sc.response.isOk()) return error.T18WidenResolveFailed;
        const ok_after_approve = try callMcpTool(arena, io, "list_workspaces", .{ .host = "lightning" }, cmp_token);
        if (ok_after_approve.is_error) return error.T18StillBlockedAfterApproval;

        std.debug.print("remote_hosts_it: PASS T18 (user-configured host_access + self-widening)\n", .{});
    }

    // =========================================================================
    // T12: Scope `selected` + remote access card (`allow_once` & `add`) + standing rule `no_link`
    // =========================================================================
    {
        var set_sel = try client_a.call("companion.update", .{
            .id = cmp_id,
            .scope = "selected",
            .scope_workspace_ids = &.{"ws-b"}, // local ws-b only, NOT remote (b_runtime_id, ws-b)!
        });
        if (!set_sel.response.isOk()) return error.T12SetSelectedFailed;

        const rpcs_before = bridge.rpc_to_b_count.load(.acquire);
        const refused_open = try callMcpTool(arena, io, "open_chat", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .provider = "codex",
            .parent_thread_id = cmp_thread,
        }, cmp_token);
        if (!refused_open.is_error or !std.mem.eql(u8, errorCodeOf(refused_open) orelse "", "companion_restricted")) return error.T12SelectedNotRefused;
        if (bridge.rpc_to_b_count.load(.acquire) != rpcs_before) return error.T12SelectedReachedB;

        // Pending workspace_request card created for `(b_runtime_id, ws-b)`!
        var req_row1 = (try conn_a.row("select id from companion_access_requests where companion_id=? and runtime_id=? and workspace_id='ws-b' and status='pending'", .{ cmp_id, b_runtime_id })) orelse return error.T12AccessCardMissing;
        const req_id1 = try arena.dupe(u8, req_row1.text(0));
        req_row1.deinit();

        // `allow_once` lets ONE open succeed and is then consumed!
        var res_once = try client_a.call("companion.access.resolve", .{ .id = cmp_id, .request_id = req_id1, .action = "allow_once" });
        if (!res_once.response.isOk()) return error.T12AllowOnceResolveFailed;
        const open_once_ok = try callMcpTool(arena, io, "open_chat", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .provider = "codex",
            .parent_thread_id = cmp_thread,
        }, cmp_token);
        if (open_once_ok.is_error) return error.T12AllowOnceFailed;
        const open_second_refused = try callMcpTool(arena, io, "open_chat", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .provider = "codex",
            .parent_thread_id = cmp_thread,
        }, cmp_token);
        if (!open_second_refused.is_error or !std.mem.eql(u8, errorCodeOf(open_second_refused) orelse "", "companion_restricted")) return error.T12AllowOnceNotConsumed;

        // `add` permanently grants `(b_runtime_id, ws-b)`.
        var req_row2 = (try conn_a.row("select id from companion_access_requests where companion_id=? and runtime_id=? and workspace_id='ws-b' and status='pending'", .{ cmp_id, b_runtime_id })) orelse return error.T12SecondCardMissing;
        const req_id2 = try arena.dupe(u8, req_row2.text(0));
        req_row2.deinit();
        var res_add = try client_a.call("companion.access.resolve", .{ .id = cmp_id, .request_id = req_id2, .action = "add" });
        if (!res_add.response.isOk()) return error.T12AddResolveFailed;
        const open_added_ok = try callMcpTool(arena, io, "open_chat", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .provider = "codex",
            .parent_thread_id = cmp_thread,
        }, cmp_token);
        if (open_added_ok.is_error) return error.T12AddGrantDidNotAllow;

        // Standing rule with `no_link` and `no_watch` on `(b_runtime_id, ws-b)`:
        // `no_watch` blocks `tail_chat_turn` with 0 network calls; `no_link` returns `rule_applied`!
        var rule_res = try client_a.call("companion.rule.upsert", .{
            .companion_id = cmp_id,
            .scope = "workspace",
            .runtime_id = b_runtime_id,
            .workspace_id = "ws-b",
            .text = "No remote links or watches on ws-b",
            .no_link = true,
            .no_watch = true,
        });
        if (!rule_res.response.isOk()) return error.T12RuleUpsertFailed;
        const rule_id = try arena.dupe(u8, jsonStr(jsonObjField(jsonObjField(rule_res.response.result, "rule"), "id")).?);

        const rpcs_before_watch = bridge.rpc_to_b_count.load(.acquire);
        const watch_blocked = try callMcpTool(arena, io, "tail_chat_turn", .{ .host = "lightning", .turn_id = turn_t3 }, cmp_token);
        if (!watch_blocked.is_error or !std.mem.eql(u8, errorCodeOf(watch_blocked) orelse "", "rule_blocked")) return error.T12WatchRuleNotBlocked;
        if (bridge.rpc_to_b_count.load(.acquire) != rpcs_before_watch) return error.T12WatchRuleReachedB;

        const open_unlinked = try callMcpTool(arena, io, "open_chat", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .provider = "codex",
            .parent_thread_id = cmp_thread,
        }, cmp_token);
        if (open_unlinked.is_error or jsonObjField(open_unlinked.payload, "rule_applied") == null) return error.T12LinkRuleNotApplied;

        // Cleanup rule and restore scope `all`.
        _ = try client_a.call("companion.rule.delete", .{ .companion_id = cmp_id, .id = rule_id });
        _ = try client_a.call("companion.update", .{ .id = cmp_id, .scope = "all" });
        std.debug.print("remote_hosts_it: PASS T12 (selected scope, access cards, standing rules)\n", .{});
    }

    // =========================================================================
    // T6: Destination authorization (Monitor preset refuses writes; Chat preset clamps supervised)
    // =========================================================================
    {
        // 6a: Monitor preset -> reads work, open_chat / send_chat_message return `host_permission_denied`, nothing created on B.
        const mon_creds = try pairDeviceOnB(arena, &client_b, "Origin A Monitor", .monitor);
        const mon_pid = try savePairedProfile(allocator, io, profiles_path, "lightning", mon_creds.device_id, b_runtime_id, b_instance_id);
        defer allocator.free(mon_pid);
        try runner_a.daemon().remote_hosts.hydrateDeviceCredential(mon_pid, mon_creds.device_credential);
        try runner_a.daemon().remote_hosts.reloadProfiles(.foreground);

        const mon_read = try callMcpTool(arena, io, "list_workspaces", .{ .host = "lightning" }, cmp_token);
        if (mon_read.is_error) return error.T6MonitorReadFailed;

        var before_thr_row = (try conn_b.row("select count(*) from threads", .{})).?;
        const before_thr_cnt = before_thr_row.int(0);
        before_thr_row.deinit();

        const mon_open = try callMcpTool(arena, io, "open_chat", .{ .host = "lightning", .workspace_id = "ws-b", .provider = "codex" }, cmp_token);
        if (!mon_open.is_error or !std.mem.eql(u8, errorCodeOf(mon_open) orelse "", "host_permission_denied")) return error.T6MonitorOpenNotDenied;
        const mon_send = try callMcpTool(arena, io, "send_chat_message", .{ .host = "lightning", .workspace_id = "ws-b", .local_thread_id = remote_thread_t3, .prompt = "denied write" }, cmp_token);
        if (!mon_send.is_error or !std.mem.eql(u8, errorCodeOf(mon_send) orelse "", "host_permission_denied")) return error.T6MonitorSendNotDenied;

        var after_thr_row = (try conn_b.row("select count(*) from threads", .{})).?;
        const after_thr_cnt = after_thr_row.int(0);
        after_thr_row.deinit();
        if (after_thr_cnt != before_thr_cnt) return error.T6MonitorCreatedThreadOnB;

        // 6b: Chat preset -> sends work AND B enforces `access_mode == "supervised"`.
        const chat_creds = try pairDeviceOnB(arena, &client_b, "Origin A Chat", .chat);
        const chat_pid = try savePairedProfile(allocator, io, profiles_path, "lightning", chat_creds.device_id, b_runtime_id, b_instance_id);
        defer allocator.free(chat_pid);
        try runner_a.daemon().remote_hosts.hydrateDeviceCredential(chat_pid, chat_creds.device_credential);
        try runner_a.daemon().remote_hosts.reloadProfiles(.foreground);
        try runner_a.daemon().remote_hosts.reloadProfiles(.background);

        const t6_chat_sent = "remote-it-t6-chat";
        const t6_chat = try remote_hosts_store.derivedTurnId(arena, cmp_id, t6_chat_sent);
        const chat_send = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t6_chat_sent,
            .prompt = "chat preset send",
        }, cmp_token);
        if (chat_send.is_error) return error.T6ChatPresetSendFailed;
        var mode_buf: [64]u8 = undefined;
        if (!std.mem.eql(u8, bridge.lastAccessMode(&mode_buf), "supervised")) return error.T6ChatPresetNotClampedSupervised;
        try waitTurnTerminalOnClient(io, &client_b, t6_chat);
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t6_chat, "completed");

        std.debug.print("remote_hosts_it: PASS T6 (destination Monitor & Chat presets)\n", .{});
    }

    // =========================================================================
    // T7: Revocation mid-task + bounded call count + local work unaffected
    // =========================================================================
    {
        const rev_creds = try pairDeviceOnB(arena, &client_b, "Origin A Revoke", null);
        const rev_pid = try savePairedProfile(allocator, io, profiles_path, "lightning", rev_creds.device_id, b_runtime_id, b_instance_id);
        defer allocator.free(rev_pid);
        try runner_a.daemon().remote_hosts.hydrateDeviceCredential(rev_pid, rev_creds.device_credential);
        try runner_a.daemon().remote_hosts.reloadProfiles(.foreground);
        try runner_a.daemon().remote_hosts.reloadProfiles(.background);

        const t7_sent = "remote-it-t7-revoke";
        const t7 = try remote_hosts_store.derivedTurnId(arena, cmp_id, t7_sent);
        const s7 = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t7_sent,
            .prompt = "orchestration approval",
        }, cmp_token);
        if (s7.is_error) return error.T7SendFailed;

        // Revoke A's device on B while `t7` is running!
        var revoked = try client_b.call(access_protocol.METHOD_DAEMON_DEVICE_REVOKE, access_protocol.DeviceRevokeRequest{
            .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
            .device_id = rev_creds.device_id,
        });
        if (!revoked.response.isOk()) return error.T7RevokeFailed;

        // Next call returns `host_access_revoked`, task becomes `access_revoked` and delivers once.
        const after_rev = try callMcpTool(arena, io, "list_workspaces", .{ .host = "lightning" }, cmp_token);
        if (!after_rev.is_error or !std.mem.eql(u8, errorCodeOf(after_rev) orelse "", "host_access_revoked")) return error.T7DidNotReturnRevoked;
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t7, "access_revoked");
        try waitDeliveryCount(io, conn_a, t7, "access_revoked", 1);

        // No retry storm: subsequent ticks & calls send ZERO additional RPCs to B!
        const rpcs_after_latch = bridge.rpc_to_b_count.load(.acquire);
        _ = try sessionizer.runRemoteWatcherTick(runner_a.daemon(), true);
        _ = try sessionizer.runRemoteWatcherTick(runner_a.daemon(), true);
        const second_call = try callMcpTool(arena, io, "list_workspaces", .{ .host = "lightning" }, cmp_token);
        if (!second_call.is_error or !std.mem.eql(u8, errorCodeOf(second_call) orelse "", "host_access_revoked")) return error.T7LatchBroken;
        if (bridge.rpc_to_b_count.load(.acquire) != rpcs_after_latch) return error.T7RetryStormAfterRevocation;

        // Local work on A is unaffected!
        const local_ok = try callMcpTool(arena, io, "list_workspaces", EMPTY_OBJ, cmp_token);
        if (local_ok.is_error) return error.T7LocalWorkBroken;

        // Clean up `t7` on B so B's stub worker finishes cleanly on shutdown.
        _ = try client_b.call("chat.turn.cancel", .{ .turn_id = t7 });
        std.debug.print("remote_hosts_it: PASS T7 (revocation mid-task + no retry storm)\n", .{});
    }

    // =========================================================================
    // T11: Identity changed (0 RPCs) & instance_id recreated (open tasks -> lost)
    // =========================================================================
    {
        // 11a: Different runtime_id -> `host_identity_changed`, zero tool RPCs dispatched.
        const id_creds = try pairDeviceOnB(arena, &client_b, "Origin A Identity", null);
        const id_pid = try savePairedProfile(allocator, io, profiles_path, "lightning", id_creds.device_id, b_runtime_id, b_instance_id);
        defer allocator.free(id_pid);
        bridge.override_runtime_id = "ffffffffffffffffffffffffffffffff";
        try runner_a.daemon().remote_hosts.hydrateDeviceCredential(id_pid, id_creds.device_credential);
        try runner_a.daemon().remote_hosts.reloadProfiles(.foreground);

        const id_err = try callMcpTool(arena, io, "list_workspaces", .{ .host = "lightning" }, cmp_token);
        if (!id_err.is_error or !std.mem.eql(u8, errorCodeOf(id_err) orelse "", "host_identity_changed")) return error.T11RuntimeIdMismatchNotDetected;
        bridge.override_runtime_id = null;

        // 11b: Same runtime_id, recreated instance_id -> open tasks become `lost` with 1 delivery.
        const inst_pid = try savePairedProfile(allocator, io, profiles_path, "lightning", id_creds.device_id, b_runtime_id, b_instance_id);
        defer allocator.free(inst_pid);
        try runner_a.daemon().remote_hosts.hydrateDeviceCredential(inst_pid, id_creds.device_credential);
        try runner_a.daemon().remote_hosts.reloadProfiles(.foreground);
        try runner_a.daemon().remote_hosts.reloadProfiles(.background);

        const t11_sent = "remote-it-t11-lost";
        const t11 = try remote_hosts_store.derivedTurnId(arena, cmp_id, t11_sent);
        const s11 = try callMcpTool(arena, io, "send_chat_message", .{
            .host = "lightning",
            .workspace_id = "ws-b",
            .local_thread_id = remote_thread_t3,
            .parent_thread_id = cmp_thread,
            .turn_id = t11_sent,
            .prompt = "orchestration approval",
        }, cmp_token);
        if (s11.is_error) return error.T11SendFailed;

        // Simulate B recreating state with a new `instance_id` (same `runtime_id`).
        bridge.override_instance_id = "99999999999999999999999999999999";
        try waitRemoteTaskState(io, runner_a.daemon(), conn_a, t11, "lost");
        try waitDeliveryCount(io, conn_a, t11, "lost", 1);
        bridge.override_instance_id = null;
        _ = try client_b.call("chat.turn.cancel", .{ .turn_id = t11 });

        std.debug.print("remote_hosts_it: PASS T11 (identity changed + instance recreated)\n", .{});
    }

    // =========================================================================
    // T16: Pairing defaults (Full default, explicit Chat/Monitor preserved, reopen preserves scopes)
    // =========================================================================
    {
        var def_grant = try client_b.call(access_protocol.METHOD_DAEMON_PAIRING_GRANT_CREATE, access_protocol.PairingGrantCreateRequest{
            .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
            .label = "T16 Default",
        });
        if (!def_grant.response.isOk()) return error.T16DefaultGrantFailed;
        if (!std.mem.eql(u8, jsonStr(jsonObjField(def_grant.response.result, "preset")) orelse "", "full")) return error.T16DefaultNotFull;

        const mon_t16 = try pairDeviceOnB(arena, &client_b, "T16 Monitor", .monitor);
        const reopen_b = try zqlite.open(db_b_path, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode);
        defer reopen_b.close();
        var stored_mon = try access_store.getDevice(allocator, reopen_b, mon_t16.device_id);
        defer stored_mon.deinit(allocator);
        if (stored_mon.preset != .monitor) return error.T16MonitorNotPreserved;
        if ((stored_mon.scope_mask & access_protocol.scopeBit(.chat_write)) != 0) return error.T16MonitorWidened;

        std.debug.print("remote_hosts_it: PASS T16 (pairing defaults)\n", .{});
    }

    // =========================================================================
    // P1-P5: Mobile-assisted peer introductions (`peer.introduce.v1`) +
    //        sibling-process bearer eviction & HTTP 403 error-mapping regressions
    // =========================================================================
    {
        // Start from a clean profile file on A (no pre-existing A->B pairing!).
        try profile_store.saveAtPath(allocator, io, profiles_path, &.{});
        try runner_a.daemon().remote_hosts.reloadProfiles(.foreground);

        // Pair an Owner Phone (Full preset, device:write, uncapped) on BOTH A and B,
        // plus a Guest Phone (Chat preset, no device:write) on BOTH A and B.
        const phone_on_a = try pairDeviceOnB(arena, &client_a, "Owner Phone", .full);
        const phone_on_b = try pairDeviceOnB(arena, &client_b, "Owner Phone", .full);
        const guest_on_a = try pairDeviceOnB(arena, &client_a, "Guest Phone", .chat);
        const guest_on_b = try pairDeviceOnB(arena, &client_b, "Guest Phone", .chat);

        const a_status_resp = try client_a.call("core.status", EMPTY_OBJ);
        const a_runtime_id = jsonStr(jsonObjField(a_status_resp.response.result, "runtime_id")) orelse return error.P1MissingRuntimeIdA;

        // P0: A shared or legacy Full-preset pairing WITHOUT explicit host-owner
        // authorization (`daemon.access.peer_intro.authorize` or `allow_peer_intro: true`)
        // MUST fail closed for transitive introductions on BOTH Host A and Host B!
        {
            const unauth_st_b = try client_b.call(access_protocol.METHOD_PEER_INTRODUCE_STATUS, .{
                .device_id = phone_on_b.device_id,
            });
            if (!unauth_st_b.response.isOk()) return error.P0StatusFailed;
            const auth_flag = jsonObjField(unauth_st_b.response.result, "intro_authorized") orelse return error.P0MissingIntroAuthorized;
            if (auth_flag != .bool or auth_flag.bool) return error.P0LegacyFullShouldNotBeAuthorized;

            const unauth_grant = try client_b.call(access_protocol.METHOD_PEER_INTRODUCE_GRANT, .{
                .device_id = phone_on_b.device_id,
                .peer_runtime_id = a_runtime_id,
                .peer_label = "SLS",
                .preset = "full",
            });
            if (unauth_grant.response.isOk()) return error.P0UnauthFullGrantAllowed;

            const unauth_accept = try client_a.call(access_protocol.METHOD_PEER_INTRODUCE_ACCEPT, .{
                .device_id = phone_on_a.device_id,
                .target_runtime_id = b_runtime_id,
                .target_instance_id = b_instance_id,
                .target_label = "richetech",
                .grant_id = "11111111111111111111111111111111",
                .pairing_token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                .endpoints = &[_]struct { kind: []const u8, https_url: []const u8 }{
                    .{ .kind = "direct_https", .https_url = "https://richetech.tail.test" },
                },
            });
            if (unauth_accept.response.isOk()) return error.P0UnauthFullAcceptAllowed;

            // Guest/Chat device cannot be authorized for peer introductions even locally.
            const guest_auth = try client_b.call(access_protocol.METHOD_DAEMON_PEER_INTRO_AUTHORIZE, .{
                .device_id = guest_on_b.device_id,
                .authorized = true,
            });
            if (guest_auth.response.isOk()) return error.P0GuestAuthorizeAllowed;

            // Owner explicitly authorizes their phone on BOTH Host A and Host B.
            const auth_a = try client_a.call(access_protocol.METHOD_DAEMON_PEER_INTRO_AUTHORIZE, .{
                .device_id = phone_on_a.device_id,
                .authorized = true,
            });
            if (!auth_a.response.isOk()) return error.P0AuthorizeAFailed;
            const auth_b = try client_b.call(access_protocol.METHOD_DAEMON_PEER_INTRO_AUTHORIZE, .{
                .device_id = phone_on_b.device_id,
                .authorized = true,
            });
            if (!auth_b.response.isOk()) return error.P0AuthorizeBFailed;

            const auth_st_b = try client_b.call(access_protocol.METHOD_PEER_INTRODUCE_STATUS, .{
                .device_id = phone_on_b.device_id,
            });
            if (!auth_st_b.response.isOk()) return error.P0AuthStatusFailed;
            const auth_flag2 = jsonObjField(auth_st_b.response.result, "intro_authorized") orelse return error.P0MissingIntroAuthorizedAfter;
            if (auth_flag2 != .bool or !auth_flag2.bool) return error.P0NotAuthorizedAfterOptIn;
        }

        // P2a: Guest phone (Chat preset, lacking device:write) is refused fail-closed on BOTH B and A!
        {
            const g_grant = try client_b.call(access_protocol.METHOD_PEER_INTRODUCE_GRANT, .{
                .device_id = guest_on_b.device_id,
                .peer_runtime_id = a_runtime_id,
                .peer_label = "SLS",
            });
            if (g_grant.response.isOk()) return error.P2GuestGrantAllowed;

            const g_status = try client_a.call(access_protocol.METHOD_PEER_INTRODUCE_STATUS, .{
                .device_id = guest_on_a.device_id,
            });
            if (g_status.response.isOk()) return error.P2GuestStatusAllowed;
        }

        // P3: Offline / unreachable retry — B is offline when A tries to accept -> `unreachable`,
        // no profile saved; once B comes online, retry succeeds cleanly!
        {
            const grant_off = try client_b.call(access_protocol.METHOD_PEER_INTRODUCE_GRANT, .{
                .device_id = phone_on_b.device_id,
                .peer_runtime_id = a_runtime_id,
                .peer_label = "SLS",
                .preset = "full",
            });
            if (!grant_off.response.isOk()) return error.P3GrantFailed;
            const g_res = grant_off.response.result.?;
            const g_id = jsonStr(jsonObjField(g_res, "grant_id")) orelse return error.P3MissingGrantId;
            const g_tok = jsonStr(jsonObjField(g_res, "pairing_token")) orelse return error.P3MissingGrantTok;

            bridge.offline.store(true, .release);
            const acc_off = try client_a.call(access_protocol.METHOD_PEER_INTRODUCE_ACCEPT, .{
                .device_id = phone_on_a.device_id,
                .target_runtime_id = b_runtime_id,
                .target_instance_id = b_instance_id,
                .target_label = "richetech",
                .grant_id = g_id,
                .pairing_token = g_tok,
                .endpoints = &[_]struct { kind: []const u8, https_url: []const u8 }{
                    .{ .kind = "direct_https", .https_url = "https://richetech.tail.test" },
                },
            });
            bridge.offline.store(false, .release);
            if (!acc_off.response.isOk()) return error.P3AcceptOfflineCallFailed;
            if (!std.mem.eql(u8, jsonStr(jsonObjField(acc_off.response.result, "status")) orelse "", "unreachable")) {
                return error.P3ExpectedUnreachable;
            }
            // Retry with B online now succeeds!
            const acc_ok = try client_a.call(access_protocol.METHOD_PEER_INTRODUCE_ACCEPT, .{
                .device_id = phone_on_a.device_id,
                .target_runtime_id = b_runtime_id,
                .target_instance_id = b_instance_id,
                .target_label = "richetech",
                .grant_id = g_id,
                .pairing_token = g_tok,
                .endpoints = &[_]struct { kind: []const u8, https_url: []const u8 }{
                    .{ .kind = "direct_https", .https_url = "https://richetech.tail.test" },
                },
            });
            if (!acc_ok.response.isOk()) return error.P1AcceptFailed;
            const acc_res = acc_ok.response.result.?;
            if (!std.mem.eql(u8, jsonStr(jsonObjField(acc_res, "status")) orelse "", "paired")) return error.P1NotPaired;
            const peer_dev_id = jsonStr(jsonObjField(acc_res, "device_id")) orelse return error.P1MissingPeerDeviceId;
            // Independent peer identity: MUST NOT copy phone's device_id!
            if (std.mem.eql(u8, peer_dev_id, phone_on_b.device_id)) return error.P1CopiedPhoneDeviceId;

            // Idempotency: a second accept for the same runtime_id returns `already_paired`.
            const acc_dup = try client_a.call(access_protocol.METHOD_PEER_INTRODUCE_ACCEPT, .{
                .device_id = phone_on_a.device_id,
                .target_runtime_id = b_runtime_id,
                .target_instance_id = b_instance_id,
                .target_label = "richetech",
                .grant_id = g_id,
                .pairing_token = g_tok,
                .endpoints = &[_]struct { kind: []const u8, https_url: []const u8 }{
                    .{ .kind = "direct_https", .https_url = "https://richetech.tail.test" },
                },
            });
            if (!acc_dup.response.isOk() or !std.mem.eql(u8, jsonStr(jsonObjField(acc_dup.response.result, "status")) orelse "", "already_paired")) {
                return error.P1NotIdempotent;
            }

            // P1 E2E: Companion Juniper on A immediately discovers B, lists workspaces/threads,
            // AND reads a chat thread (`read_chat_thread`) through the newly introduced peer link!
            const p1_ws = try callMcpTool(arena, io, "list_workspaces", .{ .host = "richetech" }, cmp_token);
            if (p1_ws.is_error) return error.P1ListWorkspacesFailed;
            const p1_read = try callMcpTool(arena, io, "read_chat_thread", .{
                .host = "richetech",
                .workspace_id = "ws-b",
                .local_thread_id = "thread-b-read",
            }, cmp_token);
            if (p1_read.is_error) return error.P1ReadChatThreadFailed;

            // P5a: Sibling-process bearer eviction regression (simulate verde-gui evicting
            // verde-daemon's bearer right before `read_chat_thread` on an older 1-slot gateway!).
            // Must recover cleanly and NEVER falsely latch `host_access_revoked`!
            bridge.evict_bearer_once_on_rpc.store(true, .release);
            const p5_read = try callMcpTool(arena, io, "read_chat_thread", .{
                .host = "richetech",
                .workspace_id = "ws-b",
                .local_thread_id = "thread-b-read",
            }, cmp_token);
            if (p5_read.is_error) return error.P5BearerEvictionFalseRevocation;

            // P6: Post-restart `open_chat` -> 15s heartbeat + multi-eviction bearer churn ->
            // `send_chat_message` + `list_hosts` + `list_workspaces` + `list_chat_threads` regression.
            // Reproduces a sibling local process evicting verde-daemon's bearer across the 15s
            // heartbeat boundary (triggering mid-remint `!execution_ready` AND exhausting the 1-shot
            // `recoverStaleBearer` into `phase=failed, failure=authentication, reason=authentication_required`).
            // Neither `send_chat_message` nor subsequent read-only listings may wedge in `host_not_ready` / `connecting`!
            {
                const p6_open = try callMcpTool(arena, io, "open_chat", .{
                    .host = "richetech",
                    .workspace_id = "ws-b",
                    .provider = "codex",
                    .title = "P6 Regression Thread",
                }, cmp_token);
                if (p6_open.is_error) return error.P6OpenChatFailed;
                const p6_thread_id = jsonStr(jsonObjField(p6_open.payload, "local_thread_id")) orelse return error.P6MissingThreadId;

                // P6a: Advance clock past HEARTBEAT_INTERVAL_MS (15s) with realistic Tailscale-like
                // RPC/mint latency (30ms/60ms) and inject a bearer eviction right before
                // `send_chat_message`. `listPairedHostsAlloc` starts an async heartbeat that returns
                // 401 while `rawCallServiceLocked` hits `RuntimeRpcBusy`, triggering `recoverStaleBearer`
                // (`phase=.ready, execution_ready=false, failure=null`) mid-call!
                bridge.rpc_delay_ms.store(30, .release);
                bridge.access_delay_ms.store(60, .release);
                defer {
                    bridge.rpc_delay_ms.store(0, .release);
                    bridge.access_delay_ms.store(0, .release);
                    bridge.evict_bearer_rpc_remaining.store(0, .release);
                }
                clock.advance(16_000);
                bridge.evict_bearer_rpc_remaining.store(1, .release);
                const p6_turn_1_sent = "remote-it-p6-send-1";
                const p6_turn_1 = try remote_hosts_store.derivedTurnId(arena, cmp_id, p6_turn_1_sent);
                const p6_send_1 = try callMcpTool(arena, io, "send_chat_message", .{
                    .host = "richetech",
                    .workspace_id = "ws-b",
                    .local_thread_id = p6_thread_id,
                    .parent_thread_id = cmp_thread,
                    .turn_id = p6_turn_1_sent,
                    .prompt = "p6 post-open send across heartbeat eviction",
                }, cmp_token);
                if (p6_send_1.is_error) {
                    std.debug.print("P6a send_chat_message failed: code={s} body={s}\n", .{
                        errorCodeOf(p6_send_1) orelse "none",
                        p6_send_1.raw_text,
                    });
                    return error.P6SendAfterOpenFailed;
                }
                try waitTurnTerminalOnClient(io, &client_b, p6_turn_1);

                // P6b: Drive the runtime entry all the way into terminal `phase=failed,
                // failure=authentication, reason=authentication_required` (exhausting the 1-shot
                // `recoverStaleBearer` via sustained bearer 401s), confirm `list_hosts` does NOT
                // mislabel that failed lane as `"connecting"`, then clear the fault and verify
                // `list_workspaces`, `list_chat_threads`, `list_hosts`, and `send_chat_message`
                // ALL auto-recover cleanly without wedging in `host_not_ready` / `connecting`!
                bridge.rpc_delay_ms.store(0, .release);
                bridge.access_delay_ms.store(0, .release);
                bridge.evict_bearer_rpc_remaining.store(20, .release);
                var saw_failed_phase = false;
                var failed_reason_str: []const u8 = "";
                var wedge_attempts: usize = 0;
                while (wedge_attempts < 8) : (wedge_attempts += 1) {
                    clock.advance(16_000);
                    const lh = try callMcpTool(arena, io, "list_hosts", EMPTY_OBJ, cmp_token);
                    if (!lh.is_error) {
                        if (jsonObjField(lh.payload, "hosts")) |hosts_val| {
                            if (hosts_val == .array) {
                                for (hosts_val.array.items) |h| {
                                    if (std.mem.eql(u8, jsonStr(jsonObjField(h, "label")) orelse "", "richetech")) {
                                        const ph = jsonStr(jsonObjField(h, "phase")) orelse "";
                                        const ready = jsonBool(jsonObjField(h, "ready")) orelse false;
                                        if (std.mem.eql(u8, ph, "failed") and !ready) {
                                            saw_failed_phase = true;
                                            failed_reason_str = jsonStr(jsonObjField(h, "failure")) orelse "";
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if (saw_failed_phase) break;
                    try io.sleep(.fromMilliseconds(30), .awake);
                }
                if (!saw_failed_phase) return error.P6DidNotEnterFailedPhase;
                if (std.mem.eql(u8, failed_reason_str, "connecting")) {
                    std.debug.print("P6b failed lane falsely reported failure=connecting\n", .{});
                    return error.P6FailedLaneMislabeledConnecting;
                }
                if (!std.mem.eql(u8, failed_reason_str, "authentication_retry_required")) {
                    std.debug.print("P6b unexpected failure label on failed auth lane: {s}\n", .{failed_reason_str});
                    return error.P6UnexpectedAuthFailureReason;
                }

                // Fault clears (sibling finished heartbeating); advance past auth re-probe cooldown.
                bridge.evict_bearer_rpc_remaining.store(0, .release);
                clock.advance(5_000);

                // First call directly to `list_workspaces` (before `list_hosts`) MUST auto-recover!
                const p6_ws = try callMcpTool(arena, io, "list_workspaces", .{ .host = "richetech" }, cmp_token);
                if (p6_ws.is_error) {
                    std.debug.print("P6b list_workspaces after wedge failed: code={s} body={s}\n", .{
                        errorCodeOf(p6_ws) orelse "none",
                        p6_ws.raw_text,
                    });
                    return error.P6ListWorkspacesAfterWedgeFailed;
                }
                const p6_hosts = try callMcpTool(arena, io, "list_hosts", EMPTY_OBJ, cmp_token);
                if (p6_hosts.is_error) return error.P6ListHostsAfterWedgeFailed;
                var recovered_ready = false;
                if (jsonObjField(p6_hosts.payload, "hosts")) |hosts_val| {
                    if (hosts_val == .array) {
                        for (hosts_val.array.items) |h| {
                            if (std.mem.eql(u8, jsonStr(jsonObjField(h, "label")) orelse "", "richetech")) {
                                if (std.mem.eql(u8, jsonStr(jsonObjField(h, "phase")) orelse "", "ready") and (jsonBool(jsonObjField(h, "ready")) orelse false)) {
                                    recovered_ready = true;
                                }
                            }
                        }
                    }
                }
                if (!recovered_ready) return error.P6HostNotReadyAfterRecovery;
                const p6_threads = try callMcpTool(arena, io, "list_chat_threads", .{
                    .host = "richetech",
                    .workspace_id = "ws-b",
                }, cmp_token);
                if (p6_threads.is_error) {
                    std.debug.print("P6b list_chat_threads after wedge failed: code={s} body={s}\n", .{
                        errorCodeOf(p6_threads) orelse "none",
                        p6_threads.raw_text,
                    });
                    return error.P6ListThreadsAfterWedgeFailed;
                }
                const p6_turn_2_sent = "remote-it-p6-send-2";
                const p6_turn_2 = try remote_hosts_store.derivedTurnId(arena, cmp_id, p6_turn_2_sent);
                const p6_send_2 = try callMcpTool(arena, io, "send_chat_message", .{
                    .host = "richetech",
                    .workspace_id = "ws-b",
                    .local_thread_id = p6_thread_id,
                    .parent_thread_id = cmp_thread,
                    .turn_id = p6_turn_2_sent,
                    .prompt = "p6 follow-up send after wedge recovery",
                }, cmp_token);
                if (p6_send_2.is_error) {
                    std.debug.print("P6b send_chat_message after wedge failed: code={s} body={s}\n", .{
                        errorCodeOf(p6_send_2) orelse "none",
                        p6_send_2.raw_text,
                    });
                    return error.P6SendAfterWedgeFailed;
                }
                try waitTurnTerminalOnClient(io, &client_b, p6_turn_2);
                std.debug.print("remote_hosts_it: PASS P6 (open_chat + heartbeat/multi-eviction send_chat_message & wedged auth auto-recovery)\n", .{});
            }

            // P7: Mixed-build fallback (`chat.turn.tail` with `max_bytes`), oversized single RPC
            // non-wedging (`read_chat_thread` fallback + host stays ready), intentional incompatible
            // `protocol.major` rejection (`host_not_ready` / `unsupported`), and post-upgrade recovery.
            {
                // P7a: Mixed-build B without `companion.remote_hosts.v1` + oversized `read_chat_thread`
                // response (> 1 MiB) must fall back to compact read and NEVER wedge the host in
                // `host_not_ready` / `unsupported`.
                bridge.strip_new_capabilities.store(true, .release);
                bridge.tail_calls_without_max_bytes.store(0, .release);
                bridge.tail_calls_with_max_bytes.store(0, .release);
                defer {
                    bridge.strip_new_capabilities.store(false, .release);
                    bridge.override_protocol_major.store(0, .release);
                    bridge.oversize_next_unbounded_thread_get.store(false, .release);
                }

                // Refresh cached capabilities so A observes the mixed-build B capability set.
                runner_a.daemon().remote_hosts.invalidateHostCache(
                    (try runner_a.daemon().remote_hosts.listPairedHostsAlloc(arena, false))[0].profile_id,
                    false,
                );
                _ = try callMcpTool(arena, io, "list_hosts", EMPTY_OBJ, cmp_token);

                // Trigger an oversized (> 1 MiB) `chat.thread.get` on `read_chat_thread`; A must
                // automatically fall back to compact read AND keep B ready for `list_workspaces`.
                bridge.oversize_next_unbounded_thread_get.store(true, .release);
                const p7_read = try callMcpTool(arena, io, "read_chat_thread", .{
                    .host = "richetech",
                    .workspace_id = "ws-b",
                    .local_thread_id = "thread-b-read",
                }, cmp_token);
                if (p7_read.is_error) {
                    std.debug.print("P7a read_chat_thread failed after oversized primary: {s}\n", .{p7_read.raw_text});
                    return error.P7OversizedReadFailed;
                }
                const p7_ws_after_big = try callMcpTool(arena, io, "list_workspaces", .{ .host = "richetech" }, cmp_token);
                if (p7_ws_after_big.is_error) {
                    std.debug.print("P7a list_workspaces wedged after oversized RPC: {s}\n", .{p7_ws_after_big.raw_text});
                    return error.P7HostWedgedAfterOversizedRpc;
                }

                // Remote `tail_chat_turn` and watcher fallback `chat.turn.tail` MUST send `max_bytes`.
                const p7_tail = try callMcpTool(arena, io, "tail_chat_turn", .{
                    .host = "richetech",
                    .turn_id = "remote-it-p6-send-2",
                }, cmp_token);
                if (p7_tail.is_error) return error.P7TailChatTurnFailed;
                if (bridge.tail_calls_without_max_bytes.load(.acquire) != 0 or
                    bridge.tail_calls_with_max_bytes.load(.acquire) == 0)
                {
                    return error.P7UnboundedRemoteTailCall;
                }

                // P7b: Intentional incompatible `protocol.major = 99` MUST fail heartbeat/handshake
                // and reject `list_workspaces` with `host_not_ready` / `reason = "unsupported"`,
                // `retryable = false`!
                bridge.override_protocol_major.store(99, .release);
                var saw_unsupported = false;
                var incompat_attempts: usize = 0;
                while (incompat_attempts < 6) : (incompat_attempts += 1) {
                    clock.advance(16_000);
                    const ws_incompat = try callMcpTool(arena, io, "list_workspaces", .{ .host = "richetech" }, cmp_token);
                    if (ws_incompat.is_error) {
                        const err_obj = jsonObjField(ws_incompat.payload, "error");
                        const code = jsonStr(jsonObjField(err_obj, "code")) orelse "";
                        const reason = jsonStr(jsonObjField(err_obj, "reason")) orelse "";
                        const retryable = jsonBool(jsonObjField(err_obj, "retryable")) orelse true;
                        if (std.mem.eql(u8, code, "host_not_ready") and
                            std.mem.eql(u8, reason, "unsupported") and
                            !retryable)
                        {
                            saw_unsupported = true;
                            break;
                        }
                    }
                    try io.sleep(.fromMilliseconds(30), .awake);
                }
                if (!saw_unsupported) return error.P7IncompatibleVersionNotRejected;

                // Even after advancing past protocol re-probe cooldown, while B still advertises
                // `protocol.major = 99`, it MUST stay rejected!
                clock.advance(6_000);
                const ws_still_incompat = try callMcpTool(arena, io, "list_workspaces", .{ .host = "richetech" }, cmp_token);
                if (!ws_still_incompat.is_error or !std.mem.eql(u8, errorCodeOf(ws_still_incompat) orelse "", "host_not_ready")) {
                    return error.P7IncompatibleVersionAcceptedAfterCooldown;
                }

                // P7c: Once B upgrades back to compatible `protocol.major = 1`, after cooldown A
                // auto-recovers without restarting Daemon A and serves `list_workspaces` + `read_chat_thread`.
                bridge.override_protocol_major.store(0, .release);
                clock.advance(6_000);
                const ws_recovered = try callMcpTool(arena, io, "list_workspaces", .{ .host = "richetech" }, cmp_token);
                if (ws_recovered.is_error) {
                    std.debug.print("P7c list_workspaces failed to recover after upgrade: {s}\n", .{ws_recovered.raw_text});
                    return error.P7ProtocolRecoveryFailed;
                }
                const read_recovered = try callMcpTool(arena, io, "read_chat_thread", .{
                    .host = "richetech",
                    .workspace_id = "ws-b",
                    .local_thread_id = "thread-b-read",
                }, cmp_token);
                if (read_recovered.is_error) {
                    std.debug.print("P7c read_chat_thread failed after recovery: {s}\n", .{read_recovered.raw_text});
                    return error.P7ReadAfterRecoveryFailed;
                }
                std.debug.print("remote_hosts_it: PASS P7 (mixed-build bounded tail, oversized RPC non-wedging, incompatible version rejection & post-upgrade recovery)\n", .{});
            }

            // P4a: Intentional revocation of A's peer device on B sticks!
            const rev_peer = try client_b.call(access_protocol.METHOD_DAEMON_DEVICE_REVOKE, access_protocol.DeviceRevokeRequest{
                .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
                .device_id = peer_dev_id,
            });
            if (!rev_peer.response.isOk()) return error.P4RevokeFailed;

            // Non-forced peer.introduce.grant on B MUST return `peer_revoked` and mint NO grant!
            const blocked_grant = try client_b.call(access_protocol.METHOD_PEER_INTRODUCE_GRANT, .{
                .device_id = phone_on_b.device_id,
                .peer_runtime_id = a_runtime_id,
                .peer_label = "SLS",
            });
            if (!blocked_grant.response.isOk()) return error.P4BlockedGrantCallFailed;
            if (!std.mem.eql(u8, jsonStr(jsonObjField(blocked_grant.response.result, "status")) orelse "", "peer_revoked")) {
                return error.P4RevocationDidNotStick;
            }
            if (jsonObjField(blocked_grant.response.result, "grant_id") != null) return error.P4MintedGrantWhileRevoked;

            // P2b + P4b + P5b: Explicit `force_reintroduce = true` with scoped `monitor` preset
            // clears the tombstone and mints a read-only Monitor peer credential.
            // HTTP 403 (`error.PermissionDenied`) on `open_chat` must return `host_permission_denied`,
            // NEVER `host_access_revoked`, and subsequent `read_chat_thread` must STILL succeed!
            const forced_grant = try client_b.call(access_protocol.METHOD_PEER_INTRODUCE_GRANT, .{
                .device_id = phone_on_b.device_id,
                .peer_runtime_id = a_runtime_id,
                .peer_label = "SLS",
                .preset = "monitor",
                .force_reintroduce = true,
            });
            if (!forced_grant.response.isOk()) return error.P4ForcedGrantFailed;
            const fg_res = forced_grant.response.result.?;
            if (!std.mem.eql(u8, jsonStr(jsonObjField(fg_res, "status")) orelse "", "issued")) return error.P4ForcedGrantNotGranted;

            const forced_acc = try client_a.call(access_protocol.METHOD_PEER_INTRODUCE_ACCEPT, .{
                .device_id = phone_on_a.device_id,
                .target_runtime_id = b_runtime_id,
                .target_instance_id = b_instance_id,
                .target_label = "richetech",
                .grant_id = jsonStr(jsonObjField(fg_res, "grant_id")).?,
                .pairing_token = jsonStr(jsonObjField(fg_res, "pairing_token")).?,
                .endpoints = &[_]struct { kind: []const u8, https_url: []const u8 }{
                    .{ .kind = "direct_https", .https_url = "https://richetech.tail.test" },
                },
                .force_reintroduce = true,
            });
            if (!forced_acc.response.isOk() or !std.mem.eql(u8, jsonStr(jsonObjField(forced_acc.response.result, "status")) orelse "", "paired")) {
                return error.P4ForcedAcceptFailed;
            }

            bridge.return_403_on_scope_denial.store(true, .release);
            defer bridge.return_403_on_scope_denial.store(false, .release);
            const mon_open = try callMcpTool(arena, io, "open_chat", .{
                .host = "richetech",
                .workspace_id = "ws-b",
                .provider = "codex",
            }, cmp_token);
            if (!mon_open.is_error or !std.mem.eql(u8, errorCodeOf(mon_open) orelse "", "host_permission_denied")) {
                return error.P5Http403NotPermissionDenied;
            }
            // Connection stays healthy and NOT falsely latched revoked: read_chat_thread still works!
            const mon_read = try callMcpTool(arena, io, "read_chat_thread", .{
                .host = "richetech",
                .workspace_id = "ws-b",
                .local_thread_id = "thread-b-read",
            }, cmp_token);
            if (mon_read.is_error) return error.P5ReadFailedAfter403;

            // P4c: Outbound profile deletion on A is automatically detected and tombstoned!
            try profile_store.saveAtPath(allocator, io, profiles_path, &.{});
            const a_st = try client_a.call(access_protocol.METHOD_PEER_INTRODUCE_STATUS, .{
                .device_id = phone_on_a.device_id,
            });
            if (!a_st.response.isOk()) return error.P4OutboundStatusFailed;
            const g_after_del = try client_b.call(access_protocol.METHOD_PEER_INTRODUCE_GRANT, .{
                .device_id = phone_on_b.device_id,
                .peer_runtime_id = a_runtime_id,
                .peer_label = "SLS",
            });
            if (!g_after_del.response.isOk()) return error.P4OutboundGrantFailed;
            const acc_blocked = try client_a.call(access_protocol.METHOD_PEER_INTRODUCE_ACCEPT, .{
                .device_id = phone_on_a.device_id,
                .target_runtime_id = b_runtime_id,
                .target_instance_id = b_instance_id,
                .target_label = "richetech",
                .grant_id = jsonStr(jsonObjField(g_after_del.response.result, "grant_id")).?,
                .pairing_token = jsonStr(jsonObjField(g_after_del.response.result, "pairing_token")).?,
                .endpoints = &[_]struct { kind: []const u8, https_url: []const u8 }{
                    .{ .kind = "direct_https", .https_url = "https://richetech.tail.test" },
                },
            });
            if (!acc_blocked.response.isOk() or !std.mem.eql(u8, jsonStr(jsonObjField(acc_blocked.response.result, "status")) orelse "", "peer_revoked")) {
                return error.P4OutboundRemovalDidNotStick;
            }
        }

        std.debug.print("remote_hosts_it: PASS P1-P5 (mobile peer introductions, scoping, guest rejection, offline retry, revocations, 403 & bearer eviction)\n", .{});
    }

    std.debug.print("headless-daemon-it: remote_hosts passed (T1-T19 + P1-P5)\n", .{});
}
