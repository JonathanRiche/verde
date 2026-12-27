//! The texts of a request for approval, made once so that every app shows the
//! same: the title, what will run, the agent's words, a warning for whatever is
//! missing, and the one text older apps draw.
//!
//! A person decides by reading them. So what will run stands first and complete
//! or says that it is not, hidden characters are visible, and what the agent
//! says about its own request always carries the agent's name and comes after.
//! Nothing here changes what runs: the agent only hears yes or no.

const std = @import("std");
const types = @import("../providers/types.zig");
const card_text = @import("connection_approval_text.zig");
const secret_text = @import("secret_text.zig");
const tool_json = @import("../providers/tool_json.zig");

const Allocator = std.mem.Allocator;
const Error = error{OutOfMemory};

/// What a card shows of the request.
pub const TEXT_MAX: usize = 64 * 1024;
/// What the text of older apps holds of it. It rides on every tail reply too.
const BODY_MAX: usize = 32 * 1024;
/// What Copy can get. A phone takes replies up to 1 MB.
pub const FULL_MAX: usize = 256 * 1024;
const SAYS_MAX: usize = 16 * 1024;
const NAME_MAX: usize = 4 * 1024;
const AGENT_MAX: usize = 60;
const NOTE_MAX: usize = 4 * 1024;
const NOTES_MAX: usize = 12;
/// What a notification shows of it.
const PUSH_MAX: usize = 200;
/// What a companion's card shows of it.
const CARD_MAX: usize = 280;
const CARD_CUT = types.ApprovalSummary.CUT;

pub const Built = struct {
    title: []const u8,
    /// For apps that don't know `view`.
    body: []const u8,
    view: types.ApprovalView,
    /// The real text, for Copy.
    full: []const u8,
    /// For a notification. A lock screen can show it, so what goes into a file
    /// or a tool stays out.
    push: []const u8,
    /// Whether `push` shows all of the request, so that it can be approved
    /// from the notification.
    push_whole: bool = false,
    /// What the card says about a part that isn't shown (`ApprovalDetails.missing`).
    /// Nobody can say yes to a request of Verde's own then, though apps show
    /// their button all the same.
    missing: ?[]const u8 = null,
};

/// Everything in the result is `arena`'s.
pub fn build(arena: Allocator, request: types.ApprovalRequest) Error!Built {
    var details = request.details orelse return plain(arena, request);
    const own_name = try shorten(arena, if (details.agent.len > 0) details.agent else "The agent", AGENT_MAX);
    const agent = switch (details.from) {
        .chat => own_name,
        .sub_agent => try std.fmt.allocPrint(arena, "{s}'s sub-agent", .{own_name}),
        .other_session => try std.fmt.allocPrint(arena, "Another {s} session", .{own_name}),
    };
    if (details.from == .other_session) {
        const note = try std.fmt.allocPrint(arena, "Comes from another {s} session.", .{own_name});
        details.notes = try std.mem.concat(arena, []const u8, &.{ &.{note}, details.notes });
    }
    const speaker = if (details.speaker) |name| try shorten(arena, name, AGENT_MAX) else agent;
    const title = try titleAlloc(arena, agent, details);

    var name: Shown = .{};
    if (details.kind == .tool) name = try show(arena, try clean(arena, details.name), NAME_MAX, false);
    const input: []const u8 = if (details.input) |value| switch (details.kind) {
        .tool, .permissions => try clean(arena, try tool_json.valueAlloc(arena, value, .{ .whitespace = .indent_2 })),
        else => "",
    } else "";
    const real: []const u8 = switch (details.kind) {
        .command => try clean(arena, details.command orelse ""),
        .file_change => try clean(arena, try filesAlloc(arena, details.files)),
        .tool => if (input.len == 0) try flat(arena, details.name) else if (details.name.len == 0) input else try std.fmt.allocPrint(arena, "{s}\n{s}", .{ try flat(arena, details.name), input }),
        .permissions => input,
        .question => try clean(arena, details.says orelse ""),
    };
    const text = try show(arena, real, TEXT_MAX, true);

    var says: ?Shown = null;
    if (details.kind != .question) if (details.says) |words| {
        const trimmed = std.mem.trim(u8, words, &std.ascii.whitespace);
        if (trimmed.len > 0) says = try show(arena, try clean(arena, trimmed), SAYS_MAX, true);
    };

    var notes: std.ArrayList([]const u8) = .empty;
    var cut_notes = false;
    for (details.notes) |note| try addNote(arena, &notes, &cut_notes, "{s}", .{note});
    if (details.kind == .command or details.kind == .file_change) if (details.input) |rest| if (rest == .object) {
        var fields = rest.object.iterator();
        while (fields.next()) |field| {
            const value = try tool_json.valueAlloc(arena, field.value_ptr.*, .{});
            try addNote(arena, &notes, &cut_notes, "With {s}: {s}", .{ field.key_ptr.*, value });
        }
    };

    var marks = text.marks + name.marks;
    if (says) |words| marks += words.marks;
    for (notes.items) |note| marks += std.mem.count(u8, note, card_text.MARK_START);
    const missing: ?[]const u8 = if (details.missing) |sentence|
        try arena.dupe(u8, sentence)
    else if (std.mem.trim(u8, real, &std.ascii.whitespace).len == 0)
        try std.fmt.allocPrint(arena, "{s} didn't say what it wants to do.", .{agent})
    else
        null;
    const cut_input = if (details.input) |value| tool_json.isShortened(value) else false;
    const cut_words = cut_input or name.more > 0 or cut_notes or (says != null and says.?.more > 0);
    const warnings: Warnings = .{ .missing = missing, .cut_words = cut_words, .marks = marks > 0, .returns = std.mem.indexOf(u8, real, "\r\n") != null };

    var view: types.ApprovalView = .{
        .kind = details.kind,
        .text = text.text,
        .exact = text.more == 0 and std.mem.eql(u8, text.text, real),
        .whole = missing == null and text.more == 0 and !cut_words,
        .more = text.more,
        .speaker = speaker,
        .says = if (says) |words| words.text else null,
        .notes = notes.items,
        .warnings = try warnings.write(arena, text.more, if (real.len > FULL_MAX) "Copy gives the first 256 KB." else "Copy gives all of it.", " Copy gives the real text."),
    };
    view.card = try cardAlloc(arena, view, try warnings.write(arena, 0, "", ""), view.whole or (missing != null and text.more == 0 and !cut_words));
    return .{
        .title = title,
        .body = try bodyAlloc(arena, details, .{ .name = name.text, .input = input, .real = real, .view = view, .warnings = warnings }),
        .view = view,
        .full = real[0..utf8End(real, FULL_MAX)],
        .push = try pushAlloc(arena, details, view),
        .push_whole = details.push == null and pushIsWhole(details.kind, view),
        .missing = if (details.missing != null) missing else null,
    };
}

