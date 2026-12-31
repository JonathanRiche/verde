//! Single-thread literal substring search over durable visible chat messages.
//!
//! Runs against a read-only SQLite snapshot using `messages(thread_id, sort_index)`
//! so search never blocks writers, adds zero disk bloat, and handles code
//! punctuation literally. Never logs queries or message bodies.

const std = @import("std");
const headless = @import("headless");
const db_types = @import("../db/types.zig");
const quiet_markers = @import("../chat/quiet_markers.zig");
const daemon_store = @import("store.zig");
const platform_runtime = @import("platform_runtime");

const store_protocol = headless.store_protocol;

pub const MAX_HITS_PER_MESSAGE: u32 = 256;
pub const SOFT_TIME_BUDGET_NS: u64 = 150 * std.time.ns_per_ms;

const HIDDEN_AUTHOR_PREFIX = "__verde_";
const HIDDEN_SYSTEM_AUTHORS = [_][]const u8{
    "Background command",
    "Backgrounded command",
    "Background task completed",
    "Background task failed",
    "Background task stopped",
};
const DIFF_MARKER_V2 = "VERDE_DIFF_V2\n";
const DIFF_MARKER_V1 = "EDITORTS_DIFF_V1\n";
const DECISION_RESOLVED_PREFIX = "[Verde decision resolved: ";
const DECISION_RESOLVED_FOOTER = "Continue the waiting work using this decision.";
const DECISION_RESOLVED_INTROS = [_][]const u8{
    "The user answered this pending decision:",
    "The companion decided this delegated item:",
};
const SYNTHETIC_QUESTION_PROMPTS = [_][]const u8{
    "[Verde] A crew question is ready for your review.",
    "[Verde] The user asked you to decide.",
};

/// Returns true for daemon/provider bookkeeping rows that never appear as
/// visible transcript content and must never be returned by search.
pub fn isHiddenInternalMessage(
    role: db_types.ChatRole,
    author: []const u8,
    message_id: []const u8,
    body: []const u8,
) bool {
    if (std.mem.startsWith(u8, author, HIDDEN_AUTHOR_PREFIX)) return true;
    if (role == .assistant and quiet_markers.isSuppressedQuietAssistant(body, false)) return true;
    if (role == .system) {
        for (HIDDEN_SYSTEM_AUTHORS) |hidden_author| {
            if (std.mem.eql(u8, author, hidden_author)) return true;
        }
    }
    if (headless.delegation_event.parse(message_id) != null) return true;
    if (std.mem.endsWith(u8, message_id, ":user") and std.mem.startsWith(u8, message_id, "turn:child-event:question:review:")) return true;
    if (role == .user or role == .system) {
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        for (SYNTHETIC_QUESTION_PROMPTS) |prompt| {
            if (std.mem.eql(u8, trimmed, prompt)) return true;
        }
    }
    return false;
}

/// Strips internal wire headers, decision-wake wrappers, and stripped child
/// transcript sections that are never shown verbatim to the user.
pub fn visibleSearchBody(body: []const u8) []const u8 {
    var slice = body;
    if (std.mem.startsWith(u8, slice, DIFF_MARKER_V2)) {
        slice = slice[DIFF_MARKER_V2.len..];
    } else if (std.mem.startsWith(u8, slice, DIFF_MARKER_V1)) {
        slice = slice[DIFF_MARKER_V1.len..];
    } else if (std.mem.startsWith(u8, std.mem.trimStart(u8, slice, " \t\r\n"), DECISION_RESOLVED_PREFIX)) {
        // Strip internal `[Verde decision resolved: ... (<id>)]`, intro, and continuation footer.
        const trimmed = std.mem.trim(u8, slice, " \t\r\n");
        if (std.mem.indexOfScalar(u8, trimmed, '\n')) |nl| {
            var rest = std.mem.trim(u8, trimmed[nl + 1 ..], " \t\r\n");
            for (DECISION_RESOLVED_INTROS) |intro| {
                if (std.mem.startsWith(u8, rest, intro)) {
                    rest = std.mem.trim(u8, rest[intro.len..], " \t\r\n");
                    break;
                }
            }
            if (std.mem.endsWith(u8, rest, DECISION_RESOLVED_FOOTER)) {
                rest = std.mem.trim(u8, rest[0 .. rest.len - DECISION_RESOLVED_FOOTER.len], " \t\r\n");
            }
            return rest;
        }
        return "";
    }
    // Parent tool cards strip internal `\nTranscript:\n...` child dumps from display.
    if (std.mem.find(u8, slice, "\nTranscript:\n")) |at| {
        slice = slice[0..at];
    }
    return slice;
}

