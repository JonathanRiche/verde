//! Workspace file browsing: a lazy directory tree, file preview and plain
//! text saves confined to a workspace's folders. Client-agnostic (desktop,
//! web, mobile).
//!
//! Roots are the workspace home plus the enabled extra folders from its
//! `verde.toml` (`[folders.*]`), resolved on the daemon that owns the
//! workspace. Clients address entries as `(root, path)`: an opaque root id
//! and a `/`-separated path relative to that root ("" is the root itself).
//! Every request is re-confined beneath the root without following symlinks
//! out of it, so a client path can never widen access. `Root.path` is the
//! daemon host's absolute folder, informational only (agent prompts, local
//! "open externally"); requests never accept absolute paths.
//!
//! Methods:
//! - `workspace.files.list` ListRequest -> ListResult (paired scope
//!   `repository:read`; read-only, never drained)
//! - `workspace.files.read` ReadRequest -> ReadResult (same)
//! - `workspace.files.write` WriteRequest -> WriteResult (paired scopes
//!   `repository:read` + `chat:write`, like a git commit; refused while the
//!   daemon drains). Advertised as `WRITE_CAPABILITY`.
//!
//! `list` without `root` returns only `roots`. With `root` it also returns
//! the children of `path`: directories first, then files, each group
//! name-sorted case-insensitively, at most `limit` entries (`truncated` set
//! when more exist). `.git` is never listed; gitignored entries carry
//! `ignored = true` so clients can dim them. Symlinks are listed only when
//! they resolve beneath the same root.
//!
//! `read` classifies by extension and content (`kindForPath` + NUL/UTF-8
//! sniff). Text and markdown return UTF-8 `content` up to `max_bytes`, cut
//! on a codepoint boundary with `truncated` set. Images return base64
//! `content` when the file is at most `max_image_bytes`, else `too_large`.
//! Binary, PDF, Office, SVG and archive files return no content; clients
//! offer to open them externally. Clients with a 1 MiB transport cap (paired
//! web/mobile) should pass `max_bytes` and `max_image_bytes` that leave room
//! for JSON escaping and base64 (4/3) overhead. A complete (not truncated)
//! text or markdown read also carries `sha256`, the lowercase hex SHA-256 of
//! the whole file: the base version a later `write` must send back.
//!
//! `write` replaces the content of an existing text or markdown file, nothing
//! else: it never creates, deletes or renames files, and refuses symlinks,
//! images, binary and external kinds. The file on disk must still hash to
//! `base_sha256`, else `conflict` and nothing is written. New content must be
//! UTF-8 without NUL bytes and at most `MAX_WRITE_BYTES` (the file on disk
//! too: a truncated read has no `sha256` to send). The daemon writes a temp
//! file beside the target with the target's permission bits, syncs it, then
//! renames it over the target, so readers see the old or the new file, never
//! a half-written one (a hard link to the old file keeps the old content).
//!
//! Error codes (stable): `invalid_params` (missing/absolute/`..` path, or
//! write content that is not UTF-8 text), `resource_not_found` (unknown
//! workspace), `store_unavailable`, `root_not_found`, `not_found`,
//! `not_directory`, `not_file` (also a symlinked file on write),
//! `path_outside_roots` (symlink escape or unreadable); write only:
//! `conflict` (changed since the read), `too_large`, `not_text` (binary,
//! image or external file), `invalid_state` (daemon draining).

const std = @import("std");

pub const METHOD_LIST: []const u8 = "workspace.files.list";
pub const METHOD_READ: []const u8 = "workspace.files.read";
pub const METHOD_WRITE: []const u8 = "workspace.files.write";
/// Runtime capability: the daemon serves `METHOD_WRITE`.
pub const WRITE_CAPABILITY: []const u8 = "workspace.files.write.v1";

pub const ERR_ROOT_NOT_FOUND: []const u8 = "root_not_found";
pub const ERR_PATH_OUTSIDE_ROOTS: []const u8 = "path_outside_roots";
pub const ERR_NOT_FOUND: []const u8 = "not_found";
pub const ERR_NOT_DIRECTORY: []const u8 = "not_directory";
pub const ERR_NOT_FILE: []const u8 = "not_file";
pub const ERR_CONFLICT: []const u8 = "conflict";
pub const ERR_TOO_LARGE: []const u8 = "too_large";
pub const ERR_NOT_TEXT: []const u8 = "not_text";

/// Root id of the workspace home; extra folders use their verde.toml name.
pub const HOME_ROOT_ID: []const u8 = "home";

/// Default and maximum children returned for one directory.
pub const DEFAULT_LIST_ENTRIES: u32 = 2000;
pub const MAX_LIST_ENTRIES: u32 = 5000;
/// Default and maximum text bytes in one `read` response.
pub const DEFAULT_TEXT_BYTES: u64 = 2 * 1024 * 1024;
pub const MAX_TEXT_BYTES: u64 = 4 * 1024 * 1024;
/// Default and maximum raw image bytes returned (base64 grows them by 4/3).
pub const DEFAULT_IMAGE_BYTES: u64 = 4 * 1024 * 1024;
pub const MAX_IMAGE_BYTES: u64 = 6 * 1024 * 1024;
/// Largest file `write` replaces, before and after: matches `DEFAULT_TEXT_BYTES`
/// (2 MiB) so full-source edits of files above the 512 KiB preview cap stay
/// safely inside the 8 MiB RPC transport ceiling even after JSON escaping.
pub const MAX_WRITE_BYTES: u64 = 2 * 1024 * 1024;
/// Leading bytes inspected for NUL when sniffing binary content.
pub const SNIFF_BYTES: usize = 8192;

