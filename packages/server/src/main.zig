//! Account-free operator CLI for a standalone Verde runtime.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const config = @import("config.zig");
const service = @import("service.zig");
const supervisor = @import("supervisor.zig");
const tailscale = @import("tailscale.zig");
const oidc = @import("oidc.zig");
const desktop_gateway = @import("desktop_gateway.zig");
const qr = @import("verde_qr");

const VERSION: []const u8 = build_options.version;
const PUBLIC_READINESS_REQUEST_TIMEOUT_MS: u32 = 2_000;
const PUBLIC_READINESS_ATTEMPTS: usize = 15;
/// Universal link / Android App Link prefix for phone pairing. Opening it in a
/// phone browser never sends the fragment (the one-time code) to the server.
const APP_LINK_PAIR_BASE: []const u8 = "https://verdeai.dev/pair";
/// The pair App Link is about 180 bytes; 20 leaves room for long hosts
/// while staying scannable from a terminal.
const PAIR_QR_MAX_VERSION: u8 = 20;

const Resolved = struct {
    allocator: std.mem.Allocator,
    artifacts: service.ArtifactPaths,
    runtime: service.RuntimePaths,

    fn deinit(self: *Resolved) void {
        self.allocator.free(self.artifacts.server);
        self.allocator.free(self.artifacts.daemon);
        self.allocator.free(self.artifacts.web);
        self.allocator.free(self.artifacts.static_dir);
        self.allocator.free(self.artifacts.provider_bridge);
        self.allocator.free(self.runtime.data_dir);
        self.allocator.free(self.runtime.token_file);
        self.allocator.free(self.runtime.unit_dir);
        self.allocator.free(self.runtime.state_dir);
    }
};

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        writeStderr(init.io, "verde-server: {s}\n", .{errorMessage(err)}) catch {};
        std.process.exit(exitCode(err));
    };
}

fn run(init: std.process.Init) !void {
    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer iterator.deinit();
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(init.gpa);
    while (iterator.next()) |arg| try argv.append(init.gpa, arg);

    var options = try config.parse(init.gpa, argv.items);
    defer config.deinit(&options, init.gpa);
    if (options.command == .help) return printHelp(init.io);
    if (options.command == .version) return writeStdout(init.io, "verde-server {s}\n", .{VERSION});

    var resolved = try resolve(init.gpa, init.io, init.environ_map, options);
    defer resolved.deinit();
    dispatch(init, resolved, options) catch |err| {
        // The desktop Remote access switch reads one stable JSON line; the
        // collision, gateway-blocked, and permission-denied paths already
        // printed their own structured diagnostic objects.
        if (options.json and jsonFailureCommand(options) and
            err != error.TailscaleServeConflict and
            err != error.DesktopGatewayBlocked and
            err != error.TailscalePermissionDeniedHandled)
        {
            emitJsonFailure(init.io, init.gpa, err) catch {};
        }
        return err;
    };
}

fn dispatch(init: std.process.Init, resolved: Resolved, options: config.Options) !void {
    switch (options.command) {
        .init => try runInit(init.io, init.gpa, resolved),
        .serve => if (options.desktop)
            try runDesktopServe(init.io, init.gpa, init.environ_map, resolved, options)
        else
            try runServe(init.io, init.gpa, resolved, options),
        .status => try runStatus(init.io, init.gpa, resolved, options.json),
        .pair_create, .pair_list, .pair_revoke, .device_list, .device_revoke => try runDelegate(init.io, init.gpa, resolved, options),
        .tailscale_doctor => try runTailscaleDoctor(init.io, init.gpa, resolved, options),
        .connect => try runConnect(init.io, init.gpa, init.environ_map, resolved, options),
        .connect_status => try runConnectLifecycle(init.io, init.gpa, resolved, options),
        .connect_unlink, .connect_logout => try runConnectRemoval(init.io, init.gpa, init.environ_map, resolved, options),
        .service_install => try serviceInstall(init.io, init.gpa, resolved, options),
        .service_status => try serviceStatus(init.io, init.gpa, resolved, options.json),
        .service_update => try serviceUpdate(init.io, init.gpa, resolved),
        .service_uninstall => if (options.desktop)
            try desktopUninstall(init.io, init.gpa, init.environ_map, resolved, options)
        else
            try serviceUninstall(init.io, init.gpa, resolved, options.json),
        .version, .help => unreachable,
    }
}

fn resolve(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, options: config.Options) !Resolved {
    const executable = try std.process.executablePathAlloc(io, allocator);
    errdefer allocator.free(executable);
    const bin_dir = std.fs.path.dirname(executable) orelse return error.InvalidArtifactLayout;
    const root = std.fs.path.dirname(bin_dir) orelse return error.InvalidArtifactLayout;
    const daemon = try std.fs.path.join(allocator, &.{ bin_dir, "verde-daemon" });
    errdefer allocator.free(daemon);
    const web = try std.fs.path.join(allocator, &.{ bin_dir, "verde-web" });
    errdefer allocator.free(web);
    const static_dir = try std.fs.path.join(allocator, &.{ root, "share", "verde", "web" });
    errdefer allocator.free(static_dir);
    const provider_bridge = try std.fs.path.join(allocator, &.{ root, "share", "verde", "provider_bridge.mjs" });
    errdefer allocator.free(provider_bridge);

    const home = env.get("HOME") orelse return error.HomeUnavailable;
    const data_dir = if (options.data_dir) |path|
        try allocator.dupe(u8, path)
    else if (options.desktop)
        try desktop_gateway.defaultDataDirAlloc(allocator, env)
    else if (env.get("XDG_DATA_HOME")) |xdg|
        try std.fs.path.join(allocator, &.{ xdg, "verde", "runtime" })
    else
        try std.fs.path.join(allocator, &.{ home, ".local", "share", "verde", "runtime" });
    errdefer allocator.free(data_dir);
    const token_file = if (options.token_file) |path|
        try allocator.dupe(u8, path)
    else if (env.get("XDG_CONFIG_HOME")) |xdg|
        try std.fs.path.join(allocator, &.{ xdg, "verde", "web-token" })
    else
        try std.fs.path.join(allocator, &.{ home, ".config", "verde", "web-token" });
    errdefer allocator.free(token_file);
    const config_home = env.get("XDG_CONFIG_HOME") orelse try std.fs.path.join(allocator, &.{ home, ".config" });
    defer if (env.get("XDG_CONFIG_HOME") == null) allocator.free(config_home);
    const state_home = env.get("XDG_STATE_HOME") orelse try std.fs.path.join(allocator, &.{ home, ".local", "state" });
    defer if (env.get("XDG_STATE_HOME") == null) allocator.free(state_home);
    const unit_dir = if (builtin.os.tag == .macos)
        try std.fs.path.join(allocator, &.{ home, "Library", "LaunchAgents" })
    else
        try std.fs.path.join(allocator, &.{ config_home, "systemd", "user" });
    errdefer allocator.free(unit_dir);
    const base_state_dir = try std.fs.path.join(allocator, &.{ state_home, "verde-server" });
    defer allocator.free(base_state_dir);
    const state_dir = if (options.desktop) blk: {
        const default_desktop_dir = try desktop_gateway.defaultDataDirAlloc(allocator, env);
        defer allocator.free(default_desktop_dir);
        break :blk try desktop_gateway.scopedStateDirAlloc(allocator, base_state_dir, data_dir, default_desktop_dir);
    } else try allocator.dupe(u8, base_state_dir);
    errdefer allocator.free(state_dir);

    return .{
        .allocator = allocator,
        .artifacts = .{
            .server = executable,
            .daemon = daemon,
            .web = web,
            .static_dir = static_dir,
            .provider_bridge = provider_bridge,
        },
        .runtime = .{
            .data_dir = data_dir,
            .token_file = token_file,
            .unit_dir = unit_dir,
            .state_dir = state_dir,
            .gateway_port = options.gateway_port,
            .trusted_proxy_origin = null,
        },
    };
}

fn runInit(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved) !void {
    try service.validateArtifactPaths(io, resolved.artifacts);
    try service.ensureOwnerOnlyDir(io, resolved.runtime.data_dir);
    if (std.fs.path.dirname(resolved.runtime.token_file)) |parent| try service.ensureOwnerOnlyDir(io, parent);
    try service.ensureOwnerOnlyToken(io, resolved.runtime.token_file);
    const exit_code = try runInherited(io, allocator, &.{ resolved.artifacts.daemon, "init", "--data-dir", resolved.runtime.data_dir });
    if (exit_code != 0) return error.DaemonCommandFailed;
    try writeStdout(io, "Gateway token: {s} (owner-only; value not displayed)\n", .{resolved.runtime.token_file});
}

fn runServe(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved, options: config.Options) !void {
    if (options.tailscale) return runTailscaleServe(io, allocator, resolved, options);
    try runInit(io, allocator, resolved);
    try writeStdout(io,
        \\Verde server foreground supervision
        \\  daemon:   {s}
        \\  gateway:  {s}
        \\  data:     {s}
        \\  endpoint: http://127.0.0.1:{d}
        \\  static:   {s}
        \\  token:    {s} (value never logged)
        \\
    , .{ resolved.artifacts.daemon, resolved.artifacts.web, resolved.runtime.data_dir, resolved.runtime.gateway_port, resolved.artifacts.static_dir, resolved.runtime.token_file });
    const code = try supervisor.serve(io, .{
        .daemon = resolved.artifacts.daemon,
        .gateway = resolved.artifacts.web,
        .data_dir = resolved.runtime.data_dir,
        .token_file = resolved.runtime.token_file,
        .static_dir = resolved.artifacts.static_dir,
        .gateway_port = resolved.runtime.gateway_port,
    }, null);
    if (code != 0) return error.ChildFailed;
}

// Installs the supervised runtime because a background Tailscale mapping must
// never outlive an unsupervised loopback backend after reboot.
fn runTailscaleServe(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved, options: config.Options) !void {
    var lifecycle_lock = try tailscale.LifecycleLock.acquire(io, resolved.runtime.state_dir);
    defer lifecycle_lock.deinit(io);
    var system_runner: tailscale.SystemRunner = .{ .io = io };
    var prepared = try tailscale.prepare(
        allocator,
        system_runner.runner(),
        resolved.runtime.gateway_port,
        options.tailscale_https_port,
    );
    defer prepared.deinit();
    if (prepared.state == .collision) {
        try emitTailscaleDiagnostic(io, allocator, prepared, options.json);
        return error.TailscaleServeConflict;
    }
    var service_ready = false;
    var mutation_cleanup_armed = false;
    errdefer if (mutation_cleanup_armed and !service_ready) {
        protectFailedTailscaleMutation(
            io,
            allocator,
            system_runner.runner(),
            resolved.runtime.state_dir,
            prepared,
        );
    };
    if (prepared.state == .available) {
        _ = try tailscale.writePendingIntent(io, allocator, resolved.runtime.state_dir, prepared);
        mutation_cleanup_armed = true;
    }
    tailscale.apply(allocator, system_runner.runner(), &prepared) catch |err| switch (err) {
        error.TailscaleServeChanged => {
            mutation_cleanup_armed = false;
            std.log.warn("preserved Tailscale intent after CAS conflict", .{});
            return err;
        },
        else => return err,
    };
    try tailscale.writeIntent(io, allocator, resolved.runtime.state_dir, prepared);

    var managed = resolved;
    managed.runtime.trusted_proxy_origin = prepared.origin;
    try runInit(io, allocator, managed);
    try service.install(io, allocator, managed.artifacts, managed.runtime, VERSION);
    try activateServices(io, allocator, managed.runtime.unit_dir, false);
    try waitForGateway(io, managed.runtime.gateway_port);
    const expected_runtime_id = localDaemonRuntimeIdAlloc(io, allocator, managed.artifacts.daemon, managed.runtime.data_dir);
    defer if (expected_runtime_id) |id| allocator.free(id);
    try waitForPublicRuntime(io, allocator, prepared.origin, expected_runtime_id);
    service_ready = true;
    // JSON callers (the desktop Remote access switch) need the origin and the
    // installed release, not a one-time grant they would never consume.
    if (options.json) return writeServeResult(io, allocator, managed, prepared);
    try writeStdout(
        io,
        "Verde is installed as a background service and Tailscale terminates HTTPS at {s}.\n",
        .{prepared.origin},
    );
    try printPairGrant(io, allocator, managed, prepared.origin, .{
        .daemon_args = &.{ "--label", "Tailscale" },
        .attempts = 30,
        .show_qr = !options.no_qr and !options.json,
    });
}

fn runTailscaleDoctor(
    io: std.Io,
    allocator: std.mem.Allocator,
    resolved: Resolved,
    options: config.Options,
) !void {
    var system_runner: tailscale.SystemRunner = .{ .io = io };
    var prepared = try tailscale.prepare(
        allocator,
        system_runner.runner(),
        resolved.runtime.gateway_port,
        options.tailscale_https_port,
    );
    defer prepared.deinit();
    try emitTailscaleDiagnostic(io, allocator, prepared, options.json);
    if (prepared.state == .collision) return error.TailscaleServeConflict;
}

fn emitTailscaleDiagnostic(
    io: std.Io,
    allocator: std.mem.Allocator,
    prepared: tailscale.Prepared,
    json: bool,
) !void {
    const diagnostic = tailscale.diagnostic(prepared);
    if (json) {
        const encoded = try std.json.Stringify.valueAlloc(allocator, diagnostic, .{});
        defer allocator.free(encoded);
        return writeStdout(io, "{s}\n", .{encoded});
    }
    try writeStdout(
        io,
        "Tailscale Serve listener: {s}\nState: {s}\nRequested backend: {s}\n",
        .{ diagnostic.endpoint, @tagName(diagnostic.state), diagnostic.requested_target },
    );
    if (diagnostic.current_target) |current| {
        try writeStdout(io, "Current root backend: {s}\n", .{current});
    }
    if (prepared.state != .collision) return;
    try writeStdout(io,
        \\Verde did not change this listener because another service or route occupies it.
        \\Safe recovery choices:
        \\  1. Keep the existing listener and retry Verde on another port:
        \\     verde-server serve --tailscale --tailscale-https-port {d}
        \\  2. Keep the existing listener and use the documented SSH recovery path.
        \\  3. If you have independently verified ownership, remove that exact
        \\     listener manually, then rerun Verde. Never use `tailscale serve reset`.
        \\
    , .{diagnostic.suggested_https_port.?});
}

const PairGrantOptions = struct {
    /// Extra `verde-daemon pair create` arguments, such as `--label`.
    daemon_args: []const []const u8,
    /// Retries cover a daemon that is still starting after service install.
    attempts: usize,
    /// Requested by the caller; still suppressed when stdout is not a TTY.
    show_qr: bool,
};

fn printPairGrant(
    io: std.Io,
    allocator: std.mem.Allocator,
    resolved: Resolved,
    origin: []const u8,
    options: PairGrantOptions,
) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ resolved.artifacts.daemon, "pair", "create" });
    try argv.appendSlice(allocator, options.daemon_args);
    try argv.appendSlice(allocator, &.{ "--data-dir", resolved.runtime.data_dir, "--json" });

    var attempt: usize = 0;
    while (attempt < options.attempts) : (attempt += 1) {
        const result = try runCaptured(allocator, io, argv.items);
        defer {
            std.crypto.secureZero(u8, result.stdout);
            allocator.free(result.stdout);
        }
        defer allocator.free(result.stderr);
        if (termExitCode(result.term) == 0) {
            const Wire = struct {
                ok: bool,
                data_dir: []const u8,
                result: struct {
                    access_protocol_version: u32,
                    runtime_id: []const u8,
                    instance_id: []const u8,
                    grant_id: []const u8,
                    pairing_token: []const u8,
                    expires_at_ms: i64,
                    scopes: []const []const u8,
                    preset: ?[]const u8 = null,
                    max_access_mode: ?[]const u8 = null,
                },
            };
            var parsed = std.json.parseFromSlice(Wire, allocator, result.stdout, .{ .ignore_unknown_fields = false }) catch
                return error.InvalidPairGrantResponse;
            defer parsed.deinit();
            if (!parsed.value.ok or parsed.value.result.access_protocol_version != 1) return error.PairGrantFailed;
            try validateLowerHex(parsed.value.result.runtime_id, 32);
            try validateLowerHex(parsed.value.result.instance_id, 32);
            const grant = parsed.value.result;
            const pair_url = try pairUrlAlloc(allocator, origin, grant.grant_id, grant.pairing_token);
            defer {
                std.crypto.secureZero(u8, pair_url);
                allocator.free(pair_url);
            }
            const app_link = try appLinkUrlAlloc(allocator, origin, grant.grant_id, grant.pairing_token);
            defer {
                std.crypto.secureZero(u8, app_link);
                allocator.free(app_link);
            }
            try writeSensitiveStdout(io,
                \\Open or paste this once in Verde:
                \\{s}
                \\
                \\On a phone, open this link or scan the QR code when shown:
                \\{s}
                \\
                \\
            , .{ pair_url, app_link });
            if (options.show_qr and (std.Io.File.stdout().isTty(io) catch false)) try writePairQr(io, app_link);
            try writeSensitiveStdout(io,
                \\Manual fallback
                \\Host: {s}
                \\Grant ID: {s}
                \\One-time code: {s}
                \\Runtime: {s} / {s}
                \\Expires: {d}
                \\
            , .{ origin, grant.grant_id, grant.pairing_token, grant.runtime_id, grant.instance_id, grant.expires_at_ms });
            return;
        }
        if (attempt + 1 == options.attempts) {
            try writeStderr(io, "{s}", .{result.stderr});
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(100), .awake);
    }
    return error.PairGrantFailed;
}

