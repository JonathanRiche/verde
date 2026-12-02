//! Settings > Usage: the local daemon's `providers.usage` answer, fetched on
//! a worker so the UI thread never waits, plus the text the page renders
//! (reset countdowns, absolute reset times, "updated" age, warning tiers).

const std = @import("std");
const builtin = @import("builtin");
const headless = @import("headless");
const daemon = @import("../daemon/client.zig");
const daemon_features = @import("../daemon/features.zig");
const loop_wakeup = @import("loop_wakeup");

const providers_protocol = headless.providers_protocol;
const allocator = std.heap.page_allocator;

pub const ProviderUsage = providers_protocol.ProviderUsage;
pub const UsageWindow = providers_protocol.UsageWindow;
pub const UsageCredits = providers_protocol.UsageCredits;
pub const Status = providers_protocol.UsageStatus;

/// The daemon waits up to 15 s for providers; leave room for the answer.
const REQUEST_TIMEOUT_MS: u32 = 25_000;

pub const State = struct {
    pending: ?*Job = null,
    result: ?*Job = null,
    /// Static text for the last failed fetch; an older result stays shown.
    failure: ?[]const u8 = null,
    /// Minute of the last redraw, so countdowns tick while the page is open.
    last_minute: i64 = -1,

    /// An unfinished fetch is detached and left to end on its own (it only
    /// writes its own job) so quitting never waits on the daemon.
    pub fn deinit(self: *State) void {
        if (self.pending) |job| {
            if (job.done.load(.acquire)) {
                if (job.thread) |thread| thread.join();
                job.destroy();
            } else if (job.thread) |thread| {
                thread.detach();
            } else {
                job.destroy();
            }
        }
        if (self.result) |job| job.destroy();
        self.* = .{};
    }

    /// Starts a fetch unless one is running. `refresh` asks the daemon to
    /// skip its short cache.
    pub fn start(self: *State, pref_path: []const u8, refresh: bool) void {
        if (self.pending != null) return;
        // An older daemon kept running by a deferred upgrade has no usage RPC.
        if (daemon_features.current().unavailableReason(.usage)) |reason| {
            self.failure = reason;
            return;
        }
        self.pending = Job.create(pref_path, refresh) catch {
            self.failure = "Could not start the usage request.";
            return;
        };
    }

    pub fn loading(self: *const State) bool {
        return self.pending != null;
    }

    pub fn providers(self: *const State) []const ProviderUsage {
        const job = self.result orelse return &.{};
        return job.result.providers;
    }

    /// When the shown answer was produced; 0 before the first one.
    pub fn generatedAt(self: *const State) i64 {
        const job = self.result orelse return 0;
        return job.result.generated_at_ms;
    }

    /// Collects a finished fetch, and once a minute asks for a redraw while
    /// the page is `visible` so "resets in" and "updated" stay current.
    /// Called from the periodic Settings poll, never from the render path.
    pub fn poll(self: *State, now_ms: i64, visible: bool) bool {
        var changed = false;
        if (self.pending) |job| if (job.done.load(.acquire)) {
            if (job.thread) |thread| thread.join();
            self.pending = null;
            changed = true;
            if (job.failure) |text| {
                self.failure = text;
                job.destroy();
            } else {
                if (self.result) |old| old.destroy();
                self.result = job;
                self.failure = null;
            }
        };
        if (visible) {
            const minute = @divFloor(now_ms, std.time.ms_per_min);
            if (minute != self.last_minute) {
                self.last_minute = minute;
                changed = true;
            }
        }
        return changed;
    }
};

