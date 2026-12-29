//! Shared subprocess environment helpers for packaged desktop launches.

const std = @import("std");
const builtin = @import("builtin");
const agent_origin = @import("agent_origin.zig");
const Mutex = @import("fair_mutex.zig").Mutex;

const log = std.log.scoped(.env);

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

const PATH_SEPARATOR: u8 = if (builtin.os.tag == .windows) ';' else ':';
const WINDOWS_DEFAULT_PATHEXT = ".COM;.EXE;.BAT;.CMD";
const SYSTEM_PATH_DIRS = [_][]const u8{
    "/opt/homebrew/bin",
    "/opt/homebrew/sbin",
    "/usr/local/bin",
    "/usr/local/sbin",
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
};
/// Includes the default bin directories of all nine provider CLIs' official
/// installers (Claude, Codex, Cursor, OpenCode, Pi, FX, Grok, Muse, and
/// Antigravity), which a GUI launched before the install never sees on its
/// inherited PATH.
const HOME_PATH_SUFFIXES = [_][]const u8{
    ".local/bin",
    ".bun/bin",
    ".cargo/bin",
    ".local/share/mise/shims",
    ".npm-global/bin",
    ".volta/bin",
    ".opencode/bin",
    ".grok/bin",
    ".pi/agent/bin",
    ".pi/bin",
    ".fx/bin",
    ".muse/bin",
    ".antigravity/bin",
    ".codex/packages/standalone/current/bin",
};

/// Minimum Node.js major version Verde's provider bridge requires. An older
/// `node` earlier on PATH is skipped so Verde's private Node.js at the end of
/// PATH can still be found.
pub const MIN_NODE_MAJOR_VERSION: u32 = 18;
const NODE_VERSION_PROBE_TIMEOUT_MS: i64 = 500;
const NODE_VERSION_OUTPUT_LIMIT: usize = 64;

/// Builds an environment map with a PATH that works for packaged GUI launches.
/// An agent may have started this Verde; what it starts is not the agent's.
pub fn buildAugmentedEnvMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    var env_map = try std.process.Environ.createMap(currentEnviron(), allocator);
    errdefer env_map.deinit();
    for (agent_origin.AGENT_ENV) |name| _ = env_map.swapRemove(name);

    const current_path = env_map.get("PATH") orelse "";
    var path_builder: std.ArrayList(u8) = .empty;
    defer path_builder.deinit(allocator);

    if (current_path.len > 0) {
        try path_builder.appendSlice(allocator, current_path);
    }

    if (builtin.os.tag == .windows) {
        try appendWindowsUserPathDirs(allocator, &path_builder, &env_map);
    } else {
        const home_opt: ?[]const u8 = env_map.get("HOME") orelse if (std.c.getenv("HOME")) |home_z| std.mem.sliceTo(home_z, 0) else null;
        if (home_opt) |home| {
            try appendPosixHomePathDirs(allocator, &path_builder, home);
        }

        for (SYSTEM_PATH_DIRS) |dir| {
            try appendUniquePathDir(allocator, &path_builder, dir);
        }
    }

    // Verde's own managed tools (such as private Node.js under
    // `<Verde data dir>/tools/node-<version>/`) always go at the END of PATH
    // so the user's own usable installation wins.
    appendVerdeToolsPathDirs(allocator, &path_builder, &env_map, builtin.os.tag) catch {};

    if (path_builder.items.len > 0) {
        try env_map.put("PATH", path_builder.items);
    }

    return env_map;
}

fn appendPosixHomePathDirs(
    allocator: std.mem.Allocator,
    path_builder: *std.ArrayList(u8),
    home: []const u8,
) !void {
    if (home.len == 0) return;
    for (HOME_PATH_SUFFIXES) |suffix| {
        const dir = try std.fs.path.join(allocator, &.{ home, suffix });
        defer allocator.free(dir);
        try appendUniquePathDirForOs(allocator, path_builder, .linux, dir);
    }
}

/// Appends any ready tool directories inside `<Verde data dir>/tools/` to
/// `path_builder`, skipping hidden or `.tmp` staging directories.
fn appendVerdeToolsPathDirs(
    allocator: std.mem.Allocator,
    path_builder: *std.ArrayList(u8),
    env_map: *const std.process.Environ.Map,
    comptime os_tag: std.Target.Os.Tag,
) !void {
    var data_dirs_buf: [2]?[]u8 = .{ null, null };
    defer for (data_dirs_buf) |maybe_dir| if (maybe_dir) |dir| allocator.free(dir);

    const count = collectVerdeDataDirs(allocator, env_map, os_tag, &data_dirs_buf);
    for (data_dirs_buf[0..count]) |maybe_dir| {
        const data_dir = maybe_dir orelse continue;
        const tools_dir = try joinPathForOs(allocator, os_tag, &.{ data_dir, "tools" });
        defer allocator.free(tools_dir);
        try appendToolSubdirs(allocator, path_builder, os_tag, tools_dir);
    }
}

fn collectVerdeDataDirs(
    allocator: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    comptime os_tag: std.Target.Os.Tag,
    out: *[2]?[]u8,
) usize {
    var n: usize = 0;
    switch (os_tag) {
        .windows => {
            if (nonEmptyEnv(env_map, "LOCALAPPDATA")) |base| {
                if (joinPathForOs(allocator, .windows, &.{ base, "verde", "Native" })) |dir| {
                    out[n] = dir;
                    n += 1;
                } else |_| {}
            }
            if (nonEmptyEnv(env_map, "APPDATA")) |base| {
                if (joinPathForOs(allocator, .windows, &.{ base, "verde", "Native" })) |dir| {
                    out[n] = dir;
                    n += 1;
                } else |_| {}
            }
            if (n == 0) {
                if (nonEmptyEnv(env_map, "USERPROFILE")) |home| {
                    if (joinPathForOs(allocator, .windows, &.{ home, "AppData", "Local", "verde", "Native" })) |dir| {
                        out[n] = dir;
                        n += 1;
                    } else |_| {}
                }
            }
        },
        .macos => {
            if (nonEmptyEnv(env_map, "HOME")) |home| {
                if (joinPathForOs(allocator, .macos, &.{ home, "Library", "Application Support", "verde", "Native" })) |dir| {
                    out[n] = dir;
                    n += 1;
                } else |_| {}
            }
        },
        else => {
            if (nonEmptyEnv(env_map, "XDG_DATA_HOME")) |base| {
                if (joinPathForOs(allocator, os_tag, &.{ base, "verde", "Native" })) |dir| {
                    out[n] = dir;
                    n += 1;
                } else |_| {}
            } else if (nonEmptyEnv(env_map, "HOME")) |home| {
                if (joinPathForOs(allocator, os_tag, &.{ home, ".local", "share", "verde", "Native" })) |dir| {
                    out[n] = dir;
                    n += 1;
                } else |_| {}
            }
        },
    }
    return n;
}

