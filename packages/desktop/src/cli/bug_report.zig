//! `verde bug-report`: draft, review and submit a bug report for Verde.
//!
//! The command is the single entry point of the bug triage workflow
//! (`../bug_report/workflow.zig`); the desktop's "Report a bug" runs this same
//! command with `--json`. It needs neither the desktop app nor the daemon:
//! without them the draft is built from the logs alone, which is exactly the
//! case of an app that will not start. Drafting never sends anything to
//! GitHub. Submitting is its own explicit step: `submit` asks on a terminal
//! and requires `--yes` anywhere else.

const std = @import("std");
const build_options = @import("build_options");
const headless = @import("headless");
const platform_paths = @import("platform_paths");
const platform_runtime = @import("platform_runtime");

const output = @import("output.zig");
const spec = @import("spec.zig");
const daemon_client = @import("../daemon/client.zig");
const gh_cli = @import("../daemon/gh_cli.zig");
const process_env = @import("../platform/env.zig");
const evidence = @import("../bug_report/evidence.zig");
const redact = @import("../bug_report/redact.zig");
const store_mod = @import("../bug_report/store.zig");
const submit_mod = @import("../bug_report/submit.zig");
const workflow = @import("../bug_report/workflow.zig");

/// The daemon stops the provider at 150 s; allow for its reply to arrive.
const TRIAGE_REQUEST_TIMEOUT_MS: u32 = 170_000;
const MAX_BODY_FILE_BYTES: usize = 64 * 1024;

const USAGE =
    \\usage: verde bug-report [draft] [--describe TEXT] [--since 30m] [--no-triage] [--submit --yes] [--json]
    \\       verde bug-report show <id|latest> [--json]
    \\       verde bug-report list [--json]
    \\       verde bug-report submit <id|latest> [--yes] [--title TEXT] [--body-file PATH] [--json]
    \\
;

const Parsed = struct {
    command: enum { draft, show, list, submit } = .draft,
    id: ?[]const u8 = null,
    describe: []const u8 = "",
    since: ?[]const u8 = null,
    title: ?[]const u8 = null,
    body_file: ?[]const u8 = null,
    no_triage: bool = false,
    submit: bool = false,
    yes: bool = false,
    json: bool = false,
};

const ParseError = error{ UnknownFlag, MissingValue, UnexpectedArgument, MissingId };

fn parse(argv: []const []const u8) ParseError!Parsed {
    var parsed: Parsed = .{};
    var index: usize = 0;
    if (argv.len != 0 and !std.mem.startsWith(u8, argv[0], "--")) {
        parsed.command = std.meta.stringToEnum(@TypeOf(parsed.command), argv[0]) orelse return error.UnexpectedArgument;
        index = 1;
    }
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (parsed.id != null or parsed.command == .draft or parsed.command == .list) return error.UnexpectedArgument;
            parsed.id = arg;
            continue;
        }
        var known = false;
        for (spec.bug_report_flags) |flag| known = known or std.mem.eql(u8, flag, arg);
        if (!known) return error.UnknownFlag;
        if (std.mem.eql(u8, arg, "--json")) parsed.json = true else if (std.mem.eql(u8, arg, "--yes")) parsed.yes = true else if (std.mem.eql(u8, arg, "--submit")) parsed.submit = true else if (std.mem.eql(u8, arg, "--no-triage")) parsed.no_triage = true else {
            index += 1;
            if (index >= argv.len) return error.MissingValue;
            const value = argv[index];
            if (std.mem.eql(u8, arg, "--describe")) parsed.describe = value else if (std.mem.eql(u8, arg, "--since")) parsed.since = value else if (std.mem.eql(u8, arg, "--title")) parsed.title = value else if (std.mem.eql(u8, arg, "--body-file")) parsed.body_file = value;
        }
    }
    if ((parsed.command == .show or parsed.command == .submit) and parsed.id == null) return error.MissingId;
    return parsed;
}

