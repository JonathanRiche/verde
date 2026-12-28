//! Pure conversion of streamed chat events into durable transcript rows.
//!
//! This module intentionally has no desktop state, Palette, or SDL dependency.
//! Its ordering and merge rules mirror the GUI's pending timeline reducer so a
//! daemon commit can produce the same transcript as the live desktop.

const std = @import("std");
const headless = @import("headless");
const store_protocol = headless.store_protocol;

pub const ChatEvent = struct {
    kind: []const u8,
    payload_json: []const u8,
};

pub const Event = ChatEvent;

pub const WorkerStatus = enum {
    completed,
    failed,
    aborted,
    interrupted,
};

pub const WorkerOutcome = struct {
    /// Live overlays preserve in-progress tool states; durable callers keep the default.
    streaming: bool = false,
    status: WorkerStatus,
    provider: []const u8 = "",
    reply_text: []const u8 = "",
    failure_message: ?[]const u8 = null,
    /// Compatibility spelling for worker implementations that call this an error.
    error_message: ?[]const u8 = null,
    followup_pending: bool = false,
    local_command: bool = false,
};

pub const Outcome = WorkerOutcome;
pub const FinalWorkerOutcome = WorkerOutcome;

const Row = struct {
    message: store_protocol.Message,
    tool_title: ?[]u8 = null,
    tool_input: ?[]u8 = null,
    tool_output: ?[]u8 = null,
    tool_error: ?[]u8 = null,
    tool_locations: ?[]u8 = null,
    tool_raw: ?[]u8 = null,
    tool_transcript: ?[]u8 = null,
};

const DiffFile = struct {
    path: []u8,
    additions: i64,
    deletions: i64,
    patch: ?[]u8,
};

const ParsedObject = struct {
    parsed: std.json.Parsed(std.json.Value),

    fn object(self: *const ParsedObject) !std.json.ObjectMap {
        if (self.parsed.value != .object) return error.InvalidDaemonResponse;
        return self.parsed.value.object;
    }
};

/// Apply an ordered stream and its terminal worker outcome into owned store rows.
pub fn apply(
    allocator: std.mem.Allocator,
    events: []const ChatEvent,
    outcome: WorkerOutcome,
) ![]store_protocol.Message {
    var rows: std.ArrayListUnmanaged(Row) = .empty;
    defer freeRows(allocator, &rows);
    var diff_files: std.ArrayListUnmanaged(DiffFile) = .empty;
    defer freeDiffFiles(allocator, &diff_files);
    var diff_has_turn_snapshot = false;
    var partial_text: std.ArrayListUnmanaged(u8) = .empty;
    defer partial_text.deinit(allocator);

    for (events) |event| {
        if (std.mem.eql(u8, event.kind, "assistant_delta")) {
            var payload = try parseObject(allocator, event.payload_json);
            defer payload.parsed.deinit();
            const object = try payload.object();
            const text = jsonString(object, "text") orelse continue;
            try partial_text.appendSlice(allocator, text);
        } else if (std.mem.eql(u8, event.kind, "message") or std.mem.eql(u8, event.kind, "steer")) {
            try flushAssistant(allocator, &rows, &partial_text, outcome.provider);
            try appendMessageEvent(allocator, &rows, event.payload_json);
        } else if (std.mem.eql(u8, event.kind, "tool_call")) {
            var payload = try parseObject(allocator, event.payload_json);
            defer payload.parsed.deinit();
            const object = try payload.object();
            const update = ToolUpdate.fromJson(object);
            // Content-less think events only toggle the GUI's liveness label.
            if (update.isTransientThink()) continue;
            // Updates to an existing row (a parallel subagent streaming into
            // its card, a background command finishing) insert nothing between
            // the text around them, so splitting there would fragment the reply.
            if (!hasToolRow(rows.items, update.call_id)) {
                try flushAssistant(allocator, &rows, &partial_text, outcome.provider);
            }
            try upsertTool(allocator, &rows, update);
        } else if (std.mem.eql(u8, event.kind, "diff")) {
            try applyDiffEvent(
                allocator,
                &rows,
                &diff_files,
                &diff_has_turn_snapshot,
                event.payload_json,
                &partial_text,
                outcome.provider,
            );
        }
        // thread_id, turn_id, and unknown event kinds carry turn metadata, not
        // transcript rows, so they intentionally do not affect ordering.
    }

    try flushAssistant(allocator, &rows, &partial_text, outcome.provider);
    if (!outcome.streaming) cancelLingeringTools(allocator, &rows);

    switch (outcome.status) {
        .completed => {
            if (!containsAssistant(rows.items) and visibleText(outcome.reply_text)) {
                _ = try appendOwnedRow(allocator, &rows, "assistant", providerLabel(outcome.provider), outcome.reply_text, null);
            }
        },
        .failed => {
            const failure = outcome.failure_message orelse outcome.error_message orelse "Provider request failed.";
            _ = try appendOwnedRow(allocator, &rows, "system", "System", failure, null);
        },
        .aborted, .interrupted => {
            if (!outcome.local_command and !outcome.followup_pending) {
                _ = try appendOwnedRow(
                    allocator,
                    &rows,
                    "system",
                    "Conversation interrupted",
                    "Tell the model what to do differently.",
                    null,
                );
            } else if (outcome.local_command and rows.items.len == 0) {
                _ = try appendOwnedRow(
                    allocator,
                    &rows,
                    "system",
                    "Command cancelled",
                    "The workspace command was cancelled before it completed.",
                    null,
                );
            }
        },
    }

    const result = try allocator.alloc(store_protocol.Message, rows.items.len);
    var detached: usize = 0;
    errdefer {
        for (result[0..detached]) |*message| freeMessage(allocator, message);
        allocator.free(result);
    }
    for (rows.items, 0..) |*row, index| {
        result[index] = row.message;
        row.message = undefined;
        freeToolMetadata(allocator, row);
        detached += 1;
    }
    rows.clearRetainingCapacity();
    return result;
}