pub const EntryKind = enum { directory, file };

pub const Root = struct {
    /// Opaque, stable for the workspace configuration: `HOME_ROOT_ID` or the
    /// verde.toml folder name.
    id: []const u8,
    /// Display name: folder name from verde.toml, or the home's basename.
    name: []const u8,
    /// Absolute path on the daemon host (informational).
    path: []const u8,
};

pub const Entry = struct {
    name: []const u8,
    /// Root-relative path of this entry.
    path: []const u8,
    kind: EntryKind,
    /// File size in bytes; 0 for directories.
    size: u64 = 0,
    /// Matched by the repository's ignore rules (and not tracked).
    ignored: bool = false,
    symlink: bool = false,
};

pub const ListRequest = struct {
    workspace_id: []const u8,
    /// Root id; null lists only the roots.
    root: ?[]const u8 = null,
    /// Root-relative directory; "" or null is the root itself.
    path: ?[]const u8 = null,
    /// Entry cap, clamped to `MAX_LIST_ENTRIES`.
    limit: ?u32 = null,
};

pub const ListResult = struct {
    roots: []const Root = &.{},
    root: ?[]const u8 = null,
    path: ?[]const u8 = null,
    entries: []const Entry = &.{},
    truncated: bool = false,
};

pub const ContentKind = enum {
    text,
    markdown,
    image,
    /// Non-text content (NUL bytes or invalid UTF-8).
    binary,
    /// Known document/archive/media types shown externally (PDF, Office, SVG).
    external,
    /// An image above the request's `max_image_bytes`.
    too_large,
};

pub const Encoding = enum { none, utf8, base64 };

pub const ReadRequest = struct {
    workspace_id: []const u8,
    root: []const u8,
    /// Root-relative file path.
    path: []const u8,
    /// Text byte cap, clamped to `MAX_TEXT_BYTES`.
    max_bytes: ?u64 = null,
    /// Raw image byte cap, clamped to `MAX_IMAGE_BYTES`.
    max_image_bytes: ?u64 = null,
};

pub const ReadResult = struct {
    root: []const u8,
    path: []const u8,
    name: []const u8,
    size: u64,
    kind: ContentKind,
    mime: ?[]const u8 = null,
    encoding: Encoding = .none,
    content: []const u8 = "",
    truncated: bool = false,
    /// Lowercase hex SHA-256 of the whole file; only on complete text and
    /// markdown reads. The base version for `write`.
    sha256: ?[]const u8 = null,
};

pub const WriteRequest = struct {
    workspace_id: []const u8,
    root: []const u8,
    /// Root-relative path of an existing text or markdown file.
    path: []const u8,
    /// Complete new UTF-8 content (no NUL), at most `MAX_WRITE_BYTES`.
    content: []const u8,
    /// `ReadResult.sha256` from the read this edit started from.
    base_sha256: []const u8,
};

pub const WriteResult = struct {
    root: []const u8,
    path: []const u8,
    size: u64,
    /// Lowercase hex SHA-256 of the new content: the next write's base.
    sha256: []const u8,
};

/// Lowercase hex SHA-256 digest length.
pub const SHA256_HEX_LEN: usize = 64;

/// Lowercase hex SHA-256 of `bytes`.
pub fn sha256Hex(bytes: []const u8) [SHA256_HEX_LEN]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// True for 64 lowercase hex characters.
pub fn validSha256Hex(text: []const u8) bool {
    if (text.len != SHA256_HEX_LEN) return false;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// True when `bytes` may be saved as text: valid UTF-8 without NUL.
pub fn writableText(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes, 0) == null and std.unicode.utf8ValidateSlice(bytes);
}

/// Normalises a client root-relative path: strips `.` components and
/// redundant slashes. Null for absolute paths, `..`, NUL or backslashes.
/// Returns "" for the root itself.
pub fn normalizeRelative(arena: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error!?[]const u8 {
    if (raw.len > std.fs.max_path_bytes) return null;
    if (raw.len > 0 and raw[0] == '/') return null;
    if (std.mem.indexOfAny(u8, raw, "\\\x00") != null) return null;
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, raw, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return null;
        if (out.items.len > 0) try out.append(arena, '/');
        try out.appendSlice(arena, part);
    }
    return out.items;
}

const image_exts = [_][]const u8{ "png", "jpg", "jpeg", "gif", "webp", "bmp" };
const markdown_exts = [_][]const u8{ "md", "markdown", "mdx" };
const external_exts = [_][]const u8{ "pdf", "pptx", "ppt", "odp", "docx", "doc", "odt", "xlsx", "xls", "ods", "rtf", "zip", "gz", "tgz", "xz", "zst", "7z", "rar", "jar", "exe", "dll", "so", "dylib", "o", "a", "wasm", "mp3", "mp4", "mov", "webm", "wav", "ogg", "flac", "ttf", "otf", "woff", "woff2", "ico", "sqlite", "db" };