pub fn handle(gpa: std.mem.Allocator, out: output.Output, io: std.Io, argv: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = parse(argv) catch |err| {
        try out.stderr("verde bug-report: {s}\n" ++ USAGE, .{switch (err) {
            error.UnknownFlag => "unknown flag",
            error.MissingValue => "a flag is missing its value",
            error.UnexpectedArgument => "unexpected argument",
            error.MissingId => "missing draft id (or `latest`)",
        }});
        std.process.exit(2);
    };
    const pref_path = try platform_paths.sdlPrefPathFallback(arena, "verde", "Native");
    const store = try store_mod.Store.init(arena, pref_path);

    switch (parsed.command) {
        .list => return listDrafts(arena, out, io, store, parsed.json),
        .show => {
            const draft = loadDraft(arena, io, store, parsed.id.?) catch |err| return failDraft(arena, out, parsed.json, err);
            if (parsed.json) return out.jsonValue(arena, .{ .ok = true, .result = try draftJson(arena, store, draft) });
            return printDraft(arena, out, store, draft);
        },
        .submit => {
            const draft = loadDraft(arena, io, store, parsed.id.?) catch |err| return failDraft(arena, out, parsed.json, err);
            return submitDraft(arena, out, io, store, draft, parsed);
        },
        .draft => {},
    }

    if (parsed.submit and !parsed.yes) {
        try out.stderr("verde bug-report: --submit files a public GitHub issue and needs --yes. Without it, review the draft and run `verde bug-report submit <id>`.\n", .{});
        std.process.exit(2);
    }
    const window_ms = if (parsed.since) |text| evidence.parseWindowMs(text) orelse {
        try out.stderr("verde bug-report: --since takes a duration such as 30m, 2h or 1d\n", .{});
        std.process.exit(2);
    } else evidence.DEFAULT_WINDOW_MS;

    var env = try process_env.buildAugmentedEnvMap(arena);
    var daemon_triager: DaemonTriager = .{ .gpa = gpa, .pref_path = pref_path, .store_dir = store.dir, .io = io };
    if (!parsed.json and !parsed.no_triage) try out.stderr("Collecting diagnostics and asking your default provider for a triage\u{2026}\n", .{});
    const draft = workflow.createDraft(arena, io, .{
        .pref_path = pref_path,
        .context = try redactionContext(arena, io, &env),
        .build = .{
            .version = build_options.version,
            .browser_backend = @tagName(build_options.browser_backend),
            .terminal_backend = if (build_options.terminal_backend) "native" else "disabled",
        },
        .env = &env,
        .daemon = try daemonState(arena, pref_path),
        .triager = if (parsed.no_triage) null else daemon_triager.triager(),
    }, .{
        .description = parsed.describe,
        .window_ms = window_ms,
        .now_ms = platform_runtime.unixTimestampMs(),
    }) catch |err| return failDraft(arena, out, parsed.json, err);

    if (parsed.submit) return submitDraft(arena, out, io, store, draft, parsed);
    if (parsed.json) return out.jsonValue(arena, .{ .ok = true, .result = try draftJson(arena, store, draft) });
    try printDraft(arena, out, store, draft);
    try out.stdout("\nNothing was sent to GitHub. Review the draft above, then submit it with:\n  verde bug-report submit {s}\n", .{draft.id});
}

// ---------------------------------------------------------------------------
// Drafts

fn loadDraft(arena: std.mem.Allocator, io: std.Io, store: store_mod.Store, id_or_latest: []const u8) store_mod.Error!store_mod.Draft {
    const id = try store.resolveId(arena, io, id_or_latest);
    return store.load(arena, io, id);
}

fn failDraft(arena: std.mem.Allocator, out: output.Output, json: bool, err: anyerror) !void {
    const code: []const u8, const message: []const u8 = switch (err) {
        error.DraftNotFound => .{ submit_mod.ERR_DRAFT_NOT_FOUND, "No bug report draft has that id. `verde bug-report list` shows the saved drafts." },
        error.DraftInvalid, error.InvalidDraftId => .{ submit_mod.ERR_DRAFT_INVALID, "That bug report draft could not be read." },
        error.StoreUnavailable => .{ submit_mod.ERR_STORE, "The bug report folder could not be written." },
        else => return err,
    };
    if (json) try out.jsonValue(arena, .{ .ok = false, .@"error" = .{ .code = code, .message = message } }) else try out.stderr("verde bug-report: {s}\n", .{message});
    std.process.exit(1);
}

