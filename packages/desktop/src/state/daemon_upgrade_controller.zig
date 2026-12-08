//! Desktop side of a deferred session-daemon upgrade.
//!
//! When a new Verde starts against an older daemon that still runs terminals
//! or turns, `daemon/client.zig` keeps using that daemon and remembers the
//! refused drain (`pendingUpgrade`). This controller turns that into the
//! composer notice and its "Restart now" action, which ends the old daemon's
//! work through `daemon_client.restartDaemon` on a background thread. It
//! never ends anything without that explicit request.

const std = @import("std");
const daemon_client = @import("../daemon/client.zig");

const log = std.log.scoped(.daemon_upgrade);

pub const NOTICE_TITLE = "Verde was updated. Some new features need the background service to restart.";
pub const NOTICE_BODY = "It restarts by itself when your terminals and running turns finish.";
pub const RESTART_LABEL = "Restart now";
pub const CONFIRM_RESTART_LABEL = "Confirm restart";
pub const RESTARTING_LABEL = "Restarting…";
pub const LATER_LABEL = "Later";

const RestartJob = struct {
    allocator: std.mem.Allocator,
    pref_path: []u8,
    exe_path: []u8,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),
    report: ?daemon_client.RestartReport = null,
    failure: ?anyerror = null,

    fn run(self: *RestartJob) void {
        if (daemon_client.restartDaemon(self.allocator, self.pref_path, self.exe_path, .{ .force = true })) |report| {
            self.report = report;
        } else |err| {
            self.failure = err;
        }
        self.done.store(true, .release);
    }

    fn destroy(self: *RestartJob) void {
        if (self.thread) |thread| thread.join();
        self.allocator.free(self.pref_path);
        self.allocator.free(self.exe_path);
        self.allocator.destroy(self);
    }
};

pub const Controller = struct {
    /// "Later" hides the notice for this daemon process until Verde restarts
    /// or a different old daemon is found; gated features keep their reason.
    dismissed_pid: ?usize = null,
    /// Also tracks dismissal when the pending upgrade record has `daemon_pid == null`.
    dismissed_unknown_pid: bool = false,
    /// Two-step confirmation when restarting would end running terminals/turns.
    confirm_restart: bool = false,
    job: ?*RestartJob = null,

    pub fn deinit(self: *Controller) void {
        if (self.job) |job| job.destroy();
        self.job = null;
    }
};

/// What the composer notice shows this frame.
pub const Notice = struct {
    pending: daemon_client.PendingUpgrade,
    restarting: bool,
    confirming: bool = false,
};

/// Pure visibility rule: shown while an upgrade is pending and not dismissed
/// for that daemon, and always while a restart the user asked for runs.
pub fn noticeVisible(pending: ?daemon_client.PendingUpgrade, dismissed_pid: ?usize, dismissed_unknown_pid: bool, restarting: bool) bool {
    const value = pending orelse return restarting;
    if (restarting) return true;
    if (value.daemon_pid) |pid| {
        if (dismissed_pid != null and dismissed_pid.? == pid) return false;
    } else if (dismissed_unknown_pid) {
        return false;
    }
    return true;
}

pub fn notice(self: anytype) ?Notice {
    const restarting = self.daemon_upgrade_controller.job != null;
    const pending = daemon_client.pendingUpgrade(self.storage.pref_path);
    if (!noticeVisible(pending, self.daemon_upgrade_controller.dismissed_pid, self.daemon_upgrade_controller.dismissed_unknown_pid, restarting)) return null;
    return .{
        .pending = pending orelse .{ .reason = .protocol, .daemon_pid = null, .daemon_protocol = 0, .since_ms = 0, .next_check_ms = 0 },
        .restarting = restarting,
        .confirming = self.daemon_upgrade_controller.confirm_restart and !restarting,
    };
}

