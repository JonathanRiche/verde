//! "Report a bug" sheet state.
//!
//! The desktop does not reimplement bug triage: it runs the sibling `verde`
//! CLI (`verde bug-report ... --json`), the same command a user runs from a
//! terminal, so both entry points produce the same draft and issue. A worker
//! thread waits on the child; `pollBugReport` applies the result on the UI
//! thread. Drafting sends nothing to GitHub; only the Submit button runs
//! `verde bug-report submit <id> --yes`.

const std = @import("std");
const builtin = @import("builtin");
const loop_wakeup = @import("loop_wakeup");

const process_env = @import("../platform/env.zig");
const update_installer = @import("../app/update_installer.zig");
const state_sync = @import("sync.zig");

const Mutex = state_sync.Mutex;
const log = std.log.scoped(.native_shell);

/// Longer than the CLI's own provider wait (170 s) so its answer wins.
const DRAFT_TIMEOUT_MS: i64 = 200_000;
/// The CLI's gh calls add up to at most 105 s.
const SUBMIT_TIMEOUT_MS: i64 = 130_000;
const MAX_OUTPUT_BYTES: usize = 512 * 1024;
pub const DESCRIPTION_CAPACITY: usize = 600;

pub const Phase = enum { closed, compose, drafting, review, submitting, submitted };

/// Sheet controls. `describe` is the text field; the rest are buttons.
pub const Control = enum { describe, cancel, draft, close, copy, submit, copy_link, open_link };

/// `verde bug-report --json` draft result (fields the sheet shows).
pub const Draft = struct {
    id: []const u8 = "",
    path: []const u8 = "",
    title: []const u8 = "",
    body: []const u8 = "",
    repository: []const u8 = "",
    triage: []const u8 = "",
    triage_note: []const u8 = "",
    provider: []const u8 = "",
    model: []const u8 = "",
};

const CliError = struct { code: []const u8 = "", message: []const u8 = "" };
const DraftEnvelope = struct { ok: bool = false, result: ?Draft = null, @"error": ?CliError = null };
const SubmitResult = struct { url: []const u8 = "", already_submitted: bool = false };
const SubmitEnvelope = struct { ok: bool = false, result: ?SubmitResult = null, @"error": ?CliError = null };

const JobKind = enum { draft, submit };

const Job = struct {
    arena_state: std.heap.ArenaAllocator,
    kind: JobKind,
    argv: []const []const u8 = &.{},
    /// Results for an older generation (the sheet closed or restarted) are dropped.
    generation: u64,
    mutex: Mutex = .{},
    done: bool = false,
    stdout: []const u8 = "",
    /// Set when the child could not run or did not finish.
    failure: ?[]const u8 = null,
    thread: ?std.Thread = null,

    fn destroy(self: *Job) void {
        var arena = self.arena_state;
        std.heap.page_allocator.destroy(self);
        arena.deinit();
    }
};

