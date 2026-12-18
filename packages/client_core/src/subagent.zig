//! Read-only projection of a provider subagent's conversation (Claude Agent/Task, Codex collab
//! agent, OpenCode task, ACP/Muse/Pi subagent cards) from the parent thread's transcript rows and
//! live turn events. Mirrors desktop's `workspace_controller.zig` subagent view so Android and iOS
//! share one parser and never duplicate JSONL transcript decoding.
const std = @import("std");
const h = @import("host.zig");
const p = @import("projection.zig");
const m = @import("chat_models.zig");
const tool_body = @import("tool_body.zig");
const provider_types = @import("headless").provider_types;
const apply = @import("verde_remote").transcript_apply;

const A = std.mem.Allocator;
const E = h.ApiError;
const V = std.json.Value;
const eq = h.eq;

const UNTITLED = "Subagent";
const NO_PROMPT = "No task prompt was stored.";

pub const Source = struct {
    title: []const u8 = UNTITLED,
    title_is_fallback: bool = true,
    prompt: []const u8 = "",
    result: []const u8 = "",
    transcript: []const u8 = "",
    partial: []const u8 = "",
    status: []const u8 = "unknown",
    tool_call_id: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
};

/// True for live `tool_call_kind=subagent` rows and for already-persisted Claude/Codex/OpenCode/ACP
/// cards that stored the child as a generic (`other`/`mcp`) or untyped tool. Mirrors desktop's
/// `chat_types.looksLikeSubagentCard`.
pub fn isSubagentRow(row: m.Row) bool {
    if (!eq(row.role, "system")) return false;
    const author_subagent = std.ascii.eqlIgnoreCase(std.mem.trim(u8, row.author, " \n\r\t"), "Subagent");
    if (row.tool) |tool| {
        if (eq(tool.kind, "subagent")) return true;
        // Concrete built-in kinds are authoritative; generic `mcp` and `other` still check legacy
        // body markers so older persisted Claude/OpenCode cards remain recognized.
        if (eq(tool.kind, "read") or eq(tool.kind, "edit") or eq(tool.kind, "delete") or
            eq(tool.kind, "move") or eq(tool.kind, "search") or eq(tool.kind, "execute") or
            eq(tool.kind, "think") or eq(tool.kind, "fetch"))
        {
            return author_subagent;
        }
    }
    if (author_subagent) return true;
    if (provider_types.isSubagentToolName(tool_body.section(row.body, "Tool:\n") orelse "")) return true;
    if (std.mem.indexOf(u8, tool_body.section(row.body, "Input:\n") orelse "", "\"subagent_type\"") != null) return true;
    return std.mem.indexOf(u8, tool_body.section(row.body, "Output:\n") orelse "", "<task id=\"") != null;
}

/// Normalized subagent status matching `ChatSubagent.status`.
pub fn normalizeStatus(tool_status: []const u8) []const u8 {
    if (eq(tool_status, "pending") or eq(tool_status, "in_progress")) return "running";
    if (eq(tool_status, "completed")) return "completed";
    if (eq(tool_status, "failed")) return "failed";
    if (eq(tool_status, "cancelled")) return "aborted";
    return "unknown";
}

/// Header status label for the subagent view.
pub fn statusLabel(status: []const u8) []const u8 {
    if (eq(status, "running")) return "Running";
    if (eq(status, "completed")) return "Done";
    if (eq(status, "failed")) return "Failed";
    if (eq(status, "aborted")) return "Stopped";
    return "Unknown";
}

/// Stable identifier for an OpenCode child session (`ses_...`) named in a tool section.
pub fn childSessionId(text: []const u8) ?[]const u8 {
    for ([_][]const u8{ "<task id=\"", "\"sessionID\":\"", "\"sessionId\":\"" }) |prefix| {
        const start = std.mem.indexOf(u8, text, prefix) orelse continue;
        const rest = text[start + prefix.len ..];
        const end = std.mem.indexOfAny(u8, rest, "\"<") orelse continue;
        if (std.mem.startsWith(u8, rest[0..end], "ses_")) return rest[0..end];
    }
    return null;
}