/// True when the palette command may offer a restart.
pub fn restartAvailable(self: anytype) bool {
    if (self.daemon_upgrade_controller.job != null) return false;
    return daemon_client.pendingUpgrade(self.storage.pref_path) != null;
}

pub fn dismissNotice(self: anytype) void {
    const pending = daemon_client.pendingUpgrade(self.storage.pref_path) orelse {
        self.daemon_upgrade_controller.confirm_restart = false;
        self.markDirty();
        return;
    };
    self.daemon_upgrade_controller.confirm_restart = false;
    if (pending.daemon_pid) |pid| {
        self.daemon_upgrade_controller.dismissed_pid = pid;
        self.daemon_upgrade_controller.dismissed_unknown_pid = false;
    } else {
        self.daemon_upgrade_controller.dismissed_unknown_pid = true;
    }
    self.markDirty();
}

/// Starts the forced restart. When terminals, turns, or processes are running,
/// the first click arms a confirmation step so a single misclick never kills work.
pub fn restartNow(self: anytype) void {
    if (self.daemon_upgrade_controller.job != null) return;
    if (daemon_client.pendingUpgrade(self.storage.pref_path)) |pending| {
        const has_blocking = pending.blocking.running_sessions > 0 or pending.blocking.keep_alive_turns > 0 or pending.blocking.managed_processes > 0;
        if (has_blocking and !self.daemon_upgrade_controller.confirm_restart) {
            self.daemon_upgrade_controller.confirm_restart = true;
            self.markDirty();
            return;
        }
    }
    self.daemon_upgrade_controller.confirm_restart = false;
    const allocator = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const exe_path = std.process.executablePathAlloc(threaded.io(), allocator) catch {
        self.setSidebarNotice("Could not restart the background service.");
        return;
    };
    const job = allocator.create(RestartJob) catch {
        allocator.free(exe_path);
        self.setSidebarNotice("Could not restart the background service.");
        return;
    };
    job.* = .{
        .allocator = allocator,
        .pref_path = allocator.dupe(u8, self.storage.pref_path) catch {
            allocator.free(exe_path);
            allocator.destroy(job);
            self.setSidebarNotice("Could not restart the background service.");
            return;
        },
        .exe_path = exe_path,
    };
    job.thread = std.Thread.spawn(.{}, RestartJob.run, .{job}) catch {
        job.destroy();
        self.setSidebarNotice("Could not restart the background service.");
        return;
    };
    self.daemon_upgrade_controller.job = job;
    log.info("user requested background service restart", .{});
    self.setSidebarNotice("Restarting the background service…");
    self.markDirty();
}

/// Per-frame: finishes a restart job. Returns true when something changed.
pub fn poll(self: anytype) bool {
    const job = self.daemon_upgrade_controller.job orelse return false;
    if (!job.done.load(.acquire)) return false;
    self.daemon_upgrade_controller.job = null;
    defer job.destroy();
    var buffer: [256]u8 = undefined;
    self.setSidebarNotice(restartOutcomeText(&buffer, job.report, job.failure));
    self.daemon_upgrade_controller.dismissed_pid = null;
    self.daemon_upgrade_controller.dismissed_unknown_pid = false;
    self.daemon_upgrade_controller.confirm_restart = false;
    self.markDirty();
    return true;
}

/// "Restart now ends 2 terminals and 1 running turn." Empty when nothing runs.
pub fn restartWarningText(buffer: []u8, blocking: daemon_client.BlockingWork) []const u8 {
    const terminals = blocking.running_sessions;
    const turns = blocking.keep_alive_turns;
    const processes = blocking.managed_processes;
    var writer: std.Io.Writer = .fixed(buffer);
    writer.writeAll("Restart now ends ") catch return "Restart now ends running terminals and turns.";
    var parts: usize = 0;
    const items = [_]struct { count: usize, one: []const u8, many: []const u8 }{
        .{ .count = terminals, .one = "terminal", .many = "terminals" },
        .{ .count = turns, .one = "running turn", .many = "running turns" },
        .{ .count = processes, .one = "managed process", .many = "managed processes" },
    };
    var total: usize = 0;
    for (items) |item| {
        if (item.count != 0) total += 1;
    }
    if (total == 0) return "";
    for (items) |item| {
        if (item.count == 0) continue;
        parts += 1;
        if (parts > 1) writer.writeAll(if (parts == total) " and " else ", ") catch {};
        writer.print("{d} {s}", .{ item.count, if (item.count == 1) item.one else item.many }) catch {};
    }
    writer.writeAll(".") catch {};
    return writer.buffered();
}