/// Renders the App Link as a terminal QR code. The symbol and staging buffer
/// encode the one-time code, so both are wiped.
fn writePairQr(io: std.Io, app_link: []const u8) !void {
    var code = qr.encodeBytes(app_link, .{ .ecc = .medium, .max_version = PAIR_QR_MAX_VERSION }) catch |err| switch (err) {
        error.DataTooLong => return writeStderr(io, "warning: pair link too long for a terminal QR code\n", .{}),
        error.InvalidVersionRange => unreachable,
    };
    defer code.wipe();
    var buffer: [16 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    var writer = std.Io.File.stdout().writerStreaming(io, &buffer);
    try qr.writeHalfBlocks(&code, &writer.interface, .{});
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
}

/// `verde://pair` import URL for the desktop and paste flows.
fn pairUrlAlloc(allocator: std.mem.Allocator, origin: []const u8, grant_id: []const u8, code: []const u8) ![]u8 {
    return pairLinkAlloc(allocator, "verde://pair", origin, grant_id, code);
}

/// `https://verdeai.dev/pair` App Link that opens the phone app when installed.
fn appLinkUrlAlloc(allocator: std.mem.Allocator, origin: []const u8, grant_id: []const u8, code: []const u8) ![]u8 {
    return pairLinkAlloc(allocator, APP_LINK_PAIR_BASE, origin, grant_id, code);
}

/// Host and grant ID go in the query; the one-time code only in the fragment.
fn pairLinkAlloc(
    allocator: std.mem.Allocator,
    base: []const u8,
    origin: []const u8,
    grant_id: []const u8,
    code: []const u8,
) ![]u8 {
    try validateHttpsOrigin(origin);
    try validateLowerHex(grant_id, 32);
    try validateLowerHex(code, 64);
    var encoded: std.Io.Writer.Allocating = .init(allocator);
    defer encoded.deinit();
    for (origin) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.' or byte == '_' or byte == '~') {
            try encoded.writer.writeByte(byte);
        } else {
            const hex = "0123456789ABCDEF";
            try encoded.writer.writeAll(&.{ '%', hex[byte >> 4], hex[byte & 0xf] });
        }
    }
    const host = try encoded.toOwnedSlice();
    defer allocator.free(host);
    return std.fmt.allocPrint(allocator, "{s}?host={s}&grant_id={s}#code={s}", .{
        base, host, grant_id, code,
    });
}

fn validateHttpsOrigin(origin: []const u8) !void {
    const uri = std.Uri.parse(origin) catch return error.InvalidPairOrigin;
    if (!std.mem.eql(u8, uri.scheme, "https") or uri.host == null or uri.host.?.isEmpty() or
        uri.user != null or uri.password != null or !uri.path.isEmpty() or uri.query != null or uri.fragment != null)
    {
        return error.InvalidPairOrigin;
    }
}

fn validateLowerHex(value: []const u8, expected_length: usize) !void {
    if (value.len != expected_length) return error.InvalidPairGrantResponse;
    for (value) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) {
        return error.InvalidPairGrantResponse;
    };
}

fn waitForGateway(io: std.Io, port: u16) !void {
    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        if (gatewayReachable(io, port)) return;
        try std.Io.sleep(io, .fromMilliseconds(100), .awake);
    }
    return error.GatewayStartupTimedOut;
}

fn waitForPublicRuntime(
    io: std.Io,
    allocator: std.mem.Allocator,
    origin: []const u8,
    expected_runtime_id: ?[]const u8,
) !void {
    const metadata_url = try std.fmt.allocPrint(allocator, "{s}/.well-known/verde-runtime", .{origin});
    defer allocator.free(metadata_url);
    var attempts: usize = 0;
    while (attempts < PUBLIC_READINESS_ATTEMPTS) : (attempts += 1) {
        var http: oidc.HttpTransport = .{ .timeout_ms = PUBLIC_READINESS_REQUEST_TIMEOUT_MS };
        if (http.transport().send(allocator, .GET, metadata_url, null)) |response_value| {
            var response = response_value;
            defer response.deinit(allocator);
            if (response.status == .ok and runtimeMetadataMatches(allocator, response.body, origin, expected_runtime_id)) return;
        } else |_| {}
        try std.Io.sleep(io, .fromMilliseconds(200), .awake);
    }
    return error.PublicGatewayStartupTimedOut;
}

fn localDaemonRuntimeIdAlloc(io: std.Io, allocator: std.mem.Allocator, daemon_path: []const u8, data_dir: []const u8) ?[]u8 {
    const result = std.process.run(allocator, io, .{
        .argv = &.{ daemon_path, "status", "--data-dir", data_dir, "--json" },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(5_000), .clock = .awake }) },
    }) catch return null;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (termExitCode(result.term) != 0) return null;
    const StatusWire = struct {
        ok: bool = false,
        runtime: ?struct { runtime_id: []const u8 = "" } = null,
    };
    var parsed = std.json.parseFromSlice(StatusWire, allocator, std.mem.trim(u8, result.stdout, &std.ascii.whitespace), .{
        .ignore_unknown_fields = true,
    }) catch return null;
    defer parsed.deinit();
    if (!parsed.value.ok) return null;
    const runtime = parsed.value.runtime orelse return null;
    validateLowerHex(runtime.runtime_id, 32) catch return null;
    return allocator.dupe(u8, runtime.runtime_id) catch null;
}

fn runtimeMetadataMatches(
    allocator: std.mem.Allocator,
    encoded: []const u8,
    origin: []const u8,
    expected_runtime_id: ?[]const u8,
) bool {
    const Metadata = struct {
        access_protocol_version: u32,
        runtime_id: []const u8,
        instance_id: []const u8,
        https_url: []const u8,
        wss_url: []const u8,
        capabilities: []const []const u8,
    };
    var parsed = std.json.parseFromSlice(Metadata, allocator, encoded, .{
        .ignore_unknown_fields = false,
    }) catch return false;
    defer parsed.deinit();
    // Newer gateways add capabilities (idempotent exchange, pairing by
    // approval); readiness only needs the Pair transport itself.
    var pairs = false;
    for (parsed.value.capabilities) |capability| {
        if (std.mem.eql(u8, capability, "access.pair.v1")) pairs = true;
    }
    if (parsed.value.access_protocol_version != 1 or
        !std.mem.eql(u8, parsed.value.https_url, origin) or !pairs) return false;
    validateLowerHex(parsed.value.runtime_id, 32) catch return false;
    validateLowerHex(parsed.value.instance_id, 32) catch return false;
    if (expected_runtime_id) |expected| {
        if (!std.mem.eql(u8, parsed.value.runtime_id, expected)) return false;
    }
    if (!std.mem.startsWith(u8, origin, "https://")) return false;
    const expected_wss = std.fmt.allocPrint(allocator, "wss://{s}/ws", .{origin["https://".len..]}) catch return false;
    defer allocator.free(expected_wss);
    return std.mem.eql(u8, parsed.value.wss_url, expected_wss);
}

fn runStatus(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved, json: bool) !void {
    const result = try runCaptured(allocator, io, &.{ resolved.artifacts.daemon, "status", "--data-dir", resolved.runtime.data_dir, "--json" });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const daemon_json = std.mem.trim(u8, result.stdout, &std.ascii.whitespace);
    const daemon_ok = termExitCode(result.term) == 0 and jsonOk(allocator, daemon_json);
    const gateway_ok = gatewayReachable(io, resolved.runtime.gateway_port);
    if (json) {
        try writeStdout(io, "{{\"ok\":{},\"daemon_ok\":{},\"gateway_ok\":{},\"endpoint\":\"http://127.0.0.1:{d}\",\"data_dir\":{f},\"token_file\":{f},\"daemon\":{s}}}\n", .{
            daemon_ok and gateway_ok,                     daemon_ok,                                      gateway_ok,                                       resolved.runtime.gateway_port,
            std.json.fmt(resolved.runtime.data_dir, .{}), std.json.fmt(resolved.runtime.token_file, .{}), if (daemon_json.len > 0) daemon_json else "null",
        });
    } else {
        try writeStdout(io, "Daemon: {s}\nGateway: {s} (http://127.0.0.1:{d})\nData: {s}\nToken file: {s}\n", .{
            if (daemon_ok) "running" else "stopped", if (gateway_ok) "reachable" else "unreachable",
            resolved.runtime.gateway_port,           resolved.runtime.data_dir,
            resolved.runtime.token_file,
        });
        if (result.stderr.len > 0) try writeStderr(io, "{s}", .{result.stderr});
    }
    if (!daemon_ok or !gateway_ok) return error.Unhealthy;
}

fn runDelegate(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved, options: config.Options) !void {
    if (options.command == .pair_create and !options.json) {
        // With a saved Tailscale origin the grant becomes a complete pair
        // link (and QR code); otherwise show the daemon's plain grant.
        if (tailscale.savedOrigin(io, allocator, resolved.runtime.state_dir)) |origin| {
            defer allocator.free(origin);
            return printPairGrant(io, allocator, resolved, origin, .{
                .daemon_args = options.delegate_args,
                .attempts = 1,
                .show_qr = !options.no_qr,
            });
        } else |_| {
            try writeStderr(io, "note: no saved HTTPS origin; run `verde-server serve --tailscale` to print a pair link and QR code\n", .{});
        }
    }
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    try args.append(allocator, resolved.artifacts.daemon);
    switch (options.command) {
        .pair_create => try args.appendSlice(allocator, &.{ "pair", "create" }),
        .pair_list => try args.appendSlice(allocator, &.{ "pair", "list" }),
        .pair_revoke => try args.appendSlice(allocator, &.{ "pair", "revoke" }),
        .device_list => try args.appendSlice(allocator, &.{ "device", "list" }),
        .device_revoke => try args.appendSlice(allocator, &.{ "device", "revoke" }),
        else => unreachable,
    }
    try args.appendSlice(allocator, options.delegate_args);
    try args.appendSlice(allocator, &.{ "--data-dir", resolved.runtime.data_dir });
    if (options.json) try args.append(allocator, "--json");
    const code = try runInherited(io, allocator, args.items);
    if (code != 0) return error.DaemonCommandFailed;
}

fn runConnect(
    io: std.Io,
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    resolved: Resolved,
    options: config.Options,
) !void {
    const control_plane = try resolveControlPlane(allocator, io, env, resolved.runtime.state_dir, options);
    defer allocator.free(control_plane);
    const install_background = options.install_service or
        (!options.headless and try promptInstallService(io));
    const saved_origin = tailscale.savedOrigin(io, allocator, resolved.runtime.state_dir) catch null;
    defer if (saved_origin) |origin| allocator.free(origin);
    const descriptor_origin = if (saved_origin == null and options.descriptor_file != null)
        try descriptorOriginAlloc(io, allocator, options.descriptor_file.?)
    else
        null;
    defer if (descriptor_origin) |origin| allocator.free(origin);
    var managed = resolved;
    managed.runtime.trusted_proxy_origin = saved_origin orelse descriptor_origin;
    if (managed.runtime.trusted_proxy_origin == null) return error.ConnectDescriptorUnavailable;
    if (install_background) {
        try runInit(io, allocator, managed);
        try service.install(io, allocator, managed.artifacts, managed.runtime, VERSION);
        try activateServices(io, allocator, managed.runtime.unit_dir, false);
        try waitForDaemon(io, allocator, managed);
    }
    var owned_token: ?oidc.Token = null;
    defer if (owned_token) |*token| token.deinit();
    const credential_file = if (options.credential_file) |path|
        path
    else credential: {
        var http: oidc.HttpTransport = .{};
        var session = try oidc.start(allocator, http.transport(), control_plane);
        defer session.deinit();
        try writeStdout(io, "Authorize this runtime at: {s}\nCode: {s}\n", .{ session.verification_uri, session.user_code });
        if (!options.headless) openBrowser(io, allocator, session.verification_uri) catch {
            try writeStderr(io, "warning: could not open a browser; open the authorization URL manually\n", .{});
        };
        var interval: u16 = session.interval;
        var elapsed: u32 = 0;
        while (elapsed < session.expires_in) {
            try std.Io.sleep(io, .fromSeconds(interval), .awake);
            elapsed += interval;
            owned_token = oidc.poll(allocator, http.transport(), session) catch |err| switch (err) {
                error.ConnectSlowDown => {
                    interval = @min(interval + 5, 60);
                    continue;
                },
                else => return err,
            };
            if (owned_token != null) break;
        }
        if (owned_token == null) return error.ConnectAuthorizationExpired;
        break :credential try oidc.writeHandoff(io, allocator, resolved.runtime.state_dir, owned_token.?.bytes);
    };
    defer if (options.credential_file == null) {
        oidc.removeFile(io, credential_file);
        allocator.free(credential_file);
    };

    const generated_descriptor = if (options.descriptor_file == null)
        try generateRuntimeDescriptor(io, allocator, managed)
    else
        null;
    defer if (generated_descriptor) |path| {
        oidc.removeFile(io, path);
        allocator.free(path);
    };
    const descriptor = options.descriptor_file orelse generated_descriptor.?;
    if (try runInherited(io, allocator, &.{
        resolved.artifacts.daemon, "connect",       "login",      "--control-plane",         control_plane,
        "--credential-file",       credential_file, "--data-dir", resolved.runtime.data_dir,
    }) != 0) return error.ConnectLoginFailed;
    errdefer removeDaemonConnectToken(io, allocator, resolved.runtime.data_dir);
    if (try runInherited(io, allocator, &.{
        resolved.artifacts.daemon, "connect",                 "link", "--descriptor-file", descriptor,
        "--data-dir",              resolved.runtime.data_dir,
    }) != 0) return error.ConnectLinkFailed;
    removeDaemonConnectToken(io, allocator, resolved.runtime.data_dir);
    try writeConnectIntent(io, allocator, resolved.runtime.state_dir, control_plane);
    try runConnectLifecycle(io, allocator, resolved, .{ .command = .connect_status });
    try writeStdout(io, "Connect intent is durable. The OIDC bearer was removed after linking.\n", .{});
}

fn promptInstallService(io: std.Io) !bool {
    if (!try std.Io.File.stdin().isTty(io)) return false;
    try writeStdout(io, "Install and start Verde as a background user service? [Y/n] ", .{});
    var buffer: [16]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &buffer);
    const line = reader.interface.takeDelimiterExclusive('\n') catch |err| switch (err) {
        error.EndOfStream => return true,
        else => return err,
    };
    const answer = std.mem.trim(u8, line, &std.ascii.whitespace);
    return answer.len == 0 or std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}

fn runConnectLifecycle(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved, options: config.Options) !void {
    const subcommand: []const u8 = switch (options.command) {
        .connect_status => "status",
        .connect_unlink => "unlink",
        .connect_logout => "logout",
        else => unreachable,
    };
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    try args.appendSlice(allocator, &.{ resolved.artifacts.daemon, "connect", subcommand, "--data-dir", resolved.runtime.data_dir });
    if (options.json) try args.append(allocator, "--json");
    if (try runInherited(io, allocator, args.items) != 0) return error.DaemonCommandFailed;
    if (options.command == .connect_unlink or options.command == .connect_logout) {
        removeDaemonConnectToken(io, allocator, resolved.runtime.data_dir);
    }
}

fn runConnectRemoval(
    io: std.Io,
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    resolved: Resolved,
    options: config.Options,
) !void {
    const control_plane = try resolveControlPlane(allocator, io, env, resolved.runtime.state_dir, options);
    defer allocator.free(control_plane);
    var authorization = try authorizeConnect(io, allocator, resolved.runtime.state_dir, control_plane, options);
    defer authorization.deinit(io);
    if (try runInherited(io, allocator, &.{
        resolved.artifacts.daemon, "connect",          "login",      "--control-plane",         control_plane,
        "--credential-file",       authorization.path, "--data-dir", resolved.runtime.data_dir,
    }) != 0) return error.ConnectLoginFailed;
    defer removeDaemonConnectToken(io, allocator, resolved.runtime.data_dir);
    try runConnectLifecycle(io, allocator, resolved, options);
}