pub const State = struct {
    phase: Phase = .closed,
    focus: Control = .describe,
    /// The focus ring shows only after keyboard input.
    keyboard_focus: bool = false,
    description_storage: [DESCRIPTION_CAPACITY + 1]u8 = @as([DESCRIPTION_CAPACITY + 1]u8, @splat(0)),
    description_cursor: usize = 0,
    draft: ?std.json.Parsed(DraftEnvelope) = null,
    url_buf: [256]u8 = undefined,
    url_len: usize = 0,
    /// The issue existed before this submit (a retry found it).
    already_submitted: bool = false,
    error_buf: [480]u8 = undefined,
    error_len: usize = 0,
    /// Draft body scroll offset in pixels.
    scroll_y: f32 = 0.0,
    generation: u64 = 0,
    jobs: std.ArrayList(*Job) = .empty,

    pub fn open(self: *const State) bool {
        return self.phase != .closed;
    }

    /// A child is running and its result will change the sheet.
    pub fn busy(self: *const State) bool {
        return self.phase == .drafting or self.phase == .submitting;
    }

    pub fn description(self: *const State) []const u8 {
        return std.mem.sliceTo(self.description_storage[0..], 0);
    }

    pub fn descriptionBuffer(self: *State) [:0]u8 {
        return self.description_storage[0 .. self.description_storage.len - 1 :0];
    }

    pub fn draftValue(self: *const State) ?Draft {
        const parsed = self.draft orelse return null;
        return parsed.value.result;
    }

    pub fn url(self: *const State) []const u8 {
        return self.url_buf[0..self.url_len];
    }

    pub fn errorText(self: *const State) ?[]const u8 {
        return if (self.error_len == 0) null else self.error_buf[0..self.error_len];
    }

    fn setError(self: *State, text: []const u8) void {
        self.error_len = copyBounded(&self.error_buf, text);
    }

    fn clearDraft(self: *State) void {
        if (self.draft) |*parsed| parsed.deinit();
        self.draft = null;
    }

    /// Unfinished workers are detached, not joined: quitting must not wait
    /// on a provider turn. They own page-allocated memory and never touch
    /// the app state.
    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.clearDraft();
        for (self.jobs.items) |job| {
            job.mutex.lock();
            const done = job.done;
            job.mutex.unlock();
            if (job.thread) |thread| {
                if (done) thread.join() else thread.detach();
            }
            if (done) job.destroy();
        }
        self.jobs.deinit(allocator);
        self.* = .{};
    }
};

fn copyBounded(buffer: []u8, text: []const u8) usize {
    var len = @min(buffer.len, text.len);
    while (len > 0 and len < text.len and (text[len] & 0xC0) == 0x80) len -= 1;
    @memcpy(buffer[0..len], text[0..len]);
    return len;
}

// ---------------------------------------------------------------------------
// Actions (UI thread; `self` is the AppState)

/// Opens the sheet on its description step, or leaves an open sheet alone.
pub fn openBugReport(self: anytype) void {
    const controller = &self.bug_report;
    if (controller.open()) return;
    controller.generation +%= 1;
    controller.clearDraft();
    controller.phase = .compose;
    controller.focus = .describe;
    controller.keyboard_focus = false;
    controller.url_len = 0;
    controller.error_len = 0;
    controller.scroll_y = 0.0;
    controller.already_submitted = false;
    controller.description_cursor = controller.description().len;
    self.palette_modal_text_focus = .bug_report_description;
    self.modal_text_selection_anchor = null;
    self.markDirty();
}

/// Closes the sheet. While drafting this only stops waiting: the command
/// still saves its draft (`verde bug-report list`). A submission in flight
/// keeps the sheet open so its result is never lost.
pub fn closeBugReport(self: anytype) void {
    const controller = &self.bug_report;
    if (!controller.open() or controller.phase == .submitting) return;
    const sent = controller.phase == .submitted;
    controller.generation +%= 1;
    controller.clearDraft();
    controller.phase = .closed;
    controller.error_len = 0;
    controller.url_len = 0;
    controller.scroll_y = 0.0;
    // A sent report's description is spent; an unsent one is kept for a retry.
    if (sent) {
        controller.description_storage[0] = 0;
        controller.description_cursor = 0;
    }
    if (self.palette_modal_text_focus == .bug_report_description) self.palette_modal_text_focus = .none;
    self.markDirty();
}

pub fn bugReportStartDraft(self: anytype) void {
    const controller = &self.bug_report;
    if (controller.phase != .compose) return;
    const job = createJob(.draft, controller.generation) catch return failStart(self, "Could not start the bug report command.");
    const arena = job.arena_state.allocator();
    job.argv = draftArgv(arena, controller.description()) catch return failJob(self, job, "Could not start the bug report command.");
    controller.error_len = 0;
    controller.phase = .drafting;
    controller.focus = .cancel;
    if (self.palette_modal_text_focus == .bug_report_description) self.palette_modal_text_focus = .none;
    spawnJob(self, job);
    self.markDirty();
}

