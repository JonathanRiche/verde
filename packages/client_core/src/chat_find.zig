//! In-memory transcript search. Only the host performs timers and RPCs.
const std = @import("std");
const chat = @import("chat.zig");
const h = @import("host.zig");
const m = @import("chat_models.zig");
const p = @import("projection.zig");
const rpc = @import("rpc.zig");
const protocol = @import("headless").protocol;
const store = @import("headless").store_protocol;
const eq = h.eq;

const TIMER_PREFIX = "chat_find:";
const MAX_PER_MESSAGE = 256;
const DIFF_V2 = "VERDE_DIFF_V2\n";
const WHITESPACE = " \t\r\n";

const Hit = struct { message_id: []const u8, match_count: u32, sort_index: ?usize = null };
const Anchor = struct { message_id: []const u8, occurrence: u32 };
const Results = struct { hits: []const Hit, capped: bool };

pub const State = struct {
    active: bool = false,
    query: []const u8 = "",
    case_sensitive: bool = false,
    include_tools: bool = false,
    debouncing: bool = false,
    request: ?u64 = null,
    remote: ?Results = null,
    anchor: ?Anchor = null,
    refused: bool = false,
    reveal: bool = false,
    needs_search: bool = false,
};

pub fn supported(state: *const h.State) bool {
    for (state.rpc.runtime_capabilities) |capability| {
        if (eq(capability, protocol.CHAT_MESSAGE_SEARCH_CAPABILITY)) return true;
    }
    return false;
}

pub fn action(tag: []const u8) bool {
    return eq(tag, "chat_find_open") or eq(tag, "chat_find_query") or eq(tag, "chat_find_step") or eq(tag, "chat_find_close");
}

fn purpose(a: std.mem.Allocator, t: *const chat.Thread) h.ApiError![]const u8 {
    return chat.selectorFor(a, TIMER_PREFIX[0 .. TIMER_PREFIX.len - 1], t.workspace_id, t.id);
}

pub fn change(tx: *h.Transaction, t: *chat.Thread, tag: []const u8, event: std.json.Value) h.ApiError!void {
    if (eq(tag, "chat_find_open")) {
        t.find.active = true;
    } else if (eq(tag, "chat_find_step")) {
        if (!t.find.active) return;
        const projected = try collect(tx.allocator(), t);
        const current = selected(projected.hits, t.find.anchor) orelse return;
        var i = current.hit;
        var occurrence = current.occurrence;
        if (eq(p.s(event, "direction"), "older")) {
            if (occurrence > 1) {
                occurrence -= 1;
            } else {
                i = if (i == 0) projected.hits.len - 1 else i - 1;
                occurrence = projected.hits[i].match_count;
            }
        } else if (occurrence < projected.hits[i].match_count) {
            occurrence += 1;
        } else {
            i = (i + 1) % projected.hits.len;
            occurrence = 1;
        }
        t.find.anchor = .{ .message_id = projected.hits[i].message_id, .occurrence = occurrence };
        t.find.reveal = true;
    } else {
        try chat.cancelFindWindow(tx, t);
        if (t.find.request) |id| try tx.cancelRpc(id);
        if (t.find.debouncing) try tx.cancelTimer(try purpose(tx.allocator(), t));
        t.find = .{};
        if (eq(tag, "chat_find_query")) {
            t.find.active = true;
            t.find.query = std.mem.trim(u8, p.s(event, "query"), " \t\r\n");
            t.find.case_sensitive = p.yes(p.get(event, "case_sensitive"));
            t.find.include_tools = p.yes(p.get(event, "include_tools"));
            t.find.needs_search = validQuery(t.find.query);
            t.find.reveal = t.find.needs_search;
        }
    }
    tx.changed = true;
}

pub fn arm(tx: *h.Transaction, t: *chat.Thread) h.ApiError!void {
    if (!t.find.needs_search or t.find.debouncing or t.find.request != null or !supported(&tx.state)) return;
    if (!chat.canRead(tx)) return;
    try tx.setTimer(try purpose(tx.allocator(), t), 200);
    t.find.needs_search = false;
    t.find.debouncing = true;
    tx.changed = true;
}

