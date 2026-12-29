//! Offline sign-in checks for providers whose live auth probe needs a running
//! server. Readiness probes never launch Codex's app-server or OpenCode's
//! server, so with neither running the live check reports "unknown". These
//! fall back to each CLI's own local record of the login.

const std = @import("std");
const zqlite = @import("zqlite");
const platform_paths = @import("platform_paths");
const process_env = @import("../platform/env.zig");
const provider_recipes = @import("../app/provider_recipes.zig");

const PROBE_DEADLINE_MS: i64 = 3_000;
const OUTPUT_LIMIT: usize = 4096;
const MAX_AUTH_FILE_BYTES: usize = 1024 * 1024;
const MAX_FREE_MARKER_BYTES: usize = 256;
const OPENCODE_DB_BUSY_TIMEOUT_MS: c_int = 500;
pub const OPENCODE_FREE_MARKER_FILENAME = "opencode-free-accepted";

pub const State = enum { signed_in, signed_out, unknown };

/// `codex login status` exits 0 when signed in and prints "Not logged in"
/// otherwise; it reads local credentials without starting a server.
pub fn codex(allocator: std.mem.Allocator) State {
    var env_map = process_env.buildAugmentedEnvMap(allocator) catch return .unknown;
    defer env_map.deinit();
    const executable = process_env.resolveExecutableInEnvMapAlloc(allocator, &env_map, "codex") catch return .unknown;
    defer allocator.free(executable);

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const result = std.process.run(allocator, threaded.io(), .{
        .argv = &.{ executable, "login", "status" },
        .environ_map = &env_map,
        .stdout_limit = .limited(OUTPUT_LIMIT),
        .stderr_limit = .limited(OUTPUT_LIMIT),
        .timeout = .{ .duration = .{
            .raw = .fromMilliseconds(PROBE_DEADLINE_MS),
            .clock = .awake,
        } },
    }) catch return .unknown;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return switch (result.term) {
        .exited => |code| codexStatusFromOutput(code, result.stdout, result.stderr),
        else => .unknown,
    };
}

fn codexStatusFromOutput(code: u8, stdout: []const u8, stderr: []const u8) State {
    if (code == 0) return .signed_in;
    const not_logged_in = "Not logged in";
    if (std.ascii.findIgnoreCase(stdout, not_logged_in) != null or
        std.ascii.findIgnoreCase(stderr, not_logged_in) != null) return .signed_out;
    return .unknown;
}

/// Path to Verde's user opt-in marker for OpenCode's keyless free start
/// (`<Verde data dir>/opencode-free-accepted`), written only when the user
/// explicitly picks "Start free, no account" in onboarding.
pub fn opencodeFreeMarkerPathAlloc(allocator: std.mem.Allocator) ![]u8 {
    const data_dir = try platform_paths.localDataDir(allocator, "verde", "Native");
    defer allocator.free(data_dir);
    return std.fs.path.join(allocator, &.{ data_dir, OPENCODE_FREE_MARKER_FILENAME });
}

/// Reads the recorded free model ID (e.g. `opencode/deepseek-v4.1-flash-free`)
/// from `marker_path`. Returns `null` when missing, empty, or malformed.
pub fn readOpencodeFreeModelAtAlloc(allocator: std.mem.Allocator, marker_path: []const u8) ?[]u8 {
    if (marker_path.len == 0) return null;
    var threaded = std.Io.Threaded.init_single_threaded;
    const raw = std.Io.Dir.cwd().readFileAlloc(threaded.io(), marker_path, allocator, .limited(MAX_FREE_MARKER_BYTES)) catch return null;
    defer allocator.free(raw);
    const model = parseOpencodeFreeModel(raw) orelse return null;
    return allocator.dupe(u8, model) catch null;
}

/// Reads the recorded free model ID from Verde's default marker location.
pub fn readOpencodeFreeModelAlloc(allocator: std.mem.Allocator) ?[]u8 {
    const path = opencodeFreeMarkerPathAlloc(allocator) catch return null;
    defer allocator.free(path);
    return readOpencodeFreeModelAtAlloc(allocator, path);
}

