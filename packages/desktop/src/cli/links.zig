//! Verde Links v1. All snapshots and JSON results live in the caller's operation arena.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Value = std.json.Value;
const eq = std.mem.eql;
const MiB = 1024 * 1024;
const secret_name = "device.secret";

pub const Operation = union(enum) {
    publish: struct { path: []const u8, title: ?[]const u8 = null, include_hidden: bool = false },
    list,
    delete: []const u8,
};

fn secretLike(name: []const u8) bool {
    for ([_][]const u8{ ".env", ".npmrc", ".netrc", ".pypirc", secret_name }) |exact|
        if (std.ascii.eqlIgnoreCase(name, exact)) return true;
    for ([_][]const u8{ ".env.", "id_rsa", "id_ed25519", "id_ecdsa" }) |prefix|
        if (std.ascii.startsWithIgnoreCase(name, prefix)) return true;
    for ([_][]const u8{ ".pem", ".key", ".p12", ".pfx", ".kdbx" }) |suffix|
        if (std.ascii.endsWithIgnoreCase(name, suffix)) return true;
    return std.ascii.endsWithIgnoreCase(name, ".json") and
        (std.ascii.startsWithIgnoreCase(name, "credentials") or std.ascii.startsWithIgnoreCase(name, "service-account"));
}

fn validatePath(path: []const u8) !void {
    if (path.len > 512 or !std.unicode.utf8ValidateSlice(path)) return error.InvalidLinkPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or (part[0] == '.' and !eq(u8, part, ".well-known"))) return error.InvalidLinkPath;
    }
    for (path, 0..) |c, i| {
        if (c == '\\' or c < 32 or c == 127 or (c == 0xc2 and path[i + 1] < 0xa0)) return error.InvalidLinkPath;
    }
}

fn encodePath(arena: Allocator, path: []const u8) ![]const u8 {
    const hex = "0123456789ABCDEF";
    const buf = try arena.alloc(u8, path.len * 3);
    var n: usize = 0;
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._~/", c) != null) {
            buf[n] = c;
            n += 1;
        } else {
            buf[n..][0..3].* = .{ '%', hex[c >> 4], hex[c & 15] };
            n += 3;
        }
    }
    return buf[0..n];
}

const Entry = struct { path: []const u8, size: usize, sha256: []const u8 };

