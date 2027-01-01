//! Shared words, numbers, and small drawings for limits and machine status.
//!
//! Settings > Usage and the Machines & Usage page both render limit windows
//! through this file, so "N% left", the pace sentence, the bar, and its colour
//! cannot disagree. Everything except the `draw*` functions is pure.
//!
//! A limit bar's track is the whole window and its fill is what is left; the
//! tick marks where even pace would be now. Colour only repeats what the text
//! already says.

const std = @import("std");
const headless = @import("headless");
const palette = @import("palette");

const insights = @import("../state/insights.zig");
const runtime = @import("runtime.zig");
const theme = @import("theme.zig");

const protocol = headless.insights_protocol;
const usage_view = headless.usage_view;
const Pace = protocol.PaceStatus;
const HostState = protocol.HostState;

pub const UsageWindow = headless.providers_protocol.UsageWindow;

pub const Tone = enum { normal, warning, critical };

/// Share used at which CPU and memory turn amber.
pub const BUSY_THRESHOLD: f64 = 0.90;
/// Free share at or below which a disk turns amber.
pub const DISK_FREE_THRESHOLD: f64 = 0.10;

// ---- limit windows ------------------------------------------------------------

/// The provider's own reading when it sends one, else Verde's (25% / 10% left).
pub fn windowTone(window: UsageWindow) Tone {
    const severity = usage_view.effectiveSeverity(window);
    if (std.ascii.eqlIgnoreCase(severity, "critical") or std.ascii.eqlIgnoreCase(severity, "danger")) return .critical;
    if (std.ascii.eqlIgnoreCase(severity, "warning")) return .warning;
    return .normal;
}

pub fn toneColor(tone: Tone) [4]f32 {
    return switch (tone) {
        .normal => theme.accent(),
        .warning => theme.warning(),
        .critical => theme.danger(),
    };
}

pub fn resetDue(window: UsageWindow, now_ms: i64) bool {
    return if (window.resets_at_ms) |at| at <= now_ms else false;
}

/// "72% left". A window past its reset has no current number to show.
pub fn leftText(buf: []u8, window: UsageWindow, now_ms: i64) []const u8 {
    if (resetDue(window, now_ms)) return "Reset due";
    const left = usage_view.remainingPercent(window) orelse return "Unknown";
    if (@round(left) == left) return std.fmt.bufPrint(buf, "{d:.0}% left", .{left}) catch "";
    return std.fmt.bufPrint(buf, "{d:.1}% left", .{left}) catch "";
}

/// The pace sentence, or "" when the window has no pace (unknown length or
/// reset, longer than a week, or already due).
pub fn paceText(buf: []u8, window: UsageWindow, now_ms: i64) []const u8 {
    const info = usage_view.computePace(window, now_ms);
    const pace = info.pace orelse return "";
    if (std.mem.eql(u8, pace, Pace.on_pace)) return "On pace";
    if (std.mem.eql(u8, pace, Pace.just_started)) return "Window just started";
    if (std.mem.eql(u8, pace, Pace.reset_due)) return "";
    const even = info.even_left_percent orelse return "";
    if (std.mem.eql(u8, pace, Pace.under)) return std.fmt.bufPrint(buf, "Under pace · even pace leaves {d:.0}% now", .{even}) catch "";
    if (!std.mem.eql(u8, pace, Pace.ahead)) return "";
    var writer: std.Io.Writer = .fixed(buf);
    writer.print("Ahead of pace · even pace leaves {d:.0}% now", .{even}) catch return "";
    if (info.estimated_exhaust_at_ms) |at| {
        var time_buf: [32]u8 = undefined;
        // Worded as a projection: nothing here knows what happens next.
        writer.print(". At this rate, runs out around {s}", .{weekdayTime(&time_buf, at)}) catch {};
    }
    return writer.buffered();
}

/// "Resets in 3 h 12 m · Tue 17:00", or that the reset is due.
pub fn resetText(buf: []u8, window: UsageWindow, now_ms: i64) []const u8 {
    const at = window.resets_at_ms orelse return "";
    if (at <= now_ms) return "Reset due · refresh";
    var left_buf: [32]u8 = undefined;
    var time_buf: [32]u8 = undefined;
    return std.fmt.bufPrint(buf, "Resets in {s} · {s}", .{ durationText(&left_buf, at -| now_ms), dayTime(&time_buf, now_ms, at) }) catch "";
}

pub const BarGeometry = struct {
    track: palette.Rect,
    /// Null when nothing is left, nothing is known, or the reset is due.
    fill: ?palette.Rect = null,
    /// Even-pace mark; reaches past the track so it reads on any fill.
    tick: ?palette.Rect = null,
};