const ConnectAuthorization = struct {
    allocator: std.mem.Allocator,
    path: []const u8,
    owned_path: ?[]u8 = null,
    token: ?oidc.Token = null,

    fn deinit(self: *ConnectAuthorization, io: std.Io) void {
        if (self.token) |*token| token.deinit();
        if (self.owned_path) |path| {
            oidc.removeFile(io, path);
            self.allocator.free(path);
        }
        self.* = undefined;
    }
};

fn authorizeConnect(
    io: std.Io,
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    control_plane: []const u8,
    options: config.Options,
) !ConnectAuthorization {
    if (options.credential_file) |path| return .{ .allocator = allocator, .path = path };
    var http: oidc.HttpTransport = .{};
    var session = try oidc.start(allocator, http.transport(), control_plane);
    defer session.deinit();
    try writeStdout(io, "Authorize this runtime at: {s}\nCode: {s}\n", .{ session.verification_uri, session.user_code });
    if (!options.headless) openBrowser(io, allocator, session.verification_uri) catch {
        try writeStderr(io, "warning: could not open a browser; open the authorization URL manually\n", .{});
    };
    var token: ?oidc.Token = null;
    errdefer if (token) |*value| value.deinit();
    var interval: u16 = session.interval;
    var elapsed: u32 = 0;
    while (elapsed < session.expires_in) {
        try std.Io.sleep(io, .fromSeconds(interval), .awake);
        elapsed += interval;
        token = oidc.poll(allocator, http.transport(), session) catch |err| switch (err) {
            error.ConnectSlowDown => {
                interval = @min(interval + 5, 60);
                continue;
            },
            else => return err,
        };
        if (token != null) break;
    }
    if (token == null) return error.ConnectAuthorizationExpired;
    const path = try oidc.writeHandoff(io, allocator, state_dir, token.?.bytes);
    return .{ .allocator = allocator, .path = path, .owned_path = path, .token = token };
}

fn resolveControlPlane(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    state_dir: []const u8,
    options: config.Options,
) ![]u8 {
    if (options.control_plane_url) |url| return allocator.dupe(u8, url);
    const saved_path = try std.fs.path.join(allocator, &.{ state_dir, "connect-intent.json" });
    defer allocator.free(saved_path);
    if (std.Io.Dir.cwd().readFileAlloc(io, saved_path, allocator, .limited(16 * 1024))) |encoded| {
        defer allocator.free(encoded);
        const Intent = struct { schema_version: u32, control_plane_url: []const u8 };
        var parsed = std.json.parseFromSlice(Intent, allocator, encoded, .{ .allocate = .alloc_always }) catch
            return error.InvalidConnectIntent;
        defer parsed.deinit();
        if (parsed.value.schema_version != 1) return error.InvalidConnectIntent;
        return allocator.dupe(u8, parsed.value.control_plane_url);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    if (env.get("VERDE_CONNECT_CONTROL_PLANE")) |url| return allocator.dupe(u8, url);
    if (options.headless or !try std.Io.File.stdin().isTty(io)) return error.ConnectControlPlaneRequired;
    try writeStdout(io, "Connect control-plane HTTPS URL: ", .{});
    var buffer: [2048]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &buffer);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
    if (trimmed.len == 0) return error.ConnectControlPlaneRequired;
    return allocator.dupe(u8, trimmed);
}

fn writeConnectIntent(io: std.Io, allocator: std.mem.Allocator, state_dir: []const u8, control_plane: []const u8) !void {
    try service.ensureOwnerOnlyDir(io, state_dir);
    const encoded = try std.json.Stringify.valueAlloc(allocator, .{
        .schema_version = @as(u32, 1),
        .control_plane_url = control_plane,
    }, .{});
    defer allocator.free(encoded);
    const path = try std.fs.path.join(allocator, &.{ state_dir, "connect-intent.json" });
    defer allocator.free(path);
    var file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true, .permissions = @fromBackingInt(@intCast(0o600)) });
    defer file.close(io);
    try file.writeStreamingAll(io, encoded);
}

fn removeDaemonConnectToken(io: std.Io, allocator: std.mem.Allocator, data_dir: []const u8) void {
    const path = std.fs.path.join(allocator, &.{ data_dir, "connect-control-plane.token" }) catch return;
    defer allocator.free(path);
    oidc.removeFile(io, path);
}

fn generateRuntimeDescriptor(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved) ![]u8 {
    const origin = tailscale.savedOrigin(io, allocator, resolved.runtime.state_dir) catch
        return error.ConnectDescriptorUnavailable;
    defer allocator.free(origin);
    const metadata_url = try std.fmt.allocPrint(allocator, "{s}/.well-known/verde-runtime", .{origin});
    defer allocator.free(metadata_url);
    var http: oidc.HttpTransport = .{};
    var response = try http.transport().send(allocator, .GET, metadata_url, null);
    defer response.deinit(allocator);
    if (response.status != .ok) return error.ConnectDescriptorUnavailable;
    const Metadata = struct {
        access_protocol_version: u32,
        runtime_id: []const u8,
        instance_id: []const u8,
        https_url: []const u8,
        wss_url: []const u8,
        capabilities: []const []const u8,
    };
    var metadata = std.json.parseFromSlice(Metadata, allocator, response.body, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    }) catch return error.ConnectDescriptorUnavailable;
    defer metadata.deinit();
    if (metadata.value.access_protocol_version != 1 or
        !std.mem.eql(u8, metadata.value.https_url, origin) or
        metadata.value.runtime_id.len != 32 or metadata.value.instance_id.len != 32)
    {
        return error.ConnectDescriptorUnavailable;
    }
    var system_runner: tailscale.SystemRunner = .{ .io = io };
    const spki = try tailscale.spkiSha256(
        io,
        allocator,
        system_runner.runner(),
        resolved.runtime.state_dir,
        origin,
    );
    const encoded = try std.json.Stringify.valueAlloc(allocator, .{
        .contract_version = "1",
        .runtime_id = metadata.value.runtime_id,
        .instance_id = metadata.value.instance_id,
        .https_url = metadata.value.https_url,
        .wss_url = metadata.value.wss_url,
        .tls_identity = .{ .kind = "spki_sha256", .sha256 = &spki },
        .protocol = .{ .major = @as(u16, 1), .minor = @as(u16, 0) },
        .capabilities = metadata.value.capabilities,
    }, .{});
    defer allocator.free(encoded);
    var random: [8]u8 = undefined;
    try io.randomSecure(&random);
    const suffix = std.fmt.bytesToHex(random, .lower);
    const path = try std.fmt.allocPrint(allocator, "{s}/.connect-descriptor-{s}.json", .{
        resolved.runtime.state_dir, @as([]const u8, &suffix),
    });
    errdefer allocator.free(path);
    var file = try std.Io.Dir.cwd().createFile(io, path, .{
        .exclusive = true,
        .permissions = @fromBackingInt(@intCast(0o600)),
    });
    defer file.close(io);
    try file.writeStreamingAll(io, encoded);
    try file.sync(io);
    return path;
}

fn descriptorOriginAlloc(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const encoded = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024));
    defer allocator.free(encoded);
    const Descriptor = struct { https_url: []const u8 };
    var parsed = std.json.parseFromSlice(Descriptor, allocator, encoded, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch return error.ConnectDescriptorUnavailable;
    defer parsed.deinit();
    try validateHttpsOrigin(parsed.value.https_url);
    return allocator.dupe(u8, parsed.value.https_url);
}

fn openBrowser(io: std.Io, allocator: std.mem.Allocator, url: []const u8) !void {
    const argv: []const []const u8 = if (builtin.os.tag == .macos)
        &.{ "open", url }
    else
        &.{ "xdg-open", url };
    if (try runInherited(io, allocator, argv) != 0) return error.BrowserOpenFailed;
}

fn waitForDaemon(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved) !void {
    var attempts: usize = 0;
    while (attempts < 100) : (attempts += 1) {
        const result = try runCaptured(allocator, io, &.{
            resolved.artifacts.daemon, "status", "--data-dir", resolved.runtime.data_dir, "--json",
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (termExitCode(result.term) == 0 and jsonOk(allocator, result.stdout)) return;
        try std.Io.sleep(io, .fromMilliseconds(100), .awake);
    }
    return error.DaemonStartupTimedOut;
}

fn serviceInstall(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved, options: config.Options) !void {
    var managed = resolved;
    var prepared: ?tailscale.Prepared = null;
    defer if (prepared) |*value| value.deinit();
    var lifecycle_lock: ?tailscale.LifecycleLock = null;
    defer if (lifecycle_lock) |*value| value.deinit(io);
    var installed = false;
    var mutation_cleanup_armed = false;
    errdefer if (prepared) |value| if (mutation_cleanup_armed and !installed) {
        var cleanup_runner: tailscale.SystemRunner = .{ .io = io };
        protectFailedTailscaleMutation(
            io,
            allocator,
            cleanup_runner.runner(),
            resolved.runtime.state_dir,
            value,
        );
    };
    if (options.tailscale) {
        lifecycle_lock = try tailscale.LifecycleLock.acquire(io, resolved.runtime.state_dir);
        var system_runner: tailscale.SystemRunner = .{ .io = io };
        prepared = try tailscale.prepare(
            allocator,
            system_runner.runner(),
            resolved.runtime.gateway_port,
            options.tailscale_https_port,
        );
        if (prepared.?.state == .collision) {
            try emitTailscaleDiagnostic(io, allocator, prepared.?, options.json);
            return error.TailscaleServeConflict;
        }
        if (prepared.?.state == .available) {
            _ = try tailscale.writePendingIntent(io, allocator, resolved.runtime.state_dir, prepared.?);
            mutation_cleanup_armed = true;
        }
        tailscale.apply(allocator, system_runner.runner(), &prepared.?) catch |err| switch (err) {
            error.TailscaleServeChanged => {
                mutation_cleanup_armed = false;
                std.log.warn("preserved Tailscale intent after CAS conflict", .{});
                return err;
            },
            else => return err,
        };
        try tailscale.writeIntent(io, allocator, resolved.runtime.state_dir, prepared.?);
        managed.runtime.trusted_proxy_origin = prepared.?.origin;
    }
    try runInit(io, allocator, managed);
    try service.install(io, allocator, managed.artifacts, managed.runtime, VERSION);
    try activateServices(io, allocator, managed.runtime.unit_dir, options.no_start);
    installed = true;
    try writeStdout(io, "Installed Verde user services in {s}\nArtifacts: {s}\n", .{ resolved.runtime.unit_dir, std.fs.path.dirname(std.fs.path.dirname(resolved.artifacts.server).?).? });
    if (builtin.os.tag == .linux) try printLingerGuidance(io, allocator);
}

fn activateServices(io: std.Io, allocator: std.mem.Allocator, unit_dir: []const u8, no_start: bool) !void {
    if (builtin.os.tag == .linux) {
        var system_runner: tailscale.SystemRunner = .{ .io = io };
        try activateLinuxServices(allocator, system_runner.runner(), no_start);
        return;
    }
    if (builtin.os.tag != .macos or no_start) return;
    const uid = try std.fmt.allocPrint(allocator, "gui/{d}", .{std.c.geteuid()});
    defer allocator.free(uid);
    const daemon_plist = try std.fs.path.join(allocator, &.{ unit_dir, service.PLIST_DAEMON });
    defer allocator.free(daemon_plist);
    const web_plist = try std.fs.path.join(allocator, &.{ unit_dir, service.PLIST_WEB });
    defer allocator.free(web_plist);
    _ = runInherited(io, allocator, &.{ "launchctl", "bootout", uid, web_plist }) catch {};
    _ = runInherited(io, allocator, &.{ "launchctl", "bootout", uid, daemon_plist }) catch {};
    if (try runInherited(io, allocator, &.{ "launchctl", "bootstrap", uid, daemon_plist }) != 0) return error.LaunchctlFailed;
    if (try runInherited(io, allocator, &.{ "launchctl", "bootstrap", uid, web_plist }) != 0) return error.LaunchctlFailed;
}

fn activateLinuxServices(allocator: std.mem.Allocator, runner: tailscale.Runner, no_start: bool) !void {
    try runChecked(allocator, runner, &.{ "systemctl", "--user", "daemon-reload" });
    if (no_start) return;
    // `enable --now` does not restart an already-running unit after its file is
    // replaced. Enable first, then restart the exact pair; restart also starts
    // inactive units and deterministically loads the new gateway argv.
    try runChecked(allocator, runner, &.{
        "systemctl", "--user", "enable", service.UNIT_DAEMON, service.UNIT_WEB,
    });
    try runChecked(allocator, runner, &.{
        "systemctl", "--user", "restart", service.UNIT_DAEMON, service.UNIT_WEB,
    });
}

fn runChecked(allocator: std.mem.Allocator, runner: tailscale.Runner, argv: []const []const u8) !void {
    var result = try runner.run(allocator, argv);
    defer result.deinit(allocator);
    if (result.code != 0) return error.SystemctlFailed;
}

fn serviceStatus(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved, json: bool) !void {
    const daemon_active = try serviceActive(io, allocator, service.UNIT_DAEMON, service.LAUNCHD_DAEMON);
    const web_active = try serviceActive(io, allocator, service.UNIT_WEB, service.LAUNCHD_WEB);
    const gateway_ok = gatewayReachable(io, resolved.runtime.gateway_port);
    if (json) {
        try writeStdout(io, "{{\"ok\":{},\"daemon_unit_active\":{},\"web_unit_active\":{},\"gateway_ok\":{},\"endpoint\":\"http://127.0.0.1:{d}\"}}\n", .{
            daemon_active and web_active and gateway_ok, daemon_active, web_active, gateway_ok, resolved.runtime.gateway_port,
        });
    } else {
        try writeStdout(io, "{s}: {s}\n{s}: {s}\nGateway: {s} at http://127.0.0.1:{d}\n", .{
            service.UNIT_DAEMON,                            if (daemon_active) "active" else "inactive",
            service.UNIT_WEB,                               if (web_active) "active" else "inactive",
            if (gateway_ok) "reachable" else "unreachable", resolved.runtime.gateway_port,
        });
        if (builtin.os.tag == .linux) try printLingerGuidance(io, allocator);
    }
    if (!daemon_active or !web_active or !gateway_ok) return error.Unhealthy;
}

fn serviceUpdate(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved) !void {
    var parsed = service.readState(io, allocator, resolved.runtime.state_dir) catch |err| switch (err) {
        error.FileNotFound => return error.ServiceNotInstalled,
        else => return err,
    };
    defer parsed.deinit();
    const root = std.fs.path.dirname(std.fs.path.dirname(resolved.artifacts.server).?).?;
    try service.requireVerifiedCandidate(parsed.value, VERSION, root);
    try writeStdout(io, "verde-server {s} is already the active verified release at {s}\n", .{ VERSION, root });
}

fn serviceUninstall(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved, json: bool) !void {
    var lifecycle_lock = try tailscale.LifecycleLock.acquire(io, resolved.runtime.state_dir);
    defer lifecycle_lock.deinit(io);
    if (builtin.os.tag == .linux) {
        _ = runInherited(io, allocator, &.{ "systemctl", "--user", "disable", "--now", service.UNIT_WEB, service.UNIT_DAEMON }) catch {};
    } else if (builtin.os.tag == .macos) {
        const uid = try std.fmt.allocPrint(allocator, "gui/{d}", .{std.c.geteuid()});
        defer allocator.free(uid);
        const web_target = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ uid, service.LAUNCHD_WEB });
        defer allocator.free(web_target);
        const daemon_target = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ uid, service.LAUNCHD_DAEMON });
        defer allocator.free(daemon_target);
        _ = runInherited(io, allocator, &.{ "launchctl", "bootout", web_target }) catch {};
        _ = runInherited(io, allocator, &.{ "launchctl", "bootout", daemon_target }) catch {};
    }
    try service.uninstall(io, resolved.runtime);
    if (builtin.os.tag == .linux) try runSystemctl(io, allocator, &.{"daemon-reload"});
    var system_runner: tailscale.SystemRunner = .{ .io = io };
    const cleanup = tailscale.cleanupSaved(io, allocator, system_runner.runner(), resolved.runtime.state_dir) catch |err| {
        try writeStderr(
            io,
            "error: preserved Tailscale ownership intent because cleanup failed: {s}\n",
            .{@errorName(err)},
        );
        return err;
    };
    switch (cleanup) {
        .removed, .missing => try tailscale.removeIntent(io, resolved.runtime.state_dir),
        .preserved_changed => {
            try writeStderr(io, "error: preserved Tailscale ownership intent because the listener no longer exactly matches Verde's saved mapping\n", .{});
            return error.TailscaleServeCleanupPreserved;
        },
        .not_owned => try writeStderr(
            io,
            "warning: retained non-owning Tailscale intent; no listener was removed\n",
            .{},
        ),
    }
    if (json) {
        const encoded = try std.json.Stringify.valueAlloc(allocator, UninstallResult{ .tailscale_cleanup = cleanup }, .{});
        defer allocator.free(encoded);
        return writeStdout(io, "{s}\n", .{encoded});
    }
    try writeStdout(io, "Removed Verde user services. Runtime data, token, credentials, and release metadata were retained.\n", .{});
}

