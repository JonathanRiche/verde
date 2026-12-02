//! Shared file-path citation rules for chat markdown. Mobile (via
//! `render_markdown`) and the desktop transcript decide with the same rule
//! which inline code spans are file paths that open in a viewer.

const std = @import("std");

/// A file path with an optional `:line` / `:line-end` (or `#Lline`) suffix.
/// `path` is always a subslice of the parsed input.
pub const FilePath = struct {
    path: []const u8,
    line: ?usize = null,
    end_line: ?usize = null,
};

/// Splits a trailing `:N`, `:N-M`, `#LN` or `#LN-LM` line suffix off `path`.
/// Ranges whose end precedes the start are left as part of the path.
pub fn splitLineSuffix(path: []const u8) FilePath {
    const marker = std.mem.lastIndexOf(u8, path, "#L") orelse std.mem.lastIndexOfScalar(u8, path, ':') orelse return .{ .path = path };
    const start = marker + (if (path[marker] == '#') @as(usize, 2) else 1);
    const suffix = path[start..];
    const dash = std.mem.indexOfScalar(u8, suffix, '-');
    const n = lineNumber(suffix[0 .. dash orelse suffix.len]);
    if (n == 0) return .{ .path = path };
    if (dash) |d| {
        const last = lineNumber(std.mem.trimStart(u8, suffix[d + 1 ..], "L"));
        if (last < n) return .{ .path = path };
        return .{ .path = path[0..marker], .line = n, .end_line = last };
    }
    return .{ .path = path[0..marker], .line = n };
}

/// Absolute paths that are app routes or protocol-relative URLs, never files.
pub fn excludedAbsolute(path: []const u8) bool {
    return !std.mem.startsWith(u8, path, "/") or std.mem.startsWith(u8, path, "//") or
        std.mem.startsWith(u8, path, "/api/") or std.mem.startsWith(u8, path, "/assets/");
}

/// Inline code is a file citation only when it is literally a file path (no
/// URL forms, percent-escapes or whitespace), so shell snippets stay plain
/// code. Absolute paths need an extension or a line suffix (`/abs/x.png`,
/// `/usr/bin/env:3`); relative paths need a directory and a file extension
/// (`app/src/x.kt`, not `render.py` or `origin/master`) and are resolved by
/// clients against the chat's workspace root. A leading `./` is dropped.
pub fn inlineCodePath(text: []const u8) ?FilePath {
    for (text) |c| if (c <= ' ' or c == 0x7f or c == '%' or c == '?' or c == '#' or c == '\\' or c == '`') return null;
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    if (std.mem.startsWith(u8, text, "/")) {
        if (excludedAbsolute(text)) return null;
        const found = splitLineSuffix(text);
        // Absolute paths must look like files; app routes such as /login are inert.
        if (found.line == null and std.fs.path.extension(found.path).len == 0) return null;
        return found;
    }
    if (text.len == 0 or text[0] == '-' or text[text.len - 1] == '/') return null;
    if (std.mem.indexOfScalar(u8, text, '/') == null or std.mem.indexOf(u8, text, "://") != null) return null;
    if (std.mem.startsWith(u8, text, "~")) return null;
    for (text) |c| if (!(std.ascii.isAlphanumeric(c) or c >= 0x80 or std.mem.indexOfScalar(u8, "._-/+@:", c) != null)) return null;
    var it = std.mem.splitScalar(u8, text, '/');
    while (it.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, "..")) return null;
    const found = splitLineSuffix(if (std.mem.startsWith(u8, text, "./")) text[2..] else text);
    // Unlike absolute paths, relative ones need an extension even with a line.
    if (std.fs.path.extension(found.path).len == 0) return null;
    return found;
}

/// Positive decimal line number within JS safe-integer range, or 0.
fn lineNumber(digits: []const u8) usize {
    for (digits) |c| if (!std.ascii.isDigit(c)) return 0;
    const n = std.fmt.parseInt(usize, digits, 10) catch return 0;
    return if (n <= 9007199254740991) n else 0;
}

test "inline code file paths" {
    const abs = inlineCodePath("/home/u/mockups/ui-mockup-v3.png").?;
    try std.testing.expectEqualStrings("/home/u/mockups/ui-mockup-v3.png", abs.path);
    try std.testing.expect(abs.line == null);
    const ranged = inlineCodePath("/src/main.zig:10-20").?;
    try std.testing.expectEqualStrings("/src/main.zig", ranged.path);
    try std.testing.expect(ranged.line.? == 10 and ranged.end_line.? == 20);
    try std.testing.expectEqualStrings("/usr/bin/env", inlineCodePath("/usr/bin/env:3").?.path);
    const rel = inlineCodePath("./src/main.zig:42").?;
    try std.testing.expectEqualStrings("src/main.zig", rel.path);
    try std.testing.expect(rel.line.? == 42);
    try std.testing.expectEqualStrings("api/routes.ts", inlineCodePath("api/routes.ts").?.path);
    for ([_][]const u8{ "ls -la", "/usr/bin/env", "/bin/cat /tmp/a.txt", "rel.zig", "origin/master", ".cache/promo/", "../up.txt", "~/x.txt", "https://x.io/a.js", "src/main:12", "npm i @types/node", "/api/file.json", "/a%20b.txt", "file:///x.txt", "//host/x.txt", "" }) |input|
        try std.testing.expect(inlineCodePath(input) == null);
}
