//! Redaction for bug reports.
//!
//! Log text and provider replies are untrusted and may carry secrets, so
//! everything that leaves the machine (the provider prompt and the GitHub
//! issue) passes through here first. Line oriented and deliberately
//! over-eager: a redacted identifier costs a little context, a leaked token
//! cannot be taken back. Pure (std only).

const std = @import("std");

pub const REDACTED = "[redacted]";
/// Longest log line kept; the rest is replaced by an ellipsis.
pub const MAX_LINE_BYTES: usize = 320;
/// Line bound for prose and whole issue bodies, whose paragraphs are single
/// long lines.
pub const MAX_PROSE_LINE_BYTES: usize = 8 * 1024;

/// Machine identity scrubbed from every line. Empty fields are skipped.
pub const Context = struct {
    home: []const u8 = "",
    user: []const u8 = "",
    host: []const u8 = "",
};

/// Redacts multi-line log text; newlines are kept, everything else is
/// treated per line.
pub fn redactAlloc(allocator: std.mem.Allocator, text: []const u8, context: Context) error{OutOfMemory}![]u8 {
    return redactBoundedAlloc(allocator, text, context, MAX_LINE_BYTES);
}

/// Redacts prose (a description, a provider reply, a whole issue body).
/// Running it again over its own output changes nothing.
pub fn redactProseAlloc(allocator: std.mem.Allocator, text: []const u8, context: Context) error{OutOfMemory}![]u8 {
    return redactBoundedAlloc(allocator, text, context, MAX_PROSE_LINE_BYTES);
}

fn redactBoundedAlloc(allocator: std.mem.Allocator, text: []const u8, context: Context, max_line_bytes: usize) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(allocator, '\n');
        first = false;
        try appendBoundedLine(&out, allocator, line, context, max_line_bytes);
    }
    return out.toOwnedSlice(allocator);
}

/// Redacts one log line (no newline) onto `out`.
pub fn appendRedactedLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, raw: []const u8, context: Context) error{OutOfMemory}!void {
    return appendBoundedLine(out, allocator, raw, context, MAX_LINE_BYTES);
}

fn appendBoundedLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, raw: []const u8, context: Context, max_line_bytes: usize) error{OutOfMemory}!void {
    const clean_buf = try allocator.alloc(u8, @min(raw.len, max_line_bytes));
    defer allocator.free(clean_buf);
    const cleaned = sanitizeInto(clean_buf, raw);
    const line = cleaned.text;

    if (containsIgnoreCase(line, "-----begin") or containsIgnoreCase(line, "private key")) {
        try out.appendSlice(allocator, "[redacted: key material]");
        return;
    }
    // Header-style credentials: keep what precedes the header name only.
    for ([_][]const u8{ "authorization:", "authorization=", "bearer ", "cookie:", "set-cookie:" }) |needle| {
        if (indexOfIgnoreCase(line, needle)) |at| {
            try appendWords(out, allocator, line[0..at], context);
            try out.appendSlice(allocator, line[at .. at + needle.len]);
            if (needle[needle.len - 1] != ' ') try out.append(allocator, ' ');
            try out.appendSlice(allocator, REDACTED);
            return;
        }
    }
    try appendWords(out, allocator, line, context);
    if (cleaned.truncated) try out.appendSlice(allocator, "\u{2026}");
}