fn nonEmptyEnv(env_map: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const raw = env_map.get(key) orelse return null;
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    return if (trimmed.len > 0) trimmed else null;
}

fn appendToolSubdirs(
    allocator: std.mem.Allocator,
    path_builder: *std.ArrayList(u8),
    comptime os_tag: std.Target.Os.Tag,
    tools_dir: []const u8,
) !void {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var dir = std.Io.Dir.openDirAbsolute(io, tools_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        if (!isReadyToolDirName(entry.name)) continue;
        const owned = try allocator.dupe(u8, entry.name);
        names.append(allocator, owned) catch {
            allocator.free(owned);
            return;
        };
    }

    // Descending lexicographical order so a newer `node-vX.Y.Z` takes precedence
    // over an older private copy if two coexist.
    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .gt;
        }
    }.lessThan);

    for (names.items) |name| {
        const sub = try joinPathForOs(allocator, os_tag, &.{ tools_dir, name });
        defer allocator.free(sub);
        const bin = try joinPathForOs(allocator, os_tag, &.{ sub, "bin" });
        defer allocator.free(bin);
        if (dir.access(io, name, .{})) |_| {
            const rel_bin = try std.fs.path.join(allocator, &.{ name, "bin" });
            defer allocator.free(rel_bin);
            if (dir.access(io, rel_bin, .{})) |_| {
                try appendUniquePathDirForOs(allocator, path_builder, os_tag, bin);
            } else |_| {}
            try appendUniquePathDirForOs(allocator, path_builder, os_tag, sub);
        } else |_| {}
    }
}

fn isReadyToolDirName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return false;
    if (std.mem.endsWith(u8, name, ".tmp")) return false;
    if (std.mem.startsWith(u8, name, "tmp-") or std.mem.startsWith(u8, name, "tmp_")) return false;
    return true;
}

fn currentEnviron() std.process.Environ {
    if (builtin.os.tag == .windows) return .{ .block = .global };
    return .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
}

/// Resolves an executable against the provided environment map.
/// When resolving bare `node`, any copy older than Node.js 18 is skipped so
/// Verde's private Node.js at the end of PATH can still be found.
pub fn resolveExecutableInEnvMapAlloc(
    allocator: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    executable: []const u8,
) ![]u8 {
    if (isQualifiedExecutablePath(executable)) {
        if (try resolveExecutableCandidateAlloc(allocator, env_map, executable)) |resolved| return resolved;
        return error.FileNotFound;
    }

    // If Verde's setup installed a provider into Verde's private fallback bin
    // directory (because the user has a different program on PATH with the same
    // name) AND recorded that exact copy in `managed-providers.json`, resolve
    // it here so readiness checks and daemon chat starts launch the same binary.
    if (resolveRecordedManagedProviderAlloc(allocator, env_map, executable)) |managed| {
        return managed;
    }

    const path_env = env_map.get("PATH") orelse return error.FileNotFound;
    const check_node_version = isBareNodeName(executable);
    var unversioned_fallback: ?[]u8 = null;
    defer if (unversioned_fallback) |path| allocator.free(path);

    var parts = std.mem.splitScalar(u8, path_env, PATH_SEPARATOR);
    while (parts.next()) |part| {
        if (part.len == 0) continue;

        const candidate = try joinPathForOs(allocator, builtin.os.tag, &.{ part, executable });
        defer allocator.free(candidate);
        if (try resolveExecutableCandidateAlloc(allocator, env_map, candidate)) |resolved| {
            if (!check_node_version) return resolved;
            switch (probeNodeCompatibility(allocator, resolved)) {
                .usable => return resolved,
                .too_old => allocator.free(resolved),
                .unparseable_ok => {
                    if (unversioned_fallback == null) {
                        unversioned_fallback = resolved;
                    } else {
                        allocator.free(resolved);
                    }
                },
            }
        }
    }

    if (unversioned_fallback) |fallback| {
        unversioned_fallback = null;
        return fallback;
    }
    return error.FileNotFound;
}

const NodeProbeOutcome = enum { usable, too_old, unparseable_ok };

fn isBareNodeName(executable: []const u8) bool {
    if (builtin.os.tag == .windows) {
        return std.ascii.eqlIgnoreCase(executable, "node") or std.ascii.eqlIgnoreCase(executable, "node.exe");
    }
    return std.mem.eql(u8, executable, "node");
}

fn providerNameForExecutable(executable: []const u8) ?[]const u8 {
    const trimmed = if (builtin.os.tag == .windows) blk: {
        if (std.ascii.endsWithIgnoreCase(executable, ".exe") or std.ascii.endsWithIgnoreCase(executable, ".cmd")) {
            break :blk executable[0 .. executable.len - 4];
        }
        break :blk executable;
    } else executable;

    const entries = [_]struct { exe: []const u8, prov: []const u8 }{
        .{ .exe = "claude", .prov = "claude" },
        .{ .exe = "codex", .prov = "codex" },
        .{ .exe = "cursor-agent", .prov = "cursor" },
        .{ .exe = "opencode", .prov = "opencode" },
        .{ .exe = "pi", .prov = "pi" },
        .{ .exe = "fx", .prov = "fx" },
        .{ .exe = "grok", .prov = "grok" },
        .{ .exe = "muse", .prov = "muse" },
        .{ .exe = "agy", .prov = "antigravity" },
    };
    for (entries) |e| {
        const matched = if (builtin.os.tag == .windows)
            std.ascii.eqlIgnoreCase(trimmed, e.exe)
        else
            std.mem.eql(u8, trimmed, e.exe);
        if (matched) return e.prov;
    }
    return null;
}

