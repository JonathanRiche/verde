//! Issue context blocks in chat messages (contract: headless
//! issue_protocol.zig, "Context block").
//!
//! The daemon renders a GitHub issue or pull request as a delimited block
//! that clients append to the user's prompt. Transcripts collapse each block
//! into a card ("Issue #123 · Title · open"); this module finds the blocks
//! and the user's own text around them without allocating, and holds the
//! small client helpers (pasted URL detection, default prompt, composing the
//! sent text). The web client ports it in `web/src/lib/issues.ts`; both read
//! `fixtures/issue_context.json`.

const std = @import("std");
const issue_protocol = @import("headless").issue_protocol;

pub const Kind = enum {
    issue,
    pull_request,

    pub fn tag(self: Kind) []const u8 {
        return switch (self) {
            .issue => "github_issue",
            .pull_request => "github_pull_request",
        };
    }

    /// "Issue" / "Pull request" for card titles.
    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .issue => "Issue",
            .pull_request => "Pull request",
        };
    }

    pub fn protocolName(self: Kind) []const u8 {
        return switch (self) {
            .issue => issue_protocol.KIND_ISSUE,
            .pull_request => issue_protocol.KIND_PULL_REQUEST,
        };
    }
};

/// One block found in a message body. Every slice points into the body.
pub const Block = struct {
    kind: Kind,
    /// "owner/repo".
    repository: []const u8,
    number: u32,
    url: []const u8,
    /// From the `Title:` line; empty when missing.
    title: []const u8,
    /// From the first line's parenthesis ("open", "closed", "merged"…).
    state: []const u8,
    /// The text between the opening and closing tag lines.
    content: []const u8,
    /// Byte range of the whole block, tags included.
    start: usize,
    end: usize,
};

/// Text the user wrote around the blocks, or a block.
pub const Segment = union(enum) {
    text: []const u8,
    block: Block,
};

/// The first well-formed block at or after `from`, or null.
pub fn next(body: []const u8, from: usize) ?Block {
    var search = from;
    while (search < body.len) {
        const open = findOpen(body, search) orelse return null;
        if (parseAt(body, open.start, open.kind)) |block| return block;
        search = open.start + 1;
    }
    return null;
}

/// Whether `body` holds at least one block.
pub fn hasBlock(body: []const u8) bool {
    return next(body, 0) != null;
}

/// Walks a body as alternating user text and blocks. Text segments are
/// trimmed of the blank lines that separate them from blocks; empty text
/// segments are skipped.
pub const Segments = struct {
    body: []const u8,
    index: usize = 0,
    pending: ?Block = null,

    pub fn init(body: []const u8) Segments {
        return .{ .body = body };
    }

    pub fn nextSegment(self: *Segments) ?Segment {
        while (true) {
            if (self.pending) |block| {
                self.pending = null;
                self.index = block.end;
                return .{ .block = block };
            }
            if (self.index >= self.body.len) return null;
            const found = next(self.body, self.index);
            const text_end = if (found) |block| block.start else self.body.len;
            const text = std.mem.trim(u8, self.body[self.index..text_end], " \t\r\n");
            self.pending = found;
            self.index = text_end;
            if (found == null) self.index = self.body.len;
            if (text.len > 0) return .{ .text = text };
            if (found == null) return null;
        }
    }
};

/// The user's own text: everything outside blocks, joined by blank lines.
/// Returns the slice directly when there is at most one text segment.
pub fn userText(allocator: std.mem.Allocator, body: []const u8) error{OutOfMemory}![]const u8 {
    var segments: Segments = .init(body);
    var first: ?[]const u8 = null;
    var joined: std.ArrayList(u8) = .empty;
    errdefer joined.deinit(allocator);
    while (segments.nextSegment()) |segment| switch (segment) {
        .block => {},
        .text => |text| {
            if (first == null) {
                first = text;
                continue;
            }
            if (joined.items.len == 0) try joined.appendSlice(allocator, first.?);
            try joined.appendSlice(allocator, "\n\n");
            try joined.appendSlice(allocator, text);
        },
    };
    if (joined.items.len > 0) return try joined.toOwnedSlice(allocator);
    return try allocator.dupe(u8, first orelse "");
}

