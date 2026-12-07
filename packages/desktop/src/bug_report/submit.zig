//! Files a reviewed bug report draft in Verde's own GitHub tracker.
//!
//! Uses the GitHub CLI the rest of Verde already relies on (`gh`, its
//! sign-in, its `Runner` seam for tests). Submission only ever happens on an
//! explicit request, and it is safe to repeat:
//!
//! - a draft already marked `submitted` returns its URL without calling gh;
//! - a draft left `pending` (an earlier attempt may have reached GitHub) is
//!   first looked up by the hidden marker in its body, and only created when
//!   GitHub has no such issue;
//! - a per-draft lock keeps two submitters from racing.
//!
//! Every failure leaves the draft on disk.

const std = @import("std");

const gh_cli = @import("../daemon/gh_cli.zig");
const issue = @import("issue.zig");
const redact = @import("redact.zig");
const store_mod = @import("store.zig");

pub const Runner = gh_cli.Runner;

pub const REPO_HOST = "github.com";
pub const REPO_DISPLAY = "JonathanRiche/verde";
/// `HOST/OWNER/REPO`, the form `gh --repo` accepts.
pub const REPO_SLUG = REPO_HOST ++ "/" ++ REPO_DISPLAY;
pub const ISSUE_URL_PREFIX = "https://" ++ REPO_HOST ++ "/" ++ REPO_DISPLAY ++ "/issues/";

const AUTH_TIMEOUT_MS: i64 = 15_000;
const LOOKUP_TIMEOUT_MS: i64 = 30_000;
const CREATE_TIMEOUT_MS: i64 = 60_000;
/// Recent issues scanned for the draft's marker after an unconfirmed attempt.
const LOOKUP_LIMIT = "100";
const MAX_TITLE_BYTES: usize = 200;

pub const ERR_DRAFT_NOT_FOUND = "draft_not_found";
pub const ERR_DRAFT_INVALID = "draft_invalid";
pub const ERR_IN_PROGRESS = "in_progress";
pub const ERR_GH_MISSING = "gh_missing";
pub const ERR_GH_UNAUTHENTICATED = "gh_unauthenticated";
pub const ERR_OFFLINE = "offline";
pub const ERR_GH_FAILED = "gh_failed";
pub const ERR_STORE = "store_unavailable";

pub const Failure = struct {
    code: []const u8,
    message: []const u8,
};

pub const Submitted = struct {
    url: []const u8,
    /// The issue already existed: this call created nothing.
    already: bool,
};

pub const Outcome = union(enum) { submitted: Submitted, failed: Failure };

/// Reviewed text replacing the draft's; redacted again before use.
pub const Edits = struct {
    title: ?[]const u8 = null,
    body: ?[]const u8 = null,
};