/// Lower-case extension without the dot; empty for none or dotfiles.
pub fn extension(path: []const u8, buffer: *[16]u8) []const u8 {
    const name = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    if (dot == 0 or name.len - dot - 1 > buffer.len) return "";
    return std.ascii.lowerString(buffer, name[dot + 1 ..]);
}

/// Kind implied by the file name alone; `text` still needs a content sniff.
pub fn kindForPath(path: []const u8) ContentKind {
    var buffer: [16]u8 = undefined;
    const ext = extension(path, &buffer);
    for (image_exts) |candidate| if (std.mem.eql(u8, ext, candidate)) return .image;
    for (markdown_exts) |candidate| if (std.mem.eql(u8, ext, candidate)) return .markdown;
    for (external_exts) |candidate| if (std.mem.eql(u8, ext, candidate)) return .external;
    return .text;
}

pub fn mimeForPath(path: []const u8) ?[]const u8 {
    var buffer: [16]u8 = undefined;
    const ext = extension(path, &buffer);
    const table = [_]struct { []const u8, []const u8 }{
        .{ "png", "image/png" },          .{ "jpg", "image/jpeg" },      .{ "jpeg", "image/jpeg" },
        .{ "gif", "image/gif" },          .{ "webp", "image/webp" },     .{ "bmp", "image/bmp" },
        .{ "svg", "image/svg+xml" },      .{ "pdf", "application/pdf" }, .{ "md", "text/markdown" },
        .{ "markdown", "text/markdown" },
    };
    for (table) |row| if (std.mem.eql(u8, ext, row[0])) return row[1];
    return null;
}

/// True when the leading bytes look like text (no NUL).
pub fn looksTextual(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, SNIFF_BYTES)], 0) == null;
}

/// Longest prefix of `bytes` that ends on a UTF-8 codepoint boundary.
pub fn utf8Prefix(bytes: []const u8) []const u8 {
    var end = bytes.len;
    var back: usize = 0;
    while (end > 0 and back < 4) : (back += 1) {
        const byte = bytes[end - 1];
        if (byte & 0x80 == 0) return bytes;
        if (byte & 0xc0 == 0xc0) {
            const need = std.unicode.utf8ByteSequenceLength(byte) catch return bytes[0 .. end - 1];
            return if (bytes.len - (end - 1) >= need) bytes else bytes[0 .. end - 1];
        }
        end -= 1;
    }
    return bytes;
}

test "relative paths normalise and reject escapes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("", (try normalizeRelative(a, "")).?);
    try std.testing.expectEqualStrings("", (try normalizeRelative(a, "./")).?);
    try std.testing.expectEqualStrings("src/main.zig", (try normalizeRelative(a, "./src//main.zig/")).?);
    try std.testing.expect((try normalizeRelative(a, "/etc/passwd")) == null);
    try std.testing.expect((try normalizeRelative(a, "src/../../x")) == null);
    try std.testing.expect((try normalizeRelative(a, "a\\b")) == null);
    try std.testing.expect((try normalizeRelative(a, "a\x00b")) == null);
}

test "utf8 prefix never splits a codepoint" {
    try std.testing.expectEqualStrings("ab", utf8Prefix("ab"));
    try std.testing.expectEqualStrings("a", utf8Prefix("a\xc3"));
    try std.testing.expectEqualStrings("a\xc3\xa9", utf8Prefix("a\xc3\xa9"));
    try std.testing.expectEqualStrings("a", utf8Prefix("a\xe2\x82"));
    try std.testing.expect(looksTextual("hello"));
    try std.testing.expect(!looksTextual("he\x00llo"));
}

test "sha256 hex and writable text" {
    const hex = sha256Hex("hello\n");
    try std.testing.expectEqualStrings("5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03", &hex);
    try std.testing.expect(validSha256Hex(&hex));
    try std.testing.expect(!validSha256Hex("5891B5B522D5DF086D0FF0B110FBD9D21BB4FC7163AF34D08286A2E846F6BE03"));
    try std.testing.expect(!validSha256Hex("abc"));
    try std.testing.expect(writableText("caf\xc3\xa9\n"));
    try std.testing.expect(!writableText("a\x00b"));
    try std.testing.expect(!writableText("a\xc3"));
}

test "html and svg classify as writable text while keeping svg mime" {
    try std.testing.expectEqual(ContentKind.text, kindForPath("index.html"));
    try std.testing.expectEqual(ContentKind.text, kindForPath("page.htm"));
    try std.testing.expectEqual(ContentKind.text, kindForPath("logo.svg"));
    try std.testing.expectEqualStrings("image/svg+xml", mimeForPath("logo.svg").?);
    try std.testing.expectEqual(ContentKind.image, kindForPath("photo.png"));
    try std.testing.expectEqual(ContentKind.external, kindForPath("report.pdf"));
}
