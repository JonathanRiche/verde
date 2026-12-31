//! `companion.file.list`: the files and media shared in a companion's chat, one
//! entry per file with its latest share, newest first, one page at a time.
//!
//! Nothing is indexed. Every request walks the stored messages from the top
//! again, newest first, and stops when its page is full, so a file already
//! handed out stays out of later pages. The cursor names the walk's top and the
//! last share handed out as positions in the chat, not as rows: messages that
//! arrive or go while someone pages neither fail nor repeat the walk.
//!
//! What counts as a share is what the chat makes openable: the companion's file
//! citations (the phone's own renderer decides, `render_markdown`), images, and
//! files attached to a message. Paths in a person's text are not shares.
//!
//! The list never says more about the disk than the chat's viewer would.
//! A path inside a folder the gateway serves (web_app served_files.zig) is
//! opened beneath that folder; a path in none is passed on as the text it is and
//! never looked at. Verde's own data folder stays out, apart from what the
//! companion made in its own folder beside its profile.

const std = @import("std");
const zqlite = @import("zqlite");
const headless = @import("headless");
const render_markdown = @import("render_markdown");
const attachment_store = @import("attachment_store.zig");
const chat_private = @import("chat_private.zig");
const companions = @import("companions.zig");
const directory_browser = @import("directory_browser.zig");
const message_senders = @import("message_senders.zig");
const workspace_files = @import("workspace_files.zig");

const attachment_protocol = headless.attachment_protocol;
const files_protocol = headless.workspace_files_protocol;
const Allocator = std.mem.Allocator;

pub const METHOD_LIST = "companion.file.list";
pub const DEFAULT_LIMIT: usize = 40;
pub const MAX_LIMIT: usize = 100;

/// Messages, and roughly bytes, copied per store view.
const CHUNK_ROWS: i64 = 128;
const CHUNK_BYTES: usize = 1024 * 1024;

pub const Kind = enum { path, image, attachment };
pub const SharedBy = enum { companion, user, other };
/// `elsewhere`: in no folder this daemon may look at, so nothing is known.
pub const State = enum { available, missing, elsewhere };

/// One entry as it goes on the wire.
pub const File = struct {
    /// The same file has the same key on every page.
    key: []const u8,
    kind: Kind,
    name: []const u8,
    /// Absolute, for kind `path`, and for an image Verde keeps no copy of: the
    /// same path the message itself gives its readers.
    path: []const u8 = "",
    mime: []const u8 = "",
    size: ?u64 = null,
    shared_by: SharedBy,
    /// Who it was when `shared_by` is `other`.
    sender_name: []const u8 = "",
    shared_at_ms: ?i64,
    /// Shared before the companion's last "New conversation".
    earlier: bool,
    workspace_id: []const u8 = companions.HOME_WORKSPACE_ID,
    local_thread_id: []const u8,
    message_id: []const u8,
    /// For `chat.attachment.read`, kind `image` only.
    image_index: ?usize = null,
    /// Kind `attachment` only.
    attachment_id: []const u8 = "",
    state: State = .elsewhere,
};

pub const Listing = struct { files: []const File, next_cursor: ?[]const u8 };

/// The daemon this runs in.
pub const Host = struct { pref_path: []const u8, runtime_id: []const u8 };

/// Opaque to clients.
const Cursor = struct {
    /// The conversation that was current when the walk began, and its newest
    /// message then.
    first: []const u8,
    top: i64,
    /// The last share handed out.
    thread: []const u8,
    sort: i64,
    ordinal: usize,

    /// Whether the walk had passed this share when the cursor was made.
    /// Conversations run as in `openChat`, whether or not `thread` still exists.
    fn passed(self: Cursor, thread: []const u8, sort: i64, ordinal: usize) bool {
        if (std.mem.eql(u8, thread, self.thread)) return sort > self.sort or (sort == self.sort and ordinal >= self.ordinal);
        if (std.mem.eql(u8, thread, self.first)) return true;
        if (std.mem.eql(u8, self.thread, self.first)) return false;
        return std.mem.lessThan(u8, self.thread, thread);
    }
};

const Request = struct {
    id: []const u8,
    shared_by: ?SharedBy,
    limit: usize,
    cursor: ?Cursor,
    /// Chats the asking agent may not read (`chat_private.SKIP_FIELD`).
    hidden: []const []const u8,

    fn parse(arena: Allocator, params: std.json.Value) !Request {
        const id = try companions.parseId(params);
        const object = params.object;
        const shared_by: ?SharedBy = if (try companions.optionalString(object, "shared_by")) |text|
            (if (std.mem.eql(u8, text, "companion")) .companion else if (std.mem.eql(u8, text, "user")) .user else return error.InvalidParams)
        else
            null;
        const limit = (try companions.optionalInt(object, "limit")) orelse DEFAULT_LIMIT;
        if (limit < 1 or limit > MAX_LIMIT) return error.InvalidParams;
        return .{
            .id = id,
            .shared_by = shared_by,
            .limit = @intCast(limit),
            .cursor = if (try companions.optionalString(object, "cursor")) |text| try parseJson(Cursor, arena, text) else null,
            .hidden = if (try companions.optionalString(object, chat_private.SKIP_FIELD)) |text| try parseJson([]const []const u8, arena, text) else &.{},
        };
    }

    fn parseJson(comptime T: type, arena: Allocator, text: []const u8) !T {
        return std.json.parseFromSliceLeaky(T, arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidParams,
        };
    }

    fn hides(self: Request, arena: Allocator, thread_id: []const u8) !bool {
        if (self.hidden.len == 0) return false;
        const key = try std.fmt.allocPrint(arena, "{s} {s}", .{ companions.HOME_WORKSPACE_ID, thread_id });
        for (self.hidden) |hidden| if (std.mem.eql(u8, hidden, key)) return true;
        return false;
    }
};

const Conversation = struct { row_id: i64, id: []const u8 };

const Chat = struct {
    companion_id: []const u8,
    /// The conversation the companion talks in now.
    current: []const u8,
    /// The one this walk began in, then the others, newest first.
    first: []const u8,
    conversations: []const Conversation,
    /// Folders the gateway serves files from, as stored.
    roots: []const []const u8,
};

