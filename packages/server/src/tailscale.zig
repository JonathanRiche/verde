//! Conservative Tailscale Serve discovery and configuration.

const std = @import("std");
const builtin = @import("builtin");

pub const DEFAULT_HTTPS_PORT: u16 = 443;
/// Candidate HTTPS ports tried automatically when the preferred Tailscale Serve
/// port is already occupied by another app. Tailscale Serve allows any valid
/// TCP port 1–65535 for HTTPS; we try 443 first, then 8443 (also discovered by
/// Nearby machines), then 10000 (the third Funnel-compatible port), then
/// consecutive ports 8444–8463.
pub const AUTO_HTTPS_FALLBACK_PORTS = [_]u16{
    DEFAULT_HTTPS_PORT,
    8443,
    10000,
    8444,
    8445,
    8446,
    8447,
    8448,
    8449,
    8450,
    8451,
    8452,
    8453,
    8454,
    8455,
    8456,
    8457,
    8458,
    8459,
    8460,
    8461,
    8462,
    8463,
};
pub const STATE_FILE = "tailscale-serve.json";
/// Dedicated ownership note for the desktop Remote connection switch so it
/// never shares state with a separately installed `verde-server` service.
pub const DESKTOP_STATE_FILE = "desktop-tailscale-serve.json";
pub const DESKTOP_OWNER = "desktop_switch";
pub const LOCK_FILE = "tailscale-serve.lock";
/// Maximum compare-and-set retries when another app modifies Tailscale Serve
/// between our read and write.
pub const MAX_CAS_RETRIES: usize = 4;
/// Hard deadline for any `tailscale` subprocess or LocalAPI HTTP call so
/// setup and status probes can never hang indefinitely.
pub const COMMAND_TIMEOUT_MS: i64 = 15_000;
/// Bundled CLI inside Tailscale's macOS app (both Standalone and Mac App Store
/// variants) used when the user has not run "Install CLI".
pub const MACOS_APP_CLI_PATH = "/Applications/Tailscale.app/Contents/MacOS/Tailscale";
const MACOS_STANDARD_BIN_DIRS = [_][]const u8{ "/opt/homebrew/bin", "/usr/local/bin" };

/// Resolves the `tailscale` CLI executable: `tailscale` on `PATH` first
/// (including standard macOS Homebrew/local bin dirs), falling back on macOS
/// to `/Applications/Tailscale.app/Contents/MacOS/Tailscale` (and
/// `$HOME/Applications/Tailscale.app/Contents/MacOS/Tailscale`).
pub fn resolveCli(io: std.Io, allocator: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    const Ctx = struct { io: std.Io };
    var ctx: Ctx = .{ .io = io };
    return resolveCliForOs(builtin.os.tag, allocator, env.get("PATH"), env.get("HOME"), isExecutableFile, &ctx);
}

pub fn resolveCliForOs(
    os_tag: std.Target.Os.Tag,
    allocator: std.mem.Allocator,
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
            const candidate = try std.fs.path.join(allocator, &.{ trimmed, "tailscale" });
            if (is_exec(ctx, candidate)) return candidate;
            allocator.free(candidate);
        }
    }
    if (os_tag == .macos) {
        for (MACOS_STANDARD_BIN_DIRS) |dir| {
            const candidate = try std.fs.path.join(allocator, &.{ dir, "tailscale" });
            if (is_exec(ctx, candidate)) return candidate;
            allocator.free(candidate);
        }
        if (is_exec(ctx, MACOS_APP_CLI_PATH)) return try allocator.dupe(u8, MACOS_APP_CLI_PATH);
        if (home) |home_dir| {
            if (home_dir.len > 0) {
                const user_app = try std.fs.path.join(allocator, &.{ home_dir, "Applications", "Tailscale.app", "Contents", "MacOS", "Tailscale" });
                if (is_exec(ctx, user_app)) return user_app;
                allocator.free(user_app);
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

fn processEnviron() std.process.Environ {
    if (builtin.os.tag == .windows) return .{ .block = .global };
    return .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
}

pub const LifecycleLock = struct {
    file: std.Io.File,

    pub fn acquire(io: std.Io, state_dir: []const u8) !LifecycleLock {
        std.Io.Dir.cwd().createDirPath(io, state_dir) catch
            return error.TailscaleLifecycleLockFailed;
        if (builtin.os.tag != .windows and std.posix.mode_t != u0) {
            std.Io.Dir.cwd().setFilePermissions(io, state_dir, @fromBackingInt(@intCast(0o700)), .{ .follow_symlinks = false }) catch
                return error.TailscaleLifecycleLockFailed;
        }
        const dir = std.Io.Dir.openDirAbsolute(io, state_dir, .{}) catch
            return error.TailscaleLifecycleLockFailed;
        defer dir.close(io);
        const file = dir.createFile(io, LOCK_FILE, .{
            .read = true,
            .truncate = false,
            .lock = .exclusive,
            .permissions = @fromBackingInt(@intCast(0o600)),
        }) catch return error.TailscaleLifecycleLockFailed;
        return .{ .file = file };
    }

    pub fn deinit(self: *LifecycleLock, io: std.Io) void {
        self.file.unlock(io);
        self.file.close(io);
        self.* = undefined;
    }
};

pub const ListenerState = enum { available, matching, collision };

pub const CommandResult = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *CommandResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
        self.* = undefined;
    }
};

pub const Runner = struct {
    context: *anyopaque,
    run_fn: *const fn (*anyopaque, std.mem.Allocator, []const []const u8) anyerror!CommandResult,
    cas_fn: ?*const fn (*anyopaque, std.mem.Allocator, []const u8, []const u8) anyerror![]u8 = null,

    pub fn run(self: Runner, allocator: std.mem.Allocator, argv: []const []const u8) !CommandResult {
        return self.run_fn(self.context, allocator, argv);
    }

    pub fn compareAndSetServeConfig(self: Runner, allocator: std.mem.Allocator, etag: []const u8, config: []const u8) ![]u8 {
        const cas_fn = self.cas_fn orelse return error.TailscaleServeCasUnavailable;
        return cas_fn(self.context, allocator, etag, config);
    }
};

pub const SystemRunner = struct {
    io: std.Io,
    timeout_ms: i64 = COMMAND_TIMEOUT_MS,

    pub fn runner(self: *SystemRunner) Runner {
        return .{ .context = self, .run_fn = run, .cas_fn = compareAndSetServeConfig };
    }

    fn run(context: *anyopaque, allocator: std.mem.Allocator, argv: []const []const u8) !CommandResult {
        const self: *SystemRunner = @ptrCast(@alignCast(context));
        var resolved_cli: ?[]u8 = null;
        defer if (resolved_cli) |path| allocator.free(path);
        var rewritten_argv: ?[][]const u8 = null;
        defer if (rewritten_argv) |slice| allocator.free(slice);
        var env_map: ?std.process.Environ.Map = null;
        defer if (env_map) |*map| map.deinit();

        var effective_argv = argv;
        if (argv.len > 0 and std.mem.eql(u8, argv[0], "tailscale")) {
            env_map = try std.process.Environ.createMap(processEnviron(), allocator);
            // Force CLI mode for macOS's dual-purpose Tailscale.app binary so
            // non-interactive spawns never launch the GUI app or hang.
            try env_map.?.put("TAILSCALE_BE_CLI", "1");
            resolved_cli = (try resolveCli(self.io, allocator, &env_map.?)) orelse return error.TailscaleCliMissing;
            rewritten_argv = try allocator.dupe([]const u8, argv);
            rewritten_argv.?[0] = resolved_cli.?;
            effective_argv = rewritten_argv.?;
        }

        const result = std.process.run(allocator, self.io, .{
            .argv = effective_argv,
            .environ_map = if (env_map) |*map| map else null,
            .stdout_limit = .limited(1024 * 1024),
            .stderr_limit = .limited(256 * 1024),
            .timeout = .{ .deadline = .fromNow(self.io, .{ .raw = .fromMilliseconds(self.timeout_ms), .clock = .awake }) },
        }) catch |err| switch (err) {
            error.Timeout => return error.TailscaleTimedOut,
            else => return err,
        };
        return .{
            .code = switch (result.term) {
                .exited => |code| code,
                else => 1,
            },
            .stdout = result.stdout,
            .stderr = result.stderr,
        };
    }

    fn runLocalCredentials(self: *SystemRunner, allocator: std.mem.Allocator) !CommandResult {
        return run(self, allocator, &.{ "tailscale", "debug", "local-creds" });
    }

    fn compareAndSetServeConfig(context: *anyopaque, allocator: std.mem.Allocator, etag: []const u8, config: []const u8) ![]u8 {
        const self: *SystemRunner = @ptrCast(@alignCast(context));
        if (!validEtag(etag)) return error.InvalidTailscaleStatus;
        // On Windows this command starts a persistent proxy and does not exit.
        if (builtin.os.tag == .windows) return error.TailscaleServeCasUnavailable;

        var credentials = self.runLocalCredentials(allocator) catch |err| switch (err) {
            error.TailscaleTimedOut => return error.TailscaleTimedOut,
            else => return error.TailscaleServeCasUnavailable,
        };
        defer {
            std.crypto.secureZero(u8, credentials.stdout);
            credentials.deinit(allocator);
        }
        if (credentials.code != 0) {
            if (isPermissionDeniedText(credentials.stderr) or isPermissionDeniedText(credentials.stdout)) {
                return error.TailscalePermissionDenied;
            }
            return error.TailscaleServeCasUnavailable;
        }
        if (credentials.stdout.len > 16 * 1024) return error.TailscaleServeCasUnavailable;
        const endpoint = parseLocalApiEndpoint(credentials.stdout) catch
            return error.TailscaleServeCasUnavailable;
        var authorization: ?[]u8 = null;
        defer if (authorization) |value| {
            std.crypto.secureZero(u8, value);
            allocator.free(value);
        };
        var host_buffer: [32]u8 = undefined;
        var host_header: []const u8 = "local-tailscaled.sock";
        if (endpoint == .authenticated_localhost) {
            const local = endpoint.authenticated_localhost;
            authorization = basicAuthorization(allocator, local.token) catch
                return error.TailscaleServeCasUnavailable;
            host_header = std.fmt.bufPrint(&host_buffer, "localhost:{d}", .{local.port}) catch
                return error.TailscaleServeCasUnavailable;
        }

        const response = try postServeConfigWithDeadline(allocator, endpoint, host_header, authorization, etag, config);
        defer allocator.free(response);
        const status = httpStatus(response) orelse return error.TailscaleServeConfigureFailed;
        try validateCasResponse(status, response);

        // The POST response has no ETag. Verify the complete stored config and
        // capture its checksum before treating the mutation as owned.
        var verify = try run(context, allocator, &.{ "tailscale", "debug", "localapi", "--v", "serve-config" });
        defer verify.deinit(allocator);
        if (verify.code != 0) return error.TailscaleServePostwriteUnverified;
        const snapshot = parseServeSnapshot(verify.stdout) catch
            return error.TailscaleServePostwriteUnverified;
        if (!jsonEquivalent(allocator, config, snapshot.config)) {
            return error.TailscaleServePostwriteUnverified;
        }
        return allocator.dupe(u8, snapshot.etag);
    }

    fn postServeConfigWithDeadline(
        allocator: std.mem.Allocator,
        endpoint: LocalApiEndpoint,
        host_header: []const u8,
        authorization: ?[]const u8,
        etag: []const u8,
        config: []const u8,
    ) ![]u8 {
        var threaded: std.Io.Threaded = .init(allocator, .{});
        defer threaded.deinit();
        const SelectResult = union(enum) {
            post: anyerror![]u8,
            timeout: std.Io.Cancelable!void,
        };
        var select_buffer: [2]SelectResult = undefined;
        var select = std.Io.Select(SelectResult).init(threaded.io(), &select_buffer);
        select.async(.post, postServeConfigSync, .{ threaded.io(), allocator, endpoint, host_header, authorization, etag, config });
        select.async(.timeout, std.Io.sleep, .{ threaded.io(), .fromMilliseconds(COMMAND_TIMEOUT_MS), .awake });
        defer select.cancelDiscard();
        return switch (try select.await()) {
            .post => |post_result| post_result,
            .timeout => |timeout_result| {
                try timeout_result;
                return error.TailscaleTimedOut;
            },
        };
    }

    fn postServeConfigSync(
        io: std.Io,
        allocator: std.mem.Allocator,
        endpoint: LocalApiEndpoint,
        host_header: []const u8,
        authorization: ?[]const u8,
        etag: []const u8,
        config: []const u8,
    ) anyerror![]u8 {
        var stream = switch (endpoint) {
            .unix_socket => |socket_path| blk: {
                const address = std.Io.net.UnixAddress.init(socket_path) catch
                    return error.TailscaleServeCasUnavailable;
                break :blk address.connect(io) catch return error.TailscaleServeCasUnavailable;
            },
            .authenticated_localhost => |local| blk: {
                const address = std.Io.net.IpAddress.parse("127.0.0.1", local.port) catch
                    return error.TailscaleServeCasUnavailable;
                break :blk address.connect(io, .{
                    .mode = .stream,
                    .protocol = null,
                    .timeout = .none,
                }) catch return error.TailscaleServeCasUnavailable;
            },
        };
        defer stream.close(io);

        var write_buffer: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &write_buffer);
        var writer = stream.writer(io, &write_buffer);
        try writer.interface.print(
            "POST /localapi/v0/serve-config HTTP/1.1\r\n" ++
                "Host: {s}\r\n" ++
                "Content-Type: application/json\r\n" ++
                "If-Match: {s}\r\n" ++
                "Content-Length: {d}\r\n",
            .{ host_header, etag, config.len },
        );
        if (authorization) |value| {
            try writer.interface.print("Authorization: Basic {s}\r\n", .{value});
        }
        try writer.interface.writeAll("Connection: close\r\n\r\n");
        try writer.interface.writeAll(config);
        try writer.interface.flush();

        var read_buffer: [8192]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        return reader.interface.allocRemaining(allocator, .limited(1024 * 1024)) catch
            return error.TailscaleServeConfigureFailed;
    }
};

pub const Prepared = struct {
    allocator: std.mem.Allocator,
    origin: []u8,
    listener_url: []u8,
    target: []u8,
    current_target: ?[]u8,
    etag: []u8,
    desired_config: ?[]u8,
    owned_etag: ?[]u8 = null,
    handler_count: usize,
    https_port: u16,
    state: ListenerState,
    /// When Verde moved to a new port because the old entry could not be
    /// removed safely (e.g. another path was added beside `/`), keep the old
    /// entry recorded in `tailscale-serve.json` until it is gone.
    retained_previous: ?IntentEntry = null,
    /// Set by desktop only right after a narrow `pkexec tailscale serve --bg`
    /// command added Verde's own entry so `writeIntent` records `verde_owned = true`.
    claim_owned: bool = false,
    /// True when the current hostname's entry ALREADY matches our target in
    /// the live Serve config and only stripping an old renamed hostname made
    /// `state == .available`. Lets non-operators accept the new entry and keep
    /// the old one recorded in `previous` instead of looping endlessly on pkexec.
    current_already_matches: bool = false,
    /// When `prior_stripped` tried to remove an old renamed entry via CAS,
    /// holds that entry so if CAS is denied we can still retain it as `previous`.
    stripped_prior: ?IntentEntry = null,

    pub fn deinit(self: *Prepared) void {
        self.allocator.free(self.origin);
        self.allocator.free(self.listener_url);
        self.allocator.free(self.target);
        if (self.current_target) |value| self.allocator.free(value);
        self.allocator.free(self.etag);
        if (self.desired_config) |value| self.allocator.free(value);
        if (self.owned_etag) |value| self.allocator.free(value);
        if (self.retained_previous) |prev| {
            self.allocator.free(prev.origin);
            self.allocator.free(prev.target);
        }
        if (self.stripped_prior) |prev| {
            self.allocator.free(prev.origin);
            self.allocator.free(prev.target);
        }
        self.* = undefined;
    }
};

pub const DiagnosticCode = enum {
    tailscale_serve_available,
    tailscale_serve_matching,
    tailscale_serve_collision,
};

