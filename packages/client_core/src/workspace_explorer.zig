//! Workspace explorer: the file tree, preview and text saves
//! (`workspace.files.list`, `workspace.files.read`, `workspace.files.write`)
//! and the workspace-wide Changes view (`git.changes.workspace`,
//! `git.changes.file_patch`).
//!
//! Files are addressed as (root id, root-relative path): `home` is the
//! workspace home, other roots are verde.toml folder names, and "" is the
//! root itself. Absolute host paths (`Root.path`) are informational and are
//! never sent. Directories load lazily, one request per expanded folder.
//! Changes refresh only for the watched workspace, on open, chat-turn changes
//! and foreground; nothing is polled. The file preview and the patch keep only
//! the newest request, and `workspace_preview_close` drops their bodies.
//!
//! Saving (`workspace_file_save`) sends the whole edited text with the
//! `sha256` of the read it started from; the host refuses with `conflict` when
//! the file changed since. `overwrite` re-reads the current hash first and
//! saves over it. The save is independent of the preview (clients close the
//! preview right after reading) and only the newest one is kept, in
//! `workspace_file_save`. It needs `repository:read` + `chat:write` and the
//! host's `workspace.files.write.v1` capability; `FileView.can_edit` says
//! whether the file on screen can be edited at all.
const std = @import("std");
const h = @import("host.zig");
const rpc = @import("rpc.zig");
const p = @import("projection.zig");
const m = @import("git_models.zig");
const clone = @import("state_clone.zig");
const add = @import("chat_catalogs.zig").append;
const A = std.mem.Allocator;
const V = std.json.Value;
const E = h.ApiError;
const eq = h.eq;

/// Workspaces with a cached tree or changes list; the oldest is evicted.
pub const MAX_WORKSPACES = 8;
/// Loaded directories per workspace.
pub const MAX_DIRS = 512;
/// Matches the daemon's `MAX_LIST_ENTRIES`.
pub const MAX_ENTRIES = 5000;
pub const MAX_PATH_BYTES = 4096;
pub const MAX_ROOT_ID_BYTES = 256;
/// Enough unchanged context to show a whole file around its changes.
pub const MAX_CONTEXT_LINES: u32 = 1_000_000;
/// Paired clients default preview read cap (fast initial preview).
pub const READ_TEXT_BYTES: u64 = 512 * 1024;
pub const READ_IMAGE_BYTES: u64 = 600 * 1024;
/// Full-source read/write cap for editing files that exceed the 512 KiB preview cap
/// (matches the daemon's `DEFAULT_TEXT_BYTES` and `MAX_WRITE_BYTES`, staying safely
/// under the 8 MiB RPC ceiling after JSON escaping).
pub const EDIT_TEXT_BYTES: u64 = 2 * 1024 * 1024;
pub const SAVE_TEXT_BYTES: u64 = EDIT_TEXT_BYTES;
pub const HOME_ROOT_ID = "home";
/// Runtime capability of hosts that serve `workspace.files.write`.
pub const WRITE_CAPABILITY = "workspace.files.write.v1";

pub const Root = struct {
    /// Opaque: `home`, or the verde.toml folder name. Sent back as `root`.
    id: []const u8,
    /// Display name (folder name, or the home directory's basename).
    name: []const u8,
    /// Absolute path on the host; informational (agent prompts), never sent.
    path: []const u8 = "",
    /// The workspace home; other roots prefix display paths with `name`.
    home: bool = false,
};

pub const Entry = struct {
    name: []const u8,
    /// Root-relative.
    path: []const u8,
    /// `directory` or `file`.
    kind: []const u8,
    size: u64 = 0,
    /// Gitignored and untracked: shown dimmed.
    ignored: bool = false,
    symlink: bool = false,
};

pub const Dir = struct {
    root: []const u8,
    /// Root-relative; "" is the root itself.
    path: []const u8,
    entries: []const Entry = &.{},
    /// More children exist than were returned.
    truncated: bool = false,
    loading: bool = false,
    loaded: bool = false,
    @"error": ?h.LocalError = null,
};

/// `workspace_files:<workspace_id>`.
pub const FilesView = struct {
    workspace_id: []const u8,
    supported: bool = true,
    loading: bool = false,
    loaded: bool = false,
    roots: []const Root = &.{},
    /// Every directory requested so far; expansion state belongs to the UI.
    dirs: []const Dir = &.{},
    @"error": ?h.LocalError = null,
};

/// `workspace_changes:<workspace_id>`.
pub const ChangesView = struct {
    workspace_id: []const u8,
    supported: bool = true,
    loading: bool = false,
    loaded: bool = false,
    /// Claims revision; unchanged revision and repos mean unchanged data.
    revision: u64 = 0,
    repos: []const m.WorkspaceRepo = &.{},
    @"error": ?h.LocalError = null,
};

/// `workspace.files.read` result: `text`/`markdown` carry UTF-8 `content`,
/// `image` base64 `content`; `binary`, `external` and `too_large` none.
pub const ReadResult = struct {
    root: []const u8,
    path: []const u8,
    name: []const u8 = "",
    size: u64 = 0,
    kind: []const u8,
    mime: ?[]const u8 = null,
    /// `none`, `utf8` or `base64`.
    encoding: []const u8 = "none",
    content: []const u8 = "",
    truncated: bool = false,
    /// Lowercase hex SHA-256 of the whole file (complete text reads only):
    /// the `base_sha256` a save sends back.
    sha256: ?[]const u8 = null,
};