/// Resolves a chain of 1+ subagent refs (`refs[0]` in the parent thread, `refs[1]` nested inside
/// `refs[0]`, etc.) into a `ChatSubagentView`. All allocations live in `a`.
pub fn project(
    a: A,
    parent_rows: []const m.Row,
    live_events: []const apply.ChatEvent,
    live_active: bool,
    refs: []const []const u8,
) E!m.SubagentView {
    if (refs.len == 0) return .{};
    var current_rows = parent_rows;
    var view: m.SubagentView = .{};
    for (refs, 0..) |ref, depth| {
        const source = (try resolveSource(a, current_rows, if (depth == 0 and live_active) live_events else &.{}, ref)) orelse return .{};
        const rows = try buildRows(a, source);
        view = .{
            .title = source.title,
            .status = source.status,
            .status_label = statusLabel(source.status),
            .running = eq(source.status, "running"),
            .rows = rows,
            .found = true,
        };
        current_rows = rows;
    }
    return view;
}

fn resolveSource(a: A, rows: []const m.Row, live_events: []const apply.ChatEvent, ref: []const u8) E!?Source {
    if (ref.len == 0) return null;

    // First, see if `ref` identifies a row by `row.id` whose `tool.id` or `session_id` lets us
    // merge resumed cards across turns.
    var canonical_call_id: ?[]const u8 = null;
    var canonical_session_id: ?[]const u8 = null;
    for (rows) |row| {
        if (!isSubagentRow(row)) continue;
        const call_id = if (row.tool) |tool| (if (tool.id.len > 0) tool.id else null) else null;
        const sess_id = rowSessionId(row.body);
        if (call_id != null and eq(call_id.?, ref)) {
            canonical_call_id = call_id;
            if (sess_id != null) canonical_session_id = sess_id;
            break;
        }
        if (sess_id != null and eq(sess_id.?, ref)) {
            canonical_session_id = sess_id;
            if (call_id != null) canonical_call_id = call_id;
            break;
        }
        if (eq(row.id, ref)) {
            canonical_call_id = call_id;
            canonical_session_id = sess_id;
            break;
        }
    }

    // Merge all matching cards oldest -> newest (background agents resumed in later turns stream
    // under the same call id or OpenCode session id).
    var merged: ?Source = null;
    for (rows) |row| {
        if (!isSubagentRow(row)) continue;
        const call_id = if (row.tool) |tool| (if (tool.id.len > 0) tool.id else null) else null;
        const sess_id = rowSessionId(row.body);
        const matches = (canonical_call_id != null and call_id != null and eq(call_id.?, canonical_call_id.?)) or
            (canonical_session_id != null and sess_id != null and eq(sess_id.?, canonical_session_id.?)) or
            (canonical_call_id == null and canonical_session_id == null and eq(row.id, ref));
        if (!matches) continue;
        const part = try parseRowSource(a, row);
        merged = try mergeSources(a, merged, part);
    }

    var source = merged orelse return null;
    // Live token-level partial text (`transcript_delta`) from the parent turn's raw events.
    if (live_events.len > 0) {
        if (source.tool_call_id orelse canonical_call_id) |call_id| {
            source.partial = try livePartialDelta(a, live_events, call_id);
        }
    }
    return source;
}

fn rowSessionId(body: []const u8) ?[]const u8 {
    return childSessionId(tool_body.section(body, "Output:\n") orelse tool_body.section(body, "Input:\n") orelse "");
}

fn parseRowSource(a: A, row: m.Row) E!Source {
    const tool_title = tool_body.section(row.body, "Tool:\n") orelse "";
    const input = tool_body.section(row.body, "Input:\n") orelse "";
    const output = tool_body.section(row.body, "Output:\n");
    const error_text = tool_body.section(row.body, "Error:\n");
    const transcript = tool_body.section(row.body, "Transcript:\n") orelse "";

    var description: []const u8 = "";
    var prompt: []const u8 = if (input.len > 0) input else tool_title;
    if (std.mem.startsWith(u8, input, "{")) {
        const parsed = std.json.parseFromSliceLeaky(V, a, input, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => V.null,
        };
        if (p.get(parsed, "description") == .string) description = p.s(parsed, "description");
        if (p.get(parsed, "prompt") == .string and p.s(parsed, "prompt").len > 0) prompt = p.s(parsed, "prompt");
    }

    var title: []const u8 = "";
    if (description.len > 0) {
        title = description;
    } else if (tool_title.len > 0 and !provider_types.isSubagentToolName(tool_title)) {
        title = tool_title;
    } else {
        title = firstNonEmptyLine(if (prompt.len > 0) prompt else withoutTranscript(row.body));
    }
    title = firstNonEmptyLine(title);
    const title_is_fallback = title.len == 0;
    const final_title = if (title_is_fallback) UNTITLED else clipUtf8(title, 200);
    const unescaped_prompt = try unescapeJsonString(a, prompt);
    const raw_result = error_text orelse output orelse "";
    const tool_status = if (row.tool) |tool| tool.status else "unknown";

    return .{
        .title = final_title,
        .title_is_fallback = title_is_fallback,
        .prompt = unescaped_prompt,
        .result = unwrapChildAgentResult(raw_result),
        .transcript = transcript,
        .partial = "",
        .status = normalizeStatus(tool_status),
        .tool_call_id = if (row.tool) |tool| (if (tool.id.len > 0) tool.id else null) else null,
        .session_id = childSessionId(output orelse input),
    };
}