pub fn submit(
    arena: std.mem.Allocator,
    io: std.Io,
    store: store_mod.Store,
    runner: Runner,
    id: []const u8,
    edits: Edits,
    context: redact.Context,
    now_ms: i64,
) error{OutOfMemory}!Outcome {
    var draft = store.load(arena, io, id) catch |err| return storeFailure(err);
    if (draft.submission.state == .submitted and isIssueUrl(draft.submission.url)) {
        return .{ .submitted = .{ .url = draft.submission.url, .already = true } };
    }
    const lock = store.lock(arena, io, id, now_ms) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SubmissionInProgress => return .{ .failed = .{ .code = ERR_IN_PROGRESS, .message = "This report is already being submitted. Wait for it to finish, then check the draft." } },
        error.InvalidDraftId => return .{ .failed = .{ .code = ERR_DRAFT_INVALID, .message = "That is not a bug report id." } },
        error.StoreUnavailable => return .{ .failed = .{ .code = ERR_STORE, .message = "The bug report folder could not be written." } },
    };
    defer lock.release(io);
    // Another submitter may have finished between the read and the lock.
    draft = store.load(arena, io, id) catch |err| return storeFailure(err);
    if (draft.submission.state == .submitted and isIssueUrl(draft.submission.url)) {
        return .{ .submitted = .{ .url = draft.submission.url, .already = true } };
    }

    // Final text: reviewed edits win, and everything is redacted once more so
    // nothing typed or pasted during review skips redaction.
    const marker = try issue.markerAlloc(arena, id);
    const title = try finalTitle(arena, edits.title orelse draft.title, context);
    const body = try finalBody(arena, edits.body orelse draft.body, marker, context);
    if (title.len == 0) return .{ .failed = .{ .code = ERR_DRAFT_INVALID, .message = "The report needs a title." } };
    draft.title = title;
    draft.body = body;

    if (try checkAuth(arena, runner, store.dir)) |failure| return try recordFailure(arena, io, store, &draft, failure, draft.submission.state, now_ms);

    if (draft.submission.state == .pending) {
        switch (try findByMarker(arena, runner, store.dir, id)) {
            .found => |url| return try recordSubmitted(arena, io, store, &draft, url, true, now_ms),
            .absent => {},
            // Not knowing is not permission to create a second issue.
            .failed => |failure| return try recordFailure(arena, io, store, &draft, failure, .pending, now_ms),
        }
    }

    // From here an attempt may reach GitHub: say so on disk before it does.
    draft.submission.state = .pending;
    draft.submission.attempts += 1;
    draft.submission.updated_ms = now_ms;
    store.save(arena, io, draft) catch |err| return storeFailure(err);

    const body_path = try store.pathAlloc(arena, id, ".body.md");
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = body_path, .data = body }) catch
        return try recordFailure(arena, io, store, &draft, .{ .code = ERR_STORE, .message = "The bug report folder could not be written." }, .none, now_ms);
    defer std.Io.Dir.cwd().deleteFile(io, body_path) catch {};

    const args = [_][]const u8{ "issue", "create", "--repo", REPO_SLUG, "--title", title, "--body-file", body_path };
    const result = runner.run(arena, store.dir, &args, CREATE_TIMEOUT_MS) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GhMissing => return try recordFailure(arena, io, store, &draft, gh_missing, .none, now_ms),
    };
    // gh prints the URL even when a later step fails.
    if (findIssueUrl(result.stdout)) |url| return try recordSubmitted(arena, io, store, &draft, try arena.dupe(u8, url), false, now_ms);
    if (result.timed_out) {
        return try recordFailure(arena, io, store, &draft, .{ .code = ERR_OFFLINE, .message = "GitHub did not answer in time. The draft is saved; submitting again first checks whether the issue was created." }, .pending, now_ms);
    }
    const output = gh_cli.failureOutput(result);
    return switch (gh_cli.classifyGhFailure(output)) {
        .not_authenticated => try recordFailure(arena, io, store, &draft, unauthenticated, .none, now_ms),
        // The request never left the machine when the connection itself failed.
        .network => try recordFailure(arena, io, store, &draft, offline, if (neverConnected(output)) .none else .pending, now_ms),
        else => try recordFailure(arena, io, store, &draft, .{
            .code = ERR_GH_FAILED,
            .message = try std.fmt.allocPrint(arena, "GitHub did not create the issue: {s}", .{gh_cli.ghMessage(output)}),
        }, .pending, now_ms),
    };
}

const gh_missing: Failure = .{ .code = ERR_GH_MISSING, .message = "GitHub CLI (gh) is not installed. Install it, run `gh auth login`, then submit again. The draft is saved." };
const unauthenticated: Failure = .{ .code = ERR_GH_UNAUTHENTICATED, .message = "GitHub CLI is not signed in. Run `gh auth login`, then submit again. The draft is saved." };
const offline: Failure = .{ .code = ERR_OFFLINE, .message = "Couldn't reach GitHub. Check your connection and submit again. The draft is saved." };

fn storeFailure(err: store_mod.Error) error{OutOfMemory}!Outcome {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.DraftNotFound => .{ .failed = .{ .code = ERR_DRAFT_NOT_FOUND, .message = "No bug report draft has that id." } },
        error.DraftInvalid, error.InvalidDraftId => .{ .failed = .{ .code = ERR_DRAFT_INVALID, .message = "That bug report draft could not be read." } },
        error.StoreUnavailable => .{ .failed = .{ .code = ERR_STORE, .message = "The bug report folder could not be written." } },
    };
}