/// `source` hands out short read views of the store: `acquireReadView()`, with
/// `store()` and `deinit()`. None is held while parsing or touching files.
/// `error.PrivateChat` when the asking agent may not read the chat.
pub fn list(source: anytype, io: std.Io, arena: Allocator, host: Host, params: std.json.Value) !Listing {
    const request = try Request.parse(arena, params);
    const chat = blk: {
        var view = source.acquireReadView();
        defer view.deinit();
        break :blk try openChat(view.store().conn, arena, host, request);
    };
    var walk: Walk = .{
        .arena = arena,
        .io = io,
        .request = request,
        .chat = chat,
        .top = if (request.cursor) |cursor| cursor.top else -1,
        .access = try .init(io, arena, host.pref_path, chat),
    };
    var scratch_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    conversations: for (chat.conversations) |conversation| {
        const is_first = std.mem.eql(u8, conversation.id, chat.first);
        var before: i64 = if (is_first and request.cursor != null) walk.top +| 1 else std.math.maxInt(i64);
        while (true) {
            _ = scratch_state.reset(.retain_capacity);
            const messages = blk: {
                var view = source.acquireReadView();
                defer view.deinit();
                break :blk try loadMessages(view.store().conn, scratch, conversation, before);
            };
            if (messages.len == 0) break;
            if (is_first and before == std.math.maxInt(i64)) walk.top = messages[0].sort_index;
            before = messages[messages.len - 1].sort_index;
            for (messages) |message| if (try walk.addMessage(scratch, conversation, message)) break :conversations;
        }
    }
    {
        var view = source.acquireReadView();
        defer view.deinit();
        try fillTimes(view.store().conn, walk.files.items, walk.places.items);
    }
    return .{ .files = walk.files.items, .next_cursor = if (walk.more) try walk.cursorAlloc() else null };
}

fn openChat(conn: zqlite.Conn, arena: Allocator, host: Host, request: Request) !Chat {
    const companion = (try companions.find(conn, arena, request.id)) orelse return error.NotFound;
    if (try request.hides(arena, companion.thread_id)) return error.PrivateChat;
    const first = if (request.cursor) |cursor| cursor.first else companion.thread_id;
    var conversations: std.ArrayList(Conversation) = .empty;
    {
        // A conversation's id begins with the time it was started, so this is
        // newest first, and stays so whatever becomes of the rows.
        var rows = try conn.rows(
            "select t.id,t.local_thread_id from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=?1 and " ++
                "(t.local_thread_id=?2 or (t.cwd=?3 and t.local_thread_id is not null)) order by t.local_thread_id=?4 desc,t.local_thread_id desc",
            .{ companions.HOME_WORKSPACE_ID, companion.thread_id, try companions.memoryDirAlloc(arena, host.pref_path, companion.id), first },
        );
        defer rows.deinit();
        while (rows.next()) |row| {
            const id = try arena.dupe(u8, row.text(1));
            // Begun after this walk did.
            if (std.mem.eql(u8, id, companion.thread_id) and !std.mem.eql(u8, id, first)) continue;
            if (!try request.hides(arena, id)) try conversations.append(arena, .{ .row_id = row.int(0), .id = id });
        }
        if (rows.err) |err| return err;
    }
    var roots: std.ArrayList([]const u8) = .empty;
    // What `workspace.list` tells the gateway, in its order.
    var rows = try conn.rows(
        \\select path from (
        \\ select w.sort_index as place,w.id as id,-1 as part,w.path as path from workspaces w
        \\ union all
        \\ select w.sort_index,w.id,r.sort_index,b.root_path from workspaces w join workspace_repositories r on r.workspace_id=w.id
        \\  join workspace_repository_bindings b on b.repository_row_id=r.id where b.runtime_id=?1 and b.availability='available'
        \\) order by place,id,part
    , .{host.runtime_id});
    defer rows.deinit();
    while (rows.next()) |row| try roots.append(arena, try arena.dupe(u8, row.text(0)));
    if (rows.err) |err| return err;
    return .{ .companion_id = companion.id, .current = companion.thread_id, .first = first, .conversations = conversations.items, .roots = roots.items };
}

// ---- messages -------------------------------------------------------------------

const Message = struct {
    message_id: []const u8,
    sort_index: i64,
    from_companion: bool,
    /// Empty unless the companion wrote it.
    body: []const u8,
    image_path: []const u8,
    image_mime: []const u8,
    extra_images_json: []const u8,
    time_ms: ?i64,
    sender: ?message_senders.Sender,
    attached: []const Attached,
};

const Attached = struct { path: []const u8, name: []const u8, mime: []const u8 };

/// What people and the companion said. A message sent into a running turn is
/// kept as a system row under this author (`publishSteerAudit`). `role` and
/// `author` come before `body` in the table, so SQLite never reads the long
/// bodies of tool rows.
/// What Verde itself sent into the turn is nobody's.
const SPOKEN = "(role in (0,1) or (role=2 and author='Steering current turn' and coalesce(message_id,'') not glob 'turn:*:steer:decision-delegated:*'))";
const TIME = "coalesce(created_at_ms,updated_at_ms)";

/// The next messages before `before`, newest first; none at the end.
fn loadMessages(conn: zqlite.Conn, arena: Allocator, conversation: Conversation, before: i64) ![]const Message {
    const has_files = "exists(select 1 from message_files where message_id=messages.message_id)";
    var out: std.ArrayList(Message) = .empty;
    var rows = try conn.rows(
        "select message_id,sort_index,role,case when role=1 then body else '' end,image_path,image_mime,extra_images_json," ++ TIME ++ "," ++
            "case when role<>1 and (image_path is not null or extra_images_json is not null or " ++ has_files ++ ") then " ++ message_senders.SENDER_JSON_COLUMN ++ " end," ++
            "role<>1 and " ++ has_files ++ " from messages where thread_id=?1 and sort_index<?2 and " ++ SPOKEN ++ " order by sort_index desc limit ?3",
        .{ conversation.row_id, before, CHUNK_ROWS },
    );
    defer rows.deinit();
    var bytes: usize = 0;
    while (rows.next()) |row| {
        const message_id = try arena.dupe(u8, row.nullableText(0) orelse "");
        const body = row.text(3);
        try out.append(arena, .{
            .message_id = message_id,
            .sort_index = row.int(1),
            .from_companion = row.int(2) == 1,
            .body = if (mayCite(body)) try arena.dupe(u8, body) else "",
            .image_path = try arena.dupe(u8, row.nullableText(4) orelse ""),
            .image_mime = try arena.dupe(u8, row.nullableText(5) orelse ""),
            .extra_images_json = try arena.dupe(u8, row.nullableText(6) orelse ""),
            .time_ms = row.nullableInt(7),
            .sender = try message_senders.parseColumnAlloc(arena, row.nullableText(8)),
            .attached = if (row.int(9) != 0) try loadAttached(conn, arena, conversation, message_id) else &.{},
        });
        bytes += body.len;
        if (bytes >= CHUNK_BYTES) break;
    }
    if (rows.err) |err| return err;
    return out.items;
}

fn loadAttached(conn: zqlite.Conn, arena: Allocator, conversation: Conversation, message_id: []const u8) ![]const Attached {
    var out: std.ArrayList(Attached) = .empty;
    var rows = try conn.rows(
        "select path,name,mime from message_files where message_id=?1 and workspace_id=?2 and thread_id=?3 order by idx",
        .{ message_id, companions.HOME_WORKSPACE_ID, conversation.id },
    );
    defer rows.deinit();
    while (rows.next()) |row| try out.append(arena, .{
        .path = try arena.dupe(u8, row.text(0)),
        .name = try arena.dupe(u8, row.text(1)),
        .mime = try arena.dupe(u8, row.text(2)),
    });
    if (rows.err) |err| return err;
    return out.items;
}