/// Whole-pixel bar parts. The fill keeps at least its own round ends, so a
/// tiny share still reads as a sliver.
pub fn barGeometry(rect: palette.Rect, window: UsageWindow, now_ms: i64) BarGeometry {
    const track = theme.ui.snapEdges(rect);
    var out: BarGeometry = .{ .track = track };
    if (resetDue(window, now_ms)) return out;
    const left = usage_view.remainingPercent(window) orelse return out;
    out.fill = fillRect(track, left / 100.0);
    if (usage_view.computePace(window, now_ms).even_left_percent) |even| {
        const tick_w = @max(@round(theme.scaledUi(2.0)), 1.0);
        const reach = @max(@round(theme.scaledUi(3.0)), 1.0);
        const x = @round(track.x + track.w * @as(f32, @floatCast(even / 100.0)) - tick_w * 0.5);
        out.tick = .{
            .x = std.math.clamp(x, track.x, @max(track.x + track.w - tick_w, track.x)),
            .y = track.y - reach,
            .w = tick_w,
            .h = track.h + reach * 2.0,
        };
    }
    return out;
}

fn fillRect(track: palette.Rect, fraction: f64) ?palette.Rect {
    if (!std.math.isFinite(fraction) or fraction <= 0.0) return null;
    const w = @round(track.w * @as(f32, @floatCast(@min(fraction, 1.0))));
    return .{ .x = track.x, .y = track.y, .w = std.math.clamp(w, @min(track.h, track.w), track.w), .h = track.h };
}

pub fn drawWindowBar(state: *runtime.AppState, rect: palette.Rect, window: UsageWindow, now_ms: i64, clip: palette.Rect) void {
    const bar = barGeometry(rect, window, now_ms);
    drawPill(state, bar.track, theme.ui.surfaceControl(), clip);
    if (bar.fill) |fill| drawPill(state, fill, toneColor(windowTone(window)), clip);
    if (bar.tick) |tick| state.palette_overlay_batch.rectClipped(state.allocator, tick, paletteColor(theme.COLOR_WHITE), clip) catch {};
}

/// Plain share-used meter (CPU, memory, disk).
pub fn drawMeter(state: *runtime.AppState, rect: palette.Rect, fraction: f64, warn: bool, clip: palette.Rect) void {
    const track = theme.ui.snapEdges(rect);
    drawPill(state, track, theme.ui.surfaceControl(), clip);
    const neutral = theme.mix(theme.background(), theme.COLOR_TEXT_MUTED, 0.75);
    if (fillRect(track, fraction)) |fill| drawPill(state, fill, if (warn) theme.warning() else neutral, clip);
}

fn drawPill(state: *runtime.AppState, rect: palette.Rect, color: [4]f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roundedRectClipped(state.allocator, rect, paletteColor(color), rect.h * 0.5, clip) catch {};
}

pub fn paletteColor(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

// ---- machines -----------------------------------------------------------------

/// CPU use from 0 to 100, or null when the machine sent no usable number.
pub fn cpuPercent(cpu: protocol.CpuMetrics) ?f64 {
    if (!std.math.isFinite(cpu.used_percent)) return null;
    return std.math.clamp(cpu.used_percent, 0.0, 100.0);
}

pub fn cpuBusy(cpu: protocol.CpuMetrics) bool {
    return (cpuPercent(cpu) orelse return false) / 100.0 >= BUSY_THRESHOLD;
}

/// 0 to 1, also when a machine reports a part larger than its whole.
pub fn share(part: u64, whole: u64) f64 {
    if (whole == 0) return 0.0;
    return @min(@as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(whole)), 1.0);
}

pub fn memoryBusy(memory: protocol.MemoryMetrics) bool {
    return share(memory.used_bytes, memory.total_bytes) >= BUSY_THRESHOLD;
}

pub fn diskLow(disk: protocol.DiskMetrics) bool {
    return disk.total_bytes > 0 and share(disk.available_bytes, disk.total_bytes) <= DISK_FREE_THRESHOLD;
}

/// Plain words for a machine that has no fresh answer; "" for a healthy one.
pub fn hostStateText(buf: []u8, state: []const u8, last_ok_ms: ?i64, sampled_at_ms: ?i64, now_ms: i64) []const u8 {
    if (std.mem.eql(u8, state, HostState.ok)) return "";
    if (std.mem.eql(u8, state, HostState.connecting)) return "Connecting…";
    if (std.mem.eql(u8, state, HostState.offline)) {
        const last = last_ok_ms orelse return "Offline";
        var age_buf: [32]u8 = undefined;
        return std.fmt.bufPrint(buf, "Offline · last seen {s}", .{ageText(&age_buf, now_ms, last)}) catch "Offline";
    }
    if (std.mem.eql(u8, state, HostState.unresponsive)) {
        const at = sampled_at_ms orelse return "Not answering";
        var time_buf: [32]u8 = undefined;
        return std.fmt.bufPrint(buf, "Not answering · values from {s}", .{dayTime(&time_buf, now_ms, at)}) catch "Not answering";
    }
    if (std.mem.eql(u8, state, HostState.access_revoked)) return "Access removed. Pair again";
    if (std.mem.eql(u8, state, HostState.identity_changed)) return "This isn't the machine you paired. Review";
    if (std.mem.eql(u8, state, HostState.no_permission)) return "This pairing can't read machine status";
    if (std.mem.eql(u8, state, HostState.needs_update)) return "Update Verde on this machine";
    if (std.mem.eql(u8, state, HostState.needs_app)) return "Connects from the desktop app";
    return "Status unavailable";
}