/// Alias used by callers that prefer the operation's verb in its name.
pub fn applyEvents(
    allocator: std.mem.Allocator,
    events: []const ChatEvent,
    outcome: WorkerOutcome,
) ![]store_protocol.Message {
    return apply(allocator, events, outcome);
}

/// Release rows returned by `apply`.
pub fn freeMessages(allocator: std.mem.Allocator, messages: []store_protocol.Message) void {
    for (messages) |*message| freeMessage(allocator, message);
    allocator.free(messages);
}

const ToolUpdate = struct {
    call_id: []const u8 = "",
    title: []const u8 = "",
    kind: ?[]const u8 = null,
    status: ?[]const u8 = null,
    input: ?[]const u8 = null,
    output: ?[]const u8 = null,
    error_text: ?[]const u8 = null,
    locations: ?[]const u8 = null,
    raw: ?[]const u8 = null,
    transcript: ?[]const u8 = null,
    /// Skills the call opened, attached by the daemon (skill_use.zig).
    skill_uses: ?std.json.Value = null,

    /// `transcript_delta` is deliberately absent: partial child text is live
    /// display only, and the block it belongs to arrives again as a complete
    /// `transcript` entry, so persisting it would duplicate the text.
    fn fromJson(object: std.json.ObjectMap) ToolUpdate {
        return .{
            .call_id = jsonString(object, "call_id") orelse "",
            .title = jsonString(object, "title") orelse "",
            .kind = canonicalKind(jsonString(object, "kind")),
            .status = canonicalStatus(jsonString(object, "status")),
            .input = jsonString(object, "input"),
            .output = jsonString(object, "output"),
            .error_text = jsonString(object, "error_text"),
            .locations = jsonString(object, "locations"),
            .raw = jsonString(object, "raw"),
            .transcript = jsonString(object, "transcript"),
            .skill_uses = object.get("skill_uses"),
        };
    }

    fn isTransientThink(self: ToolUpdate) bool {
        if (self.kind == null or !std.mem.eql(u8, self.kind.?, "think")) return false;
        if (hasToolContent(self.input, self.output, self.error_text)) return false;
        const status = self.status orelse return false;
        return std.mem.eql(u8, status, "pending") or std.mem.eql(u8, status, "in_progress");
    }

    fn isTerminalThink(self: ToolUpdate) bool {
        if (self.kind == null or !std.mem.eql(u8, self.kind.?, "think")) return false;
        const status = self.status orelse return false;
        return (std.mem.eql(u8, status, "completed") or
            std.mem.eql(u8, status, "failed") or
            std.mem.eql(u8, status, "cancelled")) and
            !hasToolContent(self.input, self.output, self.error_text);
    }
};

fn parseObject(allocator: std.mem.Allocator, bytes: []const u8) !ParsedObject {
    return .{ .parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) };
}

fn jsonString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn jsonInteger(object: std.json.ObjectMap, key: []const u8) i64 {
    const value = object.get(key) orelse return 0;
    return if (value == .integer) value.integer else 0;
}

fn visibleText(value: []const u8) bool {
    return std.mem.trim(u8, value, &std.ascii.whitespace).len > 0;
}

fn hasToolContent(input: ?[]const u8, output: ?[]const u8, error_text: ?[]const u8) bool {
    return (input != null and visibleText(input.?)) or
        (output != null and visibleText(output.?)) or
        (error_text != null and visibleText(error_text.?));
}

fn canonicalKind(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    const known = [_][]const u8{ "read", "edit", "delete", "move", "search", "execute", "think", "fetch", "mcp", "subagent" };
    for (known) |item| if (std.mem.eql(u8, text, item)) return item;
    return "other";
}

fn canonicalStatus(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    const known = [_][]const u8{ "pending", "in_progress", "completed", "failed", "cancelled" };
    for (known) |item| if (std.mem.eql(u8, text, item)) return item;
    return "unknown";
}

fn providerLabel(provider: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(provider, "opencode") or std.mem.eql(u8, provider, "OpenCode")) return "OpenCode";
    if (std.ascii.eqlIgnoreCase(provider, "codex") or std.mem.eql(u8, provider, "Codex")) return "Codex";
    if (std.ascii.eqlIgnoreCase(provider, "claude") or std.mem.eql(u8, provider, "Claude")) return "Claude";
    if (std.ascii.eqlIgnoreCase(provider, "cursor") or std.mem.eql(u8, provider, "Cursor")) return "Cursor";
    if (std.ascii.eqlIgnoreCase(provider, "pi") or std.mem.eql(u8, provider, "Pi")) return "Pi";
    if (std.ascii.eqlIgnoreCase(provider, "fx") or std.mem.eql(u8, provider, "FX")) return "FX";
    if (std.ascii.eqlIgnoreCase(provider, "grok") or std.mem.eql(u8, provider, "Grok")) return "Grok";
    if (std.ascii.eqlIgnoreCase(provider, "muse") or std.mem.eql(u8, provider, "Muse")) return "Muse";
    if (std.ascii.eqlIgnoreCase(provider, "antigravity") or std.mem.eql(u8, provider, "Antigravity")) return "Antigravity";
    if (std.ascii.eqlIgnoreCase(provider, "custom_acp")) return "Agent";
    return if (provider.len == 0) "System" else provider;
}

fn flushAssistant(
    allocator: std.mem.Allocator,
    rows: *std.ArrayListUnmanaged(Row),
    partial_text: *std.ArrayListUnmanaged(u8),
    provider: []const u8,
) !void {
    if (partial_text.items.len == 0) return;
    if (!visibleText(partial_text.items)) {
        partial_text.clearRetainingCapacity();
        return;
    }
    _ = try appendOwnedRow(allocator, rows, "assistant", providerLabel(provider), partial_text.items, null);
    partial_text.clearRetainingCapacity();
}

