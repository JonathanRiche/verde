//! File viewer tabs (`WorkspacePaneRef.file`): opening/focusing tabs and
//! loading their contents through the daemon (`workspace.files.list` for the
//! workspace roots, `workspace.files.read` for a file).
//!
//! The pane persists an absolute path. On load it maps that path onto the
//! longest matching workspace root (home + verde.toml folders, cached per
//! workspace) and reads `(root id, relative path)`, so the daemon stays the
//! only party deciding what is readable.
//!
//! IO runs on short-lived worker threads (one per call). Finished calls are
//! drained on the UI thread by `pollFileViewer`; workers wake the loop with
//! `loop_wakeup.notify()`. Text is split into lines, tab-expanded, and
//! syntax-tokenized on the worker; images are decoded there too, and only
//! the GPU upload happens on the UI thread.
//!
//! AppState API (`self` is `*AppState`):
//! - `openFileInViewer(abs_path)`: focus the tab already showing `abs_path`,
//!   or open a new file tab. Paths outside every root get a notice instead.
//! - `openSkillInViewer(target)`: a skill a chat opened, read-only through
//!   `chat.skill.read` on that chat's host (never from the local disk).
//! - `openFileInSidePanel(abs_path)`: the same as a tab in the focused tab's
//!   side panel (a docked file pane; see `side_panel_controller`).
//! - `fileViewerDocument(pane_id)`: per-pane document, created (and its load
//!   started) on first use. `null` only when the pane is not a file pane.
//! - `reloadFileViewerDocument(pane_id)`, `focusFilePane()`,
//!   `pollFileViewer()`, `fileViewerRoots()`.
//! - Side panel Files explorer (`state/file_explorer.zig` model):
//!   `fileExplorer()`, `fileExplorerSetExpanded(key, bool)`,
//!   `fileExplorerRefresh()`, `fileExplorerSetQuery(query)`,
//!   `fileExplorerOpen(root_index, rel)`.

const std = @import("std");
const builtin = @import("builtin");

const palette = @import("palette");
const loop_wakeup = @import("loop_wakeup");
const headless = @import("headless");
const zig_dif = @import("zig_dif");
const daemon_client = @import("../daemon/client.zig");
const utils = @import("../utils.zig");
const platform_runtime = @import("platform_runtime");
const stb_image = @import("../media/stb_image.zig");
const workspace_layout = @import("workspace_layout.zig");
const chat_types = @import("chat_types.zig");
const ui_types = @import("ui_types.zig");
const chat_markdown = @import("../ui/chat_markdown.zig");
const file_explorer = @import("file_explorer.zig");
const skill_uses = @import("skill_uses.zig");
const runtime_service = @import("../runtime/service.zig");
const daemon_features = @import("../daemon/features.zig");
const workspace_tabs = @import("workspace_tabs.zig");
pub const file_editor = @import("file_editor.zig");

const proto = headless.workspace_files_protocol;
const page = std.heap.page_allocator;
const log = std.log.scoped(.file_viewer);

const WorkspacePaneId = workspace_layout.WorkspacePaneId;
pub const Root = proto.Root;
pub const ContentKind = proto.ContentKind;
/// Kind implied by the file name; `.external` files have no in-app view.
pub const kindForPath = proto.kindForPath;

const ROOTS_TIMEOUT_MS: u32 = 10_000;
const LIST_TIMEOUT_MS: u32 = 10_000;
const SEARCH_TIMEOUT_MS: u32 = 10_000;
/// Filter keystrokes settle this long before a search request.
const SEARCH_DEBOUNCE_MS: i64 = 150;
/// The explorer re-lists its expanded folders when it reappears after
/// being hidden this long.
const EXPLORER_STALE_MS: i64 = 1500;
const READ_TIMEOUT_MS: u32 = 20_000;
const WRITE_TIMEOUT_MS: u32 = 20_000;
/// Unsaved edits are written to a draft file once typing pauses this long.
const DRAFT_DEBOUNCE_MS: i64 = 700;
/// Text bytes requested per file; the daemon truncates beyond this.
pub const TEXT_LIMIT_BYTES: u64 = proto.DEFAULT_TEXT_BYTES;
pub const IMAGE_LIMIT_BYTES: u64 = proto.DEFAULT_IMAGE_BYTES;
/// Largest image edge uploaded as a texture.
pub const MAX_IMAGE_EDGE: i32 = 8192;
/// Lines longer than this (display bytes) are drawn without highlighting.
const MAX_HIGHLIGHT_LINE_BYTES: usize = 1000;
pub const TAB_WIDTH: usize = 4;
/// A tab that has not been drawn for this long reloads when it reappears,
/// so files agents edited in the background are current when looked at.
pub const STALE_RELOAD_MS: i64 = 1500;

// ------------------------------------------------------------------
// Pure helpers (unit tested)
// ------------------------------------------------------------------

pub const Located = struct {
    root: Root,
    /// Root-relative, '/'-separated; "" for the root itself.
    relative: []const u8,
};

/// Maps an absolute path onto the root with the longest matching `path`.
pub fn locate(roots: []const Root, abs_path: []const u8) ?Located {
    var best: ?Located = null;
    for (roots) |root| {
        const base = std.mem.trimEnd(u8, root.path, "/");
        if (!std.mem.startsWith(u8, abs_path, base)) continue;
        const rest = abs_path[base.len..];
        if (rest.len > 0 and rest[0] != '/') continue;
        if (best) |current| {
            if (std.mem.trimEnd(u8, current.root.path, "/").len >= base.len) continue;
        }
        best = .{ .root = root, .relative = std.mem.trim(u8, rest, "/") };
    }
    return best;
}

/// Path shown to agents and in headers: bare for the home root, else
/// prefixed with the root's folder name (matches web/mobile).
pub fn displayPath(allocator: std.mem.Allocator, root_id: []const u8, root_name: []const u8, relative: []const u8) ![]u8 {
    if (std.mem.eql(u8, root_id, proto.HOME_ROOT_ID) or root_name.len == 0) return allocator.dupe(u8, relative);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ root_name, relative });
}

pub const Line = struct {
    /// Byte span of the source line (without its newline / CR).
    start: u32,
    len: u32,
    /// Tab-expanded text the viewer draws; slices `TextModel.text` when the
    /// line has no tabs.
    display: []const u8,
    token_start: u32 = 0,
    token_count: u32 = 0,
    /// Display columns (codepoints).
    cols: u32 = 0,
};

pub const TextModel = struct {
    lines: []const Line = &.{},
    tokens: []const zig_dif.Token = &.{},
    max_cols: u32 = 0,
    highlighted: bool = false,
};

/// Highlighting language for a file name; null draws plain monochrome text.
pub fn highlightLanguage(name: []const u8) ?zig_dif.Language {
    var buffer: [16]u8 = undefined;
    return zig_dif.syntax.languageForExtension(proto.extension(name, &buffer));
}

/// Splits `text` into lines (a final newline does not add an empty line),
/// expands tabs, and tokenizes when `language` is set.
pub fn buildTextModel(allocator: std.mem.Allocator, text: []const u8, language: ?zig_dif.Language) !TextModel {
    var lines: std.ArrayList(Line) = .empty;
    var tokens: std.ArrayList(zig_dif.Token) = .empty;
    var tokenizer: ?zig_dif.syntax.Tokenizer = if (language) |lang| .init(lang) else null;
    defer if (tokenizer) |*value| value.deinit();
    var max_cols: u32 = 0;
    var start: usize = 0;
    while (start < text.len) {
        const newline = std.mem.indexOfScalarPos(u8, text, start, '\n');
        const end = newline orelse text.len;
        var source = text[start..end];
        if (source.len > 0 and source[source.len - 1] == '\r') source = source[0 .. source.len - 1];
        const display = try expandTabs(allocator, source);
        var line: Line = .{
            .start = @intCast(start),
            .len = @intCast(source.len),
            .display = display,
            .cols = @intCast(std.unicode.utf8CountCodepoints(display) catch display.len),
        };
        max_cols = @max(max_cols, line.cols);
        if (tokenizer) |*value| {
            line.token_start = @intCast(tokens.items.len);
            if (display.len <= MAX_HIGHLIGHT_LINE_BYTES) {
                const line_tokens = try value.tokenizeLine(allocator, display);
                try tokens.appendSlice(allocator, line_tokens);
                line.token_count = @intCast(line_tokens.len);
            } else if (display.len > 0) {
                try tokens.append(allocator, .{ .kind = .plain, .text = display });
                line.token_count = 1;
            }
        }
        try lines.append(allocator, line);
        start = (newline orelse break) + 1;
    }
    return .{
        .lines = try lines.toOwnedSlice(allocator),
        .tokens = try tokens.toOwnedSlice(allocator),
        .max_cols = max_cols,
        .highlighted = tokenizer != null,
    };
}

fn expandTabs(allocator: std.mem.Allocator, source: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, source, '\t') == null) return source;
    var out: std.ArrayList(u8) = .empty;
    var col: usize = 0;
    for (source) |byte| {
        if (byte == '\t') {
            const spaces = TAB_WIDTH - (col % TAB_WIDTH);
            try out.appendNTimes(allocator, ' ', spaces);
            col += spaces;
            continue;
        }
        try out.append(allocator, byte);
        // Count codepoints, not continuation bytes.
        if (byte & 0xC0 != 0x80) col += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Source text of lines `first..last` (inclusive, 0-based) joined by '\n'.
pub fn sourceForLines(text: []const u8, lines: []const Line, first: usize, last: usize) []const u8 {
    if (lines.len == 0 or first >= lines.len) return "";
    const end_line = lines[@min(last, lines.len - 1)];
    const start = lines[first].start;
    return text[start .. end_line.start + end_line.len];
}

pub fn messageForError(code: ?[]const u8, message: []const u8) []const u8 {
    const value = code orelse return if (message.len > 0) message else "Could not load this file.";
    const table = [_]struct { []const u8, []const u8 }{
        .{ proto.ERR_NOT_FOUND, "This file no longer exists." },
        .{ proto.ERR_NOT_FILE, "This path is not a regular file." },
        .{ proto.ERR_PATH_OUTSIDE_ROOTS, "This file is outside the workspace folders." },
        .{ proto.ERR_ROOT_NOT_FOUND, "This file's folder is no longer part of the workspace." },
        .{ "method_not_found", "The running Verde daemon does not support the file viewer yet. Restart it to update." },
        .{ "unknown_method", "The running Verde daemon does not support the file viewer yet. Restart it to update." },
        .{ "resource_not_found", "This workspace is not known to the Verde daemon yet." },
    };
    for (table) |entry| if (std.mem.eql(u8, value, entry[0])) return entry[1];
    return if (message.len > 0) message else "Could not load this file.";
}

// ------------------------------------------------------------------
// Worker calls
// ------------------------------------------------------------------

const CallKind = enum { roots, read, list, search, write, skill };

const METHOD_SKILL_READ = "chat.skill.read";

const Call = struct {
    kind: CallKind,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    /// Request identity, page-owned.
    workspace_id: []u8,
    pane_id: WorkspacePaneId = 0,
    path: []u8 = &.{},
    generation: u32 = 0,
    pref_path: []u8,
    params_json: []u8,
    /// Result data; adopted by the document/roots entry on success.
    arena: std.heap.ArenaAllocator = .init(page),
    err_code: ?[]const u8 = null,
    err_message: []const u8 = "",
    roots: []const Root = &.{},
    loaded: Loaded = .{},
    /// `list`: the directory's entries; `search`: matching root-relative
    /// paths (home root).
    entries: []const proto.Entry = &.{},
    search_paths: []const []const u8 = &.{},
    truncated: bool = false,
    /// `write`: the LF-normalized text being saved (page-owned) and, on
    /// success, the new content hash.
    saved_text: []u8 = &.{},
    write_sha: []const u8 = "",

    fn destroy(self: *Call) void {
        page.free(self.workspace_id);
        page.free(self.path);
        page.free(self.saved_text);
        page.free(self.pref_path);
        page.free(self.params_json);
        if (self.loaded.image) |image| image.deinit();
        self.arena.deinit();
        page.destroy(self);
    }
};

/// A finished `workspace.files.read`, prepared for drawing.
const Loaded = struct {
    name: []const u8 = "",
    kind: ContentKind = .text,
    size: u64 = 0,
    truncated: bool = false,
    mime: ?[]const u8 = null,
    text: []const u8 = "",
    model: TextModel = .{},
    image: ?stb_image.LoadedImage = null,
    image_error: ?[]const u8 = null,
    /// Hash of the whole file on complete text/markdown reads: the base a
    /// save must name.
    sha256: ?[]const u8 = null,
    /// Where a skill lives on its host; display only.
    skill_path: []const u8 = "",
};

fn workerMain(call: *Call) void {
    runCall(call);
    call.done.store(true, .release);
    loop_wakeup.notify();
}

fn runCall(call: *Call) void {
    const arena = call.arena.allocator();
    var params = std.json.parseFromSlice(std.json.Value, page, call.params_json, .{}) catch {
        call.err_message = "Could not encode the request.";
        return;
    };
    defer params.deinit();
    var transport: daemon_client.HeadlessTransport = .{
        .allocator = page,
        .pref_path = call.pref_path,
        .timeout_ms = switch (call.kind) {
            .roots => ROOTS_TIMEOUT_MS,
            .read, .skill => READ_TIMEOUT_MS,
            .list => LIST_TIMEOUT_MS,
            .search => SEARCH_TIMEOUT_MS,
            .write => WRITE_TIMEOUT_MS,
        },
    };
    var client = daemon_client.headlessClient(page, &transport);
    const method = switch (call.kind) {
        .roots, .list => proto.METHOD_LIST,
        .read => proto.METHOD_READ,
        .search => headless.store_protocol.METHOD_WORKSPACE_FILES_SEARCH,
        .write => proto.METHOD_WRITE,
        .skill => METHOD_SKILL_READ,
    };
    var parsed = client.call(method, params.value) catch {
        call.err_message = "Could not reach the Verde daemon, or it took too long to answer.";
        return;
    };
    defer parsed.deinit();
    if (parsed.response.err) |err| {
        call.err_code = arena.dupe(u8, err.code) catch null;
        call.err_message = arena.dupe(u8, err.message) catch "";
        return;
    }
    const value = parsed.response.result orelse {
        call.err_message = "The daemon returned an empty response.";
        return;
    };
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    switch (call.kind) {
        .roots => {
            const result = std.json.parseFromValueLeaky(proto.ListResult, arena, value, options) catch {
                // Typically a daemon built before these RPCs settled (roots
                // without ids); the GUI and daemon rebuild separately.
                call.err_message = "The Verde daemon answered in an older format. Rebuild and restart the daemon.";
                return;
            };
            call.roots = result.roots;
        },
        .list => {
            const result = std.json.parseFromValueLeaky(proto.ListResult, arena, value, options) catch {
                call.err_message = "The daemon returned an unexpected response.";
                return;
            };
            call.entries = result.entries;
            call.truncated = result.truncated;
        },
        .search => {
            const result = std.json.parseFromValueLeaky(SearchResult, arena, value, options) catch {
                call.err_message = "The daemon returned an unexpected response.";
                return;
            };
            // Matches are relative to the repository route; re-base them on
            // the home root when the route names a subdirectory.
            const prefix = std.mem.trim(u8, result.relative_cwd orelse "", "/");
            const paths = arena.alloc([]const u8, result.files.len) catch {
                call.err_message = "Not enough memory.";
                return;
            };
            for (result.files, paths) |file, *path| {
                path.* = if (prefix.len == 0) file.path else std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, file.path }) catch file.path;
            }
            call.search_paths = paths;
            call.truncated = result.truncated;
        },
        .read => {
            const result = std.json.parseFromValueLeaky(proto.ReadResult, arena, value, options) catch {
                call.err_message = "The daemon returned an unexpected response.";
                return;
            };
            prepareRead(call, arena, result) catch {
                call.err_message = "Not enough memory to show this file.";
            };
        },
        .write => {
            const result = std.json.parseFromValueLeaky(proto.WriteResult, arena, value, options) catch {
                call.err_message = "The daemon returned an unexpected response.";
                return;
            };
            call.write_sha = result.sha256;
        },
        .skill => call.loaded = parseSkill(arena, value) catch {
            call.err_message = "The daemon returned an unexpected response.";
            return;
        },
    }
}