fn collectVerdeRootDirs(
    allocator: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    comptime os_tag: std.Target.Os.Tag,
    out: *[2]?[]u8,
) usize {
    var n: usize = 0;
    switch (os_tag) {
        .windows => {
            if (nonEmptyEnv(env_map, "LOCALAPPDATA")) |base| {
                if (joinPathForOs(allocator, .windows, &.{ base, "verde" })) |dir| {
                    out[n] = dir;
                    n += 1;
                } else |_| {}
            }
            if (n == 0) {
                if (nonEmptyEnv(env_map, "USERPROFILE")) |home| {
                    if (joinPathForOs(allocator, .windows, &.{ home, "AppData", "Local", "verde" })) |dir| {
                        out[n] = dir;
                        n += 1;
                    } else |_| {}
                }
            }
        },
        .macos => {
            if (nonEmptyEnv(env_map, "HOME")) |home| {
                if (joinPathForOs(allocator, .macos, &.{ home, "Library", "Application Support", "verde" })) |dir| {
                    out[n] = dir;
                    n += 1;
                } else |_| {}
            }
        },
        else => {
            if (nonEmptyEnv(env_map, "XDG_DATA_HOME")) |base| {
                if (joinPathForOs(allocator, os_tag, &.{ base, "verde" })) |dir| {
                    out[n] = dir;
                    n += 1;
                } else |_| {}
            } else if (nonEmptyEnv(env_map, "HOME")) |home| {
                if (joinPathForOs(allocator, os_tag, &.{ home, ".local", "share", "verde" })) |dir| {
                    out[n] = dir;
                    n += 1;
                } else |_| {}
            }
        },
    }
    return n;
}

/// Checksums of the programs Verde installed, so that a program of hundreds of
/// megabytes is read again only when it has changed.
const ManagedDigests = struct {
    const Known = struct {
        path_hash: u64,
        inode: std.Io.File.INode,
        size: u64,
        mtime: i96,
        ctime: i96,
        digest: [32]u8,
    };

    mutex: Mutex = .{},
    known: [16]?Known = @splat(null),
    next: usize = 0,
    /// How often a program was read in full.
    reads: usize = 0,

    /// Null when the file can't be read to its end.
    fn of(self: *ManagedDigests, io: std.Io, file: std.Io.File, path: []const u8) ?[32]u8 {
        const stat = file.stat(io) catch return null;
        var now: Known = .{
            .path_hash = std.hash.Wyhash.hash(0, path),
            .inode = stat.inode,
            .size = stat.size,
            .mtime = stat.mtime.nanoseconds,
            .ctime = stat.ctime.nanoseconds,
            .digest = @splat(0),
        };
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.known) |slot| {
                const known = slot orelse continue;
                now.digest = known.digest;
                if (std.meta.eql(known, now)) return known.digest;
            }
        }
        var sha = std.crypto.hash.sha2.Sha256.init(.{});
        var fbuf: [16 * 1024]u8 = undefined;
        var reader = file.reader(io, &fbuf);
        var chunk: [8192]u8 = undefined;
        while (true) {
            const n = reader.interface.readSliceShort(&chunk) catch return null;
            if (n == 0) break;
            sha.update(chunk[0..n]);
        }
        sha.final(&now.digest);
        self.mutex.lock();
        defer self.mutex.unlock();
        self.reads += 1;
        self.known[self.next % self.known.len] = now;
        self.next += 1;
        return now.digest;
    }
};
var managed_digests: ManagedDigests = .{};
var told_of_changed_copy: std.atomic.Value(bool) = .init(false);

fn resolveRecordedManagedProviderAlloc(
    allocator: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    executable: []const u8,
) ?[]u8 {
    const provider = providerNameForExecutable(executable) orelse return null;

    var roots: [2]?[]u8 = .{ null, null };
    defer for (roots) |r| if (r) |p| allocator.free(p);
    const root_count = collectVerdeRootDirs(allocator, env_map, builtin.os.tag, &roots);

    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    for (roots[0..root_count]) |maybe_root| {
        const root = maybe_root orelse continue;
        // Fast check: only override PATH when Verde actually installed a private
        // copy for this exact provider under `<verde>/providers/<provider>/bin/<exe>`.
        const priv_candidate = joinPathForOs(allocator, builtin.os.tag, &.{ root, "providers", provider, "bin", executable }) catch continue;
        defer allocator.free(priv_candidate);
        const resolved_priv = (resolveExecutableCandidateAlloc(allocator, env_map, priv_candidate) catch null) orelse continue;
        defer allocator.free(resolved_priv);

        const reg_path = joinPathForOs(allocator, builtin.os.tag, &.{ root, "managed-providers.json" }) catch continue;
        defer allocator.free(reg_path);
        const raw = std.Io.Dir.cwd().readFileAlloc(io, reg_path, allocator, .limited(256 * 1024)) catch continue;
        defer allocator.free(raw);

        const EntryWire = struct {
            provider: []const u8,
            path: []const u8,
            sha256: []const u8,
        };
        const RegWire = struct {
            entries: []const EntryWire = &.{},
        };
        var parsed = std.json.parseFromSlice(RegWire, allocator, raw, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();

        var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const canon_len = std.Io.Dir.cwd().realPathFile(io, resolved_priv, &real_buf) catch continue;
        const canon_priv = real_buf[0..canon_len];

        for (parsed.value.entries) |entry| {
            if (!std.mem.eql(u8, entry.provider, provider)) continue;
            if (!std.mem.eql(u8, entry.path, canon_priv)) continue;
            // Verify file SHA-256 matches the exact copy Verde recorded.
            const file = std.Io.Dir.cwd().openFile(io, canon_priv, .{}) catch break;
            defer file.close(io);
            const digest = managed_digests.of(io, file, canon_priv) orelse break;
            const hex = std.fmt.bytesToHex(digest, .lower);
            if (!std.mem.eql(u8, &hex, entry.sha256)) {
                if (!told_of_changed_copy.swap(true, .monotonic)) log.warn("Verde's own copy of {s} has changed since it was installed; using the one on PATH", .{provider});
                break;
            }
            return allocator.dupe(u8, resolved_priv) catch null;
        }
    }
    return null;
}

/// Parses the major version number from `node -v` output (e.g. `"v22.14.0\n"` -> `22`).
pub fn parseNodeMajorVersion(output: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, output, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    const body = if (trimmed[0] == 'v' or trimmed[0] == 'V') trimmed[1..] else trimmed;
    const dot = std.mem.indexOfScalar(u8, body, '.') orelse return null;
    if (dot == 0) return null;
    return std.fmt.parseInt(u32, body[0..dot], 10) catch null;
}

fn probeNodeCompatibility(allocator: std.mem.Allocator, executable_path: []const u8) NodeProbeOutcome {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const result = std.process.run(allocator, threaded.io(), .{
        .argv = &.{ executable_path, "-v" },
        .stdout_limit = .limited(NODE_VERSION_OUTPUT_LIMIT),
        .stderr_limit = .limited(NODE_VERSION_OUTPUT_LIMIT),
        .timeout = .{ .duration = .{
            .raw = .fromMilliseconds(NODE_VERSION_PROBE_TIMEOUT_MS),
            .clock = .awake,
        } },
    }) catch return .too_old;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) return .too_old,
        else => return .too_old,
    }
    const major = parseNodeMajorVersion(result.stdout) orelse parseNodeMajorVersion(result.stderr) orelse return .unparseable_ok;
    return if (major >= MIN_NODE_MAJOR_VERSION) .usable else .too_old;
}