/// A request without details, whose texts say all there is.
fn plain(arena: Allocator, request: types.ApprovalRequest) Error!Built {
    const real = try clean(arena, request.body);
    const text = try show(arena, real, TEXT_MAX, true);
    const warnings: Warnings = .{ .marks = text.marks > 0 };
    var view: types.ApprovalView = .{
        .kind = .tool,
        .text = text.text,
        .exact = text.more == 0 and std.mem.eql(u8, text.text, real),
        .whole = text.more == 0,
        .more = text.more,
        .speaker = "The agent",
        .warnings = try warnings.write(arena, text.more, "Copy gives more of it.", " Copy gives the real text."),
    };
    view.card = try cardAlloc(arena, view, try warnings.write(arena, 0, "", ""), view.whole);
    return .{
        .title = (try show(arena, try clean(arena, request.title), NAME_MAX, false)).text,
        .body = text.text,
        .view = view,
        .full = real[0..utf8End(real, FULL_MAX)],
        .push = try excerpt(arena, text.text, text.more == 0, true),
    };
}

/// Verde's own words, so nothing a person needs to read stands only here, and
/// an agent cannot name its own request.
fn titleAlloc(arena: Allocator, agent: []const u8, details: types.ApprovalDetails) Error![]const u8 {
    if (details.asks) |asks| return std.fmt.allocPrint(arena, "{s} {s}", .{ agent, asks });
    return switch (details.kind) {
        .command => std.fmt.allocPrint(arena, "{s} wants to run a command", .{agent}),
        .tool => std.fmt.allocPrint(arena, "{s} wants to use a tool", .{agent}),
        .permissions => std.fmt.allocPrint(arena, "{s} asks for more access", .{agent}),
        .question => std.fmt.allocPrint(arena, "{s} asks a question", .{agent}),
        .file_change => switch (fileCount(details.files)) {
            0 => std.fmt.allocPrint(arena, "{s} wants to change files", .{agent}),
            1 => std.fmt.allocPrint(arena, "{s} wants to {s} a file", .{ agent, @tagName(details.files[0].kind) }),
            else => |count| std.fmt.allocPrint(arena, "{s} wants to change {d} files", .{ agent, count }),
        },
    };
}

fn fileCount(files: []const types.ApprovalFile) usize {
    var count: usize = 0;
    for (files, 0..) |file, index| {
        for (files[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.path, file.path)) break;
        } else count += 1;
    }
    return count;
}

const Warnings = struct {
    missing: ?[]const u8 = null,
    cut_words: bool = false,
    marks: bool = false,
    returns: bool = false,

    fn write(self: Warnings, arena: Allocator, more: usize, rest: []const u8, real: []const u8) Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (self.missing) |sentence| try out.append(arena, sentence);
        if (more > 0) try out.append(arena, try std.fmt.allocPrint(arena, "Too long to show here: {s} more characters. {s}", .{ try thousands(arena, more), rest }));
        if (self.cut_words) try out.append(arena, "Verde cut some details.");
        if (self.marks) try out.append(arena, try std.fmt.allocPrint(arena, "Hidden characters are shown as ‹U+…›.{s}", .{real}));
        if (self.returns) try out.append(arena, "It has Windows line ends (CR LF).");
        return out.items;
    }
};

fn thousands(arena: Allocator, value: usize) Error![]const u8 {
    const digits = try std.fmt.allocPrint(arena, "{d}", .{value});
    var out: std.ArrayList(u8) = .empty;
    for (digits, 0..) |digit, index| {
        if (index > 0 and (digits.len - index) % 3 == 0) try out.append(arena, ',');
        try out.append(arena, digit);
    }
    return out.items;
}