pub const Diagnostic = struct {
    schema_version: u32 = 1,
    ok: bool,
    code: DiagnosticCode,
    state: ListenerState,
    endpoint: []const u8,
    requested_target: []const u8,
    current_target: ?[]const u8,
    handler_count: usize,
    https_port: u16,
    safe_to_configure: bool,
    suggested_https_port: ?u16 = null,
    recovery_choices: []const []const u8 = &.{},
};

pub fn diagnostic(prepared: Prepared) Diagnostic {
    return switch (prepared.state) {
        .available => .{
            .ok = true,
            .code = .tailscale_serve_available,
            .state = .available,
            .endpoint = prepared.listener_url,
            .requested_target = prepared.target,
            .current_target = prepared.current_target,
            .handler_count = prepared.handler_count,
            .https_port = prepared.https_port,
            .safe_to_configure = true,
        },
        .matching => .{
            .ok = true,
            .code = .tailscale_serve_matching,
            .state = .matching,
            .endpoint = prepared.listener_url,
            .requested_target = prepared.target,
            .current_target = prepared.current_target,
            .handler_count = prepared.handler_count,
            .https_port = prepared.https_port,
            .safe_to_configure = true,
        },
        .collision => .{
            .ok = false,
            .code = .tailscale_serve_collision,
            .state = .collision,
            .endpoint = prepared.listener_url,
            .requested_target = prepared.target,
            .current_target = prepared.current_target,
            .handler_count = prepared.handler_count,
            .https_port = prepared.https_port,
            .safe_to_configure = false,
            .suggested_https_port = if (prepared.https_port == 8443) 8444 else 8443,
            .recovery_choices = &.{
                "choose_alternate_https_port",
                "keep_existing_listener_and_use_ssh",
                "remove_existing_listener_manually_after_verifying_ownership",
            },
        },
    };
}

pub const IntentEntry = struct {
    origin: []const u8,
    target: []const u8,
    https_port: u16 = DEFAULT_HTTPS_PORT,
};

pub const Intent = struct {
    schema_version: u32 = 1,
    origin: []const u8,
    target: []const u8,
    https_port: u16 = DEFAULT_HTTPS_PORT,
    verde_owned: bool,
    /// Identifies the owner that wrote this note (e.g. `"desktop_switch"`).
    /// Standalone `verde-server` leaves this null; the desktop switch treats
    /// unowned legacy `tailscale-serve.json` notes as foreign unless verified
    /// by matching desktop gateway state.
    owner: ?[]const u8 = null,
    /// True when Verde asked the user / administrator to add this entry (for
    /// example after `TailscalePermissionDenied`) and has not finished verifying
    /// it yet. Kept on disk so turning off or retrying never forgets it or
    /// misclassifies it as foreign.
    requested: bool = false,
    owned_etag: ?[]const u8 = null,
    /// When Verde replaces an earlier owned entry (port change or Tailscale
    /// computer rename), records the previous entry until replacement finishes
    /// so a crash mid-switch can still clean up whichever entry exists.
    previous: ?IntentEntry = null,
};

/// Verifies login, HTTPS certificate support, discovers the stable MagicDNS
/// name, and refuses to alter a non-Verde Serve configuration. No command is
/// evaluated by a shell.
pub fn prepare(allocator: std.mem.Allocator, runner: Runner, gateway_port: u16, https_port: u16) !Prepared {
    return prepareWithOwned(allocator, runner, gateway_port, https_port, null);
}

pub const OwnedPrior = struct {
    origin: []const u8,
    target: []const u8,
    https_port: u16,
    owned_etag: ?[]const u8 = null,
    previous: ?IntentEntry = null,
};

pub fn readSavedIntent(io: std.Io, allocator: std.mem.Allocator, state_dir: []const u8) !?std.json.Parsed(Intent) {
    return readSavedIntentFromFile(io, allocator, state_dir, STATE_FILE);
}

pub fn readDesktopSavedIntent(io: std.Io, allocator: std.mem.Allocator, state_dir: []const u8) !?std.json.Parsed(Intent) {
    return readSavedIntentFromFile(io, allocator, state_dir, DESKTOP_STATE_FILE);
}