/// `workspace_file`: the latest requested file preview only.
pub const FileView = struct {
    workspace_id: []const u8 = "",
    root: []const u8 = "",
    path: []const u8 = "",
    supported: bool = true,
    loading: bool = false,
    result: ?ReadResult = null,
    /// The result is complete text this device may save back: text or
    /// markdown, not truncated, with a `sha256`, on a host that serves
    /// `workspace.files.write` and a device with `chat:write`.
    can_edit: bool = false,
    /// True when a preview read was truncated at `READ_TEXT_BYTES` but the
    /// complete UTF-8 file fits within `EDIT_TEXT_BYTES` and this device is
    /// authorized to load the complete source for editing (`full: true`).
    can_load_full: bool = false,
    @"error": ?h.LocalError = null,
};

/// `workspace.files.write` result.
pub const WriteResult = struct {
    root: []const u8,
    path: []const u8,
    size: u64 = 0,
    /// Hash of the saved text: the base for the next save.
    sha256: []const u8 = "",
};

/// `workspace_file_save`: the latest save only. Typed failures in `error`:
/// `conflict` (the file changed on the host), `scope_denied`, `unsupported`
/// (host too old), `too_large`, `not_text`, `not_editable`, plus the usual
/// connection codes.
pub const SaveView = struct {
    workspace_id: []const u8 = "",
    root: []const u8 = "",
    path: []const u8 = "",
    supported: bool = true,
    saving: bool = false,
    /// Set once the host wrote the file.
    result: ?WriteResult = null,
    @"error": ?h.LocalError = null,
};

/// `workspace_patch`: the latest requested file patch only.
pub const PatchView = struct {
    workspace_id: []const u8 = "",
    root: []const u8 = "",
    path: []const u8 = "",
    context_lines: ?u32 = null,
    supported: bool = true,
    loading: bool = false,
    result: ?m.FilePatchResult = null,
    @"error": ?h.LocalError = null,
};

const Kind = enum { roots, dir, read, changes, patch, save_read, save };
const Request = struct { id: u64, kind: Kind, intent_id: []const u8, workspace_id: []const u8, root: []const u8 = "", path: []const u8 = "" };
const Changes = struct { view: ChangesView, dirty: bool = false, in_flight: bool = false };

pub const State = struct {
    files: []const FilesView = &.{},
    changes: []const Changes = &.{},
    patch: PatchView = .{},
    patch_id: ?u64 = null,
    file: FileView = .{},
    file_id: ?u64 = null,
    save: SaveView = .{},
    save_id: ?u64 = null,
    /// The text an `overwrite` save sends once its hash read lands.
    save_content: []const u8 = "",
    /// The workspace whose Changes view is on screen.
    watched: []const u8 = "",
    requests: []const Request = &.{},
};

const tags = [_][]const u8{ "workspace_files_list", "workspace_file_read", "workspace_preview_close", "workspace_changes_open", "workspace_changes_close", "workspace_file_patch", "workspace_file_save" };

pub fn owns(tag: []const u8) bool {
    for (tags) |t| if (eq(t, tag)) return true;
    return false;
}

pub fn receiptFields(tag: []const u8) ?[]const u8 {
    if (eq(tag, "workspace_files_list")) return "workspace_id root path";
    if (eq(tag, "workspace_file_read")) return "workspace_id root path full";
    if (eq(tag, "workspace_changes_open") or eq(tag, "workspace_changes_close") or eq(tag, "workspace_preview_close")) return "workspace_id";
    if (eq(tag, "workspace_file_patch")) return "workspace_id root path context_lines";
    if (eq(tag, "workspace_file_save")) return "workspace_id root path content base_sha256 overwrite";
    return null;
}

const ListIntent = struct { root: ?[]const u8 = null, path: ?[]const u8 = null };
const ReadIntent = struct { root: []const u8, path: []const u8, full: bool = false };
const SaveIntent = struct { root: []const u8, path: []const u8, content: []const u8, base_sha256: ?[]const u8 = null, overwrite: bool = false };

pub fn validate(a: A, tag: []const u8, v: V) E!void {
    const ws = try h.string(v, "workspace_id");
    if (ws.len == 0 or ws.len > 256) return error.InvalidArgument;
    if (eq(tag, "workspace_files_list")) {
        _ = try h.decode(ListIntent, a, v);
    } else if (eq(tag, "workspace_file_read")) {
        _ = try h.decode(ReadIntent, a, v);
    } else if (eq(tag, "workspace_file_patch")) {
        _ = try h.decode(m.FilePatchRequest, a, v);
    } else if (eq(tag, "workspace_file_save")) {
        _ = try h.decode(SaveIntent, a, v);
    }
}