/// `chat.skill.read` result as a read-only Markdown document: without a hash
/// the viewer never offers to edit it.
fn parseSkill(arena: std.mem.Allocator, value: std.json.Value) !Loaded {
    const result = try std.json.parseFromValueLeaky(struct { name: []const u8, path: []const u8 = "", content: []const u8 }, arena, value, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    return .{ .name = result.name, .kind = .markdown, .size = result.content.len, .text = result.content, .skill_path = result.path };
}

/// `workspace.files.search` result fields the explorer uses.
const SearchResult = struct {
    relative_cwd: ?[]const u8 = null,
    files: []const struct { path: []const u8 } = &.{},
    truncated: bool = false,
};

fn prepareRead(call: *Call, arena: std.mem.Allocator, result: proto.ReadResult) !void {
    var loaded: Loaded = .{
        .name = result.name,
        .kind = result.kind,
        .size = result.size,
        .truncated = result.truncated,
        .mime = result.mime,
        .sha256 = result.sha256,
    };
    switch (result.kind) {
        .text, .markdown => if (result.encoding == .utf8) {
            loaded.text = result.content;
            if (result.kind == .text) loaded.model = try buildTextModel(arena, result.content, highlightLanguage(result.name));
        },
        .image => if (result.encoding == .base64) {
            const decoder = std.base64.standard.Decoder;
            const size = decoder.calcSizeForSlice(result.content) catch {
                loaded.image_error = "The image data is corrupt.";
                call.loaded = loaded;
                return;
            };
            const bytes = try page.alloc(u8, size);
            defer page.free(bytes);
            decoder.decode(bytes, result.content) catch {
                loaded.image_error = "The image data is corrupt.";
                call.loaded = loaded;
                return;
            };
            if (stb_image.loadFromMemory(bytes)) |image| {
                if (image.width <= 0 or image.height <= 0 or image.width > MAX_IMAGE_EDGE or image.height > MAX_IMAGE_EDGE) {
                    image.deinit();
                    loaded.image_error = "This image is too large to preview.";
                } else loaded.image = image;
            } else |_| loaded.image_error = "This image format cannot be previewed.";
        },
        .binary, .external, .too_large => {},
    }
    call.loaded = loaded;
}

fn startCall(self: anytype, call_template: Call, params: anytype) bool {
    const state = &self.file_viewer;
    const call = page.create(Call) catch return false;
    call.* = call_template;
    call.params_json = std.json.Stringify.valueAlloc(page, params, .{ .emit_null_optional_fields = false }) catch {
        page.destroy(call);
        return false;
    };
    if (builtin.is_test and test_hold_requests) {
        // Tests: record the request instead of reaching a daemon.
        test_requests.append(page, .{ .kind = call.kind, .params_json = call.params_json }) catch {};
        call.params_json = &.{};
        call.destroy();
        return true;
    }
    call.pref_path = page.dupe(u8, self.storage.pref_path) catch {
        page.free(call.params_json);
        page.destroy(call);
        return false;
    };
    state.calls.append(page, call) catch {
        page.free(call.params_json);
        page.free(call.pref_path);
        page.destroy(call);
        return false;
    };
    call.thread = std.Thread.spawn(.{}, workerMain, .{call}) catch {
        _ = state.calls.pop();
        page.free(call.params_json);
        page.free(call.pref_path);
        page.destroy(call);
        return false;
    };
    return true;
}

// ------------------------------------------------------------------
// State
// ------------------------------------------------------------------

pub const RootsStatus = enum { loading, ready, failed };

pub const RootsEntry = struct {
    workspace_id: []u8,
    status: RootsStatus = .loading,
    arena: std.heap.ArenaAllocator = .init(page),
    roots: []const Root = &.{},
    message: []const u8 = "",

    fn deinit(self: *RootsEntry) void {
        page.free(self.workspace_id);
        self.arena.deinit();
    }
};

pub const DocumentStatus = enum { waiting_roots, loading, ready, failed };

/// Selected line range (0-based, inclusive, unordered).
pub const LineSelection = struct {
    anchor: u32,
    head: u32,

    pub fn first(self: LineSelection) u32 {
        return @min(self.anchor, self.head);
    }

    pub fn last(self: LineSelection) u32 {
        return @max(self.anchor, self.head);
    }
};

pub const Document = struct {
    workspace_id: []u8,
    pane_id: WorkspacePaneId,
    /// Absolute path, page-owned.
    path: []u8,
    status: DocumentStatus = .waiting_roots,
    /// Static or arena-owned failure text for `.failed`.
    message: []const u8 = "",
    /// Owns everything below that came from the daemon.
    arena: std.heap.ArenaAllocator = .init(page),
    root_id: []const u8 = "",
    root_name: []const u8 = "",
    relative: []const u8 = "",
    loaded: Loaded = .{},
    has_content: bool = false,
    load_generation: u32 = 0,
    loading: bool = false,
    roots_retried: bool = false,
    texture: ?ui_types.CachedImageTexture = null,
    /// Markdown view (built on first draw) and its rendered command cache,
    /// origin-relative and keyed by width + UI scale.
    markdown: ?chat_markdown.BodyView = null,
    markdown_failed: bool = false,
    md_batch: palette.RenderBatch = .{},
    md_frame_text: std.ArrayList(u8) = .empty,
    md_text_arena: std.heap.ArenaAllocator = .init(page),
    md_valid: bool = false,
    md_width: f32 = 0.0,
    md_scale: f32 = 0.0,
    md_height: f32 = 0.0,
    last_render_ms: i64 = 0,
    /// View state (drawable pixels, except `scroll_y` which lives on the pane).
    scroll_x: f32 = 0.0,
    selection: ?LineSelection = null,
    /// Inline editing: the working copy, present while the pane edits.
    edit: ?*file_editor.Buffer = null,
    /// A draft left by an earlier session was looked for.
    draft_checked: bool = false,

    fn deinit(self: *Document, app: anytype) void {
        self.dropContent(app);
        self.freeOwned(app.allocator);
    }

    fn freeOwned(self: *Document, allocator: std.mem.Allocator) void {
        if (self.edit) |buffer| buffer.destroy();
        self.edit = null;
        if (self.loaded.image) |image| image.deinit();
        self.loaded.image = null;
        if (self.markdown) |*view| view.deinit(allocator);
        self.markdown = null;
        self.md_batch.deinit(allocator);
        self.md_frame_text.deinit(allocator);
        self.md_text_arena.deinit();
        page.free(self.workspace_id);
        page.free(self.path);
        self.arena.deinit();
    }

    pub fn invalidateMarkdownCache(self: *Document) void {
        self.md_batch.clear();
        self.md_frame_text.clearRetainingCapacity();
        _ = self.md_text_arena.reset(.retain_capacity);
        self.md_valid = false;
    }

    fn dropContent(self: *Document, app: anytype) void {
        if (self.texture) |texture| app.releaseTexture(texture.texture_id);
        self.texture = null;
        if (self.loaded.image) |image| image.deinit();
        self.loaded.image = null;
        if (self.markdown) |*view| view.deinit(app.allocator);
        self.markdown = null;
        self.markdown_failed = false;
        self.invalidateMarkdownCache();
    }

    /// Display path (bare for home, "<root name>/<rel>" otherwise).
    pub fn displayPath(self: *const Document, allocator: std.mem.Allocator) ![]u8 {
        if (self.isSkill()) return allocator.dupe(u8, if (self.loaded.skill_path.len > 0) self.loaded.skill_path else self.name());
        if (self.root_id.len == 0) return allocator.dupe(u8, self.path);
        return displayPathFor(allocator, self.root_id, self.root_name, self.relative);
    }

    pub fn name(self: *const Document) []const u8 {
        return std.fs.path.basename(self.path);
    }

    /// A skill a chat opened, read through that chat: view only.
    pub fn isSkill(self: *const Document) bool {
        return skill_uses.isPanePath(self.path);
    }
};

const displayPathFor = displayPath;

pub const State = struct {
    roots: std.ArrayList(RootsEntry) = .empty,
    documents: std.ArrayList(*Document) = .empty,
    calls: std.ArrayList(*Call) = .empty,
    /// Side panel explorers, one per workspace seen.
    explorers: std.ArrayList(*file_explorer.Explorer) = .empty,
    /// File link clicked before its workspace's roots arrived (`openFileLink`).
    pending_link: ?PendingLink = null,
    /// Skill reads on paired hosts (`startSkillLoad`).
    skill_reads: std.ArrayList(SkillRead) = .empty,

    /// Joins every worker (bounded by request timeouts) and frees all data.
    /// Textures are left to the GPU teardown.
    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        for (self.calls.items) |call| {
            call.thread.join();
            call.destroy();
        }
        self.calls.deinit(page);
        for (self.roots.items) |*entry| entry.deinit();
        self.roots.deinit(page);
        for (self.documents.items) |doc| {
            doc.freeOwned(allocator);
            page.destroy(doc);
        }
        self.documents.deinit(page);
        for (self.explorers.items) |explorer| explorer.destroy();
        self.explorers.deinit(page);
        if (self.pending_link) |*link| link.deinit();
        self.pending_link = null;
        for (self.skill_reads.items) |*read| read.deinit();
        self.skill_reads.deinit(page);
    }
};

/// One skill read on a paired host. The host's request slot is shared, so it
/// may wait to be sent, and its answer is collected even when the pane that
/// asked is gone.
const SkillRead = struct {
    /// Which document asked; all page-owned.
    workspace_id: []u8,
    pane_id: WorkspacePaneId,
    path: []u8,
    generation: u32,
    since_ms: i64,
    ticket: ?runtime_service.RpcTicket = null,

    fn deinit(self: *SkillRead) void {
        page.free(self.workspace_id);
        page.free(self.path);
    }
};