const Snapshot = struct {
    arena: Allocator,
    io: std.Io,
    include_hidden: bool,
    site: bool = false,
    files: std.ArrayList(Entry) = .empty,
    bodies: std.ArrayList([]const u8) = .empty,
    skipped: std.ArrayList(Value) = .empty,
    keys: std.StringHashMapUnmanaged(void) = .empty,
    total: usize = 0,

    fn collect(self: *Snapshot, path: []const u8) !void {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidLinkPath;
        // Open each component separately so no intermediate symlink can
        // redirect a share. Keep handles until their children are opened.
        var it = std.fs.path.componentIterator(path);
        var dir = try Dir.cwd().openDir(self.io, it.root() orelse ".", .{});
        defer dir.close(self.io);
        var current = it.next() orelse return error.InvalidLinkPath;
        while (it.next()) |next| {
            if (excluded(current.name)) return error.ExcludedDirectory;
            const child = try dir.openDir(self.io, current.name, .{ .follow_symlinks = false });
            dir.close(self.io);
            dir = child;
            current = next;
        }
        const name = current.name;
        if (secretLike(name)) return error.RefusingToShareSecret;
        const stat = try dir.statFile(self.io, name, .{ .follow_symlinks = false });
        self.site = stat.kind == .directory or std.ascii.endsWithIgnoreCase(name, ".html") or std.ascii.endsWithIgnoreCase(name, ".htm");
        try self.visit(dir, name, "", stat.kind, true);
        if (self.files.items.len == 0) return error.NoShareableFiles;
    }

    fn excluded(name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(name, ".git") or std.ascii.eqlIgnoreCase(name, "node_modules") or std.ascii.eqlIgnoreCase(name, ".DS_Store");
    }

    fn skip(self: *Snapshot, path: []const u8, reason: []const u8) !void {
        var item: Value = .{ .object = .empty };
        try item.object.put(self.arena, "path", .{ .string = path });
        try item.object.put(self.arena, "reason", .{ .string = reason });
        try self.skipped.append(self.arena, item);
    }

    fn visit(self: *Snapshot, dir: Dir, name: []const u8, prefix: []const u8, kind: std.Io.File.Kind, root: bool) anyerror!void {
        const path = if (prefix.len == 0) try self.arena.dupe(u8, name) else try self.arena.print("{s}/{s}", .{ prefix, name });
        if (!std.unicode.utf8ValidateSlice(path)) return error.InvalidLinkPath;
        if (excluded(name)) return self.skip(path, "excluded");
        if (secretLike(name)) return self.skip(path, "secret-like name");
        if (kind == .sym_link) return self.skip(path, "symlink");
        if (kind != .file and kind != .directory) return self.skip(path, "not a regular file");
        const root_dir = root and kind == .directory;
        if (name[0] == '.' and !(root_dir and (eq(u8, name, ".") or eq(u8, name, "..")))) {
            if (!self.include_hidden) return self.skip(path, "hidden");
            if (!root_dir and !eq(u8, name, ".well-known")) return self.skip(path, "dot path forbidden by Links API");
        }
        if (!root_dir) try validatePath(path);
        if (kind == .directory) {
            var child = try dir.openDir(self.io, name, .{ .iterate = true, .follow_symlinks = false });
            defer child.close(self.io);
            var iter = child.iterate();
            while (try iter.next(self.io)) |item| {
                try self.visit(child, item.name, if (root) "" else path, item.kind, false);
            }
            return;
        }
        for ([_][]const u8{ ".exe", ".msi", ".dll", ".scr", ".bat", ".cmd", ".com", ".ps1", ".vbs", ".jar", ".apk", ".dmg", ".pkg", ".app", ".deb", ".rpm", ".iso", ".img" }) |ext|
            if (std.ascii.endsWithIgnoreCase(path, ext)) return error.BlockedLinkExtension;
        if (self.files.items.len >= 1000) return error.LinkExceeds1000Files;
        // Keep the filesystem spelling for both manifest and PUT. The Worker
        // checks Unicode case and normalization collisions after this fast check.
        const key = try std.ascii.allocLowerString(self.arena, path);
        if ((try self.keys.getOrPut(self.arena, key)).found_existing) return error.DuplicateLinkPath;
        const file = try dir.openFile(self.io, name, .{ .follow_symlinks = false, .allow_directory = false });
        defer file.close(self.io);
        const stat = try file.stat(self.io);
        if (stat.kind != .file) return error.FileChanged;
        if (stat.size > 25 * MiB) return error.FileExceeds25MiB;
        const size: usize = @intCast(stat.size);
        self.total += size;
        if (self.total > 50 * MiB) return error.LinkExceeds50MiB;
        // Bound memory by the share limit and upload exactly the bytes hashed.
        const bytes = try self.arena.alloc(u8, size);
        if (try file.readPositionalAll(self.io, bytes, 0) != size) return error.FileChanged;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        try self.files.append(self.arena, .{ .path = path, .size = size, .sha256 = try self.arena.dupe(u8, &std.fmt.bytesToHex(digest, .lower)) });
        try self.bodies.append(self.arena, bytes);
    }
};

const Authorization = [54]u8;

fn bearer(secret: *const [32]u8) Authorization {
    var result: Authorization = undefined;
    result[0..11].* = "Bearer vld_".*;
    _ = std.base64.url_safe_no_pad.Encoder.encode(result[11..], secret);
    return result;
}