pub const Job = struct {
    arena: std.heap.ArenaAllocator,
    pref_path: []const u8,
    refresh: bool,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    /// Static user-facing text when the request failed.
    failure: ?[]const u8 = null,
    result: providers_protocol.UsageResult = .{ .runtime_id = "", .generated_at_ms = 0, .providers = &.{} },

    fn create(pref_path: []const u8, refresh: bool) !*Job {
        const job = try allocator.create(Job);
        job.* = .{ .arena = .init(allocator), .pref_path = "", .refresh = refresh };
        errdefer job.destroy();
        job.pref_path = try job.arena.allocator().dupe(u8, pref_path);
        job.thread = try std.Thread.spawn(.{}, worker, .{job});
        return job;
    }

    fn destroy(self: *Job) void {
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn worker(self: *Job) void {
        self.failure = self.run() catch |err| switch (err) {
            error.MethodNotFound => daemon_features.UPDATE_NEEDED_REASON,
            else => "Could not reach the Verde daemon.",
        };
        self.done.store(true, .release);
        loop_wakeup.notify();
    }

    fn run(self: *Job) !?[]const u8 {
        const a = self.arena.allocator();
        var transport: daemon.HeadlessTransport = .{ .allocator = a, .pref_path = self.pref_path, .timeout_ms = REQUEST_TIMEOUT_MS };
        var client = daemon.headlessClient(a, &transport);
        var response = try client.callProvidersUsage(headless.Capabilities.phase1(), .{ .refresh = self.refresh });
        defer response.deinit();
        if (response.response.err) |remote| {
            if (std.mem.eql(u8, remote.code, "method_not_found")) return error.MethodNotFound;
            return "The daemon could not read provider usage.";
        }
        self.result = try client.decodeProvidersUsage(&response);
        return null;
    }
};

// Presentation helpers shared by the page and its tests.

pub const Tone = enum { normal, warning, critical };

/// The provider's own severity when it sends one; otherwise Verde's tiers
/// (75% / 90% used), which only change the color, never a number.
pub fn windowTone(window: UsageWindow) Tone {
    if (window.severity) |severity| {
        if (std.ascii.eqlIgnoreCase(severity, "critical") or std.ascii.eqlIgnoreCase(severity, "danger")) return .critical;
        if (std.ascii.eqlIgnoreCase(severity, "warning")) return .warning;
        if (std.ascii.eqlIgnoreCase(severity, "normal")) return .normal;
    }
    const used = window.used_percent orelse return .normal;
    if (used >= 90.0) return .critical;
    if (used >= 75.0) return .warning;
    return .normal;
}

/// Bar fill in 0..1.
pub fn fillFraction(window: UsageWindow) f32 {
    const used = window.used_percent orelse return 0.0;
    return @floatCast(std.math.clamp(used / 100.0, 0.0, 1.0));
}

/// "37% used", "41.5% used": the reported number, one decimal at most.
pub fn percentText(buf: []u8, window: UsageWindow) []const u8 {
    const used = window.used_percent orelse return "Usage unknown";
    if (@round(used) == used) return std.fmt.bufPrint(buf, "{d:.0}% used", .{used}) catch "";
    return std.fmt.bufPrint(buf, "{d:.1}% used", .{used}) catch "";
}

/// "resets in 3 h 12 m", "resets in 2 d 4 h", "resets in 5 m", "resets soon".
pub fn resetCountdown(buf: []u8, now_ms: i64, resets_at_ms: i64) []const u8 {
    const remaining = resets_at_ms - now_ms;
    if (remaining <= 0) return "resets soon";
    const minutes = @divFloor(remaining + std.time.ms_per_min - 1, std.time.ms_per_min);
    const days = @divFloor(minutes, 24 * 60);
    const hours = @divFloor(@mod(minutes, 24 * 60), 60);
    const mins = @mod(minutes, 60);
    if (days > 0) return std.fmt.bufPrint(buf, "resets in {d} d {d} h", .{ days, hours }) catch "";
    if (hours > 0) return std.fmt.bufPrint(buf, "resets in {d} h {d} m", .{ hours, mins }) catch "";
    return std.fmt.bufPrint(buf, "resets in {d} m", .{mins}) catch "";
}

/// "Wed 2 Dec, 17:00" in the host's local time; UTC when no libc clock.
pub fn absoluteTime(buf: []u8, ms: i64) []const u8 {
    const weekdays = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const stamp = localStamp(ms) orelse utcStamp(ms);
    const suffix: []const u8 = if (stamp.utc) " UTC" else "";
    return std.fmt.bufPrint(buf, "{s} {d} {s}, {d:0>2}:{d:0>2}{s}", .{
        weekdays[stamp.weekday], stamp.day, months[stamp.month - 1], stamp.hour, stamp.minute, suffix,
    }) catch "";
}

/// "Updated just now", "Updated 4 m ago", "Updated 2 h ago".
pub fn updatedText(buf: []u8, now_ms: i64, fetched_at_ms: i64) []const u8 {
    if (fetched_at_ms <= 0) return "Not read yet";
    const age_min = @divFloor(@max(now_ms - fetched_at_ms, 0), std.time.ms_per_min);
    if (age_min < 1) return "Updated just now";
    if (age_min < 60) return std.fmt.bufPrint(buf, "Updated {d} m ago", .{age_min}) catch "";
    if (age_min < 24 * 60) return std.fmt.bufPrint(buf, "Updated {d} h ago", .{@divFloor(age_min, 60)}) catch "";
    return std.fmt.bufPrint(buf, "Updated {d} d ago", .{@divFloor(age_min, 24 * 60)}) catch "";
}

/// "Extra usage: off · 0.00 / 200.00 CAD used · Out of credits", only from
/// reported fields; credits without a currency are labelled as credits.
pub fn creditsText(buf: []u8, credits: UsageCredits) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    var sep: []const u8 = ": ";
    writer.writeAll(credits.label) catch return credits.label;
    if (credits.enabled) |enabled| {
        writer.print("{s}{s}", .{ sep, if (enabled) "on" else "off" }) catch {};
        sep = " · ";
    }
    if (credits.unlimited) {
        writer.print("{s}unlimited", .{sep}) catch {};
        sep = " · ";
    } else if (credits.balance) |balance| {
        writer.print("{s}", .{sep}) catch {};
        writeAmount(&writer, balance, credits.currency);
        writer.writeAll(" left") catch {};
        sep = " · ";
    } else if (credits.used) |used| {
        writer.print("{s}", .{sep}) catch {};
        if (credits.currency != null) writer.print("{d:.2}", .{used}) catch {} else writeAmount(&writer, used, null);
        if (credits.limit) |limit| {
            writer.writeAll(" / ") catch {};
            writeAmount(&writer, limit, credits.currency);
        } else if (credits.currency) |currency| writer.print(" {s}", .{currency}) catch {};
        writer.writeAll(" used") catch {};
        sep = " · ";
    }
    if (credits.note) |note| writer.print("{s}{s}", .{ sep, note }) catch {};
    return writer.buffered();
}

