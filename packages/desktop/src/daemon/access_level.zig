//! Which access level a chat gets when an agent opens it: never more than the
//! chat that opens it has.
//!
//! - A person opens chats as before, and nothing here applies. Who counts as
//!   one is decided like for approvals (approval_policy.zig).
//! - A chat proven to be the caller (chat_keys.zig, caller_token.zig) gives the
//!   level its running turn has, which may be lower than the one saved with it.
//! - A key that proves nothing (any more) gives supervised.
//! - An agent that has no key to show could be any running chat without one,
//!   so it gives the lowest level among those, and full access when there is
//!   none. For a command an agent runs that is every running chat.
//! - An agent may ask for less, never for more.
//! - Verde can't make every provider's agent ask before it acts. A chat that
//!   would have to be supervised is not opened with one of the others.
//!
//! Sending work to a chat that already has full access is not covered, and nor
//! is an agent posing as a person (approval_policy.zig says how).

const std = @import("std");
const provider_types = @import("../providers/types.zig");

pub const Level = @import("../chat/send_runner.zig").AccessMode;

/// The optional request field naming the level asked for, and the result field
/// naming the level given.
pub const FIELD = "access_mode";
/// The result field saying why, for the agent to pass on.
pub const NOTE_FIELD = "access_note";
/// Kept with an open that waits for the user's yes. Never read from a caller.
pub const LIMIT_FIELD = "opener_access";

pub const REFUSAL_CODE = "access_denied";
pub const INVALID = "access_mode must be supervised or full_access";
/// An agent can lower a chat's level, never raise it.
pub const RAISE_REFUSAL = "This chat is supervised, and only the user can give it full access. Nothing changed.";

pub fn lower(a: Level, b: Level) Level {
    return if (a == .supervised or b == .supervised) .supervised else .full_access;
}

/// A saved chat without a level has full access.
pub fn parse(text: ?[]const u8) error{InvalidParams}!?Level {
    return std.meta.stringToEnum(Level, text orelse return null) orelse error.InvalidParams;
}

/// Whether a supervised chat of this provider asks before it acts. OpenCode
/// allows everything unless its user set it up otherwise, Pi has no approvals
/// at all, and what a custom agent does is up to that agent.
pub fn asksFirst(provider: provider_types.Provider) bool {
    return switch (provider) {
        .claude, .codex, .cursor, .grok, .antigravity, .fx, .muse => true,
        .opencode, .pi, .custom_acp => false,
    };
}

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
                .full_access => "like the chat that opened it",
                .supervised => "because the chat that opened it is supervised",
            },
            .unknown_key => "because the turn that opened it is over or unknown",
            .unproven => switch (level) {
                .full_access => "because Verde can't tell which chat opened it, and no chat it could be is supervised",
                .supervised => "because Verde can't tell which chat opened it, and a supervised chat it could be is running",
            },
        };
    }
};

/// The most a new chat may get, and why.
pub const Limit = struct {
    level: Level,
    reason: Reason,

    /// Null for anything but what `store` wrote.
    pub fn load(value: std.json.Value) ?Limit {
        if (value != .object) return null;
        return .{
            .level = enumField(Level, value.object, "level") orelse return null,
            .reason = enumField(Reason, value.object, "reason") orelse return null,
        };
    }

    pub fn store(self: Limit, arena: std.mem.Allocator) !std.json.Value {
        var object: std.json.ObjectMap = .empty;
        try object.put(arena, "level", .{ .string = @tagName(self.level) });
        try object.put(arena, "reason", .{ .string = @tagName(self.reason) });
        return .{ .object = object };
    }
};

fn enumField(comptime T: type, object: std.json.ObjectMap, name: []const u8) ?T {
    const value = object.get(name) orelse return null;
    return if (value == .string) std.meta.stringToEnum(T, value.string) else null;
}

pub const Grant = struct {
    level: Level,
    /// Why, for the caller's result.
    note: []const u8,
    /// Whether the level has to be written down: a chat without one has full
    /// access, and stays without one unless somebody named it.
    named: bool,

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
        "No chat was opened: it can't have full access, {s}. Leave access_mode out for a supervised chat, or ask the user to open this one.",
        .{why},
    ) };
    const level = asked orelse limit.level;
    if (level == .supervised and !asksFirstNamed(provider)) return .{ .refused = try std.fmt.allocPrint(
        arena,
        "No chat was opened: it would have to be supervised, {s}, and Verde can't make {s} ask before it acts. " ++
            "Use claude, codex, cursor, grok, antigravity, fx or muse, or ask the user to open this one.",
        .{ if (limit.level == .supervised) why else "as you asked", provider },
    ) };
    return .{ .granted = .{
        .level = level,
        .note = if (level != limit.level)
            "Supervised, as you asked: it asks before it acts."
        else switch (level) {
            .full_access => try std.fmt.allocPrint(arena, "Full access, {s}.", .{why}),
            .supervised => try std.fmt.allocPrint(arena, "Supervised, {s}: it asks before it acts.", .{why}),
        },
        .named = asked != null or level == .supervised,
    } };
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
        for ([_]?Level{ null, .supervised }) |asked|
            try testing.expectEqualStrings("supervised", (try decide(arena, supervised, asked, "codex")).granted.stored().?);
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

test "a kept limit reads back, and nothing else reads as one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const limit: Limit = .{ .level = .supervised, .reason = .unknown_key };
    try testing.expectEqual(limit, Limit.load(try limit.store(arena)).?);
    try testing.expect(Limit.load(.null) == null and Limit.load(.{ .string = "full_access" }) == null);
    try testing.expect(Limit.load(.{ .object = .empty }) == null);
    try testing.expectError(error.InvalidParams, parse("autonomous"));
    try testing.expect(try parse(null) == null);
}
