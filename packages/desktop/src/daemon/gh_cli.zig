//! GitHub CLI plumbing shared by the daemon's `gh` features (pull requests,
//! pull request status, issue intake): the injectable `Runner`, the real
//! `Gh` process runner, GitHub remote parsing and the generic failure probes.
//!
//! Every feature keeps its own mapping from a failed run to user-facing
//! errors; this module only says what gh's output looks like. Nothing here
//! takes a lock or touches the network except `Gh.run`, which always runs
//! with a finite deadline.

const std = @import("std");

const process_env = @import("../platform/env.zig");

const log = std.log.scoped(.gh_cli);

pub const Error = error{ OutOfMemory, GitUnavailable };

/// stdout/stderr cap for one gh call.
pub const GH_OUTPUT_LIMIT: usize = 1024 * 1024;

/// A one-line, user-facing failure with its protocol error code.
pub const Failure = struct {
    code: []const u8,
    message: []const u8,
};

pub fn Outcome(comptime T: type) type {
    return union(enum) { ok: T, failed: Failure };
}

// ---------------------------------------------------------------------------
// GitHub remotes (pure)

pub const GithubRepo = struct {
    host: []const u8,
    owner: []const u8,
    name: []const u8,

    /// `HOST/OWNER/REPO`, the form `gh --repo` accepts on every host.
    pub fn slug(self: GithubRepo, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ self.host, self.owner, self.name }) catch error.OutOfMemory;
    }

    /// `OWNER/REPO` for display.
    pub fn display(self: GithubRepo, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}", .{ self.owner, self.name }) catch error.OutOfMemory;
    }
};