/// Most of what the companion's own rows hold is without a time; the message
/// before them has one. `files` are in walk order, so each lookup goes on where
/// the last one ended.
fn fillTimes(conn: zqlite.Conn, files: []File, places: []const Place) !void {
    var row_id: i64 = 0;
    var found_at: i64 = std.math.maxInt(i64);
    var time_ms: ?i64 = null;
    for (files, places) |*file, place| {
        if (file.shared_at_ms != null) continue;
        if (place.row_id != row_id or place.sort_index <= found_at) {
            var row = try conn.row(
                "select sort_index," ++ TIME ++ " from messages where thread_id=?1 and sort_index<?2 and " ++ SPOKEN ++ " and " ++ TIME ++ " is not null order by sort_index desc limit 1",
                .{ place.row_id, place.sort_index },
            );
            defer if (row) |*found| found.deinit();
            row_id = place.row_id;
            found_at = if (row) |found| found.int(0) else -1;
            time_ms = if (row) |found| found.int(1) else null;
        }
        file.shared_at_ms = time_ms;
    }
}

// ---- the walk -------------------------------------------------------------------

/// Where a listed file was shared.
const Place = struct { row_id: i64, sort_index: i64, ordinal: usize };

/// What a message shares, before anything is looked at on disk.
const Share = struct {
    kind: Kind,
    name: []const u8,
    mime: []const u8,
    /// Absolute for a path or a local image, else empty.
    path: []const u8 = "",
    /// In `attachment_store`, else empty.
    stored_id: []const u8 = "",
    image_index: ?usize = null,
};

const Walk = struct {
    arena: Allocator,
    io: std.Io,
    request: Request,
    chat: Chat,
    access: Access,
    top: i64,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    files: std.ArrayList(File) = .empty,
    /// One per file.
    places: std.ArrayList(Place) = .empty,
    /// There is at least one file past this page.
    more: bool = false,

    /// Adds what one message shares, last first. True once the page is full and
    /// another file is waiting.
    fn addMessage(self: *Walk, scratch: Allocator, conversation: Conversation, message: Message) !bool {
        const shared_by: SharedBy = if (message.from_companion)
            .companion
        else if (message.sender) |sender|
            (if (!sender.isRoutine() and std.mem.eql(u8, sender.companion_id, self.chat.companion_id)) .companion else .other)
        else
            .user;
        if (self.request.shared_by) |wanted| if (wanted != shared_by) return false;
        const shares = try sharesIn(scratch, message);
        var ordinal = shares.len;
        while (ordinal > 0) {
            ordinal -= 1;
            const share = shares[ordinal];
            const key = try self.access.keyAlloc(scratch, share);
            const slot = try self.seen.getOrPut(self.arena, key);
            if (slot.found_existing) continue;
            slot.key_ptr.* = try self.arena.dupe(u8, key);
            if (self.request.cursor) |cursor| if (cursor.passed(conversation.id, message.sort_index, ordinal)) continue;
            const found = (try self.access.look(scratch, share)) orelse continue;
            if (self.files.items.len == self.request.limit) {
                self.more = true;
                return true;
            }
            try self.files.append(self.arena, .{
                .key = slot.key_ptr.*,
                .kind = share.kind,
                .name = try self.arena.dupe(u8, share.name),
                .path = if (share.kind == .path) slot.key_ptr.* else try self.arena.dupe(u8, share.path),
                .mime = try self.arena.dupe(u8, share.mime),
                .size = found.size,
                .shared_by = shared_by,
                .sender_name = if (shared_by == .other) try self.arena.dupe(u8, message.sender.?.name) else "",
                .shared_at_ms = message.time_ms,
                .earlier = !std.mem.eql(u8, conversation.id, self.chat.current),
                .local_thread_id = conversation.id,
                .message_id = try self.arena.dupe(u8, message.message_id),
                .image_index = share.image_index,
                .attachment_id = if (share.kind == .attachment) try self.arena.dupe(u8, share.stored_id) else "",
                .state = found.state,
            });
            try self.places.append(self.arena, .{ .row_id = conversation.row_id, .sort_index = message.sort_index, .ordinal = ordinal });
        }
        return false;
    }

    fn cursorAlloc(self: *const Walk) ![]const u8 {
        const place = self.places.getLast();
        return std.json.Stringify.valueAlloc(self.arena, Cursor{
            .first = self.chat.first,
            .top = self.top,
            .thread = self.files.getLast().local_thread_id,
            .sort = place.sort_index,
            .ordinal = place.ordinal,
        }, .{});
    }
};

/// Images, then files, then what the text cites: a reply that still grows adds
/// at the end, so the places before it keep their number.
fn sharesIn(arena: Allocator, message: Message) ![]const Share {
    var out: std.ArrayList(Share) = .empty;
    // The same count as `attachment_store.resolveForMessage`.
    var index: usize = 0;
    if (message.image_path.len > 0) {
        try addImage(arena, &out, index, message.image_path, message.image_mime);
        index += 1;
    }
    if (message.extra_images_json.len > 0) {
        const extras: []const attachment_store.ExtraImage = std.json.parseFromSliceLeaky([]const attachment_store.ExtraImage, arena, message.extra_images_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => &.{},
        };
        for (extras) |extra| {
            try addImage(arena, &out, index, extra.path, extra.mime);
            index += 1;
        }
    }
    for (message.attached) |file| {
        const id = attachment_protocol.referenceAttachmentId(file.path) orelse continue;
        try out.append(arena, .{ .kind = .attachment, .name = file.name, .mime = file.mime, .stored_id = id });
    }
    for (try citedPaths(arena, message.body)) |path|
        try out.append(arena, .{ .kind = .path, .name = std.fs.path.basename(path), .mime = mimeForPath(path), .path = path });
    return out.items;
}

/// Leaves out what `chat.attachment.read` would not serve.
fn addImage(arena: Allocator, out: *std.ArrayList(Share), index: usize, reference: []const u8, mime: []const u8) !void {
    if (mime.len > 0 and !std.mem.startsWith(u8, mime, "image/")) return;
    if (std.mem.startsWith(u8, reference, attachment_store.REFERENCE_PREFIX)) {
        const extension = if (attachment_protocol.supportedImageMime(mime)) |known| attachment_protocol.imageExtension(known) else "png";
        try out.append(arena, .{
            .kind = .image,
            .name = if (index == 0) try std.fmt.allocPrint(arena, "image.{s}", .{extension}) else try std.fmt.allocPrint(arena, "image-{d}.{s}", .{ index + 1, extension }),
            .mime = mime,
            .stored_id = reference[attachment_store.REFERENCE_PREFIX.len..],
            .image_index = index,
        });
    } else if (try normalPath(arena, reference)) |path| {
        try out.append(arena, .{ .kind = .image, .name = std.fs.path.basename(path), .mime = if (mime.len > 0) mime else mimeForPath(path), .path = path, .image_index = index });
    }
}