fn recordSubmitted(arena: std.mem.Allocator, io: std.Io, store: store_mod.Store, draft: *store_mod.Draft, url: []const u8, already: bool, now_ms: i64) error{OutOfMemory}!Outcome {
    draft.submission = .{ .state = .submitted, .url = url, .attempts = draft.submission.attempts, .updated_ms = now_ms };
    // The issue exists either way; a failed write only costs the marker
    // lookup on the next attempt.
    store.save(arena, io, draft.*) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    return .{ .submitted = .{ .url = url, .already = already } };
}

fn recordFailure(arena: std.mem.Allocator, io: std.Io, store: store_mod.Store, draft: *store_mod.Draft, failure: Failure, state: store_mod.SubmissionState, now_ms: i64) error{OutOfMemory}!Outcome {
    draft.submission.state = state;
    draft.submission.last_error = failure.message;
    draft.submission.updated_ms = now_ms;
    store.save(arena, io, draft.*) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    return .{ .failed = failure };
}

fn finalTitle(arena: std.mem.Allocator, raw: []const u8, context: redact.Context) error{OutOfMemory}![]const u8 {
    const first_line = std.mem.trim(u8, std.mem.sliceTo(raw, '\n'), " \t\r");
    const redacted = try redact.redactProseAlloc(arena, first_line, context);
    const safe = try redact.neutralizeMarkdownAlloc(arena, redacted);
    return utf8Prefix(safe, MAX_TITLE_BYTES);
}

fn finalBody(arena: std.mem.Allocator, raw: []const u8, marker: []const u8, context: redact.Context) error{OutOfMemory}![]const u8 {
    const redacted = try redact.redactProseAlloc(arena, raw, context);
    const bounded = utf8Prefix(redacted, issue.MAX_BODY_BYTES);
    // The marker is what makes a retry find this issue; an edit or the bound
    // must not lose it.
    if (std.mem.indexOf(u8, bounded, marker) != null) return bounded;
    return std.fmt.allocPrint(arena, "{s}\n\n{s}\n", .{ std.mem.trimEnd(u8, bounded, " \t\r\n"), marker });
}

fn utf8Prefix(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// Null when gh is installed, signed in and GitHub answered.
fn checkAuth(arena: std.mem.Allocator, runner: Runner, cwd: []const u8) error{OutOfMemory}!?Failure {
    const args = [_][]const u8{ "auth", "status", "--hostname", REPO_HOST };
    const result = runner.run(arena, cwd, &args, AUTH_TIMEOUT_MS) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GhMissing => return gh_missing,
    };
    if (result.ok()) return null;
    if (result.timed_out) return offline;
    return switch (gh_cli.classifyGhFailure(gh_cli.failureOutput(result))) {
        .network => offline,
        else => unauthenticated,
    };
}

const Lookup = union(enum) { found: []const u8, absent, failed: Failure };

/// Looks for an issue carrying this draft's marker among the tracker's most
/// recent issues. A plain listing, not a search: the search index lags
/// behind newly created issues.
fn findByMarker(arena: std.mem.Allocator, runner: Runner, cwd: []const u8, id: []const u8) error{OutOfMemory}!Lookup {
    const filter = try std.fmt.allocPrint(arena, ".[] | select((.body // \"\") | contains(\"verde-bug-report:{s} \")) | .url", .{id});
    const args = [_][]const u8{ "issue", "list", "--repo", REPO_SLUG, "--state", "all", "--limit", LOOKUP_LIMIT, "--json", "url,body", "--jq", filter };
    const result = runner.run(arena, cwd, &args, LOOKUP_TIMEOUT_MS) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GhMissing => return .{ .failed = gh_missing },
    };
    if (!result.ok()) {
        if (result.timed_out) return .{ .failed = offline };
        const output = gh_cli.failureOutput(result);
        return .{ .failed = switch (gh_cli.classifyGhFailure(output)) {
            .not_authenticated => unauthenticated,
            .network => offline,
            else => .{
                .code = ERR_GH_FAILED,
                .message = try std.fmt.allocPrint(arena, "Couldn't check whether the issue already exists: {s} Nothing was submitted; the draft is saved.", .{gh_cli.ghMessage(output)}),
            },
        } };
    }
    if (findIssueUrl(result.stdout)) |url| return .{ .found = try arena.dupe(u8, url) };
    return .absent;
}

