//! Which access level a chat gets when an agent opens it: at most the level of
//! the running turn that opens it. Known gaps are named at the end.
//!
//! - A person opens chats as before, and nothing here applies. Who counts as
//!   one is decided like for approvals (approval_policy.zig).
//! - A chat proven to be the caller (chat_keys.zig, caller_token.zig) gives the
//!   level its running turn has, which may be lower than the one saved with it.
//! - A key that proves nothing (any more) gives supervised.
//! - An agent that has no key to show says which run it belongs to
//!   (platform/agent_runs.zig) and gives the level of that. A run nobody knows
//!   gives supervised. For a command, the running chats count as well.
//! - One that Verde didn't start gives the lowest level among the running chats
//!   without a key, and full access when there is none. A tool call that doesn't
//!   say whether Verde started it gives the lowest among all of them.
//! - An agent may ask for less, never for more.
//! - Verde can't make every provider's agent ask before it acts. A chat that
//!   would have to be supervised is not opened with one of the others.
//! - A schedule keeps its level for good, so only an agent that is proven, or
//!   that asks for it, makes one supervised (schedules.zig). The user can
//!   always change that.
//!
//! What a supervised chat writes into one with full access is up to
//! action_gate.zig. What a supervised chat left running keeps its level once the
//! turn has ended: Codex and OpenCode name the conversation of a call, and an
//! agent's process says what its turn had (`saidAccess` in
//! terminal/sessionizer.zig). An agent posing as a person is not covered
//! (approval_policy.zig says how).

const std = @import("std");
const provider_types = @import("../providers/types.zig");
const usage = @import("../providers/usage.zig");
const access_protocol = @import("headless").access_protocol;

pub const Level = @import("../chat/send_runner.zig").AccessMode;

/// The optional request field naming the level asked for, and the result field
/// naming the level given.
pub const FIELD = "access_mode";
/// The result field saying why, for the agent to pass on.
pub const NOTE_FIELD = "access_note";

pub const REFUSAL_CODE = "access_denied";
/// Instead of the reason when the sender can't be known for that.
pub const SENDER_ENDED = "Nothing was done: the program that sent this had already ended, so Verde can't tell whose it was. Send it again and wait for the answer.";
pub const INVALID = "access_mode must be supervised or full_access";
/// An agent can lower a chat's level, never raise it.
pub const RAISE_REFUSAL = "This chat is supervised, and only the user can give it full access. Nothing changed.";

/// A supervised companion doesn't move to an agent that acts without asking.
pub const BRAIN_REFUSAL = "This companion is supervised, and that agent never asks before it acts. Give the companion full access first, or pick another agent.";

/// Instead of going on after a restart, in a chat that is supervised by now.
pub fn notResumedAlloc(allocator: std.mem.Allocator, provider: []const u8) ![]u8 {
    const known = std.meta.stringToEnum(provider_types.Provider, provider);
    const name = if (known == null or known == .custom_acp) "this agent" else usage.providerLabel(known.?);
    return std.fmt.allocPrint(allocator, "This wasn't continued after the restart. The chat is supervised, and Verde can't make {s} ask before it acts. To go on, give the chat full access and send a message, or use another agent.", .{name});
}

pub fn lower(a: Level, b: Level) Level {
    return if (a == .supervised or b == .supervised) .supervised else .full_access;
}

/// A saved chat without a level has full access.
pub fn parse(text: ?[]const u8) error{InvalidParams}!?Level {
    return std.meta.stringToEnum(Level, text orelse return null) orelse error.InvalidParams;
}

/// Whether this provider's agent can be made to ask at all. When it asks is up
/// to the agent: Codex works in its sandbox without asking, and never asks for
/// Verde's own tools (action_gate.zig). OpenCode asks in a supervised chat
/// (providers/opencode.zig), but isn't offered to agents for one yet. Pi has no
/// approvals at all, and what a custom agent does is up to that agent.
pub fn asksFirst(provider: provider_types.Provider) bool {
    return switch (provider) {
        .claude, .codex, .cursor, .grok, .antigravity, .fx, .muse => true,
        .opencode, .pi, .custom_acp => false,
    };
}