/// Makes text safe to place in a GitHub issue, inside or outside a code
/// fence: no fence breakouts, HTML comments or user mentions (GitHub
/// notifies every `@name`). Call after redaction.
pub fn neutralizeMarkdownAlloc(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < text.len) {
        if (std.mem.startsWith(u8, text[index..], "```")) {
            try out.appendSlice(allocator, "'''");
            index += 3;
        } else if (std.mem.startsWith(u8, text[index..], "<!--")) {
            try out.appendSlice(allocator, "<!- -");
            index += 4;
        } else if (text[index] == '@' and index + 1 < text.len and std.ascii.isAlphanumeric(text[index + 1]) and
            (index == 0 or !std.ascii.isAlphanumeric(text[index - 1])))
        {
            try out.appendSlice(allocator, "(at)");
            index += 1;
        } else {
            try out.append(allocator, text[index]);
            index += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Sanitizing

const Cleaned = struct { text: []const u8, truncated: bool };

/// Drops ANSI escapes and control bytes, replaces invalid UTF-8 with `?`,
/// and bounds the length on a codepoint boundary.
fn sanitizeInto(buffer: []u8, raw: []const u8) Cleaned {
    var len: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        const byte = raw[index];
        if (byte == 0x1b) {
            index += 1;
            if (index < raw.len and raw[index] == '[') {
                index += 1;
                while (index < raw.len and !(raw[index] >= 0x40 and raw[index] <= 0x7e)) index += 1;
                if (index < raw.len) index += 1;
            }
            continue;
        }
        if (byte == '\t') {
            if (len + 1 > buffer.len) return .{ .text = buffer[0..len], .truncated = true };
            buffer[len] = ' ';
            len += 1;
            index += 1;
            continue;
        }
        if (byte < 0x20 or byte == 0x7f) {
            index += 1;
            continue;
        }
        const step = std.unicode.utf8ByteSequenceLength(byte) catch 0;
        const valid = step != 0 and index + step <= raw.len and std.unicode.utf8ValidateSlice(raw[index .. index + step]);
        if (!valid) {
            if (len + 1 > buffer.len) return .{ .text = buffer[0..len], .truncated = true };
            buffer[len] = '?';
            len += 1;
            index += 1;
            continue;
        }
        if (len + step > buffer.len) return .{ .text = buffer[0..len], .truncated = true };
        @memcpy(buffer[len .. len + step], raw[index .. index + step]);
        len += step;
        index += step;
    }
    return .{ .text = buffer[0..len], .truncated = false };
}

// ---------------------------------------------------------------------------
// Word pass

fn isDelimiter(byte: u8) bool {
    return switch (byte) {
        ' ', '"', '\'', '<', '>', '(', ')', '[', ']', '{', '}', ',', ';', '|', '`' => true,
        else => false,
    };
}

const KeyState = enum { none, key_seen, value_next };

fn appendWords(out: *std.ArrayList(u8), allocator: std.mem.Allocator, line: []const u8, context: Context) error{OutOfMemory}!void {
    var key_state: KeyState = .none;
    var index: usize = 0;
    while (index < line.len) {
        if (isDelimiter(line[index])) {
            try out.append(allocator, line[index]);
            index += 1;
            continue;
        }
        var end = index;
        while (end < line.len and !isDelimiter(line[end])) end += 1;
        const word = line[index..end];
        index = end;

        // `"token": "abc"` and `token = abc` arrive as separate words.
        if (key_state == .value_next) {
            key_state = .none;
            // Already redacted (the brackets are delimiters): leave it, so a
            // second pass is a no-op.
            try out.appendSlice(allocator, if (std.mem.eql(u8, word, "redacted")) word else REDACTED);
            continue;
        }
        if (key_state == .key_seen and (std.mem.eql(u8, word, ":") or std.mem.eql(u8, word, "="))) {
            key_state = .value_next;
            try out.appendSlice(allocator, word);
            continue;
        }
        key_state = .none;
        const last = word[word.len - 1];
        if (last == ':' or last == '=') {
            if (isSensitiveKey(word[0 .. word.len - 1])) key_state = .value_next;
            try appendWord(out, allocator, word, context);
            continue;
        }
        if (isBareKey(word) and isSensitiveKey(word)) {
            key_state = .key_seen;
            try out.appendSlice(allocator, word);
            continue;
        }
        try appendWord(out, allocator, word, context);
    }
}

fn isBareKey(word: []const u8) bool {
    for (word) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.')) return false;
    return word.len != 0;
}

const SENSITIVE_KEYS = [_][]const u8{
    "token",      "secret", "password",  "passwd",  "passphrase", "api_key",     "apikey",     "api-key",
    "credential", "cookie", "signature", "private", "auth",       "session_key", "access_key", "pairing_code",
};

fn isSensitiveKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 64) return false;
    // `author`, `authority` and friends are not credentials.
    if (containsIgnoreCase(key, "author")) return false;
    for (SENSITIVE_KEYS) |needle| if (containsIgnoreCase(key, needle)) return true;
    // Too short to match as substrings (`keybind`, `passed`), exact only.
    for ([_][]const u8{ "key", "pass", "pwd", "pin", "otp" }) |exact| if (std.ascii.eqlIgnoreCase(key, exact)) return true;
    return false;
}

