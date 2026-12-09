//! Presentation-only suppression of genuine assistant quiet-turn markers
//! (`<no_reply/>`, `<no_reply />`, `[no_reply]`, `<silent/>`, `<silent />`,
//! and standalone `no_reply`) across live streaming and stored/reopened paths.
//! Stored and sent transcript text is never mutated here.

const std = @import("std");

const EXPLICIT_TAG_SENTINELS = [_][]const u8{
    "<no_reply/>",
    "<no_reply />",
    "[no_reply]",
    "<silent/>",
    "<silent />",
};

const LineSpan = struct {
    start: usize,
    end: usize,
    trimmed: []const u8,
    in_fence: bool,
};

fn isExplicitTagSentinel(trimmed: []const u8) bool {
    for (EXPLICIT_TAG_SENTINELS) |sentinel| {
        if (std.ascii.eqlIgnoreCase(trimmed, sentinel)) return true;
    }
    return false;
}

fn isStandaloneQuietSentinel(trimmed: []const u8) bool {
    return isExplicitTagSentinel(trimmed) or std.ascii.eqlIgnoreCase(trimmed, "no_reply");
}

fn isStreamingQuietTagPrefix(trimmed: []const u8, min_len: usize) bool {
    if (trimmed.len < min_len) return false;
    if (trimmed[0] != '<' and trimmed[0] != '[') return false;
    for (EXPLICIT_TAG_SENTINELS) |sentinel| {
        if (trimmed.len <= sentinel.len and std.ascii.eqlIgnoreCase(trimmed, sentinel[0..trimmed.len])) {
            return true;
        }
    }
    return false;
}

const FenceOpening = struct {
    char: u8,
    len: usize,
};

/// CommonMark-style fenced code opening: up to 3 leading spaces, 3+ '`' or '~',
/// and (for backticks) no backtick in the info string.
fn parseFenceOpening(line: []const u8) ?FenceOpening {
    var i: usize = 0;
    while (i < line.len and i < 3 and line[i] == ' ') : (i += 1) {}
    if (i >= line.len) return null;
    const ch = line[i];
    if (ch != '`' and ch != '~') return null;
    var count: usize = 0;
    while (i + count < line.len and line[i + count] == ch) : (count += 1) {}
    if (count < 3) return null;
    if (ch == '`') {
        if (std.mem.indexOfScalar(u8, line[i + count ..], '`') != null) return null;
    }
    return .{ .char = ch, .len = count };
}

fn isFenceClosing(line: []const u8, fence_char: u8, fence_len: usize) bool {
    var i: usize = 0;
    while (i < line.len and i < 3 and line[i] == ' ') : (i += 1) {}
    if (i >= line.len or line[i] != fence_char) return false;
    var count: usize = 0;
    while (i + count < line.len and line[i + count] == fence_char) : (count += 1) {}
    if (count < fence_len) return false;
    const rest = std.mem.trim(u8, line[i + count ..], " \t\r");
    return rest.len == 0;
}

/// Strips genuine assistant quiet-turn markers from `body`, returning a slice
/// of `body` (zero allocation):
/// - Standalone quiet marker (e.g. `<no_reply/>`, `<no_reply />`, `[no_reply]`,
///   `<silent/>`, `NO_REPLY`) -> returns `""` so callers suppress the bubble.
/// - Trailing explicit quiet marker line(s) after genuine assistant prose
///   (e.g. `Got it—queued...\n\n<no_reply/>`) -> strips only the trailing
///   marker line(s) and preceding blank lines, preserving all real text.
/// - While `streaming == true`, also holds back partial quiet-tag prefixes
///   (e.g. `<no_r` standalone or on a trailing line) so markers never flicker.
/// - Never strips markers inside fenced code blocks, inside backticks
///   (`` `<no_reply/>` ``), or mid-sentence.
/// Callers MUST only invoke this for `.assistant` role rows.
pub fn stripAssistantQuietMarker(body: []const u8, streaming: bool) []const u8 {
    if (body.len == 0) return "";
    // Fast path: committed bodies that don't contain any sentinel character at
    // the end can still be scanned cheaply in one linear pass (tracks fences).
    var in_fence = false;
    var fence_char: u8 = 0;
    var fence_len: usize = 0;

    // Track the run of consecutive trailing quiet-marker lines and the end of
    // the last non-quiet, non-blank line before them.
    var non_blank_count: usize = 0;
    var only_non_blank: LineSpan = .{ .start = 0, .end = 0, .trimmed = "", .in_fence = false };
    var last_kept_end: ?usize = null;
    var trailing_quiet_count: usize = 0;

    var pos: usize = 0;
    while (pos <= body.len) {
        const line_start = pos;
        const nl = std.mem.indexOfScalarPos(u8, body, pos, '\n');
        const raw_end = nl orelse body.len;
        const line_end = if (raw_end > line_start and body[raw_end - 1] == '\r') raw_end - 1 else raw_end;
        const line = body[line_start..line_end];

        var line_in_fence = in_fence;
        if (!in_fence) {
            if (parseFenceOpening(line)) |open| {
                in_fence = true;
                fence_char = open.char;
                fence_len = open.len;
                line_in_fence = true;
            }
        } else if (isFenceClosing(line, fence_char, fence_len)) {
            in_fence = false;
            line_in_fence = true;
        }

        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len > 0) {
            non_blank_count += 1;
            if (non_blank_count == 1) {
                only_non_blank = .{
                    .start = line_start,
                    .end = line_end,
                    .trimmed = trimmed,
                    .in_fence = line_in_fence,
                };
            }
            const is_trailing_quiet = !line_in_fence and (isExplicitTagSentinel(trimmed) or
                (streaming and isStreamingQuietTagPrefix(trimmed, 2)));
            if (is_trailing_quiet) {
                trailing_quiet_count += 1;
            } else {
                last_kept_end = line_end;
                trailing_quiet_count = 0;
            }
        }

        if (nl) |idx| {
            pos = idx + 1;
        } else {
            break;
        }
    }

    if (non_blank_count == 0) return body;
    if (non_blank_count == 1 and !only_non_blank.in_fence) {
        if (isStandaloneQuietSentinel(only_non_blank.trimmed) or
            (streaming and isStreamingQuietTagPrefix(only_non_blank.trimmed, 1)))
        {
            return "";
        }
        return body;
    }
    if (trailing_quiet_count == 0) return body;
    const kept_end = last_kept_end orelse return "";
    return body[0..kept_end];
}