/// Those above, and OpenCode under the rules Verde gives it.
pub const asksWhenSupervised = access_protocol.asksWhenSupervised;

pub fn asksFirstNamed(provider: []const u8) bool {
    return asksFirst(std.meta.stringToEnum(provider_types.Provider, provider) orelse return false);
}

pub const Reason = enum {
    /// The chat that opens it has this level.
    opener,
    /// The key sent along is not that of a running chat.
    unknown_key,
    /// No proof, and this is the lowest level it could have.
    unproven,

    /// Why it is `level`, to follow a comma.
    pub fn sentence(self: Reason, level: Level) []const u8 {
        return switch (self) {
            .opener => switch (level) {
                .full_access => "like the chat that asked",
                .supervised => "because the chat that asked is supervised",
            },
            .unknown_key => "because the turn that asked is over or unknown",
            .unproven => switch (level) {
                .full_access => "because Verde can't tell which chat asked, and no chat it could be is supervised",
                .supervised => "because Verde can't tell which chat asked, and a supervised chat it could be is running",
            },
        };
    }
};

/// The most a new chat may get, and why. Kept with a call that waits for the
/// user (kept_open.zig).
pub const Limit = struct {
    level: Level,
    reason: Reason,
    /// Verde's own `verde` entry would have said which run the call belongs to.
    not_said: bool = false,

    /// Ends a text about a level that is only a guess: how to be told apart.
    fn hint(self: Limit) []const u8 {
        return if (self.level == .supervised and self.not_said) " So that Verde can tell, use the `verde` entry that Verde installs (Settings) in this agent's configuration." else "";
    }

    /// Begins the way out in a refusal: a level that is only a guess passes.
    fn retry(self: Limit) []const u8 {
        return if (self.level == .supervised and self.reason == .unproven) "try again when that chat has ended, " else "";
    }
};

pub const ASKING_PROVIDERS = "claude, codex, cursor, grok, antigravity, fx or muse";

pub const Grant = struct {
    level: Level,
    /// Why, for the caller's result.
    note: []const u8,
    /// Whether the level has to be written down: a chat without one has full
    /// access, and stays without one unless somebody named it.
    named: bool,
    /// Supervised only because Verde can't tell who opens it: the person has to
    /// hear of that.
    unclear: bool = false,

    pub fn stored(self: Grant) ?[]const u8 {
        return if (self.named) @tagName(self.level) else null;
    }
};

pub const Decision = union(enum) {
    granted: Grant,
    /// The message for the agent. Nothing may be opened.
    refused: []const u8,
};

/// The level of a new chat of `provider`, opened by an agent.
pub fn decide(arena: std.mem.Allocator, limit: Limit, asked: ?Level, provider: []const u8) error{OutOfMemory}!Decision {
    const why = limit.reason.sentence(limit.level);
    if (asked == .full_access and limit.level == .supervised) return .{ .refused = try std.fmt.allocPrint(
        arena,
        "No chat was opened: it can't have full access, {s}. Leave access_mode out for a supervised chat, {s}or ask the user to open this one.{s}",
        .{ why, limit.retry(), limit.hint() },
    ) };
    const level = asked orelse limit.level;
    if (level == .supervised and !asksFirstNamed(provider)) return .{ .refused = try std.fmt.allocPrint(
        arena,
        "No chat was opened: it would have to be supervised, {s}, and Verde can't make {s} ask before it acts. " ++
            "Use " ++ ASKING_PROVIDERS ++ ", {s}or ask the user to open this one.{s}",
        .{ if (limit.level == .supervised) why else "as you asked", provider, limit.retry(), limit.hint() },
    ) };
    return .{ .granted = .{
        .level = level,
        .note = if (level != limit.level)
            "Supervised, as you asked."
        else switch (level) {
            .full_access => try std.fmt.allocPrint(arena, "Full access, {s}.", .{why}),
            .supervised => try std.fmt.allocPrint(arena, "Supervised, {s}.{s}{s}", .{
                why, if (limit.reason != .opener) " The user can change this chat's access." else "", limit.hint(),
            }),
        },
        .named = asked != null or level == .supervised,
        .unclear = asked == null and level == .supervised and limit.reason != .opener,
    } };
}