pub fn readSavedIntentFromFile(io: std.Io, allocator: std.mem.Allocator, state_dir: []const u8, file_name: []const u8) !?std.json.Parsed(Intent) {
    const dir = std.Io.Dir.openDirAbsolute(io, state_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(io);
    const encoded = dir.readFileAlloc(io, file_name, allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(encoded);
    var parsed = std.json.parseFromSlice(Intent, allocator, encoded, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch return null;
    if (parsed.value.schema_version != 1 or parsed.value.https_port == 0) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

/// Like `prepare`, but when Verde's own prior Serve mapping (verified by exact
/// ETag, origin, and target) points to an earlier gateway port, allows updating
/// that Verde-owned mapping to the newly chosen free gateway port.
pub fn prepareWithOwned(
    allocator: std.mem.Allocator,
    runner: Runner,
    gateway_port: u16,
    https_port: u16,
    owned_prior: ?OwnedPrior,
) !Prepared {
    return prepareInternal(allocator, runner, gateway_port, https_port, owned_prior, false);
}

/// Like `prepareWithOwned`, but if the preferred HTTPS port is held by another
/// app, leaves that app's Serve entry untouched and automatically selects the
/// next free port Tailscale Serve allows (`AUTO_HTTPS_FALLBACK_PORTS`). Returns
/// `.collision` only when none of the candidate ports are free.
pub fn prepareAutoPort(
    allocator: std.mem.Allocator,
    runner: Runner,
    gateway_port: u16,
    preferred_https_port: u16,
    owned_prior: ?OwnedPrior,
) !Prepared {
    return prepareInternal(allocator, runner, gateway_port, preferred_https_port, owned_prior, true);
}

fn prepareInternal(
    allocator: std.mem.Allocator,
    runner: Runner,
    gateway_port: u16,
    preferred_https_port: u16,
    owned_prior: ?OwnedPrior,
    auto_fallback: bool,
) !Prepared {
    if (gateway_port == 0 or preferred_https_port == 0) return error.InvalidPort;
    var version = runner.run(allocator, &.{ "tailscale", "version" }) catch |err| switch (err) {
        error.TailscaleTimedOut => return error.TailscaleTimedOut,
        else => return error.TailscaleCliMissing,
    };
    defer version.deinit(allocator);
    if (version.code != 0) return error.TailscaleCliUnavailable;

    var status = try runner.run(allocator, &.{ "tailscale", "status", "--json" });
    defer status.deinit(allocator);
    if (status.code != 0) return error.TailscaleNotRunning;
    const dns_name = try magicDnsName(allocator, status.stdout, true);
    defer allocator.free(dns_name);
    const target = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}", .{gateway_port});
    defer allocator.free(target);

    var serve = try runner.run(allocator, &.{ "tailscale", "debug", "localapi", "--v", "serve-config" });
    defer serve.deinit(allocator);
    if (serve.code != 0) {
        if (isPermissionDeniedText(serve.stderr) or isPermissionDeniedText(serve.stdout)) {
            return error.TailscalePermissionDenied;
        }
        return error.TailscaleServeStatusFailed;
    }
    const snapshot = try parseServeSnapshot(serve.stdout);

    // If Verde owns a prior Serve entry (recognized by its saved address, port,
    // and target — never a stale global ETag), check whether it still exists in
    // the live config. If Funnel was turned on for Verde's own entry, refuse to
    // treat it as Ready; otherwise strip the old entry from our working copy so
    // local port changes, HTTPS port changes, and Tailscale machine renames
    // replace Verde's own entry cleanly in one atomic CAS write while leaving
    // every other app's entries untouched.
    var stripped_prior_config: ?[]u8 = null;
    defer if (stripped_prior_config) |buf| allocator.free(buf);
    var prior_stripped = false;
    var stripped_prior_entry: ?IntentEntry = null;
    errdefer if (stripped_prior_entry) |prev| {
        allocator.free(prev.origin);
        allocator.free(prev.target);
    };
    var retained_previous: ?IntentEntry = null;
    errdefer if (retained_previous) |prev| {
        allocator.free(prev.origin);
        allocator.free(prev.target);
    };
    if (owned_prior) |prior| {
        if (originToAuthorityAlloc(allocator, prior.origin, prior.https_port)) |prior_authority| {
            defer allocator.free(prior_authority);
            switch (try classifyOwnedEntry(allocator, snapshot.config, prior_authority, prior.target)) {
                .matching_funnel => return error.TailscaleFunnelEnabled,
                .matching => {
                    const current_preferred_origin = if (preferred_https_port == DEFAULT_HTTPS_PORT)
                        try std.fmt.allocPrint(allocator, "https://{s}", .{dns_name})
                    else
                        try std.fmt.allocPrint(allocator, "https://{s}:{d}", .{ dns_name, preferred_https_port });
                    defer allocator.free(current_preferred_origin);
                    const exact_same = prior.https_port == preferred_https_port and
                        std.mem.eql(u8, prior.origin, current_preferred_origin) and
                        std.mem.eql(u8, prior.target, target);
                    if (!exact_same) {
                        stripped_prior_config = try buildRemovedServeConfig(allocator, snapshot.config, prior_authority);
                        prior_stripped = true;
                        stripped_prior_entry = .{
                            .origin = try allocator.dupe(u8, prior.origin),
                            .target = try allocator.dupe(u8, prior.target),
                            .https_port = prior.https_port,
                        };
                    }
                },
                .mixed_with_ours => {
                    // Another path or extra Tailscale field shares Verde's old
                    // entry, so we cannot strip it without harming that other
                    // config. Retain it in `tailscale-serve.json` when Verde
                    // moves to another port so Off never forgets it until gone.
                    retained_previous = .{
                        .origin = try allocator.dupe(u8, prior.origin),
                        .target = try allocator.dupe(u8, prior.target),
                        .https_port = prior.https_port,
                    };
                },
                .missing, .foreign_only => {},
            }
        } else |_| {}
        if (retained_previous == null) {
            if (prior.previous) |old_prev| {
                if (originToAuthorityAlloc(allocator, old_prev.origin, old_prev.https_port)) |old_auth| {
                    defer allocator.free(old_auth);
                    const prev_state = classifyOwnedEntry(allocator, stripped_prior_config orelse snapshot.config, old_auth, old_prev.target) catch .missing;
                    if (prev_state == .matching or prev_state == .matching_funnel or prev_state == .mixed_with_ours) {
                        retained_previous = .{
                            .origin = try allocator.dupe(u8, old_prev.origin),
                            .target = try allocator.dupe(u8, old_prev.target),
                            .https_port = old_prev.https_port,
                        };
                    }
                } else |_| {}
            }
        }
    }
    const working_config = stripped_prior_config orelse snapshot.config;

    var candidates_buf: [AUTO_HTTPS_FALLBACK_PORTS.len + 1]u16 = undefined;
    var candidate_count: usize = 0;
    candidates_buf[candidate_count] = preferred_https_port;
    candidate_count += 1;
    if (auto_fallback) {
        for (AUTO_HTTPS_FALLBACK_PORTS) |port| {
            if (port == preferred_https_port) continue;
            candidates_buf[candidate_count] = port;
            candidate_count += 1;
        }
    }

    var first_collision: ?Prepared = null;
    errdefer if (first_collision) |*c| c.deinit();

    for (candidates_buf[0..candidate_count]) |https_port| {
        const origin = if (https_port == DEFAULT_HTTPS_PORT)
            try std.fmt.allocPrint(allocator, "https://{s}", .{dns_name})
        else
            try std.fmt.allocPrint(allocator, "https://{s}:{d}", .{ dns_name, https_port });
        errdefer allocator.free(origin);
        const listener_url = try std.fmt.allocPrint(allocator, "https://{s}:{d}", .{ dns_name, https_port });
        errdefer allocator.free(listener_url);
        const authority = try std.fmt.allocPrint(allocator, "{s}:{d}", .{ dns_name, https_port });
        defer allocator.free(authority);

        // If our exact target already sits at this authority with Funnel enabled,
        // report TailscaleFunnelEnabled instead of silently moving or claiming Ready.
        if ((try classifyOwnedEntry(allocator, working_config, authority, target)) == .matching_funnel) {
            return error.TailscaleFunnelEnabled;
        }

        const classification = try classifyServeStatus(allocator, working_config, authority, target);
        errdefer if (classification.current_target) |value| allocator.free(value);

        if (classification.state == .collision) {
            if (first_collision == null) {
                const etag_copy = try allocator.dupe(u8, snapshot.etag);
                errdefer allocator.free(etag_copy);
                const target_copy = try allocator.dupe(u8, target);
                errdefer allocator.free(target_copy);
                first_collision = .{
                    .allocator = allocator,
                    .origin = origin,
                    .listener_url = listener_url,
                    .target = target_copy,
                    .current_target = classification.current_target,
                    .etag = etag_copy,
                    .desired_config = null,
                    .owned_etag = null,
                    .handler_count = classification.handler_count,
                    .https_port = https_port,
                    .state = .collision,
                };
            } else {
                allocator.free(origin);
                allocator.free(listener_url);
                if (classification.current_target) |value| allocator.free(value);
            }
            continue;
        }

        if (first_collision) |*c| {
            c.deinit();
            first_collision = null;
        }
        const etag = try allocator.dupe(u8, snapshot.etag);
        errdefer allocator.free(etag);
        const target_copy = try allocator.dupe(u8, target);
        errdefer allocator.free(target_copy);
        // When we stripped an old Verde entry from `working_config`, we must
        // always write `desired_config` even if the new target happened to be
        // present, so the old entry is removed atomically.
        const needs_write = classification.state == .available or prior_stripped;
        const desired_config = if (needs_write)
            try buildConfiguredServeConfig(allocator, working_config, authority, target)
        else
            null;
        errdefer if (desired_config) |value| allocator.free(value);
        // Drop retained_previous if we somehow landed on the exact same entry.
        if (retained_previous) |prev| {
            if (prev.https_port == https_port and std.mem.eql(u8, prev.origin, origin) and std.mem.eql(u8, prev.target, target)) {
                allocator.free(prev.origin);
                allocator.free(prev.target);
                retained_previous = null;
            }
        }
        const prior_exact_match = if (owned_prior) |prior|
            prior.https_port == https_port and
                std.mem.eql(u8, prior.origin, origin) and
                std.mem.eql(u8, prior.target, target)
        else
            false;
        const inherited_etag: ?[]u8 = if (!needs_write and prior_exact_match)
            if (owned_prior.?.owned_etag) |val| try allocator.dupe(u8, val) else null
        else
            null;
        errdefer if (inherited_etag) |val| allocator.free(val);
        const transferred_prev = retained_previous;
        retained_previous = null;
        const transferred_stripped = stripped_prior_entry;
        stripped_prior_entry = null;
        return .{
            .allocator = allocator,
            .origin = origin,
            .listener_url = listener_url,
            .target = target_copy,
            .current_target = classification.current_target,
            .etag = etag,
            .desired_config = desired_config,
            .owned_etag = inherited_etag,
            .claim_owned = !needs_write and prior_exact_match,
            .handler_count = classification.handler_count,
            .https_port = https_port,
            .state = if (needs_write) .available else .matching,
            .retained_previous = transferred_prev,
            .current_already_matches = classification.state == .matching,
            .stripped_prior = transferred_stripped,
        };
    }

    return first_collision.?;
}

pub fn apply(allocator: std.mem.Allocator, runner: Runner, prepared: *Prepared) !void {
    if (prepared.state == .collision) return error.TailscaleServeConflict;
    if (prepared.state == .matching) return;
    const desired_config = prepared.desired_config orelse return error.InvalidTailscaleStatus;
    prepared.owned_etag = try runner.compareAndSetServeConfig(allocator, prepared.etag, desired_config);
}

pub const Cleanup = enum { removed, not_owned, missing, preserved_changed };
pub const PendingIntentState = enum { created, existing_unowned, existing_owned };

/// Removes only the one HTTPS listener Verde created, recognizing it in the
/// live Serve config by address, port, and exact proxy target (never by a stale
/// saved ETag). Uses the fresh ETag for the CAS write and retries on concurrent
/// changes while leaving every other app's entries untouched. Also cleans up
/// after a Tailscale computer rename and when Funnel was enabled on Verde's port.
pub fn rollbackExact(
    allocator: std.mem.Allocator,
    runner: Runner,
    origin: []const u8,
    target: []const u8,
    https_port: u16,
    _: ?[]const u8,
) !Cleanup {
    const saved_authority = originToAuthorityAlloc(allocator, origin, https_port) catch return error.InvalidTailscaleIntent;
    defer allocator.free(saved_authority);

    var current_authority: ?[]u8 = null;
    defer if (current_authority) |value| allocator.free(value);
    if (runner.run(allocator, &.{ "tailscale", "status", "--json" })) |status_res| {
        var status = status_res;
        defer status.deinit(allocator);
        if (status.code != 0) {
            if (isPermissionDeniedText(status.stderr) or isPermissionDeniedText(status.stdout)) {
                return error.TailscalePermissionDenied;
            }
            return error.TailscaleNotRunning;
        }
        if (magicDnsName(allocator, status.stdout, false)) |dns_name| {
            defer allocator.free(dns_name);
            const candidate = try std.fmt.allocPrint(allocator, "{s}:{d}", .{ dns_name, https_port });
            if (!std.mem.eql(u8, candidate, saved_authority)) {
                current_authority = candidate;
            } else {
                allocator.free(candidate);
            }
        } else |err| switch (err) {
            error.TailscaleNotRunning, error.TailscaleNotLoggedIn => return err,
            else => {},
        }
    } else |err| switch (err) {
        error.TailscaleCliMissing, error.TailscaleTimedOut => return err,
        else => return error.TailscaleNotRunning,
    }

    for (0..MAX_CAS_RETRIES) |_| {
        var serve = runner.run(allocator, &.{ "tailscale", "debug", "localapi", "--v", "serve-config" }) catch |err| switch (err) {
            error.TailscaleCliMissing, error.TailscaleTimedOut => return err,
            else => return error.TailscaleServeCleanupFailed,
        };
        defer serve.deinit(allocator);
        if (serve.code != 0) {
            if (isPermissionDeniedText(serve.stderr) or isPermissionDeniedText(serve.stdout)) {
                return error.TailscalePermissionDenied;
            }
            return error.TailscaleServeCleanupFailed;
        }
        const snapshot = parseServeSnapshot(serve.stdout) catch return error.TailscaleServeCleanupFailed;

        // First look up the saved authority (handles computer renames where the
        // old Web key remains in serve-config), then check the current DNS name
        // (handles renames where Tailscale migrated the Web key).
        var remove_authority: ?[]const u8 = null;
        switch (try classifyOwnedEntry(allocator, snapshot.config, saved_authority, target)) {
            .matching, .matching_funnel => remove_authority = saved_authority,
            .mixed_with_ours => return .preserved_changed,
            .missing, .foreign_only => {
                if (current_authority) |curr| {
                    switch (try classifyOwnedEntry(allocator, snapshot.config, curr, target)) {
                        .matching, .matching_funnel => remove_authority = curr,
                        .mixed_with_ours => return .preserved_changed,
                        .missing, .foreign_only => {},
                    }
                }
            },
        }
        const authority = remove_authority orelse return .missing;
        const desired_config = try buildRemovedServeConfig(allocator, snapshot.config, authority);
        defer allocator.free(desired_config);
        const removed_etag = runner.compareAndSetServeConfig(allocator, snapshot.etag, desired_config) catch |err| switch (err) {
            error.TailscaleServeChanged => continue,
            error.TailscalePermissionDenied, error.TailscaleTimedOut => return err,
            else => return error.TailscaleServeCleanupFailed,
        };
        allocator.free(removed_etag);
        return .removed;
    }
    return .preserved_changed;
}

pub fn cleanupSaved(io: std.Io, allocator: std.mem.Allocator, runner: Runner, state_dir: []const u8) !Cleanup {
    return cleanupSavedDetailed(io, allocator, runner, state_dir, null);
}

pub fn cleanupSavedDetailed(
    io: std.Io,
    allocator: std.mem.Allocator,
    runner: Runner,
    state_dir: []const u8,
    failed_https_port: ?*u16,
) !Cleanup {
    return cleanupSavedDetailedWithPort(io, allocator, runner, state_dir, failed_https_port, null);
}

pub fn cleanupSavedDetailedWithPort(
    io: std.Io,
    allocator: std.mem.Allocator,
    runner: Runner,
    state_dir: []const u8,
    failed_https_port: ?*u16,
    failed_gateway_port: ?*u16,
) !Cleanup {
    return cleanupSavedFileDetailedWithPort(io, allocator, runner, state_dir, STATE_FILE, failed_https_port, failed_gateway_port);
}

pub fn cleanupSavedFileDetailedWithPort(
    io: std.Io,
    allocator: std.mem.Allocator,
    runner: Runner,
    state_dir: []const u8,
    file_name: []const u8,
    failed_https_port: ?*u16,
    failed_gateway_port: ?*u16,
) !Cleanup {
    const dir = std.Io.Dir.openDirAbsolute(io, state_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return err,
    };
    defer dir.close(io);
    const encoded = dir.readFileAlloc(io, file_name, allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return err,
    };
    defer allocator.free(encoded);
    var intent = std.json.parseFromSlice(Intent, allocator, encoded, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidTailscaleIntent;
    defer intent.deinit();
    if (intent.value.schema_version != 1 or intent.value.https_port == 0) return error.InvalidTailscaleIntent;
    if (!intent.value.verde_owned) return .not_owned;

    var removed_any = false;
    var prev_preserved = false;
    if (intent.value.previous) |prev| {
        const prev_result = rollbackExact(allocator, runner, prev.origin, prev.target, prev.https_port, null) catch |err| {
            if (err == error.TailscalePermissionDenied) {
                if (failed_https_port) |out| out.* = prev.https_port;
                if (failed_gateway_port) |out| {
                    if (loopbackTargetPort(prev.target)) |p| out.* = p;
                }
            }
            return err;
        };
        switch (prev_result) {
            .removed => removed_any = true,
            .missing => {},
            .preserved_changed => prev_preserved = true,
            .not_owned => {},
        }
    }
    const primary_result = rollbackExact(
        allocator,
        runner,
        intent.value.origin,
        intent.value.target,
        intent.value.https_port,
        null,
    ) catch |err| {
        if (err == error.TailscalePermissionDenied) {
            if (failed_https_port) |out| out.* = intent.value.https_port;
            if (failed_gateway_port) |out| {
                if (loopbackTargetPort(intent.value.target)) |p| out.* = p;
            }
        }
        return err;
    };
    if (prev_preserved) {
        // Primary entry may now be gone while `previous` still remains (e.g.
        // mixed with another app's path). Persist `previous` as the remaining
        // record until it is gone so Off never forgets it.
        if (primary_result == .removed or primary_result == .missing) {
            if (intent.value.previous) |prev| {
                writeIntentRecordToFile(io, allocator, state_dir, file_name, .{
                    .origin = prev.origin,
                    .target = prev.target,
                    .https_port = prev.https_port,
                    .verde_owned = true,
                    .owner = intent.value.owner,
                    .owned_etag = null,
                    .previous = null,
                }) catch {};
            }
        }
        return .preserved_changed;
    }
    return switch (primary_result) {
        .removed => .removed,
        .missing => if (removed_any) .removed else .missing,
        .preserved_changed => .preserved_changed,
        .not_owned => .not_owned,
    };
}

/// Inspects the live Tailscale Serve configuration and returns true if ANY
/// Web handler, Foreground handler, or TCPForward still points at any of
/// Verde's loopback gateway ports. Used after turning off so Verde never
/// claims Off while anything still publishes its port.
pub fn checkServeTargetsPorts(
    allocator: std.mem.Allocator,
    runner: Runner,
    ports: []const u16,
) !bool {
    if (ports.len == 0) return false;
    var status = runner.run(allocator, &.{ "tailscale", "status", "--json" }) catch |err| switch (err) {
        error.TailscaleCliMissing, error.TailscaleTimedOut => return err,
        else => return error.TailscaleNotRunning,
    };
    defer status.deinit(allocator);
    if (status.code != 0) {
        if (isPermissionDeniedText(status.stderr) or isPermissionDeniedText(status.stdout)) {
            return error.TailscalePermissionDenied;
        }
        return error.TailscaleNotRunning;
    }
    if (magicDnsName(allocator, status.stdout, false)) |dns_name| {
        allocator.free(dns_name);
    } else |err| switch (err) {
        error.TailscaleNotRunning, error.TailscaleNotLoggedIn => return err,
        else => {},
    }

    var serve = runner.run(allocator, &.{ "tailscale", "debug", "localapi", "--v", "serve-config" }) catch |err| switch (err) {
        error.TailscaleCliMissing, error.TailscaleTimedOut => return err,
        else => return error.TailscaleServeStatusFailed,
    };
    defer serve.deinit(allocator);
    if (serve.code != 0) {
        if (isPermissionDeniedText(serve.stderr) or isPermissionDeniedText(serve.stdout)) {
            return error.TailscalePermissionDenied;
        }
        return error.TailscaleServeStatusFailed;
    }
    const snapshot = try parseServeSnapshot(serve.stdout);
    return serveConfigTargetsAnyPort(allocator, snapshot.config, ports);
}

/// Extracts the loopback port from a Tailscale Serve target string
/// (`http://127.0.0.1:6783`, `https://localhost:6783`, `127.0.0.1:6783`, `[::1]:6783`, etc.).
pub fn loopbackTargetPort(target: []const u8) ?u16 {
    const trimmed = std.mem.trim(u8, target, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    if (std.mem.indexOf(u8, trimmed, "://") != null) {
        const uri = std.Uri.parse(trimmed) catch return null;
        var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
        const host = (uri.host orelse return null).toRaw(&host_buf) catch return null;
        if (!isLoopbackHost(host)) return null;
        return uri.port;
    }
    const colon = std.mem.lastIndexOfScalar(u8, trimmed, ':') orelse return null;
    const raw_host = trimmed[0..colon];
    const host = if (raw_host.len >= 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']')
        raw_host[1 .. raw_host.len - 1]
    else
        raw_host;
    if (!isLoopbackHost(host)) return null;
    const port_str = trimmed[colon + 1 ..];
    const end = std.mem.indexOfAny(u8, port_str, "/?#") orelse port_str.len;
    return std.fmt.parseInt(u16, port_str[0..end], 10) catch null;
}

fn isLoopbackHost(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "::1");
}

fn portInList(port: u16, ports: []const u16) bool {
    for (ports) |p| if (p == port) return true;
    return false;
}

/// Records an entry Verde asked the administrator to add (`requested = true`,
/// `verde_owned = true`) when `TailscalePermissionDenied` stops LocalAPI CAS.
/// Keeping this note on disk ensures that switching Off, closing Verde during
/// the password prompt, or clicking "Try again" after running the command never
/// forgets the entry or misclassifies it as foreign.
pub fn writeRequestedIntent(
    io: std.Io,
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    prepared: Prepared,
    prior: ?OwnedPrior,
) !void {
    const previous: ?IntentEntry = if (prior) |p| blk: {
        const same = p.https_port == prepared.https_port and
            std.mem.eql(u8, p.origin, prepared.origin) and
            std.mem.eql(u8, p.target, prepared.target);
        if (!same) {
            break :blk .{ .origin = p.origin, .target = p.target, .https_port = p.https_port };
        }
        break :blk p.previous;
    } else prepared.retained_previous;
    return writeIntentRecordToFile(io, allocator, state_dir, DESKTOP_STATE_FILE, .{
        .origin = prepared.origin,
        .target = prepared.target,
        .https_port = prepared.https_port,
        .verde_owned = true,
        .owner = DESKTOP_OWNER,
        .requested = true,
        .owned_etag = null,
        .previous = previous,
    });
}

/// Promotes `stripped_prior` into `retained_previous` when a non-operator has
/// already added the new renamed hostname entry via narrow `tailscale serve`
/// and cannot strip the old renamed key through LocalAPI CAS.
pub fn acceptMatchingCurrentKeepPrior(prepared: *Prepared) void {
    if (prepared.retained_previous == null) {
        prepared.retained_previous = prepared.stripped_prior;
        prepared.stripped_prior = null;
    }
    prepared.state = .matching;
    prepared.claim_owned = true;
}

fn isWebPortOpen(obj: std.json.ObjectMap, port: []const u8) bool {
    const tcp_val = obj.get("TCP") orelse return false;
    if (tcp_val != .object) return false;
    const entry = tcp_val.object.get(port) orelse return false;
    if (entry != .object) return false;
    if (entry.object.get("HTTPS")) |h| if (h == .bool and h.bool) return true;
    if (entry.object.get("HTTP")) |h| if (h == .bool and h.bool) return true;
    return false;
}

fn objectTargetsAnyPort(root_obj: std.json.ObjectMap, obj: std.json.ObjectMap, ports: []const u16) bool {
    if (obj.get("Web")) |web_val| {
        if (web_val == .object) {
            var web_it = web_val.object.iterator();
            while (web_it.next()) |listener| {
                // In Tailscale (`ipn/serve.go` + `ipn/ipnlocal/serve.go`), `TCP[port]`
                // owns the L4 listener: a leftover `Web[old-host:port]` entry whose
                // `TCP[port]` is absent has a closed port and is unreachable.
                const web_port = requestedPort(listener.key_ptr.*) orelse continue;
                if (!isWebPortOpen(obj, web_port) and !isWebPortOpen(root_obj, web_port)) continue;
                if (listener.value_ptr.* != .object) continue;
                const handlers = listener.value_ptr.object.get("Handlers") orelse continue;
                if (handlers != .object) continue;
                var h_it = handlers.object.iterator();
                while (h_it.next()) |h| {
                    if (h.value_ptr.* != .object) continue;
                    if (h.value_ptr.object.get("Proxy")) |proxy| {
                        if (proxy == .string) {
                            if (loopbackTargetPort(proxy.string)) |p| {
                                if (portInList(p, ports)) return true;
                            }
                        }
                    }
                }
            }
        }
    }
    if (obj.get("TCP")) |tcp_val| {
        if (tcp_val == .object) {
            var tcp_it = tcp_val.object.iterator();
            while (tcp_it.next()) |entry| {
                if (entry.value_ptr.* != .object) continue;
                if (entry.value_ptr.object.get("TCPForward")) |fwd| {
                    if (fwd == .string) {
                        if (loopbackTargetPort(fwd.string)) |p| {
                            if (portInList(p, ports)) return true;
                        }
                    }
                }
            }
        }
    }
    if (obj.get("Foreground")) |fg_val| {
        if (fg_val == .object) {
            var fg_it = fg_val.object.iterator();
            while (fg_it.next()) |fg_entry| {
                if (fg_entry.value_ptr.* == .object) {
                    if (objectTargetsAnyPort(root_obj, fg_entry.value_ptr.object, ports)) return true;
                }
            }
        }
    }
    return false;
}

/// Pure check over a serve-config JSON string: returns true if any Web handler
/// Proxy, TCPForward, or Foreground entry targets loopback on any port in `ports`.
pub fn serveConfigTargetsAnyPort(allocator: std.mem.Allocator, encoded: []const u8, ports: []const u16) !bool {
    if (ports.len == 0) return false;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, encoded, .{}) catch
        return error.InvalidTailscaleStatus;
    defer parsed.deinit();
    if (isEmpty(parsed.value)) return false;
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return false,
    };
    return objectTargetsAnyPort(root, root, ports);
}

pub fn savedOrigin(io: std.Io, allocator: std.mem.Allocator, state_dir: []const u8) ![]u8 {
    const path = try std.fs.path.join(allocator, &.{ state_dir, STATE_FILE });
    defer allocator.free(path);
    const encoded = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024));
    defer allocator.free(encoded);
    var parsed = std.json.parseFromSlice(Intent, allocator, encoded, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
    }) catch return error.InvalidTailscaleIntent;
    defer parsed.deinit();
    if (parsed.value.schema_version != 1) return error.InvalidTailscaleIntent;
    return allocator.dupe(u8, parsed.value.origin);
}