/// Every citation starts with one of these, so most messages need no parser.
fn mayCite(body: []const u8) bool {
    if (std.mem.indexOfAny(u8, body, "/%") == null) return false;
    return std.mem.indexOfScalar(u8, body, '`') != null or std.mem.indexOf(u8, body, "](") != null or std.mem.indexOf(u8, body, ":codex-file-citation{") != null;
}

/// The absolute paths the chat turns into openable files, in text order. A
/// message the phone can't render has none there either.
fn citedPaths(arena: Allocator, body: []const u8) ![]const []const u8 {
    if (body.len == 0) return &.{};
    const document = render_markdown.render(arena, body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    var out: std.ArrayList([]const u8) = .empty;
    try addCited(arena, document.nodes, &out);
    return out.items;
}

fn addCited(arena: Allocator, nodes: []const render_markdown.Node, out: *std.ArrayList([]const u8)) !void {
    for (nodes) |node| {
        if (node.citation) |citation| if (try normalPath(arena, citation.path)) |path| try out.append(arena, path);
        try addCited(arena, node.children, out);
    }
}

/// `path` without `.` and empty parts, or null when it isn't absolute or climbs.
fn normalPath(arena: Allocator, path: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, path, "/") or !std.unicode.utf8ValidateSlice(path)) return null;
    const relative = (try files_protocol.normalizeRelative(arena, std.mem.trimStart(u8, path, "/"))) orelse return null;
    if (relative.len == 0) return null;
    return try std.fmt.allocPrint(arena, "/{s}", .{relative});
}

/// The types the viewers tell apart; "" for any other.
fn mimeForPath(path: []const u8) []const u8 {
    if (files_protocol.mimeForPath(path)) |mime| return mime;
    for ([_][2][]const u8{ .{ ".mp4", "video/mp4" }, .{ ".m4v", "video/x-m4v" }, .{ ".mov", "video/quicktime" }, .{ ".webm", "video/webm" } }) |video|
        if (std.ascii.endsWithIgnoreCase(path, video[0])) return video[1];
    return "";
}

// ---- what may be looked at ---------------------------------------------------------

const Access = struct {
    io: std.Io,
    companion_id: []const u8,
    /// Verde's data folder, as configured and as it really is.
    pref_paths: []const []const u8,
    /// Real paths of the served folders.
    roots: []const []const u8,

    const Found = struct { state: State, size: ?u64 = null };

    fn init(io: std.Io, arena: Allocator, pref_path: []const u8, chat: Chat) !Access {
        var prefs: std.ArrayList([]const u8) = .empty;
        if (try normalPath(arena, pref_path)) |path| try prefs.append(arena, path);
        if (try realPathAlloc(io, arena, pref_path)) |path| try prefs.append(arena, path);
        var roots: std.ArrayList([]const u8) = .empty;
        for (chat.roots) |stored| if (try realPathAlloc(io, arena, stored)) |path| try roots.append(arena, path);
        return .{ .io = io, .companion_id = chat.companion_id, .pref_paths = prefs.items, .roots = roots.items };
    }

    fn realPathAlloc(io: std.Io, arena: Allocator, path: []const u8) !?[]const u8 {
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return null;
        return std.Io.Dir.realPathFileAbsoluteAlloc(io, path, arena) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    }

    /// The path, or the id Verde keeps it under. An image from a folder that is
    /// not served can only be read through its message, so it is not the same
    /// entry as a mention of its path, which can't be read at all.
    fn keyAlloc(self: *const Access, arena: Allocator, share: Share) ![]const u8 {
        if (share.stored_id.len > 0) return share.stored_id;
        if (share.kind == .path or self.rootOf(share.path) != null) return share.path;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(share.path, &digest, .{});
        return std.fmt.allocPrint(arena, "image:{s}", .{std.fmt.bytesToHex(digest[0..16].*, .lower)});
    }

    /// Null for what is not listed.
    fn look(self: *const Access, arena: Allocator, share: Share) !?Found {
        switch (share.kind) {
            .path => return self.lookAtPath(arena, share.path),
            // Read through its message, whatever folder it is in.
            .image, .attachment => {
                if (share.stored_id.len > 0 and self.pref_paths.len == 0) return .{ .state = .missing };
                const path = if (share.stored_id.len == 0) share.path else attachment_store.storePathAlloc(arena, self.pref_paths[0], share.stored_id) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return null,
                };
                const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return .{ .state = .missing };
                return if (stat.kind == .file) .{ .state = .available, .size = stat.size } else .{ .state = .missing };
            },
        }
    }

    fn lookAtPath(self: *const Access, arena: Allocator, path: []const u8) !?Found {
        if (self.isVerdes(path)) return null;
        const root = self.rootOf(path) orelse return .{ .state = .elsewhere };
        const relative = std.mem.trimStart(u8, path[root.len..], "/");
        if (relative.len == 0) return null;
        const base = directory_browser.openRoot(self.io, root) catch return null;
        defer base.close(self.io);
        const handle = workspace_files.openBeneath(arena, self.io, base, relative, false) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound, error.NotDir => .{ .state = .missing },
            else => null,
        };
        const file: std.Io.File = .{ .handle = handle, .flags = .{ .nonblocking = true } };
        defer file.close(self.io);
        const stat = file.stat(self.io) catch return null;
        if (stat.kind != .file) return null;
        // A link inside the folder may lead to a profile.
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = file.realPath(self.io, &buffer) catch return null;
        if (self.isVerdes(buffer[0..len])) return null;
        return .{ .state = .available, .size = stat.size };
    }

    /// The gateway asks the first folder that holds a path, and no other.
    fn rootOf(self: *const Access, path: []const u8) ?[]const u8 {
        for (self.roots) |root| if (std.mem.startsWith(u8, path, root) and beneath(path, root)) return root;
        return null;
    }

    /// Whether a path is Verde's own: anything in its data folder but what this
    /// companion made in its folder there. Case does not matter, because on some
    /// disks it does not.
    fn isVerdes(self: *const Access, path: []const u8) bool {
        for (self.pref_paths) |pref| {
            if (!std.ascii.startsWithIgnoreCase(path, pref) or !beneath(path, pref)) continue;
            var parts = std.mem.tokenizeScalar(u8, path[pref.len..], '/');
            if (!std.ascii.eqlIgnoreCase(parts.next() orelse "", companions.DIR_NAME)) return true;
            if (!std.ascii.eqlIgnoreCase(parts.next() orelse "", self.companion_id)) return true;
            if (isProfile(parts.next() orelse return true)) return true;
            while (parts.next()) |part| if (part[0] == '.') return true;
        }
        return false;
    }

    /// The `beneath` half of "`path` is `root` or in it"; the caller compares
    /// the text itself.
    fn beneath(path: []const u8, root: []const u8) bool {
        return path.len == root.len or root[root.len - 1] == '/' or path[root.len] == '/';
    }
};