/// Counts matches across visible diff file paths/patches (ignoring V2/V1
/// `FILE\t...` framing and byte lengths) or plain visible body text.
pub fn countVisibleMatches(body: []const u8, needle: []const u8, case_sensitive: bool) u32 {
    if (std.mem.startsWith(u8, body, DIFF_MARKER_V2)) {
        var total: u32 = 0;
        var rest = body[DIFF_MARKER_V2.len..];
        while (rest.len > 0 and total < MAX_HITS_PER_MESSAGE) {
            if (!std.mem.startsWith(u8, rest, "FILE\t")) break;
            const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse break;
            const header = rest["FILE\t".len..nl];
            rest = rest[nl + 1 ..];
            var cols = std.mem.splitScalar(u8, header, '\t');
            const path_len = std.fmt.parseInt(usize, cols.next() orelse break, 10) catch break;
            _ = cols.next() orelse break; // additions
            _ = cols.next() orelse break; // deletions
            const patch_len = std.fmt.parseInt(usize, cols.next() orelse break, 10) catch break;
            if (cols.next() != null) break;
            if (path_len > rest.len) break;
            const path = rest[0..path_len];
            rest = rest[path_len..];
            if (patch_len > rest.len) break;
            const patch = rest[0..patch_len];
            rest = rest[patch_len..];
            total = @min(MAX_HITS_PER_MESSAGE, total +| countMatches(path, needle, case_sensitive));
            if (total < MAX_HITS_PER_MESSAGE and patch.len > 0) {
                total = @min(MAX_HITS_PER_MESSAGE, total +| countMatches(patch, needle, case_sensitive));
            }
        }
        return total;
    }
    if (std.mem.startsWith(u8, body, DIFF_MARKER_V1)) {
        var total: u32 = 0;
        var rest = body[DIFF_MARKER_V1.len..];
        while (rest.len > 0 and total < MAX_HITS_PER_MESSAGE) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse break;
            const line = rest[0..nl];
            rest = rest[nl + 1 ..];
            if (line.len == 0 or !std.mem.startsWith(u8, line, "FILE\t")) continue;
            var cols = std.mem.splitScalar(u8, line["FILE\t".len..], '\t');
            const path = cols.next() orelse continue;
            _ = cols.next(); // additions
            _ = cols.next(); // deletions
            const patch_len = std.fmt.parseInt(usize, cols.next() orelse "0", 10) catch break;
            if (patch_len > rest.len) break;
            const patch = rest[0..patch_len];
            rest = rest[patch_len..];
            if (rest.len > 0 and rest[0] == '\n') rest = rest[1..];
            total = @min(MAX_HITS_PER_MESSAGE, total +| countMatches(path, needle, case_sensitive));
            if (total < MAX_HITS_PER_MESSAGE and patch.len > 0) {
                total = @min(MAX_HITS_PER_MESSAGE, total +| countMatches(patch, needle, case_sensitive));
            }
        }
        return total;
    }
    return countMatches(visibleSearchBody(body), needle, case_sensitive);
}