/// Folds a later card for the same child into earlier ones: the first card carries the task
/// prompt, later cards append transcript lines, and the newest definite status/result win.
fn mergeSources(a: A, older_opt: ?Source, newer: Source) E!Source {
    const older = older_opt orelse return newer;
    const transcript = if (older.transcript.len == 0)
        newer.transcript
    else if (newer.transcript.len == 0)
        older.transcript
    else blk: {
        const sep: []const u8 = if (older.transcript[older.transcript.len - 1] != '\n') "\n" else "";
        break :blk try std.mem.concat(a, u8, &.{ older.transcript, sep, newer.transcript });
    };
    const title = if (!newer.title_is_fallback) newer.title else older.title;
    const title_is_fallback = newer.title_is_fallback and older.title_is_fallback;
    const prompt = if (older.prompt.len > 0) older.prompt else newer.prompt;
    const result = if (newer.result.len > 0) newer.result else older.result;
    const status = if (!eq(newer.status, "unknown")) newer.status else older.status;
    return .{
        .title = title,
        .title_is_fallback = title_is_fallback,
        .prompt = prompt,
        .result = result,
        .transcript = transcript,
        .partial = newer.partial,
        .status = status,
        .tool_call_id = newer.tool_call_id orelse older.tool_call_id,
        .session_id = newer.session_id orelse older.session_id,
    };
}

/// Replays live `tool_call` events for `call_id` to extract the ephemeral `transcript_delta`
/// buffer (cleared whenever a settled `transcript` chunk lands or the call reaches a terminal
/// status), matching desktop's `utils.upsertPendingToolCallEvent`.
fn livePartialDelta(a: A, events: []const apply.ChatEvent, call_id: []const u8) E![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (events) |event| {
        if (!eq(event.kind, "tool_call")) continue;
        const decoded = h.parse(a, event.payload_json) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (!eq(p.s(decoded, "call_id"), call_id)) continue;
        const status = p.s(decoded, "status");
        const terminal_status = eq(status, "completed") or eq(status, "failed") or eq(status, "cancelled");
        if (p.s(decoded, "transcript").len > 0 or terminal_status) {
            buf.clearRetainingCapacity();
        }
        const delta = p.s(decoded, "transcript_delta");
        if (delta.len > 0 and !terminal_status) {
            try buf.appendSlice(a, delta);
        }
    }
    return buf.items;
}

const BuilderRow = union(enum) {
    text: struct {
        role: []const u8,
        kind: []const u8,
        author: []const u8,
        body: std.ArrayList(u8),
        delivery: []const u8 = "committed",
    },
    tool: struct {
        call_id: []const u8,
        title: []const u8 = "",
        kind: []const u8 = "other",
        status: []const u8 = "in_progress",
        input: ?[]const u8 = null,
        output: ?[]const u8 = null,
        error_text: ?[]const u8 = null,
        transcript: std.ArrayList(u8) = .empty,
    },
};