pub const PendingLink = struct {
    /// Both page-owned.
    workspace_id: []u8,
    path: []u8,
    line: ?usize,

    fn deinit(self: *PendingLink) void {
        page.free(self.workspace_id);
        page.free(self.path);
    }
};

// ------------------------------------------------------------------
// AppState-facing API (self is *AppState)
// ------------------------------------------------------------------

fn selectedProjectIndex(self: anytype) ?usize {
    return self.contextWorkspaceIndex();
}

fn rootsEntry(self: anytype, workspace_id: []const u8) ?*RootsEntry {
    for (self.file_viewer.roots.items) |*entry| {
        if (std.mem.eql(u8, entry.workspace_id, workspace_id)) return entry;
    }
    return null;
}

/// Starts (or restarts) the roots fetch for a workspace.
pub fn refreshRoots(self: anytype, workspace_id: []const u8) void {
    const entry = rootsEntry(self, workspace_id) orelse blk: {
        const owned = page.dupe(u8, workspace_id) catch return;
        self.file_viewer.roots.append(page, .{ .workspace_id = owned }) catch {
            page.free(owned);
            return;
        };
        break :blk &self.file_viewer.roots.items[self.file_viewer.roots.items.len - 1];
    };
    for (self.file_viewer.calls.items) |call| {
        if (call.kind == .roots and std.mem.eql(u8, call.workspace_id, workspace_id)) return;
    }
    if (entry.status != .ready) entry.status = .loading;
    const owned_id = page.dupe(u8, workspace_id) catch return;
    if (!startCall(self, .{ .kind = .roots, .workspace_id = owned_id, .pref_path = &.{}, .params_json = &.{} }, proto.ListRequest{ .workspace_id = workspace_id })) {
        page.free(owned_id);
        entry.status = .failed;
        entry.message = "Could not start a daemon request.";
    }
}

/// Roots of the selected workspace, fetching them on first use. Empty while
/// loading.
pub fn fileViewerRoots(self: anytype) []const Root {
    const index = selectedProjectIndex(self) orelse return &.{};
    const workspace_id = self.project_controller.projects.items[index].id;
    const entry = rootsEntry(self, workspace_id) orelse {
        refreshRoots(self, workspace_id);
        return &.{};
    };
    return entry.roots;
}

pub const RootsState = struct { status: RootsStatus, message: []const u8 };

/// Fetch state of the selected workspace's roots (`fileViewerRoots` is
/// empty both while loading and after a failure).
pub fn fileViewerRootsState(self: anytype) RootsState {
    const index = selectedProjectIndex(self) orelse return .{ .status = .loading, .message = "" };
    const entry = rootsEntry(self, self.project_controller.projects.items[index].id) orelse return .{ .status = .loading, .message = "" };
    return .{ .status = entry.status, .message = entry.message };
}

/// Normalized absolute `abs_path` when the selected workspace may show it
/// (caller frees); otherwise a notice says why and this returns null.
fn viewablePath(self: anytype, project_index: usize, abs_path: []const u8) ?[]u8 {
    const normalized = std.fs.path.resolve(self.allocator, &.{abs_path}) catch return null;
    if (!std.fs.path.isAbsolute(normalized)) {
        self.allocator.free(normalized);
        self.setSidebarNotice("Only absolute file paths can be opened in the viewer.");
        return null;
    }
    const project = &self.project_controller.projects.items[project_index];
    if (rootsEntry(self, project.id)) |entry| {
        if (entry.status == .ready and locate(entry.roots, normalized) == null) {
            self.allocator.free(normalized);
            self.setSidebarNotice("That file is outside this workspace's folders.");
            return null;
        }
    } else refreshRoots(self, project.id);
    return normalized;
}

/// Opens `abs_path` as a tab in the focused tab's side panel, or shows the
/// panel tab already holding it. Without a focused tab it opens a workspace
/// file tab instead.
pub fn openFileInSidePanel(self: anytype, abs_path: []const u8) void {
    const project_index = selectedProjectIndex(self) orelse return;
    const layout = &self.project_controller.projects.items[project_index].workspace_layout;
    const tab_id = layout.focusedTabId() orelse return openFileInViewer(self, abs_path);
    const normalized = viewablePath(self, project_index, abs_path) orelse return;
    defer self.allocator.free(normalized);
    const pane_id = layout.dockedFilePaneIdForPath(tab_id, normalized) orelse
        layout.createDockedFilePane(self.allocator, tab_id, normalized) catch {
        self.setSidebarNotice("Failed to open the file viewer.");
        return;
    };
    self.showSidePanelFile(pane_id);
}

/// Where a native file open lands in the selected workspace.
pub const FileOpenPlacement = enum {
    /// The active tabspace: the pane already showing the file, else the
    /// tabspace's untouched preview pane, else a new split to the right of
    /// the focused pane. Explorer clicks and chat file links use this.
    auto,
    /// A new pane beside (right of) the focused pane, in its tabspace.
    split_right,
    /// A new pane below the focused pane, in its tabspace.
    split_down,
    /// A tabspace of its own at the end of the top bar.
    new_tab,
    /// `auto`, but the pane is kept (never a preview another open reuses):
    /// explorer double-clicks.
    keep,
};

/// Opens `abs_path` in the selected workspace's active tabspace (see
/// `FileOpenPlacement.auto`), or focuses the pane already showing it.
pub fn openFileInViewer(self: anytype, abs_path: []const u8) void {
    _ = openFilePane(self, abs_path, .auto);
}

/// `openFileInViewer` with an explicit placement.
pub fn openFileInViewerWith(self: anytype, abs_path: []const u8, placement: FileOpenPlacement) void {
    _ = openFilePane(self, abs_path, placement);
}

/// `openFileInViewer`, then scrolls to and selects 1-based `line` (when
/// given) so a `file.zig:42` link lands on line 42. False when no tab
/// opened (no workspace, or the file is outside its folders).
fn openFileInViewerAt(self: anytype, abs_path: []const u8, line: ?usize) bool {
    const pane_id = openFilePane(self, abs_path, .auto) orelse return false;
    // From a companion's chat: the tab lives in the user's own workspace.
    if (selectedProjectIndex(self)) |project_index| if (self.project_controller.selected_index != project_index) {
        self.focusWorkspaceOpenPaneFromSidebar(project_index, pane_id);
        focusFilePane(self);
    };
    const target = line orelse return true;
    // Only the text view has source lines (markdown renders, images draw).
    if (target == 0 or proto.kindForPath(abs_path) != .text) return true;
    const index: u32 = @intCast(@min(target - 1, std.math.maxInt(u32)));
    if (filePaneRef(self, pane_id)) |ref| {
        // A few lines of context above; the renderer clamps past the end.
        const context_lines: f32 = 3.0;
        ref.scroll_y = @max(@as(f32, @floatFromInt(index)) - context_lines, 0.0) * CODE_LINE_CSS;
    }
    if (fileViewerDocument(self, pane_id)) |doc| {
        doc.selection = .{ .anchor = index, .head = index };
        if (doc.edit) |buffer| buffer.moveCaretToLine(index);
    }
    self.markDirty();
    return true;
}

/// Opens a clicked file link: a viewer tab (at 1-based `line`) when the file
/// is inside the selected workspace's folders, else the system default app,
/// since the daemon only serves files inside them. Until the workspace's
/// roots arrive the choice waits (`resolvePendingLink`); a newer click
/// replaces a waiting one.
pub fn openFileLink(self: anytype, abs_path: []const u8, line: ?usize) void {
    const project_index = selectedProjectIndex(self) orelse return openPathExternally(self, abs_path);
    const workspace_id = self.project_controller.projects.items[project_index].id;
    if (rootsEntry(self, workspace_id)) |entry| {
        if (entry.status == .ready) return openFileLinkWithRoots(self, entry.roots, abs_path, line);
    }
    clearPendingLink(self);
    const owned_id = page.dupe(u8, workspace_id) catch return openPathExternally(self, abs_path);
    const owned_path = page.dupe(u8, abs_path) catch {
        page.free(owned_id);
        return openPathExternally(self, abs_path);
    };
    self.file_viewer.pending_link = .{ .workspace_id = owned_id, .path = owned_path, .line = line };
    refreshRoots(self, workspace_id);
    // The fetch could not even start: decide now rather than never.
    if (rootsEntry(self, workspace_id)) |entry| {
        if (entry.status == .failed) resolvePendingLink(self, workspace_id);
    }
}

fn openFileLinkWithRoots(self: anytype, roots: []const Root, abs_path: []const u8, line: ?usize) void {
    const normalized = std.fs.path.resolve(self.allocator, &.{abs_path}) catch return openPathExternally(self, abs_path);
    defer self.allocator.free(normalized);
    if (locate(roots, normalized) == null or !openFileInViewerAt(self, normalized, line)) {
        openPathExternally(self, normalized);
    }
}

/// Settles a link that waited for `workspace_id`'s roots.
fn resolvePendingLink(self: anytype, workspace_id: []const u8) void {
    const link = self.file_viewer.pending_link orelse return;
    if (!std.mem.eql(u8, link.workspace_id, workspace_id)) return;
    self.file_viewer.pending_link = null;
    var owned = link;
    defer owned.deinit();
    const entry = rootsEntry(self, workspace_id);
    const project_index = selectedProjectIndex(self);
    const still_selected = if (project_index) |index| std.mem.eql(u8, self.project_controller.projects.items[index].id, workspace_id) else false;
    if (entry != null and entry.?.status == .ready and still_selected) {
        openFileLinkWithRoots(self, entry.?.roots, owned.path, owned.line);
    } else {
        // Roots failed, or the user switched workspaces while they loaded.
        openPathExternally(self, owned.path);
    }
}

fn clearPendingLink(self: anytype) void {
    if (self.file_viewer.pending_link) |*link| link.deinit();
    self.file_viewer.pending_link = null;
}

/// Opens `path` with the system default application (explicit "Open
/// externally" on a file that has no pane).
pub fn openFilePathExternally(self: anytype, path: []const u8) void {
    openPathExternally(self, path);
}

/// Opens `path` with the system default application.
fn openPathExternally(self: anytype, path: []const u8) void {
    utils.openPathWithSystemHandler(self.allocator, path) catch |err| {
        log.warn("failed to open file externally: {s}", .{@errorName(err)});
        self.setSidebarNotice("Failed to open file with the system default app.");
        return;
    };
    // The external app takes focus; don't treat that as a close request.
    self.external_open_close_suppress_until_ms = platform_runtime.unixTimestampMs() + EXTERNAL_OPEN_CLOSE_SUPPRESS_MS;
    self.setSidebarNotice("Opened file with the system default app.");
}

/// Line height of the text view in CSS px; matches `ui/file_viewer.zig`.
const CODE_LINE_CSS: f32 = 20.0;

fn openFilePane(self: anytype, abs_path: []const u8, placement: FileOpenPlacement) ?WorkspacePaneId {
    const project_index = selectedProjectIndex(self) orelse return null;
    const normalized = viewablePath(self, project_index, abs_path) orelse return null;
    defer self.allocator.free(normalized);
    return openPanePath(self, project_index, normalized, placement);
}

/// Opens a skill a chat used, read-only. The tab shows at once and fills in
/// when the answer comes, so a late one can't open or focus anything.
pub fn openSkillInViewer(self: anytype, target: skill_uses.Target) void {
    if (target.tool_call_id.len == 0) return;
    const project_index = selectedProjectIndex(self) orelse {
        self.setSidebarNotice("Open a workspace to read this skill.");
        return;
    };
    const path = skill_uses.panePathAlloc(self.allocator, target) catch return;
    defer self.allocator.free(path);
    const known = self.project_controller.projects.items[project_index].workspace_layout.filePaneIdForPath(path) != null;
    const pane_id = openPanePath(self, project_index, path, .auto) orelse return;
    // From a companion's chat: the tab lives in the user's own workspace.
    if (self.project_controller.selected_index != project_index) {
        self.focusWorkspaceOpenPaneFromSidebar(project_index, pane_id);
        focusFilePane(self);
    }
    if (known) reloadFileViewerDocument(self, pane_id);
}

