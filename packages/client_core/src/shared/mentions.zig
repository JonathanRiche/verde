//! Shared `@`-mention trigger detection, fuzzy search/ranking, canonical token
//! formatting/parsing, and draft chip expansion for companions, agent chats,
//! and workspace files across desktop, mobile (`client_core`), and web.
const std = @import("std");

const A = std.mem.Allocator;

pub const COMPANIONS_WORKSPACE_ID = "verde-companions";
pub const DEFAULT_EMPTY_MAX_COMPANIONS: usize = 4;
pub const DEFAULT_EMPTY_MAX_CHATS: usize = 5;
pub const DEFAULT_EMPTY_MAX_FILES: usize = 6;
pub const DEFAULT_TOTAL_LIMIT: i64 = 16;

pub const Kind = enum {
    companion,
    chat,
    file,
};

pub const RefKind = enum {
    companion,
    chat,
};

/// Canonical reference to a companion or agent chat, ready for both transcript
/// navigation and agent MCP calls (`read_chat_thread`, `send_chat_message`).
pub const MentionRef = struct {
    kind: RefKind,
    title: []const u8,
    companion_id: ?[]const u8 = null,
    workspace_id: []const u8,
    thread_id: []const u8,
    /// Canonical paired host identifier (`runtime_id`, or host label/id fallback)
    /// when targeting a host other than the active chat's host; `null` for same host.
    host: ?[]const u8 = null,
};

pub const ParsedMention = struct {
    start: i64,
    end: i64,
    ref: MentionRef,
};

pub const Trigger = struct {
    at_start: i64,
    query_start: i64,
    end: i64,
    query: []const u8,
};

pub const DraftChip = struct {
    placeholder: []const u8,
    ref: MentionRef,
};

pub const CompanionCandidate = struct {
    id: []const u8,
    title: []const u8,
    workspace_id: []const u8 = COMPANIONS_WORKSPACE_ID,
    thread_id: []const u8 = "",
    host_id: []const u8 = "",
    host_runtime_id: ?[]const u8 = null,
    host_label: []const u8 = "",
    look: ?[]const u8 = null,
    last_active_ms: i64 = 0,
    online: bool = true,
};

pub const ChatCandidate = struct {
    workspace_id: []const u8,
    workspace_label: []const u8 = "",
    thread_id: []const u8,
    title: []const u8,
    host_id: []const u8 = "",
    host_runtime_id: ?[]const u8 = null,
    host_label: []const u8 = "",
    last_active_ms: i64 = 0,
    archived: bool = false,
    committed: bool = true,
};

pub const FileCandidate = struct {
    /// Path inserted into the draft (absolute on desktop, repo-relative on mobile/web).
    path: []const u8,
    relative_path: []const u8 = "",
    file_name: []const u8 = "",
    score: i64 = 0,
};

pub const SearchRequest = struct {
    query: []const u8 = "",
    active_host_id: ?[]const u8 = null,
    active_host_runtime_id: ?[]const u8 = null,
    active_workspace_id: ?[]const u8 = null,
    active_thread_id: ?[]const u8 = null,
    show_host_labels: bool = false,
    limit: i64 = DEFAULT_TOTAL_LIMIT,
    companions: []const CompanionCandidate = &.{},
    chats: []const ChatCandidate = &.{},
    files: []const FileCandidate = &.{},
};

pub const RankedItem = struct {
    kind: Kind,
    title: []const u8,
    subtitle: []const u8,
    score: i64,
    companion_id: ?[]const u8 = null,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    host: ?[]const u8 = null,
    host_id: ?[]const u8 = null,
    host_label: ?[]const u8 = null,
    look: ?[]const u8 = null,
    online: bool = true,
    path: ?[]const u8 = null,
    relative_path: ?[]const u8 = null,
    /// Short readable text inserted into the composer draft (e.g. `@Moss`, `@Fix pins`, `@src/main.zig`).
    placeholder: []const u8,
    /// Canonical agent-actionable token sent on submit (e.g. `@[Moss](companion:...)`).
    token: []const u8,
};

pub const SearchResponse = struct {
    items: []const RankedItem,
};

pub const ExpandRequest = struct {
    draft: []const u8,
    chips: []const DraftChip = &.{},
};

pub const ExpandResponse = struct {
    text: []const u8,
};

pub const ParseRequest = struct {
    text: []const u8,
};

pub const ParseResponse = struct {
    mentions: []const ParsedMention,
};

pub const FormatRequest = struct {
    ref: MentionRef,
};

pub const FormatResponse = struct {
    token: []const u8,
    placeholder: []const u8,
};

/// Detects an active `@query` token ending at `caret_byte` (UTF-8 byte offset).
/// Returns `null` inside email addresses (`a@b`) or completed `@[Title](...)` tokens.
pub fn detectTrigger(draft: []const u8, caret_byte: usize) ?Trigger {
    const caret = @min(caret_byte, draft.len);
    if (caret == 0) return null;
    if (isWhitespace(draft[caret - 1])) return null;

    var start = caret;
    while (start > 0 and !isWhitespace(draft[start - 1])) : (start -= 1) {}

    // Also stop if an opening delimiter precedes `@` inside the word (e.g. `(@moss`).
    var at = start;
    while (at < caret and draft[at] != '@') : (at += 1) {
        if (!isOpeningBoundary(draft[at])) return null;
    }
    if (at >= caret or draft[at] != '@') return null;

    // Must sit at start of draft or immediately after whitespace/opening punctuation.
    if (at > 0 and !isWhitespace(draft[at - 1]) and !isOpeningBoundary(draft[at - 1])) return null;

    const query = draft[at + 1 .. caret];
    // Do not re-trigger on an already formatted `@[Title](...)` token.
    if (query.len > 0 and query[0] == '[') return null;

    return .{
        .at_start = @intCast(at),
        .query_start = @intCast(at + 1),
        .end = @intCast(caret),
        .query = query,
    };
}