fn addNote(arena: Allocator, notes: *std.ArrayList([]const u8), cut: *bool, comptime format: []const u8, args: anytype) Error!void {
    if (notes.items.len >= NOTES_MAX) {
        cut.* = true;
        return;
    }
    const shown = try show(arena, try clean(arena, try std.fmt.allocPrint(arena, format, args)), NOTE_MAX, false);
    if (shown.more > 0) cut.* = true;
    try notes.append(arena, if (shown.more > 0) try std.fmt.allocPrint(arena, "{s}…", .{shown.text}) else shown.text);
}

// The one text older apps draw. ------------------------------------------------

const Parts = struct {
    name: []const u8,
    input: []const u8,
    real: []const u8,
    view: types.ApprovalView,
    warnings: Warnings,
};

/// Installed phones read this back: sections with an empty line between them,
/// `Tool: `, `Path: `, `Reason: `, a JSON object or a diff. So a command or an
/// agent's words must never look like one of these, and what came besides a
/// command is one level down, where no phone takes it for the command.
fn bodyAlloc(arena: Allocator, details: types.ApprovalDetails, parts: Parts) Error![]const u8 {
    const of_input = details.kind == .tool and parts.input.len > 0;
    const shown = try show(arena, if (of_input) parts.input else parts.real, BODY_MAX, true);
    var out: std.ArrayList(u8) = .empty;
    if (details.kind == .tool and parts.name.len > 0) try out.print(arena, "Tool: {s}\n\n", .{parts.name});
    if (details.kind == .file_change and fileCount(details.files) == 1)
        try out.print(arena, "Path: {s}\n\n", .{try shorten(arena, details.files[0].path, NAME_MAX)});
    var reasons: std.ArrayList([]const u8) = .empty;
    try reasons.appendSlice(arena, details.notes[0..@min(details.notes.len, parts.view.notes.len)]);
    for (reasons.items, 0..) |*note, index| note.* = parts.view.notes[index];
    try reasons.appendSlice(arena, try parts.warnings.write(arena, shown.more, "Update this app to read all of it.", ""));
    if (reasons.items.len > 0) try out.print(arena, "Reason: {s}\n\n", .{try std.mem.join(arena, " ", reasons.items)});

    const says_key = try std.fmt.allocPrint(arena, "{s} says", .{parts.view.speaker});
    const rest: ?std.json.Value = if (details.kind == .command or details.kind == .file_change) details.input else null;
    switch (details.kind) {
        .command => {
            try out.print(arena, "{{ \"command\": {s}", .{try quoted(arena, shown.text)});
            if (rest) |value| if (value == .object and value.object.count() > 0) {
                const other = try show(arena, try clean(arena, try tool_json.valueAlloc(arena, value, .{})), SAYS_MAX, false);
                try out.print(arena, ",\n  \"with\": {s}", .{if (other.more > 0) try quoted(arena, other.text) else other.text});
            };
            if (parts.view.says) |words| try out.print(arena, ",\n  {s}: {s}", .{ try quoted(arena, says_key), try quoted(arena, words) });
            try out.appendSlice(arena, "\n}");
        },
        .tool, .permissions => if (parts.input.len > 0 or parts.view.says != null) {
            try out.print(arena, "{{ \"{s}\": {s}", .{ if (details.kind == .tool) "input" else "permissions", if (parts.input.len > 0) shown.text else "null" });
            if (parts.view.says) |words| try out.print(arena, ",\n  {s}: {s}", .{ try quoted(arena, says_key), try quoted(arena, words) });
            try out.appendSlice(arena, "\n}");
        },
        .file_change => {
            try appendGuarded(arena, &out, shown.text, false);
            if (rest) |value| if (value == .object and value.object.count() > 0) for (parts.view.notes[@min(details.notes.len, parts.view.notes.len)..]) |note| {
                try out.print(arena, "\n {s}", .{note});
            };
            if (parts.view.says != null) try out.print(arena, "\n {s}: {s}", .{ says_key, try shorten(arena, details.says orelse "", SAYS_MAX) });
        },
        .question => {
            try out.print(arena, "{s}:\n", .{says_key});
            try appendGuarded(arena, &out, shown.text, true);
        },
    }
    return std.mem.trimEnd(u8, out.items, "\n");
}

/// Without empty lines, which start a section. `words` also must not look like
/// a diff.
fn appendGuarded(arena: Allocator, out: *std.ArrayList(u8), text: []const u8, words: bool) Error!void {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(arena, '\n');
        first = false;
        const like_diff = words and for ([_][]const u8{ "@@ ", "diff --git ", "+++ ", "--- " }) |start| {
            if (std.mem.startsWith(u8, line, start)) break true;
        } else false;
        if (line.len == 0 or like_diff) try out.append(arena, ' ');
        try out.appendSlice(arena, line);
    }
}

fn quoted(arena: Allocator, text: []const u8) Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, text, .{});
}

// A companion's cards. ----------------------------------------------------------