/// The explicit, user-initiated submission of the reviewed draft.
pub fn bugReportSubmit(self: anytype) void {
    const controller = &self.bug_report;
    if (controller.phase != .review) return;
    const draft = controller.draftValue() orelse return;
    const job = createJob(.submit, controller.generation) catch return failStart(self, "Could not start the submission.");
    job.argv = submitArgv(job.arena_state.allocator(), draft.id) catch return failJob(self, job, "Could not start the submission.");
    controller.error_len = 0;
    controller.phase = .submitting;
    spawnJob(self, job);
    self.markDirty();
}

pub fn bugReportCopyDraft(self: anytype) void {
    const draft = self.bug_report.draftValue() orelse return;
    const text = std.fmt.allocPrint(self.allocator, "{s}\n\n{s}", .{ draft.title, draft.body }) catch return;
    defer self.allocator.free(text);
    self.setSidebarNotice(if (self.setClipboardText(text)) "Copied the bug report draft." else "Failed to copy the draft.");
    self.markDirty();
}

pub fn bugReportCopyLink(self: anytype) void {
    const controller = &self.bug_report;
    if (controller.url_len == 0) return;
    self.setSidebarNotice(if (self.setClipboardText(controller.url())) "Copied the issue link." else "Failed to copy the link.");
    self.markDirty();
}

pub fn bugReportOpenLink(self: anytype) void {
    const controller = &self.bug_report;
    if (controller.url_len == 0) return;
    self.openWebLinkWithTarget(controller.url(), .system_browser);
}

fn draftArgv(arena: std.mem.Allocator, description: []const u8) ![]const []const u8 {
    const launcher = try update_installer.launcherPathAlloc(arena);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ launcher, "bug-report", "draft", "--json" });
    const trimmed = std.mem.trim(u8, description, " \t\r\n");
    if (trimmed.len != 0) try argv.appendSlice(arena, &.{ "--describe", try arena.dupe(u8, trimmed) });
    return argv.items;
}

fn submitArgv(arena: std.mem.Allocator, id: []const u8) ![]const []const u8 {
    const launcher = try update_installer.launcherPathAlloc(arena);
    return arena.dupe([]const u8, &.{ launcher, "bug-report", "submit", try arena.dupe(u8, id), "--yes", "--json" });
}

// ---------------------------------------------------------------------------
// Jobs

fn createJob(kind: JobKind, generation: u64) !*Job {
    const job = try std.heap.page_allocator.create(Job);
    job.* = .{ .arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator), .kind = kind, .generation = generation };
    return job;
}

fn failStart(self: anytype, message: []const u8) void {
    self.bug_report.setError(message);
    self.markDirty();
}

fn failJob(self: anytype, job: *Job, message: []const u8) void {
    job.destroy();
    failStart(self, message);
}

fn spawnJob(self: anytype, job: *Job) void {
    const controller = &self.bug_report;
    const previous: Phase = if (job.kind == .draft) .compose else .review;
    controller.jobs.append(self.allocator, job) catch {
        controller.phase = previous;
        return failJob(self, job, "Could not start the bug report command.");
    };
    job.thread = std.Thread.spawn(.{}, jobWorker, .{job}) catch {
        _ = controller.jobs.pop();
        controller.phase = previous;
        return failJob(self, job, "Could not start the bug report command.");
    };
}

fn processEnviron() std.process.Environ {
    if (builtin.os.tag == .windows) return .{ .block = .global };
    return .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
}

fn jobWorker(job: *Job) void {
    const arena = job.arena_state.allocator();
    var stdout: []const u8 = "";
    var failure: ?[]const u8 = null;
    runChild(arena, job.argv, if (job.kind == .draft) DRAFT_TIMEOUT_MS else SUBMIT_TIMEOUT_MS, &stdout) catch |err| {
        failure = switch (err) {
            error.Timeout => "The bug report command did not finish in time.",
            error.FileNotFound => "The `verde` command was not found next to the app.",
            else => "The bug report command could not run.",
        };
        log.warn("bug report command failed kind={s} err={s}", .{ @tagName(job.kind), @errorName(err) });
    };
    job.mutex.lock();
    job.stdout = stdout;
    job.failure = failure;
    job.done = true;
    job.mutex.unlock();
    loop_wakeup.notify();
}