/// Formats the short inline draft placeholder (`@Title`) for a companion or chat.
pub fn formatPlaceholder(a: A, title: []const u8) A.Error![]u8 {
    const clean = try sanitizeTitle(a, title);
    defer a.free(clean);
    return std.fmt.allocPrint(a, "@{s}", .{if (clean.len > 0) clean else "mention"});
}

/// Formats a canonical agent-actionable mention token:
/// - Companion: `@[Moss](companion:cmp_xxx?workspace_id=verde-companions&local_thread_id=companion-thread-...[&host=...])`
/// - Chat:      `@[Fix pins](chat:<workspace_id>/<local_thread_id>[?host=...])`
pub fn formatToken(a: A, ref: MentionRef) A.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    const clean = try sanitizeTitle(a, ref.title);
    defer a.free(clean);
    const display = if (clean.len > 0) clean else switch (ref.kind) {
        .companion => ref.companion_id orelse ref.thread_id,
        .chat => ref.thread_id,
    };

    try out.appendSlice(a, "@[");
    try appendEscapedLabel(a, &out, display);
    try out.appendSlice(a, "](");

    switch (ref.kind) {
        .companion => {
            try out.appendSlice(a, "companion:");
            try appendUriComponent(a, &out, ref.companion_id orelse "");
            const ws = if (ref.workspace_id.len > 0) ref.workspace_id else COMPANIONS_WORKSPACE_ID;
            var has_query = false;
            if (ws.len > 0) {
                try out.append(a, if (has_query) '&' else '?');
                has_query = true;
                try out.appendSlice(a, "workspace_id=");
                try appendUriComponent(a, &out, ws);
            }
            if (ref.thread_id.len > 0) {
                try out.append(a, if (has_query) '&' else '?');
                has_query = true;
                try out.appendSlice(a, "local_thread_id=");
                try appendUriComponent(a, &out, ref.thread_id);
            }
            if (nonEmpty(ref.host)) |h| {
                try out.append(a, if (has_query) '&' else '?');
                try out.appendSlice(a, "host=");
                try appendUriComponent(a, &out, h);
            }
        },
        .chat => {
            try out.appendSlice(a, "chat:");
            try appendUriComponent(a, &out, ref.workspace_id);
            try out.append(a, '/');
            try appendUriComponent(a, &out, ref.thread_id);
            if (nonEmpty(ref.host)) |h| {
                try out.appendSlice(a, "?host=");
                try appendUriComponent(a, &out, h);
            }
        },
    }

    try out.append(a, ')');
    return out.toOwnedSlice(a);
}

/// Parses a mention destination URI (`companion:...` or `chat:...`) without allocating.
/// Returns slices pointing into `href` (call `parseHrefAlloc` if percent-decoding or
/// unescaping the display title is required).
pub fn parseHref(href: []const u8) ?MentionRef {
    if (href.len == 0) return null;
    for (href) |c| {
        if (c <= 0x20 or c == 0x7f) return null;
    }

    if (std.mem.startsWith(u8, href, "companion:")) {
        const rest = href["companion:".len..];
        const qmark = std.mem.indexOfScalar(u8, rest, '?');
        const id = if (qmark) |q| rest[0..q] else rest;
        if (!isValidId(id)) return null;

        var ws: []const u8 = COMPANIONS_WORKSPACE_ID;
        var tid: []const u8 = "";
        var host: ?[]const u8 = null;

        if (qmark) |q| {
            var pairs = std.mem.splitScalar(u8, rest[q + 1 ..], '&');
            while (pairs.next()) |pair| {
                if (pair.len == 0) continue;
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                const key = pair[0..eq];
                const val = pair[eq + 1 ..];
                if (val.len == 0) continue;
                if (std.mem.eql(u8, key, "workspace_id") or std.mem.eql(u8, key, "workspace")) {
                    ws = val;
                } else if (std.mem.eql(u8, key, "local_thread_id") or std.mem.eql(u8, key, "thread")) {
                    tid = val;
                } else if (std.mem.eql(u8, key, "host")) {
                    host = val;
                }
            }
        }
        if (!isValidId(ws)) return null;
        if (tid.len > 0 and !isValidId(tid)) return null;
        if (host) |h| {
            if (!isValidId(h)) return null;
        }
        return .{
            .kind = .companion,
            .title = id,
            .companion_id = id,
            .workspace_id = ws,
            .thread_id = tid,
            .host = host,
        };
    }

    if (std.mem.startsWith(u8, href, "chat:")) {
        const rest = href["chat:".len..];
        const qmark = std.mem.indexOfScalar(u8, rest, '?');
        const path_part = if (qmark) |q| rest[0..q] else rest;
        const slash = std.mem.indexOfScalar(u8, path_part, '/') orelse return null;
        const ws = path_part[0..slash];
        const tid = path_part[slash + 1 ..];
        if (!isValidId(ws) or !isValidId(tid)) return null;
        if (std.mem.indexOfScalar(u8, tid, '/') != null) return null;

        var host: ?[]const u8 = null;
        if (qmark) |q| {
            var pairs = std.mem.splitScalar(u8, rest[q + 1 ..], '&');
            while (pairs.next()) |pair| {
                if (pair.len == 0) continue;
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                const key = pair[0..eq];
                const val = pair[eq + 1 ..];
                if (val.len == 0) continue;
                if (std.mem.eql(u8, key, "host")) host = val;
            }
        }
        if (host) |h| {
            if (!isValidId(h)) return null;
        }
        return .{
            .kind = .chat,
            .title = tid,
            .companion_id = null,
            .workspace_id = ws,
            .thread_id = tid,
            .host = host,
        };
    }

    return null;
}

