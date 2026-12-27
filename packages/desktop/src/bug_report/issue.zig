//! The default GitHub issue for a Verde bug report.
//!
//! One template for every entry point (CLI and desktop): summary, expected
//! and actual behavior, reproduction, evidence split into observations,
//! hypotheses and missing evidence, a short redacted log excerpt, and build
//! information. The log paths and the advice to check `last-crash.log` match
//! the troubleshooting guide. All inputs are already redacted; this module
//! only lays them out and keeps provider and user text from breaking the
//! markdown. Pure (std only).

const std = @import("std");

const brief = @import("brief.zig");
const evidence = @import("evidence.zig");
const redact = @import("redact.zig");

/// Bump when the issue layout changes.
pub const TEMPLATE_VERSION: u32 = 1;
/// GitHub rejects bodies over 65536 characters; stay well under.
pub const MAX_BODY_BYTES: usize = 48 * 1024;
/// Log lines shown in the issue; the provider may have seen more.
pub const MAX_ISSUE_LOG_LINES: usize = 20;
const NOT_PROVIDED = "_Not provided._";

/// Hidden marker tying an issue to its draft, used to find an issue whose
/// creation succeeded but was never confirmed.
pub fn markerAlloc(arena: std.mem.Allocator, id: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "<!-- verde-bug-report:{s} -->", .{id});
}

pub const Input = struct {
    id: []const u8,
    /// Redacted; empty when none was given.
    description: []const u8 = "",
    /// Redacted provider triage, or null when it did not run.
    triage: ?brief.Triage = null,
    /// Why there is no triage; shown in the issue.
    triage_note: []const u8 = "",
    provider: []const u8 = "",
    model: []const u8 = "",
    environment: evidence.Environment,
    diagnostics: evidence.Diagnostics,
};

/// The issue title: the triage's, else the description's first line, else
/// the newest problem line, else a generic one.
pub fn titleAlloc(arena: std.mem.Allocator, input: Input) error{OutOfMemory}![]const u8 {
    if (input.triage) |triage| if (triage.title.len != 0) return plainLine(arena, triage.title, brief.MAX_TITLE_BYTES);
    if (input.description.len != 0) return plainLine(arena, std.mem.sliceTo(input.description, '\n'), brief.MAX_TITLE_BYTES);
    const lines = input.diagnostics.excerpt.lines;
    if (lines.len != 0 and !input.diagnostics.excerpt.context_only) {
        const line = try plainLine(arena, lines[lines.len - 1].text, 90);
        return std.fmt.allocPrint(arena, "Bug report: {s}", .{line});
    }
    return "Bug report from verde bug-report";
}

fn plainLine(arena: std.mem.Allocator, text: []const u8, max_bytes: usize) error{OutOfMemory}![]const u8 {
    const line = try brief.oneLine(arena, text, max_bytes);
    return redact.neutralizeMarkdownAlloc(arena, line);
}

