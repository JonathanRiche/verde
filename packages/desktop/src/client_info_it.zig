//! Hermetic `device.client_info.v1` scenario (`VERDE_IT_SCENARIO=client_info`).
//!
//! One isolated in-process daemon (stub provider, temporary store). A fake
//! phone pairs through the daemon's real pairing RPCs and talks through the
//! production gateway (`paired_clients.Manager.forward`), which injects the
//! authenticated `device_id` into `device.client_info.report` and stamps
//! `_gateway_actor` on `chat.turn.start`. A companion-style caller token for
//! the thread then reads `get_client_info` through the real MCP handler.

const std = @import("std");
const headless = @import("headless");
const platform_ipc = @import("platform/ipc.zig");
const platform_runtime = @import("platform_runtime");
const sessionizer = @import("terminal/sessionizer.zig");
const cli_main = @import("cli/main.zig");
const mcp_http = @import("mcp/http_server.zig");
const caller_token = @import("daemon/caller_token.zig");
const paired_clients = @import("web_gateway_paired_clients");

const access_protocol = headless.access_protocol;
const EMPTY_OBJ: struct {} = .{};

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const Runner = struct {
    allocator: std.mem.Allocator,
    pref_path: []u8,
    stop_requested: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(allocator: std.mem.Allocator, pref_path: []const u8) !*Runner {
        const self = try allocator.create(Runner);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .pref_path = try allocator.dupe(u8, pref_path) };
        errdefer allocator.free(self.pref_path);
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
        const deadline = platform_runtime.unixTimestampMs() + 15_000;
        while (!self.ready.load(.acquire)) {
            if (self.failed.load(.acquire)) return error.TestDaemonStartFailed;
            if (platform_runtime.unixTimestampMs() >= deadline) return error.TestDaemonStartTimeout;
            platform_runtime.sleepMillis(5);
        }
        return self;
    }

    fn threadMain(self: *Runner) void {
        sessionizer.runDaemonForTest(self.allocator, self.pref_path, &self.stop_requested, self, onConfigure, .{ .context = self, .notify = onReady }) catch |err| {
            std.debug.print("client_info_it daemon failed: {s}\n", .{@errorName(err)});
            self.failed.store(true, .release);
        };
    }

    fn onConfigure(_: *anyopaque, _: *sessionizer.Daemon) !void {}

    fn onReady(raw: *anyopaque) !void {
        const self: *Runner = @ptrCast(@alignCast(raw));
        self.ready.store(true, .release);
    }

    fn stopAndDestroy(self: *Runner) void {
        self.stop_requested.store(true, .release);
        if (sessionizer.defaultSocketPath(self.allocator, self.pref_path)) |endpoint| {
            defer self.allocator.free(endpoint);
            platform_ipc.wake(self.allocator, endpoint, .{ .max_message_bytes = 8 * 1024 * 1024, .max_response_bytes = 8 * 1024 * 1024, .timeout_ms = 5_000 });
        } else |_| {}
        if (self.thread) |t| t.join();
        self.allocator.free(self.pref_path);
        self.allocator.destroy(self);
    }
};

const Direct = struct {
    allocator: std.mem.Allocator,
    endpoint: []const u8,

    fn send(ctx: *anyopaque, request_json: []const u8) anyerror![]u8 {
        const self: *Direct = @ptrCast(@alignCast(ctx));
        return self.raw(request_json);
    }

    fn raw(self: *Direct, request_json: []const u8) ![]u8 {
        return platform_ipc.requestAlloc(self.allocator, self.endpoint, request_json, .{ .max_message_bytes = 8 * 1024 * 1024, .max_response_bytes = 8 * 1024 * 1024, .timeout_ms = 15_000 });
    }

    fn client(self: *Direct) headless.Client {
        return headless.Client.init(self.allocator, self, send);
    }

    /// `paired_clients.Manager.forward` daemon adapter.
    pub const CallResult = struct { json: []u8 };
    pub fn callRaw(self: *Direct, request_json: []const u8) !CallResult {
        return .{ .json = try self.raw(request_json) };
    }
};

fn field(v: ?std.json.Value, key: []const u8) ?std.json.Value {
    const value = v orelse return null;
    if (value != .object) return null;
    return value.object.get(key);
}

fn str(v: ?std.json.Value) ?[]const u8 {
    const value = v orelse return null;
    return if (value == .string) value.string else null;
}

fn pair(arena: std.mem.Allocator, client: *headless.Client, label: []const u8) ![]const u8 {
    var created = try client.call(access_protocol.METHOD_DAEMON_PAIRING_GRANT_CREATE, access_protocol.PairingGrantCreateRequest{
        .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
        .label = label,
        .preset = .full,
    });
    if (!created.response.isOk()) return error.PairCreateFailed;
    var exchanged = try client.call(access_protocol.METHOD_DAEMON_PAIRING_EXCHANGE, .{
        .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION,
        .grant_id = str(field(created.response.result, "grant_id")).?,
        .pairing_token = str(field(created.response.result, "pairing_token")).?,
        .device_label = label,
    });
    if (!exchanged.response.isOk()) return error.PairExchangeFailed;
    return arena.dupe(u8, str(field(exchanged.response.result, "device_id")).?);
}

