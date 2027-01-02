//! Settings → Machines → Remote connection.
//!
//! Keeps the user's on/off choice (`desired_enabled` / `saved.enabled`)
//! separate from the live connection state (`Status`: Off, Starting…,
//! Checking…, Ready, Not working). Ready is reported only after a real
//! HTTPS check of `<origin>/.well-known/verde-runtime` confirms both the
//! origin and this computer's runtime ID.
//!
//! All subprocess and network work runs on a single worker thread at a time
//! with finite deadlines; the render thread never performs I/O. Transport
//! choices stay behind `TransportKind` so a future Verde relay fits beside
//! Tailscale without renaming shared state or UI logic.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const headless = @import("headless");
const clock = @import("platform_runtime");
const loop_wakeup = @import("loop_wakeup");
const daemon = @import("../daemon/client.zig");
const process_env = @import("../platform/env.zig");
const gateway_transport = @import("../runtime/gateway_transport.zig");

const log = std.log.scoped(.remote_access);

const allocator = std.heap.page_allocator;

pub const PREF_FILE = "remote-access.json";
pub const LOCK_FILE = "remote-access.lock";
pub const DEFAULT_HTTPS_PORT: u16 = 443;
pub const TAILSCALE_DOWNLOAD_URL = "https://tailscale.com/download";
pub const TAILSCALE_LOGIN_URL = "https://login.tailscale.com/";
pub const TAILSCALE_DNS_URL = "https://login.tailscale.com/admin/dns";
/// Bundled CLI inside Tailscale's macOS app (both Standalone and Mac App Store
/// variants) used when the user has not run "Install CLI".
pub const MACOS_TAILSCALE_APP_CLI = "/Applications/Tailscale.app/Contents/MacOS/Tailscale";
const MACOS_STANDARD_BIN_DIRS = [_][]const u8{ "/opt/homebrew/bin", "/usr/local/bin" };
/// Release record `verde-server` writes for the desktop gateway
/// (`desktop_gateway.zig`); older results lack `release_file`.
const GATEWAY_STATE_FILE = "desktop-gateway.json";
const MAX_OUTPUT_BYTES: usize = 256 * 1024;
const MAX_FILE_BYTES: usize = 64 * 1024;

/// How long a single public-address HTTPS verification may take.
pub const CHECK_TIMEOUT_MS: i64 = 5_000;
/// Periodic check interval while Remote connection is on.
pub const PERIODIC_CHECK_INTERVAL_MS: i64 = 60_000;
/// Delay before confirming a first missed check so "Checking…" resolves
/// promptly instead of waiting a full minute.
pub const RETRY_MISS_INTERVAL_MS: i64 = 2_000;
/// Polling interval while waiting for the user to finish an external Tailscale
/// step ("Get Tailscale", "Sign in to Tailscale", "Open Tailscale settings").
pub const EXTERNAL_WATCH_INTERVAL_MS: i64 = 3_000;
/// Bounded window for automatic re-checking after opening an external Tailscale
/// page or app (3 minutes).
pub const EXTERNAL_WATCH_WINDOW_MS: i64 = 180_000;
/// Sleep duration measured as `(boot_delta - awake_delta)` (CLOCK_MONOTONIC_RAW
/// minus CLOCK_UPTIME_RAW on macOS; CLOCK_BOOTTIME minus CLOCK_MONOTONIC on
/// Linux). Immune to NTP / manual wall-clock adjustments.
pub const WAKE_SLEEP_MS: i64 = 10_000;
/// Long awake-clock gap between polls (e.g. a stopped process or platform where
/// boot and awake clocks match).
pub const WAKE_POLL_GAP_MS: i64 = 30_000;
/// Subprocess deadlines so neither `verde-server` nor `tailscale` can wedge
/// the worker thread.
const SERVER_COMMAND_TIMEOUT_MS: i64 = 45_000;
const STATUS_PROBE_TIMEOUT_MS: i64 = 5_000;
const DAEMON_STATUS_TIMEOUT_MS: u32 = 3_000;
/// Two consecutive failed checks are required before showing "Not working".
const MISSES_FOR_NOT_WORKING: u8 = 2;

/// Tailscale Serve mutation and user services exist only on Linux and macOS.
pub const supported = builtin.os.tag == .linux or builtin.os.tag == .macos;
const SERVER_NAME = if (builtin.os.tag == .windows) "verde-server.exe" else "verde-server";

/// Connection transport. Kept transport-neutral in shared state so a second
/// transport (such as a Verde relay) can be added without renaming phases or UI.
pub const TransportKind = enum {
    tailscale,
};

/// Fixed-capacity copy so results can cross from the worker without sharing
/// its allocations. Truncates at a UTF-8 boundary.
pub fn Text(comptime capacity: usize) type {
    return struct {
        buf: [capacity]u8 = undefined,
        len: usize = 0,

        pub fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }

        pub fn set(self: *@This(), value: []const u8) void {
            var n = @min(value.len, capacity);
            while (n > 0 and n < value.len and value[n] & 0xC0 == 0x80) n -= 1;
            if (value.ptr != &self.buf) @memcpy(self.buf[0..n], value[0..n]);
            self.len = n;
        }
    };
}

/// The user's persisted choice plus what the last successful setup reported.
pub const Saved = struct {
    enabled: bool = false,
    /// True after the user turns Remote connection off until uninstall confirms
    /// both the service and the published Tailscale address are removed.
    teardown_pending: bool = false,
    /// Monotonic cross-window revision so two Verde windows stay in sync.
    revision: u64 = 0,
    transport: TransportKind = .tailscale,
    https_port: u16 = DEFAULT_HTTPS_PORT,
    origin: Text(256) = .{},
    data_dir: Text(1024) = .{},
    state_dir: Text(1024) = .{},
    release_file: Text(1024) = .{},
    gateway_port: u16 = 0,
    prior_gateway_port: u16 = 0,
    /// Non-zero when the user copied a manual Tailscale command so returning
    /// focus, opening Machines, or restarting can re-check read-only while Off.
    copied_command_port: u16 = 0,
    unit: Text(256) = .{},
};

const SavedWire = struct {
    schema_version: u32 = 1,
    enabled: bool = false,
    teardown_pending: bool = false,
    revision: u64 = 0,
    transport: []const u8 = "tailscale",
    https_port: u16 = DEFAULT_HTTPS_PORT,
    origin: []const u8 = "",
    data_dir: []const u8 = "",
    state_dir: []const u8 = "",
    release_file: []const u8 = "",
    gateway_port: u16 = 0,
    prior_gateway_port: u16 = 0,
    copied_command_port: u16 = 0,
    unit: []const u8 = "",
};

