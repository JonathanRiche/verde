//! Download an untrusted public link into a new, inert workspace directory.
const std = @import("std");
const builtin = @import("builtin");
const common = @import("../links_common.zig");
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const MiB = 1024 * 1024;
const dir_mode: Dir.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o755);
const file_mode: Dir.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o644);

const Entry = struct { path: []const u8, size: usize, sha256: []const u8, download_url: []const u8 };
const Manifest = struct {
    slug: []const u8,
    url: []const u8,
    title: ?[]const u8 = null,
    file_count: usize,
    total_bytes: usize,
    files: []Entry,
};
pub const Download = struct { path: []const u8, url: []const u8, file_count: usize };

pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.UnknownLink => "This Verde Link was not found.",
        error.Gone => "This Verde Link expired or was deleted.",
        error.Removed => "This Verde Link was taken down.",
        error.LinksRequestTimedOut => "The Verde Link download timed out.",
        error.InvalidLinkPath, error.InvalidManifest, error.PathAlreadyExists => "The link contains invalid paths, URLs, or file sizes.",
        error.IntegrityFailure => "A downloaded file failed size or SHA-256 verification.",
        error.InvalidLinksURL => "VERDE_LINKS_URL must use HTTPS or local HTTP.",
        error.AccessDenied, error.NoSpaceLeft => "Could not write the downloaded workspace. Check permissions and disk space.",
        else => "Could not download or save this Verde Link.",
    };
}

fn get(http: *std.http.Client, url: []const u8, buffer: []u8, deadline: i64) ![]const u8 {
    const remaining = deadline - std.Io.Clock.awake.now(http.io).toMilliseconds();
    if (remaining <= 0) return error.LinksRequestTimedOut;
    var writer = std.Io.Writer.fixed(buffer);
    const response = try common.fetch(http, .{
        .location = .{ .url = url },
        .response_writer = &writer,
        .redirect_behavior = .not_allowed,
    }, @min(remaining, 30_000));
    return switch (@backingInt(response.status)) {
        200 => writer.buffered(),
        404 => error.UnknownLink,
        410 => error.Gone,
        451 => error.Removed,
        else => error.RequestFailed,
    };
}

fn titleSlug(buf: *[96]u8, title: []const u8) []const u8 {
    var len: usize = 0;
    var dash = false;
    for (title) |c| {
        if (!std.ascii.isAlphanumeric(c)) {
            dash = len != 0;
            continue;
        }
        if (len + @as(usize, @intFromBool(dash)) >= buf.len) break;
        if (dash) {
            buf[len] = '-';
            len += 1;
            dash = false;
        }
        buf[len] = std.ascii.toLower(c);
        len += 1;
    }
    return if (len == 0) "link" else buf[0..len];
}

fn fresh(arena: Allocator, io: std.Io, parent: Dir, manifest: Manifest) ![]const u8 {
    var buf: [96]u8 = undefined;
    // A named slug already reads like `my-portfolio-k3x9q2ab`; only unnamed ones borrow the title.
    const stem = if (std.mem.indexOfScalar(u8, manifest.slug, '-') != null)
        manifest.slug
    else
        try arena.print("{s}-{s}", .{ titleSlug(&buf, manifest.title orelse ""), manifest.slug });
    var n: usize = 1;
    while (n <= 100000) : (n += 1) {
        const name = if (n == 1) stem else try arena.print("{s}-{d}", .{ stem, n });
        parent.createDir(io, name, dir_mode) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return name;
    }
    return error.DirectoryUnavailable;
}

// Hidden paths (including provider, VCS, direnv and hook configuration) are
// rejected by validatePath. Also disable visible project configuration and
// agent instructions, including in subdirectories, before publishing the tree.
fn inertName(arena: Allocator, name: []const u8) ![]const u8 {
    for ([_][]const u8{
        "verde.toml",    "verde.yaml",     "verde.yml",    "mise.toml",          "mise.local.toml", "devcontainer.json",
        "opencode.json", "opencode.jsonc", "AGENTS.md",    "AGENTS.override.md", "CLAUDE.md",       "CLAUDE.local.md",
        "GEMINI.md",     "GROK.md",        "node_modules", "setup.sh",           "HEAD",
    }) |special| if (std.ascii.eqlIgnoreCase(name, special)) return arena.print("{s}.from-link", .{name});
    return name;
}

