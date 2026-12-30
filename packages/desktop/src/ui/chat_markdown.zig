//! Reusable markdown body parsing and rendering helpers for chat threads.

const std = @import("std");

const palette = @import("palette");
const text_measure = @import("text_measure.zig");
const theme = @import("theme.zig");
const zig_dif = @import("zig_dif");
const zig_markdown = @import("zig_markdown");
const file_citation = @import("verde_remote").file_citation;
const mentions = @import("verde_remote").mentions;

fn transcriptTextWidthForRole(font_size: f32, role: palette.FontRole, text: []const u8) f32 {
    if (text.len == 0) return 0.0;
    if (inlineWhitespaceWidth(font_size, text)) |width| return width;
    return text_measure.textWidth(role, font_size, text);
}

// NotoSans-Bold's space advance is ~0.29em before Palette's SDL_GPU atlas text
// scale. Keep manual whitespace measurement aligned with rendered glyphs so
// markdown chunk positions do not create visible rivers between words.
const TRANSCRIPT_SPACE_EM: f32 = 0.26;

fn estimatedTranscriptTextWidth(font_size: f32, text: []const u8) f32 {
    var width: f32 = 0.0;
    for (text) |byte| {
        width += switch (byte) {
            'i', 'l', 'I', '.', ',', ':', ';', '!' => font_size * 0.28,
            'm', 'w', 'M', 'W' => font_size * 0.78,
            ' ' => font_size * TRANSCRIPT_SPACE_EM,
            '\t' => font_size * TRANSCRIPT_SPACE_EM * 4.0,
            else => font_size * 0.55,
        };
    }
    return width;
}

fn inlineWhitespaceWidth(font_size: f32, text: []const u8) ?f32 {
    var width: f32 = 0.0;
    for (text) |byte| {
        switch (byte) {
            ' ' => width += font_size * TRANSCRIPT_SPACE_EM,
            '\t' => width += font_size * TRANSCRIPT_SPACE_EM * 4.0,
            else => return null,
        }
    }
    return width;
}

const Allocator = std.mem.Allocator;

/// Opaque fill: translucent alpha looked muddy over dark transcript bubbles under GL blending.
/// Central spacing table for markdown rendering. Helpers below scale these
/// against `defaultLineHeight(options)` (a function of `base_font_size`), so
/// every spacing decision is reducible to one of: a line-height ratio, a
/// palette-px floor, or both. Tweak here when retuning whitespace.
pub const MarkdownMetrics = struct {
    // Line-height ratios (multiplied by `defaultLineHeight`).
    pub const blank_block_ratio: f32 = 0.65;
    pub const block_gap_ratio: f32 = 0.95;
    pub const compact_block_gap_ratio: f32 = 0.20;
    pub const thematic_break_ratio: f32 = 0.70;
    pub const min_code_block_width_ratio: f32 = 10.0;
    pub const code_block_pad_x_ratio: f32 = 0.75;
    pub const code_block_pad_y_ratio: f32 = 0.50;
    pub const code_block_rounding_ratio: f32 = 0.42;
    pub const table_cell_pad_x_ratio: f32 = 0.45;
    pub const table_cell_pad_y_ratio: f32 = 0.20;

    // Hard palette-px floors so spacing never collapses at tiny font sizes.
    pub const blank_block_min: f32 = 1.0;
    pub const block_gap_min: f32 = 1.0;
    pub const compact_block_gap_min: f32 = 2.0;
    pub const thematic_break_min: f32 = 10.0;
    pub const min_code_block_width_floor: f32 = 240.0;
    pub const code_block_pad_x_min: f32 = 10.0;
    pub const code_block_pad_y_min: f32 = 8.0;
    pub const code_block_rounding_min: f32 = 10.0;
    pub const table_cell_pad_x_min: f32 = 8.0;
    pub const table_cell_pad_y_min: f32 = 4.0;

    // Quote chrome — bar thickness + inset (palette-px before DPI scaling).
    pub const quote_bar_thickness: f32 = 3.0;
    pub const quote_bar_thickness_min: f32 = 2.0;
    pub const quote_inset: f32 = 8.0;
    pub const quote_inset_min: f32 = 6.0;
};

pub const RenderOptions = struct {
    base_font_size: f32 = 24.0,
    line_height: ?f32 = null,
    glyph_width: ?f32 = null,
    text_color: ?[4]f32 = null,
    heading_font: ?*anyopaque = null,
    heading_font_size: ?f32 = null,
    bold_font: ?*anyopaque = null,
    italic_font: ?*anyopaque = null,
    bold_italic_font: ?*anyopaque = null,
    code_font: ?*anyopaque = null,
    code_font_size: ?f32 = null,
    /// Fenced code block fill; null uses `theme.md.code_bg`. User bubbles pass
    /// a fill derived from their tinted surface so code never draws as a dark
    /// hole in them.
    code_background: ?[4]f32 = null,
};

pub const CodeCopyButtonSink = struct {
    rect: palette.Rect,
    payload_offset: usize,
    payload_len: usize,
    identity: u64,
};

pub const CodeCopyButtonRecorder = struct {
    context: *anyopaque,
    push_fn: *const fn (context: *anyopaque, hit: CodeCopyButtonSink) void,
    recent_identity: u64 = 0,
    recent_active: bool = false,
};

/// Where the most recently drawn text chunk ended (line top and height), in
/// the same space as the render cursor. The streaming caret hangs off it.
pub const TextTail = struct {
    x: f32,
    y: f32,
    h: f32,
};

/// Maximum number of rendered in-chat search highlight spans per message.
pub const MAX_FIND_HIGHLIGHTS_PER_MESSAGE: usize = 64;

/// Per-message find-in-chat highlight configuration driven from the same
/// positioned line layout as text rendering and drag selection.
pub const FindHighlight = struct {
    query: []const u8,
    case_sensitive: bool = false,
    /// 0-based match index inside this message that is currently focused.
    active_occurrence: ?usize = null,
    /// Running occurrence counter incremented across blocks in this message.
    occurrence_cursor: *usize,
};

pub const PaletteRenderContext = struct {
    allocator: Allocator,
    batch: *palette.RenderBatch,
    frame_text: *std.ArrayList(u8),
    text_arena: *std.heap.ArenaAllocator,
    cursor: palette.Rect,
    available_width: f32,
    mouse_pos: [2]f32 = .{ -1.0, -1.0 },
    hovered: bool = false,
    clip: ?palette.Rect = null,
    code_copy_recorder: ?CodeCopyButtonRecorder = null,
    find_highlight: ?FindHighlight = null,
    /// Updated by every styled text chunk; after a body render it names the
    /// end of the last line of prose (null when nothing textual was drawn).
    text_tail: ?TextTail = null,
};

pub const SelectionPoint = struct {
    line_index: usize,
    column: usize,
};

pub const SelectionRange = struct {
    anchor: SelectionPoint,
    focus: SelectionPoint,
};

pub const LinkHit = struct {
    href: []const u8,
};

pub const SelectionRenderOutput = struct {
    hovered: bool = false,
    hovered_point: ?SelectionPoint = null,
    first_point: ?SelectionPoint = null,
    last_point: ?SelectionPoint = null,
    copied_text: ?[:0]u8 = null,

    pub fn deinit(self: *SelectionRenderOutput, allocator: Allocator) void {
        if (self.copied_text) |text| {
            allocator.free(text);
            self.copied_text = null;
        }
    }
};

pub const TextStyle = enum {
    paragraph,
    heading_1,
    heading_2,
    heading_3,
    heading_4,
    heading_5,
    heading_6,
    quote,
};

pub const InlineStyle = struct {
    strong: bool = false,
    emphasis: bool = false,
    strike: bool = false,
    code: bool = false,
    link: bool = false,
};

pub const TextRunView = struct {
    start: usize,
    end: usize,
    style: InlineStyle,
    href: ?[]const u8 = null,
};

pub const InlineRunView = union(enum) {
    text: TextRunView,
    line_break: zig_markdown.LineBreakKind,
};

pub const TextBlockView = struct {
    span: zig_markdown.Span,
    text: []const u8,
    runs: []InlineRunView,
    style: TextStyle,
    indent: usize = 0,
    compact: bool = false,

    pub fn deinit(self: *TextBlockView, allocator: Allocator) void {
        allocator.free(self.text);
        allocator.free(self.runs);
        self.* = undefined;
    }
};

const TextContent = struct {
    text: []const u8,
    runs: []InlineRunView,

    pub fn deinit(self: *TextContent, allocator: Allocator) void {
        allocator.free(self.text);
        allocator.free(self.runs);
        self.* = undefined;
    }
};

pub const CodeLineView = struct {
    text: []const u8,
    tokens: []const zig_dif.Token,
};

pub const FencedCodeView = struct {
    span: zig_markdown.Span,
    info: []const u8,
    language: zig_dif.Language,
    lines: []CodeLineView,
    indent: usize = 0,
    compact: bool = false,

    pub fn deinit(self: *FencedCodeView, allocator: Allocator) void {
        for (self.lines) |line| {
            if (line.tokens.len > 0) allocator.free(line.tokens);
        }
        allocator.free(self.lines);
        self.* = undefined;
    }
};

pub const ThematicBreakView = struct {
    span: zig_markdown.Span,
    indent: usize = 0,
    compact: bool = false,
};

pub const TableCellView = struct {
    text: []const u8,
    runs: []InlineRunView,

    pub fn deinit(self: *TableCellView, allocator: Allocator) void {
        allocator.free(self.text);
        allocator.free(self.runs);
        self.* = undefined;
    }
};

pub const TableRowView = struct {
    cells: []TableCellView,

    pub fn deinit(self: *TableRowView, allocator: Allocator) void {
        for (self.cells) |*cell| cell.deinit(allocator);
        allocator.free(self.cells);
        self.* = undefined;
    }
};

pub const TableView = struct {
    span: zig_markdown.Span,
    alignments: []zig_markdown.TableAlignment,
    header: TableRowView,
    rows: []TableRowView,
    indent: usize = 0,
    compact: bool = false,

    pub fn deinit(self: *TableView, allocator: Allocator) void {
        self.header.deinit(allocator);
        for (self.rows) |*row| row.deinit(allocator);
        allocator.free(self.rows);
        allocator.free(self.alignments);
        self.* = undefined;
    }
};

pub const BlockKind = enum {
    blank,
    text,
    fenced_code,
    thematic_break,
    table,
};

pub const BlockView = union(enum) {
    blank: zig_markdown.Span,
    text: TextBlockView,
    fenced_code: FencedCodeView,
    thematic_break: ThematicBreakView,
    table: TableView,

    pub fn kind(self: BlockView) BlockKind {
        return switch (self) {
            .blank => .blank,
            .text => .text,
            .fenced_code => .fenced_code,
            .thematic_break => .thematic_break,
            .table => .table,
        };
    }

    pub fn span(self: BlockView) zig_markdown.Span {
        return switch (self) {
            .blank => |blank_span| blank_span,
            .text => |text| text.span,
            .fenced_code => |code| code.span,
            .thematic_break => |rule| rule.span,
            .table => |t| t.span,
        };
    }

    pub fn isCompact(self: BlockView) bool {
        return switch (self) {
            .blank => false,
            .text => |text| text.compact,
            .fenced_code => |code| code.compact,
            .thematic_break => |rule| rule.compact,
            .table => |t| t.compact,
        };
    }
};

pub const BodyView = struct {
    const Self = @This();

    source: []const u8,
    document: ?zig_markdown.Document,
    blocks: []BlockView,

    pub fn deinit(self: *Self, allocator: Allocator) void {
        deinitBlockViews(allocator, self.blocks);
        allocator.free(self.blocks);
        if (self.document) |*document| document.deinit(allocator);
        self.* = undefined;
    }

    pub fn blockCount(self: Self) usize {
        return self.blocks.len;
    }

    pub fn blockAt(self: Self, index: usize) BlockView {
        return self.blocks[index];
    }
};

const FlattenContext = struct {
    indent: usize = 0,
    quote_depth: usize = 0,
    compact: bool = false,

    fn indented(self: FlattenContext) FlattenContext {
        return .{
            .indent = self.indent + 1,
            .quote_depth = self.quote_depth,
            .compact = self.compact,
        };
    }

    fn quoted(self: FlattenContext) FlattenContext {
        return .{
            .indent = self.indent + 1,
            .quote_depth = self.quote_depth + 1,
            .compact = self.compact,
        };
    }

    fn compacted(self: FlattenContext) FlattenContext {
        return .{
            .indent = self.indent,
            .quote_depth = self.quote_depth,
            .compact = true,
        };
    }
};

const FontSpec = struct {
    size: ?f32 = null,
};

/// Plain one-line preview of a markdown snippet for compact rows (linked
/// chats, release notes): newlines fold to spaces, a leading heading/list/quote
/// marker is dropped, and inline syntax (`**`/`__` emphasis, code backticks,
/// `*word*` emphasis, `[label](url)` links kept as their label) is removed.
/// Snake_case and spaced asterisks stay as written. Truncates at `buf.len`.
pub fn plainPreviewLine(buf: []u8, source: []const u8) []const u8 {
    var line = std.mem.trim(u8, source, " \t\r\n");
    while (line.len > 0 and line[0] == '#') line = line[1..];
    if (line.len >= 2 and (line[0] == '-' or line[0] == '*' or line[0] == '+' or line[0] == '>') and line[1] == ' ') line = line[2..];
    const stripped = stripInlineMarkdown(buf, std.mem.trimStart(u8, line, " "));
    for (buf[0..stripped.len]) |*byte| {
        if (byte.* == '\n' or byte.* == '\r' or byte.* == '\t') byte.* = ' ';
    }
    return stripped;
}

/// Copies `line` into `buf` without inline markdown syntax; see
/// `plainPreviewLine`.
pub fn stripInlineMarkdown(buf: []u8, line: []const u8) []const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < line.len and len < buf.len) {
        const c = line[i];
        // `__` inside a word (`foo__bar`) is literal, as in CommonMark.
        const intraword_underscore = c == '_' and i > 0 and std.ascii.isAlphanumeric(line[i - 1]) and
            i + 2 < line.len and std.ascii.isAlphanumeric(line[i + 2]);
        if ((c == '*' or c == '_') and !intraword_underscore and i + 1 < line.len and line[i + 1] == c) {
            i += 2;
            continue;
        }
        if (c == '`') {
            i += 1;
            continue;
        }
        if (c == '*') {
            const prev_space = i == 0 or line[i - 1] == ' ';
            const next_space = i + 1 >= line.len or line[i + 1] == ' ';
            if (!(prev_space and next_space)) {
                i += 1;
                continue;
            }
        }
        if (c == '[') {
            if (std.mem.indexOfScalarPos(u8, line, i + 1, ']')) |close| {
                if (close + 1 < line.len and line[close + 1] == '(') {
                    if (std.mem.indexOfScalarPos(u8, line, close + 2, ')')) |paren| {
                        const label = stripInlineMarkdown(buf[len..], line[i + 1 .. close]);
                        len += label.len;
                        i = paren + 1;
                        continue;
                    }
                }
            }
        }
        buf[len] = c;
        len += 1;
        i += 1;
    }
    return buf[0..len];
}

test "plain preview line strips inline markdown" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Overall Score: 6.9/10", plainPreviewLine(&buf, "**Overall Score:** 6.9/10"));
    try std.testing.expectEqualStrings("Done: see docs and run zig build", plainPreviewLine(&buf, "## Done: see [docs](https://x.y) and run `zig build`"));
    try std.testing.expectEqualStrings("snake_case stays, 2 * 3 too", plainPreviewLine(&buf, "- snake_case stays, 2 * 3 too"));
    try std.testing.expectEqualStrings("one two", plainPreviewLine(&buf, "one\ntwo"));
    try std.testing.expectEqualStrings("call foo__bar, not bold", plainPreviewLine(&buf, "call foo__bar, not __bold__"));
}

/// Parses markdown into a reusable body view with flattened text, rule, and code blocks.
pub fn buildBodyView(allocator: Allocator, source: []const u8) !BodyView {
    return buildBodyViewImpl(allocator, source, false);
}

/// Same as `buildBodyView` but enables `parseStreaming` so unclosed `**`/`*`/
/// `` ` ``/`~~` at the buffer tail render optimistically. Use only for the
/// streaming-reply body — committed messages should use `buildBodyView`.
pub fn buildBodyViewStreaming(allocator: Allocator, source: []const u8) !BodyView {
    return buildBodyViewImpl(allocator, source, true);
}

/// Builds a selectable body that preserves the source literally instead of
/// interpreting Markdown syntax. Used for user, system, and transient plain
/// transcript rows so selection shares the Markdown geometry/copy machinery
/// without changing the text users see.
pub fn buildPlainBodyView(allocator: Allocator, source: []const u8) Allocator.Error!BodyView {
    var text_builder: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text_builder.deinit(allocator);
    var runs: std.ArrayListUnmanaged(InlineRunView) = .empty;
    errdefer runs.deinit(allocator);

    var lines = std.mem.splitScalar(u8, source, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try runs.append(allocator, .{ .line_break = .hard });
        first = false;
        try appendStyledText(allocator, &text_builder, &runs, std.mem.trimEnd(u8, line, "\r"), .{}, null);
    }

    const text = try text_builder.toOwnedSlice(allocator);
    errdefer allocator.free(text);
    const owned_runs = try runs.toOwnedSlice(allocator);
    errdefer allocator.free(owned_runs);
    const blocks = try allocator.alloc(BlockView, 1);
    blocks[0] = .{ .text = .{
        .span = .{ .start_line = 0, .end_line = 0, .start_byte = 0, .end_byte = source.len },
        .text = text,
        .runs = owned_runs,
        .style = .paragraph,
    } };

    return .{ .source = source, .document = null, .blocks = blocks };
}

fn buildBodyViewImpl(allocator: Allocator, source: []const u8, streaming: bool) !BodyView {
    var document = if (streaming)
        try zig_markdown.parseStreaming(allocator, source)
    else
        try zig_markdown.parse(allocator, source);
    errdefer document.deinit(allocator);

    var blocks: std.ArrayListUnmanaged(BlockView) = .empty;
    errdefer {
        deinitBlockViews(allocator, blocks.items);
        blocks.deinit(allocator);
    }

    try appendMarkdownBlocks(allocator, &blocks, document.blocks, .{});

    return .{
        .source = source,
        .document = document,
        .blocks = try blocks.toOwnedSlice(allocator),
    };
}

/// Renders a parsed markdown body as wrapped text, themed rules, and fenced code blocks.
pub fn renderBody(view: BodyView, options: RenderOptions) void {
    _ = view;
    _ = options;
}

/// Renders a parsed markdown body into a Palette batch and advances `context.cursor.y`.
pub fn renderPaletteBody(context: *PaletteRenderContext, view: BodyView, options: RenderOptions) void {
    const available_width = @max(context.available_width, 1.0);

    var previous: ?BlockView = null;
    for (view.blocks) |block| {
        if (previous) |prior| {
            if (prior.kind() != .blank and block.kind() != .blank) {
                advancePaletteCursor(context, if (prior.isCompact() or block.isCompact()) compactBlockGap(options) else blockGap(options));
            }
        }

        switch (block) {
            .blank => renderPaletteBlankBlock(context, options),
            .text => |text| renderPaletteTextBlock(context, text, available_width, options),
            .fenced_code => |code| renderPaletteFencedCodeBlock(context, code, available_width, options),
            .thematic_break => |rule| renderPaletteThematicBreakBlock(context, rule, available_width, options),
            .table => |table| renderPaletteTableBlock(context, table, available_width, options),
        }

        previous = block;
    }
}

pub fn selectionRangeForClickCount(
    allocator: Allocator,
    view: BodyView,
    available_width: f32,
    options: RenderOptions,
    point: SelectionPoint,
    click_count: usize,
) ?SelectionRange {
    if (click_count < 2) return null;

    const width = @max(available_width, 1.0);
    var global_line_index: usize = 0;
    var previous: ?BlockView = null;

    for (view.blocks) |block| {
        if (previous) |prior| {
            if (prior.kind() != .blank and block.kind() != .blank) {
                if (global_line_index == point.line_index) {
                    return if (click_count >= 3)
                        .{
                            .anchor = .{ .line_index = point.line_index, .column = 0 },
                            .focus = .{ .line_index = point.line_index, .column = 0 },
                        }
                    else
                        null;
                }
                global_line_index += 1;
            }
        }

        switch (block) {
            .blank => {
                if (global_line_index == point.line_index) {
                    return if (click_count >= 3)
                        .{
                            .anchor = .{ .line_index = point.line_index, .column = 0 },
                            .focus = .{ .line_index = point.line_index, .column = 0 },
                        }
                    else
                        null;
                }
                global_line_index += 1;
            },
            .text => |text_block| {
                const line_width = textBlockFrame(text_block, width, options).width;
                const lines = buildSelectableTextLines(allocator, text_block, line_width, options) catch return null;
                defer deinitSelectableLines(allocator, lines);

                for (lines) |line| {
                    if (global_line_index == point.line_index) {
                        const line_text = collectSelectableLineText(allocator, line) catch return null;
                        defer allocator.free(line_text);
                        return selectionRangeForRawLine(allocator, point.line_index, line_text, line.total_columns, point.column, click_count);
                    }
                    global_line_index += 1;
                }
            },
            .fenced_code => |code_block| {
                const lines = buildSelectableCodeLines(allocator, code_block, options) catch return null;
                defer deinitSelectableCodeLines(allocator, lines);

                for (lines) |line| {
                    if (global_line_index == point.line_index) {
                        return selectionRangeForRawLine(allocator, point.line_index, line.text, line.total_columns, point.column, click_count);
                    }
                    global_line_index += 1;
                }
            },
            .thematic_break => {},
            .table => |table_block| {
                // Double/triple-click on a table row selects the whole row.
                const row_count = 1 + table_block.rows.len;
                if (point.line_index >= global_line_index and point.line_index < global_line_index + row_count) {
                    return .{
                        .anchor = .{ .line_index = point.line_index, .column = 0 },
                        .focus = .{ .line_index = point.line_index, .column = 1 },
                    };
                }
                global_line_index += row_count;
            },
        }

        previous = block;
    }

    return null;
}