fn resolveExecutableCandidateAlloc(
    allocator: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    candidate: []const u8,
) !?[]u8 {
    if (checkExecutableAccess(allocator, candidate)) {
        return try allocator.dupe(u8, candidate);
    } else |err| switch (err) {
        error.FileNotFound, error.AccessDenied => {},
        else => return err,
    }

    if (builtin.os.tag != .windows or hasWindowsExecutableExtension(candidate)) return null;

    const pathext = env_map.get("PATHEXT") orelse WINDOWS_DEFAULT_PATHEXT;
    var extensions = std.mem.splitScalar(u8, pathext, ';');
    while (extensions.next()) |raw_extension| {
        const extension = std.mem.trim(u8, raw_extension, &std.ascii.whitespace);
        if (extension.len == 0) continue;
        const candidate_with_extension = if (extension[0] == '.')
            try std.fmt.allocPrint(allocator, "{s}{s}", .{ candidate, extension })
        else
            try std.fmt.allocPrint(allocator, "{s}.{s}", .{ candidate, extension });
        errdefer allocator.free(candidate_with_extension);
        if (checkExecutableAccess(allocator, candidate_with_extension)) {
            return candidate_with_extension;
        } else |err| switch (err) {
            error.FileNotFound, error.AccessDenied => allocator.free(candidate_with_extension),
            else => return err,
        }
    }

    return null;
}

fn checkExecutableAccess(allocator: std.mem.Allocator, path: []const u8) !void {
    if (builtin.os.tag == .windows) {
        var threaded = std.Io.Threaded.init(allocator, .{});
        defer threaded.deinit();
        std.Io.Dir.cwd().access(threaded.io(), path, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.FileNotFound,
            error.AccessDenied => return error.AccessDenied,
            else => return error.Unexpected,
        };
        return;
    }

    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    if (std.c.access(path_z.ptr, std.c.X_OK) == 0) return;
    return switch (@as(std.c.E, @fromBackingInt(@intCast(std.c._errno().*)))) {
        .NOENT, .NOTDIR => error.FileNotFound,
        .ACCES => error.AccessDenied,
        else => error.Unexpected,
    };
}

/// Zig 0.16's POSIX spawn reports a failed `chdir`/`execve` in the forked
/// child as a spawn error *without* reaping that child, so every attempt to
/// run a missing tool (or in a deleted directory) leaves a `<defunct>` entry
/// under the caller. Detect those failures before forking. `argv0` is checked
/// against the process PATH, which is what spawn resolves bare names with
/// when no environ map is given; callers passing a map pre-resolve argv0.
pub fn spawnPreflight(argv0: []const u8, cwd: ?[]const u8) error{FileNotFound}!void {
    if (builtin.os.tag == .windows) return;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (cwd) |dir| {
        if (!posixPathAccessible(&buffer, &.{dir}, std.c.X_OK)) return error.FileNotFound;
    }
    if (argv0.len == 0) return error.FileNotFound;
    if (std.mem.indexOfScalar(u8, argv0, '/') != null) {
        // Relative paths resolve against `cwd` in the child; leave them to spawn.
        if (argv0[0] == '/' and !posixPathAccessible(&buffer, &.{argv0}, std.c.X_OK)) return error.FileNotFound;
        return;
    }
    const path_value = std.c.getenv("PATH") orelse return;
    var dirs = std.mem.tokenizeScalar(u8, std.mem.sliceTo(path_value, 0), PATH_SEPARATOR);
    while (dirs.next()) |dir| {
        if (posixPathAccessible(&buffer, &.{ dir, "/", argv0 }, std.c.X_OK)) return;
    }
    return error.FileNotFound;
}

fn posixPathAccessible(buffer: *[std.Io.Dir.max_path_bytes]u8, parts: []const []const u8, mode: c_uint) bool {
    var len: usize = 0;
    for (parts) |part| {
        if (len + part.len >= buffer.len) return false;
        @memcpy(buffer[len..][0..part.len], part);
        len += part.len;
    }
    buffer[len] = 0;
    return std.c.access(@ptrCast(buffer[0..len :0].ptr), mode) == 0;
}