/// "2 working · 1 waiting"; "at least" when terminal agents can't be verified.
pub fn agentsText(buf: []u8, agents: protocol.AgentCounts) []const u8 {
    if (agents.working == 0 and agents.waiting == 0 and agents.queued == 0) {
        return if (agents.terminal_known) "No agents running" else "No chats running";
    }
    var writer: std.Io.Writer = .fixed(buf);
    if (!agents.terminal_known and agents.working +| agents.waiting > 0) writer.writeAll("at least ") catch {};
    var sep: []const u8 = "";
    inline for (.{ .{ agents.working, "working" }, .{ agents.waiting, "waiting" }, .{ agents.queued, "queued" } }) |part| {
        if (part[0] > 0) {
            writer.print("{s}{d} {s}", .{ sep, part[0], part[1] }) catch {};
            sep = " · ";
        }
    }
    return writer.buffered();
}

/// "Linux", "macOS", "Windows"; anything newer as reported.
pub fn osLabel(os: []const u8) []const u8 {
    if (std.mem.eql(u8, os, "linux")) return "Linux";
    if (std.mem.eql(u8, os, "macos")) return "macOS";
    if (std.mem.eql(u8, os, "windows")) return "Windows";
    return os;
}

// ---- numbers ------------------------------------------------------------------

/// "18.2 GB" in binary units, as every Verde client prints sizes.
pub fn bytesText(buf: []u8, bytes: u64) []const u8 {
    const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB", "PB" };
    var value: f64 = @floatFromInt(bytes);
    var unit: usize = 0;
    while (value >= 1024.0 and unit + 1 < units.len) : (unit += 1) value /= 1024.0;
    if (unit == 0 or value >= 100.0) return std.fmt.bufPrint(buf, "{d:.0} {s}", .{ value, units[unit] }) catch "";
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ value, units[unit] }) catch "";
}

/// "18.2 of 64.0 GB", dropping the first unit when both match.
pub fn ratioText(buf: []u8, part: u64, whole: u64) []const u8 {
    var part_buf: [24]u8 = undefined;
    var whole_buf: [24]u8 = undefined;
    const a = bytesText(&part_buf, part);
    const b = bytesText(&whole_buf, whole);
    const a_space = std.mem.lastIndexOfScalar(u8, a, ' ') orelse a.len;
    const b_space = std.mem.lastIndexOfScalar(u8, b, ' ') orelse b.len;
    const short = if (std.mem.eql(u8, a[a_space..], b[b_space..])) a[0..a_space] else a;
    return std.fmt.bufPrint(buf, "{s} of {s}", .{ short, b }) catch "";
}

pub fn tokensText(buf: []u8, count: u64) []const u8 {
    const value: f64 = @floatFromInt(count);
    // Each step starts where rounding would print "1000" of the smaller unit.
    if (value >= 999_500_000) return std.fmt.bufPrint(buf, "{d:.2}B", .{value / 1e9}) catch "";
    if (value >= 99_950_000) return std.fmt.bufPrint(buf, "{d:.0}M", .{value / 1e6}) catch "";
    if (value >= 999_500) return std.fmt.bufPrint(buf, "{d:.1}M", .{value / 1e6}) catch "";
    if (value >= 9_950) return std.fmt.bufPrint(buf, "{d:.0}K", .{value / 1e3}) catch "";
    if (value >= 1_000) return std.fmt.bufPrint(buf, "{d:.1}K", .{value / 1e3}) catch "";
    return std.fmt.bufPrint(buf, "{d}", .{count}) catch "";
}