/// "Issue #123 · Title · open" (title and state left out when empty).
pub fn cardLabel(buffer: []u8, block: Block) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writer.print("{s} #{d}", .{ block.kind.label(), block.number }) catch return writer.buffered();
    if (block.title.len > 0) writer.print(" · {s}", .{block.title}) catch return writer.buffered();
    if (block.state.len > 0) writer.print(" · {s}", .{block.state}) catch return writer.buffered();
    return writer.buffered();
}

// ---------------------------------------------------------------------------
// Client helpers

/// The prompt line clients send when the user typed nothing.
pub fn defaultPrompt(kind: Kind) []const u8 {
    return switch (kind) {
        .issue => issue_protocol.DEFAULT_ISSUE_PROMPT,
        .pull_request => issue_protocol.DEFAULT_PULL_REQUEST_PROMPT,
    };
}

pub fn kindFromProtocol(name: []const u8) Kind {
    return if (std.mem.eql(u8, name, issue_protocol.KIND_PULL_REQUEST)) .pull_request else .issue;
}

/// The text a client sends: the draft (or the default line for the first
/// attachment's kind when the draft is blank), then each context block after
/// a blank line. `contexts` are `IssueViewResult.context_text` values.
pub fn compose(
    allocator: std.mem.Allocator,
    draft: []const u8,
    first_kind: Kind,
    contexts: []const []const u8,
) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const trimmed = std.mem.trim(u8, draft, " \t\r\n");
    try out.appendSlice(allocator, if (trimmed.len > 0 or contexts.len == 0) trimmed else defaultPrompt(first_kind));
    for (contexts) |context| {
        if (out.items.len > 0) try out.appendSlice(allocator, "\n\n");
        try out.appendSlice(allocator, std.mem.trim(u8, context, "\r\n"));
    }
    return try out.toOwnedSlice(allocator);
}

/// A pasted GitHub issue or pull request URL.
pub const UrlRef = struct {
    host: []const u8,
    owner: []const u8,
    repo: []const u8,
    number: u32,
    kind: Kind,
};

/// Recognises a whole pasted text as one GitHub issue or pull request URL
/// (`https://github.com/o/r/issues/12`, `/pull/12/files`, `#issuecomment-…`,
/// query strings, `*.ghe.com`). Anything else, including surrounding words,
/// is null so ordinary pastes are left alone. Whether the repository belongs
/// to the workspace is the daemon's call.
pub fn parseIssueUrl(raw: []const u8) ?UrlRef {
    const text = std.mem.trim(u8, raw, " \t\r\n<>");
    if (text.len == 0 or text.len > issue_protocol.MAX_REFERENCE_BYTES) return null;
    if (std.mem.indexOfAny(u8, text, " \t\r\n") != null) return null;
    const rest = if (std.ascii.startsWithIgnoreCase(text, "https://"))
        text["https://".len..]
    else if (std.ascii.startsWithIgnoreCase(text, "http://"))
        text["http://".len..]
    else
        return null;
    const host_end = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const host = rest[0..host_end];
    if (!isGithubHost(host)) return null;
    var path = rest[host_end + 1 ..];
    if (std.mem.indexOfAny(u8, path, "?#")) |cut| path = path[0..cut];
    var parts = std.mem.splitScalar(u8, path, '/');
    const owner = parts.next() orelse return null;
    const repo = parts.next() orelse return null;
    const section = parts.next() orelse return null;
    const digits = parts.next() orelse return null;
    if (!validRepoPart(owner) or !validRepoPart(repo)) return null;
    const kind: Kind = if (std.mem.eql(u8, section, "issues"))
        .issue
    else if (std.mem.eql(u8, section, "pull"))
        .pull_request
    else
        return null;
    const number = std.fmt.parseInt(u32, digits, 10) catch return null;
    if (number == 0) return null;
    return .{ .host = host, .owner = owner, .repo = repo, .number = number, .kind = kind };
}