/// Asks tailscaled for the same certificate used by Serve, hashes its exact
/// DER SubjectPublicKeyInfo, and removes both temporary certificate files.
pub fn spkiSha256(
    io: std.Io,
    allocator: std.mem.Allocator,
    runner: Runner,
    state_dir: []const u8,
    origin: []const u8,
) ![43]u8 {
    const uri = std.Uri.parse(origin) catch return error.InvalidTailscaleIntent;
    if (!std.mem.eql(u8, uri.scheme, "https") or uri.host == null or uri.user != null or
        uri.password != null or !uri.path.isEmpty() or uri.query != null or uri.fragment != null)
    {
        return error.InvalidTailscaleIntent;
    }
    var hostname_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    // Raw host like 0.16 Uri.getHost; the checks below define what is accepted.
    const hostname = (uri.host orelse return error.UriMissingHost).toRaw(&hostname_buffer) catch return error.NameTooLong;
    if (hostname.len == 0 or std.mem.indexOfAny(u8, hostname, "/?#@:") != null) return error.InvalidTailscaleIntent;
    var random: [8]u8 = undefined;
    try io.randomSecure(&random);
    const suffix = std.fmt.bytesToHex(random, .lower);
    const cert_path = try std.fmt.allocPrint(allocator, "{s}/.tailscale-cert-{s}.pem", .{ state_dir, @as([]const u8, &suffix) });
    defer allocator.free(cert_path);
    defer std.Io.Dir.cwd().deleteFile(io, cert_path) catch {};
    const key_path = try std.fmt.allocPrint(allocator, "{s}/.tailscale-key-{s}.pem", .{ state_dir, @as([]const u8, &suffix) });
    defer allocator.free(key_path);
    defer std.Io.Dir.cwd().deleteFile(io, key_path) catch {};
    var result = try runner.run(allocator, &.{
        "tailscale", "cert", "--cert-file", cert_path, "--key-file", key_path, hostname,
    });
    defer result.deinit(allocator);
    if (result.code != 0) return error.TailscaleCertificateFailed;
    const pem = try std.Io.Dir.cwd().readFileAlloc(io, cert_path, allocator, .limited(256 * 1024));
    defer allocator.free(pem);
    const begin = "-----BEGIN CERTIFICATE-----";
    const end = "-----END CERTIFICATE-----";
    const start_index = (std.mem.indexOf(u8, pem, begin) orelse return error.InvalidTailscaleCertificate) + begin.len;
    const end_index = std.mem.indexOfPos(u8, pem, start_index, end) orelse return error.InvalidTailscaleCertificate;
    const encoded = std.mem.trim(u8, pem[start_index..end_index], &std.ascii.whitespace);
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const der_bytes = try allocator.alloc(u8, decoder.calcSizeUpperBound(encoded.len));
    defer allocator.free(der_bytes);
    const decoded_size = try decoder.decode(der_bytes, encoded);
    const spki = try subjectPublicKeyInfo(der_bytes[0..decoded_size]);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(spki, &digest, .{});
    var encoded_digest: [43]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&encoded_digest, &digest);
    return encoded_digest;
}

fn subjectPublicKeyInfo(certificate_bytes: []const u8) ![]const u8 {
    const der = std.crypto.Certificate.der;
    const certificate = try der.Element.parse(certificate_bytes, 0);
    const tbs = try der.Element.parse(certificate_bytes, certificate.slice.start);
    const version_or_serial = try der.Element.parse(certificate_bytes, tbs.slice.start);
    const serial = if (@as(u8, @bitCast(version_or_serial.identifier)) == 0xa0)
        try der.Element.parse(certificate_bytes, version_or_serial.slice.end)
    else
        version_or_serial;
    const signature = try der.Element.parse(certificate_bytes, serial.slice.end);
    const issuer = try der.Element.parse(certificate_bytes, signature.slice.end);
    const validity = try der.Element.parse(certificate_bytes, issuer.slice.end);
    const subject = try der.Element.parse(certificate_bytes, validity.slice.end);
    const spki = try der.Element.parse(certificate_bytes, subject.slice.end);
    return certificate_bytes[subject.slice.end..spki.slice.end];
}

pub fn writeIntent(io: std.Io, allocator: std.mem.Allocator, state_dir: []const u8, prepared: Prepared) !void {
    return writeIntentToFile(io, allocator, state_dir, STATE_FILE, null, prepared);
}

pub fn writeDesktopIntent(io: std.Io, allocator: std.mem.Allocator, state_dir: []const u8, prepared: Prepared) !void {
    return writeIntentToFile(io, allocator, state_dir, DESKTOP_STATE_FILE, DESKTOP_OWNER, prepared);
}

fn writeIntentToFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    file_name: []const u8,
    owner: ?[]const u8,
    prepared: Prepared,
) !void {
    var prior = priorOwnershipFromFile(io, allocator, state_dir, file_name) catch |err| switch (err) {
        error.FileNotFound => PriorOwnership{},
        else => return err,
    };
    defer prior.deinit(allocator);
    const verde_owned = prepared.state == .available or prepared.claim_owned or prior.owned;
    const owned_etag = if (prepared.state == .available)
        prepared.owned_etag orelse return error.TailscaleServePostwriteUnverified
    else
        prepared.owned_etag orelse prior.owned_etag;
    return writeIntentRecordToFile(io, allocator, state_dir, file_name, .{
        .origin = prepared.origin,
        .target = prepared.target,
        .https_port = prepared.https_port,
        .verde_owned = verde_owned,
        .owner = owner,
        .requested = false,
        .owned_etag = owned_etag,
        .previous = prepared.retained_previous,
    });
}

/// Records what Verde is about to add BEFORE mutating Tailscale, marked
/// `verde_owned = true` so that if `verde-server` is killed right after the
/// Tailscale change, turning off still recognizes and removes the entry. When
/// replacing an existing Verde entry (different port or renamed host), also
/// keeps `previous` until the write completes.
pub fn writePendingIntent(
    io: std.Io,
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    prepared: Prepared,
) !PendingIntentState {
    return writePendingIntentToFile(io, allocator, state_dir, STATE_FILE, null, prepared);
}

pub fn writeDesktopPendingIntent(
    io: std.Io,
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    prepared: Prepared,
) !PendingIntentState {
    return writePendingIntentToFile(io, allocator, state_dir, DESKTOP_STATE_FILE, DESKTOP_OWNER, prepared);
}

fn writePendingIntentToFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    file_name: []const u8,
    owner: ?[]const u8,
    prepared: Prepared,
) !PendingIntentState {
    const path = try std.fs.path.join(allocator, &.{ state_dir, file_name });
    defer allocator.free(path);
    const existing = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => {
            try writeIntentRecordToFile(io, allocator, state_dir, file_name, .{
                .origin = prepared.origin,
                .target = prepared.target,
                .https_port = prepared.https_port,
                .verde_owned = true,
                .owner = owner,
                .owned_etag = null,
                .previous = prepared.retained_previous,
            });
            return .created;
        },
        else => return err,
    };
    defer allocator.free(existing);
    var parsed = std.json.parseFromSlice(Intent, allocator, existing, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidTailscaleIntent;
    defer parsed.deinit();
    if (parsed.value.schema_version != 1 or parsed.value.https_port == 0) {
        return error.InvalidTailscaleIntent;
    }
    const same_entry = parsed.value.https_port == prepared.https_port and
        std.mem.eql(u8, parsed.value.origin, prepared.origin) and
        std.mem.eql(u8, parsed.value.target, prepared.target);
    if (same_entry and parsed.value.verde_owned) {
        return .existing_owned;
    }
    const previous: ?IntentEntry = if (parsed.value.verde_owned and !same_entry)
        .{
            .origin = parsed.value.origin,
            .target = parsed.value.target,
            .https_port = parsed.value.https_port,
        }
    else
        parsed.value.previous;
    try writeIntentRecordToFile(io, allocator, state_dir, file_name, .{
        .origin = prepared.origin,
        .target = prepared.target,
        .https_port = prepared.https_port,
        .verde_owned = true,
        .owner = owner,
        .owned_etag = null,
        .previous = previous,
    });
    return if (parsed.value.verde_owned) .existing_owned else .existing_unowned;
}

pub fn restorePriorIntent(
    io: std.Io,
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    prior: OwnedPrior,
) !void {
    try writeIntentRecordToFile(io, allocator, state_dir, STATE_FILE, .{
        .origin = prior.origin,
        .target = prior.target,
        .https_port = prior.https_port,
        .verde_owned = true,
        .owned_etag = prior.owned_etag,
        .previous = null,
    });
}

pub fn restoreDesktopPriorIntent(
    io: std.Io,
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    prior: OwnedPrior,
) !void {
    try writeIntentRecordToFile(io, allocator, state_dir, DESKTOP_STATE_FILE, .{
        .origin = prior.origin,
        .target = prior.target,
        .https_port = prior.https_port,
        .verde_owned = true,
        .owner = DESKTOP_OWNER,
        .owned_etag = prior.owned_etag,
        .previous = null,
    });
}

fn writeIntentRecord(
    io: std.Io,
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    intent: Intent,
) !void {
    return writeIntentRecordToFile(io, allocator, state_dir, STATE_FILE, intent);
}

fn writeIntentRecordToFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    file_name: []const u8,
    intent: Intent,
) !void {
    try std.Io.Dir.cwd().createDirPath(io, state_dir);
    if (builtin.os.tag != .windows and std.posix.mode_t != u0) {
        try std.Io.Dir.cwd().setFilePermissions(io, state_dir, @fromBackingInt(@intCast(0o700)), .{ .follow_symlinks = false });
    }
    const encoded = try std.json.Stringify.valueAlloc(allocator, intent, .{ .emit_null_optional_fields = false });
    defer allocator.free(encoded);
    const dir = try std.Io.Dir.openDirAbsolute(io, state_dir, .{});
    defer dir.close(io);
    var atomic = try dir.createFileAtomic(io, file_name, .{
        .permissions = @fromBackingInt(@intCast(0o600)),
        .replace = true,
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, encoded);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

const PriorOwnership = struct {
    owned: bool = false,
    owned_etag: ?[]u8 = null,

    fn deinit(self: *PriorOwnership, allocator: std.mem.Allocator) void {
        if (self.owned_etag) |value| allocator.free(value);
        self.* = undefined;
    }
};

fn priorOwnershipFromFile(
    io: std.Io,
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    file_name: []const u8,
) !PriorOwnership {
    const path = try std.fs.path.join(allocator, &.{ state_dir, file_name });
    defer allocator.free(path);
    const encoded = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024));
    defer allocator.free(encoded);
    var parsed = try std.json.parseFromSlice(Intent, allocator, encoded, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    if (parsed.value.schema_version != 1 or parsed.value.https_port == 0) return error.InvalidTailscaleIntent;
    return .{
        .owned = parsed.value.verde_owned,
        .owned_etag = if (parsed.value.owned_etag) |value| try allocator.dupe(u8, value) else null,
    };
}

pub fn removeIntent(io: std.Io, state_dir: []const u8) !void {
    return removeIntentFile(io, state_dir, STATE_FILE);
}

pub fn removeDesktopIntent(io: std.Io, state_dir: []const u8) !void {
    return removeIntentFile(io, state_dir, DESKTOP_STATE_FILE);
}

pub fn removeIntentFile(io: std.Io, state_dir: []const u8, file_name: []const u8) !void {
    const dir = std.Io.Dir.openDirAbsolute(io, state_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    dir.deleteFile(io, file_name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

const ServeSnapshot = struct {
    etag: []const u8,
    config: []const u8,
};

fn parseServeSnapshot(response: []u8) !ServeSnapshot {
    const header_end = std.mem.indexOf(u8, response, "\r\n\r\n") orelse
        return error.InvalidTailscaleStatus;
    if (httpStatus(response) != 200) return error.TailscaleServeStatusFailed;
    var etag: ?[]const u8 = null;
    var content_length: ?usize = null;
    var chunked = false;
    var lines = std.mem.splitSequence(u8, response[0..header_end], "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const separator = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidTailscaleStatus;
        const value = std.mem.trim(u8, line[separator + 1 ..], &std.ascii.whitespace);
        const name = line[0..separator];
        if (std.ascii.eqlIgnoreCase(name, "etag")) {
            if (etag != null or !validEtag(value)) return error.InvalidTailscaleStatus;
            etag = value;
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            if (content_length != null) return error.InvalidTailscaleStatus;
            content_length = std.fmt.parseInt(usize, value, 10) catch return error.InvalidTailscaleStatus;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (chunked or !std.ascii.eqlIgnoreCase(value, "chunked")) return error.InvalidTailscaleStatus;
            chunked = true;
        }
    }
    if (chunked == (content_length != null)) return error.InvalidTailscaleStatus;
    const body = response[header_end + 4 ..];
    const framed = if (chunked)
        try decodeChunkedBody(response, header_end + 4)
    else blk: {
        const length = content_length.?;
        if (length > 1024 * 1024 or body.len != length) return error.InvalidTailscaleStatus;
        break :blk body;
    };
    const config = std.mem.trim(u8, framed, &std.ascii.whitespace);
    if (config.len == 0) return error.InvalidTailscaleStatus;
    return .{ .etag = etag orelse return error.InvalidTailscaleStatus, .config = config };
}

fn decodeChunkedBody(response: []u8, body_start: usize) ![]u8 {
    var read_index = body_start;
    var write_index = body_start;
    while (true) {
        const line_end = std.mem.indexOfPos(u8, response, read_index, "\r\n") orelse
            return error.InvalidTailscaleStatus;
        const size_line = response[read_index..line_end];
        const extension = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
        const size_text = size_line[0..extension];
        if (size_text.len == 0) return error.InvalidTailscaleStatus;
        const chunk_size = std.fmt.parseInt(usize, size_text, 16) catch
            return error.InvalidTailscaleStatus;
        read_index = line_end + 2;
        if (chunk_size == 0) {
            while (true) {
                const trailer_end = std.mem.indexOfPos(u8, response, read_index, "\r\n") orelse
                    return error.InvalidTailscaleStatus;
                if (trailer_end == read_index) {
                    if (trailer_end + 2 != response.len) return error.InvalidTailscaleStatus;
                    return response[body_start..write_index];
                }
                const trailer = response[read_index..trailer_end];
                const separator = std.mem.indexOfScalar(u8, trailer, ':') orelse
                    return error.InvalidTailscaleStatus;
                if (separator == 0) return error.InvalidTailscaleStatus;
                read_index = trailer_end + 2;
            }
        }
        if (chunk_size > 1024 * 1024 or write_index - body_start > 1024 * 1024 - chunk_size) {
            return error.InvalidTailscaleStatus;
        }
        if (chunk_size > response.len - read_index or response.len - read_index - chunk_size < 2) {
            return error.InvalidTailscaleStatus;
        }
        if (!std.mem.eql(u8, response[read_index + chunk_size .. read_index + chunk_size + 2], "\r\n")) {
            return error.InvalidTailscaleStatus;
        }
        std.mem.copyForwards(u8, response[write_index .. write_index + chunk_size], response[read_index .. read_index + chunk_size]);
        write_index += chunk_size;
        read_index += chunk_size + 2;
    }
}

fn buildConfiguredServeConfig(
    allocator: std.mem.Allocator,
    encoded: []const u8,
    authority: []const u8,
    target: []const u8,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var parsed = std.json.parseFromSlice(std.json.Value, scratch, encoded, .{ .allocate = .alloc_always }) catch
        return error.InvalidTailscaleStatus;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |*object| object,
        .null => blk: {
            parsed.value = .{ .object = .empty };
            break :blk &parsed.value.object;
        },
        else => return error.InvalidTailscaleStatus,
    };
    const port = requestedPort(authority) orelse return error.InvalidTailscaleStatus;

    const tcp = try ensureObject(scratch, root, "TCP");
    var tcp_handler: std.json.ObjectMap = .empty;
    try tcp_handler.put(scratch, "HTTPS", .{ .bool = true });
    try tcp.put(scratch, port, .{ .object = tcp_handler });

    const web = try ensureObject(scratch, root, "Web");
    var root_handler: std.json.ObjectMap = .empty;
    try root_handler.put(scratch, "Proxy", .{ .string = target });
    var handlers: std.json.ObjectMap = .empty;
    try handlers.put(scratch, "/", .{ .object = root_handler });
    var listener: std.json.ObjectMap = .empty;
    try listener.put(scratch, "Handlers", .{ .object = handlers });
    try web.put(scratch, authority, .{ .object = listener });
    return std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
}

fn buildRemovedServeConfig(allocator: std.mem.Allocator, encoded: []const u8, authority: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var parsed = std.json.parseFromSlice(std.json.Value, scratch, encoded, .{ .allocate = .alloc_always }) catch
        return error.InvalidTailscaleStatus;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |*object| object,
        .null => blk: {
            parsed.value = .{ .object = .empty };
            break :blk &parsed.value.object;
        },
        else => return error.InvalidTailscaleStatus,
    };
    const port = requestedPort(authority) orelse return error.InvalidTailscaleStatus;

    const web_value = root.getPtr("Web") orelse return error.InvalidTailscaleStatus;
    const web = switch (web_value.*) {
        .object => |*object| object,
        else => return error.InvalidTailscaleStatus,
    };
    if (!web.orderedRemove(authority)) return error.InvalidTailscaleStatus;

    // Keep the shared `TCP[port]` setting while any other `Web` entry still
    // uses that port (for example after a computer rename where another app
    // serves the new hostname on the same HTTPS port).
    var other_web_uses_port = false;
    var web_it = web.iterator();
    while (web_it.next()) |entry| {
        if (requestedPort(entry.key_ptr.*)) |other_port| {
            if (std.mem.eql(u8, other_port, port)) {
                other_web_uses_port = true;
                break;
            }
        }
    }
    if (web.count() == 0) _ = root.orderedRemove("Web");

    if (!other_web_uses_port) {
        if (root.getPtr("TCP")) |tcp_value| {
            const tcp = switch (tcp_value.*) {
                .object => |*object| object,
                else => return error.InvalidTailscaleStatus,
            };
            _ = tcp.orderedRemove(port);
            if (tcp.count() == 0) _ = root.orderedRemove("TCP");
        }
    }

    // If Funnel was enabled on Verde's own authority, remove that entry too so
    // turning off Remote connection closes the internet exposure completely.
    if (root.getPtr("AllowFunnel")) |allow_value| {
        if (allow_value.* == .object) {
            _ = allow_value.object.orderedRemove(authority);
            if (allow_value.object.count() == 0) _ = root.orderedRemove("AllowFunnel");
        }
    }
    return std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
}

pub fn originToAuthorityAlloc(allocator: std.mem.Allocator, origin: []const u8, https_port: u16) ![]u8 {
    const uri = std.Uri.parse(origin) catch return error.InvalidTailscaleIntent;
    if (!std.mem.eql(u8, uri.scheme, "https") or uri.host == null) return error.InvalidTailscaleIntent;
    var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = (uri.host orelse return error.InvalidTailscaleIntent).toRaw(&host_buffer) catch return error.InvalidTailscaleIntent;
    if (host.len == 0) return error.InvalidTailscaleIntent;
    const port = uri.port orelse https_port;
    return std.fmt.allocPrint(allocator, "{s}:{d}", .{ host, port });
}

fn isPermissionDeniedText(text: []const u8) bool {
    return std.ascii.findIgnoreCase(text, "access denied") != null or
        std.ascii.findIgnoreCase(text, "permission denied") != null or
        std.ascii.findIgnoreCase(text, "serve config denied") != null or
        std.ascii.findIgnoreCase(text, "--operator") != null or
        std.ascii.findIgnoreCase(text, "403 forbidden") != null;
}

const OwnedEntryState = enum {
    missing,
    matching,
    matching_funnel,
    foreign_only,
    mixed_with_ours,
};

fn hasNonDefaultExtraFields(obj: std.json.ObjectMap, allowed_key: []const u8) bool {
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

fn classifyOwnedEntry(
    allocator: std.mem.Allocator,
    encoded: []const u8,
    authority: []const u8,
    target: []const u8,
) !OwnedEntryState {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, encoded, .{}) catch
        return error.InvalidTailscaleStatus;
    defer parsed.deinit();
    if (isEmpty(parsed.value)) return .missing;
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return .foreign_only,
    };
    const port = requestedPort(authority) orelse return error.InvalidTailscaleStatus;

    const tcp_obj = if (root.get("TCP")) |v| switch (v) {
        .object => |obj| obj,
        else => return .foreign_only,
    } else null;
    const tcp_entry = if (tcp_obj) |obj| obj.get(port) else null;

    const web_obj = if (root.get("Web")) |v| switch (v) {
        .object => |obj| obj,
        else => return .foreign_only,
    } else null;
    const web_entry = if (web_obj) |obj| obj.get(authority) else null;

    if (tcp_entry == null and web_entry == null) {
        return if (funnelEnabled(root, authority)) .foreign_only else .missing;
    }
    // If the L4 TCP listener on `port` is closed (no `TCP[port]`), a leftover
    // `Web[old-host:port]` entry is dead/unreachable and counts as `.missing`.
    if (tcp_entry == null and !funnelEnabled(root, authority)) {
        return .missing;
    }

    const listener = web_entry orelse return .foreign_only;
    if (listener != .object) return .foreign_only;
    const handlers_val = listener.object.get("Handlers") orelse return .foreign_only;
    if (handlers_val != .object) return .foreign_only;
    const handlers = handlers_val.object;

    // First check whether any handler in this listener proxies to Verde's
    // exact target. If so, never classify as `.foreign_only` (which would
    // falsely report the entry as gone): any extra active Tailscale field or
    // second path becomes `.mixed_with_ours`.
    var has_our_proxy = false;
    var it = handlers.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == .object) {
            if (entry.value_ptr.object.get("Proxy")) |proxy| {
                if (proxy == .string and std.mem.eql(u8, proxy.string, target)) {
                    has_our_proxy = true;
                    break;
                }
            }
        }
    }
    if (!has_our_proxy) return .foreign_only;
    if (foregroundOccupiesPort(root, port, authority)) return .mixed_with_ours;

    const tcp_clean = blk: {
        const entry = tcp_entry orelse break :blk false;
        if (entry != .object) break :blk false;
        const h = entry.object.get("HTTPS") orelse break :blk false;
        if (h != .bool or !h.bool) break :blk false;
        break :blk !hasNonDefaultExtraFields(entry.object, "HTTPS");
    };
    if (!tcp_clean) return .mixed_with_ours;
    if (hasNonDefaultExtraFields(listener.object, "Handlers")) return .mixed_with_ours;

    if (handlers.count() == 1) {
        if (handlers.get("/")) |root_h| {
            if (root_h == .object) {
                if (root_h.object.get("Proxy")) |proxy| {
                    if (proxy == .string and std.mem.eql(u8, proxy.string, target) and !hasNonDefaultExtraFields(root_h.object, "Proxy")) {
                        return if (funnelEnabled(root, authority)) .matching_funnel else .matching;
                    }
                }
            }
        }
    }
    return .mixed_with_ours;
}

