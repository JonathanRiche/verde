//! Bounded diagnostics for a bug report: the recent window of Verde's own
//! logs, the last crash marker, and build/environment facts.
//!
//! Verde's stderr log is mostly undated: only session headers, GUI
//! `[diagnostic <ms> ...]` lines and panic markers carry a unix-ms stamp, and
//! every other line is known only to follow the stamp before it. The window
//! therefore starts at the last stamp older than the window (the header
//! itself is dropped): undated lines after it may fall inside the window, so
//! they are kept, marked as inheriting that older stamp, and the cap keeps
//! the newest. Nothing here returns raw log
//! text: every kept line is redacted, and only a capped number of lines
//! survive.

const std = @import("std");
const builtin = @import("builtin");

const redact = @import("redact.zig");

/// Bytes read from the end of the log; older content is never opened.
pub const LOG_TAIL_BYTES: usize = 2 * 1024 * 1024;
pub const DEFAULT_WINDOW_MS: i64 = 30 * std.time.ms_per_min;
pub const MAX_WINDOW_MS: i64 = 24 * std.time.ms_per_hour;
pub const DEFAULT_MAX_LINES: usize = 40;
const CONTEXT_LINES_WHEN_QUIET: usize = 12;
const MAX_CRASH_BYTES: usize = 16 * 1024;

pub const STDERR_LOG_NAME = "verde.stderr.log";
pub const CRASH_LOG_NAME = "last-crash.log";

pub const Window = struct {
    now_ms: i64,
    window_ms: i64 = DEFAULT_WINDOW_MS,

    pub fn startMs(self: Window) i64 {
        return self.now_ms - self.window_ms;
    }
};

pub const Line = struct {
    /// Redacted text.
    text: []const u8,
    /// Stamp this line carries or inherits; null when nothing dated precedes it.
    stamp_ms: ?i64 = null,
    /// The stamp is inherited: the line was written at or after it.
    inherited: bool = false,
    /// Identical lines folded into this one.
    repeats: usize = 1,
};

pub const Excerpt = struct {
    lines: []const Line = &.{},
    /// Lines the window covered before filtering.
    window_lines: usize = 0,
    /// Lines that looked like errors, warnings or lifecycle markers.
    signal_lines: usize = 0,
    /// Session headers inside the window (app or daemon restarts).
    session_starts: usize = 0,
    /// No stamp inside the window: the kept lines follow the last older stamp.
    undated: bool = false,
    /// Kept lines are plain context because nothing looked like a problem.
    context_only: bool = false,
    /// The read started mid-file; earlier lines of the window may be missing.
    truncated_head: bool = false,
};

/// Unix-ms stamp a log line carries, if any.
pub fn lineStampMs(line: []const u8) ?i64 {
    if (std.mem.startsWith(u8, line, "===== verde session start")) {
        const at = std.mem.indexOf(u8, line, "unix=") orelse return null;
        return parseLeadingInt(line[at + "unix=".len ..]);
    }
    if (std.mem.startsWith(u8, line, "[diagnostic ")) return parseLeadingInt(line["[diagnostic ".len..]);
    // Panic marker: `[<ms>] pid=<pid> panic: ...`.
    if (line.len > 2 and line[0] == '[' and std.ascii.isDigit(line[1])) {
        const close = std.mem.indexOfScalar(u8, line, ']') orelse return null;
        if (!std.mem.startsWith(u8, line[close + 1 ..], " pid=")) return null;
        return parseLeadingInt(line[1..close]);
    }
    return null;
}

fn parseLeadingInt(text: []const u8) ?i64 {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    // Unix milliseconds for any plausible date have 13 digits.
    if (end < 12 or end > 14) return null;
    return std.fmt.parseInt(i64, text[0..end], 10) catch null;
}

const SIGNAL_WORDS = [_][]const u8{
    "error",   "err=",    "warn",      "panic",    "fatal",    "fail",    "timeout",       "timed out",   "crash",
    "denied",  "stall",   "refused",   "abort",    "segfault", "sigsegv", "sigabrt",       "unreachable", "unavailable",
    "invalid", "missing", "exception", "overflow", "killed",   "corrupt", "main-loop gap",
};

fn isSignal(line: []const u8) bool {
    if (std.mem.startsWith(u8, line, "===== verde session start")) return true;
    for (SIGNAL_WORDS) |word| if (redact.containsIgnoreCase(line, word)) return true;
    return false;
}

