//! Desktop Remote access: one loopback `verde-web` user service in front of
//! the desktop app's own data directory (`~/.local/share/verde/Native`), so
//! paired phones and computers see the chats of the desktop they use. The
//! desktop daemon is owned by the app, so no daemon unit is installed.
//!
//! Never two gateways for one data dir or one port: an existing `verde-web`
//! service for this data dir (including a hand-installed
//! `verde-web-desktop.service`) is adopted and replaced in place, and any
//! other process on the gateway port is reported instead of competing.

const std = @import("std");
const builtin = @import("builtin");

const service = @import("service.zig");
const tailscale = @import("tailscale.zig");

pub const DEFAULT_UNIT = "verde-web-desktop.service";
pub const LAUNCHD_LABEL = "dev.verde.desktop.web";
pub const PLIST = LAUNCHD_LABEL ++ ".plist";
/// The documented bundled-SPA gateway port, distinct from the standalone
/// runtime gateway (7420) so the two can coexist.
pub const DEFAULT_GATEWAY_PORT: u16 = 6783;
/// Maximum consecutive ports probed when the preferred gateway port is taken
/// by another program.
pub const MAX_PORT_PROBES: u16 = 64;
/// `verde-web`'s own default when a unit omits `--port`.
const WEB_DEFAULT_PORT: u16 = 7420;
pub const STATE_FILE = "desktop-gateway.json";
const MAX_UNIT_BYTES: usize = 64 * 1024;

/// Gateway flags read from an ExecStart line or a process command line.
pub const WebArgs = struct {
    port: u16 = WEB_DEFAULT_PORT,
    pref_path: ?[]const u8 = null,
    token_file: ?[]const u8 = null,
};

/// Null unless argv runs `verde-web`.
pub fn parseWebArgs(argv: []const []const u8) ?WebArgs {
    if (argv.len == 0 or !std.mem.eql(u8, std.fs.path.basename(argv[0]), "verde-web")) return null;
    var args: WebArgs = .{};
    var index: usize = 1;
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        const value = flagValue(argv, &index, arg, "--port") orelse
            flagValue(argv, &index, arg, "--pref-path") orelse
            flagValue(argv, &index, arg, "--token-file") orelse continue;
        if (std.mem.startsWith(u8, arg, "--port")) {
            args.port = std.fmt.parseInt(u16, value, 10) catch return null;
        } else if (std.mem.startsWith(u8, arg, "--pref-path")) {
            args.pref_path = value;
        } else {
            args.token_file = value;
        }
    }
    return args;
}

/// `--flag value` or `--flag=value`.
fn flagValue(argv: []const []const u8, index: *usize, arg: []const u8, comptime flag: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, arg, flag)) {
        if (index.* + 1 >= argv.len) return null;
        index.* += 1;
        return argv[index.*];
    }
    if (std.mem.startsWith(u8, arg, flag ++ "=")) return arg[flag.len + 1 ..];
    return null;
}

/// Extracts `verde-web` flags from a launchd plist's `ProgramArguments` array.
/// Handles XML entity unescaping so macOS paths with spaces or special chars
/// round-trip cleanly.
pub fn parseLaunchdPlistArgs(allocator: std.mem.Allocator, plist_xml: []const u8) !?WebArgs {
    const key_marker = "<key>ProgramArguments</key>";
    const key_pos = std.mem.indexOf(u8, plist_xml, key_marker) orelse return null;
    const array_start = std.mem.indexOfPos(u8, plist_xml, key_pos + key_marker.len, "<array>") orelse return null;
    const array_end = std.mem.indexOfPos(u8, plist_xml, array_start + "<array>".len, "</array>") orelse return null;
    const slice = plist_xml[array_start + "<array>".len .. array_end];

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, slice, cursor, "<string>")) |open_pos| {
        const value_start = open_pos + "<string>".len;
        const close_pos = std.mem.indexOfPos(u8, slice, value_start, "</string>") orelse break;
        const decoded = try unescapeXmlAlloc(allocator, slice[value_start..close_pos]);
        try argv.append(allocator, decoded);
        cursor = close_pos + "</string>".len;
    }
    return parseWebArgs(argv.items);
}

fn unescapeXmlAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '&') {
            if (std.mem.startsWith(u8, text[i..], "&amp;")) {
                try out.append(allocator, '&');
                i += 5;
                continue;
            }
            if (std.mem.startsWith(u8, text[i..], "&lt;")) {
                try out.append(allocator, '<');
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, text[i..], "&gt;")) {
                try out.append(allocator, '>');
                i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, text[i..], "&quot;")) {
                try out.append(allocator, '"');
                i += 6;
                continue;
            }
            if (std.mem.startsWith(u8, text[i..], "&apos;")) {
                try out.append(allocator, '\'');
                i += 6;
                continue;
            }
        }
        try out.append(allocator, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Returns a deterministic 16-hex suffix for isolating a non-default data
/// folder's systemd unit, launchd label, and state directory from the main Verde.
fn dataDirHashHex(data_dir: []const u8) [16]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(std.mem.trimEnd(u8, data_dir, "/"), &digest, .{});
    return std.fmt.bytesToHex(digest[0..8], .lower);
}

