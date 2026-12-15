//! Shared public link validation and bounded HTTP transport.
const std = @import("std");
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

pub fn validatePath(path: []const u8) !void {
    if (path.len > 512 or !std.unicode.utf8ValidateSlice(path)) return error.InvalidLinkPath;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or (part[0] == '.' and !eq(u8, part, ".well-known"))) return error.InvalidLinkPath;
    }
    for (path, 0..) |c, i| {
        if (c == '\\' or c < 32 or c == 127 or (c == 0xc2 and path[i + 1] < 0xa0)) return error.InvalidLinkPath;
    }
}

pub fn encodePath(arena: Allocator, path: []const u8) ![]const u8 {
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

pub fn validSlug(slug: []const u8) bool {
    if (slug.len != 10) return false;
    for (slug) |c| if (std.mem.indexOfScalar(u8, "abcdefghijkmnpqrstuvwxyz23456789", c) == null) return false;
    return true;
}

pub fn validateBase(base: []const u8) !void {
    const uri = try std.Uri.parse(base);
    var host_buf: [256]u8 = undefined;
    const host = try (uri.host orelse return error.InvalidLinksURL).toRaw(&host_buf);
    const local = std.ascii.eqlIgnoreCase(host, "localhost") or eq(u8, host, "127.0.0.1") or eq(u8, host, "[::1]");
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or
        !(eq(u8, uri.scheme, "https") or (eq(u8, uri.scheme, "http") and local))) return error.InvalidLinksURL;
}

pub fn fetch(http: *std.http.Client, options: std.http.Client.FetchOptions, timeout_ms: i64) !std.http.Client.FetchResult {
    const Result = union(enum) {
        fetch: std.http.Client.FetchError!std.http.Client.FetchResult,
        timeout: std.Io.Cancelable!void,
    };
    var buffer: [2]Result = undefined;
    const io = http.io;
    var select = std.Io.Select(Result).init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.fetch, std.http.Client.fetch, .{ http, options });
    select.async(.timeout, std.Io.sleep, .{ io, std.Io.Duration.fromMilliseconds(timeout_ms), .awake });
    const response = switch (try select.await()) {
        .fetch => |r| try r,
        .timeout => |t| {
            try t;
            return error.LinksRequestTimedOut;
        },
    };
    return response;
}

/// Parse only the slug. In particular, a deep link cannot select a server.
pub fn parseSlug(input: []const u8) ![]const u8 {
    if (validSlug(input)) return input;
    const deep = "verde://links/open?slug=";
    if (std.mem.startsWith(u8, input, deep) and validSlug(input[deep.len..])) return input[deep.len..];
    if (std.mem.startsWith(u8, input, "https://")) {
        var parts = std.mem.splitScalar(u8, input["https://".len..], '/');
        const host = parts.first();
        if (host.len == 10 + ".verdeai.link".len and eq(u8, host[10..], ".verdeai.link") and validSlug(host[0..10])) return host[0..10];
    }
    return error.InvalidLinkSlug;
}