/// Money keeps two decimals and its currency; bare credits print as counted.
fn writeAmount(writer: *std.Io.Writer, value: f64, currency: ?[]const u8) void {
    if (currency) |code| {
        writer.print("{d:.2} {s}", .{ value, code }) catch {};
    } else {
        writer.print("{d}", .{value}) catch {};
    }
}

/// One line for providers without windows: their state, in plain words.
pub fn statusLine(provider: ProviderUsage) []const u8 {
    if (provider.message) |message| return message;
    if (std.mem.eql(u8, provider.status, Status.not_signed_in)) return "Not signed in.";
    if (std.mem.eql(u8, provider.status, Status.not_supported)) return "Limits are not available to Verde.";
    if (std.mem.eql(u8, provider.status, Status.unavailable)) return "No plan limits for this account.";
    if (std.mem.eql(u8, provider.status, Status.ok)) return "No limit windows reported.";
    return "Could not read usage.";
}

const Stamp = struct { weekday: u8, day: u8, month: u8, hour: u8, minute: u8, utc: bool };

/// Leading fields of C `struct tm`; the tail pads past every libc's
/// `tm_gmtoff` / `tm_zone` so `localtime_r` never writes out of bounds.
const CTm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tail: [32]u8,
};

extern "c" fn localtime_r(timer: *const std.c.time_t, result: *CTm) ?*CTm;
extern "c" fn _localtime64_s(result: *CTm, timer: *const i64) c_int;