fn writeVerified(arena: Allocator, io: std.Io, root: Dir, entry: Entry, bytes: []const u8) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    if (bytes.len != entry.size or !std.ascii.eqlIgnoreCase(entry.sha256, &std.fmt.bytesToHex(digest, .lower))) return error.IntegrityFailure;
    var dir = try root.openDir(io, ".", .{});
    defer dir.close(io);
    var parts = std.mem.splitScalar(u8, entry.path, '/');
    var name = try inertName(arena, parts.first());
    while (parts.next()) |next| {
        dir.createDir(io, name, dir_mode) catch |err| if (err != error.PathAlreadyExists) return err;
        const child = try dir.openDir(io, name, .{ .follow_symlinks = false });
        dir.close(io);
        dir = child;
        name = try inertName(arena, next);
    }
    const file = try dir.createFile(io, name, .{ .exclusive = true, .permissions = file_mode });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

fn validate(arena: Allocator, manifest: Manifest, base: []const u8, slug: []const u8) !usize {
    if (!eq(u8, manifest.slug, slug) or manifest.files.len != manifest.file_count or manifest.file_count == 0 or manifest.file_count > 1000) return error.InvalidManifest;
    const scheme_end = (std.mem.indexOf(u8, base, "://") orelse return error.InvalidLinksURL) + 3;
    const origin = try arena.print("{s}{s}.{s}/", .{ base[0..scheme_end], slug, base[scheme_end..] });
    const local = std.mem.startsWith(u8, base, "http://");
    const local_root = try arena.print("{s}/", .{base});
    if (!eq(u8, manifest.url, origin) and !(local and eq(u8, manifest.url, local_root))) return error.InvalidManifest;
    var total: usize = 0;
    var largest: usize = 0;
    var paths: std.StringHashMapUnmanaged(void) = .empty;
    for (manifest.files) |entry| {
        try common.validatePath(entry.path);
        if (std.mem.indexOfScalar(u8, entry.path, ':') != null) return error.InvalidLinkPath;
        if ((try paths.getOrPut(arena, try std.ascii.allocLowerString(arena, entry.path))).found_existing) return error.InvalidLinkPath;
        if (entry.size > 25 * MiB or entry.sha256.len != 64) return error.InvalidManifest;
        total += entry.size;
        if (total > 50 * MiB) return error.InvalidManifest;
        largest = @max(largest, entry.size);
        if (!std.mem.startsWith(u8, entry.download_url, manifest.url)) return error.InvalidManifest;
        for (entry.download_url) |c| if (c <= 32 or c >= 127 or c == '\\') return error.InvalidManifest;
    }
    if (manifest.total_bytes != total) return error.InvalidManifest;
    return largest;
}