/// Reaps a fire-and-forget child on a detached thread so it does not linger
/// as a zombie for the parent's lifetime. Windows has no zombies; its callers
/// close the handles instead.
pub fn reapDetachedChild(pid: std.posix.pid_t) void {
    if (builtin.os.tag == .windows) return;
    // Default stack size on purpose: glibc rejects (EINVAL) stacks smaller than
    // the process's static TLS, and Zig's pthread backend treats EINVAL from
    // pthread_create as unreachable, which aborted the GUI on notify-send.
    const thread = std.Thread.spawn(.{}, waitDetachedChild, .{pid}) catch return;
    thread.detach();
}

fn waitDetachedChild(pid: std.posix.pid_t) void {
    var status: c_int = 0;
    while (true) {
        const rc = std.c.waitpid(pid, &status, 0);
        if (rc >= 0 or std.posix.errno(rc) != .INTR) return;
    }
}

/// Returns true when the executable can be found in the augmented PATH.
pub fn commandExists(executable: []const u8) bool {
    var env_map = buildAugmentedEnvMap(std.heap.page_allocator) catch return false;
    defer env_map.deinit();

    const resolved = resolveExecutableInEnvMapAlloc(std.heap.page_allocator, &env_map, executable) catch return false;
    defer std.heap.page_allocator.free(resolved);
    return true;
}

/// Applies Verde's packaged-launch PATH repair to the current process.
/// Useful before PTY exec from a Finder-launched macOS app, where PATH is often
/// too small for Homebrew-backed shell startup files.
pub fn applyAugmentedPathToCurrentProcess(allocator: std.mem.Allocator) !void {
    if (builtin.os.tag == .windows) return;
    var env_map = try buildAugmentedEnvMap(allocator);
    defer env_map.deinit();

    const path = env_map.get("PATH") orelse return;
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    // POSIX setenv copies both strings (unlike putenv), so the temporary
    // allocation remains caller-owned and must not leak on daemon shutdown.
    if (setenv("PATH", path_z.ptr, 1) != 0) return error.Unexpected;
}

fn appendUniquePathDir(
    allocator: std.mem.Allocator,
    path_builder: *std.ArrayList(u8),
    dir: []const u8,
) !void {
    return appendUniquePathDirForOs(allocator, path_builder, builtin.os.tag, dir);
}

fn appendUniquePathDirForOs(
    allocator: std.mem.Allocator,
    path_builder: *std.ArrayList(u8),
    comptime os_tag: std.Target.Os.Tag,
    dir: []const u8,
) !void {
    if (pathContainsDirForOs(path_builder.items, os_tag, dir)) return;
    if (path_builder.items.len > 0) try path_builder.append(allocator, pathSeparatorForOs(os_tag));
    try path_builder.appendSlice(allocator, dir);
}

fn pathContainsDir(path_env: []const u8, dir: []const u8) bool {
    return pathContainsDirForOs(path_env, builtin.os.tag, dir);
}

fn pathContainsDirForOs(path_env: []const u8, comptime os_tag: std.Target.Os.Tag, dir: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path_env, pathSeparatorForOs(os_tag));
    while (parts.next()) |part| {
        if (os_tag == .windows and std.ascii.eqlIgnoreCase(part, dir)) return true;
        if (std.mem.eql(u8, part, dir)) return true;
    }
    return false;
}

fn appendWindowsUserPathDirs(
    allocator: std.mem.Allocator,
    path_builder: *std.ArrayList(u8),
    env_map: *const std.process.Environ.Map,
) !void {
    try appendWindowsRegistryPathDirs(allocator, path_builder);
    try appendWindowsUserPathDirsForOs(allocator, path_builder, env_map, .windows);
}

const win_reg = struct {
    const HKEY = *opaque {};
    const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0x80000001);
    const HKEY_LOCAL_MACHINE: HKEY = @ptrFromInt(0x80000002);
    /// REG_SZ, with REG_EXPAND_SZ values expanded by the API (no RRF_NOEXPAND).
    const RRF_RT_REG_SZ: u32 = 0x00000002;
    extern "advapi32" fn RegGetValueW(HKEY, ?[*:0]const u16, ?[*:0]const u16, u32, ?*u32, ?*anyopaque, ?*u32) callconv(.winapi) i32;
};

/// Installers (Claude, Codex, Grok, Cursor, npm) add their bin dir to the
/// persistent user PATH in the registry. A running GUI keeps the PATH it was
/// started with, so read the live user and machine PATH too; otherwise a CLI
/// installed from Verde's own terminal stays "not found" until a re-login.
fn appendWindowsRegistryPathDirs(allocator: std.mem.Allocator, path_builder: *std.ArrayList(u8)) !void {
    if (builtin.os.tag != .windows) return;
    const sources = [_]struct { key: win_reg.HKEY, subkey: [*:0]const u16 }{
        .{ .key = win_reg.HKEY_CURRENT_USER, .subkey = std.unicode.utf8ToUtf16LeStringLiteral("Environment") },
        .{ .key = win_reg.HKEY_LOCAL_MACHINE, .subkey = std.unicode.utf8ToUtf16LeStringLiteral("SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Environment") },
    };
    const value_name = std.unicode.utf8ToUtf16LeStringLiteral("Path");
    const buf = try allocator.alloc(u16, 32 * 1024);
    defer allocator.free(buf);
    for (sources) |source| {
        var size: u32 = @intCast(buf.len * 2);
        if (win_reg.RegGetValueW(source.key, source.subkey, value_name, win_reg.RRF_RT_REG_SZ, null, buf.ptr, &size) != 0) continue;
        // With REG_EXPAND_SZ expansion the reported size can exceed the
        // string, leaving a NUL plus stale buffer bytes inside it. An
        // embedded NUL in PATH corrupts the CreateProcessW environment block
        // (ERROR_INVALID_PARAMETER), so cut at the first NUL.
        const reported = buf[0..@min(size / 2, buf.len)];
        const units = reported[0 .. std.mem.indexOfScalar(u16, reported, 0) orelse reported.len];
        const value = std.unicode.utf16LeToUtf8Alloc(allocator, units) catch continue;
        defer allocator.free(value);
        var dirs = std.mem.tokenizeScalar(u8, value, ';');
        while (dirs.next()) |dir| {
            const trimmed = std.mem.trim(u8, dir, " \t");
            if (trimmed.len == 0 or std.mem.indexOfScalar(u8, trimmed, 0) != null) continue;
            try appendUniquePathDirForOs(allocator, path_builder, .windows, trimmed);
        }
    }
}