pub fn isDefaultDataDir(data_dir: []const u8, default_data_dir: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, data_dir, "/"), std.mem.trimEnd(u8, default_data_dir, "/"));
}

pub fn scopedUnitNameAlloc(allocator: std.mem.Allocator, data_dir: []const u8, default_data_dir: []const u8) ![]u8 {
    if (isDefaultDataDir(data_dir, default_data_dir)) return allocator.dupe(u8, DEFAULT_UNIT);
    const hex = dataDirHashHex(data_dir);
    return std.fmt.allocPrint(allocator, "verde-web-desktop-{s}.service", .{hex});
}

pub fn scopedLaunchdLabelAlloc(allocator: std.mem.Allocator, data_dir: []const u8, default_data_dir: []const u8) ![]u8 {
    if (isDefaultDataDir(data_dir, default_data_dir)) return allocator.dupe(u8, LAUNCHD_LABEL);
    const hex = dataDirHashHex(data_dir);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ LAUNCHD_LABEL, hex });
}

pub fn scopedPlistNameAlloc(allocator: std.mem.Allocator, data_dir: []const u8, default_data_dir: []const u8) ![]u8 {
    const label = try scopedLaunchdLabelAlloc(allocator, data_dir, default_data_dir);
    defer allocator.free(label);
    return std.fmt.allocPrint(allocator, "{s}.plist", .{label});
}

pub fn scopedStateDirAlloc(allocator: std.mem.Allocator, base_state_dir: []const u8, data_dir: []const u8, default_data_dir: []const u8) ![]u8 {
    if (isDefaultDataDir(data_dir, default_data_dir)) return allocator.dupe(u8, base_state_dir);
    const hex = dataDirHashHex(data_dir);
    return std.fs.path.join(allocator, &.{ base_state_dir, "profiles", &hex });
}

/// Reads the desktop launchd agent plist if present and returns its parsed
/// `verde-web` flags (port, pref_path, token_file).
pub fn readLaunchdUnit(io: std.Io, allocator: std.mem.Allocator, unit_dir: []const u8) !?WebArgs {
    return readLaunchdUnitNamed(io, allocator, unit_dir, PLIST);
}