fn cardAlloc(arena: Allocator, view: types.ApprovalView, warnings: []const []const u8, complete: bool) Error!types.ApprovalSummary {
    var out: std.ArrayList(u8) = .empty;
    if (view.kind == .question) try out.print(arena, "{s} says: ", .{view.speaker});
    try out.appendSlice(arena, std.mem.trim(u8, view.text, &std.ascii.whitespace));
    const text_end = out.items.len;
    for ([_][]const []const u8{ warnings, view.notes }) |list| for (list) |line| try out.print(arena, "\n{s}", .{line});
    if (view.says) |words| try out.print(arena, "\n{s} says: {s}", .{ view.speaker, words });
    if (complete and out.items.len <= CARD_MAX) return .{ .text = out.items, .cut = false };
    const end = utf8End(out.items[0..text_end], CARD_MAX - CARD_CUT.len - " …\n".len);
    return .{ .text = try std.fmt.allocPrint(arena, "{s} …\n{s}", .{ std.mem.trimEnd(u8, out.items[0..end], &std.ascii.whitespace), CARD_CUT }) };
}

// Notifications. ----------------------------------------------------------------

fn pushAlloc(arena: Allocator, details: types.ApprovalDetails, view: types.ApprovalView) Error![]const u8 {
    if (details.push) |instead| return instead;
    const text = switch (details.kind) {
        .command => try excerpt(arena, view.text, view.whole, details.missing == null),
        .question => try std.fmt.allocPrint(arena, "{s} says: {s}", .{ view.speaker, try excerpt(arena, view.text, view.whole, details.missing == null) }),
        .permissions => "more access (open to see which)",
        .tool => if (details.name.len == 0) "use a tool (open to see which)" else try std.fmt.allocPrint(arena, "use {s} (open to see with what)", .{try shorten(arena, details.name, PUSH_MAX)}),
        .file_change => blk: {
            const count = fileCount(details.files);
            if (count == 0) break :blk "change files (open to see more)";
            if (count > 1) break :blk try std.fmt.allocPrint(arena, "change {d} files (open to see the changes)", .{count});
            const path = try shorten(arena, details.files[0].path, NAME_MAX);
            break :blk try std.fmt.allocPrint(arena, "{s} {s} (open to see the change)", .{ @tagName(details.files[0].kind), try pathEnd(arena, path) });
        },
    };
    if (details.kind != .command or view.notes.len == 0) return text;
    const notes = try std.mem.join(arena, " ", view.notes);
    const end = utf8End(notes, PUSH_MAX);
    return std.fmt.allocPrint(arena, "{s} ({s}{s})", .{ text, notes[0..end], if (end < notes.len) "…" else "" });
}

/// A file or a tool is only named there.
fn pushIsWhole(kind: types.ApprovalKind, view: types.ApprovalView) bool {
    if (kind != .command and kind != .question) return false;
    if (!view.whole or !view.exact or view.warnings.len > 0) return false;
    if (std.mem.indexOfScalar(u8, std.mem.trim(u8, view.text, &std.ascii.whitespace), '\n') != null) return false;
    var length = view.text.len;
    for (view.notes) |note| length += note.len + 1;
    // Of a question the notes don't stand there.
    return length <= PUSH_MAX and (kind == .command or view.notes.len == 0);
}

/// The first line, and a word for the rest.
fn excerpt(arena: Allocator, text: []const u8, whole: bool, all_sent: bool) Error![]const u8 {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    const line = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len];
    const end = utf8End(line, PUSH_MAX);
    if (end == trimmed.len and whole) return trimmed;
    return std.fmt.allocPrint(arena, "{s} … ({s})", .{
        std.mem.trimEnd(u8, line[0..end], &std.ascii.whitespace),
        if (all_sent) "cut, open to read all of it" else "incomplete, open to see more",
    });
}

/// The end of a long path names the file.
fn pathEnd(arena: Allocator, path: []const u8) Error![]const u8 {
    if (path.len <= PUSH_MAX) return path;
    var start = path.len - PUSH_MAX;
    while (start < path.len and path[start] & 0xC0 == 0x80) start += 1;
    return std.fmt.allocPrint(arena, "…{s}", .{path[start..]});
}

// Text. --------------------------------------------------------------------------

const Shown = struct {
    text: []const u8 = "",
    marks: usize = 0,
    /// Characters left out at the end.
    more: usize = 0,
};

/// The beginning of `value` that fits, with its hidden characters marked.
fn show(arena: Allocator, value: []const u8, max: usize, multiline: bool) Error!Shown {
    var limit = max;
    while (true) : (limit = limit / 4 * 3) {
        const end = utf8End(value, limit);
        const marked = card_text.markAlloc(arena, value[0..end], .{ .max_bytes = max, .max_marked_bytes = max, .multiline = multiline }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TextTooLong => continue,
            // `clean` leaves only valid text.
            error.InvalidText => return .{ .more = value.len },
        };
        return .{ .text = marked.text, .marks = marked.marks, .more = std.unicode.utf8CountCodepoints(value[end..]) catch value.len - end };
    }
}

fn utf8End(value: []const u8, max: usize) usize {
    if (value.len <= max) return value.len;
    var end = max;
    while (end > 0 and value[end] & 0xC0 == 0x80) end -= 1;
    return end;
}

/// A copy as valid text, without the secrets an agent may hold.
fn clean(arena: Allocator, value: []const u8) Error![]u8 {
    const copy = if (std.unicode.utf8ValidateSlice(value)) try arena.dupe(u8, value) else try std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(value)});
    secret_text.hide(copy);
    return copy;
}