pub fn bodyAlloc(arena: std.mem.Allocator, input: Input) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const triage: brief.Triage = input.triage orelse .{};

    try out.appendSlice(arena, "### Summary\n\n");
    if (triage.summary.len != 0) {
        try appendProse(arena, &out, triage.summary);
    } else if (input.description.len != 0) {
        try appendProse(arena, &out, input.description);
    } else try out.appendSlice(arena, NOT_PROVIDED ++ "\n");
    if (triage.summary.len != 0 and input.description.len != 0) {
        try out.appendSlice(arena, "\n**Reporter's description**\n\n");
        try appendQuote(arena, &out, input.description);
    }

    try out.appendSlice(arena, "\n### Expected behavior\n\n");
    if (triage.expected.len != 0) try appendProse(arena, &out, triage.expected) else try out.appendSlice(arena, NOT_PROVIDED ++ "\n");

    try out.appendSlice(arena, "\n### Actual behavior\n\n");
    if (triage.actual.len != 0) try appendProse(arena, &out, triage.actual) else try out.appendSlice(arena, NOT_PROVIDED ++ "\n");

    try out.appendSlice(arena, "\n### Steps to reproduce\n\n");
    if (triage.reproduction.len != 0) {
        for (triage.reproduction, 1..) |step, number| {
            const safe = try redact.neutralizeMarkdownAlloc(arena, step);
            try out.print(arena, "{d}. {s}\n", .{ number, safe });
        }
    } else try out.appendSlice(arena, "_Not known. The diagnostics below do not establish a reproduction._\n");

    try out.appendSlice(arena, "\n### Evidence\n\n");
    try out.appendSlice(arena, "**Observations** (present in the diagnostics)\n\n");
    try appendList(arena, &out, triage.observations, "_None recorded._");
    try out.appendSlice(arena, "\n**Hypotheses** (unverified)\n\n");
    try appendList(arena, &out, triage.hypotheses, "_None._");
    try out.appendSlice(arena, "\n**Missing evidence**\n\n");
    try appendList(arena, &out, triage.missing_evidence, if (input.triage == null) "- Steps to reproduce, and what was expected instead." else "_None listed._");

    try out.appendSlice(arena, "\n**Diagnostics**\n\n");
    try out.appendSlice(arena, try findingsAlloc(arena, input.diagnostics));
    const excerpt = input.diagnostics.excerpt;
    if (excerpt.lines.len != 0) {
        const shown: evidence.Excerpt = .{ .lines = excerpt.lines[excerpt.lines.len - @min(excerpt.lines.len, MAX_ISSUE_LOG_LINES) ..] };
        const rendered = try evidence.renderExcerptAlloc(arena, shown, input.diagnostics.window.now_ms);
        try out.print(arena, "\n<details><summary>Log excerpt ({d} of {d} lines, redacted)</summary>\n\n```text\n", .{ shown.lines.len, excerpt.window_lines });
        try out.appendSlice(arena, try redact.neutralizeMarkdownAlloc(arena, rendered));
        try out.appendSlice(arena, "```\n\nAges are relative to the report time; `~` marks an undated line written at that age or later.\n\n</details>\n");
    }

    try out.appendSlice(arena, "\n### Build and environment\n\n");
    try out.appendSlice(arena, try environmentAlloc(arena, input.environment));

    try out.appendSlice(arena, "\n---\n");
    try out.print(arena, "Drafted by `verde bug-report` (template v{d}, brief `{s}`). ", .{ TEMPLATE_VERSION, brief.BRIEF_VERSION });
    if (input.triage != null) {
        try out.print(arena, "Triage by {s}{s}{s}. ", .{
            if (input.provider.len != 0) input.provider else "the configured provider",
            if (input.model.len != 0) " / " else "",
            input.model,
        });
    } else {
        try out.print(arena, "No model triage: {s} ", .{if (input.triage_note.len != 0) input.triage_note else "not requested."});
    }
    try out.appendSlice(arena, "Logs were redacted on the reporter's machine; raw logs are not attached.\n\n");
    try out.appendSlice(arena, try markerAlloc(arena, input.id));
    try out.append(arena, '\n');
    return brief.utf8Prefix(out.items, MAX_BODY_BYTES);
}

fn appendProse(arena: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    try out.appendSlice(arena, try redact.neutralizeMarkdownAlloc(arena, std.mem.trim(u8, text, " \t\r\n")));
    try out.append(arena, '\n');
}

fn appendQuote(arena: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    const safe = try redact.neutralizeMarkdownAlloc(arena, std.mem.trim(u8, text, " \t\r\n"));
    var lines = std.mem.splitScalar(u8, safe, '\n');
    while (lines.next()) |line| try out.print(arena, "> {s}\n", .{line});
}

fn appendList(arena: std.mem.Allocator, out: *std.ArrayList(u8), items: []const []const u8, empty: []const u8) error{OutOfMemory}!void {
    if (items.len == 0) {
        try out.appendSlice(arena, empty);
        try out.append(arena, '\n');
        return;
    }
    for (items) |item| try out.print(arena, "- {s}\n", .{try redact.neutralizeMarkdownAlloc(arena, item)});
}