/// What Verde keeps at the top of a companion's folder: its memory files
/// (companion_memory.zig), logs (companion_log.zig) and skills
/// (companion_skills.zig). A full memory log moves to `memory-log.<month>.jsonl`.
/// `.agents` and the providers' own folders start with a dot.
fn isProfile(name: []const u8) bool {
    if (name[0] == '.' or std.ascii.startsWithIgnoreCase(name, "memory-log.")) return true;
    for ([_][]const u8{ "SOUL.md", "USER.md", "MEMORY.md", "topics", "journal", "activity", "skills" }) |own|
        if (std.ascii.eqlIgnoreCase(name, own)) return true;
    return false;
}

// ---- tests ------------------------------------------------------------------------

const testing = std.testing;
const CLIP = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const PICTURE = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const LETTER = "cccccccccccccccccccccccccccccccc";
const RUNTIME = "dddddddddddddddddddddddddddddddd";
const OTHER_RUNTIME = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee";

/// Two companions, Juniper with a chat, and a project folder "project" that is
/// a workspace, all below one temporary folder. Verde's data folder is "pref".
const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    store: Store,
    base: []const u8,
    pref: []const u8,
    juniper: companions.Companion,
    otto: companions.Companion,
    clock: i64 = 1_000,

    const Store = @import("store.zig").Store;
    const io = testing.io;

    fn init(self: *Fixture) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        const a = self.arena_state.allocator();
        self.clock = 1_000;
        self.base = try self.tmp.dir.realPathFileAlloc(io, ".", a);
        for ([_][]const u8{ "pref/attachment-store", "project/src", "outside" }) |dir| try self.tmp.dir.createDirPath(io, dir);
        self.pref = try std.fs.path.join(a, &.{ self.base, "pref" });
        self.store = try Store.init(testing.allocator, try std.fs.path.join(a, &.{ self.base, "state.sqlite" }));
        errdefer self.store.deinit();
        self.juniper = (try companions.create(&self.store, io, a, self.pref, .{ .name = "Juniper", .provider = "codex", .model = "gpt-5" }, 1)).companion;
        self.otto = (try companions.create(&self.store, io, a, self.pref, .{ .name = "Otto", .provider = "codex", .model = "gpt-5" }, 2)).companion;
        _ = try self.store.upsertWorkspace(.{
            .mutation = .{ .request_key = "project", .client_id = "test" },
            .workspace = .{ .workspace_id = "ws", .label = "Project", .path = try self.at("project") },
        });
    }

    fn deinit(self: *Fixture) void {
        self.store.deinit();
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn arena(self: *Fixture) Allocator {
        return self.arena_state.allocator();
    }

    fn at(self: *Fixture, sub_path: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena(), &.{ self.base, sub_path });
    }

    /// Writes a file and returns its absolute path.
    fn file(self: *Fixture, sub_path: []const u8) ![]const u8 {
        try self.tmp.dir.createDirPath(io, std.fs.path.dirname(sub_path).?);
        try self.tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = "12345" });
        return self.at(sub_path);
    }

    /// `sub_path` in the folder of `companion`, from the temporary folder.
    fn own(self: *Fixture, companion: companions.Companion, sub_path: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena(), "pref/companions/{s}/{s}", .{ companion.id, sub_path });
    }

    const Row = struct {
        role: i64 = 1,
        author: []const u8 = "x",
        body: []const u8 = "",
        time_ms: ?i64 = null,
        image: ?[]const u8 = null,
        image_mime: ?[]const u8 = null,
        extra: ?[]const u8 = null,
    };

    /// Appends a message to a chat and returns its id.
    fn say(self: *Fixture, thread_id: []const u8, row: Row) ![]const u8 {
        const conn = self.store.conn;
        self.clock += 1;
        const id = try std.fmt.allocPrint(self.arena(), "m{d}", .{self.clock});
        try conn.exec(
            "insert into messages(thread_id,sort_index,role,author,body,message_id,created_at_ms,image_path,image_mime,extra_images_json) " ++
                "select id,message_extent,?2,?3,?4,?5,?6,?7,?8,?9 from threads where local_thread_id=?1",
            .{ thread_id, row.role, row.author, row.body, id, row.time_ms, row.image, row.image_mime, row.extra },
        );
        try testing.expectEqual(@as(usize, 1), conn.changes());
        return id;
    }

    /// The companion mentions each path in backticks.
    fn share(self: *Fixture, thread_id: []const u8, paths: []const []const u8) ![]const u8 {
        var body: std.ArrayList(u8) = .empty;
        for (paths) |path| try body.print(self.arena(), "See `{s}`.\n", .{path});
        return self.say(thread_id, .{ .body = body.items });
    }

    fn attach(self: *Fixture, message_id: []const u8, thread_id: []const u8, idx: i64, id: []const u8, name: []const u8, mime: []const u8) !void {
        try self.store.conn.exec(
            "insert into message_files(message_id,idx,workspace_id,thread_id,path,name,mime,byte_size) values(?1,?2,?3,?4,'verde-attachment:'||?5,?6,?7,9)",
            .{ message_id, idx, companions.HOME_WORKSPACE_ID, thread_id, id, name, mime },
        );
    }

    fn restart(self: *Fixture, companion: *companions.Companion) !void {
        self.clock += 1;
        companion.* = (try companions.newConversation(&self.store, io, self.arena(), self.pref, companion.id, self.clock)).companion;
    }

    const View = struct {
        inner: *Store,

        pub fn store(self: *View) *Store {
            return self.inner;
        }
        pub fn deinit(_: *View) void {}
    };

    pub fn acquireReadView(self: *Fixture) View {
        return .{ .inner = &self.store };
    }

    fn page(self: *Fixture, params: anytype) !Listing {
        const a = self.arena();
        const text = try std.json.Stringify.valueAlloc(a, params, .{ .emit_null_optional_fields = false });
        return list(self, io, a, .{ .pref_path = self.pref, .runtime_id = RUNTIME }, try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}));
    }

    /// Everything, `limit` files at a time. No key comes twice.
    fn all(self: *Fixture, companion: companions.Companion, shared_by: ?[]const u8, limit: usize) ![]const File {
        const a = self.arena();
        var out: std.ArrayList(File) = .empty;
        var cursor: ?[]const u8 = null;
        while (true) {
            const next = try self.page(.{ .id = companion.id, .shared_by = shared_by, .limit = limit, .cursor = cursor });
            for (next.files) |entry| {
                for (out.items) |earlier| try testing.expect(!std.mem.eql(u8, earlier.key, entry.key));
                try out.append(a, entry);
            }
            cursor = next.next_cursor orelse return out.items;
            try testing.expectEqual(limit, next.files.len);
        }
    }

    fn expectNames(names: []const []const u8, files: []const File) !void {
        errdefer for (files) |entry| std.debug.print("listed: {s}\n", .{entry.key});
        try testing.expectEqual(names.len, files.len);
        for (names, files) |name, entry| try testing.expectEqualStrings(name, entry.name);
    }
};