fn neverConnected(output: []const u8) bool {
    for ([_][]const u8{ "dial tcp", "no such host", "could not resolve", "connection refused", "network is unreachable" }) |needle| {
        if (std.ascii.indexOfIgnoreCase(output, needle) != null) return true;
    }
    return false;
}

fn isIssueUrl(url: []const u8) bool {
    if (!std.mem.startsWith(u8, url, ISSUE_URL_PREFIX)) return false;
    const number = url[ISSUE_URL_PREFIX.len..];
    if (number.len == 0 or number.len > 10) return false;
    for (number) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// The first issue URL of Verde's tracker in gh's output.
fn findIssueUrl(output: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, output, from, ISSUE_URL_PREFIX)) |at| {
        var end = at + ISSUE_URL_PREFIX.len;
        while (end < output.len and std.ascii.isDigit(output[end])) end += 1;
        if (isIssueUrl(output[at..end])) return output[at..end];
        from = at + ISSUE_URL_PREFIX.len;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests: a scripted gh stands in for GitHub; nothing here touches the network.

const testing = std.testing;

/// Scripted `gh`: canned results per command, every call recorded.
pub const FakeGh = struct {
    auth: gh_cli.RunResult = .{ .exit_code = 0 },
    list: gh_cli.RunResult = .{ .exit_code = 0 },
    create: gh_cli.RunResult = .{ .exit_code = 0, .stdout = ISSUE_URL_PREFIX ++ "41\n" },
    missing: bool = false,
    auth_calls: usize = 0,
    list_calls: usize = 0,
    create_calls: usize = 0,
    /// Title and body file contents of the last `issue create`.
    last_title: []const u8 = "",
    last_body: []const u8 = "",
    last_repo: []const u8 = "",
    last_list_filter: []const u8 = "",

    pub fn runner(self: *FakeGh) Runner {
        return .{ .context = self, .runFn = run };
    }

    fn run(context: *anyopaque, arena: std.mem.Allocator, _: []const u8, args: []const []const u8, _: i64) gh_cli.RunError!gh_cli.RunResult {
        const self: *FakeGh = @ptrCast(@alignCast(context));
        if (self.missing) return error.GhMissing;
        if (std.mem.eql(u8, args[0], "auth")) {
            self.auth_calls += 1;
            return self.auth;
        }
        if (std.mem.eql(u8, args[0], "issue") and std.mem.eql(u8, args[1], "list")) {
            self.list_calls += 1;
            self.last_list_filter = arena.dupe(u8, args[args.len - 1]) catch return error.OutOfMemory;
            return self.list;
        }
        if (std.mem.eql(u8, args[0], "issue") and std.mem.eql(u8, args[1], "create")) {
            self.create_calls += 1;
            self.last_repo = arena.dupe(u8, args[3]) catch return error.OutOfMemory;
            self.last_title = arena.dupe(u8, args[5]) catch return error.OutOfMemory;
            self.last_body = std.Io.Dir.cwd().readFileAlloc(testing.io, args[7], arena, .limited(1024 * 1024)) catch "";
            return self.create;
        }
        return .{ .exit_code = 1, .stderr = "unexpected gh command" };
    }
};

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    store: store_mod.Store,

    fn init() !Fixture {
        var fixture: Fixture = .{ .arena_state = std.heap.ArenaAllocator.init(testing.allocator), .tmp = testing.tmpDir(.{}), .store = undefined };
        const arena = fixture.arena_state.allocator();
        const pref = try fixture.tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        fixture.store = try store_mod.Store.init(arena, pref);
        try fixture.store.save(arena, testing.io, .{
            .id = "br-7-ab",
            .created_ms = 7,
            .title = "Chat pane freezes",
            .body = "### Summary\n\nIt froze.\n\n<!-- verde-bug-report:br-7-ab -->\n",
        });
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
        self.arena_state.deinit();
    }

    fn run(self: *Fixture, gh: *FakeGh, edits: Edits) !Outcome {
        return submit(self.arena_state.allocator(), testing.io, self.store, gh.runner(), "br-7-ab", edits, .{ .home = "/home/ada" }, 1_000);
    }

    fn draft(self: *Fixture) !store_mod.Draft {
        return self.store.load(self.arena_state.allocator(), testing.io, "br-7-ab");
    }
};