const SECRET_PREFIXES = [_][]const u8{
    "sk-", "sk_", "pk_", "rk_", "ghp_", "gho_", "ghs_", "ghu_", "ghr_", "github_pat_", "xox", "AKIA", "ASIA", "AIza", "glpat-", "eyJ", "ya29.", "npm_", "hf_",
};

fn appendWord(out: *std.ArrayList(u8), allocator: std.mem.Allocator, word: []const u8, context: Context) error{OutOfMemory}!void {
    // URLs: drop credentials and the query string, keep the rest readable.
    if (std.mem.indexOf(u8, word, "://")) |scheme_end| {
        const rest = word[scheme_end + 3 ..];
        const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
        const authority = rest[0..authority_end];
        try out.appendSlice(allocator, word[0 .. scheme_end + 3]);
        const host_part = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| blk: {
            try out.appendSlice(allocator, REDACTED ++ "@");
            break :blk authority[at + 1 ..];
        } else authority;
        try appendPlain(out, allocator, host_part, context);
        const tail = rest[authority_end..];
        const query = std.mem.indexOfAny(u8, tail, "?#") orelse tail.len;
        try appendPlain(out, allocator, tail[0..query], context);
        if (query < tail.len) {
            try out.append(allocator, tail[query]);
            try out.appendSlice(allocator, REDACTED);
        }
        return;
    }
    // key=value and key:value inside one word.
    if (std.mem.indexOfAny(u8, word, "=:")) |separator| {
        if (separator + 1 < word.len and isSensitiveKey(word[0..separator])) {
            try out.appendSlice(allocator, word[0 .. separator + 1]);
            try out.appendSlice(allocator, REDACTED);
            return;
        }
    }
    try appendPlain(out, allocator, word, context);
}

/// Everything that is not a URL or a sensitive assignment.
fn appendPlain(out: *std.ArrayList(u8), allocator: std.mem.Allocator, word: []const u8, context: Context) error{OutOfMemory}!void {
    if (word.len == 0) return;
    if (looksLikeEmail(word)) return out.appendSlice(allocator, "<email>");
    for (SECRET_PREFIXES) |prefix| {
        if (std.mem.indexOf(u8, word, prefix)) |at| {
            const boundary = at == 0 or !std.ascii.isAlphanumeric(word[at - 1]);
            if (boundary and word.len - at >= prefix.len + 8) {
                try out.appendSlice(allocator, word[0..at]);
                return out.appendSlice(allocator, REDACTED);
            }
        }
    }
    var index: usize = 0;
    while (index < word.len) {
        const rest = word[index..];
        if (context.home.len > 1 and std.mem.startsWith(u8, rest, context.home) and
            (rest.len == context.home.len or rest[context.home.len] == '/' or rest[context.home.len] == '\\'))
        {
            try out.append(allocator, '~');
            index += context.home.len;
            continue;
        }
        if (homeRootLen(rest)) |root_len| {
            var name_end = root_len;
            while (name_end < rest.len and rest[name_end] != '/' and rest[name_end] != '\\') name_end += 1;
            if (name_end > root_len) {
                try out.appendSlice(allocator, "/home/<user>");
                index += name_end;
                continue;
            }
        }
        if (isRunByte(rest[0]) and (index == 0 or !isRunByte(word[index - 1]))) {
            var run_end: usize = 0;
            while (run_end < rest.len and isRunByte(rest[run_end])) run_end += 1;
            const run = rest[0..run_end];
            if (looksHighEntropy(run)) {
                try out.appendSlice(allocator, REDACTED);
            } else if (context.host.len >= 3 and std.ascii.eqlIgnoreCase(run, context.host)) {
                try out.appendSlice(allocator, "<host>");
            } else if (context.user.len >= 3 and std.mem.eql(u8, run, context.user)) {
                try out.appendSlice(allocator, "<user>");
            } else if (ipv4Len(rest, index == 0 or word[index - 1] != '.')) |ip_len| {
                try out.appendSlice(allocator, "<ip>");
                index += ip_len;
                continue;
            } else {
                try out.appendSlice(allocator, run);
            }
            index += run_end;
            continue;
        }
        try out.append(allocator, rest[0]);
        index += 1;
    }
}