fn deviceToken(arena: Allocator, io: std.Io, data_dir: []const u8) !Authorization {
    const path = try std.fs.path.join(arena, &.{ data_dir, "links" });
    try Dir.cwd().createDirPath(io, path);
    var dir = try Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
    defer dir.close(io);
    var secret: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    const options: Dir.OpenFileOptions = .{ .follow_symlinks = false, .allow_directory = false };
    const file = dir.openFile(io, secret_name, options) catch |err| switch (err) {
        error.FileNotFound => blk: {
            try io.randomSecure(&secret);
            var tmp = try dir.createFileAtomic(io, secret_name, .{
                .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
            });
            defer tmp.deinit(io);
            try tmp.file.writeStreamingAll(io, &secret);
            // Another first-use process may win. Always read the winner.
            tmp.link(io) catch |link_err| if (link_err != error.PathAlreadyExists) return link_err;
            break :blk try dir.openFile(io, secret_name, options);
        },
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size != secret.len) return error.InvalidDeviceSecret;
    if (builtin.os.tag != .windows and stat.permissions.toMode() & 0o077 != 0) return error.InsecureDeviceSecretPermissions;
    if (try file.readPositionalAll(io, &secret, 0) != secret.len) return error.InvalidDeviceSecret;
    return bearer(&secret);
}

fn serverError(arena: Allocator, status: std.http.Status, body: []const u8) ![]const u8 {
    const Wire = struct {
        @"error": struct { code: []const u8, message: []const u8, retry_after_seconds: ?u64 = null },
    };
    const wire = std.json.parseFromSliceLeaky(Wire, arena, body, .{ .ignore_unknown_fields = true }) catch
        return arena.print("Links API returned HTTP {d}", .{@backingInt(status)});
    const e = wire.@"error";
    if (e.retry_after_seconds) |seconds| return arena.print("{s}: {s} (retry after {d} seconds)", .{ e.code, e.message, seconds });
    return arena.print("{s}: {s}", .{ e.code, e.message });
}

fn validSlug(slug: []const u8) bool {
    if (slug.len != 10) return false;
    for (slug) |c| if (std.mem.indexOfScalar(u8, "abcdefghijkmnpqrstuvwxyz23456789", c) == null) return false;
    return true;
}

/// Human-readable text for errors the client detects before or without a server reply.
pub fn errorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.RefusingToShareSecret => "Refusing to share a secret-like file (.env, keys, credentials).",
        error.BlockedLinkExtension => "This file type isn't allowed on free links (executables, installers, disk images).",
        error.NoShareableFiles => "Nothing to share: every file was skipped or excluded.",
        error.ExcludedDirectory => "That directory is always excluded (.git, node_modules).",
        error.InvalidLinkPath => "A file path isn't allowed in a link (hidden segment, control character, or longer than 512 bytes).",
        error.DuplicateLinkPath => "Two files differ only by letter case.",
        error.LinkExceeds1000Files => "Free links allow at most 1,000 files.",
        error.FileExceeds25MiB => "Free links allow files up to 25 MiB.",
        error.LinkExceeds50MiB => "Free links allow up to 50 MiB in total.",
        error.FileChanged => "A file changed while it was being read; try again.",
        error.TitleExceeds120Characters => "Titles are limited to 120 characters.",
        error.InvalidLinkSlug => "That isn't a valid link slug.",
        error.InvalidLinksURL => "VERDE_LINKS_URL must be https, or http for localhost.",
        error.LinksRequestTimedOut => "The Verde Links server didn't respond in time.",
        error.InsecureDeviceSecretPermissions => "The Verde Links device secret is readable by other users; fix its permissions (0600).",
        error.FileNotFound => "No such file or directory.",
        else => null,
    };
}

test "Verde Links error messages" {
    try std.testing.expect(errorMessage(error.RefusingToShareSecret) != null);
    try std.testing.expect(errorMessage(error.OutOfMemory) == null);
}