fn appendMessageEvent(
    allocator: std.mem.Allocator,
    rows: *std.ArrayListUnmanaged(Row),
    payload_json: []const u8,
) !void {
    var payload = try parseObject(allocator, payload_json);
    defer payload.parsed.deinit();
    const object = try payload.object();
    const title = jsonString(object, "title") orelse "System";
    const body = jsonString(object, "body") orelse "";
    const side = jsonString(object, "mid_task_role") orelse "";
    const role: []const u8 = if (std.mem.eql(u8, side, "user")) "user" else if (std.mem.eql(u8, side, "assistant")) "assistant" else "system";
    const index = try appendOwnedRow(allocator, rows, role, title, body, object.get("message_id"));
    errdefer {
        freeRow(allocator, &rows.items[index]);
        _ = rows.orderedRemove(index);
    }
    try copyMessageAttachments(allocator, &rows.items[index].message, object);
}

fn appendOwnedRow(
    allocator: std.mem.Allocator,
    rows: *std.ArrayListUnmanaged(Row),
    role: []const u8,
    author: []const u8,
    body: []const u8,
    message_id_value: ?std.json.Value,
) !usize {
    var row: Row = .{
        .message = .{
            .message_id = "",
            .role = role,
            .author = try allocator.dupe(u8, author),
            .body = "",
        },
    };
    errdefer freeRow(allocator, &row);
    row.message.body = try allocator.dupe(u8, body);
    if (message_id_value) |value| if (value == .string and value.string.len > 0) {
        row.message.message_id = try allocator.dupe(u8, value.string);
    };
    try rows.append(allocator, row);
    return rows.items.len - 1;
}

fn copyMessageAttachments(
    allocator: std.mem.Allocator,
    message: *store_protocol.Message,
    object: std.json.ObjectMap,
) !void {
    if (object.get("images")) |value| if (value == .array) {
        var images = try allocator.alloc(store_protocol.Attachment, value.array.items.len);
        var count: usize = 0;
        errdefer {
            for (images[0..count]) |*image| freeAttachment(allocator, image);
            allocator.free(images);
        }
        for (value.array.items) |image_value| {
            images[count] = try copyAttachment(allocator, image_value);
            count += 1;
        }
        message.images = images;
    };
    if (object.get("image")) |value| if (value != .null) {
        message.image = try copyAttachment(allocator, value);
    };
}

fn copyAttachment(allocator: std.mem.Allocator, value: std.json.Value) !store_protocol.Attachment {
    if (value != .object) return error.InvalidDaemonResponse;
    const path = jsonString(value.object, "path") orelse "";
    const mime = jsonString(value.object, "mime") orelse "";
    return .{
        .path = try allocator.dupe(u8, path),
        .mime = try allocator.dupe(u8, mime),
        .byte_size = if (jsonInteger(value.object, "byte_size") > 0) @intCast(jsonInteger(value.object, "byte_size")) else 0,
        .attachment_id = if (jsonString(value.object, "attachment_id")) |id| try allocator.dupe(u8, id) else null,
    };
}

fn hasToolRow(rows: []const Row, call_id: []const u8) bool {
    if (call_id.len == 0) return false;
    for (rows) |row| {
        const existing_id = row.message.tool_call_id orelse continue;
        if (std.mem.eql(u8, existing_id, call_id)) return true;
    }
    return false;
}

fn upsertTool(
    allocator: std.mem.Allocator,
    rows: *std.ArrayListUnmanaged(Row),
    update: ToolUpdate,
) !void {
    if (update.call_id.len > 0) {
        for (rows.items, 0..) |*row, index| {
            const existing_id = row.message.tool_call_id orelse continue;
            if (!std.mem.eql(u8, existing_id, update.call_id)) continue;
            try mergeTool(allocator, row, update);
            if (isTerminalThinkRow(row)) {
                freeRow(allocator, &row.*);
                _ = rows.orderedRemove(index);
            }
            return;
        }
    }
    if (update.isTerminalThink()) return;

    const kind = update.kind orelse "other";
    const status = update.status orelse "unknown";
    const denied = toolDenied(status, update.error_text);
    const title = if (visibleText(update.title)) update.title else toolDefaultTitle(kind, status, denied);
    const author = toolDisplayAuthor(kind, status, denied);
    const body = try toolBodyAlloc(allocator, update, title, author);
    defer allocator.free(body);
    const index = try appendOwnedRow(allocator, rows, "system", author, body, null);
    errdefer {
        freeRow(allocator, &rows.items[index]);
        _ = rows.orderedRemove(index);
    }
    const row = &rows.items[index];
    row.message.tool_call_id = if (update.call_id.len > 0) try allocator.dupe(u8, update.call_id) else null;
    row.message.tool_call_kind = try allocator.dupe(u8, kind);
    row.message.tool_call_status = try allocator.dupe(u8, status);
    row.tool_title = if (visibleText(update.title)) try allocator.dupe(u8, update.title) else null;
    row.tool_input = try dupeOptional(allocator, update.input);
    row.tool_output = try dupeOptional(allocator, update.output);
    row.tool_error = try dupeOptional(allocator, update.error_text);
    row.tool_locations = try dupeOptional(allocator, update.locations);
    row.tool_raw = try dupeOptional(allocator, update.raw);
    row.tool_transcript = try dupeOptional(allocator, update.transcript);
    try setSkillUses(allocator, &row.message, update.skill_uses);
}