/// The level kept with a new schedule, for the chats of `provider` its runs
/// will open. It is kept for good, so a level that is only a guess is not
/// taken: the agent has to name it or come back later. `can_ask` is whether the
/// call has a field for that.
pub fn decideSchedule(arena: std.mem.Allocator, limit: Limit, asked: ?Level, can_ask: bool, provider: []const u8) error{OutOfMemory}!Decision {
    const why = limit.reason.sentence(limit.level);
    if (limit.level == .supervised) {
        if (asked == .full_access) return .{ .refused = try std.fmt.allocPrint(
            arena,
            "Nothing was scheduled: its chats can't have full access, {s}. Ask for supervised, {s}or let the user schedule it.",
            .{ why, limit.retry() },
        ) };
        if (asked == null and limit.reason != .opener) return .{ .refused = try std.fmt.allocPrint(
            arena,
            "Nothing was scheduled: its chats would be supervised for good, {s}. {s}{s}let the user schedule it.",
            .{ why, if (can_ask) "If that is fine, ask for supervised; otherwise " else "You can ", if (limit.retry().len > 0) "try again when that chat has ended, or " else "" },
        ) };
    }
    const level = asked orelse limit.level;
    if (level == .supervised and !asksFirstNamed(provider)) return .{ .refused = try std.fmt.allocPrint(
        arena,
        "Nothing was scheduled: its chats would have to be supervised, {s}, and Verde can't make {s} ask before it acts. " ++
            "Use " ++ ASKING_PROVIDERS ++ ", {s}or let the user schedule it.",
        .{ if (limit.level == .supervised) why else "as you asked", provider, limit.retry() },
    ) };
    return .{ .granted = .{
        .level = level,
        .note = if (level != limit.level)
            "The chats of this schedule are supervised, as you asked."
        else switch (level) {
            .full_access => try std.fmt.allocPrint(arena, "The chats of this schedule have full access, {s}.", .{why}),
            .supervised => try std.fmt.allocPrint(arena, "The chats of this schedule are supervised, {s}.", .{why}),
        },
        .named = true,
    } };
}

/// Why a supervised agent's run of a schedule is refused before it starts.
/// Null when it may run.
pub fn runRefusal(arena: std.mem.Allocator, limit: Limit, provider: []const u8) error{OutOfMemory}!?[]const u8 {
    if (limit.level != .supervised or asksFirstNamed(provider)) return null;
    return try std.fmt.allocPrint(
        arena,
        "Nothing was run, and the schedule is unchanged: this run's chat would have to be supervised, {s}, and Verde can't make {s} ask before it acts. {s}",
        .{ limit.reason.sentence(.supervised), provider, if (limit.retry().len > 0) "Try again when that chat has ended, or let the user run it." else "Let the user run it." },
    );
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

fn expectRefused(decision: Decision, needle: []const u8) !void {
    try testing.expect(decision == .refused);
    try testing.expect(std.mem.indexOf(u8, decision.refused, "No chat was opened") != null);
    try testing.expect(std.mem.indexOf(u8, decision.refused, needle) != null);
}

test "an agent's chat gets its opener's level or less, never more" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (std.enums.values(Reason)) |reason| {
        const full: Limit = .{ .level = .full_access, .reason = reason };
        const same = (try decide(arena, full, null, "opencode")).granted;
        // As before, no level is written down.
        try testing.expect(same.level == .full_access and same.stored() == null and same.note.len > 0);
        try testing.expectEqualStrings("full_access", (try decide(arena, full, .full_access, "claude")).granted.stored().?);
        try testing.expectEqualStrings("supervised", (try decide(arena, full, .supervised, "claude")).granted.stored().?);

        const supervised: Limit = .{ .level = .supervised, .reason = reason };
        for ([_]?Level{ null, .supervised }) |asked| {
            const grant = (try decide(arena, supervised, asked, "codex")).granted;
            try testing.expectEqualStrings("supervised", grant.stored().?);
            // Nobody named it, and nobody is known to have it.
            try testing.expectEqual(asked == null and reason != .opener, grant.unclear);
        }
        try testing.expect(!same.unclear);
        try expectRefused(try decide(arena, supervised, .full_access, "claude"), "can't have full access");
    }
}