pub const SelectOptions = struct {
    max_lines: usize = DEFAULT_MAX_LINES,
    /// Modification time of the log; nothing is in the window when it is older.
    modified_ms: ?i64 = null,
    truncated_head: bool = false,
};

/// Picks the window's lines out of `log`, keeps the problem-looking ones
/// (newest win when over the cap), folds repeats and redacts each line.
pub fn selectWindow(arena: std.mem.Allocator, log: []const u8, window: Window, context: redact.Context, options: SelectOptions) error{OutOfMemory}!Excerpt {
    var excerpt: Excerpt = .{ .truncated_head = options.truncated_head };
    if (options.modified_ms) |modified| if (modified < window.startMs()) return excerpt;

    const Raw = struct { text: []const u8, stamp_ms: ?i64, inherited: bool };
    var raws: std.ArrayList(Raw) = .empty;
    var current: ?i64 = null;
    var start_index: usize = 0;
    var dated_in_window = false;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |with_cr| {
        const line = std.mem.trimEnd(u8, with_cr, "\r");
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        const own = lineStampMs(line);
        if (own) |stamp| {
            current = stamp;
            if (stamp < window.startMs()) {
                // Everything up to here is older than the window.
                start_index = raws.items.len + 1;
            } else dated_in_window = true;
        }
        try raws.append(arena, .{ .text = line, .stamp_ms = current, .inherited = own == null });
    }
    if (start_index > raws.items.len) start_index = raws.items.len;
    const in_window = raws.items[start_index..];
    excerpt.window_lines = in_window.len;
    excerpt.undated = !dated_in_window and in_window.len != 0;

    var kept: std.ArrayList(Line) = .empty;
    for (in_window) |raw| {
        if (std.mem.startsWith(u8, raw.text, "===== verde session start")) excerpt.session_starts += 1;
        if (!isSignal(raw.text)) continue;
        excerpt.signal_lines += 1;
        try appendFolded(arena, &kept, raw.text, raw.stamp_ms, raw.inherited, context);
    }
    if (kept.items.len == 0 and in_window.len != 0) {
        excerpt.context_only = true;
        const from = in_window.len - @min(in_window.len, CONTEXT_LINES_WHEN_QUIET);
        for (in_window[from..]) |raw| try appendFolded(arena, &kept, raw.text, raw.stamp_ms, raw.inherited, context);
    }
    const cap = @max(options.max_lines, 1);
    const from = kept.items.len - @min(kept.items.len, cap);
    excerpt.lines = kept.items[from..];
    return excerpt;
}

fn appendFolded(arena: std.mem.Allocator, kept: *std.ArrayList(Line), raw: []const u8, stamp_ms: ?i64, inherited: bool, context: redact.Context) error{OutOfMemory}!void {
    var text: std.ArrayList(u8) = .empty;
    try redact.appendRedactedLine(&text, arena, raw, context);
    // Fold against the recent lines, not just the previous one: two
    // alternating messages are a common log shape.
    const lookback = @min(kept.items.len, 6);
    for (kept.items[kept.items.len - lookback ..]) |*previous| {
        if (std.mem.eql(u8, previous.text, text.items)) {
            previous.repeats += 1;
            return;
        }
    }
    try kept.append(arena, .{ .text = text.items, .stamp_ms = stamp_ms, .inherited = inherited });
}

/// One line per kept log line: `[-12m] text (x3)`. The age is relative to
/// the report time and marked `~` when the line only inherits its stamp.
pub fn renderExcerptAlloc(arena: std.mem.Allocator, excerpt: Excerpt, now_ms: i64) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (excerpt.lines) |line| {
        if (line.stamp_ms) |stamp| {
            var age_buf: [24]u8 = undefined;
            try out.print(arena, "[{s}{s}] ", .{ if (line.inherited) "~" else "", formatAge(&age_buf, now_ms - stamp) });
        } else try out.appendSlice(arena, "[undated] ");
        try out.appendSlice(arena, line.text);
        if (line.repeats > 1) try out.print(arena, " (x{d})", .{line.repeats});
        try out.append(arena, '\n');
    }
    return out.items;
}

pub fn formatAge(buffer: []u8, age_ms: i64) []const u8 {
    const seconds = @divTrunc(@max(age_ms, 0), 1000);
    if (seconds < 90) return std.fmt.bufPrint(buffer, "-{d}s", .{seconds}) catch "-?";
    const minutes = @divTrunc(seconds, 60);
    if (minutes < 120) return std.fmt.bufPrint(buffer, "-{d}m", .{minutes}) catch "-?";
    const hours = @divTrunc(minutes, 60);
    if (hours < 72) return std.fmt.bufPrint(buffer, "-{d}h", .{hours}) catch "-?";
    return std.fmt.bufPrint(buffer, "-{d}d", .{@divTrunc(hours, 24)}) catch "-?";
}

