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

/// Longest `ghMessage` result, in bytes.
pub const GH_MESSAGE_MAX_BYTES: usize = 300;

/// The line of gh's output that says what failed, for `gh_failed` messages.
/// gh prints the error first and its advice after it (usage, `--auto` and
/// `--admin` hints, conflict-resolution shell commands), so the first line
/// that reads as an error wins (`X …`, `error…`, `GraphQL:`, `HTTP …`,
/// `gh: …`), else the first line that is not advice, a warning or a shell
/// command, else the first warning. Never a suggested command. gh's `X `,
/// `! ` and `gh: ` prefixes are dropped.
pub fn ghMessage(output: []const u8) []const u8 {
    var plain: ?[]const u8 = null;
    var warning: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        switch (ghLineKind(line)) {
            .failure => return messageLine(line),
            .plain => if (plain == null) {
                plain = line;
            },
            .warning => if (warning == null) {
                warning = line;
            },
            .advice => {},
        }
    }
    if (plain orelse warning) |line| return messageLine(line);
    return "gh did not succeed.";
}

const GhLineKind = enum { failure, plain, warning, advice };

fn ghLineKind(line: []const u8) GhLineKind {
    const starts = std.ascii.startsWithIgnoreCase;
    for ([_][]const u8{ "Usage:", "Flags:", "Run '", "Run the following", "To have the pull request", "To use administrator", "Alternatively", "Creating pull request for", "Use \"gh", "For more information", "Learn more" }) |prefix| {
        if (starts(line, prefix)) return .advice;
    }
    if (isShellCommand(line)) return .advice;
    if (std.mem.startsWith(u8, line, "! ") or starts(line, "Warning:")) return .warning;
    for ([_][]const u8{ "X ", "error", "GraphQL:", "HTTP ", "gh: " }) |prefix| {
        if (starts(line, prefix)) return .failure;
    }
    // `pull request create failed: GraphQL: …`
    if (containsIgnoreCase(line, "GraphQL:")) return .failure;
    return .plain;
}

/// A command gh suggests running (`gh pr checkout 4 && git fetch …`).
fn isShellCommand(line: []const u8) bool {
    for ([_][]const u8{ "gh ", "git ", "$ " }) |prefix| {
        if (std.mem.startsWith(u8, line, prefix)) return true;
    }
    return std.mem.indexOf(u8, line, " && ") != null;
}

fn messageLine(line: []const u8) []const u8 {
    var text = line;
    for ([_][]const u8{ "X ", "! ", "gh: " }) |prefix| {
        if (std.mem.startsWith(u8, text, prefix)) text = std.mem.trimStart(u8, text[prefix.len..], " ");
    }
    if (text.len == 0) text = line;
    return utf8Prefix(text, GH_MESSAGE_MAX_BYTES);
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
        // gh asks git what changed, and git a program that the repository may name.
        if (env.get("GIT_CONFIG_COUNT") == null) for ([_][2][]const u8{
            .{ "GIT_CONFIG_COUNT", "1" },
            .{ "GIT_CONFIG_KEY_0", "core.fsmonitor" },
            .{ "GIT_CONFIG_VALUE_0", "false" },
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

test "ghMessage picks the error line, never gh's advice or a suggested command" {
    // gh 2.103.3 `pr merge` on a conflicting PR: the error comes first, then
    // the `--auto` hint and the commands to resolve the conflict locally.
    const conflict = "X Pull request JonathanRiche/verde-pr-sandbox#4 is not mergeable: the merge commit cannot be cleanly created.\n" ++
        "To have the pull request merged after all the requirements have been met, add the `--auto` flag.\n" ++
        "Run the following to resolve the merge conflicts locally:\n" ++
        "  gh pr checkout 4 && git fetch origin main && git merge origin/main\n";
    try testing.expectEqualStrings("Pull request JonathanRiche/verde-pr-sandbox#4 is not mergeable: the merge commit cannot be cleanly created.", ghMessage(conflict));
    // Real stderr strings, one line each.
    inline for ([_][]const u8{
        "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)",
        "GraphQL: Auto merge is not allowed for this repository (enablePullRequestAutoMerge)",
        "GraphQL: Could not resolve to a PullRequest with the number of 999. (repository.pullRequest)",
        "GraphQL: Pull Request is still a draft (mergePullRequest)",
    }) |line| try testing.expectEqualStrings(line, ghMessage(line ++ "\n"));
    // `gh api` prefixes its error; a warning is used only when nothing else is there.
    try testing.expectEqualStrings("Auto merge is not allowed for this repository", ghMessage("gh: Auto merge is not allowed for this repository\n"));
    try testing.expectEqualStrings("Pull request JonathanRiche/verde-pr-sandbox#2 was already merged", ghMessage("! Pull request JonathanRiche/verde-pr-sandbox#2 was already merged\n"));
    try testing.expectEqualStrings("pull request create failed: GraphQL: Base ref must be a branch (createPullRequest)", ghMessage("Warning: 1 uncommitted change\npull request create failed: GraphQL: Base ref must be a branch (createPullRequest)\n"));
    try testing.expectEqualStrings("unknown flag: --nope", ghMessage("unknown flag: --nope\n\nUsage:  gh pr create [flags]\n"));
    // Nothing but advice: a generic line, not the command.
    try testing.expectEqualStrings("gh did not succeed.", ghMessage("  gh pr checkout 4 && git merge origin/main\n"));
    try testing.expectEqualStrings("gh did not succeed.", ghMessage(" \n"));
    const long = "error: " ++ repeatString("\xc3\xa9", 200);
    try testing.expect(ghMessage(long).len <= GH_MESSAGE_MAX_BYTES);
    try testing.expect(std.unicode.utf8ValidateSlice(ghMessage(long)));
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