test "bug report submission creates one issue in Verde's tracker and returns its URL" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var gh: FakeGh = .{};
    const outcome = try fixture.run(&gh, .{});
    try testing.expectEqualStrings(ISSUE_URL_PREFIX ++ "41", outcome.submitted.url);
    try testing.expect(!outcome.submitted.already);
    try testing.expectEqualStrings("github.com/JonathanRiche/verde", gh.last_repo);
    try testing.expectEqualStrings("Chat pane freezes", gh.last_title);
    try testing.expect(std.mem.indexOf(u8, gh.last_body, "<!-- verde-bug-report:br-7-ab -->") != null);
    try testing.expectEqual(@as(usize, 0), gh.list_calls);
    const saved = try fixture.draft();
    try testing.expectEqual(store_mod.SubmissionState.submitted, saved.submission.state);
    try testing.expectEqualStrings(ISSUE_URL_PREFIX ++ "41", saved.submission.url);
    // The temporary body file and the lock are gone.
    const arena = fixture.arena_state.allocator();
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try fixture.store.pathAlloc(arena, "br-7-ab", ".body.md"), .{}));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try fixture.store.pathAlloc(arena, "br-7-ab", ".lock"), .{}));

    // Submitting again returns the same issue without calling gh at all.
    var second: FakeGh = .{ .create = .{ .exit_code = 0, .stdout = ISSUE_URL_PREFIX ++ "99\n" } };
    const repeat = try fixture.run(&second, .{});
    try testing.expectEqualStrings(ISSUE_URL_PREFIX ++ "41", repeat.submitted.url);
    try testing.expect(repeat.submitted.already);
    try testing.expectEqual(@as(usize, 0), second.auth_calls + second.list_calls + second.create_calls);
}

test "bug report submission keeps the draft when gh is missing, signed out or offline" {
    const cases = [_]struct { gh: FakeGh, code: []const u8 }{
        .{ .gh = .{ .missing = true }, .code = ERR_GH_MISSING },
        .{ .gh = .{ .auth = .{ .exit_code = 4, .stderr = "To get started with GitHub CLI, please run:  gh auth login\n" } }, .code = ERR_GH_UNAUTHENTICATED },
        .{ .gh = .{ .auth = .{ .exit_code = 1, .stderr = "error connecting to api.github.com: dial tcp: lookup api.github.com: no such host\n" } }, .code = ERR_OFFLINE },
        .{ .gh = .{ .auth = .{ .exit_code = null, .timed_out = true } }, .code = ERR_OFFLINE },
        .{ .gh = .{ .create = .{ .exit_code = 1, .stderr = "Post \"https://api.github.com/graphql\": dial tcp: lookup api.github.com: no such host\n" } }, .code = ERR_OFFLINE },
    };
    for (cases) |case| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var gh = case.gh;
        const outcome = try fixture.run(&gh, .{});
        try testing.expectEqualStrings(case.code, outcome.failed.code);
        const saved = try fixture.draft();
        try testing.expectEqualStrings("Chat pane freezes", saved.title);
        // Nothing reached GitHub, so the next attempt may create directly.
        try testing.expectEqual(store_mod.SubmissionState.none, saved.submission.state);
        try testing.expect(saved.submission.last_error.len != 0);

        var online: FakeGh = .{};
        const retry = try fixture.run(&online, .{});
        try testing.expect(!retry.submitted.already);
        try testing.expectEqual(@as(usize, 1), online.create_calls);
        try testing.expectEqual(@as(usize, 0), online.list_calls);
    }
}