/// Parses a mention href and allocates decoded/unescaped strings owned by `a`.
pub fn parseHrefAlloc(a: A, href: []const u8, raw_title: []const u8) A.Error!?MentionRef {
    const raw = parseHref(href) orelse return null;
    // Freed on every way out but the last: an invalid part returns null, not an error.
    var valid = false;
    const decoded_ws = try percentDecodeAlloc(a, raw.workspace_id);
    if (!isValidDecodedId(decoded_ws)) {
        a.free(decoded_ws);
        return null;
    }
    defer if (!valid) a.free(decoded_ws);

    const decoded_tid = try percentDecodeAlloc(a, raw.thread_id);
    if (decoded_tid.len > 0 and !isValidDecodedId(decoded_tid)) {
        a.free(decoded_tid);
        return null;
    }
    defer if (!valid) a.free(decoded_tid);

    const decoded_cid: ?[]u8 = if (raw.companion_id) |cid| blk: {
        const dec = try percentDecodeAlloc(a, cid);
        if (!isValidDecodedId(dec)) {
            a.free(dec);
            return null;
        }
        break :blk dec;
    } else null;
    defer if (!valid) if (decoded_cid) |cid| a.free(cid);

    const decoded_host: ?[]u8 = if (raw.host) |h| blk: {
        const dec = try percentDecodeAlloc(a, h);
        if (!isValidDecodedHost(dec)) {
            a.free(dec);
            return null;
        }
        break :blk dec;
    } else null;
    defer if (!valid) if (decoded_host) |h| a.free(h);

    const unescaped = try unescapeLabel(a, raw_title);
    const title = if (unescaped.len > 0) unescaped else blk: {
        a.free(unescaped);
        break :blk try a.dupe(u8, decoded_cid orelse decoded_tid);
    };

    valid = true;
    return .{
        .kind = raw.kind,
        .title = title,
        .companion_id = decoded_cid,
        .workspace_id = decoded_ws,
        .thread_id = decoded_tid,
        .host = decoded_host,
    };
}

/// Scans `text` for all `@[Title](companion:...)` and `@[Title](chat:...)` tokens.
pub fn parseMentions(a: A, text: []const u8) A.Error![]ParsedMention {
    var out: std.ArrayList(ParsedMention) = .empty;
    errdefer out.deinit(a);

    var i: usize = 0;
    while (i + 5 < text.len) {
        if (text[i] != '@' or text[i + 1] != '[') {
            i += 1;
            continue;
        }
        // Find matching unescaped `]`.
        var j = i + 2;
        var found_close: ?usize = null;
        while (j < text.len) : (j += 1) {
            if (text[j] == '\n' or text[j] == '\r') break;
            if (text[j] == '\\' and j + 1 < text.len) {
                j += 1;
                continue;
            }
            if (text[j] == ']') {
                found_close = j;
                break;
            }
        }
        const close_bracket = found_close orelse {
            i += 2;
            continue;
        };
        if (close_bracket + 2 >= text.len or text[close_bracket + 1] != '(') {
            i = close_bracket + 1;
            continue;
        }
        const dest_start = close_bracket + 2;
        var k = dest_start;
        var found_paren: ?usize = null;
        while (k < text.len) : (k += 1) {
            if (text[k] <= 0x20) break;
            if (text[k] == ')') {
                found_paren = k;
                break;
            }
        }
        const close_paren = found_paren orelse {
            i = dest_start;
            continue;
        };

        const raw_label = text[i + 2 .. close_bracket];
        const dest = text[dest_start..close_paren];
        if (try parseHrefAlloc(a, dest, raw_label)) |ref| {
            try out.append(a, .{
                .start = @intCast(i),
                .end = @intCast(close_paren + 1),
                .ref = ref,
            });
            i = close_paren + 1;
            continue;
        }
        i = close_paren + 1;
    }

    return out.toOwnedSlice(a);
}

/// Expands draft mention chips (`@Title` placeholders) into canonical `@[Title](...)`
/// tokens right before sending. Any chip whose placeholder is no longer present in
/// `draft` is prepended so the agent still receives every attached reference.
pub fn expandDraftMentions(a: A, draft: []const u8, chips: []const DraftChip) A.Error![]u8 {
    if (chips.len == 0) return a.dupe(u8, draft);

    const tokens = try a.alloc([]u8, chips.len);
    var made: usize = 0;
    defer {
        for (tokens[0..made]) |t| a.free(t);
        a.free(tokens);
    }
    for (chips, 0..) |chip, idx| {
        tokens[idx] = try formatToken(a, chip.ref);
        made += 1;
    }

    const Replacement = struct {
        start: usize,
        end: usize,
        chip_idx: usize,
    };

    var replacements: std.ArrayList(Replacement) = .empty;
    defer replacements.deinit(a);

    const matched = try a.alloc(bool, chips.len);
    defer a.free(matched);
    @memset(matched, false);

    // Match each chip's placeholder to the earliest unclaimed occurrence in `draft`.
    for (chips, 0..) |chip, idx| {
        if (chip.placeholder.len == 0) continue;
        var search_pos: usize = 0;
        while (std.mem.indexOfPos(u8, draft, search_pos, chip.placeholder)) |pos| {
            const end = pos + chip.placeholder.len;
            const valid_start = pos == 0 or isWhitespace(draft[pos - 1]) or isOpeningBoundary(draft[pos - 1]);
            const valid_end = end == draft.len or isPlaceholderTrailingBoundary(draft[end]);
            var overlaps = false;
            for (replacements.items) |r| {
                if (pos < r.end and end > r.start) {
                    overlaps = true;
                    break;
                }
            }
            if (valid_start and valid_end and !overlaps) {
                try replacements.append(a, .{ .start = pos, .end = end, .chip_idx = idx });
                matched[idx] = true;
                break;
            }
            search_pos = pos + 1;
        }
    }

    std.mem.sort(Replacement, replacements.items, {}, struct {
        fn lessThan(_: void, lhs: Replacement, rhs: Replacement) bool {
            return lhs.start < rhs.start;
        }
    }.lessThan);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    var prepended = false;
    for (chips, 0..) |_, idx| {
        if (matched[idx]) continue;
        if (prepended) try out.append(a, ' ');
        try out.appendSlice(a, tokens[idx]);
        prepended = true;
    }
    if (prepended and draft.len > 0) {
        if (!isWhitespace(draft[0])) try out.append(a, ' ');
    }

    var cursor: usize = 0;
    for (replacements.items) |r| {
        try out.appendSlice(a, draft[cursor..r.start]);
        try out.appendSlice(a, tokens[r.chip_idx]);
        cursor = r.end;
    }
    try out.appendSlice(a, draft[cursor..]);

    return out.toOwnedSlice(a);
}