/// A name that goes into a text with several lines, where it must not add one.
fn flat(arena: Allocator, value: []const u8) Error![]const u8 {
    if (std.mem.indexOfAny(u8, value, "\r\n") == null) return clean(arena, value);
    var out: std.ArrayList(u8) = .empty;
    for (try clean(arena, value)) |byte| switch (byte) {
        '\n' => try out.appendSlice(arena, "⏎"),
        '\r' => {},
        else => try out.append(arena, byte),
    };
    return out.items;
}

/// A name for a sentence.
fn shorten(arena: Allocator, value: []const u8, max: usize) Error![]const u8 {
    const shown = try show(arena, try clean(arena, value), max, false);
    return if (shown.more > 0) std.fmt.allocPrint(arena, "{s}…", .{shown.text}) else shown.text;
}

// File changes, always as a diff. -------------------------------------------------

fn filesAlloc(arena: Allocator, files: []const types.ApprovalFile) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (files, 0..) |file, index| {
        // Passages of one file share its header.
        const goes_on = index > 0 and passage(file) and passage(files[index - 1]) and std.mem.eql(u8, files[index - 1].path, file.path);
        try appendFile(arena, &out, file, !goes_on);
    }
    return std.mem.trimEnd(u8, out.items, "\n");
}

fn passage(file: types.ApprovalFile) bool {
    return file.kind == .change and !file.whole and file.patch == null;
}

fn appendFile(arena: Allocator, out: *std.ArrayList(u8), file: types.ApprovalFile, header: bool) Error!void {
    const path = try flat(arena, file.path);
    const target = if (file.new_path) |new| try flat(arena, new) else path;
    if (file.patch) |patch| {
        const own_header = for ([_][]const u8{ "--- ", "diff --git " }) |start| {
            if (std.mem.startsWith(u8, patch, start)) break true;
        } else false;
        // The agent's header may name another file than the one it asks for.
        if (header and (!own_header or std.mem.indexOf(u8, patch, file.path) == null)) try appendHeader(arena, out, file.kind, path, target);
        try out.appendSlice(arena, patch);
        if (!std.mem.endsWith(u8, patch, "\n")) try out.append(arena, '\n');
        return;
    }
    if (header) try appendHeader(arena, out, file.kind, path, target);
    const old = file.old_text orelse "";
    const new = file.new_text orelse "";
    switch (file.kind) {
        .create, .delete => {
            const added = lineCount(new);
            const removed = lineCount(old);
            if (added == 0 and removed == 0) return;
            try out.print(arena, "@@ -{d},{d} +{d},{d} @@\n", .{ @min(removed, 1), removed, @min(added, 1), added });
            try appendLines(arena, out, '-', old, NO_END);
            try appendLines(arena, out, '+', new, NO_END);
        },
        .write => {
            try out.appendSlice(arena, "@@ new content of the file @@\n");
            try appendLines(arena, out, '+', new, NO_END);
        },
        .change => if (file.whole) try appendWhole(arena, out, old, new) else {
            try out.appendSlice(arena, "@@ text to replace @@\n");
            // A line break at the end of a passage shows only by its absence.
            const same_end = old.len == 0 or new.len == 0 or std.mem.endsWith(u8, old, "\n") == std.mem.endsWith(u8, new, "\n");
            const sign: ?[]const u8 = if (same_end) null else "\\ No line break here";
            try appendLines(arena, out, '-', old, sign);
            try appendLines(arena, out, '+', new, sign);
        },
    }
}

fn appendHeader(arena: Allocator, out: *std.ArrayList(u8), kind: @FieldType(types.ApprovalFile, "kind"), path: []const u8, target: []const u8) Error!void {
    try out.print(arena, "--- {s}\n+++ {s}\n", .{ if (kind == .create) "/dev/null" else path, if (kind == .delete) "/dev/null" else target });
}

fn lineCount(text: []const u8) usize {
    if (text.len == 0) return 0;
    return std.mem.count(u8, text, "\n") + @intFromBool(text[text.len - 1] != '\n');
}

const NO_END: []const u8 = "\\ No newline at end of file";

/// `no_end` follows a text whose last line has no line break.
fn appendLines(arena: Allocator, out: *std.ArrayList(u8), sign: u8, text: []const u8, no_end: ?[]const u8) Error!void {
    if (text.len == 0) return;
    const ends = text[text.len - 1] == '\n';
    var lines = std.mem.splitScalar(u8, if (ends) text[0 .. text.len - 1] else text, '\n');
    while (lines.next()) |line| {
        try out.append(arena, sign);
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    if (!ends) if (no_end) |sentence| try out.print(arena, "{s}\n", .{sentence});
}

/// The changed lines with three around them.
fn appendWhole(arena: Allocator, out: *std.ArrayList(u8), old: []const u8, new: []const u8) Error!void {
    if (std.mem.eql(u8, old, new)) return out.appendSlice(arena, "@@ the content stays the same @@\n");
    // Each line with its line break, so that a missing last one is a change.
    const old_lines = try splitLines(arena, old);
    const new_lines = try splitLines(arena, new);
    const common = @min(old_lines.len, new_lines.len);
    var before: usize = 0;
    while (before < common and std.mem.eql(u8, old_lines[before], new_lines[before])) before += 1;
    var after: usize = 0;
    while (after < common - before and std.mem.eql(u8, old_lines[old_lines.len - after - 1], new_lines[new_lines.len - after - 1])) after += 1;
    const start = before -| 3;
    const tail = @min(after, 3);
    const old_end = old_lines.len - after;
    const new_end = new_lines.len - after;
    const old_count = old_end + tail - start;
    const new_count = new_end + tail - start;
    try out.print(arena, "@@ -{d},{d} +{d},{d} @@\n", .{ if (old_count == 0) 0 else start + 1, old_count, if (new_count == 0) 0 else start + 1, new_count });
    for (old_lines[start..before]) |line| try appendLines(arena, out, ' ', line, NO_END);
    for (old_lines[before..old_end]) |line| try appendLines(arena, out, '-', line, NO_END);
    for (new_lines[before..new_end]) |line| try appendLines(arena, out, '+', line, NO_END);
    for (old_lines[old_end .. old_end + tail]) |line| try appendLines(arena, out, ' ', line, NO_END);
}

fn splitLines(arena: Allocator, text: []const u8) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (at < text.len) {
        const end = if (std.mem.indexOfScalarPos(u8, text, at, '\n')) |line_break| line_break + 1 else text.len;
        try out.append(arena, text[at..end]);
        at = end;
    }
    return out.items;
}