pub fn readLaunchdUnitNamed(io: std.Io, allocator: std.mem.Allocator, unit_dir: []const u8, plist_name: []const u8) !?WebArgs {
    var dir = std.Io.Dir.openDirAbsolute(io, unit_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(io);
    const xml = dir.readFileAlloc(io, plist_name, allocator, .limited(MAX_UNIT_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return parseLaunchdPlistArgs(allocator, xml);
}

/// Picks the preferred gateway port to probe first on both Linux and macOS:
/// existing installed service port > recorded state port > remembered
/// `--gateway-port` (ignoring standalone default 7420) > desktop default 6783.
pub fn selectPreferredPort(adopted_unit_port: ?u16, previous_state_port: ?u16, cli_gateway_port: u16) u16 {
    if (adopted_unit_port) |p| if (p != 0) return p;
    if (previous_state_port) |p| if (p != 0) return p;
    if (cli_gateway_port != 0 and cli_gateway_port != WEB_DEFAULT_PORT) return cli_gateway_port;
    return DEFAULT_GATEWAY_PORT;
}

/// Splits the last `ExecStart=` of a unit (later lines override earlier
/// ones, as in drop-ins). Systemd prefixes (`-`, `@`, `!`, `+`, `:`) are
/// dropped; Verde never writes quoted arguments.
pub fn execStartArgv(allocator: std.mem.Allocator, unit_text: []const u8) !?[][]const u8 {
    var exec: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, unit_text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (!std.mem.startsWith(u8, line, "ExecStart=")) continue;
        const value = std.mem.trim(u8, line["ExecStart=".len..], &std.ascii.whitespace);
        exec = if (value.len == 0) null else value;
    }
    const command = std.mem.trimStart(u8, exec orelse return null, "-@!+:");
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(allocator);
    var parts = std.mem.tokenizeAny(u8, command, " \t");
    while (parts.next()) |part| try argv.append(allocator, std.mem.trim(u8, part, "\"'"));
    return try argv.toOwnedSlice(allocator);
}

/// The systemd unit that owns a process, from `/proc/<pid>/cgroup`. Scopes
/// (terminal sessions, app launches) are not services and cannot be adopted.
pub fn unitFromCgroup(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const path_start = std.mem.lastIndexOfScalar(u8, line, ':') orelse continue;
        const leaf = std.fs.path.basename(std.mem.trim(u8, line[path_start + 1 ..], &std.ascii.whitespace));
        if (!std.mem.endsWith(u8, leaf, ".service")) continue;
        // `user@UID.service` is the user manager itself, not a gateway unit.
        if (std.mem.startsWith(u8, leaf, "user@")) continue;
        return leaf;
    }
    return null;
}

pub const Owner = struct { pid: u32, name: []const u8 };

/// Listener owner from `ss -H -ltnp 'sport = :PORT'`, e.g.
/// `LISTEN 0 4096 127.0.0.1:6783 0.0.0.0:* users:(("verde-web",pid=1234,fd=3))`.
pub fn parseSsOwner(output: []const u8) ?Owner {
    const users = std.mem.indexOf(u8, output, "users:((\"") orelse return null;
    const name_start = users + "users:((\"".len;
    const name_end = std.mem.indexOfScalarPos(u8, output, name_start, '"') orelse return null;
    const pid_key = std.mem.indexOfPos(u8, output, name_end, "pid=") orelse return null;
    var pid_end = pid_key + "pid=".len;
    while (pid_end < output.len and std.ascii.isDigit(output[pid_end])) pid_end += 1;
    const pid = std.fmt.parseInt(u32, output[pid_key + "pid=".len .. pid_end], 10) catch return null;
    return .{ .pid = pid, .name = output[name_start..name_end] };
}

/// A `verde-web` service found in the user unit directory.
pub const Candidate = struct { unit: []const u8, args: WebArgs };

pub const Selection = struct {
    unit: []const u8 = DEFAULT_UNIT,
    port: u16 = DEFAULT_GATEWAY_PORT,
    token_file: ?[]const u8 = null,
    /// An existing gateway service for this data dir is being replaced in place.
    adopted: bool = false,
    /// Further services for this data dir; disabled so only one gateway remains.
    retire: []const []const u8 = &.{},
};

/// Keeps the existing gateway service for this data dir (its unit name, port
/// and token) when there is one, preferring Verde's own scoped unit name so a
/// second data folder never shares or overwrites the main Verde's service.
pub fn selectUnit(allocator: std.mem.Allocator, data_dir: []const u8, default_data_dir: []const u8, candidates: []const Candidate) !Selection {
    const is_default = isDefaultDataDir(data_dir, default_data_dir);
    const preferred_unit: []const u8 = if (is_default) DEFAULT_UNIT else try scopedUnitNameAlloc(allocator, data_dir, default_data_dir);
    var chosen: ?Candidate = null;
    for (candidates) |candidate| {
        if (!servesDataDir(candidate.args, data_dir, default_data_dir)) continue;
        if (chosen == null or std.mem.eql(u8, candidate.unit, preferred_unit)) chosen = candidate;
    }
    const keep = chosen orelse return .{ .unit = preferred_unit };
    if (!is_default) allocator.free(preferred_unit);
    var retire: std.ArrayList([]const u8) = .empty;
    errdefer retire.deinit(allocator);
    for (candidates) |candidate| {
        if (std.mem.eql(u8, candidate.unit, keep.unit)) continue;
        if (servesDataDir(candidate.args, data_dir, default_data_dir)) try retire.append(allocator, candidate.unit);
    }
    return .{
        .unit = keep.unit,
        .port = keep.args.port,
        .token_file = keep.args.token_file,
        .adopted = true,
        .retire = try retire.toOwnedSlice(allocator),
    };
}

pub fn servesDataDir(args: WebArgs, data_dir: []const u8, default_data_dir: []const u8) bool {
    const pref = args.pref_path orelse default_data_dir;
    return std.mem.eql(u8, std.mem.trimEnd(u8, pref, "/"), std.mem.trimEnd(u8, data_dir, "/"));
}

/// What is listening on the chosen gateway port.
pub const Listener = struct {
    /// Null when the owner could not be identified (another user, no `ss`).
    process: ?Process = null,

    pub const Process = struct {
        name: []const u8,
        /// Parsed when the process is `verde-web`.
        args: ?WebArgs = null,
        /// Service owning the process, when it runs under one.
        unit: ?[]const u8 = null,
    };
};

pub const BlockCode = enum { gateway_port_in_use, gateway_unmanaged };

pub const Verdict = union(enum) {
    /// Port free: install the selected unit.
    free,
    /// Our gateway already listens there under this unit; restart it in place.
    adopt: []const u8,
    blocked: struct { code: BlockCode, process: ?[]const u8 },
};

/// Decides whether the selected port can be used without a second gateway.
pub fn listenerVerdict(data_dir: []const u8, default_data_dir: []const u8, listener: ?Listener) Verdict {
    const found = listener orelse return .free;
    const process = found.process orelse return .{ .blocked = .{ .code = .gateway_port_in_use, .process = null } };
    const args = process.args orelse return .{ .blocked = .{ .code = .gateway_port_in_use, .process = process.name } };
    // A Verde gateway for another data dir (the standalone runtime, say)
    // must keep its port; replacing it would cut that runtime off.
    if (!servesDataDir(args, data_dir, default_data_dir)) return .{ .blocked = .{ .code = .gateway_port_in_use, .process = process.name } };
    const unit = process.unit orelse return .{ .blocked = .{ .code = .gateway_unmanaged, .process = process.name } };
    return .{ .adopt = unit };
}

pub const PortResolution = union(enum) {
    /// Port free: install or update the unit to bind this port.
    free: u16,
    /// Our gateway already listens on this port under `unit`; restart in place.
    adopt: struct { unit: []const u8, port: u16 },
    /// Either a hand-started Verde gateway already serves this data dir, or
    /// every probed port is occupied by another program.
    blocked: struct { code: BlockCode, port: u16, process: ?[]const u8 },
};

pub const ListenerProbe = struct {
    context: ?*anyopaque,
    probe_fn: *const fn (?*anyopaque, u16) anyerror!?Listener,

    pub fn probe(self: ListenerProbe, port: u16) !?Listener {
        return self.probe_fn(self.context, port);
    }
};

/// Resolves a loopback gateway port without ever doubling our gateway:
/// 1. Check `preferred_port` first so remembered or adopted ports stay stable.
/// 2. If `preferred_port` holds our own managed service, adopt it in place.
/// 3. If it holds a hand-started Verde gateway for this data dir, stop.
/// 4. If another program occupies it (or another data dir's gateway does),
///    advance through `DEFAULT_GATEWAY_PORT..DEFAULT_GATEWAY_PORT+MAX_PORT_PROBES`
///    until a free port (or our own already-running gateway) is found.
pub fn resolvePort(
    data_dir: []const u8,
    default_data_dir: []const u8,
    preferred_port: u16,
    macos_adopt_preferred: bool,
    probe: ListenerProbe,
) !PortResolution {
    const FirstBlocker = struct { port: u16, process: ?[]const u8 };
    const start_port = if (preferred_port != 0) preferred_port else DEFAULT_GATEWAY_PORT;
    var first_blocker: ?FirstBlocker = null;

    switch (try evaluatePort(data_dir, default_data_dir, start_port, macos_adopt_preferred, probe)) {
        .resolved => |resolved| return resolved,
        .blocked => |blocked| {
            if (blocked.code == .gateway_unmanaged) {
                return .{ .blocked = .{ .code = .gateway_unmanaged, .port = start_port, .process = blocked.process } };
            }
            first_blocker = .{ .port = start_port, .process = blocked.process };
        },
    }

    var offset: u16 = 0;
    while (offset < MAX_PORT_PROBES) : (offset += 1) {
        const candidate: u16 = DEFAULT_GATEWAY_PORT + offset;
        if (candidate == start_port) continue;
        switch (try evaluatePort(data_dir, default_data_dir, candidate, false, probe)) {
            .resolved => |resolved| return resolved,
            .blocked => |blocked| {
                if (blocked.code == .gateway_unmanaged) {
                    return .{ .blocked = .{ .code = .gateway_unmanaged, .port = candidate, .process = blocked.process } };
                }
                if (first_blocker == null) first_blocker = .{ .port = candidate, .process = blocked.process };
            },
        }
    }

    const report = first_blocker orelse FirstBlocker{ .port = start_port, .process = null };
    return .{ .blocked = .{ .code = .gateway_port_in_use, .port = report.port, .process = report.process } };
}

const BlockedPort = struct { code: BlockCode, process: ?[]const u8 };

fn evaluatePort(
    data_dir: []const u8,
    default_data_dir: []const u8,
    port: u16,
    macos_adopt: bool,
    probe: ListenerProbe,
) anyerror!union(enum) { resolved: PortResolution, blocked: BlockedPort } {
    const listener = try probe.probe(port);
    var verdict = listenerVerdict(data_dir, default_data_dir, listener);
    if (macos_adopt and verdict == .blocked) verdict = .{ .adopt = LAUNCHD_LABEL };
    return switch (verdict) {
        .free => .{ .resolved = .{ .free = port } },
        .adopt => |unit| .{ .resolved = .{ .adopt = .{ .unit = unit, .port = port } } },
        .blocked => |blocked| .{ .blocked = .{ .code = blocked.code, .process = blocked.process } },
    };
}

/// `Restart=always`: a clean SIGTERM (`pkill verde` also matches
/// `verde-web`) is not a failure, so `on-failure` would leave paired phones
/// on a dead Serve backend. `systemctl stop` and uninstall still stop it.
pub fn unitAlloc(
    allocator: std.mem.Allocator,
    artifacts: service.ArtifactPaths,
    data_dir: []const u8,
    token_file: []const u8,
    port: u16,
    origin: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\[Unit]
        \\Description=Verde desktop Remote access gateway
        \\Documentation=https://verdeai.dev/docs/remote-access
        \\
        \\[Service]
        \\Type=simple
        \\UMask=0077
        \\UnsetEnvironment=VERDE_SESSIONIZER_SOCKET VERDE_WEB_TOKEN
        \\ExecStart={s} --static {s} --host 127.0.0.1 --port {d} --token-file {s} --pref-path {s} --trusted-proxy-origin {s}
        \\Restart=always
        \\RestartSec=2s
        \\NoNewPrivileges=true
        \\
        \\[Install]
        \\WantedBy=default.target
        \\
    , .{ artifacts.web, artifacts.static_dir, port, token_file, data_dir, origin });
}