/// Fuzzy-matches `query` against primary `title` and secondary `subtitle`.
/// Returns `null` when `query` does not match either text; higher scores rank better.
/// An empty query matches everything with score `0`.
pub fn fuzzyScore(query: []const u8, title: []const u8, subtitle: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    if (trimmed.len == 0) return 0;

    const title_score = scoreField(trimmed, title);
    const sub_score = if (subtitle.len > 0) scoreField(trimmed, subtitle) else null;

    if (title_score) |ts| {
        if (sub_score) |ss| return @max(ts, @divTrunc(ss, 2));
        return ts;
    }
    if (sub_score) |ss| return @divTrunc(ss, 2);
    return null;
}

/// Filters and ranks companions, agent chats, and files according to Verde's
/// shared `@`-mention rules:
/// 1. Fuzzy match against title and workspace/host/path subtitle.
/// 2. Recently active companions first, then recent agent chats, then files.
/// 3. Each row carries its title, workspace/host subtitle, placeholder, and canonical token.
pub fn searchAndRank(a: A, req: SearchRequest) A.Error!SearchResponse {
    const query = std.mem.trim(u8, req.query, " \t\r\n");
    const empty_query = query.len == 0;
    const total_limit: usize = if (req.limit <= 0) DEFAULT_TOTAL_LIMIT else @min(@as(usize, @intCast(req.limit)), 64);

    // Build set of companion thread keys so we don't duplicate companion threads in chats.
    var companion_rows: std.ArrayList(ScoredRow) = .empty;
    defer companion_rows.deinit(a);
    var chat_rows: std.ArrayList(ScoredRow) = .empty;
    defer chat_rows.deinit(a);
    var file_rows: std.ArrayList(ScoredRow) = .empty;
    defer file_rows.deinit(a);

    // 1. Companions across all paired hosts.
    for (req.companions, 0..) |c, idx| {
        if (c.id.len == 0 or c.title.len == 0) continue;
        const same_host = isSameHost(req.active_host_id, req.active_host_runtime_id, c.host_id, c.host_runtime_id);
        if (same_host and nonEmpty(req.active_thread_id) != null and c.thread_id.len > 0 and
            std.mem.eql(u8, c.thread_id, req.active_thread_id.?))
        {
            continue;
        }
        const subtitle = if (c.host_label.len > 0) c.host_label else "Companion";
        const score = fuzzyScore(query, c.title, subtitle) orelse continue;
        try companion_rows.append(a, .{
            .source_index = idx,
            .score = score,
            .last_active_ms = c.last_active_ms,
            .title = c.title,
        });
    }
    std.mem.sort(ScoredRow, companion_rows.items, {}, compareScoredByRecency);

    // 2. Agent chats across all workspaces and paired hosts.
    for (req.chats, 0..) |ch, idx| {
        if (ch.workspace_id.len == 0 or ch.thread_id.len == 0) continue;
        if (ch.archived or !ch.committed) continue;
        if (std.mem.eql(u8, ch.workspace_id, COMPANIONS_WORKSPACE_ID)) continue;
        if (std.mem.startsWith(u8, ch.thread_id, "subagent:")) continue;
        if (isCompanionThread(req.companions, ch.host_id, ch.host_runtime_id, ch.thread_id)) continue;

        const same_host = isSameHost(req.active_host_id, req.active_host_runtime_id, ch.host_id, ch.host_runtime_id);
        if (same_host and nonEmpty(req.active_thread_id) != null and
            std.mem.eql(u8, ch.thread_id, req.active_thread_id.?))
        {
            continue;
        }

        const title = if (ch.title.len > 0) ch.title else "New chat";
        const subtitle = try formatChatSubtitle(a, ch, req.show_host_labels or !same_host);
        defer a.free(subtitle);

        const score = fuzzyScore(query, title, subtitle) orelse continue;
        try chat_rows.append(a, .{
            .source_index = idx,
            .score = score,
            .last_active_ms = ch.last_active_ms,
            .title = title,
        });
    }
    std.mem.sort(ScoredRow, chat_rows.items, {}, compareScoredByRecency);

    // 3. Files in active workspace.
    for (req.files, 0..) |f, idx| {
        if (f.path.len == 0) continue;
        const rel = if (f.relative_path.len > 0) f.relative_path else f.path;
        const fname = if (f.file_name.len > 0) f.file_name else std.fs.path.basename(rel);
        const dir = parentDir(rel);
        // Match against file name AND full relative path so `@src/ui/chat` scores cleanly.
        const score = fuzzyScore(query, fname, rel) orelse continue;
        try file_rows.append(a, .{
            .source_index = idx,
            .score = score + @divTrunc(f.score, 64),
            .last_active_ms = 0,
            .title = if (fname.len > 0) fname else dir,
        });
    }
    std.mem.sort(ScoredRow, file_rows.items, {}, compareScoredFiles);

    // Cap per section when query is empty so companions, chats, and files are all visible.
    const max_companions = if (empty_query) @min(companion_rows.items.len, DEFAULT_EMPTY_MAX_COMPANIONS) else companion_rows.items.len;
    const max_chats = if (empty_query) @min(chat_rows.items.len, DEFAULT_EMPTY_MAX_CHATS) else chat_rows.items.len;
    const max_files = if (empty_query) @min(file_rows.items.len, DEFAULT_EMPTY_MAX_FILES) else file_rows.items.len;

    var items: std.ArrayList(RankedItem) = .empty;
    errdefer items.deinit(a);

    for (companion_rows.items[0..max_companions]) |row| {
        if (items.items.len >= total_limit) break;
        const c = req.companions[row.source_index];
        const same_host = isSameHost(req.active_host_id, req.active_host_runtime_id, c.host_id, c.host_runtime_id);
        const token_host = if (same_host) null else canonicalHostToken(c.host_runtime_id, c.host_label, c.host_id);
        const ws = if (c.workspace_id.len > 0) c.workspace_id else COMPANIONS_WORKSPACE_ID;
        const ref: MentionRef = .{
            .kind = .companion,
            .title = c.title,
            .companion_id = c.id,
            .workspace_id = ws,
            .thread_id = c.thread_id,
            .host = token_host,
        };
        const subtitle = try a.dupe(u8, if (c.host_label.len > 0) c.host_label else "Companion");
        const placeholder = try formatPlaceholder(a, c.title);
        const token = try formatToken(a, ref);

        try items.append(a, .{
            .kind = .companion,
            .title = try a.dupe(u8, c.title),
            .subtitle = subtitle,
            .score = row.score,
            .companion_id = try a.dupe(u8, c.id),
            .workspace_id = try a.dupe(u8, ws),
            .thread_id = if (c.thread_id.len > 0) try a.dupe(u8, c.thread_id) else null,
            .host = if (token_host) |h| try a.dupe(u8, h) else null,
            .host_id = if (c.host_id.len > 0) try a.dupe(u8, c.host_id) else null,
            .host_label = if (c.host_label.len > 0) try a.dupe(u8, c.host_label) else null,
            .look = if (c.look) |l| try a.dupe(u8, l) else null,
            .online = c.online,
            .placeholder = placeholder,
            .token = token,
        });
    }

    for (chat_rows.items[0..max_chats]) |row| {
        if (items.items.len >= total_limit) break;
        const ch = req.chats[row.source_index];
        const same_host = isSameHost(req.active_host_id, req.active_host_runtime_id, ch.host_id, ch.host_runtime_id);
        const token_host = if (same_host) null else canonicalHostToken(ch.host_runtime_id, ch.host_label, ch.host_id);
        const title = if (ch.title.len > 0) ch.title else "New chat";
        const ref: MentionRef = .{
            .kind = .chat,
            .title = title,
            .companion_id = null,
            .workspace_id = ch.workspace_id,
            .thread_id = ch.thread_id,
            .host = token_host,
        };
        const subtitle = try formatChatSubtitle(a, ch, req.show_host_labels or !same_host);
        const placeholder = try formatPlaceholder(a, title);
        const token = try formatToken(a, ref);

        try items.append(a, .{
            .kind = .chat,
            .title = try a.dupe(u8, title),
            .subtitle = subtitle,
            .score = row.score,
            .workspace_id = try a.dupe(u8, ch.workspace_id),
            .thread_id = try a.dupe(u8, ch.thread_id),
            .host = if (token_host) |h| try a.dupe(u8, h) else null,
            .host_id = if (ch.host_id.len > 0) try a.dupe(u8, ch.host_id) else null,
            .host_label = if (ch.host_label.len > 0) try a.dupe(u8, ch.host_label) else null,
            .placeholder = placeholder,
            .token = token,
        });
    }

    for (file_rows.items[0..max_files]) |row| {
        if (items.items.len >= total_limit) break;
        const f = req.files[row.source_index];
        const rel = if (f.relative_path.len > 0) f.relative_path else f.path;
        const fname = if (f.file_name.len > 0) f.file_name else std.fs.path.basename(rel);
        const dir = parentDir(rel);
        const file_ref = try std.fmt.allocPrint(a, "@{s}", .{f.path});

        try items.append(a, .{
            .kind = .file,
            .title = try a.dupe(u8, fname),
            .subtitle = try a.dupe(u8, dir),
            .score = row.score,
            .path = try a.dupe(u8, f.path),
            .relative_path = try a.dupe(u8, rel),
            .placeholder = file_ref,
            .token = try a.dupe(u8, file_ref),
        });
    }

    return .{ .items = try items.toOwnedSlice(a) };
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

const ScoredRow = struct {
    source_index: usize,
    score: i64,
    last_active_ms: i64,
    title: []const u8,
};

fn compareScoredByRecency(_: void, lhs: ScoredRow, rhs: ScoredRow) bool {
    if (lhs.score != rhs.score) return lhs.score > rhs.score;
    if (lhs.last_active_ms != rhs.last_active_ms) return lhs.last_active_ms > rhs.last_active_ms;
    return std.ascii.lessThanIgnoreCase(lhs.title, rhs.title);
}

fn compareScoredFiles(_: void, lhs: ScoredRow, rhs: ScoredRow) bool {
    if (lhs.score != rhs.score) return lhs.score > rhs.score;
    return lhs.source_index < rhs.source_index;
}

fn scoreField(query: []const u8, target: []const u8) ?i64 {
    if (target.len == 0) return null;

    if (std.ascii.eqlIgnoreCase(query, target)) return 1000;
    if (std.ascii.startsWithIgnoreCase(target, query)) {
        const len_penalty: i64 = @intCast(@min(target.len - query.len, 120));
        return 750 - len_penalty;
    }

    if (std.ascii.findIgnoreCase(target, query)) |pos| {
        const boundary_bonus: i64 = if (pos == 0 or isWordBoundary(target, pos)) 180 else 0;
        const pos_penalty: i64 = @intCast(@min(pos * 2, 160));
        const len_penalty: i64 = @intCast(@min(target.len - query.len, 120));
        return 420 + boundary_bonus - pos_penalty - len_penalty;
    }

    // Subsequence fuzzy match (ignoring spaces in query against spaces in target).
    var qi: usize = 0;
    var ti: usize = 0;
    var score: i64 = 120;
    var prev_match: ?usize = null;
    var streak: i64 = 0;

    while (qi < query.len) {
        const qc = std.ascii.toLower(query[qi]);
        if (qc == ' ') {
            qi += 1;
            continue;
        }
        var found: ?usize = null;
        while (ti < target.len) : (ti += 1) {
            if (std.ascii.toLower(target[ti]) == qc) {
                found = ti;
                ti += 1;
                break;
            }
        }
        const match_pos = found orelse return null;
        if (prev_match) |pm| {
            if (match_pos == pm + 1) {
                streak += 1;
                score += 24 + @min(streak * 6, 36);
            } else {
                streak = 0;
                const gap: i64 = @intCast(@min(match_pos - pm - 1, 20));
                score -= gap * 3;
            }
        } else if (match_pos == 0) {
            score += 48;
        } else {
            score -= @intCast(@min(match_pos * 2, 40));
        }

        if (isWordBoundary(target, match_pos)) score += 32;
        prev_match = match_pos;
        qi += 1;
    }

    const len_penalty: i64 = @intCast(@min(target.len, 80));
    return @max(score - len_penalty, 1);
}

fn isWordBoundary(text: []const u8, index: usize) bool {
    if (index == 0) return true;
    const prev = text[index - 1];
    const curr = text[index];
    if (prev == ' ' or prev == '-' or prev == '_' or prev == '/' or prev == '.' or prev == ':' or prev == '(') {
        return true;
    }
    return std.ascii.isLower(prev) and std.ascii.isUpper(curr);
}

fn isSameHost(
    active_host_id: ?[]const u8,
    active_runtime_id: ?[]const u8,
    cand_host_id: []const u8,
    cand_runtime_id: ?[]const u8,
) bool {
    if (nonEmpty(active_runtime_id)) |ar| {
        if (nonEmpty(cand_runtime_id)) |cr| return std.mem.eql(u8, ar, cr);
    }
    const ah = nonEmpty(active_host_id) orelse "local";
    const ch = if (cand_host_id.len > 0) cand_host_id else "local";
    return std.mem.eql(u8, ah, ch);
}

fn canonicalHostToken(runtime_id: ?[]const u8, host_label: []const u8, host_id: []const u8) ?[]const u8 {
    if (nonEmpty(runtime_id)) |rt| return rt;
    if (host_label.len > 0) return host_label;
    if (host_id.len > 0 and !std.mem.eql(u8, host_id, "local")) return host_id;
    return null;
}

fn isCompanionThread(
    companions: []const CompanionCandidate,
    host_id: []const u8,
    host_runtime_id: ?[]const u8,
    thread_id: []const u8,
) bool {
    for (companions) |c| {
        if (c.thread_id.len == 0) continue;
        if (!std.mem.eql(u8, c.thread_id, thread_id)) continue;
        if (isSameHost(
            if (host_id.len > 0) host_id else null,
            host_runtime_id,
            c.host_id,
            c.host_runtime_id,
        )) return true;
    }
    return false;
}

fn formatChatSubtitle(a: A, ch: ChatCandidate, include_host: bool) A.Error![]u8 {
    const ws = if (ch.workspace_label.len > 0) ch.workspace_label else ch.workspace_id;
    if (include_host and ch.host_label.len > 0) {
        if (ws.len > 0) return std.fmt.allocPrint(a, "{s} · {s}", .{ ws, ch.host_label });
        return a.dupe(u8, ch.host_label);
    }
    if (ws.len > 0) return a.dupe(u8, ws);
    if (ch.host_label.len > 0) return a.dupe(u8, ch.host_label);
    return a.dupe(u8, "");
}

fn parentDir(path: []const u8) []const u8 {
    const dir = std.fs.path.dirname(path) orelse return "";
    if (std.mem.eql(u8, dir, ".")) return "";
    return dir;
}

fn sanitizeTitle(a: A, raw: []const u8) A.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var prev_space = true;
    for (raw) |c| {
        if (c == '\r' or c == '\n' or c == '\t' or c == ' ') {
            if (!prev_space) {
                try out.append(a, ' ');
                prev_space = true;
            }
            continue;
        }
        if (c < 0x20 or c == 0x7f) continue;
        try out.append(a, c);
        prev_space = false;
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    return out.toOwnedSlice(a);
}

fn appendEscapedLabel(a: A, out: *std.ArrayList(u8), label: []const u8) A.Error!void {
    for (label) |c| {
        if (c == '\\' or c == '[' or c == ']') try out.append(a, '\\');
        try out.append(a, c);
    }
}

fn unescapeLabel(a: A, raw: []const u8) A.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len and (raw[i + 1] == '\\' or raw[i + 1] == '[' or raw[i + 1] == ']')) {
            i += 1;
        }
        try out.append(a, raw[i]);
    }
    return out.toOwnedSlice(a);
}

