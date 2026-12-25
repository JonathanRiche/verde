//! JSON of what an agent's tool was called with, or gave back. It can be nested
//! to any depth, and the standard JSON writer has a fixed limit.

const std = @import("std");

/// Deeper levels are written as "…". Well below the writer's own limit of 256.
pub const MAX_DEPTH: usize = 100;

/// Writes `value` where `stringify` stands; its open levels count too.
pub fn write(stringify: *std.json.Stringify, value: std.json.Value) std.json.Stringify.Error!void {
    switch (value) {
        .array => |array| {
            if (stringify.indent_level >= MAX_DEPTH) return stringify.write("…");
            try stringify.beginArray();
            for (array.items) |item| try write(stringify, item);
            try stringify.endArray();
        },
        .object => |object| {
            if (stringify.indent_level >= MAX_DEPTH) return stringify.write("…");
            try stringify.beginObject();
            var fields = object.iterator();
            while (fields.next()) |field| {
                try stringify.objectField(field.key_ptr.*);
                try write(stringify, field.value_ptr.*);
            }
            try stringify.endObject();
        },
        else => try stringify.write(value),
    }
}

pub fn valueAlloc(allocator: std.mem.Allocator, value: std.json.Value, options: std.json.Stringify.Options) error{OutOfMemory}![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = options };
    write(&stringify, value) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

/// Whether `valueAlloc` leaves something of `value` out.
pub fn isShortened(value: std.json.Value) bool {
    return deeper(value, MAX_DEPTH);
}

fn deeper(value: std.json.Value, levels: usize) bool {
    switch (value) {
        .array => |array| {
            if (levels == 0) return true;
            for (array.items) |item| if (deeper(item, levels - 1)) return true;
        },
        .object => |object| {
            if (levels == 0) return true;
            for (object.values()) |item| if (deeper(item, levels - 1)) return true;
        },
        else => {},
    }
    return false;
}

/// `depth` lists or objects inside each other, for tests.
pub fn nestedAlloc(arena: std.mem.Allocator, depth: usize, open: []const u8, close: []const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    for (0..depth) |_| try text.appendSlice(arena, open);
    try text.append(arena, '1');
    for (0..depth) |_| try text.appendSlice(arena, close);
    return text.items;
}

test "tool JSON is written as it is, and cut below a depth limit" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "{\"a\":[1,2.5,null,true,\"x\\n\"],\"b\":{},\"c\":[]}", "\"text\"", "null", "123456789012345678901234567890" }) |json| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
        try std.testing.expectEqualStrings(json, try valueAlloc(arena, value, .{}));
    }
    for ([_]usize{ MAX_DEPTH, MAX_DEPTH + 1, 256, 257, 100_000 }) |depth| {
        for ([_][2][]const u8{ .{ "[", "]" }, .{ "{\"a\":", "}" } }) |nest| {
            const json = try nestedAlloc(arena, depth, nest[0], nest[1]);
            const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
            const written = try valueAlloc(arena, value, .{});
            try std.testing.expectEqual(depth > MAX_DEPTH, isShortened(value));
            const cut = try std.mem.replaceOwned(u8, arena, try nestedAlloc(arena, MAX_DEPTH, nest[0], nest[1]), "1", "\"…\"");
            try std.testing.expectEqualStrings(if (depth > MAX_DEPTH) cut else json, written);
            _ = try std.json.parseFromSliceLeaky(std.json.Value, arena, try valueAlloc(arena, value, .{ .whitespace = .indent_2 }), .{});
        }
    }
}