/// `30m`, `2h`, `90s`, `1d` or bare minutes; clamped to MAX_WINDOW_MS.
pub fn parseWindowMs(text: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return null;
    const last = trimmed[trimmed.len - 1];
    const unit_ms: i64, const digits = switch (last) {
        's' => .{ std.time.ms_per_s, trimmed[0 .. trimmed.len - 1] },
        'm' => .{ std.time.ms_per_min, trimmed[0 .. trimmed.len - 1] },
        'h' => .{ std.time.ms_per_hour, trimmed[0 .. trimmed.len - 1] },
        'd' => .{ std.time.ms_per_day, trimmed[0 .. trimmed.len - 1] },
        else => .{ std.time.ms_per_min, trimmed },
    };
    const count = std.fmt.parseInt(i64, digits, 10) catch return null;
    if (count <= 0) return null;
    const total = std.math.mul(i64, count, unit_ms) catch return MAX_WINDOW_MS;
    return @min(total, MAX_WINDOW_MS);
}

// ---------------------------------------------------------------------------
// Collection (file I/O)

pub const Crash = struct {
    stamp_ms: i64,
    in_window: bool,
    /// Redacted first line of the marker; set only when in the window.
    summary: []const u8 = "",
};

pub const Diagnostics = struct {
    window: Window,
    log_present: bool = false,
    log_bytes: u64 = 0,
    excerpt: Excerpt = .{},
    crash: ?Crash = null,
};