/// "$1,234.50", "12.00 CAD", "< $0.01".
pub fn moneyText(buf: []u8, micros: i64, currency: []const u8) []const u8 {
    const symbol: []const u8 = if (std.ascii.eqlIgnoreCase(currency, "USD"))
        "$"
    else if (std.ascii.eqlIgnoreCase(currency, "EUR"))
        "€"
    else if (std.ascii.eqlIgnoreCase(currency, "GBP"))
        "£"
    else if (std.ascii.eqlIgnoreCase(currency, "JPY"))
        "¥"
    else
        "";
    var writer: std.Io.Writer = .fixed(buf);
    const magnitude = @abs(micros);
    const cents = (magnitude + 5_000) / 10_000;
    if (magnitude > 0 and magnitude < 10_000) {
        writer.print("< {s}0.01", .{symbol}) catch return "";
    } else {
        if (micros < 0) writer.writeByte('-') catch return "";
        writer.writeAll(symbol) catch return "";
        writeGrouped(&writer, cents / 100) catch return "";
        writer.print(".{d:0>2}", .{cents % 100}) catch return "";
    }
    if (symbol.len == 0) writer.print(" {s}", .{currency}) catch return "";
    return writer.buffered();
}

fn writeGrouped(writer: *std.Io.Writer, value: u64) !void {
    var digits_buf: [24]u8 = undefined;
    const digits = try std.fmt.bufPrint(&digits_buf, "{d}", .{value});
    for (digits, 0..) |digit, index| {
        if (index > 0 and (digits.len - index) % 3 == 0) try writer.writeByte(',');
        try writer.writeByte(digit);
    }
}

// ---- time ---------------------------------------------------------------------

const MINUTE = std.time.ms_per_min;

/// "3 h 12 m", "2 d 4 h", "5 m"; rounded up to the minute.
pub fn durationText(buf: []u8, ms: i64) []const u8 {
    const minutes = @divFloor(@max(ms, 0) +| (MINUTE - 1), MINUTE);
    const days = @divFloor(minutes, 24 * 60);
    const hours = @divFloor(@mod(minutes, 24 * 60), 60);
    const mins = @mod(minutes, 60);
    if (days > 0) return std.fmt.bufPrint(buf, "{d} d {d} h", .{ days, hours }) catch "";
    if (hours > 0) return std.fmt.bufPrint(buf, "{d} h {d} m", .{ hours, mins }) catch "";
    return std.fmt.bufPrint(buf, "{d} m", .{mins}) catch "";
}

/// "just now", "4 m ago", "2 h ago", "3 d ago".
pub fn ageText(buf: []u8, now_ms: i64, then_ms: i64) []const u8 {
    const minutes = @divFloor(@max(now_ms -| then_ms, 0), MINUTE);
    if (minutes < 1) return "just now";
    if (minutes < 60) return std.fmt.bufPrint(buf, "{d} m ago", .{minutes}) catch "";
    if (minutes < 24 * 60) return std.fmt.bufPrint(buf, "{d} h ago", .{@divFloor(minutes, 60)}) catch "";
    return std.fmt.bufPrint(buf, "{d} d ago", .{@divFloor(minutes, 24 * 60)}) catch "";
}

const WEEKDAYS = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const MONTHS = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

const Stamp = struct { local_day: i64, weekday: usize, day: u32, month: usize, year: u32, hour: u8, minute: u8 };

/// 9999-12-31 23:59:59 UTC, the last second the calendar conversion takes.
const MAX_EPOCH_S: i64 = 253_402_300_799;

/// Wall-clock parts `offset_min` ahead of UTC. Times come from other machines,
/// so anything outside 1970 to 9999 lands on the nearer end.
fn stampAt(ms: i64, offset_min: i32) Stamp {
    const local_s = std.math.clamp(@divFloor(ms, std.time.ms_per_s) + @as(i64, offset_min) * 60, 0, MAX_EPOCH_S);
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(local_s) };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    return .{
        .local_day = day.day,
        // 1970-01-01 was a Thursday.
        .weekday = @mod(@as(usize, day.day) + 4, 7),
        .day = @as(u32, month_day.day_index) + 1,
        .month = month_day.month.numeric() - 1,
        .year = year_day.year,
        .hour = clock.getHoursIntoDay(),
        .minute = clock.getMinutesIntoHour(),
    };
}

fn stamp(ms: i64) Stamp {
    const in_range = std.math.clamp(ms, 0, MAX_EPOCH_S * std.time.ms_per_s);
    return stampAt(in_range, insights.offsetMinutes(in_range));
}

/// "18:40"
pub fn clockText(buf: []u8, ms: i64) []const u8 {
    const at = stamp(ms);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ at.hour, at.minute }) catch "";
}

/// "Tue 14:00"
pub fn weekdayTime(buf: []u8, ms: i64) []const u8 {
    const at = stamp(ms);
    return std.fmt.bufPrint(buf, "{s} {d:0>2}:{d:0>2}", .{ WEEKDAYS[at.weekday], at.hour, at.minute }) catch "";
}