/// Counts non-overlapping literal occurrences of `needle` in `haystack`,
/// capped at `MAX_HITS_PER_MESSAGE`.
pub fn countMatches(haystack: []const u8, needle: []const u8, case_sensitive: bool) u32 {
    if (needle.len == 0 or haystack.len < needle.len) return 0;
    var count: u32 = 0;
    var pos: usize = 0;
    while (pos + needle.len <= haystack.len and count < MAX_HITS_PER_MESSAGE) {
        const found = if (case_sensitive)
            std.mem.find(u8, haystack[pos..], needle)
        else
            std.ascii.findIgnoreCase(haystack[pos..], needle);
        const rel = found orelse break;
        count += 1;
        pos += rel + needle.len;
    }
    return count;
}

pub fn decodeSearchCursor(cursor: ?[]const u8) daemon_store.StoreError!?usize {
    const value = cursor orelse return null;
    if (value.len < 3 or value[0] != 's' or value[1] != ':') return error.InvalidParams;
    for (value[2..]) |char| {
        if (char < '0' or char > '9') return error.InvalidParams;
    }
    return std.fmt.parseInt(usize, value[2..], 10) catch return error.InvalidParams;
}

pub fn encodeSearchCursor(allocator: std.mem.Allocator, index: usize) daemon_store.StoreError![]u8 {
    return std.fmt.allocPrint(allocator, "s:{d}", .{index}) catch return error.OutOfMemory;
}

fn toolCallKindNameFromCode(code: i64) []const u8 {
    const names = [_][]const u8{ "read", "edit", "delete", "move", "search", "execute", "think", "fetch", "mcp", "other", "subagent" };
    if (code < 0 or code >= names.len) return "other";
    return names[@intCast(code)];
}

pub fn searchThread(
    allocator: std.mem.Allocator,
    store: *daemon_store.Store,
    request: store_protocol.MessageSearchRequest,
) daemon_store.StoreError!store_protocol.MessageSearchResult {
    return searchThreadWithBudget(allocator, store, request, SOFT_TIME_BUDGET_NS);
}