fn buildRows(a: A, source: Source) E![]const m.Row {
    var items: std.ArrayList(BuilderRow) = .empty;

    // 1. Task prompt (user bubble).
    try appendTextRow(a, &items, "user", "message", "You", if (source.prompt.len > 0) source.prompt else NO_PROMPT, "committed");

    // 2. Streamed JSONL transcript activity.
    var lines = std.mem.splitScalar(u8, source.transcript, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \r\t");
        if (line.len == 0) continue;
        appendTranscriptEntry(a, &items, line) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
    }

    // 3. Live partial text (`transcript_delta`).
    if (std.mem.trim(u8, source.partial, " \n\r\t").len > 0) {
        try appendChildText(a, &items, source.partial, "streaming");
    }

    // 4. Final result or status note.
    const result = std.mem.trim(u8, source.result, " \n\r\t");
    if (result.len > 0) {
        if (!resultRepeatsLastText(items.items, result)) {
            try appendTextRow(a, &items, "assistant", "message", "Child agent", result, "committed");
        }
    } else {
        try appendTextRow(a, &items, "system", "message", "Child agent", statusFallback(source.status), "committed");
    }

    // Materialize into `ChatRow`s.
    const out = try a.alloc(m.Row, items.items.len);
    for (items.items, 0..) |item, idx| {
        out[idx] = switch (item) {
            .text => |t| .{
                .id = if (idx == 0) "sub:prompt" else try std.fmt.allocPrint(a, "sub:row:{d}", .{idx}),
                .role = t.role,
                .kind = t.kind,
                .author = t.author,
                .body = t.body.items,
                .delivery = t.delivery,
            },
            .tool => |tool| try materializeToolRow(a, tool, idx),
        };
    }
    return out;
}

fn materializeToolRow(a: A, tool: @FieldType(BuilderRow, "tool"), idx: usize) E!m.Row {
    const is_sub = eq(tool.kind, "subagent") or provider_types.isSubagentToolName(tool.title);
    const kind = if (is_sub) "subagent" else tool.kind;
    const author: []const u8 = if (is_sub) "Subagent" else if (eq(kind, "think")) "Thinking" else if (tool.title.len > 0) tool.title else "Tool";
    const body = try formatToolBody(a, tool.title, tool.input, tool.output, tool.error_text, if (tool.transcript.items.len > 0) tool.transcript.items else null);
    const parsed = try tool_body.parse(a, kind, author, body);
    return .{
        .id = if (tool.call_id.len > 0)
            try std.fmt.allocPrint(a, "sub:tool:{s}", .{tool.call_id})
        else
            try std.fmt.allocPrint(a, "sub:tool:{d}", .{idx}),
        .role = "system",
        .kind = "tool",
        .author = author,
        .body = body,
        .tool = .{
            .id = tool.call_id,
            .kind = kind,
            .status = tool.status,
            .title = parsed.title,
            .summary = parsed.summary,
            .input = parsed.input,
            .output = parsed.output,
            .@"error" = parsed.@"error",
        },
    };
}