/// The shortest unambiguous time: "18:40" today, "Tue 14:00" within a week
/// either way, else "2 Dec 14:00".
pub fn dayTime(buf: []u8, now_ms: i64, ms: i64) []const u8 {
    const days = stamp(ms).local_day - stamp(now_ms).local_day;
    if (days == 0) return clockText(buf, ms);
    if (@abs(days) < 7) return weekdayTime(buf, ms);
    const at = stamp(ms);
    return std.fmt.bufPrint(buf, "{d} {s} {d:0>2}:{d:0>2}", .{ at.day, MONTHS[at.month], at.hour, at.minute }) catch "";
}

/// "Measured since today", "Measured since 2 Dec", "… 2 Dec 2025".
pub fn sinceText(buf: []u8, now_ms: i64, since_ms: i64) []const u8 {
    if (since_ms <= 0) return "Nothing measured yet";
    const since = stamp(since_ms);
    const now = stamp(now_ms);
    if (since.local_day == now.local_day) return "Measured since today";
    if (since.year == now.year) return std.fmt.bufPrint(buf, "Measured since {d} {s}", .{ since.day, MONTHS[since.month] }) catch "";
    return std.fmt.bufPrint(buf, "Measured since {d} {s} {d}", .{ since.day, MONTHS[since.month], since.year }) catch "";
}

/// Position of a moment on a range's local-time bucket axis: hours for 24h,
/// calendar days for 7d and 30d, calendar months for all. Counting calendar
/// steps instead of milliseconds keeps bars even across clock changes.
pub fn bucketIndex(ms: i64, range: insights.Range) i64 {
    const at = stamp(ms);
    return switch (range) {
        .h24 => at.local_day * 24 + at.hour,
        .d7, .d30 => at.local_day,
        .all => @as(i64, at.year) * 12 + @as(i64, @intCast(at.month)),
    };
}

pub fn bucketLabel(buf: []u8, index: i64, range: insights.Range) []const u8 {
    switch (range) {
        .h24 => return std.fmt.bufPrint(buf, "{d:0>2}:00", .{@as(u64, @intCast(@mod(index, 24)))}) catch "",
        .d7, .d30 => {
            const at = stampAt(index * std.time.ms_per_day, 0);
            return std.fmt.bufPrint(buf, "{s} {d} {s}", .{ WEEKDAYS[at.weekday], at.day, MONTHS[at.month] }) catch "";
        },
        .all => return std.fmt.bufPrint(buf, "{s} {d}", .{ MONTHS[@intCast(@mod(index, 12))], @as(u64, @intCast(@max(@divFloor(index, 12), 0))) }) catch "",
    }
}

pub const ResetGroup = enum {
    today,
    tomorrow,
    this_week,
    later,

    pub fn label(self: ResetGroup) []const u8 {
        return switch (self) {
            .today => "Today",
            .tomorrow => "Tomorrow",
            .this_week => "This week",
            .later => "Later",
        };
    }
};

/// Agenda heading by local calendar day; an overdue reset counts as today.
pub fn resetGroup(now_ms: i64, at_ms: i64) ResetGroup {
    const days = stamp(at_ms).local_day - stamp(now_ms).local_day;
    if (days <= 0) return .today;
    if (days == 1) return .tomorrow;
    return if (days < 7) .this_week else .later;
}

// ---- providers ----------------------------------------------------------------

pub fn providerLabel(provider: []const u8) []const u8 {
    const known = std.meta.stringToEnum(runtime.Provider, provider) orelse return provider;
    return runtime.providerLabel(known);
}

/// Chart slots in the order the palette was validated in (adjacent pairs stay
/// apart under colour-vision deficiency). A provider keeps its slot whatever
/// else is on screen; anything beyond the eighth shares "Other".
const PROVIDER_SLOTS = [_][]const u8{ "codex", "claude", "antigravity", "cursor", "opencode", "grok", "pi", "muse" };
pub const OTHER_SLOT: usize = PROVIDER_SLOTS.len;
pub const SLOT_COUNT: usize = PROVIDER_SLOTS.len + 1;

fn hex(r: u8, g: u8, b: u8) [4]f32 {
    return .{ @as(f32, @floatFromInt(r)) / 255.0, @as(f32, @floatFromInt(g)) / 255.0, @as(f32, @floatFromInt(b)) / 255.0, 1.0 };
}

const DARK_SLOTS = [PROVIDER_SLOTS.len][4]f32{
    hex(0x33, 0x8C, 0xED), hex(0xE7, 0x66, 0x24), hex(0x00, 0xA8, 0x88), hex(0xD2, 0x8E, 0x05),
    hex(0xE2, 0x4D, 0x8B), hex(0x0A, 0xAC, 0x23), hex(0x98, 0x87, 0xEF), hex(0xEB, 0x62, 0x63),
};
const LIGHT_SLOTS = [PROVIDER_SLOTS.len][4]f32{
    hex(0x25, 0x7D, 0xE0), hex(0xF4, 0x72, 0x30), hex(0x00, 0xB8, 0x94), hex(0xF2, 0xA6, 0x00),
    hex(0xEE, 0x7F, 0xAC), hex(0x00, 0x8A, 0x17), hex(0x6A, 0x4C, 0xE2), hex(0xEC, 0x46, 0x47),
};

