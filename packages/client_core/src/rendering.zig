//! Pure, bounded rendering queries. All returned values belong to the call arena.
const std = @import("std");
const host = @import("host.zig");
pub const markdown = @import("render_markdown.zig");
pub const diff = @import("render_diff.zig");
pub const selection_prompt = @import("verde_remote").selection_prompt;
/// Comment drafts on diff lines (`diff_comment` utility), shared with desktop.
pub const diff_comment = @import("verde_remote").diff_comment;
/// Shared `@`-mention search, ranking, and token format/parser.
pub const mentions = @import("verde_remote").mentions;
const signin = @import("signin.zig");
const headless = @import("headless");
const insights_protocol = headless.insights_protocol;
const usage_view = headless.usage_view;
const syntax = @import("zig_dif").syntax;
const A = std.mem.Allocator;
const V = std.json.Value;

pub const MAX_TEXT = 64 * 1024;
/// `diff_index` only frames records, so it accepts any body that fits the query selector.
pub const MAX_INDEX_TEXT = host.MAX_INPUT;
pub const MAX_OUTPUT = 1024 * 1024;
pub const Span = struct { start: usize, end: usize, kind: []const u8 };
pub const Highlight = struct { spans: []const Span };
pub const InsightsMergeRequest = struct {
    utility: []const u8 = "insights_merge",
    now_ms: i64,
    range: []const u8 = insights_protocol.UsageRange.d7,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    restricted: bool = false,
    hosts: []const usage_view.HostUsageInput = &.{},
};
pub const Result = struct { data: V = .null, failure: ?host.LocalError = null };
pub const JsonResult = struct { data_json: ?[]const u8 = null, failure: ?host.LocalError = null };
pub const Error = error{ OutOfMemory, InvalidInput, ResourceLimit };

pub fn query(a: A, request: V) host.ApiError!Result {
    const json_res = try queryJsonInner(a, request);
    if (json_res.failure) |f| return .{ .failure = f };
    const bytes = json_res.data_json orelse return .{};
    const parsed = std.json.parseFromSliceLeaky(V, a, bytes, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{ .failure = .{ .code = "invalid_input", .message = "Malformed rendering input." } },
    };
    return .{ .data = parsed };
}

/// Single-pass query envelope for `vc_host_query` and stateless `vc_render_query`.
/// Avoids parsing the freshly serialized AST/spans back into `std.json.Value` just to re-encode.
pub fn queryEnvelope(output_allocator: A, a: A, revision: u64, selector: []const u8) host.ApiError![]u8 {
    const request = try host.parse(a, selector);
    const res = try queryJsonInner(a, request);
    if (res.failure) |f| {
        const rev = std.fmt.allocPrint(a, "{d}", .{revision}) catch return error.OutOfMemory;
        return host.encode(output_allocator, .{ .api_version = 1, .revision = rev, .data = @as(V, .null), .@"error" = f });
    }
    return std.fmt.allocPrint(output_allocator, "{{\"api_version\":1,\"revision\":\"{d}\",\"data\":{s},\"error\":null}}", .{ revision, res.data_json orelse "null" }) catch return error.OutOfMemory;
}

/// Stateless entry point for `vc_render_query`: runs on any thread without touching `Host`.
pub fn renderQueryJson(output_allocator: A, selector: []const u8) host.ApiError![]u8 {
    var arena = std.heap.ArenaAllocator.init(output_allocator);
    defer arena.deinit();
    return queryEnvelope(output_allocator, arena.allocator(), 0, selector);
}

fn queryJsonInner(a: A, request: V) host.ApiError!JsonResult {
    return queryInnerBytes(a, request) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ResourceLimit => .{ .failure = .{ .code = "resource_limit", .message = "Rendering budget exceeded." } },
        error.InvalidInput => .{ .failure = .{ .code = "invalid_input", .message = "Malformed rendering input." } },
    };
}

fn optionalBool(v: V, key: []const u8) Error!bool {
    if (v != .object) return error.InvalidInput;
    const f = v.object.get(key) orelse return false;
    return switch (f) {
        .bool => |b| b,
        .null => false,
        else => error.InvalidInput,
    };
}