pub fn timer(tx: *h.Transaction, pending: h.Pending) h.ApiError!bool {
    if (!std.mem.startsWith(u8, pending.purpose, TIMER_PREFIX)) return false;
    for (tx.state.chat.threads) |*t| {
        if (!t.find.debouncing or !eq(pending.purpose, try purpose(tx.allocator(), t))) continue;
        t.find.debouncing = false;
        tx.changed = true;
        if (!chat.canRead(tx) or !supported(&tx.state)) {
            t.find.needs_search = true;
            return true;
        }
        t.find.request = try rpc.request(tx, "chat.message.search", store.MessageSearchRequest{
            .workspace_id = t.workspace_id,
            .local_thread_id = t.id,
            .query = t.find.query,
            .case_sensitive = t.find.case_sensitive,
            .include_tools = t.find.include_tools,
            .limit = @min(store.MAX_MESSAGE_SEARCH_LIMIT, tx.state.rpc.limits.max_page_items),
        }, .{ .mutation = false, .retry_auth = false, .intent_id = "@chat_find" });
        break;
    }
    return true;
}

pub fn receive(tx: *h.Transaction, result: rpc.Result) h.ApiError!bool {
    if (!eq(result.intent_id orelse "", "@chat_find")) return false;
    for (tx.state.chat.threads) |*t| {
        if (t.find.request != result.id) continue;
        t.find.request = null;
        tx.changed = true;
        if (result.@"error") |failure| {
            if (rpc.cancelled(failure)) {
                t.find.needs_search = true;
                return true;
            }
            if (eq(failure.rpc_code orelse "", "unknown_method") or eq(failure.rpc_code orelse "", "method_not_found") or failure.retryable) {
                t.find.remote = null;
            } else {
                // A refusal cannot grant access to search data.
                t.find.refused = true;
                t.find.remote = null;
            }
            return true;
        }
        const value = result.value orelse return true;
        if (p.get(value, "matches") != .array) return true;
        var hits: std.ArrayList(Hit) = .empty;
        for (p.rows(p.get(value, "matches"))) |item| {
            const sort_index = std.math.cast(usize, p.num(p.get(item, "sort_index")) orelse -1) orelse continue;
            const count = p.num(p.get(item, "match_count")) orelse 0;
            if (count <= 0 or count > MAX_PER_MESSAGE) continue;
            const raw_id = p.s(item, "message_id");
            const id = if (raw_id.len > 0) raw_id else try legacyId(tx.allocator(), t.id, sort_index);
            try hits.append(tx.allocator(), .{ .message_id = id, .match_count = @intCast(count), .sort_index = sort_index });
        }
        t.find.refused = false;
        t.find.remote = .{ .hits = hits.items, .capped = p.yes(p.get(value, "capped")) };
        // A fresh query may land on an unloaded match. A refresh keeps its anchor.
        if (t.find.anchor == null) t.find.reveal = true;
        return true;
    }
    return true;
}

pub fn refresh(tx: *h.Transaction, t: *chat.Thread) h.ApiError!void {
    if (!t.find.active or !validQuery(t.find.query) or t.find.refused) return;
    const results = try collect(tx.allocator(), t);
    if (selected(results.hits, t.find.anchor)) |current| {
        t.find.anchor = .{ .message_id = results.hits[current.hit].message_id, .occurrence = current.occurrence };
    }
    t.find.needs_search = true;
}

pub fn legacyId(a: std.mem.Allocator, thread_id: []const u8, sort_index: usize) h.ApiError![]const u8 {
    return a.print("legacy:{s}:{d}", .{ thread_id, sort_index });
}

pub fn reveal(tx: *h.Transaction, i: usize) h.ApiError!void {
    const t = &tx.state.chat.threads[i];
    if (!t.find.reveal or t.loading or !chat.canRead(tx)) return;
    const results = try collect(tx.allocator(), t);
    const current = selected(results.hits, t.find.anchor) orelse {
        t.find.reveal = false;
        return;
    };
    const hit = results.hits[current.hit];
    if (contains(t.rows, hit.message_id) or (!t.detached_from_tail and contains(t.overlay, hit.message_id))) {
        t.find.reveal = false;
        return;
    }
    if (hit.sort_index) |index| {
        if (t.oldest_sort_index) |oldest| {
            if (index < oldest and oldest - index <= 160 and t.cursor != null) {
                try chat.findOlder(tx, i);
                return;
            }
        }
        try chat.findWindow(tx, i, index);
    } else if (t.detached_from_tail) {
        try chat.jumpLatest(tx, i, "");
    } else return;
    t.find.reveal = false;
}