/// What the collection found, as short bullet lines. Shared by the issue
/// and the provider prompt so both describe the same facts.
pub fn findingsAlloc(arena: std.mem.Allocator, diagnostics: evidence.Diagnostics) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const minutes = @divTrunc(diagnostics.window.window_ms, std.time.ms_per_min);
    const excerpt = diagnostics.excerpt;
    if (!diagnostics.log_present) {
        try out.appendSlice(arena, "- `logs/verde.stderr.log` was not found, so there are no log lines. The app may never have started on this machine.\n");
    } else if (excerpt.window_lines == 0) {
        try out.print(arena, "- `logs/verde.stderr.log` has no lines from the last {d} minutes.\n", .{minutes});
    } else {
        try out.print(arena, "- `logs/verde.stderr.log`: {d} line{s} in the last {d} minutes, {d} looking like errors, warnings or restarts.\n", .{
            excerpt.window_lines, if (excerpt.window_lines == 1) "" else "s", minutes, excerpt.signal_lines,
        });
        if (excerpt.undated) try out.appendSlice(arena, "- None of those lines carries a timestamp; they follow the last older stamp and may predate the window.\n");
        if (excerpt.context_only) try out.appendSlice(arena, "- Nothing in the window looked like a problem; the excerpt is the most recent context.\n");
        if (excerpt.session_starts != 0) try out.print(arena, "- The app started {d} time{s} in the window.\n", .{ excerpt.session_starts, if (excerpt.session_starts == 1) "" else "s" });
        if (excerpt.truncated_head) try out.appendSlice(arena, "- Only the end of the log was read; earlier lines of the window may be missing.\n");
    }
    if (diagnostics.crash) |crash| {
        var age_buf: [24]u8 = undefined;
        const age = evidence.formatAge(&age_buf, diagnostics.window.now_ms - crash.stamp_ms);
        if (crash.in_window) {
            try out.print(arena, "- `logs/last-crash.log` records a crash in the window ({s}): `{s}`\n", .{ age, try inlineCode(arena, crash.summary) });
        } else {
            try out.print(arena, "- `logs/last-crash.log` is older than the window ({s}) and was left out.\n", .{age});
        }
    } else try out.appendSlice(arena, "- No crash marker (`logs/last-crash.log`).\n");
    return out.items;
}

fn inlineCode(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.replaceOwned(u8, arena, text, "`", "'");
}