fn appendWindowsUserPathDirsForOs(
    allocator: std.mem.Allocator,
    path_builder: *std.ArrayList(u8),
    env_map: *const std.process.Environ.Map,
    comptime os_tag: std.Target.Os.Tag,
) !void {
    if (env_map.get("APPDATA")) |appdata| {
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ appdata, "npm" });
    }
    if (env_map.get("LOCALAPPDATA")) |local_appdata| {
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ local_appdata, "Microsoft", "WindowsApps" });
        // Official Codex and Cursor Agent installer locations.
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ local_appdata, "Programs", "OpenAI", "Codex", "bin" });
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ local_appdata, "cursor-agent" });
        // Official Antigravity CLI (agy) installer location.
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ local_appdata, "agy", "bin" });
    }
    if (env_map.get("USERPROFILE")) |user_profile| {
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ user_profile, ".bun", "bin" });
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ user_profile, ".cargo", "bin" });
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ user_profile, "scoop", "shims" });
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ user_profile, ".local", "bin" });
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ user_profile, ".local", "share", "mise", "shims" });
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ user_profile, ".opencode", "bin" });
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ user_profile, ".grok", "bin" });
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ user_profile, ".pi", "agent", "bin" });
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ user_profile, ".pi", "bin" });
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ user_profile, ".fx", "bin" });
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ user_profile, ".muse", "bin" });
        try appendJoinedPathDirForOs(allocator, path_builder, os_tag, &.{ user_profile, ".antigravity", "bin" });
    }
}

fn appendJoinedPathDirForOs(
    allocator: std.mem.Allocator,
    path_builder: *std.ArrayList(u8),
    comptime os_tag: std.Target.Os.Tag,
    components: []const []const u8,
) !void {
    const dir = try joinPathForOs(allocator, os_tag, components);
    defer allocator.free(dir);
    try appendUniquePathDirForOs(allocator, path_builder, os_tag, dir);
}

fn joinPathForOs(allocator: std.mem.Allocator, comptime os_tag: std.Target.Os.Tag, components: []const []const u8) ![]u8 {
    return switch (os_tag) {
        .windows => joinPathSep(allocator, '\\', isWindowsPathSep, components),
        else => std.fs.path.join(allocator, components),
    };
}

fn pathSeparatorForOs(comptime os_tag: std.Target.Os.Tag) u8 {
    return if (os_tag == .windows) ';' else ':';
}

fn joinPathSep(
    allocator: std.mem.Allocator,
    separator: u8,
    comptime isSep: fn (u8) bool,
    components: []const []const u8,
) ![]u8 {
    if (components.len == 0) return allocator.dupe(u8, "");

    const first_index = for (components, 0..) |component, index| {
        if (component.len > 0) break index;
    } else return allocator.dupe(u8, "");

    var total_len = components[first_index].len;
    var previous = components[first_index];
    for (components[first_index + 1 ..]) |component| {
        if (component.len == 0) continue;
        const previous_sep = isSep(previous[previous.len - 1]);
        const next_sep = isSep(component[0]);
        total_len += @intFromBool(!previous_sep and !next_sep);
        total_len += if (previous_sep and next_sep) component.len - 1 else component.len;
        previous = component;
    }

    const result = try allocator.alloc(u8, total_len);
    errdefer allocator.free(result);
    @memcpy(result[0..components[first_index].len], components[first_index]);
    var index = components[first_index].len;
    previous = components[first_index];
    for (components[first_index + 1 ..]) |component| {
        if (component.len == 0) continue;
        const previous_sep = isSep(previous[previous.len - 1]);
        const next_sep = isSep(component[0]);
        if (!previous_sep and !next_sep) {
            result[index] = separator;
            index += 1;
        }
        const adjusted = if (previous_sep and next_sep) component[1..] else component;
        @memcpy(result[index..][0..adjusted.len], adjusted);
        index += adjusted.len;
        previous = component;
    }
    return result;
}

fn isWindowsPathSep(byte: u8) bool {
    return byte == '\\' or byte == '/';
}

fn isQualifiedExecutablePath(executable: []const u8) bool {
    return std.mem.indexOfScalar(u8, executable, '/') != null or
        std.mem.indexOfScalar(u8, executable, '\\') != null;
}

fn hasWindowsExecutableExtension(path: []const u8) bool {
    const slash_index = std.mem.lastIndexOfAny(u8, path, "/\\");
    const file_name = if (slash_index) |index| path[index + 1 ..] else path;
    const dot_index = std.mem.lastIndexOfScalar(u8, file_name, '.') orelse return false;
    return dot_index + 1 < file_name.len;
}

/// Classifies Windows command shims that require a command interpreter.
pub fn isWindowsCommandScript(path: []const u8) bool {
    const extension = std.fs.path.extension(path);
    return std.ascii.eqlIgnoreCase(extension, ".cmd") or std.ascii.eqlIgnoreCase(extension, ".bat");
}

test "parseNodeMajorVersion extracts major version across formats" {
    try std.testing.expectEqual(@as(?u32, 22), parseNodeMajorVersion("v22.14.0\n"));
    try std.testing.expectEqual(@as(?u32, 26), parseNodeMajorVersion("v26.15.1\r\n"));
    try std.testing.expectEqual(@as(?u32, 16), parseNodeMajorVersion("v16.20.2"));
    try std.testing.expectEqual(@as(?u32, 18), parseNodeMajorVersion("18.0.0"));
    try std.testing.expectEqual(@as(?u32, null), parseNodeMajorVersion(""));
    try std.testing.expectEqual(@as(?u32, null), parseNodeMajorVersion("not-a-version"));
}