fn localStamp(ms: i64) ?Stamp {
    if (!builtin.link_libc) return null;
    var tm: CTm = undefined;
    const seconds = @divFloor(ms, std.time.ms_per_s);
    if (builtin.os.tag == .windows) {
        const timer: i64 = seconds;
        if (_localtime64_s(&tm, &timer) != 0) return null;
    } else {
        const timer: std.c.time_t = std.math.cast(std.c.time_t, seconds) orelse return null;
        if (localtime_r(&timer, &tm) == null) return null;
    }
    return .{
        .weekday = @intCast(std.math.clamp(tm.tm_wday, 0, 6)),
        .day = @intCast(std.math.clamp(tm.tm_mday, 1, 31)),
        .month = @intCast(std.math.clamp(tm.tm_mon + 1, 1, 12)),
        .hour = @intCast(std.math.clamp(tm.tm_hour, 0, 23)),
        .minute = @intCast(std.math.clamp(tm.tm_min, 0, 59)),
        .utc = false,
    };
}

fn utcStamp(ms: i64) Stamp {
    const seconds: u64 = @intCast(@max(@divFloor(ms, std.time.ms_per_s), 0));
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = seconds };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch.getDaySeconds();
    return .{
        // 1970-01-01 was a Thursday.
        .weekday = @intCast(@mod(day.day + 4, 7)),
        .day = month_day.day_index + 1,
        .month = month_day.month.numeric(),
        .hour = day_seconds.getHoursIntoDay(),
        .minute = day_seconds.getMinutesIntoHour(),
        .utc = true,
    };
}

test "usage reset countdown rounds up to the minute and names days, hours, minutes" {
    var buf: [48]u8 = undefined;
    const now: i64 = 1_000_000;
    try std.testing.expectEqualStrings("resets in 3 h 12 m", resetCountdown(&buf, now, now + (3 * 60 + 12) * 60_000));
    try std.testing.expectEqualStrings("resets in 3 h 12 m", resetCountdown(&buf, now, now + (3 * 60 + 11) * 60_000 + 1));
    try std.testing.expectEqualStrings("resets in 2 d 4 h", resetCountdown(&buf, now, now + (52 * 60 + 30) * 60_000));
    try std.testing.expectEqualStrings("resets in 1 m", resetCountdown(&buf, now, now + 5_000));
    try std.testing.expectEqualStrings("resets soon", resetCountdown(&buf, now, now));
    try std.testing.expectEqualStrings("resets soon", resetCountdown(&buf, now, now - 60_000));
}

test "usage absolute reset time has a weekday, date, and 24-hour clock" {
    var buf: [48]u8 = undefined;
    const utc = utcStamp(1796230800195); // 2026-12-02T17:00:00Z, a Wednesday
    try std.testing.expectEqual(@as(u8, 3), utc.weekday);
    try std.testing.expectEqual(@as(u8, 2), utc.day);
    try std.testing.expectEqual(@as(u8, 12), utc.month);
    try std.testing.expectEqual(@as(u8, 17), utc.hour);
    const text = absoluteTime(&buf, 1796230800195);
    // Local zone varies by host; the shape does not.
    try std.testing.expect(std.mem.indexOf(u8, text, "Dec") != null or std.mem.indexOf(u8, text, "Nov") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, text, ':') != null);
}