/// Build and environment facts as bullet lines.
pub fn environmentAlloc(arena: std.mem.Allocator, environment: evidence.Environment) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "- Verde: {s} ({s})\n", .{ environment.build.version, environment.build_mode });
    try out.print(arena, "- OS: {s} {s}", .{ environment.os, environment.arch });
    if (environment.os_release.len != 0) try out.print(arena, ", {s}", .{environment.os_release});
    if (environment.kernel.len != 0) try out.print(arena, ", kernel {s}", .{environment.kernel});
    try out.append(arena, '\n');
    if (environment.session_type.len != 0 or environment.desktop.len != 0) {
        try out.print(arena, "- Session: {s}{s}{s}\n", .{
            if (environment.session_type.len != 0) environment.session_type else "unknown",
            if (environment.desktop.len != 0) ", " else "",
            environment.desktop,
        });
    }
    if (environment.build.browser_backend.len != 0 or environment.build.terminal_backend.len != 0) {
        try out.print(arena, "- Backends: browser {s}, terminal {s}\n", .{
            if (environment.build.browser_backend.len != 0) environment.build.browser_backend else "unknown",
            if (environment.build.terminal_backend.len != 0) environment.build.terminal_backend else "unknown",
        });
    }
    switch (environment.daemon) {
        .unknown => try out.appendSlice(arena, "- Background service: not checked\n"),
        .not_running => try out.appendSlice(arena, "- Background service: not running\n"),
        .running => |daemon| try out.print(arena, "- Background service: release {s}, protocol {d}\n", .{ daemon.release, daemon.protocol }),
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

const TEST_NOW: i64 = 1_796_663_000_000;

fn testInput(triage: ?brief.Triage) Input {
    const lines = &[_]evidence.Line{
        .{ .text = "error(provider): bridge exited ``` @octocat", .stamp_ms = TEST_NOW - 60_000, .inherited = true },
    };
    return .{
        .id = "br-1",
        .description = "Chat froze after I pasted @someone's snippet",
        .triage = triage,
        .triage_note = "no provider is signed in.",
        .provider = "claude",
        .model = "opus",
        .environment = .{ .build = .{ .version = "1.2.3", .browser_backend = "native_webview", .terminal_backend = "ghostty" }, .os_release = "Arch Linux", .daemon = .not_running },
        .diagnostics = .{
            .window = .{ .now_ms = TEST_NOW },
            .log_present = true,
            .excerpt = .{ .lines = lines, .window_lines = 12, .signal_lines = 1, .undated = true },
            .crash = .{ .stamp_ms = TEST_NOW - 5_000, .in_window = true, .summary = "[1] pid=1 panic: `oops`" },
        },
    };
}

test "bug report issue has every default section and keeps provider text inert" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input = testInput(.{
        .title = "Chat pane freezes after paste",
        .summary = "The chat pane stopped responding. cc @maintainer",
        .expected = "The paste appears.",
        .actual = "The pane froze.",
        .observations = &.{"[~-1m] the provider bridge exited"},
        .hypotheses = &.{"The bridge crashed on large input (low; confirm with a repro)"},
        .missing_evidence = &.{"Size of the pasted text"},
        .reproduction = &.{ "Open a chat", "Paste a large snippet" },
    });
    try testing.expectEqualStrings("Chat pane freezes after paste", try titleAlloc(arena, input));
    const body = try bodyAlloc(arena, input);
    var cursor: usize = 0;
    for ([_][]const u8{
        "### Summary",              "**Reporter's description**",      "### Expected behavior",  "The paste appears.",
        "### Actual behavior",      "The pane froze.",                 "### Steps to reproduce", "1. Open a chat",
        "2. Paste a large snippet", "### Evidence",                    "**Observations**",       "**Hypotheses** (unverified)",
        "**Missing evidence**",     "**Diagnostics**",                 "```text",                "### Build and environment",
        "- Verde: 1.2.3",           "Background service: not running", "template v1",            BRIEF_VERSION_TEXT,
        "Triage by claude / opus",  "<!-- verde-bug-report:br-1 -->",
    }) |needle| {
        const at = std.mem.indexOfPos(u8, body, cursor, needle) orelse {
            std.debug.print("missing or out of order: {s}\n", .{needle});
            return error.TestExpectedSection;
        };
        cursor = at + needle.len;
    }
    // Mentions never notify anyone and a log line cannot close the fence.
    try testing.expect(std.mem.indexOf(u8, body, "@maintainer") == null);
    try testing.expect(std.mem.indexOf(u8, body, "(at)maintainer") != null);
    try testing.expect(std.mem.indexOf(u8, body, "@someone") == null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, body, "```"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "<!--"));
}

const BRIEF_VERSION_TEXT = brief.BRIEF_VERSION;

test "bug report issue without triage says so and falls back for the title" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var input = testInput(null);
    const body = try bodyAlloc(arena, input);
    try testing.expect(std.mem.indexOf(u8, body, "No model triage: no provider is signed in.") != null);
    try testing.expect(std.mem.indexOf(u8, body, "### Expected behavior\n\n_Not provided._") != null);
    try testing.expect(std.mem.indexOf(u8, body, "_Not known.") != null);
    try testing.expectEqualStrings("Chat froze after I pasted (at)someone's snippet", try titleAlloc(arena, input));
    input.description = "";
    try testing.expect(std.mem.startsWith(u8, try titleAlloc(arena, input), "Bug report: error(provider): bridge exited"));
    input.diagnostics.excerpt = .{};
    try testing.expectEqualStrings("Bug report from verde bug-report", try titleAlloc(arena, input));
    input.diagnostics.log_present = false;
    try testing.expect(std.mem.indexOf(u8, try findingsAlloc(arena, input.diagnostics), "was not found") != null);
}

test {
    _ = @import("../app/config.zig");
    _ = @import("../app/notifier.zig");
    _ = @import("../cli/completion.zig");
    _ = @import("../cli/workspace_process_poll.zig");
}
