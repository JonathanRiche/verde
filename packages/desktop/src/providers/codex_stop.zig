//! Which commands a stopped Codex turn was waiting for.
//!
//! Interrupting a turn leaves every command it started running, and Codex does
//! not report which of them it was waiting for. Its session file does name the
//! tool calls the interrupt cut off. A command counts as awaited only when such
//! a call was on it; any other may be a server left running on purpose.

const std = @import("std");
const platform_runtime = @import("platform_runtime");
const parseTimestampMs = @import("../daemon/pull_request_status.zig").parseTimestampMs;

/// The commands a turn started that still run.
pub const RunningCommands = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayListUnmanaged(Command) = .empty,
    /// When the turn last started a step or returned to a command.
    last_step_ms: i64 = 0,

    pub const Command = struct {
        process_id: []u8,
        /// When it started, or Codex last returned to it.
        touched_ms: i64,
    };

    /// Codex gets control back from a command after 250 ms at the earliest, so
    /// a step that starts sooner was requested together with it.
    const PARALLEL_START_MS: i64 = 250;

    pub fn deinit(self: *RunningCommands) void {
        for (self.items.items) |command| self.allocator.free(command.process_id);
        self.items.deinit(self.allocator);
    }

    pub fn observe(self: *RunningCommands, root: std.json.Value, thread_id: []const u8, now_ms: i64) !void {
        const method = string(root, "method") orelse return;
        const params = field(root, "params") orelse return;
        if (!std.mem.eql(u8, string(params, "threadId") orelse return, thread_id)) return;

        if (std.mem.eql(u8, method, "item/commandExecution/terminalInteraction")) {
            const index = self.find(string(params, "processId") orelse return) orelse return;
            self.items.items[index].touched_ms = now_ms;
            self.last_step_ms = now_ms;
            return;
        }

        const started = std.mem.eql(u8, method, "item/started");
        if (!started and !std.mem.eql(u8, method, "item/completed")) return;
        const item = field(params, "item") orelse return;
        const item_type = string(item, "type") orelse return;
        const process_id = if (std.mem.eql(u8, item_type, "commandExecution")) string(item, "processId") else null;
        if (!started) {
            const index = self.find(process_id orelse return) orelse return;
            self.allocator.free(self.items.swapRemove(index).process_id);
            return;
        }

        for ([_][]const u8{ "agentMessage", "reasoning", "userMessage", "hookPrompt", "contextCompaction" }) |passive| {
            if (std.mem.eql(u8, item_type, passive)) return;
        }
        const started_ms = integer(params, "startedAtMs") orelse now_ms;
        self.last_step_ms = @max(self.last_step_ms, started_ms);
        const id = process_id orelse return;
        if (self.find(id) != null) return;
        const owned = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(owned);
        try self.items.append(self.allocator, .{ .process_id = owned, .touched_ms = started_ms });
    }

    fn find(self: *const RunningCommands, process_id: []const u8) ?usize {
        for (self.items.items, 0..) |command, index| {
            if (std.mem.eql(u8, command.process_id, process_id)) return index;
        }
        return null;
    }

    pub fn wasAwaited(self: *const RunningCommands, command: Command, calls: []const CutOffCall) bool {
        const latest = command.touched_ms + PARALLEL_START_MS > self.last_step_ms;
        for (calls) |call| {
            if (latest and command.touched_ms >= call.started_ms) return true;
            // From here on the call names a command that ran before it. Once it
            // has started another step, it may be past that command.
            if (self.last_step_ms > call.started_ms) continue;
            if (call.waitsFor(command.process_id)) return true;
            const script = call.script orelse continue;
            if (latest and command.touched_ms >= script.started_ms and command.touched_ms < script.until_ms) return true;
            if (self.last_step_ms <= script.started_ms and script.call.waitsFor(command.process_id)) return true;
        }
        return false;
    }
};