pub fn view(a: std.mem.Allocator, t: *const chat.Thread) h.ApiError!?m.Find {
    const f = t.find;
    if (!f.active) return null;
    const results = try collect(a, t);
    const current = selected(results.hits, f.anchor);
    var matches: std.ArrayList(m.FindMatch) = .empty;
    var total: u32 = 0;
    var occurrence: u32 = 0;
    for (results.hits, 0..) |hit, idx| {
        if (current) |hit_index| if (idx == hit_index.hit) {
            occurrence = total +| hit_index.occurrence;
        };
        total +|= hit.match_count;
        try matches.append(a, .{ .message_id = hit.message_id, .match_count = hit.match_count });
    }
    return .{
        .active = true,
        .query = f.query,
        .case_sensitive = f.case_sensitive,
        .include_tools = f.include_tools,
        .loading = f.debouncing or f.request != null,
        .loaded_only = f.remote == null,
        .capped = results.capped,
        .total_occurrences = total,
        .active_occurrence_index = occurrence,
        .active_message_id = if (current) |c| results.hits[c.hit].message_id else null,
        .active_match_in_message = if (current) |c| c.occurrence else 0,
        .matches = matches.items,
    };
}

fn selected(hits: []const Hit, anchor: ?Anchor) ?struct { hit: usize, occurrence: u32 } {
    if (hits.len == 0) return null;
    if (anchor) |target| for (hits, 0..) |hit, i| {
        if (eq(hit.message_id, target.message_id)) return .{ .hit = i, .occurrence = @min(target.occurrence, hit.match_count) };
    };
    return .{ .hit = hits.len - 1, .occurrence = hits[hits.len - 1].match_count };
}

fn contains(rows: []const m.Row, id: []const u8) bool {
    for (rows) |row| if (eq(row.id, id)) return true;
    return false;
}

fn collect(a: std.mem.Allocator, t: *const chat.Thread) h.ApiError!Results {
    const f = t.find;
    if (f.refused or !validQuery(f.query)) return .{ .hits = &.{}, .capped = false };
    var hits: std.ArrayList(Hit) = .empty;
    if (f.remote) |remote| {
        try hits.appendSlice(a, remote.hits);
    } else for (t.rows) |row| {
        try appendRow(a, &hits, f, row);
    }
    for (t.overlay) |row| {
        if (contains(t.rows, row.id)) continue;
        for (hits.items) |hit| {
            if (eq(hit.message_id, row.id)) break;
        } else try appendRow(a, &hits, f, row);
    }
    return .{ .hits = hits.items, .capped = if (f.remote) |remote| remote.capped else false };
}

fn appendRow(a: std.mem.Allocator, hits: *std.ArrayList(Hit), f: State, row: m.Row) h.ApiError!void {
    const body = searchableBody(row, f.include_tools) orelse return;
    const count = countVisibleMatches(body, f.query, f.case_sensitive);
    if (count > 0) try hits.append(a, .{ .message_id = row.id, .match_count = count });
}

fn validQuery(query: []const u8) bool {
    return query.len > 0 and query.len <= store.MAX_MESSAGE_SEARCH_QUERY_BYTES;
}

fn searchableBody(row: m.Row, include_tools: bool) ?[]const u8 {
    if (std.mem.startsWith(u8, row.author, "__verde_")) return null;
    if (std.mem.endsWith(u8, row.id, ":user") and
        (std.mem.startsWith(u8, row.id, "turn:child-event:question:review:") or
            std.mem.startsWith(u8, row.id, "turn:child-event:question:delegate:"))) return null;
    if (eq(row.role, "system") and @import("background_rows.zig").statusFor(row.author) != null) return null;
    if (eq(row.role, "assistant") and quiet(row.body, eq(row.delivery, "streaming"))) return null;
    const conversation = eq(row.role, "user") or eq(row.role, "assistant");
    if (!conversation and (!include_tools or !eq(row.role, "system"))) return null;
    if (eq(row.role, "user") or eq(row.role, "system")) {
        const trimmed = std.mem.trim(u8, row.body, " \t\r\n");
        if (eq(trimmed, "[Verde] A crew question is ready for your review.") or
            eq(trimmed, "[Verde] The user asked you to decide.")) return null;
    }
    var body = row.body;
    if (std.mem.startsWith(u8, body, DIFF_V2)) return body;
    const old_diff = "EDITORTS_DIFF_V1\n";
    if (std.mem.startsWith(u8, body, old_diff)) body = body[old_diff.len..];
    const trimmed = std.mem.trim(u8, body, WHITESPACE);
    if (std.mem.startsWith(u8, trimmed, "[Verde decision resolved: ")) {
        const newline = std.mem.indexOfScalar(u8, trimmed, '\n') orelse return "";
        var rest = std.mem.trim(u8, trimmed[newline + 1 ..], WHITESPACE);
        for ([_][]const u8{ "The user answered this pending decision:", "The companion decided this delegated item:" }) |intro| {
            if (std.mem.startsWith(u8, rest, intro)) {
                rest = std.mem.trim(u8, rest[intro.len..], WHITESPACE);
                break;
            }
        }
        const footer = "Continue the waiting work using this decision.";
        if (std.mem.endsWith(u8, rest, footer)) rest = std.mem.trim(u8, rest[0 .. rest.len - footer.len], WHITESPACE);
        return rest;
    }
    return if (std.mem.find(u8, body, "\nTranscript:\n")) |at| body[0..at] else body;
}