/// Last stdout line of `serve --tailscale --json` on success. Child output
/// (daemon init, service managers) may precede it, so readers take the last
/// line that parses as an object.
const ServeResult = struct {
    schema_version: u32 = 1,
    ok: bool = true,
    code: []const u8 = "remote_access_ready",
    origin: []const u8,
    https_port: u16,
    version: []const u8,
    root: []const u8,
    data_dir: []const u8,
    state_dir: []const u8,
    /// Release record the desktop's version sync compares with itself.
    release_file: []const u8,
    /// Desktop mode: the loopback gateway port and service now serving it,
    /// and whether an existing gateway service was replaced in place.
    gateway_port: ?u16 = null,
    unit: ?[]const u8 = null,
    adopted: ?bool = null,
};

const UninstallResult = struct {
    schema_version: u32 = 1,
    ok: bool = true,
    code: []const u8 = "service_uninstalled",
    tailscale_cleanup: tailscale.Cleanup,
};

const FailureResult = struct {
    schema_version: u32 = 1,
    ok: bool = false,
    code: []const u8,
    @"error": []const u8,
    message: []const u8,
};

fn writeServeResult(io: std.Io, allocator: std.mem.Allocator, resolved: Resolved, prepared: tailscale.Prepared) !void {
    const root = std.fs.path.dirname(std.fs.path.dirname(resolved.artifacts.server) orelse return error.InvalidArtifactLayout) orelse
        return error.InvalidArtifactLayout;
    const release_file = try std.fs.path.join(allocator, &.{ resolved.runtime.state_dir, service.STATE_FILE });
    defer allocator.free(release_file);
    const encoded = try std.json.Stringify.valueAlloc(allocator, ServeResult{
        .origin = prepared.origin,
        .https_port = prepared.https_port,
        .version = VERSION,
        .root = root,
        .data_dir = resolved.runtime.data_dir,
        .state_dir = resolved.runtime.state_dir,
        .release_file = release_file,
    }, .{ .emit_null_optional_fields = false });
    defer allocator.free(encoded);
    try writeStdout(io, "{s}\n", .{encoded});
}

const DesktopGatewayBlocked = struct {
    schema_version: u32 = 1,
    ok: bool = false,
    code: desktop_gateway.BlockCode,
    gateway_port: u16,
    process: ?[]const u8,
    message: []const u8,
};

const PermissionDeniedResult = struct {
    schema_version: u32 = 1,
    ok: bool = false,
    code: []const u8 = "tailscale_permission_denied",
    @"error": []const u8 = "TailscalePermissionDenied",
    message: []const u8,
    https_port: u16,
    gateway_port: u16 = 0,
    prior_gateway_port: u16 = 0,
    state_dir: []const u8 = "",
    admin_action: []const u8,
};

/// `serve --tailscale --desktop`: Tailscale Serve in front of one loopback
/// `verde-web` service for the desktop app's own data dir. An existing
/// gateway service for that dir is replaced in place; anything else on the
/// port stops setup before Tailscale or services change.
fn runDesktopServe(
    io: std.Io,
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    resolved: Resolved,
    options: config.Options,
) !void {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.UnsupportedPlatform;
    var lifecycle_lock = try tailscale.LifecycleLock.acquire(io, resolved.runtime.state_dir);
    defer lifecycle_lock.deinit(io);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data_dir = std.mem.trimEnd(u8, resolved.runtime.data_dir, "/");
    const default_data_dir = try desktop_gateway.defaultDataDirAlloc(a, env);
    var system_runner: tailscale.SystemRunner = .{ .io = io };
    const runner = system_runner.runner();

    const candidates = if (builtin.os.tag == .linux) try desktop_gateway.scanUnits(io, a, resolved.runtime.unit_dir) else &[_]desktop_gateway.Candidate{};
    var selection = try desktop_gateway.selectUnit(a, data_dir, default_data_dir, candidates);
    const previous: ?desktop_gateway.State = if (desktop_gateway.readState(io, a, resolved.runtime.state_dir)) |parsed| parsed.value else |_| null;
    const macos_label = try desktop_gateway.scopedLaunchdLabelAlloc(a, data_dir, default_data_dir);
    const macos_plist = try desktop_gateway.scopedPlistNameAlloc(a, data_dir, default_data_dir);
    var macos_has_existing = false;
    if (builtin.os.tag == .macos) {
        selection.unit = macos_label;
        const plist_args = try desktop_gateway.readLaunchdUnitNamed(io, a, resolved.runtime.unit_dir, macos_plist);
        const plist_matches = if (plist_args) |args| desktop_gateway.servesDataDir(args, data_dir, default_data_dir) else false;
        const adopted_port: ?u16 = if (plist_matches) plist_args.?.port else null;
        const previous_port: ?u16 = if (previous) |state| state.gateway_port else null;
        selection.port = desktop_gateway.selectPreferredPort(adopted_port, previous_port, options.gateway_port);
        if (plist_matches and plist_args.?.token_file != null) {
            selection.token_file = plist_args.?.token_file;
        } else if (previous) |state| {
            if (state.token_file.len > 0) selection.token_file = state.token_file;
        }
        macos_has_existing = plist_matches or previous != null;
        selection.adopted = macos_has_existing;
    } else {
        const adopted_port: ?u16 = if (selection.adopted) selection.port else null;
        const previous_port: ?u16 = if (previous) |state| state.gateway_port else null;
        selection.port = desktop_gateway.selectPreferredPort(adopted_port, previous_port, options.gateway_port);
        if (!selection.adopted) {
            if (previous) |state| {
                if (state.token_file.len > 0) selection.token_file = state.token_file;
            }
        }
    }
    // macOS cannot name a listener's owner without root/lsof; our own loaded
    // launchd agent on the recorded/plist port is the only gateway it may adopt.
    const macos_adopt_preferred = builtin.os.tag == .macos and macos_has_existing and
        try serviceActive(io, a, desktop_gateway.DEFAULT_UNIT, macos_label);
    const ProbeContext = struct {
        io: std.Io,
        allocator: std.mem.Allocator,
        runner: tailscale.Runner,

        fn probe(ctx: ?*anyopaque, port: u16) anyerror!?desktop_gateway.Listener {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return desktop_gateway.probeListener(self.io, self.allocator, self.runner, port);
        }
    };
    var probe_ctx: ProbeContext = .{ .io = io, .allocator = a, .runner = runner };
    const resolution = try desktop_gateway.resolvePort(
        data_dir,
        default_data_dir,
        selection.port,
        macos_adopt_preferred,
        .{ .context = &probe_ctx, .probe_fn = ProbeContext.probe },
    );
    switch (resolution) {
        .free => |port| selection.port = port,
        .adopt => |adopted| {
            selection.port = adopted.port;
            if (builtin.os.tag == .linux and !std.mem.eql(u8, adopted.unit, selection.unit)) {
                // The running gateway's unit wins; the unit file found by the scan
                // (if any) is a second gateway for this dir and is retired.
                var retire: std.ArrayList([]const u8) = .empty;
                try retire.appendSlice(a, selection.retire);
                if (selection.adopted) try retire.append(a, selection.unit);
                selection.retire = try retire.toOwnedSlice(a);
                selection.unit = adopted.unit;
                selection.adopted = true;
            }
        },
        .blocked => |blocked| {
            const message: []const u8 = switch (blocked.code) {
                .gateway_port_in_use => "another program is using the desktop gateway port; Verde changed nothing",
                .gateway_unmanaged => "a Verde gateway started outside a service already serves this data directory; stop it, then retry",
            };
            if (options.json) {
                const encoded = try std.json.Stringify.valueAlloc(a, DesktopGatewayBlocked{
                    .code = blocked.code,
                    .gateway_port = blocked.port,
                    .process = blocked.process,
                    .message = message,
                }, .{});
                try writeStdout(io, "{s}\n", .{encoded});
            } else {
                try writeStderr(io, "verde-server: port {d}: {s}\n", .{ blocked.port, message });
            }
            return error.DesktopGatewayBlocked;
        },
    }

    var saved_desktop = readDesktopSwitchIntent(io, allocator, resolved.runtime.state_dir, previous, data_dir);
    defer if (saved_desktop) |*item| item.parsed.deinit();
    const owned_prior: ?tailscale.OwnedPrior = if (saved_desktop) |item|
        if (item.parsed.value.verde_owned) .{
            .origin = item.parsed.value.origin,
            .target = item.parsed.value.target,
            .https_port = item.parsed.value.https_port,
            .owned_etag = item.parsed.value.owned_etag,
            .previous = item.parsed.value.previous,
        } else null
    else
        null;

    const preferred_https_port = if (options.tailscale_https_port != tailscale.DEFAULT_HTTPS_PORT)
        options.tailscale_https_port
    else if (owned_prior) |prior|
        prior.https_port
    else
        tailscale.DEFAULT_HTTPS_PORT;

    const had_existing_unit = selection.adopted or previous != null;
    var prepared: ?tailscale.Prepared = null;
    defer if (prepared) |*p| p.deinit();
    var service_ready = false;
    var mutation_cleanup_armed = false;
    var unit_installed = false;
    errdefer if (!service_ready) {
        if (unit_installed and !had_existing_unit) {
            if (builtin.os.tag == .linux) {
                var stopped = runner.run(a, &.{ "systemctl", "--user", "disable", "--now", selection.unit }) catch null;
                if (stopped) |*result| result.deinit(a);
                service.deleteIfExists(io, resolved.runtime.unit_dir, selection.unit) catch {};
                var reloaded = runner.run(a, &.{ "systemctl", "--user", "daemon-reload" }) catch null;
                if (reloaded) |*result| result.deinit(a);
            } else if (builtin.os.tag == .macos) {
                deactivateMacosDesktopGatewayNamed(io, a, runner, std.c.geteuid(), resolved.runtime.unit_dir, macos_label, macos_plist) catch {};
            }
        }
        if (mutation_cleanup_armed) {
            if (prepared) |p| protectFailedTailscaleMutationFile(io, allocator, runner, resolved.runtime.state_dir, tailscale.DESKTOP_STATE_FILE, p);
        }
    };

    var cas_attempt: usize = 0;
    while (true) : (cas_attempt += 1) {
        if (prepared) |*p| {
            p.deinit();
            prepared = null;
        }
        prepared = try tailscale.prepareAutoPort(allocator, runner, selection.port, preferred_https_port, owned_prior);
        if (prepared.?.state == .collision) {
            try emitTailscaleDiagnostic(io, allocator, prepared.?, options.json);
            return error.TailscaleServeConflict;
        }
        // If the current hostname already has Verde's exact entry AND we were
        // called after narrow admin setup (`--tailscale-owned`), accept it
        // without running CAS (keeping any old renamed entry as `previous`).
        if (options.tailscale_owned and prepared.?.current_already_matches) {
            tailscale.acceptMatchingCurrentKeepPrior(&prepared.?);
        }
        var pending_state: ?tailscale.PendingIntentState = null;
        if (prepared.?.state == .available) {
            pending_state = try tailscale.writeDesktopPendingIntent(io, allocator, resolved.runtime.state_dir, prepared.?);
            mutation_cleanup_armed = true;
        }
        tailscale.apply(allocator, runner, &prepared.?) catch |err| switch (err) {
            error.TailscaleServeChanged => {
                mutation_cleanup_armed = false;
                if (cas_attempt + 1 < tailscale.MAX_CAS_RETRIES) continue;
                if (owned_prior) |prior| {
                    tailscale.restoreDesktopPriorIntent(io, allocator, resolved.runtime.state_dir, prior) catch {};
                } else if (pending_state == .created) {
                    tailscale.removeDesktopIntent(io, resolved.runtime.state_dir) catch {};
                }
                return err;
            },
            // Definite pre-mutation rejections: Tailscale did not modify Serve.
            error.TailscalePermissionDenied => {
                mutation_cleanup_armed = false;
                // If the current hostname ALREADY matches our exact entry (for
                // example after a Tailscale computer rename where the user ran
                // the narrow serve command for the new hostname), accept it and
                // keep the old renamed entry noted in `previous` instead of
                // asking for the password endlessly.
                if (prepared.?.current_already_matches) {
                    tailscale.acceptMatchingCurrentKeepPrior(&prepared.?);
                    try tailscale.writeDesktopIntent(io, allocator, resolved.runtime.state_dir, prepared.?);
                    break;
                }
                // Keep the note about the entry as "asked for" (`requested = true`,
                // `verde_owned = true`) in the switch's own note file so turning
                // off, closing Verde during the password step, or clicking
                // "Try again" never forgets it or misclassifies it as foreign.
                tailscale.writeRequestedIntent(io, allocator, resolved.runtime.state_dir, prepared.?, owned_prior) catch {};
                const prior_gw_port: u16 = if (owned_prior) |prior|
                    tailscale.loopbackTargetPort(prior.target) orelse 0
                else
                    0;
                if (options.json) {
                    const encoded = try std.json.Stringify.valueAlloc(a, PermissionDeniedResult{
                        .message = errorMessage(error.TailscalePermissionDenied),
                        .https_port = prepared.?.https_port,
                        .gateway_port = selection.port,
                        .prior_gateway_port = prior_gw_port,
                        .state_dir = resolved.runtime.state_dir,
                        .admin_action = "add",
                    }, .{});
                    try writeStdout(io, "{s}\n", .{encoded});
                    return error.TailscalePermissionDeniedHandled;
                }
                return error.TailscalePermissionDenied;
            },
            error.TailscaleHttpsDisabled, error.TailscaleServeCasUnavailable => {
                mutation_cleanup_armed = false;
                if (owned_prior) |prior| {
                    tailscale.restoreDesktopPriorIntent(io, allocator, resolved.runtime.state_dir, prior) catch {};
                } else if (pending_state == .created) {
                    tailscale.removeDesktopIntent(io, resolved.runtime.state_dir) catch {};
                }
                return err;
            },
            // Ambiguous errors (timeout, postwrite unverified, dropped socket):
            // Tailscale may already have applied the entry, so keep
            // `desktop-tailscale-serve.json` (`verde_owned = true`) and let
            // rollback or a later turn-off remove it cleanly.
            else => return err,
        };
        if (options.tailscale_owned) prepared.?.claim_owned = true;
        try tailscale.writeDesktopIntent(io, allocator, resolved.runtime.state_dir, prepared.?);
        // When a verified legacy v0.1.140 desktop note was migrated into
        // `desktop-tailscale-serve.json`, retire the stale legacy file so only
        // our dedicated switch note remains. Standalone `verde-server` notes
        // never reach this branch (`saved_desktop` is null).
        if (saved_desktop) |item| {
            if (std.mem.eql(u8, item.file_name, tailscale.STATE_FILE)) {
                tailscale.removeIntent(io, resolved.runtime.state_dir) catch {};
            }
        }
        break;
    }

    const active_prepared = prepared.?;
    const token_file = selection.token_file orelse try desktop_gateway.defaultTokenFileAlloc(a, data_dir);
    try service.validateSafeAbsolutePath(data_dir);
    try service.validateSafeAbsolutePath(token_file);
    try service.validateArtifactPaths(io, resolved.artifacts);
    try service.ensureOwnerOnlyDir(io, resolved.runtime.unit_dir);
    try service.ensureOwnerOnlyDir(io, resolved.runtime.state_dir);
    if (std.fs.path.dirname(token_file)) |parent| try service.ensureOwnerOnlyDir(io, parent);
    try service.ensureOwnerOnlyToken(io, token_file);
    if (builtin.os.tag == .linux) {
        for (selection.retire) |unit| {
            var stopped = runner.run(a, &.{ "systemctl", "--user", "disable", "--now", unit }) catch null;
            if (stopped) |*result| result.deinit(a);
            try service.deleteIfExists(io, resolved.runtime.unit_dir, unit);
        }
        const unit_text = try desktop_gateway.unitAlloc(a, resolved.artifacts, data_dir, token_file, selection.port, active_prepared.origin);
        try service.writeAtomic(io, resolved.runtime.unit_dir, selection.unit, unit_text, 0o600);
        unit_installed = true;
        try runChecked(a, runner, &.{ "systemctl", "--user", "daemon-reload" });
        try runChecked(a, runner, &.{ "systemctl", "--user", "enable", selection.unit });
        // Restart replaces an adopted gateway in place: one listener, never two.
        try runChecked(a, runner, &.{ "systemctl", "--user", "restart", selection.unit });
    } else {
        unit_installed = true;
        try activateMacosDesktopGatewayNamed(
            io,
            a,
            runner,
            std.c.geteuid(),
            resolved.runtime.unit_dir,
            macos_label,
            macos_plist,
            resolved.artifacts,
            data_dir,
            token_file,
            selection.port,
            active_prepared.origin,
        );
    }
    try waitForGateway(io, selection.port);
    const expected_runtime_id = localDaemonRuntimeIdAlloc(io, a, resolved.artifacts.daemon, data_dir);
    try waitForPublicRuntime(io, allocator, active_prepared.origin, expected_runtime_id);
    service_ready = true;

    const root = std.fs.path.dirname(std.fs.path.dirname(resolved.artifacts.server) orelse return error.InvalidArtifactLayout) orelse
        return error.InvalidArtifactLayout;
    try desktop_gateway.writeState(io, a, resolved.runtime.state_dir, .{
        .unit = selection.unit,
        .gateway_port = selection.port,
        .data_dir = data_dir,
        .token_file = token_file,
        .active_version = VERSION,
        .active_root = root,
    });
    if (!options.json) {
        return writeStdout(io, "Verde desktop Remote access: {s} serves {s} through {s} (port {d}).\n", .{ active_prepared.origin, data_dir, selection.unit, selection.port });
    }
    const release_file = try std.fs.path.join(a, &.{ resolved.runtime.state_dir, desktop_gateway.STATE_FILE });
    const encoded = try std.json.Stringify.valueAlloc(a, ServeResult{
        .origin = active_prepared.origin,
        .https_port = active_prepared.https_port,
        .version = VERSION,
        .root = root,
        .data_dir = data_dir,
        .state_dir = resolved.runtime.state_dir,
        .release_file = release_file,
        .gateway_port = selection.port,
        .unit = selection.unit,
        .adopted = selection.adopted,
    }, .{ .emit_null_optional_fields = false });
    try writeStdout(io, "{s}\n", .{encoded});
}