fn parseOpencodeFreeModel(raw: []const u8) ?[]const u8 {
    return provider_recipes.parseOpencodeFreeMarkerStrict(raw);
}

/// Checks ONLY real OpenCode credentials (`auth.json` and `opencode.db`),
/// ignoring the keyless free-start marker.
pub fn opencodeRealAuth(allocator: std.mem.Allocator) State {
    var env_map = process_env.buildAugmentedEnvMap(allocator) catch return .unknown;
    defer env_map.deinit();
    const data_dir = opencodeDataDirAlloc(allocator, &env_map) catch return .unknown;
    defer allocator.free(data_dir);
    return opencodeAt(allocator, data_dir, null);
}

/// OpenCode 1.x stores provider logins in `$XDG_DATA_HOME/opencode/auth.json`
/// (default `~/.local/share`); 2.x keeps them in the `credential` table of
/// `opencode.db` beside it and ignores `auth.json`. Either holding a real login
/// always wins. Without a real login, OpenCode's keyless free tier counts only
/// when the user explicitly chose it (recorded in `opencode-free-accepted`).
pub fn opencode(allocator: std.mem.Allocator) State {
    var env_map = process_env.buildAugmentedEnvMap(allocator) catch return .unknown;
    defer env_map.deinit();
    const data_dir = opencodeDataDirAlloc(allocator, &env_map) catch return .unknown;
    defer allocator.free(data_dir);
    const marker_path = opencodeFreeMarkerPathAlloc(allocator) catch null;
    defer if (marker_path) |p| allocator.free(p);
    return opencodeAt(allocator, data_dir, marker_path);
}

fn opencodeAt(allocator: std.mem.Allocator, data_dir: []const u8, free_marker_path: ?[]const u8) State {
    const auth_path = std.fs.path.join(allocator, &.{ data_dir, "auth.json" }) catch return .unknown;
    defer allocator.free(auth_path);
    var threaded = std.Io.Threaded.init_single_threaded;
    const legacy: State = if (std.Io.Dir.cwd().readFileAlloc(threaded.io(), auth_path, allocator, .limited(MAX_AUTH_FILE_BYTES))) |content| blk: {
        defer allocator.free(content);
        break :blk opencodeStatusFromAuthJson(allocator, content);
    } else |err| switch (err) {
        error.FileNotFound => .signed_out,
        else => .unknown,
    };
    if (legacy == .signed_in) return .signed_in;

    const db_path = std.fs.path.joinZ(allocator, &.{ data_dir, "opencode.db" }) catch return .unknown;
    defer allocator.free(db_path);
    const real_state: State = blk: {
        std.Io.Dir.cwd().access(threaded.io(), db_path, .{}) catch |err| break :blk switch (err) {
            error.FileNotFound => legacy,
            else => .unknown,
        };
        break :blk switch (opencodeCredentialCount(db_path) orelse return .unknown) {
            0 => legacy,
            else => .signed_in,
        };
    };
    if (real_state == .signed_in) return .signed_in;
    if (real_state == .signed_out) {
        if (free_marker_path) |marker| {
            if (readOpencodeFreeModelAtAlloc(allocator, marker)) |model| {
                allocator.free(model);
                return .signed_in;
            }
        }
    }
    return real_state;
}

fn opencodeDataDirAlloc(allocator: std.mem.Allocator, env_map: *const std.process.Environ.Map) ![]u8 {
    if (env_map.get("XDG_DATA_HOME")) |data_home| {
        if (data_home.len > 0) return std.fs.path.join(allocator, &.{ data_home, "opencode" });
    }
    const home = env_map.get("HOME") orelse return error.NoHome;
    return std.fs.path.join(allocator, &.{ home, ".local", "share", "opencode" });
}

/// Rows in OpenCode 2.x's credential store, read-only; null when the
/// database cannot be read or predates the table.
fn opencodeCredentialCount(db_path: [:0]const u8) ?i64 {
    const conn = zqlite.open(db_path, zqlite.OpenFlags.ReadOnly | zqlite.OpenFlags.EXResCode) catch return null;
    defer conn.close();
    conn.busyTimeout(OPENCODE_DB_BUSY_TIMEOUT_MS) catch return null;
    const row = (conn.row("select count(*) from credential", .{}) catch return null) orelse return null;
    defer row.deinit();
    return row.int(0);
}