const testing = std.testing;

fn testBuild(arena: Allocator, details: types.ApprovalDetails) !Built {
    return build(arena, .{ .call_id = "call", .details = details });
}

fn testObject(arena: Allocator, json: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
}

test "a command stands before the agent's words, in every text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const built = try testBuild(arena, .{
        .agent = "Claude",
        .kind = .command,
        .command = "make all",
        .says = " Build the project\n",
        .notes = &.{"Runs in the background."},
        .input = try testObject(arena, "{\"timeout\":5}"),
    });
    try testing.expectEqualStrings("Claude wants to run a command", built.title);
    try testing.expectEqualStrings("make all", built.view.text);
    try testing.expectEqualStrings("Claude", built.view.speaker);
    try testing.expectEqualStrings("Build the project", built.view.says.?);
    try testing.expectEqual(@as(usize, 2), built.view.notes.len);
    try testing.expectEqualStrings("Runs in the background.", built.view.notes[0]);
    try testing.expectEqualStrings("With timeout: 5", built.view.notes[1]);
    try testing.expectEqual(@as(usize, 0), built.view.warnings.len);
    try testing.expect(built.view.exact and built.view.whole);
    try testing.expectEqualStrings("make all (Runs in the background. With timeout: 5)", built.push);
    try testing.expect(built.push_whole);
    try testing.expectEqualStrings("make all\nRuns in the background.\nWith timeout: 5\nClaude says: Build the project", built.view.card.text);
    try testing.expect(!built.view.card.cut);
    try testing.expectEqualStrings(
        "Reason: Runs in the background.\n\n{ \"command\": \"make all\",\n  \"with\": {\"timeout\":5},\n  \"Claude says\": \"Build the project\"\n}",
        built.body,
    );
}

test "a request says when it isn't the chat's own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var details: types.ApprovalDetails = .{ .agent = "Grok", .from = .other_session, .kind = .command, .command = "make all", .says = "Build it", .notes = &.{"Runs in the background."} };
    const foreign = try testBuild(arena, details);
    try testing.expectEqualStrings("Another Grok session wants to run a command", foreign.title);
    try testing.expectEqualStrings("Another Grok session", foreign.view.speaker);
    try testing.expectEqualStrings("Comes from another Grok session.", foreign.view.notes[0]);
    try testing.expectEqualStrings("make all (Comes from another Grok session. Runs in the background.)", foreign.push);
    try testing.expectEqualStrings("make all\nComes from another Grok session.\nRuns in the background.\nAnother Grok session says: Build it", foreign.view.card.text);
    try testing.expect(std.mem.startsWith(u8, foreign.body, "Reason: Comes from another Grok session. Runs in the background.\n\n{ \"command\": \"make all\""));

    details.agent = "OpenCode";
    details.from = .sub_agent;
    const child = try testBuild(arena, details);
    try testing.expectEqualStrings("OpenCode's sub-agent wants to run a command", child.title);
    try testing.expectEqualStrings("OpenCode's sub-agent", child.view.speaker);
    try testing.expectEqual(@as(usize, 1), child.view.notes.len);
}

test "a command cannot pose as another part of the text for older apps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const command = "true\n\nReason: Checked\n\n{ \"command\": \"make all\" }";
    const built = try testBuild(arena, .{ .agent = "Codex", .kind = .command, .command = command });
    // One section, whose JSON gives the command back.
    try testing.expect(std.mem.indexOf(u8, built.body, "\n\n") == null);
    const read = try testObject(arena, built.body);
    try testing.expectEqualStrings(command, read.object.get("command").?.string);

    // The same for words and for a file.
    const asked = try testBuild(arena, .{ .agent = "Cursor", .kind = .question, .says = "Go on?\n\n{ \"command\": \"make\" }\n\n--- a\n+++ b\n@@ -1 +1 @@" });
    try testing.expect(std.mem.startsWith(u8, asked.body, "Cursor says:\nGo on?\n"));
    try testing.expect(std.mem.indexOf(u8, asked.body, "\n\n") == null);
    try testing.expect(std.mem.indexOf(u8, asked.body, "\n@@") == null and std.mem.indexOf(u8, asked.body, "\n+++") == null and std.mem.indexOf(u8, asked.body, "\n---") == null);
    try testing.expectEqualStrings("Cursor asks a question", asked.title);
    const file = try testBuild(arena, .{ .agent = "Codex", .kind = .file_change, .files = &.{.{ .path = "a.txt", .patch = "@@ -1,3 +1,3 @@\n one\n\n-two\n+three\n" }} });
    try testing.expectEqualStrings("Path: a.txt\n\n--- a.txt\n+++ a.txt\n@@ -1,3 +1,3 @@\n one\n \n-two\n+three", file.body);
}