test "companion files: a message shares what the phone opens, and nothing else" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const Case = struct { body: []const u8, paths: []const []const u8 = &.{} };
    for ([_]Case{
        // From client_core rendering_tests.zig and shared/file_citation.zig.
        .{ .body = "Open `/home/u/mockups/ui-mockup.html` now", .paths = &.{"/home/u/mockups/ui-mockup.html"} },
        .{ .body = "`/src/main.zig:10-20` and `/usr/bin/env:3`", .paths = &.{ "/src/main.zig", "/usr/bin/env" } },
        .{ .body = "`./src/main.zig:42` `api/routes.ts` `ls -la` `/usr/bin/env` `/bin/cat /tmp/a.txt` `~/x.txt` `/a%20b.txt` `//host/x.txt` `/api/file.json`" },
        .{ .body = "[a](/w/a.md) [b](file:///w/b%20c.md#L3) [c](</w/Application Support/c.md>) ![d](/w/d.png)", .paths = &.{ "/w/a.md", "/w/b c.md", "/w/Application Support/c.md", "/w/d.png" } },
        .{ .body = "[e](%2Fw%2Fe.md) [f](/api/file?path=/w/f.md)", .paths = &.{ "/w/e.md", "/w/f.md" } },
        .{ .body = "[x](https://x.io/a.md) https://x.io/b.md [y](notes/y.md) [z](/login) /w/bare.md" },
        .{ .body = ":codex-file-citation{path=\"/w/a_b_c.md\" line=\"3\"} and :codex-file-citation{path=\"rel/x.md\"}", .paths = &.{"/w/a_b_c.md"} },
        .{ .body = "```sh\n`/w/no.md`\n[no](/w/no.md)\n```\n~~~\n`/w/no.md`\n~~~\n- **see `/w/yes.md`**\n\n> `/w/quoted.md`\n\n| a |\n|---|\n| `/w/cell.md` |", .paths = &.{ "/w/yes.md", "/w/quoted.md", "/w/cell.md" } },
        // One entry per file: spelled plainly, and never upwards.
        .{ .body = "`/w/./x//y.md` `/w/../etc/z.md`", .paths = &.{"/w/x/y.md"} },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.body});
        try testing.expect(mayCite(case.body) or case.paths.len == 0);
        const found = try citedPaths(a, case.body);
        try testing.expectEqual(case.paths.len, found.len);
        for (case.paths, found) |expected, path| try testing.expectEqualStrings(expected, path);
    }
    // The phone shows such a message as plain text.
    try testing.expectEqual(@as(usize, 0), (try citedPaths(a, "`/w/a.md` " ++ @as([70]u8, @splat('~')))).len);
}

test "companion files: newest first, once each, filtered, with the times around them" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const chat = f.juniper.thread_id;
    const a_md = try f.file("project/a.md");
    const b_md = try f.file("project/b.md");
    const c_mp4 = try f.file("project/c.mp4");
    const gone = try f.at("project/gone.md");
    _ = try f.say(chat, .{ .role = 0, .body = "look at `/w/typed.md`", .time_ms = 100 });
    const first = try f.share(chat, &.{ a_md, b_md });
    _ = try f.say(chat, .{ .role = 2, .author = "Shell", .body = "`/w/tool.md`", .time_ms = 150 });
    _ = try f.say(chat, .{ .role = 0, .image = "verde-attachment:" ++ PICTURE, .image_mime = "image/jpeg", .time_ms = 200 });
    const last = try f.share(chat, &.{ c_mp4, a_md, gone, a_md });

    const everything = try f.all(f.juniper, null, 100);
    try Fixture.expectNames(&.{ "a.md", "gone.md", "c.mp4", "image.jpg", "b.md" }, everything);
    try testing.expectEqualStrings(last, everything[0].message_id);
    try testing.expectEqualStrings(first, everything[4].message_id);
    try testing.expectEqualDeep(File{
        .key = a_md,
        .kind = .path,
        .name = "a.md",
        .path = a_md,
        .mime = "text/markdown",
        .size = 5,
        .shared_by = .companion,
        .shared_at_ms = 200,
        .earlier = false,
        .local_thread_id = chat,
        .message_id = last,
        .state = .available,
    }, everything[0]);
    try testing.expect(everything[1].state == .missing and everything[1].size == null);
    try testing.expectEqualStrings("video/mp4", everything[2].mime);
    // Not the tool's time: only what was said has one here.
    try testing.expectEqual(@as(?i64, 100), everything[4].shared_at_ms);
    for (1..5) |limit| try testing.expectEqualDeep(everything, try f.all(f.juniper, null, limit));

    try Fixture.expectNames(&.{ "a.md", "gone.md", "c.mp4", "b.md" }, try f.all(f.juniper, "companion", 2));
    try Fixture.expectNames(&.{"image.jpg"}, try f.all(f.juniper, "user", 2));
    // Nothing has a time before the very first message.
    _ = try f.share(f.otto.thread_id, &.{a_md});
    const untimed = try f.all(f.otto, null, 2);
    try testing.expect(untimed.len == 1 and untimed[0].shared_at_ms == null);
}

test "companion files: pages hold still while messages come and go" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const chat = f.juniper.thread_id;
    var paths: [6][]const u8 = undefined;
    for (&paths, 0..) |*path, i| {
        path.* = try f.file(try std.fmt.allocPrint(f.arena(), "project/{d}.md", .{i}));
        _ = try f.share(chat, &.{path.*});
    }
    const params = .{ .id = f.juniper.id, .limit = 2 };
    const one = try f.page(params);
    try Fixture.expectNames(&.{ "5.md", "4.md" }, one.files);
    const next = .{ .id = f.juniper.id, .limit = 2, .cursor = one.next_cursor.? };

    // Newer messages, also with a file from further down, change nothing.
    _ = try f.share(chat, &.{ try f.file("project/new.md"), paths[2] });
    try Fixture.expectNames(&.{ "3.md", "2.md" }, (try f.page(next)).files);
    try Fixture.expectNames(&.{ "2.md", "new.md" }, (try f.page(params)).files);

    // The cursor's own message goes, with everything after it.
    try f.store.conn.execNoArgs("delete from messages where sort_index>=4");
    const two = try f.page(next);
    try Fixture.expectNames(&.{ "3.md", "2.md" }, two.files);
    const three = try f.page(.{ .id = f.juniper.id, .limit = 2, .cursor = two.next_cursor.? });
    try Fixture.expectNames(&.{ "1.md", "0.md" }, three.files);
    try testing.expect(three.next_cursor == null);

    // A new conversation in between: the walk goes on in the old one.
    try f.restart(&f.juniper);
    _ = try f.share(f.juniper.thread_id, &.{paths[0]});
    const after = try f.page(.{ .id = f.juniper.id, .limit = 2, .cursor = two.next_cursor.? });
    try Fixture.expectNames(&.{ "1.md", "0.md" }, after.files);
    try testing.expect(after.files[0].earlier);
    // Every message goes.
    try f.store.conn.execNoArgs("delete from messages");
    const empty = try f.page(.{ .id = f.juniper.id, .cursor = two.next_cursor.? });
    try testing.expect(empty.files.len == 0 and empty.next_cursor == null);
}