test "augmented PATH includes all nine providers' install dirs on POSIX and Windows" {
    const allocator = std.testing.allocator;

    var posix_path: std.ArrayList(u8) = .empty;
    defer posix_path.deinit(allocator);
    try appendPosixHomePathDirs(allocator, &posix_path, "/home/tester");
    for ([_][]const u8{
        "/home/tester/.local/bin",
        "/home/tester/.opencode/bin",
        "/home/tester/.grok/bin",
        "/home/tester/.pi/agent/bin",
        "/home/tester/.pi/bin",
        "/home/tester/.fx/bin",
        "/home/tester/.muse/bin",
        "/home/tester/.antigravity/bin",
        "/home/tester/.codex/packages/standalone/current/bin",
    }) |expected| {
        try std.testing.expect(pathContainsDirForOs(posix_path.items, .linux, expected));
    }

    var win_env: std.process.Environ.Map = .init(allocator);
    defer win_env.deinit();
    try win_env.put("APPDATA", "C:\\Users\\t\\AppData\\Roaming");
    try win_env.put("LOCALAPPDATA", "C:\\Users\\t\\AppData\\Local");
    try win_env.put("USERPROFILE", "C:\\Users\\t");
    var win_path: std.ArrayList(u8) = .empty;
    defer win_path.deinit(allocator);
    try appendWindowsUserPathDirsForOs(allocator, &win_path, &win_env, .windows);
    for ([_][]const u8{
        "C:\\Users\\t\\AppData\\Roaming\\npm",
        "C:\\Users\\t\\AppData\\Local\\Programs\\OpenAI\\Codex\\bin",
        "C:\\Users\\t\\AppData\\Local\\cursor-agent",
        "C:\\Users\\t\\AppData\\Local\\agy\\bin",
        "C:\\Users\\t\\.local\\bin",
        "C:\\Users\\t\\.opencode\\bin",
        "C:\\Users\\t\\.grok\\bin",
        "C:\\Users\\t\\.pi\\agent\\bin",
        "C:\\Users\\t\\.pi\\bin",
        "C:\\Users\\t\\.fx\\bin",
        "C:\\Users\\t\\.muse\\bin",
        "C:\\Users\\t\\.antigravity\\bin",
    }) |expected| {
        try std.testing.expect(pathContainsDirForOs(win_path.items, .windows, expected));
    }
}

test "Verde tools folder is appended at the end of PATH and skips staging dirs" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tmp_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPath(std.testing.io, &tmp_path_buf);
    const root = tmp_path_buf[0..tmp_len];

    try tmp.dir.createDirPath(std.testing.io, "verde/Native/tools/node-v26.15.1/bin");
    try tmp.dir.createDirPath(std.testing.io, "verde/Native/tools/.staging.tmp/bin");
    try tmp.dir.createDirPath(std.testing.io, "verde/Native/tools/node-v22.0.0.tmp");

    var env_map: std.process.Environ.Map = .init(allocator);
    defer env_map.deinit();
    try env_map.put("XDG_DATA_HOME", root);

    var path_builder: std.ArrayList(u8) = .empty;
    defer path_builder.deinit(allocator);
    try path_builder.appendSlice(allocator, "/user/custom/bin:/usr/bin");
    try appendVerdeToolsPathDirs(allocator, &path_builder, &env_map, .linux);

    const expected_bin = try std.fs.path.join(allocator, &.{ root, "verde", "Native", "tools", "node-v26.15.1", "bin" });
    defer allocator.free(expected_bin);
    const user_idx = std.mem.indexOf(u8, path_builder.items, "/user/custom/bin").?;
    const tool_idx = std.mem.indexOf(u8, path_builder.items, expected_bin).?;
    try std.testing.expect(tool_idx > user_idx);
    try std.testing.expect(std.mem.indexOf(u8, path_builder.items, ".staging.tmp") == null);
    try std.testing.expect(std.mem.indexOf(u8, path_builder.items, "node-v22.0.0.tmp") == null);
}

test "resolveExecutableInEnvMapAlloc skips Node.js older than 18 and prefers user Node.js 18+" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tmp_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPath(std.testing.io, &tmp_path_buf);
    const root = tmp_path_buf[0..tmp_len];

    try tmp.dir.createDirPath(std.testing.io, "old");
    try tmp.dir.createDirPath(std.testing.io, "good");
    try tmp.dir.createDirPath(std.testing.io, "private");

    const writeFakeNode = struct {
        fn write(dir: std.Io.Dir, sub_path: []const u8, ver: []const u8) !void {
            var file = try dir.createFile(std.testing.io, sub_path, .{ .permissions = .fromMode(0o755) });
            defer file.close(std.testing.io);
            var buf: [64]u8 = undefined;
            const script = try std.fmt.bufPrint(&buf, "#!/bin/sh\necho {s}\n", .{ver});
            try file.writeStreamingAll(std.testing.io, script);
        }
    }.write;

    try writeFakeNode(tmp.dir, "old/node", "v16.20.2");
    try writeFakeNode(tmp.dir, "good/node", "v20.11.0");
    try writeFakeNode(tmp.dir, "private/node", "v26.15.1");

    const old_dir = try std.fs.path.join(allocator, &.{ root, "old" });
    defer allocator.free(old_dir);
    const good_dir = try std.fs.path.join(allocator, &.{ root, "good" });
    defer allocator.free(good_dir);
    const private_dir = try std.fs.path.join(allocator, &.{ root, "private" });
    defer allocator.free(private_dir);

    // 1. Old Node.js first + Verde private Node.js last -> resolves private Node.js.
    {
        var env_map: std.process.Environ.Map = .init(allocator);
        defer env_map.deinit();
        const path = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ old_dir, private_dir });
        defer allocator.free(path);
        try env_map.put("PATH", path);
        const resolved = try resolveExecutableInEnvMapAlloc(allocator, &env_map, "node");
        defer allocator.free(resolved);
        const expected = try std.fs.path.join(allocator, &.{ private_dir, "node" });
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, resolved);
    }

    // 2. User Node.js 20 first + Verde private Node.js last -> user's Node.js wins.
    {
        var env_map: std.process.Environ.Map = .init(allocator);
        defer env_map.deinit();
        const path = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ good_dir, private_dir });
        defer allocator.free(path);
        try env_map.put("PATH", path);
        const resolved = try resolveExecutableInEnvMapAlloc(allocator, &env_map, "node");
        defer allocator.free(resolved);
        const expected = try std.fs.path.join(allocator, &.{ good_dir, "node" });
        defer allocator.free(expected);
        try std.testing.expectEqualStrings(expected, resolved);
    }

    // 3. Only Node.js 16 on PATH -> rejected as FileNotFound.
    {
        var env_map: std.process.Environ.Map = .init(allocator);
        defer env_map.deinit();
        try env_map.put("PATH", old_dir);
        try std.testing.expectError(error.FileNotFound, resolveExecutableInEnvMapAlloc(allocator, &env_map, "node"));
    }
}