const Call = struct {
    id: []const u8,
    name: []const u8,
    input: []const u8,
    started_ms: i64,
    cut_off: bool = false,
    /// Set when the call returned while its script went on.
    cell_id: ?[]const u8 = null,

    /// Whether the call reads a running command by its number. Text sent to the
    /// command may be meant for a server, so that does not count.
    fn waitsFor(self: Call, process_id: []const u8) bool {
        if (!std.mem.eql(u8, self.name, "write_stdin") and std.mem.indexOf(u8, self.input, "write_stdin") == null) return false;
        var rest = self.input;
        while (std.mem.indexOf(u8, rest, "chars")) |at| {
            rest = std.mem.trimStart(u8, rest[at + "chars".len ..], "\"': \t\r\n");
            // An empty value leaves nothing before the next field.
            if (rest.len > 0 and rest[0] != ',' and rest[0] != '}') return false;
        }
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, self.input, from, process_id)) |at| {
            const end = at + process_id.len;
            if ((at == 0 or !std.ascii.isAlphanumeric(self.input[at - 1])) and
                (end == self.input.len or !std.ascii.isAlphanumeric(self.input[end]))) return true;
            from = end;
        }
        return false;
    }
};

/// A tool call Codex was waiting for when the turn was interrupted.
pub const CutOffCall = struct {
    started_ms: i64,
    call: Call,
    /// The earlier call whose script a `wait` was waiting for.
    script: ?Script = null,

    /// Commands started from `until_ms` on may belong to another call.
    const Script = struct { call: Call, started_ms: i64, until_ms: i64 };

    fn waitsFor(self: CutOffCall, process_id: []const u8) bool {
        return self.call.waitsFor(process_id);
    }
};

/// Enough for the open call and the end of the turn.
const TAIL_BYTES = 2 * 1024 * 1024;
const TURN_END_WAIT_MS = 2_000;
const TURN_END_POLL_MS = 50;

/// The calls cut off when `turn_id` was interrupted, from the session file at
/// `path`. Empty if the turn ended by itself or the file does not say.
pub fn readCutOffCalls(arena: std.mem.Allocator, path: []const u8, turn_id: []const u8) ![]const CutOffCall {
    var threaded = std.Io.Threaded.init_single_threaded;
    const io = threaded.io();
    const buffer = try arena.alloc(u8, TAIL_BYTES);
    var waited_ms: u64 = 0;
    while (true) : (waited_ms += TURN_END_POLL_MS) {
        const tail = try readTail(io, path, buffer);
        if (try parseCutOffCalls(arena, tail, turn_id)) |calls| return calls;
        if (waited_ms >= TURN_END_WAIT_MS) return &.{};
        platform_runtime.sleepMillis(TURN_END_POLL_MS);
    }
}

fn readTail(io: std.Io, path: []const u8, buffer: []u8) ![]const u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    const offset = size -| buffer.len;
    const tail = buffer[0..try file.readPositionalAll(io, buffer, offset)];
    if (offset == 0) return tail;
    const newline = std.mem.indexOfScalar(u8, tail, '\n') orelse return "";
    return tail[newline + 1 ..];
}

/// Null until the end of the turn is written.
fn parseCutOffCalls(arena: std.mem.Allocator, tail: []const u8, turn_id: []const u8) !?[]const CutOffCall {
    var turn_started_ms: i64 = 0;
    var lines = std.mem.splitScalar(u8, tail, '\n');
    const end = while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, turn_id) == null) continue;
        const aborted = std.mem.indexOf(u8, line, "\"turn_aborted\"") != null;
        if (!aborted and std.mem.indexOf(u8, line, "\"task_complete\"") == null) continue;
        const record = parseLine(arena, line) orelse continue;
        const payload = field(record, "payload") orelse continue;
        if (!std.mem.eql(u8, string(payload, "turn_id") orelse continue, turn_id)) continue;
        const kind = string(payload, "type") orelse continue;
        if (std.mem.eql(u8, kind, "task_complete")) return &.{};
        if (!std.mem.eql(u8, kind, "turn_aborted")) continue;
        turn_started_ms = (integer(payload, "started_at") orelse return &.{}) * std.time.ms_per_s;
        break @intFromPtr(line.ptr) - @intFromPtr(tail.ptr);
    } else return null;

    var calls: std.ArrayListUnmanaged(Call) = .empty;
    lines = std.mem.splitScalar(u8, tail[0..end], '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"call_id\"") == null) continue;
        const record = parseLine(arena, line) orelse continue;
        const payload = field(record, "payload") orelse continue;
        const kind = string(payload, "type") orelse continue;
        const id = string(payload, "call_id") orelse continue;
        if (std.mem.eql(u8, kind, "custom_tool_call") or std.mem.eql(u8, kind, "function_call")) {
            const started_ms = parseMillis(string(record, "timestamp") orelse continue) orelse continue;
            if (started_ms < turn_started_ms) continue;
            try calls.append(arena, .{
                .id = id,
                .name = string(payload, "name") orelse "",
                .input = string(payload, "input") orelse string(payload, "arguments") orelse "",
                .started_ms = started_ms,
            });
        } else if (std.mem.eql(u8, kind, "custom_tool_call_output") or std.mem.eql(u8, kind, "function_call_output")) {
            const call = for (calls.items) |*call| {
                if (std.mem.eql(u8, call.id, id)) break call;
            } else continue;
            const text = outputText(payload) orelse continue;
            call.cut_off = std.mem.startsWith(u8, text, "aborted by user");
            const running = "Script running with cell ID ";
            if (std.mem.startsWith(u8, text, running)) {
                call.cell_id = std.mem.sliceTo(text[running.len..], '\n');
            }
        }
    }

    var cut_off: std.ArrayListUnmanaged(CutOffCall) = .empty;
    for (calls.items) |call| {
        if (!call.cut_off) continue;
        try cut_off.append(arena, .{ .started_ms = call.started_ms, .call = call, .script = awaitedScript(arena, calls.items, call) });
    }
    return cut_off.items;
}