fn isGithubHost(host: []const u8) bool {
    for ([_][]const u8{ "github.com", "www.github.com" }) |candidate| {
        if (std.ascii.eqlIgnoreCase(host, candidate)) return true;
    }
    if (host.len <= ".ghe.com".len or !std.ascii.endsWithIgnoreCase(host, ".ghe.com")) return false;
    for (host) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-')) return false;
    return true;
}

fn validRepoPart(part: []const u8) bool {
    if (part.len == 0 or part.len > 100) return false;
    for (part) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    return true;
}

// ---------------------------------------------------------------------------
// Block parsing

const Open = struct { start: usize, kind: Kind };

/// The next opening tag that starts a line.
fn findOpen(body: []const u8, from: usize) ?Open {
    var index = from;
    while (std.mem.indexOfScalarPos(u8, body, index, '<')) |lt| {
        index = lt + 1;
        if (lt > 0 and body[lt - 1] != '\n') continue;
        inline for (.{ Kind.issue, Kind.pull_request }) |kind| {
            const prefix = "<" ++ comptime kind.tag() ++ " v=\"1\"";
            if (std.mem.startsWith(u8, body[lt..], prefix)) return .{ .start = lt, .kind = kind };
        }
    }
    return null;
}

fn parseAt(body: []const u8, start: usize, kind: Kind) ?Block {
    const line_end = std.mem.indexOfScalarPos(u8, body, start, '\n') orelse return null;
    const open_line = std.mem.trimEnd(u8, body[start..line_end], "\r");
    if (!std.mem.endsWith(u8, open_line, ">")) return null;
    const repository = attribute(open_line, "repo") orelse return null;
    const number_text = attribute(open_line, "number") orelse return null;
    const number = std.fmt.parseInt(u32, number_text, 10) catch return null;
    const url = attribute(open_line, "url") orelse "";

    var close_buf: [32]u8 = undefined;
    const close = std.fmt.bufPrint(&close_buf, "\n</{s}>", .{kind.tag()}) catch return null;
    const close_at = std.mem.indexOfPos(u8, body, line_end, close) orelse return null;
    var end = close_at + close.len;
    // The closing tag must end its line.
    if (end < body.len and body[end] != '\n' and body[end] != '\r') return null;
    // An empty block closes on the line right after the opening tag.
    const content = if (close_at > line_end) body[line_end + 1 .. close_at] else "";
    if (end < body.len and body[end] == '\r') end += 1;

    var title: []const u8 = "";
    var state: []const u8 = "";
    var lines = std.mem.splitScalar(u8, content, '\n');
    if (lines.next()) |first_raw| {
        const first = std.mem.trimEnd(u8, first_raw, "\r");
        if (std.mem.indexOfScalar(u8, first, '(')) |open_paren| {
            const tail = first[open_paren + 1 ..];
            const stop = std.mem.indexOfAny(u8, tail, "),") orelse tail.len;
            state = std.mem.trim(u8, tail[0..stop], " ");
        }
    }
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (std.mem.startsWith(u8, line, "Title: ")) {
            title = std.mem.trim(u8, line["Title: ".len..], " ");
            break;
        }
    }
    return .{
        .kind = kind,
        .repository = repository,
        .number = number,
        .url = url,
        .title = title,
        .state = state,
        .content = content,
        .start = start,
        .end = end,
    };
}

/// `name="value"` in an opening tag line (values never contain quotes).
fn attribute(line: []const u8, comptime name: []const u8) ?[]const u8 {
    const needle = " " ++ name ++ "=\"";
    const at = std.mem.indexOf(u8, line, needle) orelse return null;
    const value_start = at + needle.len;
    const value_end = std.mem.indexOfScalarPos(u8, line, value_start, '"') orelse return null;
    return line[value_start..value_end];
}

// ---------------------------------------------------------------------------
// Tests (shared fixtures with web/src/lib/issues.test.js)