fn restartOutcomeText(buffer: []u8, report: ?daemon_client.RestartReport, failure: ?anyerror) []const u8 {
    if (failure) |err| {
        log.warn("background service restart failed: {s}", .{@errorName(err)});
        return "Could not restart the background service. Run `verde daemon restart --force` for details.";
    }
    const value = report orelse return "Could not restart the background service.";
    if (value.restarted) return "Background service restarted. New features are ready.";
    return std.fmt.bufPrint(buffer, "The background service did not restart in time ({d} terminals, {d} turns still running).", .{
        value.blocking.running_sessions,
        value.blocking.keep_alive_turns,
    }) catch "The background service did not restart in time.";
}

test "notice shows while pending, hides for a dismissed daemon, returns for a new one" {
    const pending: daemon_client.PendingUpgrade = .{
        .reason = .protocol,
        .daemon_pid = 41,
        .daemon_protocol = 28,
        .since_ms = 1,
        .next_check_ms = 2,
    };
    try std.testing.expect(!noticeVisible(null, null, false, false));
    try std.testing.expect(noticeVisible(pending, null, false, false));
    try std.testing.expect(!noticeVisible(pending, 41, false, false));
    try std.testing.expect(noticeVisible(pending, 40, false, false));
    // Dismissal also works when daemon_pid is null, and clears once a real pid arrives.
    const unknown_pid: daemon_client.PendingUpgrade = .{ .reason = .protocol, .daemon_pid = null, .daemon_protocol = 28, .since_ms = 1, .next_check_ms = 2 };
    try std.testing.expect(noticeVisible(unknown_pid, null, false, false));
    try std.testing.expect(!noticeVisible(unknown_pid, null, true, false));
    try std.testing.expect(noticeVisible(pending, null, true, false));
    // A requested restart stays visible until it finishes.
    try std.testing.expect(noticeVisible(pending, 41, false, true));
    try std.testing.expect(noticeVisible(null, null, false, true));
}

test "restart warning names exactly what ends" {
    var buffer: [160]u8 = undefined;
    try std.testing.expectEqualStrings("", restartWarningText(&buffer, .{}));
    try std.testing.expectEqualStrings("Restart now ends 1 terminal.", restartWarningText(&buffer, .{ .running_sessions = 1 }));
    try std.testing.expectEqualStrings(
        "Restart now ends 2 terminals and 1 running turn.",
        restartWarningText(&buffer, .{ .running_sessions = 2, .keep_alive_turns = 1 }),
    );
    try std.testing.expectEqualStrings(
        "Restart now ends 3 terminals, 2 running turns and 1 managed process.",
        restartWarningText(&buffer, .{ .running_sessions = 3, .keep_alive_turns = 2, .managed_processes = 1 }),
    );
}

test "restart outcome text" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Background service restarted. New features are ready.",
        restartOutcomeText(&buffer, .{ .restarted = true }, null),
    );
    try std.testing.expect(std.mem.startsWith(u8, restartOutcomeText(&buffer, null, error.SessionDaemonUnavailable), "Could not restart"));
    try std.testing.expect(std.mem.indexOf(u8, restartOutcomeText(&buffer, .{ .blocking = .{ .running_sessions = 1 } }, null), "1 terminals") != null);
}
