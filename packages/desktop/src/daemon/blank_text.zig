//! An answer without what people and agents wrote in it. The plain part of
//! `chat_private`: it opens no store, so the app's window can use it too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Stands in for a private chat's name.
pub const TITLE = @import("request_caller.zig").PRIVATE_TITLE;
/// Stands next to what is left of an answer that could not be checked.
pub const UNCHECKED = "Verde can't tell right now which chats are private, so this answer has no text. If it is no error, what you asked for was done.";
pub const NOTE_FIELD = "private_note";

const TITLE_KEYS = [_][]const u8{ "title", "thread_title", "name", "owner_title" };
/// What a chat is doing, not what it says.
const STATE_KEYS = [_][]const u8{
    "id",        "status",   "state",   "kind",      "type",             "source",    "topic",       "classification",
    "attention", "provider", "harness", "model_ref", "reasoning_effort", "fast_mode", "access_mode", "owner_kind",
};

/// `response` without any text, for what is already done when nobody can say
/// what in it is private: ids, state, numbers and `note` stay. Allocated with
/// `allocator`.
pub fn withoutTextAlloc(allocator: Allocator, arena: Allocator, response: []const u8, note: []const u8) error{OutOfMemory}![]u8 {
    var value = std.json.parseFromSliceLeaky(Value, arena, response, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .null,
    };
    if (value != .object) value = .{ .object = .empty };
    const envelope = &value.object;
    for (envelope.keys(), envelope.values()) |key, *item| {
        if (isOneOf(key, &.{ "id", "jsonrpc", "ok", "error" })) continue;
        switch (item.*) {
            .object => blankFields(arena, item),
            .array => item.* = .{ .array = .init(arena) },
            .string => item.* = .{ .string = "" },
            else => {},
        }
    }
    const failure = if (envelope.getPtr("error")) |found| (if (found.* == .object) &found.object else null) else null;
    if (failure) |object| {
        const code = object.get("code") orelse .null;
        object.* = .empty;
        try object.put(arena, "code", code);
        try object.put(arena, "message", .{ .string = note });
    } else {
        const result = try envelope.getOrPut(arena, "result");
        if (!result.found_existing or result.value_ptr.* != .object) result.value_ptr.* = .{ .object = .empty };
        try result.value_ptr.object.put(arena, NOTE_FIELD, .{ .string = note });
    }
    return std.json.Stringify.valueAlloc(allocator, value, .{});
}

fn blankFields(arena: Allocator, value: *Value) void {
    for (value.object.keys(), value.object.values()) |key, *item| blankField(arena, key, item);
}

/// Numeric/boolean summary fields from `chat.message.search` that would
/// otherwise disclose whether and how often a query matched a private chat.
const ZERO_COUNT_KEYS = [_][]const u8{ "total_matching_messages", "total_occurrences", "match_count" };
const FALSE_FLAG_KEYS = [_][]const u8{"capped"};
const NULL_KEYS = [_][]const u8{ "next_cursor", "older_cursor", "newer_cursor" };

/// One field of an object that tells about a chat nobody here may read.
pub fn blankField(arena: Allocator, key: []const u8, item: *Value) void {
    switch (item.*) {
        .string => if (isOneOf(key, &NULL_KEYS)) {
            item.* = .null;
        } else if (!keepsText(key)) {
            item.* = .{ .string = if (isOneOf(key, &TITLE_KEYS)) TITLE else "" };
        },
        .array => item.* = .{ .array = .init(arena) },
        .object => blankFields(arena, item),
        .integer, .number_string => if (isOneOf(key, &ZERO_COUNT_KEYS)) {
            item.* = .{ .integer = 0 };
        },
        .bool => if (isOneOf(key, &FALSE_FLAG_KEYS)) {
            item.* = .{ .bool = false };
        },
        else => {},
    }
}

pub fn keepsText(key: []const u8) bool {
    // Agents keep their own copy of the talk under this one.
    if (std.mem.eql(u8, key, "provider_thread_id")) return false;
    return std.mem.endsWith(u8, key, "_id") or isOneOf(key, &STATE_KEYS);
}

fn isOneOf(key: []const u8, list: []const []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, key, item)) return true;
    return false;
}
