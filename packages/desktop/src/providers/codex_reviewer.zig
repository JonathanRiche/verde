//! Makes sure that a person answers approval requests in a supervised Codex
//! chat. Verde names the user with every conversation and turn, and sends no
//! prompt until Codex confirmed it. Chats with full access don't need this.

const std = @import("std");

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
        else => null,
    };
}

/// `payload` is the answer to `initialize`.
pub fn support(allocator: std.mem.Allocator, payload: []const u8) Support {
    const minor = minorVersion(allocator, payload) orelse return .answers;
    if (minor >= 115) return .answers;
    return if (minor >= 113) .silent else .none;
}

/// The 180 in 0.180.0. Null for 1.0 and later, and where it can't be told.
/// `payload` is the answer to `initialize`. Its user agent starts with
/// `<our client name>/<version> (`.
pub fn minorVersion(allocator: std.mem.Allocator, payload: []const u8) ?u64 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return null;
    defer parsed.deinit();
    const agent = string(field(parsed.value, "userAgent")) orelse return null;
    const slash = std.mem.indexOfScalar(u8, agent, '/') orelse return null;
    const rest = agent[slash + 1 ..];
    const version = std.SemanticVersion.parse(rest[0 .. std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len]) catch return null;
    // A local build calls itself 0.0.0.
    return if (version.major != 0 or version.minor == 0) null else version.minor;
}

/// `result` is what `thread/start` or `thread/resume` answered.
pub fn answer(result: std.json.Value) Answer {
    const policy = string(field(result, "approvalPolicy")) orelse "";
    return .{
        .person = isPerson(field(result, "approvalsReviewer")),
        .asks = !std.mem.eql(u8, policy, "never"),
    };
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