/// Measures a parsed markdown body using the current font metrics and code font options.
pub fn measureBodyHeight(view: BodyView, available_width: f32, options: RenderOptions) f32 {
    const width = @max(available_width, 1.0);

    var total: f32 = 0.0;
    var previous: ?BlockView = null;
    for (view.blocks) |block| {
        if (previous) |prior| {
            if (prior.kind() != .blank and block.kind() != .blank) {
                total += if (prior.isCompact() or block.isCompact()) compactBlockGap(options) else blockGap(options);
            }
        }

        total += switch (block) {
            .blank => blankBlockHeight(options),
            .text => |text| measureTextBlockHeight(text, width, options),
            .fenced_code => |code| measureFencedCodeHeight(code, width, options),
            .thematic_break => |rule| measureThematicBreakHeight(rule),
            .table => |table| measureTableHeight(table, width, options),
        };

        previous = block;
    }

    return total;
}

pub fn renderSelectableBody(
    allocator: Allocator,
    view: BodyView,
    options: RenderOptions,
    selection: ?SelectionRange,
    copy_selection: bool,
) SelectionRenderOutput {
    _ = allocator;
    _ = view;
    _ = options;
    _ = selection;
    _ = copy_selection;
    return .{};
}

/// Selectable Palette markdown fallback. It preserves copy/select point behavior with fixed metrics,
/// but callers must still route mouse and batch context explicitly.
pub fn renderSelectablePaletteBody(
    context: *PaletteRenderContext,
    allocator: Allocator,
    view: BodyView,
    options: RenderOptions,
    selection: ?SelectionRange,
    copy_selection: bool,
) SelectionRenderOutput {
    const available_width = @max(context.available_width, 1.0);
    const mouse_pos = context.mouse_pos;
    const hovered = context.hovered;
    const ordered_selection = if (selection) |active| orderSelection(active) else null;

    var output: SelectionRenderOutput = .{ .hovered = hovered };
    var copy_builder = std.ArrayList(u8).empty;
    defer if (copy_selection) copy_builder.deinit(allocator);
    var copied_any_line = false;
    var global_line_index: usize = 0;
    var previous: ?BlockView = null;

    for (view.blocks) |block| {
        if (previous) |prior| {
            if (prior.kind() != .blank and block.kind() != .blank) {
                const gap_height = if (prior.isCompact() or block.isCompact()) compactBlockGap(options) else blockGap(options);
                renderSelectableBlankLine(
                    allocator,
                    &output,
                    ordered_selection,
                    copy_selection,
                    &copy_builder,
                    &copied_any_line,
                    mouse_pos,
                    hovered,
                    context,
                    global_line_index,
                    gap_height,
                );
                global_line_index += 1;
            }
        }

        switch (block) {
            .blank => {
                renderSelectableBlankLine(
                    allocator,
                    &output,
                    ordered_selection,
                    copy_selection,
                    &copy_builder,
                    &copied_any_line,
                    mouse_pos,
                    hovered,
                    context,
                    global_line_index,
                    blankBlockHeight(options),
                );
                global_line_index += 1;
            },
            .text => |text_block| {
                renderSelectableTextBlock(
                    allocator,
                    &output,
                    ordered_selection,
                    copy_selection,
                    &copy_builder,
                    &copied_any_line,
                    mouse_pos,
                    hovered,
                    context,
                    &global_line_index,
                    text_block,
                    available_width,
                    options,
                ) catch renderPaletteTextBlock(context, text_block, available_width, options);
            },
            .fenced_code => |code_block| {
                renderSelectablePaletteCodeBlock(
                    allocator,
                    &output,
                    ordered_selection,
                    copy_selection,
                    &copy_builder,
                    &copied_any_line,
                    mouse_pos,
                    hovered,
                    context,
                    &global_line_index,
                    code_block,
                    available_width,
                    options,
                ) catch renderPaletteFencedCodeBlock(context, code_block, available_width, options);
            },
            .thematic_break => |rule| {
                renderPaletteThematicBreakBlock(context, rule, available_width, options);
            },
            .table => |table_block| {
                renderSelectableTableBlock(
                    allocator,
                    &output,
                    ordered_selection,
                    copy_selection,
                    &copy_builder,
                    &copied_any_line,
                    mouse_pos,
                    hovered,
                    context,
                    &global_line_index,
                    table_block,
                    available_width,
                    options,
                ) catch renderPaletteTableBlock(context, table_block, available_width, options);
            },
        }

        previous = block;
    }

    if (copy_selection and copied_any_line) {
        output.copied_text = allocator.dupeSentinel(u8, copy_builder.items, 0) catch null;
    }

    return output;
}

fn appendMarkdownBlocks(
    allocator: Allocator,
    blocks: *std.ArrayListUnmanaged(BlockView),
    markdown_blocks: []const zig_markdown.Block,
    context: FlattenContext,
) Allocator.Error!void {
    for (markdown_blocks) |block| {
        switch (block) {
            .blank => |span| try blocks.append(allocator, .{ .blank = span }),
            .paragraph => |paragraph| {
                var content = try buildTextContent(allocator, paragraph.inlines);
                errdefer content.deinit(allocator);
                try appendOwnedTextBlock(allocator, blocks, .{
                    .span = paragraph.span,
                    .text = content.text,
                    .runs = content.runs,
                    .style = if (context.quote_depth > 0) .quote else .paragraph,
                    .indent = context.indent,
                    .compact = context.compact,
                });
            },
            .heading => |heading| {
                var content = try buildTextContent(allocator, heading.inlines);
                errdefer content.deinit(allocator);
                try appendOwnedTextBlock(allocator, blocks, .{
                    .span = heading.span,
                    .text = content.text,
                    .runs = content.runs,
                    .style = headingStyle(heading.level),
                    .indent = context.indent,
                    .compact = context.compact,
                });
            },
            .fenced_code => |code| try blocks.append(allocator, .{
                .fenced_code = try buildFencedCodeView(allocator, code, context),
            }),
            .thematic_break => |span| try blocks.append(allocator, .{
                .thematic_break = .{
                    .span = span,
                    .indent = context.indent,
                    .compact = context.compact,
                },
            }),
            .block_quote => |quote| try appendMarkdownBlocks(allocator, blocks, quote.blocks, context.quoted()),
            .list => |list| try appendListBlock(allocator, blocks, list, context),
            .table => |table| try blocks.append(allocator, .{
                .table = try buildTableView(allocator, table, context),
            }),
        }
    }
}

fn buildTableCellView(
    allocator: Allocator,
    cell: zig_markdown.TableCell,
) Allocator.Error!TableCellView {
    var content = try buildTextContent(allocator, cell.inlines);
    errdefer content.deinit(allocator);
    return .{
        .text = content.text,
        .runs = content.runs,
    };
}

fn buildTableRowView(
    allocator: Allocator,
    row: zig_markdown.TableRow,
) Allocator.Error!TableRowView {
    const cells = try allocator.alloc(TableCellView, row.cells.len);
    errdefer {
        for (cells) |*cell| cell.deinit(allocator);
        allocator.free(cells);
    }
    for (row.cells, 0..) |cell, i| {
        cells[i] = try buildTableCellView(allocator, cell);
    }
    return .{ .cells = cells };
}

fn buildTableView(
    allocator: Allocator,
    table: zig_markdown.TableBlock,
    context: FlattenContext,
) Allocator.Error!TableView {
    const alignments = try allocator.dupe(zig_markdown.TableAlignment, table.alignments);
    errdefer allocator.free(alignments);

    var header = try buildTableRowView(allocator, table.header);
    errdefer header.deinit(allocator);

    const rows = try allocator.alloc(TableRowView, table.rows.len);
    errdefer {
        for (rows) |*row| row.deinit(allocator);
        allocator.free(rows);
    }
    for (table.rows, 0..) |row, i| {
        rows[i] = try buildTableRowView(allocator, row);
    }

    return .{
        .span = table.span,
        .alignments = alignments,
        .header = header,
        .rows = rows,
        .indent = context.indent,
        .compact = context.compact,
    };
}

/// GFM task-list detection. Returns the checkbox glyph + the rest of the
/// text when `text` starts with `[ ] `, `[x] `, or `[X] `. The bracket
/// prefix is stripped from the rendered content so the body reads naturally.
fn detectTaskMarker(text: []const u8) ?struct { marker: []const u8, rest_offset: usize } {
    if (text.len < 4) return null;
    if (text[0] != '[' or text[2] != ']' or text[3] != ' ') return null;
    return switch (text[1]) {
        ' ' => .{ .marker = "☐  ", .rest_offset = 4 },
        'x', 'X' => .{ .marker = "☑  ", .rest_offset = 4 },
        else => null,
    };
}

fn appendListBlock(
    allocator: Allocator,
    blocks: *std.ArrayListUnmanaged(BlockView),
    list: zig_markdown.ListBlock,
    context: FlattenContext,
) Allocator.Error!void {
    for (list.items, 0..) |item, item_index| {
        var marker = try listItemMarker(allocator, list.kind, list.start_number + item_index);
        defer allocator.free(marker);

        if (item.blocks.len == 0) {
            var content = try buildPlainTextContent(allocator, marker, .{});
            errdefer content.deinit(allocator);
            try appendOwnedTextBlock(allocator, blocks, .{
                .span = item.span,
                .text = content.text,
                .runs = content.runs,
                .style = if (context.quote_depth > 0) .quote else .paragraph,
                .indent = context.indent,
                .compact = true,
            });
            continue;
        }

        switch (item.blocks[0]) {
            .paragraph => |paragraph| {
                var base = try buildTextContent(allocator, paragraph.inlines);
                defer base.deinit(allocator);

                // Task-list detection: swap the bullet for a checkbox and trim
                // the `[ ] ` prefix from the body content. Only unordered lists
                // can host task markers per GFM.
                if (list.kind == .unordered) {
                    if (detectTaskMarker(base.text)) |task| {
                        allocator.free(marker);
                        marker = try allocator.dupe(u8, task.marker);
                        try trimContentPrefix(allocator, &base, task.rest_offset);
                    }
                }

                var prefixed = try prefixTextContent(allocator, marker, base);
                errdefer prefixed.deinit(allocator);
                try appendOwnedTextBlock(allocator, blocks, .{
                    .span = paragraph.span,
                    .text = prefixed.text,
                    .runs = prefixed.runs,
                    .style = if (context.quote_depth > 0) .quote else .paragraph,
                    .indent = context.indent,
                    .compact = true,
                });
                if (item.blocks.len > 1) {
                    try appendMarkdownBlocks(allocator, blocks, item.blocks[1..], context.indented().compacted());
                }
            },
            .heading => |heading| {
                var base = try buildTextContent(allocator, heading.inlines);
                defer base.deinit(allocator);
                var prefixed = try prefixTextContent(allocator, marker, base);
                errdefer prefixed.deinit(allocator);
                try appendOwnedTextBlock(allocator, blocks, .{
                    .span = heading.span,
                    .text = prefixed.text,
                    .runs = prefixed.runs,
                    .style = headingStyle(heading.level),
                    .indent = context.indent,
                    .compact = true,
                });
                if (item.blocks.len > 1) {
                    try appendMarkdownBlocks(allocator, blocks, item.blocks[1..], context.indented().compacted());
                }
            },
            else => {
                var content = try buildPlainTextContent(allocator, marker, .{});
                errdefer content.deinit(allocator);
                try appendOwnedTextBlock(allocator, blocks, .{
                    .span = item.span,
                    .text = content.text,
                    .runs = content.runs,
                    .style = if (context.quote_depth > 0) .quote else .paragraph,
                    .indent = context.indent,
                    .compact = true,
                });
                try appendMarkdownBlocks(allocator, blocks, item.blocks, context.indented().compacted());
            },
        }
    }
}

fn appendOwnedTextBlock(
    allocator: Allocator,
    blocks: *std.ArrayListUnmanaged(BlockView),
    text_block: TextBlockView,
) Allocator.Error!void {
    var owned = text_block;
    errdefer owned.deinit(allocator);
    try blocks.append(allocator, .{ .text = owned });
}

fn buildTextContent(
    allocator: Allocator,
    inlines: []const zig_markdown.Inline,
) Allocator.Error!TextContent {
    var text_builder: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text_builder.deinit(allocator);

    var runs: std.ArrayListUnmanaged(InlineRunView) = .empty;
    errdefer runs.deinit(allocator);

    try appendInlineRuns(allocator, &text_builder, &runs, inlines, .{});
    return .{
        .text = try text_builder.toOwnedSlice(allocator),
        .runs = try runs.toOwnedSlice(allocator),
    };
}

/// Trim `prefix_len` leading bytes from a `TextContent`. The owned text is
/// reallocated to the smaller size and every text run's start/end is shifted
/// (clamping to 0) so layout reads the stripped slice consistently. Used by
/// the task-list path to remove the `[ ] ` marker once it's been replaced
/// with the checkbox glyph.
fn trimContentPrefix(allocator: Allocator, content: *TextContent, prefix_len: usize) Allocator.Error!void {
    if (prefix_len == 0 or prefix_len > content.text.len) return;
    const new_text = try allocator.dupe(u8, content.text[prefix_len..]);
    allocator.free(content.text);
    content.text = new_text;
    for (content.runs) |*run| {
        switch (run.*) {
            .text => |*text_run| {
                text_run.start = if (text_run.start > prefix_len) text_run.start - prefix_len else 0;
                text_run.end = if (text_run.end > prefix_len) text_run.end - prefix_len else 0;
            },
            else => {},
        }
    }
}

fn buildPlainTextContent(
    allocator: Allocator,
    text: []const u8,
    style: InlineStyle,
) Allocator.Error!TextContent {
    var builder: std.ArrayListUnmanaged(u8) = .empty;
    errdefer builder.deinit(allocator);

    var runs: std.ArrayListUnmanaged(InlineRunView) = .empty;
    errdefer runs.deinit(allocator);

    try appendStyledText(allocator, &builder, &runs, text, style, null);
    return .{
        .text = try builder.toOwnedSlice(allocator),
        .runs = try runs.toOwnedSlice(allocator),
    };
}

fn prefixTextContent(
    allocator: Allocator,
    prefix: []const u8,
    content: TextContent,
) Allocator.Error!TextContent {
    var text_builder: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text_builder.deinit(allocator);

    var runs: std.ArrayListUnmanaged(InlineRunView) = .empty;
    errdefer runs.deinit(allocator);

    try appendStyledText(allocator, &text_builder, &runs, prefix, .{}, null);
    const prefix_len = text_builder.items.len;
    try text_builder.appendSlice(allocator, content.text);

    for (content.runs) |run| {
        switch (run) {
            .text => |text_run| try runs.append(allocator, .{
                .text = .{
                    .start = prefix_len + text_run.start,
                    .end = prefix_len + text_run.end,
                    .style = text_run.style,
                    .href = text_run.href,
                },
            }),
            .line_break => |kind| try runs.append(allocator, .{ .line_break = kind }),
        }
    }

    return .{
        .text = try text_builder.toOwnedSlice(allocator),
        .runs = try runs.toOwnedSlice(allocator),
    };
}

fn appendInlineRuns(
    allocator: Allocator,
    text_builder: *std.ArrayListUnmanaged(u8),
    runs: *std.ArrayListUnmanaged(InlineRunView),
    inlines: []const zig_markdown.Inline,
    style: InlineStyle,
) Allocator.Error!void {
    try appendInlineRunsWithHref(allocator, text_builder, runs, inlines, style, null);
}

fn appendInlineRunsWithHref(
    allocator: Allocator,
    text_builder: *std.ArrayListUnmanaged(u8),
    runs: *std.ArrayListUnmanaged(InlineRunView),
    inlines: []const zig_markdown.Inline,
    style: InlineStyle,
    href: ?[]const u8,
) Allocator.Error!void {
    for (inlines) |item| {
        switch (item) {
            .text => |text| {
                if (href == null and std.mem.indexOf(u8, text.text, "@[") != null) {
                    try appendTextWithMentions(allocator, text_builder, runs, text.text, style);
                } else {
                    try appendStyledText(allocator, text_builder, runs, text.text, style, href);
                }
            },
            .emphasis => |container| try appendInlineRunsWithHref(
                allocator,
                text_builder,
                runs,
                container.children,
                mergeInlineStyle(style, .{ .emphasis = true }),
                href,
            ),
            .strong => |container| try appendInlineRunsWithHref(
                allocator,
                text_builder,
                runs,
                container.children,
                mergeInlineStyle(style, .{ .strong = true }),
                href,
            ),
            .strikethrough => |container| try appendInlineRunsWithHref(
                allocator,
                text_builder,
                runs,
                container.children,
                mergeInlineStyle(style, .{ .strike = true }),
                href,
            ),
            .code => |code| {
                // Agents cite files as `/abs/path.ext` code spans; those open
                // like a markdown file link (see `inlineCodeFileHref`).
                const file_href = if (href == null) inlineCodeFileHref(code.text) else null;
                try appendStyledText(
                    allocator,
                    text_builder,
                    runs,
                    code.text,
                    mergeInlineStyle(style, .{ .code = true, .link = file_href != null }),
                    href orelse file_href,
                );
            },
            .link => |link| {
                const link_style = mergeInlineStyle(style, .{ .link = true });
                if (mentions.parseHref(link.destination) != null) {
                    if (runs.items.len > 0) {
                        switch (runs.items[runs.items.len - 1]) {
                            .text => |*last| {
                                if (last.end == text_builder.items.len and last.end > last.start and text_builder.items[last.end - 1] == '@') {
                                    text_builder.items.len -= 1;
                                    last.end -= 1;
                                    if (last.start == last.end) _ = runs.pop();
                                }
                            },
                            else => {},
                        }
                    }
                    if (try mentions.parseHrefAlloc(allocator, link.destination, link.label)) |ref| {
                        defer {
                            allocator.free(ref.title);
                            if (ref.companion_id) |cid| allocator.free(cid);
                            allocator.free(ref.workspace_id);
                            allocator.free(ref.thread_id);
                            if (ref.host) |h| allocator.free(h);
                        }
                        const mention_text = try std.fmt.allocPrint(allocator, "@{s}", .{ref.title});
                        defer allocator.free(mention_text);
                        try appendStyledText(allocator, text_builder, runs, mention_text, link_style, link.destination);
                    } else {
                        try appendStyledText(allocator, text_builder, runs, "@", link_style, link.destination);
                        if (link.children.len > 0) {
                            try appendInlineRunsWithHref(allocator, text_builder, runs, link.children, link_style, link.destination);
                        } else {
                            try appendStyledText(allocator, text_builder, runs, link.label, link_style, link.destination);
                        }
                    }
                } else if (link.children.len > 0) {
                    try appendInlineRunsWithHref(allocator, text_builder, runs, link.children, link_style, link.destination);
                } else {
                    try appendStyledText(allocator, text_builder, runs, link.label, link_style, link.destination);
                }
            },
            .line_break => |kind| try runs.append(allocator, .{ .line_break = kind }),
        }
    }
}

fn appendTextWithMentions(
    allocator: Allocator,
    text_builder: *std.ArrayListUnmanaged(u8),
    runs: *std.ArrayListUnmanaged(InlineRunView),
    text: []const u8,
    style: InlineStyle,
) Allocator.Error!void {
    const parsed = try mentions.parseMentions(allocator, text);
    defer {
        for (parsed) |m| {
            allocator.free(m.ref.title);
            if (m.ref.companion_id) |cid| allocator.free(cid);
            allocator.free(m.ref.workspace_id);
            allocator.free(m.ref.thread_id);
            if (m.ref.host) |h| allocator.free(h);
        }
        allocator.free(parsed);
    }
    if (parsed.len == 0) {
        try appendStyledText(allocator, text_builder, runs, text, style, null);
        return;
    }
    const link_style = mergeInlineStyle(style, .{ .link = true });
    var cursor: usize = 0;
    for (parsed) |m| {
        const start: usize = @intCast(m.start);
        const end: usize = @intCast(m.end);
        if (start > cursor) {
            try appendStyledText(allocator, text_builder, runs, text[cursor..start], style, null);
        }
        const token = text[start..end];
        const dest_href: ?[]const u8 = blk: {
            const sep = std.mem.lastIndexOf(u8, token, "](") orelse break :blk null;
            if (token.len == 0 or token[token.len - 1] != ')') break :blk null;
            break :blk token[sep + 2 .. token.len - 1];
        };
        const display = try std.fmt.allocPrint(allocator, "@{s}", .{m.ref.title});
        defer allocator.free(display);
        try appendStyledText(allocator, text_builder, runs, display, link_style, dest_href);
        cursor = end;
    }
    if (cursor < text.len) {
        try appendStyledText(allocator, text_builder, runs, text[cursor..], style, null);
    }
}