/// `openFilePane` for a path that is already known to be showable.
fn openPanePath(self: anytype, project_index: usize, normalized: []const u8, placement: FileOpenPlacement) ?WorkspacePaneId {
    const layout = &self.project_controller.projects.items[project_index].workspace_layout;

    // One pane per file, so two editors never hold diverging copies.
    if (layout.filePaneIdForPath(normalized)) |pane_id| {
        // An explicit open keeps a preview pane (it was asked for by name).
        if (placement != .auto) if (layout.paneByIdMutable(pane_id)) |pane| switch (pane.ref) {
            .file => |*ref| ref.preview = false,
            else => {},
        };
        self.focusWorkspaceOpenPaneFromSidebar(project_index, pane_id);
        focusFilePane(self);
        self.markDirty();
        return pane_id;
    }
    const anchor = placementAnchor(layout);
    if (placement == .auto or placement == .keep) {
        if (anchor) |anchor_id| if (previewPaneInTab(self, project_index, anchor_id)) |pane_id| {
            if (retargetFilePane(self, layout, pane_id, normalized, placement == .keep)) {
                self.focusWorkspaceOpenPaneFromSidebar(project_index, pane_id);
                focusFilePane(self);
                self.markWorkspaceDirty(project_index);
                self.markDirty();
                return pane_id;
            }
        };
    }
    const pane_id = layout.createFilePane(self.allocator, normalized) catch {
        self.setSidebarNotice("Failed to open the file viewer.");
        return null;
    };
    const placed = if (layout.root == null or layout.visiblePaneCount() == 0 or anchor == null) blk: {
        layout.replaceRootWithLeaf(self.allocator, pane_id) catch break :blk false;
        break :blk true;
    } else switch (placement) {
        .auto, .keep, .split_right, .split_down => blk: {
            layout.splitPaneWithLeaf(self.allocator, anchor.?, pane_id, if (placement == .split_down) .horizontal else .vertical, true) catch break :blk false;
            // A split stays in the anchor's tabspace.
            _ = layout.joinPaneToScrollGroup(anchor.?, pane_id);
            break :blk true;
        },
        .new_tab => blk: {
            const grid: workspace_layout.WorkspacePanePlacement = layout.gridNewPanePlacement() orelse .{
                .pane_id = anchor.?,
                .axis = .vertical,
                .new_after = true,
            };
            layout.splitPaneWithLeaf(self.allocator, grid.pane_id, pane_id, grid.axis, grid.new_after) catch break :blk false;
            // Tab order is persisted pane order: new tabs go last.
            _ = layout.movePaneBefore(pane_id, layout.panes.items.len);
            break :blk true;
        },
    };
    if (!placed) {
        if (layout.closePane(self.allocator, pane_id)) |removed| {
            var ref = removed;
            workspace_layout.deinitWorkspacePaneRef(&ref, self.allocator);
        }
        self.setSidebarNotice("Failed to open the file viewer.");
        return null;
    }
    if (placement == .auto) if (layout.paneByIdMutable(pane_id)) |pane| switch (pane.ref) {
        .file => |*ref| ref.preview = true,
        else => {},
    };
    layout.focusCreatedPane(pane_id, self.workspaceScrollingStripActive(layout));
    focusFilePane(self);
    self.markWorkspaceDirty(project_index);
    self.markDirty();
    return pane_id;
}

/// Tiled pane a new file pane splits from: the focused one, else the first
/// visible one. Null in an empty workspace.
fn placementAnchor(layout: *const workspace_layout.WorkspaceLayout) ?WorkspacePaneId {
    if (layout.focused_pane_id) |focused| {
        if (!layout.isDockedPane(focused) and layout.rootContainsPane(focused)) return focused;
    }
    return layout.firstVisiblePaneId();
}

/// The preview file pane in `anchor`'s tabspace that may show another file:
/// untouched, not editing, and with no unsaved edits.
fn previewPaneInTab(self: anytype, project_index: usize, anchor: WorkspacePaneId) ?WorkspacePaneId {
    const project = &self.project_controller.projects.items[project_index];
    const layout = &project.workspace_layout;
    const tab = workspace_tabs.tabIdForPane(layout, anchor) orelse return null;
    for (layout.panes.items) |pane| {
        if (pane.docked_tab_id != null or !layout.rootContainsPane(pane.id)) continue;
        const ref = switch (pane.ref) {
            .file => |ref| ref,
            else => continue,
        };
        if (!ref.preview) continue;
        if (workspace_tabs.tabIdForPane(layout, pane.id) != tab) continue;
        if (findDocument(self, project.id, pane.id, ref.path)) |doc| {
            if (doc.edit != null) continue;
        }
        return pane.id;
    }
    return null;
}

/// Points file pane `pane_id` at `path` (its document reloads on next draw).
fn retargetFilePane(self: anytype, layout: *workspace_layout.WorkspaceLayout, pane_id: WorkspacePaneId, path: []const u8, keep: bool) bool {
    const pane = layout.paneByIdMutable(pane_id) orelse return false;
    const ref = switch (pane.ref) {
        .file => |*ref| ref,
        else => return false,
    };
    const owned = self.allocator.dupe(u8, path) catch return false;
    self.allocator.free(ref.path);
    ref.path = owned;
    ref.scroll_y = 0.0;
    if (keep) ref.preview = false;
    return true;
}

/// Keyboard ownership for a focused file tab: nothing else keeps a caret.
pub fn focusFilePane(self: anytype) void {
    self.terminal_controller.focused = false;
    self.composer_controller.focused = false;
    self.composer_controller.composer.focused = false;
    self.browser_controller.address_focused = false;
    self.unfocusBrowserPane();
}

/// True when the selected workspace's focused pane is a file tab.
pub fn focusedFilePaneId(self: anytype) ?WorkspacePaneId {
    const index = selectedProjectIndex(self) orelse return null;
    const layout = &self.project_controller.projects.items[index].workspace_layout;
    const pane = layout.focusedPane() orelse return null;
    return if (pane.ref == .file) pane.id else null;
}

/// File pane reference in the selected workspace.
pub fn filePaneRef(self: anytype, pane_id: WorkspacePaneId) ?*workspace_layout.FilePaneRef {
    const index = selectedProjectIndex(self) orelse return null;
    const layout = &self.project_controller.projects.items[index].workspace_layout;
    const pane = layout.paneByIdMutable(pane_id) orelse return null;
    return switch (pane.ref) {
        .file => |*ref| ref,
        else => null,
    };
}

/// Document for a file pane of the selected workspace; starts its load on
/// first use.
pub fn fileViewerDocument(self: anytype, pane_id: WorkspacePaneId) ?*Document {
    const index = selectedProjectIndex(self) orelse return null;
    const project = &self.project_controller.projects.items[index];
    const ref = filePaneRef(self, pane_id) orelse return null;
    for (self.file_viewer.documents.items) |doc| {
        if (doc.pane_id != pane_id or !std.mem.eql(u8, doc.workspace_id, project.id)) continue;
        if (std.mem.eql(u8, doc.path, ref.path)) return doc;
        // The pane id now names another file; start over.
        removeDocument(self, doc);
        break;
    }
    const doc = page.create(Document) catch return null;
    const workspace_id = page.dupe(u8, project.id) catch {
        page.destroy(doc);
        return null;
    };
    const path = page.dupe(u8, ref.path) catch {
        page.free(workspace_id);
        page.destroy(doc);
        return null;
    };
    doc.* = .{ .workspace_id = workspace_id, .pane_id = pane_id, .path = path };
    self.file_viewer.documents.append(page, doc) catch {
        doc.deinit(self);
        page.destroy(doc);
        return null;
    };
    startLoad(self, doc);
    return doc;
}

fn removeDocument(self: anytype, doc: *Document) void {
    // Edits outliving their pane (a workspace removed under them) stay as a
    // draft for the next time the file opens.
    if (doc.edit) |buffer| if (buffer.dirty and buffer.draft_revision != buffer.revision) {
        writeDraft(self, doc, buffer) catch {};
    };
    for (self.file_viewer.documents.items, 0..) |candidate, index| {
        if (candidate != doc) continue;
        _ = self.file_viewer.documents.swapRemove(index);
        break;
    }
    doc.deinit(self);
    page.destroy(doc);
}

/// Re-reads a document from disk, keeping the current content on screen
/// until the new one arrives.
pub fn reloadFileViewerDocument(self: anytype, pane_id: WorkspacePaneId) void {
    const doc = fileViewerDocument(self, pane_id) orelse return;
    if (doc.edit) |buffer| if (buffer.dirty) {
        // Reloading would drop the edits: ask first.
        buffer.close_prompt = .reload;
        self.markDirty();
        return;
    };
    if (doc.loading) return;
    startLoad(self, doc);
    self.markDirty();
}

fn startLoad(self: anytype, doc: *Document) void {
    if (doc.isSkill()) return startSkillLoad(self, doc);
    const entry = rootsEntry(self, doc.workspace_id) orelse {
        doc.status = if (doc.has_content) doc.status else .waiting_roots;
        refreshRoots(self, doc.workspace_id);
        const refreshed = rootsEntry(self, doc.workspace_id) orelse {
            failDocument(doc, "Could not start a daemon request.");
            return;
        };
        if (refreshed.status == .failed) {
            failDocument(doc, refreshed.message);
            return;
        }
        doc.loading = true;
        return;
    };
    switch (entry.status) {
        .loading => {
            if (!doc.has_content) doc.status = .waiting_roots;
            doc.loading = true;
            return;
        },
        .failed => {
            failDocument(doc, entry.message);
            return;
        },
        .ready => {},
    }
    const located = locate(entry.roots, doc.path) orelse {
        failDocument(doc, "This file is outside the workspace folders.");
        return;
    };
    // Root/relative strings outlive reloads: keep them in the document
    // arena only when they change.
    if (!std.mem.eql(u8, doc.root_id, located.root.id) or !std.mem.eql(u8, doc.relative, located.relative)) {
        const arena = doc.arena.allocator();
        doc.root_id = arena.dupe(u8, located.root.id) catch return failDocument(doc, "Not enough memory.");
        doc.root_name = arena.dupe(u8, located.root.name) catch return failDocument(doc, "Not enough memory.");
        doc.relative = arena.dupe(u8, located.relative) catch return failDocument(doc, "Not enough memory.");
    }
    doc.load_generation +%= 1;
    const workspace_id = page.dupe(u8, doc.workspace_id) catch return failDocument(doc, "Not enough memory.");
    const path = page.dupe(u8, doc.path) catch {
        page.free(workspace_id);
        return failDocument(doc, "Not enough memory.");
    };
    const started = startCall(self, .{
        .kind = .read,
        .workspace_id = workspace_id,
        .pane_id = doc.pane_id,
        .path = path,
        .generation = doc.load_generation,
        .pref_path = &.{},
        .params_json = &.{},
    }, proto.ReadRequest{
        .workspace_id = doc.workspace_id,
        .root = located.root.id,
        .path = located.relative,
        .max_bytes = TEXT_LIMIT_BYTES,
        .max_image_bytes = IMAGE_LIMIT_BYTES,
    });
    if (!started) {
        page.free(workspace_id);
        page.free(path);
        return failDocument(doc, "Could not start a daemon request.");
    }
    doc.loading = true;
    if (!doc.has_content) doc.status = .loading;
}

const SKILL_HOST_UNREACHABLE = "Could not reach this chat's device.";

/// Reads a skill on the chat's own host. The request names the recorded use;
/// the file is never read from this computer's disk directly.
fn startSkillLoad(self: anytype, doc: *Document) void {
    var arena_state: std.heap.ArenaAllocator = .init(page);
    defer arena_state.deinit();
    const target = (skill_uses.parsePanePath(arena_state.allocator(), doc.path) catch return failDocument(doc, "Not enough memory.")) orelse
        return failDocument(doc, "Could not open this skill.");
    doc.load_generation +%= 1;
    const workspace_id = page.dupe(u8, doc.workspace_id) catch return failDocument(doc, "Not enough memory.");
    const path = page.dupe(u8, doc.path) catch {
        page.free(workspace_id);
        return failDocument(doc, "Not enough memory.");
    };
    if (std.mem.eql(u8, target.profile_id, chat_types.LOCAL_RUNTIME_PROFILE_ID)) {
        if (!startCall(self, .{
            .kind = .skill,
            .workspace_id = workspace_id,
            .pane_id = doc.pane_id,
            .path = path,
            .generation = doc.load_generation,
            .pref_path = &.{},
            .params_json = &.{},
        }, skillRequest(target))) {
            page.free(workspace_id);
            page.free(path);
            return failDocument(doc, "Could not start a daemon request.");
        }
    } else {
        self.file_viewer.skill_reads.append(page, .{
            .workspace_id = workspace_id,
            .pane_id = doc.pane_id,
            .path = path,
            .generation = doc.load_generation,
            .since_ms = platform_runtime.unixTimestampMs(),
        }) catch {
            page.free(workspace_id);
            page.free(path);
            return failDocument(doc, "Not enough memory.");
        };
    }
    doc.loading = true;
    if (!doc.has_content) doc.status = .loading;
}

fn skillRequest(target: skill_uses.Target) headless.store.SkillReadRequest {
    return .{ .workspace_id = target.workspace_id, .local_thread_id = target.thread_id, .tool_call_id = target.tool_call_id, .name = target.name };
}