pub fn providerSlot(provider: []const u8) usize {
    for (PROVIDER_SLOTS, 0..) |name, index| if (std.mem.eql(u8, name, provider)) return index;
    return OTHER_SLOT;
}

pub fn slotLabel(slot: usize) []const u8 {
    return if (slot < PROVIDER_SLOTS.len) providerLabel(PROVIDER_SLOTS[slot]) else "Other";
}

pub fn slotColor(slot: usize) [4]f32 {
    if (slot >= PROVIDER_SLOTS.len) return theme.COLOR_TEXT_SUBTLE;
    return if (theme.isLightPalette()) LIGHT_SLOTS[slot] else DARK_SLOTS[slot];
}

// ---- tests --------------------------------------------------------------------

const testing = std.testing;
const HOUR = 60 * MINUTE;

test "insights text survives any time a machine can send" {
    var buf: [192]u8 = undefined;
    const now: i64 = 1_796_230_800_000;
    const extremes = [_]i64{ std.math.minInt(i64), -1, 0, MAX_EPOCH_S * 1000, MAX_EPOCH_S * 1000 + 1, std.math.maxInt(i64) };
    for (extremes) |at| {
        for ([_]i64{ now, std.math.minInt(i64), std.math.maxInt(i64) }) |then| {
            _ = dayTime(&buf, then, at);
            _ = ageText(&buf, then, at);
            _ = sinceText(&buf, then, at);
            _ = resetGroup(then, at);
            const window: UsageWindow = .{ .id = "w", .label = "W", .used_percent = 40, .resets_at_ms = at, .window_minutes = std.math.maxInt(i64) };
            _ = resetText(&buf, window, then);
            _ = paceText(&buf, window, then);
            _ = barGeometry(.{ .x = 0, .y = 0, .w = 100, .h = 6 }, window, then);
        }
        _ = clockText(&buf, at);
        _ = weekdayTime(&buf, at);
        _ = durationText(&buf, at);
        for ([_]insights.Range{ .h24, .d7, .d30, .all }) |range| _ = bucketLabel(&buf, bucketIndex(at, range), range);
        _ = hostStateText(&buf, HostState.offline, at, at, now);
        _ = hostStateText(&buf, HostState.unresponsive, at, at, now);
    }
    try testing.expectEqual(@as(u32, 9999), stampAt(std.math.maxInt(i64), 24 * 60).year);
    try testing.expectEqual(@as(i64, 0), stampAt(std.math.minInt(i64), 0).local_day);
}

test "insights text survives extreme counts and readings that are not numbers" {
    var buf: [192]u8 = undefined;
    const max = std.math.maxInt(u32);
    try testing.expectEqualStrings("at least 4294967295 working · 4294967295 waiting · 4294967295 queued", agentsText(&buf, .{ .working = max, .waiting = max, .queued = max, .terminal_known = false }));

    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |bad| {
        try testing.expect(cpuPercent(.{ .used_percent = bad, .cores = 1 }) == null);
        try testing.expect(!cpuBusy(.{ .used_percent = bad, .cores = 1 }));
        const window: UsageWindow = .{ .id = "w", .label = "W", .used_percent = bad, .resets_at_ms = 2 * HOUR, .window_minutes = 300 };
        try testing.expectEqualStrings("Unknown", leftText(&buf, window, HOUR));
        try testing.expect(barGeometry(.{ .x = 0, .y = 0, .w = 100, .h = 6 }, window, HOUR).fill == null);
        try testing.expect(fillRect(.{ .x = 0, .y = 0, .w = 100, .h = 6 }, bad) == null);
    }
    try testing.expectEqual(@as(?f64, 100.0), cpuPercent(.{ .used_percent = 1e300, .cores = 1 }));
    try testing.expectEqual(@as(?f64, 0.0), cpuPercent(.{ .used_percent = -5, .cores = 1 }));

    const most = std.math.maxInt(u64);
    try testing.expectEqual(@as(f64, 1.0), share(most, 1));
    try testing.expect(bytesText(&buf, most).len > 0);
    try testing.expect(tokensText(&buf, most).len > 0);
    try testing.expect(moneyText(&buf, std.math.minInt(i64), "USD").len > 0);
    try testing.expect(moneyText(&buf, std.math.maxInt(i64), "USD").len > 0);
}

fn fiveHour(used: ?f64, now_ms: i64, left_ms: i64) UsageWindow {
    return .{ .id = "five_hour", .label = "5-hour", .used_percent = used, .resets_at_ms = now_ms + left_ms, .window_minutes = 300 };
}