/// Href for inline code that is exactly a file path (shared rule with mobile:
/// `file_citation.inlineCodePath`), or null for ordinary code. The href is a
/// subslice of `text` in the `path[:line]` form the transcript file opener
/// parses: a leading `./` and a range end (`:10-20` -> `:10`) are dropped.
/// Relative paths resolve against the current workspace when clicked.
fn inlineCodeFileHref(text: []const u8) ?[]const u8 {
    const found = file_citation.inlineCodePath(text) orelse return null;
    const start = @intFromPtr(found.path.ptr) - @intFromPtr(text.ptr);
    const rest = text[start..];
    if (found.end_line == null) return rest;
    return rest[0 .. std.mem.lastIndexOfScalar(u8, rest, '-') orelse rest.len];
}

fn appendStyledText(
    allocator: Allocator,
    text_builder: *std.ArrayListUnmanaged(u8),
    runs: *std.ArrayListUnmanaged(InlineRunView),
    text: []const u8,
    style: InlineStyle,
    href: ?[]const u8,
) Allocator.Error!void {
    if (text.len == 0) return;

    const start = text_builder.items.len;
    try text_builder.appendSlice(allocator, text);
    const end = text_builder.items.len;

    if (runs.items.len > 0) {
        switch (runs.items[runs.items.len - 1]) {
            .text => |*last| {
                if (std.meta.eql(last.style, style) and optionalBytesEqual(last.href, href) and last.end == start) {
                    last.end = end;
                    return;
                }
            },
            else => {},
        }
    }

    try runs.append(allocator, .{
        .text = .{
            .start = start,
            .end = end,
            .style = style,
            .href = href,
        },
    });
}

fn optionalBytesEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |av| {
        const bv = b orelse return false;
        return std.mem.eql(u8, av, bv);
    }
    return b == null;
}

fn mergeInlineStyle(base: InlineStyle, extra: InlineStyle) InlineStyle {
    return .{
        .strong = base.strong or extra.strong,
        .emphasis = base.emphasis or extra.emphasis,
        .strike = base.strike or extra.strike,
        .code = base.code or extra.code,
        .link = base.link or extra.link,
    };
}

fn buildFencedCodeView(
    allocator: Allocator,
    block: zig_markdown.FencedCodeBlock,
    context: FlattenContext,
) !FencedCodeView {
    const language = codeLanguageForTag(block.language);
    const lines = try collectCodeLineSlices(allocator, block.code);
    errdefer allocator.free(lines);

    var code_lines: std.ArrayListUnmanaged(CodeLineView) = .empty;
    errdefer deinitCodeLineViews(allocator, code_lines.items);

    for (lines) |line| {
        const tokens = try tokenizeCodeLine(allocator, language, line);
        try code_lines.append(allocator, .{
            .text = line,
            .tokens = tokens,
        });
    }

    allocator.free(lines);
    return .{
        .span = block.span,
        .info = block.info,
        .language = language,
        .lines = try code_lines.toOwnedSlice(allocator),
        .indent = context.indent,
        .compact = context.compact,
    };
}

fn headingStyle(level: u8) TextStyle {
    return switch (level) {
        1 => .heading_1,
        2 => .heading_2,
        3 => .heading_3,
        4 => .heading_4,
        5 => .heading_5,
        else => .heading_6,
    };
}

fn listItemMarker(
    allocator: Allocator,
    kind: zig_markdown.ListKind,
    number: usize,
) Allocator.Error![]const u8 {
    return switch (kind) {
        // U+2022 bullet (`•`) reads as a real list mark instead of a literal
        // hyphen. The trailing space gives breathing room before the item text;
        // hanging-indent for wrapped continuation lines is handled separately
        // via the `indent` field on the flattened TextBlockView.
        .unordered => allocator.dupe(u8, "•  "),
        .ordered => std.fmt.allocPrint(allocator, "{d}. ", .{number}),
    };
}

fn deinitBlockViews(allocator: Allocator, blocks: []BlockView) void {
    for (blocks) |block| {
        switch (block) {
            .text => |text| {
                var owned = text;
                owned.deinit(allocator);
            },
            .fenced_code => |code| {
                var code_copy = code;
                code_copy.deinit(allocator);
            },
            .table => |table| {
                var owned = table;
                owned.deinit(allocator);
            },
            else => {},
        }
    }
}

fn deinitCodeLineViews(allocator: Allocator, lines: []CodeLineView) void {
    for (lines) |line| {
        if (line.tokens.len > 0) allocator.free(line.tokens);
    }
    allocator.free(lines);
}

fn collectCodeLineSlices(allocator: Allocator, code: []const u8) ![]const []const u8 {
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer lines.deinit(allocator);

    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, code, start, '\n')) |newline| {
        try lines.append(allocator, code[start..newline]);
        start = newline + 1;
    }

    if (start < code.len) {
        try lines.append(allocator, code[start..]);
    } else if (lines.items.len == 0) {
        try lines.append(allocator, "");
    }

    return try lines.toOwnedSlice(allocator);
}

fn tokenizeCodeLine(allocator: Allocator, language: zig_dif.Language, line: []const u8) ![]const zig_dif.Token {
    if (line.len == 0) return &[_]zig_dif.Token{};
    // zig_dif.syntax.tokenizeLine handles zig / ts / tsx / js / jsx / json /
    // markdown via tree-sitter (when configured) and falls back to a
    // heuristic tokenizer. Plain code falls through unchanged.
    return zig_dif.syntax.tokenizeLine(allocator, language, line);
}

fn codeLanguageForTag(language: ?[]const u8) zig_dif.Language {
    const tag = language orelse return .plain;
    if (std.ascii.eqlIgnoreCase(tag, "zig")) return .zig;
    if (std.ascii.eqlIgnoreCase(tag, "js") or std.ascii.eqlIgnoreCase(tag, "javascript")) return .javascript;
    if (std.ascii.eqlIgnoreCase(tag, "jsx")) return .jsx;
    if (std.ascii.eqlIgnoreCase(tag, "ts") or std.ascii.eqlIgnoreCase(tag, "typescript")) return .typescript;
    if (std.ascii.eqlIgnoreCase(tag, "tsx")) return .tsx;
    if (std.ascii.eqlIgnoreCase(tag, "json")) return .json;
    if (std.ascii.eqlIgnoreCase(tag, "md") or std.ascii.eqlIgnoreCase(tag, "markdown")) return .markdown;
    return .plain;
}

fn renderPaletteBlankBlock(context: *PaletteRenderContext, options: RenderOptions) void {
    advancePaletteCursor(context, blankBlockHeight(options));
}

fn renderPaletteTextBlock(context: *PaletteRenderContext, block: TextBlockView, available_width: f32, options: RenderOptions) void {
    const frame = textBlockFrame(block, available_width, options);
    if (block.style == .quote) {
        const measured = measureTextBlockHeight(block, available_width, options);
        queueQuoteChrome(context, block, available_width, measured);
        _ = renderPaletteTextBlockLayout(context, frame.origin(context), block, frame.width, options, &.{});
        advancePaletteCursor(context, measured);
        return;
    }

    const height = renderPaletteTextBlockLayout(context, frame.origin(context), block, frame.width, options, &.{});

    advancePaletteCursor(context, height);
}

/// Where a text block's lines sit inside its slot. The static renderer, the
/// selection-aware renderer and transcript hit testing all lay lines out in
/// this frame, so starting a selection never moves or rewraps text
/// (blockquotes inset their lines inside the accent-bar chrome).
const TextBlockFrame = struct {
    offset_x: f32,
    offset_y: f32,
    width: f32,
    /// Height the block occupies beyond its laid-out lines.
    extra_height: f32,

    fn origin(self: TextBlockFrame, context: *const PaletteRenderContext) [2]f32 {
        return .{ context.cursor.x + self.offset_x, context.cursor.y + self.offset_y };
    }
};

fn textBlockFrame(block: TextBlockView, available_width: f32, options: RenderOptions) TextBlockFrame {
    const indent = indentWidth(block.indent);
    const width = @max(available_width - indent, 1.0);
    if (block.style != .quote) return .{ .offset_x = indent, .offset_y = 0.0, .width = width, .extra_height = 0.0 };
    const left_pad = quoteChromeLeftPad(options);
    const v_pad = quoteChromeVerticalPad(options);
    return .{
        .offset_x = indent + left_pad,
        .offset_y = v_pad * 0.5,
        .width = @max(width - left_pad - quoteChromeRightPad(options), 1.0),
        .extra_height = v_pad,
    };
}

/// Blockquote chrome: left accent bar + slight bg tint, queued before the
/// block's text so it draws behind it.
fn queueQuoteChrome(context: *PaletteRenderContext, block: TextBlockView, available_width: f32, height: f32) void {
    const indent = indentWidth(block.indent);
    const x = context.cursor.x + indent;
    const y = context.cursor.y;
    const width = @max(available_width - indent, 1.0);
    const bar_width: f32 = @max(theme.scaledUi(MarkdownMetrics.quote_bar_thickness), MarkdownMetrics.quote_bar_thickness_min);
    queuePaletteRect(context, .{ .x = x, .y = y, .w = width, .h = height }, paletteColor(theme.md.quote_bg));
    queuePaletteRect(context, .{ .x = x, .y = y, .w = bar_width, .h = height }, paletteColor(theme.md.quote_accent));
}

fn renderPaletteFencedCodeBlock(context: *PaletteRenderContext, block: FencedCodeView, available_width: f32, options: RenderOptions) void {
    const indent = indentWidth(block.indent);
    const start = .{ context.cursor.x + indent, context.cursor.y };
    const width = @max(available_width - indent, minimumCodeBlockWidth(options));
    const line_height = codeLineHeight(options);
    const pad_x = codeBlockPaddingX(options);
    const pad_y = codeBlockPaddingY(options);
    const text_width = @max(width - pad_x * 2.0, 1.0);
    const char_width = codeCharWidth(options);
    const height = codeBlockHeight(block, line_height, pad_y, text_width, char_width);
    const rect: palette.Rect = .{ .x = start[0], .y = start[1], .w = width, .h = height };
    queuePaletteRoundedShell(
        context,
        rect,
        paletteColor(options.code_background orelse theme.md.code_bg),
        paletteColor(theme.md.code_border),
        codeBlockRounding(options),
    );
    queueCodeCopyButton(context, block, rect, options);

    if (visibleClipRect(context.clip, rect)) |code_clip| {
        var y = start[1] + pad_y;
        for (block.lines) |line| {
            const rows = renderPaletteCodeLine(context, line, .{
                .x = start[0] + pad_x,
                .y = y,
                .max_x = start[0] + width - pad_x,
            }, options, code_clip);
            y += line_height * @as(f32, @floatFromInt(rows));
        }
    }

    advancePaletteCursor(context, height);
}

fn renderPaletteThematicBreakBlock(context: *PaletteRenderContext, rule: ThematicBreakView, available_width: f32, options: RenderOptions) void {
    const indent = indentWidth(rule.indent);
    const start = .{ context.cursor.x + indent, context.cursor.y };
    const width = @max(available_width - indent, 24.0);
    const height = thematicBreakHeight(options);
    const y = start[1] + height * 0.5;
    queuePaletteRect(context, .{ .x = start[0], .y = y, .w = width, .h = 1.0 }, paletteColor(theme.md.rule));
    advancePaletteCursor(context, height);
}

/// Single-line row height (used as the floor; rows with wrapped cells grow
/// from this baseline by adding extra `line_height`s).
fn tableRowHeight(options: RenderOptions) f32 {
    return defaultLineHeight(options) + tableCellPaddingY(options) * 2.0;
}

/// Row height for a row whose tallest cell wraps to `lines` rows of text.
fn tableRowHeightForLines(options: RenderOptions, lines: usize) f32 {
    const line_h = defaultLineHeight(options);
    const visible_lines: f32 = @floatFromInt(@max(lines, 1));
    return line_h * visible_lines + tableCellPaddingY(options) * 2.0;
}

fn tableCellPaddingX(options: RenderOptions) f32 {
    return @max(defaultLineHeight(options) * MarkdownMetrics.table_cell_pad_x_ratio, MarkdownMetrics.table_cell_pad_x_min);
}

fn tableCellPaddingY(options: RenderOptions) f32 {
    return @max(defaultLineHeight(options) * MarkdownMetrics.table_cell_pad_y_ratio, MarkdownMetrics.table_cell_pad_y_min);
}

/// Byte range into the original cell text for a single wrapped line. Stored
/// instead of owned slices so a row layout never duplicates source bytes.
const CellLineRange = struct { start: usize, end: usize };

/// Greedy word wrap: walks word boundaries in `text`, packing words into the
/// current line until adding the next would exceed `max_w`. A single word
/// wider than `max_w` is force-included on its own line (still clipped at
/// render time by the cell scissor). Whitespace runs collapse to a single
/// soft break between words. Returns owned slice of byte ranges — caller
/// frees with `allocator.free`.
fn wrapCellLines(
    allocator: Allocator,
    text: []const u8,
    role: palette.FontRole,
    font_size: f32,
    max_w: f32,
) ![]CellLineRange {
    var lines: std.ArrayListUnmanaged(CellLineRange) = .empty;
    errdefer lines.deinit(allocator);

    if (text.len == 0) {
        try lines.append(allocator, .{ .start = 0, .end = 0 });
        return lines.toOwnedSlice(allocator);
    }

    var line_start: usize = 0;
    var line_end: usize = 0;
    var i: usize = 0;

    while (i < text.len) {
        if (line_start == line_end) {
            while (i < text.len and isCellWrapSpace(text[i])) : (i += 1) {}
            line_start = i;
            line_end = i;
            if (i >= text.len) break;
        }

        const word_start = i;
        while (i < text.len and !isCellWrapSpace(text[i])) : (i += 1) {}
        const word_end = i;

        const candidate_w = text_measure.textWidth(role, font_size, text[line_start..word_end]);
        if (candidate_w <= max_w or line_start == word_start) {
            line_end = word_end;
        } else {
            try lines.append(allocator, .{ .start = line_start, .end = line_end });
            line_start = word_start;
            line_end = word_end;
        }

        while (i < text.len and isCellWrapSpace(text[i])) : (i += 1) {}
    }

    if (line_end > line_start or lines.items.len == 0) {
        try lines.append(allocator, .{ .start = line_start, .end = line_end });
    }
    return lines.toOwnedSlice(allocator);
}

/// Allocation-free counterpart to `wrapCellLines` — same wrap rules, returns
/// just the line count. Used from measure paths that don't have an allocator
/// (`measureBodyHeight`, hit-test) so row heights match the renderer.
fn wrapCellLineCount(
    text: []const u8,
    role: palette.FontRole,
    font_size: f32,
    max_w: f32,
) usize {
    if (text.len == 0) return 1;
    var lines: usize = 0;
    var line_start: usize = 0;
    var line_end: usize = 0;
    var i: usize = 0;

    while (i < text.len) {
        if (line_start == line_end) {
            while (i < text.len and isCellWrapSpace(text[i])) : (i += 1) {}
            line_start = i;
            line_end = i;
            if (i >= text.len) break;
        }

        const word_start = i;
        while (i < text.len and !isCellWrapSpace(text[i])) : (i += 1) {}
        const word_end = i;

        const candidate_w = text_measure.textWidth(role, font_size, text[line_start..word_end]);
        if (candidate_w <= max_w or line_start == word_start) {
            line_end = word_end;
        } else {
            lines += 1;
            line_start = word_start;
            line_end = word_end;
        }

        while (i < text.len and isCellWrapSpace(text[i])) : (i += 1) {}
    }

    if (line_end > line_start or lines == 0) lines += 1;
    return @max(lines, 1);
}

fn isCellWrapSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Number of wrapped lines for a single row given the final column widths.
fn tableRowLineCount(
    row: TableRowView,
    column_widths: []const f32,
    pad_x: f32,
    role: palette.FontRole,
    font_size: f32,
) usize {
    var max_lines: usize = 1;
    for (row.cells, 0..) |cell, col| {
        if (col >= column_widths.len) break;
        const content_w = @max(column_widths[col] - pad_x * 2.0, 1.0);
        const lines = wrapCellLineCount(cell.text, role, font_size, content_w);
        if (lines > max_lines) max_lines = lines;
    }
    return max_lines;
}

/// Returns which row (0 = header, 1..N = body) contains `y_in_table` measured
/// from the table's top edge, or null if the table is degenerately wide.
fn tableRowOffsetForY(
    table: TableView,
    available_width: f32,
    options: RenderOptions,
    y_in_table: f32,
) ?usize {
    var widths_buf: [16]f32 = undefined;
    const column_count = table.header.cells.len;
    if (column_count == 0 or column_count > widths_buf.len) return null;
    const widths = widths_buf[0..column_count];
    computeTableColumnWidths(widths, table, options, available_width);

    const pad_x = tableCellPaddingX(options);
    const base_size = options.base_font_size;

    var y_offset: f32 = 0.0;
    const header_h = tableRowHeightForLines(options, tableRowLineCount(table.header, widths, pad_x, .prose_bold, base_size));
    if (y_in_table < y_offset + header_h) return 0;
    y_offset += header_h;
    for (table.rows, 0..) |row, idx| {
        const row_h = tableRowHeightForLines(options, tableRowLineCount(row, widths, pad_x, .prose, base_size));
        if (y_in_table < y_offset + row_h) return idx + 1;
        y_offset += row_h;
    }
    return table.rows.len; // past the last row → clamp to last
}

fn measureTableHeight(table: TableView, available_width: f32, options: RenderOptions) f32 {
    // Compute the same column widths the renderer will end up with, then walk
    // each row counting wrapped lines so heights match exactly. Up to 16
    // columns get a stack buffer; wider tables (rare in chat) fall back to a
    // single-line height to avoid heap-allocating in this path.
    var widths_buf: [16]f32 = undefined;
    const column_count = table.header.cells.len;
    if (column_count == 0 or column_count > widths_buf.len) {
        const rows: f32 = 1.0 + @as(f32, @floatFromInt(table.rows.len));
        return tableRowHeight(options) * rows;
    }
    const widths = widths_buf[0..column_count];
    computeTableColumnWidths(widths, table, options, available_width);

    const pad_x = tableCellPaddingX(options);

    var total: f32 = tableRowHeightForLines(options, tableRowLineCount(table.header, widths, pad_x, .prose_bold, options.base_font_size));
    for (table.rows) |row| {
        total += tableRowHeightForLines(options, tableRowLineCount(row, widths, pad_x, .prose, options.base_font_size));
    }
    return total;
}

/// Final per-column allocation in palette px. Already includes cell padding,
/// already capped so no single column hogs the bubble, and already laid out
/// to sum exactly to `available_width` so borders line up cleanly.
const TableColumnMetrics = struct {
    widths: []f32,
};

fn buildTableColumnMetrics(
    allocator: Allocator,
    table: TableView,
    options: RenderOptions,
    available_width: f32,
) !TableColumnMetrics {
    const column_count = table.header.cells.len;
    const widths = try allocator.alloc(f32, column_count);
    computeTableColumnWidths(widths, table, options, available_width);
    return .{ .widths = widths };
}

/// Fills `widths` (already sized to header column count) with final per-column
/// allocations: natural cell width plus padding, capped per-column at ~55% of
/// the body, then scaled so the row sums exactly to `available_width`. Shared
/// between the renderer's heap-allocated metrics and `measureTableHeight`'s
/// stack-buffer variant so layout and measurement agree on column widths.
fn computeTableColumnWidths(
    widths: []f32,
    table: TableView,
    options: RenderOptions,
    available_width: f32,
) void {
    @memset(widths, 0.0);
    const column_count = widths.len;
    if (column_count == 0) return;

    const base_size = options.base_font_size;
    const pad_x = tableCellPaddingX(options);

    for (table.header.cells, 0..) |cell, col| {
        if (col >= column_count) break;
        const w = text_measure.textWidth(.prose_bold, base_size, cell.text);
        if (w > widths[col]) widths[col] = w;
    }
    for (table.rows) |row| {
        for (row.cells, 0..) |cell, col| {
            if (col >= column_count) break;
            const w = text_measure.textWidth(.prose, base_size, cell.text);
            if (w > widths[col]) widths[col] = w;
        }
    }
    for (widths) |*w| w.* += pad_x * 2.0;

    const max_single = @max(available_width * 0.55, defaultLineHeight(options) * 6.0);
    var natural_total: f32 = 0.0;
    for (widths) |*w| {
        if (w.* > max_single) w.* = max_single;
        natural_total += w.*;
    }

    if (natural_total > 0.0) {
        const ratio = available_width / natural_total;
        for (widths) |*w| w.* *= ratio;
    } else {
        const equal: f32 = available_width / @as(f32, @floatFromInt(column_count));
        for (widths) |*w| w.* = equal;
    }
}