fn appendUriComponent(a: A, out: *std.ArrayList(u8), value: []const u8) A.Error!void {
    const hex = "0123456789ABCDEF";
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~' or c == ':') {
            try out.append(a, c);
        } else {
            try out.appendSlice(a, &[_]u8{ '%', hex[c >> 4], hex[c & 0x0f] });
        }
    }
}

fn percentDecodeAlloc(a: A, value: []const u8) A.Error![]u8 {
    const dup = try a.dupe(u8, value);
    const decoded = std.Uri.percentDecodeInPlace(dup);
    if (decoded.len == dup.len) return dup;
    const shrunk = try a.dupe(u8, decoded);
    a.free(dup);
    return shrunk;
}

fn isValidId(value: []const u8) bool {
    if (value.len == 0 or value.len > 256) return false;
    if (std.mem.indexOf(u8, value, "..") != null) return false;
    for (value) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    return true;
}

fn isValidDecodedId(value: []const u8) bool {
    if (value.len == 0 or value.len > 256) return false;
    if (!std.unicode.utf8ValidateSlice(value)) return false;
    if (std.mem.indexOf(u8, value, "..") != null) return false;
    for (value) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    return true;
}

fn isValidDecodedHost(value: []const u8) bool {
    if (value.len == 0 or value.len > 256) return false;
    if (!std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |c| {
        if (c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len > 0) v else null;
}

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

fn isOpeningBoundary(c: u8) bool {
    return c == '(' or c == '[' or c == '{' or c == '"' or c == '\'' or c == ',' or c == ':';
}

fn isPlaceholderTrailingBoundary(c: u8) bool {
    return isWhitespace(c) or c == ',' or c == '.' or c == ':' or c == ';' or c == '!' or c == '?' or c == ')' or c == ']' or c == '}' or c == '"' or c == '\'';
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "detectTrigger handles start, mid-draft, punctuation, emails, and formatted tokens" {
    const t1 = detectTrigger("@mo", 3).?;
    try std.testing.expectEqual(@as(i64, 0), t1.at_start);
    try std.testing.expectEqualStrings("mo", t1.query);

    const t2 = detectTrigger("Ask @fix about it", 8).?;
    try std.testing.expectEqual(@as(i64, 4), t2.at_start);
    try std.testing.expectEqualStrings("fix", t2.query);

    const t3 = detectTrigger("(@moss", 6).?;
    try std.testing.expectEqual(@as(i64, 1), t3.at_start);
    try std.testing.expectEqualStrings("moss", t3.query);

    // Email address does not trigger.
    try std.testing.expect(detectTrigger("user@example.com", 16) == null);
    // Trailing space clears trigger.
    try std.testing.expect(detectTrigger("@moss ", 6) == null);
    // Already-formatted mention token does not re-trigger.
    try std.testing.expect(detectTrigger("@[Moss](companion:cmp_1)", 24) == null);
}

test "formatToken and parseMentions round-trip local and cross-host companions and chats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const comp_local = try formatToken(a, .{
        .kind = .companion,
        .title = "Moss",
        .companion_id = "cmp_123",
        .workspace_id = COMPANIONS_WORKSPACE_ID,
        .thread_id = "companion-thread-999",
    });
    try std.testing.expectEqualStrings(
        "@[Moss](companion:cmp_123?workspace_id=verde-companions&local_thread_id=companion-thread-999)",
        comp_local,
    );

    const comp_remote = try formatToken(a, .{
        .kind = .companion,
        .title = "Juniper",
        .companion_id = "cmp_456",
        .workspace_id = COMPANIONS_WORKSPACE_ID,
        .thread_id = "companion-thread-888",
        .host = "rt_mac_mini",
    });
    try std.testing.expectEqualStrings(
        "@[Juniper](companion:cmp_456?workspace_id=verde-companions&local_thread_id=companion-thread-888&host=rt_mac_mini)",
        comp_remote,
    );

    const chat_local = try formatToken(a, .{
        .kind = .chat,
        .title = "[WIP] Fix pins",
        .workspace_id = "ws_verde",
        .thread_id = "cli-thread-42",
    });
    try std.testing.expectEqualStrings(
        "@[\\[WIP\\] Fix pins](chat:ws_verde/cli-thread-42)",
        chat_local,
    );

    const chat_remote = try formatToken(a, .{
        .kind = .chat,
        .title = "Deploy check",
        .workspace_id = "ws_prod",
        .thread_id = "cli-thread-77",
        .host = "Mac Studio",
    });
    try std.testing.expectEqualStrings(
        "@[Deploy check](chat:ws_prod/cli-thread-77?host=Mac%20Studio)",
        chat_remote,
    );

    const msg = try std.fmt.allocPrint(a, "Ask {s} and {s} about {s} plus {s}.", .{
        comp_local, comp_remote, chat_local, chat_remote,
    });
    const parsed = try parseMentions(a, msg);
    try std.testing.expectEqual(@as(usize, 4), parsed.len);

    try std.testing.expectEqual(RefKind.companion, parsed[0].ref.kind);
    try std.testing.expectEqualStrings("Moss", parsed[0].ref.title);
    try std.testing.expectEqualStrings("cmp_123", parsed[0].ref.companion_id.?);
    try std.testing.expectEqualStrings("verde-companions", parsed[0].ref.workspace_id);
    try std.testing.expectEqualStrings("companion-thread-999", parsed[0].ref.thread_id);
    try std.testing.expect(parsed[0].ref.host == null);

    try std.testing.expectEqualStrings("rt_mac_mini", parsed[1].ref.host.?);

    try std.testing.expectEqual(RefKind.chat, parsed[2].ref.kind);
    try std.testing.expectEqualStrings("[WIP] Fix pins", parsed[2].ref.title);
    try std.testing.expectEqualStrings("ws_verde", parsed[2].ref.workspace_id);
    try std.testing.expectEqualStrings("cli-thread-42", parsed[2].ref.thread_id);

    try std.testing.expectEqualStrings("Mac Studio", parsed[3].ref.host.?);
}