pub fn intent(tx: *h.Transaction, tag: []const u8, v: V) E!void {
    if (!owns(tag)) return;
    const a = tx.allocator();
    const id = try h.string(v, "intent_id");
    const ws = try h.string(v, "workspace_id");
    const s = &tx.state.explorer;
    if (eq(tag, "workspace_changes_close")) {
        if (eq(s.watched, ws)) s.watched = "";
        return receipt(tx, id, "succeeded", null);
    }
    if (eq(tag, "workspace_preview_close")) {
        // Drops (possibly large) bodies; a response still in flight is ignored.
        if (eq(s.file.workspace_id, ws)) {
            s.file = .{ .supported = s.file.supported };
            s.file_id = null;
        }
        if (eq(s.patch.workspace_id, ws)) {
            s.patch = .{ .supported = s.patch.supported };
            s.patch_id = null;
        }
        return receipt(tx, id, "succeeded", null);
    }
    const saving = eq(tag, "workspace_file_save");
    if (saving and !(scoped(&tx.state, "repository:read") and scoped(&tx.state, "chat:write")))
        return receipt(tx, id, "failed", failure("scope_denied", "This device can't edit files. Pair it with chat access to edit."));
    if (!scoped(&tx.state, "repository:read")) return receipt(tx, id, "failed", failure("scope_denied", "This device can't browse workspace files."));
    if (!online(&tx.state)) {
        const code: []const u8 = if (!tx.state.network_available) "offline" else if (tx.state.lifecycle != .foreground) "cancelled" else "connecting";
        var err = failure(code, "Wait for the host connection, then try again.");
        err.retryable = true;
        return receipt(tx, id, "failed", err);
    }
    if (eq(tag, "workspace_files_list")) {
        const r = try h.decode(ListIntent, a, v);
        const path = std.mem.trimEnd(u8, r.path orelse "", "/");
        if (r.root) |root| if (!validRoot(root) or !relative(path)) return receipt(tx, id, "failed", failure("invalid_path", "This folder can't be opened."));
        const f = try filesFor(tx, ws);
        if (!f.supported) return receipt(tx, id, "failed", failure("unsupported", "Update verde on the computer to browse files."));
        const root = r.root orelse {
            if (f.loading) return receipt(tx, id, "succeeded", null);
            f.loading = true;
            return track(tx, .roots, id, ws, "", "", try rpc.request(tx, "workspace.files.list", .{ .workspace_id = ws }, read));
        };
        const d = try dirFor(tx, f, root, path) orelse return receipt(tx, id, "failed", failure("resource_limit", "Collapse some folders first."));
        if (d.loading) return receipt(tx, id, "succeeded", null);
        d.loading = true;
        return track(tx, .dir, id, ws, d.root, d.path, try rpc.request(tx, "workspace.files.list", .{ .workspace_id = ws, .root = d.root, .path = d.path }, read));
    }
    if (eq(tag, "workspace_file_read")) {
        const r = try h.decode(ReadIntent, a, v);
        if (!validRoot(r.root) or r.path.len == 0 or !relative(r.path)) return receipt(tx, id, "failed", failure("invalid_path", "This file can't be opened."));
        if (!s.file.supported) return receipt(tx, id, "failed", failure("unsupported", "Update verde on the computer to preview files."));
        // A newer preview replaces the one on screen; the older response is dropped.
        s.file = .{ .workspace_id = try a.dupe(u8, ws), .root = r.root, .path = r.path, .loading = true };
        s.file_id = try rpc.request(
            tx,
            "workspace.files.read",
            .{ .workspace_id = ws, .root = r.root, .path = r.path, .max_bytes = if (r.full) EDIT_TEXT_BYTES else READ_TEXT_BYTES, .max_image_bytes = if (r.full) @as(u64, 0) else READ_IMAGE_BYTES },
            if (r.full) read_full else read,
        );
        return track(tx, .read, id, ws, r.root, r.path, s.file_id.?);
    }
    if (saving) {
        const r = try h.decode(SaveIntent, a, v);
        if (!validRoot(r.root) or r.path.len == 0 or !relative(r.path)) return receipt(tx, id, "failed", failure("invalid_path", "This file can't be saved."));
        if (r.content.len > SAVE_TEXT_BYTES) return receipt(tx, id, "failed", failure("too_large", "This file is too large to edit here."));
        if (!std.unicode.utf8ValidateSlice(r.content) or std.mem.indexOfScalar(u8, r.content, 0) != null)
            return receipt(tx, id, "failed", failure("not_text", "Only plain text can be saved."));
        if (!r.overwrite and (r.base_sha256 == null or !validHash(r.base_sha256.?)))
            return receipt(tx, id, "failed", failure("not_editable", "Reload the file, then edit it again."));
        if (!s.save.supported or !hostWrites(&tx.state)) return receipt(tx, id, "failed", failure("unsupported", "Update verde on the computer to edit files."));
        // A newer save replaces the one in flight; its response is dropped.
        s.save = .{ .workspace_id = try a.dupe(u8, ws), .root = r.root, .path = r.path, .saving = true };
        s.save_id = null;
        s.save_content = "";
        if (!r.overwrite) return sendSave(tx, id, ws, r.root, r.path, r.content, r.base_sha256.?);
        // Overwrite: read the file's current hash, then save over it.
        s.save_content = r.content;
        const read_id = rpc.request(tx, "workspace.files.read", .{ .workspace_id = ws, .root = r.root, .path = r.path, .max_bytes = EDIT_TEXT_BYTES, .max_image_bytes = 0 }, read_full) catch |err|
            return saveRequestFailed(tx, id, err);
        s.save_id = read_id;
        return track(tx, .save_read, id, ws, r.root, r.path, read_id);
    }
    if (eq(tag, "workspace_changes_open")) {
        s.watched = try a.dupe(u8, ws);
        const c = try changesFor(tx, ws);
        if (!c.view.supported) return receipt(tx, id, "failed", failure("unsupported", "Update verde on the computer to see workspace changes."));
        if (c.in_flight) {
            // Coalesce: one trailing refresh after the read in flight.
            c.dirty = true;
            return receipt(tx, id, "succeeded", null);
        }
        return requestChanges(tx, c, id);
    }
    // workspace_file_patch
    const r = try h.decode(m.FilePatchRequest, a, v);
    if (!opaqueRoot(r.root) or r.path.len == 0 or !relative(r.path))
        return receipt(tx, id, "failed", failure("invalid_path", "This file can't be shown."));
    if (!s.patch.supported) return receipt(tx, id, "failed", failure("unsupported", "Update verde on the computer to see diffs."));
    const context: ?u32 = if (r.context_lines) |n| @min(n, MAX_CONTEXT_LINES) else null;
    // A newer patch replaces the one on screen; the older response is dropped.
    s.patch = .{ .workspace_id = r.workspace_id, .root = r.root, .path = r.path, .context_lines = context, .loading = true };
    s.patch_id = try rpc.request(tx, "git.changes.file_patch", m.FilePatchRequest{ .workspace_id = r.workspace_id, .root = r.root, .path = r.path, .context_lines = context }, read);
    try track(tx, .patch, id, r.workspace_id, "", "", s.patch_id.?);
}