fn mergeTool(allocator: std.mem.Allocator, row: *Row, update: ToolUpdate) !void {
    if (visibleText(update.title)) try replaceOptional(allocator, &row.tool_title, update.title);
    if (update.input) |value| try replaceOptional(allocator, &row.tool_input, value);
    if (update.output) |value| try replaceOptional(allocator, &row.tool_output, value);
    if (update.error_text) |value| try replaceOptional(allocator, &row.tool_error, value);
    if (update.locations) |value| try replaceOptional(allocator, &row.tool_locations, value);
    if (update.raw) |value| try replaceOptional(allocator, &row.tool_raw, value);
    // Child transcripts stream as chunks; keep everything received so far.
    if (update.transcript) |value| try appendOptional(allocator, &row.tool_transcript, value);
    if (update.kind) |value| try replaceMessageOptional(allocator, &row.message.tool_call_kind, value);
    if (update.status) |value| try replaceMessageOptional(allocator, &row.message.tool_call_status, value);
    try setSkillUses(allocator, &row.message, update.skill_uses);

    const kind = row.message.tool_call_kind orelse "other";
    const status = row.message.tool_call_status orelse "unknown";
    const title = row.tool_title orelse "";
    const author = toolDisplayAuthor(kind, status, toolDenied(status, row.tool_error));
    const body = try toolBodyAlloc(allocator, .{
        .call_id = row.message.tool_call_id orelse "",
        .title = title,
        .kind = kind,
        .status = status,
        .input = row.tool_input,
        .output = row.tool_output,
        .error_text = row.tool_error,
        .locations = row.tool_locations,
        .raw = row.tool_raw,
        .transcript = row.tool_transcript,
    }, title, author);
    defer allocator.free(body);
    const owned_author = try allocator.dupe(u8, author);
    errdefer allocator.free(owned_author);
    const owned_body = try allocator.dupe(u8, body);
    allocator.free(row.message.author);
    allocator.free(row.message.body);
    row.message.author = owned_author;
    row.message.body = owned_body;
}

/// Replaces the row's uses with an event's; an event without any changes nothing.
fn setSkillUses(allocator: std.mem.Allocator, message: *store_protocol.Message, value: ?std.json.Value) !void {
    const items = switch (value orelse return) {
        .array => |array| array.items,
        else => return,
    };
    var uses: std.ArrayList(store_protocol.MessageSkillUse) = .empty;
    errdefer {
        for (uses.items) |use| freeSkillUse(allocator, use);
        uses.deinit(allocator);
    }
    for (items) |item| {
        if (item != .object) continue;
        const name = jsonString(item.object, "name") orelse continue;
        try uses.ensureUnusedCapacity(allocator, 1);
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        const path = try allocator.dupe(u8, jsonString(item.object, "path") orelse "");
        errdefer allocator.free(path);
        const companion_id = try allocator.dupe(u8, jsonString(item.object, "companion_id") orelse "");
        errdefer allocator.free(companion_id);
        const open = try allocator.dupe(u8, jsonString(item.object, "open") orelse "none");
        uses.appendAssumeCapacity(.{ .name = owned_name, .path = path, .companion_id = companion_id, .open = open });
    }
    if (uses.items.len == 0) return;
    const owned = try uses.toOwnedSlice(allocator);
    freeSkillUses(allocator, message.skill_uses);
    message.skill_uses = owned;
}

fn freeSkillUse(allocator: std.mem.Allocator, use: store_protocol.MessageSkillUse) void {
    allocator.free(use.name);
    allocator.free(use.path);
    allocator.free(use.companion_id);
    allocator.free(use.open);
}

fn freeSkillUses(allocator: std.mem.Allocator, uses: []const store_protocol.MessageSkillUse) void {
    if (uses.len == 0) return;
    for (uses) |use| freeSkillUse(allocator, use);
    allocator.free(uses);
}

fn replaceOptional(allocator: std.mem.Allocator, target: *?[]u8, value: []const u8) !void {
    const owned = try allocator.dupe(u8, value);
    if (target.*) |old| allocator.free(old);
    target.* = owned;
}

fn appendOptional(allocator: std.mem.Allocator, target: *?[]u8, value: []const u8) !void {
    const existing = target.* orelse {
        target.* = try allocator.dupe(u8, value);
        return;
    };
    const joined = try std.mem.concat(allocator, u8, &.{ existing, value });
    allocator.free(existing);
    target.* = joined;
}

fn replaceMessageOptional(allocator: std.mem.Allocator, target: *?[]const u8, value: []const u8) !void {
    const owned = try allocator.dupe(u8, value);
    if (target.*) |old| allocator.free(old);
    target.* = owned;
}

fn dupeOptional(allocator: std.mem.Allocator, value: ?[]const u8) !?[]u8 {
    return if (value) |text| try allocator.dupe(u8, text) else null;
}

fn isTerminalThinkRow(row: *const Row) bool {
    const kind = row.message.tool_call_kind orelse return false;
    const status = row.message.tool_call_status orelse return false;
    return std.mem.eql(u8, kind, "think") and
        (std.mem.eql(u8, status, "completed") or std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "cancelled")) and
        !hasToolContent(row.tool_input, row.tool_output, row.tool_error);
}

/// A cancelled call that somebody refused; other cancelled calls were stopped.
pub fn toolDenied(status: []const u8, error_text: ?[]const u8) bool {
    return std.mem.eql(u8, status, "cancelled") and std.mem.eql(u8, error_text orelse "", headless.provider_types.TOOL_DENIED_TEXT);
}

/// A command that may still wait for an answer hasn't run yet, so only a finished one says "Ran".
fn commandTitle(status: []const u8) []const u8 {
    if (std.mem.eql(u8, status, "pending") or std.mem.eql(u8, status, "in_progress")) return "Command";
    if (std.mem.eql(u8, status, "failed")) return "Command failed";
    if (std.mem.eql(u8, status, "cancelled")) return "Command stopped";
    return "Ran command";
}