const DraftJson = struct {
    id: []const u8,
    path: []const u8,
    created_ms: i64,
    title: []const u8,
    body: []const u8,
    repository: []const u8 = submit_mod.REPO_DISPLAY,
    window_minutes: i64,
    brief_version: []const u8,
    template_version: u32,
    triage: store_mod.TriageStatus,
    triage_note: []const u8,
    provider: []const u8,
    model: []const u8,
    submission: store_mod.Submission,
};

fn draftJson(arena: std.mem.Allocator, store: store_mod.Store, draft: store_mod.Draft) !DraftJson {
    return .{
        .id = draft.id,
        .path = try store.pathAlloc(arena, draft.id, ".json"),
        .created_ms = draft.created_ms,
        .title = draft.title,
        .body = draft.body,
        .window_minutes = draft.window_minutes,
        .brief_version = draft.brief_version,
        .template_version = draft.template_version,
        .triage = draft.triage,
        .triage_note = draft.triage_note,
        .provider = draft.provider,
        .model = draft.model,
        .submission = draft.submission,
    };
}

fn triageLine(arena: std.mem.Allocator, draft: store_mod.Draft) ![]const u8 {
    return switch (draft.triage) {
        .ok => std.fmt.allocPrint(arena, "by {s}{s}{s}", .{ if (draft.provider.len != 0) draft.provider else "your default provider", if (draft.model.len != 0) " / " else "", draft.model }),
        .skipped => "not run (--no-triage)",
        .unavailable, .unusable => std.fmt.allocPrint(arena, "not available: {s}", .{draft.triage_note}),
    };
}

fn printDraft(arena: std.mem.Allocator, out: output.Output, store: store_mod.Store, draft: store_mod.Draft) !void {
    try out.stdout("Draft {s}\nSaved:  {s}\nTriage: {s}\n", .{ draft.id, try store.pathAlloc(arena, draft.id, ".json"), try triageLine(arena, draft) });
    switch (draft.submission.state) {
        .none => {},
        .pending => try out.stdout("Status: an earlier submission was not confirmed; submitting again checks GitHub first\n", .{}),
        .submitted => try out.stdout("Status: submitted, {s}\n", .{draft.submission.url}),
    }
    try out.stdout("\nTitle: {s}\n\n{s}", .{ draft.title, draft.body });
}

fn listDrafts(arena: std.mem.Allocator, out: output.Output, io: std.Io, store: store_mod.Store, json: bool) !void {
    const drafts = try store.list(arena, io);
    if (json) {
        const Row = struct { id: []const u8, created_ms: i64, title: []const u8, triage: store_mod.TriageStatus, state: store_mod.SubmissionState, url: []const u8 };
        const rows = try arena.alloc(Row, drafts.len);
        for (drafts, rows) |draft, *row| row.* = .{ .id = draft.id, .created_ms = draft.created_ms, .title = draft.title, .triage = draft.triage, .state = draft.submission.state, .url = draft.submission.url };
        return out.jsonValue(arena, .{ .ok = true, .result = .{ .drafts = rows } });
    }
    if (drafts.len == 0) return out.stdout("No bug report drafts. Create one with `verde bug-report`.\n", .{});
    for (drafts) |draft| {
        try out.stdout("{s}  {s}  {s}\n", .{ draft.id, switch (draft.submission.state) {
            .none => "draft    ",
            .pending => "unconfirmed",
            .submitted => "submitted",
        }, draft.title });
        if (draft.submission.url.len != 0) try out.stdout("    {s}\n", .{draft.submission.url});
    }
}

// ---------------------------------------------------------------------------
// Submission