/// Drains `@explore` RPC outcomes, then sends the watched workspace's
/// trailing refresh when one is due.
pub fn pump(tx: *h.Transaction) E!void {
    const s = &tx.state.explorer;
    const a = tx.allocator();
    const count = tx.state.rpc.results.len;
    for (0..count) |_| {
        const result = rpc.takeResult(tx).?;
        if (result.intent_id == null or !eq(result.intent_id.?, "@explore")) {
            try add(rpc.Result, a, &tx.state.rpc.results, result);
            continue;
        }
        var request: ?Request = null;
        for (s.requests, 0..) |r, i| if (r.id == result.id) {
            request = r;
            const next = try a.alloc(Request, s.requests.len - 1);
            @memcpy(next[0..i], s.requests[0..i]);
            @memcpy(next[i..], s.requests[i + 1 ..]);
            s.requests = next;
            break;
        };
        const r = request orelse continue;
        tx.changed = true;
        switch (r.kind) {
            .roots => try listedRoots(tx, r, result),
            .dir => try listedDir(tx, r, result),
            .read => try readFile(tx, r, result),
            .changes => try changed(tx, r, result),
            .patch => try patched(tx, r, result),
            .save_read => try saveHashRead(tx, r, result),
            .save => try saved(tx, r, result),
        }
    }
    if (s.watched.len == 0 or !online(&tx.state) or !scoped(&tx.state, "repository:read")) return;
    for (@constCast(s.changes)) |*c| if (eq(c.view.workspace_id, s.watched) and c.dirty and !c.in_flight and c.view.supported) {
        try requestChanges(tx, c, "");
    };
}

/// Chat turns are what edit files: refresh the watched Changes list.
pub fn turnChanged(tx: *h.Transaction) void {
    const s = &tx.state.explorer;
    for (@constCast(s.changes)) |*c| if (eq(c.view.workspace_id, s.watched)) {
        c.dirty = true;
    };
}

pub fn observe(tx: *h.Transaction, event: V) E!void {
    const s = &tx.state.explorer;
    if (tx.state.auth.credential == null) {
        if (s.files.len > 0 or s.changes.len > 0 or s.patch.path.len > 0 or s.file.path.len > 0 or s.watched.len > 0) {
            tx.state.explorer = .{};
            tx.changed = true;
        }
        return;
    }
    if (eq(p.s(event, "type"), "foreground")) turnChanged(tx);
}

pub fn query(a: A, s: *const h.State, selector: []const u8) E!?V {
    const e = &s.explorer;
    if (std.mem.startsWith(u8, selector, "workspace_files:")) {
        const ws = selector["workspace_files:".len..];
        for (e.files) |f| if (eq(f.workspace_id, ws)) return try h.parse(a, try h.encode(a, f));
        return try h.parse(a, try h.encode(a, FilesView{ .workspace_id = ws }));
    }
    if (std.mem.startsWith(u8, selector, "workspace_changes:")) {
        const ws = selector["workspace_changes:".len..];
        for (e.changes) |c| if (eq(c.view.workspace_id, ws)) return try h.parse(a, try h.encode(a, c.view));
        return try h.parse(a, try h.encode(a, ChangesView{ .workspace_id = ws }));
    }
    if (eq(selector, "workspace_patch")) return try h.parse(a, try h.encode(a, e.patch));
    if (eq(selector, "workspace_file")) return try h.parseLimit(a, try h.encode(a, e.file), h.MAX_HTTP_INPUT);
    if (eq(selector, "workspace_file_save")) return try h.parse(a, try h.encode(a, e.save));
    return null;
}

pub fn scopes(a: A, before: *const h.State, after: *const h.State) E![]const []const u8 {
    var out: []const []const u8 = &.{};
    const b = &before.explorer;
    const n = &after.explorer;
    if (!clone.equal(PatchView, b.patch, n.patch)) try add([]const u8, a, &out, "workspace_patch");
    if (!clone.equal(FileView, b.file, n.file)) try add([]const u8, a, &out, "workspace_file");
    if (!clone.equal(SaveView, b.save, n.save)) try add([]const u8, a, &out, "workspace_file_save");
    for (n.files) |f| {
        var same = false;
        for (b.files) |old| if (eq(old.workspace_id, f.workspace_id)) {
            same = clone.equal(FilesView, old, f);
        };
        if (!same) try add([]const u8, a, &out, try std.fmt.allocPrint(a, "workspace_files:{s}", .{f.workspace_id}));
    }
    for (b.files) |old| if (!hasFiles(n, old.workspace_id)) try add([]const u8, a, &out, try std.fmt.allocPrint(a, "workspace_files:{s}", .{old.workspace_id}));
    for (n.changes) |c| {
        var same = false;
        for (b.changes) |old| if (eq(old.view.workspace_id, c.view.workspace_id)) {
            same = clone.equal(ChangesView, old.view, c.view);
        };
        if (!same) try add([]const u8, a, &out, try std.fmt.allocPrint(a, "workspace_changes:{s}", .{c.view.workspace_id}));
    }
    for (b.changes) |old| if (!hasChanges(n, old.view.workspace_id)) try add([]const u8, a, &out, try std.fmt.allocPrint(a, "workspace_changes:{s}", .{old.view.workspace_id}));
    return out;
}