/// Turns desktop Remote access off and verifies all three conditions before
/// reporting Off:
/// 1. The gateway service is no longer running.
/// 2. The gateway service will not start at login.
/// 3. Nothing in Tailscale Serve still points at this profile's gateway port.
/// Never touches another data folder's service or Tailscale entries.
fn desktopUninstall(
    io: std.Io,
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    resolved: Resolved,
    options: config.Options,
) !void {
    var lifecycle_lock = try tailscale.LifecycleLock.acquire(io, resolved.runtime.state_dir);
    defer lifecycle_lock.deinit(io);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const default_data_dir = try desktop_gateway.defaultDataDirAlloc(a, env);
    var system_runner: tailscale.SystemRunner = .{ .io = io };
    const runner = system_runner.runner();
    var failed_https_port: u16 = 0;
    var failed_gateway_port: u16 = 0;
    const fallback_port: u16 = if (options.gateway_port != 7420) options.gateway_port else 0;
    const cleanup = desktopUninstallWithRunnerDetailed(
        io,
        allocator,
        a,
        runner,
        resolved.runtime.data_dir,
        default_data_dir,
        resolved.runtime.unit_dir,
        resolved.runtime.state_dir,
        fallback_port,
        null,
        &failed_https_port,
        &failed_gateway_port,
    ) catch |err| {
        if (err == error.TailscalePermissionDenied and options.json) {
            const encoded = try std.json.Stringify.valueAlloc(a, PermissionDeniedResult{
                .message = errorMessage(error.TailscalePermissionDenied),
                .https_port = if (failed_https_port != 0) failed_https_port else tailscale.DEFAULT_HTTPS_PORT,
                .gateway_port = if (failed_gateway_port != 0) failed_gateway_port else fallback_port,
                .state_dir = resolved.runtime.state_dir,
                .admin_action = "remove",
            }, .{});
            try writeStdout(io, "{s}\n", .{encoded});
            return error.TailscalePermissionDeniedHandled;
        }
        return err;
    };
    if (options.json) {
        const encoded = try std.json.Stringify.valueAlloc(a, UninstallResult{ .tailscale_cleanup = cleanup }, .{});
        return writeStdout(io, "{s}\n", .{encoded});
    }
    try writeStdout(io, "Removed the Verde desktop gateway service. The desktop app and its data are unchanged.\n", .{});
}

fn appendUniquePort(a: std.mem.Allocator, ports: *std.ArrayList(u16), port: u16) !void {
    if (port == 0) return;
    for (ports.items) |existing| if (existing == port) return;
    try ports.append(a, port);
}

fn desktopUninstallWithRunner(
    io: std.Io,
    allocator: std.mem.Allocator,
    a: std.mem.Allocator,
    runner: tailscale.Runner,
    raw_data_dir: []const u8,
    default_data_dir: []const u8,
    unit_dir: []const u8,
    state_dir: []const u8,
    fallback_gateway_port: u16,
    listener_probe: ?desktop_gateway.ListenerProbe,
    failed_https_port: ?*u16,
) !tailscale.Cleanup {
    return desktopUninstallWithRunnerDetailed(
        io,
        allocator,
        a,
        runner,
        raw_data_dir,
        default_data_dir,
        unit_dir,
        state_dir,
        fallback_gateway_port,
        listener_probe,
        failed_https_port,
        null,
    );
}

const DesktopSwitchIntent = struct {
    parsed: std.json.Parsed(tailscale.Intent),
    file_name: []const u8,
};

/// Reads the Tailscale Serve ownership note belonging to the desktop Remote
/// connection switch. Prefers the switch's dedicated `desktop-tailscale-serve.json`;
/// treats a legacy shared `tailscale-serve.json` as ours ONLY when it carries
/// our switch owner/requested marker OR matches this desktop's own
/// `desktop-gateway.json` port (upgrade from v0.1.140). A standalone
/// `verde-server service install --tailscale` note is never adopted.
fn readDesktopSwitchIntent(
    io: std.Io,
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    recorded: ?desktop_gateway.State,
    data_dir: []const u8,
) ?DesktopSwitchIntent {
    if (tailscale.readDesktopSavedIntent(io, allocator, state_dir) catch null) |parsed| {
        return .{ .parsed = parsed, .file_name = tailscale.DESKTOP_STATE_FILE };
    }
    var legacy = (tailscale.readSavedIntent(io, allocator, state_dir) catch null) orelse return null;
    const owner_is_switch = if (legacy.value.owner) |owner| std.mem.eql(u8, owner, tailscale.DESKTOP_OWNER) else false;
    if (owner_is_switch or legacy.value.requested) {
        return .{ .parsed = legacy, .file_name = tailscale.STATE_FILE };
    }
    if (recorded) |state| {
        if (state.gateway_port != 0 and desktop_gateway.isDefaultDataDir(state.data_dir, data_dir)) {
            if (tailscale.loopbackTargetPort(legacy.value.target)) |target_port| {
                if (target_port == state.gateway_port) {
                    return .{ .parsed = legacy, .file_name = tailscale.STATE_FILE };
                }
            }
        }
    }
    legacy.deinit();
    return null;
}

fn desktopUninstallWithRunnerDetailed(
    io: std.Io,
    allocator: std.mem.Allocator,
    a: std.mem.Allocator,
    runner: tailscale.Runner,
    raw_data_dir: []const u8,
    default_data_dir: []const u8,
    unit_dir: []const u8,
    state_dir: []const u8,
    fallback_gateway_port: u16,
    listener_probe: ?desktop_gateway.ListenerProbe,
    failed_https_port: ?*u16,
    failed_gateway_port: ?*u16,
) !tailscale.Cleanup {
    const data_dir = std.mem.trimEnd(u8, raw_data_dir, "/");
    const recorded: ?desktop_gateway.State = if (desktop_gateway.readState(io, a, state_dir)) |parsed| parsed.value else |_| null;
    var saved_desktop = readDesktopSwitchIntent(io, allocator, state_dir, recorded, data_dir);
    defer if (saved_desktop) |*item| item.parsed.deinit();

    var owned_ports: std.ArrayList(u16) = .empty;
    if (fallback_gateway_port != 0) {
        try appendUniquePort(a, &owned_ports, fallback_gateway_port);
    }
    if (recorded) |state| {
        if (desktop_gateway.isDefaultDataDir(state.data_dir, data_dir)) {
            try appendUniquePort(a, &owned_ports, state.gateway_port);
        }
    }
    if (saved_desktop) |item| {
        if (tailscale.loopbackTargetPort(item.parsed.value.target)) |p| try appendUniquePort(a, &owned_ports, p);
        if (item.parsed.value.previous) |prev| {
            if (tailscale.loopbackTargetPort(prev.target)) |p| try appendUniquePort(a, &owned_ports, p);
        }
    }

    if (builtin.os.tag == .linux) {
        var units: std.ArrayList([]const u8) = .empty;
        if (recorded) |state| {
            if (state.unit.len > 0 and desktop_gateway.isDefaultDataDir(state.data_dir, data_dir)) {
                try units.append(a, state.unit);
            }
        }
        // Only collect unit files whose ExecStart serves THIS data_dir, so
        // turning off in a second data folder never touches the main Verde's unit.
        if (desktop_gateway.scanUnits(io, a, unit_dir)) |scanned| {
            for (scanned) |cand| {
                if (!desktop_gateway.servesDataDir(cand.args, data_dir, default_data_dir)) continue;
                try appendUniquePort(a, &owned_ports, cand.args.port);
                var seen = false;
                for (units.items) |u| if (std.mem.eql(u8, u, cand.unit)) {
                    seen = true;
                };
                if (!seen) try units.append(a, cand.unit);
            }
        } else |_| {}

        var removed_any_unit = false;
        for (units.items) |unit| {
            const unit_path = try std.fs.path.join(a, &.{ unit_dir, unit });
            const existed = if (std.Io.Dir.cwd().statFile(io, unit_path, .{})) |_| true else |_| false;
            var stopped = runner.run(a, &.{ "systemctl", "--user", "disable", "--now", unit }) catch null;
            if (stopped) |*result| result.deinit(a);
            try service.deleteIfExists(io, unit_dir, unit);
            if (existed) removed_any_unit = true;
        }
        if (removed_any_unit or recorded != null) {
            try runChecked(a, runner, &.{ "systemctl", "--user", "daemon-reload" });
        } else if (units.items.len > 0) {
            var reloaded = runner.run(a, &.{ "systemctl", "--user", "daemon-reload" }) catch null;
            if (reloaded) |*result| result.deinit(a);
        }

        // Verify the service is neither running nor enabled to start at login.
        for (units.items) |unit| {
            const unit_path = try std.fs.path.join(a, &.{ unit_dir, unit });
            if (std.Io.Dir.cwd().statFile(io, unit_path, .{})) |_| {
                return error.ServiceStillRunning;
            } else |_| {}
            var active = runner.run(a, &.{ "systemctl", "--user", "is-active", "--quiet", unit }) catch null;
            if (active) |*result| {
                const is_active = result.code == 0;
                result.deinit(a);
                if (is_active) return error.ServiceStillRunning;
            }
            var enabled = runner.run(a, &.{ "systemctl", "--user", "is-enabled", "--quiet", unit }) catch null;
            if (enabled) |*result| {
                const is_enabled = result.code == 0;
                result.deinit(a);
                if (is_enabled) return error.ServiceStillRunning;
            }
        }
    } else if (builtin.os.tag == .macos) {
        const macos_label = try desktop_gateway.scopedLaunchdLabelAlloc(a, data_dir, default_data_dir);
        const macos_plist = try desktop_gateway.scopedPlistNameAlloc(a, data_dir, default_data_dir);
        if (try desktop_gateway.readLaunchdUnitNamed(io, a, unit_dir, macos_plist)) |plist_args| {
            if (desktop_gateway.servesDataDir(plist_args, data_dir, default_data_dir)) {
                try appendUniquePort(a, &owned_ports, plist_args.port);
            }
        }
        try deactivateMacosDesktopGatewayNamed(io, a, runner, std.c.geteuid(), unit_dir, macos_label, macos_plist);
        const plist_path = try std.fs.path.join(a, &.{ unit_dir, macos_plist });
        if (std.Io.Dir.cwd().statFile(io, plist_path, .{})) |_| return error.ServiceStillRunning else |_| {}
        const target = try std.fmt.allocPrint(a, "gui/{d}/{s}", .{ std.c.geteuid(), macos_label });
        var loaded = runner.run(a, &.{ "launchctl", "print", target }) catch null;
        if (loaded) |*result| {
            const still_loaded = result.code == 0;
            result.deinit(a);
            if (still_loaded) return error.ServiceStillRunning;
        }
    } else return error.UnsupportedPlatform;

    // Verify no Verde gateway for THIS data_dir is still listening on our port(s).
    const ProbeCtx = struct {
        io: std.Io,
        allocator: std.mem.Allocator,
        runner: tailscale.Runner,
        fn probe(ctx: ?*anyopaque, port: u16) anyerror!?desktop_gateway.Listener {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return desktop_gateway.probeListener(self.io, self.allocator, self.runner, port);
        }
    };
    var default_probe_ctx: ProbeCtx = .{ .io = io, .allocator = a, .runner = runner };
    const effective_probe = listener_probe orelse desktop_gateway.ListenerProbe{
        .context = &default_probe_ctx,
        .probe_fn = ProbeCtx.probe,
    };
    for (owned_ports.items) |port| {
        if (effective_probe.probe(port) catch null) |listener| {
            if (listener.process) |proc| {
                if (proc.args) |args| {
                    if (desktop_gateway.servesDataDir(args, data_dir, default_data_dir)) {
                        return error.ServiceStillRunning;
                    }
                }
            }
        }
    }

    const cleanup: tailscale.Cleanup = if (saved_desktop) |item|
        tailscale.cleanupSavedFileDetailedWithPort(io, allocator, runner, state_dir, item.file_name, failed_https_port, failed_gateway_port) catch |err| {
            try writeStderr(io, "error: preserved Tailscale ownership intent because cleanup failed: {s}\n", .{@errorName(err)});
            return err;
        }
    else
        .missing;
    if (cleanup == .preserved_changed) return error.TailscaleExternalPublishRemains;

    // Verify nothing in Tailscale Serve still points at Verde's gateway port(s)
    // (catches hand-made entries, extra Tailscale fields, mixed paths, TCPForward,
    // Foreground entries, or entries added via manual command when no note exists).
    // "Off" is only shown when Verde actually verified nothing is reachable; if
    // Tailscale can't be checked while we have a known port or note, say so.
    if (owned_ports.items.len > 0) {
        const still_published = try tailscale.checkServeTargetsPorts(a, runner, owned_ports.items);
        if (still_published) return error.TailscaleExternalPublishRemains;
    }

    // All three checks passed: service stopped, login start disabled, and
    // nothing in Tailscale still publishes Verde's port. Remove ONLY our
    // switch's own intent note (never a standalone `verde-server` note).
    if (saved_desktop) |item| {
        try tailscale.removeIntentFile(io, state_dir, item.file_name);
    }
    try service.deleteIfExists(io, state_dir, desktop_gateway.STATE_FILE);
    return cleanup;
}

/// Installs or updates the macOS launchd user agent for the chosen gateway
/// port, tears down any prior loaded job cleanly before bootstrapping so
/// `bootstrap` does not race teardown, and clears any disabled override.
fn activateMacosDesktopGateway(
    io: std.Io,
    a: std.mem.Allocator,
    runner: tailscale.Runner,
    uid: u32,
    unit_dir: []const u8,
    artifacts: service.ArtifactPaths,
    data_dir: []const u8,
    token_file: []const u8,
    port: u16,
    origin: []const u8,
) !void {
    return activateMacosDesktopGatewayNamed(
        io,
        a,
        runner,
        uid,
        unit_dir,
        desktop_gateway.LAUNCHD_LABEL,
        desktop_gateway.PLIST,
        artifacts,
        data_dir,
        token_file,
        port,
        origin,
    );
}