/// Sends waiting skill reads and collects finished ones.
fn pollSkillReads(self: anytype) bool {
    var changed = false;
    var index: usize = 0;
    while (index < self.file_viewer.skill_reads.items.len) {
        const read = &self.file_viewer.skill_reads.items[index];
        if (!stepSkillRead(self, read, platform_runtime.unixTimestampMs())) {
            index += 1;
            continue;
        }
        read.deinit();
        _ = self.file_viewer.skill_reads.orderedRemove(index);
        changed = true;
    }
    return changed;
}

/// True once the read is over.
fn stepSkillRead(self: anytype, read: *SkillRead, now_ms: i64) bool {
    const service = self.runtime_service orelse {
        finishSkillRead(self, read, null);
        return true;
    };
    if (read.ticket) |ticket| {
        var result = (service.takeRpcResult(ticket) catch {
            finishSkillRead(self, read, null);
            return true;
        }) orelse return false;
        defer result.deinit();
        finishSkillRead(self, read, if (result == .response) result.response.json else null);
        return true;
    }
    // Not sent yet and nobody is waiting any more.
    const doc = findDocument(self, read.workspace_id, read.pane_id, read.path) orelse return true;
    if (doc.load_generation != read.generation) return true;
    var arena_state: std.heap.ArenaAllocator = .init(page);
    defer arena_state.deinit();
    const target = (skill_uses.parsePanePath(arena_state.allocator(), read.path) catch null) orelse return true;
    read.ticket = service.beginRpc(target.profile_id, METHOD_SKILL_READ, skillRequest(target)) catch |err| switch (err) {
        error.RuntimeRpcBusy, error.RuntimeRpcResultPending => {
            if (now_ms - read.since_ms < READ_TIMEOUT_MS) return false;
            finishSkillRead(self, read, null);
            return true;
        },
        else => {
            finishSkillRead(self, read, null);
            return true;
        },
    };
    return false;
}

/// Hands a host's answer (null: none came) to the document that asked.
fn finishSkillRead(self: anytype, read: *const SkillRead, envelope: ?[]const u8) void {
    var call: Call = .{ .kind = .skill, .workspace_id = read.workspace_id, .pane_id = read.pane_id, .path = read.path, .generation = read.generation, .pref_path = &.{}, .params_json = &.{} };
    defer call.arena.deinit();
    readSkillEnvelope(&call, envelope);
    applyCall(self, &call);
}