fn hasFiles(s: *const State, ws: []const u8) bool {
    for (s.files) |f| if (eq(f.workspace_id, ws)) return true;
    return false;
}
fn hasChanges(s: *const State, ws: []const u8) bool {
    for (s.changes) |c| if (eq(c.view.workspace_id, ws)) return true;
    return false;
}

const read: rpc.Options = .{ .mutation = false, .intent_id = "@explore" };
const read_full: rpc.Options = .{ .mutation = false, .intent_id = "@explore", .timeout_ms = 30_000, .large_payload = true };
/// A save is not replayed after an auth refresh; the hash guard makes a retry
/// by the user safe (an applied save then answers `conflict`).
const write: rpc.Options = .{ .mutation = true, .retry_auth = false, .intent_id = "@explore", .timeout_ms = 30_000, .large_payload = true };

fn track(tx: *h.Transaction, kind: Kind, intent_id: []const u8, ws: []const u8, root: []const u8, path: []const u8, id: u64) E!void {
    try add(Request, tx.allocator(), &tx.state.explorer.requests, .{ .id = id, .kind = kind, .intent_id = intent_id, .workspace_id = ws, .root = root, .path = path });
    if (intent_id.len > 0) receipt(tx, intent_id, "pending", null);
}

fn requestChanges(tx: *h.Transaction, c: *Changes, intent_id: []const u8) E!void {
    c.dirty = false;
    c.in_flight = true;
    c.view.loading = true;
    try track(tx, .changes, intent_id, c.view.workspace_id, "", "", try rpc.request(tx, "git.changes.workspace", m.WorkspaceRequest{ .workspace_id = c.view.workspace_id }, read));
}

fn listedRoots(tx: *h.Transaction, r: Request, result: rpc.Result) E!void {
    const f = findFiles(tx, r.workspace_id) orelse return receipt(tx, r.intent_id, "failed", failure("superseded", "This workspace was closed."));
    f.loading = false;
    if (result.@"error") |e| {
        f.@"error" = named(e);
        if (eq(f.@"error".?.code, "method_not_found")) f.supported = false;
        return receipt(tx, r.intent_id, "failed", f.@"error");
    }
    const Wire = struct { roots: []const struct { id: []const u8, name: []const u8 = "", path: []const u8 = "" } = &.{} };
    const data = h.decode(Wire, tx.allocator(), result.value orelse .null) catch |err| {
        if (err == error.OutOfMemory) return err;
        f.@"error" = failure("invalid_response", "Could not read the workspace folders.");
        return receipt(tx, r.intent_id, "failed", f.@"error");
    };
    var roots: []const Root = &.{};
    for (data.roots) |root| {
        if (!validRoot(root.id) or roots.len >= 64) continue;
        // The path only feeds agent prompts; drop one that isn't absolute.
        const path = if (validPath(root.path)) root.path else "";
        const name = if (root.name.len > 0) root.name else root.id;
        try add(Root, tx.allocator(), &roots, .{ .id = root.id, .name = name, .path = path, .home = eq(root.id, HOME_ROOT_ID) });
    }
    f.roots = roots;
    f.loaded = true;
    f.@"error" = null;
    receipt(tx, r.intent_id, "succeeded", null);
}

fn listedDir(tx: *h.Transaction, r: Request, result: rpc.Result) E!void {
    const f = findFiles(tx, r.workspace_id) orelse return receipt(tx, r.intent_id, "failed", failure("superseded", "This workspace was closed."));
    var dir: ?*Dir = null;
    for (@constCast(f.dirs)) |*d| if (eq(d.root, r.root) and eq(d.path, r.path)) {
        dir = d;
    };
    const d = dir orelse return receipt(tx, r.intent_id, "failed", failure("superseded", "This folder was closed."));
    d.loading = false;
    if (result.@"error") |e| {
        d.@"error" = named(e);
        if (eq(d.@"error".?.code, "method_not_found")) f.supported = false;
        return receipt(tx, r.intent_id, "failed", d.@"error");
    }
    const Wire = struct { entries: []const Entry = &.{}, truncated: bool = false };
    const data = h.decode(Wire, tx.allocator(), result.value orelse .null) catch |err| {
        if (err == error.OutOfMemory) return err;
        d.@"error" = failure("invalid_response", "Could not read this folder.");
        return receipt(tx, r.intent_id, "failed", d.@"error");
    };
    var entries: std.ArrayList(Entry) = .empty;
    for (data.entries) |entry| {
        if (entries.items.len >= MAX_ENTRIES) break;
        if (entry.name.len == 0 or entry.path.len == 0 or !relative(entry.path) or !(eq(entry.kind, "directory") or eq(entry.kind, "file"))) continue;
        // Defence in depth: the daemon never lists `.git`.
        if (eq(entry.name, ".git")) continue;
        try entries.append(tx.allocator(), entry);
    }
    d.entries = entries.items;
    d.truncated = data.truncated or data.entries.len > MAX_ENTRIES;
    d.loaded = true;
    d.@"error" = null;
    receipt(tx, r.intent_id, "succeeded", null);
}