pub fn parseSaved(a: std.mem.Allocator, bytes: []const u8) !Saved {
    const parsed = try std.json.parseFromSlice(SavedWire, a, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const wire = parsed.value;
    if (wire.schema_version != 1 or wire.https_port == 0) return error.InvalidRemoteAccessPrefs;
    const transport: TransportKind = if (wire.transport.len == 0 or std.mem.eql(u8, wire.transport, "tailscale"))
        .tailscale
    else
        return error.InvalidRemoteAccessPrefs;
    var saved: Saved = .{
        .enabled = wire.enabled,
        .teardown_pending = wire.teardown_pending,
        .revision = wire.revision,
        .transport = transport,
        .https_port = wire.https_port,
    };
    if (wire.origin.len > 0 and !isHttpsOrigin(wire.origin)) return error.InvalidRemoteAccessPrefs;
    saved.origin.set(wire.origin);
    saved.data_dir.set(wire.data_dir);
    saved.state_dir.set(wire.state_dir);
    saved.release_file.set(wire.release_file);
    saved.gateway_port = wire.gateway_port;
    saved.prior_gateway_port = wire.prior_gateway_port;
    saved.copied_command_port = wire.copied_command_port;
    saved.unit.set(wire.unit);
    return saved;
}

pub fn encodeSaved(a: std.mem.Allocator, saved: *const Saved) ![]u8 {
    return std.json.Stringify.valueAlloc(a, SavedWire{
        .enabled = saved.enabled,
        .teardown_pending = saved.teardown_pending,
        .revision = saved.revision,
        .transport = @tagName(saved.transport),
        .https_port = saved.https_port,
        .origin = saved.origin.slice(),
        .data_dir = saved.data_dir.slice(),
        .state_dir = saved.state_dir.slice(),
        .release_file = saved.release_file.slice(),
        .gateway_port = saved.gateway_port,
        .prior_gateway_port = saved.prior_gateway_port,
        .copied_command_port = saved.copied_command_port,
        .unit = saved.unit.slice(),
    }, .{});
}

/// One visible state shown to people. The user's on/off choice is tracked
/// separately (`desired_enabled` / `switchOn()`).
pub const Status = enum {
    off,
    starting,
    checking,
    ready,
    not_working,
};

/// Distinct reasons why Remote connection is not working. Each maps to one
/// plain-language sentence and at most one action button.
pub const Reason = enum {
    transport_missing,
    transport_stopped,
    transport_signed_out,
    transport_permission_denied,
    transport_permission_timeout,
    transport_permission_failed,
    transport_permission_manual,
    https_disabled,
    exposed_to_internet,
    external_publish_remains,
    address_in_use,
    no_internet,
    service_not_starting,
    service_unmanaged,
    endpoint_unreachable,
    disable_failed,
    disable_transport_stopped,
    disable_transport_signed_out,
    disable_transport_missing,
    unsupported_os,
    server_missing,
    busy,
    failed,
};

pub const Action = enum {
    none,
    install_transport,
    start_transport,
    sign_in_transport,
    grant_transport_permission,
    retry_admin_permission,
    check_permission,
    enable_https,
    turn_off,
    check_off,
    retry_disable,
    repair,
    retry,
};

pub fn reasonAction(reason: Reason) Action {
    return switch (reason) {
        .transport_missing => .install_transport,
        .transport_stopped => .start_transport,
        .transport_signed_out, .disable_transport_signed_out => .sign_in_transport,
        .transport_permission_denied, .transport_permission_timeout => .grant_transport_permission,
        .transport_permission_failed => .retry_admin_permission,
        .transport_permission_manual => .check_permission,
        .https_disabled => .enable_https,
        .exposed_to_internet => .turn_off,
        .external_publish_remains => .check_off,
        .disable_failed, .disable_transport_stopped, .disable_transport_missing => .retry_disable,
        .endpoint_unreachable => .repair,
        .address_in_use, .no_internet, .service_not_starting, .service_unmanaged, .busy, .failed => .retry,
        .unsupported_os, .server_missing => .none,
    };
}

/// Plain-language single sentence explaining `reason`. Avoids technical jargon
/// (no CLI, PATH, runtime, MCP, gateway, or host).
pub fn reasonSummary(transport: TransportKind, reason: Reason) []const u8 {
    return switch (transport) {
        .tailscale => switch (reason) {
            .transport_missing => "Tailscale isn't installed on this computer.",
            .transport_stopped => "Tailscale isn't running on this computer.",
            .transport_signed_out => "Tailscale isn't signed in on this computer.",
            .transport_permission_denied => "Tailscale only lets an administrator change this. Your system will ask for your password.",
            .transport_permission_timeout => "The password prompt timed out before finishing.",
            .transport_permission_failed => "Tailscale couldn't apply that administrator change.",
            .transport_permission_manual => "This computer can't show a password prompt. If you don't have administrator rights, ask an administrator to run this command.",
            .https_disabled => "Tailscale needs one setting: turn on HTTPS Certificates.",
            .exposed_to_internet => "This address is open to the public internet through Tailscale Funnel.",
            .external_publish_remains => "Something else on this computer still publishes Verde's address in Tailscale.",
            .address_in_use => "Other apps are using all of this computer's Tailscale addresses.",
            .no_internet => "This computer isn't connected to the internet.",
            .service_not_starting => "Verde's connection service didn't start.",
            .service_unmanaged => "Another copy of Verde's connection service is already running.",
            .endpoint_unreachable => "Other devices can't reach this computer right now.",
            .disable_failed => "Remote connection couldn't finish turning off yet.",
            .disable_transport_stopped => "Tailscale isn't running, so Verde couldn't remove its address yet.",
            .disable_transport_signed_out => "Tailscale is signed out, so Verde couldn't remove its address yet.",
            .disable_transport_missing => "Tailscale isn't installed, so Verde couldn't check or remove its address yet.",
            .unsupported_os => "Remote connection isn't available on Windows yet.",
            .server_missing => "This copy of Verde is missing its remote connection tool.",
            .busy => "A connection change is already in progress.",
            .failed => "Remote connection couldn't be set up.",
        },
    };
}

pub fn actionLabel(transport: TransportKind, reason: Reason) ?[]const u8 {
    return switch (reasonAction(reason)) {
        .none => null,
        .install_transport => switch (transport) {
            .tailscale => "Get Tailscale",
        },
        .start_transport => switch (transport) {
            .tailscale => if (builtin.os.tag == .macos) "Open Tailscale" else "Start Tailscale",
        },
        .sign_in_transport => switch (transport) {
            .tailscale => "Sign in to Tailscale",
        },
        .grant_transport_permission => "Continue",
        .retry_admin_permission => "Try again",
        .check_permission => "Check again",
        .enable_https => "Open Tailscale settings",
        .turn_off => "Turn off Remote connection",
        .check_off => "Check again",
        .retry_disable => "Try again",
        .repair => "Fix connection",
        .retry => "Try again",
    };
}

/// HTTPS ports Add connection → Nearby machines probes on each tailnet peer
/// (`nearby_pairing.zig`): the default and the documented collision fallback.
pub const NEARBY_PROBE_PORTS = [_]u16{ 443, 8443 };

pub fn discoverableNearby(https_port: u16) bool {
    return std.mem.indexOfScalar(u16, &NEARBY_PROBE_PORTS, https_port) != null;
}

pub const OutcomeKind = enum { ready, uninstalled, blocked, checked_ok, checked_failed };

/// Parsed `verde-server --json` or verification result.
pub const Outcome = struct {
    kind: OutcomeKind = .blocked,
    reason: Reason = .failed,
    suggested_port: u16 = 0,
    https_port: u16 = DEFAULT_HTTPS_PORT,
    origin: Text(256) = .{},
    auth_url: Text(256) = .{},
    /// Open `auth_url` directly in the user's browser (no terminal) after an
    /// explicit fix-button click discovered a sign-in URL.
    open_auth_url: bool = false,
    /// Open `/Applications/Tailscale.app` on macOS when the app daemon is down.
    open_tailscale_app: bool = false,
    /// True when the user cancelled a password prompt (not an error).
    cancelled: bool = false,
    /// Narrow admin Tailscale Serve change needed when `tailscale_permission_denied`.
    admin_https_port: u16 = 0,
    admin_gateway_port: u16 = 0,
    admin_prior_gateway_port: u16 = 0,
    admin_remove: bool = false,
    admin_renamed_close: bool = false,
    /// Exact narrow `sudo ...` command to copy when no password prompt is available.
    manual_command: Text(256) = .{},
    version: Text(128) = .{},
    root: Text(1024) = .{},
    data_dir: Text(1024) = .{},
    state_dir: Text(1024) = .{},
    release_file: Text(1024) = .{},
    gateway_port: u16 = 0,
    unit: Text(256) = .{},
    adopted: bool = false,
    /// Technical detail for logging only (never displayed as a second error line).
    detail: Text(512) = .{},

    fn blocked(reason: Reason, detail: []const u8) Outcome {
        var outcome: Outcome = .{ .kind = .blocked, .reason = reason };
        outcome.detail.set(detail);
        return outcome;
    }

    fn checkedFailed(reason: Reason, detail: []const u8) Outcome {
        var outcome: Outcome = .{ .kind = .checked_failed, .reason = reason };
        outcome.detail.set(detail);
        return outcome;
    }
};

/// Reads the last stdout line that is a `schema_version` object: child
/// processes (daemon init, service managers) may print before it.
pub fn parseOutput(a: std.mem.Allocator, stdout: []const u8, stderr: []const u8, exited_ok: bool) Outcome {
    var lines = std.mem.splitBackwardsScalar(u8, stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (line.len == 0 or line[0] != '{') continue;
        const parsed = std.json.parseFromSlice(std.json.Value, a, line, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const object = parsed.value.object;
        if (integerField(object, "schema_version") != 1) continue;
        return outcomeFromObject(object);
    }
    if (exited_ok) return .blocked(.failed, "verde-server returned no JSON result");
    return .blocked(.failed, lastStderrLine(stderr));
}

fn outcomeFromObject(object: std.json.ObjectMap) Outcome {
    const code = stringField(object, "code") orelse "";
    const ok = if (object.get("ok")) |value| value == .bool and value.bool else false;
    if (ok and std.mem.eql(u8, code, "remote_access_ready")) {
        const origin = stringField(object, "origin") orelse "";
        if (!isHttpsOrigin(origin)) return .blocked(.failed, "invalid HTTPS origin");
        var outcome: Outcome = .{ .kind = .ready };
        outcome.origin.set(origin);
        outcome.https_port = std.math.cast(u16, integerField(object, "https_port") orelse DEFAULT_HTTPS_PORT) orelse DEFAULT_HTTPS_PORT;
        outcome.version.set(stringField(object, "version") orelse "");
        outcome.root.set(stringField(object, "root") orelse "");
        outcome.data_dir.set(stringField(object, "data_dir") orelse "");
        outcome.state_dir.set(stringField(object, "state_dir") orelse "");
        outcome.release_file.set(stringField(object, "release_file") orelse "");
        outcome.gateway_port = std.math.cast(u16, integerField(object, "gateway_port") orelse 0) orelse 0;
        outcome.unit.set(stringField(object, "unit") orelse "");
        outcome.adopted = if (object.get("adopted")) |value| value == .bool and value.bool else false;
        return outcome;
    }
    if (ok and std.mem.eql(u8, code, "service_uninstalled")) return .{ .kind = .uninstalled };
    if (std.mem.eql(u8, code, "tailscale_serve_collision")) {
        var outcome: Outcome = .blocked(.address_in_use, "");
        outcome.https_port = std.math.cast(u16, integerField(object, "https_port") orelse DEFAULT_HTTPS_PORT) orelse DEFAULT_HTTPS_PORT;
        outcome.suggested_port = std.math.cast(u16, integerField(object, "suggested_https_port") orelse 0) orelse 0;
        return outcome;
    }
    if (std.mem.eql(u8, code, "gateway_unmanaged")) {
        var outcome: Outcome = .blocked(.service_unmanaged, stringField(object, "message") orelse "");
        outcome.gateway_port = std.math.cast(u16, integerField(object, "gateway_port") orelse 0) orelse 0;
        return outcome;
    }
    if (std.mem.eql(u8, code, "gateway_port_in_use") or std.mem.eql(u8, code, "gateway_timeout") or std.mem.eql(u8, code, "gateway_failed")) {
        var outcome: Outcome = .blocked(.service_not_starting, stringField(object, "message") orelse "");
        outcome.gateway_port = std.math.cast(u16, integerField(object, "gateway_port") orelse 0) orelse 0;
        return outcome;
    }
    const reason: Reason = if (std.mem.eql(u8, code, "tailscale_missing"))
        .transport_missing
    else if (std.mem.eql(u8, code, "tailscale_not_running") or std.mem.eql(u8, code, "tailscale_timeout"))
        .transport_stopped
    else if (std.mem.eql(u8, code, "tailscale_not_logged_in"))
        .transport_signed_out
    else if (std.mem.eql(u8, code, "tailscale_permission_denied")) {
        var outcome: Outcome = .blocked(.transport_permission_denied, stringField(object, "message") orelse "");
        outcome.admin_https_port = std.math.cast(u16, integerField(object, "https_port") orelse DEFAULT_HTTPS_PORT) orelse DEFAULT_HTTPS_PORT;
        outcome.admin_gateway_port = std.math.cast(u16, integerField(object, "gateway_port") orelse 0) orelse 0;
        outcome.admin_prior_gateway_port = std.math.cast(u16, integerField(object, "prior_gateway_port") orelse 0) orelse 0;
        outcome.state_dir.set(stringField(object, "state_dir") orelse "");
        outcome.admin_remove = std.mem.eql(u8, stringField(object, "admin_action") orelse "", "remove");
        return outcome;
    } else if (std.mem.eql(u8, code, "tailscale_https_disabled"))
        .https_disabled
    else if (std.mem.eql(u8, code, "tailscale_funnel_enabled"))
        .exposed_to_internet
    else if (std.mem.eql(u8, code, "tailscale_external_publish_remains"))
        .external_publish_remains
    else if (std.mem.eql(u8, code, "public_endpoint_unreachable"))
        .endpoint_unreachable
    else if (std.mem.eql(u8, code, "no_internet"))
        .no_internet
    else if (std.mem.eql(u8, code, "unsupported_platform"))
        .unsupported_os
    else if (std.mem.eql(u8, code, "busy"))
        .busy
    else
        .failed;
    return .blocked(reason, stringField(object, "message") orelse "");
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn integerField(object: std.json.ObjectMap, name: []const u8) ?i64 {
    const value = object.get(name) orelse return null;
    return if (value == .integer) value.integer else null;
}

fn lastStderrLine(stderr: []const u8) []const u8 {
    var lines = std.mem.splitBackwardsScalar(u8, stderr, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (line.len == 0) continue;
        const prefix = "verde-server: ";
        return if (std.mem.startsWith(u8, line, prefix)) line[prefix.len..] else line;
    }
    return "verde-server failed without an error message";
}

pub fn isHttpsOrigin(value: []const u8) bool {
    for (value) |byte| if (byte <= 32 or byte == 127) return false;
    const uri = std.Uri.parse(value) catch return false;
    return std.mem.eql(u8, uri.scheme, "https") and uri.host != null and !uri.host.?.isEmpty() and
        uri.user == null and uri.password == null and uri.path.isEmpty() and uri.query == null and uri.fragment == null;
}

/// Validates a `/.well-known/verde-runtime` JSON body against the expected
/// public HTTPS origin and this computer's local runtime ID.
pub fn runtimeMetadataMatches(a: std.mem.Allocator, body: []const u8, origin: []const u8, expected_runtime_id: []const u8) bool {
    const Metadata = struct {
        access_protocol_version: u32,
        runtime_id: []const u8,
        instance_id: []const u8,
        https_url: []const u8,
        wss_url: []const u8,
        capabilities: []const []const u8,
    };
    var parsed = std.json.parseFromSlice(Metadata, a, body, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    if (parsed.value.access_protocol_version != 1) return false;
    if (!std.mem.eql(u8, parsed.value.https_url, origin)) return false;
    if (!isLowerHex(parsed.value.runtime_id, 32) or !isLowerHex(parsed.value.instance_id, 32)) return false;
    if (!std.mem.eql(u8, parsed.value.runtime_id, expected_runtime_id)) return false;
    var has_pair = false;
    for (parsed.value.capabilities) |cap| {
        if (std.mem.eql(u8, cap, "access.pair.v1")) has_pair = true;
    }
    if (!has_pair) return false;
    if (!std.mem.startsWith(u8, origin, "https://")) return false;
    const expected_wss = std.fmt.allocPrint(a, "wss://{s}/ws", .{origin["https://".len..]}) catch return false;
    defer a.free(expected_wss);
    return std.mem.eql(u8, parsed.value.wss_url, expected_wss);
}

fn isLowerHex(value: []const u8, expected_len: usize) bool {
    if (value.len != expected_len) return false;
    for (value) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}

/// Release recorded by `verde-server` vs. this app.
pub const Release = struct { version: []const u8, root: []const u8 };

pub const SyncDecision = enum { not_enabled, server_missing, in_sync, resync };

/// Re-serve when the installed service's release (or artifact root) differs
/// from the running app, its record is gone, or its loopback listener is down.
pub fn versionSyncDecision(enabled: bool, server_present: bool, installed: ?Release, app: Release, gateway_listening: bool) SyncDecision {
    if (!enabled) return .not_enabled;
    if (!server_present) return .server_missing;
    const release = installed orelse return .resync;
    if (!std.mem.eql(u8, release.version, app.version) or !std.mem.eql(u8, release.root, app.root)) return .resync;
    if (!gateway_listening) return .resync;
    return .in_sync;
}

pub fn parseRelease(a: std.mem.Allocator, bytes: []const u8) ?Release {
    const Wire = struct { active_version: []const u8, active_root: []const u8 };
    const parsed = std.json.parseFromSlice(Wire, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return null;
    return .{ .version = parsed.value.active_version, .root = parsed.value.active_root };
}

/// Captured child result.
pub const RunOutput = struct { stdout: []const u8, stderr: []const u8, term: std.process.Child.Term };

fn abnormalEnd(outcome: *const Outcome, term: std.process.Child.Term) ?struct { []const u8, u32 } {
    return switch (term) {
        .exited => |code| if (code != 0 and outcome.kind != .blocked) .{ "exit code", code } else null,
        .signal => |signal| .{ "signal", @backingInt(signal) },
        .stopped => |signal| .{ "stop signal", @backingInt(signal) },
        .unknown => |status| .{ "unknown status", status },
    };
}

fn logAbnormalEnd(command: []const u8, how: []const u8, number: u32) void {
    log.warn("verde-server {s} ended with {s} {d}", .{ command, how, number });
}

/// Test seam for spawning `verde-server` and transport CLI probes.
pub const Runner = struct {
    context: ?*anyopaque = null,
    run_fn: *const fn (?*anyopaque, std.mem.Allocator, []const []const u8) anyerror!RunOutput = spawnCaptured,

    fn run(self: Runner, a: std.mem.Allocator, argv: []const []const u8) !RunOutput {
        return self.run_fn(self.context, a, argv);
    }
};

pub const HttpsResponse = struct {
    status: std.http.Status,
    body: []const u8,
};

/// Test seams for the real public-address verification check.
pub const ProbeHooks = struct {
    context: ?*anyopaque = null,
    local_runtime_id_fn: *const fn (?*anyopaque, std.mem.Allocator, []const u8) anyerror![]const u8 = fetchLocalRuntimeId,
    https_get_fn: *const fn (?*anyopaque, std.mem.Allocator, []const u8, i64) anyerror!HttpsResponse = fetchHttps,
    gateway_probe_fn: *const fn (std.Io, u16) bool = gatewayListening,
    status_runner: ?Runner = null,
    /// Optional override in tests for the root-owned system `tailscale` path
    /// passed to `pkexec`. Production always validates fixed system paths.
    trusted_tailscale_path: ?[]const u8 = null,
};

pub const ClockSample = struct {
    /// Monotonic clock that pauses during sleep (`CLOCK_UPTIME_RAW` on macOS,
    /// `CLOCK_MONOTONIC` on Linux).
    awake_ms: i64,
    /// Monotonic clock that advances during sleep (`CLOCK_MONOTONIC_RAW` on
    /// macOS, `CLOCK_BOOTTIME` on Linux).
    boot_ms: i64,
};

fn defaultClock() ClockSample {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const awake_ns = std.Io.Clock.awake.now(io).nanoseconds;
    const boot_ns = std.Io.Clock.boot.now(io).nanoseconds;
    return .{
        .awake_ms = @intCast(@divTrunc(@max(awake_ns, 0), std.time.ns_per_ms)),
        .boot_ms = @intCast(@divTrunc(@max(boot_ns, 0), std.time.ns_per_ms)),
    };
}

/// Resolves the `tailscale` CLI executable: `tailscale` on `PATH` first
/// (including standard macOS Homebrew/local bin dirs), falling back on macOS
/// to `/Applications/Tailscale.app/Contents/MacOS/Tailscale` (and
/// `$HOME/Applications/Tailscale.app/Contents/MacOS/Tailscale`).
pub fn resolveTailscaleCliForOs(
    os_tag: std.Target.Os.Tag,
    a: std.mem.Allocator,
    path_env: ?[]const u8,
    home: ?[]const u8,
    is_exec: *const fn (?*anyopaque, []const u8) bool,
    ctx: ?*anyopaque,
) !?[]u8 {
    if (path_env) |path_value| {
        var dirs = std.mem.splitScalar(u8, path_value, if (os_tag == .windows) ';' else ':');
        while (dirs.next()) |dir| {
            const trimmed = std.mem.trim(u8, dir, &std.ascii.whitespace);
            if (trimmed.len == 0) continue;
            const candidate = try std.fs.path.join(a, &.{ trimmed, "tailscale" });
            if (is_exec(ctx, candidate)) return candidate;
            a.free(candidate);
        }
    }
    if (os_tag == .macos) {
        for (MACOS_STANDARD_BIN_DIRS) |dir| {
            const candidate = try std.fs.path.join(a, &.{ dir, "tailscale" });
            if (is_exec(ctx, candidate)) return candidate;
            a.free(candidate);
        }
        if (is_exec(ctx, MACOS_TAILSCALE_APP_CLI)) return try a.dupe(u8, MACOS_TAILSCALE_APP_CLI);
        if (home) |home_dir| {
            if (home_dir.len > 0) {
                const user_app = try std.fs.path.join(a, &.{ home_dir, "Applications", "Tailscale.app", "Contents", "MacOS", "Tailscale" });
                if (is_exec(ctx, user_app)) return user_app;
                a.free(user_app);
            }
        }
    }
    return null;
}

fn isExecutableFile(ctx: ?*anyopaque, path: []const u8) bool {
    const state: *const struct { io: std.Io } = @ptrCast(@alignCast(ctx.?));
    const stat = std.Io.Dir.cwd().statFile(state.io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    return builtin.os.tag == .windows or (stat.permissions.toMode() & 0o111) != 0;
}

fn spawnCaptured(_: ?*anyopaque, a: std.mem.Allocator, argv: []const []const u8) !RunOutput {
    return spawnCapturedWithTimeout(a, argv, SERVER_COMMAND_TIMEOUT_MS);
}

fn spawnStatusProbe(_: ?*anyopaque, a: std.mem.Allocator, argv: []const []const u8) !RunOutput {
    return spawnCapturedWithTimeout(a, argv, STATUS_PROBE_TIMEOUT_MS);
}

fn spawnCapturedWithTimeout(a: std.mem.Allocator, argv: []const []const u8, timeout_ms: i64) !RunOutput {
    var env_map = try process_env.buildAugmentedEnvMap(a);
    defer env_map.deinit();
    // Force CLI mode for macOS's dual-purpose Tailscale.app binary on all
    // direct `tailscale` calls and `verde-server` child invocations.
    try env_map.put("TAILSCALE_BE_CLI", "1");

    var threaded = std.Io.Threaded.init(a, .{ .environ = processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();

    var effective_argv = argv;
    var rewritten: ?[][]const u8 = null;
    defer if (rewritten) |slice| a.free(slice);
    var resolved_ts: ?[]u8 = null;
    defer if (resolved_ts) |path| a.free(path);

    if (argv.len > 0 and std.mem.eql(u8, argv[0], "tailscale")) {
        const Ctx = struct { io: std.Io };
        var ctx: Ctx = .{ .io = io };
        resolved_ts = (try resolveTailscaleCliForOs(builtin.os.tag, a, env_map.get("PATH"), env_map.get("HOME"), isExecutableFile, &ctx)) orelse
            return error.FileNotFound;
        rewritten = try a.dupe([]const u8, argv);
        rewritten.?[0] = resolved_ts.?;
        effective_argv = rewritten.?;
    }

    try process_env.spawnPreflight(effective_argv[0], null);
    const result = std.process.run(a, io, .{
        .argv = effective_argv,
        .environ_map = &env_map,
        .stdout_limit = .limited(MAX_OUTPUT_BYTES),
        .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake }) },
    }) catch |err| switch (err) {
        error.Timeout => return error.CommandTimedOut,
        else => return err,
    };
    return .{ .stdout = result.stdout, .stderr = result.stderr, .term = result.term };
}

fn fetchLocalRuntimeId(_: ?*anyopaque, a: std.mem.Allocator, pref_path: []const u8) ![]const u8 {
    var transport: daemon.HeadlessTransport = .{
        .allocator = a,
        .pref_path = pref_path,
        .timeout_ms = DAEMON_STATUS_TIMEOUT_MS,
    };
    var client = daemon.headlessClient(a, &transport);
    // Use an explicit empty struct so JSON-RPC params encode as `{}` rather than `[]`.
    const empty_params: struct {} = .{};
    var parsed = try client.call("core.status", empty_params);
    defer parsed.deinit();
    const status = try client.decodeStatus(&parsed);
    if (!isLowerHex(status.runtime_id, 32)) return error.InvalidRuntimeId;
    return a.dupe(u8, status.runtime_id);
}

fn fetchHttps(_: ?*anyopaque, a: std.mem.Allocator, url: []const u8, timeout_ms: i64) !HttpsResponse {
    const response = try gateway_transport.getHttpsAlloc(a, url, timeout_ms);
    // Owned by the worker's arena allocator `a`.
    return .{ .status = response.status, .body = response.body };
}

fn processEnviron() std.process.Environ {
    if (builtin.os.tag == .windows) return .{ .block = .global };
    return .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
}

pub const Kind = enum {
    startup,
    enable,
    disable,
    check,
    start_transport,
    sign_in_transport,
    grant_transport_permission,
    check_off_only,
    watch_external,
};
pub const QueuedToggle = enum { enable, disable };

/// Non-blocking cross-process lock on `pref_path/remote-access.lock` so two
/// Verde windows never race on `remote-access.json`, Tailscale, or services.
/// Automatically released by the OS kernel if a window crashes or is killed.
pub const PrefLock = struct {
    file: std.Io.File,

    pub fn tryAcquire(io: std.Io, pref_path: []const u8) error{Busy}!?PrefLock {
        if (pref_path.len == 0) return null;
        var dir = std.Io.Dir.openDirAbsolute(io, pref_path, .{}) catch return null;
        defer dir.close(io);
        const file = dir.createFile(io, LOCK_FILE, .{
            .read = true,
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = @fromBackingInt(@intCast(0o600)),
        }) catch |err| switch (err) {
            error.WouldBlock => return error.Busy,
            else => return null,
        };
        return .{ .file = file };
    }

    pub fn deinit(self: *PrefLock, io: std.Io) void {
        self.file.unlock(io);
        self.file.close(io);
        self.* = undefined;
    }
};

pub const State = struct {
    saved: Saved = .{},
    /// The user's on/off choice, kept independent of whether the connection is
    /// currently working.
    desired_enabled: bool = false,
    status: Status = .off,
    /// True only while an uninstall operation is actively running.
    disabling: bool = false,
    /// Preserves a switch click made while a background `.check` or
    /// `.watch_external` is running so the click is never dropped.
    queued_toggle: ?QueuedToggle = null,
    reason: ?Reason = null,
    suggested_port: u16 = 0,
    /// Pending narrow admin Serve change returned by `verde-server` when
    /// Tailscale requires root privileges.
    admin_https_port: u16 = 0,
    admin_gateway_port: u16 = 0,
    admin_remove: bool = false,
    manual_command: Text(256) = .{},
    auth_url: Text(256) = .{},
    /// One-shot browser URL queued by an explicit fix-button click (e.g.
    /// `tailscale up` returned a sign-in URL), consumed by the UI without a terminal.
    pending_open_url: Text(256) = .{},
    /// One-shot macOS request to open `/Applications/Tailscale.app` when the
    /// user clicked Start/Open Tailscale and the app daemon isn't running.
    pending_open_tailscale_app: bool = false,
    /// Consecutive missed public-address checks. 1 -> Checking…; >= 2 -> Not working.
    consecutive_misses: u8 = 0,
    /// True while a fresh check is running specifically to gate showing a QR code.
    verifying_for_pair: bool = false,
    /// Increments each time a real public-address check succeeds.
    verified_generation: u64 = 0,
    /// True once a startup resync updated the installed service this run.
    synced: bool = false,
    last_port: u16 = DEFAULT_HTTPS_PORT,
    pref_path: Text(1024) = .{},
    /// Queue one follow-up check once the current job completes (e.g. wake from sleep
    /// or window focus returning mid-check).
    recheck_queued: bool = false,
    /// Bounded automatic check window after the user clicked "Get Tailscale",
    /// "Sign in to Tailscale", or "Open Tailscale settings".
    external_watch_until_awake_ms: i64 = 0,
    external_watch_last_awake_ms: i64 = 0,
    last_poll_awake_ms: i64 = 0,
    last_poll_boot_ms: i64 = 0,
    last_check_finished_awake_ms: i64 = 0,
    clock_initialized: bool = false,
    pending: ?*Job = null,
    /// Injectable hooks for tests (production defaults use real I/O and clocks).
    clock_fn: *const fn () ClockSample = defaultClock,
    runner: Runner = .{},
    probe_hooks: ProbeHooks = .{},

    pub fn deinit(self: *State) void {
        if (self.pending) |job| {
            if (job.done.load(.acquire)) {
                if (job.thread) |thread| thread.join();
                job.destroy();
            } else if (job.thread) |thread| thread.detach();
        }
        self.* = .{};
    }

    pub fn busy(self: *const State) bool {
        return self.pending != null;
    }

    /// True while a user-initiated change (starting/disabling) should lock the switch.
    /// Switching Off remains available while an add password prompt is open so
    /// the user can cancel into a verified turn-off once that step ends.
    pub fn switchLocked(self: *const State) bool {
        if (!supported) return true;
        if (self.queued_toggle != null) return true;
        const job = self.pending orelse return false;
        if (job.kind == .grant_transport_permission and !self.disabling and self.desired_enabled) return false;
        return job.kind == .enable or job.kind == .disable or job.kind == .start_transport or job.kind == .sign_in_transport or
            job.kind == .grant_transport_permission or
            (job.kind == .startup and (self.disabling or self.status == .starting));
    }

    /// The switch reflects the user's on/off choice, never whether the
    /// connection is currently working.
    pub fn switchOn(self: *const State) bool {
        return self.desired_enabled;
    }

    /// Verified public HTTPS origin for phone pairing. Returns null unless the
    /// state is genuinely Ready (and not mid pre-QR verification).
    pub fn origin(self: *const State) ?[]const u8 {
        if (self.status != .ready or self.verifying_for_pair or self.saved.origin.len == 0) return null;
        return self.saved.origin.slice();
    }

    /// Returns the verified origin while Ready OR during a single transient
    /// background re-check miss so one missed check does not take an already
    /// displayed QR code away. Never returns an origin during pre-QR checks,
    /// Off, Turning off, Funnel, or Not working.
    pub fn originKeepingRecheck(self: *const State) ?[]const u8 {
        if (self.saved.origin.len == 0 or self.verifying_for_pair or !self.desired_enabled or self.disabling) return null;
        if (self.status == .ready) return self.saved.origin.slice();
        if (self.status == .checking and self.verified_generation > 0) return self.saved.origin.slice();
        return null;
    }

    pub fn manualCommand(self: *const State) ?[]const u8 {
        return if (self.manual_command.len > 0) self.manual_command.slice() else null;
    }

    pub fn authUrl(self: *const State) ?[]const u8 {
        return if (self.auth_url.len > 0) self.auth_url.slice() else null;
    }

    pub fn takePendingOpenUrl(self: *State, buffer: []u8) ?[]const u8 {
        if (self.pending_open_url.len == 0) return null;
        const n = @min(self.pending_open_url.len, buffer.len);
        @memcpy(buffer[0..n], self.pending_open_url.buf[0..n]);
        self.pending_open_url.len = 0;
        return buffer[0..n];
    }

    pub fn takePendingOpenTailscaleApp(self: *State) bool {
        if (!self.pending_open_tailscale_app) return false;
        self.pending_open_tailscale_app = false;
        return true;
    }

    /// True when the current failure can be fixed directly inside Verde without
    /// sending the user to an external site first.
    pub fn canAutoFix(self: *const State) bool {
        const reason = self.reason orelse return false;
        return switch (reasonAction(reason)) {
            .repair, .retry, .start_transport => true,
            else => false,
        };
    }

    /// Arms a bounded automatic re-check window after the user clicked an
    /// external Tailscale button ("Get Tailscale", "Sign in to Tailscale",
    /// "Open Tailscale settings") so returning to Verde continues automatically.
    pub fn beginExternalFixWatch(self: *State, pref_path: []const u8) void {
        self.pref_path.set(pref_path);
        const now = self.clock_fn();
        self.external_watch_until_awake_ms = now.awake_ms + EXTERNAL_WATCH_WINDOW_MS;
        self.external_watch_last_awake_ms = now.awake_ms;
    }

    pub fn isWatchingExternalFix(self: *const State, now_awake_ms: i64) bool {
        if (!supported or self.status != .not_working) return false;
        if (self.desired_enabled) return self.external_watch_until_awake_ms > now_awake_ms;
        return self.isPendingDisableTransportReason() and self.external_watch_until_awake_ms > now_awake_ms;
    }

    fn isPendingDisableTransportReason(self: *const State) bool {
        if (self.desired_enabled or !self.saved.teardown_pending) return false;
        const r = self.reason orelse return false;
        return r == .disable_transport_signed_out or r == .disable_transport_stopped or r == .disable_transport_missing;
    }

    /// Records that the user copied a manual Tailscale command so Verde can
    /// re-check read-only on focus return, Machines page open, or next startup
    /// even if the switch is Off.
    pub fn noteManualCommandCopied(self: *State, pref_path: []const u8) void {
        self.pref_path.set(pref_path);
        const port: u16 = if (self.admin_gateway_port != 0)
            self.admin_gateway_port
        else if (self.saved.gateway_port != 0)
            self.saved.gateway_port
        else if (self.saved.copied_command_port != 0)
            self.saved.copied_command_port
        else
            6783;
        self.saved.copied_command_port = port;
        if (pref_path.len == 0) return;
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        if (loadSavedOptional(io, a, pref_path)) |disk| {
            if (disk.revision > self.saved.revision) {
                self.saved = disk;
                self.saved.copied_command_port = port;
            }
        }
        self.saved.revision += 1;
        saveSaved(io, a, pref_path, &self.saved) catch {};
    }

    /// Called when the Verde window gains focus. If the user recently clicked
    /// an external Tailscale fix button, turning off is waiting for Tailscale
    /// to come back, or a manual command was copied while Off, re-checks
    /// immediately (never more than one check at a time).
    pub fn onWindowFocusGained(self: *State, pref_path: []const u8) bool {
        self.pref_path.set(pref_path);
        if (!supported or self.pref_path.len == 0) return false;
        const now = self.clock_fn();
        if (!self.desired_enabled and self.saved.copied_command_port != 0 and !self.isPendingDisableTransportReason()) {
            if (self.pending != null) {
                self.recheck_queued = true;
                return false;
            }
            self.startWith(self.pref_path.slice(), .check_off_only, self.saved.https_port, self.runner);
            return true;
        }
        if (!self.isWatchingExternalFix(now.awake_ms) and !self.isPendingDisableTransportReason()) return false;
        if (self.pending != null) {
            self.recheck_queued = true;
            return false;
        }
        self.external_watch_last_awake_ms = now.awake_ms;
        self.startWith(self.pref_path.slice(), .watch_external, self.last_port, self.runner);
        return true;
    }

    /// Persists the user's On/Off choice immediately at the click so quitting
    /// or crashing while an earlier check is still running never forgets it.
    fn persistChoiceAtClick(self: *State, pref_path: []const u8, enabled: bool, teardown_pending: bool, https_port: u16) void {
        if (pref_path.len == 0) return;
        var threaded = std.Io.Threaded.init_single_threaded;
        const io = threaded.io();
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        if (loadSavedOptional(io, a, pref_path)) |disk| {
            if (disk.revision > self.saved.revision) self.saved = disk;
        }
        self.saved.enabled = enabled;
        self.saved.teardown_pending = teardown_pending;
        if (enabled and https_port != 0) self.saved.https_port = https_port;
        self.saved.revision += 1;
        saveSaved(io, a, pref_path, &self.saved) catch {};
    }

    /// Called once at app start. Reads prefs and verifies (or resyncs) on a
    /// worker thread, so startup never blocks the UI thread.
    pub fn startStartup(self: *State, pref_path: []const u8) void {
        self.pref_path.set(pref_path);
        self.startWith(pref_path, .startup, self.saved.https_port, self.runner);
    }

    pub fn enable(self: *State, pref_path: []const u8, https_port: u16) void {
        self.pref_path.set(pref_path);
        if (!supported) {
            self.desired_enabled = false;
            self.status = .not_working;
            self.reason = .unsupported_os;
            return;
        }
        self.desired_enabled = true;
        self.disabling = false;
        self.consecutive_misses = 0;
        self.external_watch_until_awake_ms = 0;
        self.last_port = https_port;
        self.persistChoiceAtClick(pref_path, true, false, https_port);
        if (self.pending != null) {
            self.queued_toggle = .enable;
            self.status = .starting;
            self.reason = null;
            return;
        }
        self.startWith(pref_path, .enable, https_port, self.runner);
    }

    pub fn disable(self: *State, pref_path: []const u8) void {
        self.pref_path.set(pref_path);
        self.desired_enabled = false;
        self.verifying_for_pair = false;
        self.recheck_queued = false;
        self.external_watch_until_awake_ms = 0;
        self.consecutive_misses = 0;
        // Already cleanly Off with no persisted state, saved/copied port, or teardown pending.
        if (self.status == .off and !self.saved.enabled and !self.saved.teardown_pending and
            self.saved.gateway_port == 0 and self.saved.prior_gateway_port == 0 and
            self.saved.copied_command_port == 0 and self.pending == null)
        {
            self.reason = null;
            self.suggested_port = 0;
            self.auth_url.len = 0;
            self.manual_command.len = 0;
            return;
        }
        if (!supported) {
            self.status = .off;
            self.reason = null;
            return;
        }
        self.persistChoiceAtClick(pref_path, false, true, self.saved.https_port);
        self.disabling = true;
        self.status = .starting;
        self.reason = null;
        if (self.pending != null) {
            self.queued_toggle = .disable;
            return;
        }
        self.startWith(pref_path, .disable, self.saved.https_port, self.runner);
    }

    /// Runs the automated fix for the current reason (start Tailscale without
    /// changing settings, grant Linux operator permission via Polkit, turn off
    /// when Funnel is open, retry turn-off, repair Serve/service, or retry).
    pub fn fix(self: *State, pref_path: []const u8) void {
        self.pref_path.set(pref_path);
        const reason = self.reason orelse {
            if (!self.desired_enabled or self.saved.teardown_pending) return self.disable(pref_path);
            return self.enable(pref_path, self.last_port);
        };
        switch (reasonAction(reason)) {
            .start_transport => {
                if (!self.saved.teardown_pending) self.desired_enabled = true;
                self.consecutive_misses = 0;
                self.startWith(pref_path, .start_transport, self.last_port, self.runner);
            },
            .sign_in_transport => self.signIn(pref_path),
            .grant_transport_permission, .retry_admin_permission => {
                self.consecutive_misses = 0;
                self.startWith(pref_path, .grant_transport_permission, self.last_port, self.runner);
            },
            .check_permission, .retry => {
                if (!self.desired_enabled or self.saved.teardown_pending) {
                    self.disable(pref_path);
                } else {
                    self.enable(pref_path, self.last_port);
                }
            },
            .turn_off, .check_off, .retry_disable => self.disable(pref_path),
            .repair => self.enable(pref_path, self.last_port),
            else => {},
        }
    }

    /// Explicit click handler for "Sign in to Tailscale" when no node-specific
    /// `AuthURL` is known yet: obtains the sign-in URL on a worker thread and
    /// opens it in the browser without a terminal. Preserves a pending Off
    /// choice if turning off was waiting for Tailscale sign-in.
    pub fn signIn(self: *State, pref_path: []const u8) void {
        self.pref_path.set(pref_path);
        if (!self.saved.teardown_pending) self.desired_enabled = true;
        self.consecutive_misses = 0;
        self.startWith(pref_path, .sign_in_transport, self.last_port, self.runner);
    }

    /// Triggers a single public-address check if Remote connection is on and
    /// no worker is already running (Machines page open, external change), or a
    /// read-only Off check when Off after copying a manual command.
    pub fn checkNow(self: *State, pref_path: []const u8) void {
        self.pref_path.set(pref_path);
        if (!supported) return;
        if (self.pending != null) return;
        if (!self.desired_enabled) {
            if (self.saved.copied_command_port != 0) {
                self.startWith(pref_path, .check_off_only, self.saved.https_port, self.runner);
            }
            return;
        }
        if (self.saved.origin.len == 0) return;
        self.startWith(pref_path, .check, self.saved.https_port, self.runner);
    }

    /// Gates showing a phone-pairing QR code on a fresh public-address check.
    /// Never spawns a second concurrent check if one is already running.
    pub fn checkBeforePair(self: *State, pref_path: []const u8) void {
        self.pref_path.set(pref_path);
        if (!supported) {
            self.status = .not_working;
            self.reason = .unsupported_os;
            return;
        }
        self.verifying_for_pair = true;
        if (self.pending) |job| {
            if (job.kind == .check) {
                self.status = .checking;
            } else if (job.kind == .startup) {
                self.status = .checking;
            }
            return;
        }
        if (!self.desired_enabled) {
            self.enable(pref_path, self.saved.https_port);
            return;
        }
        if (self.saved.origin.len == 0) {
            self.enable(pref_path, self.last_port);
            return;
        }
        self.status = .checking;
        self.startWith(pref_path, .check, self.saved.https_port, self.runner);
    }

    pub fn cancelPairWait(self: *State) void {
        self.verifying_for_pair = false;
    }

    pub fn startWith(self: *State, pref_path: []const u8, kind: Kind, https_port: u16, runner: Runner) void {
        if (self.pending != null) return;
        const job = Job.create(
            pref_path,
            kind,
            https_port,
            self.saved,
            self.admin_https_port,
            self.admin_gateway_port,
            self.admin_remove or (!self.desired_enabled or self.saved.teardown_pending),
            runner,
            self.probe_hooks,
        ) catch {
            self.status = .not_working;
            self.reason = .failed;
            self.verifying_for_pair = false;
            return;
        };
        self.pending = job;
        self.recheck_queued = false;
        if (kind == .enable or kind == .start_transport or kind == .sign_in_transport) self.last_port = https_port;
        switch (kind) {
            .startup => {
                // Keep quiet Off until prefs prove enabled; phase_hint moves
                // to .checking or .starting on the worker as soon as prefs load.
                self.disabling = false;
            },
            .enable, .start_transport, .sign_in_transport => {
                self.disabling = false;
                self.reason = null;
                self.suggested_port = 0;
                self.auth_url.len = 0;
                self.status = .starting;
            },
            .grant_transport_permission => {
                self.disabling = !self.desired_enabled or self.saved.teardown_pending;
                self.reason = null;
                self.suggested_port = 0;
                self.auth_url.len = 0;
                self.status = .starting;
            },
            .disable => {
                self.disabling = true;
                self.reason = null;
                self.suggested_port = 0;
                self.auth_url.len = 0;
                self.status = .starting;
            },
            .check => {
                self.disabling = false;
                // Stay visually "Ready" during routine background checks unless
                // a miss occurred or this check is explicitly gating a QR code.
                if (self.status != .ready or self.verifying_for_pair or self.consecutive_misses > 0) {
                    self.status = .checking;
                }
            },
            .check_off_only, .watch_external => {
                // Keep the current state calm without flickering while looking
                // read-only; no services or Tailscale settings are changed.
                self.disabling = false;
            },
        }
    }

    /// Periodic UI-thread poll: joins finished jobs, detects wake from sleep,
    /// and drives the ~60s health check and 2s miss-confirmation check.
    /// Returns true when visible state changed.
    pub fn poll(self: *State) bool {
        var changed = false;
        const now = self.clock_fn();

        // Detect wake from sleep by comparing the boot clock (ticks during
        // sleep: CLOCK_MONOTONIC_RAW on macOS, CLOCK_BOOTTIME on Linux) against
        // the awake clock (pauses during sleep: CLOCK_UPTIME_RAW on macOS,
        // CLOCK_MONOTONIC on Linux).
        var woke_from_sleep = false;
        if (self.clock_initialized) {
            const delta_awake = now.awake_ms - self.last_poll_awake_ms;
            const delta_boot = now.boot_ms - self.last_poll_boot_ms;
            if (delta_boot - delta_awake >= WAKE_SLEEP_MS or delta_awake >= WAKE_POLL_GAP_MS) {
                woke_from_sleep = true;
            }
        } else {
            self.clock_initialized = true;
        }
        self.last_poll_awake_ms = now.awake_ms;
        self.last_poll_boot_ms = now.boot_ms;

        if (self.pending) |job| {
            const hint = job.phase_hint.swap(0, .acq_rel);
            if (hint == Job.HINT_STARTING and (self.status != .starting or self.disabling)) {
                self.desired_enabled = true;
                self.disabling = false;
                self.status = .starting;
                changed = true;
            } else if (hint == Job.HINT_CHECKING and self.status != .checking) {
                self.desired_enabled = true;
                self.disabling = false;
                self.status = .checking;
                changed = true;
            } else if (hint == Job.HINT_DISABLING and (self.status != .starting or !self.disabling)) {
                self.desired_enabled = false;
                self.disabling = true;
                self.status = .starting;
                changed = true;
            }
            if (job.done.load(.acquire)) {
                if (job.thread) |thread| thread.join();
                self.pending = null;
                defer job.destroy();
                if (self.queued_toggle) |queued| {
                    self.queued_toggle = null;
                    if (job.result_saved.revision > self.saved.revision) {
                        self.saved = job.result_saved;
                    }
                    switch (queued) {
                        .disable => self.startWith(self.pref_path.slice(), .disable, self.saved.https_port, self.runner),
                        .enable => self.startWith(self.pref_path.slice(), .enable, self.last_port, self.runner),
                    }
                    changed = true;
                    return changed;
                }
                self.apply(job.kind, job.result_saved, job.outcome, job.resynced, now.awake_ms);
                changed = true;
            }
        }

        if (woke_from_sleep) {
            if (self.desired_enabled and self.saved.origin.len > 0) {
                if (self.pending == null) {
                    self.startCheckFromPoll(now.awake_ms);
                    changed = true;
                } else if (self.pending.?.kind != .check) {
                    self.recheck_queued = true;
                }
            } else if (self.isPendingDisableTransportReason() and self.pref_path.len > 0) {
                if (self.pending == null) {
                    self.external_watch_last_awake_ms = now.awake_ms;
                    self.startWith(self.pref_path.slice(), .watch_external, self.saved.https_port, self.runner);
                } else {
                    self.recheck_queued = true;
                }
            }
        }

        if (self.pending == null and supported and self.pref_path.len > 0) {
            if (self.desired_enabled) {
                if (self.isWatchingExternalFix(now.awake_ms)) {
                    const elapsed = now.awake_ms - self.external_watch_last_awake_ms;
                    if (self.recheck_queued or elapsed >= EXTERNAL_WATCH_INTERVAL_MS) {
                        self.external_watch_last_awake_ms = now.awake_ms;
                        self.startWith(self.pref_path.slice(), .watch_external, self.last_port, self.runner);
                    }
                } else {
                    if (self.external_watch_until_awake_ms != 0 and now.awake_ms >= self.external_watch_until_awake_ms) {
                        self.external_watch_until_awake_ms = 0;
                    }
                    if (self.saved.origin.len > 0) {
                        const elapsed = now.awake_ms - self.last_check_finished_awake_ms;
                        const due = self.recheck_queued or
                            (self.consecutive_misses == 1 and elapsed >= RETRY_MISS_INTERVAL_MS) or
                            ((self.status == .ready or self.status == .not_working) and elapsed >= PERIODIC_CHECK_INTERVAL_MS);
                        if (due) {
                            self.startCheckFromPoll(now.awake_ms);
                            if (self.status == .checking) changed = true;
                        }
                    }
                }
            } else if (self.isPendingDisableTransportReason()) {
                // Turning off was blocked because Tailscale was signed out,
                // stopped, or missing: watch every few seconds during the
                // active window and every minute afterwards so turn-off
                // finishes by itself as soon as Tailscale comes back.
                const interval = if (self.external_watch_until_awake_ms > now.awake_ms)
                    EXTERNAL_WATCH_INTERVAL_MS
                else
                    PERIODIC_CHECK_INTERVAL_MS;
                const elapsed = now.awake_ms - self.external_watch_last_awake_ms;
                if (self.recheck_queued or elapsed >= interval) {
                    self.external_watch_last_awake_ms = now.awake_ms;
                    self.startWith(self.pref_path.slice(), .watch_external, self.saved.https_port, self.runner);
                }
            }
        }

        return changed;
    }

    fn startCheckFromPoll(self: *State, now_awake_ms: i64) void {
        self.last_check_finished_awake_ms = now_awake_ms;
        self.startWith(self.pref_path.slice(), .check, self.saved.https_port, self.runner);
    }

    pub fn apply(self: *State, kind: Kind, saved: Saved, outcome: ?Outcome, resynced: bool, now_awake_ms: i64) void {
        self.saved = saved;
        self.synced = resynced;
        self.disabling = false;
        self.last_check_finished_awake_ms = now_awake_ms;

        if (kind == .startup and !saved.enabled and !saved.teardown_pending and (outcome == null or outcome.?.kind == .uninstalled)) {
            self.desired_enabled = false;
            self.status = .off;
            self.reason = null;
            self.suggested_port = 0;
            self.auth_url.len = 0;
            self.consecutive_misses = 0;
            self.verifying_for_pair = false;
            return;
        }
        if (kind == .startup and saved.enabled) {
            self.desired_enabled = true;
            self.last_port = saved.https_port;
        } else if (kind == .startup and saved.teardown_pending) {
            self.desired_enabled = false;
        }

        const result = outcome orelse {
            // Only possible when disabled at startup; an enabled connection
            // must always complete a real public check before becoming Ready.
            self.status = if (self.desired_enabled) .checking else if (saved.teardown_pending) .not_working else .off;
            return;
        };

        switch (result.kind) {
            .ready, .checked_ok => {
                self.desired_enabled = true;
                self.status = .ready;
                self.reason = null;
                self.suggested_port = 0;
                self.admin_https_port = 0;
                self.admin_gateway_port = 0;
                self.admin_remove = false;
                self.manual_command.len = 0;
                self.auth_url.len = 0;
                self.consecutive_misses = 0;
                self.verifying_for_pair = false;
                self.external_watch_until_awake_ms = 0;
                self.verified_generation += 1;
            },
            .uninstalled => {
                self.desired_enabled = false;
                self.status = .off;
                self.reason = null;
                self.suggested_port = 0;
                self.admin_https_port = 0;
                self.admin_gateway_port = 0;
                self.admin_remove = false;
                self.manual_command.len = 0;
                self.auth_url.len = 0;
                self.consecutive_misses = 0;
                self.verifying_for_pair = false;
                self.external_watch_until_awake_ms = 0;
            },
            .checked_failed => {
                if (result.detail.len > 0) log.warn("remote connection check failed ({s}): {s}", .{ @tagName(result.reason), result.detail.slice() });
                self.desired_enabled = true;
                self.consecutive_misses = self.consecutive_misses +| 1;
                if (self.consecutive_misses < MISSES_FOR_NOT_WORKING) {
                    self.status = .checking;
                    self.reason = null;
                    self.suggested_port = 0;
                    self.auth_url.len = 0;
                } else {
                    self.status = .not_working;
                    self.reason = result.reason;
                    self.suggested_port = result.suggested_port;
                    self.auth_url = result.auth_url;
                    self.verifying_for_pair = false;
                }
            },
            .blocked => {
                // Cancelling a password prompt is not an error; keep the card calmly where it is.
                if (!result.cancelled and result.detail.len > 0) {
                    log.warn("remote connection {s} blocked ({s}): {s}", .{ @tagName(kind), @tagName(result.reason), result.detail.slice() });
                }
                self.reason = result.reason;
                self.suggested_port = result.suggested_port;
                self.auth_url = result.auth_url;
                if (result.reason == .transport_permission_denied or
                    result.reason == .transport_permission_timeout or
                    result.reason == .transport_permission_failed or
                    result.reason == .transport_permission_manual)
                {
                    if (result.admin_https_port != 0) self.admin_https_port = result.admin_https_port;
                    if (result.admin_gateway_port != 0) self.admin_gateway_port = result.admin_gateway_port;
                    self.admin_remove = result.admin_remove;
                    if (result.manual_command.len > 0 or result.reason == .transport_permission_manual) {
                        self.manual_command = result.manual_command;
                    }
                } else if (result.reason == .external_publish_remains and result.manual_command.len > 0) {
                    self.manual_command = result.manual_command;
                } else {
                    self.manual_command.len = 0;
                }
                if (result.open_auth_url and result.auth_url.len > 0) {
                    self.pending_open_url = result.auth_url;
                    self.external_watch_until_awake_ms = now_awake_ms + EXTERNAL_WATCH_WINDOW_MS;
                    self.external_watch_last_awake_ms = now_awake_ms;
                }
                if (result.open_tailscale_app) {
                    self.pending_open_tailscale_app = true;
                    self.external_watch_until_awake_ms = now_awake_ms + EXTERNAL_WATCH_WINDOW_MS;
                    self.external_watch_last_awake_ms = now_awake_ms;
                }
                self.verifying_for_pair = false;
                self.status = .not_working;
                self.consecutive_misses = MISSES_FOR_NOT_WORKING;
                if (result.reason == .busy) {
                    // Another Verde window owns the in-flight transition; preserve
                    // whatever choice is persisted without flipping it.
                    self.desired_enabled = saved.enabled;
                } else if (kind == .disable or kind == .check_off_only or (!saved.enabled and saved.teardown_pending)) {
                    // Turning off failed (or startup teardown failed): keep the
                    // user's choice as Off and never flip the switch back on.
                    self.desired_enabled = false;
                    if (result.reason == .disable_transport_signed_out or
                        result.reason == .disable_transport_stopped or
                        result.reason == .disable_transport_missing)
                    {
                        if (kind != .watch_external and self.external_watch_until_awake_ms <= now_awake_ms) {
                            self.external_watch_until_awake_ms = now_awake_ms + EXTERNAL_WATCH_WINDOW_MS;
                        }
                        self.external_watch_last_awake_ms = now_awake_ms;
                    }
                } else {
                    switch (kind) {
                        .enable, .start_transport, .sign_in_transport, .grant_transport_permission, .startup, .watch_external => {
                            self.desired_enabled = if (result.reason == .unsupported_os) false else true;
                            if (kind == .watch_external) self.external_watch_last_awake_ms = now_awake_ms;
                        },
                        .check => {
                            self.desired_enabled = true;
                        },
                        .disable, .check_off_only => unreachable,
                    }
                }
            },
        }
    }
};

pub const Job = struct {
    pub const HINT_NONE: u8 = 0;
    pub const HINT_STARTING: u8 = 1;
    pub const HINT_CHECKING: u8 = 2;
    pub const HINT_DISABLING: u8 = 3;

    arena: std.heap.ArenaAllocator,
    kind: Kind,
    pref_path: []const u8,
    https_port: u16,
    admin_https_port: u16 = 0,
    admin_gateway_port: u16 = 0,
    admin_remove: bool = false,
    runner: Runner,
    probe_hooks: ProbeHooks = .{},
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    phase_hint: std.atomic.Value(u8) = .init(HINT_NONE),
    result_saved: Saved,
    outcome: ?Outcome = null,
    resynced: bool = false,
    log_abnormal_end: *const fn (command: []const u8, how: []const u8, number: u32) void = logAbnormalEnd,

    fn create(
        pref_path: []const u8,
        kind: Kind,
        https_port: u16,
        saved: Saved,
        admin_https_port: u16,
        admin_gateway_port: u16,
        admin_remove: bool,
        runner: Runner,
        probe_hooks: ProbeHooks,
    ) !*Job {
        const job = try allocator.create(Job);
        job.* = .{
            .arena = .init(allocator),
            .kind = kind,
            .pref_path = "",
            .https_port = https_port,
            .admin_https_port = admin_https_port,
            .admin_gateway_port = admin_gateway_port,
            .admin_remove = admin_remove,
            .runner = runner,
            .probe_hooks = probe_hooks,
            .result_saved = saved,
        };
        errdefer job.destroy();
        job.pref_path = try job.arena.allocator().dupe(u8, pref_path);
        job.thread = try std.Thread.spawn(.{}, worker, .{job});
        return job;
    }

    fn destroy(self: *Job) void {
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn worker(self: *Job) void {
        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        self.run(threaded.io(), appRelease) catch |err| {
            self.outcome = if (self.kind == .check)
                Outcome.checkedFailed(.endpoint_unreachable, @errorName(err))
            else
                Outcome.blocked(reasonFromError(err), @errorName(err));
        };
        self.done.store(true, .release);
        loop_wakeup.notify();
    }

    const AppReleaseFn = *const fn (std.Io, std.mem.Allocator) anyerror!AppRelease;

    fn run(self: *Job, io: std.Io, app_release: AppReleaseFn) !void {
        const a = self.arena.allocator();
        if (self.kind == .startup) self.result_saved = loadSaved(io, a, self.pref_path);
        if (!supported) {
            if (self.kind != .startup) self.outcome = Outcome.blocked(.unsupported_os, "");
            return;
        }
        switch (self.kind) {
            .check => {
                // Re-read persisted state so a change from another Verde window
                // (e.g. turned off in window 2) syncs cleanly without false errors.
                const disk = loadSaved(io, a, self.pref_path);
                if (disk.revision > self.result_saved.revision) {
                    self.result_saved = disk;
                    if (!disk.enabled) {
                        if (isDiskCleanlyOff(io, a, self.pref_path, disk)) {
                            self.outcome = .{ .kind = .uninstalled };
                        } else if (!disk.teardown_pending) {
                            self.outcome = self.checkOffReadOnly(io, a, false);
                        } else {
                            self.outcome = Outcome.blocked(.disable_failed, "turn-off pending in another window");
                        }
                        return;
                    }
                }
                self.outcome = self.verifyPublicEndpoint(io, a);
                return;
            },
            .check_off_only => {
                self.outcome = self.checkOffReadOnly(io, a, false);
                return;
            },
            .watch_external => {
                try self.runExternalWatch(io, a, app_release);
                return;
            },
            .grant_transport_permission => {
                var lock = PrefLock.tryAcquire(io, self.pref_path) catch {
                    self.result_saved = loadSaved(io, a, self.pref_path);
                    self.outcome = Outcome.blocked(.busy, "another Verde window is changing Remote connection");
                    return;
                };
                defer if (lock) |*held| held.deinit(io);
                if (loadSavedOptional(io, a, self.pref_path)) |disk| {
                    if (disk.revision > self.result_saved.revision) self.result_saved = disk;
                }
                const removing = self.admin_remove or (!self.result_saved.enabled and self.result_saved.teardown_pending);
                if (!removing) {
                    if (loadSavedOptional(io, a, self.pref_path)) |disk| {
                        if (!disk.enabled) {
                            self.result_saved = disk;
                            if (isDiskCleanlyOff(io, a, self.pref_path, disk)) {
                                self.outcome = .{ .kind = .uninstalled };
                                return;
                            }
                            const app = try app_release(io, a);
                            if (!app.server_present) {
                                self.outcome = Outcome.blocked(.server_missing, "");
                                return;
                            }
                            self.phase_hint.store(HINT_DISABLING, .release);
                            try self.runDisableLocked(io, a, app.server_path);
                            return;
                        }
                    }
                }
                const auth_res = self.tryAuthorizeTailscaleChange(io, a, removing);
                // If an "add" password window ended while the switch is Off
                // (flipped Off during the prompt or by another window), always
                // run the real check before ever showing Off.
                if (!removing) {
                    if (loadSavedOptional(io, a, self.pref_path)) |disk_after| {
                        if (!disk_after.enabled) {
                            self.result_saved = disk_after;
                            const app = try app_release(io, a);
                            if (!app.server_present) {
                                self.outcome = Outcome.blocked(.server_missing, "");
                                return;
                            }
                            self.phase_hint.store(HINT_DISABLING, .release);
                            try self.runDisableLocked(io, a, app.server_path);
                            return;
                        }
                    }
                }
                switch (auth_res) {
                    .blocked => |blocked_outcome| {
                        self.outcome = blocked_outcome;
                        return;
                    },
                    .ok => |ran_admin_add| {
                        const app = try app_release(io, a);
                        if (!app.server_present) {
                            self.outcome = Outcome.blocked(.server_missing, "");
                            return;
                        }
                        if (removing) {
                            try self.runDisableLocked(io, a, app.server_path);
                        } else {
                            const effective_port = if (self.admin_https_port != 0) self.admin_https_port else self.https_port;
                            try self.serveAndVerifyLocked(io, a, app.server_path, effective_port, ran_admin_add);
                        }
                        return;
                    },
                }
            },
            .start_transport, .sign_in_transport => {
                var lock = PrefLock.tryAcquire(io, self.pref_path) catch {
                    self.result_saved = loadSaved(io, a, self.pref_path);
                    self.outcome = Outcome.blocked(.busy, "another Verde window is changing Remote connection");
                    return;
                };
                defer if (lock) |*held| held.deinit(io);
                if (loadSavedOptional(io, a, self.pref_path)) |disk| {
                    if (disk.revision > self.result_saved.revision) self.result_saved = disk;
                }
                const removing = !self.result_saved.enabled and self.result_saved.teardown_pending;
                const up = self.tryStartTailscale(a, self.kind == .sign_in_transport, removing);
                if (up) |blocked_outcome| {
                    self.outcome = blocked_outcome;
                    return;
                }
                const app = try app_release(io, a);
                if (!app.server_present) {
                    self.outcome = Outcome.blocked(.server_missing, "");
                    return;
                }
                if (removing) {
                    try self.runDisableLocked(io, a, app.server_path);
                } else {
                    try self.serveAndVerifyLocked(io, a, app.server_path, self.https_port, false);
                }
                return;
            },
            else => {},
        }
        const app = try app_release(io, a);
        switch (self.kind) {
            .startup => {
                if (!self.result_saved.enabled and self.result_saved.teardown_pending) {
                    self.phase_hint.store(HINT_DISABLING, .release);
                    if (!app.server_present) {
                        self.outcome = Outcome.blocked(.server_missing, "");
                        return;
                    }
                    var lock = PrefLock.tryAcquire(io, self.pref_path) catch {
                        self.result_saved = loadSaved(io, a, self.pref_path);
                        self.outcome = Outcome.blocked(.busy, "another Verde window is changing Remote connection");
                        return;
                    };
                    defer if (lock) |*held| held.deinit(io);
                    try self.runDisableLocked(io, a, app.server_path);
                    return;
                }
                if (!self.result_saved.enabled) {
                    // With no switch-owned note and no saved/copied port,
                    // startup does nothing at all (no probes, no delays).
                    const serve_note = readServeNote(io, a, self.pref_path, self.result_saved.state_dir.slice(), self.result_saved.gateway_port);
                    const needs_look = self.result_saved.gateway_port != 0 or
                        self.result_saved.prior_gateway_port != 0 or
                        self.result_saved.copied_command_port != 0 or
                        serve_note.has_note;
                    if (!needs_look) return;
                    // Start check ONLY looks — it never removes or modifies
                    // Tailscale or services without a click.
                    self.outcome = self.checkOffReadOnly(io, a, true);
                    return;
                }
                const installed: ?Release = blk: {
                    const path = if (self.result_saved.release_file.len > 0)
                        self.result_saved.release_file.slice()
                    else if (self.result_saved.state_dir.len > 0)
                        try std.fs.path.join(a, &.{ self.result_saved.state_dir.slice(), GATEWAY_STATE_FILE })
                    else
                        break :blk null;
                    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(MAX_FILE_BYTES)) catch break :blk null;
                    break :blk parseRelease(a, bytes);
                };
                const gateway_port = self.result_saved.gateway_port;
                const listening = gateway_port == 0 or self.probe_hooks.gateway_probe_fn(io, gateway_port);
                const has_origin = isHttpsOrigin(self.result_saved.origin.slice());
                const decision: SyncDecision = if (!has_origin)
                    (if (app.server_present) .resync else .server_missing)
                else
                    versionSyncDecision(self.result_saved.enabled, app.server_present, installed, app.release, listening);
                switch (decision) {
                    .not_enabled => {},
                    .server_missing => self.outcome = Outcome.blocked(.server_missing, ""),
                    .resync => {
                        self.phase_hint.store(HINT_STARTING, .release);
                        var lock = PrefLock.tryAcquire(io, self.pref_path) catch {
                            self.result_saved = loadSaved(io, a, self.pref_path);
                            self.outcome = Outcome.blocked(.busy, "another Verde window is changing Remote connection");
                            return;
                        };
                        defer if (lock) |*held| held.deinit(io);
                        try self.serveAndVerifyLocked(io, a, app.server_path, self.result_saved.https_port, false);
                        self.resynced = self.outcome != null and self.outcome.?.kind == .ready;
                    },
                    .in_sync => {
                        // Never assume Ready from a loopback port check alone:
                        // verify the real public HTTPS endpoint, runtime ID, and Funnel state.
                        self.phase_hint.store(HINT_CHECKING, .release);
                        self.outcome = self.verifyPublicEndpoint(io, a);
                    },
                }
            },
            .enable => {
                if (!app.server_present) {
                    self.outcome = Outcome.blocked(.server_missing, "");
                    return;
                }
                var lock = PrefLock.tryAcquire(io, self.pref_path) catch {
                    self.result_saved = loadSaved(io, a, self.pref_path);
                    self.outcome = Outcome.blocked(.busy, "another Verde window is changing Remote connection");
                    return;
                };
                defer if (lock) |*held| held.deinit(io);
                try self.serveAndVerifyLocked(io, a, app.server_path, self.https_port, false);
            },
            .disable => {
                if (!app.server_present) {
                    self.outcome = Outcome.blocked(.server_missing, "");
                    return;
                }
                var lock = PrefLock.tryAcquire(io, self.pref_path) catch {
                    self.result_saved = loadSaved(io, a, self.pref_path);
                    self.outcome = Outcome.blocked(.busy, "another Verde window is changing Remote connection");
                    return;
                };
                defer if (lock) |*held| held.deinit(io);
                try self.runDisableLocked(io, a, app.server_path);
            },
            .check, .check_off_only, .start_transport, .sign_in_transport, .grant_transport_permission, .watch_external => unreachable,
        }
    }

    /// Quietly checks whether Tailscale is now ready after an external step
    /// ("Get Tailscale", "Sign in to Tailscale", "Open Tailscale settings") or
    /// while a pending turn-off waits for Tailscale to come back.
    /// Rereads the saved on/off choice while holding `PrefLock` before ever
    /// publishing so a second window's Off click always wins.
    fn runExternalWatch(self: *Job, io: std.Io, a: std.mem.Allocator, app_release: AppReleaseFn) !void {
        if (loadSavedOptional(io, a, self.pref_path)) |disk| {
            if (disk.revision > self.result_saved.revision) self.result_saved = disk;
            if (!disk.enabled) {
                if (isDiskCleanlyOff(io, a, self.pref_path, disk)) {
                    self.outcome = .{ .kind = .uninstalled };
                    return;
                }
                if (!disk.teardown_pending) {
                    // Startup (or copied-command) read-only Off check failed
                    // earlier (e.g. Tailscale stopped) and only set
                    // `teardown_pending` in memory. Re-check read-only without
                    // ever claiming Off blindly or mutating without a click.
                    self.result_saved = disk;
                    self.outcome = self.checkOffReadOnly(io, a, true);
                    return;
                }
            }
        }
        const watching_disable = !self.result_saved.enabled and self.result_saved.teardown_pending;

        const probe_runner = self.probe_hooks.status_runner orelse Runner{ .run_fn = spawnStatusProbe };
        const output = probe_runner.run(a, &.{ "tailscale", "status", "--json" }) catch |err| switch (err) {
            error.FileNotFound => {
                self.outcome = Outcome.blocked(if (watching_disable) .disable_transport_missing else .transport_missing, @errorName(err));
                return;
            },
            error.CommandTimedOut => {
                self.outcome = Outcome.blocked(if (watching_disable) .disable_transport_stopped else .transport_stopped, "tailscale status timed out");
                return;
            },
            else => {
                self.outcome = Outcome.blocked(if (watching_disable) .disable_transport_stopped else .transport_stopped, @errorName(err));
                return;
            },
        };
        if (!output.term.success()) {
            self.outcome = Outcome.blocked(if (watching_disable) .disable_transport_stopped else .transport_stopped, lastStderrLine(output.stderr));
            return;
        }
        if (watching_disable) {
            // To finish turning off, Tailscale only needs to be Running (signed in);
            // HTTPS Certificates do not need to be enabled to remove our Serve entry.
            if (classifyTailscaleStatus(a, output.stdout)) |diag| {
                if (diag.reason == .transport_signed_out) {
                    var blocked = Outcome.blocked(.disable_transport_signed_out, "");
                    blocked.auth_url = diag.auth_url;
                    self.outcome = blocked;
                    return;
                }
                if (diag.reason == .transport_stopped) {
                    self.outcome = Outcome.blocked(.disable_transport_stopped, "");
                    return;
                }
            }
            self.phase_hint.store(HINT_DISABLING, .release);
            const app = try app_release(io, a);
            if (!app.server_present) {
                self.outcome = Outcome.blocked(.server_missing, "");
                return;
            }
            var lock = PrefLock.tryAcquire(io, self.pref_path) catch {
                self.result_saved = loadSaved(io, a, self.pref_path);
                self.outcome = Outcome.blocked(.busy, "another Verde window is changing Remote connection");
                return;
            };
            defer if (lock) |*held| held.deinit(io);
            if (loadSavedOptional(io, a, self.pref_path)) |disk| {
                if (disk.revision > self.result_saved.revision) self.result_saved = disk;
                if (disk.enabled) {
                    // Another window turned it back On; stop turning off.
                    self.outcome = Outcome.blocked(.busy, "turned back on in another window");
                    return;
                }
                if (!disk.teardown_pending) {
                    if (isDiskCleanlyOff(io, a, self.pref_path, disk)) {
                        self.outcome = .{ .kind = .uninstalled };
                    } else {
                        self.outcome = self.checkOffReadOnly(io, a, true);
                    }
                    return;
                }
            }
            try self.runDisableLocked(io, a, app.server_path);
            return;
        }

        if (classifyTailscaleStatus(a, output.stdout)) |diag| {
            var blocked = Outcome.blocked(diag.reason, "");
            blocked.auth_url = diag.auth_url;
            self.outcome = blocked;
            return;
        }

        // Before publishing or checking, confirm another window hasn't turned it off.
        if (loadSavedOptional(io, a, self.pref_path)) |disk| {
            if (!disk.enabled) {
                self.result_saved = disk;
                if (isDiskCleanlyOff(io, a, self.pref_path, disk)) {
                    self.outcome = .{ .kind = .uninstalled };
                } else if (!disk.teardown_pending) {
                    self.outcome = self.checkOffReadOnly(io, a, false);
                } else {
                    self.outcome = Outcome.blocked(.disable_failed, "turned off in another window");
                }
                return;
            }
        }

        // Tailscale is ready — move visually to Starting… and verify or serve.
        self.phase_hint.store(HINT_STARTING, .release);
        if (self.result_saved.enabled and isHttpsOrigin(self.result_saved.origin.slice())) {
            const verified = self.verifyPublicEndpoint(io, a);
            if (verified.kind == .checked_ok) {
                self.outcome = verified;
                return;
            }
        }
        const app = try app_release(io, a);
        if (!app.server_present) {
            self.outcome = Outcome.blocked(.server_missing, "");
            return;
        }
        var lock = PrefLock.tryAcquire(io, self.pref_path) catch {
            self.result_saved = loadSaved(io, a, self.pref_path);
            self.outcome = Outcome.blocked(.busy, "another Verde window is changing Remote connection");
            return;
        };
        defer if (lock) |*held| held.deinit(io);
        try self.serveAndVerifyLocked(io, a, app.server_path, self.https_port, false);
    }

    const AuthChangeResult = union(enum) {
        /// Admin change succeeded (or was safely skipped by preflight); bool is
        /// true when a narrow add ran/matched so `verde-server serve` claims ownership.
        ok: bool,
        blocked: Outcome,
    };

    fn effectiveAdminPorts(self: *const Job) struct { https_port: u16, gateway_port: u16 } {
        const https_port: u16 = if (self.admin_https_port != 0)
            self.admin_https_port
        else if (self.result_saved.https_port != 0)
            self.result_saved.https_port
        else
            self.https_port;
        const gateway_port: u16 = if (self.admin_gateway_port != 0)
            self.admin_gateway_port
        else if (self.result_saved.gateway_port != 0)
            self.result_saved.gateway_port
        else
            6783;
        return .{ .https_port = https_port, .gateway_port = gateway_port };
    }

    fn formatManualServeCommand(a: std.mem.Allocator, ts_bin: []const u8, https_port: u16, gateway_port: u16, removing: bool, renamed_close: bool) []const u8 {
        if (removing and renamed_close) {
            return std.fmt.allocPrint(
                a,
                "sudo {s} serve --bg --https={d} --set-path=/ http://127.0.0.1:{d} && sudo {s} serve --https={d} --set-path=/ off",
                .{ ts_bin, https_port, gateway_port, ts_bin, https_port },
            ) catch "";
        }
        if (removing) {
            return std.fmt.allocPrint(a, "sudo {s} serve --https={d} --set-path=/ off", .{ ts_bin, https_port }) catch "";
        }
        return std.fmt.allocPrint(a, "sudo {s} serve --bg --https={d} --set-path=/ http://127.0.0.1:{d}", .{ ts_bin, https_port, gateway_port }) catch "";
    }

    /// Re-reads Tailscale's live status and serve-config right before running
    /// an elevated `pkexec` command so Verde NEVER overwrites or deletes
    /// another app's entry or Funnel setting on that port. Also reads Verde's
    /// own note (`tailscale-serve.json`) and saved prior port so local port
    /// changes (e.g. 6783 -> 6784) still recognise Verde's own old entry.
    fn runLiveAdminPreflight(
        self: *Job,
        io: std.Io,
        a: std.mem.Allocator,
        https_port: u16,
        gateway_port: u16,
        removing: bool,
    ) union(enum) { result: AdminPreflight, blocked: Outcome } {
        const probe_runner = self.probe_hooks.status_runner orelse Runner{ .run_fn = spawnStatusProbe };
        const status_out = probe_runner.run(a, &.{ "tailscale", "status", "--json" }) catch |err| switch (err) {
            error.FileNotFound => return .{ .blocked = Outcome.blocked(if (removing) .disable_transport_missing else .transport_missing, @errorName(err)) },
            else => return .{ .blocked = Outcome.blocked(if (removing) .disable_transport_stopped else .transport_stopped, @errorName(err)) },
        };
        if (!status_out.term.success()) {
            return .{ .blocked = Outcome.blocked(if (removing) .disable_transport_stopped else .transport_stopped, lastStderrLine(status_out.stderr)) };
        }
        if (classifyTailscaleStatus(a, status_out.stdout)) |diag| {
            if (diag.reason == .transport_signed_out or diag.reason == .transport_stopped) {
                const reason: Reason = if (removing)
                    (if (diag.reason == .transport_signed_out) .disable_transport_signed_out else .disable_transport_stopped)
                else
                    diag.reason;
                var o = Outcome.blocked(reason, "");
                o.auth_url = diag.auth_url;
                return .{ .blocked = o };
            }
        }
        const serve_out = probe_runner.run(a, &.{ "tailscale", "debug", "localapi", "--v", "serve-config" }) catch |err| {
            return .{ .blocked = Outcome.blocked(if (removing) .disable_failed else .failed, @errorName(err)) };
        };
        if (!serve_out.term.success()) {
            return .{ .blocked = Outcome.blocked(if (removing) .disable_failed else .failed, lastStderrLine(serve_out.stderr)) };
        }
        var owned_old_buf: [8]u16 = undefined;
        var owned_old_len: usize = 0;
        const addOwned = struct {
            fn push(buf: *[8]u16, len: *usize, p: u16) void {
                if (p == 0 or len.* >= buf.len) return;
                for (buf[0..len.*]) |existing| if (existing == p) return;
                buf[len.*] = p;
                len.* += 1;
            }
        }.push;
        addOwned(&owned_old_buf, &owned_old_len, self.result_saved.prior_gateway_port);
        addOwned(&owned_old_buf, &owned_old_len, self.result_saved.gateway_port);
        const note = readServeNote(io, a, self.pref_path, self.result_saved.state_dir.slice(), self.result_saved.gateway_port);
        for (note.ports[0..note.port_count]) |p| addOwned(&owned_old_buf, &owned_old_len, p);
        return .{ .result = classifyAdminServePreflightWithOwned(a, status_out.stdout, serve_out.stdout, https_port, gateway_port, owned_old_buf[0..owned_old_len], removing) };
    }

    /// Read-only Off verification used at startup (when Off with a switch note
    /// or saved/copied port) and when returning focus / opening Machines after
    /// copying a manual command. Never runs `verde-server` uninstall or `pkexec`
    /// and never modifies Tailscale or services; if anything of the switch's is
    /// still active or Tailscale can't be checked, sets `teardown_pending = true`
    /// in `result_saved` (in memory only) so the card shows the reason and a
    /// button to take it away on click.
    fn checkOffReadOnly(self: *Job, io: std.Io, a: std.mem.Allocator, clear_copied_when_clean: bool) Outcome {
        const note = readServeNote(io, a, self.pref_path, self.result_saved.state_dir.slice(), self.result_saved.gateway_port);
        var ports_buf: [8]u16 = undefined;
        var ports_len: usize = 0;
        const addPort = struct {
            fn push(buf: *[8]u16, len: *usize, p: u16) void {
                if (p == 0 or len.* >= buf.len) return;
                for (buf[0..len.*]) |existing| if (existing == p) return;
                buf[len.*] = p;
                len.* += 1;
            }
        }.push;
        addPort(&ports_buf, &ports_len, self.result_saved.gateway_port);
        addPort(&ports_buf, &ports_len, self.result_saved.prior_gateway_port);
        addPort(&ports_buf, &ports_len, self.result_saved.copied_command_port);
        for (note.ports[0..note.port_count]) |p| addPort(&ports_buf, &ports_len, p);
        if (ports_len == 0) return .{ .kind = .uninstalled };
        const ports = ports_buf[0..ports_len];

        for (ports) |p| {
            if (self.probe_hooks.gateway_probe_fn(io, p)) {
                self.result_saved.teardown_pending = true;
                return Outcome.blocked(.disable_failed, "gateway port still listening");
            }
        }

        const probe_runner = self.probe_hooks.status_runner orelse Runner{ .run_fn = spawnStatusProbe };
        const status_out = probe_runner.run(a, &.{ "tailscale", "status", "--json" }) catch |err| switch (err) {
            error.FileNotFound => {
                self.result_saved.teardown_pending = true;
                return Outcome.blocked(.disable_transport_missing, @errorName(err));
            },
            else => {
                self.result_saved.teardown_pending = true;
                return Outcome.blocked(.disable_transport_stopped, @errorName(err));
            },
        };
        if (!status_out.term.success()) {
            self.result_saved.teardown_pending = true;
            return Outcome.blocked(.disable_transport_stopped, lastStderrLine(status_out.stderr));
        }
        if (classifyTailscaleStatus(a, status_out.stdout)) |diag| {
            if (diag.reason == .transport_signed_out or diag.reason == .transport_stopped) {
                self.result_saved.teardown_pending = true;
                var o = Outcome.blocked(if (diag.reason == .transport_signed_out) .disable_transport_signed_out else .disable_transport_stopped, "");
                o.auth_url = diag.auth_url;
                return o;
            }
        }
        const serve_out = probe_runner.run(a, &.{ "tailscale", "debug", "localapi", "--v", "serve-config" }) catch |err| {
            self.result_saved.teardown_pending = true;
            return Outcome.blocked(.disable_failed, @errorName(err));
        };
        if (!serve_out.term.success()) {
            self.result_saved.teardown_pending = true;
            return Outcome.blocked(.disable_failed, lastStderrLine(serve_out.stderr));
        }
        const body = extractHttpJsonBody(a, serve_out.stdout) orelse {
            self.result_saved.teardown_pending = true;
            return Outcome.blocked(.disable_failed, "could not read live Tailscale settings");
        };
        defer a.free(body);
        const published = serveConfigTargetsAnyOwnedPort(a, body, ports) catch {
            self.result_saved.teardown_pending = true;
            return Outcome.blocked(.disable_failed, "invalid live Tailscale settings");
        };
        if (published) {
            self.result_saved.teardown_pending = true;
            return Outcome.blocked(.disable_failed, "Tailscale still publishes Verde's port");
        }

        // Verified cleanly Off without mutating Tailscale or services.
        // Re-read the saved choice under the lock before writing so an On click
        // during the read-only look always wins and is never overwritten.
        if (self.pref_path.len > 0) {
            var lock = PrefLock.tryAcquire(io, self.pref_path) catch {
                if (loadSavedOptional(io, a, self.pref_path)) |disk| self.result_saved = disk;
                return .{ .kind = .uninstalled };
            };
            defer if (lock) |*held| held.deinit(io);
            if (loadSavedOptional(io, a, self.pref_path)) |disk| {
                if (disk.enabled or disk.revision > self.result_saved.revision) {
                    self.result_saved = disk;
                    return .{ .kind = .uninstalled };
                }
            }
            self.result_saved.enabled = false;
            self.result_saved.teardown_pending = false;
            self.result_saved.gateway_port = 0;
            self.result_saved.prior_gateway_port = 0;
            if (clear_copied_when_clean) self.result_saved.copied_command_port = 0;
            self.result_saved.revision += 1;
            saveSaved(io, a, self.pref_path, &self.result_saved) catch {};
        } else {
            self.result_saved.enabled = false;
            self.result_saved.teardown_pending = false;
            self.result_saved.gateway_port = 0;
            self.result_saved.prior_gateway_port = 0;
            if (clear_copied_when_clean) self.result_saved.copied_command_port = 0;
        }
        return .{ .kind = .uninstalled };
    }

    /// Runs ONLY after an explicit click on "Continue" on Linux: first re-reads
    /// Tailscale's live Serve config so Verde never overwrites or deletes
    /// another app's entry, then asks Polkit (`pkexec`) to run ONE narrow
    /// `tailscale serve` command for Verde's own entry — never `--operator`,
    /// never reading `PATH` or `USER`, and only executing a root-owned,
    /// root-only-writable `tailscale` in a system dir.
    fn tryAuthorizeTailscaleChange(self: *Job, io: std.Io, a: std.mem.Allocator, removing: bool) AuthChangeResult {
        if (builtin.os.tag != .linux) return .{ .ok = !removing };
        const ports = self.effectiveAdminPorts();
        const https_port = ports.https_port;
        const gateway_port = ports.gateway_port;

        // Re-read live Tailscale Serve settings right before `pkexec`.
        const preflight = switch (self.runLiveAdminPreflight(io, a, https_port, gateway_port, removing)) {
            .blocked => |b| return .{ .blocked = b },
            .result => |r| r,
        };
        var renamed_close = false;
        switch (preflight) {
            .already_matches => return .{ .ok = true },
            .already_gone => return .{ .ok = false },
            .occupied_by_other => {
                // Another app took `/` on this port while the card sat open:
                // stop BEFORE `pkexec` so we never overwrite or delete it.
                // Returning `ok = false` lets `serveAndVerifyLocked` pick a free
                // port (On) or `runDisableLocked` verify Off safely (Off).
                return .{ .ok = false };
            },
            .transport_unavailable => return .{ .blocked = Outcome.blocked(if (removing) .disable_failed else .failed, "could not read live Tailscale settings") },
            .safe => {},
            .renamed_close_needed => renamed_close = true,
        }

        const https_flag = std.fmt.allocPrint(a, "--https={d}", .{https_port}) catch return .{ .blocked = Outcome.blocked(.failed, "oom") };
        const target_arg = std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{gateway_port}) catch return .{ .blocked = Outcome.blocked(.failed, "oom") };

        const trusted_ts: ?[]const u8 = if (self.probe_hooks.trusted_tailscale_path) |override|
            override
        else
            resolveTrustedSystemTailscale(a);

        const display_ts = trusted_ts orelse "/usr/bin/tailscale";
        const manual_cmd = formatManualServeCommand(a, display_ts, https_port, gateway_port, removing, renamed_close);

        const makeOutcome = struct {
            fn build(reason: Reason, detail: []const u8, cmd: []const u8, hp: u16, gp: u16, rem: bool, rc: bool, cancelled: bool) Outcome {
                var o = Outcome.blocked(reason, detail);
                o.cancelled = cancelled;
                o.manual_command.set(cmd);
                o.admin_https_port = hp;
                o.admin_gateway_port = gp;
                o.admin_remove = rem;
                o.admin_renamed_close = rc;
                return o;
            }
        }.build;

        const ts_bin = trusted_ts orelse return .{ .blocked = makeOutcome(.transport_permission_manual, "no root-owned system tailscale binary", manual_cmd, https_port, gateway_port, removing, renamed_close, false) };

        const probe_runner = self.probe_hooks.status_runner orelse Runner{ .run_fn = spawnPolkit };
        const runOnePkexec = struct {
            fn exec(
                runner: Runner,
                alloc: std.mem.Allocator,
                argv: []const []const u8,
                cmd: []const u8,
                hp: u16,
                gp: u16,
                rem: bool,
                rc: bool,
            ) ?Outcome {
                const output = runner.run(alloc, argv) catch |err| switch (err) {
                    error.FileNotFound => return makeOutcome(.transport_permission_manual, "pkexec not found", cmd, hp, gp, rem, rc, false),
                    error.CommandTimedOut => return makeOutcome(.transport_permission_timeout, "password prompt timed out", cmd, hp, gp, rem, rc, false),
                    else => return makeOutcome(.transport_permission_failed, @errorName(err), cmd, hp, gp, rem, rc, false),
                };
                if (output.term.success()) return null;
                const dismissed = (output.term == .exited and output.term.exited == 126) or
                    std.ascii.findIgnoreCase(output.stderr, "dismissed") != null;
                if (dismissed) {
                    return makeOutcome(.transport_permission_denied, "", cmd, hp, gp, rem, rc, true);
                }
                const no_agent = std.ascii.findIgnoreCase(output.stderr, "no authentication agent") != null or
                    std.ascii.findIgnoreCase(output.stderr, "authentication agent") != null or
                    std.ascii.findIgnoreCase(output.stderr, "cannot open display") != null or
                    (output.term == .exited and output.term.exited == 127 and output.stderr.len == 0);
                if (no_agent) {
                    return makeOutcome(.transport_permission_manual, lastStderrLine(output.stderr), cmd, hp, gp, rem, rc, false);
                }
                return makeOutcome(.transport_permission_failed, lastStderrLine(output.stderr), cmd, hp, gp, rem, rc, false);
            }
        }.exec;

        const argv_add = [_][]const u8{ "pkexec", ts_bin, "serve", "--bg", https_flag, "--set-path=/", target_arg };
        const argv_remove = [_][]const u8{ "pkexec", ts_bin, "serve", https_flag, "--set-path=/", "off" };

        if (removing and renamed_close) {
            // Tailscale's RemoveWebHandler deletes TCP[port] when removing the
            // last handler under the current hostname; preflight already verified
            // no other app uses this port.
            if (runOnePkexec(probe_runner, a, &argv_add, manual_cmd, https_port, gateway_port, removing, renamed_close)) |b| {
                return .{ .blocked = b };
            }
            if (runOnePkexec(probe_runner, a, &argv_remove, manual_cmd, https_port, gateway_port, removing, renamed_close)) |b| {
                return .{ .blocked = b };
            }
            return .{ .ok = false };
        }
        const argv: []const []const u8 = if (removing) &argv_remove else &argv_add;
        if (runOnePkexec(probe_runner, a, argv, manual_cmd, https_port, gateway_port, removing, renamed_close)) |b| {
            return .{ .blocked = b };
        }
        return .{ .ok = !removing };
    }

    /// Runs ONLY after an explicit fix-button click (`Start Tailscale` or
    /// `Sign in to Tailscale`). Never passes `--reset` or any settings flag:
    /// checks `tailscale status --json` first (skipping `up` if already Running
    /// or if an `AuthURL` is already available), then runs bare `tailscale up`
    /// (Tailscale's `simpleUp` path, which preserves all existing preferences)
    /// under our own 5s subprocess deadline. If sign-in is required, extracts
    /// the login URL so the UI opens it directly in the browser without a terminal.
    fn tryStartTailscale(self: *Job, a: std.mem.Allocator, sign_in_fallback: bool, removing: bool) ?Outcome {
        const signed_out_reason: Reason = if (removing) .disable_transport_signed_out else .transport_signed_out;
        const stopped_reason: Reason = if (removing) .disable_transport_stopped else .transport_stopped;
        const missing_reason: Reason = if (removing) .disable_transport_missing else .transport_missing;
        const probe_runner = self.probe_hooks.status_runner orelse Runner{ .run_fn = spawnStatusProbe };
        if (probe_runner.run(a, &.{ "tailscale", "status", "--json" })) |status_out| {
            if (status_out.term.success()) {
                if (classifyTailscaleStatus(a, status_out.stdout)) |diag| {
                    if (diag.reason == .transport_signed_out and diag.auth_url.len > 0) {
                        var blocked = Outcome.blocked(signed_out_reason, "tailscale login required");
                        blocked.auth_url = diag.auth_url;
                        blocked.open_auth_url = true;
                        return blocked;
                    }
                    if (diag.reason == .https_disabled or diag.reason == .no_internet) {
                        // Already Running; never invoke `tailscale up`.
                        return null;
                    }
                } else {
                    // Already Running and healthy; never invoke `tailscale up`.
                    return null;
                }
            }
        } else |err| switch (err) {
            error.FileNotFound => return Outcome.blocked(missing_reason, @errorName(err)),
            else => {},
        }

        // Bare `tailscale up` with zero flags triggers `simpleUp` (sets only
        // WantRunning=true while keeping all existing Tailscale settings).
        const output = probe_runner.run(a, &.{ "tailscale", "up" }) catch |err| {
            if (err == error.FileNotFound) return Outcome.blocked(missing_reason, @errorName(err));
            var blocked = Outcome.blocked(if (sign_in_fallback) signed_out_reason else stopped_reason, @errorName(err));
            if (sign_in_fallback) {
                blocked.auth_url.set(TAILSCALE_LOGIN_URL);
                blocked.open_auth_url = true;
            } else if (builtin.os.tag == .macos) {
                blocked.open_tailscale_app = true;
            }
            return blocked;
        };
        if (output.term.success()) return null;
        if (extractTailscaleLoginUrl(output.stdout) orelse extractTailscaleLoginUrl(output.stderr)) |url| {
            var blocked = Outcome.blocked(signed_out_reason, "tailscale login required");
            blocked.auth_url.set(url);
            blocked.open_auth_url = true;
            return blocked;
        }
        if (isPermissionDeniedText(output.stderr) or isPermissionDeniedText(output.stdout)) {
            return Outcome.blocked(.transport_permission_denied, lastStderrLine(output.stderr));
        }
        var blocked = Outcome.blocked(if (sign_in_fallback) signed_out_reason else stopped_reason, lastStderrLine(output.stderr));
        if (sign_in_fallback) {
            if (builtin.os.tag == .macos) {
                blocked.open_tailscale_app = true;
            } else {
                blocked.auth_url.set(TAILSCALE_LOGIN_URL);
                blocked.open_auth_url = true;
            }
        } else if (builtin.os.tag == .macos) {
            blocked.open_tailscale_app = true;
        }
        return blocked;
    }

    fn readResult(self: *Job, a: std.mem.Allocator, command: []const u8, output: RunOutput) Outcome {
        const outcome = parseOutput(a, output.stdout, output.stderr, output.term.success());
        if (abnormalEnd(&outcome, output.term)) |end| self.log_abnormal_end(command, end[0], end[1]);
        return outcome;
    }

    fn runDisableLocked(self: *Job, io: std.Io, a: std.mem.Allocator, server_path: []const u8) !void {
        // Persist the user's OFF choice BEFORE changing anything so a crash or
        // quit finishes turning off on the next start and never flips back on.
        const disk = loadSaved(io, a, self.pref_path);
        if (disk.revision > self.result_saved.revision) self.result_saved = disk;
        self.result_saved.enabled = false;
        self.result_saved.teardown_pending = true;
        self.result_saved.revision += 1;
        saveSaved(io, a, self.pref_path, &self.result_saved) catch {};

        const fallback_gw: u16 = if (self.result_saved.gateway_port != 0)
            self.result_saved.gateway_port
        else if (self.admin_gateway_port != 0)
            self.admin_gateway_port
        else
            self.result_saved.copied_command_port;
        const output = self.runner.run(a, try uninstallArgv(a, server_path, self.pref_path, fallback_gw)) catch |err| {
            self.outcome = Outcome.blocked(.disable_failed, @errorName(err));
            return;
        };
        const raw_outcome = self.readResult(a, "service uninstall", output);
        if (raw_outcome.kind == .uninstalled) {
            self.result_saved.enabled = false;
            self.result_saved.teardown_pending = false;
            self.result_saved.origin.len = 0;
            self.result_saved.gateway_port = 0;
            self.result_saved.prior_gateway_port = 0;
            self.result_saved.revision += 1;
            saveSaved(io, a, self.pref_path, &self.result_saved) catch |err| {
                self.result_saved.teardown_pending = true;
                self.outcome = Outcome.blocked(.disable_failed, @errorName(err));
                return;
            };
            self.outcome = raw_outcome;
            return;
        }
        // Teardown failed: never show Off and never flip back On.
        const mapped_reason: Reason = switch (raw_outcome.reason) {
            .transport_stopped => .disable_transport_stopped,
            .transport_signed_out => .disable_transport_signed_out,
            .transport_missing => .disable_transport_missing,
            .external_publish_remains => .external_publish_remains,
            .transport_permission_denied => .transport_permission_denied,
            .server_missing => .server_missing,
            .busy => .busy,
            else => .disable_failed,
        };
        var blocked = Outcome.blocked(mapped_reason, raw_outcome.detail.slice());
        if (mapped_reason == .transport_permission_denied) {
            blocked.admin_https_port = if (raw_outcome.admin_https_port != 0) raw_outcome.admin_https_port else self.result_saved.https_port;
            blocked.admin_gateway_port = if (raw_outcome.admin_gateway_port != 0) raw_outcome.admin_gateway_port else fallback_gw;
            if (raw_outcome.state_dir.len > 0) self.result_saved.state_dir = raw_outcome.state_dir;
            blocked.admin_remove = true;
        } else if (mapped_reason == .external_publish_remains and self.result_saved.copied_command_port != 0) {
            const display_ts = resolveTrustedSystemTailscale(a) orelse "/usr/bin/tailscale";
            const https_port: u16 = if (self.result_saved.https_port != 0) self.result_saved.https_port else DEFAULT_HTTPS_PORT;
            const remove_cmd = formatManualServeCommand(a, display_ts, https_port, fallback_gw, true, false);
            if (remove_cmd.len > 0) blocked.manual_command.set(remove_cmd);
        } else if (mapped_reason == .disable_transport_signed_out) {
            const diag = self.diagnoseTransportFailure(io, a, null);
            if (diag.auth_url.len > 0) blocked.auth_url = diag.auth_url;
        }
        self.outcome = blocked;
    }

    fn serveAndVerifyLocked(self: *Job, io: std.Io, a: std.mem.Allocator, server_path: []const u8, https_port: u16, tailscale_owned: bool) !void {
        // Reread the persisted choice while holding `PrefLock` right before
        // publishing: if another window turned Remote connection Off, stop
        // immediately and run the real Off check instead of publishing.
        if (loadSavedOptional(io, a, self.pref_path)) |disk| {
            if (!disk.enabled) {
                self.result_saved = disk;
                if (!tailscale_owned and isDiskCleanlyOff(io, a, self.pref_path, disk)) {
                    self.outcome = .{ .kind = .uninstalled };
                    return;
                }
                self.phase_hint.store(HINT_DISABLING, .release);
                try self.runDisableLocked(io, a, server_path);
                return;
            }
            if (disk.revision > self.result_saved.revision) self.result_saved = disk;
        }

        // Persist the user's ON choice BEFORE changing Tailscale or services so
        // a crash or quit finishes turning on at the next start instead of
        // showing Off while the computer is already published.
        self.result_saved.enabled = true;
        self.result_saved.teardown_pending = false;
        self.result_saved.https_port = https_port;
        self.result_saved.revision += 1;
        saveSaved(io, a, self.pref_path, &self.result_saved) catch {};

        const argv = try serveArgvWithOwnership(a, server_path, self.pref_path, https_port, self.result_saved.gateway_port, tailscale_owned);
        const output = self.runner.run(a, argv) catch |err| {
            self.outcome = Outcome.blocked(reasonFromError(err), @errorName(err));
            return;
        };
        const outcome = self.readResult(a, "serve", output);
        if (outcome.kind != .ready) {
            // Reread disk under `PrefLock` BEFORE saving any metadata: if a
            // second window switched Off while `verde-server serve` ran, never
            // overwrite Off with On, and run the real Off check immediately.
            if (loadSavedOptional(io, a, self.pref_path)) |disk| {
                if (!disk.enabled) {
                    self.result_saved = disk;
                    if (outcome.reason == .transport_permission_denied) {
                        if (outcome.admin_https_port != 0) self.result_saved.https_port = outcome.admin_https_port;
                        if (outcome.admin_gateway_port != 0) self.result_saved.gateway_port = outcome.admin_gateway_port;
                        if (outcome.admin_prior_gateway_port != 0) self.result_saved.prior_gateway_port = outcome.admin_prior_gateway_port;
                        if (outcome.state_dir.len > 0) self.result_saved.state_dir = outcome.state_dir;
                    }
                    self.result_saved.enabled = false;
                    self.result_saved.teardown_pending = true;
                    self.phase_hint.store(HINT_DISABLING, .release);
                    try self.runDisableLocked(io, a, server_path);
                    return;
                }
                if (disk.revision > self.result_saved.revision) self.result_saved = disk;
            }
            // If permission was denied, remember the chosen port, prior port,
            // and state_dir in `remote-access.json` too so preflight and Off
            // know the ports even if Verde closes before finishing.
            if (outcome.reason == .transport_permission_denied) {
                if (outcome.admin_https_port != 0) self.result_saved.https_port = outcome.admin_https_port;
                if (outcome.admin_gateway_port != 0) self.result_saved.gateway_port = outcome.admin_gateway_port;
                if (outcome.admin_prior_gateway_port != 0) self.result_saved.prior_gateway_port = outcome.admin_prior_gateway_port;
                if (outcome.state_dir.len > 0) self.result_saved.state_dir = outcome.state_dir;
                self.result_saved.revision += 1;
                saveSaved(io, a, self.pref_path, &self.result_saved) catch {};
            }
            self.outcome = outcome;
            if (outcome.reason == .transport_signed_out) {
                var diag = self.diagnoseTransportFailure(io, a, null);
                if (diag.auth_url.len > 0) self.outcome.?.auth_url = diag.auth_url;
                _ = &diag;
            } else if (outcome.reason == .endpoint_unreachable) {
                const diag = self.diagnoseTransportFailure(io, a, null);
                if (diag.reason != .service_not_starting) {
                    var blocked = Outcome.blocked(diag.reason, outcome.detail.slice());
                    blocked.auth_url = diag.auth_url;
                    self.outcome = blocked;
                }
            }
            return;
        }
        // Reread the persisted choice under `PrefLock` BEFORE writing `enabled = true`:
        // if a second window clicked Off while `verde-server serve` was running,
        // Off wins — never overwrite Off with On, and tear down immediately.
        if (loadSavedOptional(io, a, self.pref_path)) |disk| {
            if (!disk.enabled) {
                self.result_saved = disk;
                self.result_saved.https_port = outcome.https_port;
                self.result_saved.gateway_port = outcome.gateway_port;
                self.result_saved.unit = outcome.unit;
                self.result_saved.data_dir = outcome.data_dir;
                self.result_saved.state_dir = outcome.state_dir;
                self.result_saved.enabled = false;
                self.result_saved.teardown_pending = true;
                self.phase_hint.store(HINT_DISABLING, .release);
                try self.runDisableLocked(io, a, server_path);
                return;
            }
            if (disk.revision > self.result_saved.revision) self.result_saved = disk;
        }

        self.result_saved.enabled = true;
        self.result_saved.teardown_pending = false;
        self.result_saved.https_port = outcome.https_port;
        self.result_saved.origin = outcome.origin;
        self.result_saved.data_dir = outcome.data_dir;
        self.result_saved.state_dir = outcome.state_dir;
        self.result_saved.release_file = outcome.release_file;
        self.result_saved.gateway_port = outcome.gateway_port;
        self.result_saved.prior_gateway_port = 0;
        self.result_saved.copied_command_port = 0;
        self.result_saved.unit = outcome.unit;
        self.result_saved.revision += 1;
        saveSaved(io, a, self.pref_path, &self.result_saved) catch |err| {
            self.outcome = Outcome.blocked(.failed, @errorName(err));
            return;
        };

        // Ready only after our own public HTTPS check confirms this computer's
        // runtime ID, origin, and that Tailscale Funnel is NOT exposing the port.
        const verified = self.verifyPublicEndpoint(io, a);
        if (loadSavedOptional(io, a, self.pref_path)) |disk_after| {
            if (!disk_after.enabled) {
                self.result_saved = disk_after;
                self.result_saved.enabled = false;
                self.result_saved.teardown_pending = true;
                self.phase_hint.store(HINT_DISABLING, .release);
                try self.runDisableLocked(io, a, server_path);
                return;
            }
        }
        if (verified.kind == .checked_ok) {
            self.outcome = outcome;
        } else {
            var blocked = Outcome.blocked(verified.reason, verified.detail.slice());
            blocked.auth_url = verified.auth_url;
            self.outcome = blocked;
        }
    }

    /// Real public-address check: fetches `<origin>/.well-known/verde-runtime`
    /// over HTTPS with a deadline, confirms both `origin` and this computer's
    /// local runtime ID, and refuses to say Ready if Tailscale Funnel exposes
    /// Verde's port to the public internet.
    fn verifyPublicEndpoint(self: *Job, io: std.Io, a: std.mem.Allocator) Outcome {
        const origin = self.result_saved.origin.slice();
        if (!isHttpsOrigin(origin)) return self.diagnoseTransportFailure(io, a, error.InvalidOrigin);

        if (self.checkFunnelExposed(a, origin, self.result_saved.https_port)) {
            return Outcome.blocked(.exposed_to_internet, "Tailscale Funnel is enabled on Verde's port");
        }

        const local_runtime_id = self.probe_hooks.local_runtime_id_fn(self.probe_hooks.context, a, self.pref_path) catch |err| {
            return Outcome.checkedFailed(.service_not_starting, @errorName(err));
        };
        if (!isLowerHex(local_runtime_id, 32)) {
            return Outcome.checkedFailed(.service_not_starting, "invalid local runtime_id");
        }

        const url = std.fmt.allocPrint(a, "{s}{s}", .{ origin, headless.access_protocol.HTTP_RUNTIME_METADATA_PATH }) catch |err| {
            return Outcome.checkedFailed(.failed, @errorName(err));
        };
        const response = self.probe_hooks.https_get_fn(self.probe_hooks.context, a, url, CHECK_TIMEOUT_MS) catch |err| {
            return self.diagnoseTransportFailure(io, a, err);
        };
        if (response.status != .ok) {
            return self.diagnoseTransportFailure(io, a, error.UnexpectedHttpStatus);
        }
        if (!runtimeMetadataMatches(a, response.body, origin, local_runtime_id)) {
            return self.diagnoseTransportFailure(io, a, error.RuntimeMetadataMismatch);
        }
        return .{ .kind = .checked_ok };
    }

    fn checkFunnelExposed(self: *Job, a: std.mem.Allocator, origin: []const u8, https_port: u16) bool {
        if (self.result_saved.transport != .tailscale) return false;
        const probe_runner = self.probe_hooks.status_runner orelse Runner{ .run_fn = spawnStatusProbe };
        const output = probe_runner.run(a, &.{ "tailscale", "debug", "localapi", "--v", "serve-config" }) catch return false;
        if (!output.term.success()) return false;
        return isFunnelEnabledForOrigin(a, output.stdout, origin, https_port);
    }

    fn diagnoseTransportFailure(self: *Job, io: std.Io, a: std.mem.Allocator, fetch_err: ?anyerror) Outcome {
        const detail = if (fetch_err) |err| @errorName(err) else "";
        switch (self.result_saved.transport) {
            .tailscale => {
                const probe_runner = self.probe_hooks.status_runner orelse Runner{ .run_fn = spawnStatusProbe };
                if (probe_runner.run(a, &.{ "tailscale", "status", "--json" })) |output| {
                    if (!output.term.success()) {
                        return Outcome.checkedFailed(.transport_stopped, lastStderrLine(output.stderr));
                    }
                    if (classifyTailscaleStatus(a, output.stdout)) |classified| {
                        var outcome = Outcome.checkedFailed(classified.reason, detail);
                        outcome.auth_url = classified.auth_url;
                        return outcome;
                    }
                } else |err| switch (err) {
                    error.FileNotFound => return Outcome.checkedFailed(.transport_missing, detail),
                    error.CommandTimedOut => return Outcome.checkedFailed(.transport_stopped, "tailscale status timed out"),
                    else => {},
                }
            },
        }
        if (self.result_saved.gateway_port != 0 and !self.probe_hooks.gateway_probe_fn(io, self.result_saved.gateway_port)) {
            return Outcome.checkedFailed(.service_not_starting, detail);
        }
        if (fetch_err) |err| {
            if (isNetworkOfflineError(err)) return Outcome.checkedFailed(.no_internet, detail);
        }
        return Outcome.checkedFailed(.endpoint_unreachable, detail);
    }
};

const TailscaleDiagnosis = struct {
    reason: Reason,
    auth_url: Text(256) = .{},
};

/// Inspects `tailscale status --json` to pinpoint why the public check failed.
/// Returns null when Tailscale itself looks healthy (Running, Online, CertDomains
/// enabled), meaning the failure is in Serve mapping or the local service.
pub fn classifyTailscaleStatus(a: std.mem.Allocator, stdout: []const u8) ?TailscaleDiagnosis {
    const Wire = struct {
        BackendState: []const u8 = "",
        AuthURL: []const u8 = "",
        Self: ?struct {
            DNSName: []const u8 = "",
            Online: ?bool = null,
        } = null,
        CertDomains: ?[]const []const u8 = null,
    };
    var parsed = std.json.parseFromSlice(Wire, a, stdout, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const backend = parsed.value.BackendState;
    if (!std.mem.eql(u8, backend, "Running")) {
        if (std.mem.eql(u8, backend, "NeedsLogin") or std.mem.eql(u8, backend, "NeedsMachineAuth")) {
            var diag: TailscaleDiagnosis = .{ .reason = .transport_signed_out };
            if (isSafeTailscaleUrl(parsed.value.AuthURL)) diag.auth_url.set(parsed.value.AuthURL);
            return diag;
        }
        return .{ .reason = .transport_stopped };
    }
    const self_node = parsed.value.Self orelse return .{ .reason = .transport_stopped };
    if (self_node.Online) |online| {
        if (!online) return .{ .reason = .no_internet };
    }
    const dns = std.mem.trimEnd(u8, self_node.DNSName, ".");
    if (dns.len == 0) return .{ .reason = .https_disabled };
    const domains = parsed.value.CertDomains orelse return .{ .reason = .https_disabled };
    for (domains) |domain| {
        const trimmed = std.mem.trimEnd(u8, domain, ".");
        if (trimmed.len > 0 and std.ascii.eqlIgnoreCase(trimmed, dns)) return null;
    }
    return .{ .reason = .https_disabled };
}

fn isSafeTailscaleUrl(url: []const u8) bool {
    if (!std.mem.startsWith(u8, url, "https://login.tailscale.com/")) return false;
    for (url) |byte| if (byte <= 32 or byte == 127) return false;
    return true;
}

fn extractTailscaleLoginUrl(text: []const u8) ?[]const u8 {
    const start = std.mem.indexOf(u8, text, "https://login.tailscale.com/") orelse return null;
    var end = start;
    while (end < text.len and text[end] > 32 and text[end] != 127) end += 1;
    const url = text[start..end];
    return if (isSafeTailscaleUrl(url)) url else null;
}

fn isPermissionDeniedText(text: []const u8) bool {
    return std.ascii.findIgnoreCase(text, "access denied") != null or
        std.ascii.findIgnoreCase(text, "permission denied") != null or
        std.ascii.findIgnoreCase(text, "--operator") != null;
}

/// Decodes the JSON body from either raw JSON or an HTTP/1.1 LocalAPI response
/// (supporting `Transfer-Encoding: chunked` for serve configs larger than ~2 KB).
fn extractHttpJsonBody(a: std.mem.Allocator, raw: []const u8) ?[]u8 {
    if (std.mem.indexOf(u8, raw, "\r\n\r\n")) |sep| {
        const headers = raw[0..sep];
        const body_raw = raw[sep + 4 ..];
        const is_chunked = std.ascii.findIgnoreCase(headers, "transfer-encoding:") != null and
            std.ascii.findIgnoreCase(headers, "chunked") != null;
        if (!is_chunked) {
            const trimmed = std.mem.trim(u8, body_raw, &std.ascii.whitespace);
            if (trimmed.len == 0) return null;
            return a.dupe(u8, trimmed) catch null;
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var pos: usize = 0;
        while (pos < body_raw.len) {
            const line_end = std.mem.indexOfPos(u8, body_raw, pos, "\r\n") orelse return null;
            const size_field = body_raw[pos..line_end];
            const semi = std.mem.indexOfScalar(u8, size_field, ';') orelse size_field.len;
            const size_str = std.mem.trim(u8, size_field[0..semi], &std.ascii.whitespace);
            const chunk_len = std.fmt.parseInt(usize, size_str, 16) catch return null;
            pos = line_end + 2;
            if (chunk_len == 0) break;
            if (pos + chunk_len > body_raw.len) return null;
            out.appendSlice(a, body_raw[pos .. pos + chunk_len]) catch return null;
            pos += chunk_len;
            if (pos + 2 <= body_raw.len and std.mem.eql(u8, body_raw[pos .. pos + 2], "\r\n")) {
                pos += 2;
            }
        }
        const slice = out.toOwnedSlice(a) catch return null;
        const trimmed = std.mem.trim(u8, slice, &std.ascii.whitespace);
        if (trimmed.len == 0) {
            a.free(slice);
            return null;
        }
        if (trimmed.ptr == slice.ptr and trimmed.len == slice.len) return slice;
        const duped = a.dupe(u8, trimmed) catch {
            a.free(slice);
            return null;
        };
        a.free(slice);
        return duped;
    }
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    return a.dupe(u8, trimmed) catch null;
}

const ServeNoteInfo = struct {
    has_note: bool = false,
    ports: [4]u16 = .{ 0, 0, 0, 0 },
    port_count: usize = 0,

    fn addPort(self: *ServeNoteInfo, port: u16) void {
        if (port == 0 or self.port_count >= self.ports.len) return;
        for (self.ports[0..self.port_count]) |p| if (p == port) return;
        self.ports[self.port_count] = port;
        self.port_count += 1;
    }
};

fn parseLoopbackTargetPort(target: []const u8) ?u16 {
    const trimmed = std.mem.trim(u8, target, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    if (std.mem.indexOf(u8, trimmed, "://") != null) {
        const uri = std.Uri.parse(trimmed) catch return null;
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = (uri.host orelse return null).toRaw(&host_buf) catch return null;
        if (!std.mem.eql(u8, host, "127.0.0.1") and !std.ascii.eqlIgnoreCase(host, "localhost") and !std.mem.eql(u8, host, "::1")) {
            return null;
        }
        return uri.port;
    }
    return null;
}

fn readDesktopGatewayPortFromDir(io: std.Io, a: std.mem.Allocator, dir_path: []const u8) u16 {
    if (dir_path.len == 0) return 0;
    const path = std.fs.path.join(a, &.{ dir_path, GATEWAY_STATE_FILE }) catch return 0;
    defer a.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024)) catch return 0;
    defer a.free(bytes);
    const GwWire = struct { gateway_port: u16 = 0 };
    var parsed = std.json.parseFromSlice(GwWire, a, bytes, .{ .ignore_unknown_fields = true }) catch return 0;
    defer parsed.deinit();
    return parsed.value.gateway_port;
}

/// Reads the desktop Remote connection switch's own Tailscale note
/// (`desktop-tailscale-serve.json`). A legacy shared `tailscale-serve.json`
/// is ONLY adopted when it explicitly belongs to the switch (`owner ==
/// "desktop_switch"` or `requested == true`) or matches both a saved local port
/// and `desktop-gateway.json` in the same directory (upgrade from v0.1.140).
/// Standalone `verde-server service install --tailscale` notes are ignored.
fn readServeNoteFromDir(io: std.Io, a: std.mem.Allocator, dir_path: []const u8, saved_gateway_port: u16, out: *ServeNoteInfo) void {
    if (dir_path.len == 0) return;
    const EntryWire = struct { target: []const u8 = "" };
    const NoteWire = struct {
        target: []const u8 = "",
        verde_owned: bool = false,
        owner: ?[]const u8 = null,
        requested: bool = false,
        previous: ?EntryWire = null,
    };
    const desktop_path = std.fs.path.join(a, &.{ dir_path, "desktop-tailscale-serve.json" }) catch return;
    defer a.free(desktop_path);
    if (std.Io.Dir.cwd().readFileAlloc(io, desktop_path, a, .limited(64 * 1024))) |bytes| {
        defer a.free(bytes);
        var parsed = std.json.parseFromSlice(NoteWire, a, bytes, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        if (parsed.value.verde_owned or parsed.value.requested or
            (parsed.value.owner != null and std.mem.eql(u8, parsed.value.owner.?, "desktop_switch")))
        {
            out.has_note = true;
        }
        // Only record ports as switch-owned when the note actually asserts
        // ownership or an asked-for entry so `pkexec` never modifies an unowned entry.
        if (parsed.value.verde_owned or parsed.value.requested) {
            if (parseLoopbackTargetPort(parsed.value.target)) |p| out.addPort(p);
            if (parsed.value.previous) |prev| {
                if (parseLoopbackTargetPort(prev.target)) |p| out.addPort(p);
            }
        }
        return;
    } else |_| {}

    const legacy_path = std.fs.path.join(a, &.{ dir_path, "tailscale-serve.json" }) catch return;
    defer a.free(legacy_path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, legacy_path, a, .limited(64 * 1024)) catch return;
    defer a.free(bytes);
    var parsed = std.json.parseFromSlice(NoteWire, a, bytes, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    const owner_is_switch = parsed.value.owner != null and std.mem.eql(u8, parsed.value.owner.?, "desktop_switch");
    const target_port = parseLoopbackTargetPort(parsed.value.target);
    const gw_port = if (saved_gateway_port != 0) readDesktopGatewayPortFromDir(io, a, dir_path) else 0;
    const legacy_matches_switch = saved_gateway_port != 0 and gw_port == saved_gateway_port and
        target_port != null and target_port.? == saved_gateway_port;
    if (!owner_is_switch and !parsed.value.requested and !legacy_matches_switch) return;
    if (parsed.value.verde_owned or parsed.value.requested or owner_is_switch) out.has_note = true;
    if (target_port) |p| out.addPort(p);
    if (parsed.value.previous) |prev| {
        if (parseLoopbackTargetPort(prev.target)) |p| out.addPort(p);
    }
}

fn readServeNote(io: std.Io, a: std.mem.Allocator, pref_path: []const u8, state_dir: []const u8, saved_gateway_port: u16) ServeNoteInfo {
    var info: ServeNoteInfo = .{};
    readServeNoteFromDir(io, a, state_dir, saved_gateway_port, &info);
    if (!std.mem.eql(u8, pref_path, state_dir)) {
        readServeNoteFromDir(io, a, pref_path, saved_gateway_port, &info);
    }
    return info;
}

/// True only when disk records Off with no pending teardown, no saved/copied
/// local port, and no switch-owned Tailscale note.
fn isDiskCleanlyOff(io: std.Io, a: std.mem.Allocator, pref_path: []const u8, disk: Saved) bool {
    if (disk.enabled or disk.teardown_pending) return false;
    if (disk.gateway_port != 0 or disk.prior_gateway_port != 0 or disk.copied_command_port != 0) return false;
    const note = readServeNote(io, a, pref_path, disk.state_dir.slice(), disk.gateway_port);
    return !note.has_note;
}

fn portInOwnedList(port: u16, ports: []const u16) bool {
    for (ports) |p| if (p == port) return true;
    return false;
}

fn isServeWebPortOpen(obj: std.json.ObjectMap, root: std.json.ObjectMap, port: []const u8) bool {
    for ([_]std.json.ObjectMap{ obj, root }) |scope| {
        const tcp = scope.get("TCP") orelse continue;
        if (tcp != .object) continue;
        const entry = tcp.object.get(port) orelse continue;
        if (entry == .object and entry.object.count() > 0) return true;
    }
    return false;
}

fn serveObjectTargetsAnyOwnedPort(obj: std.json.ObjectMap, root: std.json.ObjectMap, ports: []const u16) bool {
    if (obj.get("TCP")) |tcp_val| {
        if (tcp_val == .object) {
            var it = tcp_val.object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != .object) continue;
                if (entry.value_ptr.object.get("TCPForward")) |fwd| {
                    if (fwd == .string) {
                        const target = fwd.string;
                        if (parseLoopbackTargetPort(target)) |p| {
                            if (portInOwnedList(p, ports)) return true;
                        } else if (std.mem.lastIndexOfScalar(u8, target, ':')) |colon| {
                            const host = target[0..colon];
                            if (std.mem.eql(u8, host, "127.0.0.1") or std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "[::1]")) {
                                if (std.fmt.parseInt(u16, target[colon + 1 ..], 10)) |p| {
                                    if (portInOwnedList(p, ports)) return true;
                                } else |_| {}
                            }
                        }
                    }
                }
            }
        }
    }
    if (obj.get("Web")) |web_val| {
        if (web_val == .object) {
            var it = web_val.object.iterator();
            while (it.next()) |entry| {
                const port = authorityPort(entry.key_ptr.*) orelse continue;
                if (!isServeWebPortOpen(obj, root, port)) continue;
                if (entry.value_ptr.* != .object) continue;
                const handlers = entry.value_ptr.object.get("Handlers") orelse continue;
                if (handlers != .object) continue;
                var hit = handlers.object.iterator();
                while (hit.next()) |h| {
                    if (h.value_ptr.* != .object) continue;
                    if (h.value_ptr.object.get("Proxy")) |proxy| {
                        if (proxy == .string) {
                            if (parseLoopbackTargetPort(proxy.string)) |p| {
                                if (portInOwnedList(p, ports)) return true;
                            }
                        }
                    }
                }
            }
        }
    }
    return false;
}

fn serveConfigTargetsAnyOwnedPort(a: std.mem.Allocator, body: []const u8, ports: []const u16) !bool {
    if (ports.len == 0) return false;
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
    defer parsed.deinit();
    if (parsed.value == .null) return false;
    if (parsed.value != .object) return error.InvalidServeConfig;
    const root = parsed.value.object;
    if (serveObjectTargetsAnyOwnedPort(root, root, ports)) return true;
    if (root.get("Foreground")) |fg| {
        if (fg == .object) {
            var it = fg.object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* == .object and serveObjectTargetsAnyOwnedPort(entry.value_ptr.object, root, ports)) {
                    return true;
                }
            }
        }
    }
    return false;
}

/// Checks whether a `tailscale debug localapi --v serve-config` response (or
/// raw serve-config JSON) enables Tailscale Funnel on `origin`'s authority.
pub fn isFunnelEnabledForOrigin(a: std.mem.Allocator, raw: []const u8, origin: []const u8, https_port: u16) bool {
    const uri = std.Uri.parse(origin) catch return false;
    if (!std.mem.eql(u8, uri.scheme, "https") or uri.host == null) return false;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = (uri.host orelse return false).toRaw(&host_buf) catch return false;
    if (host.len == 0) return false;
    const port = uri.port orelse https_port;
    const authority = std.fmt.allocPrint(a, "{s}:{d}", .{ host, port }) catch return false;
    defer a.free(authority);

    const body = extractHttpJsonBody(a, raw) orelse return false;
    defer a.free(body);
    if (body.len == 0 or body[0] != '{') return false;
    var parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const root = parsed.value.object;
    if (objectFunnelEnabled(root, authority)) return true;
    if (root.get("Foreground")) |fg| {
        if (fg == .object) {
            var it = fg.object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* == .object and objectFunnelEnabled(entry.value_ptr.object, authority)) {
                    return true;
                }
            }
        }
    }
    return false;
}