fn activateMacosDesktopGatewayNamed(
    io: std.Io,
    a: std.mem.Allocator,
    runner: tailscale.Runner,
    uid: u32,
    unit_dir: []const u8,
    label: []const u8,
    plist_name: []const u8,
    artifacts: service.ArtifactPaths,
    data_dir: []const u8,
    token_file: []const u8,
    port: u16,
    origin: []const u8,
) !void {
    var port_buffer: [8]u8 = undefined;
    const plist = try service.launchdPlistAlloc(a, label, &.{
        artifacts.web,                                      "--static",     artifacts.static_dir,
        "--host",                                           "127.0.0.1",    "--port",
        try std.fmt.bufPrint(&port_buffer, "{d}", .{port}), "--token-file", token_file,
        "--pref-path",                                      data_dir,       "--trusted-proxy-origin",
        origin,
    });
    try service.writeAtomic(io, unit_dir, plist_name, plist, 0o600);
    const domain = try std.fmt.allocPrint(a, "gui/{d}", .{uid});
    const target = try std.fmt.allocPrint(a, "gui/{d}/{s}", .{ uid, label });
    const plist_path = try std.fs.path.join(a, &.{ unit_dir, plist_name });
    var booted_out = runner.run(a, &.{ "launchctl", "bootout", target }) catch null;
    if (booted_out) |*result| {
        const had_existing = result.code == 0;
        result.deinit(a);
        if (had_existing) {
            // Wait briefly for launchd teardown before bootstrap so the old
            // gateway process releases the port and launchd doesn't return EIO.
            var attempts: usize = 0;
            while (attempts < 20) : (attempts += 1) {
                var check = runner.run(a, &.{ "launchctl", "print", target }) catch break;
                const still_loaded = check.code == 0;
                check.deinit(a);
                if (!still_loaded) break;
                std.Io.sleep(io, .fromMilliseconds(100), .awake) catch break;
            }
        }
    }
    var enabled = runner.run(a, &.{ "launchctl", "enable", target }) catch null;
    if (enabled) |*result| result.deinit(a);
    var booted = try runner.run(a, &.{ "launchctl", "bootstrap", domain, plist_path });
    defer booted.deinit(a);
    if (booted.code != 0) return error.LaunchctlFailed;
}

fn deactivateMacosDesktopGateway(
    io: std.Io,
    a: std.mem.Allocator,
    runner: tailscale.Runner,
    uid: u32,
    unit_dir: []const u8,
) !void {
    return deactivateMacosDesktopGatewayNamed(io, a, runner, uid, unit_dir, desktop_gateway.LAUNCHD_LABEL, desktop_gateway.PLIST);
}

fn deactivateMacosDesktopGatewayNamed(
    io: std.Io,
    a: std.mem.Allocator,
    runner: tailscale.Runner,
    uid: u32,
    unit_dir: []const u8,
    label: []const u8,
    plist_name: []const u8,
) !void {
    const target = try std.fmt.allocPrint(a, "gui/{d}/{s}", .{ uid, label });
    var booted_out = runner.run(a, &.{ "launchctl", "bootout", target }) catch null;
    if (booted_out) |*result| result.deinit(a);
    try service.deleteIfExists(io, unit_dir, plist_name);
}

fn jsonFailureCommand(options: config.Options) bool {
    return (options.command == .serve and options.tailscale) or options.command == .service_uninstall;
}

/// Stable machine-readable failure codes for setup blockers the desktop maps
/// to one user action each; everything else is `failed` with its message.
fn failureCode(err: anyerror) []const u8 {
    return switch (err) {
        error.TailscaleCliMissing, error.TailscaleCliUnavailable => "tailscale_missing",
        error.TailscaleNotRunning => "tailscale_not_running",
        error.TailscaleNotLoggedIn => "tailscale_not_logged_in",
        error.TailscaleHttpsDisabled => "tailscale_https_disabled",
        error.TailscalePermissionDenied => "tailscale_permission_denied",
        error.TailscaleFunnelEnabled => "tailscale_funnel_enabled",
        error.TailscaleExternalPublishRemains => "tailscale_external_publish_remains",
        error.TailscaleTimedOut => "tailscale_timeout",
        error.NoInternet => "no_internet",
        error.UnsupportedPlatform => "unsupported_platform",
        error.TailscaleLifecycleLockFailed => "busy",
        error.GatewayStartupTimedOut => "gateway_timeout",
        error.PublicGatewayStartupTimedOut => "public_endpoint_unreachable",
        error.SystemctlFailed, error.LaunchctlFailed, error.ServiceStillRunning => "gateway_failed",
        else => "failed",
    };
}

fn emitJsonFailure(io: std.Io, allocator: std.mem.Allocator, err: anyerror) !void {
    const encoded = try std.json.Stringify.valueAlloc(allocator, FailureResult{
        .code = failureCode(err),
        .@"error" = @errorName(err),
        .message = errorMessage(err),
    }, .{});
    defer allocator.free(encoded);
    try writeStdout(io, "{s}\n", .{encoded});
}

fn protectFailedTailscaleMutation(
    io: std.Io,
    allocator: std.mem.Allocator,
    runner: tailscale.Runner,
    state_dir: []const u8,
    prepared: tailscale.Prepared,
) void {
    protectFailedTailscaleMutationFile(io, allocator, runner, state_dir, tailscale.STATE_FILE, prepared);
}

fn protectFailedTailscaleMutationFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    runner: tailscale.Runner,
    state_dir: []const u8,
    file_name: []const u8,
    prepared: tailscale.Prepared,
) void {
    const cleanup = tailscale.rollbackExact(
        allocator,
        runner,
        prepared.origin,
        prepared.target,
        prepared.https_port,
        prepared.owned_etag,
    ) catch |err| {
        std.log.err(
            "preserved Tailscale ownership intent because rollback failed: {s}",
            .{@errorName(err)},
        );
        return;
    };
    switch (cleanup) {
        .removed, .missing => {
            tailscale.removeIntentFile(io, state_dir, file_name) catch |err| {
                std.log.err("preserved Tailscale intent because local cleanup failed: {s}", .{@errorName(err)});
                return;
            };
        },
        .preserved_changed => std.log.err(
            "preserved Tailscale ownership intent because rollback found changed configuration",
            .{},
        ),
        .not_owned => std.log.err(
            "preserved non-owning Tailscale intent during failed setup",
            .{},
        ),
    }
}

fn runSystemctl(io: std.Io, allocator: std.mem.Allocator, tail: []const []const u8) !void {
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    try args.appendSlice(allocator, &.{ "systemctl", "--user" });
    try args.appendSlice(allocator, tail);
    if (try runInherited(io, allocator, args.items) != 0) return error.SystemctlFailed;
}

fn systemctlActive(io: std.Io, allocator: std.mem.Allocator, unit: []const u8) !bool {
    return try runInherited(io, allocator, &.{ "systemctl", "--user", "is-active", "--quiet", unit }) == 0;
}

fn serviceActive(io: std.Io, allocator: std.mem.Allocator, systemd_unit: []const u8, launchd_label: []const u8) !bool {
    if (builtin.os.tag == .linux) return systemctlActive(io, allocator, systemd_unit);
    if (builtin.os.tag == .macos) {
        const target = try std.fmt.allocPrint(allocator, "gui/{d}/{s}", .{ std.c.geteuid(), launchd_label });
        defer allocator.free(target);
        return try runInherited(io, allocator, &.{ "launchctl", "print", target }) == 0;
    }
    return error.UnsupportedPlatform;
}

fn printLingerGuidance(io: std.Io, allocator: std.mem.Allocator) !void {
    const uid = if (@import("builtin").os.tag == .windows) "" else try std.fmt.allocPrint(allocator, "{d}", .{std.c.geteuid()});
    defer if (uid.len > 0) allocator.free(uid);
    if (uid.len == 0) return;
    const result = runCaptured(allocator, io, &.{ "loginctl", "show-user", uid, "--property=Linger", "--value" }) catch {
        try writeStdout(io, "Lingering: unknown. Ask an administrator about `loginctl enable-linger` if boot-before-login is required.\n", .{});
        return;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const enabled = std.mem.eql(u8, std.mem.trim(u8, result.stdout, &std.ascii.whitespace), "yes");
    try writeStdout(io, "Lingering: {s}. Verde never changes this privilege policy automatically.\n", .{if (enabled) "enabled" else "disabled"});
}

fn gatewayReachable(io: std.Io, port: u16) bool {
    var address = std.Io.net.IpAddress.parseLiteral("127.0.0.1") catch return false;
    address.setPort(port);
    const stream = address.connect(io, .{
        .mode = .stream,
        .timeout = .none,
    }) catch return false;
    stream.close(io);
    return true;
}

fn runInherited(io: std.Io, _: std.mem.Allocator, argv: []const []const u8) !u8 {
    var child = try std.process.spawn(io, .{ .argv = argv });
    return termExitCode(try child.wait(io));
}

fn runCaptured(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !std.process.RunResult {
    return std.process.run(allocator, io, .{ .argv = argv, .stdout_limit = .limited(1024 * 1024), .stderr_limit = .limited(256 * 1024) });
}

fn termExitCode(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

fn jsonOk(allocator: std.mem.Allocator, encoded: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, encoded, .{}) catch return false;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return false,
    };
    const value = object.get("ok") orelse return false;
    return switch (value) {
        .bool => |ok| ok,
        else => false,
    };
}

fn printHelp(io: std.Io) !void {
    try writeStdout(io,
        \\verde-server — account-free Verde runtime operator
        \\
        \\Usage:
        \\  verde-server init [--data-dir PATH] [--token-file PATH]
        \\  verde-server serve [--tailscale] [--tailscale-https-port PORT] [--no-qr] [--data-dir PATH] [--token-file PATH] [--gateway-port PORT]
        \\  verde-server status [--json]
        \\  verde-server tailscale doctor|status [--tailscale-https-port PORT] [--json]
        \\  verde-server pair create [--preset full|chat|monitor] [--no-qr] [daemon pair options]
        \\  verde-server pair list|revoke [daemon pair options]
        \\  verde-server device list|revoke [daemon device options]
        \\  verde-server connect [--headless] [--install-service]
        \\  verde-server connect status|unlink|logout [--json]
        \\  verde-server service install [--tailscale] [--tailscale-https-port PORT] [--no-start]
        \\  verde-server service status [--json]
        \\  verde-server service update
        \\  verde-server service uninstall [--desktop]
        \\  verde-server serve --tailscale --desktop [--data-dir PATH] [--json]
        \\  verde-server version
        \\
        \\All paths passed to services are absolute. Pair/device operations delegate
        \\to the owner-only daemon transport. Raw tokens are never accepted in argv.
        \\Pair create accepts repeated --scope SCOPE options (an explicit grant set).
        \\Presets: full (default, all scopes, uncapped), chat (read/chat/approve,
        \\supervised turns, no terminal writes or processes), monitor (read + push).
        \\--preset cannot be combined with --scope (custom scopes).
        \\Existing grants and devices keep their stored scopes; new scopes are not
        \\added automatically. Device list shows granted scopes; revoke removes access.
        \\The production gateway port defaults to 7420. `serve --tailscale`
        \\keeps verde-web on loopback, installs the user service, and configures
        \\only the requested unoccupied Tailscale HTTPS listener. It never replaces
        \\another route. Use `tailscale doctor --json` before setup or select a
        \\dedicated listener with `--tailscale-https-port`; Pair uses that exact URL.
        \\With that saved URL, `pair create` prints the Verde import link, a phone
        \\App Link, and (on a terminal, unless --no-qr or --json) a QR code.
        \\`connect` discovers its saved or environment-configured control plane,
        \\uses OIDC device authorization, and removes the provider bearer after
        \\linking. --control-plane, --descriptor-file, and --credential-file are
        \\advanced/testing overrides.
        \\
    , .{});
}

fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidArguments, error.UnknownCommand => "invalid command or options; run `verde-server help`",
        error.PathMustBeAbsolute => "service and runtime paths must be absolute",
        error.UnsafeSystemdPath => "systemd service paths cannot contain whitespace or control characters",
        error.UnsafeServicePath => "service paths cannot contain control characters",
        error.InsecureTokenFilePermissions => "gateway token file must be owner-only",
        error.TokenFileSymlink => "gateway token file must not be a symlink",
        error.ServiceNotInstalled => "service is not installed; run `verde-server service install`",
        error.UpdateRolledBack => "candidate failed health checks and the previous release was restored",
        error.UpdateRollbackFailed => "candidate failed and automatic rollback also failed; inspect systemd-user units",
        error.UnverifiedCandidate => "no Verde-verified update candidate is available; refusing supplied URLs, versions, and replacement directories",
        error.Unhealthy => "one or more runtime components are unhealthy",
        error.TailscaleCliMissing, error.TailscaleCliUnavailable => "the `tailscale` CLI is required and must be executable",
        error.TailscaleNotRunning, error.TailscaleNotLoggedIn => "Tailscale must be running and logged in on this device",
        error.TailscaleHttpsDisabled => "Tailscale HTTPS certificates are not enabled for this tailnet",
        error.TailscalePermissionDenied => "Tailscale only lets an administrator change this Serve configuration",
        error.TailscaleExternalPublishRemains => "something else on this computer still publishes Verde's address in Tailscale",
        error.ServiceStillRunning => "Verde's gateway service is still running or enabled at login",
        error.TailscaleFunnelEnabled => "Tailscale Funnel is exposing Verde's port to the public internet",
        error.TailscaleTimedOut => "Tailscale did not respond before the deadline",
        error.NoInternet => "this computer is offline and cannot reach Tailscale",
        error.TailscaleServeConflict => "the requested Tailscale Serve listener is occupied; Verde made no change (see the diagnostic above)",
        error.TailscaleServeChanged => "Tailscale Serve changed concurrently; Verde's compare-and-set made no change",
        error.TailscaleServeCasUnavailable => "Tailscale's local compare-and-set API is unavailable; Verde refused to mutate Serve configuration",
        error.TailscaleLifecycleLockFailed => "the Tailscale lifecycle lock could not be acquired; Verde refused to change services, Serve configuration, or ownership intent",
        error.DesktopGatewayBlocked => "the desktop gateway port is in use; Verde changed nothing (see the message above)",
        error.TailscaleServePostwriteUnverified => "Tailscale accepted the Serve update, but its resulting version could not be verified; Verde preserved recovery intent and will not claim or automatically remove it",
        error.TailscaleServeCleanupPreserved => "Tailscale cleanup was not exact; the listener and recoverable ownership intent were preserved",
        error.TailscaleIntentConflict => "a different Tailscale ownership intent already exists; Verde preserved it and refused to mutate Serve configuration",
        error.ConnectControlPlaneRequired => "no Connect control plane is configured; set VERDE_CONNECT_CONTROL_PLANE or pass --control-plane URL",
        error.ConnectDescriptorUnavailable => "no runtime descriptor could be derived; configure Tailscale Serve first or use advanced --descriptor-file PATH",
        error.ConnectDeviceFlowUnavailable => "the configured OIDC provider does not advertise RFC 8628 device authorization",
        error.OidcRequestTimedOut => "the OIDC or control-plane HTTPS request timed out",
        error.PublicGatewayStartupTimedOut => "the public Tailscale HTTPS runtime endpoint did not become ready in time",
        else => @errorName(err),
    };
}

fn exitCode(err: anyerror) u8 {
    return switch (err) {
        error.InvalidArguments, error.UnknownCommand => 2,
        error.Unhealthy, error.ChildFailed, error.DaemonCommandFailed, error.SystemctlFailed, error.TailscaleServeConflict => 3,
        else => 4,
    };
}

fn writeStdout(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buffer: [16 * 1024]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io, &buffer);
    defer writer.interface.flush() catch {};
    try writer.interface.print(fmt, args);
}

fn writeStderr(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stderr().writerStreaming(io, &buffer);
    defer writer.interface.flush() catch {};
    try writer.interface.print(fmt, args);
}

fn writeSensitiveStdout(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buffer: [16 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &buffer);
    var writer = std.Io.File.stdout().writerStreaming(io, &buffer);
    defer writer.interface.flush() catch {};
    try writer.interface.print(fmt, args);
}

test {
    std.testing.refAllDecls(@This());
    _ = config;
    _ = service;
    _ = supervisor;
    _ = tailscale;
    _ = oidc;
    _ = desktop_gateway;
}

test "Pair URL keeps the one-time code in the fragment" {
    const url = try pairUrlAlloc(
        std.testing.allocator,
        "https://runtime.tail.ts.net",
        "0123456789abcdef0123456789abcdef",
        repeatString("ab", 32),
    );
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings(
        "verde://pair?host=https%3A%2F%2Fruntime.tail.ts.net&grant_id=0123456789abcdef0123456789abcdef#code=" ++ repeatString("ab", 32),
        url,
    );
    const query_end = std.mem.indexOfScalar(u8, url, '#').?;
    try std.testing.expect(std.mem.indexOf(u8, url[0..query_end], repeatString("ab", 8)) == null);
}