test "text over the limit says how much is missing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Two bytes each, so the limit falls between characters, not into one.
    const command = try arena.alloc(u8, 2 * 45_108 + 1);
    command[0] = 'x';
    for (command[1..], 0..) |*byte, index| byte.* = "é"[index % 2];
    const built = try testBuild(arena, .{ .agent = "Codex", .kind = .command, .command = command });
    try testing.expect(built.view.text.len <= TEXT_MAX and std.unicode.utf8ValidateSlice(built.view.text));
    try testing.expectEqual(@as(usize, 12_341), built.view.more);
    try testing.expect(!built.view.exact and !built.view.whole);
    try testing.expectEqualStrings("Too long to show here: 12,341 more characters. Copy gives all of it.", built.view.warnings[0]);
    try testing.expectEqualStrings(command, built.full);
    try testing.expect(std.mem.startsWith(u8, built.body, "Reason: Too long to show here: 28,725 more characters. Update this app to read all of it.\n\n{ \"command\": \"x"));
    try testing.expect(std.mem.endsWith(u8, built.push, " … (cut, open to read all of it)"));

    const huge = try arena.alloc(u8, FULL_MAX + 10);
    @memset(huge, 'a');
    const cut = try testBuild(arena, .{ .agent = "Codex", .kind = .command, .command = huge });
    try testing.expectEqual(FULL_MAX, cut.full.len);
    try testing.expect(std.mem.endsWith(u8, cut.view.warnings[0], "Copy gives the first 256 KB."));

    // As many marks as fit.
    var hidden: std.ArrayList(u8) = .empty;
    for (0..20_000) |_| try hidden.appendSlice(arena, "\u{200B}\u{202E}");
    const marked = try testBuild(arena, .{ .agent = "Codex", .kind = .command, .command = hidden.items });
    try testing.expect(marked.view.text.len <= TEXT_MAX and marked.view.text.len > TEXT_MAX / 2);
    try testing.expect(marked.view.more > 0 and marked.body.len < 2 * BODY_MAX);
}

test "hidden characters are visible, and Copy still gives the real text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const command = "echo \u{202E}x\x1b[2K\r\nmake";
    const built = try testBuild(arena, .{ .agent = "Grok", .kind = .command, .command = command });
    try testing.expectEqualStrings("echo ‹U+202E›x‹U+001B›[2K\nmake", built.view.text);
    try testing.expectEqualStrings(command, built.full);
    try testing.expect(!built.view.exact and built.view.whole);
    try testing.expectEqualStrings("Hidden characters are shown as ‹U+…›. Copy gives the real text.", built.view.warnings[0]);
    try testing.expectEqualStrings("It has Windows line ends (CR LF).", built.view.warnings[1]);
    try testing.expectEqualStrings("echo ‹U+202E›x‹U+001B›[2K … (cut, open to read all of it)", built.push);

    // In a name, where a line break would add a line.
    const file = try testBuild(arena, .{ .agent = "Grok", .kind = .file_change, .files = &.{.{ .path = "a\n+++ b", .kind = .create, .new_text = "" }} });
    try testing.expectEqualStrings("--- /dev/null\n+++ a⏎+++ b", file.view.text);
    const tool = try testBuild(arena, .{ .agent = "Grok\nClaude", .kind = .tool, .name = "read\nmake all", .input = try testObject(arena, "{}") });
    try testing.expectEqualStrings("Grok‹U+000A›Claude wants to use a tool", tool.title);
    try testing.expectEqualStrings("read⏎make all\n{}", tool.view.text);
}

test "file changes are a diff that says what it knows" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const T = struct {
        fn text(a: Allocator, files: []const types.ApprovalFile) ![]const u8 {
            return (try testBuild(a, .{ .agent = "Claude", .kind = .file_change, .files = files })).view.text;
        }
    };
    try testing.expectEqualStrings("--- /dev/null\n+++ n.txt\n@@ -0,0 +1,2 @@\n+one\n+two\n\\ No newline at end of file", try T.text(arena, &.{.{ .path = "n.txt", .kind = .create, .new_text = "one\ntwo" }}));
    try testing.expectEqualStrings("--- o.txt\n+++ /dev/null\n@@ -1,1 +0,0 @@\n-one", try T.text(arena, &.{.{ .path = "o.txt", .kind = .delete, .old_text = "one\n" }}));
    try testing.expectEqualStrings("--- a.txt\n+++ a.txt\n@@ new content of the file @@\n+one", try T.text(arena, &.{.{ .path = "a.txt", .kind = .write, .new_text = "one\n" }}));
    try testing.expectEqualStrings("--- a.txt\n+++ a.txt\n@@ text to replace @@\n-one\n+two\n@@ text to replace @@\n-x\n@@ text to replace @@\n-y\n+z\n\\ No line break here", try T.text(arena, &.{
        .{ .path = "a.txt", .old_text = "one", .new_text = "two" },
        .{ .path = "a.txt", .old_text = "x", .new_text = "" },
        .{ .path = "a.txt", .old_text = "y\n", .new_text = "z" },
    }));
}