fn formatToolBody(
    a: A,
    title: []const u8,
    input: ?[]const u8,
    output: ?[]const u8,
    error_text: ?[]const u8,
    transcript: ?[]const u8,
) E![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const Section = struct { label: []const u8, value: ?[]const u8 };
    const sections = [_]Section{
        .{ .label = "Tool:\n", .value = if (title.len > 0) title else null },
        .{ .label = "Input:\n", .value = input },
        .{ .label = "Output:\n", .value = output },
        .{ .label = "Error:\n", .value = error_text },
        .{ .label = "Transcript:\n", .value = transcript },
    };
    for (sections) |sec| {
        const val = sec.value orelse continue;
        if (val.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(a, "\n\n");
        try out.appendSlice(a, sec.label);
        try out.appendSlice(a, val);
    }
    return out.items;
}

fn appendTranscriptEntry(a: A, items: *std.ArrayList(BuilderRow), line: []const u8) E!void {
    const parsed = std.json.parseFromSliceLeaky(V, a, line, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    if (parsed != .object) return;
    const object = parsed.object;
    const entry_type = p.s(parsed, "type");
    if (entry_type.len == 0) return;

    // Nested subagent activity: route into the card that launched it so nested drilldown works.
    const nested_parent = p.s(parsed, "parent");
    if (nested_parent.len > 0) {
        const nested_line = try nestedTranscriptLine(a, object);
        try upsertTool(a, items, nested_parent, "", "subagent", null, null, null, null, nested_line);
        return;
    }

    if (eq(entry_type, "text")) {
        const text = p.s(parsed, "text");
        try appendChildText(a, items, text, "committed");
        return;
    }
    if (eq(entry_type, "thinking")) {
        const text = p.s(parsed, "text");
        if (std.mem.trim(u8, text, " \n\r\t").len == 0) return;
        try appendTextRow(a, items, "system", "tool", "Thinking", text, "committed");
        return;
    }

    const call_id = p.s(parsed, "id");
    if (call_id.len == 0) return;
    if (eq(entry_type, "tool_use")) {
        const title = p.s(parsed, "title");
        const kind_raw = p.s(parsed, "kind");
        const kind: ?[]const u8 = if (kind_raw.len > 0) kind_raw else if (provider_types.isSubagentToolName(title)) "subagent" else null;
        const input: ?[]const u8 = if (p.get(parsed, "input") == .string) p.s(parsed, "input") else null;
        try upsertTool(a, items, call_id, title, kind, "in_progress", input, null, null, null);
        return;
    }
    if (eq(entry_type, "tool_result")) {
        const failed = p.yes(p.get(parsed, "is_error"));
        const output: ?[]const u8 = if (p.get(parsed, "output") == .string) p.s(parsed, "output") else null;
        try upsertTool(
            a,
            items,
            call_id,
            "",
            null,
            if (failed) "failed" else "completed",
            null,
            if (failed) null else output,
            if (failed) output else null,
            null,
        );
    }
}

fn upsertTool(
    a: A,
    items: *std.ArrayList(BuilderRow),
    call_id: []const u8,
    title: []const u8,
    kind: ?[]const u8,
    status: ?[]const u8,
    input: ?[]const u8,
    output: ?[]const u8,
    error_text: ?[]const u8,
    transcript_chunk: ?[]const u8,
) E!void {
    for (items.items) |*existing| {
        if (existing.* != .tool) continue;
        if (!eq(existing.tool.call_id, call_id)) continue;
        if (title.len > 0) existing.tool.title = title;
        if (kind) |k| existing.tool.kind = k;
        if (status) |s| existing.tool.status = s;
        if (input) |v| existing.tool.input = v;
        if (output) |v| existing.tool.output = v;
        if (error_text) |v| existing.tool.error_text = v;
        if (transcript_chunk) |chunk| {
            if (existing.tool.transcript.items.len > 0 and existing.tool.transcript.items[existing.tool.transcript.items.len - 1] != '\n') {
                try existing.tool.transcript.append(a, '\n');
            }
            try existing.tool.transcript.appendSlice(a, chunk);
        }
        return;
    }
    var transcript: std.ArrayList(u8) = .empty;
    if (transcript_chunk) |chunk| try transcript.appendSlice(a, chunk);
    try items.append(a, .{ .tool = .{
        .call_id = call_id,
        .title = title,
        .kind = kind orelse "other",
        .status = status orelse "in_progress",
        .input = input,
        .output = output,
        .error_text = error_text,
        .transcript = transcript,
    } });
}

fn appendTextRow(
    a: A,
    items: *std.ArrayList(BuilderRow),
    role: []const u8,
    kind: []const u8,
    author: []const u8,
    body: []const u8,
    delivery: []const u8,
) E!void {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(a, body);
    try items.append(a, .{ .text = .{
        .role = role,
        .kind = kind,
        .author = author,
        .body = buf,
        .delivery = delivery,
    } });
}

fn appendChildText(a: A, items: *std.ArrayList(BuilderRow), text: []const u8, delivery: []const u8) E!void {
    if (std.mem.trim(u8, text, " \n\r\t").len == 0) return;
    if (items.items.len > 0) {
        const last = &items.items[items.items.len - 1];
        if (last.* == .text and eq(last.text.role, "assistant")) {
            try last.text.body.appendSlice(a, "\n\n");
            try last.text.body.appendSlice(a, text);
            if (eq(delivery, "streaming")) last.text.delivery = "streaming";
            return;
        }
    }
    try appendTextRow(a, items, "assistant", "message", "Child agent", text, delivery);
}

fn resultRepeatsLastText(items: []const BuilderRow, result: []const u8) bool {
    if (items.len == 0) return false;
    const last = items[items.len - 1];
    if (last != .text or !eq(last.text.role, "assistant")) return false;
    var lines = std.mem.splitScalar(u8, last.text.body.items, '\n');
    const first_line = std.mem.trim(u8, lines.first(), " \r\t");
    if (first_line.len < 16) return eq(std.mem.trim(u8, last.text.body.items, " \n\r\t"), result);
    return std.mem.indexOf(u8, result, first_line) != null;
}

fn statusFallback(status: []const u8) []const u8 {
    if (eq(status, "running")) return "This subagent is still running.";
    if (eq(status, "aborted")) return "This subagent was cancelled.";
    if (eq(status, "failed")) return "This subagent failed.";
    return "This subagent finished without a stored transcript.";
}

fn nestedTranscriptLine(a: A, object: std.json.ObjectMap) E![]const u8 {
    var writer: std.Io.Writer.Allocating = .init(a);
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{} };
    stringify.beginObject() catch return error.OutOfMemory;
    var it = object.iterator();
    while (it.next()) |field| {
        if (eq(field.key_ptr.*, "parent")) continue;
        stringify.objectField(field.key_ptr.*) catch return error.OutOfMemory;
        stringify.write(field.value_ptr.*) catch return error.OutOfMemory;
    }
    stringify.endObject() catch return error.OutOfMemory;
    writer.writer.writeByte('\n') catch return error.OutOfMemory;
    return writer.toOwnedSlice() catch return error.OutOfMemory;
}

fn unwrapChildAgentResult(text: []const u8) []const u8 {
    const start_tag = "<task_result>";
    const end_tag = "</task_result>";
    const start = std.mem.indexOf(u8, text, start_tag) orelse return std.mem.trim(u8, text, " \n\r\t");
    const from = start + start_tag.len;
    const end = std.mem.indexOf(u8, text[from..], end_tag) orelse return std.mem.trim(u8, text[from..], " \n\r\t");
    return std.mem.trim(u8, text[from .. from + end], " \n\r\t");
}

fn unescapeJsonString(a: A, raw: []const u8) E![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw;
    const quoted = try std.mem.concat(a, u8, &.{ "\"", raw, "\"" });
    const parsed = std.json.parseFromSliceLeaky([]const u8, a, quoted, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return raw,
    };
    return parsed;
}

fn withoutTranscript(body: []const u8) []const u8 {
    if (std.mem.startsWith(u8, body, "Transcript:\n")) return "";
    const end = std.mem.indexOf(u8, body, "\n\nTranscript:\n") orelse return body;
    return body[0..end];
}

fn firstNonEmptyLine(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len > 0) return line;
    }
    return "";
}