fn awaitedScript(arena: std.mem.Allocator, calls: []const Call, wait: Call) ?CutOffCall.Script {
    if (!std.mem.eql(u8, wait.name, "wait")) return null;
    const cell_id = string(parseLine(arena, wait.input) orelse return null, "cell_id") orelse return null;
    for (calls, 0..) |call, index| {
        // A `wait` that returned early names the same script.
        if (std.mem.eql(u8, call.name, "wait")) continue;
        if (!std.mem.eql(u8, call.cell_id orelse continue, cell_id)) continue;
        const until_ms = if (index + 1 < calls.len) calls[index + 1].started_ms else std.math.maxInt(i64);
        return .{ .call = call, .started_ms = call.started_ms, .until_ms = until_ms };
    }
    return null;
}

fn outputText(payload: std.json.Value) ?[]const u8 {
    const output = field(payload, "output") orelse return null;
    return switch (output) {
        .string => |text| text,
        .array => |parts| if (parts.items.len > 0) string(parts.items[0], "text") else null,
        else => null,
    };
}

fn parseLine(arena: std.mem.Allocator, line: []const u8) ?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch null;
}

/// `parseTimestampMs` drops the fraction, but calls and commands are only
/// milliseconds apart.
fn parseMillis(timestamp: []const u8) ?i64 {
    const seconds_ms = parseTimestampMs(timestamp) orelse return null;
    if (timestamp.len < "2026-12-22T19:20:42.911Z".len) return seconds_ms;
    return seconds_ms + (std.fmt.parseInt(i64, timestamp[20..23], 10) catch return null);
}

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(name) else null;
}

fn string(value: std.json.Value, name: []const u8) ?[]const u8 {
    const found = field(value, name) orelse return null;
    return if (found == .string) found.string else null;
}

fn integer(value: std.json.Value, name: []const u8) ?i64 {
    const found = field(value, name) orelse return null;
    return if (found == .integer) found.integer else null;
}