fn quiet(body: []const u8, streaming: bool) bool {
    const trimmed = std.mem.trim(u8, body, WHITESPACE);
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "no_reply")) return true;
    var lines = std.mem.tokenizeAny(u8, trimmed, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, WHITESPACE);
        if (line.len == 0) continue;
        for ([_][]const u8{ "<no_reply/>", "<no_reply />", "[no_reply]", "<silent/>", "<silent />" }) |sentinel| {
            if (std.ascii.eqlIgnoreCase(line, sentinel) or
                (streaming and line.len <= sentinel.len and std.ascii.eqlIgnoreCase(line, sentinel[0..line.len]))) break;
        } else return false;
    }
    return true;
}

fn countVisibleMatches(body: []const u8, query: []const u8, case_sensitive: bool) u32 {
    if (!std.mem.startsWith(u8, body, DIFF_V2)) return countMatches(body, query, case_sensitive);
    var lines = std.mem.splitScalar(u8, body[DIFF_V2.len..], '\n');
    var total: u32 = 0;
    while (lines.next()) |line| {
        const searchable = if (std.mem.startsWith(u8, line, "FILE\t")) blk: {
            var fields = std.mem.splitScalar(u8, line, '\t');
            for (0..4) |_| _ = fields.next();
            break :blk fields.rest();
        } else line;
        total = @min(MAX_PER_MESSAGE, total + countMatches(searchable, query, case_sensitive));
        if (total == MAX_PER_MESSAGE) break;
    }
    return total;
}

fn countMatches(body: []const u8, query: []const u8, case_sensitive: bool) u32 {
    if (query.len == 0) return 0;
    var remaining = body;
    var count: u32 = 0;
    while (remaining.len >= query.len and count < MAX_PER_MESSAGE) : (count += 1) {
        const index = if (case_sensitive) std.mem.find(u8, remaining, query) else std.ascii.findIgnoreCase(remaining, query);
        remaining = remaining[(index orelse break) + query.len ..];
    }
    return count;
}

test "chat find filters hidden rows and counts non-overlapping literal matches" {
    const row: m.Row = .{ .id = "r", .role = "system", .body = "VERDE_DIFF_V2\nNeedle needle NEEDLE" };
    try std.testing.expect(searchableBody(row, false) == null);
    const body = searchableBody(row, true).?;
    try std.testing.expectEqual(@as(u32, 3), countVisibleMatches(body, "needle", false));
    try std.testing.expectEqual(@as(u32, 1), countVisibleMatches(body, "needle", true));
    try std.testing.expectEqual(@as(u32, 0), countVisibleMatches(body, "VERDE_DIFF_V2", false));
    try std.testing.expectEqual(@as(u32, 2), countMatches("aaaaa", "aa", false));
    try std.testing.expectEqual(@as(u32, 0), countVisibleMatches("VERDE_DIFF_V2\nFILE\tmodified\t42\t3\tvisible.zig", "modified", false));
    try std.testing.expectEqual(@as(u32, 1), countVisibleMatches("VERDE_DIFF_V2\nFILE\tmodified\t42\t3\tvisible.zig", "visible", false));
    try std.testing.expect(searchableBody(.{ .id = "r", .role = "assistant", .body = "<no_reply/>" }, true) == null);
    try std.testing.expect(searchableBody(.{ .id = "r", .role = "system", .author = "Background task completed", .body = "needle" }, true) == null);
    try std.testing.expect(searchableBody(.{ .id = "r", .role = "assistant", .author = "__verde_internal", .body = "needle" }, true) == null);
    try std.testing.expect(searchableBody(.{ .id = "r", .role = "user", .body = "[Verde] The user asked you to decide." }, true) == null);
    try std.testing.expect(searchableBody(.{ .id = "turn:child-event:question:review:one:user", .role = "user", .body = "needle" }, true) == null);
}