fn objectFunnelEnabled(obj: std.json.ObjectMap, authority: []const u8) bool {
    const allow = obj.get("AllowFunnel") orelse return false;
    if (allow != .object) return false;
    const entry = allow.object.get(authority) orelse return false;
    return entry == .bool and entry.bool;
}

fn spawnPolkit(_: ?*anyopaque, a: std.mem.Allocator, argv: []const []const u8) !RunOutput {
    return spawnCapturedWithTimeout(a, argv, 60_000);
}

pub const TrustedFileMeta = struct {
    is_file: bool = false,
    is_dir: bool = false,
    uid: u32 = 1,
    mode: u32 = 0,
};

const TRUSTED_LINUX_TAILSCALE_PATHS = [_][]const u8{
    "/usr/bin/tailscale",
    "/usr/sbin/tailscale",
    "/bin/tailscale",
    "/sbin/tailscale",
    "/usr/local/bin/tailscale",
    "/usr/local/sbin/tailscale",
};

fn isRootOnlyWritableDir(meta: TrustedFileMeta) bool {
    return meta.is_dir and meta.uid == 0 and (meta.mode & 0o022) == 0;
}

fn isRootOnlyExecutableFile(meta: TrustedFileMeta) bool {
    return meta.is_file and meta.uid == 0 and (meta.mode & 0o022) == 0 and (meta.mode & 0o111) != 0;
}