fn deniedTitle(kind: []const u8) []const u8 {
    if (std.mem.eql(u8, kind, "read")) return "Read denied";
    if (std.mem.eql(u8, kind, "edit")) return "Edit denied";
    if (std.mem.eql(u8, kind, "delete")) return "Delete denied";
    if (std.mem.eql(u8, kind, "move")) return "Move denied";
    if (std.mem.eql(u8, kind, "search")) return "Search denied";
    if (std.mem.eql(u8, kind, "execute")) return "Command denied";
    if (std.mem.eql(u8, kind, "fetch")) return "Fetch denied";
    return "Tool denied";
}

fn toolDefaultTitle(kind: []const u8, status: []const u8, denied: bool) []const u8 {
    if (denied) return deniedTitle(kind);
    if (std.mem.eql(u8, kind, "read")) return "Read";
    if (std.mem.eql(u8, kind, "edit")) return "Edit";
    if (std.mem.eql(u8, kind, "delete")) return "Delete";
    if (std.mem.eql(u8, kind, "move")) return "Move";
    if (std.mem.eql(u8, kind, "search")) return "Search";
    if (std.mem.eql(u8, kind, "execute")) return commandTitle(status);
    if (std.mem.eql(u8, kind, "think")) return if (std.mem.eql(u8, status, "pending") or std.mem.eql(u8, status, "in_progress")) "Thinking" else "Think";
    if (std.mem.eql(u8, kind, "fetch")) return "Fetch";
    if (std.mem.eql(u8, kind, "mcp")) return "MCP tool";
    if (std.mem.eql(u8, kind, "subagent")) return "Subagent";
    // Provider-neutral: every harness emits `other` for tools it cannot
    // classify. Older rows persisted "Cursor tool"; renderers still accept it.
    return "Tool";
}

fn toolDisplayAuthor(kind: []const u8, status: []const u8, denied: bool) []const u8 {
    if (std.mem.eql(u8, kind, "mcp")) return "MCP tool";
    if (std.mem.eql(u8, kind, "subagent")) return "Subagent";
    return toolDefaultTitle(kind, status, denied);
}

fn toolBodyAlloc(
    allocator: std.mem.Allocator,
    update: ToolUpdate,
    title: []const u8,
    author: []const u8,
) ![]u8 {
    const Field = struct { label: []const u8, value: ?[]const u8 };
    const fields = [_]Field{
        .{ .label = "Input", .value = update.input },
        .{ .label = "Output", .value = update.output },
        .{ .label = "Error", .value = update.error_text },
        .{ .label = "Locations", .value = update.locations },
        // Last, so parent cards can trim it without disturbing other fields.
        .{ .label = "Transcript", .value = update.transcript },
    };
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var wrote = false;
    const generic_mcp = std.mem.eql(u8, update.kind orelse "other", "mcp") and
        (std.ascii.eqlIgnoreCase(title, "MCP: tool") or std.ascii.eqlIgnoreCase(title, "MCP tool"));
    if (visibleText(title) and !generic_mcp and !std.mem.eql(u8, title, author)) {
        try writer.writer.print("Tool:\n{s}", .{title});
        wrote = true;
    }
    for (fields) |field| {
        const value = field.value orelse continue;
        const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
        if (trimmed.len == 0) continue;
        const pretty = if (std.mem.eql(u8, update.kind orelse "other", "mcp"))
            try prettyJsonAlloc(allocator, trimmed)
        else
            null;
        defer if (pretty) |owned| allocator.free(owned);
        if (wrote) try writer.writer.writeAll("\n\n");
        try writer.writer.print("{s}:\n{s}", .{ field.label, pretty orelse trimmed });
        wrote = true;
    }
    if (!wrote) {
        const raw = update.raw orelse "";
        const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (trimmed.len > 0) {
            try writer.writer.print("Raw event:\n{s}", .{trimmed});
            wrote = true;
        }
    }
    if (!wrote) try writer.writer.writeAll(if (std.mem.eql(u8, update.kind orelse "other", "think")) "…" else update.status orelse "unknown");
    return try writer.toOwnedSlice();
}

fn prettyJsonAlloc(allocator: std.mem.Allocator, text: []const u8) !?[]u8 {
    if (text.len < 2 or (text[0] != '{' and text[0] != '[')) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object and parsed.value != .array) return null;
    var writer: std.Io.Writer.Allocating = .init(allocator);
    errdefer writer.deinit();
    var stringify: std.json.Stringify = .{ .writer = &writer.writer, .options = .{ .whitespace = .indent_2 } };
    try stringify.write(parsed.value);
    return try writer.toOwnedSlice();
}

fn applyDiffEvent(
    allocator: std.mem.Allocator,
    rows: *std.ArrayListUnmanaged(Row),
    diff_files: *std.ArrayListUnmanaged(DiffFile),
    has_turn_snapshot: *bool,
    payload_json: []const u8,
    partial_text: *std.ArrayListUnmanaged(u8),
    provider: []const u8,
) !void {
    var payload = try parseObject(allocator, payload_json);
    defer payload.parsed.deinit();
    const object = try payload.object();
    const files_value = object.get("files") orelse return error.InvalidDaemonResponse;
    if (files_value != .array) return error.InvalidDaemonResponse;
    const snapshot = std.mem.eql(u8, jsonString(object, "scope") orelse "incremental", "turn_snapshot");
    if (!snapshot and has_turn_snapshot.*) return;
    if (snapshot) freeDiffFiles(allocator, diff_files);
    if (snapshot) has_turn_snapshot.* = true;
    if (files_value.array.items.len == 0) return;
    for (files_value.array.items) |file_value| {
        if (file_value != .object) continue;
        const path = jsonString(file_value.object, "path") orelse continue;
        const additions = jsonInteger(file_value.object, "additions");
        const deletions = jsonInteger(file_value.object, "deletions");
        const patch = jsonString(file_value.object, "patch");
        var found = false;
        for (diff_files.items) |*existing| {
            if (!std.mem.eql(u8, existing.path, path)) continue;
            const owned_patch = try dupeOptional(allocator, patch);
            existing.additions = additions;
            existing.deletions = deletions;
            if (existing.patch) |old| allocator.free(old);
            existing.patch = owned_patch;
            found = true;
            break;
        }
        if (!found) try diff_files.append(allocator, .{
            .path = try allocator.dupe(u8, path),
            .additions = additions,
            .deletions = deletions,
            .patch = try dupeOptional(allocator, patch),
        });
    }
    if (diff_files.items.len == 0) return;
    try flushAssistant(allocator, rows, partial_text, provider);
    const body = try diffBodyAlloc(allocator, diff_files.items);
    defer allocator.free(body);
    for (rows.items) |*row| {
        if (std.mem.eql(u8, row.message.role, "system") and std.mem.eql(u8, row.message.author, "Changed files") and std.mem.startsWith(u8, row.message.body, "VERDE_DIFF_V2\n")) {
            const owned = try allocator.dupe(u8, body);
            allocator.free(row.message.body);
            row.message.body = owned;
            return;
        }
    }
    _ = try appendOwnedRow(allocator, rows, "system", "Changed files", body, null);
}