pub fn searchThreadWithBudget(
    allocator: std.mem.Allocator,
    store: *daemon_store.Store,
    request: store_protocol.MessageSearchRequest,
    time_budget_ns: u64,
) daemon_store.StoreError!store_protocol.MessageSearchResult {
    if (request.workspace_id.len == 0 or request.local_thread_id.len == 0) return error.InvalidParams;
    const query = std.mem.trim(u8, request.query, " \t\r\n");
    if (query.len == 0 or query.len > store_protocol.MAX_MESSAGE_SEARCH_QUERY_BYTES) return error.InvalidParams;
    if (request.limit == 0 or request.limit > store_protocol.MAX_MESSAGE_SEARCH_LIMIT) return error.InvalidParams;
    const after_index = try decodeSearchCursor(request.cursor);
    const start_boundary: i64 = if (after_index) |idx|
        (std.math.cast(i64, idx) orelse return error.InvalidParams)
    else
        -1;

    const thread_row = (store.conn.row(
        \\select t.id
        \\from threads t join workspaces w on w.id = t.workspace_id
        \\where w.workspace_id = ?1 and t.local_thread_id = ?2
    , .{ request.workspace_id, request.local_thread_id }) catch return error.StoreUnavailable) orelse
        return error.ResourceNotFound;
    const thread_row_id = thread_row.int(0);
    thread_row.deinit();

    var hits: std.ArrayListUnmanaged(store_protocol.MessageSearchHit) = .empty;
    errdefer {
        for (hits.items) |hit| {
            allocator.free(hit.message_id);
            allocator.free(hit.author);
        }
        hits.deinit(allocator);
    }

    var rows = store.conn.rows(
        \\select sort_index, role, author, body, coalesce(message_id, ''), tool_call_kind
        \\from messages
        \\where thread_id = ?1 and sort_index > ?2
        \\order by sort_index asc
    , .{ thread_row_id, start_boundary }) catch return error.StoreUnavailable;
    defer rows.deinit();

    const start_ns = platform_runtime.monotonicTimestampNs();
    var scanned: usize = 0;
    var last_scanned_sort: usize = 0;
    var total_occurrences: u32 = 0;
    var capped = false;
    var next_cursor: ?[]const u8 = null;
    errdefer if (next_cursor) |value| allocator.free(value);

    while (rows.next()) |row| {
        const sort_raw = row.int(0);
        if (sort_raw < 0) continue;
        const sort_index: usize = @intCast(sort_raw);
        const author = row.text(2);
        const body = row.text(3);
        const message_id = row.text(4);
        const role = db_types.decodeStoredChatRole(row.int(1), author);

        if (scanned > 0 and (scanned & 31) == 0 and time_budget_ns > 0) {
            const elapsed = platform_runtime.monotonicTimestampNs() -| start_ns;
            if (elapsed >= time_budget_ns) {
                capped = true;
                next_cursor = try encodeSearchCursor(allocator, last_scanned_sort);
                break;
            }
        }
        scanned += 1;

        if (isHiddenInternalMessage(role, author, message_id, body)) {
            last_scanned_sort = sort_index;
            continue;
        }
        if (!request.include_tools and role == .system) {
            last_scanned_sort = sort_index;
            continue;
        }

        const effective_body = if (role == .assistant) quiet_markers.stripAssistantQuietMarker(body, false) else body;
        const match_count = countVisibleMatches(effective_body, query, request.case_sensitive);
        if (match_count == 0) {
            last_scanned_sort = sort_index;
            continue;
        }

        if (hits.items.len >= request.limit) {
            capped = true;
            next_cursor = try encodeSearchCursor(allocator, last_scanned_sort);
            break;
        }

        const owned_id = allocator.dupe(u8, message_id) catch return error.OutOfMemory;
        errdefer allocator.free(owned_id);
        const owned_author = allocator.dupe(u8, author) catch return error.OutOfMemory;
        errdefer allocator.free(owned_author);
        const tool_kind: ?[]const u8 = if (row.nullableInt(5)) |code| toolCallKindNameFromCode(code) else null;

        hits.append(allocator, .{
            .message_id = owned_id,
            .sort_index = sort_index,
            .role = @tagName(role),
            .author = owned_author,
            .tool_call_kind = tool_kind,
            .match_count = match_count,
        }) catch return error.OutOfMemory;
        total_occurrences = total_occurrences +| match_count;
        last_scanned_sort = sort_index;
    }
    if (rows.err) |_| return error.StoreUnavailable;

    const store_revision = store.storeRevision() catch return error.StoreUnavailable;
    const count: u32 = @intCast(hits.items.len);
    return .{
        .matches = hits.toOwnedSlice(allocator) catch return error.OutOfMemory,
        .total_matching_messages = count,
        .total_occurrences = total_occurrences,
        .capped = capped,
        .next_cursor = next_cursor,
        .store_revision = store_revision,
    };
}

test "countMatches handles case sensitivity, punctuation literals, and per-message cap" {
    try std.testing.expectEqual(@as(u32, 2), countMatches("Call /api/rpc and /API/RPC now", "/api/rpc", false));
    try std.testing.expectEqual(@as(u32, 1), countMatches("Call /api/rpc and /API/RPC now", "/api/rpc", true));
    try std.testing.expectEqual(@as(u32, 2), countMatches("a::b::c::b", "::b", false));
    try std.testing.expectEqual(@as(u32, 0), countMatches("hello", "", false));
    const many: [400]u8 = @splat('a');
    try std.testing.expectEqual(MAX_HITS_PER_MESSAGE, countMatches(&many, "a", false));
}