fn readSkillEnvelope(call: *Call, envelope: ?[]const u8) void {
    const arena = call.arena.allocator();
    call.err_message = SKILL_HOST_UNREACHABLE;
    const parsed = std.json.parseFromSlice(std.json.Value, page, envelope orelse return, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    if (parsed.value.object.get("error")) |err| if (err == .object) {
        const code = err.object.get("code") orelse std.json.Value.null;
        const message = err.object.get("message") orelse std.json.Value.null;
        call.err_code = if (code == .string) arena.dupe(u8, code.string) catch "error" else "error";
        call.err_message = if (message == .string) arena.dupe(u8, message.string) catch "" else "";
        return;
    };
    call.loaded = parseSkill(arena, parsed.value.object.get("result") orelse return) catch return;
    call.err_message = "";
}

/// The host's own sentence for a skill it won't show; codes that carry a
/// developer message get ours.
fn skillErrorMessage(code: ?[]const u8, message: []const u8) []const u8 {
    const value = code orelse return message;
    if (std.mem.eql(u8, value, "method_not_found") or std.mem.eql(u8, value, "unknown_method")) return daemon_features.UPDATE_NEEDED_REASON;
    for ([_][]const u8{ "not_found", "skill_too_large", "skill_unreadable", "forbidden" }) |known| {
        if (std.mem.eql(u8, value, known) and message.len > 0) return message;
    }
    if (std.mem.eql(u8, value, "insufficient_scope") or std.mem.eql(u8, value, "scope_denied")) return "You don't have access to this skill.";
    return "Could not open this skill.";
}

fn failDocument(doc: *Document, message: []const u8) void {
    doc.loading = false;
    doc.status = .failed;
    doc.message = message;
    failPendingOverwrite(doc, message);
}

fn failPendingOverwrite(doc: *Document, message: []const u8) void {
    const buffer = doc.edit orelse return;
    if (!buffer.overwrite_pending) return;
    buffer.overwrite_pending = false;
    buffer.save_state = .failed;
    buffer.save_message = if (message.len > 0) message else "Could not overwrite this file.";
}

fn findDocument(self: anytype, workspace_id: []const u8, pane_id: WorkspacePaneId, path: []const u8) ?*Document {
    for (self.file_viewer.documents.items) |doc| {
        if (doc.pane_id == pane_id and std.mem.eql(u8, doc.workspace_id, workspace_id) and std.mem.eql(u8, doc.path, path)) return doc;
    }
    return null;
}

/// Drains finished workers; frees documents whose pane is gone. Called once
/// per loop iteration from `main.zig`.
pub fn pollFileViewer(self: anytype) void {
    const state = &self.file_viewer;
    var changed = false;
    var index: usize = 0;
    while (index < state.calls.items.len) {
        const call = state.calls.items[index];
        if (!call.done.load(.acquire)) {
            index += 1;
            continue;
        }
        _ = state.calls.orderedRemove(index);
        call.thread.join();
        switch (call.kind) {
            .roots, .read, .skill => applyCall(self, call),
            .list, .search => applyExplorerCall(self, call),
            .write => applyWriteCall(self, call),
        }
        call.destroy();
        changed = true;
    }
    if (pollSkillReads(self)) changed = true;
    if (pruneDocuments(self)) changed = true;
    if (startDueSearches(self)) changed = true;
    syncDrafts(self, platform_runtime.unixTimestampMs(), false);
    if (changed) self.markDirty();
}

fn applyCall(self: anytype, call: *Call) void {
    switch (call.kind) {
        .roots => {
            const entry = rootsEntry(self, call.workspace_id) orelse return;
            if (call.err_message.len > 0 or call.err_code != null) {
                // Keep previously fetched roots usable after a transient failure.
                if (entry.status != .ready) {
                    entry.status = .failed;
                    entry.arena.deinit();
                    entry.arena = .init(page);
                    entry.message = entry.arena.allocator().dupe(u8, messageForError(call.err_code, call.err_message)) catch "";
                }
            } else {
                entry.arena.deinit();
                entry.arena = call.arena;
                call.arena = .init(page);
                entry.roots = call.roots;
                entry.status = .ready;
                entry.message = "";
            }
            if (findExplorer(self, call.workspace_id)) |explorer| explorer.rows_dirty = true;
            resolvePendingLink(self, call.workspace_id);
            // Documents that waited for these roots start now.
            for (self.file_viewer.documents.items) |doc| {
                if (!std.mem.eql(u8, doc.workspace_id, call.workspace_id)) continue;
                if (doc.isSkill()) continue;
                if (doc.status == .waiting_roots or (doc.loading and !hasReadInFlight(self, doc))) {
                    doc.loading = false;
                    startLoad(self, doc);
                }
            }
        },
        .read, .skill => {
            const doc = findDocument(self, call.workspace_id, call.pane_id, call.path) orelse return;
            if (call.generation != doc.load_generation) return;
            doc.loading = false;
            if (call.err_message.len > 0 or call.err_code != null) {
                const code = call.err_code orelse "";
                if (std.mem.eql(u8, code, proto.ERR_ROOT_NOT_FOUND) and !doc.roots_retried) {
                    // verde.toml folders changed: refetch roots and retry once.
                    doc.roots_retried = true;
                    if (rootsEntry(self, doc.workspace_id)) |entry| entry.status = .loading;
                    refreshRoots(self, doc.workspace_id);
                    const refreshed = rootsEntry(self, doc.workspace_id);
                    if (refreshed == null or refreshed.?.status == .failed) {
                        failDocument(doc, if (refreshed) |e| e.message else "Could not start a daemon request.");
                    } else {
                        doc.loading = true;
                    }
                    return;
                }
                doc.dropContent(self);
                doc.has_content = false;
                doc.loaded = .{};
                doc.status = .failed;
                doc.message = if (call.kind == .skill) skillErrorMessage(call.err_code, call.err_message) else messageForError(call.err_code, call.err_message);
                // Error text from the daemon lives in the call arena.
                if (doc.message.ptr == call.err_message.ptr) {
                    doc.message = doc.arena.allocator().dupe(u8, call.err_message) catch "Could not load this file.";
                }
                failPendingOverwrite(doc, doc.message);
                return;
            }
            // Swap in the new content. Root strings move with the arena, so
            // re-home them first.
            const root_id = call.arena.allocator().dupe(u8, doc.root_id) catch return;
            const root_name = call.arena.allocator().dupe(u8, doc.root_name) catch return;
            const relative = call.arena.allocator().dupe(u8, doc.relative) catch return;
            doc.dropContent(self);
            doc.arena.deinit();
            doc.arena = call.arena;
            call.arena = .init(page);
            doc.root_id = root_id;
            doc.root_name = root_name;
            doc.relative = relative;
            doc.loaded = call.loaded;
            call.loaded = .{};
            doc.has_content = true;
            doc.roots_retried = false;
            doc.status = .ready;
            doc.message = "";
            if (doc.loaded.image) |image| {
                const width: u32 = @intCast(image.width);
                const height: u32 = @intCast(image.height);
                doc.texture = self.uploadRgbaTexture(width, height, image.pixels[0 .. @as(usize, width) * height * 4]);
                image.deinit();
                doc.loaded.image = null;
                if (doc.texture == null) doc.loaded.image_error = "Could not upload the image.";
            }
            // Clamp a selection that no longer fits the new line count.
            if (doc.selection) |selection| {
                const count: u32 = @intCast(doc.loaded.model.lines.len);
                if (count == 0 or selection.last() >= count) doc.selection = null;
            }
            syncEditAfterRead(self, doc);
        },
        .list, .search, .write => {}, // applyExplorerCall / applyWriteCall
    }
}

fn applyExplorerCall(self: anytype, call: *Call) void {
    const explorer = findExplorer(self, call.workspace_id) orelse return;
    switch (call.kind) {
        .list => {
            const failed = call.err_message.len > 0 or call.err_code != null;
            if (failed) {
                const code = call.err_code orelse "";
                if (std.mem.eql(u8, code, proto.ERR_ROOT_NOT_FOUND)) refreshRoots(self, call.workspace_id);
                explorer.failListing(call.path, explorerErrorMessage(call.err_code, call.err_message)) catch {};
            } else {
                explorer.applyListing(call.path, &call.arena, call.entries, call.truncated, platform_runtime.unixTimestampMs()) catch {};
            }
        },
        .search => {
            const search = &explorer.search;
            if (call.generation != search.generation) return;
            if (call.err_message.len > 0 or call.err_code != null) {
                search.arena.deinit();
                search.arena = .init(page);
                search.paths = &.{};
                search.status = .failed;
                search.message = search.arena.allocator().dupe(u8, explorerErrorMessage(call.err_code, call.err_message)) catch "";
            } else {
                search.arena.deinit();
                search.arena = call.arena;
                call.arena = .init(page);
                search.paths = call.search_paths;
                search.truncated = call.truncated;
                search.status = .ready;
                search.message = "";
            }
            explorer.rows_dirty = true;
        },
        .roots, .read, .write, .skill => {},
    }
}

fn explorerErrorMessage(code: ?[]const u8, message: []const u8) []const u8 {
    const value = code orelse return if (message.len > 0) message else "Could not list this folder.";
    if (std.mem.eql(u8, value, proto.ERR_NOT_FOUND)) return "This folder no longer exists.";
    if (std.mem.eql(u8, value, proto.ERR_NOT_DIRECTORY)) return "This is no longer a folder.";
    if (std.mem.eql(u8, value, "capability_unavailable")) return "File search is unavailable for this workspace.";
    return messageForError(code, message);
}

fn hasReadInFlight(self: anytype, doc: *const Document) bool {
    for (self.file_viewer.calls.items) |call| {
        if ((call.kind == .read or call.kind == .skill) and call.pane_id == doc.pane_id and std.mem.eql(u8, call.workspace_id, doc.workspace_id)) return true;
    }
    for (self.file_viewer.skill_reads.items) |read| {
        if (read.pane_id == doc.pane_id and std.mem.eql(u8, read.workspace_id, doc.workspace_id)) return true;
    }
    return false;
}

fn pruneDocuments(self: anytype) bool {
    var removed = false;
    var index: usize = 0;
    while (index < self.file_viewer.documents.items.len) {
        const doc = self.file_viewer.documents.items[index];
        if (documentPaneAlive(self, doc)) {
            index += 1;
            continue;
        }
        removeDocument(self, doc);
        removed = true;
    }
    return removed;
}

fn documentPaneAlive(self: anytype, doc: *const Document) bool {
    for (self.project_controller.projects.items) |*project| {
        if (!std.mem.eql(u8, project.id, doc.workspace_id)) continue;
        const pane = project.workspace_layout.paneById(doc.pane_id) orelse return false;
        return switch (pane.ref) {
            .file => |ref| std.mem.eql(u8, ref.path, doc.path),
            else => false,
        };
    }
    return false;
}

// ------------------------------------------------------------------
// Inline editing (file_editor.Buffer on the document)
// ------------------------------------------------------------------

/// The pane can switch to inline editing: a complete text or markdown read
/// with the hash a save needs, small enough to write back.
pub fn fileViewerCanEditInline(doc: *const Document) bool {
    if (!doc.has_content or doc.loaded.truncated or doc.loaded.sha256 == null) return false;
    if (doc.loaded.kind != .text and doc.loaded.kind != .markdown) return false;
    return doc.loaded.text.len <= file_editor.MAX_BYTES;
}

/// Starts inline editing of file pane `pane_id` (a no-op while it already
/// edits). The caret starts at the selected line, else the top. False when
/// the file cannot be edited here.
pub fn beginFileViewerEdit(self: anytype, pane_id: WorkspacePaneId) bool {
    const doc = fileViewerDocument(self, pane_id) orelse return false;
    if (doc.edit != null) return true;
    if (!fileViewerCanEditInline(doc)) {
        self.setSidebarNotice(if (doc.loaded.truncated) "This file is too large to edit here. Open it externally instead." else "This file can't be edited here.");
        return false;
    }
    const buffer = file_editor.Buffer.init(page, doc.loaded.text, doc.loaded.sha256.?) catch {
        self.setSidebarNotice("Not enough memory to edit this file.");
        return false;
    };
    if (doc.selection) |selection| buffer.moveCaretToLine(selection.first()) else buffer.field.moveTo(0, false);
    doc.selection = null;
    doc.edit = buffer;
    keepPane(self, pane_id);
    focusFilePane(self);
    self.markDirty();
    return true;
}

/// Leaves edit mode; with unsaved edits the pane asks first.
pub fn stopFileViewerEdit(self: anytype, pane_id: WorkspacePaneId) void {
    const doc = fileViewerDocument(self, pane_id) orelse return;
    const buffer = doc.edit orelse return;
    if (buffer.dirty) {
        buffer.close_prompt = .stop_editing;
        self.markDirty();
        return;
    }
    dropEdit(self, doc);
    self.markDirty();
}

/// The pane's buffer holds edits not yet on disk.
pub fn fileViewerHasUnsavedEdits(doc: *const Document) bool {
    const buffer = doc.edit orelse return false;
    return buffer.dirty;
}

/// True when any open file in any workspace has unsaved edits.
pub fn hasUnsavedFileEdits(self: anytype) bool {
    for (self.file_viewer.documents.items) |doc| if (fileViewerHasUnsavedEdits(doc)) return true;
    return false;
}

/// True when file pane `pane_id` of workspace `project_index` has unsaved
/// edits (any workspace, not just the selected one).
pub fn fileViewerPaneUnsaved(self: anytype, project_index: usize, pane_id: WorkspacePaneId) bool {
    if (project_index >= self.project_controller.projects.items.len) return false;
    const workspace_id = self.project_controller.projects.items[project_index].id;
    for (self.file_viewer.documents.items) |doc| {
        if (doc.pane_id == pane_id and std.mem.eql(u8, doc.workspace_id, workspace_id)) return fileViewerHasUnsavedEdits(doc);
    }
    return false;
}

/// Saves the pane's edits through `workspace.files.write`, guarded by the
/// hash of the version the edits started from.
pub fn saveFileViewerDocument(self: anytype, pane_id: WorkspacePaneId) void {
    const doc = fileViewerDocument(self, pane_id) orelse return;
    const buffer = doc.edit orelse return;
    if (buffer.save_state == .saving) return;
    if (!buffer.dirty) {
        buffer.close_after_save = false;
        if (buffer.close_prompt != null) resumeIntent(self, doc, pane_id);
        return;
    }
    startSave(self, doc);
    self.markDirty();
}

fn startSave(self: anytype, doc: *Document) void {
    const buffer = doc.edit orelse return;
    if (doc.root_id.len == 0) return failSave(buffer, "The file's folder is not known yet. Try again in a moment.");
    const content = buffer.saveContentAlloc(page) catch return failSave(buffer, "Not enough memory to save.");
    defer page.free(content);
    if (content.len > file_editor.MAX_BYTES) return failSave(buffer, "This file is too large to save here.");
    const saved_text = page.dupe(u8, buffer.text()) catch return failSave(buffer, "Not enough memory to save.");
    const workspace_id = page.dupe(u8, doc.workspace_id) catch {
        page.free(saved_text);
        return failSave(buffer, "Not enough memory to save.");
    };
    const path = page.dupe(u8, doc.path) catch {
        page.free(saved_text);
        page.free(workspace_id);
        return failSave(buffer, "Not enough memory to save.");
    };
    buffer.save_generation +%= 1;
    const started = startCall(self, .{
        .kind = .write,
        .workspace_id = workspace_id,
        .pane_id = doc.pane_id,
        .path = path,
        .generation = buffer.save_generation,
        .saved_text = saved_text,
        .pref_path = &.{},
        .params_json = &.{},
    }, proto.WriteRequest{
        .workspace_id = doc.workspace_id,
        .root = doc.root_id,
        .path = doc.relative,
        .content = content,
        .base_sha256 = &buffer.base_sha,
    });
    if (!started) {
        page.free(saved_text);
        page.free(workspace_id);
        page.free(path);
        return failSave(buffer, "Could not start a daemon request.");
    }
    buffer.save_state = .saving;
    buffer.save_message = "";
}

fn failSave(buffer: *file_editor.Buffer, message: []const u8) void {
    buffer.save_state = .failed;
    buffer.save_message = message;
    buffer.close_after_save = false;
}

fn applyWriteCall(self: anytype, call: *Call) void {
    const doc = findDocument(self, call.workspace_id, call.pane_id, call.path) orelse return;
    const buffer = doc.edit orelse return;
    if (call.generation != buffer.save_generation) return;
    if (call.err_message.len > 0 or call.err_code != null) {
        const code = call.err_code orelse "";
        if (std.mem.eql(u8, code, proto.ERR_CONFLICT)) {
            buffer.save_state = .conflict;
            buffer.save_message = "This file changed on disk since you started editing.";
            buffer.disk_changed = true;
            buffer.close_after_save = false;
            return;
        }
        failSave(buffer, saveErrorMessage(code, call.err_message));
        return;
    }
    buffer.markSaved(call.saved_text, call.write_sha) catch return failSave(buffer, "Not enough memory.");
    self.setSidebarNotice("Saved.");
    // Refresh the preview (and its hash) from what is on disk now.
    if (!doc.loading) startLoad(self, doc);
    if (buffer.close_after_save and !buffer.dirty) {
        buffer.close_after_save = false;
        resumeIntent(self, doc, doc.pane_id);
    }
}

fn saveErrorMessage(code: []const u8, message: []const u8) []const u8 {
    if (std.mem.eql(u8, code, proto.ERR_TOO_LARGE)) return "This file is too large to save here.";
    if (std.mem.eql(u8, code, proto.ERR_NOT_TEXT)) return "Only text files can be saved here.";
    if (std.mem.eql(u8, code, "invalid_state")) return "The Verde daemon is shutting down. Try again once it restarts.";
    if (std.mem.eql(u8, code, "method_not_found") or std.mem.eql(u8, code, "unknown_method"))
        return "The running Verde daemon can't save files yet. Restart it to update.";
    if (std.mem.eql(u8, code, proto.ERR_NOT_FOUND)) return "This file no longer exists on disk.";
    const known = messageForError(if (code.len > 0) code else null, "");
    if (known.len > 0 and !std.mem.eql(u8, known, "Could not load this file.")) return known;
    _ = message;
    return "Could not save this file.";
}

/// After a read: keep the editing buffer in step with the disk.
fn syncEditAfterRead(self: anytype, doc: *Document) void {
    const sha = doc.loaded.sha256 orelse {
        failPendingOverwrite(doc, "Could not verify the file version on disk.");
        return;
    };
    const buffer = doc.edit orelse {
        if (!doc.draft_checked) {
            doc.draft_checked = true;
            restoreDraft(self, doc);
        }
        return;
    };
    if (buffer.overwrite_pending) {
        // Overwrite: save the edits over whatever is on disk now.
        buffer.overwrite_pending = false;
        buffer.setBaseSha(sha);
        buffer.disk_changed = false;
        startSave(self, doc);
        return;
    }
    if (std.mem.eql(u8, sha, &buffer.base_sha)) return;
    if (!buffer.dirty) {
        // Changed on disk (an agent, another editor) while clean: follow it.
        buffer.resetToDisk(doc.loaded.text, sha) catch {};
    } else buffer.disk_changed = true;
}

/// Answers a pane's "unsaved changes" or conflict prompt.
pub const PromptAnswer = enum { save, discard, cancel, overwrite, reload };

pub fn answerFileViewerPrompt(self: anytype, pane_id: WorkspacePaneId, answer: PromptAnswer) void {
    const doc = fileViewerDocument(self, pane_id) orelse return;
    const buffer = doc.edit orelse return;
    switch (answer) {
        .cancel => {
            buffer.close_prompt = null;
            buffer.close_after_save = false;
        },
        .save => {
            buffer.close_after_save = buffer.close_prompt != null;
            saveFileViewerDocument(self, pane_id);
        },
        .discard => {
            const intent = buffer.close_prompt orelse file_editor.CloseIntent.stop_editing;
            dropEdit(self, doc);
            runIntent(self, doc, pane_id, intent);
        },
        .overwrite => {
            buffer.overwrite_pending = true;
            buffer.save_state = .saving;
            buffer.save_message = "";
            if (!doc.loading) startLoad(self, doc);
        },
        .reload => {
            dropEdit(self, doc);
            if (!doc.loading) startLoad(self, doc);
        },
    }
    self.markDirty();
}

/// Runs the pending prompt's intent now that the buffer is clean.
fn resumeIntent(self: anytype, doc: *Document, pane_id: WorkspacePaneId) void {
    const buffer = doc.edit orelse return;
    const intent = buffer.close_prompt orelse return;
    buffer.close_prompt = null;
    // Clean now: every intent ends editing.
    dropEdit(self, doc);
    runIntent(self, doc, pane_id, intent);
}

fn runIntent(self: anytype, doc: *Document, pane_id: WorkspacePaneId, intent: file_editor.CloseIntent) void {
    // `doc` may be freed by a close below; copy what is needed first.
    const project_index = projectIndexForWorkspace(self, doc.workspace_id) orelse return;
    switch (intent) {
        .stop_editing => {},
        .reload => if (!doc.loading) startLoad(self, doc),
        .pane => _ = self.closeWorkspacePane(project_index, pane_id),
        .tab => |tab_id| _ = self.closeWorkspaceTab(project_index, tab_id),
    }
}

fn projectIndexForWorkspace(self: anytype, workspace_id: []const u8) ?usize {
    for (self.project_controller.projects.items, 0..) |project, index| {
        if (std.mem.eql(u8, project.id, workspace_id)) return index;
    }
    return null;
}

/// Close guard for `closeWorkspacePane` / `closeWorkspaceTab`: true (and the
/// pane shows a Save / Don't save / Cancel prompt, focused) when file pane
/// `pane_id` has unsaved edits, so the close must wait for the answer.
pub fn fileViewerBlocksClose(self: anytype, project_index: usize, pane_id: WorkspacePaneId, intent: file_editor.CloseIntent) bool {
    if (project_index >= self.project_controller.projects.items.len) return false;
    const project = &self.project_controller.projects.items[project_index];
    // Only file panes can hold edits; chat/terminal/browser closes never
    // consult the viewer.
    const pane = project.workspace_layout.paneById(pane_id) orelse return false;
    if (pane.ref != .file) return false;
    const workspace_id = project.id;
    for (self.file_viewer.documents.items) |doc| {
        if (doc.pane_id != pane_id or !std.mem.eql(u8, doc.workspace_id, workspace_id)) continue;
        const buffer = doc.edit orelse return false;
        if (!buffer.dirty) return false;
        buffer.close_prompt = intent;
        buffer.close_after_save = false;
        if (self.project_controller.selected_index == project_index) {
            self.focusWorkspaceOpenPaneFromSidebar(project_index, pane_id);
            focusFilePane(self);
        } else self.setSidebarNotice("A file in that workspace has unsaved changes. Open it to save or discard them.");
        self.markDirty();
        return true;
    }
    return false;
}

/// Marks `pane_id` as kept: no longer a preview another open may reuse.
fn keepPane(self: anytype, pane_id: WorkspacePaneId) void {
    if (filePaneRef(self, pane_id)) |ref| {
        if (ref.preview) {
            ref.preview = false;
            if (selectedProjectIndex(self)) |index| self.markWorkspaceDirty(index);
        }
    }
}

/// Ends inline editing, discarding the working copy and its draft.
fn dropEdit(self: anytype, doc: *Document) void {
    const buffer = doc.edit orelse return;
    deleteDraft(self, doc.workspace_id, doc.path);
    buffer.destroy();
    doc.edit = null;
}

// ------------------------------------------------------------------
// Drafts: unsaved edits survive quitting, crashes and restarts.
// ------------------------------------------------------------------

/// Tests point drafts at a temporary directory; they never touch the
/// user's.
pub var test_drafts_dir: ?[]const u8 = null;

const Draft = struct {
    workspace_id: []const u8,
    path: []const u8,
    base_sha256: []const u8,
    cursor: usize = 0,
    content: []const u8,
};

fn draftsDir(self: anytype, allocator: std.mem.Allocator) ?[]u8 {
    if (builtin.is_test) {
        const dir = test_drafts_dir orelse return null;
        return allocator.dupe(u8, dir) catch null;
    }
    const pref_path = self.storage.pref_path;
    if (pref_path.len == 0) return null;
    return std.fs.path.join(allocator, &.{ pref_path, "file-drafts" }) catch null;
}

fn draftFileName(buffer: *[32]u8, workspace_id: []const u8, path: []const u8) []const u8 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(workspace_id);
    hasher.update(&.{0});
    hasher.update(path);
    return std.fmt.bufPrint(buffer, "{x:0>16}.json", .{hasher.final()}) catch unreachable;
}