test "insights limit text says what is left and never shows a due window's old number" {
    var buf: [160]u8 = undefined;
    const now: i64 = 1_796_230_800_000;
    try testing.expectEqualStrings("72% left", leftText(&buf, fiveHour(28, now, HOUR), now));
    try testing.expectEqualStrings("58.5% left", leftText(&buf, fiveHour(41.5, now, HOUR), now));
    try testing.expectEqualStrings("Unknown", leftText(&buf, fiveHour(null, now, HOUR), now));
    const due = fiveHour(95, now, -1);
    try testing.expectEqualStrings("Reset due", leftText(&buf, due, now));
    try testing.expectEqualStrings("", paceText(&buf, due, now));
    try testing.expectEqualStrings("Reset due · refresh", resetText(&buf, due, now));
    try testing.expect(barGeometry(.{ .x = 0, .y = 0, .w = 100, .h = 6 }, due, now).fill == null);
}

test "insights pace sentence" {
    var buf: [160]u8 = undefined;
    const now: i64 = 1_796_230_800_000;
    // 2 h of 5 h gone: even pace leaves 60%.
    try testing.expectEqualStrings("On pace", paceText(&buf, fiveHour(42, now, 3 * HOUR), now));
    try testing.expectEqualStrings("Under pace · even pace leaves 60% now", paceText(&buf, fiveHour(10, now, 3 * HOUR), now));
    const ahead = paceText(&buf, fiveHour(80, now, 3 * HOUR), now);
    try testing.expect(std.mem.startsWith(u8, ahead, "Ahead of pace · even pace leaves 60% now. At this rate, runs out around "));
    try testing.expectEqualStrings("Window just started", paceText(&buf, fiveHour(1, now, 5 * HOUR - MINUTE), now));
    // Monthly windows and unknown lengths have no pace.
    var monthly = fiveHour(80, now, 3 * HOUR);
    monthly.window_minutes = 30 * 24 * 60;
    try testing.expectEqualStrings("", paceText(&buf, monthly, now));
}

test "insights limit bar fills what is left and marks even pace on whole pixels" {
    const now: i64 = 1_796_230_800_000;
    const bar = barGeometry(.{ .x = 10.4, .y = 5.2, .w = 200, .h = 6 }, fiveHour(80, now, 3 * HOUR), now);
    try testing.expectEqual(@as(f32, 40.0), bar.fill.?.w);
    const tick = bar.tick.?;
    try testing.expectApproxEqAbs(bar.track.x + 120.0, tick.x + tick.w * 0.5, 1.0);
    for ([_]f32{ bar.track.x, bar.track.y, bar.track.w, tick.x, tick.y, tick.w, tick.h }) |value| try testing.expectEqual(@round(value), value);
    // A sliver keeps its round ends; an empty window draws none.
    try testing.expectEqual(bar.track.h, barGeometry(bar.track, fiveHour(99.9, now, 3 * HOUR), now).fill.?.w);
    try testing.expect(barGeometry(bar.track, fiveHour(100, now, 3 * HOUR), now).fill == null);
}

test "insights tone prefers the provider's severity" {
    try testing.expectEqual(Tone.normal, windowTone(.{ .id = "a", .label = "A", .used_percent = 74 }));
    try testing.expectEqual(Tone.warning, windowTone(.{ .id = "a", .label = "A", .used_percent = 75 }));
    try testing.expectEqual(Tone.critical, windowTone(.{ .id = "a", .label = "A", .used_percent = 90 }));
    try testing.expectEqual(Tone.normal, windowTone(.{ .id = "a", .label = "A", .used_percent = 95, .severity = "normal" }));
}

test "insights machine thresholds colour only past the limit" {
    try testing.expect(!cpuBusy(.{ .used_percent = 89.9, .cores = 8 }));
    try testing.expect(cpuBusy(.{ .used_percent = 90, .cores = 8 }));
    try testing.expect(memoryBusy(.{ .used_bytes = 90, .total_bytes = 100 }));
    try testing.expect(diskLow(.{ .id = "h", .label = "Home", .available_bytes = 10, .total_bytes = 100 }));
    try testing.expect(!diskLow(.{ .id = "h", .label = "Home", .available_bytes = 11, .total_bytes = 100 }));
    try testing.expect(!diskLow(.{ .id = "h", .label = "Home", .available_bytes = 0, .total_bytes = 0 }));
}