fn ensureObject(allocator: std.mem.Allocator, parent: *std.json.ObjectMap, key: []const u8) !*std.json.ObjectMap {
    if (parent.getPtr(key)) |value| return switch (value.*) {
        .object => |*object| object,
        else => error.InvalidTailscaleStatus,
    };
    try parent.put(allocator, key, .{ .object = .empty });
    return &parent.getPtr(key).?.object;
}

fn requestedPort(authority: []const u8) ?[]const u8 {
    const separator = std.mem.findScalarLast(u8, authority, ':') orelse return null;
    const port = authority[separator + 1 ..];
    return if (port.len == 0) null else port;
}

fn validEtag(etag: []const u8) bool {
    if (etag.len == 0 or etag.len > 256) return false;
    for (etag) |byte| if (byte <= ' ' or byte == 0x7f) return false;
    return true;
}

const LocalApiEndpoint = union(enum) {
    unix_socket: []const u8,
    authenticated_localhost: struct {
        port: u16,
        token: []const u8,
    },
};

fn parseLocalApiEndpoint(output: []const u8) !LocalApiEndpoint {
    if (output.len == 0 or output.len > 16 * 1024) return error.InvalidTailscaleCredentials;
    const line = if (std.mem.endsWith(u8, output, "\r\n"))
        output[0 .. output.len - 2]
    else if (std.mem.endsWith(u8, output, "\n"))
        output[0 .. output.len - 1]
    else
        output;
    if (line.len == 0 or line[0] <= ' ' or line[line.len - 1] <= ' ') {
        return error.InvalidTailscaleCredentials;
    }
    if (std.mem.indexOfAny(u8, line, "\r\n") != null) return error.InvalidTailscaleCredentials;

    const unix_prefix = "curl --unix-socket ";
    const unix_suffix = " http://local-tailscaled.sock/localapi/v0/status";
    if (std.mem.startsWith(u8, line, unix_prefix) and std.mem.endsWith(u8, line, unix_suffix)) {
        const path = line[unix_prefix.len .. line.len - unix_suffix.len];
        if (path.len == 0 or path.len > std.Io.Dir.max_path_bytes) {
            return error.InvalidTailscaleCredentials;
        }
        for (path) |byte| if (byte <= ' ' or byte == 0x7f) return error.InvalidTailscaleCredentials;
        return .{ .unix_socket = path };
    }

    const tcp_prefix = "curl -u:";
    const tcp_middle = " http://localhost:";
    const tcp_suffix = "/localapi/v0/status";
    if (!std.mem.startsWith(u8, line, tcp_prefix) or !std.mem.endsWith(u8, line, tcp_suffix)) {
        return error.InvalidTailscaleCredentials;
    }
    const middle = std.mem.indexOfPos(u8, line, tcp_prefix.len, tcp_middle) orelse
        return error.InvalidTailscaleCredentials;
    const token = line[tcp_prefix.len..middle];
    if (token.len == 0 or token.len > 4096) return error.InvalidTailscaleCredentials;
    for (token) |byte| if (byte <= ' ' or byte == 0x7f) return error.InvalidTailscaleCredentials;
    const port_text = line[middle + tcp_middle.len .. line.len - tcp_suffix.len];
    if (port_text.len == 0 or port_text[0] == '0') return error.InvalidTailscaleCredentials;
    for (port_text) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidTailscaleCredentials;
    const port = std.fmt.parseInt(u16, port_text, 10) catch return error.InvalidTailscaleCredentials;
    if (port == 0) return error.InvalidTailscaleCredentials;
    return .{ .authenticated_localhost = .{ .port = port, .token = token } };
}

fn basicAuthorization(allocator: std.mem.Allocator, token: []const u8) ![]u8 {
    const source = try allocator.alloc(u8, token.len + 1);
    defer {
        std.crypto.secureZero(u8, source);
        allocator.free(source);
    }
    source[0] = ':';
    @memcpy(source[1..], token);
    const encoded = try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(source.len));
    _ = std.base64.standard.Encoder.encode(encoded, source);
    return encoded;
}

fn httpStatus(response: []const u8) ?u16 {
    const line_end = std.mem.indexOf(u8, response, "\r\n") orelse return null;
    var fields = std.mem.splitScalar(u8, response[0..line_end], ' ');
    const protocol = fields.next() orelse return null;
    if (!std.mem.startsWith(u8, protocol, "HTTP/")) return null;
    return std.fmt.parseInt(u16, fields.next() orelse return null, 10) catch null;
}

fn validateCasResponse(status: u16, response: []const u8) !void {
    // Tailscale's serve-config LocalAPI handler writes StatusOK only after
    // SetServeConfig succeeds; an ETag mismatch returns PreconditionFailed
    // before the configuration is stored. Other 2xx codes are not accepted.
    return switch (status) {
        200 => {},
        401, 403 => error.TailscalePermissionDenied,
        412 => error.TailscaleServeChanged,
        else => {
            const body = if (std.mem.indexOf(u8, response, "\r\n\r\n")) |idx| response[idx + 4 ..] else response;
            if (isPermissionDeniedText(body)) return error.TailscalePermissionDenied;
            if (std.ascii.findIgnoreCase(body, "https") != null and
                (std.ascii.findIgnoreCase(body, "not enabled") != null or std.ascii.findIgnoreCase(body, "enable https") != null))
            {
                return error.TailscaleHttpsDisabled;
            }
            return error.TailscaleServeConfigureFailed;
        },
    };
}

fn jsonEquivalent(allocator: std.mem.Allocator, left: []const u8, right: []const u8) bool {
    var left_parsed = std.json.parseFromSlice(std.json.Value, allocator, left, .{}) catch return false;
    defer left_parsed.deinit();
    var right_parsed = std.json.parseFromSlice(std.json.Value, allocator, right, .{}) catch return false;
    defer right_parsed.deinit();
    return jsonValuesEqual(left_parsed.value, right_parsed.value);
}

fn jsonValuesEqual(left: std.json.Value, right: std.json.Value) bool {
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .null => true,
        .bool => |value| value == right.bool,
        .integer => |value| value == right.integer,
        .float => |value| value == right.float,
        .number_string => |value| std.mem.eql(u8, value, right.number_string),
        .string => |value| std.mem.eql(u8, value, right.string),
        .array => |array| {
            if (array.items.len != right.array.items.len) return false;
            for (array.items, right.array.items) |left_item, right_item| {
                if (!jsonValuesEqual(left_item, right_item)) return false;
            }
            return true;
        },
        .object => |object| {
            if (object.count() != right.object.count()) return false;
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const right_value = right.object.get(entry.key_ptr.*) orelse return false;
                if (!jsonValuesEqual(entry.value_ptr.*, right_value)) return false;
            }
            return true;
        },
    };
}

const Classification = struct {
    state: ListenerState,
    current_target: ?[]u8 = null,
    handler_count: usize = 0,
};

fn classifyServeStatus(
    allocator: std.mem.Allocator,
    encoded: []const u8,
    authority: []const u8,
    target: []const u8,
) !Classification {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, encoded, .{}) catch
        return error.InvalidTailscaleStatus;
    defer parsed.deinit();
    if (isEmpty(parsed.value)) return .{ .state = .available };
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return .{ .state = .collision },
    };

    const port = requestedPort(authority) orelse return error.InvalidTailscaleStatus;

    if (funnelEnabled(root, authority)) return .{ .state = .collision };
    if (foregroundOccupiesPort(root, port, authority)) return .{ .state = .collision };

    const tcp_value = root.get("TCP") orelse return classifyUnusedTcpPort(root, authority);
    const tcp = switch (tcp_value) {
        .object => |object| object,
        else => return .{ .state = .collision },
    };
    const tcp_handler_value = tcp.get(port) orelse return classifyUnusedTcpPort(root, authority);
    const tcp_handler = switch (tcp_handler_value) {
        .object => |object| object,
        else => return .{ .state = .collision },
    };
    if (tcp_handler.count() != 1) return .{ .state = .collision };
    const https_value = tcp_handler.get("HTTPS") orelse return .{ .state = .collision };
    switch (https_value) {
        .bool => |enabled| if (!enabled) return .{ .state = .collision },
        else => return .{ .state = .collision },
    }

    const web_value = root.get("Web") orelse return .{ .state = .collision };
    const web = switch (web_value) {
        .object => |object| object,
        else => return .{ .state = .collision },
    };
    const listener = web.get(authority) orelse return .{ .state = .collision };
    const listener_object = switch (listener) {
        .object => |object| object,
        else => return .{ .state = .collision },
    };
    if (listener_object.count() != 1) return .{ .state = .collision };
    const handlers_value = listener_object.get("Handlers") orelse return .{ .state = .collision };
    const handlers = switch (handlers_value) {
        .object => |object| object,
        else => return .{ .state = .collision },
    };
    const handler_count = handlers.count();
    const root_handler_value = handlers.get("/") orelse return .{ .state = .collision, .handler_count = handler_count };
    const root_handler = switch (root_handler_value) {
        .object => |object| object,
        else => return .{ .state = .collision, .handler_count = handler_count },
    };
    if (root_handler.count() != 1) return .{ .state = .collision, .handler_count = handler_count };
    const proxy_value = root_handler.get("Proxy") orelse return .{ .state = .collision, .handler_count = handler_count };
    const proxy = switch (proxy_value) {
        .string => |value| value,
        else => return .{ .state = .collision, .handler_count = handler_count },
    };
    const current_target = try redactTarget(allocator, proxy);
    return .{
        .state = if (handler_count == 1 and !funnelEnabled(root, authority) and std.mem.eql(u8, proxy, target))
            .matching
        else
            .collision,
        .current_target = current_target,
        .handler_count = handler_count,
    };
}