/// Reads the tail of `<pref>/logs/verde.stderr.log` and the crash marker.
/// Missing files are a finding, not an error.
pub fn collect(arena: std.mem.Allocator, io: std.Io, pref_path: []const u8, window: Window, context: redact.Context, max_lines: usize) error{OutOfMemory}!Diagnostics {
    var diagnostics: Diagnostics = .{ .window = window };
    const logs_dir = try std.fs.path.join(arena, &.{ pref_path, "logs" });

    const log_path = try std.fs.path.join(arena, &.{ logs_dir, STDERR_LOG_NAME });
    if (readTail(arena, io, log_path, LOG_TAIL_BYTES)) |tail| {
        diagnostics.log_present = true;
        diagnostics.log_bytes = tail.size;
        diagnostics.excerpt = try selectWindow(arena, tail.bytes, window, context, .{
            .max_lines = max_lines,
            .modified_ms = tail.modified_ms,
            .truncated_head = tail.truncated_head,
        });
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }

    const crash_path = try std.fs.path.join(arena, &.{ logs_dir, CRASH_LOG_NAME });
    if (std.Io.Dir.cwd().readFileAlloc(io, crash_path, arena, .limited(MAX_CRASH_BYTES))) |bytes| {
        const first = std.mem.sliceTo(bytes, '\n');
        if (lineStampMs(first)) |stamp| {
            const in_window = stamp >= window.startMs();
            var summary: std.ArrayList(u8) = .empty;
            if (in_window) try redact.appendRedactedLine(&summary, arena, first, context);
            diagnostics.crash = .{ .stamp_ms = stamp, .in_window = in_window, .summary = summary.items };
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    return diagnostics;
}

const Tail = struct { bytes: []const u8, size: u64, modified_ms: ?i64, truncated_head: bool };

fn readTail(arena: std.mem.Allocator, io: std.Io, path: []const u8, max_bytes: usize) !Tail {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const size = stat.size;
    const offset: u64 = if (size > max_bytes) size - max_bytes else 0;
    const buffer = try arena.alloc(u8, @intCast(size - offset));
    const read = try file.readPositionalAll(io, buffer, offset);
    var bytes: []const u8 = buffer[0..read];
    // A mid-file start lands inside a line; drop the partial one.
    if (offset != 0) {
        if (std.mem.indexOfScalar(u8, bytes, '\n')) |newline| bytes = bytes[newline + 1 ..];
    }
    return .{
        .bytes = bytes,
        .size = size,
        .modified_ms = @intCast(@divTrunc(stat.mtime.nanoseconds, std.time.ns_per_ms)),
        .truncated_head = offset != 0,
    };
}

// ---------------------------------------------------------------------------
// Environment

/// Build facts the caller's artifact knows at compile time.
pub const Build = struct {
    version: []const u8,
    browser_backend: []const u8 = "",
    terminal_backend: []const u8 = "",
};

pub const DaemonState = union(enum) {
    unknown,
    not_running,
    running: struct { release: []const u8, protocol: i64 },
};

pub const Environment = struct {
    build: Build,
    build_mode: []const u8 = @tagName(builtin.mode),
    os: []const u8 = @tagName(builtin.os.tag),
    arch: []const u8 = @tagName(builtin.cpu.arch),
    /// Distribution name and version, e.g. `Arch Linux`.
    os_release: []const u8 = "",
    kernel: []const u8 = "",
    session_type: []const u8 = "",
    desktop: []const u8 = "",
    daemon: DaemonState = .unknown,
};

/// Reads the few OS facts worth having in a report. Every value is short,
/// single-line and comes from the OS, not from logs.
pub fn collectEnvironment(arena: std.mem.Allocator, io: std.Io, build: Build, env: *const std.process.Environ.Map, daemon: DaemonState) error{OutOfMemory}!Environment {
    var environment: Environment = .{ .build = build, .daemon = daemon };
    if (builtin.os.tag == .linux) {
        if (std.Io.Dir.cwd().readFileAlloc(io, "/etc/os-release", arena, .limited(8 * 1024))) |bytes| {
            environment.os_release = try osReleaseName(arena, bytes);
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        if (std.Io.Dir.cwd().readFileAlloc(io, "/proc/sys/kernel/osrelease", arena, .limited(256))) |bytes| {
            environment.kernel = try shortValue(arena, bytes);
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }
    if (env.get("XDG_SESSION_TYPE")) |value| environment.session_type = try shortValue(arena, value);
    if (env.get("XDG_CURRENT_DESKTOP")) |value| environment.desktop = try shortValue(arena, value);
    return environment;
}

fn osReleaseName(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    var name: []const u8 = "";
    var version: []const u8 = "";
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "NAME=")) name = std.mem.trim(u8, line["NAME=".len..], "\" \r");
        if (std.mem.startsWith(u8, line, "VERSION_ID=")) version = std.mem.trim(u8, line["VERSION_ID=".len..], "\" \r");
    }
    const joined = if (version.len != 0) try std.fmt.allocPrint(arena, "{s} {s}", .{ name, version }) else name;
    return shortValue(arena, joined);
}

/// One printable line of at most 80 bytes.
fn shortValue(arena: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    for (trimmed) |byte| {
        if (out.items.len >= 80) break;
        if (byte >= 0x20 and byte < 0x7f and byte != '|' and byte != '`') try out.append(arena, byte);
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

const NOW: i64 = 1_796_663_000_000;

test "bug report log stamps parse headers, diagnostics and panic markers" {
    try testing.expectEqual(@as(?i64, 1796655620088), lineStampMs("===== verde session start pid=2518991 unix=1796655620088 mode=ReleaseSafe ====="));
    try testing.expectEqual(@as(?i64, 1796655620099), lineStampMs("[diagnostic 1796655620099 pid=7] fatal startup error: NoXdgRuntimeDir"));
    try testing.expectEqual(@as(?i64, 1792690079427), lineStampMs("[1792690079427] pid=920975 panic: index out of bounds"));
    try testing.expectEqual(@as(?i64, null), lineStampMs("info(sessionizer): chat turn 12 done"));
    try testing.expectEqual(@as(?i64, null), lineStampMs("[warning] (native_shell): failed"));
    try testing.expectEqual(@as(?i64, null), lineStampMs("[123] pid=1 short stamp"));
}

test "bug report window starts after the last stamp older than it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const log =
        "===== verde session start pid=1 unix=1796650000000 mode=ReleaseSafe =====\n" ++
        "error(old): before the window token=abc\n" ++
        "[diagnostic 1796662900000 pid=1] main-loop gap 900ms\n" ++
        "info(sessionizer): chat turn done\n" ++
        "[warning] (native_shell): failed to open /home/ada/x key=hunter2\n" ++
        "[warning] (native_shell): failed to open /home/ada/x key=hunter2\n";
    const excerpt = try selectWindow(arena, log, .{ .now_ms = NOW }, .{ .home = "/home/ada" }, .{});
    // The undated line after the old header may or may not be in the window:
    // it is kept and marked as inherited from that older stamp.
    try testing.expectEqual(@as(usize, 5), excerpt.window_lines);
    try testing.expectEqual(@as(usize, 4), excerpt.signal_lines);
    try testing.expect(!excerpt.undated);
    try testing.expectEqual(@as(usize, 3), excerpt.lines.len);
    try testing.expectEqualStrings("error(old): before the window token=[redacted]", excerpt.lines[0].text);
    try testing.expect(excerpt.lines[0].inherited);
    try testing.expect(!excerpt.lines[1].inherited);
    try testing.expectEqualStrings("[warning] (native_shell): failed to open ~/x key=[redacted]", excerpt.lines[2].text);
    try testing.expectEqual(@as(usize, 2), excerpt.lines[2].repeats);
    try testing.expect(excerpt.lines[2].inherited);
    const rendered = try renderExcerptAlloc(arena, excerpt, NOW);
    try testing.expect(std.mem.indexOf(u8, rendered, "[~-3h] error(old)") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "[-1m] [diagnostic") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "[~-1m] [warning]") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "(x2)") != null);
    try testing.expect(std.mem.indexOf(u8, rendered, "hunter2") == null);
}