fn queryInnerBytes(a: A, request: V) Error!JsonResult {
    const utility = try string(request, "utility");
    if (eq(utility, "selection_prompt")) {
        const parsed = std.json.parseFromValueLeaky(selection_prompt.Request, a, request, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidInput,
        };
        const text = try selection_prompt.format(a, parsed);
        return .{ .data_json = try encode(a, .{ .text = text }) };
    }
    if (eq(utility, "diff_comment")) {
        const parsed = std.json.parseFromValueLeaky(diff_comment.QueryRequest, a, request, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidInput,
        };
        const result = try diff_comment.query(a, parsed);
        return .{ .data_json = try encode(a, .{ .text = result.text, .target_thread_id = result.target_thread_id }) };
    }
    if (eq(utility, "mention_search")) {
        const parsed = std.json.parseFromValueLeaky(mentions.SearchRequest, a, request, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidInput,
        };
        const result = try mentions.searchAndRank(a, parsed);
        return .{ .data_json = try encode(a, result) };
    }
    if (eq(utility, "mention_expand")) {
        const parsed = std.json.parseFromValueLeaky(mentions.ExpandRequest, a, request, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidInput,
        };
        const expanded = try mentions.expandDraftMentions(a, parsed.draft, parsed.chips);
        return .{ .data_json = try encode(a, mentions.ExpandResponse{ .text = expanded }) };
    }
    if (eq(utility, "mention_parse")) {
        const parsed = std.json.parseFromValueLeaky(mentions.ParseRequest, a, request, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidInput,
        };
        if (!std.unicode.utf8ValidateSlice(parsed.text)) return error.InvalidInput;
        const found = try mentions.parseMentions(a, parsed.text);
        return .{ .data_json = try encode(a, mentions.ParseResponse{ .mentions = found }) };
    }
    if (eq(utility, "mention_format")) {
        const parsed = std.json.parseFromValueLeaky(mentions.FormatRequest, a, request, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidInput,
        };
        const token = try mentions.formatToken(a, parsed.ref);
        const placeholder = try mentions.formatPlaceholder(a, parsed.ref.title);
        return .{ .data_json = try encode(a, mentions.FormatResponse{ .token = token, .placeholder = placeholder }) };
    }
    if (eq(utility, "signin_link")) {
        const parsed = std.json.parseFromValueLeaky(signin.LinkRequest, a, request, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidInput,
        };
        return .{ .data_json = try encode(a, signin.resolveLink(parsed)) };
    }
    if (eq(utility, "insights_merge")) {
        const parsed = std.json.parseFromValueLeaky(InsightsMergeRequest, a, request, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidInput,
        };
        const merged = try usage_view.mergeUsage(a, parsed.hosts, .{
            .now_ms = parsed.now_ms,
            .range = parsed.range,
            .provider_filter = parsed.provider,
            .model_filter = parsed.model,
            .restricted = parsed.restricted,
        });
        return .{ .data_json = try encode(a, merged) };
    }
    if (!eq(utility, "markdown") and !eq(utility, "highlight") and !eq(utility, "diff") and !eq(utility, "diff_index"))
        return .{ .failure = .{ .code = "unsupported", .message = "Unknown rendering utility." } };
    const text = try string(request, "text");
    const limit: usize = if (eq(utility, "diff_index")) MAX_INDEX_TEXT else MAX_TEXT;
    if (text.len > limit) return error.ResourceLimit;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidInput;
    const bytes = if (eq(utility, "diff_index"))
        try encode(a, try diff.index(a, text))
    else if (eq(utility, "markdown"))
        try encode(a, try markdown.renderOptions(a, text, try optionalBool(request, "streaming")))
    else if (eq(utility, "diff"))
        try encode(a, try diff.render(a, text))
    else
        try encode(a, try highlight(a, text, try string(request, "language")));
    return .{ .data_json = bytes };
}

fn encode(a: A, value: anytype) Error![]const u8 {
    const bytes = try std.json.Stringify.valueAlloc(a, value, .{});
    if (bytes.len > MAX_OUTPUT) return error.ResourceLimit;
    return bytes;
}

/// `language` is a lowercase file extension (`zig`, `py`, `tsx`, ...) or a
/// language name; anything the desktop file viewer leaves plain returns no spans.
pub fn highlight(a: A, text: []const u8, language: []const u8) Error!Highlight {
    const lang: syntax.Language = if (eq(language, "javascript")) .javascript else if (eq(language, "typescript")) .typescript else syntax.languageForExtension(language) orelse return .{ .spans = &.{} };
    var tokenizer: syntax.Tokenizer = .init(lang);
    defer tokenizer.deinit();
    var spans: std.ArrayList(Span) = .empty;
    if (tokenizer.tree_sitter != null) {
        // Tree-sitter parses the entire block so multiline comments and strings keep context.
        try appendSpans(a, &spans, text, 0, try tokenizer.tokenizeLine(a, text));
    } else {
        // The heuristic tokenizer is line-based: one `//` would otherwise color the rest of
        // the file as a comment. Long lines (minified code) stay plain, as on desktop.
        var start: usize = 0;
        while (start < text.len) {
            const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
            if (end - start <= MAX_HIGHLIGHT_LINE) try appendSpans(a, &spans, text, start, try tokenizer.tokenizeLine(a, text[start..end]));
            start = end + 1;
        }
    }
    return .{ .spans = try spans.toOwnedSlice(a) };
}

/// Lines longer than this are not highlighted by the line-based tokenizer.
const MAX_HIGHLIGHT_LINE: usize = 1000;

fn appendSpans(a: A, spans: *std.ArrayList(Span), text: []const u8, base: usize, tokens: []const syntax.Token) Error!void {
    var offset = base;
    for (tokens) |token| {
        const end = offset + token.text.len;
        if (token.kind != .plain and boundary(text, offset) and boundary(text, end))
            try spans.append(a, .{ .start = offset, .end = end, .kind = @tagName(token.kind) });
        offset = end;
    }
}

pub fn boundary(text: []const u8, offset: usize) bool {
    return offset <= text.len and (offset == text.len or text[offset] & 0xc0 != 0x80);
}
pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn string(v: V, key: []const u8) Error![]const u8 {
    if (v != .object) return error.InvalidInput;
    const value = v.object.get(key) orelse return error.InvalidInput;
    if (value != .string) return error.InvalidInput;
    return value.string;
}

test {
    _ = @import("rendering_tests.zig");
}