fn submitDraft(arena: std.mem.Allocator, out: output.Output, io: std.Io, store: store_mod.Store, draft: store_mod.Draft, parsed: Parsed) !void {
    var edits: submit_mod.Edits = .{ .title = parsed.title };
    if (parsed.body_file) |path| {
        edits.body = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_BODY_FILE_BYTES)) catch |err| {
            const message = try std.fmt.allocPrint(arena, "could not read --body-file ({s}); it must be a file of at most {d} KiB", .{ @errorName(err), MAX_BODY_FILE_BYTES / 1024 });
            if (parsed.json) try out.jsonValue(arena, .{ .ok = false, .@"error" = .{ .code = "invalid_arguments", .message = message } }) else try out.stderr("verde bug-report: {s}\n", .{message});
            std.process.exit(2);
        };
    }
    const already_submitted = draft.submission.state == .submitted;
    if (!parsed.yes and !already_submitted) {
        const interactive = !parsed.json and (std.Io.File.stdin().isTty(io) catch false);
        if (!interactive) {
            const message = "submitting files a public GitHub issue; pass --yes to confirm when not at a terminal";
            if (parsed.json) try out.jsonValue(arena, .{ .ok = false, .@"error" = .{ .code = "confirmation_required", .message = message } }) else try out.stderr("verde bug-report: {s}\n", .{message});
            std.process.exit(2);
        }
        try out.stdout("Title: {s}\n\n{s}\n", .{ edits.title orelse draft.title, edits.body orelse draft.body });
        try out.stdout("Submit this report as a public issue to {s}? [y/N] ", .{submit_mod.REPO_SLUG});
        var read_buffer: [64]u8 = undefined;
        var reader = std.Io.File.stdin().readerStreaming(io, &read_buffer);
        const answer = std.mem.trim(u8, (reader.interface.takeDelimiter('\n') catch null) orelse "", " \t\r");
        if (!std.ascii.eqlIgnoreCase(answer, "y") and !std.ascii.eqlIgnoreCase(answer, "yes")) {
            try out.stdout("Not submitted. The draft is still saved as {s}.\n", .{draft.id});
            return;
        }
    }

    var env = try process_env.buildAugmentedEnvMap(arena);
    var gh = gh_cli.Gh.init(arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitUnavailable => return error.EnvironmentUnavailable,
    };
    const outcome = try submit_mod.submit(arena, io, store, gh.runner(), draft.id, edits, try redactionContext(arena, io, &env), platform_runtime.unixTimestampMs());
    switch (outcome) {
        .submitted => |submitted| {
            if (parsed.json) return out.jsonValue(arena, .{ .ok = true, .result = .{ .id = draft.id, .url = submitted.url, .already_submitted = submitted.already, .repository = submit_mod.REPO_DISPLAY } });
            try out.stdout("{s} {s}\n", .{ if (submitted.already) "Already submitted:" else "Issue created:", submitted.url });
        },
        .failed => |failure| {
            const path = try store.pathAlloc(arena, draft.id, ".json");
            if (parsed.json) {
                try out.jsonValue(arena, .{ .ok = false, .@"error" = .{ .code = failure.code, .message = failure.message }, .draft = .{ .id = draft.id, .path = path } });
            } else {
                try out.stderr("verde bug-report: {s}\nDraft kept: {s}\nRetry with: verde bug-report submit {s}\n", .{ failure.message, path, draft.id });
            }
            std.process.exit(1);
        },
    }
}

// ---------------------------------------------------------------------------
// Machine facts

fn redactionContext(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !redact.Context {
    const home = platform_paths.userHome(arena) catch "";
    const user = env.get("USER") orelse env.get("LOGNAME") orelse env.get("USERNAME") orelse "";
    const host: []const u8 = blk: {
        if (env.get("HOSTNAME")) |value| break :blk value;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, "/etc/hostname", arena, .limited(256)) catch break :blk "";
        break :blk std.mem.trim(u8, bytes, " \t\r\n");
    };
    return .{ .home = std.mem.trimEnd(u8, home, "/\\"), .user = user, .host = host };
}

/// The running daemon, without starting one: a report about an app that
/// will not start must say the service was down.
fn daemonState(arena: std.mem.Allocator, pref_path: []const u8) !evidence.DaemonState {
    const response = daemon_client.requestAlloc(arena, pref_path, "status", .{}, 0) catch return .not_running;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, response, .{}) catch return .unknown;
    if (parsed != .object) return .unknown;
    const result = parsed.object.get("result") orelse return .unknown;
    if (result != .object) return .unknown;
    const release: []const u8 = if (result.object.get("server_version")) |value| (if (value == .string) value.string else "unknown") else "unknown";
    const protocol: i64 = if (result.object.get("protocol_version")) |value| (if (value == .integer) value.integer else 0) else 0;
    return .{ .running = .{ .release = release, .protocol = protocol } };
}