test "hidden internal messages and diff headers are excluded" {
    try std.testing.expect(isHiddenInternalMessage(.system, "__verde_codex_background_snapshot", "m1", "secret"));
    try std.testing.expect(isHiddenInternalMessage(.assistant, "Codex", "m_quiet", "<no_reply/>"));
    try std.testing.expect(isHiddenInternalMessage(.system, "Background task completed", "m_bg", "done"));
    try std.testing.expect(isHiddenInternalMessage(.user, "You", "turn:child-event:question:review:123:user", "hello"));
    try std.testing.expect(isHiddenInternalMessage(.user, "You", "m2", "[Verde] A crew question is ready for your review."));
    try std.testing.expect(!isHiddenInternalMessage(.user, "You", "m3", "Normal user question"));
    for ([_][]const u8{ "turn:decision-delegated:dec_1:12:user", "turn:t:steer:decision-delegated:dec_1:12", "turn:child-event:question:delegate:dec_1:user" }) |id|
        try std.testing.expect(isHiddenInternalMessage(.user, "You", id, "Use resolve_decision for dec_1."));
    try std.testing.expect(!isHiddenInternalMessage(.system, "Steering current turn", "turn:decision-delegated:dec_1:12:steer:mine", "Take the big one"));
    try std.testing.expectEqualStrings("path/a.zig", visibleSearchBody("VERDE_DIFF_V2\npath/a.zig"));
    try std.testing.expectEqualStrings("path/b.zig", visibleSearchBody("EDITORTS_DIFF_V1\npath/b.zig"));
    try std.testing.expectEqualStrings("plain", visibleSearchBody("plain"));
    const v2_diff = "VERDE_DIFF_V2\nFILE\t11\t2\t1\t14\nsrc/foo.zig+const x = 1;\n";
    try std.testing.expectEqual(@as(u32, 0), countVisibleMatches(v2_diff, "FILE", true));
    try std.testing.expectEqual(@as(u32, 0), countVisibleMatches(v2_diff, "14", true));
    try std.testing.expectEqual(@as(u32, 1), countVisibleMatches(v2_diff, "src/foo.zig", true));
    try std.testing.expectEqual(@as(u32, 1), countVisibleMatches(v2_diff, "const x = 1", true));
    const v1_diff = "EDITORTS_DIFF_V1\nFILE\tsrc/bar.zig\t1\t0\t12\n+pub fn y()\n";
    try std.testing.expectEqual(@as(u32, 0), countVisibleMatches(v1_diff, "FILE", true));
    try std.testing.expectEqual(@as(u32, 0), countVisibleMatches(v1_diff, "12", true));
    try std.testing.expectEqual(@as(u32, 1), countVisibleMatches(v1_diff, "src/bar.zig", true));
    try std.testing.expectEqual(@as(u32, 1), countVisibleMatches(v1_diff, "pub fn y", true));
    try std.testing.expectEqual(@as(u32, 0), countVisibleMatches(quiet_markers.stripAssistantQuietMarker("Done!\n\n<no_reply/>", false), "no_reply", false));
    try std.testing.expectEqual(@as(u32, 1), countVisibleMatches(quiet_markers.stripAssistantQuietMarker("Done!\n\n<no_reply/>", false), "Done", false));
    try std.testing.expectEqual(@as(u32, 0), countVisibleMatches("Tool:\nRun\nTranscript:\nsecret child line", "secret child", false));
    try std.testing.expectEqual(@as(u32, 0), countVisibleMatches("[Verde decision resolved: Pick color (dec_123)]\nThe user answered this pending decision:\n- Blue\nContinue the waiting work using this decision.", "dec_123", false));
    try std.testing.expectEqual(@as(u32, 1), countVisibleMatches("[Verde decision resolved: Pick color (dec_123)]\nThe user answered this pending decision:\n- Blue\nContinue the waiting work using this decision.", "Blue", false));
}

test "search cursor round-trip rejects invalid syntax" {
    const encoded = try encodeSearchCursor(std.testing.allocator, 42);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings("s:42", encoded);
    try std.testing.expectEqual(@as(?usize, 42), try decodeSearchCursor(encoded));
    try std.testing.expectEqual(@as(?usize, null), try decodeSearchCursor(null));
    try std.testing.expectError(error.InvalidParams, decodeSearchCursor("b:42"));
    try std.testing.expectError(error.InvalidParams, decodeSearchCursor("s:"));
    try std.testing.expectError(error.InvalidParams, decodeSearchCursor("s:abc"));
}