pub const Client = struct {
    arena: Allocator,
    io: std.Io,
    data_dir: []const u8,
    base: []const u8 = "https://verdeai.link",
    version: []const u8,
    detail: ?[]const u8 = null,

    /// Run one operation. The caller owns the arena and may read detail on failure.
    pub fn run(self: *Client, op: Operation) !Value {
        self.detail = null;
        const arena = self.arena;
        const base = std.mem.trimEnd(u8, self.base, "/");
        const uri = try std.Uri.parse(base);
        var host_buf: [256]u8 = undefined;
        const host = try (uri.host orelse return error.InvalidLinksURL).toRaw(&host_buf);
        const local = std.ascii.eqlIgnoreCase(host, "localhost") or eq(u8, host, "127.0.0.1") or eq(u8, host, "[::1]");
        if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or
            !(eq(u8, uri.scheme, "https") or (eq(u8, uri.scheme, "http") and local))) return error.InvalidLinksURL;

        var snapshot: Snapshot = .{ .arena = arena, .io = self.io, .include_hidden = false };
        switch (op) {
            .publish => |p| {
                if (p.title) |title| if (try std.unicode.utf8CountCodepoints(title) > 120) return error.TitleExceeds120Characters;
                snapshot.include_hidden = p.include_hidden;
                try snapshot.collect(p.path);
            },
            .delete => |slug| if (!validSlug(slug)) return error.InvalidLinkSlug,
            .list => {},
        }
        var auth = try deviceToken(arena, self.io, self.data_dir);
        defer std.crypto.secureZero(u8, &auth);
        var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
        defer threaded.deinit();
        var http: std.http.Client = .{ .io = threaded.io(), .allocator = std.heap.smp_allocator };
        defer http.deinit();
        var api: Api = .{
            .client = self,
            .http = &http,
            .auth = &auth,
            .agent = try arena.print("verde-cli/{s}", .{self.version}),
            .root = try arena.print("{s}/api/v1/links", .{base}),
            .buffer = try arena.alloc(u8, MiB),
        };
        switch (op) {
            .list => return api.request(.GET, api.root, null),
            .delete => |slug| return api.request(.DELETE, try arena.print("{s}/{s}", .{ api.root, slug }), null),
            .publish => |p| {
                const manifest = try std.json.Stringify.valueAlloc(arena, .{
                    .kind = if (snapshot.site) "site" else "file",
                    .title = p.title,
                    .files = snapshot.files.items,
                }, .{ .emit_null_optional_fields = false });
                const created = try api.request(.POST, api.root, manifest);
                const slug = created.object.get("slug") orelse return error.InvalidLinksResponse;
                if (slug != .string or !validSlug(slug.string)) return error.InvalidLinksResponse;
                // Never forward the bearer to a server-supplied upload host.
                const link = try arena.print("{s}/{s}", .{ api.root, slug.string });
                for (snapshot.files.items, snapshot.bodies.items) |entry, bytes| {
                    const url = try arena.print("{s}/files/{s}", .{ link, try encodePath(arena, entry.path) });
                    _ = try api.request(.PUT, url, bytes);
                }
                var result = try api.request(.POST, try arena.print("{s}/finalize", .{link}), "");
                try result.object.put(arena, "skipped", .{ .array = snapshot.skipped.toManaged(arena) });
                return result;
            },
        }
    }
};

const Api = struct {
    client: *Client,
    http: *std.http.Client,
    auth: *const Authorization,
    agent: []const u8,
    root: []const u8,
    buffer: []u8,

    fn request(self: *Api, method: std.http.Method, url: []const u8, body: ?[]const u8) !Value {
        var writer: std.Io.Writer = .fixed(self.buffer);
        const options: std.http.Client.FetchOptions = .{
            .location = .{ .url = url },
            .method = method,
            .payload = body,
            .response_writer = &writer,
            .redirect_behavior = .not_allowed,
            .headers = .{
                .authorization = .{ .override = self.auth },
                .content_type = if (method == .PUT) .{ .override = "application/octet-stream" } else .{ .override = "application/json" },
            },
            .extra_headers = &.{.{ .name = "X-Verde-Client", .value = self.agent }},
        };
        const Result = union(enum) {
            fetch: std.http.Client.FetchError!std.http.Client.FetchResult,
            timeout: std.Io.Cancelable!void,
        };
        var buffer: [2]Result = undefined;
        const io = self.http.io;
        var select = std.Io.Select(Result).init(io, &buffer);
        defer select.cancelDiscard();
        try select.concurrent(.fetch, std.http.Client.fetch, .{ self.http, options });
        select.async(.timeout, std.Io.sleep, .{ io, std.Io.Duration.fromSeconds(60), .awake });
        const response = switch (try select.await()) {
            .fetch => |r| try r,
            .timeout => |t| {
                try t;
                return error.LinksRequestTimedOut;
            },
        };
        const arena = self.client.arena;
        if (response.status.class() != .success) {
            self.client.detail = try serverError(arena, response.status, writer.buffered());
            return error.LinksRequestFailed;
        }
        if (method == .PUT) return .null;
        if (method == .DELETE) {
            // DELETE success is defined by status, even for an empty 204.
            var result: Value = .{ .object = .empty };
            try result.object.put(arena, "ok", .{ .bool = true });
            return result;
        }
        const result = try std.json.parseFromSliceLeaky(Value, arena, writer.buffered(), .{ .allocate = .alloc_always });
        if (result != .object) return error.InvalidLinksResponse;
        return result;
    }
};