test "a supervised chat is not opened with an agent that doesn't ask" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (std.enums.values(provider_types.Provider)) |provider| {
        const name = @tagName(provider);
        const full: Limit = .{ .level = .full_access, .reason = .opener };
        const supervised: Limit = .{ .level = .supervised, .reason = .opener };
        try testing.expect(try decide(arena, full, null, name) == .granted);
        if (asksFirst(provider)) {
            try testing.expect(try decide(arena, supervised, null, name) == .granted);
        } else {
            try expectRefused(try decide(arena, supervised, null, name), name);
            try expectRefused(try decide(arena, full, .supervised, name), "as you asked");
        }
    }
    try testing.expect(!asksFirstNamed("something_new"));
}

test "a schedule keeps a level only when it is no guess" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const H = struct {
        fn refused(decision: Decision, needle: []const u8) !void {
            try testing.expect(std.mem.startsWith(u8, decision.refused, "Nothing was scheduled: "));
            if (std.mem.indexOf(u8, decision.refused, needle) == null) return error.TestUnexpectedText;
        }
    };
    for (std.enums.values(Reason)) |reason| {
        const full: Limit = .{ .level = .full_access, .reason = reason };
        try testing.expect((try decideSchedule(arena, full, null, true, "pi")).granted.level == .full_access);
        try testing.expect((try decideSchedule(arena, full, .supervised, true, "codex")).granted.level == .supervised);
        try H.refused(try decideSchedule(arena, full, .supervised, true, "pi"), "as you asked");
        try testing.expect(try runRefusal(arena, full, "pi") == null);

        const supervised: Limit = .{ .level = .supervised, .reason = reason };
        try testing.expect((try decideSchedule(arena, supervised, .supervised, true, "codex")).granted.level == .supervised);
        try H.refused(try decideSchedule(arena, supervised, .full_access, true, "codex"), "can't have full access");
        const plain = try decideSchedule(arena, supervised, null, true, "codex");
        if (reason == .opener) try testing.expect(plain.granted.level == .supervised) else try H.refused(plain, "for good");
        // Only a guess about running chats passes.
        for ([_][]const u8{ (try decideSchedule(arena, supervised, .supervised, true, "pi")).refused, (try decide(arena, supervised, null, "pi")).refused, (try runRefusal(arena, supervised, "pi")).? }) |text|
            try testing.expectEqual(reason == .unproven, std.mem.indexOf(u8, text, "ry again when that chat has ended") != null);
        try testing.expect(try runRefusal(arena, supervised, "codex") == null);
    }
}

test "an agent that asks also asks when it is supervised" {
    for (std.enums.values(provider_types.Provider)) |provider|
        try std.testing.expectEqual(asksFirst(provider) or provider == .opencode, asksWhenSupervised(@tagName(provider)));
    for ([_][]const u8{ "", "unheard-of" }) |name| try std.testing.expect(!asksWhenSupervised(name) and !asksFirstNamed(name));
}

test "only the two levels are read" {
    try testing.expectError(error.InvalidParams, parse("autonomous"));
    try testing.expect(try parse(null) == null and try parse("supervised") == .supervised);
}