fn classifyUnusedTcpPort(root: std.json.ObjectMap, authority: []const u8) Classification {
    const web_value = root.get("Web") orelse return .{ .state = .available };
    const web = switch (web_value) {
        .object => |object| object,
        else => return .{ .state = .collision },
    };
    if (web.get(authority) != null) return .{ .state = .collision };
    return .{ .state = .available };
}

fn foregroundOccupiesPort(root: std.json.ObjectMap, port: []const u8, authority: []const u8) bool {
    const foreground_value = root.get("Foreground") orelse return false;
    const foreground = switch (foreground_value) {
        .object => |object| object,
        else => return true,
    };
    var iterator = foreground.iterator();
    while (iterator.next()) |entry| {
        const config = switch (entry.value_ptr.*) {
            .object => |object| object,
            else => return true,
        };
        if (funnelEnabled(config, authority)) return true;
        const tcp_value = config.get("TCP");
        if (tcp_value) |value| {
            const tcp = switch (value) {
                .object => |object| object,
                else => return true,
            };
            if (tcp.get(port) != null) return true;
        }
        const web_value = config.get("Web") orelse continue;
        const web = switch (web_value) {
            .object => |object| object,
            else => return true,
        };
        if (web.get(authority) != null) return true;
    }
    return false;
}

fn isEmpty(value: std.json.Value) bool {
    return switch (value) {
        .null => true,
        .object => |object| object.count() == 0,
        else => false,
    };
}

fn funnelEnabled(root: std.json.ObjectMap, authority: []const u8) bool {
    const allow_value = root.get("AllowFunnel") orelse return false;
    const allow = switch (allow_value) {
        .object => |object| object,
        else => return true,
    };
    const direct = allow.get(authority);
    if (direct) |value| return switch (value) {
        .bool => |enabled| enabled,
        else => true,
    };
    return false;
}

fn redactTarget(allocator: std.mem.Allocator, target: []const u8) ![]u8 {
    const uri = std.Uri.parse(target) catch return allocator.dupe(u8, "configured");
    if (uri.host == null or uri.scheme.len == 0) return allocator.dupe(u8, "configured");
    for (uri.scheme) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '-' and byte != '.') {
            return allocator.dupe(u8, "configured");
        }
    }
    var host_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    // Raw host like 0.16 Uri.getHost: HostName.fromUri rejects IP literals.
    const host = (uri.host orelse return allocator.dupe(u8, "configured")).toRaw(&host_buffer) catch return allocator.dupe(u8, "configured");
    if (host.len == 0 or std.mem.indexOfAny(u8, host, "\r\n/?#@") != null) {
        return allocator.dupe(u8, "configured");
    }
    const display_host = if (std.mem.indexOfScalar(u8, host, ':') != null)
        try std.fmt.allocPrint(allocator, "[{s}]", .{host})
    else
        try allocator.dupe(u8, host);
    defer allocator.free(display_host);
    return if (uri.port) |port|
        std.fmt.allocPrint(allocator, "{s}://{s}:{d}", .{ uri.scheme, display_host, port })
    else
        std.fmt.allocPrint(allocator, "{s}://{s}", .{ uri.scheme, display_host });
}

fn magicDnsName(allocator: std.mem.Allocator, encoded: []const u8, require_https: bool) ![]u8 {
    const Status = struct {
        BackendState: []const u8,
        Self: struct {
            DNSName: []const u8 = "",
            Online: ?bool = null,
        },
        CertDomains: ?[]const []const u8 = null,
    };
    var parsed = std.json.parseFromSlice(Status, allocator, encoded, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidTailscaleStatus;
    defer parsed.deinit();
    const backend = parsed.value.BackendState;
    if (!std.mem.eql(u8, backend, "Running")) {
        if (std.mem.eql(u8, backend, "NeedsLogin") or std.mem.eql(u8, backend, "NeedsMachineAuth")) {
            return error.TailscaleNotLoggedIn;
        }
        return error.TailscaleNotRunning;
    }
    if (parsed.value.Self.Online) |online| {
        if (!online) return error.NoInternet;
    }
    const raw = std.mem.trimEnd(u8, parsed.value.Self.DNSName, ".");
    if (raw.len == 0) return if (require_https) error.TailscaleHttpsDisabled else error.InvalidTailscaleStatus;
    if (raw.len > 253) return error.InvalidTailscaleStatus;
    for (raw) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-') {
        return error.InvalidTailscaleStatus;
    };
    if (require_https) {
        const domains = parsed.value.CertDomains orelse return error.TailscaleHttpsDisabled;
        var matched = false;
        for (domains) |domain| {
            const trimmed = std.mem.trimEnd(u8, domain, ".");
            if (trimmed.len > 0 and std.ascii.eqlIgnoreCase(trimmed, raw)) {
                matched = true;
                break;
            }
        }
        if (!matched) return error.TailscaleHttpsDisabled;
    }
    return allocator.dupe(u8, raw);
}

const FakeRunner = struct {
    calls: usize = 0,
    outputs: []const CommandResult,
    off_called: bool = false,
    unsafe_called: bool = false,
    cas_calls: usize = 0,
    cas_changed: bool = false,
    cas_config: ?[]u8 = null,

    fn runner(self: *FakeRunner) Runner {
        return .{ .context = self, .run_fn = run, .cas_fn = compareAndSetServeConfig };
    }

    fn deinit(self: *FakeRunner) void {
        if (self.cas_config) |value| std.testing.allocator.free(value);
    }

    fn run(context: *anyopaque, allocator: std.mem.Allocator, argv: []const []const u8) !CommandResult {
        const self: *FakeRunner = @ptrCast(@alignCast(context));
        if (argv.len > 0 and std.mem.eql(u8, argv[argv.len - 1], "off")) self.off_called = true;
        for (argv) |arg| {
            if (std.mem.eql(u8, arg, "reset") or std.mem.eql(u8, arg, "--all")) self.unsafe_called = true;
        }
        const value = self.outputs[self.calls];
        self.calls += 1;
        var localapi = false;
        for (argv) |arg| if (std.mem.eql(u8, arg, "localapi")) {
            localapi = true;
        };
        const stdout = if (localapi)
            try std.fmt.allocPrint(
                allocator,
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nEtag: test-etag\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ value.stdout.len, value.stdout },
            )
        else
            try allocator.dupe(u8, value.stdout);
        return .{
            .code = value.code,
            .stdout = stdout,
            .stderr = try allocator.dupe(u8, value.stderr),
        };
    }

    fn compareAndSetServeConfig(context: *anyopaque, allocator: std.mem.Allocator, _: []const u8, config: []const u8) ![]u8 {
        const self: *FakeRunner = @ptrCast(@alignCast(context));
        self.cas_calls += 1;
        if (self.cas_changed) return error.TailscaleServeChanged;
        if (self.cas_config) |value| allocator.free(value);
        self.cas_config = try allocator.dupe(u8, config);
        return allocator.dupe(u8, "post-etag");
    }
};

test "preflight discovers MagicDNS and reuses only the exact Verde mapping" {
    const outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net.\",\"Online\":true},\"CertDomains\":[\"runtime.tail.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:7420\"}}}}}"), .stderr = @constCast("") },
    };
    var fake: FakeRunner = .{ .outputs = &outputs };
    defer fake.deinit();
    var prepared = try prepare(std.testing.allocator, fake.runner(), 7420, 443);
    defer prepared.deinit();
    try std.testing.expectEqualStrings("https://runtime.tail.ts.net", prepared.origin);
    try std.testing.expectEqualStrings("https://runtime.tail.ts.net:443", prepared.listener_url);
    try std.testing.expectEqual(ListenerState.matching, prepared.state);
}

test "occupied ServeConfig forms are collisions" {
    const fixtures = [_][]const u8{
        // A raw TCP forward owns the requested TCP port without a Web entry.
        "{\"TCP\":{\"443\":{\"TCPForward\":\"127.0.0.1:22\"}}}",
        // Plain HTTP is not Verde's HTTPS listener, even with the same proxy.
        "{\"TCP\":{\"443\":{\"HTTP\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:7420\"}}}}}",
        // An HTTPS TCP handler without its Web route is only a partial config.
        "{\"TCP\":{\"443\":{\"HTTPS\":true}}}",
        // A malformed handler still occupies the requested TCP key.
        "{\"TCP\":{\"443\":[]}}",
        // The full HTTPS listener exists, but its root proxy belongs elsewhere.
        "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:8080\"}}}}}",
        // Foreground listeners are never owned by Verde's background command.
        "{\"Foreground\":{\"session-1\":{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:7420\"}}}}}}}",
        // Orphan Funnel authorization still exposes the requested authority.
        "{\"AllowFunnel\":{\"runtime.tail.ts.net:443\":true}}",
        // Foreground Funnel authorization occupies the authority without TCP/Web.
        "{\"Foreground\":{\"session-1\":{\"AllowFunnel\":{\"runtime.tail.ts.net:443\":true}}}}",
    };
    for (fixtures) |fixture| {
        const classification = try classifyServeStatus(
            std.testing.allocator,
            fixture,
            "runtime.tail.ts.net:443",
            "http://127.0.0.1:7420",
        );
        defer if (classification.current_target) |value| std.testing.allocator.free(value);
        try std.testing.expectEqual(ListenerState.collision, classification.state);
    }
}

test "verbose LocalAPI snapshot decodes content length and chunked framing" {
    const content_length_response =
        "HTTP/1.1 200 OK\r\nEtag: length-etag\r\nContent-Length: 2\r\n\r\n{}";
    const length_bytes = try std.testing.allocator.dupe(u8, content_length_response);
    defer std.testing.allocator.free(length_bytes);
    const length_snapshot = try parseServeSnapshot(length_bytes);
    try std.testing.expectEqualStrings("length-etag", length_snapshot.etag);
    try std.testing.expectEqualStrings("{}", length_snapshot.config);

    const chunked_response =
        "HTTP/1.1 200 OK\r\nEtag: chunk-etag\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "1\r\n{\r\n1\r\n}\r\n0\r\nX-Verified: yes\r\n\r\n";
    const chunked_bytes = try std.testing.allocator.dupe(u8, chunked_response);
    defer std.testing.allocator.free(chunked_bytes);
    const chunked_snapshot = try parseServeSnapshot(chunked_bytes);
    try std.testing.expectEqualStrings("chunk-etag", chunked_snapshot.etag);
    try std.testing.expectEqualStrings("{}", chunked_snapshot.config);
}

test "local-creds parser accepts official Unix and authenticated localhost forms" {
    const unix = try parseLocalApiEndpoint(
        "curl --unix-socket /var/run/tailscale/tailscaled.sock http://local-tailscaled.sock/localapi/v0/status\n",
    );
    try std.testing.expectEqualStrings("/var/run/tailscale/tailscaled.sock", unix.unix_socket);
    const relative_unix = try parseLocalApiEndpoint(
        "curl --unix-socket tailscaled.sock http://local-tailscaled.sock/localapi/v0/status\n",
    );
    try std.testing.expectEqualStrings("tailscaled.sock", relative_unix.unix_socket);

    const localhost = try parseLocalApiEndpoint(
        "curl -u:x http://localhost:52808/localapi/v0/status\n",
    );
    try std.testing.expectEqual(@as(u16, 52808), localhost.authenticated_localhost.port);
    try std.testing.expectEqual(@as(usize, 1), localhost.authenticated_localhost.token.len);
    const authorization = try basicAuthorization(std.testing.allocator, localhost.authenticated_localhost.token);
    defer {
        std.crypto.secureZero(u8, authorization);
        std.testing.allocator.free(authorization);
    }
    try std.testing.expectEqual(@as(usize, 4), authorization.len);

    try std.testing.expectError(
        error.InvalidTailscaleCredentials,
        parseLocalApiEndpoint("Serving LocalAPI proxy on http://localhost:1234"),
    );
    try std.testing.expectError(
        error.InvalidTailscaleCredentials,
        parseLocalApiEndpoint("curl -u:x http://localhost:052808/localapi/v0/status\n"),
    );
    try std.testing.expectError(
        error.InvalidTailscaleCredentials,
        parseLocalApiEndpoint("curl -u:x http://127.0.0.1:52808/localapi/v0/status\n"),
    );
    try std.testing.expectError(
        error.InvalidTailscaleCredentials,
        parseLocalApiEndpoint(" curl --unix-socket relative.sock http://local-tailscaled.sock/localapi/v0/status\n"),
    );
}

test "cleanup removes only an unchanged exact mapping without reset" {
    const outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net.\"}}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:7420\"}}}}}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast(""), .stderr = @constCast("") },
    };
    var fake: FakeRunner = .{ .outputs = &outputs };
    defer fake.deinit();
    try std.testing.expectEqual(Cleanup.removed, try rollbackExact(
        std.testing.allocator,
        fake.runner(),
        "https://runtime.tail.ts.net",
        "http://127.0.0.1:7420",
        443,
        "test-etag",
    ));
    try std.testing.expectEqual(@as(usize, 1), fake.cas_calls);
    try std.testing.expect(!fake.off_called);
    try std.testing.expect(!fake.unsafe_called);
}

test "cleanup preserves an exact mapping when its CAS snapshot changes" {
    const outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net\"}}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:7420\"}}}}}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:7420\"}}}}}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:7420\"}}}}}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:7420\"}}}}}"), .stderr = @constCast("") },
    };
    var fake: FakeRunner = .{ .outputs = &outputs, .cas_changed = true };
    defer fake.deinit();
    try std.testing.expectEqual(Cleanup.preserved_changed, try rollbackExact(
        std.testing.allocator,
        fake.runner(),
        "https://runtime.tail.ts.net",
        "http://127.0.0.1:7420",
        443,
        "test-etag",
    ));
    try std.testing.expectEqual(@as(usize, MAX_CAS_RETRIES), fake.cas_calls);
    try std.testing.expect(fake.cas_config == null);
}

test "writePendingIntent records verde_owned before mutation so kill after apply still cleans up" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const state_dir = buffer[0..length];
    var prepared: Prepared = .{
        .allocator = std.testing.allocator,
        .origin = try std.testing.allocator.dupe(u8, "https://runtime.tail.ts.net"),
        .listener_url = try std.testing.allocator.dupe(u8, "https://runtime.tail.ts.net:443"),
        .target = try std.testing.allocator.dupe(u8, "http://127.0.0.1:6783"),
        .current_target = null,
        .etag = try std.testing.allocator.dupe(u8, "test-etag"),
        .desired_config = try std.testing.allocator.dupe(u8, "{}"),
        .handler_count = 0,
        .https_port = 443,
        .state = .available,
    };
    defer prepared.deinit();
    try std.testing.expectEqual(
        PendingIntentState.created,
        try writePendingIntent(std.testing.io, std.testing.allocator, state_dir, prepared),
    );

    const encoded = try tmp.dir.readFileAlloc(std.testing.io, STATE_FILE, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(encoded);
    var intent = try std.json.parseFromSlice(Intent, std.testing.allocator, encoded, .{ .ignore_unknown_fields = true });
    defer intent.deinit();
    // Recorded as verde_owned BEFORE apply so a SIGKILL right after Tailscale
    // mutation still allows turning off to remove Verde's entry.
    try std.testing.expect(intent.value.verde_owned);
    try std.testing.expect(intent.value.owned_etag == null);
    try std.testing.expectEqualStrings(prepared.origin, intent.value.origin);
    try std.testing.expectEqualStrings(prepared.target, intent.value.target);

    // Simulate kill right after Tailscale accepted the config (writeIntent never ran):
    // cleanupSaved still removes Verde's entry cleanly.
    const cleanup_outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net.\"}}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}"), .stderr = @constCast("") },
    };
    var cleanup_fake: FakeRunner = .{ .outputs = &cleanup_outputs };
    defer cleanup_fake.deinit();
    try std.testing.expectEqual(Cleanup.removed, try cleanupSaved(std.testing.io, std.testing.allocator, cleanup_fake.runner(), state_dir));
    try std.testing.expectEqual(@as(usize, 1), cleanup_fake.cas_calls);
}