/// Writes dirty buffers' drafts (once typing paused, or all of them when
/// `flush`) and deletes drafts of buffers that are clean again.
fn syncDrafts(self: anytype, now_ms: i64, flush: bool) void {
    for (self.file_viewer.documents.items) |doc| {
        const buffer = doc.edit orelse continue;
        if (!buffer.dirty) {
            if (buffer.draft_revision != 0) {
                deleteDraft(self, doc.workspace_id, doc.path);
                buffer.draft_revision = 0;
            }
            continue;
        }
        if (buffer.draft_revision == buffer.revision) continue;
        if (!flush and now_ms - buffer.last_change_ms < DRAFT_DEBOUNCE_MS) continue;
        if (writeDraft(self, doc, buffer)) buffer.draft_revision = buffer.revision else |err| {
            log.warn("could not save a file draft: {s}", .{@errorName(err)});
            // Retry after the next pause rather than every loop iteration.
            buffer.last_change_ms = now_ms;
        }
    }
}

/// Writes every pending draft now; called before the app exits.
pub fn flushFileDrafts(self: anytype) void {
    syncDrafts(self, platform_runtime.unixTimestampMs(), true);
}

fn writeDraft(self: anytype, doc: *const Document, buffer: *const file_editor.Buffer) !void {
    const dir_path = draftsDir(self, page) orelse return;
    defer page.free(dir_path);
    var threaded: std.Io.Threaded = .init(page, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{});
    defer dir.close(io);
    var name_buf: [32]u8 = undefined;
    const name = draftFileName(&name_buf, doc.workspace_id, doc.path);
    var temp_buf: [40]u8 = undefined;
    const temp_name = try std.fmt.bufPrint(&temp_buf, "{s}.tmp", .{name});
    {
        var file = try dir.createFile(io, temp_name, .{ .truncate = true });
        defer file.close(io);
        var write_buffer: [16 * 1024]u8 = undefined;
        var writer = file.writer(io, &write_buffer);
        try std.json.Stringify.value(Draft{
            .workspace_id = doc.workspace_id,
            .path = doc.path,
            .base_sha256 = &buffer.base_sha,
            .cursor = buffer.field.cursor,
            .content = buffer.text(),
        }, .{ .whitespace = .minified }, &writer.interface);
        try writer.interface.flush();
    }
    try dir.rename(temp_name, dir, name, io);
}

fn deleteDraft(self: anytype, workspace_id: []const u8, path: []const u8) void {
    const dir_path = draftsDir(self, page) orelse return;
    defer page.free(dir_path);
    var name_buf: [32]u8 = undefined;
    const name = draftFileName(&name_buf, workspace_id, path);
    const full = std.fs.path.join(page, &.{ dir_path, name }) catch return;
    defer page.free(full);
    var threaded: std.Io.Threaded = .init(page, .{});
    defer threaded.deinit();
    std.Io.Dir.cwd().deleteFile(threaded.io(), full) catch {};
}

/// Picks up a draft an earlier session left for this file: the pane opens
/// editing it, marked unsaved (and as changed on disk when the file moved
/// on since the draft's base).
fn restoreDraft(self: anytype, doc: *Document) void {
    const dir_path = draftsDir(self, page) orelse return;
    defer page.free(dir_path);
    var name_buf: [32]u8 = undefined;
    const name = draftFileName(&name_buf, doc.workspace_id, doc.path);
    const full = std.fs.path.join(page, &.{ dir_path, name }) catch return;
    defer page.free(full);
    var arena_state: std.heap.ArenaAllocator = .init(page);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var threaded: std.Io.Threaded = .init(page, .{});
    defer threaded.deinit();
    const bytes = std.Io.Dir.cwd().readFileAlloc(threaded.io(), full, arena, .limited(file_editor.MAX_BYTES * 7 + 4096)) catch return;
    const draft = std.json.parseFromSliceLeaky(Draft, arena, bytes, .{ .ignore_unknown_fields = true }) catch return;
    if (!std.mem.eql(u8, draft.workspace_id, doc.workspace_id) or !std.mem.eql(u8, draft.path, doc.path)) return;
    if (!fileViewerCanEditInline(doc)) return;
    const buffer = file_editor.Buffer.init(page, doc.loaded.text, doc.loaded.sha256.?) catch return;
    buffer.restoreDraft(draft.content, draft.cursor) catch {
        buffer.destroy();
        return;
    };
    if (!buffer.dirty) {
        // The disk already holds these edits.
        buffer.destroy();
        deleteDraft(self, doc.workspace_id, doc.path);
        return;
    }
    buffer.disk_changed = !std.mem.eql(u8, draft.base_sha256, doc.loaded.sha256.?);
    buffer.draft_revision = buffer.revision;
    doc.edit = buffer;
    doc.selection = null;
    if (findPaneRef(self, doc.workspace_id, doc.pane_id)) |ref| ref.preview = false;
    self.setSidebarNotice("Restored unsaved edits.");
}

fn findPaneRef(self: anytype, workspace_id: []const u8, pane_id: WorkspacePaneId) ?*workspace_layout.FilePaneRef {
    const index = projectIndexForWorkspace(self, workspace_id) orelse return null;
    const pane = self.project_controller.projects.items[index].workspace_layout.paneByIdMutable(pane_id) orelse return null;
    return switch (pane.ref) {
        .file => |*ref| ref,
        else => null,
    };
}

/// Opens the tab's file with the system default application.
pub fn openFileViewerExternally(self: anytype, pane_id: WorkspacePaneId) void {
    const ref = filePaneRef(self, pane_id) orelse return;
    if (skill_uses.isPanePath(ref.path)) return;
    utils.openPathWithSystemHandler(self.allocator, ref.path) catch |err| {
        log.warn("failed to open file externally: {s}", .{@errorName(err)});
        self.setSidebarNotice("Failed to open file with the system default app.");
        return;
    };
    // The external app takes focus; don't treat that as a close request.
    self.external_open_close_suppress_until_ms = platform_runtime.unixTimestampMs() + EXTERNAL_OPEN_CLOSE_SUPPRESS_MS;
}

const EXTERNAL_OPEN_CLOSE_SUPPRESS_MS: i64 = 2000;

/// The header offers Edit: the tab shows text or markdown read from disk.
pub fn fileViewerEditable(doc: *const Document) bool {
    return doc.has_content and !doc.isSkill() and (doc.loaded.kind == .text or doc.loaded.kind == .markdown);
}

/// Opens the tab's file in Neovim in a new workspace terminal pane, at the
/// first selected line when lines are selected. The viewer itself stays
/// read-only; its reload button (or returning to the tab) shows the saved file.
pub fn editFileViewerInNeovim(self: anytype, pane_id: WorkspacePaneId) void {
    const ref = filePaneRef(self, pane_id) orelse return;
    if (skill_uses.isPanePath(ref.path)) return;
    var location: utils.FileLocation = .{};
    if (fileViewerDocument(self, pane_id)) |doc| {
        if (doc.selection) |selection| location.line = @as(usize, selection.first()) + 1;
    }
    if (!self.openTranscriptFileReferenceInNeovimPane(ref.path, location))
        self.setSidebarNotice("Couldn't open Neovim. Install nvim or set $EDITOR to it to edit files.");
}

/// Records a draw; returns true when the tab reappeared after being hidden
/// long enough that its content should be refreshed.
pub fn noteDocumentRendered(self: anytype, doc: *Document, now_ms: i64) void {
    const hidden_for = now_ms - doc.last_render_ms;
    const reappeared = doc.last_render_ms != 0 and hidden_for > STALE_RELOAD_MS;
    doc.last_render_ms = now_ms;
    if (reappeared and doc.status == .ready and !doc.loading) startLoad(self, doc);
}

// ------------------------------------------------------------------
// Side panel explorer
// ------------------------------------------------------------------

pub const Explorer = file_explorer.Explorer;

fn findExplorer(self: anytype, workspace_id: []const u8) ?*Explorer {
    for (self.file_viewer.explorers.items) |explorer| {
        if (std.mem.eql(u8, explorer.workspace_id, workspace_id)) return explorer;
    }
    return null;
}

/// Explorer of the selected workspace (created on first use). On first
/// sight of the roots it expands the home root (or the only root).
pub fn fileExplorer(self: anytype) ?*Explorer {
    const index = selectedProjectIndex(self) orelse return null;
    const workspace_id = self.project_controller.projects.items[index].id;
    const explorer = findExplorer(self, workspace_id) orelse blk: {
        const created = Explorer.create(workspace_id) catch return null;
        self.file_viewer.explorers.append(page, created) catch {
            created.destroy();
            return null;
        };
        break :blk created;
    };
    const roots = fileViewerRoots(self);
    if (!explorer.initialized and roots.len > 0) {
        explorer.initialized = true;
        const root = for (roots) |root| {
            if (std.mem.eql(u8, root.id, proto.HOME_ROOT_ID)) break root;
        } else roots[0];
        var key: std.ArrayList(u8) = .empty;
        defer key.deinit(page);
        file_explorer.makeKey(&key, root.id, "") catch return explorer;
        fileExplorerSetExpanded(self, key.items, true);
    }
    return explorer;
}

/// Expands or collapses the directory `key`; expanding lists it when it
/// has no listing yet, or re-lists a stale one.
pub fn fileExplorerSetExpanded(self: anytype, key: []const u8, expanded: bool) void {
    const explorer = fileExplorer(self) orelse return;
    explorer.setExpanded(key, expanded) catch return;
    if (expanded) {
        const now = platform_runtime.unixTimestampMs();
        const listing = explorer.dir(key);
        if (listing == null or listing.?.status == .failed or now - listing.?.fetched_ms > file_explorer.LISTING_STALE_MS) {
            listExplorerDir(self, explorer, key);
        }
    }
    self.markDirty();
}

fn listExplorerDir(self: anytype, explorer: *Explorer, key: []const u8) void {
    const listing = explorer.ensureDir(key) catch return;
    if (listing.loading) return;
    const parts = file_explorer.splitKey(key);
    const workspace_id = page.dupe(u8, explorer.workspace_id) catch return;
    const owned_key = page.dupe(u8, key) catch {
        page.free(workspace_id);
        return;
    };
    const started = startCall(self, .{
        .kind = .list,
        .workspace_id = workspace_id,
        .path = owned_key,
        .pref_path = &.{},
        .params_json = &.{},
    }, proto.ListRequest{
        .workspace_id = explorer.workspace_id,
        .root = parts.root_id,
        .path = parts.path,
    });
    if (!started) {
        page.free(workspace_id);
        page.free(owned_key);
        explorer.failListing(key, "Could not start a daemon request.") catch {};
        return;
    }
    listing.loading = true;
    explorer.rows_dirty = true;
}

/// Re-fetches the roots and every expanded folder's listing.
pub fn fileExplorerRefresh(self: anytype) void {
    const explorer = fileExplorer(self) orelse return;
    refreshRoots(self, explorer.workspace_id);
    for (explorer.expanded.items) |key| listExplorerDir(self, explorer, key);
    if (explorer.search.query.len > 0) scheduleSearch(explorer, 0);
    self.markDirty();
}

/// Records an explorer draw; re-lists after it was hidden for a while so
/// files agents created in the background show up.
pub fn fileExplorerNoteRendered(self: anytype, explorer: *Explorer, now_ms: i64) void {
    const hidden_for = now_ms - explorer.last_render_ms;
    const reappeared = explorer.last_render_ms != 0 and hidden_for > EXPLORER_STALE_MS;
    explorer.last_render_ms = now_ms;
    if (reappeared) fileExplorerRefresh(self);
}