fn renderPaletteTableBlock(
    context: *PaletteRenderContext,
    table: TableView,
    available_width: f32,
    options: RenderOptions,
) void {
    if (table.header.cells.len == 0) return;

    const indent = indentWidth(table.indent);
    const start = .{ context.cursor.x + indent, context.cursor.y };
    const width = @max(available_width - indent, 1.0);

    const metrics = buildTableColumnMetrics(context.allocator, table, options, width) catch return;
    defer context.allocator.free(metrics.widths);

    const pad_x = tableCellPaddingX(options);
    const pad_y = tableCellPaddingY(options);
    const border_color = paletteColor(theme.md.table_border);
    const header_bg = paletteColor(theme.md.table_header_bg);

    // Precompute per-row line counts (= max wrapped lines across the row's
    // cells) so we know each row's height before we start drawing.
    const total_rows = 1 + table.rows.len;
    var row_heights = context.allocator.alloc(f32, total_rows) catch return;
    defer context.allocator.free(row_heights);

    const base_size = options.base_font_size;
    row_heights[0] = tableRowHeightForLines(options, tableRowLineCount(table.header, metrics.widths, pad_x, .prose_bold, base_size));
    for (table.rows, 0..) |row, idx| {
        row_heights[idx + 1] = tableRowHeightForLines(options, tableRowLineCount(row, metrics.widths, pad_x, .prose, base_size));
    }

    // Header background tint spans the full header row height.
    queuePaletteRect(context, .{ .x = start[0], .y = start[1], .w = width, .h = row_heights[0] }, header_bg);

    // Draw rows first, borders on top so they read clearly.
    var y_cursor: f32 = start[1];
    drawTableRow(context, table.header, metrics.widths, table.alignments, start[0], y_cursor, pad_x, pad_y, row_heights[0], options, true);
    y_cursor += row_heights[0];
    for (table.rows, 0..) |row, idx| {
        drawTableRow(context, row, metrics.widths, table.alignments, start[0], y_cursor, pad_x, pad_y, row_heights[idx + 1], options, false);
        y_cursor += row_heights[idx + 1];
    }

    var total_h: f32 = 0.0;
    for (row_heights) |h| total_h += h;

    // Horizontal rules between rows + outer top/bottom.
    queuePaletteRect(context, .{ .x = start[0], .y = start[1], .w = width, .h = 1.0 }, border_color);
    queuePaletteRect(context, .{ .x = start[0], .y = start[1] + total_h - 1.0, .w = width, .h = 1.0 }, border_color);
    var rule_y: f32 = start[1];
    for (row_heights[0 .. row_heights.len - 1]) |h| {
        rule_y += h;
        queuePaletteRect(context, .{ .x = start[0], .y = rule_y, .w = width, .h = 1.0 }, border_color);
    }

    // Vertical rules between columns + outer left/right.
    var x_cursor: f32 = start[0];
    queuePaletteRect(context, .{ .x = x_cursor, .y = start[1], .w = 1.0, .h = total_h }, border_color);
    for (metrics.widths) |w| {
        x_cursor += w;
        queuePaletteRect(context, .{ .x = x_cursor, .y = start[1], .w = 1.0, .h = total_h }, border_color);
    }

    advancePaletteCursor(context, total_h);
}

fn drawTableRow(
    context: *PaletteRenderContext,
    row: TableRowView,
    column_widths: []f32,
    alignments: []zig_markdown.TableAlignment,
    x0: f32,
    y0: f32,
    pad_x: f32,
    pad_y: f32,
    row_h: f32,
    options: RenderOptions,
    is_header: bool,
) void {
    const font_size = options.base_font_size;
    const role: palette.FontRole = if (is_header) .prose_bold else .prose;
    const color = paletteColor(if (is_header) theme.md.text_h2 else theme.md.text_body);
    const line_height = defaultLineHeight(options);

    var x_cursor: f32 = x0;
    for (row.cells, 0..) |cell, col| {
        if (col >= column_widths.len) break;
        const cell_w = column_widths[col];
        const content_w = @max(cell_w - pad_x * 2.0, 1.0);

        const lines = wrapCellLines(context.allocator, cell.text, role, font_size, content_w) catch {
            x_cursor += cell_w;
            continue;
        };
        defer context.allocator.free(lines);

        const cell_rect: palette.Rect = .{
            .x = x_cursor,
            .y = y0,
            .w = cell_w,
            .h = row_h,
        };
        const cell_clip = intersectClipRect(context.clip, cell_rect);

        const alignment: zig_markdown.TableAlignment = if (col < alignments.len) alignments[col] else .default;

        var line_y = y0 + pad_y;
        for (lines) |range| {
            const line_text = cell.text[range.start..range.end];
            const text_w = text_measure.textWidth(role, font_size, line_text);
            const align_offset: f32 = switch (alignment) {
                .center => @max((content_w - text_w) * 0.5, 0.0),
                .right => @max(content_w - text_w, 0.0),
                else => 0.0,
            };
            queuePaletteRoleText(context, .{
                .x = x_cursor + pad_x + align_offset,
                .y = line_y,
                .w = content_w,
                .h = line_height,
            }, line_text, color, font_size, role, cell_clip);
            line_y += line_height;
        }

        x_cursor += cell_w;
    }
}

/// Intersect an existing clip with a sub-rect so nested clips don't paint
/// outside their parent.
fn intersectClipRect(parent: ?palette.Rect, child: palette.Rect) ?palette.Rect {
    const p = parent orelse return child;
    const x = @max(p.x, child.x);
    const y = @max(p.y, child.y);
    const right = @min(p.x + p.w, child.x + child.w);
    const bottom = @min(p.y + p.h, child.y + child.h);
    return .{
        .x = x,
        .y = y,
        .w = @max(right - x, 0.0),
        .h = @max(bottom - y, 0.0),
    };
}

const TextBlockLayoutState = struct {
    base_line_height: f32,
    x: f32,
    y: f32,
    line_height: f32,
    line_start: bool,

    fn init(base_line_height: f32) TextBlockLayoutState {
        return .{
            .base_line_height = base_line_height,
            .x = 0.0,
            .y = 0.0,
            .line_height = base_line_height,
            .line_start = true,
        };
    }

    fn advanceLine(self: *TextBlockLayoutState) void {
        self.y += self.line_height;
        self.x = 0.0;
        self.line_height = self.base_line_height;
        self.line_start = true;
    }

    fn totalHeight(self: TextBlockLayoutState) f32 {
        return self.y + self.line_height;
    }
};

const TextBlockLayoutStep = struct {
    text: []const u8,
    block_style: TextStyle,
    inline_style: InlineStyle,
    href: ?[]const u8 = null,
    font_spec: FontSpec,
    x: f32,
    y: f32,
    width: f32,
    line_height: f32,
};

/// Single-space advance for a role/size, isolated via an interior measurement
/// (`"x x"` minus `"xx"`). `TTF_GetStringSize` trims trailing whitespace, so a
/// space can't be measured directly at the end of a string — measuring it
/// *between* glyphs recovers the real advance on the same scale as every other
/// measured glyph.
fn spaceAdvanceForRole(role: palette.FontRole, font_size: f32) f32 {
    const with_space = text_measure.textWidth(role, font_size, "x x");
    const without = text_measure.textWidth(role, font_size, "xx");
    return @max(with_space - without, 0.0);
}

/// Advance width of an all-whitespace slice, derived from the real space
/// advance. Tabs count as four spaces, matching the rest of the layout.
fn whitespaceAdvanceForRole(role: palette.FontRole, font_size: f32, ws: []const u8) f32 {
    if (ws.len == 0) return 0.0;
    const unit = spaceAdvanceForRole(role, font_size);
    var w: f32 = 0.0;
    for (ws) |c| w += if (c == '\t') unit * 4.0 else unit;
    return w;
}

/// Advance width of a layout segment `slice[start..end]` that may carry leading
/// or trailing whitespace at a style/line boundary. The trimmed core (words and
/// the interior spaces between them) is measured by TTF in one call so it
/// matches the rendered glyph run exactly; only the boundary whitespace — which
/// TTF would trim — falls back to the derived space advance.
fn segmentAdvance(role: palette.FontRole, font_size: f32, slice: []const u8, start: usize, end: usize) f32 {
    var a = start;
    while (a < end and isInlineWhitespace(slice[a])) : (a += 1) {}
    var b = end;
    while (b > a and isInlineWhitespace(slice[b - 1])) : (b -= 1) {}
    var w = whitespaceAdvanceForRole(role, font_size, slice[start..a]);
    if (b > a) w += text_measure.textWidth(role, font_size, slice[a..b]);
    w += whitespaceAdvanceForRole(role, font_size, slice[b..end]);
    return w;
}

fn walkTextBlockLayout(
    block: TextBlockView,
    available_width: f32,
    options: RenderOptions,
    context: anytype,
    comptime on_step: fn (@TypeOf(context), TextBlockLayoutStep) void,
) f32 {
    const width = @max(available_width, 1.0);
    const block_font = textBlockFontSpecWithOptions(block.style, options);
    var state = TextBlockLayoutState.init(lineHeightForSpec(block_font, options));

    for (block.runs) |run| {
        switch (run) {
            .line_break => state.advanceLine(),
            .text => |text_run| {
                const spec = inlineFontSpec(block.style, text_run.style, options);
                const chunk_line_height = lineHeightForSpec(spec, options);
                const slice = block.text[text_run.start..text_run.end];
                const layout_font_size = fontSizeForSpecWithOptions(spec, options);
                const measure_role = markdownFontRole(block.style, text_run.style);

                // Emit one step per (style-run ∩ visual-line) instead of one
                // per whitespace-delimited word. Internal spaces ride inside
                // the contiguous slice so the renderer advances them with real
                // glyph metrics; only a segment's start position depends on our
                // measurement, so per-word rounding no longer compounds across
                // the line. We still split at wrap points (and, implicitly, at
                // style boundaries, since each run is its own slice).
                var i: usize = 0;
                var seg_active = false;
                var seg_start: usize = 0;
                var seg_end: usize = 0;
                var seg_x: f32 = 0.0;

                while (i < slice.len) {
                    const ws_start = i;
                    while (i < slice.len and isInlineWhitespace(slice[i])) : (i += 1) {}
                    const word_start = i;
                    while (i < slice.len and !isInlineWhitespace(slice[i])) : (i += 1) {}
                    const word_end = i;

                    if (word_start == word_end) {
                        // Run tail is whitespace only.
                        if (seg_active) {
                            // Keep trailing whitespace inside the current
                            // segment so the next run continues at the right x.
                            seg_end = slice.len;
                        } else if (!state.line_start and ws_start < slice.len) {
                            // A run that is purely whitespace, sitting mid-line
                            // between two styled spans (e.g. `*a* *b*`): emit it
                            // on its own so the spans keep their gap.
                            const ws = slice[ws_start..slice.len];
                            const ws_w = whitespaceAdvanceForRole(measure_role, layout_font_size, ws);
                            on_step(context, .{
                                .text = ws,
                                .block_style = block.style,
                                .inline_style = text_run.style,
                                .href = text_run.href,
                                .font_spec = spec,
                                .x = state.x,
                                .y = state.y,
                                .width = ws_w,
                                .line_height = chunk_line_height,
                            });
                            state.x += ws_w;
                            state.line_height = @max(state.line_height, chunk_line_height);
                        }
                        break;
                    }

                    if (!seg_active) {
                        // Begin a new segment with this word. Mid-line, wrap
                        // first if even the leading space + word overflows.
                        if (!state.line_start) {
                            const lead_w = segmentAdvance(measure_role, layout_font_size, slice, ws_start, word_end);
                            if (state.x + lead_w > width) {
                                state.line_height = @max(state.line_height, chunk_line_height);
                                state.advanceLine();
                            }
                        }
                        // Drop leading whitespace at the true start of a line;
                        // keep the inter-run space when continuing mid-line.
                        seg_start = if (state.line_start) word_start else ws_start;
                        seg_x = state.x;
                        seg_end = word_end;
                        seg_active = true;
                        continue;
                    }

                    // Try to extend the current segment to include this word.
                    const candidate_w = segmentAdvance(measure_role, layout_font_size, slice, seg_start, word_end);
                    if (seg_x + candidate_w <= width) {
                        seg_end = word_end;
                        continue;
                    }

                    // Overflow: flush the committed segment, then wrap. The
                    // whitespace at the break is consumed (not rendered).
                    const flush = slice[seg_start..seg_end];
                    const flush_w = segmentAdvance(measure_role, layout_font_size, slice, seg_start, seg_end);
                    on_step(context, .{
                        .text = flush,
                        .block_style = block.style,
                        .inline_style = text_run.style,
                        .href = text_run.href,
                        .font_spec = spec,
                        .x = seg_x,
                        .y = state.y,
                        .width = flush_w,
                        .line_height = chunk_line_height,
                    });
                    state.line_height = @max(state.line_height, chunk_line_height);
                    state.advanceLine();
                    seg_start = word_start;
                    seg_x = state.x;
                    seg_end = word_end;
                }

                if (seg_active) {
                    const seg = slice[seg_start..seg_end];
                    const seg_w = segmentAdvance(measure_role, layout_font_size, slice, seg_start, seg_end);
                    on_step(context, .{
                        .text = seg,
                        .block_style = block.style,
                        .inline_style = text_run.style,
                        .href = text_run.href,
                        .font_spec = spec,
                        .x = seg_x,
                        .y = state.y,
                        .width = seg_w,
                        .line_height = chunk_line_height,
                    });
                    state.x = seg_x + seg_w;
                    state.line_height = @max(state.line_height, chunk_line_height);
                    state.line_start = false;
                }
            },
        }
    }

    return state.totalHeight();
}

fn ignoreTextBlockLayoutStep(_: void, _: TextBlockLayoutStep) void {}

fn subsliceByteOffset(haystack: []const u8, needle: []const u8) usize {
    if (needle.len == 0) return 0;
    const hptr = @intFromPtr(haystack.ptr);
    const nptr = @intFromPtr(needle.ptr);
    std.debug.assert(nptr >= hptr and nptr + needle.len <= hptr + haystack.len);
    return nptr - hptr;
}

fn renderOptionsGlyphWidth(options: RenderOptions) f32 {
    return options.glyph_width orelse options.base_font_size * 0.55;
}

fn inlineBaselineYOffset(block_style: TextStyle, role: palette.FontRole, font_size: f32, options: RenderOptions) f32 {
    const reference_spec = textBlockFontSpecWithOptions(block_style, options);
    const reference_size = fontSizeForSpecWithOptions(reference_spec, options);
    const reference_role = markdownFontRole(block_style, .{});
    return text_measure.baselineOffset(reference_role, reference_size, role, font_size);
}

const MarkdownUnderlineSpec = struct {
    rect: palette.Rect,
    color: palette.Color,
};

fn renderPaletteTextBlockLayout(
    context: *PaletteRenderContext,
    start: [2]f32,
    block: TextBlockView,
    available_width: f32,
    options: RenderOptions,
    /// Selection highlights; queued above inline-code pills, below glyphs.
    selection_rects: []const palette.Rect,
) f32 {
    return renderPaletteTextBlockLayoutWithHighlights(context, start, block, available_width, options, selection_rects, &.{}, &.{});
}

fn renderPaletteTextBlockLayoutWithHighlights(
    context: *PaletteRenderContext,
    start: [2]f32,
    block: TextBlockView,
    available_width: f32,
    options: RenderOptions,
    /// Selection highlights; queued above find highlights and inline-code pills, below glyphs.
    selection_rects: []const palette.Rect,
    find_passive_rects: []const palette.Rect,
    find_active_rects: []const palette.Rect,
) f32 {
    var underlines: std.ArrayList(MarkdownUnderlineSpec) = .empty;
    defer underlines.deinit(context.allocator);
    var code_pills: std.ArrayList(palette.Rect) = .empty;
    defer code_pills.deinit(context.allocator);
    var text_runs: std.ArrayList(palette.TextRun) = .empty;
    defer text_runs.deinit(context.allocator);

    const RenderContext = struct {
        palette_context: *PaletteRenderContext,
        start: [2]f32,
        options: RenderOptions,
        block_text: []const u8,
        text_runs: *std.ArrayList(palette.TextRun),
        underlines: *std.ArrayList(MarkdownUnderlineSpec),
        code_pills: *std.ArrayList(palette.Rect),

        fn onStep(ctx: @This(), step: TextBlockLayoutStep) void {
            const px = ctx.start[0] + step.x;

            const draw_font_size = fontSizeForSpecWithOptions(step.font_spec, ctx.options);
            const role = markdownFontRole(step.block_style, step.inline_style);
            const py = ctx.start[1] + step.y + inlineBaselineYOffset(step.block_style, role, draw_font_size, ctx.options);

            const base_color = ctx.options.text_color orelse textBlockColor(step.block_style);
            const color = paletteColor(inlineTextColor(base_color, step.inline_style));
            const clip = ctx.palette_context.clip;
            const byte_start = subsliceByteOffset(ctx.block_text, step.text);
            const byte_end = byte_start + step.text.len;

            // Inline-code pill: collect a per-chunk rect; adjacent code chunks
            // (including whitespace inside the span) tile edge-to-edge and read
            // as one continuous pill behind the text.
            if (step.inline_style.code) {
                const pill_inset_y: f32 = @max(step.line_height * 0.08, 1.0);
                ctx.code_pills.append(ctx.palette_context.allocator, .{
                    .x = px,
                    .y = py + pill_inset_y,
                    .w = step.width,
                    .h = step.line_height - pill_inset_y * 2.0,
                }) catch {};
            }

            ctx.text_runs.append(ctx.palette_context.allocator, .{
                .text = step.text,
                .byte_start = byte_start,
                .byte_end = byte_end,
                .x = px,
                .y = py,
                .font_size = draw_font_size,
                .line_height = step.line_height,
                .color = color,
                .clip = clip,
                .font_role = role,
            }) catch return;

            if (step.inline_style.link or step.inline_style.emphasis) {
                const underline_color = if (step.inline_style.link)
                    paletteColor(theme.md.link)
                else
                    color;
                const underline_h: f32 = if (step.inline_style.link) 1.5 else 1.0;
                ctx.underlines.append(ctx.palette_context.allocator, .{
                    .rect = .{
                        .x = px,
                        .y = py + step.line_height - 2.0,
                        .w = step.width,
                        .h = underline_h,
                    },
                    .color = underline_color,
                }) catch return;
            }

            if (step.inline_style.strike) {
                // Horizontal rule through the x-height of the chunk. ~55% of
                // line height roughly hits the middle of lowercase glyphs.
                ctx.underlines.append(ctx.palette_context.allocator, .{
                    .rect = .{
                        .x = px,
                        .y = py + step.line_height * 0.55,
                        .w = step.width,
                        .h = @max(step.line_height * 0.06, 1.0),
                    },
                    .color = color,
                }) catch return;
            }
        }
    };

    const height = walkTextBlockLayout(block, available_width, options, RenderContext{
        .palette_context = context,
        .start = start,
        .options = options,
        .block_text = block.text,
        .text_runs = &text_runs,
        .underlines = &underlines,
        .code_pills = &code_pills,
    }, RenderContext.onStep);

    // Queue pill backgrounds before the text batch so they render behind the glyphs.
    if (code_pills.items.len > 0) {
        const pill_color = paletteColor(theme.md.inline_code_pill);
        const pill_radius = @max(theme.scaledUi(3.0), 2.0);
        for (code_pills.items) |rect| {
            queuePaletteRoundedRect(context, rect, pill_color, pill_radius);
        }
    }

    if (find_passive_rects.len > 0) {
        const passive_color = paletteColor(theme.withAlpha(theme.warning(), if (theme.isLightPalette()) 84 else 68));
        for (find_passive_rects) |rect| {
            queuePaletteRoundedRect(context, rect, passive_color, 2.0);
        }
    }

    if (find_active_rects.len > 0) {
        const active_color = paletteColor(theme.withAlpha(theme.warning(), if (theme.isLightPalette()) 185 else 170));
        for (find_active_rects) |rect| {
            queuePaletteRoundedRect(context, rect, active_color, 2.0);
        }
    }

    if (selection_rects.len > 0) {
        const selection_color = paletteColor(theme.md.selection_fill);
        for (selection_rects) |rect| {
            queuePaletteRoundedRect(context, rect, selection_color, 2.0);
        }
    }

    if (text_runs.items.len > 0) {
        // `block.text` is freed when the BodyView is deinit'd after this frame's layout
        // pass, while the overlay batch is drawn later — same as `queuePaletteText` we must
        // duplicate into `frame_text` so run slices stay valid until the batch is consumed.
        const stable_body = stablePaletteText(context, block.text) catch return height;
        for (text_runs.items) |*run| {
            run.text = stable_body[run.byte_start..run.byte_end];
        }

        const cmd_rect: palette.Rect = .{
            .x = start[0],
            .y = start[1],
            .w = available_width,
            .h = height,
        };
        context.batch.textRuns(
            context.allocator,
            cmd_rect,
            stable_body,
            text_runs.items,
            palette.Color.white,
            options.base_font_size,
            context.clip,
            defaultLineHeight(options),
            renderOptionsGlyphWidth(options),
        ) catch {};
    }

    for (underlines.items) |spec| {
        queuePaletteRect(context, spec.rect, spec.color);
    }

    return height;
}

fn measureTextBlockLayout(
    block: TextBlockView,
    available_width: f32,
    options: RenderOptions,
) f32 {
    return walkTextBlockLayout(block, available_width, options, {}, ignoreTextBlockLayoutStep);
}

const OrderedSelection = struct {
    start: SelectionPoint,
    end: SelectionPoint,
};

const SelectableLineChunk = struct {
    text: []const u8,
    block_style: TextStyle,
    inline_style: InlineStyle,
    font_spec: FontSpec,
    font_size: f32,
    font_role: palette.FontRole,
    x: f32,
    width: f32,
    line_height: f32,
    start_column: usize,
    end_column: usize,
};