fn runChild(arena: std.mem.Allocator, argv: []const []const u8, timeout_ms: i64, stdout: *[]const u8) !void {
    try process_env.spawnPreflight(argv[0], null);
    // A GUI launch may lack the shell PATH that holds `gh` and the providers.
    var env_map = try process_env.buildAugmentedEnvMap(arena);
    defer env_map.deinit();
    var threaded = std.Io.Threaded.init(arena, .{ .environ = processEnviron() });
    defer threaded.deinit();
    const io = threaded.io();
    const duration: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } };
    const result = try std.process.run(arena, io, .{
        .argv = argv,
        .environ_map = &env_map,
        .stdout_limit = .limited(MAX_OUTPUT_BYTES),
        .stderr_limit = .limited(MAX_OUTPUT_BYTES),
        .timeout = duration.toDeadline(io),
    });
    // The command reports failures as JSON on stdout with a non-zero exit.
    stdout.* = result.stdout;
}

/// UI thread: apply finished commands.
pub fn pollBugReport(self: anytype) void {
    const controller = &self.bug_report;
    var index: usize = 0;
    while (index < controller.jobs.items.len) {
        const job = controller.jobs.items[index];
        job.mutex.lock();
        const done = job.done;
        job.mutex.unlock();
        if (!done) {
            index += 1;
            continue;
        }
        _ = controller.jobs.orderedRemove(index);
        if (job.thread) |thread| thread.join();
        job.thread = null;
        defer job.destroy();
        if (job.generation != controller.generation) continue;
        switch (job.kind) {
            .draft => applyDraft(controller, self.allocator, job),
            .submit => applySubmit(controller, self.allocator, job),
        }
        self.markDirty();
    }
}