fn verifyParentDirsRootOnly(
    path: []const u8,
    stat_fn: *const fn (?*anyopaque, []const u8) ?TrustedFileMeta,
    ctx: ?*anyopaque,
) bool {
    var cur = std.fs.path.dirname(path) orelse return false;
    while (cur.len > 0) {
        const meta = stat_fn(ctx, cur) orelse return false;
        if (!isRootOnlyWritableDir(meta)) return false;
        if (std.mem.eql(u8, cur, "/")) return true;
        cur = std.fs.path.dirname(cur) orelse return false;
    }
    return false;
}

/// Resolves a `tailscale` binary eligible for elevation via `pkexec`: ONLY
/// from fixed system directories (never `PATH`), resolving symlinks, and
/// requiring both the canonical file and every parent directory along the
/// candidate and canonical paths to be owned by root (`uid == 0`) and writable
/// only by root (`(mode & 0o022) == 0`).
pub fn resolveTrustedSystemTailscaleForLinux(
    a: std.mem.Allocator,
    realpath_fn: *const fn (?*anyopaque, std.mem.Allocator, []const u8) ?[]u8,
    stat_fn: *const fn (?*anyopaque, []const u8) ?TrustedFileMeta,
    ctx: ?*anyopaque,
) ?[]u8 {
    for (TRUSTED_LINUX_TAILSCALE_PATHS) |candidate| {
        if (!verifyParentDirsRootOnly(candidate, stat_fn, ctx)) continue;
        const canonical = realpath_fn(ctx, a, candidate) orelse continue;
        if (canonical.len == 0 or canonical[0] != '/') {
            a.free(canonical);
            continue;
        }
        const file_meta = stat_fn(ctx, canonical) orelse {
            a.free(canonical);
            continue;
        };
        if (!isRootOnlyExecutableFile(file_meta) or !verifyParentDirsRootOnly(canonical, stat_fn, ctx)) {
            a.free(canonical);
            continue;
        }
        return canonical;
    }
    return null;
}