const SelectableLine = struct {
    y: f32,
    height: f32,
    total_columns: usize,
    chunks: []SelectableLineChunk,
};

const SelectableCodeLineChunk = struct {
    text: []const u8,
    token_kind: zig_dif.TokenKind,
    font_spec: FontSpec,
    x: f32,
    // Vertical offset *within* the source line. Non-zero when the line
    // soft-wraps and this chunk sits on a continuation row. Selection +
    // hit-testing still treat each source line as a single logical line — the
    // column->x mapping isn't aware of wrap rows yet, so clicking on a
    // continuation row resolves an approximate column.
    y_offset: f32 = 0.0,
    width: f32,
    start_column: usize,
    end_column: usize,
};

const SelectableCodeLine = struct {
    text: []const u8,
    y: f32,
    height: f32,
    total_columns: usize,
    chunks: []SelectableCodeLineChunk,
};

fn orderSelection(selection: SelectionRange) OrderedSelection {
    if (selectionPointLessThan(selection.focus, selection.anchor)) {
        return .{
            .start = selection.focus,
            .end = selection.anchor,
        };
    }
    return .{
        .start = selection.anchor,
        .end = selection.focus,
    };
}

pub fn selectionPointLessThan(lhs: SelectionPoint, rhs: SelectionPoint) bool {
    return lhs.line_index < rhs.line_index or
        (lhs.line_index == rhs.line_index and lhs.column < rhs.column);
}

pub fn orderTranscriptMarkdownEndpoints(
    anchor_msg: usize,
    anchor_pt: SelectionPoint,
    focus_msg: usize,
    focus_pt: SelectionPoint,
) struct { start_msg: usize, start_pt: SelectionPoint, end_msg: usize, end_pt: SelectionPoint } {
    if (anchor_msg < focus_msg) {
        return .{ .start_msg = anchor_msg, .start_pt = anchor_pt, .end_msg = focus_msg, .end_pt = focus_pt };
    }
    if (focus_msg < anchor_msg) {
        return .{ .start_msg = focus_msg, .start_pt = focus_pt, .end_msg = anchor_msg, .end_pt = anchor_pt };
    }
    if (selectionPointLessThan(anchor_pt, focus_pt)) {
        return .{ .start_msg = anchor_msg, .start_pt = anchor_pt, .end_msg = focus_msg, .end_pt = focus_pt };
    }
    return .{ .start_msg = anchor_msg, .start_pt = focus_pt, .end_msg = focus_msg, .end_pt = anchor_pt };
}

pub fn lastSelectablePointInBody(
    allocator: Allocator,
    view: BodyView,
    available_width: f32,
    options: RenderOptions,
) Allocator.Error!SelectionPoint {
    const width = @max(available_width, 1.0);
    var global_line_index: usize = 0;
    var previous: ?BlockView = null;
    var last: SelectionPoint = .{ .line_index = 0, .column = 0 };

    for (view.blocks) |block| {
        if (previous) |prior| {
            if (prior.kind() != .blank and block.kind() != .blank) {
                last = .{ .line_index = global_line_index, .column = 0 };
                global_line_index += 1;
            }
        }

        switch (block) {
            .blank => {
                last = .{ .line_index = global_line_index, .column = 0 };
                global_line_index += 1;
            },
            .text => |text_block| {
                const lines = try buildSelectableTextLines(allocator, text_block, textBlockFrame(text_block, width, options).width, options);
                defer deinitSelectableLines(allocator, lines);
                for (lines) |line| {
                    last = .{ .line_index = global_line_index, .column = line.total_columns };
                    global_line_index += 1;
                }
            },
            .fenced_code => |code_block| {
                const lines = try buildSelectableCodeLines(allocator, code_block, options);
                defer deinitSelectableCodeLines(allocator, lines);
                for (lines) |line| {
                    last = .{ .line_index = global_line_index, .column = line.total_columns };
                    global_line_index += 1;
                }
            },
            .thematic_break => {},
            .table => |table_block| {
                // One logical line per row (header + body). End-column is 1
                // (the whole-row selection token) so "select to end of table"
                // includes the last row's full width.
                const row_count = 1 + table_block.rows.len;
                last = .{ .line_index = global_line_index + row_count - 1, .column = 1 };
                global_line_index += row_count;
            },
        }

        previous = block;
    }

    return last;
}

pub fn localMarkdownSelectionRangeForMessage(
    allocator: Allocator,
    anchor_msg: usize,
    anchor_pt: SelectionPoint,
    focus_msg: usize,
    focus_pt: SelectionPoint,
    message_index: usize,
    view: BodyView,
    available_width: f32,
    options: RenderOptions,
) Allocator.Error!?SelectionRange {
    const o = orderTranscriptMarkdownEndpoints(anchor_msg, anchor_pt, focus_msg, focus_pt);
    if (message_index < o.start_msg or message_index > o.end_msg) return null;
    if (o.start_msg == o.end_msg and message_index == o.start_msg) {
        return .{ .anchor = o.start_pt, .focus = o.end_pt };
    }
    if (message_index == o.start_msg) {
        const last = try lastSelectablePointInBody(allocator, view, available_width, options);
        return .{ .anchor = o.start_pt, .focus = last };
    }
    if (message_index == o.end_msg) {
        return .{ .anchor = .{ .line_index = 0, .column = 0 }, .focus = o.end_pt };
    }
    const last = try lastSelectablePointInBody(allocator, view, available_width, options);
    return .{ .anchor = .{ .line_index = 0, .column = 0 }, .focus = last };
}

/// Hit-tests markdown body layout in the same coordinate space as [`PaletteRenderContext.cursor`]
/// (origin at `body_rect` top-left). Returns null when the pointer is outside selectable lines.
pub fn hitTestSelectablePaletteBody(
    allocator: Allocator,
    view: BodyView,
    options: RenderOptions,
    body_rect: palette.Rect,
    available_width: f32,
    mouse_x: f32,
    mouse_y: f32,
) Allocator.Error!?SelectionPoint {
    const mouse = [2]f32{ mouse_x, mouse_y };
    const width = @max(available_width, 1.0);
    var context_cursor = body_rect;
    var global_line_index: usize = 0;
    var previous: ?BlockView = null;

    for (view.blocks) |block| {
        if (previous) |prior| {
            if (prior.kind() != .blank and block.kind() != .blank) {
                const gap_height = if (prior.isCompact() or block.isCompact()) compactBlockGap(options) else blockGap(options);
                const start = .{ context_cursor.x, context_cursor.y };
                const top = start[1];
                const bottom = top + gap_height;
                if (mouse[1] >= top and mouse[1] <= bottom and mouse[0] >= body_rect.x and mouse[0] <= body_rect.x + body_rect.w) {
                    return .{ .line_index = global_line_index, .column = 0 };
                }
                context_cursor.y += gap_height;
                context_cursor.h = @max(context_cursor.h, gap_height);
                global_line_index += 1;
            }
        }

        switch (block) {
            .blank => {
                const height = blankBlockHeight(options);
                const start = .{ context_cursor.x, context_cursor.y };
                const top = start[1];
                const bottom = top + height;
                if (mouse[1] >= top and mouse[1] <= bottom and mouse[0] >= body_rect.x and mouse[0] <= body_rect.x + body_rect.w) {
                    return .{ .line_index = global_line_index, .column = 0 };
                }
                context_cursor.y += height;
                context_cursor.h = @max(context_cursor.h, height);
                global_line_index += 1;
            },
            .text => |text_block| {
                const frame = textBlockFrame(text_block, width, options);
                const start = .{ context_cursor.x + frame.offset_x, context_cursor.y + frame.offset_y };
                const line_width = frame.width;
                // Blocks the pointer is not over only need their extent and
                // line count; skip building per-glyph selectable lines.
                const extent = selectableTextBlockExtent(text_block, line_width, options);
                if (mouse[1] < start[1] or mouse[1] > start[1] + extent.height) {
                    context_cursor.y += extent.height + frame.extra_height;
                    context_cursor.h = @max(context_cursor.h, extent.height + frame.extra_height);
                    global_line_index += extent.lines;
                    previous = block;
                    continue;
                }
                const lines = try buildSelectableTextLines(allocator, text_block, line_width, options);
                defer deinitSelectableLines(allocator, lines);

                var height: f32 = 0.0;
                for (lines, 0..) |line, index| {
                    const top = start[1] + line.y;
                    const bottom = top + line.height;
                    if (mouse[1] >= top and mouse[1] <= bottom) {
                        const col = hoveredColumnForLine(line, mouse[0] - start[0]);
                        return .{ .line_index = global_line_index + index, .column = col };
                    }
                    height = @max(height, line.y + line.height);
                }
                height += frame.extra_height;
                context_cursor.y += height;
                context_cursor.h = @max(context_cursor.h, height);
                global_line_index += lines.len;
            },
            .fenced_code => |code_block| {
                const indent = indentWidth(code_block.indent);
                const start = .{ context_cursor.x + indent, context_cursor.y };
                const line_height = codeLineHeight(options);
                const pad_x = codeBlockPaddingX(options);
                const pad_y = codeBlockPaddingY(options);
                const block_w = @max(width - indent, minimumCodeBlockWidth(options));
                const tw = @max(block_w - pad_x * 2.0, 1.0);
                const cw = codeCharWidth(options);
                const height = codeBlockHeight(code_block, line_height, pad_y, tw, cw);
                const content_start = .{ start[0] + pad_x, start[1] + pad_y };
                if (mouse[1] < start[1] or mouse[1] > start[1] + height) {
                    // One selectable line per source line (see
                    // buildSelectableCodeLinesWithWrap), all inside `height`.
                    context_cursor.y += height;
                    context_cursor.h = @max(context_cursor.h, height);
                    global_line_index += @max(code_block.lines.len, 1);
                    previous = block;
                    continue;
                }

                const lines = try buildSelectableCodeLinesWithWrap(allocator, code_block, options, tw);
                defer deinitSelectableCodeLines(allocator, lines);

                for (lines, 0..) |line, index| {
                    const top = content_start[1] + line.y;
                    const bottom = top + line.height;
                    if (mouse[1] >= top and mouse[1] <= bottom) {
                        const col = hoveredColumnForCodeLine(line, mouse[0] - content_start[0], options);
                        return .{ .line_index = global_line_index + index, .column = col };
                    }
                }

                context_cursor.y += height;
                context_cursor.h = @max(context_cursor.h, height);
                global_line_index += lines.len;
            },
            .thematic_break => |rule| {
                const indent = indentWidth(rule.indent);
                const height = thematicBreakHeight(options);
                _ = indent;
                context_cursor.y += height;
                context_cursor.h = @max(context_cursor.h, height);
            },
            .table => |table_block| {
                const height = measureTableHeight(table_block, width, options);
                const top = context_cursor.y;
                const bottom = top + height;
                if (mouse[1] >= top and mouse[1] <= bottom and mouse[0] >= body_rect.x and mouse[0] <= body_rect.x + body_rect.w) {
                    // Walk per-row heights to figure out which row contains
                    // mouse_y so click+drag selects the actual hit row.
                    if (tableRowOffsetForY(table_block, width, options, mouse[1] - top)) |row_offset| {
                        return .{ .line_index = global_line_index + row_offset, .column = 0 };
                    }
                    return .{ .line_index = global_line_index, .column = 0 };
                }
                context_cursor.y += height;
                context_cursor.h = @max(context_cursor.h, height);
                global_line_index += 1 + table_block.rows.len;
            },
        }

        previous = block;
    }

    return null;
}

/// One past the index of the last text block with a linked run, or null when
/// the body has no links at all.
fn linkBlocksEnd(view: BodyView) ?usize {
    var index = view.blocks.len;
    while (index > 0) {
        index -= 1;
        switch (view.blocks[index]) {
            .text => |text_block| for (text_block.runs) |run| switch (run) {
                .text => |text_run| if (text_run.href != null) return index + 1,
                .line_break => {},
            },
            else => {},
        }
    }
    return null;
}

/// Hit-tests rendered markdown links in the same coordinate space as
/// [`PaletteRenderContext.cursor`]. The returned href slice is owned by `view`.
pub fn hitTestLinkPaletteBody(
    view: BodyView,
    options: RenderOptions,
    body_rect: palette.Rect,
    available_width: f32,
    mouse_x: f32,
    mouse_y: f32,
) ?LinkHit {
    const width = @max(available_width, 1.0);
    var context_cursor = body_rect;
    var previous: ?BlockView = null;
    // Only text runs carry hrefs; nothing past the last linked block can hit.
    const link_blocks_end = linkBlocksEnd(view) orelse return null;

    for (view.blocks[0..link_blocks_end]) |block| {
        if (previous) |prior| {
            if (prior.kind() != .blank and block.kind() != .blank) {
                const gap_height = if (prior.isCompact() or block.isCompact()) compactBlockGap(options) else blockGap(options);
                context_cursor.y += gap_height;
                context_cursor.h = @max(context_cursor.h, gap_height);
            }
        }

        switch (block) {
            .blank => {
                const height = blankBlockHeight(options);
                context_cursor.y += height;
                context_cursor.h = @max(context_cursor.h, height);
            },
            .text => |text_block| {
                const frame = textBlockFrame(text_block, width, options);
                const start = .{ context_cursor.x + frame.offset_x, context_cursor.y + frame.offset_y };
                const HitContext = struct {
                    start: [2]f32,
                    mouse_x: f32,
                    mouse_y: f32,
                    found: ?LinkHit = null,

                    fn onStep(self: *@This(), step: TextBlockLayoutStep) void {
                        if (self.found != null or !step.inline_style.link) return;
                        const href = step.href orelse return;
                        const rect: palette.Rect = .{
                            .x = self.start[0] + step.x,
                            .y = self.start[1] + step.y,
                            .w = step.width,
                            .h = step.line_height,
                        };
                        if (self.mouse_x >= rect.x and self.mouse_x <= rect.x + rect.w and
                            self.mouse_y >= rect.y and self.mouse_y <= rect.y + rect.h)
                        {
                            self.found = .{ .href = href };
                        }
                    }
                };

                var hit_context: HitContext = .{ .start = start, .mouse_x = mouse_x, .mouse_y = mouse_y };
                const height = walkTextBlockLayout(text_block, frame.width, options, &hit_context, HitContext.onStep);
                if (hit_context.found) |hit| return hit;
                const total_height = height + frame.extra_height;
                context_cursor.y += total_height;
                context_cursor.h = @max(context_cursor.h, total_height);
            },
            .fenced_code => |code_block| {
                const indent = indentWidth(code_block.indent);
                const line_height = codeLineHeight(options);
                const pad_x = codeBlockPaddingX(options);
                const pad_y = codeBlockPaddingY(options);
                const block_w = @max(width - indent, minimumCodeBlockWidth(options));
                const tw = @max(block_w - pad_x * 2.0, 1.0);
                const height = codeBlockHeight(code_block, line_height, pad_y, tw, codeCharWidth(options));
                context_cursor.y += height;
                context_cursor.h = @max(context_cursor.h, height);
            },
            .thematic_break => {
                const height = thematicBreakHeight(options);
                context_cursor.y += height;
                context_cursor.h = @max(context_cursor.h, height);
            },
            .table => |table_block| {
                const height = measureTableHeight(table_block, width, options);
                context_cursor.y += height;
                context_cursor.h = @max(context_cursor.h, height);
            },
        }

        previous = block;
    }

    return null;
}

fn selectionColumnsForLine(selection: OrderedSelection, line_index: usize, total_columns: usize) ?struct { start: usize, end: usize } {
    if (line_index < selection.start.line_index or line_index > selection.end.line_index) return null;
    return .{
        .start = if (line_index == selection.start.line_index) selection.start.column else 0,
        .end = if (line_index == selection.end.line_index) selection.end.column else total_columns,
    };
}

fn countColumns(text: []const u8) usize {
    var index: usize = 0;
    var columns: usize = 0;
    while (index < text.len) {
        const width = std.unicode.utf8ByteSequenceLength(text[index]) catch return text.len;
        index += width;
        columns += 1;
    }
    return columns;
}

fn byteOffsetForColumn(text: []const u8, column: usize) usize {
    var index: usize = 0;
    var current: usize = 0;
    while (index < text.len and current < column) {
        const width = std.unicode.utf8ByteSequenceLength(text[index]) catch return text.len;
        index += width;
        current += 1;
    }
    return index;
}

fn sliceForColumns(text: []const u8, start_column: usize, end_column: usize) []const u8 {
    const start = byteOffsetForColumn(text, start_column);
    const end = byteOffsetForColumn(text, end_column);
    return text[start..@min(end, text.len)];
}

fn textWidthForColumns(font_size: f32, role: palette.FontRole, text: []const u8, column: usize) f32 {
    return transcriptTextWidthForRole(font_size, role, text[0..byteOffsetForColumn(text, column)]);
}

fn columnForX(font_size: f32, role: palette.FontRole, text: []const u8, x: f32) usize {
    if (x <= 0.0) return 0;
    const total_columns = countColumns(text);
    if (total_columns == 0) return 0;

    var low: usize = 0;
    var high: usize = total_columns;
    while (low < high) {
        const mid = (low + high + 1) / 2;
        if (textWidthForColumns(font_size, role, text, mid) <= x) {
            low = mid;
        } else {
            high = mid - 1;
        }
    }

    if (low >= total_columns) return total_columns;

    const current_width = textWidthForColumns(font_size, role, text, low);
    const next_width = textWidthForColumns(font_size, role, text, low + 1);
    return if (@abs(x - current_width) <= @abs(next_width - x)) low else low + 1;
}

const ClickSelectionClass = enum {
    whitespace,
    word,
    other,
};

const ClickSelectionCodepoint = struct {
    start_byte: usize,
    end_byte: usize,
    class: ClickSelectionClass,
};

fn deinitSelectableLines(allocator: Allocator, lines: []SelectableLine) void {
    for (lines) |line| allocator.free(line.chunks);
    allocator.free(lines);
}

fn deinitSelectableCodeLines(allocator: Allocator, lines: []SelectableCodeLine) void {
    for (lines) |line| allocator.free(line.chunks);
    allocator.free(lines);
}

fn clickSelectionClass(text: []const u8) ClickSelectionClass {
    if (text.len == 0) return .other;
    if (text.len == 1) {
        const byte = text[0];
        if (std.ascii.isWhitespace(byte)) return .whitespace;
        if (std.ascii.isAlphanumeric(byte) or byte == '_') return .word;
        return .other;
    }
    return .word;
}

fn collectSelectableLineText(allocator: Allocator, line: SelectableLine) ![]u8 {
    var buffer = std.ArrayList(u8).empty;
    errdefer buffer.deinit(allocator);
    for (line.chunks) |chunk| {
        try buffer.appendSlice(allocator, chunk.text);
    }
    return buffer.toOwnedSlice(allocator);
}

fn selectionRangeForRawLine(
    allocator: Allocator,
    line_index: usize,
    line_text: []const u8,
    total_columns: usize,
    column: usize,
    click_count: usize,
) ?SelectionRange {
    if (click_count >= 3) {
        return .{
            .anchor = .{ .line_index = line_index, .column = 0 },
            .focus = .{ .line_index = line_index, .column = total_columns },
        };
    }
    if (click_count < 2) return null;
    if (total_columns == 0) {
        return .{
            .anchor = .{ .line_index = line_index, .column = 0 },
            .focus = .{ .line_index = line_index, .column = 0 },
        };
    }

    var codepoints = std.ArrayList(ClickSelectionCodepoint).empty;
    defer codepoints.deinit(allocator);

    var index: usize = 0;
    while (index < line_text.len) {
        const width = std.unicode.utf8ByteSequenceLength(line_text[index]) catch return null;
        const next = @min(index + width, line_text.len);
        codepoints.append(allocator, .{
            .start_byte = index,
            .end_byte = next,
            .class = clickSelectionClass(line_text[index..next]),
        }) catch return null;
        index = next;
    }

    if (codepoints.items.len == 0) {
        return .{
            .anchor = .{ .line_index = line_index, .column = 0 },
            .focus = .{ .line_index = line_index, .column = 0 },
        };
    }

    const target_column = if (column >= codepoints.items.len) codepoints.items.len - 1 else column;
    const target_class = codepoints.items[target_column].class;

    var start_column = target_column;
    while (start_column > 0 and codepoints.items[start_column - 1].class == target_class) : (start_column -= 1) {}

    var end_column = target_column + 1;
    while (end_column < codepoints.items.len and codepoints.items[end_column].class == target_class) : (end_column += 1) {}

    return .{
        .anchor = .{ .line_index = line_index, .column = start_column },
        .focus = .{ .line_index = line_index, .column = end_column },
    };
}

const SelectableTextBlockExtent = struct {
    lines: usize,
    height: f32,
};