/// The text of an MCP tool result, parsed; `ok:true` envelopes are unwrapped.
fn mcpTool(arena: std.mem.Allocator, io: std.Io, tool: []const u8, arguments: anytype, token: ?[]const u8) !struct { value: std.json.Value, text: []const u8 } {
    const body = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 1, .method = "tools/call", .params = .{ .name = tool, .arguments = arguments } }, .{});
    const reply = (try cli_main.handleMcpHttpRequest(arena, io, body, .{
        .protocol_version = mcp_http.MODERN_PROTOCOL_VERSION,
        .client_name = "client-info-it",
        .owner = "client-info-it",
        .caller_token = token,
    })) orelse return error.McpNoReply;
    const outer = try std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{});
    const content = field(field(outer, "result"), "content") orelse return error.McpMissingContent;
    const text = str(field(content.array.items[0], "text")) orelse return error.McpMissingText;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    if (field(parsed, "ok")) |ok| if (ok == .bool and !ok.bool) {
        std.debug.print("client_info_it: tool error {s}\n", .{text});
        return error.McpToolFailed;
    };
    return .{ .value = field(parsed, "result") orelse parsed, .text = text };
}

fn waitTurn(io: std.Io, client: *headless.Client, turn_id: []const u8) !void {
    const deadline = platform_runtime.unixTimestampMs() + 10_000;
    while (true) {
        var tail = try client.call("chat.turn.tail", .{ .turn_id = turn_id });
        if (tail.response.isOk()) {
            const status = str(field(tail.response.result, "status")) orelse "";
            if (std.mem.eql(u8, status, "completed") or std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "aborted")) return;
        }
        if (platform_runtime.unixTimestampMs() >= deadline) return error.WaitTurnTimeout;
        try io.sleep(.fromMilliseconds(15), .awake);
    }
}