fn osRealpath(_: ?*anyopaque, a: std.mem.Allocator, path: []const u8) ?[]u8 {
    if (builtin.os.tag != .linux or !builtin.link_libc) return null;
    var in_buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&in_buf, "{s}", .{path}, 0) catch return null;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const resolved = std.c.realpath(path_z.ptr, &buf) orelse return null;
    return a.dupe(u8, std.mem.span(resolved)) catch null;
}

fn osStatMeta(_: ?*anyopaque, path: []const u8) ?TrustedFileMeta {
    if (builtin.os.tag != .linux) return null;
    const linux = std.os.linux;
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_z = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return null;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, path_z, 0, .{ .TYPE = true, .MODE = true, .UID = true }, &st)) != .SUCCESS) {
        return null;
    }
    if (!st.mask.TYPE or !st.mask.MODE or !st.mask.UID) return null;
    const fmt = st.mode & linux.S.IFMT;
    return .{
        .is_file = fmt == linux.S.IFREG,
        .is_dir = fmt == linux.S.IFDIR,
        .uid = st.uid,
        .mode = st.mode,
    };
}

fn resolveTrustedSystemTailscale(a: std.mem.Allocator) ?[]u8 {
    if (builtin.os.tag != .linux) return null;
    return resolveTrustedSystemTailscaleForLinux(a, osRealpath, osStatMeta, null);
}

fn isNetworkOfflineError(err: anyerror) bool {
    return err == error.NetworkUnreachable or
        err == error.HostUnreachable or
        err == error.TemporaryNameServerFailure or
        err == error.NameServerFailure or
        err == error.UnknownHostName;
}

fn reasonFromError(err: anyerror) Reason {
    if (err == error.CommandTimedOut) return .service_not_starting;
    if (isNetworkOfflineError(err)) return .no_internet;
    return .failed;
}

pub const AdminPreflight = enum {
    safe,
    already_matches,
    already_gone,
    renamed_close_needed,
    occupied_by_other,
    transport_unavailable,
};

fn jsonObjectHasNonDefaultOtherFields(obj: std.json.ObjectMap, allowed_key: []const u8) bool {
    var it = obj.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, allowed_key)) continue;
        switch (entry.value_ptr.*) {
            .null => {},
            .bool => |b| if (b) return true,
            .string => |s| if (s.len > 0) return true,
            .array => |arr| if (arr.items.len > 0) return true,
            .object => |sub| if (sub.count() > 0) return true,
            .integer => |n| if (n != 0) return true,
            .float => |f| if (f != 0.0) return true,
            .number_string => |s| if (!std.mem.eql(u8, s, "0")) return true,
        }
    }
    return false;
}

fn handlerMatchesExactTarget(handler: std.json.Value, target: []const u8) bool {
    if (handler != .object) return false;
    const proxy = handler.object.get("Proxy") orelse return false;
    if (proxy != .string or !std.mem.eql(u8, proxy.string, target)) return false;
    return !jsonObjectHasNonDefaultOtherFields(handler.object, "Proxy");
}

fn authorityPort(authority: []const u8) ?[]const u8 {
    const sep = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return null;
    const p = authority[sep + 1 ..];
    return if (p.len > 0) p else null;
}

fn handlerMatchesAnyOwnedPort(handler: std.json.Value, owned_ports: []const u16) bool {
    if (handler != .object) return false;
    const proxy = handler.object.get("Proxy") orelse return false;
    if (proxy != .string) return false;
    if (jsonObjectHasNonDefaultOtherFields(handler.object, "Proxy")) return false;
    const port = parseLoopbackTargetPort(proxy.string) orelse return false;
    for (owned_ports) |owned| if (owned == port) return true;
    return false;
}

fn rootFunnelOnAuthority(root: std.json.ObjectMap, authority: []const u8) bool {
    if (objectFunnelEnabled(root, authority)) return true;
    if (root.get("Foreground")) |fg| {
        if (fg == .object) {
            var it = fg.object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* == .object and objectFunnelEnabled(entry.value_ptr.object, authority)) {
                    return true;
                }
            }
        }
    }
    return false;
}

/// Checks live `tailscale status --json` and `serve-config` right before
/// running an elevated `tailscale serve` command so Verde NEVER overwrites or
/// deletes another app's entry or Funnel setting on `https_port`.
pub fn classifyAdminServePreflight(
    a: std.mem.Allocator,
    status_stdout: []const u8,
    serve_raw: []const u8,
    https_port: u16,
    gateway_port: u16,
    removing: bool,
) AdminPreflight {
    return classifyAdminServePreflightWithOwned(a, status_stdout, serve_raw, https_port, gateway_port, &.{}, removing);
}

pub fn classifyAdminServePreflightWithOwned(
    a: std.mem.Allocator,
    status_stdout: []const u8,
    serve_raw: []const u8,
    https_port: u16,
    gateway_port: u16,
    owned_old_ports: []const u16,
    removing: bool,
) AdminPreflight {
    const StatusWire = struct {
        Self: ?struct { DNSName: []const u8 = "" } = null,
    };
    var status_parsed = std.json.parseFromSlice(StatusWire, a, status_stdout, .{ .ignore_unknown_fields = true }) catch
        return .transport_unavailable;
    defer status_parsed.deinit();
    const self_node = status_parsed.value.Self orelse return .transport_unavailable;
    const dns = std.mem.trimEnd(u8, self_node.DNSName, ".");
    if (dns.len == 0) return .transport_unavailable;

    const body = extractHttpJsonBody(a, serve_raw) orelse return .transport_unavailable;
    defer a.free(body);

    var parsed = std.json.parseFromSlice(std.json.Value, a, body, .{}) catch return .transport_unavailable;
    defer parsed.deinit();

    var port_buf: [8]u8 = undefined;
    const port_str = std.fmt.bufPrint(&port_buf, "{d}", .{https_port}) catch return .transport_unavailable;
    const authority = std.fmt.allocPrint(a, "{s}:{d}", .{ dns, https_port }) catch return .transport_unavailable;
    defer a.free(authority);
    const target = std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{gateway_port}) catch return .transport_unavailable;
    defer a.free(target);

    if (parsed.value == .null) return if (removing) .already_gone else .safe;
    if (parsed.value != .object) return .occupied_by_other;
    const root = parsed.value.object;
    if (root.count() == 0) return if (removing) .already_gone else .safe;

    // Check Foreground collisions on this port/authority.
    if (root.get("Foreground")) |fg| {
        if (fg == .object) {
            var it = fg.object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != .object) return .occupied_by_other;
                if (entry.value_ptr.object.get("TCP")) |fg_tcp| {
                    if (fg_tcp == .object and fg_tcp.object.get(port_str) != null) return .occupied_by_other;
                }
                if (entry.value_ptr.object.get("Web")) |fg_web| {
                    if (fg_web == .object and fg_web.object.get(authority) != null) return .occupied_by_other;
                }
            }
        }
    }

    const tcp_entry: ?std.json.Value = if (root.get("TCP")) |v| (if (v == .object) v.object.get(port_str) else return .occupied_by_other) else null;
    const tcp_open_https = blk: {
        const entry = tcp_entry orelse break :blk false;
        if (entry != .object) break :blk false;
        const h = entry.object.get("HTTPS") orelse break :blk false;
        break :blk h == .bool and h.bool and !jsonObjectHasNonDefaultOtherFields(entry.object, "HTTPS");
    };
    const web_obj: ?std.json.ObjectMap = if (root.get("Web")) |v| (if (v == .object) v.object else return .occupied_by_other) else null;
    const current_listener: ?std.json.Value = if (web_obj) |web| web.get(authority) else null;

    if (!removing) {
        // Any Funnel setting on this address and port counts as occupied when
        // adding so Verde picks another port instead of altering another app's Funnel.
        if (rootFunnelOnAuthority(root, authority)) return .occupied_by_other;
        if (tcp_entry != null and !tcp_open_https) return .occupied_by_other;
        if (current_listener) |listener| {
            if (listener != .object) return .occupied_by_other;
            if (jsonObjectHasNonDefaultOtherFields(listener.object, "Handlers")) return .occupied_by_other;
            const handlers_val = listener.object.get("Handlers") orelse return .safe;
            if (handlers_val != .object) return .occupied_by_other;
            const handlers = handlers_val.object;
            if (handlers.count() == 0) return .safe;
            // Any other path (e.g. `/notes`) on this address and port counts
            // as occupied so Verde picks another port, matching the server rule.
            if (handlers.count() != 1) return .occupied_by_other;
            const root_h = handlers.get("/") orelse return .occupied_by_other;
            if (handlerMatchesExactTarget(root_h, target)) return .already_matches;
            // Recognise Verde's own old local port from the note (e.g. 6783 -> 6784).
            if (handlerMatchesAnyOwnedPort(root_h, owned_old_ports)) return .safe;
            return .occupied_by_other;
        }
        return .safe;
    }

    // Removing:
    if (current_listener) |listener| {
        if (listener != .object) return .occupied_by_other;
        if (jsonObjectHasNonDefaultOtherFields(listener.object, "Handlers")) return .occupied_by_other;
        const handlers_val = listener.object.get("Handlers") orelse return .already_gone;
        if (handlers_val != .object) return .occupied_by_other;
        if (handlers_val.object.get("/")) |root_h| {
            if (handlerMatchesExactTarget(root_h, target) or handlerMatchesAnyOwnedPort(root_h, owned_old_ports)) {
                return .safe;
            }
            return .occupied_by_other;
        }
    }
    if (!tcp_open_https) return .already_gone;
    // Current hostname has no `/` handler, yet TCP[port] is open: check whether
    // ONLY our own renamed old hostname sits on this port (zero other apps).
    var saw_our_old = false;
    if (web_obj) |web| {
        var it = web.iterator();
        while (it.next()) |entry| {
            const p = authorityPort(entry.key_ptr.*) orelse continue;
            if (!std.mem.eql(u8, p, port_str)) continue;
            if (entry.value_ptr.* != .object) return .occupied_by_other;
            const handlers_val = entry.value_ptr.object.get("Handlers") orelse return .occupied_by_other;
            if (handlers_val != .object) return .occupied_by_other;
            if (handlers_val.object.count() != 1) return .occupied_by_other;
            const h = handlers_val.object.get("/") orelse return .occupied_by_other;
            if (handlerMatchesExactTarget(h, target) or handlerMatchesAnyOwnedPort(h, owned_old_ports)) {
                saw_our_old = true;
            } else {
                return .occupied_by_other;
            }
        }
    }
    return if (saw_our_old) .renamed_close_needed else .already_gone;
}

pub fn uninstallArgv(a: std.mem.Allocator, server_path: []const u8, pref_path: []const u8, gateway_port: u16) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(a);
    try list.appendSlice(a, &.{ server_path, "service", "uninstall", "--desktop", "--data-dir", pref_path });
    if (gateway_port != 0 and gateway_port != 7420) {
        const gw = try std.fmt.allocPrint(a, "{d}", .{gateway_port});
        try list.appendSlice(a, &.{ "--gateway-port", gw });
    }
    try list.append(a, "--json");
    return list.toOwnedSlice(a);
}

/// Remote connection always serves the desktop's own data dir (its prefs dir),
/// so paired devices see these chats. Passes a remembered local gateway port
/// when set so port auto-selection stays stable across restarts and toggles.
pub fn serveArgv(a: std.mem.Allocator, server_path: []const u8, pref_path: []const u8, https_port: u16, gateway_port: u16) ![]const []const u8 {
    return serveArgvWithOwnership(a, server_path, pref_path, https_port, gateway_port, false);
}

pub fn serveArgvWithOwnership(
    a: std.mem.Allocator,
    server_path: []const u8,
    pref_path: []const u8,
    https_port: u16,
    gateway_port: u16,
    tailscale_owned: bool,
) ![]const []const u8 {
    const port = try std.fmt.allocPrint(a, "{d}", .{https_port});
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(a);
    try list.appendSlice(a, &.{ server_path, "serve", "--tailscale", "--desktop", "--data-dir", pref_path, "--tailscale-https-port", port });
    if (gateway_port != 0 and gateway_port != 7420) {
        const gw = try std.fmt.allocPrint(a, "{d}", .{gateway_port});
        try list.appendSlice(a, &.{ "--gateway-port", gw });
    }
    if (tailscale_owned) try list.append(a, "--tailscale-owned");
    try list.append(a, "--json");
    return list.toOwnedSlice(a);
}

const AppRelease = struct {
    release: Release,
    server_path: []const u8,
    server_present: bool,
};

fn appRelease(io: std.Io, a: std.mem.Allocator) !AppRelease {
    const exe_dir = try std.process.executableDirPathAlloc(io, a);
    const root = std.fs.path.dirname(exe_dir) orelse exe_dir;
    const server_path = try std.fs.path.join(a, &.{ exe_dir, SERVER_NAME });
    const present = if (std.Io.Dir.cwd().statFile(io, server_path, .{})) |stat| stat.kind == .file else |_| false;
    return .{ .release = .{ .version = build_options.version, .root = root }, .server_path = server_path, .server_present = present };
}

fn gatewayListening(io: std.Io, port: u16) bool {
    var address = std.Io.net.IpAddress.parseLiteral("127.0.0.1") catch return true;
    address.setPort(port);
    const stream = address.connect(io, .{ .mode = .stream, .timeout = .none }) catch return false;
    stream.close(io);
    return true;
}

fn loadSavedOptional(io: std.Io, a: std.mem.Allocator, pref_path: []const u8) ?Saved {
    if (pref_path.len == 0) return null;
    const path = std.fs.path.join(a, &.{ pref_path, PREF_FILE }) catch return null;
    defer a.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(MAX_FILE_BYTES)) catch return null;
    defer a.free(bytes);
    return parseSaved(a, bytes) catch null;
}

fn loadSaved(io: std.Io, a: std.mem.Allocator, pref_path: []const u8) Saved {
    return loadSavedOptional(io, a, pref_path) orelse .{};
}

fn saveSaved(io: std.Io, a: std.mem.Allocator, pref_path: []const u8, saved: *const Saved) !void {
    const encoded = try encodeSaved(a, saved);
    defer a.free(encoded);
    var dir = try std.Io.Dir.cwd().openDir(io, pref_path, .{});
    defer dir.close(io);
    var atomic = try dir.createFileAtomic(io, PREF_FILE, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, encoded);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

// ---- tests ------------------------------------------------------------------

const TEST_RUNTIME_ID = "0123456789abcdef0123456789abcdef";
const OTHER_RUNTIME_ID = "fedcba9876543210fedcba9876543210";

fn validMetadataJson(origin: []const u8, runtime_id: []const u8, a: std.mem.Allocator) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\{{"access_protocol_version":1,"runtime_id":"{s}","instance_id":"00112233445566778899aabbccddeeff","https_url":"{s}","wss_url":"wss://{s}/ws","capabilities":["access.pair.v1"]}}
    , .{ runtime_id, origin, origin["https://".len..] });
}

test "serve JSON maps every distinct reason to plain language and one action" {
    const cases = [_]struct { json: []const u8, reason: Reason, action: Action }{
        .{ .json = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_missing\",\"error\":\"TailscaleCliMissing\",\"message\":\"m\"}", .reason = .transport_missing, .action = .install_transport },
        .{ .json = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_not_running\",\"error\":\"TailscaleNotRunning\",\"message\":\"m\"}", .reason = .transport_stopped, .action = .start_transport },
        .{ .json = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_not_logged_in\",\"error\":\"TailscaleNotLoggedIn\",\"message\":\"m\"}", .reason = .transport_signed_out, .action = .sign_in_transport },
        .{ .json = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_https_disabled\",\"error\":\"TailscaleHttpsDisabled\",\"message\":\"m\"}", .reason = .https_disabled, .action = .enable_https },
        .{ .json = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_permission_denied\",\"error\":\"TailscalePermissionDenied\",\"message\":\"m\"}", .reason = .transport_permission_denied, .action = .grant_transport_permission },
        .{ .json = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_funnel_enabled\",\"error\":\"TailscaleFunnelEnabled\",\"message\":\"m\"}", .reason = .exposed_to_internet, .action = .turn_off },
        .{ .json = "{\"schema_version\":1,\"ok\":false,\"code\":\"public_endpoint_unreachable\",\"error\":\"PublicGatewayStartupTimedOut\",\"message\":\"m\"}", .reason = .endpoint_unreachable, .action = .repair },
        .{ .json = "{\"schema_version\":1,\"ok\":false,\"code\":\"no_internet\",\"error\":\"NoInternet\",\"message\":\"m\"}", .reason = .no_internet, .action = .retry },
        .{ .json = "{\"schema_version\":1,\"ok\":false,\"code\":\"gateway_failed\",\"error\":\"SystemctlFailed\",\"message\":\"m\"}", .reason = .service_not_starting, .action = .retry },
        .{ .json = "{\"schema_version\":1,\"ok\":false,\"code\":\"gateway_timeout\",\"error\":\"GatewayStartupTimedOut\",\"message\":\"m\"}", .reason = .service_not_starting, .action = .retry },
        .{ .json = "{\"schema_version\":1,\"ok\":false,\"code\":\"unsupported_platform\",\"error\":\"UnsupportedPlatform\",\"message\":\"m\"}", .reason = .unsupported_os, .action = .none },
    };
    const forbidden = [_][]const u8{ "CLI", "PATH", "runtime", "MCP", "gateway", "host" };
    for (cases) |case| {
        const outcome = parseOutput(std.testing.allocator, case.json, "verde-server: ignored", false);
        try std.testing.expectEqual(OutcomeKind.blocked, outcome.kind);
        try std.testing.expectEqual(case.reason, outcome.reason);
        try std.testing.expectEqual(case.action, reasonAction(outcome.reason));
        const text = reasonSummary(.tailscale, outcome.reason);
        for (forbidden) |word| try std.testing.expect(std.ascii.findIgnoreCase(text, word) == null);
    }
    // Check all remaining reasons have plain-language summaries too.
    for (std.enums.values(Reason)) |r| {
        const text = reasonSummary(.tailscale, r);
        for (forbidden) |word| try std.testing.expect(std.ascii.findIgnoreCase(text, word) == null);
    }
}

test "HTTPS disabled copy matches Tailscale's exact setting name and all-ports-taken falls back to retry" {
    try std.testing.expectEqualStrings(
        "Tailscale needs one setting: turn on HTTPS Certificates.",
        reasonSummary(.tailscale, .https_disabled),
    );
    try std.testing.expectEqualStrings(
        "Open Tailscale settings",
        actionLabel(.tailscale, .https_disabled).?,
    );

    const collision =
        \\{"schema_version":1,"ok":false,"code":"tailscale_serve_collision","state":"collision","endpoint":"https://box.ts.net:443","requested_target":"http://127.0.0.1:6783","current_target":"http://127.0.0.1:3000","handler_count":1,"https_port":443,"safe_to_configure":false,"suggested_https_port":8443,"recovery_choices":["choose_alternate_https_port"]}
    ;
    const outcome = parseOutput(std.testing.allocator, collision, "", false);
    try std.testing.expectEqual(Reason.address_in_use, outcome.reason);
    try std.testing.expectEqual(Action.retry, reasonAction(outcome.reason));
    try std.testing.expectEqualStrings("Try again", actionLabel(.tailscale, outcome.reason).?);
}

test "public metadata check requires matching origin and this computer's runtime ID" {
    const origin = "https://box.tail1.ts.net";
    const good = try validMetadataJson(origin, TEST_RUNTIME_ID, std.testing.allocator);
    defer std.testing.allocator.free(good);
    try std.testing.expect(runtimeMetadataMatches(std.testing.allocator, good, origin, TEST_RUNTIME_ID));
    try std.testing.expect(!runtimeMetadataMatches(std.testing.allocator, good, origin, OTHER_RUNTIME_ID));
    try std.testing.expect(!runtimeMetadataMatches(std.testing.allocator, good, "https://other.tail1.ts.net", TEST_RUNTIME_ID));
}

test "Tailscale status diagnosis separates stopped, signed out, offline, and HTTPS disabled" {
    try std.testing.expectEqual(Reason.transport_stopped, classifyTailscaleStatus(std.testing.allocator, "{\"BackendState\":\"Stopped\"}").?.reason);
    const signed_out = classifyTailscaleStatus(std.testing.allocator, "{\"BackendState\":\"NeedsLogin\",\"AuthURL\":\"https://login.tailscale.com/a/abc123\"}").?;
    try std.testing.expectEqual(Reason.transport_signed_out, signed_out.reason);
    try std.testing.expectEqualStrings("https://login.tailscale.com/a/abc123", signed_out.auth_url.slice());
    try std.testing.expectEqual(Reason.no_internet, classifyTailscaleStatus(std.testing.allocator, "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":false},\"CertDomains\":[\"box.ts.net\"]}").?.reason);
    try std.testing.expectEqual(Reason.https_disabled, classifyTailscaleStatus(std.testing.allocator, "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true}}").?.reason);
    try std.testing.expect(classifyTailscaleStatus(std.testing.allocator, "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}") == null);
}