fn clipUtf8(text: []const u8, max_len: usize) []const u8 {
    var end = @min(text.len, max_len);
    while (end < text.len and end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

test "subagent project decodes Claude transcript, tool calls, live delta, and nested subagent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const body =
        \\Tool:
        \\Agent
        \\
        \\Input:
        \\{"description":"Audit auth layer","prompt":"Check token refresh\\nand expiry","subagent_type":"Explore"}
        \\
        \\Output:
        \\<task_result>Found two issues in token refresh.</task_result>
        \\
        \\Transcript:
        \\{"type":"thinking","text":"Let me inspect auth.zig first."}
        \\{"type":"tool_use","id":"c1","title":"Read","kind":"read","input":"{\"path\":\"src/auth.zig\"}"}
        \\{"type":"tool_result","id":"c1","output":"fn refresh() {}"}
        \\{"type":"tool_use","id":"nested1","title":"Agent","kind":"subagent","input":"{\"description\":\"Check tests\",\"prompt\":\"Run auth tests\"}"}
        \\{"type":"text","parent":"nested1","text":"All 12 auth tests pass."}
        \\{"type":"tool_result","id":"nested1","output":"All 12 auth tests pass."}
        \\{"type":"text","text":"Found two issues in token refresh."}
    ;
    const rows = [_]m.Row{.{
        .id = "m1",
        .role = "system",
        .kind = "tool",
        .author = "Subagent",
        .body = body,
        .tool = .{ .id = "call_1", .kind = "subagent", .status = "completed" },
    }};

    const view = try project(a, &rows, &.{}, false, &.{"call_1"});
    try std.testing.expect(view.found);
    try std.testing.expectEqualStrings("Audit auth layer", view.title);
    try std.testing.expectEqualStrings("completed", view.status);
    try std.testing.expectEqualStrings("Done", view.status_label);
    try std.testing.expect(!view.running);
    // Prompt, Thinking, Read tool, nested subagent tool, child text (result deduplicated!).
    try std.testing.expectEqual(@as(usize, 5), view.rows.len);
    try std.testing.expectEqualStrings("user", view.rows[0].role);
    try std.testing.expectEqualStrings("Check token refresh\nand expiry", view.rows[0].body);
    try std.testing.expectEqualStrings("Thinking", view.rows[1].author);
    try std.testing.expectEqualStrings("read", view.rows[2].tool.?.kind);
    try std.testing.expectEqualStrings("src/auth.zig", view.rows[2].tool.?.summary.?);
    try std.testing.expectEqualStrings("subagent", view.rows[3].tool.?.kind);
    try std.testing.expectEqualStrings("assistant", view.rows[4].role);
    try std.testing.expectEqualStrings("Found two issues in token refresh.", view.rows[4].body);

    // Drill down into the nested subagent.
    const nested = try project(a, &rows, &.{}, false, &.{ "call_1", "nested1" });
    try std.testing.expect(nested.found);
    try std.testing.expectEqualStrings("Check tests", nested.title);
    try std.testing.expectEqual(@as(usize, 2), nested.rows.len);
    try std.testing.expectEqualStrings("Run auth tests", nested.rows[0].body);
    try std.testing.expectEqualStrings("All 12 auth tests pass.", nested.rows[1].body);
}

test "subagent project merges resumed background cards and streams live transcript_delta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rows = [_]m.Row{
        .{
            .id = "m1",
            .role = "system",
            .kind = "tool",
            .author = "Subagent",
            .body = "Tool:\nAgent\n\nInput:\n{\"description\":\"Index repo\",\"prompt\":\"Scan files\"}\n\nTranscript:\n{\"type\":\"text\",\"text\":\"Starting scan.\"}",
            .tool = .{ .id = "call_bg", .kind = "subagent", .status = "in_progress" },
        },
        .{
            .id = "m2",
            .role = "system",
            .kind = "tool",
            .author = "Subagent",
            .body = "Transcript:\n{\"type\":\"tool_use\",\"id\":\"t1\",\"title\":\"Grep\",\"kind\":\"search\",\"input\":\"{\\\"pattern\\\":\\\"foo\\\"}\"}",
            .tool = .{ .id = "call_bg", .kind = "subagent", .status = "in_progress" },
        },
    };
    const events = [_]apply.ChatEvent{
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"call_bg\",\"transcript_delta\":\"Looking at \"}" },
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"call_bg\",\"transcript_delta\":\"src/main.zig...\"}" },
    };

    const view = try project(a, &rows, &events, true, &.{"call_bg"});
    try std.testing.expect(view.found);
    try std.testing.expectEqualStrings("Index repo", view.title);
    try std.testing.expect(view.running);
    try std.testing.expectEqualStrings("Running", view.status_label);
    // Prompt, "Starting scan.", Grep tool, streaming partial, running status note.
    try std.testing.expectEqual(@as(usize, 5), view.rows.len);
    try std.testing.expectEqualStrings("Looking at src/main.zig...", view.rows[3].body);
    try std.testing.expectEqualStrings("streaming", view.rows[3].delivery);
    try std.testing.expectEqualStrings("This subagent is still running.", view.rows[4].body);
}