test "App Link escapes the HTTPS origin and keeps the code only in the fragment" {
    const url = try appLinkUrlAlloc(
        std.testing.allocator,
        "https://runtime.tail.ts.net:8443",
        "0123456789abcdef0123456789abcdef",
        repeatString("ab", 32),
    );
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings(
        "https://verdeai.dev/pair?host=https%3A%2F%2Fruntime.tail.ts.net%3A8443&grant_id=0123456789abcdef0123456789abcdef#code=" ++ repeatString("ab", 32),
        url,
    );
    const fragment = std.mem.indexOfScalar(u8, url, '#').?;
    try std.testing.expect(std.mem.indexOf(u8, url[0..fragment], repeatString("ab", 8)) == null);
    try std.testing.expectError(error.InvalidPairGrantResponse, appLinkUrlAlloc(
        std.testing.allocator,
        "https://runtime.tail.ts.net",
        "invalid",
        repeatString("ab", 32),
    ));
}

test "resolved paths are freed at the length they were reserved with" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, options: config.Options) !void {
            var resolved = try resolve(allocator, std.testing.io, env, options);
            resolved.deinit();
        }
    };
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectError(error.HomeUnavailable, Check.run(std.testing.allocator, &env, .{ .command = .status }));
    try env.put("HOME", "/home/verde");
    // Every allocation fails once, so each early return of `resolve` is freed too.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{ &env, config.Options{ .command = .status } });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{ &env, config.Options{ .command = .serve, .desktop = true } });
}

test "JSON failures map setup blockers to stable codes" {
    try std.testing.expectEqualStrings("tailscale_missing", failureCode(error.TailscaleCliMissing));
    try std.testing.expectEqualStrings("tailscale_not_logged_in", failureCode(error.TailscaleNotLoggedIn));
    try std.testing.expectEqualStrings("tailscale_not_running", failureCode(error.TailscaleNotRunning));
    try std.testing.expectEqualStrings("tailscale_https_disabled", failureCode(error.TailscaleHttpsDisabled));
    try std.testing.expectEqualStrings("tailscale_permission_denied", failureCode(error.TailscalePermissionDenied));
    try std.testing.expectEqualStrings("tailscale_funnel_enabled", failureCode(error.TailscaleFunnelEnabled));
    try std.testing.expectEqualStrings("tailscale_timeout", failureCode(error.TailscaleTimedOut));
    try std.testing.expectEqualStrings("no_internet", failureCode(error.NoInternet));
    try std.testing.expectEqualStrings("gateway_failed", failureCode(error.SystemctlFailed));
    try std.testing.expectEqualStrings("gateway_timeout", failureCode(error.GatewayStartupTimedOut));
    try std.testing.expectEqualStrings("public_endpoint_unreachable", failureCode(error.PublicGatewayStartupTimedOut));
    try std.testing.expectEqualStrings("unsupported_platform", failureCode(error.UnsupportedPlatform));
    try std.testing.expectEqualStrings("failed", failureCode(error.OutOfMemory));
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, UninstallResult{ .tailscale_cleanup = .not_owned }, .{});
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings(
        \\{"schema_version":1,"ok":true,"code":"service_uninstalled","tailscale_cleanup":"not_owned"}
    , encoded);
}

test "public readiness requires the frozen runtime metadata and matching runtime ID" {
    const origin = "https://runtime.tail.ts.net";
    const expected_id = "0123456789abcdef0123456789abcdef";
    const valid =
        \\{"access_protocol_version":1,"runtime_id":"0123456789abcdef0123456789abcdef","instance_id":"00112233445566778899aabbccddeeff","https_url":"https://runtime.tail.ts.net","wss_url":"wss://runtime.tail.ts.net/ws","capabilities":["access.pair.v1"]}
    ;
    try std.testing.expect(runtimeMetadataMatches(std.testing.allocator, valid, origin, expected_id));
    try std.testing.expect(!runtimeMetadataMatches(std.testing.allocator, valid, origin, "fedcba9876543210fedcba9876543210"));
    try std.testing.expect(!runtimeMetadataMatches(std.testing.allocator, valid, "https://other.tail.ts.net", expected_id));
    try std.testing.expect(!runtimeMetadataMatches(std.testing.allocator,
        \\{"access_protocol_version":1,"runtime_id":"0123456789abcdef0123456789abcdef","instance_id":"00112233445566778899aabbccddeeff","https_url":"https://runtime.tail.ts.net","wss_url":"wss://runtime.tail.ts.net/ws","capabilities":[]}
    , origin, expected_id));
    // Current gateways also advertise idempotent exchange and approval pairing.
    try std.testing.expect(runtimeMetadataMatches(std.testing.allocator,
        \\{"access_protocol_version":1,"runtime_id":"0123456789abcdef0123456789abcdef","instance_id":"00112233445566778899aabbccddeeff","https_url":"https://runtime.tail.ts.net","wss_url":"wss://runtime.tail.ts.net/ws","capabilities":["access.pair.v1","access.pair.idempotent.v1","access.pair.request.v1"]}
    , origin, expected_id));
}

test "macOS launchd lifecycle writes chosen port into plist, enables/bootstraps, and uninstalls cleanly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const unit_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(unit_dir);

    const FakeLaunchctl = struct {
        calls: [8][64]u8 = undefined,
        call_lens: [8]usize = @splat(0),
        count: usize = 0,
        bootout_code: u8 = 3, // ESRCH when not previously loaded

        fn run(ctx: *anyopaque, a: std.mem.Allocator, argv: []const []const u8) !tailscale.CommandResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const joined = try std.mem.join(a, " ", argv);
            defer a.free(joined);
            if (self.count < self.calls.len) {
                const n = @min(joined.len, self.calls[self.count].len);
                @memcpy(self.calls[self.count][0..n], joined[0..n]);
                self.call_lens[self.count] = n;
                self.count += 1;
            }
            const code: u8 = if (argv.len >= 2 and std.mem.eql(u8, argv[1], "bootout"))
                self.bootout_code
            else if (argv.len >= 2 and std.mem.eql(u8, argv[1], "print"))
                1
            else
                0;
            return .{ .code = code, .stdout = try a.dupe(u8, ""), .stderr = try a.dupe(u8, "") };
        }
    };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: FakeLaunchctl = .{};
    const runner: tailscale.Runner = .{ .context = &fake, .run_fn = FakeLaunchctl.run };
    const artifacts: service.ArtifactPaths = .{
        .server = "/Applications/Verde.app/Contents/MacOS/verde-server",
        .daemon = "/Applications/Verde.app/Contents/MacOS/verde-daemon",
        .web = "/Applications/Verde.app/Contents/MacOS/verde-web",
        .static_dir = "/Applications/Verde.app/Contents/Resources/web",
        .provider_bridge = "/Applications/Verde.app/Contents/Resources/provider_bridge.mjs",
    };

    // Turn on with a non-default free port (6784) when 6783 was taken.
    try activateMacosDesktopGateway(
        std.testing.io,
        a,
        runner,
        501,
        unit_dir,
        artifacts,
        "/Users/alice/Library/Application Support/verde/Native",
        "/Users/alice/Library/Application Support/verde/web/token",
        6784,
        "https://mac.tail1.ts.net",
    );
    try std.testing.expectEqual(@as(usize, 3), fake.count);
    try std.testing.expectEqualStrings("launchctl bootout gui/501/dev.verde.desktop.web", fake.calls[0][0..fake.call_lens[0]]);
    try std.testing.expectEqualStrings("launchctl enable gui/501/dev.verde.desktop.web", fake.calls[1][0..fake.call_lens[1]]);
    try std.testing.expect(std.mem.startsWith(u8, fake.calls[2][0..fake.call_lens[2]], "launchctl bootstrap gui/501 "));

    // Plist persists RunAtLoad, KeepAlive, and the chosen port 6784 across reboots.
    const plist_bytes = try tmp.dir.readFileAlloc(std.testing.io, desktop_gateway.PLIST, a, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, plist_bytes, "<key>RunAtLoad</key><true/>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist_bytes, "<key>KeepAlive</key><true/>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist_bytes, "<string>--port</string>\n<string>6784</string>") != null);
    const parsed = (try desktop_gateway.readLaunchdUnit(std.testing.io, a, unit_dir)).?;
    try std.testing.expectEqual(@as(u16, 6784), parsed.port);

    // Turning off boots out the agent and deletes the plist.
    fake.count = 0;
    fake.bootout_code = 0;
    try deactivateMacosDesktopGateway(std.testing.io, a, runner, 501, unit_dir);
    try std.testing.expectEqual(@as(usize, 1), fake.count);
    try std.testing.expectEqualStrings("launchctl bootout gui/501/dev.verde.desktop.web", fake.calls[0][0..fake.call_lens[0]]);
    try std.testing.expect((try desktop_gateway.readLaunchdUnit(std.testing.io, a, unit_dir)) == null);
}

test "desktopUninstall verifies service stopped, not enabled at login, nothing in Tailscale points at port, and isolates second data folder" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const FakeOffRunner = struct {
        serve_json: []const u8 = "{}",
        service_still_active: bool = false,
        service_still_enabled: bool = false,
        touched_main_unit: bool = false,

        fn run(ctx: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !tailscale.CommandResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (argv.len >= 3 and std.mem.eql(u8, argv[0], "systemctl")) {
                const sub = argv[2];
                const unit = if (argv.len >= 4) argv[argv.len - 1] else "";
                if (std.mem.eql(u8, unit, desktop_gateway.DEFAULT_UNIT) and !std.mem.eql(u8, sub, "daemon-reload")) {
                    self.touched_main_unit = true;
                }
                if (std.mem.eql(u8, sub, "is-active")) {
                    return .{ .code = if (self.service_still_active) 0 else 3, .stdout = try alloc.dupe(u8, ""), .stderr = try alloc.dupe(u8, "") };
                }
                if (std.mem.eql(u8, sub, "is-enabled")) {
                    return .{ .code = if (self.service_still_enabled) 0 else 1, .stdout = try alloc.dupe(u8, ""), .stderr = try alloc.dupe(u8, "") };
                }
                return .{ .code = 0, .stdout = try alloc.dupe(u8, ""), .stderr = try alloc.dupe(u8, "") };
            }
            if (argv.len >= 2 and std.mem.eql(u8, argv[0], "tailscale") and std.mem.eql(u8, argv[1], "status")) {
                return .{
                    .code = 0,
                    .stdout = try alloc.dupe(u8, "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true}}"),
                    .stderr = try alloc.dupe(u8, ""),
                };
            }
            if (argv.len >= 5 and std.mem.eql(u8, argv[0], "tailscale") and std.mem.eql(u8, argv[4], "serve-config")) {
                const resp = try std.fmt.allocPrint(alloc, "HTTP/1.1 200 OK\r\nEtag: \"e1\"\r\nContent-Length: {d}\r\n\r\n{s}", .{ self.serve_json.len, self.serve_json });
                return .{ .code = 0, .stdout = resp, .stderr = try alloc.dupe(u8, "") };
            }
            return .{ .code = 0, .stdout = try alloc.dupe(u8, ""), .stderr = try alloc.dupe(u8, "") };
        }
    };

    const NoListener = struct {
        fn probe(_: ?*anyopaque, _: u16) anyerror!?desktop_gateway.Listener {
            return null;
        }
    };
    var dummy: u8 = 0;
    const no_listener: desktop_gateway.ListenerProbe = .{ .context = &dummy, .probe_fn = NoListener.probe };

    // Case 1: Service manager refuses to stop the service (still active) -> refuses to say Off.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        const unit_dir = try std.fs.path.join(a, &.{ root, "units" });
        const state_dir = try std.fs.path.join(a, &.{ root, "state" });
        const data_dir = try std.fs.path.join(a, &.{ root, "data" });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, unit_dir);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, state_dir);
        try desktop_gateway.writeState(std.testing.io, a, state_dir, .{
            .unit = desktop_gateway.DEFAULT_UNIT,
            .gateway_port = 6783,
            .data_dir = data_dir,
            .token_file = "/tmp/t",
            .active_version = "1",
            .active_root = "/opt/v",
        });
        var fake: FakeOffRunner = .{ .service_still_active = true };
        try std.testing.expectError(error.ServiceStillRunning, desktopUninstallWithRunner(
            std.testing.io,
            std.testing.allocator,
            a,
            .{ .context = &fake, .run_fn = FakeOffRunner.run },
            data_dir,
            data_dir,
            unit_dir,
            state_dir,
            0,
            no_listener,
            null,
        ));
    }

    // Case 2: Hand-made Tailscale entry (verde_owned = false) still points at Verde's port -> refuses Off with TailscaleExternalPublishRemains.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        const unit_dir = try std.fs.path.join(a, &.{ root, "units" });
        const state_dir = try std.fs.path.join(a, &.{ root, "state" });
        const data_dir = try std.fs.path.join(a, &.{ root, "data" });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, unit_dir);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, state_dir);
        try desktop_gateway.writeState(std.testing.io, a, state_dir, .{
            .unit = desktop_gateway.DEFAULT_UNIT,
            .gateway_port = 6783,
            .data_dir = data_dir,
            .token_file = "/tmp/t",
            .active_version = "1",
            .active_root = "/opt/v",
        });
        var fake: FakeOffRunner = .{
            .serve_json = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}",
        };
        try std.testing.expectError(error.TailscaleExternalPublishRemains, desktopUninstallWithRunner(
            std.testing.io,
            std.testing.allocator,
            a,
            .{ .context = &fake, .run_fn = FakeOffRunner.run },
            data_dir,
            data_dir,
            unit_dir,
            state_dir,
            0,
            no_listener,
            null,
        ));
        // Once the hand-made entry is removed, Check again succeeds and says Off!
        fake.serve_json = "{}";
        const res = try desktopUninstallWithRunner(
            std.testing.io,
            std.testing.allocator,
            a,
            .{ .context = &fake, .run_fn = FakeOffRunner.run },
            data_dir,
            data_dir,
            unit_dir,
            state_dir,
            0,
            no_listener,
            null,
        );
        try std.testing.expectEqual(tailscale.Cleanup.missing, res);
    }

    // Case 2b: No tailscale-serve.json and no desktop-gateway.json, ONLY saved fallback_gateway_port -> STILL checks Tailscale and refuses false Off!
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        const unit_dir = try std.fs.path.join(a, &.{ root, "units" });
        const state_dir = try std.fs.path.join(a, &.{ root, "state" });
        const data_dir = try std.fs.path.join(a, &.{ root, "data" });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, unit_dir);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, state_dir);
        var fake: FakeOffRunner = .{
            .serve_json = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}",
        };
        try std.testing.expectError(error.TailscaleExternalPublishRemains, desktopUninstallWithRunner(
            std.testing.io,
            std.testing.allocator,
            a,
            .{ .context = &fake, .run_fn = FakeOffRunner.run },
            data_dir,
            data_dir,
            unit_dir,
            state_dir,
            6783,
            no_listener,
            null,
        ));
    }

    // Case 3: Turning off in a second data folder NEVER touches main Verde's unit file or Tailscale entry!
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        const unit_dir = try std.fs.path.join(a, &.{ root, "units" });
        const main_data = try std.fs.path.join(a, &.{ root, "main" });
        const second_data = try std.fs.path.join(a, &.{ root, "second" });
        const second_state = try std.fs.path.join(a, &.{ root, "state-second" });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, unit_dir);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, second_state);
        const main_unit_text = try desktop_gateway.unitAlloc(a, .{
            .server = "/opt/v/bin/verde-server",
            .daemon = "/opt/v/bin/verde-daemon",
            .web = "/opt/v/bin/verde-web",
            .static_dir = "/opt/v/share/verde/web",
            .provider_bridge = "/opt/v/share/verde/provider_bridge.mjs",
        }, main_data, "/tmp/main-tok", 6783, "https://box.ts.net");
        try service.writeAtomic(std.testing.io, unit_dir, desktop_gateway.DEFAULT_UNIT, main_unit_text, 0o600);

        var fake: FakeOffRunner = .{
            .serve_json = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}",
        };
        _ = try desktopUninstallWithRunner(
            std.testing.io,
            std.testing.allocator,
            a,
            .{ .context = &fake, .run_fn = FakeOffRunner.run },
            second_data,
            main_data,
            unit_dir,
            second_state,
            0,
            no_listener,
            null,
        );
        // Main Verde's unit file was never touched and still exists!
        try std.testing.expect(!fake.touched_main_unit);
        const main_unit_path = try std.fs.path.join(a, &.{ unit_dir, desktop_gateway.DEFAULT_UNIT });
        _ = try std.Io.Dir.cwd().statFile(std.testing.io, main_unit_path, .{});
    }
}

/// Comptime replacement for the `**` string repetition removed in Zig 0.17.
fn repeatString(comptime s: []const u8, comptime n: usize) *const [s.len * n:0]u8 {
    const repeated = comptime blk: {
        @setEvalBranchQuota(1000 + 2 * n);
        var buf: [s.len * n:0]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        break :blk buf;
    };
    return &repeated;
}

