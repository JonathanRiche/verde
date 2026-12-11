//! The wire format is shared by MCP, interactive clients and quick replies.
//! Work in the request arena. Never interpret defaults as submitted answers.
const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

fn fields(v: Value, allowed: []const []const u8) !void {
    if (v != .object) return error.InvalidParams;
    for (v.object.keys()) |key| {
        for (allowed) |name| {
            if (std.mem.eql(u8, name, key)) break;
        } else return error.InvalidParams;
    }
}

fn string(v: Value, max: usize) ![]const u8 {
    if (v != .string or v.string.len > max or std.mem.trim(u8, v.string, " \r\n\t").len == 0 or std.mem.indexOfScalar(u8, v.string, 0) != null) return error.InvalidParams;
    return v.string;
}

fn identifier(v: Value) ![]const u8 {
    const id = try string(v, 64);
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "._:-", c) == null) return error.InvalidParams;
    return id;
}

fn flag(v: Value, key: []const u8) !bool {
    const b = v.object.get(key) orelse return false;
    return if (b == .bool) b.bool else error.InvalidParams;
}

fn find(items: []const Value, id: []const u8) ?Value {
    for (items) |item| {
        const key = item.object.get("id") orelse continue;
        if (std.mem.eql(u8, key.string, id)) return item;
    }
    return null;
}

fn checkUnique(items: []const Value, index: usize) ![]const u8 {
    const id = try identifier(items[index].object.get("id") orelse .null);
    if (find(items[0..index], id) != null) return error.InvalidParams;
    return id;
}

const Kind = enum { single, multi, yes_no, text };

fn kindOf(q: Value) !Kind {
    const kind = try string(q.object.get("kind") orelse .null, 8);
    return std.meta.stringToEnum(Kind, kind) orelse error.InvalidParams;
}

fn selections(q: Value, selected: Value) !usize {
    if (selected != .array) return error.InvalidParams;
    const options = q.object.get("options").?.array.items;
    if (selected.array.items.len > options.len) return error.InvalidParams;
    for (selected.array.items, 0..) |entry, i| {
        const id = try identifier(entry);
        if (find(options, id) == null) return error.InvalidParams;
        for (selected.array.items[0..i]) |prior| if (std.mem.eql(u8, id, prior.string)) return error.InvalidParams;
    }
    return selected.array.items.len;
}

pub fn normalize(a: Allocator, params: Value) !Value {
    if (params != .object) return error.InvalidParams;
    _ = try string(params.object.get("title") orelse .null, 160);
    const input = params.object.get("questions") orelse return error.InvalidParams;
    if (input != .array or input.array.items.len == 0 or input.array.items.len > 5) return error.InvalidParams;
    var result: Value = .{ .array = .init(a) };
    for (input.array.items, 0..) |item, i| {
        try fields(item, &.{ "id", "question", "kind", "options", "allow_other", "default" });
        _ = try checkUnique(input.array.items, i);
        _ = try string(item.object.get("question") orelse .null, 800);
        const kind = try kindOf(item);
        const other = try flag(item, "allow_other");
        var q: Value = .{ .object = try item.object.clone(a) };
        var options = item.object.get("options") orelse Value{ .array = .init(a) };
        if (options != .array or options.array.items.len > 10) return error.InvalidParams;
        switch (kind) {
            .text => if (other or options.array.items.len != 0) return error.InvalidParams,
            .yes_no => {
                if (options.array.items.len != 0) return error.InvalidParams;
                options = try parse(a,
                    \\[{"id":"yes","label":"Yes"},{"id":"no","label":"No"}]
                );
            },
            .single, .multi => if (options.array.items.len < 2) return error.InvalidParams,
        }
        for (options.array.items, 0..) |opt, j| {
            try fields(opt, &.{ "id", "label", "description", "recommended" });
            _ = try checkUnique(options.array.items, j);
            _ = try string(opt.object.get("label") orelse .null, 160);
            if (opt.object.get("description")) |v| _ = try string(v, 400);
            _ = try flag(opt, "recommended");
        }
        try q.object.put(a, "options", options);
        if (q.object.get("default")) |d| {
            if (try selections(q, d) > 1 and kind != .multi) return error.InvalidParams;
        }
        try result.array.append(q);
    }
    return result;
}