test "insights host states and agent counts read as plain words" {
    var buf: [96]u8 = undefined;
    const now: i64 = 1_796_230_800_000;
    try testing.expectEqualStrings("", hostStateText(&buf, "ok", null, null, now));
    try testing.expectEqualStrings("Offline · last seen 2 h ago", hostStateText(&buf, "offline", now - 2 * HOUR - 5, null, now));
    try testing.expectEqualStrings("Offline", hostStateText(&buf, "offline", null, null, now));
    try testing.expect(std.mem.startsWith(u8, hostStateText(&buf, "unresponsive", null, now - 5, now), "Not answering · values from "));
    try testing.expectEqualStrings("Update Verde on this machine", hostStateText(&buf, "needs_update", null, null, now));
    try testing.expectEqualStrings("Status unavailable", hostStateText(&buf, "future_state", null, null, now));
    try testing.expectEqualStrings("2 working · 1 waiting", agentsText(&buf, .{ .working = 2, .waiting = 1 }));
    try testing.expectEqualStrings("at least 1 working · 3 queued", agentsText(&buf, .{ .working = 1, .queued = 3, .terminal_known = false }));
    try testing.expectEqualStrings("No agents running", agentsText(&buf, .{}));
    try testing.expectEqualStrings("No chats running", agentsText(&buf, .{ .terminal_known = false }));
}

test "insights sizes, tokens, and money" {
    var buf: [64]u8 = undefined;
    const gb: u64 = 1024 * 1024 * 1024;
    try testing.expectEqualStrings("0 B", bytesText(&buf, 0));
    try testing.expectEqualStrings("18.5 GB", bytesText(&buf, 18 * gb + gb / 2));
    try testing.expectEqualStrings("18.5 of 64.0 GB", ratioText(&buf, 18 * gb + gb / 2, 64 * gb));
    try testing.expectEqualStrings("512 MB of 2.0 GB", ratioText(&buf, gb / 2, 2 * gb));
    try testing.expectEqualStrings("999", tokensText(&buf, 999));
    try testing.expectEqualStrings("1.2K", tokensText(&buf, 1_234));
    try testing.expectEqualStrings("10K", tokensText(&buf, 9_999));
    try testing.expectEqualStrings("1.0M", tokensText(&buf, 999_999));
    try testing.expectEqualStrings("12.3M", tokensText(&buf, 12_345_678));
    try testing.expectEqualStrings("$1,234.50", moneyText(&buf, 1_234_500_000, "USD"));
    try testing.expectEqualStrings("12.00 CAD", moneyText(&buf, 12_000_000, "CAD"));
    try testing.expectEqualStrings("< $0.01", moneyText(&buf, 900, "USD"));
    try testing.expectEqualStrings("$0.00", moneyText(&buf, 0, "USD"));
}

test "insights resets group by local calendar day" {
    const day = std.time.ms_per_day;
    // Local noon, so no offset can move the neighbours across midnight.
    const utc_noon: i64 = 1_796_212_800_000;
    const now = utc_noon - @as(i64, insights.offsetMinutes(utc_noon)) * MINUTE;
    try testing.expectEqual(ResetGroup.today, resetGroup(now, now - HOUR));
    try testing.expectEqual(ResetGroup.today, resetGroup(now, now + 6 * HOUR));
    try testing.expectEqual(ResetGroup.tomorrow, resetGroup(now, now + 18 * HOUR));
    try testing.expectEqual(ResetGroup.this_week, resetGroup(now, now + 3 * day));
    try testing.expectEqual(ResetGroup.later, resetGroup(now, now + 8 * day));
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("12:00", dayTime(&buf, now, now));
    const wed = stampAt(1_796_230_800_000, 0); // 2026-12-02T17:00Z
    try testing.expectEqualStrings("Wed", WEEKDAYS[wed.weekday]);
    try testing.expectEqual(@as(u32, 2), wed.day);
    try testing.expectEqual(@as(u8, 17), wed.hour);
    try testing.expectEqualStrings("2 d 4 h", durationText(&buf, 52 * HOUR));
    // Buckets step by calendar, and name themselves without a timestamp.
    try testing.expectEqual(bucketIndex(now, .d7) + 1, bucketIndex(now + day, .d7));
    try testing.expectEqualStrings("Thu 1 Jan", bucketLabel(&buf, 0, .d30));
    try testing.expectEqualStrings("07:00", bucketLabel(&buf, 31, .h24));
    try testing.expectEqualStrings("Dec 2026", bucketLabel(&buf, 2026 * 12 + 11, .all));
}

test "insights provider colours are fixed and the tail shares one" {
    try testing.expectEqual(@as(usize, 0), providerSlot("codex"));
    try testing.expectEqual(@as(usize, 1), providerSlot("claude"));
    try testing.expectEqual(OTHER_SLOT, providerSlot("custom_acp"));
    try testing.expectEqual(OTHER_SLOT, providerSlot("something_new"));
    try testing.expectEqualStrings("Other", slotLabel(OTHER_SLOT));
    try testing.expectEqualStrings("something_new", providerLabel("something_new"));
}