/// The provider turn, run by the session daemon (the CLI owns no provider
/// code). Every way this can fail becomes a sentence in the draft.
const DaemonTriager = struct {
    gpa: std.mem.Allocator,
    pref_path: []const u8,
    store_dir: []const u8,
    io: std.Io,

    fn triager(self: *DaemonTriager) workflow.Triager {
        return .{ .context = self, .runFn = run };
    }

    fn run(context: *anyopaque, arena: std.mem.Allocator, prompt: []const u8) error{OutOfMemory}!workflow.Triager.Reply {
        const self: *DaemonTriager = @ptrCast(@alignCast(context));
        const exe_path = platform_runtime.executablePathAlloc(arena) catch return .{ .unavailable = "Verde could not locate its own executable" };
        daemon_client.ensureDaemon(self.gpa, self.pref_path, exe_path) catch |err| {
            return .{ .unavailable = try std.fmt.allocPrint(arena, "the background service could not be started ({s})", .{@errorName(err)}) };
        };
        var transport: daemon_client.HeadlessTransport = .{ .allocator = arena, .pref_path = self.pref_path };
        var client = daemon_client.headlessClient(arena, &transport);
        const handshake = client.handshake() catch return .{ .unavailable = "the background service did not answer" };
        var supported = false;
        for (handshake.status.runtime_capabilities) |name| supported = supported or std.mem.eql(u8, name, headless.protocol.PROVIDER_TRIAGE_CAPABILITY);
        if (!supported) return .{ .unavailable = "the running background service predates bug triage; quit and reopen Verde, then draft again" };

        // The provider runs in an empty folder: there is nothing for it to read.
        const cwd = try std.fs.path.join(arena, &.{ self.store_dir, "triage-cwd" });
        std.Io.Dir.cwd().createDirPath(self.io, cwd) catch return .{ .unavailable = "the bug report folder could not be written" };
        transport.timeout_ms = TRIAGE_REQUEST_TIMEOUT_MS;
        var response = client.call(headless.providers_protocol.METHOD_PROVIDER_TRIAGE_RUN, headless.providers_protocol.TriageRunRequest{
            .prompt = prompt,
            .cwd = cwd,
        }) catch |err| {
            return .{ .unavailable = try std.fmt.allocPrint(arena, "the provider request did not complete ({s})", .{@errorName(err)}) };
        };
        defer response.deinit();
        if (!response.response.isOk()) {
            return .{ .unavailable = try std.fmt.allocPrint(arena, "the background service refused the request ({s})", .{response.response.err.?.code}) };
        }
        const result = std.json.parseFromValueLeaky(headless.providers_protocol.TriageRunResult, arena, response.response.result orelse .null, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch return .{ .unavailable = "the background service sent an unreadable answer" };
        if (result.error_message) |message| return .{ .unavailable = try arena.dupe(u8, message) };
        const text = result.reply_text orelse return .{ .unavailable = "the provider returned an empty reply" };
        return .{ .ok = .{ .text = text, .provider = result.provider orelse "", .model = result.model orelse "" } };
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

test "bug-report arguments parse subcommands, values and reject strays" {
    const draft = try parse(&.{ "--describe", "it broke", "--since", "2h", "--no-triage", "--json" });
    try testing.expect(draft.command == .draft and draft.no_triage and draft.json);
    try testing.expectEqualStrings("it broke", draft.describe);
    try testing.expectEqualStrings("2h", draft.since.?);
    // A flag value that looks like a subcommand is still a value.
    try testing.expectEqualStrings("submit", (try parse(&.{ "draft", "--describe", "submit" })).describe);

    const submit = try parse(&.{ "submit", "latest", "--yes", "--title", "T", "--body-file", "/tmp/b.md" });
    try testing.expect(submit.command == .submit and submit.yes);
    try testing.expectEqualStrings("latest", submit.id.?);
    try testing.expectEqualStrings("/tmp/b.md", submit.body_file.?);
    try testing.expect((try parse(&.{"list"})).command == .list);
    try testing.expectEqualStrings("br-1-aa", (try parse(&.{ "show", "br-1-aa" })).id.?);

    try testing.expectError(error.MissingId, parse(&.{"submit"}));
    try testing.expectError(error.UnknownFlag, parse(&.{"--force"}));
    try testing.expectError(error.MissingValue, parse(&.{"--describe"}));
    try testing.expectError(error.UnexpectedArgument, parse(&.{"sbumit"}));
    try testing.expectError(error.UnexpectedArgument, parse(&.{ "draft", "extra" }));
    try testing.expectError(error.UnexpectedArgument, parse(&.{ "show", "a", "b" }));
}