fn readFile(tx: *h.Transaction, r: Request, result: rpc.Result) E!void {
    const s = &tx.state.explorer;
    if (s.file_id == null or s.file_id.? != r.id) return receipt(tx, r.intent_id, "failed", failure("superseded", "A newer preview replaced this one."));
    s.file_id = null;
    s.file.loading = false;
    if (result.@"error") |e| {
        s.file.@"error" = named(e);
        if (eq(s.file.@"error".?.code, "method_not_found")) s.file.supported = false;
        return receipt(tx, r.intent_id, "failed", s.file.@"error");
    }
    const data = h.decode(ReadResult, tx.allocator(), result.value orelse .null) catch |err| {
        if (err == error.OutOfMemory) return err;
        s.file.@"error" = failure("invalid_response", "Could not read this file.");
        return receipt(tx, r.intent_id, "failed", s.file.@"error");
    };
    const known = for ([_][]const u8{ "text", "markdown", "image", "binary", "external", "too_large" }) |k| {
        if (eq(k, data.kind)) break true;
    } else false;
    if (!eq(data.root, s.file.root) or !eq(data.path, s.file.path) or !known) {
        s.file.@"error" = failure("invalid_response", "Could not read this file.");
        return receipt(tx, r.intent_id, "failed", s.file.@"error");
    }
    s.file.result = data;
    s.file.can_edit = editable(&tx.state, data);
    s.file.can_load_full = loadableFullForEdit(&tx.state, data);
    s.file.@"error" = null;
    receipt(tx, r.intent_id, "succeeded", null);
}

/// Sends `workspace.files.write` for the save on screen.
fn sendSave(tx: *h.Transaction, intent_id: []const u8, ws: []const u8, root: []const u8, path: []const u8, content: []const u8, base: []const u8) E!void {
    const s = &tx.state.explorer;
    const id = rpc.request(tx, "workspace.files.write", .{ .workspace_id = ws, .root = root, .path = path, .content = content, .base_sha256 = base }, write) catch |err|
        return saveRequestFailed(tx, intent_id, err);
    s.save_id = id;
    s.save_content = "";
    try track(tx, .save, intent_id, ws, root, path, id);
}

fn saveRequestFailed(tx: *h.Transaction, intent_id: []const u8, err: E) E!void {
    const s = &tx.state.explorer;
    s.save.saving = false;
    s.save_id = null;
    s.save_content = "";
    s.save.@"error" = switch (err) {
        // The request (the text, JSON-escaped) is over the transport cap.
        error.ResourceLimit => failure("too_large", "This file is too large to save from here."),
        error.InvalidLifecycle => blk: {
            var e = failure("connecting", "Wait for the host connection, then try again.");
            e.retryable = true;
            break :blk e;
        },
        else => return err,
    };
    tx.changed = true;
    receipt(tx, intent_id, "failed", s.save.@"error");
}

/// An overwrite's hash read landed: save over that version.
fn saveHashRead(tx: *h.Transaction, r: Request, result: rpc.Result) E!void {
    const s = &tx.state.explorer;
    if (s.save_id == null or s.save_id.? != r.id) return receipt(tx, r.intent_id, "failed", failure("superseded", "A newer save replaced this one."));
    s.save_id = null;
    const content = s.save_content;
    s.save_content = "";
    if (result.@"error") |e| return saveFailed(tx, r.intent_id, named(e));
    const data = h.decode(ReadResult, tx.allocator(), result.value orelse .null) catch |err| {
        if (err == error.OutOfMemory) return err;
        return saveFailed(tx, r.intent_id, failure("invalid_response", "Could not save this file."));
    };
    if (!eq(data.root, s.save.root) or !eq(data.path, s.save.path)) return saveFailed(tx, r.intent_id, failure("invalid_response", "Could not save this file."));
    if (!editableResult(data)) return saveFailed(tx, r.intent_id, failure("not_editable", "This file can't be edited here anymore."));
    try sendSave(tx, r.intent_id, s.save.workspace_id, s.save.root, s.save.path, content, data.sha256.?);
}

fn saved(tx: *h.Transaction, r: Request, result: rpc.Result) E!void {
    const s = &tx.state.explorer;
    if (s.save_id == null or s.save_id.? != r.id) return receipt(tx, r.intent_id, "failed", failure("superseded", "A newer save replaced this one."));
    s.save_id = null;
    if (result.@"error") |e| return saveFailed(tx, r.intent_id, named(e));
    const data = h.decode(WriteResult, tx.allocator(), result.value orelse .null) catch |err| {
        if (err == error.OutOfMemory) return err;
        return saveFailed(tx, r.intent_id, failure("invalid_response", "The host's answer was unreadable. Reload to see what was saved."));
    };
    if (!eq(data.root, s.save.root) or !eq(data.path, s.save.path) or !validHash(data.sha256))
        return saveFailed(tx, r.intent_id, failure("invalid_response", "The host's answer was unreadable. Reload to see what was saved."));
    s.save.saving = false;
    s.save.result = data;
    s.save.@"error" = null;
    receipt(tx, r.intent_id, "succeeded", null);
}