/// True when an assistant message reduces to nothing after stripping genuine
/// quiet-turn markers and should be suppressed from the transcript completely.
pub fn isSuppressedQuietAssistant(body: []const u8, streaming: bool) bool {
    const trimmed_raw = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed_raw.len == 0) return false;
    return stripAssistantQuietMarker(body, streaming).len == 0;
}

test "suppresses standalone quiet markers in committed and live streaming modes" {
    try std.testing.expectEqualStrings("", stripAssistantQuietMarker("<no_reply/>", false));
    try std.testing.expectEqualStrings("", stripAssistantQuietMarker("  <no_reply /> \n", false));
    try std.testing.expectEqualStrings("", stripAssistantQuietMarker("\n[no_reply]\n", false));
    try std.testing.expectEqualStrings("", stripAssistantQuietMarker("<silent/>", false));
    try std.testing.expectEqualStrings("", stripAssistantQuietMarker("NO_REPLY", false));
    try std.testing.expect(isSuppressedQuietAssistant("<no_reply/>", false));

    // Streaming prefixes hold back cleanly until non-marker text arrives.
    try std.testing.expectEqualStrings("", stripAssistantQuietMarker("<", true));
    try std.testing.expectEqualStrings("", stripAssistantQuietMarker("<no_rep", true));
    try std.testing.expect(isSuppressedQuietAssistant("<no_rep", true));
    // Committed partial tag is NOT stripped.
    try std.testing.expectEqualStrings("<no_rep", stripAssistantQuietMarker("<no_rep", false));
    try std.testing.expectEqualStrings("<div>", stripAssistantQuietMarker("<div>", true));
}

test "strips trailing quiet marker after genuine Moss assistant text without losing prose" {
    const moss_body =
        "Got it\u{2014}queued that Alchemy + monorepo directory / zone context into the planning chat so it's baked into the proposal.\n\n<no_reply/>";
    const expected =
        "Got it\u{2014}queued that Alchemy + monorepo directory / zone context into the planning chat so it's baked into the proposal.";
    try std.testing.expectEqualStrings(expected, stripAssistantQuietMarker(moss_body, false));
    try std.testing.expect(!isSuppressedQuietAssistant(moss_body, false));

    // While streaming the trailing marker token-by-token, it does not flicker.
    const moss_streaming =
        "Got it\u{2014}queued that Alchemy + monorepo directory / zone context into the planning chat so it's baked into the proposal.\n\n<no_r";
    try std.testing.expectEqualStrings(expected, stripAssistantQuietMarker(moss_streaming, true));

    // Multiple consecutive trailing markers and CRLF.
    try std.testing.expectEqualStrings("All set.", stripAssistantQuietMarker("All set.\r\n\r\n<no_reply/>\r\n<silent />\r\n", false));
}

test "preserves literal code examples, backticks, mid-line prose, and bare trailing words" {
    // Juniper's own explanation with inline backtick code.
    const juniper_explain =
        "`<no_reply/>` is supposed to leave the chat quiet. Moss\u{2019}s \u{201c}lost on Richetech\u{201d} update should still be visible as a crew card.";
    try std.testing.expectEqualStrings(juniper_explain, stripAssistantQuietMarker(juniper_explain, false));

    // Backtick-wrapped standalone code span stays literal.
    try std.testing.expectEqualStrings("`<no_reply/>`", stripAssistantQuietMarker("`<no_reply/>`", false));

    // Mid-line prose reference stays literal.
    const mid_line = "Reply with <no_reply/>";
    try std.testing.expectEqualStrings(mid_line, stripAssistantQuietMarker(mid_line, false));

    // Fenced code blocks containing <no_reply/> stay untouched (closed and streaming-open).
    const fenced_closed = "Example:\n```xml\n<no_reply/>\n```";
    try std.testing.expectEqualStrings(fenced_closed, stripAssistantQuietMarker(fenced_closed, false));
    const fenced_open = "Example:\n```xml\n<no_reply/>";
    try std.testing.expectEqualStrings(fenced_open, stripAssistantQuietMarker(fenced_open, false));
    try std.testing.expectEqualStrings(fenced_open, stripAssistantQuietMarker(fenced_open, true));
    const tilde_fenced = "Example:\n~~~\n<no_reply/>\n~~~";
    try std.testing.expectEqualStrings(tilde_fenced, stripAssistantQuietMarker(tilde_fenced, false));

    // Bare word `no_reply` is NOT stripped when trailing after real prose.
    const bare_trailing = "Supported keys:\nno_reply";
    try std.testing.expectEqualStrings(bare_trailing, stripAssistantQuietMarker(bare_trailing, false));
}