test "foreign target diagnostics redact credentials and request details" {
    const outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.102.3"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net\",\"Online\":true},\"CertDomains\":[\"runtime.tail.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"https://alice:secret@foreign.example:8443/private/token?api_key=hunter2#fragment\"}}}}}"), .stderr = @constCast("") },
    };
    var fake: FakeRunner = .{ .outputs = &outputs };
    defer fake.deinit();
    var prepared = try prepare(std.testing.allocator, fake.runner(), 7420, 443);
    defer prepared.deinit();
    try std.testing.expectEqualStrings("https://foreign.example:8443", prepared.current_target.?);
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, diagnostic(prepared), .{});
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "alice") == null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "private") == null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "hunter2") == null);
    try std.testing.expect(std.mem.indexOf(u8, encoded, "fragment") == null);
}

test "an unrelated 443 listener allows a dedicated Verde HTTPS port" {
    const outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net\",\"Online\":true},\"CertDomains\":[\"runtime.tail.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:8080\"}}}}}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast(""), .stderr = @constCast("") },
    };
    var fake: FakeRunner = .{ .outputs = &outputs };
    defer fake.deinit();
    var prepared = try prepare(std.testing.allocator, fake.runner(), 7420, 8443);
    defer prepared.deinit();
    try std.testing.expectEqual(ListenerState.available, prepared.state);
    try std.testing.expectEqualStrings("https://runtime.tail.ts.net:8443", prepared.origin);
    try apply(std.testing.allocator, fake.runner(), &prepared);
    try std.testing.expectEqual(@as(usize, 1), fake.cas_calls);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    const classification = try classifyServeStatus(
        std.testing.allocator,
        fake.cas_config.?,
        "runtime.tail.ts.net:8443",
        "http://127.0.0.1:7420",
    );
    defer if (classification.current_target) |value| std.testing.allocator.free(value);
    try std.testing.expectEqual(ListenerState.matching, classification.state);
    try std.testing.expect(!fake.unsafe_called);
}

test "null serve status builds a valid configured serve config" {
    const outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net\",\"Online\":true},\"CertDomains\":[\"runtime.tail.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("null"), .stderr = @constCast("") },
    };
    var fake: FakeRunner = .{ .outputs = &outputs };
    defer fake.deinit();
    var prepared = try prepare(std.testing.allocator, fake.runner(), 7420, 443);
    defer prepared.deinit();
    try std.testing.expectEqual(ListenerState.available, prepared.state);
    const classification = try classifyServeStatus(
        std.testing.allocator,
        prepared.desired_config.?,
        "runtime.tail.ts.net:443",
        "http://127.0.0.1:7420",
    );
    defer if (classification.current_target) |value| std.testing.allocator.free(value);
    try std.testing.expectEqual(ListenerState.matching, classification.state);
}

test "status separates stopped, signed out, offline, and HTTPS disabled" {
    try std.testing.expectError(
        error.TailscaleNotRunning,
        magicDnsName(std.testing.allocator, "{\"BackendState\":\"Stopped\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net.\"}}", true),
    );
    try std.testing.expectError(
        error.TailscaleNotLoggedIn,
        magicDnsName(std.testing.allocator, "{\"BackendState\":\"NeedsLogin\",\"Self\":{\"DNSName\":\"\"}}", true),
    );
    try std.testing.expectError(
        error.NoInternet,
        magicDnsName(std.testing.allocator, "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net.\",\"Online\":false},\"CertDomains\":[\"runtime.tail.ts.net\"]}", true),
    );
    try std.testing.expectError(
        error.TailscaleHttpsDisabled,
        magicDnsName(std.testing.allocator, "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net.\",\"Online\":true}}", true),
    );
    try std.testing.expectError(
        error.TailscaleHttpsDisabled,
        magicDnsName(std.testing.allocator, "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net.\",\"Online\":true},\"CertDomains\":[]}", true),
    );
    // Cleanup does not require CertDomains to be enabled.
    const cleanup_dns = try magicDnsName(std.testing.allocator, "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net.\"}}", false);
    defer std.testing.allocator.free(cleanup_dns);
    try std.testing.expectEqualStrings("runtime.tail.ts.net", cleanup_dns);

    try std.testing.expectError(
        error.TailscaleHttpsDisabled,
        validateCasResponse(400, "HTTP/1.1 400 Bad Request\r\n\r\nHTTPS is not enabled on your tailnet"),
    );
    try std.testing.expectError(error.TailscaleServeChanged, validateCasResponse(412, "HTTP/1.1 412 Precondition Failed\r\n\r\n"));
}

test "Verde can update its own owned Serve mapping when its local gateway port moves" {
    const outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net\",\"Online\":true},\"CertDomains\":[\"runtime.tail.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}"), .stderr = @constCast("") },
    };
    var fake: FakeRunner = .{ .outputs = &outputs };
    defer fake.deinit();
    var prepared = try prepareWithOwned(std.testing.allocator, fake.runner(), 6784, 443, .{
        .origin = "https://runtime.tail.ts.net",
        .target = "http://127.0.0.1:6783",
        .https_port = 443,
        .owned_etag = "test-etag",
    });
    defer prepared.deinit();
    try std.testing.expectEqual(ListenerState.available, prepared.state);
    try apply(std.testing.allocator, fake.runner(), &prepared);
    const classification = try classifyServeStatus(
        std.testing.allocator,
        fake.cas_config.?,
        "runtime.tail.ts.net:443",
        "http://127.0.0.1:6784",
    );
    defer if (classification.current_target) |value| std.testing.allocator.free(value);
    try std.testing.expectEqual(ListenerState.matching, classification.state);
}

test "SystemRunner enforces its deadline on a hanging subprocess" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system_runner: SystemRunner = .{ .io = std.testing.io, .timeout_ms = 100 };
    try std.testing.expectError(
        error.TailscaleTimedOut,
        system_runner.runner().run(std.testing.allocator, &.{ "sleep", "5" }),
    );
}

test "resolveCliForOs prefers PATH and falls back to macOS Tailscale.app bundle" {
    const FakeFs = struct {
        paths: []const []const u8,

        fn exists(ctx: ?*anyopaque, candidate: []const u8) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            for (self.paths) |p| if (std.mem.eql(u8, p, candidate)) return true;
            return false;
        }
    };

    // PATH wins when both PATH and Tailscale.app exist.
    var both: FakeFs = .{ .paths = &.{ "/usr/local/bin/tailscale", MACOS_APP_CLI_PATH } };
    const from_path = (try resolveCliForOs(.macos, std.testing.allocator, "/usr/local/bin:/usr/bin", "/Users/alice", FakeFs.exists, &both)).?;
    defer std.testing.allocator.free(from_path);
    try std.testing.expectEqualStrings("/usr/local/bin/tailscale", from_path);

    // Without "Install CLI", macOS falls back to /Applications/Tailscale.app/Contents/MacOS/Tailscale.
    var app_only: FakeFs = .{ .paths = &.{MACOS_APP_CLI_PATH} };
    const from_app = (try resolveCliForOs(.macos, std.testing.allocator, "/usr/bin:/bin", "/Users/alice", FakeFs.exists, &app_only)).?;
    defer std.testing.allocator.free(from_app);
    try std.testing.expectEqualStrings(MACOS_APP_CLI_PATH, from_app);

    // User-local ~/Applications/Tailscale.app is also found on macOS.
    var user_app: FakeFs = .{ .paths = &.{"/Users/alice/Applications/Tailscale.app/Contents/MacOS/Tailscale"} };
    const from_home = (try resolveCliForOs(.macos, std.testing.allocator, "/usr/bin:/bin", "/Users/alice", FakeFs.exists, &user_app)).?;
    defer std.testing.allocator.free(from_home);
    try std.testing.expectEqualStrings("/Users/alice/Applications/Tailscale.app/Contents/MacOS/Tailscale", from_home);

    // Linux never checks macOS app bundles.
    try std.testing.expect((try resolveCliForOs(.linux, std.testing.allocator, "/usr/bin:/bin", "/home/alice", FakeFs.exists, &app_only)) == null);
}

test "prepareAutoPort picks 8443 when 443 is taken and preserves the other app's entry" {
    const existing = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:3000\"}}}}}";
    const outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net\",\"Online\":true},\"CertDomains\":[\"runtime.tail.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast(existing), .stderr = @constCast("") },
    };
    var fake: FakeRunner = .{ .outputs = &outputs };
    defer fake.deinit();
    var prepared = try prepareAutoPort(std.testing.allocator, fake.runner(), 6783, 443, null);
    defer prepared.deinit();
    try std.testing.expectEqual(ListenerState.available, prepared.state);
    try std.testing.expectEqual(@as(u16, 8443), prepared.https_port);
    try std.testing.expectEqualStrings("https://runtime.tail.ts.net:8443", prepared.origin);
    try apply(std.testing.allocator, fake.runner(), &prepared);
    // Other app's 443 entry is completely preserved alongside Verde's 8443 entry.
    const other = try classifyServeStatus(std.testing.allocator, fake.cas_config.?, "runtime.tail.ts.net:443", "http://127.0.0.1:3000");
    defer if (other.current_target) |v| std.testing.allocator.free(v);
    try std.testing.expectEqual(ListenerState.matching, other.state);
    const verde = try classifyServeStatus(std.testing.allocator, fake.cas_config.?, "runtime.tail.ts.net:8443", "http://127.0.0.1:6783");
    defer if (verde.current_target) |v| std.testing.allocator.free(v);
    try std.testing.expectEqual(ListenerState.matching, verde.state);
}

test "prepareAutoPort skips 443 and 8443 to 10000, and keeps remembered port on later starts" {
    const busy_443_8443 =
        "{\"TCP\":{\"443\":{\"HTTPS\":true},\"8443\":{\"HTTPS\":true}}," ++
        "\"Web\":{\"runtime.tail.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:3000\"}}}," ++
        "\"runtime.tail.ts.net:8443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:3001\"}}}}}";
    const outputs1 = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net\",\"Online\":true},\"CertDomains\":[\"runtime.tail.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast(busy_443_8443), .stderr = @constCast("") },
    };
    var fake1: FakeRunner = .{ .outputs = &outputs1 };
    defer fake1.deinit();
    var prepared1 = try prepareAutoPort(std.testing.allocator, fake1.runner(), 6783, 443, null);
    defer prepared1.deinit();
    try std.testing.expectEqual(ListenerState.available, prepared1.state);
    try std.testing.expectEqual(@as(u16, 10000), prepared1.https_port);
    try std.testing.expectEqualStrings("https://runtime.tail.ts.net:10000", prepared1.origin);

    // On a later start when 443 is free again, preferring the remembered port (10000) keeps it stable for paired phones.
    const outputs2 = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net\",\"Online\":true},\"CertDomains\":[\"runtime.tail.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"TCP\":{\"10000\":{\"HTTPS\":true}},\"Web\":{\"runtime.tail.ts.net:10000\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}"), .stderr = @constCast("") },
    };
    var fake2: FakeRunner = .{ .outputs = &outputs2 };
    defer fake2.deinit();
    var prepared2 = try prepareAutoPort(std.testing.allocator, fake2.runner(), 6783, 10000, null);
    defer prepared2.deinit();
    try std.testing.expectEqual(ListenerState.matching, prepared2.state);
    try std.testing.expectEqual(@as(u16, 10000), prepared2.https_port);
}

test "prepareAutoPort reports collision only when every candidate port is occupied" {
    var cfg: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.writer.writeAll("{\"TCP\":{");
    for (AUTO_HTTPS_FALLBACK_PORTS, 0..) |port, i| {
        if (i > 0) try cfg.writer.writeByte(',');
        try cfg.writer.print("\"{d}\":{{\"HTTPS\":true}}", .{port});
    }
    try cfg.writer.writeAll("},\"Web\":{");
    for (AUTO_HTTPS_FALLBACK_PORTS, 0..) |port, i| {
        if (i > 0) try cfg.writer.writeByte(',');
        try cfg.writer.print("\"runtime.tail.ts.net:{d}\":{{\"Handlers\":{{\"/\":{{\"Proxy\":\"http://127.0.0.1:3000\"}}}}}}", .{port});
    }
    try cfg.writer.writeAll("}}");
    const outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"runtime.tail.ts.net\",\"Online\":true},\"CertDomains\":[\"runtime.tail.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = cfg.written(), .stderr = @constCast("") },
    };
    var fake: FakeRunner = .{ .outputs = &outputs };
    defer fake.deinit();
    var prepared = try prepareAutoPort(std.testing.allocator, fake.runner(), 6783, 443, null);
    defer prepared.deinit();
    try std.testing.expectEqual(ListenerState.collision, prepared.state);
}

test "cleanup removes only Verde entry after another app changed Tailscale and retries on CAS conflict" {
    const RetryRunner = struct {
        calls: usize = 0,
        cas_calls: usize = 0,
        last_etag: ?[]u8 = null,
        last_config: ?[]u8 = null,

        fn runner(self: *@This()) Runner {
            return .{ .context = self, .run_fn = run, .cas_fn = cas };
        }

        fn deinit(self: *@This()) void {
            if (self.last_etag) |v| std.testing.allocator.free(v);
            if (self.last_config) |v| std.testing.allocator.free(v);
        }

        fn run(ctx: *anyopaque, a: std.mem.Allocator, argv: []const []const u8) !CommandResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (argv.len >= 2 and std.mem.eql(u8, argv[1], "status")) {
                return .{ .code = 0, .stdout = try a.dupe(u8, "{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\"}}"), .stderr = try a.dupe(u8, "") };
            }
            // First read: etag-v2 (another app added port 3000). Second read after 412: etag-v3 (another app added port 9000 too).
            const etag = if (self.cas_calls == 0) "etag-v2" else "etag-v3";
            const body = if (self.cas_calls == 0)
                "{\"TCP\":{\"443\":{\"HTTPS\":true},\"3000\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}},\"box.ts.net:3000\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:3000\"}}}}}"
            else
                "{\"TCP\":{\"443\":{\"HTTPS\":true},\"3000\":{\"HTTPS\":true},\"9000\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}},\"box.ts.net:3000\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:3000\"}}},\"box.ts.net:9000\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:9000\"}}}}}";
            const stdout = try std.fmt.allocPrint(a, "HTTP/1.1 200 OK\r\nEtag: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ etag, body.len, body });
            return .{ .code = 0, .stdout = stdout, .stderr = try a.dupe(u8, "") };
        }

        fn cas(ctx: *anyopaque, a: std.mem.Allocator, etag: []const u8, config: []const u8) ![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cas_calls += 1;
            if (self.last_etag) |v| a.free(v);
            self.last_etag = try a.dupe(u8, etag);
            if (self.cas_calls == 1) return error.TailscaleServeChanged; // simulate concurrent edit
            if (self.last_config) |v| a.free(v);
            self.last_config = try a.dupe(u8, config);
            return a.dupe(u8, "etag-v4");
        }
    };

    var retry_runner: RetryRunner = .{};
    defer retry_runner.deinit();
    // Stale saved ETag ("stale-etag-v1") must NOT block removal!
    try std.testing.expectEqual(Cleanup.removed, try rollbackExact(
        std.testing.allocator,
        retry_runner.runner(),
        "https://box.ts.net",
        "http://127.0.0.1:6783",
        443,
        "stale-etag-v1",
    ));
    try std.testing.expectEqual(@as(usize, 2), retry_runner.cas_calls);
    try std.testing.expectEqualStrings("etag-v3", retry_runner.last_etag.?);
    // Verde's 443 entry is gone, while both other apps (3000 and 9000) remain intact.
    const cfg = retry_runner.last_config.?;
    try std.testing.expectEqual(OwnedEntryState.missing, try classifyOwnedEntry(std.testing.allocator, cfg, "box.ts.net:443", "http://127.0.0.1:6783"));
    try std.testing.expectEqual(OwnedEntryState.matching, try classifyOwnedEntry(std.testing.allocator, cfg, "box.ts.net:3000", "http://127.0.0.1:3000"));
    try std.testing.expectEqual(OwnedEntryState.matching, try classifyOwnedEntry(std.testing.allocator, cfg, "box.ts.net:9000", "http://127.0.0.1:9000"));
}