/// The GitHub repository a remote URL points at (`git@github.com:o/r.git`,
/// `ssh://git@github.com/o/r`, `https://github.com/o/r(.git)`), or null for
/// any other host or shape. GitHub Enterprise Cloud (`*.ghe.com`) counts;
/// self-hosted Enterprise Server hosts are not recognised.
pub fn parseGithubRemote(url_raw: []const u8) ?GithubRepo {
    const url = std.mem.trim(u8, url_raw, " \t\r\n");
    if (url.len == 0) return null;
    var host: []const u8 = undefined;
    var path: []const u8 = undefined;
    if (std.mem.indexOf(u8, url, "://")) |scheme_end| {
        const scheme = url[0..scheme_end];
        const known = for ([_][]const u8{ "https", "http", "ssh", "git", "git+ssh" }) |candidate| {
            if (std.ascii.eqlIgnoreCase(scheme, candidate)) break true;
        } else false;
        if (!known) return null;
        const rest = url[scheme_end + 3 ..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        host = rest[0..slash];
        path = rest[slash + 1 ..];
    } else {
        // scp-like `[user@]host:owner/repo`; a `/` before the `:` means a path.
        const colon = std.mem.indexOfScalar(u8, url, ':') orelse return null;
        if (std.mem.indexOfScalar(u8, url[0..colon], '/') != null) return null;
        host = url[0..colon];
        path = url[colon + 1 ..];
    }
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |at| host = host[at + 1 ..];
    if (std.mem.indexOfScalar(u8, host, ':')) |port| host = host[0..port];
    const canonical = githubHost(host) orelse return null;
    path = std.mem.trim(u8, path, "/");
    if (std.mem.endsWith(u8, path, ".git")) path = path[0 .. path.len - ".git".len];
    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return null;
    const owner = path[0..slash];
    const name = path[slash + 1 ..];
    if (!validRepoPart(owner) or !validRepoPart(name)) return null;
    return .{ .host = canonical, .owner = owner, .name = name };
}

/// Canonical GitHub host for `host` (`github.com` aliases fold to it;
/// `*.ghe.com` is kept as is), or null for any other host.
pub fn githubHost(host: []const u8) ?[]const u8 {
    for ([_][]const u8{ "github.com", "www.github.com", "ssh.github.com" }) |candidate| {
        if (std.ascii.eqlIgnoreCase(host, candidate)) return "github.com";
    }
    if (host.len > ".ghe.com".len and std.ascii.endsWithIgnoreCase(host, ".ghe.com")) {
        for (host) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-')) return null;
        return host;
    }
    return null;
}

/// An owner or repository name GitHub could have.
pub fn validRepoPart(part: []const u8) bool {
    if (part.len == 0 or part.len > 100) return false;
    for (part) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    return true;
}

// ---------------------------------------------------------------------------
// gh output (pure)

pub const GhFailureKind = enum { not_authenticated, already_exists, nothing_ahead, not_pushed, network, other };

/// What a failed `gh` call's output says went wrong.
pub fn classifyGhFailure(output: []const u8) GhFailureKind {
    const Probe = struct {
        fn has(text: []const u8, needle: []const u8) bool {
            return containsIgnoreCase(text, needle);
        }
    };
    if (Probe.has(output, "already exists")) return .already_exists;
    if (Probe.has(output, "gh auth login") or Probe.has(output, "not logged in") or Probe.has(output, "HTTP 401") or
        Probe.has(output, "Bad credentials") or Probe.has(output, "authentication required") or Probe.has(output, "token in") or Probe.has(output, "invalid token"))
    {
        return .not_authenticated;
    }
    // GitHub answers a head missing on the remote with blank shas.
    if (Probe.has(output, "Head sha can't be blank") or Probe.has(output, "Head ref must be a branch") or Probe.has(output, "must first push")) return .not_pushed;
    if (Probe.has(output, "No commits between")) return .nothing_ahead;
    if (Probe.has(output, "dial tcp") or Probe.has(output, "no such host") or Probe.has(output, "could not resolve") or
        Probe.has(output, "connection refused") or Probe.has(output, "i/o timeout") or Probe.has(output, "network is unreachable") or Probe.has(output, "TLS handshake"))
    {
        return .network;
    }
    return .other;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// The last meaningful line of gh's output, for `gh_failed` messages.
pub fn ghMessage(output: []const u8) []const u8 {
    var lines = std.mem.splitBackwardsScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        // gh prints a usage hint after some errors; the error is above it.
        if (std.mem.startsWith(u8, trimmed, "Usage:") or std.mem.startsWith(u8, trimmed, "Run '")) continue;
        return trimmed[0..@min(trimmed.len, 300)];
    }
    return "gh did not succeed.";
}

/// stderr when gh wrote anything there, else stdout.
pub fn failureOutput(result: RunResult) []const u8 {
    return if (std.mem.trim(u8, result.stderr, " \t\r\n").len > 0) result.stderr else result.stdout;
}

/// The longest prefix of `text` of at most `max_bytes` that does not split
/// a UTF-8 sequence.
pub fn utf8Prefix(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

// ---------------------------------------------------------------------------
// gh process

pub const RunResult = struct {
    exit_code: ?u8,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    /// Killed at its deadline.
    timed_out: bool = false,

    pub fn ok(self: RunResult) bool {
        return !self.timed_out and self.exit_code != null and self.exit_code.? == 0;
    }
};

pub const RunError = error{ OutOfMemory, GhMissing };

/// Runs `gh <args>` in `cwd` with a deadline. Injectable so tests script gh.
pub const Runner = struct {
    context: *anyopaque,
    runFn: *const fn (context: *anyopaque, arena: std.mem.Allocator, cwd: []const u8, args: []const []const u8, timeout_ms: i64) RunError!RunResult,

    pub fn run(self: Runner, arena: std.mem.Allocator, cwd: []const u8, args: []const []const u8, timeout_ms: i64) RunError!RunResult {
        return self.runFn(self.context, arena, cwd, args, timeout_ms);
    }
};

/// The real GitHub CLI, resolved on the daemon's augmented PATH. Prompts,
/// colour, pagers and update notices are off; stdin is closed.
pub const Gh = struct {
    env: std.process.Environ.Map,
    /// Null when `gh` is not installed.
    executable: ?[]const u8,

    pub fn init(arena: std.mem.Allocator) Error!Gh {
        var env = process_env.buildAugmentedEnvMap(arena) catch return error.GitUnavailable;
        errdefer env.deinit();
        for ([_][2][]const u8{
            .{ "GH_PROMPT_DISABLED", "1" },
            .{ "GH_NO_UPDATE_NOTIFIER", "1" },
            .{ "GH_NO_EXTENSION_UPDATE_NOTIFIER", "1" },
            .{ "GH_SPINNER_DISABLED", "1" },
            .{ "NO_COLOR", "1" },
            .{ "CLICOLOR", "0" },
            .{ "GH_PAGER", "cat" },
            .{ "GIT_TERMINAL_PROMPT", "0" },
            .{ "LC_ALL", "C" },
        }) |pair| env.put(pair[0], pair[1]) catch return error.OutOfMemory;
        const executable: ?[]const u8 = process_env.resolveExecutableInEnvMapAlloc(arena, &env, "gh") catch null;
        return .{ .env = env, .executable = executable };
    }

    pub fn deinit(self: *Gh) void {
        self.env.deinit();
    }

    pub fn runner(self: *Gh) Runner {
        return .{ .context = self, .runFn = run };
    }

    fn run(context: *anyopaque, arena: std.mem.Allocator, cwd: []const u8, args: []const []const u8, timeout_ms: i64) RunError!RunResult {
        const self: *Gh = @ptrCast(@alignCast(context));
        const executable = self.executable orelse return error.GhMissing;
        const argv = arena.alloc([]const u8, args.len + 1) catch return error.OutOfMemory;
        argv[0] = executable;
        @memcpy(argv[1..], args);
        process_env.spawnPreflight(executable, cwd) catch return .{ .exit_code = null, .stderr = "gh could not start in this repository folder." };
        var threaded: std.Io.Threaded = .init(arena, .{});
        defer threaded.deinit();
        const io = threaded.io();
        const duration: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } };
        const result = std.process.run(arena, io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = &self.env,
            .stdout_limit = .limited(GH_OUTPUT_LIMIT),
            .stderr_limit = .limited(GH_OUTPUT_LIMIT),
            // One deadline for the whole call, not one per read.
            .timeout = duration.toDeadline(io),
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => {
                log.warn("gh {s} timed out after {d}ms", .{ args[0], timeout_ms });
                return .{ .exit_code = null, .timed_out = true };
            },
            error.FileNotFound => return error.GhMissing,
            else => {
                log.warn("gh {s} failed to run err={s}", .{ args[0], @errorName(err) });
                return .{ .exit_code = null, .stderr = "gh could not run." };
            },
        };
        const exit_code: ?u8 = switch (result.term) {
            .exited => |code| code,
            else => null,
        };
        return .{ .exit_code = exit_code, .stdout = result.stdout, .stderr = result.stderr };
    }
};

// ---------------------------------------------------------------------------
// Tests (the pull request tests cover remote parsing and classification)

const testing = std.testing;

test "gh_cli helpers keep utf-8 whole and prefer stderr" {
    try testing.expectEqualStrings("ab", utf8Prefix("ab\xc3\xa9", 3));
    try testing.expectEqualStrings("ab\xc3\xa9", utf8Prefix("ab\xc3\xa9", 4));
    try testing.expectEqualStrings("err", failureOutput(.{ .exit_code = 1, .stdout = "out", .stderr = "err" }));
    try testing.expectEqualStrings("out", failureOutput(.{ .exit_code = 1, .stdout = "out", .stderr = " \n" }));
    try testing.expect(githubHost("GitHub.com") != null);
    try testing.expect(githubHost("gitlab.com") == null);
}
