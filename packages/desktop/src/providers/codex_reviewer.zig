//! Makes sure that a person answers approval requests in a supervised Codex
//! chat. Verde names the user with every conversation and turn, and sends no
//! prompt until Codex confirmed it. Chats with full access don't need this.

const std = @import("std");

/// Whether `/review` runs with the conversation's current access. Before 0.179,
/// the oldest version this was tried with, it can be the one the conversation
/// was loaded with, and Codex doesn't say so.
pub fn reviewFollowsAccess(allocator: std.mem.Allocator, payload: []const u8) bool {
    const version = serverVersion(allocator, payload) orelse return false;
    return version.major != 0 or version.minor >= 179;
}

/// `payload` is the answer to `initialize`. Its user agent starts with
/// `<our client name>/<version> (`.
fn serverVersion(allocator: std.mem.Allocator, payload: []const u8) ?struct { major: usize, minor: usize } {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return null;
    defer parsed.deinit();
    const agent = string(field(parsed.value, "userAgent")) orelse return null;
    const slash = std.mem.indexOfScalar(u8, agent, '/') orelse return null;
    const rest = agent[slash + 1 ..];
    const version = std.SemanticVersion.parse(rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len]) catch return null;
    return .{ .major = version.major, .minor = version.minor };
}

/// What to expect of this Codex, by the version `initialize` names.
pub const Support = enum {
    /// Nothing to confirm: only a person can answer.
    none,
    /// It can't confirm who decides.
    silent,
    /// It must say who decides. Also every version that can't be told.
    answers,
};

/// What `thread/start` and `thread/resume` answered.
pub const Answer = struct {
    /// A person decides.
    person: bool = false,
    /// The conversation may ask at all: its policy isn't `never`.
    asks: bool = true,
    /// It may do more than a supervised chat allows.
    unlimited: bool = false,
    /// One of its turns is running.
    running: bool = false,
};

pub const Refusal = error{
    CodexReviewerNotConfirmed,
    CodexReviewerForced,
    CodexReviewerTooOld,
    CodexReviewerForApps,
    CodexReviewerTookOver,
    CodexProjectBusy,
    CodexProjectStays,
    CodexProjectUnknown,
    CodexProjectTooOld,
    CodexProjectUnanswered,
    CodexGoalNotPaused,
    CodexStillUnlimited,
    CodexChatBusy,
    CodexChatSwitching,
    CodexChatLowered,
    CodexChatAccessUnknown,
    CodexNotAllEnded,
    CodexCannotEnd,
    CodexFullAccessRuns,
    CodexFullAccessUnclear,
};

pub fn refusalText(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.CodexReviewerNotConfirmed => "Not sent. This chat is supervised, but Codex didn't confirm that you are the one who answers its approval requests. Nothing was run. Update Codex and Verde, then send again.",
        error.CodexReviewerForced => "Not sent. This chat is supervised, but your organization's Codex settings let Codex's automatic reviewer answer approval requests instead of you. Nothing was run. Ask whoever manages those settings to allow \"user\" as the approvals reviewer, or use another provider for this chat. If the rule covers only some models, another model works too.",
        error.CodexReviewerTooOld => "Not sent. This chat is supervised, but this version of Codex can't confirm that you are the one who answers its approval requests. Nothing was run. Update Codex, then send again.",
        error.CodexReviewerForApps => "Not sent. This chat is supervised, but your Codex settings let its automatic reviewer answer for at least one app. Nothing was run. In Codex's config.toml, remove approvals_reviewer under [apps] or set it to \"user\", then send again.",
        error.CodexReviewerTookOver => "Stopped. While this supervised chat was working, Codex handed your approval requests to its automatic reviewer. A command or tool may have run without your answer, so check what changed. Update Codex and Verde before you send again.",
        error.CodexProjectBusy => "Not sent. This supervised chat was opened with the project's own Codex settings, which could approve commands or start programs without asking you. Verde can't leave them out while something this chat started is still running. Stop it or let it finish, then send again. You can also start a new chat or give this one full access.",
        error.CodexProjectStays => "Not sent. This supervised chat was opened with the project's own Codex settings, which could approve commands or start programs without asking you, and this version of Codex can't leave them out of a chat that is already open. Start a new chat or give this one full access. After a restart of Verde, this chat can go on.",
        error.CodexProjectUnknown => "Not sent. Verde can't tell whether this supervised chat was opened with the project's own Codex settings, which could approve commands or start programs without asking you. Start a new chat or give this one full access. After a restart of Verde, this chat can go on.",
        error.CodexProjectTooOld => "Not sent. This project has its own Codex settings, which could approve commands or start programs without asking you, and this version of Codex can't leave them out of supervised chats. Update Codex, then send again. You can also give this chat full access.",
        error.CodexProjectUnanswered => "Not sent. Codex didn't answer in time, so Verde couldn't check whether this project's own Codex settings are left out of this supervised chat. Wait a moment and send again. Or give this chat full access.",
        error.CodexGoalNotPaused => "Not sent. This chat is supervised, but Codex is still working towards a goal by itself, and didn't pause it. Use /goal clear, then send again.",
        error.CodexStillUnlimited => "Not sent. This chat is supervised now, but Codex is still working on something it began with full access. Send again when that is done.",
        error.CodexChatBusy => "This chat is still working with full access. Wait until it's done, or stop it, then send the command again.",
        error.CodexChatSwitching => "This chat is just switching to supervised. Send the command again in a moment.",
        // For a command. A message goes out supervised instead.
        error.CodexChatLowered => "This chat is supervised now. The command wasn't run.",
        error.CodexChatAccessUnknown => "Verde couldn't read this chat's access. The command wasn't run.",
        error.CodexNotAllEnded => "Not sent. Before this chat goes on supervised, Verde has to end what it started with full access, and that didn't work in time. Something may still be running with full access. Wait a moment and send again, or start a new chat.",
        error.CodexCannotEnd => "Not sent. Something this chat started with full access may still be running, and Codex can't end it. To end it, run `verde daemon restart --force` in a terminal outside Verde, then send the message again. That restarts Verde's background service and also ends all running chats and terminals.",
        // For a device limited to supervised work. Nothing is ended for it.
        error.CodexFullAccessRuns => "Not sent. Something in this chat is still running with full access. Wait until it's done, or send this from a device with full access.",
        error.CodexFullAccessUnclear => "Not sent. Verde can't tell whether something in this chat is still running with full access. Try again in a moment, or send this from a device with full access. If it stays like this, update Codex on the computer.",
        else => null,
    };
}