fn expectEq(expected: []const u8, actual: ?[]const u8) !void {
    if (actual == null or !std.mem.eql(u8, expected, actual.?)) {
        std.debug.print("client_info_it: expected {s}, got {s}\n", .{ expected, actual orelse "(null)" });
        return error.ClientInfoMismatch;
    }
}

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

    const pref = try std.fs.path.join(arena, &.{ root_dir, "daemon" });
    try std.Io.Dir.cwd().createDirPath(io, pref);
    // `cli_main.handleMcpHttpRequest` reaches this daemon's isolated socket.
    try installEndpointFn(allocator, pref);
    var runner = try Runner.start(allocator, pref);
    defer runner.stopAndDestroy();
    var direct: Direct = .{ .allocator = arena, .endpoint = try sessionizer.defaultSocketPath(arena, pref) };
    var client = direct.client();

    // Capability is advertised.
    var caps = try client.call("core.capabilities", EMPTY_OBJ);
    if (!caps.response.isOk()) return error.ClientInfoCapabilities;
    const names = field(caps.response.result, "runtime_capabilities") orelse return error.ClientInfoCapabilities;
    for (names.array.items) |name| {
        if (std.mem.eql(u8, name.string, headless.protocol.DEVICE_CLIENT_INFO_CAPABILITY)) break;
    } else return error.ClientInfoCapabilityMissing;

    // Seed a workspace with a repository binding and a thread for the conversation.
    var status = try client.call("core.status", EMPTY_OBJ);
    const runtime_id = try arena.dupe(u8, (try client.decodeStatus(&status)).runtime_id);
    var reg = try client.call(headless.registry.METHOD_DAEMON_CLIENT_REGISTER, .{ .persistent = false });
    const cid = (try client.decodeClientRegister(&reg)).client_id;
    _ = try client.call(headless.store.METHOD_WORKSPACE_UPSERT, headless.store.WorkspaceUpsertRequest{
        .mutation = .{ .request_key = "ci-ws", .client_id = cid },
        .workspace = .{ .workspace_id = "ws-ci", .label = "Client Info", .path = pref },
    });
    _ = try client.call(headless.store.METHOD_WORKSPACE_REPOSITORY_UPSERT, headless.store.WorkspaceRepositoryUpsertRequest{
        .mutation = .{ .request_key = "ci-repo", .client_id = cid },
        .workspace_id = "ws-ci",
        .repository = .{ .repository_id = "primary", .label = "Primary" },
    });
    _ = try client.call(headless.store.METHOD_WORKSPACE_REPOSITORY_BINDING_UPSERT, headless.store.WorkspaceRepositoryBindingUpsertRequest{
        .mutation = .{ .request_key = "ci-bind", .client_id = cid },
        .workspace_id = "ws-ci",
        .repository_id = "primary",
        .binding = .{ .runtime_id = runtime_id, .root_path = pref },
    });

    const phone = try pair(arena, &client, "Pixel 9");
    _ = try pair(arena, &client, "Old iPad"); // never reports: an older app
    var claims: paired_clients.auth.PairClaims = .{ .device_id = undefined, .scope_mask = 0xffff, .deadline_ms = std.math.maxInt(i64) };
    @memcpy(&claims.device_id, phone[0..32]);
    claims.scope_mask = try access_protocol.scopeMask(access_protocol.PairingPreset.full.scopes());
    var gateway: paired_clients.Manager = .{};

    // 1. The phone reports through the gateway; a forged device_id is replaced.
    const report = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 1, .method = access_protocol.METHOD_DEVICE_CLIENT_INFO_REPORT, .params = .{
        .device_id = "forged-other-device-forged-other",
        .platform = "android",
        .app_version = "0.9.3",
        .build = "93",
        .os_version = "Android 15 (API 35)",
        .device_model = "Pixel 9",
        .locale = "en-US",
        .settings = .{ .notification_permission = "denied", .app_lock_enabled = false, .battery_optimized = true, .companion_bubble = true },
    } }, .{});
    const accepted = try gateway.forward(arena, io, claims, report, &direct);
    if (std.mem.indexOf(u8, accepted, "\"accepted\":true") == null) {
        std.debug.print("client_info_it: report refused {s}\n", .{accepted});
        return error.ClientInfoReportRefused;
    }
    // 2. Sensitive or unknown keys are refused whole.
    const sneaky = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 2, .method = access_protocol.METHOD_DEVICE_CLIENT_INFO_REPORT, .params = .{
        .platform = "android",
        .app_version = "0.9.4",
        .build = "94",
        .send_token = "secret-send-token",
    } }, .{});
    const refused = try gateway.forward(arena, io, claims, sneaky, &direct);
    if (std.mem.indexOf(u8, refused, "invalid_params") == null) return error.ClientInfoSensitiveAccepted;

    // 3. A turn on the conversation starts from the phone (gateway-stamped actor).
    const start = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 3, .method = "chat.turn.start", .params = .{
        .turn_id = "ci-turn-1",
        .workspace_id = "ws-ci",
        .repository_id = "primary",
        .local_thread_id = "ci-thread",
        .prompt = "Is my phone on the latest build?",
        .thread_title = "Phone check",
        .provider = "codex",
        .harness = "local_cli",
    } }, .{});
    _ = try gateway.forward(arena, io, claims, start, &direct);
    try waitTurn(io, &client, "ci-turn-1");

    // 4. The conversation's caller reads the originating phone.
    const token = try caller_token.mintAlloc(arena, "ws-ci", "ci-thread");
    const current = try mcpTool(arena, io, "get_client_info", .{ .caller_token = token }, token);
    try expectEq("device", str(field(current.value, "origin")));
    const device = field(current.value, "device");
    try expectEq("Pixel 9", str(field(device, "label")));
    try expectEq("current", str(field(device, "status")));
    try expectEq("android", str(field(device, "platform")));
    try expectEq("0.9.3", str(field(device, "app_version")));
    try expectEq("93", str(field(device, "build")));
    try expectEq("denied", str(field(field(device, "settings"), "notification_permission")));
    std.debug.print("client_info_it: sample get_client_info {s}\n", .{current.text});

    // 5. all: every paired device; the silent one is `unknown`. No ids or secrets leak.
    const everyone = try mcpTool(arena, io, "get_client_info", .{ .caller_token = token, .all = true }, token);
    const devices = field(everyone.value, "devices") orelse return error.ClientInfoNoDevices;
    if (devices.array.items.len != 2) return error.ClientInfoDeviceCount;
    var saw_unknown = false;
    for (devices.array.items) |item| {
        if (std.mem.eql(u8, str(field(item, "label")) orelse "", "Old iPad")) {
            try expectEq("unknown", str(field(item, "status")));
            saw_unknown = true;
        }
    }
    if (!saw_unknown) return error.ClientInfoUnknownMissing;
    if (std.mem.indexOf(u8, everyone.text, phone) != null or std.mem.indexOf(u8, everyone.text, "secret-send-token") != null or
        std.mem.indexOf(u8, everyone.text, "0.9.4") != null) return error.ClientInfoLeak;
    std.debug.print("client_info_it: sample get_client_info all {s}\n", .{everyone.text});

    // 6. Paired sessions may not read it; revocation deletes the record.
    const read_as_phone = try std.json.Stringify.valueAlloc(arena, .{ .jsonrpc = "2.0", .id = 4, .method = "device.client_info.get", .params = .{ .all = true } }, .{});
    if (access_protocol.requiredScopeMaskForRpc("device.client_info.get") != null) return error.ClientInfoReadablePaired;
    _ = read_as_phone;
    var revoked = try client.call(access_protocol.METHOD_DAEMON_DEVICE_REVOKE, .{ .access_protocol_version = access_protocol.ACCESS_PROTOCOL_VERSION, .device_id = phone });
    if (!revoked.response.isOk()) return error.ClientInfoRevokeFailed;
    const after = try mcpTool(arena, io, "get_client_info", .{ .caller_token = token }, token);
    if (field(after.value, "device") != null) return error.ClientInfoSurvivedRevoke;
    std.debug.print("client_info_it: PASS report, provenance, get_client_info, unknown, revoke\n", .{});
}