test "Verde repairs its own entry after local port change, HTTPS port change, or Tailscale computer rename, and cleans up after rename" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(state_dir);

    // 1. Computer renamed from old-box.ts.net to new-box.ts.net while another app sits on 3000.
    const renamed_config =
        "{\"TCP\":{\"443\":{\"HTTPS\":true},\"3000\":{\"HTTPS\":true}}," ++
        "\"Web\":{\"old-box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}," ++
        "\"old-box.ts.net:3000\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:3000\"}}}}}";
    const prior: OwnedPrior = .{
        .origin = "https://old-box.ts.net",
        .target = "http://127.0.0.1:6783",
        .https_port = 443,
        .owned_etag = "old-etag",
    };
    try restorePriorIntent(std.testing.io, std.testing.allocator, state_dir, prior);

    const repair_outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"new-box.ts.net.\",\"Online\":true},\"CertDomains\":[\"new-box.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast(renamed_config), .stderr = @constCast("") },
    };
    var fake_repair: FakeRunner = .{ .outputs = &repair_outputs };
    defer fake_repair.deinit();
    var prepared = try prepareAutoPort(std.testing.allocator, fake_repair.runner(), 6784, 443, prior);
    defer prepared.deinit();
    try std.testing.expectEqual(ListenerState.available, prepared.state);
    try std.testing.expectEqualStrings("https://new-box.ts.net", prepared.origin);
    // writePendingIntent updates the intent without TailscaleIntentConflict and keeps `previous`.
    _ = try writePendingIntent(std.testing.io, std.testing.allocator, state_dir, prepared);
    try apply(std.testing.allocator, fake_repair.runner(), &prepared);
    try writeIntent(std.testing.io, std.testing.allocator, state_dir, prepared);

    // Old entry replaced atomically with new-box.ts.net:443 -> 6784; other app on 3000 preserved!
    try std.testing.expect(std.mem.indexOf(u8, fake_repair.cas_config.?, "old-box.ts.net:443") == null);
    try std.testing.expectEqual(OwnedEntryState.matching, try classifyOwnedEntry(std.testing.allocator, fake_repair.cas_config.?, "new-box.ts.net:443", "http://127.0.0.1:6784"));
    try std.testing.expectEqual(OwnedEntryState.matching, try classifyOwnedEntry(std.testing.allocator, fake_repair.cas_config.?, "old-box.ts.net:3000", "http://127.0.0.1:3000"));

    // 2. Turn off cleanly even after a rename without repairing first.
    const off_outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"renamed-again.ts.net.\"}}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast(fake_repair.cas_config.?), .stderr = @constCast("") },
    };
    var fake_off: FakeRunner = .{ .outputs = &off_outputs };
    defer fake_off.deinit();
    try std.testing.expectEqual(Cleanup.removed, try cleanupSaved(std.testing.io, std.testing.allocator, fake_off.runner(), state_dir));
    try std.testing.expectEqual(OwnedEntryState.missing, try classifyOwnedEntry(std.testing.allocator, fake_off.cas_config.?, "new-box.ts.net:443", "http://127.0.0.1:6784"));
    try std.testing.expectEqual(OwnedEntryState.matching, try classifyOwnedEntry(std.testing.allocator, fake_off.cas_config.?, "old-box.ts.net:3000", "http://127.0.0.1:3000"));
}

test "Funnel on Verde port is rejected on prepare and cleanly removed on turn-off" {
    const funneled =
        "{\"TCP\":{\"443\":{\"HTTPS\":true},\"3000\":{\"HTTPS\":true}}," ++
        "\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}," ++
        "\"box.ts.net:3000\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:3000\"}}}}," ++
        "\"AllowFunnel\":{\"box.ts.net:443\":true}}";
    const prep_outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast(funneled), .stderr = @constCast("") },
    };
    var fake_prep: FakeRunner = .{ .outputs = &prep_outputs };
    defer fake_prep.deinit();
    try std.testing.expectError(error.TailscaleFunnelEnabled, prepareAutoPort(std.testing.allocator, fake_prep.runner(), 6783, 443, .{
        .origin = "https://box.ts.net",
        .target = "http://127.0.0.1:6783",
        .https_port = 443,
    }));

    // Turning off removes TCP[443], Web[box.ts.net:443], AND AllowFunnel[box.ts.net:443], leaving 3000 intact.
    const off_outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\"}}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast(funneled), .stderr = @constCast("") },
    };
    var fake_off: FakeRunner = .{ .outputs = &off_outputs };
    defer fake_off.deinit();
    try std.testing.expectEqual(Cleanup.removed, try rollbackExact(std.testing.allocator, fake_off.runner(), "https://box.ts.net", "http://127.0.0.1:6783", 443, null));
    try std.testing.expect(std.mem.indexOf(u8, fake_off.cas_config.?, "AllowFunnel") == null);
    try std.testing.expectEqual(OwnedEntryState.missing, try classifyOwnedEntry(std.testing.allocator, fake_off.cas_config.?, "box.ts.net:443", "http://127.0.0.1:6783"));
    try std.testing.expectEqual(OwnedEntryState.matching, try classifyOwnedEntry(std.testing.allocator, fake_off.cas_config.?, "box.ts.net:3000", "http://127.0.0.1:3000"));
}

test "HTTP 403 or access denied from Tailscale LocalAPI maps to TailscalePermissionDenied" {
    try std.testing.expectError(
        error.TailscalePermissionDenied,
        validateCasResponse(403, "HTTP/1.1 403 Forbidden\r\n\r\nAccess denied: serve config denied"),
    );
    try std.testing.expectError(
        error.TailscalePermissionDenied,
        validateCasResponse(500, "HTTP/1.1 500 Internal Server Error\r\n\r\nAccess denied: serve config denied"),
    );
}

test "extra Tailscale fields in Verde entry never misclassify as gone" {
    // Non-trivial extra field on handler, listener, or TCP entry classifies as mixed_with_ours (NOT foreign_only/missing).
    const extra_handler_field =
        "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\",\"Text\":\"extra\"}}}}}";
    try std.testing.expectEqual(
        OwnedEntryState.mixed_with_ours,
        try classifyOwnedEntry(std.testing.allocator, extra_handler_field, "box.ts.net:443", "http://127.0.0.1:6783"),
    );
    const extra_listener_field =
        "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}},\"Extra\":true}}}";
    try std.testing.expectEqual(
        OwnedEntryState.mixed_with_ours,
        try classifyOwnedEntry(std.testing.allocator, extra_listener_field, "box.ts.net:443", "http://127.0.0.1:6783"),
    );
    const extra_tcp_field =
        "{\"TCP\":{\"443\":{\"HTTPS\":true,\"TerminateTLS\":\"box.ts.net\"}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}";
    try std.testing.expectEqual(
        OwnedEntryState.mixed_with_ours,
        try classifyOwnedEntry(std.testing.allocator, extra_tcp_field, "box.ts.net:443", "http://127.0.0.1:6783"),
    );
    // Benign zero/empty fields (e.g. Go empty defaults) still classify as matching so Verde cleans them up cleanly.
    const benign_extra =
        "{\"TCP\":{\"443\":{\"HTTPS\":true,\"TCPForward\":\"\"}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\",\"Text\":\"\"}}}}}";
    try std.testing.expectEqual(
        OwnedEntryState.matching,
        try classifyOwnedEntry(std.testing.allocator, benign_extra, "box.ts.net:443", "http://127.0.0.1:6783"),
    );
}

test "moving to 8443 after a second path was added on 443 retains 443 until gone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(state_dir);

    const prior: OwnedPrior = .{
        .origin = "https://box.ts.net",
        .target = "http://127.0.0.1:6783",
        .https_port = 443,
        .owned_etag = "etag-1",
    };
    try restorePriorIntent(std.testing.io, std.testing.allocator, state_dir, prior);

    const mixed_443 =
        "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"},\"/other\":{\"Proxy\":\"http://127.0.0.1:9000\"}}}}}";
    const prep_outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast(mixed_443), .stderr = @constCast("") },
    };
    var fake_prep: FakeRunner = .{ .outputs = &prep_outputs };
    defer fake_prep.deinit();
    var prepared = try prepareAutoPort(std.testing.allocator, fake_prep.runner(), 6783, 443, prior);
    defer prepared.deinit();
    try std.testing.expectEqual(@as(u16, 8443), prepared.https_port);
    try std.testing.expect(prepared.retained_previous != null);
    try std.testing.expectEqual(@as(u16, 443), prepared.retained_previous.?.https_port);

    _ = try writePendingIntent(std.testing.io, std.testing.allocator, state_dir, prepared);
    try apply(std.testing.allocator, fake_prep.runner(), &prepared);
    try writeIntent(std.testing.io, std.testing.allocator, state_dir, prepared);

    // tailscale-serve.json still remembers 443 in `previous`!
    var saved = (try readSavedIntent(std.testing.io, std.testing.allocator, state_dir)).?;
    defer saved.deinit();
    try std.testing.expectEqual(@as(u16, 8443), saved.value.https_port);
    try std.testing.expect(saved.value.previous != null);
    try std.testing.expectEqual(@as(u16, 443), saved.value.previous.?.https_port);

    // Turning off removes 8443 cleanly, leaves 443's `/other` untouched, keeps 443 recorded, and returns preserved_changed.
    const off_outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\"}}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast(fake_prep.cas_config.?), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\"}}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast(fake_prep.cas_config.?), .stderr = @constCast("") },
    };
    var fake_off: FakeRunner = .{ .outputs = &off_outputs };
    defer fake_off.deinit();
    try std.testing.expectEqual(Cleanup.preserved_changed, try cleanupSaved(std.testing.io, std.testing.allocator, fake_off.runner(), state_dir));
    // 8443 was removed, while 443 (with `/other`) stayed untouched.
    try std.testing.expectEqual(OwnedEntryState.missing, try classifyOwnedEntry(std.testing.allocator, fake_off.cas_config.?, "box.ts.net:8443", "http://127.0.0.1:6783"));
    try std.testing.expect(try serveConfigTargetsAnyPort(std.testing.allocator, fake_off.cas_config.?, &.{6783}));
    // Recorded intent now tracks the remaining 443 entry.
    var remaining = (try readSavedIntent(std.testing.io, std.testing.allocator, state_dir)).?;
    defer remaining.deinit();
    try std.testing.expectEqual(@as(u16, 443), remaining.value.https_port);
}

test "buildRemovedServeConfig keeps shared TCP port setting while another Web entry uses that port" {
    // Computer was renamed from old-box.ts.net to new-box.ts.net and another app
    // now serves new-box.ts.net:443 while Verde's old entry sits at old-box.ts.net:443.
    const shared_port_config =
        "{\"TCP\":{\"443\":{\"HTTPS\":true}}," ++
        "\"Web\":{\"old-box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}," ++
        "\"new-box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:3000\"}}}}}";
    const removed = try buildRemovedServeConfig(std.testing.allocator, shared_port_config, "old-box.ts.net:443");
    defer std.testing.allocator.free(removed);

    // Verde's old entry is gone, but TCP["443"] AND new-box.ts.net:443 remain intact!
    try std.testing.expect(std.mem.indexOf(u8, removed, "old-box.ts.net:443") == null);
    try std.testing.expectEqual(OwnedEntryState.matching, try classifyOwnedEntry(std.testing.allocator, removed, "new-box.ts.net:443", "http://127.0.0.1:3000"));
    try std.testing.expect(!(try serveConfigTargetsAnyPort(std.testing.allocator, removed, &.{6783})));
    try std.testing.expect(try serveConfigTargetsAnyPort(std.testing.allocator, removed, &.{3000}));
}

test "serveConfigTargetsAnyPort detects Web, TCPForward, and Foreground targets on Verde port" {
    const web_cfg = "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}";
    try std.testing.expect(try serveConfigTargetsAnyPort(std.testing.allocator, web_cfg, &.{6783}));
    try std.testing.expect(!(try serveConfigTargetsAnyPort(std.testing.allocator, web_cfg, &.{6784})));

    const tcp_fwd = "{\"TCP\":{\"6783\":{\"TCPForward\":\"127.0.0.1:6783\"}}}";
    try std.testing.expect(try serveConfigTargetsAnyPort(std.testing.allocator, tcp_fwd, &.{6783}));

    const fg_cfg = "{\"Foreground\":{\"abc\":{\"TCP\":{\"8443\":{\"HTTPS\":true}},\"Web\":{\"box.ts.net:8443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://localhost:6783\"}}}}}}}";
    try std.testing.expect(try serveConfigTargetsAnyPort(std.testing.allocator, fg_cfg, &.{6783}));
}

test "dead leftover Web entry whose TCP port is closed does not block Off, while open TCP port still counts" {
    // After Tailscale RemoveWebHandler deletes TCP[443], a leftover Web[old-box.ts.net:443]
    // has no L4 listener and is dead/unreachable.
    const dead_leftover =
        "{\"Web\":{\"old-box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}";
    try std.testing.expect(!(try serveConfigTargetsAnyPort(std.testing.allocator, dead_leftover, &.{6783})));
    try std.testing.expectEqual(
        OwnedEntryState.missing,
        try classifyOwnedEntry(std.testing.allocator, dead_leftover, "old-box.ts.net:443", "http://127.0.0.1:6783"),
    );

    // If TCP[443] is still open, the old entry IS still reachable and MUST still count!
    const live_old =
        "{\"TCP\":{\"443\":{\"HTTPS\":true}},\"Web\":{\"old-box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}";
    try std.testing.expect(try serveConfigTargetsAnyPort(std.testing.allocator, live_old, &.{6783}));
    try std.testing.expectEqual(
        OwnedEntryState.matching,
        try classifyOwnedEntry(std.testing.allocator, live_old, "old-box.ts.net:443", "http://127.0.0.1:6783"),
    );
}

test "writeRequestedIntent keeps asked-for entry owned on disk across permission refusal and retry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(state_dir);

    const outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"box.ts.net.\",\"Online\":true},\"CertDomains\":[\"box.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{}"), .stderr = @constCast("") },
    };
    var fake: FakeRunner = .{ .outputs = &outputs };
    defer fake.deinit();
    var prepared = try prepareAutoPort(std.testing.allocator, fake.runner(), 6783, 443, null);
    defer prepared.deinit();

    try writeRequestedIntent(std.testing.io, std.testing.allocator, state_dir, prepared, null);
    // Dedicated desktop switch note: standalone `tailscale-serve.json` is untouched.
    try std.testing.expect((try readSavedIntent(std.testing.io, std.testing.allocator, state_dir)) == null);
    var saved = (try readDesktopSavedIntent(std.testing.io, std.testing.allocator, state_dir)).?;
    defer saved.deinit();
    try std.testing.expect(saved.value.verde_owned);
    try std.testing.expect(saved.value.requested);
    try std.testing.expectEqualStrings(DESKTOP_OWNER, saved.value.owner.?);
    try std.testing.expectEqualStrings("https://box.ts.net", saved.value.origin);
    try std.testing.expectEqualStrings("http://127.0.0.1:6783", saved.value.target);
}

test "rename with non-operator accepts matching new entry and keeps old renamed entry as leftover" {
    const both_cfg =
        "{\"TCP\":{\"443\":{\"HTTPS\":true}}," ++
        "\"Web\":{\"old-box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}," ++
        "\"new-box.ts.net:443\":{\"Handlers\":{\"/\":{\"Proxy\":\"http://127.0.0.1:6783\"}}}}}";
    const prior: OwnedPrior = .{
        .origin = "https://old-box.ts.net",
        .target = "http://127.0.0.1:6783",
        .https_port = 443,
    };
    const outputs = [_]CommandResult{
        .{ .code = 0, .stdout = @constCast("1.92.0"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast("{\"BackendState\":\"Running\",\"Self\":{\"DNSName\":\"new-box.ts.net.\",\"Online\":true},\"CertDomains\":[\"new-box.ts.net\"]}"), .stderr = @constCast("") },
        .{ .code = 0, .stdout = @constCast(both_cfg), .stderr = @constCast("") },
    };
    var fake: FakeRunner = .{ .outputs = &outputs };
    defer fake.deinit();
    var prepared = try prepareAutoPort(std.testing.allocator, fake.runner(), 6783, 443, prior);
    defer prepared.deinit();
    try std.testing.expect(prepared.current_already_matches);
    try std.testing.expect(prepared.stripped_prior != null);

    acceptMatchingCurrentKeepPrior(&prepared);
    try std.testing.expectEqual(ListenerState.matching, prepared.state);
    try std.testing.expect(prepared.claim_owned);
    try std.testing.expect(prepared.retained_previous != null);
    try std.testing.expectEqualStrings("https://old-box.ts.net", prepared.retained_previous.?.origin);
}