/// Release record read by the desktop's version sync. Field names match
/// `service.ReleaseState` so one reader handles both modes.
pub const State = struct {
    schema_version: u32 = 1,
    unit: []const u8,
    gateway_port: u16,
    data_dir: []const u8,
    token_file: []const u8,
    active_version: []const u8,
    active_root: []const u8,
};

pub fn readState(io: std.Io, allocator: std.mem.Allocator, state_dir: []const u8) !std.json.Parsed(State) {
    const dir = try std.Io.Dir.openDirAbsolute(io, state_dir, .{});
    defer dir.close(io);
    const encoded = try dir.readFileAlloc(io, STATE_FILE, allocator, .limited(64 * 1024));
    defer allocator.free(encoded);
    return std.json.parseFromSlice(State, allocator, encoded, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}

pub fn writeState(io: std.Io, allocator: std.mem.Allocator, state_dir: []const u8, state: State) !void {
    const encoded = try std.json.Stringify.valueAlloc(allocator, state, .{});
    defer allocator.free(encoded);
    try service.writeAtomic(io, state_dir, STATE_FILE, encoded, 0o600);
}

// ---- machine probes (system calls go through the injectable runner) --------

/// Every `verde-web` service in the user unit directory.
pub fn scanUnits(io: std.Io, allocator: std.mem.Allocator, unit_dir: []const u8) ![]Candidate {
    var candidates: std.ArrayList(Candidate) = .empty;
    errdefer candidates.deinit(allocator);
    var dir = std.Io.Dir.openDirAbsolute(io, unit_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return candidates.toOwnedSlice(allocator),
        else => return err,
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".service")) continue;
        const text = dir.readFileAlloc(io, entry.name, allocator, .limited(MAX_UNIT_BYTES)) catch continue;
        const argv = (execStartArgv(allocator, text) catch continue) orelse continue;
        const args = parseWebArgs(argv) orelse continue;
        try candidates.append(allocator, .{ .unit = try allocator.dupe(u8, entry.name), .args = args });
    }
    return candidates.toOwnedSlice(allocator);
}