test "two missed checks are required for Not working and switch stays on" {
    var saved: Saved = .{ .enabled = true, .https_port = 443 };
    saved.origin.set("https://box.ts.net");
    var state: State = .{ .saved = saved, .desired_enabled = true, .status = .ready };

    // First miss: Checking…, NOT Not working, origin withheld while checking.
    state.apply(.check, saved, Outcome.checkedFailed(.transport_stopped, "refused"), false, 10_000);
    try std.testing.expect(state.switchOn());
    try std.testing.expectEqual(Status.checking, state.status);
    try std.testing.expect(state.reason == null);
    try std.testing.expect(state.origin() == null);

    // Second miss in a row: Not working with exact reason, switch STILL on.
    state.apply(.check, saved, Outcome.checkedFailed(.transport_stopped, "refused"), false, 12_000);
    try std.testing.expect(state.switchOn());
    try std.testing.expectEqual(Status.not_working, state.status);
    try std.testing.expectEqual(Reason.transport_stopped, state.reason.?);
    try std.testing.expect(state.origin() == null);

    // Recovery resets miss counter and restores Ready + origin.
    state.apply(.check, saved, .{ .kind = .checked_ok }, false, 72_000);
    try std.testing.expect(state.switchOn());
    try std.testing.expectEqual(Status.ready, state.status);
    try std.testing.expect(state.reason == null);
    try std.testing.expectEqual(@as(u8, 0), state.consecutive_misses);
    try std.testing.expectEqualStrings("https://box.ts.net", state.origin().?);
}

const FakeServer = struct {
    stdout: []const u8,
    term: std.process.Child.Term = .{ .exited = 0 },
    calls: usize = 0,
    last_argv: [14][]const u8 = undefined,
    last_len: usize = 0,

    fn run(context: ?*anyopaque, _: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
        const self: *FakeServer = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        self.last_len = @min(argv.len, self.last_argv.len);
        @memcpy(self.last_argv[0..self.last_len], argv[0..self.last_len]);
        return .{ .stdout = self.stdout, .stderr = "", .term = self.term };
    }

    fn appWith(comptime version: []const u8) Job.AppReleaseFn {
        return struct {
            fn release(_: std.Io, _: std.mem.Allocator) anyerror!AppRelease {
                return .{ .release = .{ .version = version, .root = "/opt/verde" }, .server_path = "/opt/verde/bin/verde-server", .server_present = true };
            }
        }.release;
    }
};

const FakeProbe = struct {
    runtime_id: []const u8 = TEST_RUNTIME_ID,
    response_runtime_id: []const u8 = TEST_RUNTIME_ID,
    response_origin: []const u8 = "https://box.ts.net:8443",
    fail_https: ?anyerror = null,
    tailscale_status_stdout: []const u8 = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}",
    tailscale_status_ok: bool = true,
    gateway_listening: bool = true,
    https_calls: usize = 0,

    fn hooks(self: *FakeProbe) ProbeHooks {
        return .{
            .context = self,
            .local_runtime_id_fn = localRuntimeId,
            .https_get_fn = httpsGet,
            .gateway_probe_fn = if (self.gateway_listening) gatewayUp else gatewayDown,
            .status_runner = .{ .context = self, .run_fn = statusRun },
        };
    }

    fn gatewayDown(_: std.Io, _: u16) bool {
        return false;
    }

    fn localRuntimeId(ctx: ?*anyopaque, a: std.mem.Allocator, _: []const u8) anyerror![]const u8 {
        const self: *FakeProbe = @ptrCast(@alignCast(ctx.?));
        return a.dupe(u8, self.runtime_id);
    }

    fn httpsGet(ctx: ?*anyopaque, a: std.mem.Allocator, _: []const u8, _: i64) anyerror!HttpsResponse {
        const self: *FakeProbe = @ptrCast(@alignCast(ctx.?));
        self.https_calls += 1;
        if (self.fail_https) |err| return err;
        return .{ .status = .ok, .body = try validMetadataJson(self.response_origin, self.response_runtime_id, a) };
    }

    fn gatewayUp(_: std.Io, _: u16) bool {
        return true;
    }

    fn statusRun(ctx: ?*anyopaque, _: std.mem.Allocator, _: []const []const u8) anyerror!RunOutput {
        const self: *FakeProbe = @ptrCast(@alignCast(ctx.?));
        return .{
            .stdout = self.tailscale_status_stdout,
            .stderr = "",
            .term = .{ .exited = if (self.tailscale_status_ok) 0 else 1 },
        };
    }
};

fn writeFixture(dir: std.Io.Dir, name: []const u8, data: []const u8) !void {
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
}

test "startup verifies public endpoint even when local loopback gateway is listening" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const prefs = try std.fmt.allocPrint(std.testing.allocator, "{{\"schema_version\":1,\"enabled\":true,\"https_port\":8443,\"origin\":\"https://box.ts.net:8443\",\"data_dir\":\"/d\",\"state_dir\":\"{s}\",\"gateway_port\":6783}}", .{root});
    defer std.testing.allocator.free(prefs);
    try writeFixture(tmp.dir, PREF_FILE, prefs);
    try writeFixture(tmp.dir, GATEWAY_STATE_FILE, "{\"schema_version\":1,\"active_version\":\"1.0.0\",\"active_root\":\"/opt/verde\"}");

    // Tailscale stopped after restart, even though local gateway port 6783 is up!
    var fake_server: FakeServer = .{ .stdout = "" };
    var fake_probe: FakeProbe = .{
        .fail_https = error.ConnectionRefused,
        .tailscale_status_stdout = "{\"BackendState\":\"Stopped\"}",
    };
    var job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .startup,
        .pref_path = root,
        .https_port = DEFAULT_HTTPS_PORT,
        .runner = .{ .context = &fake_server, .run_fn = FakeServer.run },
        .probe_hooks = fake_probe.hooks(),
        .result_saved = .{},
    };
    defer job.arena.deinit();
    try job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), fake_server.calls);
    try std.testing.expectEqual(@as(usize, 1), fake_probe.https_calls);
    try std.testing.expectEqual(OutcomeKind.checked_failed, job.outcome.?.kind);
    try std.testing.expectEqual(Reason.transport_stopped, job.outcome.?.reason);

    // State must NOT become Ready on startup when the public check failed.
    var state: State = .{};
    state.apply(.startup, job.result_saved, job.outcome, false, 1_000);
    try std.testing.expect(state.switchOn());
    try std.testing.expectEqual(Status.checking, state.status);
    try std.testing.expect(state.origin() == null);
    // Second consecutive check fails -> Not working with switch still ON.
    state.apply(.check, job.result_saved, job.outcome, false, 3_000);
    try std.testing.expect(state.switchOn());
    try std.testing.expectEqual(Status.not_working, state.status);
    try std.testing.expectEqual(Reason.transport_stopped, state.reason.?);
}

test "a check that times out (hangs) fails cleanly instead of claiming Ready" {
    if (!supported) return error.SkipZigTest;
    var saved: Saved = .{ .enabled = true, .https_port = 443, .gateway_port = 6783 };
    saved.origin.set("https://box.ts.net");
    var fake_probe: FakeProbe = .{
        .fail_https = error.RequestTimedOut,
        .response_origin = "https://box.ts.net",
    };
    var job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .check,
        .pref_path = "/tmp/unused",
        .https_port = 443,
        .runner = .{},
        .probe_hooks = fake_probe.hooks(),
        .result_saved = saved,
    };
    defer job.arena.deinit();
    try job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(OutcomeKind.checked_failed, job.outcome.?.kind);
    try std.testing.expectEqual(Reason.endpoint_unreachable, job.outcome.?.reason);
}

test "wake from sleep triggers an immediate check and never spawns two checks at once" {
    if (!supported) return error.SkipZigTest;
    const TestClock = struct {
        var sample: ClockSample = .{ .awake_ms = 1_000, .boot_ms = 1_000 };
        fn now() ClockSample {
            return sample;
        }
    };
    TestClock.sample = .{ .awake_ms = 1_000, .boot_ms = 1_000 };

    var saved: Saved = .{ .enabled = true, .https_port = 443 };
    saved.origin.set("https://box.ts.net");
    var fake_probe: FakeProbe = .{ .response_origin = "https://box.ts.net" };
    var state: State = .{
        .saved = saved,
        .desired_enabled = true,
        .status = .ready,
        .last_check_finished_awake_ms = 1_000,
        .clock_fn = TestClock.now,
        .probe_hooks = fake_probe.hooks(),
    };
    state.pref_path.set("/tmp/unused");
    defer state.deinit();

    // First poll initializes clock baseline.
    _ = state.poll();
    try std.testing.expect(state.pending == null);

    // Simulate 30 seconds of system sleep: boot clock (CLOCK_MONOTONIC_RAW on
    // macOS / CLOCK_BOOTTIME on Linux) jumped +30s while awake clock
    // (CLOCK_UPTIME_RAW / CLOCK_MONOTONIC) ticked +50ms.
    TestClock.sample = .{ .awake_ms = 1_050, .boot_ms = 31_050 };
    try std.testing.expect(state.poll());
    try std.testing.expect(state.pending != null);
    try std.testing.expectEqual(Kind.check, state.pending.?.kind);

    // Calling checkNow while a check is already running never spawns a second job.
    const first_job = state.pending.?;
    state.checkNow("/tmp/unused");
    try std.testing.expectEqual(first_job, state.pending.?);

    // Wait for worker completion and poll to join cleanly.
    while (!first_job.done.load(.acquire)) clock.sleepMillis(2);
    try std.testing.expect(state.poll());
    try std.testing.expect(state.pending == null);
    try std.testing.expectEqual(Status.ready, state.status);
    try std.testing.expectEqual(@as(u64, 1), state.verified_generation);
}

test "resolveTailscaleCliForOs finds PATH first and falls back to macOS Tailscale.app" {
    const FakeFs = struct {
        paths: []const []const u8,
        fn exists(ctx: ?*anyopaque, candidate: []const u8) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            for (self.paths) |p| if (std.mem.eql(u8, p, candidate)) return true;
            return false;
        }
    };

    var app_only: FakeFs = .{ .paths = &.{MACOS_TAILSCALE_APP_CLI} };
    const mac = (try resolveTailscaleCliForOs(.macos, std.testing.allocator, "/usr/bin:/bin", "/Users/alice", FakeFs.exists, &app_only)).?;
    defer std.testing.allocator.free(mac);
    try std.testing.expectEqualStrings(MACOS_TAILSCALE_APP_CLI, mac);

    var both: FakeFs = .{ .paths = &.{ "/opt/homebrew/bin/tailscale", MACOS_TAILSCALE_APP_CLI } };
    const cli = (try resolveTailscaleCliForOs(.macos, std.testing.allocator, "/usr/bin:/bin", "/Users/alice", FakeFs.exists, &both)).?;
    defer std.testing.allocator.free(cli);
    try std.testing.expectEqualStrings("/opt/homebrew/bin/tailscale", cli);

    try std.testing.expect((try resolveTailscaleCliForOs(.linux, std.testing.allocator, "/usr/bin:/bin", "/home/alice", FakeFs.exists, &app_only)) == null);
}

test "fix button runs bare tailscale up with zero flags and opens login URL without a terminal" {
    if (!supported) return error.SkipZigTest;
    const RecordingRunner = struct {
        status_stdout: []const u8,
        up_stdout: []const u8 = "",
        up_stderr: []const u8 = "",
        up_code: u8 = 0,
        up_calls: usize = 0,
        up_argc: usize = 0,

        fn run(ctx: ?*anyopaque, _: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (argv.len >= 2 and std.mem.eql(u8, argv[1], "status")) {
                return .{ .stdout = self.status_stdout, .stderr = "", .term = .{ .exited = 0 } };
            }
            if (argv.len >= 2 and std.mem.eql(u8, argv[1], "up")) {
                self.up_calls += 1;
                self.up_argc = argv.len;
                return .{ .stdout = self.up_stdout, .stderr = self.up_stderr, .term = .{ .exited = self.up_code } };
            }
            return error.UnexpectedCommand;
        }
    };

    // Case 1: Stopped -> needs login -> runs bare `tailscale up` (2 args, zero flags)
    // and queues the extracted login URL to open directly in the browser.
    var rec_login: RecordingRunner = .{
        .status_stdout = "{\"BackendState\":\"Stopped\"}",
        .up_stderr = "To authenticate, visit:\n\n\thttps://login.tailscale.com/a/0123456789\n",
        .up_code = 1,
    };
    var job_login: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .start_transport,
        .pref_path = "/tmp/unused",
        .https_port = 443,
        .runner = .{},
        .probe_hooks = .{ .status_runner = .{ .context = &rec_login, .run_fn = RecordingRunner.run } },
        .result_saved = .{},
    };
    defer job_login.arena.deinit();
    try job_login.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 1), rec_login.up_calls);
    try std.testing.expectEqual(@as(usize, 2), rec_login.up_argc); // strictly `tailscale up`, zero flags
    try std.testing.expectEqual(Reason.transport_signed_out, job_login.outcome.?.reason);
    try std.testing.expect(job_login.outcome.?.open_auth_url);
    try std.testing.expectEqualStrings("https://login.tailscale.com/a/0123456789", job_login.outcome.?.auth_url.slice());

    var state: State = .{};
    state.apply(.start_transport, .{}, job_login.outcome, false, 1_000);
    var url_buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("https://login.tailscale.com/a/0123456789", state.takePendingOpenUrl(&url_buf).?);
    try std.testing.expect(state.takePendingOpenUrl(&url_buf) == null);

    // Case 2: Already Running -> skips `tailscale up` completely.
    var rec_running: RecordingRunner = .{
        .status_stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}",
    };
    var fake_server: FakeServer = .{ .stdout = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_https_disabled\",\"message\":\"m\"}" };
    var job_running: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .start_transport,
        .pref_path = "/tmp/unused",
        .https_port = 443,
        .runner = .{ .context = &fake_server, .run_fn = FakeServer.run },
        .probe_hooks = .{ .status_runner = .{ .context = &rec_running, .run_fn = RecordingRunner.run } },
        .result_saved = .{},
    };
    defer job_running.arena.deinit();
    try job_running.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), rec_running.up_calls);
    try std.testing.expectEqual(@as(usize, 1), fake_server.calls);

    // Case 3: Background `.check` never calls `tailscale up` (only `status --json`).
    var rec_check: RecordingRunner = .{ .status_stdout = "{\"BackendState\":\"Stopped\"}" };
    var saved: Saved = .{ .enabled = true, .https_port = 443 };
    saved.origin.set("https://box.ts.net");
    var fake_probe: FakeProbe = .{ .fail_https = error.ConnectionRefused };
    var hooks = fake_probe.hooks();
    hooks.status_runner = .{ .context = &rec_check, .run_fn = RecordingRunner.run };
    var job_check: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .check,
        .pref_path = "/tmp/unused",
        .https_port = 443,
        .runner = .{},
        .probe_hooks = hooks,
        .result_saved = saved,
    };
    defer job_check.arena.deinit();
    try job_check.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), rec_check.up_calls);
}

test "serveArgv remembers the chosen gateway port and skips standalone default 7420" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const with_port = try serveArgv(arena.allocator(), "/opt/verde/bin/verde-server", "/home/u/.local/share/verde/Native", 443, 6784);
    try std.testing.expectEqualStrings("--gateway-port", with_port[8]);
    try std.testing.expectEqualStrings("6784", with_port[9]);
    try std.testing.expectEqualStrings("--json", with_port[10]);

    const without_port = try serveArgv(arena.allocator(), "/opt/verde/bin/verde-server", "/home/u/.local/share/verde/Native", 443, 0);
    try std.testing.expectEqual(@as(usize, 9), without_port.len);
    try std.testing.expectEqualStrings("--json", without_port[8]);
}

test "saved choice round-trips transport and rejects unsafe origins" {
    var saved: Saved = .{ .enabled = true, .transport = .tailscale, .https_port = 8443, .gateway_port = 6784 };
    saved.origin.set("https://box.ts.net:8443");
    saved.data_dir.set("/home/u/.local/share/verde/Native");
    const encoded = try encodeSaved(std.testing.allocator, &saved);
    defer std.testing.allocator.free(encoded);
    const loaded = try parseSaved(std.testing.allocator, encoded);
    try std.testing.expect(loaded.enabled);
    try std.testing.expectEqual(TransportKind.tailscale, loaded.transport);
    try std.testing.expectEqual(@as(u16, 8443), loaded.https_port);
    try std.testing.expectEqual(@as(u16, 6784), loaded.gateway_port);
    try std.testing.expectEqualStrings("https://box.ts.net:8443", loaded.origin.slice());
    try std.testing.expectError(error.InvalidRemoteAccessPrefs, parseSaved(std.testing.allocator, "{\"enabled\":true,\"origin\":\"https://box/#code=x\"}"));
}

test "all state transitions and pre-QR verification behave truthfully" {
    if (!supported) return error.SkipZigTest;
    var state: State = .{};
    defer state.deinit();
    try std.testing.expect(!state.switchOn());
    try std.testing.expectEqual(Status.off, state.status);
    try std.testing.expect(state.origin() == null);

    // Off -> Starting -> Ready
    var saved: Saved = .{ .enabled = true, .https_port = 443, .gateway_port = 6784 };
    saved.origin.set("https://box.ts.net");
    var ready_outcome: Outcome = .{ .kind = .ready, .https_port = 443, .gateway_port = 6784 };
    ready_outcome.origin.set("https://box.ts.net");
    state.desired_enabled = true;
    state.status = .starting;
    try std.testing.expect(state.switchOn());
    try std.testing.expect(state.origin() == null);
    state.apply(.enable, saved, ready_outcome, false, 1_000);
    try std.testing.expectEqual(Status.ready, state.status);
    try std.testing.expectEqualStrings("https://box.ts.net", state.origin().?);

    // Pre-QR verification withholds origin until fresh check succeeds.
    state.verifying_for_pair = true;
    state.status = .checking;
    try std.testing.expect(state.origin() == null);
    state.apply(.check, saved, .{ .kind = .checked_ok }, false, 2_000);
    try std.testing.expect(!state.verifying_for_pair);
    try std.testing.expectEqual(Status.ready, state.status);
    try std.testing.expectEqualStrings("https://box.ts.net", state.origin().?);

    // Turning off from Not working (even after a failed first setup) NEVER skips
    // uninstall: it shows "Turning off…" until uninstall confirms everything is gone.
    var unsaved: State = .{
        .desired_enabled = true,
        .status = .not_working,
        .reason = .transport_missing,
        .runner = .{ .context = null, .run_fn = struct {
            fn run(_: ?*anyopaque, _: std.mem.Allocator, _: []const []const u8) anyerror!RunOutput {
                return .{ .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"service_uninstalled\",\"tailscale_cleanup\":\"missing\"}\n", .stderr = "", .term = .{ .exited = 0 } };
            }
        }.run },
    };
    defer unsaved.deinit();
    unsaved.disable("/tmp/nonexistent-verde-disable-test");
    try std.testing.expect(!unsaved.switchOn());
    try std.testing.expect(unsaved.disabling);
    try std.testing.expectEqual(Status.starting, unsaved.status);
    try std.testing.expect(unsaved.saved.teardown_pending);
    try std.testing.expect(unsaved.pending != null);
    try std.testing.expectEqual(Kind.disable, unsaved.pending.?.kind);
}

test "user choice is persisted before mutating so crash mid-enable or mid-disable finishes cleanly on restart" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    // 1. Crash mid-enable: inspect remote-access.json while verde-server is running.
    const InspectBeforeServe = struct {
        pref_dir: []const u8,
        saw_enabled_before_serve: bool = false,

        fn run(ctx: ?*anyopaque, a: std.mem.Allocator, _: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const saved = loadSaved(std.testing.io, a, self.pref_dir);
            self.saw_enabled_before_serve = saved.enabled and !saved.teardown_pending;
            // Simulate Verde being killed / failing before serve finishes.
            return .{ .stdout = "", .stderr = "killed", .term = .{ .signal = .KILL } };
        }
    };
    var inspect_on: InspectBeforeServe = .{ .pref_dir = pref_dir };
    var enable_job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .enable,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &inspect_on, .run_fn = InspectBeforeServe.run },
        .result_saved = .{},
    };
    defer enable_job.arena.deinit();
    try enable_job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expect(inspect_on.saw_enabled_before_serve);

    // Next startup sees enabled=true with empty origin -> finishes turning ON!
    var fake_ready: FakeServer = .{
        .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"remote_access_ready\",\"origin\":\"https://box.ts.net\",\"https_port\":443,\"version\":\"1.0.0\",\"root\":\"/opt/verde\",\"data_dir\":\"/d\",\"state_dir\":\"/s\",\"release_file\":\"/s/desktop-gateway.json\",\"gateway_port\":6783,\"unit\":\"verde-web-desktop.service\",\"adopted\":false}",
    };
    var fake_probe: FakeProbe = .{ .response_origin = "https://box.ts.net" };
    var startup_on: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .startup,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &fake_ready, .run_fn = FakeServer.run },
        .probe_hooks = fake_probe.hooks(),
        .result_saved = .{},
    };
    defer startup_on.arena.deinit();
    try startup_on.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 1), fake_ready.calls);
    try std.testing.expectEqual(OutcomeKind.ready, startup_on.outcome.?.kind);

    // 2. Crash mid-disable: inspect remote-access.json while uninstall is running.
    const InspectBeforeDisable = struct {
        pref_dir: []const u8,
        saw_teardown_pending: bool = false,

        fn run(ctx: ?*anyopaque, a: std.mem.Allocator, _: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            const saved = loadSaved(std.testing.io, a, self.pref_dir);
            self.saw_teardown_pending = !saved.enabled and saved.teardown_pending;
            return .{ .stdout = "", .stderr = "killed", .term = .{ .signal = .KILL } };
        }
    };
    var inspect_off: InspectBeforeDisable = .{ .pref_dir = pref_dir };
    var disable_job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .disable,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &inspect_off, .run_fn = InspectBeforeDisable.run },
        .result_saved = startup_on.result_saved,
    };
    defer disable_job.arena.deinit();
    try disable_job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expect(inspect_off.saw_teardown_pending);
    try std.testing.expectEqual(Reason.disable_failed, disable_job.outcome.?.reason);

    // Failed turn-off keeps desired_enabled=false and "Try again" repeats turn-off (never turns back on!).
    var ui_state: State = .{ .desired_enabled = false, .disabling = true, .status = .starting };
    ui_state.apply(.disable, disable_job.result_saved, disable_job.outcome, false, 5_000);
    try std.testing.expect(!ui_state.switchOn());
    try std.testing.expectEqual(Status.not_working, ui_state.status);
    try std.testing.expectEqual(Reason.disable_failed, ui_state.reason.?);
    try std.testing.expectEqual(Action.retry_disable, reasonAction(ui_state.reason.?));

    // Next startup sees enabled=false + teardown_pending=true -> raises HINT_DISABLING and finishes turning OFF!
    var fake_uninstall: FakeServer = .{
        .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"service_uninstalled\",\"tailscale_cleanup\":\"removed\"}",
    };
    var startup_off: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .startup,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &fake_uninstall, .run_fn = FakeServer.run },
        .result_saved = .{},
    };
    defer startup_off.arena.deinit();
    try startup_off.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(Job.HINT_DISABLING, startup_off.phase_hint.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), fake_uninstall.calls);
    try std.testing.expectEqual(OutcomeKind.uninstalled, startup_off.outcome.?.kind);
    try std.testing.expect(!startup_off.result_saved.enabled);
    try std.testing.expect(!startup_off.result_saved.teardown_pending);
}

test "Funnel on Verde port immediately reports exposed_to_internet instead of Ready and offers Turn off" {
    if (!supported) return error.SkipZigTest;
    var saved: Saved = .{ .enabled = true, .https_port = 443, .gateway_port = 6783 };
    saved.origin.set("https://box.ts.net");
    var fake_probe: FakeProbe = .{
        .response_origin = "https://box.ts.net",
        .tailscale_status_stdout = "HTTP/1.1 200 OK\r\nEtag: e1\r\nContent-Length: 41\r\n\r\n{\"AllowFunnel\":{\"box.ts.net:443\":true}}",
    };
    var job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .check,
        .pref_path = "/tmp/unused",
        .https_port = 443,
        .runner = .{},
        .probe_hooks = fake_probe.hooks(),
        .result_saved = saved,
    };
    defer job.arena.deinit();
    try job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(OutcomeKind.blocked, job.outcome.?.kind);
    try std.testing.expectEqual(Reason.exposed_to_internet, job.outcome.?.reason);
    try std.testing.expectEqual(Action.turn_off, reasonAction(job.outcome.?.reason));

    // Immediate Not working (not waiting 2 misses) and origin withheld!
    var state: State = .{ .saved = saved, .desired_enabled = true, .status = .ready };
    state.apply(.check, saved, job.outcome, false, 10_000);
    try std.testing.expectEqual(Status.not_working, state.status);
    try std.testing.expectEqual(Reason.exposed_to_internet, state.reason.?);
    try std.testing.expect(state.origin() == null);
    try std.testing.expectEqualStrings("Turn off Remote connection", actionLabel(.tailscale, state.reason.?).?);
}

test "two Verde windows coordinate via PrefLock and revision sync without clobbering" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    // Window A holds PrefLock while changing the switch.
    var lock_a = (try PrefLock.tryAcquire(std.testing.io, pref_dir)).?;
    defer lock_a.deinit(std.testing.io);

    var fake_server: FakeServer = .{ .stdout = "" };
    var window_b_enable: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .enable,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &fake_server, .run_fn = FakeServer.run },
        .result_saved = .{},
    };
    defer window_b_enable.arena.deinit();
    try window_b_enable.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), fake_server.calls);
    try std.testing.expectEqual(OutcomeKind.blocked, window_b_enable.outcome.?.kind);
    try std.testing.expectEqual(Reason.busy, window_b_enable.outcome.?.reason);

    // Window A turns Remote connection Off (revision 2). Window B (at revision 1)
    // checks and immediately syncs to Off without showing false errors.
    var disk_off: Saved = .{ .enabled = false, .teardown_pending = false, .revision = 2, .https_port = 443 };
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &disk_off);
    var stale_on: Saved = .{ .enabled = true, .revision = 1, .https_port = 443 };
    stale_on.origin.set("https://box.ts.net");
    var window_b_check: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .check,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{},
        .result_saved = stale_on,
    };
    defer window_b_check.arena.deinit();
    try window_b_check.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(OutcomeKind.uninstalled, window_b_check.outcome.?.kind);
    try std.testing.expect(!window_b_check.result_saved.enabled);
}