test "Stop ends only the command Codex was waiting for" {
    const Event = struct { ms: i64, kind: enum { command, poll, step, done }, id: []const u8 = "" };
    const Record = struct { ms: u16, id: []const u8, name: []const u8 = "exec", input: []const u8 = "", output: ?[]const u8 = null };
    const cut = "aborted by user after 1.0s";
    const done = "Script completed\\nWall time 1.2 seconds";
    const cases = [_]struct { records: []const Record, events: []const Event, awaited: []const []const u8 }{
        // Waiting for the build it just started; the server before it stays.
        .{
            .records = &.{ .{ .ms = 0, .id = "a", .output = done }, .{ .ms = 500, .id = "b", .output = cut } },
            .events = &.{ .{ .ms = 14, .kind = .command, .id = "11" }, .{ .ms = 514, .kind = .command, .id = "22" } },
            .awaited = &.{"22"},
        },
        // No call was open: the server may be meant to stay.
        .{
            .records = &.{.{ .ms = 0, .id = "a", .output = done }},
            .events = &.{.{ .ms = 14, .kind = .command, .id = "11" }},
            .awaited = &.{},
        },
        // The open call is on something else.
        .{
            .records = &.{ .{ .ms = 0, .id = "a", .output = done }, .{ .ms = 500, .id = "b", .input = "tools.mcp__verde__navigate_browser({})", .output = cut } },
            .events = &.{ .{ .ms = 14, .kind = .command, .id = "11" }, .{ .ms = 520, .kind = .step } },
            .awaited = &.{},
        },
        // Reading an earlier command by number, but not a longer number.
        .{
            .records = &.{ .{ .ms = 0, .id = "a", .output = done }, .{ .ms = 500, .id = "b", .input = "tools.write_stdin({session_id:22,chars:'',yield_time_ms:9})", .output = cut } },
            .events = &.{ .{ .ms = 14, .kind = .command, .id = "22" }, .{ .ms = 300, .kind = .command, .id = "2" } },
            .awaited = &.{"22"},
        },
        .{
            .records = &.{.{ .ms = 500, .id = "b", .name = "write_stdin", .input = "{\\\"session_id\\\":22,\\\"chars\\\":\\\"\\\"}", .output = cut }},
            .events = &.{.{ .ms = 14, .kind = .command, .id = "22" }},
            .awaited = &.{"22"},
        },
        // Typing into a server is not waiting for it.
        .{
            .records = &.{.{ .ms = 500, .id = "b", .input = "tools.write_stdin({session_id:22,chars:'r'})", .output = cut }},
            .events = &.{.{ .ms = 14, .kind = .command, .id = "22" }},
            .awaited = &.{},
        },
        // One script starts a server, then a build.
        .{
            .records = &.{.{ .ms = 0, .id = "a", .output = cut }},
            .events = &.{ .{ .ms = 14, .kind = .command, .id = "11" }, .{ .ms = 1100, .kind = .command, .id = "22" } },
            .awaited = &.{"22"},
        },
        // One script starts two commands at once, or returns to the first.
        .{
            .records = &.{.{ .ms = 0, .id = "a", .output = cut }},
            .events = &.{ .{ .ms = 14, .kind = .command, .id = "11" }, .{ .ms = 20, .kind = .command, .id = "22" } },
            .awaited = &.{ "11", "22" },
        },
        .{
            .records = &.{.{ .ms = 0, .id = "a", .output = cut }},
            .events = &.{ .{ .ms = 14, .kind = .command, .id = "11" }, .{ .ms = 1100, .kind = .command, .id = "22" }, .{ .ms = 2200, .kind = .poll, .id = "11" } },
            .awaited = &.{"11"},
        },
        // `wait` is on the script that started the build, not on a later call's
        // server.
        .{
            .records = &.{ .{ .ms = 0, .id = "a", .output = "Script running with cell ID g1:7\\nWall time" }, .{ .ms = 900, .id = "w", .name = "wait", .input = "{\\\"cell_id\\\":\\\"g1:7\\\"}", .output = cut } },
            .events = &.{.{ .ms = 14, .kind = .command, .id = "22" }},
            .awaited = &.{"22"},
        },
        .{
            .records = &.{ .{ .ms = 0, .id = "a", .output = "Script running with cell ID g1:7\\nWall time" }, .{ .ms = 400, .id = "b", .output = done }, .{ .ms = 900, .id = "w", .name = "wait", .input = "{\\\"cell_id\\\":\\\"g1:7\\\"}", .output = cut } },
            .events = &.{ .{ .ms = 14, .kind = .command, .id = "22" }, .{ .ms = 414, .kind = .command, .id = "11" } },
            .awaited = &.{},
        },
        // A finished command is gone.
        .{
            .records = &.{.{ .ms = 0, .id = "a", .output = cut }},
            .events = &.{ .{ .ms = 14, .kind = .command, .id = "22" }, .{ .ms = 300, .kind = .done, .id = "22" } },
            .awaited = &.{},
        },
    };

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const second_ms = parseTimestampMs("2026-12-22T19:20:42Z").?;
    for (cases, 0..) |case, case_index| {
        errdefer std.debug.print("case {d}\n", .{case_index});
        var commands: RunningCommands = .{ .allocator = std.testing.allocator };
        defer commands.deinit();
        for (case.events) |event| {
            const at = second_ms + event.ms;
            const json = switch (event.kind) {
                .command => try std.fmt.allocPrint(arena, "{{\"method\":\"item/started\",\"params\":{{\"threadId\":\"t\",\"startedAtMs\":{d},\"item\":{{\"type\":\"commandExecution\",\"processId\":\"{s}\"}}}}}}", .{ at, event.id }),
                .step => try std.fmt.allocPrint(arena, "{{\"method\":\"item/started\",\"params\":{{\"threadId\":\"t\",\"startedAtMs\":{d},\"item\":{{\"type\":\"mcpToolCall\"}}}}}}", .{at}),
                .poll => try std.fmt.allocPrint(arena, "{{\"method\":\"item/commandExecution/terminalInteraction\",\"params\":{{\"threadId\":\"t\",\"processId\":\"{s}\"}}}}", .{event.id}),
                .done => try std.fmt.allocPrint(arena, "{{\"method\":\"item/completed\",\"params\":{{\"threadId\":\"t\",\"item\":{{\"type\":\"commandExecution\",\"processId\":\"{s}\"}}}}}}", .{event.id}),
            };
            try commands.observe(parseLine(arena, json).?, "t", at);
        }
        // Another chat's command never enters the list.
        try commands.observe(parseLine(arena, "{\"method\":\"item/started\",\"params\":{\"threadId\":\"other\",\"startedAtMs\":1,\"item\":{\"type\":\"commandExecution\",\"processId\":\"99\"}}}").?, "t", 0);

        var file: std.Io.Writer.Allocating = .init(arena);
        for (case.records) |record| {
            try file.writer.print("{{\"timestamp\":\"2026-12-22T19:20:42.{d:0>3}Z\",\"payload\":{{\"type\":\"custom_tool_call\",\"call_id\":\"{s}\",\"name\":\"{s}\",\"input\":\"{s}\"}}}}\n", .{ record.ms, record.id, record.name, record.input });
            if (record.output) |output| try file.writer.print("{{\"timestamp\":\"2026-12-22T19:20:43.000Z\",\"payload\":{{\"type\":\"custom_tool_call_output\",\"call_id\":\"{s}\",\"output\":\"{s}\"}}}}\n", .{ record.id, output });
        }
        try std.testing.expect(try parseCutOffCalls(arena, file.written(), "turn-1") == null);
        try file.writer.print("{{\"payload\":{{\"type\":\"turn_aborted\",\"turn_id\":\"turn-1\",\"started_at\":{d}}}}}\n", .{@divExact(second_ms, 1000)});
        const calls = (try parseCutOffCalls(arena, file.written(), "turn-1")).?;
        var awaited: usize = 0;
        for (commands.items.items) |command| {
            if (!commands.wasAwaited(command, calls)) continue;
            try std.testing.expect(awaited < case.awaited.len);
            try std.testing.expectEqualStrings(case.awaited[awaited], command.process_id);
            awaited += 1;
        }
        try std.testing.expectEqual(case.awaited.len, awaited);
    }
}

test "a Codex turn that ended by itself or an earlier turn cut nothing off" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const earlier =
        \\{"timestamp":"2026-12-22T19:20:42.100Z","payload":{"type":"function_call","call_id":"a","name":"exec_command","arguments":"{}"}}
        \\{"timestamp":"2026-12-22T19:20:43.100Z","payload":{"type":"function_call_output","call_id":"a","output":"aborted by user after 1.0s"}}
        \\
    ;
    const calls = try parseCutOffCalls(arena, earlier ++ "{\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"turn-2\"}}\n", "turn-2");
    try std.testing.expectEqual(0, calls.?.len);
    const later = try std.fmt.allocPrint(arena, "{s}{{\"payload\":{{\"type\":\"turn_aborted\",\"turn_id\":\"turn-2\",\"started_at\":{d}}}}}\n", .{ earlier, @divExact(parseTimestampMs("2026-12-22T19:20:50Z").?, 1000) });
    try std.testing.expectEqual(0, (try parseCutOffCalls(arena, later, "turn-2")).?.len);
}