fn opencodeStatusFromAuthJson(allocator: std.mem.Allocator, content: []const u8) State {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch return .unknown;
    defer parsed.deinit();
    return switch (parsed.value) {
        .object => |object| if (object.count() > 0) .signed_in else .signed_out,
        else => .unknown,
    };
}

test "OpenCode 2.x credential store decides offline sign-in" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const db_path = try std.fmt.allocPrintSentinel(allocator, ".zig-cache/tmp/{s}/opencode.db", .{tmp.sub_path}, 0);
    defer allocator.free(db_path);
    {
        const conn = try zqlite.open(db_path, zqlite.OpenFlags.Create | zqlite.OpenFlags.ReadWrite | zqlite.OpenFlags.EXResCode);
        defer conn.close();
        try conn.exec("create table credential (id text primary key, integration_id text, label text not null, value text not null)", .{});
    }
    try std.testing.expectEqual(@as(?i64, 0), opencodeCredentialCount(db_path));
    {
        const conn = try zqlite.open(db_path, zqlite.OpenFlags.ReadWrite | zqlite.OpenFlags.EXResCode);
        defer conn.close();
        try conn.exec("insert into credential values ('cred_1', 'anthropic', 'Anthropic', 'secret')", .{});
    }
    try std.testing.expectEqual(@as(?i64, 1), opencodeCredentialCount(db_path));
    try std.testing.expect(opencodeStatusFromAuthJson(allocator, "{}") == .signed_out);
    try std.testing.expect(opencodeStatusFromAuthJson(allocator, "{\"anthropic\":{\"type\":\"api\"}}") == .signed_in);
}

test "OpenCode free-start marker counts only when valid and real sign-in always wins" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();

    const data_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/opencode", .{tmp.sub_path});
    defer allocator.free(data_dir);
    try std.Io.Dir.cwd().createDirPath(io, data_dir);

    const marker_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/opencode-free-accepted", .{tmp.sub_path});
    defer allocator.free(marker_path);

    // No credentials and no marker -> signed out.
    try std.testing.expectEqual(State.signed_out, opencodeAt(allocator, data_dir, marker_path));

    // Malformed, multi-line, or Big Pickle (training) marker -> still signed out.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker_path, .data = "not-a-valid-model\n" });
    try std.testing.expectEqual(State.signed_out, opencodeAt(allocator, data_dir, marker_path));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker_path, .data = "opencode/big-pickle\n" });
    try std.testing.expectEqual(State.signed_out, opencodeAt(allocator, data_dir, marker_path));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker_path, .data = "opencode/deepseek-v4.1-flash-free\njunk\n" });
    try std.testing.expectEqual(State.signed_out, opencodeAt(allocator, data_dir, marker_path));

    // Valid marker recording the chosen non-training free model -> signed in.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = marker_path, .data = "opencode/deepseek-v4.1-flash-free\n" });
    try std.testing.expectEqual(State.signed_in, opencodeAt(allocator, data_dir, marker_path));
    const parsed_model = readOpencodeFreeModelAtAlloc(allocator, marker_path) orelse return error.TestUnexpectedResult;
    defer allocator.free(parsed_model);
    try std.testing.expectEqualStrings("opencode/deepseek-v4.1-flash-free", parsed_model);

    // Real credential in opencode.db wins even when marker is absent.
    const db_path = try std.fmt.allocPrintSentinel(allocator, "{s}/opencode.db", .{data_dir}, 0);
    defer allocator.free(db_path);
    {
        const conn = try zqlite.open(db_path, zqlite.OpenFlags.Create | zqlite.OpenFlags.ReadWrite | zqlite.OpenFlags.EXResCode);
        defer conn.close();
        try conn.exec("create table credential (id text primary key, integration_id text, label text not null, value text not null)", .{});
        try conn.exec("insert into credential values ('cred_1', 'openai', 'ChatGPT', 'secret')", .{});
    }
    try std.testing.expectEqual(State.signed_in, opencodeAt(allocator, data_dir, null));
}