/// Questions are already normalized. Require a complete form, regardless of
/// answer order. Other is exclusive for a radio group, additive for checkboxes.
pub fn validateAnswers(_: Allocator, questions: Value, answers: Value) !void {
    if (questions != .array or answers != .array or questions.array.items.len != answers.array.items.len) return error.InvalidParams;
    for (answers.array.items, 0..) |answer, i| {
        try fields(answer, &.{ "id", "selected", "other", "text" });
        const id = try checkUnique(answers.array.items, i);
        const q = find(questions.array.items, id) orelse return error.InvalidParams;
        const kind = try kindOf(q);
        var count = if (answer.object.get("selected")) |s| try selections(q, s) else 0;
        const other = answer.object.get("other") orelse .null;
        const text = answer.object.get("text") orelse .null;
        if (kind == .text) {
            if (count != 0 or other != .null) return error.InvalidParams;
            _ = try string(text, 1600);
            continue;
        }
        if (text != .null) return error.InvalidParams;
        if (other != .null) {
            if (!try flag(q, "allow_other")) return error.InvalidParams;
            _ = try string(other, 1600);
            count += 1;
        }
        if (count == 0 or (kind != .multi and count > 1)) return error.InvalidParams;
    }
}

fn parse(a: Allocator, json: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, a, json, .{});
}

test "question form validates grouped responses, defaults and Other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const qs = try normalize(a, try parse(a,
        \\{"title":"Setup","questions":[{"id":"go","kind":"yes_no","question":"Continue?","default":["no"]},{"id":"colors","question":"Which?","kind":"multi","options":[{"id":"r","label":"Red","recommended":true},{"id":"b","label":"Blue"}],"allow_other":true},{"id":"note","question":"Why?","kind":"text"}]}
    ));
    try validateAnswers(a, qs, try parse(a,
        \\[{"id":"colors","selected":["r","b"],"other":"Green"},{"id":"go","selected":["yes"]},{"id":"note","text":"Looks good"}]
    ));
    try std.testing.expectError(error.InvalidParams, validateAnswers(a, qs, try parse(a, "[]")));
    for ([_][]const u8{
        \\{"id":"go","selected":["yes","no"]}
        ,
        \\{"id":"go","selected":["maybe"]}
        ,
        \\{"id":"go","other":"sure"}
        ,
        \\{"id":"go","selected":[]}
        ,
        \\{"id":"colors","selected":["b"]}
        ,
    }) |bad| {
        const json = try std.mem.concat(a, u8, &.{
            "[", bad,
            \\,{"id":"colors","selected":["b"]},{"id":"note","text":"ok"}]
        });
        try std.testing.expectError(error.InvalidParams, validateAnswers(a, qs, try parse(a, json)));
    }
}

test "question form rejects duplicate identities and malformed defaults before persistence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        \\[{"id":"a","kind":"text","question":"Name?"},{"id":"a","kind":"yes_no","question":"Ready?"}]
        ,
        \\[{"id":"a","kind":"single","question":"Pick","options":[{"id":"a","label":"One"},{"id":"a","label":"Two"}]}]
        ,
        \\[{"id":"a","kind":"yes_no","question":"Ready?","default":["unknown"]}]
        ,
        \\[{"id":"a","kind":"yes_no","question":"Ready?","default":["yes","no"]}]
        ,
        \\[{"id":"a","kind":"text","question":"Why?","allow_other":true}]
        ,
        \\[{"id":"a","kind":"single","question":"Pick","options":[42]}]
        ,
    }) |bad| {
        const json = try std.mem.concat(a, u8, &.{ "{\"title\":\"Setup\",\"questions\":", bad, "}" });
        try std.testing.expectError(error.InvalidParams, normalize(a, try parse(a, json)));
    }
}