fn saveFailed(tx: *h.Transaction, intent_id: []const u8, err: h.LocalError) void {
    const s = &tx.state.explorer;
    s.save.saving = false;
    var e = err;
    if (eq(e.code, "method_not_found")) {
        s.save.supported = false;
        e = failure("unsupported", "Update verde on the computer to edit files.");
    } else if (eq(e.code, "scope_denied")) {
        e.message = "This device can't edit files. Pair it with chat access to edit.";
    } else if (eq(e.code, "too_large")) {
        e.message = "This file is too large to edit here.";
    }
    s.save.@"error" = e;
    receipt(tx, intent_id, "failed", e);
}

/// The host serves `workspace.files.write`.
fn hostWrites(state: *const h.State) bool {
    for (state.rpc.runtime_capabilities) |name| if (eq(name, WRITE_CAPABILITY)) return true;
    return false;
}

/// This device may save `data` back to this host.
fn editable(state: *const h.State, data: ReadResult) bool {
    return editableResult(data) and hostWrites(state) and scoped(state, "repository:read") and scoped(state, "chat:write");
}

/// A truncated preview read can be safely upgraded to a full-source read for editing
/// when the complete UTF-8 file fits within `EDIT_TEXT_BYTES` and this device has write access.
fn loadableFullForEdit(state: *const h.State, data: ReadResult) bool {
    if (!data.truncated) return false;
    if (!(eq(data.kind, "text") or eq(data.kind, "markdown")) or !eq(data.encoding, "utf8")) return false;
    if (data.size == 0 or data.size > EDIT_TEXT_BYTES) return false;
    return hostWrites(state) and scoped(state, "repository:read") and scoped(state, "chat:write");
}

/// Complete text the host hashed whole and a save may replace.
fn editableResult(data: ReadResult) bool {
    if (!(eq(data.kind, "text") or eq(data.kind, "markdown")) or !eq(data.encoding, "utf8")) return false;
    if (data.truncated or data.size > SAVE_TEXT_BYTES or data.content.len != data.size) return false;
    const hash = data.sha256 orelse return false;
    return validHash(hash);
}