test "subagent detection covers legacy persisted cards across providers" {
    const legacy_claude: m.Row = .{
        .id = "m1",
        .role = "system",
        .kind = "tool",
        .author = "Tool",
        .body = "Tool:\nTask\n\nInput:\n{\"subagent_type\":\"Explore\",\"prompt\":\"Hi\"}",
        .tool = .{ .id = "c1", .kind = "other", .status = "completed" },
    };
    const acp_invoke: m.Row = .{
        .id = "m2",
        .role = "system",
        .kind = "tool",
        .author = "Tool",
        .body = "Tool:\ninvoke_subagent\n\nInput:\n{\"prompt\":\"Check\"}",
        .tool = .{ .id = "c2", .kind = "other", .status = "completed" },
    };
    const normal_read: m.Row = .{
        .id = "m3",
        .role = "system",
        .kind = "tool",
        .author = "Read",
        .body = "Tool:\nRead\n\nInput:\n{\"path\":\"README.md\",\"subagent_type\":\"x\"}",
        .tool = .{ .id = "c3", .kind = "read", .status = "completed" },
    };
    try std.testing.expect(isSubagentRow(legacy_claude));
    try std.testing.expect(isSubagentRow(acp_invoke));
    try std.testing.expect(!isSubagentRow(normal_read));
}