test "Linux Tailscale permission grant runs pkexec on click and falls back cleanly when pkexec is missing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const FakePkexec = struct {
        fail_not_found: bool = false,
        fail_timeout: bool = false,
        exit_code: u8 = 0,
        stderr_text: []const u8 = "",
        serve_json: []const u8 = "{}",
        dns_name: []const u8 = "box.ts.net",
        calls: usize = 0,
        pkexec_calls: usize = 0,
        saw_narrow_add: bool = false,
        saw_narrow_remove: bool = false,
        saw_operator_flag: bool = false,

        fn run(ctx: ?*anyopaque, a: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (argv.len >= 2 and std.mem.eql(u8, argv[0], "tailscale") and std.mem.eql(u8, argv[1], "status")) {
                const body = try std.fmt.allocPrint(a, "{{\"BackendState\":\"Running\",\"Self\":{{\"DNSName\":\"{s}.\",\"Online\":true}},\"CertDomains\":[\"{s}\"]}}", .{ self.dns_name, self.dns_name });
                return .{ .stdout = body, .stderr = "", .term = .{ .exited = 0 } };
            }
            if (argv.len >= 5 and std.mem.eql(u8, argv[0], "tailscale") and std.mem.eql(u8, argv[4], "serve-config")) {
                const resp = try std.fmt.allocPrint(a, "HTTP/1.1 200 OK\r\nEtag: \"e1\"\r\nContent-Length: {d}\r\n\r\n{s}", .{ self.serve_json.len, self.serve_json });
                return .{ .stdout = resp, .stderr = "", .term = .{ .exited = 0 } };
            }
            self.pkexec_calls += 1;
            if (self.fail_not_found) return error.FileNotFound;
            if (self.fail_timeout) return error.CommandTimedOut;
            for (argv) |arg| {
                if (std.mem.startsWith(u8, arg, "--operator")) self.saw_operator_flag = true;
            }
            if (argv.len == 7 and
                std.mem.eql(u8, argv[0], "pkexec") and
                std.mem.eql(u8, argv[1], "/usr/bin/tailscale") and
                std.mem.eql(u8, argv[2], "serve") and
                std.mem.eql(u8, argv[3], "--bg") and
                std.mem.eql(u8, argv[4], "--https=8443") and
                std.mem.eql(u8, argv[5], "--set-path=/") and
                std.mem.eql(u8, argv[6], "http://127.0.0.1:6784"))
            {
                self.saw_narrow_add = true;
            }
            if (argv.len == 6 and
                std.mem.eql(u8, argv[0], "pkexec") and
                std.mem.eql(u8, argv[1], "/usr/bin/tailscale") and
                std.mem.eql(u8, argv[2], "serve") and
                std.mem.eql(u8, argv[3], "--https=8443") and
                std.mem.eql(u8, argv[4], "--set-path=/") and
                std.mem.eql(u8, argv[5], "off"))
            {
                self.saw_narrow_remove = true;
            }
            return .{ .stdout = "", .stderr = self.stderr_text, .term = .{ .exited = self.exit_code } };
        }
    };

    var pk_ok: FakePkexec = .{};
    var fake_ready: FakeServer = .{
        .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"remote_access_ready\",\"origin\":\"https://box.ts.net:8443\",\"https_port\":8443,\"version\":\"1.0.0\",\"root\":\"/opt/verde\",\"data_dir\":\"/d\",\"state_dir\":\"/s\",\"release_file\":\"/s/desktop-gateway.json\",\"gateway_port\":6784,\"unit\":\"verde-web-desktop.service\",\"adopted\":false}",
    };
    var fake_probe: FakeProbe = .{ .response_origin = "https://box.ts.net:8443" };
    var hooks = fake_probe.hooks();
    hooks.status_runner = .{ .context = &pk_ok, .run_fn = FakePkexec.run };
    hooks.trusted_tailscale_path = "/usr/bin/tailscale";

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    var job_ok: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .grant_transport_permission,
        .pref_path = pref_dir,
        .https_port = 8443,
        .admin_https_port = 8443,
        .admin_gateway_port = 6784,
        .admin_remove = false,
        .runner = .{ .context = &fake_ready, .run_fn = FakeServer.run },
        .probe_hooks = hooks,
        .result_saved = .{ .enabled = true },
    };
    defer job_ok.arena.deinit();
    try job_ok.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expect(pk_ok.saw_narrow_add);
    try std.testing.expect(!pk_ok.saw_operator_flag);
    try std.testing.expectEqual(@as(usize, 1), fake_ready.calls);
    // Passes --tailscale-owned so verde-server marks the entry owned without CAS.
    var saw_owned_flag = false;
    for (fake_ready.last_argv[0..fake_ready.last_len]) |arg| {
        if (std.mem.eql(u8, arg, "--tailscale-owned")) saw_owned_flag = true;
    }
    try std.testing.expect(saw_owned_flag);
    try std.testing.expectEqual(OutcomeKind.ready, job_ok.outcome.?.kind);

    // Narrow remove via pkexec during turn-off (only when live preflight confirms `/` is ours!).
    var pk_rem: FakePkexec = .{
        .serve_json = "{\"TCP\":{\"8443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:8443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6784\"}}}}}",
    };
    var fake_uninst: FakeServer = .{
        .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"service_uninstalled\",\"tailscale_cleanup\":\"missing\"}",
    };
    var hooks_rem = fake_probe.hooks();
    hooks_rem.status_runner = .{ .context = &pk_rem, .run_fn = FakePkexec.run };
    hooks_rem.trusted_tailscale_path = "/usr/bin/tailscale";
    var job_rem: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .grant_transport_permission,
        .pref_path = pref_dir,
        .https_port = 8443,
        .admin_https_port = 8443,
        .admin_gateway_port = 6784,
        .admin_remove = true,
        .runner = .{ .context = &fake_uninst, .run_fn = FakeServer.run },
        .probe_hooks = hooks_rem,
        .result_saved = .{ .enabled = false, .teardown_pending = true, .https_port = 8443, .gateway_port = 6784 },
    };
    defer job_rem.arena.deinit();
    try job_rem.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expect(pk_rem.saw_narrow_remove);
    try std.testing.expect(!pk_rem.saw_operator_flag);
    try std.testing.expectEqual(OutcomeKind.uninstalled, job_rem.outcome.?.kind);

    // Cancelling the password prompt (exit 126) is not an error and keeps the card on Continue.
    const on_saved: Saved = .{ .enabled = true, .https_port = 8443, .revision = 10 };
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &on_saved);
    var pk_cancel: FakePkexec = .{ .exit_code = 126 };
    var hooks_cancel = fake_probe.hooks();
    hooks_cancel.status_runner = .{ .context = &pk_cancel, .run_fn = FakePkexec.run };
    hooks_cancel.trusted_tailscale_path = "/usr/bin/tailscale";
    var job_cancel: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .grant_transport_permission,
        .pref_path = pref_dir,
        .https_port = 8443,
        .admin_https_port = 8443,
        .admin_gateway_port = 6784,
        .admin_remove = false,
        .runner = .{ .context = &fake_ready, .run_fn = FakeServer.run },
        .probe_hooks = hooks_cancel,
        .result_saved = .{ .enabled = true },
    };
    defer job_cancel.arena.deinit();
    try job_cancel.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(OutcomeKind.blocked, job_cancel.outcome.?.kind);
    try std.testing.expectEqual(Reason.transport_permission_denied, job_cancel.outcome.?.reason);
    try std.testing.expect(job_cancel.outcome.?.cancelled);

    // Timeout after 60s reports transport_permission_timeout (NOT "can't show a password prompt"!).
    var pk_timeout: FakePkexec = .{ .fail_timeout = true };
    var hooks_timeout = fake_probe.hooks();
    hooks_timeout.status_runner = .{ .context = &pk_timeout, .run_fn = FakePkexec.run };
    hooks_timeout.trusted_tailscale_path = "/usr/bin/tailscale";
    var job_timeout: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .grant_transport_permission,
        .pref_path = pref_dir,
        .https_port = 8443,
        .admin_https_port = 8443,
        .admin_gateway_port = 6784,
        .admin_remove = false,
        .runner = .{ .context = &fake_ready, .run_fn = FakeServer.run },
        .probe_hooks = hooks_timeout,
        .result_saved = .{ .enabled = true },
    };
    defer job_timeout.arena.deinit();
    try job_timeout.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(Reason.transport_permission_timeout, job_timeout.outcome.?.reason);

    // Other pkexec/command failure reports transport_permission_failed (NOT "can't show a password prompt"!).
    var pk_fail: FakePkexec = .{ .exit_code = 1, .stderr_text = "tailscale failed" };
    var hooks_fail = fake_probe.hooks();
    hooks_fail.status_runner = .{ .context = &pk_fail, .run_fn = FakePkexec.run };
    hooks_fail.trusted_tailscale_path = "/usr/bin/tailscale";
    var job_fail: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .grant_transport_permission,
        .pref_path = pref_dir,
        .https_port = 8443,
        .admin_https_port = 8443,
        .admin_gateway_port = 6784,
        .admin_remove = false,
        .runner = .{ .context = &fake_ready, .run_fn = FakeServer.run },
        .probe_hooks = hooks_fail,
        .result_saved = .{ .enabled = true },
    };
    defer job_fail.arena.deinit();
    try job_fail.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(Reason.transport_permission_failed, job_fail.outcome.?.reason);

    // Without pkexec, shows the exact narrow command with "Copy command" + "Check again" (never --operator).
    var pk_missing: FakePkexec = .{ .fail_not_found = true };
    var hooks_missing = fake_probe.hooks();
    hooks_missing.status_runner = .{ .context = &pk_missing, .run_fn = FakePkexec.run };
    hooks_missing.trusted_tailscale_path = "/usr/bin/tailscale";
    var job_missing: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .grant_transport_permission,
        .pref_path = pref_dir,
        .https_port = 8443,
        .admin_https_port = 8443,
        .admin_gateway_port = 6784,
        .admin_remove = false,
        .runner = .{ .context = &fake_ready, .run_fn = FakeServer.run },
        .probe_hooks = hooks_missing,
        .result_saved = .{ .enabled = true },
    };
    defer job_missing.arena.deinit();
    try job_missing.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(OutcomeKind.blocked, job_missing.outcome.?.kind);
    try std.testing.expectEqual(Reason.transport_permission_manual, job_missing.outcome.?.reason);
    try std.testing.expectEqualStrings("Check again", actionLabel(.tailscale, .transport_permission_manual).?);
    try std.testing.expectEqualStrings(
        "sudo /usr/bin/tailscale serve --bg --https=8443 --set-path=/ http://127.0.0.1:6784",
        job_missing.outcome.?.manual_command.slice(),
    );

    // Fix 2: If another app took `/` on 8443 while the Continue card sat open,
    // preflight STOPS before pkexec on both Add and Remove (0 pkexec calls!).
    var pk_other_add: FakePkexec = .{
        .serve_json = "{\"TCP\":{\"8443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:8443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:3000\"}}}}}",
    };
    var hooks_other_add = fake_probe.hooks();
    hooks_other_add.status_runner = .{ .context = &pk_other_add, .run_fn = FakePkexec.run };
    hooks_other_add.trusted_tailscale_path = "/usr/bin/tailscale";
    var job_other_add: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .grant_transport_permission,
        .pref_path = pref_dir,
        .https_port = 8443,
        .admin_https_port = 8443,
        .admin_gateway_port = 6784,
        .admin_remove = false,
        .runner = .{ .context = &fake_ready, .run_fn = FakeServer.run },
        .probe_hooks = hooks_other_add,
        .result_saved = .{ .enabled = true },
    };
    defer job_other_add.arena.deinit();
    try job_other_add.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), pk_other_add.pkexec_calls);

    var pk_other_rem: FakePkexec = .{
        .serve_json = "{\"TCP\":{\"8443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:8443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:3000\"}}}}}",
    };
    var hooks_other_rem = fake_probe.hooks();
    hooks_other_rem.status_runner = .{ .context = &pk_other_rem, .run_fn = FakePkexec.run };
    hooks_other_rem.trusted_tailscale_path = "/usr/bin/tailscale";
    var job_other_rem: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .grant_transport_permission,
        .pref_path = pref_dir,
        .https_port = 8443,
        .admin_https_port = 8443,
        .admin_gateway_port = 6784,
        .admin_remove = true,
        .runner = .{ .context = &fake_uninst, .run_fn = FakeServer.run },
        .probe_hooks = hooks_other_rem,
        .result_saved = .{ .enabled = false, .teardown_pending = true, .https_port = 8443, .gateway_port = 6784 },
    };
    defer job_other_rem.arena.deinit();
    try job_other_rem.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), pk_other_rem.pkexec_calls);

    // Fix 4: Renamed computer off directly (old-box.ts.net:8443 is ONLY entry on 8443)
    // runs add+remove under new-box.ts.net to close TCP[8443].
    var pk_renamed: FakePkexec = .{
        .dns_name = "new-box.ts.net",
        .serve_json = "{\"TCP\":{\"8443\":{\"HTTPS\":true}},\"Web\":{\"old-box.ts.net:8443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6784\"}}}}}",
    };
    var hooks_renamed = fake_probe.hooks();
    hooks_renamed.status_runner = .{ .context = &pk_renamed, .run_fn = FakePkexec.run };
    hooks_renamed.trusted_tailscale_path = "/usr/bin/tailscale";
    var job_renamed: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .grant_transport_permission,
        .pref_path = pref_dir,
        .https_port = 8443,
        .admin_https_port = 8443,
        .admin_gateway_port = 6784,
        .admin_remove = true,
        .runner = .{ .context = &fake_uninst, .run_fn = FakeServer.run },
        .probe_hooks = hooks_renamed,
        .result_saved = .{ .enabled = false, .teardown_pending = true, .https_port = 8443, .gateway_port = 6784 },
    };
    defer job_renamed.arena.deinit();
    try job_renamed.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expect(pk_renamed.saw_narrow_add);
    try std.testing.expect(pk_renamed.saw_narrow_remove);
    try std.testing.expectEqual(OutcomeKind.uninstalled, job_renamed.outcome.?.kind);
}

test "Off while password window is open ends prompt then runs real check" {
    // Only Linux asks for a password in a window of its own.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    // User flipped Off while `pkexec` password prompt was open and answered yes:
    // `grant_transport_permission` MUST run `runDisableLocked` instead of publishing.
    const on_saved: Saved = .{ .enabled = true, .revision = 1, .https_port = 443, .gateway_port = 6783 };
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &on_saved);
    const RacingPrompt = struct {
        pref: []const u8,
        pkexec_calls: usize = 0,
        fn run(ctx: ?*anyopaque, a: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, argv[0], "pkexec")) {
                self.pkexec_calls += 1;
                // User clicks Off while the system password prompt is open, then approves it.
                const off: Saved = .{ .enabled = false, .teardown_pending = true, .revision = 2, .https_port = 443, .gateway_port = 6783 };
                try saveSaved(std.testing.io, std.testing.allocator, self.pref, &off);
                return .{ .stdout = "", .stderr = "", .term = .{ .exited = 0 } };
            }
            if (std.mem.eql(u8, argv[1], "status")) {
                return .{ .stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}", .stderr = "", .term = .{ .exited = 0 } };
            }
            return .{ .stdout = try a.dupe(u8, "HTTP/1.1 200 OK\r\n\r\n{}"), .stderr = "", .term = .{ .exited = 0 } };
        }
    };
    var prompt: RacingPrompt = .{ .pref = pref_dir };
    var server_still_pub: FakeServer = .{
        .term = .{ .exited = 1 },
        .stdout = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_permission_denied\",\"https_port\":443,\"gateway_port\":6783,\"admin_action\":\"remove\"}",
    };
    var probe: FakeProbe = .{};
    var hooks = probe.hooks();
    hooks.status_runner = .{ .context = &prompt, .run_fn = RacingPrompt.run };
    hooks.trusted_tailscale_path = "/usr/bin/tailscale";
    var job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .grant_transport_permission,
        .pref_path = pref_dir,
        .https_port = 443,
        .admin_https_port = 443,
        .admin_gateway_port = 6783,
        .admin_remove = false,
        .runner = .{ .context = &server_still_pub, .run_fn = FakeServer.run },
        .probe_hooks = hooks,
        .result_saved = on_saved,
    };
    defer job.arena.deinit();
    try job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 1), prompt.pkexec_calls);
    try std.testing.expectEqual(@as(usize, 1), server_still_pub.calls);
    try std.testing.expectEqualStrings("uninstall", server_still_pub.last_argv[2]);
    // Something of ours is still reachable -> card says so and offers to take it away (NOT Off!).
    try std.testing.expectEqual(OutcomeKind.blocked, job.outcome.?.kind);
    try std.testing.expectEqual(Reason.transport_permission_denied, job.outcome.?.reason);
    try std.testing.expect(job.outcome.?.admin_remove);
    try std.testing.expect(!job.result_saved.enabled);
    try std.testing.expect(job.result_saved.teardown_pending);
}

test "startup checks asked-for note or saved port and only looks" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    // 1. Verde startup with `enabled: false, teardown_pending: false`,
    //    and a switch-owned `desktop-tailscale-serve.json` asked-for note on disk ->
    //    ONLY LOOKS (0 verde-server uninstall calls!), spots the published entry,
    //    and shows the card with a button so taking away happens after a click!
    const off_clean_prefs: Saved = .{ .enabled = false, .teardown_pending = false, .revision = 3, .https_port = 443, .gateway_port = 0 };
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &off_clean_prefs);
    {
        const note_path = try std.fs.path.join(std.testing.allocator, &.{ pref_dir, "desktop-tailscale-serve.json" });
        defer std.testing.allocator.free(note_path);
        var f = try std.Io.Dir.cwd().createFile(std.testing.io, note_path, .{ .truncate = true });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "{\"schema_version\":1,\"origin\":\"https://box.ts.net\",\"target\":\"http://127.0.0.1:6783\",\"https_port\":443,\"verde_owned\":true,\"owner\":\"desktop_switch\",\"requested\":true}");
    }
    const ReadOnlyServeProbe = struct {
        serve_json: []const u8,
        calls: usize = 0,
        fn run(ctx: ?*anyopaque, a: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (std.mem.eql(u8, argv[1], "status")) {
                return .{ .stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}", .stderr = "", .term = .{ .exited = 0 } };
            }
            return .{ .stdout = try std.fmt.allocPrint(a, "HTTP/1.1 200 OK\r\n\r\n{s}", .{self.serve_json}), .stderr = "", .term = .{ .exited = 0 } };
        }
    };
    var ro_pub: ReadOnlyServeProbe = .{ .serve_json = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}" };
    var ro_probe: FakeProbe = .{ .gateway_listening = false };
    var ro_hooks = ro_probe.hooks();
    ro_hooks.status_runner = .{ .context = &ro_pub, .run_fn = ReadOnlyServeProbe.run };
    var startup_server: FakeServer = .{ .stdout = "{}" };
    var startup_job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .startup,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &startup_server, .run_fn = FakeServer.run },
        .probe_hooks = ro_hooks,
        .result_saved = .{},
    };
    defer startup_job.arena.deinit();
    try startup_job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    // Startup ONLY looks: never runs `verde-server service uninstall` without a click!
    try std.testing.expectEqual(@as(usize, 0), startup_server.calls);
    try std.testing.expect(ro_pub.calls > 0);
    try std.testing.expectEqual(OutcomeKind.blocked, startup_job.outcome.?.kind);
    try std.testing.expectEqual(Reason.disable_failed, startup_job.outcome.?.reason);
    try std.testing.expect(startup_job.result_saved.teardown_pending);
    // Disk was NOT mutated to teardown_pending so a second restart without a click still only looks!
    try std.testing.expect(!loadSaved(std.testing.io, std.testing.allocator, pref_dir).teardown_pending);

    // 2. Startup with `enabled: false, teardown_pending: false`, no note, but saved `gateway_port: 6783`
    //    and nothing published -> looks read-only (0 server calls), clears saved port cleanly to Off.
    {
        const note_path = try std.fs.path.join(std.testing.allocator, &.{ pref_dir, "desktop-tailscale-serve.json" });
        defer std.testing.allocator.free(note_path);
        std.Io.Dir.cwd().deleteFile(std.testing.io, note_path) catch {};
    }
    const off_with_port: Saved = .{ .enabled = false, .teardown_pending = false, .revision = 4, .https_port = 443, .gateway_port = 6783 };
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &off_with_port);
    var ro_empty: ReadOnlyServeProbe = .{ .serve_json = "{}" };
    var ro_hooks2 = ro_probe.hooks();
    ro_hooks2.status_runner = .{ .context = &ro_empty, .run_fn = ReadOnlyServeProbe.run };
    var startup_clean: FakeServer = .{ .stdout = "{}" };
    var startup_job2: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .startup,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &startup_clean, .run_fn = FakeServer.run },
        .probe_hooks = ro_hooks2,
        .result_saved = .{},
    };
    defer startup_job2.arena.deinit();
    try startup_job2.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), startup_clean.calls);
    try std.testing.expect(ro_empty.calls > 0);
    try std.testing.expectEqual(OutcomeKind.uninstalled, startup_job2.outcome.?.kind);
    try std.testing.expectEqual(@as(u16, 0), startup_job2.result_saved.gateway_port);
}

test "start with switch Off leaves standalone verde-server note alone and does nothing at all" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);
    try tmp.dir.createDir(std.testing.io, "srv", .default_dir);
    const srv = try std.fs.path.join(std.testing.allocator, &.{ pref_dir, "srv" });
    defer std.testing.allocator.free(srv);
    // Standalone `verde-server service install --tailscale` writes `tailscale-serve.json` (no desktop owner).
    {
        const p = try std.fs.path.join(std.testing.allocator, &.{ srv, "tailscale-serve.json" });
        defer std.testing.allocator.free(p);
        var f = try std.Io.Dir.cwd().createFile(std.testing.io, p, .{ .truncate = true });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "{\"schema_version\":1,\"origin\":\"https://box.ts.net\",\"target\":\"http://127.0.0.1:7420\",\"https_port\":443,\"verde_owned\":true}");
    }
    var saved: Saved = .{ .enabled = false, .teardown_pending = false, .revision = 7, .https_port = 443, .gateway_port = 0 };
    saved.state_dir.set(srv);
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &saved);

    const NeverCalled = struct {
        calls: usize = 0,
        fn run(ctx: ?*anyopaque, _: std.mem.Allocator, _: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            return .{ .stdout = "{}", .stderr = "", .term = .{ .exited = 0 } };
        }
    };
    var ts_probe: NeverCalled = .{};
    var probe: FakeProbe = .{ .gateway_listening = false };
    var hooks = probe.hooks();
    hooks.status_runner = .{ .context = &ts_probe, .run_fn = NeverCalled.run };
    var server: FakeServer = .{ .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"service_uninstalled\",\"tailscale_cleanup\":\"removed\"}" };
    var job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .startup,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &server, .run_fn = FakeServer.run },
        .probe_hooks = hooks,
        .result_saved = .{},
    };
    defer job.arena.deinit();
    try job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), server.calls);
    try std.testing.expectEqual(@as(usize, 0), ts_probe.calls);
    try std.testing.expect(job.outcome == null);
}

test "after a copied command, Off re-checks read-only on focus, Machines open, and next start" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    // 1. User copied the manual add command, then finished turning Off cleanly.
    var state: State = .{ .saved = .{ .enabled = true, .revision = 1, .https_port = 443, .gateway_port = 6783 }, .desired_enabled = true, .admin_gateway_port = 6783 };
    state.noteManualCommandCopied(pref_dir);
    try std.testing.expectEqual(@as(u16, 6783), state.saved.copied_command_port);
    var off_server: FakeServer = .{ .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"service_uninstalled\",\"tailscale_cleanup\":\"missing\"}" };
    var off_job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .disable,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &off_server, .run_fn = FakeServer.run },
        .result_saved = state.saved,
    };
    defer off_job.arena.deinit();
    try off_job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    state.apply(.disable, off_job.result_saved, off_job.outcome, false, 10_000);
    try std.testing.expectEqual(Status.off, state.status);
    try std.testing.expectEqual(@as(u16, 6783), state.saved.copied_command_port);

    // 2. Now the person runs the copied add command in a terminal while Off,
    //    then focuses Verde or opens Machines or restarts Verde -> spotted read-only!
    const LiveProbe = struct {
        calls: usize = 0,
        fn run(ctx: ?*anyopaque, a: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (std.mem.eql(u8, argv[1], "status")) {
                return .{ .stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}", .stderr = "", .term = .{ .exited = 0 } };
            }
            return .{ .stdout = try a.dupe(u8, "HTTP/1.1 200 OK\r\n\r\n{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}"), .stderr = "", .term = .{ .exited = 0 } };
        }
    };
    var live: LiveProbe = .{};
    var probe: FakeProbe = .{ .gateway_listening = false };
    var hooks = probe.hooks();
    hooks.status_runner = .{ .context = &live, .run_fn = LiveProbe.run };
    var noop_server: FakeServer = .{ .stdout = "{}" };
    state.probe_hooks = hooks;
    state.runner = .{ .context = &noop_server, .run_fn = FakeServer.run };

    // Focus gain triggers read-only `.check_off_only` (never mutates without a click).
    try std.testing.expect(state.onWindowFocusGained(pref_dir));
    while (state.pending != null) _ = state.poll();
    try std.testing.expectEqual(@as(usize, 0), noop_server.calls);
    try std.testing.expectEqual(Status.not_working, state.status);
    try std.testing.expect(!state.switchOn());
    try std.testing.expectEqual(Reason.disable_failed, state.reason.?);

    // Machines page open (`checkNow`) while Off also checks read-only when copied_command_port != 0.
    state.status = .off;
    state.reason = null;
    state.checkNow(pref_dir);
    try std.testing.expect(state.pending != null);
    while (state.pending != null) _ = state.poll();
    try std.testing.expectEqual(Status.not_working, state.status);
    try std.testing.expectEqual(@as(usize, 0), noop_server.calls);

    // Next startup also looks read-only and spots the entry without mutating.
    var start_job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .startup,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &noop_server, .run_fn = FakeServer.run },
        .probe_hooks = hooks,
        .result_saved = .{},
    };
    defer start_job.arena.deinit();
    try start_job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), noop_server.calls);
    try std.testing.expectEqual(OutcomeKind.blocked, start_job.outcome.?.kind);
}

test "startup with remembered old port and Tailscale stopped stays blocked across external watch until verified" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    // Off on disk with a remembered old port (e.g. upgraded from v0.1.140), no teardown_pending on disk.
    const off_with_port: Saved = .{ .enabled = false, .teardown_pending = false, .revision = 2, .https_port = 443, .gateway_port = 6783 };
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &off_with_port);

    const SwitchableTs = struct {
        running: bool = false,
        serve_json: []const u8 = "{}",
        status_calls: usize = 0,
        fn run(ctx: ?*anyopaque, a: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, argv[1], "status")) {
                self.status_calls += 1;
                if (!self.running) return .{ .stdout = "{\"BackendState\":\"Stopped\"}", .stderr = "", .term = .{ .exited = 0 } };
                return .{ .stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}", .stderr = "", .term = .{ .exited = 0 } };
            }
            return .{ .stdout = try std.fmt.allocPrint(a, "HTTP/1.1 200 OK\r\n\r\n{s}", .{self.serve_json}), .stderr = "", .term = .{ .exited = 0 } };
        }
    };
    var ts: SwitchableTs = .{ .running = false };
    var probe: FakeProbe = .{ .gateway_listening = false };
    var hooks = probe.hooks();
    hooks.status_runner = .{ .context = &ts, .run_fn = SwitchableTs.run };
    var server: FakeServer = .{ .stdout = "{}" };

    // 1. Startup with Tailscale stopped -> "couldn't check" (`disable_transport_stopped`), 0 server calls.
    var state: State = .{ .runner = .{ .context = &server, .run_fn = FakeServer.run }, .probe_hooks = hooks };
    var start_job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .startup,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &server, .run_fn = FakeServer.run },
        .probe_hooks = hooks,
        .result_saved = .{},
    };
    defer start_job.arena.deinit();
    try start_job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    state.apply(.startup, start_job.result_saved, start_job.outcome, false, 10_000);
    try std.testing.expectEqual(@as(usize, 0), server.calls);
    try std.testing.expectEqual(Status.not_working, state.status);
    try std.testing.expect(!state.switchOn());
    try std.testing.expectEqual(Reason.disable_transport_stopped, state.reason.?);
    try std.testing.expect(!loadSaved(std.testing.io, std.testing.allocator, pref_dir).teardown_pending);

    // 2. A few seconds later, `runExternalWatch` fires while Tailscale is STILL stopped:
    //    MUST ask Tailscale again and stay at `disable_transport_stopped` (NEVER flip to Off!).
    const calls_before_watch = ts.status_calls;
    var watch1: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .watch_external,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &server, .run_fn = FakeServer.run },
        .probe_hooks = hooks,
        .result_saved = state.saved,
    };
    defer watch1.arena.deinit();
    try watch1.run(std.testing.io, FakeServer.appWith("1.0.0"));
    state.apply(.watch_external, watch1.result_saved, watch1.outcome, false, 13_000);
    try std.testing.expect(ts.status_calls > calls_before_watch);
    try std.testing.expectEqual(@as(usize, 0), server.calls);
    try std.testing.expectEqual(Status.not_working, state.status);
    try std.testing.expect(!state.switchOn());
    try std.testing.expectEqual(Reason.disable_transport_stopped, state.reason.?);

    // 3. Tailscale starts back up and STILL publishes 6783 -> look-only watch
    //    detects it WITHOUT calling uninstall, keeps switch Off + card with button!
    ts.running = true;
    ts.serve_json = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}";
    var watch2: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .watch_external,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &server, .run_fn = FakeServer.run },
        .probe_hooks = hooks,
        .result_saved = state.saved,
    };
    defer watch2.arena.deinit();
    try watch2.run(std.testing.io, FakeServer.appWith("1.0.0"));
    state.apply(.watch_external, watch2.result_saved, watch2.outcome, false, 16_000);
    try std.testing.expectEqual(@as(usize, 0), server.calls);
    try std.testing.expectEqual(Status.not_working, state.status);
    try std.testing.expectEqual(Reason.disable_failed, state.reason.?);

    // 4. Tailscale is running and NOTHING publishes 6783 -> real check succeeds -> honest Off!
    ts.serve_json = "{}";
    var watch3: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .watch_external,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &server, .run_fn = FakeServer.run },
        .probe_hooks = hooks,
        .result_saved = state.saved,
    };
    defer watch3.arena.deinit();
    try watch3.run(std.testing.io, FakeServer.appWith("1.0.0"));
    state.apply(.watch_external, watch3.result_saved, watch3.outcome, false, 19_000);
    try std.testing.expectEqual(@as(usize, 0), server.calls);
    try std.testing.expectEqual(Status.off, state.status);
    try std.testing.expectEqual(@as(u16, 0), loadSaved(std.testing.io, std.testing.allocator, pref_dir).gateway_port);
}

test "clicking On during read-only Off check keeps On choice on disk" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    const off_saved: Saved = .{ .enabled = false, .revision = 7, .https_port = 443, .copied_command_port = 6783 };
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &off_saved);

    const ClickDuringLook = struct {
        state: *State,
        pref: []const u8,
        clicked: bool = false,
        fn run(ctx: ?*anyopaque, a: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, argv[1], "status")) {
                if (!self.clicked) {
                    self.clicked = true;
                    self.state.enable(self.pref, 443);
                }
                return .{ .stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}", .stderr = "", .term = .{ .exited = 0 } };
            }
            return .{ .stdout = try std.fmt.allocPrint(a, "HTTP/1.1 200 OK\r\n\r\n{{}}", .{}), .stderr = "", .term = .{ .exited = 0 } };
        }
    };

    var state: State = .{ .saved = off_saved, .status = .off };
    var look: ClickDuringLook = .{ .state = &state, .pref = pref_dir };
    var probe: FakeProbe = .{ .gateway_listening = false };
    var hooks = probe.hooks();
    hooks.status_runner = .{ .context = &look, .run_fn = ClickDuringLook.run };

    var job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .check_off_only,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{},
        .probe_hooks = hooks,
        .result_saved = off_saved,
    };
    defer job.arena.deinit();
    state.pending = &job;
    try std.testing.expect(!state.switchLocked());
    try job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    state.pending = null;

    const disk = loadSaved(std.testing.io, std.testing.allocator, pref_dir);
    try std.testing.expect(disk.enabled);
    try std.testing.expectEqual(QueuedToggle.enable, state.queued_toggle.?);
}

test "retrying Off after a noticed copied command passes the copied port and shows the remove command" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    const off_saved: Saved = .{ .enabled = false, .revision = 7, .https_port = 443, .copied_command_port = 6783 };
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &off_saved);

    const LiveLook = struct {
        fn run(_: ?*anyopaque, a: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
            if (std.mem.eql(u8, argv[1], "status")) {
                return .{ .stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}", .stderr = "", .term = .{ .exited = 0 } };
            }
            return .{
                .stdout = try std.fmt.allocPrint(a, "HTTP/1.1 200 OK\r\n\r\n{{\"TCP\":{{\"443\":{{\"HTTPS\":true}}}},\"Web\":{{\"box.ts.net:443\":{{\"Handlers\":{{\"/\":{{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}}}}}}", .{}),
                .stderr = "",
                .term = .{ .exited = 0 },
            };
        }
    };
    var probe: FakeProbe = .{ .gateway_listening = false };
    var hooks = probe.hooks();
    hooks.status_runner = .{ .context = null, .run_fn = LiveLook.run };
    var server: FakeServer = .{
        .stdout = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_external_publish_remains\",\"error\":\"TailscaleExternalPublishRemains\",\"message\":\"remains\"}",
        .term = .{ .exited = 1 },
    };

    var start_job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .startup,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &server, .run_fn = FakeServer.run },
        .probe_hooks = hooks,
        .result_saved = .{},
    };
    defer start_job.arena.deinit();
    try start_job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), server.calls);

    var state: State = .{};
    state.apply(.startup, start_job.result_saved, start_job.outcome, false, 1_000);
    try std.testing.expectEqual(Status.not_working, state.status);

    var click_job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .disable,
        .pref_path = pref_dir,
        .https_port = 443,
        .admin_https_port = state.admin_https_port,
        .admin_gateway_port = state.admin_gateway_port,
        .runner = .{ .context = &server, .run_fn = FakeServer.run },
        .probe_hooks = hooks,
        .result_saved = state.saved,
    };
    defer click_job.arena.deinit();
    try click_job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    var passed_copied_port = false;
    for (server.last_argv[0..server.last_len]) |arg| {
        if (std.mem.eql(u8, arg, "6783")) passed_copied_port = true;
    }
    try std.testing.expect(passed_copied_port);

    state.apply(.disable, click_job.result_saved, click_job.outcome, false, 2_000);
    try std.testing.expectEqual(Status.not_working, state.status);
    try std.testing.expectEqual(Reason.external_publish_remains, state.reason.?);
    const cmd = state.manualCommand() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, cmd, "serve --https=443 --set-path=/ off") != null);
}