/// All returned strings live in the operation arena. The caller owns the
/// completed directory and must remove it if workspace admission fails.
pub fn download(arena: Allocator, io: std.Io, parent_path: []const u8, raw_base: []const u8, slug: []const u8) !Download {
    if (!common.validSlug(slug)) return error.InvalidLinkSlug;
    const base = std.mem.trimEnd(u8, raw_base, "/");
    try common.validateBase(base);
    var http: std.http.Client = .{ .io = io, .allocator = std.heap.smp_allocator };
    defer http.deinit();
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 120_000;
    const manifest_url = try arena.print("{s}/api/v1/links/{s}/manifest", .{ base, slug });
    const raw = try get(&http, manifest_url, try arena.alloc(u8, 4 * MiB), deadline);
    const manifest = std.json.parseFromSliceLeaky(Manifest, arena, raw, .{ .ignore_unknown_fields = true }) catch return error.InvalidManifest;
    const largest = try validate(arena, manifest, base, slug);
    const buffer = try arena.alloc(u8, @max(4096, largest));
    try Dir.cwd().createDirPath(io, parent_path);
    const parent = try Dir.cwd().openDir(io, parent_path, .{ .follow_symlinks = false });
    defer parent.close(io);
    const name = try fresh(arena, io, parent, manifest);
    errdefer parent.deleteTree(io, name) catch {};
    const root = try parent.openDir(io, name, .{ .follow_symlinks = false });
    defer root.close(io);
    for (manifest.files) |entry| {
        const bytes = try get(&http, entry.download_url, buffer[0..@max(4096, entry.size)], deadline);
        try writeVerified(arena, io, root, entry, bytes);
    }
    return .{ .path = try parent.realPathFileAlloc(io, name, arena), .url = manifest.url, .file_count = manifest.file_count };
}
test "links.open slug and origin" {
    for ([_][]const u8{ "k7m2q9xw4t", "verde://links/open?slug=k7m2q9xw4t", "https://k7m2q9xw4t.verdeai.link/a?q", "https://verdeai.link/open/k7m2q9xw4t", "https://verdeai.link/open/k7m2q9xw4t?x#y" }) |good|
        try std.testing.expectEqualStrings("k7m2q9xw4t", try common.parseSlug(good));
    for ([_][]const u8{ "my-portfolio-k3x9q2ab", "verde://links/open?slug=my-portfolio-k3x9q2ab", "https://my-portfolio-k3x9q2ab.verdeai.link/" }) |good|
        try std.testing.expectEqualStrings("my-portfolio-k3x9q2ab", try common.parseSlug(good));
    try std.testing.expectEqualStrings("a-23456789", try common.parseSlug("a-23456789"));
    for ([_][]const u8{ "k7m2q9xw4t", "my-portfolio-k3x9q2ab", "future-shape-0" }) |slug| try std.testing.expect(common.safeServerSlug(slug));
    for ([_][]const u8{ "", "-a", "a-", "A", "a/b", "a.b", "a b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }) |slug| try std.testing.expect(!common.safeServerSlug(slug));
    for ([_][]const u8{ "my-portfolio", "my-portfolio-k3x9q2a0", "My-site-k3x9q2ab", "-site-k3x9q2ab", "my--site-k3x9q2ab", "a.b-k3x9q2ab", "https://evil.example/x-k3x9q2ab.verdeai.link", "https://my-site-k3x9q2ab.verdeai.link@evil/" }) |bad|
        try std.testing.expectError(error.InvalidLinkSlug, common.parseSlug(bad));
    for ([_][]const u8{ "k7m2q9xw4", "k7m2q9xw4o", "K7m2q9xw4t", "verde://links/open?slug=k7m2q9xw4t&origin=https://evil", "verde://other/open?slug=k7m2q9xw4t", "https://k7m2q9xw4t.verdeai.link.evil/", "https://k7m2q9xw4t.verdeai.link@evil/", "https://verdeai.link/open/", "https://verdeai.link/open/k7m2q9xw4", "https://verdeai.link.evil/open/k7m2q9xw4t", "http://verdeai.link/open/k7m2q9xw4t" }) |bad|
        try std.testing.expectError(error.InvalidLinkSlug, common.parseSlug(bad));
}

test "links.open manifest confinement and limits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const origin = "https://k7m2q9xw4t.verdeai.link/";
    const base = "https://verdeai.link";
    var files = [_]Entry{.{ .path = "app.js", .size = 3, .sha256 = test_hash, .download_url = origin ++ "app.js" }};
    var m: Manifest = .{ .slug = "k7m2q9xw4t", .url = origin, .file_count = 1, .total_bytes = 3, .files = &files };
    for ([_][]const u8{ "", "/etc/passwd", "C:/x", "a/../b", "a//b", "a\\b", "a\n", ".git/hooks/post-checkout", "dir/.envrc", ".claude/settings.json" }) |bad| {
        files[0].path = bad;
        try std.testing.expectError(error.InvalidLinkPath, validate(a, m, base, m.slug));
    }
    files[0].path = "app.js";
    files[0].download_url = "https://k7m2q9xw4t.verdeai.link.evil/x";
    try std.testing.expectError(error.InvalidManifest, validate(a, m, base, m.slug));
    files[0].download_url = origin ++ "app.js";
    files[0].size = 25 * MiB + 1;
    m.total_bytes = files[0].size;
    try std.testing.expectError(error.InvalidManifest, validate(a, m, base, m.slug));
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("link", titleSlug(&buf, "../../"));
    for ([_][]const u8{ "VERDE.toml", "mise.toml", "AGENTS.md", "opencode.json", "devcontainer.json" }) |name|
        try std.testing.expect(std.mem.endsWith(u8, try inertName(a, name), ".from-link"));
}

const test_hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

fn serve(listener: *std.Io.net.Server, io: std.Io, manifest: []const u8) !void {
    for (0..2) |round| {
        for ([_][]const u8{ "/api/v1/links/k7m2q9xw4t/manifest", "/verde.toml?download=1", "/dir/file?download=1" }, 0..) |target, i| {
            const stream = try listener.accept(io);
            defer stream.close(io);
            var rbuf: [8192]u8 = undefined;
            var wbuf: [1024]u8 = undefined;
            var reader = stream.reader(io, &rbuf);
            var writer = stream.writer(io, &wbuf);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            var req = try server.receiveHead();
            try std.testing.expectEqualStrings(target, req.head.target);
            try std.testing.expectEqual(std.http.Method.GET, req.head.method);
            try req.respond(if (i == 0) manifest else if (round == 1 and i == 2) "bad" else "abc", .{ .keep_alive = false });
        }
    }
}

test "links.open loopback verifies files, allocates fresh folders and cleans up SHA mismatch" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var threaded: std.Io.Threaded = .init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const base = try a.print("http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    const slug = "k7m2q9xw4t";
    const manifest = try std.json.Stringify.valueAlloc(a, .{
        .url = try a.print("{s}/", .{base}),
        .title = "../Pricing Calculator!",
        .slug = slug,
        .file_count = 2,
        .total_bytes = 6,
        .files = .{
            .{ .path = "verde.toml", .size = 3, .sha256 = test_hash, .download_url = try a.print("{s}/verde.toml?download=1", .{base}) },
            .{ .path = "dir/file", .size = 3, .sha256 = test_hash, .download_url = try a.print("{s}/dir/file?download=1", .{base}) },
        },
    }, .{});
    const Result = union(enum) { served: anyerror!void, timeout: std.Io.Cancelable!void };
    var buffer: [2]Result = undefined;
    var select = std.Io.Select(Result).init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.served, serve, .{ &listener, io, manifest });
    try select.concurrent(.timeout, std.Io.sleep, .{ io, std.Io.Duration.fromSeconds(8), .awake });
    const name = "pricing-calculator-" ++ slug;
    try tmp.dir.createDir(io, name, .default_dir);
    const link = try download(a, io, root, base, slug);
    try t.expectEqualStrings(name ++ "-2", std.fs.path.basename(link.path));
    try t.expectError(error.FileNotFound, tmp.dir.access(io, name ++ "-2/verde.toml", .{}));
    const stat = try tmp.dir.statFile(io, name ++ "-2/verde.toml.from-link", .{});
    if (builtin.os.tag != .windows) try t.expectEqual(0o644, stat.permissions.toMode() & 0o777);
    try t.expectEqualStrings("abc", try tmp.dir.readFileAlloc(io, name ++ "-2/dir/file", a, .limited(4)));
    try t.expectError(error.IntegrityFailure, download(a, io, root, base, slug));
    try t.expectError(error.FileNotFound, tmp.dir.access(io, name ++ "-3", .{}));
    switch (try select.await()) {
        .served => |r| try r,
        .timeout => return error.FixtureTimeout,
    }
}