test "expandDraftMentions replaces placeholders inline and prepends detached chips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const expanded = try expandDraftMentions(a, "Check with @Moss on @Fix pins please", &.{
        .{
            .placeholder = "@Moss",
            .ref = .{
                .kind = .companion,
                .title = "Moss",
                .companion_id = "cmp_1",
                .workspace_id = COMPANIONS_WORKSPACE_ID,
                .thread_id = "companion-thread-1",
            },
        },
        .{
            .placeholder = "@Fix pins",
            .ref = .{
                .kind = .chat,
                .title = "Fix pins",
                .workspace_id = "ws_1",
                .thread_id = "th_2",
            },
        },
    });
    try std.testing.expectEqualStrings(
        "Check with @[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=companion-thread-1) on @[Fix pins](chat:ws_1/th_2) please",
        expanded,
    );

    // If user deleted `@Moss` from text but kept the chip, prepend it cleanly.
    const prepended = try expandDraftMentions(a, "Review this thread", &.{
        .{
            .placeholder = "@Moss",
            .ref = .{
                .kind = .companion,
                .title = "Moss",
                .companion_id = "cmp_1",
                .workspace_id = COMPANIONS_WORKSPACE_ID,
                .thread_id = "companion-thread-1",
            },
        },
    });
    try std.testing.expectEqualStrings(
        "@[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=companion-thread-1) Review this thread",
        prepended,
    );
}