test "startup with a leftover saved port never runs verde-server even when the port is listening" {
    if (!supported) return error.SkipZigTest;
    const CleanLook = struct {
        fn run(_: ?*anyopaque, a: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
            if (std.mem.eql(u8, argv[1], "status")) {
                return .{ .stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}", .stderr = "", .term = .{ .exited = 0 } };
            }
            return .{ .stdout = try std.fmt.allocPrint(a, "HTTP/1.1 200 OK\r\n\r\n{{}}", .{}), .stderr = "", .term = .{ .exited = 0 } };
        }
    };
    for ([_]bool{ false, true }) |listening| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(pref_dir);
        const off_saved: Saved = .{ .enabled = false, .revision = 7, .https_port = 443, .gateway_port = 6783 };
        try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &off_saved);
        var probe: FakeProbe = .{ .gateway_listening = listening };
        var hooks = probe.hooks();
        hooks.status_runner = .{ .context = null, .run_fn = CleanLook.run };
        var server: FakeServer = .{ .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"service_uninstalled\",\"tailscale_cleanup\":\"removed\"}" };
        var job: Job = .{
            .arena = .init(std.testing.allocator),
            .kind = .startup,
            .pref_path = pref_dir,
            .https_port = 443,
            .runner = .{ .context = &server, .run_fn = FakeServer.run },
            .probe_hooks = hooks,
            .result_saved = .{},
        };
        defer job.arena.deinit();
        try job.run(std.testing.io, FakeServer.appWith("1.0.0"));
        try std.testing.expectEqual(@as(usize, 0), server.calls);
        try std.testing.expectEqual(if (listening) OutcomeKind.blocked else OutcomeKind.uninstalled, job.outcome.?.kind);
    }
}

test "add stops when another app has any other path or Funnel on that port" {
    const a = std.testing.allocator;
    const status_ok = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}";
    const notes_funnel = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/notes\":{\"Proxy\":\"http://127.0.0.1:3000\"}}}},\"AllowFunnel\":{\"box.ts.net:443\":true}}";
    const notes_plain = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/notes\":{\"Proxy\":\"http://127.0.0.1:3000\"}}}}}";
    const funnel_only = "{\"AllowFunnel\":{\"box.ts.net:443\":true}}";
    try std.testing.expectEqual(AdminPreflight.occupied_by_other, classifyAdminServePreflight(a, status_ok, notes_funnel, 443, 6783, false));
    try std.testing.expectEqual(AdminPreflight.occupied_by_other, classifyAdminServePreflight(a, status_ok, notes_plain, 443, 6783, false));
    try std.testing.expectEqual(AdminPreflight.occupied_by_other, classifyAdminServePreflight(a, status_ok, funnel_only, 443, 6783, false));
}

test "local port changed (6783 -> 6784) uses note so both On and Off ask for password; un-noted foreign port stays blocked" {
    if (!supported) return error.SkipZigTest;
    const RcPolkit = struct {
        serve_json: []const u8,
        pkexec_calls: usize = 0,
        fn run(ctx: ?*anyopaque, a: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, argv[0], "pkexec")) {
                self.pkexec_calls += 1;
                return .{ .stdout = "", .stderr = "", .term = .{ .exited = 0 } };
            }
            if (std.mem.eql(u8, argv[1], "status")) {
                return .{ .stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}", .stderr = "", .term = .{ .exited = 0 } };
            }
            return .{ .stdout = try std.fmt.allocPrint(a, "HTTP/1.1 200 OK\r\n\r\n{s}", .{self.serve_json}), .stderr = "", .term = .{ .exited = 0 } };
        }
    };

    inline for ([_]bool{ true, false }) |removing| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(pref_dir);
        const saved: Saved = .{ .enabled = !removing, .teardown_pending = removing, .revision = 5, .https_port = 443, .gateway_port = 6784 };
        try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &saved);
        // Write `tailscale-serve.json` note recording Verde's requested 6784 with prior 6783.
        {
            const note_path = try std.fs.path.join(std.testing.allocator, &.{ pref_dir, "tailscale-serve.json" });
            defer std.testing.allocator.free(note_path);
            var f = try std.Io.Dir.cwd().createFile(std.testing.io, note_path, .{ .truncate = true });
            defer f.close(std.testing.io);
            try f.writeStreamingAll(std.testing.io, "{\"schema_version\":1,\"origin\":\"https://box.ts.net\",\"target\":\"http://127.0.0.1:6784\",\"https_port\":443,\"verde_owned\":true,\"requested\":true,\"previous\":{\"origin\":\"https://box.ts.net\",\"target\":\"http://127.0.0.1:6783\",\"https_port\":443}}");
        }
        var pk: RcPolkit = .{ .serve_json = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}" };
        var probe: FakeProbe = .{};
        var hooks = probe.hooks();
        hooks.status_runner = .{ .context = &pk, .run_fn = RcPolkit.run };
        hooks.trusted_tailscale_path = "/usr/bin/tailscale";
        var server: FakeServer = .{ .term = .{ .exited = 1 }, .stdout = if (removing)
            "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_permission_denied\",\"https_port\":443,\"gateway_port\":6783,\"admin_action\":\"remove\"}"
        else
            "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_permission_denied\",\"https_port\":443,\"gateway_port\":6784,\"admin_action\":\"add\"}" };
        var job: Job = .{
            .arena = .init(std.testing.allocator),
            .kind = .grant_transport_permission,
            .pref_path = pref_dir,
            .https_port = 443,
            .admin_https_port = 443,
            .admin_gateway_port = 6784,
            .admin_remove = removing,
            .runner = .{ .context = &server, .run_fn = FakeServer.run },
            .probe_hooks = hooks,
            .result_saved = saved,
        };
        defer job.arena.deinit();
        try job.run(std.testing.io, FakeServer.appWith("1.0.0"));
        // Only Linux has that password window.
        try std.testing.expectEqual(@as(usize, if (builtin.os.tag == .linux) 1 else 0), pk.pkexec_calls);
    }

    // Safety: without any note or prior_gateway_port, an unknown entry on 9999 MUST NOT invoke pkexec.
    var tmp_foreign = std.testing.tmpDir(.{});
    defer tmp_foreign.cleanup();
    const pref_foreign = try tmp_foreign.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_foreign);
    const saved_foreign: Saved = .{ .enabled = true, .revision = 5, .https_port = 443, .gateway_port = 6784 };
    try saveSaved(std.testing.io, std.testing.allocator, pref_foreign, &saved_foreign);
    var pk_foreign: RcPolkit = .{ .serve_json = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:9999\"}}}}}" };
    var probe_foreign: FakeProbe = .{};
    var hooks_foreign = probe_foreign.hooks();
    hooks_foreign.status_runner = .{ .context = &pk_foreign, .run_fn = RcPolkit.run };
    hooks_foreign.trusted_tailscale_path = "/usr/bin/tailscale";
    var server_foreign: FakeServer = .{ .term = .{ .exited = 1 }, .stdout = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_permission_denied\",\"https_port\":443,\"gateway_port\":6784,\"admin_action\":\"add\"}" };
    var job_foreign: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .grant_transport_permission,
        .pref_path = pref_foreign,
        .https_port = 443,
        .admin_https_port = 443,
        .admin_gateway_port = 6784,
        .admin_remove = false,
        .runner = .{ .context = &server_foreign, .run_fn = FakeServer.run },
        .probe_hooks = hooks_foreign,
        .result_saved = saved_foreign,
    };
    defer job_foreign.arena.deinit();
    try job_foreign.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), pk_foreign.pkexec_calls);
}

test "second window's Off survives first window ending at tailscale_permission_denied and runs real check" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);
    const on_saved: Saved = .{ .enabled = true, .revision = 1, .https_port = 443 };
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &on_saved);
    const Racing = struct {
        pref: []const u8,
        uninstall_calls: usize = 0,
        fn run(ctx: ?*anyopaque, _: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (argv.len >= 3 and std.mem.eql(u8, argv[2], "uninstall")) {
                self.uninstall_calls += 1;
                return .{ .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"service_uninstalled\",\"tailscale_cleanup\":\"missing\"}", .stderr = "", .term = .{ .exited = 0 } };
            }
            const off: Saved = .{ .enabled = false, .teardown_pending = true, .revision = 9, .https_port = 443 };
            try saveSaved(std.testing.io, std.testing.allocator, self.pref, &off);
            return .{ .stdout = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_permission_denied\",\"https_port\":443,\"gateway_port\":6783,\"admin_action\":\"add\"}", .stderr = "", .term = .{ .exited = 1 } };
        }
    };
    var racing: Racing = .{ .pref = pref_dir };
    var probe: FakeProbe = .{};
    var job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .enable,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &racing, .run_fn = Racing.run },
        .probe_hooks = probe.hooks(),
        .result_saved = on_saved,
    };
    defer job.arena.deinit();
    try job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    const disk = loadSaved(std.testing.io, std.testing.allocator, pref_dir);
    try std.testing.expect(!disk.enabled);
    try std.testing.expectEqual(@as(usize, 1), racing.uninstall_calls);
    try std.testing.expectEqual(OutcomeKind.uninstalled, job.outcome.?.kind);
}

test "chunked Tailscale serve-config is decoded by preflight and Funnel detection" {
    const a = std.testing.allocator;
    const status_ok = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}";
    const cfg = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}},\"AllowFunnel\":{\"box.ts.net:443\":true}}";
    const raw = try std.fmt.allocPrint(a, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n", .{ cfg.len, cfg });
    defer a.free(raw);
    try std.testing.expectEqual(AdminPreflight.safe, classifyAdminServePreflight(a, status_ok, raw, 443, 6783, true));
    try std.testing.expect(isFunnelEnabledForOrigin(a, raw, "https://box.ts.net", 443));
}

test "Fix 3: second window clicking Off while first window is running verde-server serve wins and tears down" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    const on_saved: Saved = .{ .enabled = true, .teardown_pending = false, .revision = 1, .https_port = 443 };
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &on_saved);

    const RacingRunner = struct {
        pref_path: []const u8,
        serve_calls: usize = 0,
        uninstall_calls: usize = 0,
        saw_gateway_port_on_uninstall: bool = false,

        fn run(ctx: ?*anyopaque, _: std.mem.Allocator, argv: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (argv.len >= 2 and std.mem.eql(u8, argv[1], "serve")) {
                self.serve_calls += 1;
                // Simulate Window B clicking Off while Window A's `verde-server serve` is running!
                const off_disk: Saved = .{ .enabled = false, .teardown_pending = true, .revision = 99, .https_port = 443 };
                try saveSaved(std.testing.io, std.testing.allocator, self.pref_path, &off_disk);
                return .{
                    .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"remote_access_ready\",\"origin\":\"https://box.ts.net\",\"https_port\":443,\"version\":\"1.0.0\",\"root\":\"/opt/verde\",\"data_dir\":\"/d\",\"state_dir\":\"/s\",\"release_file\":\"/s/desktop-gateway.json\",\"gateway_port\":6785,\"unit\":\"verde-web-desktop.service\",\"adopted\":false}",
                    .stderr = "",
                    .term = .{ .exited = 0 },
                };
            }
            self.uninstall_calls += 1;
            for (argv, 0..) |arg, i| {
                if (std.mem.eql(u8, arg, "--gateway-port") and i + 1 < argv.len and std.mem.eql(u8, argv[i + 1], "6785")) {
                    self.saw_gateway_port_on_uninstall = true;
                }
            }
            return .{
                .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"service_uninstalled\",\"tailscale_cleanup\":\"removed\"}",
                .stderr = "",
                .term = .{ .exited = 0 },
            };
        }
    };

    var racing: RacingRunner = .{ .pref_path = pref_dir };
    var fake_probe: FakeProbe = .{ .response_origin = "https://box.ts.net" };
    var job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .enable,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &racing, .run_fn = RacingRunner.run },
        .probe_hooks = fake_probe.hooks(),
        .result_saved = on_saved,
    };
    defer job.arena.deinit();
    try job.run(std.testing.io, FakeServer.appWith("1.0.0"));

    // Window A must NOT overwrite disk with enabled=true; Off wins and tears down!
    try std.testing.expectEqual(@as(usize, 1), racing.serve_calls);
    try std.testing.expectEqual(@as(usize, 1), racing.uninstall_calls);
    try std.testing.expect(racing.saw_gateway_port_on_uninstall);
    try std.testing.expectEqual(OutcomeKind.uninstalled, job.outcome.?.kind);
    const final_disk = loadSaved(std.testing.io, std.testing.allocator, pref_dir);
    try std.testing.expect(!final_disk.enabled);
    try std.testing.expect(!final_disk.teardown_pending);
}

test "trusted system tailscale resolver accepts only root-owned root-only-writable binaries in system folders" {
    const FakeFs = struct {
        target: []const u8 = "/usr/bin/tailscale",
        file_meta: TrustedFileMeta = .{ .is_file = true, .uid = 0, .mode = 0o755 },
        parent_meta: TrustedFileMeta = .{ .is_dir = true, .uid = 0, .mode = 0o755 },

        fn realpath(ctx: ?*anyopaque, a: std.mem.Allocator, path: []const u8) ?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (!std.mem.eql(u8, path, "/usr/bin/tailscale")) return null;
            return a.dupe(u8, self.target) catch null;
        }
        fn stat(ctx: ?*anyopaque, path: []const u8) ?TrustedFileMeta {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, path, self.target)) return self.file_meta;
            if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/usr") or std.mem.eql(u8, path, "/usr/bin")) return self.parent_meta;
            if (std.mem.startsWith(u8, path, "/home")) return .{ .is_dir = true, .uid = 1000, .mode = 0o755 };
            return null;
        }
    };

    // Valid root-owned 0755 binary in root-owned 0755 system directory.
    var ok_fs: FakeFs = .{};
    const resolved = resolveTrustedSystemTailscaleForLinux(std.testing.allocator, FakeFs.realpath, FakeFs.stat, &ok_fs);
    try std.testing.expect(resolved != null);
    defer std.testing.allocator.free(resolved.?);
    try std.testing.expectEqualStrings("/usr/bin/tailscale", resolved.?);

    // Rejects non-root owner.
    var bad_uid: FakeFs = .{ .file_meta = .{ .is_file = true, .uid = 1000, .mode = 0o755 } };
    try std.testing.expect(resolveTrustedSystemTailscaleForLinux(std.testing.allocator, FakeFs.realpath, FakeFs.stat, &bad_uid) == null);

    // Rejects group-writable or world-writable file.
    var bad_mode: FakeFs = .{ .file_meta = .{ .is_file = true, .uid = 0, .mode = 0o775 } };
    try std.testing.expect(resolveTrustedSystemTailscaleForLinux(std.testing.allocator, FakeFs.realpath, FakeFs.stat, &bad_mode) == null);

    // Rejects group-writable parent directory.
    var bad_parent: FakeFs = .{ .parent_meta = .{ .is_dir = true, .uid = 0, .mode = 0o775 } };
    try std.testing.expect(resolveTrustedSystemTailscaleForLinux(std.testing.allocator, FakeFs.realpath, FakeFs.stat, &bad_parent) == null);

    // Rejects symlink pointing into user home directory.
    var symlink_home: FakeFs = .{ .target = "/home/user/.local/bin/tailscale", .file_meta = .{ .is_file = true, .uid = 0, .mode = 0o755 } };
    try std.testing.expect(resolveTrustedSystemTailscaleForLinux(std.testing.allocator, FakeFs.realpath, FakeFs.stat, &symlink_home) == null);
}

test "clicking Off while a check is running saves Off to disk immediately before the check ends" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    var initial: Saved = .{ .enabled = true, .teardown_pending = false, .revision = 2, .https_port = 443 };
    initial.origin.set("https://box.ts.net");
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &initial);

    // Simulate an in-flight `.check` job by hanging until released.
    const SlowProbe = struct {
        release: std.atomic.Value(bool) = .init(false),
        fn get(ctx: ?*anyopaque, a: std.mem.Allocator, _: []const u8, _: i64) anyerror!HttpsResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            while (!self.release.load(.acquire)) clock.sleepMillis(2);
            return .{ .status = .ok, .body = try validMetadataJson("https://box.ts.net", TEST_RUNTIME_ID, a) };
        }
        fn runtimeId(_: ?*anyopaque, a: std.mem.Allocator, _: []const u8) anyerror![]const u8 {
            return a.dupe(u8, TEST_RUNTIME_ID);
        }
    };
    var slow: SlowProbe = .{};
    var fake_uninst: FakeServer = .{
        .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"service_uninstalled\",\"tailscale_cleanup\":\"removed\"}",
    };
    var state: State = .{
        .saved = initial,
        .desired_enabled = true,
        .status = .ready,
        .runner = .{ .context = &fake_uninst, .run_fn = FakeServer.run },
        .probe_hooks = .{
            .context = &slow,
            .local_runtime_id_fn = SlowProbe.runtimeId,
            .https_get_fn = SlowProbe.get,
        },
    };
    defer {
        slow.release.store(true, .release);
        state.deinit();
    }

    state.checkNow(pref_dir);
    try std.testing.expect(state.pending != null);

    // Click Off BEFORE the check ends.
    state.disable(pref_dir);
    try std.testing.expectEqual(QueuedToggle.disable, state.queued_toggle.?);

    // Disk MUST ALREADY record enabled=false, teardown_pending=true right at the click!
    const on_disk = loadSaved(std.testing.io, std.testing.allocator, pref_dir);
    try std.testing.expect(!on_disk.enabled);
    try std.testing.expect(on_disk.teardown_pending);
    try std.testing.expect(on_disk.revision > initial.revision);

    slow.release.store(true, .release);
}

test "second window waiting for Tailscale rereads saved Off choice under lock and refuses to re-publish" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    // Window A turned Remote connection Off on disk (revision 5).
    const off_saved: Saved = .{ .enabled = false, .teardown_pending = false, .revision = 5, .https_port = 443 };
    try saveSaved(std.testing.io, std.testing.allocator, pref_dir, &off_saved);

    // Window B had stale enabled=true (revision 3) while waiting for Tailscale sign-in.
    var fake_server: FakeServer = .{
        .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"remote_access_ready\",\"origin\":\"https://box.ts.net\",\"https_port\":443,\"version\":\"1.0.0\",\"root\":\"/opt/verde\",\"data_dir\":\"/d\",\"state_dir\":\"/s\",\"release_file\":\"/s/desktop-gateway.json\",\"gateway_port\":6783,\"unit\":\"verde-web-desktop.service\",\"adopted\":false}",
    };
    var fake_probe: FakeProbe = .{
        .response_origin = "https://box.ts.net",
        .tailscale_status_stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}",
    };
    var job_watch: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .watch_external,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &fake_server, .run_fn = FakeServer.run },
        .probe_hooks = fake_probe.hooks(),
        .result_saved = .{ .enabled = true, .revision = 3 },
    };
    defer job_watch.arena.deinit();
    try job_watch.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), fake_server.calls);
    try std.testing.expectEqual(OutcomeKind.uninstalled, job_watch.outcome.?.kind);

    // Also direct serveAndVerifyLocked stops without calling verde-server serve!
    var job_enable: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .enable,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &fake_server, .run_fn = FakeServer.run },
        .probe_hooks = fake_probe.hooks(),
        .result_saved = .{ .enabled = true, .revision = 3 },
    };
    defer job_enable.arena.deinit();
    try job_enable.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 0), fake_server.calls);
    try std.testing.expectEqual(OutcomeKind.uninstalled, job_enable.outcome.?.kind);
}

test "signed out during turn-off names the cause and finishes turning off automatically when Tailscale is back" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pref_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(pref_dir);

    var fake_signed_out: FakeServer = .{
        .stdout = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_not_logged_in\",\"error\":\"TailscaleNotLoggedIn\",\"message\":\"not logged in\"}",
        .term = .{ .exited = 1 },
    };
    var fake_probe_out: FakeProbe = .{
        .tailscale_status_stdout = "{\"BackendState\":\"NeedsLogin\",\"AuthURL\":\"https://login.tailscale.com/a/reauth\"}",
    };
    var job_off: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .disable,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &fake_signed_out, .run_fn = FakeServer.run },
        .probe_hooks = fake_probe_out.hooks(),
        .result_saved = .{ .enabled = true, .https_port = 443 },
    };
    defer job_off.arena.deinit();
    try job_off.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(OutcomeKind.blocked, job_off.outcome.?.kind);
    try std.testing.expectEqual(Reason.disable_transport_signed_out, job_off.outcome.?.reason);
    try std.testing.expectEqualStrings("https://login.tailscale.com/a/reauth", job_off.outcome.?.auth_url.slice());

    var state: State = .{};
    state.apply(.disable, job_off.result_saved, job_off.outcome, false, 10_000);
    try std.testing.expect(!state.switchOn());
    try std.testing.expectEqual(Status.not_working, state.status);
    try std.testing.expectEqual(Reason.disable_transport_signed_out, state.reason.?);
    try std.testing.expect(state.isWatchingExternalFix(10_000));

    // Once Tailscale is signed back in, watch_external finishes turn-off automatically!
    var fake_uninst: FakeServer = .{
        .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"service_uninstalled\",\"tailscale_cleanup\":\"removed\"}",
    };
    var fake_probe_back: FakeProbe = .{
        .tailscale_status_stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true}}",
    };
    var job_watch: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .watch_external,
        .pref_path = pref_dir,
        .https_port = 443,
        .runner = .{ .context = &fake_uninst, .run_fn = FakeServer.run },
        .probe_hooks = fake_probe_back.hooks(),
        .result_saved = state.saved,
    };
    defer job_watch.arena.deinit();
    try job_watch.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 1), fake_uninst.calls);
    try std.testing.expectEqual(OutcomeKind.uninstalled, job_watch.outcome.?.kind);
    state.apply(.watch_external, job_watch.result_saved, job_watch.outcome, false, 15_000);
    try std.testing.expectEqual(Status.off, state.status);
    try std.testing.expect(!state.saved.teardown_pending);
}

test "external_publish_remains maps to exact copy and Check again button; one missed check keeps originKeepingRecheck" {
    const json = "{\"schema_version\":1,\"ok\":false,\"code\":\"tailscale_external_publish_remains\",\"error\":\"TailscaleExternalPublishRemains\",\"message\":\"remains\"}";
    const parsed = parseOutput(std.testing.allocator, json, "", false);
    try std.testing.expectEqual(Reason.external_publish_remains, parsed.reason);
    try std.testing.expectEqualStrings(
        "Something else on this computer still publishes Verde's address in Tailscale.",
        reasonSummary(.tailscale, parsed.reason),
    );
    try std.testing.expectEqualStrings("Check again", actionLabel(.tailscale, parsed.reason).?);

    // One missed check keeps originKeepingRecheck() so an active QR code stays visible.
    var saved: Saved = .{ .enabled = true, .https_port = 443 };
    saved.origin.set("https://box.ts.net");
    var state: State = .{ .saved = saved, .desired_enabled = true, .status = .ready, .verified_generation = 1 };
    state.apply(.check, saved, Outcome.checkedFailed(.endpoint_unreachable, "blip"), false, 10_000);
    try std.testing.expectEqual(Status.checking, state.status);
    try std.testing.expect(state.origin() == null);
    try std.testing.expectEqualStrings("https://box.ts.net", state.originKeepingRecheck().?);

    // Second miss drops originKeepingRecheck().
    state.apply(.check, saved, Outcome.checkedFailed(.endpoint_unreachable, "still down"), false, 12_000);
    try std.testing.expectEqual(Status.not_working, state.status);
    try std.testing.expect(state.originKeepingRecheck() == null);
}

test "external fix watch checks on focus and every few seconds, one check at a time, and stops after timeout" {
    if (!supported) return error.SkipZigTest;
    const TestClock = struct {
        var sample: ClockSample = .{ .awake_ms = 10_000, .boot_ms = 10_000 };
        fn now() ClockSample {
            return sample;
        }
    };
    TestClock.sample = .{ .awake_ms = 10_000, .boot_ms = 10_000 };

    const WatchRunner = struct {
        status_stdout: []const u8,
        calls: std.atomic.Value(usize) = .init(0),
        fn run(ctx: ?*anyopaque, _: std.mem.Allocator, _: []const []const u8) anyerror!RunOutput {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = self.calls.fetchAdd(1, .monotonic);
            return .{ .stdout = self.status_stdout, .stderr = "", .term = .{ .exited = 0 } };
        }
    };
    var watch_runner: WatchRunner = .{
        .status_stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true}}",
    };
    var state: State = .{
        .desired_enabled = true,
        .status = .not_working,
        .reason = .https_disabled,
        .clock_fn = TestClock.now,
        .probe_hooks = .{ .status_runner = .{ .context = &watch_runner, .run_fn = WatchRunner.run } },
    };
    state.pref_path.set("/tmp/unused");
    defer state.deinit();

    // Without clicking an external fix button, window focus does nothing.
    try std.testing.expect(!state.onWindowFocusGained("/tmp/unused"));
    try std.testing.expect(state.pending == null);

    // Clicking "Open Tailscale settings" arms the bounded watch.
    state.beginExternalFixWatch("/tmp/unused");
    try std.testing.expect(state.isWatchingExternalFix(10_000));

    // Returning focus triggers one immediate check (without flickering status away from Not working).
    try std.testing.expect(state.onWindowFocusGained("/tmp/unused"));
    try std.testing.expect(state.pending != null);
    try std.testing.expectEqual(Kind.watch_external, state.pending.?.kind);
    try std.testing.expectEqual(Status.not_working, state.status);

    // Another focus event while the check is running never spawns a second check; it only queues one.
    const first_job = state.pending.?;
    try std.testing.expect(!state.onWindowFocusGained("/tmp/unused"));
    try std.testing.expectEqual(first_job, state.pending.?);
    try std.testing.expect(state.recheck_queued);

    while (!first_job.done.load(.acquire)) clock.sleepMillis(2);
    // poll joins the first job and immediately dispatches the single queued follow-up.
    _ = state.poll();
    try std.testing.expect(state.pending != null);
    const second_job = state.pending.?;
    while (!second_job.done.load(.acquire)) clock.sleepMillis(2);
    _ = state.poll();
    try std.testing.expect(state.pending == null);
    try std.testing.expectEqual(Status.not_working, state.status);
    try std.testing.expectEqual(Reason.https_disabled, state.reason.?);

    // Advancing 3 seconds fires one periodic watch check automatically.
    const calls_before = watch_runner.calls.load(.monotonic);
    TestClock.sample = .{ .awake_ms = 13_000, .boot_ms = 13_000 };
    _ = state.poll();
    try std.testing.expect(state.pending != null);
    while (!state.pending.?.done.load(.acquire)) clock.sleepMillis(2);
    _ = state.poll();
    try std.testing.expectEqual(calls_before + 1, watch_runner.calls.load(.monotonic));

    // Once the bounded window expires, polling and focus no longer spawn checks.
    TestClock.sample = .{ .awake_ms = 10_000 + EXTERNAL_WATCH_WINDOW_MS + 1_000, .boot_ms = 10_000 + EXTERNAL_WATCH_WINDOW_MS + 1_000 };
    _ = state.poll();
    try std.testing.expect(state.pending == null);
    try std.testing.expect(!state.onWindowFocusGained("/tmp/unused"));
    try std.testing.expect(state.pending == null);
}

test "external fix watch finishes setup automatically once Tailscale HTTPS Certificates are turned on" {
    if (!supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var fake_server: FakeServer = .{
        .stdout = "{\"schema_version\":1,\"ok\":true,\"code\":\"remote_access_ready\",\"origin\":\"https://box.ts.net:8443\",\"https_port\":8443,\"version\":\"1.0.0\",\"root\":\"/opt/verde\",\"data_dir\":\"/d\",\"state_dir\":\"/s\",\"release_file\":\"/s/desktop-gateway.json\",\"gateway_port\":6783,\"unit\":\"verde-web-desktop.service\",\"adopted\":false}",
    };
    var fake_probe: FakeProbe = .{
        .response_origin = "https://box.ts.net:8443",
        .tailscale_status_stdout = "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}",
    };
    var job: Job = .{
        .arena = .init(std.testing.allocator),
        .kind = .watch_external,
        .pref_path = root,
        .https_port = DEFAULT_HTTPS_PORT,
        .runner = .{ .context = &fake_server, .run_fn = FakeServer.run },
        .probe_hooks = fake_probe.hooks(),
        .result_saved = .{},
    };
    defer job.arena.deinit();
    try job.run(std.testing.io, FakeServer.appWith("1.0.0"));
    try std.testing.expectEqual(@as(usize, 1), fake_server.calls);
    try std.testing.expectEqual(OutcomeKind.ready, job.outcome.?.kind);
    try std.testing.expectEqual(@as(u16, 8443), job.outcome.?.https_port);

    var state: State = .{ .desired_enabled = true, .status = .not_working, .reason = .https_disabled, .external_watch_until_awake_ms = 200_000 };
    state.apply(.watch_external, job.result_saved, job.outcome, false, 15_000);
    try std.testing.expectEqual(Status.ready, state.status);
    try std.testing.expectEqual(@as(i64, 0), state.external_watch_until_awake_ms);
    try std.testing.expectEqualStrings("https://box.ts.net:8443", state.origin().?);
}

test "pending disable watch slows down after the initial watch window expires" {
    if (!supported) return error.SkipZigTest;
    var state: State = .{ .desired_enabled = false, .status = .not_working };
    const stopped: Outcome = .{ .kind = .blocked, .reason = .disable_transport_stopped };

    // Initial disable arms the short watch window.
    state.apply(.disable, .{}, stopped, false, 10_000);
    const initial_until = state.external_watch_until_awake_ms;
    try std.testing.expectEqual(@as(i64, 10_000 + EXTERNAL_WATCH_WINDOW_MS), initial_until);

    // Subsequent watch_external results after the window expires do NOT re-arm it,
    // so polling drops to PERIODIC_CHECK_INTERVAL_MS (60 s).
    const after_window = initial_until + 1_000;
    state.apply(.watch_external, .{}, stopped, false, after_window);
    try std.testing.expectEqual(initial_until, state.external_watch_until_awake_ms);
    try std.testing.expect(state.external_watch_until_awake_ms <= after_window);
}