/// Line count and bottom of the lines `buildSelectableTextLines` would build,
/// computed from the same layout walk without allocating per-glyph chunks.
fn selectableTextBlockExtent(block: TextBlockView, available_width: f32, options: RenderOptions) SelectableTextBlockExtent {
    const Counter = struct {
        lines: usize = 0,
        bottom: f32 = 0.0,
        current_y: ?f32 = null,
        current_height: f32 = 0.0,

        fn finalize(self: *@This()) void {
            const current_y = self.current_y orelse return;
            self.lines += 1;
            self.bottom = @max(self.bottom, current_y + self.current_height);
            self.current_y = null;
        }

        fn onStep(self: *@This(), step: TextBlockLayoutStep) void {
            if (self.current_y) |current_y| {
                if (step.y != current_y) self.finalize();
            }
            if (self.current_y == null) {
                self.current_y = step.y;
                self.current_height = step.line_height;
            }
            self.current_height = @max(self.current_height, step.line_height);
        }
    };
    var counter: Counter = .{};
    _ = walkTextBlockLayout(block, available_width, options, &counter, Counter.onStep);
    counter.finalize();
    if (counter.lines == 0) {
        return .{ .lines = 1, .height = lineHeightForSpec(textBlockFontSpecWithOptions(block.style, options), options) };
    }
    return .{ .lines = counter.lines, .height = counter.bottom };
}

fn buildSelectableTextLines(
    allocator: Allocator,
    block: TextBlockView,
    available_width: f32,
    options: RenderOptions,
) ![]SelectableLine {
    const Builder = struct {
        allocator: Allocator,
        lines: std.ArrayList(SelectableLine) = .empty,
        current_chunks: std.ArrayList(SelectableLineChunk) = .empty,
        current_y: ?f32 = null,
        current_height: f32 = 0.0,
        current_columns: usize = 0,
        options: RenderOptions,
        failed: ?Allocator.Error = null,

        fn finalize(self: *@This()) void {
            if (self.failed != null) return;
            const current_y = self.current_y orelse return;
            const owned_chunks = self.current_chunks.toOwnedSlice(self.allocator) catch {
                self.failed = error.OutOfMemory;
                return;
            };
            self.lines.append(self.allocator, .{
                .y = current_y,
                .height = self.current_height,
                .total_columns = self.current_columns,
                .chunks = owned_chunks,
            }) catch {
                self.allocator.free(owned_chunks);
                self.failed = error.OutOfMemory;
                return;
            };
            self.current_y = null;
            self.current_height = 0.0;
            self.current_columns = 0;
            self.current_chunks = .empty;
        }

        fn onStep(self: *@This(), step: TextBlockLayoutStep) void {
            if (self.failed != null) return;
            if (self.current_y) |current_y| {
                if (step.y != current_y) {
                    self.finalize();
                    if (self.failed != null) return;
                }
            }
            if (self.current_y == null) {
                self.current_y = step.y;
                self.current_height = step.line_height;
                self.current_columns = 0;
            }

            const chunk_columns = countColumns(step.text);
            self.current_chunks.append(self.allocator, .{
                .text = step.text,
                .block_style = step.block_style,
                .inline_style = step.inline_style,
                .font_spec = step.font_spec,
                .font_size = fontSizeForSpecWithOptions(step.font_spec, self.options),
                .font_role = markdownFontRole(step.block_style, step.inline_style),
                .x = step.x,
                .width = step.width,
                .line_height = step.line_height,
                .start_column = self.current_columns,
                .end_column = self.current_columns + chunk_columns,
            }) catch {
                self.failed = error.OutOfMemory;
                return;
            };
            self.current_height = @max(self.current_height, step.line_height);
            self.current_columns += chunk_columns;
        }
    };

    var builder: Builder = .{ .allocator = allocator, .options = options };
    errdefer {
        builder.current_chunks.deinit(allocator);
        deinitSelectableLines(allocator, builder.lines.items);
        builder.lines.deinit(allocator);
    }

    _ = walkTextBlockLayout(block, available_width, options, &builder, Builder.onStep);
    if (builder.failed) |err| return err;
    builder.finalize();
    if (builder.failed) |err| return err;

    if (builder.lines.items.len == 0) {
        const base_line_height = lineHeightForSpec(textBlockFontSpecWithOptions(block.style, options), options);
        try builder.lines.append(allocator, .{
            .y = 0.0,
            .height = base_line_height,
            .total_columns = 0,
            .chunks = try allocator.alloc(SelectableLineChunk, 0),
        });
    }

    return builder.lines.toOwnedSlice(allocator);
}

fn noteSelectableLineBounds(output: *SelectionRenderOutput, line_index: usize, total_columns: usize) void {
    if (output.first_point == null) {
        output.first_point = .{ .line_index = line_index, .column = 0 };
    }
    output.last_point = .{ .line_index = line_index, .column = total_columns };
}

fn hoveredColumnForLine(line: SelectableLine, local_x: f32) usize {
    if (line.chunks.len == 0) return 0;

    const x = @max(local_x, 0.0);
    var previous_end_x: ?f32 = null;
    var previous_end_column: usize = 0;
    for (line.chunks) |chunk| {
        if (x <= chunk.x) {
            if (previous_end_x) |end_x| {
                return if (@abs(x - end_x) <= @abs(chunk.x - x)) previous_end_column else chunk.start_column;
            }
            return chunk.start_column;
        }

        const chunk_end_x = chunk.x + chunk.width;
        if (x <= chunk_end_x) {
            return chunk.start_column + columnForX(chunk.font_size, chunk.font_role, chunk.text, x - chunk.x);
        }

        previous_end_x = chunk_end_x;
        previous_end_column = chunk.end_column;
    }
    return line.total_columns;
}

fn renderSelectableLine(
    allocator: Allocator,
    output: *SelectionRenderOutput,
    selection: ?OrderedSelection,
    copy_selection: bool,
    copy_builder: *std.ArrayList(u8),
    copied_any_line: *bool,
    mouse_pos: [2]f32,
    hovered: bool,
    start: [2]f32,
    line_index: usize,
    line: SelectableLine,
    selection_rects: *std.ArrayList(palette.Rect),
) void {
    noteSelectableLineBounds(output, line_index, line.total_columns);

    const top = start[1] + line.y;
    const bottom = top + line.height;
    if (hovered and output.hovered_point == null and mouse_pos[1] >= top and mouse_pos[1] <= bottom) {
        output.hovered_point = .{
            .line_index = line_index,
            .column = hoveredColumnForLine(line, mouse_pos[0] - start[0]),
        };
    }

    if (selection) |ordered| {
        if (selectionColumnsForLine(ordered, line_index, line.total_columns)) |columns| {
            if (columns.start != columns.end) {
                for (line.chunks) |chunk| {
                    const chunk_start = @max(columns.start, chunk.start_column);
                    const chunk_end = @min(columns.end, chunk.end_column);
                    if (chunk_start >= chunk_end) continue;

                    const x0 = start[0] + chunk.x + textWidthForColumns(chunk.font_size, chunk.font_role, chunk.text, chunk_start - chunk.start_column);
                    const x1 = start[0] + chunk.x + textWidthForColumns(chunk.font_size, chunk.font_role, chunk.text, chunk_end - chunk.start_column);
                    if (x1 > x0) {
                        selection_rects.append(allocator, .{ .x = x0, .y = top, .w = x1 - x0, .h = bottom - top }) catch {};
                    }
                }
            }

            if (copy_selection) {
                if (copied_any_line.*) {
                    copy_builder.append(allocator, '\n') catch {};
                } else {
                    copied_any_line.* = true;
                }
                for (line.chunks) |chunk| {
                    const chunk_start = @max(columns.start, chunk.start_column);
                    const chunk_end = @min(columns.end, chunk.end_column);
                    if (chunk_start >= chunk_end) continue;
                    copy_builder.appendSlice(allocator, sliceForColumns(chunk.text, chunk_start - chunk.start_column, chunk_end - chunk.start_column)) catch {};
                }
            }
        }
    }
}

fn renderSelectableBlankLine(
    allocator: Allocator,
    output: *SelectionRenderOutput,
    selection: ?OrderedSelection,
    copy_selection: bool,
    copy_builder: *std.ArrayList(u8),
    copied_any_line: *bool,
    mouse_pos: [2]f32,
    hovered: bool,
    context: *PaletteRenderContext,
    line_index: usize,
    height: f32,
) void {
    const start = .{ context.cursor.x, context.cursor.y };
    noteSelectableLineBounds(output, line_index, 0);
    if (hovered and output.hovered_point == null and mouse_pos[1] >= start[1] and mouse_pos[1] <= start[1] + height) {
        output.hovered_point = .{ .line_index = line_index, .column = 0 };
    }
    if (copy_selection) {
        if (selection) |ordered| {
            if (selectionColumnsForLine(ordered, line_index, 0) != null) {
                if (copied_any_line.*) {
                    copy_builder.append(allocator, '\n') catch {};
                } else {
                    copied_any_line.* = true;
                }
            }
        }
    }
    advancePaletteCursor(context, height);
}

fn collectSelectableLineFindHighlights(
    allocator: Allocator,
    start: [2]f32,
    line: SelectableLine,
    find: FindHighlight,
    passive_rects: *std.ArrayList(palette.Rect),
    active_rects: *std.ArrayList(palette.Rect),
) void {
    if (find.query.len == 0 or line.chunks.len == 0) return;
    if (find.occurrence_cursor.* >= MAX_FIND_HIGHLIGHTS_PER_MESSAGE) return;

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    for (line.chunks) |chunk| joined.appendSlice(allocator, chunk.text) catch return;
    const text = joined.items;
    if (text.len < find.query.len) return;

    const top = start[1] + line.y;
    const height = line.height;
    var pos: usize = 0;
    while (pos + find.query.len <= text.len and find.occurrence_cursor.* < MAX_FIND_HIGHLIGHTS_PER_MESSAGE) {
        const found = if (find.case_sensitive)
            std.mem.find(u8, text[pos..], find.query)
        else
            std.ascii.findIgnoreCase(text[pos..], find.query);
        const rel = found orelse break;
        const match_start = pos + rel;
        const match_end = match_start + find.query.len;
        const occ = find.occurrence_cursor.*;
        find.occurrence_cursor.* = occ + 1;
        const target = if (find.active_occurrence != null and find.active_occurrence.? == occ) active_rects else passive_rects;

        var chunk_byte: usize = 0;
        for (line.chunks) |chunk| {
            const c_start = chunk_byte;
            const c_end = c_start + chunk.text.len;
            chunk_byte = c_end;
            const ov_start = @max(match_start, c_start);
            const ov_end = @min(match_end, c_end);
            if (ov_start >= ov_end) continue;
            const local_start = ov_start - c_start;
            const local_end = ov_end - c_start;
            const x0 = start[0] + chunk.x + transcriptTextWidthForRole(chunk.font_size, chunk.font_role, chunk.text[0..local_start]);
            const x1 = start[0] + chunk.x + transcriptTextWidthForRole(chunk.font_size, chunk.font_role, chunk.text[0..local_end]);
            if (x1 > x0) {
                target.append(allocator, .{ .x = x0, .y = top, .w = x1 - x0, .h = height }) catch {};
            }
        }
        pos = match_end;
    }
}

fn drawSelectableCodeLineFindHighlights(
    allocator: Allocator,
    context: *PaletteRenderContext,
    start: [2]f32,
    line: SelectableCodeLine,
    options: RenderOptions,
    find: FindHighlight,
) void {
    if (find.query.len == 0 or line.chunks.len == 0) return;
    if (find.occurrence_cursor.* >= MAX_FIND_HIGHLIGHTS_PER_MESSAGE) return;

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    for (line.chunks) |chunk| joined.appendSlice(allocator, chunk.text) catch return;
    const text = joined.items;
    if (text.len < find.query.len) return;

    const top = start[1] + line.y;
    const lh = codeLineHeight(options);
    const font_size = codeFontSize(options);
    const passive_color = paletteColor(theme.withAlpha(theme.warning(), if (theme.isLightPalette()) 84 else 68));
    const active_color = paletteColor(theme.withAlpha(theme.warning(), if (theme.isLightPalette()) 185 else 170));

    var pos: usize = 0;
    while (pos + find.query.len <= text.len and find.occurrence_cursor.* < MAX_FIND_HIGHLIGHTS_PER_MESSAGE) {
        const found = if (find.case_sensitive)
            std.mem.find(u8, text[pos..], find.query)
        else
            std.ascii.findIgnoreCase(text[pos..], find.query);
        const rel = found orelse break;
        const match_start = pos + rel;
        const match_end = match_start + find.query.len;
        const occ = find.occurrence_cursor.*;
        find.occurrence_cursor.* = occ + 1;
        const fill = if (find.active_occurrence != null and find.active_occurrence.? == occ) active_color else passive_color;

        var chunk_byte: usize = 0;
        for (line.chunks) |chunk| {
            const c_start = chunk_byte;
            const c_end = c_start + chunk.text.len;
            chunk_byte = c_end;
            const ov_start = @max(match_start, c_start);
            const ov_end = @min(match_end, c_end);
            if (ov_start >= ov_end) continue;
            const local_start = ov_start - c_start;
            const local_end = ov_end - c_start;
            const x0 = start[0] + chunk.x + transcriptTextWidthForRole(font_size, .mono, chunk.text[0..local_start]);
            const x1 = start[0] + chunk.x + transcriptTextWidthForRole(font_size, .mono, chunk.text[0..local_end]);
            if (x1 > x0) {
                queuePaletteRoundedRect(context, .{ .x = x0, .y = top + chunk.y_offset, .w = x1 - x0, .h = lh }, fill, 2.0);
            }
        }
        pos = match_end;
    }
}

fn renderSelectableTextBlock(
    allocator: Allocator,
    output: *SelectionRenderOutput,
    selection: ?OrderedSelection,
    copy_selection: bool,
    copy_builder: *std.ArrayList(u8),
    copied_any_line: *bool,
    mouse_pos: [2]f32,
    hovered: bool,
    context: *PaletteRenderContext,
    global_line_index: *usize,
    block: TextBlockView,
    available_width: f32,
    options: RenderOptions,
) !void {
    const frame = textBlockFrame(block, available_width, options);
    const start = frame.origin(context);
    const lines = try buildSelectableTextLines(allocator, block, frame.width, options);
    defer deinitSelectableLines(allocator, lines);
    var selection_rects: std.ArrayList(palette.Rect) = .empty;
    defer selection_rects.deinit(allocator);
    var find_passive_rects: std.ArrayList(palette.Rect) = .empty;
    defer find_passive_rects.deinit(allocator);
    var find_active_rects: std.ArrayList(palette.Rect) = .empty;
    defer find_active_rects.deinit(allocator);

    var height: f32 = 0.0;
    for (lines, 0..) |line, index| {
        if (context.find_highlight) |find| {
            collectSelectableLineFindHighlights(allocator, start, line, find, &find_passive_rects, &find_active_rects);
        }
        renderSelectableLine(
            allocator,
            output,
            selection,
            copy_selection,
            copy_builder,
            copied_any_line,
            mouse_pos,
            hovered,
            start,
            global_line_index.* + index,
            line,
            &selection_rects,
        );
        height = @max(height, line.y + line.height);
    }
    height += frame.extra_height;

    // Glyphs, inline-code pills and underlines come from the same text-run
    // pass as the static render. Drawing each line chunk separately (mono
    // chunks on fixed cells) placed glyphs from a second measurement, so text
    // jumped whenever a drag-selection reached the message.
    if (block.style == .quote) queueQuoteChrome(context, block, available_width, height);
    _ = renderPaletteTextBlockLayoutWithHighlights(context, start, block, frame.width, options, selection_rects.items, find_passive_rects.items, find_active_rects.items);
    if (lines.len > 0 and lines[lines.len - 1].chunks.len > 0) {
        const last_line = lines[lines.len - 1];
        const last_chunk = last_line.chunks[last_line.chunks.len - 1];
        context.text_tail = .{ .x = start[0] + last_chunk.x + last_chunk.width, .y = start[1] + last_line.y, .h = last_chunk.line_height };
    }

    advancePaletteCursor(context, height);
    global_line_index.* += lines.len;
}

fn buildSelectableCodeLines(
    allocator: Allocator,
    block: FencedCodeView,
    options: RenderOptions,
) ![]SelectableCodeLine {
    return buildSelectableCodeLinesWithWrap(allocator, block, options, null);
}

fn buildSelectableCodeLinesWithWrap(
    allocator: Allocator,
    block: FencedCodeView,
    options: RenderOptions,
    /// Inner code-area width in pixels. When non-null, lines whose natural
    /// width exceeds this value are split into multiple visual rows via
    /// `y_offset` on subsequent chunks. Selection state stays per-source-line.
    text_width: ?f32,
) ![]SelectableCodeLine {
    const line_height = codeLineHeight(options);
    const char_width = codeCharWidth(options);
    const max_chars: usize = if (text_width) |w| blk: {
        const f = @floor(w / char_width);
        break :blk if (f >= 1.0) @intFromFloat(f) else std.math.maxInt(usize);
    } else std.math.maxInt(usize);

    var lines = std.ArrayList(SelectableCodeLine).empty;
    errdefer {
        for (lines.items) |line| allocator.free(line.chunks);
        lines.deinit(allocator);
    }

    var y_cursor: f32 = 0.0;
    for (block.lines) |line| {
        var chunks = std.ArrayList(SelectableCodeLineChunk).empty;
        errdefer chunks.deinit(allocator);

        var cursor_x: f32 = 0.0;
        var cursor_column: usize = 0;
        var col_on_row: usize = 0;
        var row_offset: f32 = 0.0;
        for (line.tokens) |token| {
            if (token.text.len == 0) continue;
            var remaining = token.text;
            while (remaining.len > 0) {
                const room = if (col_on_row >= max_chars) 0 else max_chars - col_on_row;
                if (room == 0) {
                    row_offset += line_height;
                    cursor_x = 0.0;
                    col_on_row = 0;
                    continue;
                }
                const take = utf8PrefixByteLenForColumns(remaining, room);
                const slice = remaining[0..take];
                const slice_cols = countColumns(slice);
                const slice_width = transcriptTextWidthForRole(codeFontSize(options), .mono, slice);
                try chunks.append(allocator, .{
                    .text = slice,
                    .token_kind = token.kind,
                    .font_spec = .{ .size = options.code_font_size },
                    .x = cursor_x,
                    .y_offset = row_offset,
                    .width = slice_width,
                    .start_column = cursor_column,
                    .end_column = cursor_column + slice_cols,
                });
                cursor_x += slice_width;
                cursor_column += slice_cols;
                col_on_row += utf8ColumnCount(slice);
                remaining = remaining[take..];
            }
        }

        const row_count_f = (row_offset / line_height) + 1.0;
        const line_total_height = line_height * row_count_f;
        try lines.append(allocator, .{
            .text = line.text,
            .y = y_cursor,
            .height = line_total_height,
            .total_columns = countColumns(line.text),
            .chunks = try chunks.toOwnedSlice(allocator),
        });
        y_cursor += line_total_height;
    }

    if (lines.items.len == 0) {
        try lines.append(allocator, .{
            .text = "",
            .y = 0.0,
            .height = line_height,
            .total_columns = 0,
            .chunks = try allocator.alloc(SelectableCodeLineChunk, 0),
        });
    }

    return lines.toOwnedSlice(allocator);
}

fn hoveredColumnForCodeLine(line: SelectableCodeLine, local_x: f32, options: RenderOptions) usize {
    if (line.chunks.len == 0) return 0;

    const x = @max(local_x, 0.0);
    var previous_end_x: ?f32 = null;
    var previous_end_column: usize = 0;
    for (line.chunks) |chunk| {
        if (x <= chunk.x) {
            if (previous_end_x) |end_x| {
                return if (@abs(x - end_x) <= @abs(chunk.x - x)) previous_end_column else chunk.start_column;
            }
            return chunk.start_column;
        }

        const chunk_end_x = chunk.x + chunk.width;
        if (x <= chunk_end_x) {
            return chunk.start_column + columnForX(codeFontSize(options), .mono, chunk.text, x - chunk.x);
        }

        previous_end_x = chunk_end_x;
        previous_end_column = chunk.end_column;
    }
    return line.total_columns;
}

fn renderSelectableCodeLine(
    allocator: Allocator,
    output: *SelectionRenderOutput,
    selection: ?OrderedSelection,
    copy_selection: bool,
    copy_builder: *std.ArrayList(u8),
    copied_any_line: *bool,
    mouse_pos: [2]f32,
    hovered: bool,
    context: *PaletteRenderContext,
    start: [2]f32,
    line_index: usize,
    line: SelectableCodeLine,
    options: RenderOptions,
    clip: palette.Rect,
) void {
    noteSelectableLineBounds(output, line_index, line.total_columns);

    const top = start[1] + line.y;
    const bottom = top + line.height;
    if (hovered and output.hovered_point == null and mouse_pos[1] >= top and mouse_pos[1] <= bottom) {
        output.hovered_point = .{
            .line_index = line_index,
            .column = hoveredColumnForCodeLine(line, mouse_pos[0] - start[0], options),
        };
    }

    const lh = codeLineHeight(options);

    if (context.find_highlight) |find| {
        drawSelectableCodeLineFindHighlights(allocator, context, start, line, options, find);
    }

    if (selection) |ordered| {
        if (selectionColumnsForLine(ordered, line_index, line.total_columns)) |columns| {
            if (columns.start != columns.end) {
                const selection_col = paletteColor(theme.md.selection_fill);
                for (line.chunks) |chunk| {
                    const chunk_start = @max(columns.start, chunk.start_column);
                    const chunk_end = @min(columns.end, chunk.end_column);
                    if (chunk_start >= chunk_end) continue;

                    const x0 = start[0] + chunk.x + textWidthForColumns(codeFontSize(options), .mono, chunk.text, chunk_start - chunk.start_column);
                    const x1 = start[0] + chunk.x + textWidthForColumns(codeFontSize(options), .mono, chunk.text, chunk_end - chunk.start_column);
                    if (x1 > x0) {
                        const chunk_top = top + chunk.y_offset;
                        queuePaletteRoundedRect(context, .{ .x = x0, .y = chunk_top, .w = x1 - x0, .h = lh }, selection_col, 2.0);
                    }
                }
            }

            if (copy_selection) {
                if (copied_any_line.*) {
                    copy_builder.append(allocator, '\n') catch {};
                } else {
                    copied_any_line.* = true;
                }
                for (line.chunks) |chunk| {
                    const chunk_start = @max(columns.start, chunk.start_column);
                    const chunk_end = @min(columns.end, chunk.end_column);
                    if (chunk_start >= chunk_end) continue;
                    copy_builder.appendSlice(allocator, sliceForColumns(chunk.text, chunk_start - chunk.start_column, chunk_end - chunk.start_column)) catch {};
                }
            }
        }
    }

    for (line.chunks) |chunk| {
        queuePaletteRoleText(context, .{
            .x = start[0] + chunk.x,
            .y = top + chunk.y_offset,
            .w = @max(clip.x + clip.w - (start[0] + chunk.x), 1.0),
            .h = lh,
        }, chunk.text, paletteColor(codeTokenColor(chunk.token_kind)), codeFontSize(options), .mono, clip);
    }
}