const RcWorld = struct {
    serve: []const u8,
    dns: []const u8 = "box.ts.net",
    fn run(ctx: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !tailscale.CommandResult {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const e = try alloc.dupe(u8, "");
        if (std.mem.eql(u8, argv[0], "systemctl")) return .{ .code = if (argv.len > 2 and std.mem.startsWith(u8, argv[2], "is-")) 3 else 0, .stdout = try alloc.dupe(u8, ""), .stderr = e };
        if (std.mem.eql(u8, argv[1], "version")) return .{ .code = 0, .stdout = try alloc.dupe(u8, "1.92.0"), .stderr = e };
        if (std.mem.eql(u8, argv[1], "status")) return .{ .code = 0, .stdout = try std.fmt.allocPrint(alloc, "{{\"BackendState\":\"Running\",\"Self\":{{\"DNSName\":\"{s}.\",\"Online\":true}},\"CertDomains\":[\"{s}\"]}}", .{ self.dns, self.dns }), .stderr = e };
        return .{ .code = 0, .stdout = try std.fmt.allocPrint(alloc, "HTTP/1.1 200 OK\r\nEtag: \"e1\"\r\nContent-Length: {d}\r\n\r\n{s}", .{ self.serve.len, self.serve }), .stderr = e };
    }
    fn denied(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) anyerror![]u8 {
        return error.TailscalePermissionDenied;
    }
    fn none(_: ?*anyopaque, _: u16) anyerror!?desktop_gateway.Listener {
        return null;
    }
    fn offDetailed(self: *RcWorld, a: std.mem.Allocator, dir: []const u8, port: u16, failed_https: *u16, failed_gw: *u16) !tailscale.Cleanup {
        var d: u8 = 0;
        return desktopUninstallWithRunnerDetailed(std.testing.io, std.testing.allocator, a, .{ .context = self, .run_fn = RcWorld.run, .cas_fn = RcWorld.denied }, "/d", "/d", dir, dir, port, .{ .context = &d, .probe_fn = none }, failed_https, failed_gw);
    }
};

test "desktopUninstall reports actual old entry gateway port on permission denied after port change" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const ours = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}";
    var w: RcWorld = .{ .serve = ours };
    const r: tailscale.Runner = .{ .context = &w, .run_fn = RcWorld.run, .cas_fn = RcWorld.denied };

    // G1: 6783 was taken, Verde wants 6784, change is refused; note records 6784 with previous 6783.
    const prior: tailscale.OwnedPrior = .{ .origin = "https://box.ts.net", .target = "http://127.0.0.1:6783", .https_port = 443 };
    var p = try tailscale.prepareAutoPort(std.testing.allocator, r, 6784, 443, prior);
    defer p.deinit();
    try std.testing.expectError(error.TailscalePermissionDenied, tailscale.apply(std.testing.allocator, r, &p));
    try std.testing.expect(!p.current_already_matches);
    try tailscale.writeRequestedIntent(std.testing.io, std.testing.allocator, dir, p, prior);

    var failed_https: u16 = 0;
    var failed_gw: u16 = 0;
    try std.testing.expectError(error.TailscalePermissionDenied, w.offDetailed(a, dir, 6784, &failed_https, &failed_gw));
    try std.testing.expectEqual(@as(u16, 443), failed_https);
    try std.testing.expectEqual(@as(u16, 6783), failed_gw);

    // G2: administrator removed it -> Off is honest.
    w.serve = "{}";
    try std.testing.expectEqual(tailscale.Cleanup.missing, try w.offDetailed(a, dir, 6784, &failed_https, &failed_gw));

    // G3: renamed computer with closed TCP port & dead old entry -> Off succeeds; open TCP port -> refuses false Off.
    w.dns = "new.ts.net";
    w.serve = "{\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}";
    _ = try w.offDetailed(a, dir, 6783, &failed_https, &failed_gw);
    w.serve = ours;
    try std.testing.expectError(error.TailscaleExternalPublishRemains, w.offDetailed(a, dir, 6783, &failed_https, &failed_gw));

    // G4: another app's path + Funnel on 443 -> server automatically chooses 8443.
    w.dns = "box.ts.net";
    w.serve = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/notes\":{\"Proxy\":\"http://127.0.0.1:3000\"}}}},\"AllowFunnel\":{\"box.ts.net:443\":true}}";
    var q = try tailscale.prepareAutoPort(std.testing.allocator, r, 6783, 443, null);
    defer q.deinit();
    try std.testing.expectEqual(@as(u16, 8443), q.https_port);
}

test "desktop Off leaves standalone verde-server entry alone and handles legacy v0.1.140 upgrades safely" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const CasWorld = struct {
        serve: []const u8,
        changed: usize = 0,
        fn run(ctx: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !tailscale.CommandResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var w: RcWorld = .{ .serve = self.serve };
            return RcWorld.run(&w, alloc, argv);
        }
        fn cas(ctx: *anyopaque, alloc: std.mem.Allocator, _: []const u8, _: []const u8) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.changed += 1;
            self.serve = "{}";
            return alloc.dupe(u8, "e2");
        }
    };

    // 1. H2: standalone `verde-server service install --tailscale` (port 7420)
    //    writes `tailscale-serve.json` with no desktop owner and no desktop-gateway.json.
    //    Desktop Off must NOT change Tailscale or delete that note.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        const theirs = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:7420\"}}}}}";
        var w: CasWorld = .{ .serve = "{}" };
        const r: tailscale.Runner = .{ .context = &w, .run_fn = CasWorld.run, .cas_fn = CasWorld.cas };
        var p = try tailscale.prepare(std.testing.allocator, r, 7420, 443);
        defer p.deinit();
        _ = try tailscale.writePendingIntent(std.testing.io, std.testing.allocator, dir, p);
        try tailscale.apply(std.testing.allocator, r, &p);
        try tailscale.writeIntent(std.testing.io, std.testing.allocator, dir, p);
        w.serve = theirs;
        w.changed = 0;
        var d: u8 = 0;
        const res = try desktopUninstallWithRunnerDetailed(
            std.testing.io,
            std.testing.allocator,
            a,
            r,
            "/home/u/.local/share/verde/Native",
            "/home/u/.local/share/verde/Native",
            dir,
            dir,
            0,
            .{ .context = &d, .probe_fn = RcWorld.none },
            null,
            null,
        );
        try std.testing.expectEqual(tailscale.Cleanup.missing, res);
        try std.testing.expectEqual(@as(usize, 0), w.changed);
        // Standalone `tailscale-serve.json` is still intact on disk.
        var still = (try tailscale.readSavedIntent(std.testing.io, std.testing.allocator, dir)).?;
        defer still.deinit();
        try std.testing.expectEqualStrings("http://127.0.0.1:7420", still.value.target);
    }

    // 2. Legacy v0.1.140 upgrade (CERTAIN): matching `desktop-gateway.json`
    //    for this data_dir + legacy `tailscale-serve.json` pointing to 6783 ->
    //    desktop Off cleans it up cleanly.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        try desktop_gateway.writeState(std.testing.io, a, dir, .{
            .active_version = "0.1.140",
            .active_root = "/opt/verde",
            .data_dir = "/home/u/.local/share/verde/Native",
            .unit = "verde-web-desktop.service",
            .gateway_port = 6783,
            .token_file = "/tmp/tok",
        });
        var w: CasWorld = .{ .serve = "{}" };
        const r: tailscale.Runner = .{ .context = &w, .run_fn = CasWorld.run, .cas_fn = CasWorld.cas };
        var p = try tailscale.prepare(std.testing.allocator, r, 6783, 443);
        defer p.deinit();
        try tailscale.apply(std.testing.allocator, r, &p);
        try tailscale.writeIntent(std.testing.io, std.testing.allocator, dir, p);
        w.serve = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}";
        w.changed = 0;
        var d: u8 = 0;
        const res = try desktopUninstallWithRunnerDetailed(
            std.testing.io,
            std.testing.allocator,
            a,
            r,
            "/home/u/.local/share/verde/Native",
            "/home/u/.local/share/verde/Native",
            dir,
            dir,
            6783,
            .{ .context = &d, .probe_fn = RcWorld.none },
            null,
            null,
        );
        try std.testing.expectEqual(tailscale.Cleanup.removed, res);
        try std.testing.expectEqual(@as(usize, 1), w.changed);
        try std.testing.expect((try tailscale.readSavedIntent(std.testing.io, std.testing.allocator, dir)) == null);
    }

    // 3. Legacy v0.1.140 upgrade (UNCERTAIN): no `desktop-gateway.json`, only
    //    unowned `tailscale-serve.json` + saved fallback port 6783 -> touch
    //    nothing in Tailscale or the shared note, and report ExternalPublishRemains!
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        var w: CasWorld = .{ .serve = "{}" };
        const r: tailscale.Runner = .{ .context = &w, .run_fn = CasWorld.run, .cas_fn = CasWorld.cas };
        var p = try tailscale.prepare(std.testing.allocator, r, 6783, 443);
        defer p.deinit();
        try tailscale.apply(std.testing.allocator, r, &p);
        try tailscale.writeIntent(std.testing.io, std.testing.allocator, dir, p);
        w.serve = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}";
        w.changed = 0;
        var d: u8 = 0;
        try std.testing.expectError(error.TailscaleExternalPublishRemains, desktopUninstallWithRunnerDetailed(
            std.testing.io,
            std.testing.allocator,
            a,
            r,
            "/home/u/.local/share/verde/Native",
            "/home/u/.local/share/verde/Native",
            dir,
            dir,
            6783,
            .{ .context = &d, .probe_fn = RcWorld.none },
            null,
            null,
        ));
        try std.testing.expectEqual(@as(usize, 0), w.changed);
        var still = (try tailscale.readSavedIntent(std.testing.io, std.testing.allocator, dir)).?;
        defer still.deinit();
    }
}

test "upgrading from v0.1.140 carries desktop switch ownership across start and leaves standalone server untouched" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const CasWorld = struct {
        serve: []const u8,
        changed: usize = 0,
        last_written: []const u8 = "",
        fn run(ctx: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !tailscale.CommandResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var w: RcWorld = .{ .serve = self.serve };
            return RcWorld.run(&w, alloc, argv);
        }
        fn cas(ctx: *anyopaque, alloc: std.mem.Allocator, _: []const u8, config_json: []const u8) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.changed += 1;
            self.last_written = config_json;
            self.serve = "{}";
            return alloc.dupe(u8, "e2");
        }
    };

    // Case A: Switch was On in v0.1.140 -> legacy `tailscale-serve.json` + matching `desktop-gateway.json`.
    // Update starts (`prepareAutoPort` returns `.matching` with `claim_owned = true`) ->
    // writes `desktop-tailscale-serve.json` with `verde_owned = true` -> Off really removes it!
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        const data_dir = "/home/u/.local/share/verde/Native";
        try desktop_gateway.writeState(std.testing.io, a, dir, .{
            .active_version = "0.1.140",
            .active_root = "/opt/verde",
            .data_dir = data_dir,
            .unit = "verde-web-desktop.service",
            .gateway_port = 6783,
            .token_file = "/tmp/tok",
        });
        var w: CasWorld = .{ .serve = "{}" };
        const r: tailscale.Runner = .{ .context = &w, .run_fn = CasWorld.run, .cas_fn = CasWorld.cas };
        // Legacy v0.1.140 wrote `tailscale-serve.json` (no `desktop-tailscale-serve.json`).
        var orig = try tailscale.prepare(std.testing.allocator, r, 6783, 443);
        defer orig.deinit();
        try tailscale.apply(std.testing.allocator, r, &orig);
        try tailscale.writeIntent(std.testing.io, std.testing.allocator, dir, orig);
        w.serve = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}";
        w.changed = 0;

        // First post-update start (`prepareAutoPort` carries ownership automatically):
        const prev_gw = (try desktop_gateway.readState(std.testing.io, a, dir)).value;
        var saved_desktop = readDesktopSwitchIntent(std.testing.io, std.testing.allocator, dir, prev_gw, data_dir);
        defer if (saved_desktop) |*item| item.parsed.deinit();
        try std.testing.expect(saved_desktop != null);
        const owned_prior: ?tailscale.OwnedPrior = .{
            .origin = saved_desktop.?.parsed.value.origin,
            .target = saved_desktop.?.parsed.value.target,
            .https_port = saved_desktop.?.parsed.value.https_port,
            .owned_etag = saved_desktop.?.parsed.value.owned_etag,
            .previous = saved_desktop.?.parsed.value.previous,
        };
        var p = try tailscale.prepareAutoPort(std.testing.allocator, r, 6783, 443, owned_prior);
        defer p.deinit();
        try std.testing.expectEqual(tailscale.ListenerState.matching, p.state);
        try std.testing.expect(p.claim_owned);
        try tailscale.apply(std.testing.allocator, r, &p);
        try tailscale.writeDesktopIntent(std.testing.io, std.testing.allocator, dir, p);
        try tailscale.removeIntent(std.testing.io, dir);

        // Verify `desktop-tailscale-serve.json` now records `verde_owned = true`!
        var migrated = (try tailscale.readDesktopSavedIntent(std.testing.io, std.testing.allocator, dir)).?;
        defer migrated.deinit();
        try std.testing.expect(migrated.value.verde_owned);
        try std.testing.expectEqualStrings(tailscale.DESKTOP_OWNER, migrated.value.owner.?);

        // Now user switches Off -> really removes the Tailscale entry!
        var d: u8 = 0;
        const res = try desktopUninstallWithRunnerDetailed(
            std.testing.io,
            std.testing.allocator,
            a,
            r,
            data_dir,
            data_dir,
            dir,
            dir,
            6783,
            .{ .context = &d, .probe_fn = RcWorld.none },
            null,
            null,
        );
        try std.testing.expectEqual(tailscale.Cleanup.removed, res);
        try std.testing.expectEqual(@as(usize, 1), w.changed);
        try std.testing.expect((try tailscale.readDesktopSavedIntent(std.testing.io, std.testing.allocator, dir)) == null);
    }

    // Case B: Separate `verde-server` (port 7420) owns `tailscale-serve.json`
    // while desktop gateway is on 6783 -> ownership is NOT certain, so
    // `prepareAutoPort(..., null)` leaves `claim_owned = false`, `writeDesktopIntent`
    // writes `verde_owned = false`, and Off leaves BOTH entries and the separate
    // `verde-server` note untouched while reporting `TailscaleExternalPublishRemains`!
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        const data_dir = "/home/u/.local/share/verde/Native";
        try desktop_gateway.writeState(std.testing.io, a, dir, .{
            .active_version = "0.1.140",
            .active_root = "/opt/verde",
            .data_dir = data_dir,
            .unit = "verde-web-desktop.service",
            .gateway_port = 6783,
            .token_file = "/tmp/tok",
        });
        var w: CasWorld = .{ .serve = "{}" };
        const r: tailscale.Runner = .{ .context = &w, .run_fn = CasWorld.run, .cas_fn = CasWorld.cas };
        var standalone = try tailscale.prepare(std.testing.allocator, r, 7420, 443);
        defer standalone.deinit();
        try tailscale.apply(std.testing.allocator, r, &standalone);
        try tailscale.writeIntent(std.testing.io, std.testing.allocator, dir, standalone);
        w.serve = "{\"TCP\":{\"443\":{\"HTTPS\":true},\"8443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:7420\"}}},\"box.ts.net:8443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}";
        w.changed = 0;

        const prev_gw = (try desktop_gateway.readState(std.testing.io, a, dir)).value;
        var saved_desktop = readDesktopSwitchIntent(std.testing.io, std.testing.allocator, dir, prev_gw, data_dir);
        defer if (saved_desktop) |*item| item.parsed.deinit();
        try std.testing.expect(saved_desktop == null);

        var p = try tailscale.prepareAutoPort(std.testing.allocator, r, 6783, 8443, null);
        defer p.deinit();
        try std.testing.expectEqual(tailscale.ListenerState.matching, p.state);
        try std.testing.expect(!p.claim_owned);
        try tailscale.writeDesktopIntent(std.testing.io, std.testing.allocator, dir, p);

        var desk_note = (try tailscale.readDesktopSavedIntent(std.testing.io, std.testing.allocator, dir)).?;
        defer desk_note.deinit();
        try std.testing.expect(!desk_note.value.verde_owned);

        var d: u8 = 0;
        try std.testing.expectError(error.TailscaleExternalPublishRemains, desktopUninstallWithRunnerDetailed(
            std.testing.io,
            std.testing.allocator,
            a,
            r,
            data_dir,
            data_dir,
            dir,
            dir,
            6783,
            .{ .context = &d, .probe_fn = RcWorld.none },
            null,
            null,
        ));
        try std.testing.expectEqual(@as(usize, 0), w.changed);
        var still_standalone = (try tailscale.readSavedIntent(std.testing.io, std.testing.allocator, dir)).?;
        defer still_standalone.deinit();
        try std.testing.expectEqualStrings("http://127.0.0.1:7420", still_standalone.value.target);
    }
}