fn applyDraft(controller: *State, allocator: std.mem.Allocator, job: *const Job) void {
    if (controller.phase != .drafting) return;
    controller.phase = .compose;
    controller.focus = .draft;
    if (job.failure) |message| return controller.setError(message);
    const parsed = std.json.parseFromSlice(DraftEnvelope, allocator, std.mem.trim(u8, job.stdout, " \t\r\n"), .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return controller.setError("The bug report command returned an unreadable answer.");
    if (!parsed.value.ok or parsed.value.result == null) {
        var owned = parsed;
        defer owned.deinit();
        return controller.setError(if (parsed.value.@"error") |failure| failure.message else "The bug report command failed.");
    }
    controller.clearDraft();
    controller.draft = parsed;
    controller.phase = .review;
    controller.focus = .submit;
    controller.scroll_y = 0.0;
}

fn applySubmit(controller: *State, allocator: std.mem.Allocator, job: *const Job) void {
    if (controller.phase != .submitting) return;
    // Every failure returns to review: the draft is still on disk and Submit
    // can be pressed again without creating a second issue.
    controller.phase = .review;
    if (job.failure) |message| return controller.setError(message);
    var parsed = std.json.parseFromSlice(SubmitEnvelope, allocator, std.mem.trim(u8, job.stdout, " \t\r\n"), .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return controller.setError("The submission returned an unreadable answer. The draft is saved; submitting again checks GitHub first.");
    defer parsed.deinit();
    const result = parsed.value.result orelse {
        return controller.setError(if (parsed.value.@"error") |failure| failure.message else "The submission failed. The draft is saved.");
    };
    if (!parsed.value.ok or result.url.len == 0 or result.url.len > controller.url_buf.len) {
        return controller.setError(if (parsed.value.@"error") |failure| failure.message else "The submission failed. The draft is saved.");
    }
    controller.url_len = copyBounded(&controller.url_buf, result.url);
    controller.already_submitted = result.already_submitted;
    controller.phase = .submitted;
    controller.focus = .open_link;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn testJob(kind: JobKind, stdout: []const u8, failure: ?[]const u8) Job {
    return .{ .arena_state = std.heap.ArenaAllocator.init(testing.allocator), .kind = kind, .generation = 0, .stdout = stdout, .failure = failure, .done = true };
}

test "bug report sheet shows the CLI draft for review and keeps failures on the description step" {
    var controller: State = .{ .phase = .drafting };
    defer controller.clearDraft();
    var failed = testJob(.draft, "", "The bug report command did not finish in time.");
    applyDraft(&controller, testing.allocator, &failed);
    try testing.expectEqual(Phase.compose, controller.phase);
    try testing.expectEqualStrings("The bug report command did not finish in time.", controller.errorText().?);

    controller.phase = .drafting;
    var refused = testJob(.draft, "{\"ok\":false,\"error\":{\"code\":\"store_unavailable\",\"message\":\"The bug report folder could not be written.\"}}\n", null);
    applyDraft(&controller, testing.allocator, &refused);
    try testing.expectEqual(Phase.compose, controller.phase);
    try testing.expectEqualStrings("The bug report folder could not be written.", controller.errorText().?);

    controller.phase = .drafting;
    controller.error_len = 0;
    var drafted = testJob(.draft, "{\"ok\":true,\"result\":{\"id\":\"br-1-aa\",\"path\":\"/p/br-1-aa.json\",\"title\":\"T\",\"body\":\"B\",\"triage\":\"unavailable\",\"triage_note\":\"no provider.\",\"submission\":{\"state\":\"none\"}}}\n", null);
    applyDraft(&controller, testing.allocator, &drafted);
    try testing.expectEqual(Phase.review, controller.phase);
    try testing.expectEqualStrings("br-1-aa", controller.draftValue().?.id);
    try testing.expectEqualStrings("unavailable", controller.draftValue().?.triage);
    try testing.expectEqual(Control.submit, controller.focus);
}

test "bug report sheet returns to review on a failed submit and records the issue URL on success" {
    var controller: State = .{ .phase = .submitting };
    var offline = testJob(.submit, "{\"ok\":false,\"error\":{\"code\":\"offline\",\"message\":\"Couldn't reach GitHub.\"},\"draft\":{\"id\":\"br-1-aa\",\"path\":\"/p\"}}\n", null);
    applySubmit(&controller, testing.allocator, &offline);
    try testing.expectEqual(Phase.review, controller.phase);
    try testing.expectEqualStrings("Couldn't reach GitHub.", controller.errorText().?);

    controller.phase = .submitting;
    controller.error_len = 0;
    var created = testJob(.submit, "{\"ok\":true,\"result\":{\"id\":\"br-1-aa\",\"url\":\"https://github.com/JonathanRiche/verde/issues/41\",\"already_submitted\":true}}\n", null);
    applySubmit(&controller, testing.allocator, &created);
    try testing.expectEqual(Phase.submitted, controller.phase);
    try testing.expectEqualStrings("https://github.com/JonathanRiche/verde/issues/41", controller.url());
    try testing.expect(controller.already_submitted);
}

test "bug report sheet runs the shared CLI and only submits with explicit confirmation flags" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const draft = try draftArgv(arena, "  it froze \n");
    try testing.expect(std.mem.endsWith(u8, draft[0], if (builtin.os.tag == .windows) "verde.exe" else "verde"));
    try testing.expectEqualStrings("bug-report", draft[1]);
    try testing.expectEqualStrings("draft", draft[2]);
    try testing.expectEqualStrings("it froze", draft[5]);
    for (draft) |arg| try testing.expect(!std.mem.eql(u8, arg, "--submit") and !std.mem.eql(u8, arg, "--yes"));
    try testing.expectEqual(@as(usize, 4), (try draftArgv(arena, " ")).len);
    const submit = try submitArgv(arena, "br-1-aa");
    try testing.expectEqualStrings("submit", submit[2]);
    try testing.expectEqualStrings("br-1-aa", submit[3]);
    try testing.expectEqualStrings("--yes", submit[4]);
}

test "bug report sheet drafts, reviews and submits through a fake backend process" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    // Stands in for the `verde` launcher: answers the two commands the sheet
    // runs, records each call, and refuses a submit without `--yes`.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "verde", .data = "#!/bin/sh\n" ++
        "dir=$(dirname \"$0\")\necho \"$*\" >> \"$dir/calls\"\n" ++
        "case \"$1 $2\" in\n" ++
        "  'bug-report draft') echo '{\"ok\":true,\"result\":{\"id\":\"br-9-ff\",\"path\":\"/p/br-9-ff.json\",\"title\":\"Sidebar froze\",\"body\":\"### Summary\",\"triage\":\"ok\",\"provider\":\"fixture\",\"submission\":{\"state\":\"none\"}}}' ;;\n" ++
        "  'bug-report submit') [ \"$4\" = --yes ] || exit 2\n" ++
        "    if [ -f \"$dir/offline\" ]; then echo '{\"ok\":false,\"error\":{\"code\":\"offline\",\"message\":\"Offline. The draft is saved.\"}}'; exit 1; fi\n" ++
        "    echo '{\"ok\":true,\"result\":{\"id\":\"'\"$3\"'\",\"url\":\"https://github.com/JonathanRiche/verde/issues/4242\",\"already_submitted\":false}}' ;;\n" ++
        "  *) exit 64 ;;\nesac\n" });
    const script = try std.fs.path.joinZ(arena, &.{ root, "verde" });
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(script.ptr, 0o755));

    var controller: State = .{ .phase = .drafting };
    defer controller.clearDraft();

    // Draft: the sheet's own flags, with the fake launcher in place of argv[0].
    const draft_argv = try arena.dupe([]const u8, try draftArgv(arena, "Sidebar froze"));
    draft_argv[0] = script;
    var draft_job = testJob(.draft, "", null);
    try runChild(arena, draft_argv, 10_000, &draft_job.stdout);
    applyDraft(&controller, testing.allocator, &draft_job);
    try testing.expectEqual(Phase.review, controller.phase);
    try testing.expectEqualStrings("br-9-ff", controller.draftValue().?.id);
    try testing.expectEqualStrings("### Summary", controller.draftValue().?.body);

    // Submit while offline: back to review with the reason, the draft kept.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "offline", .data = "" });
    const submit_argv = try arena.dupe([]const u8, try submitArgv(arena, controller.draftValue().?.id));
    submit_argv[0] = script;
    controller.phase = .submitting;
    var offline_job = testJob(.submit, "", null);
    try runChild(arena, submit_argv, 10_000, &offline_job.stdout);
    applySubmit(&controller, testing.allocator, &offline_job);
    try testing.expectEqual(Phase.review, controller.phase);
    try testing.expectEqualStrings("Offline. The draft is saved.", controller.errorText().?);
    try testing.expectEqualStrings("br-9-ff", controller.draftValue().?.id);

    // Submit again: the issue URL is shown.
    try tmp.dir.deleteFile(testing.io, "offline");
    controller.phase = .submitting;
    controller.error_len = 0;
    var submit_job = testJob(.submit, "", null);
    try runChild(arena, submit_argv, 10_000, &submit_job.stdout);
    applySubmit(&controller, testing.allocator, &submit_job);
    try testing.expectEqual(Phase.submitted, controller.phase);
    try testing.expectEqualStrings("https://github.com/JonathanRiche/verde/issues/4242", controller.url());

    const calls = try tmp.dir.readFileAlloc(testing.io, "calls", arena, .limited(4096));
    try testing.expectEqualStrings(
        "bug-report draft --json --describe Sidebar froze\n" ++
            "bug-report submit br-9-ff --yes --json\n" ++
            "bug-report submit br-9-ff --yes --json\n",
        calls,
    );
}