fn renderSelectablePaletteCodeBlock(
    allocator: Allocator,
    output: *SelectionRenderOutput,
    selection: ?OrderedSelection,
    copy_selection: bool,
    copy_builder: *std.ArrayList(u8),
    copied_any_line: *bool,
    mouse_pos: [2]f32,
    hovered: bool,
    context: *PaletteRenderContext,
    global_line_index: *usize,
    block: FencedCodeView,
    available_width: f32,
    options: RenderOptions,
) !void {
    const indent = indentWidth(block.indent);
    const start = .{ context.cursor.x + indent, context.cursor.y };
    const width = @max(available_width - indent, minimumCodeBlockWidth(options));
    const line_height = codeLineHeight(options);
    const pad_x = codeBlockPaddingX(options);
    const pad_y = codeBlockPaddingY(options);
    const text_width_sel = @max(width - pad_x * 2.0, 1.0);
    const char_width_sel = codeCharWidth(options);
    const height = codeBlockHeight(block, line_height, pad_y, text_width_sel, char_width_sel);
    const rect: palette.Rect = .{ .x = start[0], .y = start[1], .w = width, .h = height };
    queuePaletteRoundedShell(
        context,
        rect,
        paletteColor(options.code_background orelse theme.md.code_bg),
        paletteColor(theme.md.code_border),
        codeBlockRounding(options),
    );
    queueCodeCopyButton(context, block, rect, options);

    const lines = try buildSelectableCodeLinesWithWrap(allocator, block, options, text_width_sel);
    defer deinitSelectableCodeLines(allocator, lines);

    const content_start = .{ start[0] + pad_x, start[1] + pad_y };
    for (lines, 0..) |line, index| {
        renderSelectableCodeLine(
            allocator,
            output,
            selection,
            copy_selection,
            copy_builder,
            copied_any_line,
            mouse_pos,
            hovered,
            context,
            content_start,
            global_line_index.* + index,
            line,
            options,
            rect,
        );
    }

    advancePaletteCursor(context, height);
    global_line_index.* += lines.len;
}

/// Selectable table renderer. Each table row (header + body) consumes one
/// entry in the global line-index space, so dragging across multiple rows
/// highlights and copies them whole. Per-cell-character selection is not
/// supported yet — the smallest selection unit inside a table is a row.
fn renderSelectableTableBlock(
    allocator: Allocator,
    output: *SelectionRenderOutput,
    selection: ?OrderedSelection,
    copy_selection: bool,
    copy_builder: *std.ArrayList(u8),
    copied_any_line: *bool,
    mouse_pos: [2]f32,
    hovered: bool,
    context: *PaletteRenderContext,
    global_line_index: *usize,
    table: TableView,
    available_width: f32,
    options: RenderOptions,
) !void {
    if (table.header.cells.len == 0) {
        renderPaletteTableBlock(context, table, available_width, options);
        global_line_index.* += 1 + table.rows.len;
        return;
    }

    const indent = indentWidth(table.indent);
    const start = .{ context.cursor.x + indent, context.cursor.y };
    const width = @max(available_width - indent, 1.0);

    const metrics = try buildTableColumnMetrics(allocator, table, options, width);
    defer allocator.free(metrics.widths);

    const pad_x = tableCellPaddingX(options);
    const pad_y = tableCellPaddingY(options);
    const border_color = paletteColor(theme.md.table_border);
    const header_bg = paletteColor(theme.md.table_header_bg);

    const total_rows = 1 + table.rows.len;
    var row_heights = try allocator.alloc(f32, total_rows);
    defer allocator.free(row_heights);

    const base_size = options.base_font_size;
    row_heights[0] = tableRowHeightForLines(options, tableRowLineCount(table.header, metrics.widths, pad_x, .prose_bold, base_size));
    for (table.rows, 0..) |row, idx| {
        row_heights[idx + 1] = tableRowHeightForLines(options, tableRowLineCount(row, metrics.widths, pad_x, .prose, base_size));
    }

    // Header background tint.
    queuePaletteRect(context, .{ .x = start[0], .y = start[1], .w = width, .h = row_heights[0] }, header_bg);

    // Per-row selection highlight + content + hover + copy.
    var y_cursor: f32 = start[1];
    var row_idx: usize = 0;
    while (row_idx < total_rows) : (row_idx += 1) {
        const line_idx = global_line_index.* + row_idx;
        const row = if (row_idx == 0) table.header else table.rows[row_idx - 1];
        const row_h = row_heights[row_idx];

        const row_top = y_cursor;
        const row_bottom = y_cursor + row_h;

        noteSelectableLineBounds(output, line_idx, 1);

        if (selection) |ordered| {
            if (selectionColumnsForLine(ordered, line_idx, 1) != null) {
                queuePaletteRect(context, .{
                    .x = start[0],
                    .y = row_top,
                    .w = width,
                    .h = row_h,
                }, paletteColor(theme.md.selection_fill));
            }
        }

        drawTableRow(context, row, metrics.widths, table.alignments, start[0], y_cursor, pad_x, pad_y, row_h, options, row_idx == 0);

        if (hovered and output.hovered_point == null and mouse_pos[1] >= row_top and mouse_pos[1] <= row_bottom) {
            output.hovered_point = .{ .line_index = line_idx, .column = 0 };
        }

        if (copy_selection) {
            if (selection) |ordered| {
                if (selectionColumnsForLine(ordered, line_idx, 1) != null) {
                    if (copied_any_line.*) {
                        copy_builder.append(allocator, '\n') catch {};
                    } else {
                        copied_any_line.* = true;
                    }
                    for (row.cells, 0..) |cell, ci| {
                        if (ci > 0) copy_builder.append(allocator, '\t') catch {};
                        copy_builder.appendSlice(allocator, cell.text) catch {};
                    }
                }
            }
        }

        y_cursor += row_h;
    }

    var total_h: f32 = 0.0;
    for (row_heights) |h| total_h += h;

    // Borders rendered on top of cell text so they read cleanly even when the
    // row is selection-tinted.
    queuePaletteRect(context, .{ .x = start[0], .y = start[1], .w = width, .h = 1.0 }, border_color);
    queuePaletteRect(context, .{ .x = start[0], .y = start[1] + total_h - 1.0, .w = width, .h = 1.0 }, border_color);
    var rule_y: f32 = start[1];
    for (row_heights[0 .. row_heights.len - 1]) |h| {
        rule_y += h;
        queuePaletteRect(context, .{ .x = start[0], .y = rule_y, .w = width, .h = 1.0 }, border_color);
    }

    var x_cursor: f32 = start[0];
    queuePaletteRect(context, .{ .x = x_cursor, .y = start[1], .w = 1.0, .h = total_h }, border_color);
    for (metrics.widths) |w| {
        x_cursor += w;
        queuePaletteRect(context, .{ .x = x_cursor, .y = start[1], .w = 1.0, .h = total_h }, border_color);
    }

    advancePaletteCursor(context, total_h);
    global_line_index.* += total_rows;
}

/// Soft-wraps a code line so long tokens don't bleed past `layout.max_x`.
/// Returns the number of visual rows the line ended up occupying (>=1) so the
/// caller can advance Y by `rows * line_height`. Splits within a token at the
/// character that overflows — fine for mono since glyph advance is uniform.
fn renderPaletteCodeLine(context: *PaletteRenderContext, line: CodeLineView, layout: CodeLineLayout, options: RenderOptions, clip: palette.Rect) usize {
    const code_fs = codeFontSize(options);
    const lh = codeLineHeight(options);
    const char_w = codeCharWidth(options);
    const usable = @max(layout.max_x - layout.x, 1.0);
    const max_chars_f = @floor(usable / char_w);
    const max_chars: usize = if (max_chars_f >= 1.0) @intFromFloat(max_chars_f) else 1;

    var cursor_x: f32 = layout.x;
    var cursor_y: f32 = layout.y;
    var col_on_row: usize = 0;
    var rows: usize = 1;

    for (line.tokens) |token| {
        if (token.text.len == 0) continue;

        var remaining = token.text;
        const color = paletteColor(codeTokenColor(token.kind));
        while (remaining.len > 0) {
            const room = if (col_on_row >= max_chars) 0 else max_chars - col_on_row;
            if (room == 0) {
                // Wrap to next visual row.
                cursor_y += lh;
                cursor_x = layout.x;
                col_on_row = 0;
                rows += 1;
                continue;
            }
            const take = utf8PrefixByteLenForColumns(remaining, room);
            const slice = remaining[0..take];
            const slice_width = transcriptTextWidthForRole(code_fs, .mono, slice);
            queuePaletteRoleText(context, .{
                .x = cursor_x,
                .y = cursor_y,
                .w = @max(layout.max_x - cursor_x, 1.0),
                .h = lh,
            }, slice, color, code_fs, .mono, clip);
            cursor_x += slice_width;
            col_on_row += utf8ColumnCount(slice);
            remaining = remaining[take..];
        }
    }

    return rows;
}

fn utf8PrefixByteLenForColumns(value: []const u8, max_columns: usize) usize {
    if (value.len == 0 or max_columns == 0) return 0;
    var index: usize = 0;
    var columns: usize = 0;
    while (index < value.len and columns < max_columns) {
        const len = std.unicode.utf8ByteSequenceLength(value[index]) catch 1;
        if (index + len > value.len) return if (index == 0) 1 else index;
        const next = value[index .. index + len];
        if (!std.unicode.utf8ValidateSlice(next)) return if (index == 0) 1 else index;
        index += len;
        columns += 1;
    }
    return if (index == 0) 1 else index;
}

fn utf8ColumnCount(value: []const u8) usize {
    return std.unicode.utf8CountCodepoints(value) catch value.len;
}

const CodeLineLayout = struct {
    x: f32,
    y: f32,
    max_x: f32,
};

// Per-side horizontal padding around blockquote chrome (left accent bar + bg
// tint). Kept here so both the renderer and the height measurement agree on
// the inset they apply before laying out body text.
fn quoteChromeLeftPad(_: RenderOptions) f32 {
    const bar = @max(theme.scaledUi(MarkdownMetrics.quote_bar_thickness), MarkdownMetrics.quote_bar_thickness_min);
    const gap = @max(theme.scaledUi(MarkdownMetrics.quote_inset), MarkdownMetrics.quote_inset_min);
    return bar + gap;
}

fn quoteChromeRightPad(_: RenderOptions) f32 {
    return @max(theme.scaledUi(MarkdownMetrics.quote_inset), MarkdownMetrics.quote_inset_min);
}

fn quoteChromeVerticalPad(_: RenderOptions) f32 {
    return @max(theme.scaledUi(MarkdownMetrics.quote_inset), MarkdownMetrics.quote_inset_min);
}

fn measureTextBlockHeight(block: TextBlockView, available_width: f32, options: RenderOptions) f32 {
    var width = @max(available_width - indentWidth(block.indent), 1.0);
    if (block.style == .quote) {
        width = @max(width - quoteChromeLeftPad(options) - quoteChromeRightPad(options), 1.0);
    }
    const body = measureTextBlockLayout(block, width, options);
    if (block.style == .quote) {
        return body + quoteChromeVerticalPad(options);
    }
    return body;
}

fn measureFencedCodeHeight(block: FencedCodeView, available_width: f32, options: RenderOptions) f32 {
    const indent = indentWidth(block.indent);
    const block_w = @max(available_width - indent, minimumCodeBlockWidth(options));
    const text_w = @max(block_w - codeBlockPaddingX(options) * 2.0, 1.0);
    return codeBlockHeight(block, codeLineHeight(options), codeBlockPaddingY(options), text_w, codeCharWidth(options));
}

fn measureThematicBreakHeight(rule: ThematicBreakView) f32 {
    _ = rule;
    return thematicBreakHeight(.{});
}

// Monotonic descending heading scale relative to the body font size. The
// previous scale was buggy: H3 (1.20) exceeded H2 (1.08), and H4–H6 all
// ended up *larger* than H3 via the `@max(base*X, heading*Y)` fallback. The
// new scale is a clean h1 > h2 > h3 > h4 > h5 > h6 > body curve with enough
// separation between adjacent levels to read as real hierarchy.
fn headingScale(style: TextStyle) f32 {
    return switch (style) {
        .heading_1 => 1.50,
        .heading_2 => 1.30,
        .heading_3 => 1.15,
        .heading_4 => 1.05,
        .heading_5 => 0.98,
        .heading_6 => 0.92,
        else => 1.0,
    };
}

fn textBlockFontSpec(style: TextStyle, options: RenderOptions) FontSpec {
    return switch (style) {
        .paragraph, .quote => .{},
        else => .{ .size = options.base_font_size * headingScale(style) },
    };
}

fn textBlockFontSpecWithOptions(style: TextStyle, options: RenderOptions) FontSpec {
    if (style == .paragraph or style == .quote) return .{};
    const reference = options.heading_font_size orelse options.base_font_size;
    return .{ .size = reference * headingScale(style) };
}

fn inlineFontSpec(block_style: TextStyle, inline_style: InlineStyle, options: RenderOptions) FontSpec {
    const base = textBlockFontSpecWithOptions(block_style, options);
    if (inline_style.code) {
        return .{
            .size = options.code_font_size,
        };
    }
    if (inline_style.strong and inline_style.emphasis) {
        _ = options.bold_italic_font orelse options.bold_font orelse options.italic_font;
        return .{ .size = base.size };
    }
    if (inline_style.strong) {
        _ = options.bold_font;
        return .{ .size = base.size };
    }
    if (inline_style.emphasis) {
        _ = options.italic_font;
        return .{ .size = base.size };
    }
    return base;
}

fn lineHeightForSpec(spec: FontSpec, options: RenderOptions) f32 {
    return (options.line_height orelse fontSizeForSpecWithOptions(spec, options) * 1.25);
}

fn textWidthForSpec(spec: FontSpec, text: []const u8) f32 {
    return @as(f32, @floatFromInt(countColumns(text))) * glyphWidthForSpec(spec, .{});
}