/// Whether `text` tells such a device that it has to wait.
pub fn isWait(text: []const u8) bool {
    for ([_]anyerror{ error.CodexFullAccessRuns, error.CodexFullAccessUnclear }) |err| if (std.mem.eql(u8, text, refusalText(err).?)) return true;
    return false;
}

/// `payload` is the answer to `initialize`.
pub fn support(allocator: std.mem.Allocator, payload: []const u8) Support {
    const minor = minorVersion(allocator, payload) orelse return .answers;
    if (minor >= 115) return .answers;
    return if (minor >= 113) .silent else .none;
}

/// The 180 in 0.180.0. Null for 1.0 and later, and where it can't be told.
pub fn minorVersion(allocator: std.mem.Allocator, payload: []const u8) ?u64 {
    const version = serverVersion(allocator, payload) orelse return null;
    // A local build calls itself 0.0.0.
    return if (version.major != 0 or version.minor == 0) null else version.minor;
}

/// `result` is what `thread/start` or `thread/resume` answered.
pub fn answer(result: std.json.Value) Answer {
    const policy = string(field(result, "approvalPolicy")) orelse "";
    const asks = !std.mem.eql(u8, policy, "never");
    return .{
        .person = isPerson(field(result, "approvalsReviewer")),
        .asks = asks,
        .unlimited = !asks or typeIs(field(result, "sandbox"), "dangerFullAccess"),
        .running = typeIs(field(field(result, "thread") orelse .null, "status"), "active"),
    };
}

/// The goal a notification says Codex works towards from now on, by its
/// conversation: when a turn ends, Codex begins the next one by itself.
pub fn goalStarted(message: std.json.Value) ?[]const u8 {
    if (!std.mem.eql(u8, string(field(message, "method")) orelse return null, "thread/goal/updated")) return null;
    const params = field(message, "params") orelse return null;
    return if (goalIsActive(params)) string(field(params, "threadId")) else null;
}

/// `result` is what `thread/goal/get` answered.
pub fn goalIsActive(result: std.json.Value) bool {
    const goal = field(result, "goal") orelse return false;
    return std.mem.eql(u8, string(field(goal, "status")) orelse return false, "active");
}

fn typeIs(value: ?std.json.Value, name: []const u8) bool {
    return std.mem.eql(u8, string(field(value orelse return false, "type")) orelse return false, name);
}