test "bug report retry after an unconfirmed attempt finds the issue instead of creating another" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // The create call times out: GitHub may or may not have the issue.
    var lost: FakeGh = .{ .create = .{ .exit_code = null, .timed_out = true } };
    const first = try fixture.run(&lost, .{});
    try testing.expectEqualStrings(ERR_OFFLINE, first.failed.code);
    try testing.expectEqual(store_mod.SubmissionState.pending, (try fixture.draft()).submission.state);

    // While the lookup itself fails, nothing is created.
    var blind: FakeGh = .{ .list = .{ .exit_code = 1, .stderr = "HTTP 502: Bad Gateway\n" } };
    const unknown = try fixture.run(&blind, .{});
    try testing.expectEqualStrings(ERR_GH_FAILED, unknown.failed.code);
    try testing.expectEqual(@as(usize, 0), blind.create_calls);
    try testing.expectEqual(store_mod.SubmissionState.pending, (try fixture.draft()).submission.state);

    // GitHub has it: the retry adopts that issue.
    var found: FakeGh = .{ .list = .{ .exit_code = 0, .stdout = ISSUE_URL_PREFIX ++ "57\n" } };
    const adopted = try fixture.run(&found, .{});
    try testing.expectEqualStrings(ISSUE_URL_PREFIX ++ "57", adopted.submitted.url);
    try testing.expect(adopted.submitted.already);
    try testing.expectEqual(@as(usize, 0), found.create_calls);
    try testing.expect(std.mem.indexOf(u8, found.last_list_filter, "verde-bug-report:br-7-ab ") != null);
}

test "bug report retry creates the issue when the unconfirmed attempt never arrived" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var lost: FakeGh = .{ .create = .{ .exit_code = 1, .stderr = "HTTP 502: Bad Gateway (https://api.github.com/graphql)\n" } };
    try testing.expectEqualStrings(ERR_GH_FAILED, (try fixture.run(&lost, .{})).failed.code);
    var clear: FakeGh = .{};
    const retry = try fixture.run(&clear, .{});
    try testing.expect(!retry.submitted.already);
    try testing.expectEqual(@as(usize, 1), clear.list_calls);
    try testing.expectEqual(@as(usize, 1), clear.create_calls);
    try testing.expectEqual(@as(u32, 2), (try fixture.draft()).submission.attempts);
}

test "bug report submission redacts reviewed edits, keeps the marker and honors the lock" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();

    const held = try fixture.store.lock(arena, testing.io, "br-7-ab", 1_000);
    var blocked: FakeGh = .{};
    try testing.expectEqualStrings(ERR_IN_PROGRESS, (try fixture.run(&blocked, .{})).failed.code);
    try testing.expectEqual(@as(usize, 0), blocked.create_calls);
    held.release(testing.io);

    var gh: FakeGh = .{};
    const outcome = try fixture.run(&gh, .{
        .title = "Freeze with token=abc123 cc @octocat\nsecond line",
        .body = "Edited: see /home/ada/notes, password: hunter2",
    });
    try testing.expect(outcome == .submitted);
    try testing.expectEqualStrings("Freeze with token=[redacted] cc (at)octocat", gh.last_title);
    try testing.expect(std.mem.indexOf(u8, gh.last_body, "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, gh.last_body, "~/notes") != null);
    try testing.expect(std.mem.endsWith(u8, gh.last_body, "<!-- verde-bug-report:br-7-ab -->\n"));
    // The saved draft is what was sent.
    try testing.expectEqualStrings(gh.last_body, (try fixture.draft()).body);

    var missing: FakeGh = .{};
    const absent = try submit(arena, testing.io, fixture.store, missing.runner(), "br-0-zz", .{}, .{}, 1_000);
    try testing.expectEqualStrings(ERR_DRAFT_NOT_FOUND, absent.failed.code);
}

test "bug report issue URLs are accepted only for Verde's tracker" {
    try testing.expectEqualStrings(ISSUE_URL_PREFIX ++ "12", findIssueUrl("Creating issue in JonathanRiche/verde\n\n" ++ ISSUE_URL_PREFIX ++ "12\n").?);
    try testing.expect(findIssueUrl("https://github.com/someone/else/issues/3\n") == null);
    try testing.expect(findIssueUrl(ISSUE_URL_PREFIX ++ "new\n") == null);
    try testing.expect(!isIssueUrl(ISSUE_URL_PREFIX ++ "12/evil"));
}