const testing = std.testing;

const Fixtures = struct {
    blocks: []const struct {
        name: []const u8,
        body: []const u8,
        user_text: []const u8,
        cards: []const struct {
            kind: []const u8,
            repository: []const u8,
            number: u32,
            url: []const u8,
            title: []const u8,
            state: []const u8,
            label: []const u8,
        },
    },
    urls: []const struct {
        input: []const u8,
        ok: bool,
        host: []const u8 = "",
        owner: []const u8 = "",
        repo: []const u8 = "",
        number: u32 = 0,
        kind: []const u8 = "",
    },
    compose: []const struct {
        draft: []const u8,
        kind: []const u8,
        contexts: []const []const u8,
        expected: []const u8,
    },
};

test "issue context blocks parse into cards and user text (shared fixtures)" {
    const parsed = try std.json.parseFromSlice(Fixtures, testing.allocator, @embedFile("fixtures/issue_context.json"), .{});
    defer parsed.deinit();
    for (parsed.value.blocks) |case| {
        errdefer std.debug.print("fixture {s}\n", .{case.name});
        const user = try userText(testing.allocator, case.body);
        defer testing.allocator.free(user);
        try testing.expectEqualStrings(case.user_text, user);
        var index: usize = 0;
        var count: usize = 0;
        while (next(case.body, index)) |block| : (index = block.end) {
            try testing.expect(count < case.cards.len);
            const card = case.cards[count];
            try testing.expectEqualStrings(card.kind, block.kind.protocolName());
            try testing.expectEqualStrings(card.repository, block.repository);
            try testing.expectEqual(card.number, block.number);
            try testing.expectEqualStrings(card.url, block.url);
            try testing.expectEqualStrings(card.title, block.title);
            try testing.expectEqualStrings(card.state, block.state);
            var buffer: [256]u8 = undefined;
            try testing.expectEqualStrings(card.label, cardLabel(&buffer, block));
            count += 1;
        }
        try testing.expectEqual(case.cards.len, count);
        try testing.expectEqual(case.cards.len > 0, hasBlock(case.body));
    }
}

test "pasted GitHub issue and pull request urls are recognised (shared fixtures)" {
    const parsed = try std.json.parseFromSlice(Fixtures, testing.allocator, @embedFile("fixtures/issue_context.json"), .{});
    defer parsed.deinit();
    for (parsed.value.urls) |case| {
        errdefer std.debug.print("url {s}\n", .{case.input});
        const found = parseIssueUrl(case.input);
        try testing.expectEqual(case.ok, found != null);
        const ref = found orelse continue;
        try testing.expectEqualStrings(case.host, ref.host);
        try testing.expectEqualStrings(case.owner, ref.owner);
        try testing.expectEqualStrings(case.repo, ref.repo);
        try testing.expectEqual(case.number, ref.number);
        try testing.expectEqualStrings(case.kind, ref.kind.protocolName());
    }
}

test "composed prompts add the default line only for a blank draft (shared fixtures)" {
    const parsed = try std.json.parseFromSlice(Fixtures, testing.allocator, @embedFile("fixtures/issue_context.json"), .{});
    defer parsed.deinit();
    for (parsed.value.compose) |case| {
        const text = try compose(testing.allocator, case.draft, kindFromProtocol(case.kind), case.contexts);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(case.expected, text);
    }
}

test "segments alternate user text and blocks" {
    const body = "Fix it\n\n<github_issue v=\"1\" repo=\"a/b\" number=\"1\" kind=\"issue\" url=\"u\">\nGitHub issue a/b#1 (open).\nTitle: T\n</github_issue>\n\nthanks";
    var segments: Segments = .init(body);
    try testing.expectEqualStrings("Fix it", segments.nextSegment().?.text);
    try testing.expectEqual(@as(u32, 1), segments.nextSegment().?.block.number);
    try testing.expectEqualStrings("thanks", segments.nextSegment().?.text);
    try testing.expect(segments.nextSegment() == null);
}