fn diffBodyAlloc(allocator: std.mem.Allocator, files: []const DiffFile) ![]u8 {
    var body: std.ArrayListUnmanaged(u8) = .empty;
    errdefer body.deinit(allocator);
    try body.appendSlice(allocator, "VERDE_DIFF_V2\n");
    for (files) |file| {
        const patch = file.patch orelse "";
        const header = try std.fmt.allocPrint(allocator, "FILE\t{d}\t{d}\t{d}\t{d}\n", .{ file.path.len, file.additions, file.deletions, patch.len });
        defer allocator.free(header);
        try body.appendSlice(allocator, header);
        try body.appendSlice(allocator, file.path);
        try body.appendSlice(allocator, patch);
    }
    return body.toOwnedSlice(allocator);
}

fn containsAssistant(rows: []const Row) bool {
    for (rows) |row| if (std.mem.eql(u8, row.message.role, "assistant") and std.mem.indexOf(u8, row.message.message_id, ":mid-task:") == null) return true;
    return false;
}

fn cancelLingeringTools(allocator: std.mem.Allocator, rows: *std.ArrayListUnmanaged(Row)) void {
    var index = rows.items.len;
    while (index > 0) {
        index -= 1;
        const row = &rows.items[index];
        const status = row.message.tool_call_status orelse continue;
        if (!std.mem.eql(u8, status, "pending") and !std.mem.eql(u8, status, "in_progress")) continue;
        const kind: []const u8 = row.message.tool_call_kind orelse "other";
        if (kind.len > 0 and
            std.mem.eql(u8, kind, "think") and
            !hasToolContent(row.tool_input, row.tool_output, row.tool_error))
        {
            freeRow(allocator, row);
            _ = rows.orderedRemove(index);
        } else {
            replaceMessageOptionalNoFail(allocator, &row.message.tool_call_status, "cancelled");
            if (std.mem.eql(u8, kind, "execute")) if (allocator.dupe(u8, commandTitle("cancelled"))) |author| {
                allocator.free(row.message.author);
                row.message.author = author;
            } else |_| {};
        }
    }
}

fn replaceMessageOptionalNoFail(allocator: std.mem.Allocator, target: *?[]const u8, value: []const u8) void {
    const owned = allocator.dupe(u8, value) catch return;
    if (target.*) |old| allocator.free(old);
    target.* = owned;
}

fn freeRows(allocator: std.mem.Allocator, rows: *std.ArrayListUnmanaged(Row)) void {
    for (rows.items) |*row| freeRow(allocator, row);
    rows.deinit(allocator);
    rows.* = .empty;
}

fn freeRow(allocator: std.mem.Allocator, row: *Row) void {
    freeMessage(allocator, &row.message);
    freeToolMetadata(allocator, row);
}

fn freeToolMetadata(allocator: std.mem.Allocator, row: *Row) void {
    if (row.tool_title) |value| allocator.free(value);
    if (row.tool_input) |value| allocator.free(value);
    if (row.tool_output) |value| allocator.free(value);
    if (row.tool_error) |value| allocator.free(value);
    if (row.tool_locations) |value| allocator.free(value);
    if (row.tool_raw) |value| allocator.free(value);
    if (row.tool_transcript) |value| allocator.free(value);
    row.tool_title = null;
    row.tool_input = null;
    row.tool_output = null;
    row.tool_error = null;
    row.tool_locations = null;
    row.tool_raw = null;
    row.tool_transcript = null;
}

fn freeMessage(allocator: std.mem.Allocator, message: *store_protocol.Message) void {
    if (message.message_id.len > 0) allocator.free(message.message_id);
    allocator.free(message.author);
    allocator.free(message.body);
    if (message.images.len > 0) {
        for (@constCast(message.images)) |*image| freeAttachment(allocator, image);
        allocator.free(message.images);
    }
    if (message.image) |*image| freeAttachment(allocator, image);
    if (message.tool_call_id) |value| allocator.free(value);
    if (message.tool_call_kind) |value| allocator.free(value);
    if (message.tool_call_status) |value| allocator.free(value);
    freeSkillUses(allocator, message.skill_uses);
    message.* = undefined;
}

fn freeAttachment(allocator: std.mem.Allocator, attachment: *store_protocol.Attachment) void {
    allocator.free(attachment.path);
    allocator.free(attachment.mime);
    if (attachment.attachment_id) |value| allocator.free(value);
}

fn freeDiffFiles(allocator: std.mem.Allocator, files: *std.ArrayListUnmanaged(DiffFile)) void {
    for (files.items) |file| {
        allocator.free(file.path);
        if (file.patch) |patch| allocator.free(patch);
    }
    files.deinit(allocator);
    files.* = .empty;
}