test "Verde Links validates and encodes path segments" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "/a", "a/", "a//b", "..", "./a", "a/../b", "a\\b", "a/.hidden", "a\x00b", "a\n", "x\u{80}", "\xff" }) |bad|
        try t.expectError(error.InvalidLinkPath, validatePath(bad));
    const long: [513]u8 = @splat('a');
    try t.expectError(error.InvalidLinkPath, validatePath(&long));
    try validatePath(".well-known/é #?%.txt");
    try t.expectEqualStrings(".well-known/%C3%A9%20%23%3F%25.txt", try encodePath(a, ".well-known/é #?%.txt"));
    try validatePath("e\u{301}.txt");
    try t.expectEqualStrings("e%CC%81.txt", try encodePath(a, "e\u{301}.txt"));
}

test "Verde Links device bearer is base64url and errors include retry delay" {
    const t = std.testing;
    const secret: [32]u8 = @splat(255);
    const auth = bearer(&secret);
    try t.expect(eq(u8, &auth, "Bearer vld___________________________________________8"));
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const message = try serverError(arena.allocator(), .too_many_requests,
        \\{"error":{"code":"rate_limited","message":"Try later","retry_after_seconds":12}}
    );
    try t.expectEqualStrings("rate_limited: Try later (retry after 12 seconds)", message);
    const duplicate = try serverError(arena.allocator(), .bad_request,
        \\{"error":{"code":"invalid_request","message":"Duplicate path."}}
    );
    try t.expectEqualStrings("invalid_request: Duplicate path.", duplicate);
}

test "Verde Links file selection excludes secrets hidden files and symlinks" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = t.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_][]const u8{ ".git", "node_modules", ".well-known", ".hidden" }) |dir| {
        try tmp.dir.createDir(io, dir, .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/test", .{dir}), .data = "x" });
    }
    for ([_][]const u8{ "index.html", ".DS_Store", ".env.prod", "id_ed25519.pub", "Credentials-dev.json", "private.KEY", ".npmrc", "device.secret" }) |file|
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "ok" });
    if (builtin.os.tag != .windows) try tmp.dir.symLink(io, "index.html", "alias", .{});
    var s: Snapshot = .{ .arena = a, .io = io, .include_hidden = false };
    try s.collect(root);
    try t.expectEqual(1, s.files.items.len);
    try t.expectEqualStrings("index.html", s.files.items[0].path);
    try t.expectError(error.DuplicateLinkPath, s.visit(tmp.dir, "INDEX.html", "", .file, false));
    try t.expectEqual(if (builtin.os.tag == .windows) 11 else 12, s.skipped.items.len);
    for (s.skipped.items) |item| {
        const path = item.object.get("path").?.string;
        const reason = item.object.get("reason").?.string;
        if (eq(u8, path, ".env.prod")) try t.expectEqualStrings("secret-like name", reason);
        if (eq(u8, path, "alias")) try t.expectEqualStrings("symlink", reason);
    }
    var hidden: Snapshot = .{ .arena = a, .io = io, .include_hidden = true };
    try hidden.collect(root);
    try t.expectEqual(2, hidden.files.items.len);
    try t.expectError(error.RefusingToShareSecret, hidden.collect(try a.print("{s}/.env.prod", .{root})));
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.EXE", .data = "" });
    try t.expectError(error.BlockedLinkExtension, hidden.collect(try a.print("{s}/bad.EXE", .{root})));
}