test "resolveExecutableInEnvMapAlloc uses Verde private provider copy ONLY when recorded in managed-providers.json" {
    if (builtin.os.tag == .windows) return;
    // macOS has its own folder for that and no XDG_DATA_HOME.
    const data = if (builtin.os.tag == .macos) "Library/Application Support" else "xdg";
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buf);
    const root = root_buf[0..root_len];

    try tmp.dir.createDirPath(std.testing.io, "user_bin");
    try tmp.dir.createDirPath(std.testing.io, data ++ "/verde/providers/claude/bin");
    try tmp.dir.createDirPath(std.testing.io, data ++ "/verde/providers/codex/bin");

    // User's own unrelated `claude` and `codex` on PATH.
    {
        var f = try tmp.dir.createFile(std.testing.io, "user_bin/claude", .{ .permissions = .fromMode(0o755) });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "#!/bin/sh\necho FOREIGN_CLAUDE\n");
    }
    {
        var f = try tmp.dir.createFile(std.testing.io, "user_bin/codex", .{ .permissions = .fromMode(0o755) });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "#!/bin/sh\necho USER_CODEX\n");
    }
    // Verde's private copy of `claude` (and an unrecorded private `codex`).
    const priv_claude_body = "#!/bin/sh\necho VERDE_CLAUDE\n";
    {
        var f = try tmp.dir.createFile(std.testing.io, data ++ "/verde/providers/claude/bin/claude", .{ .permissions = .fromMode(0o755) });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, priv_claude_body);
    }
    {
        var f = try tmp.dir.createFile(std.testing.io, data ++ "/verde/providers/codex/bin/codex", .{ .permissions = .fromMode(0o755) });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "#!/bin/sh\necho UNRECORDED_CODEX\n");
    }

    const user_bin = try std.fs.path.join(allocator, &.{ root, "user_bin" });
    defer allocator.free(user_bin);
    const xdg_dir = try std.fs.path.join(allocator, &.{ root, data });
    defer allocator.free(xdg_dir);
    const priv_claude = try std.fs.path.join(allocator, &.{ root, data, "verde", "providers", "claude", "bin", "claude" });
    defer allocator.free(priv_claude);
    const user_claude = try std.fs.path.join(allocator, &.{ user_bin, "claude" });
    defer allocator.free(user_claude);
    const user_codex = try std.fs.path.join(allocator, &.{ user_bin, "codex" });
    defer allocator.free(user_codex);

    var env_map: std.process.Environ.Map = .init(allocator);
    defer env_map.deinit();
    try env_map.put("PATH", user_bin);
    try env_map.put("XDG_DATA_HOME", xdg_dir);
    try env_map.put("HOME", root);

    // 1. Before managed-providers.json exists, PATH wins even though private bin exists.
    {
        const got = try resolveExecutableInEnvMapAlloc(allocator, &env_map, "claude");
        defer allocator.free(got);
        try std.testing.expectEqualStrings(user_claude, got);
    }

    // 2. Record `claude` in managed-providers.json with its exact SHA-256 -> `claude` resolves to Verde's private copy,
    //    while `codex` (not recorded) STILL resolves to user's `codex`!
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(priv_claude_body, &digest, .{});
    const sha_hex = std.fmt.bytesToHex(digest, .lower);
    const reg_json = try std.fmt.allocPrint(allocator, "{{\"schema_version\":1,\"entries\":[{{\"provider\":\"claude\",\"path\":\"{s}\",\"sha256\":\"{s}\"}}]}}", .{ priv_claude, sha_hex });
    defer allocator.free(reg_json);
    {
        var rf = try tmp.dir.createFile(std.testing.io, data ++ "/verde/managed-providers.json", .{ .truncate = true });
        defer rf.close(std.testing.io);
        try rf.writeStreamingAll(std.testing.io, reg_json);
    }
    {
        const got_claude = try resolveExecutableInEnvMapAlloc(allocator, &env_map, "claude");
        defer allocator.free(got_claude);
        try std.testing.expectEqualStrings(priv_claude, got_claude);

        // An unchanged program isn't read again.
        const reads = managed_digests.reads;
        const again = try resolveExecutableInEnvMapAlloc(allocator, &env_map, "claude");
        defer allocator.free(again);
        try std.testing.expectEqualStrings(priv_claude, again);
        try std.testing.expectEqual(reads, managed_digests.reads);

        const got_codex = try resolveExecutableInEnvMapAlloc(allocator, &env_map, "codex");
        defer allocator.free(got_codex);
        try std.testing.expectEqualStrings(user_codex, got_codex);
    }

    // 3. Tampering with the private binary breaks SHA-256 -> falls back to PATH.
    {
        var f = try tmp.dir.createFile(std.testing.io, data ++ "/verde/providers/claude/bin/claude", .{ .truncate = true, .permissions = .fromMode(0o755) });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "#!/bin/sh\necho TAMPERED\n");
    }
    {
        const got = try resolveExecutableInEnvMapAlloc(allocator, &env_map, "claude");
        defer allocator.free(got);
        try std.testing.expectEqualStrings(user_claude, got);
    }
}
