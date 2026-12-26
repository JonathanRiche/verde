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

const slug_alphabet = "abcdefghijkmnpqrstuvwxyz23456789";
/// Longest name part of a named slug; the server enforces the same cap.
pub const max_name = 40;

fn randomPart(part: []const u8) bool {
    for (part) |c| if (std.mem.indexOfScalar(u8, slug_alphabet, c) == null) return false;
    return true;
}

/// Unnamed slugs are ten random characters; named ones are `<name>-<eight random characters>`
/// where the name is lowercase ASCII words joined by single hyphens.
pub fn validSlug(slug: []const u8) bool {
    if (slug.len == 10 and randomPart(slug)) return true;
    if (slug.len < 10 or slug.len > max_name + 9 or slug[slug.len - 9] != '-' or !randomPart(slug[slug.len - 8 ..])) return false;
    const name = slug[0 .. slug.len - 9];
    if (name[0] == '-' or name[name.len - 1] == '-' or std.mem.indexOf(u8, name, "--") != null) return false;
    for (name) |c| if (!(std.ascii.isDigit(c) or std.ascii.isLower(c) or c == '-')) return false;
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
    // `async` runs its task inline once cores minus one are busy: the request then takes the whole timeout.
    try select.concurrent(.timeout, std.Io.sleep, .{ io, std.Io.Duration.fromMilliseconds(timeout_ms), .awake });
    const response = switch (try select.await()) {
        .fetch => |r| try r,
        .timeout => |t| {
            try t;
            return error.LinksRequestTimedOut;
        },
    };
    return response;
}

/// Slugs the server returns are only checked to be a safe DNS label (lowercase letters, digits and
/// inner hyphens, at most 63 bytes), not a specific shape, so future slug formats keep working in
/// clients that are already installed. User input still goes through `validSlug`.
pub fn safeServerSlug(slug: []const u8) bool {
    if (slug.len == 0 or slug.len > 63 or slug[0] == '-' or slug[slug.len - 1] == '-') return false;
    for (slug) |c| if (!(std.ascii.isDigit(c) or std.ascii.isLower(c) or c == '-')) return false;
    return true;
}

/// Parse only the slug. In particular, a deep link cannot select a server.
pub fn parseSlug(input: []const u8) ![]const u8 {
    if (validSlug(input)) return input;
    const deep = "verde://links/open?slug=";
    if (std.mem.startsWith(u8, input, deep) and validSlug(input[deep.len..])) return input[deep.len..];
    const page = "https://verdeai.link/open/";
    if (std.mem.startsWith(u8, input, page)) {
        const rest = input[page.len..];
        const slug = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
        if (validSlug(slug)) return slug;
    }
    if (std.mem.startsWith(u8, input, "https://")) {
        var parts = std.mem.splitScalar(u8, input["https://".len..], '/');
        const host = parts.first();
        const suffix = ".verdeai.link";
        if (std.mem.endsWith(u8, host, suffix) and validSlug(host[0 .. host.len - suffix.len])) return host[0 .. host.len - suffix.len];
    }
    return error.InvalidLinkSlug;
}