/// Whether an organization's rules, as `configRequirements/read` answered,
/// leave only the automatic reviewer, for every model or for some.
pub fn organizationForces(result: std.json.Value) bool {
    const rules = field(result, "requirements") orelse return false;
    if (field(rules, "allowedApprovalsReviewers")) |allowed| if (allowed == .array) {
        for (allowed.array.items) |reviewer| {
            if (isPerson(reviewer)) break;
        } else return true;
    };
    const models = field(field(rules, "autoReview") orelse return false, "requiredOnModels") orelse return false;
    return models == .array and models.array.items.len != 0;
}

/// Whether an app of Codex's own names someone else than the user, at any level
/// below `apps`. `result` is what `config/read` answered.
pub fn appsDiffer(result: std.json.Value) bool {
    const apps = field(field(result, "config") orelse return false, "apps") orelse return false;
    return namesOther(apps);
}

fn namesOther(value: std.json.Value) bool {
    if (value != .object) return false;
    var entries = value.object.iterator();
    while (entries.next()) |entry| {
        const reviewer = entry.value_ptr.*;
        // An app may be called that.
        if (std.mem.eql(u8, entry.key_ptr.*, "approvals_reviewer") and reviewer != .object) {
            if (reviewer != .null and !isPerson(reviewer)) return true;
        } else if (namesOther(reviewer)) return true;
    }
    return false;
}

/// Codex's reasons to refuse a request because of the reviewer it names.
pub fn refusedFor(message: []const u8) ?Refusal {
    const says = struct {
        fn says(text: []const u8, part: []const u8) bool {
            return std.mem.indexOf(u8, text, part) != null;
        }
    }.says;
    if (says(message, "need to use auto review")) return error.CodexReviewerForced;
    if (!says(message, "approvals_reviewer") and !says(message, "approvalsReviewer")) return null;
    return if (says(message, "not in the allowed set")) error.CodexReviewerForced else error.CodexReviewerNotConfirmed;
}

/// A turn that no longer asks a person, if that is what a notification says.
pub const TakenOver = struct { thread_id: ?[]const u8 = null, turn_id: ?[]const u8 = null };

/// Reviews count for every conversation of the connection: the others are
/// sub-agents.
pub fn takenOver(message: std.json.Value, thread_id: []const u8) ?TakenOver {
    const method = string(field(message, "method")) orelse return null;
    const params = field(message, "params") orelse return null;
    const about = string(field(params, "threadId"));
    if (std.mem.indexOf(u8, method, "autoApprovalReview/") != null)
        return .{ .thread_id = about, .turn_id = string(field(params, "turnId")) };
    if (!std.mem.eql(u8, method, "thread/settings/updated")) return null;
    if (!std.mem.eql(u8, about orelse return null, thread_id)) return null;
    const settings = field(params, "threadSettings") orelse return null;
    const now = answer(settings);
    return if (now.asks and !now.person) .{} else null;
}

fn isPerson(value: ?std.json.Value) bool {
    return std.mem.eql(u8, string(value) orelse return false, "user");
}

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(name) else null;
}

fn string(value: ?std.json.Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string) present.string else null;
}

test "which Codex versions have to say who decides" {
    for ([_]struct { []const u8, Support }{
        .{ "{\"userAgent\":\"editorts_native/0.112.0 (Arch) x\"}", .none },
        .{ "{\"userAgent\":\"editorts_native/0.113.0-alpha.2 (Arch) x\"}", .silent },
        .{ "{\"userAgent\":\"editorts_native/0.114.0 (Arch) x\"}", .silent },
        .{ "{\"userAgent\":\"editorts_native/0.115.0 (Arch) x\"}", .answers },
        .{ "{\"userAgent\":\"editorts_native/0.146.0 (Arch) x\"}", .answers },
        .{ "{\"userAgent\":\"editorts_native/1.0.0 (Arch) x\"}", .answers },
        .{ "{\"userAgent\":\"editorts_native/0.0.0 (Arch) x\"}", .answers },
        .{ "{\"userAgent\":\"editorts_native\"}", .answers },
        .{ "{}", .answers },
        .{ "?", .answers },
    }) |case| try std.testing.expectEqual(case[1], support(std.testing.allocator, case[0]));
}

test "which Codex versions review with the conversation's current access" {
    for ([_]struct { []const u8, bool }{
        .{ "0.146.0", false }, .{ "0.178.9", false }, .{ "0.179.0", true }, .{ "0.180.0", true }, .{ "1.0.0", true },
        // A local build doesn't say what it is.
        .{ "0.0.0", false },   .{ "x", false },
    }) |case| {
        var buffer: [80]u8 = undefined;
        const payload = try std.fmt.bufPrint(&buffer, "{{\"userAgent\":\"editorts_native/{s} (Arch) x\"}}", .{case[0]});
        try std.testing.expectEqual(case[1], reviewFollowsAccess(std.testing.allocator, payload));
    }
}