fn serveFixture(listener: *std.Io.net.Server, io: std.Io, auth: *const Authorization) !void {
    const t = std.testing;
    const root = "/api/v1/links";
    const link = root ++ "/k7m2q9xw4t";
    for ([_][]const u8{ root, link ++ "/files/e%CC%81%20%23.htm", link ++ "/finalize", root, link, link, link }, 0..) |target, i| {
        const stream = try listener.accept(io);
        defer stream.close(io);
        var rbuf: [8192]u8 = undefined;
        var wbuf: [1024]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        var writer = stream.writer(io, &wbuf);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var req = try server.receiveHead();
        try t.expectEqualStrings(target, req.head.target);
        try t.expectEqual(([_]std.http.Method{ .POST, .PUT, .POST, .GET, .DELETE, .DELETE, .DELETE })[i], req.head.method);
        var headers = req.iterateHeaders();
        var authorized = false;
        var versioned = false;
        while (headers.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) authorized = eq(u8, h.value, auth);
            if (std.ascii.eqlIgnoreCase(h.name, "x-verde-client")) versioned = eq(u8, h.value, "verde-cli/test");
        }
        try t.expect(authorized and versioned);
        if (i < 2) {
            var buf: [1024]u8 = undefined;
            const length = req.head.content_length orelse return error.NoLength;
            const body = try req.readerExpectNone(&buf).allocRemaining(t.allocator, .limited(2048));
            defer t.allocator.free(body);
            try t.expectEqual(length, body.len);
            if (i == 0) {
                var parsed = try std.json.parseFromSlice(struct { kind: []const u8, files: []Entry }, t.allocator, body, .{});
                defer parsed.deinit();
                try t.expectEqualStrings("site", parsed.value.kind);
                try t.expectEqual(1, parsed.value.files.len);
                const entry = parsed.value.files[0];
                try t.expectEqualStrings("e\u{301} #.htm", entry.path);
                try t.expectEqual(3, entry.size);
                try t.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", entry.sha256);
            } else try t.expectEqualStrings("abc", body);
        }
        try req.respond(switch (i) {
            0 => "{\"slug\":\"k7m2q9xw4t\",\"missing\":[\"é #.htm\"]}",
            1 => "{\"path\":\"é #.htm\",\"size\":3}",
            2 => "{\"status\":\"active\"}",
            3 => "{\"links\":[]}",
            4 => "{\"ok\":true}",
            5 => "Accepted",
            else => "",
        }, .{ .status = switch (i) {
            0 => .created,
            5 => .accepted,
            6 => .no_content,
            else => .ok,
        }, .keep_alive = false });
    }
}

test "Verde Links loopback create upload finalize list delete" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var threaded: std.Io.Threaded = .init(t.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "e\u{301} #.htm", .data = "abc" });
    const auth = try deviceToken(a, io, root);
    if (builtin.os.tag != .windows) try t.expectEqual(0o600, (try tmp.dir.statFile(io, "links/device.secret", .{})).permissions.toMode() & 0o777);
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var client = Client{ .io = io, .arena = a, .data_dir = root, .version = "test", .base = try a.print("http://127.0.0.1:{d}", .{listener.socket.address.getPort()}) };
    const Result = union(enum) { served: anyerror!void, timeout: std.Io.Cancelable!void };
    var buffer: [2]Result = undefined;
    var select = std.Io.Select(Result).init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.served, serveFixture, .{ &listener, io, &auth });
    select.async(.timeout, std.Io.sleep, .{ io, std.Io.Duration.fromSeconds(8), .awake });
    const result = try client.run(.{ .publish = .{ .path = try a.print("{s}/e\u{301} #.htm", .{root}) } });
    try t.expectEqualStrings("active", result.object.get("status").?.string);
    try t.expectEqual(0, result.object.get("skipped").?.array.items.len);
    try t.expect((try client.run(.list)).object.contains("links"));
    for (0..3) |_| {
        const deleted = try client.run(.{ .delete = "k7m2q9xw4t" });
        try t.expect(deleted.object.get("ok").?.bool);
    }
    switch (try select.await()) {
        .served => |r| try r,
        .timeout => return error.FixtureTimeout,
    }
}