test "delta flushes at message, tool, and diff boundaries" {
    const allocator = std.testing.allocator;
    const events = [_]ChatEvent{
        .{ .kind = "assistant_delta", .payload_json = "{\"text\":\"hello\"}" },
        .{ .kind = "message", .payload_json = "{\"title\":\"Notice\",\"body\":\"ready\"}" },
        .{ .kind = "assistant_delta", .payload_json = "{\"text\":\"again\"}" },
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"c1\",\"kind\":\"read\",\"status\":\"completed\",\"input\":\"file\"}" },
        .{ .kind = "assistant_delta", .payload_json = "{\"text\":\"last\"}" },
        .{ .kind = "diff", .payload_json = "{\"files\":[{\"path\":\"a.zig\",\"additions\":1,\"deletions\":0}]}" },
        .{ .kind = "diff", .payload_json = "{\"scope\":\"turn_snapshot\",\"files\":[{\"path\":\"b.zig\",\"additions\":2,\"deletions\":1}]}" },
        .{ .kind = "diff", .payload_json = "{\"files\":[{\"path\":\"a.zig\",\"additions\":9,\"deletions\":9}]}" },
    };
    const messages = try apply(allocator, &events, .{ .status = .completed, .provider = "codex", .reply_text = "" });
    defer freeMessages(allocator, messages);
    try std.testing.expectEqual(@as(usize, 6), messages.len);
    try std.testing.expectEqualStrings("assistant", messages[0].role);
    try std.testing.expectEqualStrings("hello", messages[0].body);
    try std.testing.expectEqualStrings("Notice", messages[1].author);
    try std.testing.expectEqualStrings("again", messages[2].body);
    try std.testing.expectEqualStrings("Read", messages[3].author);
    try std.testing.expectEqualStrings("last", messages[4].body);
    try std.testing.expectEqualStrings("Changed files", messages[5].author);
    try std.testing.expect(std.mem.startsWith(u8, messages[5].body, "VERDE_DIFF_V2\n"));
    try std.testing.expect(std.mem.indexOf(u8, messages[5].body, "b.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, messages[5].body, "a.zig") == null);
}

test "updates to an existing tool row keep surrounding assistant text together" {
    const allocator = std.testing.allocator;
    const events = [_]ChatEvent{
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"a1\",\"title\":\"keeper\",\"kind\":\"subagent\",\"status\":\"in_progress\"}" },
        .{ .kind = "assistant_delta", .payload_json = "{\"text\":\"The pilot \"}" },
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"a1\",\"title\":\"\",\"kind\":\"subagent\",\"transcript_delta\":\"Gen\"}" },
        .{ .kind = "assistant_delta", .payload_json = "{\"text\":\"is live \"}" },
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"a1\",\"title\":\"\",\"kind\":\"subagent\",\"transcript_delta\":\"eration\"}" },
        .{ .kind = "assistant_delta", .payload_json = "{\"text\":\"now.\"}" },
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"a1\",\"kind\":\"subagent\",\"status\":\"completed\",\"output\":\"done\"}" },
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"c2\",\"kind\":\"execute\",\"status\":\"in_progress\",\"input\":\"ls\"}" },
        .{ .kind = "assistant_delta", .payload_json = "{\"text\":\"after\"}" },
    };
    const messages = try apply(allocator, &events, .{ .status = .completed, .provider = "codex" });
    defer freeMessages(allocator, messages);
    try std.testing.expectEqual(@as(usize, 4), messages.len);
    try std.testing.expectEqualStrings("Subagent", messages[0].author);
    try std.testing.expectEqualStrings("The pilot is live now.", messages[1].body);
    try std.testing.expectEqualStrings("c2", messages[2].tool_call_id.?);
    try std.testing.expectEqualStrings("after", messages[3].body);
}

test "lingering tools downgrade and content-less think is transient" {
    const allocator = std.testing.allocator;
    const events = [_]ChatEvent{
        .{ .kind = "tool_call", .payload_json = "{\"kind\":\"think\",\"status\":\"in_progress\"}" },
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"c1\",\"kind\":\"execute\",\"status\":\"in_progress\",\"input\":\"ls\"}" },
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"c2\",\"kind\":\"think\",\"status\":\"in_progress\",\"output\":\"reason\"}" },
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"c2\",\"status\":\"completed\"}" },
    };
    const messages = try apply(allocator, &events, .{ .status = .completed, .provider = "codex" });
    defer freeMessages(allocator, messages);
    try std.testing.expectEqual(@as(usize, 2), messages.len);
    try std.testing.expectEqualStrings("cancelled", messages[0].tool_call_status.?);
    try std.testing.expectEqualStrings("think", messages[1].tool_call_kind.?);
    try std.testing.expectEqualStrings("completed", messages[1].tool_call_status.?);
    try std.testing.expect(std.mem.indexOf(u8, messages[1].body, "reason") != null);
}

test "skill uses land on the tool row and survive later updates" {
    const allocator = std.testing.allocator;
    const use = "\"skill_uses\":[{\"name\":\"tiny\",\"path\":\"/s/tiny/SKILL.md\",\"companion_id\":\"\",\"open\":\"file\"}]";
    const events = [_]ChatEvent{
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"c1\",\"kind\":\"read\",\"status\":\"in_progress\",\"input\":\"x\"}" },
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"c1\",\"status\":\"completed\"," ++ use ++ "}" },
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"c1\",\"status\":\"completed\",\"output\":\"late\"}" },
        // The first event a client sees may already carry them.
        .{ .kind = "tool_call", .payload_json = "{\"kind\":\"read\",\"status\":\"completed\",\"input\":\"y\"," ++ use ++ "}" },
        .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"c3\",\"kind\":\"read\",\"status\":\"completed\",\"input\":\"z\",\"skill_uses\":[7,{}]}" },
    };
    const messages = try apply(allocator, &events, .{ .status = .completed, .provider = "codex" });
    defer freeMessages(allocator, messages);
    try std.testing.expectEqual(@as(usize, 3), messages.len);
    for (messages[0..2]) |message| {
        try std.testing.expectEqual(@as(usize, 1), message.skill_uses.len);
        try std.testing.expectEqualStrings("tiny", message.skill_uses[0].name);
        try std.testing.expectEqualStrings("/s/tiny/SKILL.md", message.skill_uses[0].path);
        try std.testing.expectEqualStrings("file", message.skill_uses[0].open);
    }
    try std.testing.expect(std.mem.indexOf(u8, messages[0].body, "late") != null);
    try std.testing.expectEqual(@as(usize, 0), messages[2].skill_uses.len);
}