test "companion files: earlier conversations, also after a rename, but nobody else's" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const names = [_][]const u8{ "one.md", "two.md", "three.md", "both.md", "otto.md" };
    var paths: [names.len][]const u8 = undefined;
    for (names, &paths) |name, *path| path.* = try f.file(try std.fmt.allocPrint(f.arena(), "project/{s}", .{name}));
    const oldest = f.juniper.thread_id;
    _ = try f.share(oldest, &.{ paths[3], paths[0] });
    try f.restart(&f.juniper);
    const middle = f.juniper.thread_id;
    _ = try f.share(middle, &.{paths[1]});
    _ = try companions.update(f.store.conn, f.arena(), .{ .id = f.juniper.id, .name = "June" }, 5);
    try f.restart(&f.juniper);
    _ = try f.share(f.juniper.thread_id, &.{ paths[2], paths[3] });
    _ = try f.share(f.otto.thread_id, &.{paths[4]});
    // Another chat in the Companions workspace, and one elsewhere with the same id.
    try f.store.conn.exec("insert into threads(workspace_id,sort_index,title,local_thread_id,provider,harness) select id,50,'t','stray',0,0 from workspaces where workspace_id=?", .{companions.HOME_WORKSPACE_ID});
    _ = try f.share("stray", &.{paths[4]});

    for (1..5) |limit| {
        const files = try f.all(f.juniper, null, limit);
        try Fixture.expectNames(&.{ "both.md", "three.md", "two.md", "one.md" }, files);
        for (files, [_]bool{ false, false, true, true }) |entry, earlier| try testing.expectEqual(earlier, entry.earlier);
        try testing.expectEqualStrings(middle, files[2].local_thread_id);
        try testing.expectEqualStrings(oldest, files[3].local_thread_id);
    }
    try Fixture.expectNames(&.{"otto.md"}, try f.all(f.otto, null, 2));

    // A deleted conversation takes its files along, also with the cursor in it.
    const page = try f.page(.{ .id = f.juniper.id, .limit = 3 });
    try f.store.conn.exec("delete from threads where local_thread_id=?", .{middle});
    try Fixture.expectNames(&.{"one.md"}, (try f.page(.{ .id = f.juniper.id, .limit = 3, .cursor = page.next_cursor.? })).files);
    try Fixture.expectNames(&.{ "both.md", "three.md", "one.md" }, try f.all(f.juniper, null, 1));
}

test "companion files: only served folders are looked at" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const conn = f.store.conn;
    try f.tmp.dir.createDirPath(Fixture.io, "bound/dir.d");
    try f.tmp.dir.createDirPath(Fixture.io, "outside.d");
    try f.tmp.dir.createDirPath(Fixture.io, "project-link-target");
    const outside = try f.file("outside/secret.txt");
    // One checkout of this daemon, one of another machine.
    for ([_][3][]const u8{ .{ "r1", RUNTIME, "bound" }, .{ "r2", OTHER_RUNTIME, "outside" } }, 1..) |repo, i| {
        try conn.exec("insert into workspace_repositories(workspace_id,repository_id,sort_index,label) select id,?1,?2,?1 from workspaces where workspace_id='ws'", .{ repo[0], @as(i64, @intCast(i)) });
        try conn.exec("insert into workspace_repository_bindings(repository_row_id,runtime_id,root_path,availability) select id,?2,?3,'available' from workspace_repositories where repository_id=?1", .{ repo[0], repo[1], try f.at(repo[2]) });
    }
    try f.tmp.dir.symLink(Fixture.io, "../outside/secret.txt", "project/leak.txt", .{});
    try f.tmp.dir.symLink(Fixture.io, "../outside", "project/leak", .{ .is_directory = true });
    try f.tmp.dir.symLink(Fixture.io, "real.txt", "project/inner.txt", .{});
    _ = try f.file("project/real.txt");
    const bound = try f.file("bound/x.md");
    _ = try f.share(f.juniper.thread_id, &.{
        try f.at("bound/dir.d"),            try f.at("project/leak.txt"), try f.at("project/leak/secret.txt"),
        // Exists, a folder, and nothing: none of the three was looked at.
        outside,                            try f.at("outside.d"),        try f.at("outside/none.md"),
        try f.at("project/real.txt/x.txt"), bound,                        "/etc/hostname.conf",
    });
    const files = try f.all(f.juniper, null, 3);
    try Fixture.expectNames(&.{ "hostname.conf", "x.md", "x.txt", "none.md", "outside.d", "secret.txt" }, files);
    for (files, [_]State{ .elsewhere, .available, .missing, .elsewhere, .elsewhere, .elsewhere }) |entry, state| {
        try testing.expectEqual(state, entry.state);
        try testing.expect((entry.size != null) == (state == .available));
    }
    if (@import("builtin").os.tag == .linux) {
        _ = try f.share(f.otto.thread_id, &.{try f.at("project/inner.txt")});
        try testing.expectEqual(State.available, (try f.all(f.otto, null, 3))[0].state);
    }
    // A folder no longer registered is like any other.
    try conn.exec("update workspaces set path=? where workspace_id='ws'", .{try f.at("project-link-target")});
    try conn.execNoArgs("update workspace_repository_bindings set availability='missing'");
    for (try f.all(f.juniper, null, 100)) |entry| try testing.expectEqual(State.elsewhere, entry.state);
}