/// Sets the filter query; non-empty queries search after a short debounce.
pub fn fileExplorerSetQuery(self: anytype, query: []const u8) void {
    const explorer = fileExplorer(self) orelse return;
    const search = &explorer.search;
    const trimmed = std.mem.trim(u8, query, " ");
    if (std.mem.eql(u8, search.query, trimmed)) return;
    const owned = page.dupe(u8, trimmed) catch return;
    page.free(search.query);
    search.query = owned;
    search.generation +%= 1;
    if (trimmed.len == 0) {
        search.status = .idle;
        search.arena.deinit();
        search.arena = .init(page);
        search.paths = &.{};
    } else scheduleSearch(explorer, SEARCH_DEBOUNCE_MS);
    explorer.rows_dirty = true;
    self.markDirty();
}

fn scheduleSearch(explorer: *Explorer, delay_ms: i64) void {
    explorer.search.status = .waiting;
    explorer.search.due_ms = platform_runtime.unixTimestampMs() + delay_ms;
}

/// Starts debounced searches whose deadline passed. While one is waiting
/// the loop keeps polling (the caller marks the frame dirty).
fn startDueSearches(self: anytype) bool {
    var pending = false;
    const now = platform_runtime.unixTimestampMs();
    for (self.file_viewer.explorers.items) |explorer| {
        const search = &explorer.search;
        if (search.status != .waiting) continue;
        if (now < search.due_ms) {
            pending = true;
            continue;
        }
        search.status = .loading;
        search.generation +%= 1;
        const workspace_id = page.dupe(u8, explorer.workspace_id) catch continue;
        const started = startCall(self, .{
            .kind = .search,
            .workspace_id = workspace_id,
            .generation = search.generation,
            .pref_path = &.{},
            .params_json = &.{},
        }, .{
            .workspace_id = explorer.workspace_id,
            .query = search.query,
            .limit = file_explorer.SEARCH_LIMIT,
        });
        if (!started) {
            page.free(workspace_id);
            search.status = .failed;
            search.message = "Could not start a daemon request.";
        }
        explorer.rows_dirty = true;
        pending = true;
    }
    return pending;
}

/// Opens `rel` under root `root_index` of the selected workspace in the
/// active tabspace (`FileOpenPlacement.auto`).
pub fn fileExplorerOpen(self: anytype, root_index: usize, rel: []const u8) void {
    fileExplorerOpenWith(self, root_index, rel, .auto);
}

/// Explorer open with an explicit placement; `null` docks the file in the
/// focused tab's side panel instead.
pub fn fileExplorerOpenWith(self: anytype, root_index: usize, rel: []const u8, placement: ?FileOpenPlacement) void {
    const roots = fileViewerRoots(self);
    if (root_index >= roots.len) return;
    const path = file_explorer.joinAbsolute(self.allocator, roots[root_index].path, rel) catch return;
    defer self.allocator.free(path);
    if (placement) |value| openFileInViewerWith(self, path, value) else openFileInSidePanel(self, path);
}

// ------------------------------------------------------------------
// Test hooks: no daemon, no worker threads
// ------------------------------------------------------------------

/// Tests: `startCall` records requests in `test_requests` instead of
/// spawning workers; `testFinishRead` / `testFinishWrite` complete them
/// through the same apply paths a daemon answer takes.
pub var test_hold_requests: bool = false;
pub const TestRequest = struct { kind: CallKind, params_json: []u8 };
pub var test_requests: std.ArrayList(TestRequest) = .empty;

pub fn testClearRequests() void {
    for (test_requests.items) |request| page.free(request.params_json);
    test_requests.clearRetainingCapacity();
}

pub fn testResetRequests() void {
    testClearRequests();
    test_requests.deinit(page);
    test_requests = .empty;
}

/// Marks the selected workspace's roots as fetched.
pub fn testSetReadyRoots(self: anytype, roots: []const Root) !void {
    const index = selectedProjectIndex(self) orelse return error.NoWorkspace;
    const workspace_id = self.project_controller.projects.items[index].id;
    const entry = rootsEntry(self, workspace_id) orelse blk: {
        const owned = try page.dupe(u8, workspace_id);
        try self.file_viewer.roots.append(page, .{ .workspace_id = owned });
        break :blk &self.file_viewer.roots.items[self.file_viewer.roots.items.len - 1];
    };
    const arena = entry.arena.allocator();
    const copies = try arena.alloc(Root, roots.len);
    for (roots, copies) |root, *copy| copy.* = .{
        .id = try arena.dupe(u8, root.id),
        .name = try arena.dupe(u8, root.name),
        .path = try arena.dupe(u8, root.path),
    };
    entry.roots = copies;
    entry.status = .ready;
}

/// Completes file pane `pane_id`'s read with `text` (hash `sha`).
pub fn testFinishRead(self: anytype, pane_id: WorkspacePaneId, text: []const u8, sha: []const u8) !void {
    const doc = fileViewerDocument(self, pane_id) orelse return error.NoDocument;
    // `fileViewerDocument` may only have waited for roots so far.
    if (doc.status == .waiting_roots or !doc.loading) startLoad(self, doc);
    const call = try page.create(Call);
    call.* = .{
        .kind = .read,
        .workspace_id = try page.dupe(u8, doc.workspace_id),
        .pane_id = pane_id,
        .path = try page.dupe(u8, doc.path),
        .generation = doc.load_generation,
        .pref_path = try page.dupe(u8, ""),
        .params_json = try page.dupe(u8, ""),
    };
    defer call.destroy();
    const arena = call.arena.allocator();
    try prepareRead(call, arena, .{
        .root = try arena.dupe(u8, doc.root_id),
        .path = try arena.dupe(u8, doc.relative),
        .name = try arena.dupe(u8, doc.name()),
        .size = text.len,
        .kind = proto.kindForPath(doc.path),
        .encoding = .utf8,
        .content = try arena.dupe(u8, text),
        .sha256 = try arena.dupe(u8, sha),
    });
    applyCall(self, call);
}

/// Answers skill pane `pane_id`'s read with a host's JSON envelope (null: the
/// host never answered). `age` 1 answers the read before the latest one.
pub fn testFinishSkill(self: anytype, workspace_id: []const u8, pane_id: WorkspacePaneId, path: []const u8, envelope: ?[]const u8, age: u32) !void {
    const doc = findDocument(self, workspace_id, pane_id, path);
    var read: SkillRead = .{
        .workspace_id = try page.dupe(u8, workspace_id),
        .pane_id = pane_id,
        .path = try page.dupe(u8, path),
        .generation = if (doc) |value| value.load_generation -% age else 0,
        .since_ms = 0,
    };
    defer read.deinit();
    finishSkillRead(self, &read, envelope);
}

/// Completes the pane's save in flight: `err_code` null succeeds with `sha`.
pub fn testFinishWrite(self: anytype, pane_id: WorkspacePaneId, err_code: ?[]const u8, sha: []const u8) !void {
    const doc = fileViewerDocument(self, pane_id) orelse return error.NoDocument;
    const buffer = doc.edit orelse return error.NotEditing;
    const call = try page.create(Call);
    call.* = .{
        .kind = .write,
        .workspace_id = try page.dupe(u8, doc.workspace_id),
        .pane_id = pane_id,
        .path = try page.dupe(u8, doc.path),
        .generation = buffer.save_generation,
        .pref_path = try page.dupe(u8, ""),
        .params_json = try page.dupe(u8, ""),
        .saved_text = try page.dupe(u8, buffer.text()),
    };
    defer call.destroy();
    if (err_code) |code| {
        call.err_code = try call.arena.allocator().dupe(u8, code);
    } else call.write_sha = try call.arena.allocator().dupe(u8, sha);
    applyWriteCall(self, call);
}

/// Forgets every document (and its edit buffer) as a restart would; drafts
/// on disk stay.
pub fn testForgetDocuments(self: anytype) void {
    for (self.file_viewer.documents.items) |doc| {
        doc.deinit(self);
        page.destroy(doc);
    }
    self.file_viewer.documents.clearRetainingCapacity();
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "locate picks the longest matching root and rejects siblings" {
    const roots = [_]Root{
        .{ .id = "home", .name = "verde", .path = "/w/verde" },
        .{ .id = "cloud", .name = "cloud", .path = "/w/verde/cloud" },
        .{ .id = "other", .name = "other", .path = "/w/other/" },
    };
    const home = locate(&roots, "/w/verde/src/main.zig").?;
    try std.testing.expectEqualStrings("home", home.root.id);
    try std.testing.expectEqualStrings("src/main.zig", home.relative);
    const nested = locate(&roots, "/w/verde/cloud/app.ts").?;
    try std.testing.expectEqualStrings("cloud", nested.root.id);
    try std.testing.expectEqualStrings("app.ts", nested.relative);
    try std.testing.expectEqualStrings("README", locate(&roots, "/w/other/README").?.relative);
    try std.testing.expect(locate(&roots, "/w/verde-cloud/x") == null);
    try std.testing.expect(locate(&roots, "/elsewhere") == null);
    try std.testing.expectEqualStrings("", locate(&roots, "/w/verde").?.relative);
}

test "text model splits lines, expands tabs, and keeps source spans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = "a\tb\r\n\nconst x = 1;\n";
    const model = try buildTextModel(arena.allocator(), text, .zig);
    try std.testing.expectEqual(@as(usize, 3), model.lines.len);
    try std.testing.expectEqualStrings("a   b", model.lines[0].display);
    try std.testing.expectEqualStrings("a\tb", text[model.lines[0].start..][0..model.lines[0].len]);
    try std.testing.expectEqualStrings("", model.lines[1].display);
    try std.testing.expect(model.lines[2].token_count > 0);
    try std.testing.expectEqual(@as(u32, 12), model.max_cols);
    try std.testing.expectEqualStrings("\nconst x = 1;", sourceForLines(text, model.lines, 1, 2));
    try std.testing.expectEqualStrings("a\tb", sourceForLines(text, model.lines, 0, 0));

    const plain = try buildTextModel(arena.allocator(), "no newline", null);
    try std.testing.expectEqual(@as(usize, 1), plain.lines.len);
    try std.testing.expect(!plain.highlighted);
    const empty = try buildTextModel(arena.allocator(), "", null);
    try std.testing.expectEqual(@as(usize, 0), empty.lines.len);
}

test {
    _ = file_editor;
    _ = @import("herdr_types.zig");
    _ = @import("surface_controller.zig");
    _ = @import("../ui/agent_prompt_popover.zig");
}

test "roots completion does not restart an in-flight remote skill read" {
    // Only the file viewer part of the app state is read here.
    var app: @import("../state.zig").AppState = undefined;
    app.file_viewer = .{};
    defer app.file_viewer.deinit(std.testing.allocator);

    const target: skill_uses.Target = .{
        .profile_id = "remote-host",
        .workspace_id = "ws-remote",
        .thread_id = "th-1",
        .tool_call_id = "tc-1",
        .name = "my-skill",
    };
    const skill_path = try skill_uses.panePathAlloc(page, target);
    const doc = try page.create(Document);
    doc.* = .{
        .workspace_id = try page.dupe(u8, "ws-local"),
        .pane_id = 2,
        .path = skill_path,
    };
    try app.file_viewer.documents.append(page, doc);
    try app.file_viewer.roots.append(page, .{ .workspace_id = try page.dupe(u8, "ws-local"), .status = .loading });

    startLoad(&app, doc);
    try std.testing.expectEqual(@as(usize, 1), app.file_viewer.skill_reads.items.len);
    const gen_before = doc.load_generation;

    const call = try page.create(Call);
    call.* = .{
        .kind = .roots,
        .workspace_id = try page.dupe(u8, "ws-local"),
        .pref_path = try page.dupe(u8, ""),
        .params_json = try page.dupe(u8, ""),
    };
    defer call.destroy();
    applyCall(&app, call);

    try std.testing.expectEqual(gen_before, doc.load_generation);
    try std.testing.expectEqual(@as(usize, 1), app.file_viewer.skill_reads.items.len);
}

test "overwrite prompt clears saving state when reload fails" {
    // Only the file viewer part of the app state is read here.
    var app: @import("../state.zig").AppState = undefined;
    app.file_viewer = .{};
    defer app.file_viewer.deinit(std.testing.allocator);

    const sha: [file_editor.SHA256_HEX_LEN]u8 = @splat('a');
    const doc = try page.create(Document);
    doc.* = .{
        .workspace_id = try page.dupe(u8, "ws-1"),
        .pane_id = 3,
        .path = try page.dupe(u8, "/w/b.zig"),
        .status = .ready,
        .has_content = true,
        .edit = try file_editor.Buffer.init(page, "hello", &sha),
    };
    try app.file_viewer.documents.append(page, doc);
    try app.file_viewer.roots.append(page, .{
        .workspace_id = try page.dupe(u8, "ws-1"),
        .status = .failed,
        .message = "roots failed",
    });

    const buffer = doc.edit.?;
    buffer.overwrite_pending = true;
    buffer.save_state = .saving;
    startLoad(&app, doc);
    try std.testing.expect(!buffer.overwrite_pending);
    try std.testing.expectEqual(file_editor.SaveState.failed, buffer.save_state);
}