/// Reads a `/proc` virtual file to EOF without trusting `stat().size` (procfs
/// reports size 0, causing size-driven `readFileAlloc` to return 0 bytes).
pub fn readProcFileAlloc(io: std.Io, allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (out.items.len < max_bytes) {
        const remaining = max_bytes - out.items.len;
        const slice = chunk[0..@min(chunk.len, remaining)];
        const n = file.readStreaming(io, &.{slice}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try out.appendSlice(allocator, slice[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

/// Identifies the process listening on 127.0.0.1:`port`, or null when the
/// port is free. Linux uses `ss` plus `/proc`; elsewhere an occupied port is
/// reported without an owner (never adopted).
pub fn probeListener(io: std.Io, allocator: std.mem.Allocator, runner: tailscale.Runner, port: u16) !?Listener {
    if (!portOccupied(io, port)) return null;
    if (builtin.os.tag != .linux) return .{};
    const filter = try std.fmt.allocPrint(allocator, "sport = :{d}", .{port});
    var result = runner.run(allocator, &.{ "ss", "-H", "-ltnp", filter }) catch return .{};
    defer result.deinit(allocator);
    if (result.code != 0) return .{};
    const owner = parseSsOwner(result.stdout) orelse return .{};
    var process: Listener.Process = .{ .name = try allocator.dupe(u8, owner.name) };
    var path_buffer: [64]u8 = undefined;
    const cmdline_path = try std.fmt.bufPrint(&path_buffer, "/proc/{d}/cmdline", .{owner.pid});
    if (readProcFileAlloc(io, allocator, cmdline_path, 64 * 1024)) |cmdline| {
        var argv: std.ArrayList([]const u8) = .empty;
        var parts = std.mem.splitScalar(u8, std.mem.trimEnd(u8, cmdline, "\x00"), 0);
        while (parts.next()) |part| try argv.append(allocator, part);
        process.args = parseWebArgs(argv.items);
    } else |_| {}
    const cgroup_path = try std.fmt.bufPrint(&path_buffer, "/proc/{d}/cgroup", .{owner.pid});
    if (readProcFileAlloc(io, allocator, cgroup_path, 16 * 1024)) |cgroup| {
        defer allocator.free(cgroup);
        if (unitFromCgroup(cgroup)) |unit| process.unit = try allocator.dupe(u8, unit);
    } else |_| {}
    return .{ .process = process };
}

fn portOccupied(io: std.Io, port: u16) bool {
    var address = std.Io.net.IpAddress.parseLiteral("127.0.0.1") catch return false;
    address.setPort(port);
    const stream = address.connect(io, .{ .mode = .stream, .timeout = .none }) catch return false;
    stream.close(io);
    return true;
}

/// Default desktop data dir, matching `verde-web` and the desktop app.
pub fn defaultDataDirAlloc(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    return defaultDataDirForOsAlloc(builtin.os.tag, allocator, env);
}

pub fn defaultDataDirForOsAlloc(os_tag: std.Target.Os.Tag, allocator: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (os_tag == .macos) {
        const home = env.get("HOME") orelse return error.HomeUnavailable;
        return std.fs.path.join(allocator, &.{ home, "Library", "Application Support", "verde", "Native" });
    }
    if (env.get("XDG_DATA_HOME")) |xdg| {
        const trimmed = std.mem.trim(u8, xdg, &std.ascii.whitespace);
        if (trimmed.len > 0) return std.fs.path.join(allocator, &.{ trimmed, "verde", "Native" });
    }
    const home = env.get("HOME") orelse return error.HomeUnavailable;
    return std.fs.path.join(allocator, &.{ home, ".local", "share", "verde", "Native" });
}

/// `<verde data root>/web/token`, beside the desktop data dir, as in the
/// documented hand-installed gateway.
pub fn defaultTokenFileAlloc(allocator: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    const root = std.fs.path.dirname(std.mem.trimEnd(u8, data_dir, "/")) orelse return error.InvalidArtifactLayout;
    return std.fs.path.join(allocator, &.{ root, "web", "token" });
}

// ---- tests --------------------------------------------------------------------

test "ExecStart and command lines yield verde-web flags" {
    const unit =
        \\[Service]
        \\ExecStart=/opt/verde/bin/verde-daemon serve
        \\ExecStart=-/home/u/bin/verde-web --static /home/u/dist --host 127.0.0.1 --port 6783 --token-file /home/u/.local/share/verde/web/token --pref-path /home/u/.local/share/verde/Native --trusted-proxy-origin https://box.ts.net
    ;
    const argv = (try execStartArgv(std.testing.allocator, unit)).?;
    defer std.testing.allocator.free(argv);
    const args = parseWebArgs(argv).?;
    try std.testing.expectEqual(@as(u16, 6783), args.port);
    try std.testing.expectEqualStrings("/home/u/.local/share/verde/Native", args.pref_path.?);
    try std.testing.expectEqualStrings("/home/u/.local/share/verde/web/token", args.token_file.?);
    try std.testing.expect(parseWebArgs(&.{ "/opt/verde/bin/verde-daemon", "serve" }) == null);
    const defaults = parseWebArgs(&.{ "verde-web", "--port=7000" }).?;
    try std.testing.expectEqual(@as(u16, 7000), defaults.port);
    try std.testing.expect(defaults.pref_path == null);
}

test "listener owner and owning service come from ss and cgroup" {
    const owner = parseSsOwner("LISTEN 0 4096 127.0.0.1:6783 0.0.0.0:* users:((\"verde-web\",pid=4242,fd=3))\n").?;
    try std.testing.expectEqual(@as(u32, 4242), owner.pid);
    try std.testing.expectEqualStrings("verde-web", owner.name);
    try std.testing.expect(parseSsOwner("LISTEN 0 4096 127.0.0.1:6783 0.0.0.0:*\n") == null);
    try std.testing.expectEqualStrings("verde-web-desktop.service", unitFromCgroup("0::/user.slice/user-1000.slice/user@1000.service/app.slice/verde-web-desktop.service\n").?);
    // A gateway started from a terminal lives in a scope, not a service.
    try std.testing.expect(unitFromCgroup("0::/user.slice/user-1000.slice/user@1000.service/app.slice/app-foot-1234.scope\n") == null);
    try std.testing.expect(unitFromCgroup("0::/user.slice/user-1000.slice/user@1000.service\n") == null);
}

test "an existing gateway service for this data dir is adopted, others are left alone" {
    const native = "/home/u/.local/share/verde/Native";
    const candidates = [_]Candidate{
        .{ .unit = "verde-web.service", .args = .{ .port = 7420, .pref_path = "/home/u/.local/share/verde/runtime" } },
        .{ .unit = "my-gateway.service", .args = .{ .port = 6790, .pref_path = native ++ "/" } },
        .{ .unit = DEFAULT_UNIT, .args = .{ .port = 6783, .pref_path = native, .token_file = "/home/u/.local/share/verde/web/token" } },
    };
    const selection = try selectUnit(std.testing.allocator, native, native, &candidates);
    defer std.testing.allocator.free(selection.retire);
    try std.testing.expect(selection.adopted);
    try std.testing.expectEqualStrings(DEFAULT_UNIT, selection.unit);
    try std.testing.expectEqual(@as(u16, 6783), selection.port);
    try std.testing.expectEqualStrings("/home/u/.local/share/verde/web/token", selection.token_file.?);
    // The duplicate gateway for the same data dir is retired; the standalone
    // runtime's gateway is not.
    try std.testing.expectEqual(@as(usize, 1), selection.retire.len);
    try std.testing.expectEqualStrings("my-gateway.service", selection.retire[0]);

    const fresh = try selectUnit(std.testing.allocator, native, native, candidates[0..1]);
    try std.testing.expect(!fresh.adopted);
    try std.testing.expectEqual(DEFAULT_GATEWAY_PORT, fresh.port);
    // A unit without --pref-path serves verde-web's default, the desktop dir.
    const implicit = [_]Candidate{.{ .unit = "hand.service", .args = .{ .port = 6783 } }};
    const adopted = try selectUnit(std.testing.allocator, native, native, &implicit);
    defer std.testing.allocator.free(adopted.retire);
    try std.testing.expectEqualStrings("hand.service", adopted.unit);
}

test "the gateway port is shared with nothing but our own service" {
    const native = "/home/u/.local/share/verde/Native";
    try std.testing.expectEqual(Verdict.free, listenerVerdict(native, native, null));
    const ours = listenerVerdict(native, native, .{ .process = .{ .name = "verde-web", .args = .{ .port = 6783, .pref_path = native }, .unit = "verde-web-desktop.service" } });
    try std.testing.expectEqualStrings("verde-web-desktop.service", ours.adopt);
    const by_hand = listenerVerdict(native, native, .{ .process = .{ .name = "verde-web", .args = .{ .port = 6783, .pref_path = native } } });
    try std.testing.expectEqual(BlockCode.gateway_unmanaged, by_hand.blocked.code);
    const runtime = listenerVerdict(native, native, .{ .process = .{ .name = "verde-web", .args = .{ .port = 6783, .pref_path = "/srv/runtime" }, .unit = "verde-web.service" } });
    try std.testing.expectEqual(BlockCode.gateway_port_in_use, runtime.blocked.code);
    const vite = listenerVerdict(native, native, .{ .process = .{ .name = "node" } });
    try std.testing.expectEqual(BlockCode.gateway_port_in_use, vite.blocked.code);
    try std.testing.expectEqualStrings("node", vite.blocked.process.?);
    const unknown = listenerVerdict(native, native, .{});
    try std.testing.expect(unknown.blocked.process == null);
}

test "resolvePort picks the next free port, remembers prior port, and still adopts ours" {
    const native = "/home/u/.local/share/verde/Native";
    const FakeProbe = struct {
        listeners: []const struct { port: u16, listener: Listener },

        fn probe(ctx: ?*anyopaque, port: u16) anyerror!?Listener {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            for (self.listeners) |entry| if (entry.port == port) return entry.listener;
            return null;
        }
    };

    // 6783 taken by Vite/node -> automatically moves to 6784.
    var busy_default: FakeProbe = .{ .listeners = &.{
        .{ .port = 6783, .listener = .{ .process = .{ .name = "node" } } },
    } };
    const next_free = try resolvePort(native, native, DEFAULT_GATEWAY_PORT, false, .{ .context = &busy_default, .probe_fn = FakeProbe.probe });
    try std.testing.expectEqual(PortResolution{ .free = 6784 }, next_free);

    // Remembered port 6785 is kept on later starts even when 6783 is free.
    var empty: FakeProbe = .{ .listeners = &.{} };
    const remembered = try resolvePort(native, native, 6785, false, .{ .context = &empty, .probe_fn = FakeProbe.probe });
    try std.testing.expectEqual(PortResolution{ .free = 6785 }, remembered);

    // Existing Verde gateway for this data dir is adopted rather than doubled.
    var ours_running: FakeProbe = .{ .listeners = &.{
        .{ .port = 6783, .listener = .{ .process = .{ .name = "node" } } },
        .{ .port = 6784, .listener = .{ .process = .{ .name = "verde-web", .args = .{ .port = 6784, .pref_path = native }, .unit = "verde-web-desktop.service" } } },
    } };
    const adopted = try resolvePort(native, native, DEFAULT_GATEWAY_PORT, false, .{ .context = &ours_running, .probe_fn = FakeProbe.probe });
    try std.testing.expectEqual(@as(u16, 6784), adopted.adopt.port);
    try std.testing.expectEqualStrings("verde-web-desktop.service", adopted.adopt.unit);

    // Hand-started Verde gateway for this data dir still blocks so we never run two.
    var unmanaged: FakeProbe = .{ .listeners = &.{
        .{ .port = 6783, .listener = .{ .process = .{ .name = "verde-web", .args = .{ .port = 6783, .pref_path = native } } } },
    } };
    const blocked = try resolvePort(native, native, DEFAULT_GATEWAY_PORT, false, .{ .context = &unmanaged, .probe_fn = FakeProbe.probe });
    try std.testing.expectEqual(BlockCode.gateway_unmanaged, blocked.blocked.code);

    // Another Verde gateway for a different data dir is skipped to the next free port.
    var other_runtime: FakeProbe = .{ .listeners = &.{
        .{ .port = 6783, .listener = .{ .process = .{ .name = "verde-web", .args = .{ .port = 6783, .pref_path = "/srv/runtime" }, .unit = "verde-web.service" } } },
    } };
    const skipped = try resolvePort(native, native, DEFAULT_GATEWAY_PORT, false, .{ .context = &other_runtime, .probe_fn = FakeProbe.probe });
    try std.testing.expectEqual(PortResolution{ .free = 6784 }, skipped);
}

test "launchd plist parser and preferred port selection keep remembered macOS ports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plist = try service.launchdPlistAlloc(a, LAUNCHD_LABEL, &.{
        "/Applications/Verde.app/Contents/MacOS/verde-web",
        "--static",
        "/Applications/Verde.app/Contents/Resources/web",
        "--host",
        "127.0.0.1",
        "--port",
        "6784",
        "--token-file",
        "/Users/alice/Library/Application Support/verde/web/token",
        "--pref-path",
        "/Users/alice/Library/Application Support/verde/Native",
        "--trusted-proxy-origin",
        "https://mac.tail1.ts.net",
    });
    const parsed = (try parseLaunchdPlistArgs(a, plist)).?;
    try std.testing.expectEqual(@as(u16, 6784), parsed.port);
    try std.testing.expectEqualStrings("/Users/alice/Library/Application Support/verde/Native", parsed.pref_path.?);
    try std.testing.expectEqualStrings("/Users/alice/Library/Application Support/verde/web/token", parsed.token_file.?);

    // Off -> On on macOS (plist & desktop-gateway.json deleted, remote-access.json passes --gateway-port 6784).
    try std.testing.expectEqual(@as(u16, 6784), selectPreferredPort(null, null, 6784));
    // Default standalone 7420 is ignored in favor of desktop default 6783.
    try std.testing.expectEqual(DEFAULT_GATEWAY_PORT, selectPreferredPort(null, null, 7420));
    // Existing launchd plist port wins over default and state.
    try std.testing.expectEqual(@as(u16, 6785), selectPreferredPort(6785, 6784, 6783));
}

test "desktop gateway unit serves the desktop data dir without a daemon unit" {
    const unit = try unitAlloc(std.testing.allocator, .{
        .server = "/opt/verde/bin/verde-server",
        .daemon = "/opt/verde/bin/verde-daemon",
        .web = "/opt/verde/bin/verde-web",
        .static_dir = "/opt/verde/share/verde/web",
        .provider_bridge = "/opt/verde/share/verde/provider_bridge.mjs",
    }, "/home/u/.local/share/verde/Native", "/home/u/.local/share/verde/web/token", 6783, "https://box.ts.net");
    defer std.testing.allocator.free(unit);
    try std.testing.expect(std.mem.indexOf(u8, unit, "--pref-path /home/u/.local/share/verde/Native --trusted-proxy-origin https://box.ts.net") != null);
    try std.testing.expect(std.mem.indexOf(u8, unit, "--host 127.0.0.1 --port 6783") != null);
    try std.testing.expect(std.mem.indexOf(u8, unit, "verde-daemon") == null);
    try std.testing.expect(std.mem.indexOf(u8, unit, "Requires=") == null);
    try std.testing.expect(std.mem.indexOf(u8, unit, "\nRestart=always\n") != null);
    const token = try defaultTokenFileAlloc(std.testing.allocator, "/home/u/.local/share/verde/Native/");
    defer std.testing.allocator.free(token);
    try std.testing.expectEqualStrings("/home/u/.local/share/verde/web/token", token);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/Users/alice");
    const mac_dir = try defaultDataDirForOsAlloc(.macos, std.testing.allocator, &env);
    defer std.testing.allocator.free(mac_dir);
    try std.testing.expectEqualStrings("/Users/alice/Library/Application Support/verde/Native", mac_dir);
    const mac_token = try defaultTokenFileAlloc(std.testing.allocator, mac_dir);
    defer std.testing.allocator.free(mac_token);
    try std.testing.expectEqualStrings("/Users/alice/Library/Application Support/verde/web/token", mac_token);
}

test "readProcFileAlloc reads Linux /proc cmdline and cgroup to EOF instead of trusting size 0" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const cmdline = try readProcFileAlloc(std.testing.io, std.testing.allocator, "/proc/self/cmdline", 64 * 1024);
    defer std.testing.allocator.free(cmdline);
    try std.testing.expect(cmdline.len > 0);

    const cgroup = try readProcFileAlloc(std.testing.io, std.testing.allocator, "/proc/self/cgroup", 16 * 1024);
    defer std.testing.allocator.free(cgroup);
    try std.testing.expect(cgroup.len > 0);
    try std.testing.expect(std.mem.indexOfScalar(u8, cgroup, ':') != null);
}

test "a second data folder gets isolated unit, launchd label, and state dir without touching main Verde" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const main_dir = "/home/u/.local/share/verde/Native";
    const second_dir = "/tmp/verde-second-profile";

    try std.testing.expectEqualStrings(DEFAULT_UNIT, try scopedUnitNameAlloc(a, main_dir, main_dir));
    try std.testing.expectEqualStrings(LAUNCHD_LABEL, try scopedLaunchdLabelAlloc(a, main_dir, main_dir));
    try std.testing.expectEqualStrings("/home/u/.local/state/verde-server", try scopedStateDirAlloc(a, "/home/u/.local/state/verde-server", main_dir, main_dir));

    const second_unit = try scopedUnitNameAlloc(a, second_dir, main_dir);
    try std.testing.expect(!std.mem.eql(u8, DEFAULT_UNIT, second_unit));
    try std.testing.expect(std.mem.startsWith(u8, second_unit, "verde-web-desktop-"));
    try std.testing.expect(std.mem.endsWith(u8, second_unit, ".service"));

    const second_label = try scopedLaunchdLabelAlloc(a, second_dir, main_dir);
    try std.testing.expect(!std.mem.eql(u8, LAUNCHD_LABEL, second_label));
    try std.testing.expect(std.mem.startsWith(u8, second_label, LAUNCHD_LABEL ++ "."));

    const second_state = try scopedStateDirAlloc(a, "/home/u/.local/state/verde-server", second_dir, main_dir);
    try std.testing.expect(std.mem.startsWith(u8, second_state, "/home/u/.local/state/verde-server/profiles/"));

    const main_candidate = Candidate{ .unit = DEFAULT_UNIT, .args = .{ .port = 6783, .pref_path = main_dir } };
    const sel = try selectUnit(a, second_dir, main_dir, &.{main_candidate});
    try std.testing.expect(!sel.adopted);
    try std.testing.expectEqualStrings(second_unit, sel.unit);
}