fn isInlineWhitespace(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

/// Map a markdown block + inline style to the Palette FontRole that should
/// render it. Chat headings stay on the default UI face (Noto Sans, the same
/// family as body prose) so they match the surrounding chrome. Body prose
/// drops to NotoSans-Regular; strong/italic emphasis selects the matching Noto
/// weight; inline code switches to mono.
fn markdownFontRole(block_style: TextStyle, inline_style: InlineStyle) palette.FontRole {
    if (inline_style.code) return .mono;
    switch (block_style) {
        .heading_1, .heading_2, .heading_3, .heading_4, .heading_5, .heading_6 => return .ui_bold,
        else => {},
    }
    if (inline_style.strong and inline_style.emphasis) return .prose_bold_italic;
    if (inline_style.strong) return .prose_bold;
    if (inline_style.emphasis) return .prose_italic;
    return .prose;
}

fn inlineTextColor(base_color: [4]f32, style: InlineStyle) [4]f32 {
    var color = base_color;
    if (style.code) color = theme.md.inline_code;
    if (style.link) color = theme.md.link;
    if (style.emphasis and !style.code) color = lighten(color, 0.08);
    if (style.strong and !style.code) color = lighten(color, 0.12);
    return color;
}

fn textBlockColor(style: TextStyle) [4]f32 {
    return switch (style) {
        .paragraph => theme.md.text_body,
        .heading_1 => theme.md.text_h1,
        .heading_2 => theme.md.text_h2,
        .heading_3 => theme.md.text_h3,
        .heading_4, .heading_5, .heading_6 => theme.md.text_h4_h6,
        .quote => theme.md.text_quote,
    };
}

fn indentWidth(level: usize) f32 {
    return @as(f32, @floatFromInt(level)) * 30.0;
}

fn blankBlockHeight(options: RenderOptions) f32 {
    return @max(defaultLineHeight(options) * MarkdownMetrics.blank_block_ratio, MarkdownMetrics.blank_block_min);
}

fn blockGap(options: RenderOptions) f32 {
    // Paragraph↔heading, paragraph↔list-loose, paragraph↔code-fence transitions.
    // Tight list items still use compactBlockGap; bumping this only affects
    // breathing room around real section breaks.
    return @max(defaultLineHeight(options) * MarkdownMetrics.block_gap_ratio, MarkdownMetrics.block_gap_min);
}

fn compactBlockGap(options: RenderOptions) f32 {
    return @max(defaultLineHeight(options) * MarkdownMetrics.compact_block_gap_ratio, MarkdownMetrics.compact_block_gap_min);
}

fn thematicBreakHeight(options: RenderOptions) f32 {
    return @max(defaultLineHeight(options) * MarkdownMetrics.thematic_break_ratio, MarkdownMetrics.thematic_break_min);
}

fn minimumCodeBlockWidth(options: RenderOptions) f32 {
    return @max(defaultLineHeight(options) * MarkdownMetrics.min_code_block_width_ratio, MarkdownMetrics.min_code_block_width_floor);
}

fn codeBlockPaddingX(options: RenderOptions) f32 {
    return @max(defaultLineHeight(options) * MarkdownMetrics.code_block_pad_x_ratio, MarkdownMetrics.code_block_pad_x_min);
}

fn codeBlockPaddingY(options: RenderOptions) f32 {
    return @max(defaultLineHeight(options) * MarkdownMetrics.code_block_pad_y_ratio, MarkdownMetrics.code_block_pad_y_min);
}

fn codeBlockRounding(options: RenderOptions) f32 {
    return @max(defaultLineHeight(options) * MarkdownMetrics.code_block_rounding_ratio, MarkdownMetrics.code_block_rounding_min);
}

/// Stable identity for a fenced code block across frames so we can show a
/// transient "Copied" label on the most recently clicked block while the
/// transcript re-renders at 60 Hz.
fn codeCopySourceIdentity(block: FencedCodeView) u64 {
    var hasher = std.hash.Wyhash.init(0);
    for (block.lines, 0..) |line, i| {
        if (i > 0) hasher.update("\n");
        hasher.update(line.text);
    }
    return hasher.final();
}

fn queueCodeCopyButton(
    context: *PaletteRenderContext,
    block: FencedCodeView,
    block_rect: palette.Rect,
    options: RenderOptions,
) void {
    const recorder = context.code_copy_recorder orelse return;

    const identity = codeCopySourceIdentity(block);
    const is_recent = recorder.recent_active and recorder.recent_identity == identity;

    // Nerd Font Symbols glyphs: codicon-copy (U+EBCC) and codicon-check (U+EAB2).
    const glyph: []const u8 = if (is_recent) "\u{eab2}" else "\u{ebcc}";
    const icon_size = options.base_font_size * 0.95;
    const pad: f32 = @max(icon_size * 0.30, 5.0);
    const btn_size = icon_size + pad * 2.0;
    const margin = @max(codeBlockPaddingY(options) * 0.5, 5.0);
    const btn_x = block_rect.x + block_rect.w - btn_size - margin;
    const btn_y = block_rect.y + margin;
    const btn_rect: palette.Rect = .{ .x = btn_x, .y = btn_y, .w = btn_size, .h = btn_size };
    const visible_btn_rect = visibleClipRect(context.clip, btn_rect) orelse return;

    const mx = context.mouse_pos[0];
    const my = context.mouse_pos[1];
    const hovered = mx >= visible_btn_rect.x and mx <= visible_btn_rect.x + visible_btn_rect.w and
        my >= visible_btn_rect.y and my <= visible_btn_rect.y + visible_btn_rect.h;

    const bg_color = if (is_recent)
        paletteColor(theme.md.copy_bg_recent)
    else if (hovered)
        paletteColor(theme.md.copy_bg_hover)
    else
        paletteColor(theme.md.copy_bg_idle);
    queuePaletteRoundedRect(context, btn_rect, bg_color, @max(icon_size * 0.32, 4.0));

    const glyph_color = if (is_recent)
        paletteColor(theme.md.copy_glyph_recent)
    else if (hovered)
        paletteColor(theme.md.copy_glyph_hover)
    else
        paletteColor(theme.md.copy_glyph_idle);
    queuePaletteRoleText(context, .{
        .x = btn_x + pad,
        .y = btn_y + pad - icon_size * 0.05,
        .w = icon_size,
        .h = icon_size + icon_size * 0.1,
    }, glyph, glyph_color, icon_size, .icon, context.clip);

    const payload_start = context.frame_text.items.len;
    for (block.lines, 0..) |line, i| {
        if (i > 0) context.frame_text.append(context.allocator, '\n') catch return;
        context.frame_text.appendSlice(context.allocator, line.text) catch return;
    }
    const payload_len = context.frame_text.items.len - payload_start;

    recorder.push_fn(recorder.context, .{
        .rect = visible_btn_rect,
        .payload_offset = payload_start,
        .payload_len = payload_len,
        .identity = identity,
    });
}

/// Inner width available to code text after `pad_x` on each side.
fn codeBlockTextWidth(available_width: f32, options: RenderOptions) f32 {
    const indent_w = 0.0; // caller already subtracts indent before passing
    const usable = @max(available_width - indent_w, minimumCodeBlockWidth(options));
    return @max(usable - codeBlockPaddingX(options) * 2.0, 1.0);
}

/// Mono char width at the current code font size. JetBrainsMono is monospaced
/// so a single 'M' advance is representative.
fn codeCharWidth(options: RenderOptions) f32 {
    return text_measure.textWidth(.mono, codeFontSize(options), "M");
}

/// Number of visual rows a single logical code line occupies after soft-wrap.
/// Uses byte count as a proxy for char count — fine for ASCII/UTF-8 code;
/// breaks slightly for multi-byte glyphs in code but those are rare.
fn codeLineVisualRows(text: []const u8, text_width: f32, char_width: f32) usize {
    if (text.len == 0) return 1;
    if (text_width <= 0.0 or char_width <= 0.0) return 1;
    const chars_per_row_f = @floor(text_width / char_width);
    if (chars_per_row_f < 1.0) return text.len;
    const chars_per_row: usize = @intFromFloat(chars_per_row_f);
    return @max(1, (text.len + chars_per_row - 1) / chars_per_row);
}

fn codeBlockTotalRows(block: FencedCodeView, text_width: f32, char_width: f32) usize {
    var rows: usize = 0;
    for (block.lines) |line| rows += codeLineVisualRows(line.text, text_width, char_width);
    return @max(rows, 1);
}

fn codeBlockHeight(block: FencedCodeView, line_height: f32, pad_y: f32, text_width: f32, char_width: f32) f32 {
    return pad_y * 2.0 + line_height * @as(f32, @floatFromInt(codeBlockTotalRows(block, text_width, char_width)));
}

fn advancePaletteCursor(context: *PaletteRenderContext, height: f32) void {
    context.cursor.y += height;
    context.cursor.h = @max(context.cursor.h, height);
}

fn queuePaletteRect(context: *PaletteRenderContext, rect: palette.Rect, color: palette.Color) void {
    if (context.clip) |clip| {
        if (visibleClipRect(clip, rect) == null) return;
        context.batch.rectClipped(context.allocator, rect, color, clip) catch {};
    } else {
        context.batch.rect(context.allocator, rect, color) catch {};
    }
}

fn queuePaletteRoundedRect(context: *PaletteRenderContext, rect: palette.Rect, color: palette.Color, radius: f32) void {
    if (context.clip) |clip| {
        if (visibleClipRect(clip, rect) == null) return;
        context.batch.roundedRectClipped(context.allocator, rect, color, radius, clip) catch {};
    } else {
        context.batch.roundedRect(context.allocator, rect, color, radius) catch {};
    }
}

fn visibleClipRect(parent: ?palette.Rect, child: palette.Rect) ?palette.Rect {
    const clipped = intersectClipRect(parent, child) orelse return child;
    if (clipped.w <= 0.0 or clipped.h <= 0.0) return null;
    return clipped;
}

/// Rounded frame without `rectBorder` (axis-aligned quads with sharp corners on top of rounded fills).
fn queuePaletteRoundedShell(
    context: *PaletteRenderContext,
    bounds: palette.Rect,
    fill_color: palette.Color,
    border_color: palette.Color,
    radius: f32,
) void {
    const inset = @max(theme.scaledUi(1.0), 1.0);
    const inner_radius = @max(radius - inset, 0.0);
    if (context.clip) |clip| {
        context.batch.roundedRectClipped(context.allocator, bounds, border_color, radius, clip) catch {};
        if (bounds.w > inset * 2.0 and bounds.h > inset * 2.0) {
            context.batch.roundedRectClipped(context.allocator, .{
                .x = bounds.x + inset,
                .y = bounds.y + inset,
                .w = bounds.w - inset * 2.0,
                .h = bounds.h - inset * 2.0,
            }, fill_color, inner_radius, clip) catch {};
        }
    } else {
        context.batch.roundedRect(context.allocator, bounds, border_color, radius) catch {};
        if (bounds.w > inset * 2.0 and bounds.h > inset * 2.0) {
            context.batch.roundedRect(context.allocator, .{
                .x = bounds.x + inset,
                .y = bounds.y + inset,
                .w = bounds.w - inset * 2.0,
                .h = bounds.h - inset * 2.0,
            }, fill_color, inner_radius) catch {};
        }
    }
}

fn queuePaletteText(context: *PaletteRenderContext, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: ?palette.Rect) void {
    // Fully clipped lines draw nothing; skip the batch command so a tall body
    // scrolled mostly offscreen does not pay per-line text cost every frame.
    if (visibleClipRect(clip, rect) == null) return;
    const stable = stablePaletteText(context, value) catch return;
    context.batch.fixedText(
        context.allocator,
        rect,
        stable,
        color,
        font_size,
        clip,
        .{},
        font_size * 0.55,
        font_size * 1.25,
        false,
    ) catch {};
}

fn queuePaletteRoleText(
    context: *PaletteRenderContext,
    rect: palette.Rect,
    value: []const u8,
    color: palette.Color,
    font_size: f32,
    font_role: palette.FontRole,
    clip: ?palette.Rect,
) void {
    // Fully clipped lines draw nothing; skip the batch command so a tall body
    // scrolled mostly offscreen does not pay per-line text cost every frame.
    if (visibleClipRect(clip, rect) == null) return;
    const stable = stablePaletteText(context, value) catch return;
    // Palette renders `.mono` text through fixed cells; use the measured mono
    // advance so code layout and glyph placement do not drift apart.
    if (font_role == .mono) {
        context.batch.fixedRoleText(
            context.allocator,
            rect,
            stable,
            color,
            font_size,
            .mono,
            null,
            clip,
            .{},
            monoGlyphWidth(font_size),
            @max(rect.h, font_size * 1.25),
            false,
        ) catch {};
        return;
    }
    context.batch.roleText(
        context.allocator,
        rect,
        stable,
        color,
        font_size,
        font_role,
        null,
        clip,
    ) catch {};
}

fn monoGlyphWidth(font_size: f32) f32 {
    return @max(text_measure.textWidth(.mono, font_size, "M"), font_size * 0.45);
}

fn stablePaletteText(context: *PaletteRenderContext, value: []const u8) ![]const u8 {
    return try context.text_arena.allocator().dupe(u8, value);
}

fn paletteColor(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn defaultLineHeight(options: RenderOptions) f32 {
    return options.line_height orelse options.base_font_size * 1.25;
}

fn codeFontSize(options: RenderOptions) f32 {
    return options.code_font_size orelse options.base_font_size * 0.92;
}

fn codeLineHeight(options: RenderOptions) f32 {
    return (options.code_font_size orelse options.base_font_size * 0.92) * 1.25;
}

fn fontSizeForSpecWithOptions(spec: FontSpec, options: RenderOptions) f32 {
    return spec.size orelse options.base_font_size;
}

fn glyphWidthForSpec(spec: FontSpec, options: RenderOptions) f32 {
    return fontSizeForSpecWithOptions(spec, options) * 0.55;
}

fn codeTokenColor(kind: zig_dif.TokenKind) [4]f32 {
    return switch (kind) {
        .plain => theme.md.tok_plain,
        .comment => theme.md.tok_comment,
        .string => theme.md.tok_string,
        .number => theme.md.tok_number,
        .keyword => theme.md.tok_keyword,
        .type_name => theme.md.tok_type,
        .function_name => theme.md.tok_function,
        .property_name => theme.md.tok_property,
        .variable_name => theme.md.tok_variable,
        .constant_name => theme.md.tok_constant,
        .operator, .punctuation => theme.md.tok_punct,
    };
}

fn lighten(color: [4]f32, amount: f32) [4]f32 {
    return .{
        @min(color[0] + amount, 1.0),
        @min(color[1] + amount, 1.0),
        @min(color[2] + amount, 1.0),
        color[3],
    };
}

test "builds a body view with headings lists and fenced code" {
    const allocator = std.testing.allocator;
    const source =
        \\## Review
        \\
        \\- first item
        \\- second item with **bold** and *soft*
        \\
        \\```ts
        \\const result = reviewCampaign(csvPath);
        \\```
    ;

    var body = try buildBodyView(allocator, source);
    defer body.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 6), body.blockCount());
    try std.testing.expectEqual(BlockKind.text, body.blockAt(0).kind());
    try std.testing.expectEqual(BlockKind.blank, body.blockAt(1).kind());
    try std.testing.expectEqual(BlockKind.text, body.blockAt(2).kind());
    try std.testing.expectEqual(BlockKind.text, body.blockAt(3).kind());
    try std.testing.expectEqual(BlockKind.blank, body.blockAt(4).kind());
    try std.testing.expectEqual(BlockKind.fenced_code, body.blockAt(5).kind());

    switch (body.blockAt(0)) {
        .text => |text| {
            try std.testing.expectEqual(TextStyle.heading_2, text.style);
            try std.testing.expectEqualStrings("Review", text.text);
        },
        else => unreachable,
    }

    switch (body.blockAt(2)) {
        .text => |text| try std.testing.expectEqualStrings("•  first item", text.text),
        else => unreachable,
    }

    switch (body.blockAt(3)) {
        .text => |text| {
            try std.testing.expectEqualStrings("•  second item with bold and soft", text.text);

            var found_bold = false;
            var found_soft = false;
            for (text.runs) |run| switch (run) {
                .text => |span| {
                    const slice = text.text[span.start..span.end];
                    if (std.mem.eql(u8, slice, "bold")) {
                        found_bold = true;
                        try std.testing.expect(span.style.strong);
                    }
                    if (std.mem.eql(u8, slice, "soft")) {
                        found_soft = true;
                        try std.testing.expect(span.style.emphasis);
                    }
                },
                else => {},
            };
            try std.testing.expect(found_bold);
            try std.testing.expect(found_soft);
        },
        else => unreachable,
    }

    switch (body.blockAt(5)) {
        .fenced_code => |code| {
            try std.testing.expectEqual(zig_dif.Language.typescript, code.language);
            try std.testing.expectEqual(@as(usize, 1), code.lines.len);
            try std.testing.expectEqualStrings("const result = reviewCampaign(csvPath);", code.lines[0].text);
        },
        else => unreachable,
    }
}

test "preserves links and inline code runs" {
    const allocator = std.testing.allocator;
    const source = "Use `npm run check` and visit [docs](https://example.com).";

    var body = try buildBodyView(allocator, source);
    defer body.deinit(allocator);

    switch (body.blockAt(0)) {
        .text => |text| {
            var found_code = false;
            var found_link = false;
            for (text.runs) |run| switch (run) {
                .text => |span| {
                    const slice = text.text[span.start..span.end];
                    if (std.mem.eql(u8, slice, "npm run check")) {
                        found_code = true;
                        try std.testing.expect(span.style.code);
                    }
                    if (std.mem.eql(u8, slice, "docs")) {
                        found_link = true;
                        try std.testing.expect(span.style.link);
                        try std.testing.expectEqualStrings("https://example.com", span.href.?);
                    }
                },
                else => {},
            };
            try std.testing.expect(found_code);
            try std.testing.expect(found_link);
        },
        else => unreachable,
    }
}

fn expectInlineCodeHref(source: []const u8, code: []const u8, expected_href: ?[]const u8) !void {
    const allocator = std.testing.allocator;
    var body = try buildBodyView(allocator, source);
    defer body.deinit(allocator);
    const text = switch (body.blockAt(0)) {
        .text => |text| text,
        else => return error.TestUnexpectedResult,
    };
    for (text.runs) |run| switch (run) {
        .text => |span| if (std.mem.eql(u8, text.text[span.start..span.end], code)) {
            try std.testing.expect(span.style.code);
            try std.testing.expectEqual(expected_href != null, span.style.link);
            if (expected_href) |href| try std.testing.expectEqualStrings(href, span.href.?) else try std.testing.expect(span.href == null);
            return;
        },
        else => {},
    };
    return error.TestUnexpectedResult;
}

test "inline code file paths become file links" {
    const screenshot = "/home/u/mockups/companions-ui-mockup-v3.png";
    try expectInlineCodeHref("Screenshot: `" ++ screenshot ++ "`", screenshot, screenshot);
    try expectInlineCodeHref("See `/src/main.zig:10-20`.", "/src/main.zig:10-20", "/src/main.zig:10");
    try expectInlineCodeHref("in `./src/main.zig:42`", "./src/main.zig:42", "src/main.zig:42");
    try expectInlineCodeHref("in `gliff-android/artifacts/promo/sigil-promo.mp4`", "gliff-android/artifacts/promo/sigil-promo.mp4", "gliff-android/artifacts/promo/sigil-promo.mp4");
    // A code span inside a markdown link keeps the link's own destination.
    try expectInlineCodeHref("[`a/b.zig`](/x/y.zig)", "a/b.zig", "/x/y.zig");
    for ([_][]const u8{ "ls -la", "/usr/bin/env", "/bin/cat /tmp/a.txt", "render.py", "origin/master", "../up.txt", "~/x.txt", "https://x.io/a.js", "/api/file.json" }) |code| {
        var buf: [64]u8 = undefined;
        try expectInlineCodeHref(try std.fmt.bufPrint(&buf, "`{s}`", .{code}), code, null);
    }
}

test "double click selection expands to a code word on raw lines" {
    const allocator = std.testing.allocator;
    const line = "const answer = 42;";
    const selection = selectionRangeForRawLine(allocator, 3, line, countColumns(line), 7, 2).?;

    try std.testing.expectEqual(@as(usize, 3), selection.anchor.line_index);
    try std.testing.expectEqualStrings("answer", sliceForColumns(line, selection.anchor.column, selection.focus.column));
}

fn expectWholeBodyCopy(source: []const u8, plain: bool, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    var body = if (plain)
        try buildPlainBodyView(allocator, source)
    else
        try buildBodyView(allocator, source);
    defer body.deinit(allocator);

    const options: RenderOptions = .{ .base_font_size = 16.0, .line_height = 22.0 };
    const last = try lastSelectablePointInBody(allocator, body, 600.0, options);
    var batch: palette.RenderBatch = .{};
    defer batch.deinit(allocator);
    var frame_text: std.ArrayList(u8) = .empty;
    defer frame_text.deinit(allocator);
    var text_arena = std.heap.ArenaAllocator.init(allocator);
    defer text_arena.deinit();
    var context: PaletteRenderContext = .{
        .allocator = allocator,
        .batch = &batch,
        .frame_text = &frame_text,
        .text_arena = &text_arena,
        .cursor = .{ .x = 0.0, .y = 0.0, .w = 600.0, .h = 400.0 },
        .available_width = 600.0,
    };
    var output = renderSelectablePaletteBody(
        &context,
        allocator,
        body,
        options,
        .{ .anchor = .{ .line_index = 0, .column = 0 }, .focus = last },
        true,
    );
    defer output.deinit(allocator);
    try std.testing.expectEqualStrings(expected, std.mem.sliceTo(output.copied_text.?, 0));
}

test "assistant markdown selection copies rendered text" {
    try expectWholeBodyCopy("Selectable **assistant** text.", false, "Selectable assistant text.");
}

test "selectable text extent matches the selectable lines hit testing builds" {
    const allocator = std.testing.allocator;
    var view = try buildBodyView(
        allocator,
        "# Heading\n\nA paragraph long enough to wrap across several visual lines with **bold**, `code`, and a [link](https://example.com) inside.\n\n- item one\n- item two that also wraps when the column is narrow enough\n\n> quoted text\n\n",
    );
    defer view.deinit(allocator);
    const options: RenderOptions = .{};
    for ([_]f32{ 80.0, 240.0, 900.0 }) |width| {
        for (view.blocks) |block| {
            const text_block = switch (block) {
                .text => |value| value,
                else => continue,
            };
            const lines = try buildSelectableTextLines(allocator, text_block, width, options);
            defer deinitSelectableLines(allocator, lines);
            var bottom: f32 = 0.0;
            for (lines) |line| bottom = @max(bottom, line.y + line.height);
            const extent = selectableTextBlockExtent(text_block, width, options);
            try std.testing.expectEqual(lines.len, extent.lines);
            try std.testing.expectApproxEqAbs(bottom, extent.height, 0.001);
        }
    }
}

test "markdown mention tokens absorb leading @ and render clean clickable @Title links" {
    const allocator = std.testing.allocator;
    var view = try buildBodyView(
        allocator,
        "Ask @[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=ct_1&host=rt_mac) about @[\\[WIP\\] Fix pins](chat:ws_2/th_9?host=rt_mac) today.",
    );
    defer view.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), view.blocks.len);
    const block = view.blocks[0].text;
    try std.testing.expectEqualStrings("Ask @Moss about @[WIP] Fix pins today.", block.text);
    try std.testing.expect(std.mem.indexOf(u8, block.text, "companion:") == null);
    try std.testing.expect(std.mem.indexOf(u8, block.text, "chat:") == null);

    var mention_links: usize = 0;
    for (block.runs) |run| {
        switch (run) {
            .text => |tr| {
                if (tr.href) |href| {
                    try std.testing.expect(tr.style.link);
                    const slice = block.text[tr.start..tr.end];
                    if (std.mem.startsWith(u8, href, "companion:")) {
                        try std.testing.expectEqualStrings("@Moss", slice);
                        mention_links += 1;
                    } else if (std.mem.startsWith(u8, href, "chat:")) {
                        try std.testing.expectEqualStrings("@[WIP] Fix pins", slice);
                        mention_links += 1;
                    }
                }
            },
            .line_break => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 2), mention_links);
}

test "wrapped selectable code lines split on UTF-8 codepoints to match renderer" {
    const allocator = std.testing.allocator;
    const options: RenderOptions = .{};
    const char_w = codeCharWidth(options);
    // Width for exactly 3 character columns.
    const wrap_width = char_w * 3.0 + 0.1;

    var view = try buildBodyView(allocator, "```\naé😀bc\n```");
    defer view.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), view.blocks.len);
    const block = view.blocks[0].fenced_code;

    const lines = try buildSelectableCodeLinesWithWrap(allocator, block, options, wrap_width);
    defer deinitSelectableCodeLines(allocator, lines);

    try std.testing.expectEqual(@as(usize, 1), lines.len);
    var row0: std.ArrayList(u8) = .empty;
    defer row0.deinit(allocator);
    var row1: std.ArrayList(u8) = .empty;
    defer row1.deinit(allocator);
    var expected_col: usize = 0;
    for (lines[0].chunks) |chunk| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(chunk.text));
        try std.testing.expectEqual(expected_col, chunk.start_column);
        expected_col = chunk.end_column;
        if (chunk.y_offset == 0.0) {
            try row0.appendSlice(allocator, chunk.text);
        } else {
            try row1.appendSlice(allocator, chunk.text);
        }
    }
    try std.testing.expectEqual(@as(usize, 5), expected_col);
    try std.testing.expectEqualStrings("aé😀", row0.items);
    try std.testing.expectEqualStrings("bc", row1.items);
}

test "hitTestLinkPaletteBody aligns link hits inside and below blockquotes" {
    const allocator = std.testing.allocator;
    const options: RenderOptions = .{};
    const body: palette.Rect = .{ .x = 20.0, .y = 10.0, .w = 400.0, .h = 0.0 };

    var view = try buildBodyView(allocator, "> [quote link](https://example.com/q)\n\n[after link](https://example.com/a)");
    defer view.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), view.blocks.len);

    const quote_block = view.blocks[0].text;
    const frame = textBlockFrame(quote_block, body.w, options);
    try std.testing.expect(frame.offset_x > 1.0);
    try std.testing.expect(frame.extra_height > 0.0);

    // Left chrome padding before the quote text must not hit the link.
    try std.testing.expect(hitTestLinkPaletteBody(view, options, body, body.w, body.x + frame.offset_x - 2.0, body.y + frame.offset_y + 2.0) == null);

    // Inside the framed quote text hits the quote link.
    const quote_hit = hitTestLinkPaletteBody(view, options, body, body.w, body.x + frame.offset_x + 4.0, body.y + frame.offset_y + 29.0);
    try std.testing.expect(quote_hit != null);
    try std.testing.expectEqualStrings("https://example.com/q", quote_hit.?.href);

    // The link below the blockquote is offset by the quote's full framed height.
    const quote_h = measureTextBlockHeight(quote_block, body.w, options);
    const after_y = body.y + quote_h + blankBlockHeight(options);
    const after_hit = hitTestLinkPaletteBody(view, options, body, body.w, body.x + 4.0, after_y + 29.0);
    try std.testing.expect(after_hit != null);
    try std.testing.expectEqualStrings("https://example.com/a", after_hit.?.href);
}