/// Lowercase hex SHA-256.
fn validHash(text: []const u8) bool {
    if (text.len != 64) return false;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn changed(tx: *h.Transaction, r: Request, result: rpc.Result) E!void {
    var found: ?*Changes = null;
    for (@constCast(tx.state.explorer.changes)) |*c| if (eq(c.view.workspace_id, r.workspace_id)) {
        found = c;
    };
    const c = found orelse return receipt(tx, r.intent_id, "failed", failure("superseded", "This workspace was closed."));
    c.in_flight = false;
    c.view.loading = false;
    if (result.@"error") |e| {
        c.view.@"error" = named(e);
        if (eq(c.view.@"error".?.code, "method_not_found")) c.view.supported = false;
        // A cancelled read (background, network change) refreshes on reconnect.
        if (eq(e.code, "cancelled")) c.dirty = true;
        return receipt(tx, r.intent_id, "failed", c.view.@"error");
    }
    const data = h.decode(m.WorkspaceResult, tx.allocator(), result.value orelse .null) catch |err| {
        if (err == error.OutOfMemory) return err;
        c.view.@"error" = failure("invalid_response", "Could not read changes.");
        return receipt(tx, r.intent_id, "failed", c.view.@"error");
    };
    if (!eq(data.workspace_id, r.workspace_id)) {
        c.view.@"error" = failure("invalid_response", "Could not read changes.");
        return receipt(tx, r.intent_id, "failed", c.view.@"error");
    }
    c.view.repos = data.repos;
    c.view.revision = data.revision;
    c.view.loaded = true;
    c.view.@"error" = null;
    receipt(tx, r.intent_id, "succeeded", null);
}

fn patched(tx: *h.Transaction, r: Request, result: rpc.Result) E!void {
    const s = &tx.state.explorer;
    if (s.patch_id == null or s.patch_id.? != r.id) return receipt(tx, r.intent_id, "failed", failure("superseded", "A newer diff replaced this one."));
    s.patch_id = null;
    s.patch.loading = false;
    if (result.@"error") |e| {
        s.patch.@"error" = named(e);
        if (eq(s.patch.@"error".?.code, "method_not_found")) s.patch.supported = false;
        return receipt(tx, r.intent_id, "failed", s.patch.@"error");
    }
    const data = h.decode(m.FilePatchResult, tx.allocator(), result.value orelse .null) catch |err| {
        if (err == error.OutOfMemory) return err;
        s.patch.@"error" = failure("invalid_response", "Could not read this diff.");
        return receipt(tx, r.intent_id, "failed", s.patch.@"error");
    };
    if (!eq(data.root, s.patch.root) or !eq(data.path, s.patch.path)) {
        s.patch.@"error" = failure("invalid_response", "Could not read this diff.");
        return receipt(tx, r.intent_id, "failed", s.patch.@"error");
    }
    s.patch.result = data;
    s.patch.@"error" = null;
    receipt(tx, r.intent_id, "succeeded", null);
}

fn findFiles(tx: *h.Transaction, ws: []const u8) ?*FilesView {
    for (@constCast(tx.state.explorer.files)) |*f| if (eq(f.workspace_id, ws)) return f;
    return null;
}

fn filesFor(tx: *h.Transaction, ws: []const u8) E!*FilesView {
    if (findFiles(tx, ws)) |f| return f;
    const s = &tx.state.explorer;
    const keep = if (s.files.len >= MAX_WORKSPACES) s.files[1..] else s.files;
    const next = try tx.allocator().alloc(FilesView, keep.len + 1);
    @memcpy(next[0..keep.len], keep);
    next[keep.len] = .{ .workspace_id = try tx.allocator().dupe(u8, ws) };
    s.files = next;
    return &next[keep.len];
}

fn dirFor(tx: *h.Transaction, f: *FilesView, root: []const u8, path: []const u8) E!?*Dir {
    for (@constCast(f.dirs)) |*d| if (eq(d.root, root) and eq(d.path, path)) return d;
    if (f.dirs.len >= MAX_DIRS) return null;
    const next = try tx.allocator().alloc(Dir, f.dirs.len + 1);
    @memcpy(next[0..f.dirs.len], f.dirs);
    next[f.dirs.len] = .{ .root = try tx.allocator().dupe(u8, root), .path = try tx.allocator().dupe(u8, path) };
    f.dirs = next;
    return &next[f.dirs.len - 1];
}

fn changesFor(tx: *h.Transaction, ws: []const u8) E!*Changes {
    const s = &tx.state.explorer;
    for (@constCast(s.changes)) |*c| if (eq(c.view.workspace_id, ws)) return c;
    const keep = if (s.changes.len >= MAX_WORKSPACES) s.changes[1..] else s.changes;
    const next = try tx.allocator().alloc(Changes, keep.len + 1);
    @memcpy(next[0..keep.len], keep);
    next[keep.len] = .{ .view = .{ .workspace_id = try tx.allocator().dupe(u8, ws) } };
    s.changes = next;
    return &next[keep.len];
}

fn scoped(s: *const h.State, name: []const u8) bool {
    const credential = s.auth.credential orelse return false;
    for (credential.scopes) |scope| if (eq(scope, name)) return true;
    return false;
}

fn online(s: *const h.State) bool {
    return s.lifecycle == .foreground and s.network_available and s.rpc.phase == .ready and s.rpc.bearer != null;
}

/// `WorkspaceRepo.root`: opaque, echoed back verbatim.
fn opaqueRoot(root: []const u8) bool {
    if (root.len == 0 or root.len > MAX_PATH_BYTES or !std.unicode.utf8ValidateSlice(root)) return false;
    for (root) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// Absolute host path (informational root paths).
fn validPath(path: []const u8) bool {
    if (path.len < 1 or path.len > MAX_PATH_BYTES or path[0] != '/') return false;
    return clean(path);
}

/// Root-relative: not absolute, no backslash, controls or `..` component
/// ("" is the root itself). The daemon re-confines every path.
fn relative(path: []const u8) bool {
    if (path.len > MAX_PATH_BYTES or (path.len > 0 and path[0] == '/')) return false;
    return clean(path);
}

fn clean(path: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(path)) return false;
    for (path) |c| if (c < 0x20 or c == 0x7f or c == '\\') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (eq(part, "..")) return false;
    return true;
}

/// Opaque root id: `home` or a folder name; never a path.
fn validRoot(id: []const u8) bool {
    if (id.len == 0 or id.len > MAX_ROOT_ID_BYTES or !std.unicode.utf8ValidateSlice(id)) return false;
    for (id) |c| if (c < 0x20 or c == 0x7f or c == '/' or c == '\\') return false;
    return !eq(id, ".") and !eq(id, "..");
}

fn failure(code: []const u8, message: []const u8) h.LocalError {
    return .{ .domain = "explorer", .code = code, .message = message };
}

/// Daemon codes the UI acts on become the local code; everything else keeps
/// a readable message without raw host text.
fn named(e: h.LocalError) h.LocalError {
    const code = e.rpc_code orelse blk: {
        const kind = e.failure_kind orelse break :blk e.code;
        if (eq(kind, "server_unavailable")) break :blk "server_unavailable";
        if (eq(kind, "identity")) break :blk "identity";
        if (eq(kind, "resource")) break :blk "too_large";
        if (eq(kind, "authentication") or eq(kind, "session_authentication")) break :blk "unauthorized";
        break :blk e.code;
    };
    const message = if (eq(code, "method_not_found"))
        "Update verde on the computer to use this."
    else if (eq(code, "conflict"))
        "This file changed on the computer."
    else if (eq(code, "not_text"))
        "Only text files can be edited."
    else if (eq(code, "invalid_state"))
        "The computer is restarting verde. Try again in a moment."
    else if (eq(code, "path_outside_roots"))
        "This path is outside the workspace folders."
    else if (eq(code, "not_found"))
        "This no longer exists on the host."
    else if (eq(code, "not_directory"))
        "This is not a folder."
    else if (eq(code, "not_file"))
        "This is not a file."
    else if (eq(code, "root_not_found"))
        "This folder is no longer part of the workspace."
    else if (eq(code, "invalid_params"))
        "This path can't be opened."
    else if (eq(code, "resource_not_found"))
        "This workspace is no longer on the host."
    else if (eq(code, "cancelled") or eq(code, "offline"))
        "Connect to the host to refresh."
    else
        "The host couldn't read this workspace.";
    return .{ .domain = "explorer", .code = code, .message = message, .retryable = e.retryable };
}

fn receipt(tx: *h.Transaction, id: []const u8, state: []const u8, err: ?h.LocalError) void {
    if (id.len == 0) return;
    for (@constCast(tx.state.receipts)) |*r| if (eq(r.operation.intent_id, id)) {
        r.operation.state = state;
        r.operation.@"error" = err;
    };
    tx.changed = true;
}