test "usage percent, tone, and updated text use only reported numbers" {
    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("37% used", percentText(&buf, .{ .id = "a", .label = "A", .used_percent = 37 }));
    try std.testing.expectEqualStrings("41.5% used", percentText(&buf, .{ .id = "a", .label = "A", .used_percent = 41.5 }));
    try std.testing.expectEqualStrings("Usage unknown", percentText(&buf, .{ .id = "a", .label = "A" }));
    try std.testing.expectEqual(Tone.normal, windowTone(.{ .id = "a", .label = "A", .used_percent = 74 }));
    try std.testing.expectEqual(Tone.warning, windowTone(.{ .id = "a", .label = "A", .used_percent = 80 }));
    try std.testing.expectEqual(Tone.critical, windowTone(.{ .id = "a", .label = "A", .used_percent = 95 }));
    // The provider's own severity wins over Verde's tiers.
    try std.testing.expectEqual(Tone.normal, windowTone(.{ .id = "a", .label = "A", .used_percent = 95, .severity = "normal" }));
    try std.testing.expectEqual(Tone.warning, windowTone(.{ .id = "a", .label = "A", .used_percent = 10, .severity = "warning" }));
    try std.testing.expectEqual(@as(f32, 1.0), fillFraction(.{ .id = "a", .label = "A", .used_percent = 130 }));
    try std.testing.expectEqualStrings("Updated just now", updatedText(&buf, 100_000, 90_000));
    try std.testing.expectEqualStrings("Updated 4 m ago", updatedText(&buf, 4 * 60_000 + 5, 0 + 1));
    try std.testing.expectEqualStrings("Updated 2 h ago", updatedText(&buf, 2 * 3_600_000 + 10, 1));
    try std.testing.expectEqualStrings("Not read yet", updatedText(&buf, 5, 0));
}

test "usage credits text shows only the fields the provider reported" {
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Extra usage: off · 0.00 / 200.00 CAD used · Out of credits",
        creditsText(&buf, .{ .label = "Extra usage", .enabled = false, .used = 0, .limit = 200, .currency = "CAD", .note = "Out of credits" }),
    );
    try std.testing.expectEqualStrings("Credits: 62500 left", creditsText(&buf, .{ .label = "Credits", .balance = 62500 }));
    try std.testing.expectEqualStrings("Credits: unlimited", creditsText(&buf, .{ .label = "Credits", .unlimited = true }));
    try std.testing.expectEqualStrings("Credits", creditsText(&buf, .{ .label = "Credits" }));
}

test "usage status lines prefer the provider's message" {
    try std.testing.expectEqualStrings("Sign in first.", statusLine(.{ .provider = "codex", .label = "Codex", .status = Status.not_signed_in, .message = "Sign in first." }));
    try std.testing.expectEqualStrings("Not signed in.", statusLine(.{ .provider = "codex", .label = "Codex", .status = Status.not_signed_in }));
    try std.testing.expectEqualStrings("Could not read usage.", statusLine(.{ .provider = "x", .label = "X", .status = "future_state" }));
}

test "usage: a finished job replaces the shown result and a failure keeps it" {
    var state: State = .{};
    defer state.deinit();
    const ok = try allocator.create(Job);
    ok.* = .{ .arena = .init(allocator), .pref_path = "", .refresh = false };
    ok.result.generated_at_ms = 5;
    ok.done.store(true, .release);
    state.pending = ok;
    try std.testing.expect(state.poll(0, false));
    try std.testing.expectEqual(@as(i64, 5), state.generatedAt());
    try std.testing.expect(!state.loading());

    const failed = try allocator.create(Job);
    failed.* = .{ .arena = .init(allocator), .pref_path = "", .refresh = true, .failure = "Could not reach the Verde daemon." };
    failed.done.store(true, .release);
    state.pending = failed;
    try std.testing.expect(state.poll(0, false));
    try std.testing.expectEqual(@as(i64, 5), state.generatedAt());
    try std.testing.expectEqualStrings("Could not reach the Verde daemon.", state.failure.?);
    // A visible page asks for one redraw per minute.
    try std.testing.expect(state.poll(60_000, true));
    try std.testing.expect(!state.poll(61_000, true));
}