test "a mention link that decodes to something invalid leaves no memory behind" {
    const a = std.testing.allocator;
    const cases = [_][]const u8{
        "chat:ws%20one/th_1",
        "chat:ws_1/th%20one",
        "companion:cmp%20one?workspace_id=ws_1&local_thread_id=th_1",
        "companion:cmp_1?workspace_id=ws_1&local_thread_id=th_1&host=mac%0Aone",
    };
    for (cases) |href| {
        // The raw link looks fine; only its decoded parts are refused.
        try std.testing.expect(parseHref(href) != null);
        try std.testing.expect(try parseHrefAlloc(a, href, "Title") == null);
    }
}

test "expanding mentions survives running out of memory at any point" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(a: A) !void {
            const ref: MentionRef = .{ .kind = .chat, .title = "Fix pins", .workspace_id = "ws_1", .thread_id = "th_2" };
            const expanded = try expandDraftMentions(a, "See @one and @two", &.{
                .{ .placeholder = "@one", .ref = ref },
                .{ .placeholder = "@two", .ref = ref },
                .{ .placeholder = "@gone", .ref = ref },
            });
            a.free(expanded);
        }
    }.run, .{});
}

test "searchAndRank orders recently active companions, then recent chats, then files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const res = try searchAndRank(a, .{
        .query = "",
        .active_host_id = "local",
        .active_host_runtime_id = "rt_local",
        .active_workspace_id = "ws_1",
        .active_thread_id = "th_current",
        .show_host_labels = true,
        .companions = &.{
            .{ .id = "cmp_old", .title = "Cedar", .thread_id = "ct_old", .host_id = "local", .host_runtime_id = "rt_local", .host_label = "Lightning", .last_active_ms = 100 },
            .{ .id = "cmp_new", .title = "Moss", .thread_id = "ct_new", .host_id = "mac", .host_runtime_id = "rt_mac", .host_label = "Mac mini", .last_active_ms = 500 },
        },
        .chats = &.{
            .{ .workspace_id = "ws_1", .workspace_label = "verde", .thread_id = "th_current", .title = "Current chat", .host_id = "local", .host_runtime_id = "rt_local", .host_label = "Lightning", .last_active_ms = 999 },
            .{ .workspace_id = "ws_1", .workspace_label = "verde", .thread_id = "th_old", .title = "Old chat", .host_id = "local", .host_runtime_id = "rt_local", .host_label = "Lightning", .last_active_ms = 200 },
            .{ .workspace_id = "ws_2", .workspace_label = "infra", .thread_id = "th_recent", .title = "Fix pins", .host_id = "mac", .host_runtime_id = "rt_mac", .host_label = "Mac mini", .last_active_ms = 800 },
            // Companion thread and subagent thread must be filtered out from chats.
            .{ .workspace_id = COMPANIONS_WORKSPACE_ID, .workspace_label = "Companions", .thread_id = "ct_old", .title = "Cedar", .last_active_ms = 900 },
            .{ .workspace_id = "ws_1", .workspace_label = "verde", .thread_id = "subagent:abc", .title = "Worker", .last_active_ms = 900 },
        },
        .files = &.{
            .{ .path = "src/mentions.zig", .relative_path = "src/mentions.zig", .file_name = "mentions.zig" },
        },
    });

    try std.testing.expectEqual(@as(usize, 5), res.items.len);
    // 1. Most recently active companion (Moss on Mac mini -> includes host=rt_mac)
    try std.testing.expectEqual(Kind.companion, res.items[0].kind);
    try std.testing.expectEqualStrings("Moss", res.items[0].title);
    try std.testing.expectEqualStrings("Mac mini", res.items[0].subtitle);
    try std.testing.expectEqualStrings("rt_mac", res.items[0].host.?);
    try std.testing.expectEqualStrings("@[Moss](companion:cmp_new?workspace_id=verde-companions&local_thread_id=ct_new&host=rt_mac)", res.items[0].token);

    // 2. Older local companion (Cedar on Lightning -> omits host)
    try std.testing.expectEqual(Kind.companion, res.items[1].kind);
    try std.testing.expectEqualStrings("Cedar", res.items[1].title);
    try std.testing.expect(res.items[1].host == null);

    // 3. Most recent chat (Fix pins on infra · Mac mini -> includes host=rt_mac)
    try std.testing.expectEqual(Kind.chat, res.items[2].kind);
    try std.testing.expectEqualStrings("Fix pins", res.items[2].title);
    try std.testing.expectEqualStrings("infra · Mac mini", res.items[2].subtitle);
    try std.testing.expectEqualStrings("@[Fix pins](chat:ws_2/th_recent?host=rt_mac)", res.items[2].token);

    // 4. Older local chat (Old chat)
    try std.testing.expectEqual(Kind.chat, res.items[3].kind);
    try std.testing.expectEqualStrings("Old chat", res.items[3].title);
    try std.testing.expect(res.items[3].host == null);

    // 5. File
    try std.testing.expectEqual(Kind.file, res.items[4].kind);
    try std.testing.expectEqualStrings("mentions.zig", res.items[4].title);
    try std.testing.expectEqualStrings("src", res.items[4].subtitle);
    try std.testing.expectEqualStrings("@src/mentions.zig", res.items[4].token);
}

test "searchAndRank fuzzy filters across title, workspace, host, and file paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const res = try searchAndRank(a, .{
        .query = "fp",
        .companions = &.{
            .{ .id = "cmp_1", .title = "Moss", .thread_id = "ct_1", .host_label = "Lightning" },
        },
        .chats = &.{
            .{ .workspace_id = "ws_1", .workspace_label = "verde", .thread_id = "th_1", .title = "Fix pins", .last_active_ms = 500 },
            .{ .workspace_id = "ws_1", .workspace_label = "verde", .thread_id = "th_2", .title = "Unrelated", .last_active_ms = 900 },
        },
        .files = &.{
            .{ .path = "src/file_picker.zig", .relative_path = "src/file_picker.zig", .file_name = "file_picker.zig" },
        },
    });

    try std.testing.expectEqual(@as(usize, 2), res.items.len);
    try std.testing.expectEqual(Kind.chat, res.items[0].kind);
    try std.testing.expectEqualStrings("Fix pins", res.items[0].title);
    try std.testing.expectEqual(Kind.file, res.items[1].kind);
    try std.testing.expectEqualStrings("file_picker.zig", res.items[1].title);
}