test "bug report window flags undated tails, quiet windows and stale logs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const log =
        "===== verde session start pid=1 unix=1796650000000 mode=ReleaseSafe =====\n" ++
        "info(sessionizer): chat turn done\n" ++
        "error(provider): bridge exited\n";
    const undated = try selectWindow(arena, log, .{ .now_ms = NOW }, .{}, .{});
    try testing.expect(undated.undated);
    try testing.expectEqual(@as(usize, 1), undated.lines.len);
    try testing.expect(undated.lines[0].inherited);

    const quiet = try selectWindow(arena, "info(a): one\ninfo(a): two\n", .{ .now_ms = NOW }, .{}, .{});
    try testing.expect(quiet.context_only);
    try testing.expectEqual(@as(usize, 2), quiet.lines.len);
    try testing.expect(quiet.lines[0].stamp_ms == null);

    const stale = try selectWindow(arena, log, .{ .now_ms = NOW }, .{}, .{ .modified_ms = NOW - 2 * DEFAULT_WINDOW_MS });
    try testing.expectEqual(@as(usize, 0), stale.window_lines);
    try testing.expectEqual(@as(usize, 0), stale.lines.len);

    // The cap keeps the newest lines.
    var many: std.ArrayList(u8) = .empty;
    for (0..100) |index| try many.print(arena, "error(x): failure number {d}\n", .{index});
    const capped = try selectWindow(arena, many.items, .{ .now_ms = NOW }, .{}, .{ .max_lines = 5 });
    try testing.expectEqual(@as(usize, 5), capped.lines.len);
    try testing.expectEqual(@as(usize, 100), capped.signal_lines);
    try testing.expectEqualStrings("error(x): failure number 99", capped.lines[4].text);
}

test "bug report window durations parse with units and clamp" {
    try testing.expectEqual(@as(?i64, 30 * std.time.ms_per_min), parseWindowMs("30m"));
    try testing.expectEqual(@as(?i64, 2 * std.time.ms_per_hour), parseWindowMs("2h"));
    try testing.expectEqual(@as(?i64, 45 * std.time.ms_per_min), parseWindowMs("45"));
    try testing.expectEqual(@as(?i64, MAX_WINDOW_MS), parseWindowMs("90d"));
    try testing.expectEqual(@as(?i64, null), parseWindowMs("soon"));
    try testing.expectEqual(@as(?i64, null), parseWindowMs("0m"));
}

test "bug report collection reads the log tail and an in-window crash marker" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "logs");
    try tmp.dir.writeFile(io, .{ .sub_path = "logs/" ++ STDERR_LOG_NAME, .data = "[diagnostic 1796662990000 pid=1] fatal startup error: NoXdgRuntimeDir\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "logs/" ++ CRASH_LOG_NAME, .data = "[1796662995000] pid=1 panic: reached unreachable code\nstderr_log=/home/ada/x\n" });
    const pref = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const found = try collect(arena, io, pref, .{ .now_ms = NOW }, .{}, DEFAULT_MAX_LINES);
    try testing.expect(found.log_present);
    try testing.expectEqual(@as(usize, 1), found.excerpt.lines.len);
    try testing.expect(found.crash.?.in_window);
    try testing.expect(std.mem.indexOf(u8, found.crash.?.summary, "reached unreachable code") != null);

    const missing_pref = try std.fs.path.join(arena, &.{ pref, "nope" });
    const missing = try collect(arena, io, missing_pref, .{ .now_ms = NOW }, .{}, DEFAULT_MAX_LINES);
    try testing.expect(!missing.log_present);
    try testing.expect(missing.crash == null);
}