fn homeRootLen(text: []const u8) ?usize {
    for ([_][]const u8{ "/home/", "/Users/", "\\Users\\" }) |root| {
        if (std.mem.startsWith(u8, text, root)) return root.len;
    }
    return null;
}

fn isRunByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '+';
}

/// A long run mixing letters and digits: keys, hashes, opaque ids.
fn looksHighEntropy(run: []const u8) bool {
    if (run.len < 32) return false;
    var letters = false;
    var digits = false;
    for (run) |byte| {
        if (std.ascii.isDigit(byte)) digits = true else if (std.ascii.isAlphabetic(byte)) letters = true;
    }
    return letters and digits;
}

/// Length of a dotted IPv4 address at the start of `text`, except loopback
/// and the unspecified address, which identify nobody.
fn ipv4Len(text: []const u8, at_boundary: bool) ?usize {
    if (!at_boundary) return null;
    var index: usize = 0;
    var parts: usize = 0;
    var first: u32 = 0;
    while (parts < 4) {
        const start = index;
        var value: u32 = 0;
        while (index < text.len and std.ascii.isDigit(text[index]) and index - start < 3) : (index += 1) value = value * 10 + (text[index] - '0');
        if (index == start or value > 255) return null;
        if (parts == 0) first = value;
        parts += 1;
        if (parts < 4) {
            if (index >= text.len or text[index] != '.') return null;
            index += 1;
        }
    }
    if (index < text.len and (std.ascii.isAlphanumeric(text[index]) or text[index] == '_')) return null;
    if (index + 1 < text.len and text[index] == '.' and std.ascii.isDigit(text[index + 1])) return null;
    if (first == 127 or first == 0) return null;
    return index;
}