test "companion files: a companion's work is listed, its profile and Verde's data never" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena();
    // The whole temporary folder is a workspace too, with Verde's data in it.
    _ = try f.store.upsertWorkspace(.{
        .mutation = .{ .request_key = "home", .client_id = "test" },
        .workspace = .{ .workspace_id = "home", .label = "Home", .path = f.base },
    });
    var hidden: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{
        "SOUL.md",      "USER.md",               "MEMORY.md",              "memory-log.jsonl",        "memory-log.2026-01.jsonl", "topics/house.md",
        "journal/a.md", "activity/2026-01.json", "skills/deploy/SKILL.md", ".agents/skills/x/run.sh", ".mcp.json",                "stories/.drafts/x.md",
        "soul.MD",      "Topics/new.md",
    }) |name| try hidden.append(a, try f.file(try f.own(f.juniper, name)));
    try hidden.append(a, try f.file(try f.own(f.otto, "stories/his.mp4")));
    for ([_][]const u8{ "pref/notes.md", "pref/attachment-store/a.png", "pref/companions/loose.md", "PREF/upper.md" }) |name| try hidden.append(a, try f.file(name));
    // Not there, but a "missing" would already tell.
    for ([_][]const u8{ "pref/none.md", "pref/companions/cmp_ghost/x.md" }) |name| try hidden.append(a, try f.at(name));
    // Links from the work folder and from the project to what is hidden.
    const story = try f.file(try f.own(f.juniper, "stories/x.mp4"));
    try f.tmp.dir.symLink(Fixture.io, "../SOUL.md", try f.own(f.juniper, "stories/me.md"), .{});
    try hidden.append(a, try f.at(try f.own(f.juniper, "stories/me.md")));
    try f.tmp.dir.symLink(Fixture.io, "../pref", "project/data", .{ .is_directory = true });
    try hidden.append(a, try std.fmt.allocPrint(a, "{s}/project/data/companions/{s}/USER.md", .{ f.base, f.juniper.id }));
    try hidden.append(a, try std.fmt.allocPrint(a, "{s}/project/data/companions/{s}/stories/his.mp4", .{ f.base, f.otto.id }));
    _ = try f.share(f.juniper.thread_id, hidden.items);
    _ = try f.share(f.juniper.thread_id, &.{story});
    const files = try f.all(f.juniper, null, 100);
    try Fixture.expectNames(&.{"x.mp4"}, files);
    try testing.expectEqual(State.available, files[0].state);
    // Hers is as closed to him.
    _ = try f.share(f.otto.thread_id, &.{story});
    try testing.expectEqual(@as(usize, 0), (try f.all(f.otto, null, 100)).len);
}

test "companion files: attachments, by whoever sent them" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const chat = f.juniper.thread_id;
    _ = try f.file("pref/attachment-store/" ++ CLIP);
    _ = try f.file("pref/attachment-store/" ++ PICTURE);
    const local = try f.file("outside/shot.png");
    const extra = try std.fmt.allocPrint(f.arena(), "[{{\"path\":\"verde-attachment:gone\",\"mime\":\"image/png\"}},{{\"path\":\"/etc/passwd\",\"mime\":\"text/plain\"}},{{\"path\":\"{s}\",\"mime\":\"\"}}]", .{local});
    const pictures = try f.say(chat, .{ .role = 0, .image = "verde-attachment:" ++ PICTURE, .image_mime = "image/webp", .extra = extra, .time_ms = 7 });
    const files = try f.say(chat, .{ .role = 0 });
    try f.attach(files, chat, 0, CLIP, "clip.mp4", "video/mp4");
    try f.attach(files, chat, 1, LETTER, "letter.pdf", "application/pdf");
    // The same message id in another chat carries nothing here.
    try f.attach("m-other", f.otto.thread_id, 0, CLIP, "his.mp4", "video/mp4");

    const mine = try f.all(f.juniper, "user", 2);
    try Fixture.expectNames(&.{ "letter.pdf", "clip.mp4", "shot.png", "image-2.png", "image.webp" }, mine);
    for (mine, [_]State{ .missing, .available, .available, .missing, .available }, [_][]const u8{ "", "", local, "", "" }) |entry, state, path| {
        try testing.expectEqual(state, entry.state);
        try testing.expectEqualStrings(path, entry.path);
        try testing.expect(std.mem.indexOf(u8, entry.key, f.base) == null);
    }
    try testing.expectEqualStrings(CLIP, mine[1].attachment_id);
    try testing.expect(mine[1].kind == .attachment and mine[1].image_index == null);
    // The numbers `chat.attachment.read` counts with.
    for (mine[2..], [_]usize{ 3, 1, 0 }) |entry, index| {
        try testing.expectEqual(@as(?usize, index), entry.image_index);
        try testing.expectEqualStrings(pictures, entry.message_id);
        const served = try attachment_store.resolveForMessage(f.store.conn, f.arena(), f.pref, entry.workspace_id, entry.local_thread_id, entry.message_id, index);
        try testing.expect(served != null);
    }

    // Sent into a running turn, by a routine, by Otto, and by Juniper to herself.
    const Sent = struct { role: i64, author: []const u8, sender: ?message_senders.Sender, id: []const u8 };
    for ([_]Sent{
        .{ .role = 2, .author = "Steering current turn", .sender = null, .id = "s1" },
        .{ .role = 0, .author = "x", .sender = .{ .kind = "routine", .companion_id = "", .name = "Morning", .schedule_id = "sch" }, .id = "s2" },
        .{ .role = 0, .author = "x", .sender = .{ .companion_id = f.otto.id, .name = "Otto" }, .id = "s3" },
        .{ .role = 2, .author = "Steering current turn", .sender = .{ .companion_id = f.juniper.id, .name = "Juniper" }, .id = "s4" },
        .{ .role = 2, .author = "Notice", .sender = null, .id = "s5" },
    }) |sent| {
        const id = try f.say(chat, .{ .role = sent.role, .author = sent.author, .image = try std.fmt.allocPrint(f.arena(), "verde-attachment:{s}", .{sent.id}) });
        if (sent.sender) |sender| try message_senders.record(f.store.conn, id, companions.HOME_WORKSPACE_ID, chat, sender, 1);
    }
    try testing.expectEqualStrings("s1", (try f.all(f.juniper, "user", 2))[0].key);
    const hers = try f.all(f.juniper, "companion", 2);
    try testing.expect(hers.len == 1 and std.mem.eql(u8, hers[0].key, "s4"));
    const everything = try f.all(f.juniper, null, 3);
    try testing.expectEqual(@as(usize, 9), everything.len);
    for (everything[0..4], [_]SharedBy{ .companion, .other, .other, .user }, [_][]const u8{ "", "Otto", "", "" }) |entry, by, name| {
        try testing.expectEqual(by, entry.shared_by);
        try testing.expectEqualStrings(name, entry.sender_name);
    }
}

test "companion files: bad requests and unknown companions" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const id = f.juniper.id;
    try testing.expectError(error.NotFound, f.page(.{ .id = "cmp_ghost" }));
    try testing.expectError(error.InvalidParams, f.page(.{}));
    try testing.expectError(error.InvalidParams, f.page(.{ .id = id, .shared_by = "other" }));
    for ([_]i64{ 0, -1, 101 }) |limit| try testing.expectError(error.InvalidParams, f.page(.{ .id = id, .limit = limit }));
    try testing.expectError(error.InvalidParams, f.page(.{ .id = id, .limit = "9" }));
    for ([_][]const u8{ "", "x", "{}", "{\"first\":\"a\",\"top\":1,\"thread\":\"a\",\"sort\":1,\"ordinal\":-1}" }) |cursor|
        try testing.expectError(error.InvalidParams, f.page(.{ .id = id, .cursor = cursor }));
    const nothing = try f.page(.{ .id = id, .limit = 100 });
    try testing.expect(nothing.files.len == 0 and nothing.next_cursor == null);
}