test "what a conversation may do and whether it works" {
    for ([_]struct { []const u8, bool, bool }{
        .{ "{\"approvalPolicy\":\"on-request\",\"sandbox\":{\"type\":\"workspaceWrite\"},\"thread\":{\"status\":{\"type\":\"idle\"}}}", false, false },
        .{ "{\"approvalPolicy\":\"never\",\"sandbox\":{\"type\":\"dangerFullAccess\"},\"thread\":{\"status\":{\"type\":\"active\",\"activeFlags\":[]}}}", true, true },
        .{ "{\"approvalPolicy\":\"on-request\",\"sandbox\":{\"type\":\"dangerFullAccess\"}}", true, false },
        .{ "{\"approvalPolicy\":\"never\",\"sandbox\":{\"type\":\"workspaceWrite\"}}", true, false },
        .{ "{}", false, false },
    }) |case| {
        const parsed = try testParsed(case[0]);
        defer parsed.deinit();
        const now = answer(parsed.value);
        try std.testing.expectEqual(case[1], now.unlimited);
        try std.testing.expectEqual(case[2], now.running);
    }
}

test "a goal Codex starts to work towards is recognised" {
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "{\"method\":\"thread/goal/updated\",\"params\":{\"threadId\":\"a\",\"goal\":{\"status\":\"active\"}}}", "a" },
        .{ "{\"method\":\"thread/goal/updated\",\"params\":{\"threadId\":\"a\",\"goal\":{\"status\":\"paused\"}}}", null },
        .{ "{\"method\":\"thread/goal/cleared\",\"params\":{\"threadId\":\"a\"}}", null },
        .{ "{\"id\":1,\"result\":{\"goal\":{\"status\":\"active\"}}}", null },
    }) |case| {
        const parsed = try testParsed(case[0]);
        defer parsed.deinit();
        if (case[1]) |id| try std.testing.expectEqualStrings(id, goalStarted(parsed.value).?) else try std.testing.expect(goalStarted(parsed.value) == null);
    }
}

fn testParsed(json: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
}

test "an organization's rules and an app's own reviewer are recognised" {
    for ([_]struct { []const u8, bool }{
        .{ "{\"requirements\":null}", false },
        .{ "{\"requirements\":{\"allowedApprovalsReviewers\":null,\"autoReview\":null}}", false },
        .{ "{\"requirements\":{\"allowedApprovalsReviewers\":[\"auto_review\",\"user\"]}}", false },
        .{ "{\"requirements\":{\"allowedApprovalsReviewers\":[\"auto_review\"]}}", true },
        .{ "{\"requirements\":{\"autoReview\":{\"requiredOnModels\":[\"m\"]}}}", true },
    }) |case| {
        const parsed = try testParsed(case[0]);
        defer parsed.deinit();
        try std.testing.expectEqual(case[1], organizationForces(parsed.value));
    }
    for ([_]struct { []const u8, bool }{
        .{ "{\"config\":{\"approvals_reviewer\":\"auto_review\",\"apps\":null}}", false },
        .{ "{\"config\":{\"apps\":{\"_default\":null,\"x\":{\"approvals_reviewer\":null}}}}", false },
        .{ "{\"config\":{\"apps\":{\"x\":{\"approvals_reviewer\":\"user\"}}}}", false },
        .{ "{\"config\":{\"apps\":{\"_default\":{\"approvals_reviewer\":\"auto_review\"}}}}", true },
        .{ "{\"config\":{\"apps\":{\"x\":{\"tools\":{\"y\":{\"approvals_reviewer\":\"auto_review\"}}}}}}", true },
    }) |case| {
        const parsed = try testParsed(case[0]);
        defer parsed.deinit();
        try std.testing.expectEqual(case[1], appsDiffer(parsed.value));
    }
}

test "Codex's own refusals of the reviewer are told apart from other errors" {
    // As Codex words them.
    try std.testing.expectEqual(error.CodexReviewerForced, refusedFor("invalid thread settings override: invalid value for `approvals_reviewer`: `User` is not in the allowed set [AutoReview] (set by /etc/codex/requirements.toml)").?);
    try std.testing.expectEqual(error.CodexReviewerForced, refusedFor("invalid thread settings override: To use model `m`, you need to use auto review.").?);
    try std.testing.expectEqual(error.CodexReviewerNotConfirmed, refusedFor("Invalid request: unknown field `approvalsReviewer`").?);
    try std.testing.expectEqual(null, refusedFor("thread not found"));
}