fn looksLikeEmail(word: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, word, '@') orelse return false;
    if (at == 0 or at + 3 >= word.len) return false;
    if (!std.ascii.isAlphanumeric(word[at - 1]) or !std.ascii.isAlphanumeric(word[at + 1])) return false;
    return std.mem.indexOfScalar(u8, word[at + 1 ..], '.') != null;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return indexOfIgnoreCase(haystack, needle) != null;
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    return std.ascii.findIgnoreCase(haystack, needle);
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn expectRedacted(expected: []const u8, input: []const u8, context: Context) !void {
    const actual = try redactAlloc(testing.allocator, input, context);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

test "bug report redaction removes credentials in every common shape" {
    const context: Context = .{ .home = "/home/ada", .user = "ada", .host = "lovelace" };
    try expectRedacted("token=[redacted] ok", "token=abc123 ok", context);
    try expectRedacted("{\"api_key\":\"[redacted]\",\"n\":1}", "{\"api_key\":\"s3cr3t\",\"n\":1}", context);
    try expectRedacted("password: [redacted]", "password: hunter2", context);
    try expectRedacted("GET /x Authorization: [redacted]", "GET /x Authorization: Bearer abc.def", context);
    try expectRedacted("[redacted: key material]", "-----BEGIN OPENSSH PRIVATE KEY-----", context);
    try expectRedacted("key [redacted] used", "key ghp_abcdefghijklmnopqrstuvwxyz0123456789 used", context);
    try expectRedacted("id [redacted]", "id 3f786850e387550fdab836ed7e6dc881de23001b", context);
    try expectRedacted("https://[redacted]@example.com/a?[redacted]", "https://user:pw@example.com/a?code=1&x=2", context);
    // An author field is not a credential.
    try expectRedacted("author=grace", "author=grace", context);
    try expectRedacted("key=[redacted] keybind=ctrl+k passed=3", "key=hunter2 keybind=ctrl+k passed=3", context);
}

test "bug report redaction removes identity and keeps the line readable" {
    const context: Context = .{ .home = "/home/ada", .user = "ada", .host = "lovelace" };
    try expectRedacted("open ~/src/app/main.zig failed", "open /home/ada/src/app/main.zig failed", context);
    try expectRedacted("open /home/<user>/x", "open /home/grace/x", context);
    try expectRedacted("open /home/<user>/x", "open /Users/grace/x", context);
    try expectRedacted("mail <email> from <host> as <user>", "mail ada@example.org from Lovelace as ada", context);
    try expectRedacted("peer <ip>:8080 local 127.0.0.1:9", "peer 10.1.2.3:8080 local 127.0.0.1:9", context);
    // Versions are not addresses.
    try expectRedacted("verde 0.9.12 zig 0.16.0", "verde 0.9.12 zig 0.16.0", context);
    try expectRedacted("a\nb", "a\nb", context);
}

test "bug report redaction strips control bytes and bounds line length" {
    try expectRedacted("red text", "\x1b[31mred\x1b[0m\ttext\x07", .{});
    try expectRedacted("bad ? byte", "bad \xff byte", .{});
    const long = repeatString("x ", 400);
    const actual = try redactAlloc(testing.allocator, long, .{});
    defer testing.allocator.free(actual);
    try testing.expect(actual.len <= MAX_LINE_BYTES + 3);
    try testing.expect(std.mem.endsWith(u8, actual, "\u{2026}"));
    try testing.expect(std.unicode.utf8ValidateSlice(actual));
}

test "bug report redaction is idempotent and leaves long prose lines whole" {
    const context: Context = .{ .home = "/home/ada", .user = "ada", .host = "lovelace" };
    const input = "token=abc123 password: hunter2 {\"api_key\":\"s3cr3t\"} Authorization: Bearer x /home/ada/x ada@example.org https://u:p@h.example/a?b=1\n" ++ (repeatString("word ", 300));
    const once = try redactProseAlloc(testing.allocator, input, context);
    defer testing.allocator.free(once);
    const twice = try redactProseAlloc(testing.allocator, once, context);
    defer testing.allocator.free(twice);
    try testing.expectEqualStrings(once, twice);
    try testing.expect(std.mem.indexOf(u8, once, "\u{2026}") == null);
    try testing.expect(std.mem.indexOf(u8, once, "hunter2") == null and std.mem.indexOf(u8, once, "s3cr3t") == null);
}

test "bug report markdown neutralizing blocks fences, comments and mentions" {
    const actual = try neutralizeMarkdownAlloc(testing.allocator, "```\n@octocat <!-- x --> a@b");
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings("'''\n(at)octocat <!- - x --> a@b", actual);
}

/// Comptime replacement for the `**` string repetition removed in Zig 0.17.
fn repeatString(comptime s: []const u8, comptime n: usize) *const [s.len * n:0]u8 {
    const repeated = comptime blk: {
        @setEvalBranchQuota(1000 + 2 * n);
        var buf: [s.len * n:0]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        break :blk buf;
    };
    return &repeated;
}