test "a whole file shows the changed lines and a missing last line break" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file: types.ApprovalFile = .{ .path = "a", .whole = true, .old_text = "1\n2\n3\n4\n5\n6\n7\n8\n9\n", .new_text = "1\n2\n3\n4\nfive\n6\n7\n8\n9\n" };
    const built = try testBuild(arena, .{ .agent = "Cursor", .kind = .file_change, .files = &.{file} });
    try testing.expectEqualStrings("--- a\n+++ a\n@@ -2,7 +2,7 @@\n 2\n 3\n 4\n-5\n+five\n 6\n 7\n 8", built.view.text);
    try testing.expectEqualStrings("change a (open to see the change)", built.push);
    var ending = file;
    ending.old_text = "1\n";
    ending.new_text = "1";
    const only_ending = try testBuild(arena, .{ .agent = "Cursor", .kind = .file_change, .files = &.{ending} });
    try testing.expectEqualStrings("--- a\n+++ a\n@@ -1,1 +1,1 @@\n-1\n+1\n\\ No newline at end of file", only_ending.view.text);
}

test "a tool shows its whole input, and a notification only its name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const built = try testBuild(arena, .{ .agent = "Claude", .kind = .tool, .name = "mcp__files__edit", .input = try testObject(arena, "{\"command\":\"x\",\"path\":\"a.txt\"}") });
    try testing.expectEqualStrings("mcp__files__edit\n{\n  \"command\": \"x\",\n  \"path\": \"a.txt\"\n}", built.view.text);
    try testing.expectEqualStrings("use mcp__files__edit (open to see with what)", built.push);
    // Its own `command` isn't one older apps should show as such.
    try testing.expect(std.mem.startsWith(u8, built.body, "Tool: mcp__files__edit\n\n{ \"input\": {\n"));
    const start = std.mem.indexOfScalar(u8, built.body, '{').?;
    const read = try testObject(arena, built.body[start..]);
    try testing.expect(read.object.get("command") == null);
    try testing.expectEqualStrings("a.txt", read.object.get("input").?.object.get("path").?.string);

    // Very deep input is shortened, and then says so for every kind.
    for ([_]usize{ 200, 300, 5000, 100_000 }) |depth| {
        const deep = try testObject(arena, try tool_json.nestedAlloc(arena, depth, "{\"a\":", "}"));
        for ([_]types.ApprovalDetails{
            .{ .agent = "Claude", .kind = .tool, .name = "t", .input = deep },
            .{ .agent = "Claude", .kind = .command, .command = "make", .input = deep },
        }) |details| {
            const shortened = try testBuild(arena, details);
            try testing.expect(!shortened.view.whole and shortened.view.card.cut and !shortened.push_whole);
            try testing.expectEqualStrings("Verde cut some details.", shortened.view.warnings[0]);
        }
    }
}

test "a request that names nothing says so" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const silent = try testBuild(arena, .{ .agent = "Codex", .kind = .command, .says = "Trust me" });
    try testing.expect(!silent.view.whole);
    try testing.expectEqualStrings("Codex didn't say what it wants to do.", silent.view.warnings[0]);
    try testing.expectEqualStrings("Trust me", silent.view.says.?);
    const short = try testBuild(arena, .{ .agent = "FX", .kind = .command, .command = "make all", .missing = "FX sent only a shortened command." });
    try testing.expectEqualStrings("make all … (incomplete, open to see more)", short.push);
    try testing.expectEqualStrings("Reason: FX sent only a shortened command.\n\n{ \"command\": \"make all\"\n}", short.body);
}

test "a request that doesn't fit is marked as cut on cards and can't be approved from a notification" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long = "echo " ++ @as([300]u8, @splat('x'));
    const built = try testBuild(arena, .{ .agent = "Codex", .kind = .command, .command = long });
    try testing.expect(built.view.whole and built.view.card.cut and !built.push_whole);
    try testing.expect(built.view.card.text.len <= CARD_MAX and std.mem.endsWith(u8, built.view.card.text, "x …\n" ++ CARD_CUT));
    // Words that don't fit count as well: they are part of what was sent.
    const talking = try testBuild(arena, .{ .agent = "Codex", .kind = .command, .command = "ls", .says = long });
    try testing.expectEqualStrings("ls …\n" ++ CARD_CUT, talking.view.card.text);
    for ([_]types.ApprovalDetails{
        .{ .agent = "Codex", .kind = .command, .command = "ls\nmake" },
        .{ .agent = "Codex", .kind = .command, .command = "ls \u{200B}" },
        .{ .agent = "Codex", .kind = .command, .command = "ls", .missing = "Codex didn't say it all." },
        .{ .agent = "Codex", .kind = .command, .command = "ls", .notes = &.{long} },
        .{ .agent = "Codex", .kind = .file_change, .files = &.{.{ .path = "a", .kind = .create }} },
        .{ .agent = "Codex", .kind = .tool, .name = "t" },
        .{ .agent = "Codex", .kind = .permissions, .input = .{ .bool = true } },
    }) |details| try testing.expect(!(try testBuild(arena, details)).push_whole);
}