test "a command says Ran only once it ran, and a refused call says denied" {
    const allocator = std.testing.allocator;
    const denied = "\"status\":\"cancelled\",\"error_text\":\"" ++ headless.provider_types.TOOL_DENIED_TEXT ++ "\"}";
    const started = "{\"call_id\":\"c1\",\"kind\":\"execute\",\"status\":\"in_progress\",\"input\":\"ls\"}";
    const cases = [_]struct { events: []const ChatEvent, live: bool = true, author: []const u8 }{
        .{ .author = "Command", .events = &.{.{ .kind = "tool_call", .payload_json = started }} },
        .{ .author = "Ran command", .events = &.{ .{ .kind = "tool_call", .payload_json = started }, .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"c1\",\"status\":\"completed\"}" } } },
        .{ .author = "Command denied", .events = &.{ .{ .kind = "tool_call", .payload_json = started }, .{ .kind = "tool_call", .payload_json = "{\"call_id\":\"c1\"," ++ denied } } },
        .{ .author = "Edit denied", .events = &.{.{ .kind = "tool_call", .payload_json = "{\"call_id\":\"e1\",\"kind\":\"edit\",\"input\":\"a.txt\"," ++ denied }} },
        // The turn ended while the command ran or waited.
        .{ .live = false, .author = "Command stopped", .events = &.{.{ .kind = "tool_call", .payload_json = started }} },
    };
    for (cases) |case| {
        const messages = try apply(allocator, case.events, .{ .status = .aborted, .streaming = case.live, .provider = "codex" });
        defer freeMessages(allocator, messages);
        try std.testing.expectEqualStrings(case.author, messages[0].author);
    }
}

test "a message row survives running out of memory at any point" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const messages = try apply(allocator, &.{.{ .kind = "message", .payload_json = "{\"title\":\"Notice\",\"body\":\"ready\",\"message_id\":\"m1\"}" }}, .{ .status = .completed });
            freeMessages(allocator, messages);
        }
    }.run, .{});
}

test "a tool row keeps its text when an update runs out of memory" {
    const allocator = std.testing.allocator;
    var rows: std.ArrayListUnmanaged(Row) = .empty;
    defer freeRows(allocator, &rows);
    try upsertTool(allocator, &rows, .{ .call_id = "c1", .kind = "execute", .status = "in_progress", .input = "ls" });
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        if (upsertTool(failing.allocator(), &rows, .{ .call_id = "c1", .status = "completed", .output = "a.txt" })) |_| break else |err| switch (err) {
            // The body's writer reports a failed allocation as its own error.
            error.OutOfMemory, error.WriteFailed => {},
        }
        try std.testing.expectEqualStrings("Command", rows.items[0].message.author);
        try std.testing.expectEqualStrings("Input:\nls", rows.items[0].message.body);
    }
    try std.testing.expectEqualStrings("Ran command", rows.items[0].message.author);
    try std.testing.expectEqualStrings("Input:\nls\n\nOutput:\na.txt", rows.items[0].message.body);
}

test "the changed files row keeps its list when an update runs out of memory" {
    const allocator = std.testing.allocator;
    var rows: std.ArrayListUnmanaged(Row) = .empty;
    defer freeRows(allocator, &rows);
    var files: std.ArrayListUnmanaged(DiffFile) = .empty;
    defer freeDiffFiles(allocator, &files);
    var partial: std.ArrayListUnmanaged(u8) = .empty;
    var snapshot = false;
    try applyDiffEvent(allocator, &rows, &files, &snapshot, "{\"files\":[{\"path\":\"a.zig\",\"additions\":1}]}", &partial, "codex");
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        if (applyDiffEvent(failing.allocator(), &rows, &files, &snapshot, "{\"files\":[{\"path\":\"a.zig\",\"additions\":2}]}", &partial, "codex")) |_| break else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqualStrings("VERDE_DIFF_V2\nFILE\t5\t1\t0\t0\na.zig", rows.items[0].message.body);
    }
    try std.testing.expectEqualStrings("VERDE_DIFF_V2\nFILE\t5\t2\t0\t0\na.zig", rows.items[0].message.body);
}

test "a changed file keeps its patch when an update runs out of memory" {
    const allocator = std.testing.allocator;
    var rows: std.ArrayListUnmanaged(Row) = .empty;
    defer freeRows(allocator, &rows);
    var files: std.ArrayListUnmanaged(DiffFile) = .empty;
    defer freeDiffFiles(allocator, &files);
    var partial: std.ArrayListUnmanaged(u8) = .empty;
    var snapshot = false;
    try applyDiffEvent(allocator, &rows, &files, &snapshot, "{\"files\":[{\"path\":\"a.zig\",\"patch\":\"+one\"}]}", &partial, "codex");
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        if (applyDiffEvent(failing.allocator(), &rows, &files, &snapshot, "{\"files\":[{\"path\":\"a.zig\",\"patch\":\"+two\"}]}", &partial, "codex")) |_| break else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        const patch = files.items[0].patch.?;
        try std.testing.expect(std.mem.eql(u8, patch, "+one") or std.mem.eql(u8, patch, "+two"));
    }
    try std.testing.expectEqualStrings("+two", files.items[0].patch.?);
}
