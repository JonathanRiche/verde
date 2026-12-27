//! Which skills one finished tool call opened ("🧩 Using skill: X" chips).
//!
//! Pure: the daemon folds a call's events into one `Call`, asks here, then
//! checks the returned paths against the host's files. A use is a read of
//! `<name>/SKILL.md` (a read tool or a shell command that prints the file) or
//! the provider's own skill tool. Text that only mentions SKILL.md, searches,
//! listings and writes are not uses. When a command cannot be followed with
//! confidence it yields nothing.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const FILE_NAME = "SKILL.md";
/// More uses than this in one call reads as a sweep over a skill library.
pub const MAX_USES_PER_CALL: usize = 8;
/// Commands longer than this are not analysed.
const MAX_COMMAND_BYTES: usize = 64 * 1024;
/// Part of a skill tool's result scanned for the skill's folder.
const MAX_RESULT_SCAN_BYTES: usize = 512 * 1024;
const MAX_SHELL_DEPTH: usize = 4;

/// One tool call, folded over its events in order. Strings are borrowed.
pub const Call = struct {
    kind: ?[]const u8 = null,
    status: ?[]const u8 = null,
    title: []const u8 = "",
    input: ?[]const u8 = null,
    output: ?[]const u8 = null,
    error_text: ?[]const u8 = null,
    locations: ?[]const u8 = null,

    /// Same rule as the transcript reducer: a later non-empty title and every
    /// field an event carries replace what came before.
    pub fn merge(self: *Call, update: Call) void {
        if (trim(update.title).len > 0) self.title = update.title;
        inline for (.{ "kind", "status", "input", "output", "error_text", "locations" }) |field| {
            if (@field(update, field)) |value| @field(self, field) = value;
        }
    }
};

/// Where the call ran.
pub const Env = struct {
    /// Absolute working directory of the turn, "" when unknown.
    cwd: []const u8 = "",
    /// Absolute home folder, "" when unknown.
    home: []const u8 = "",
};

pub const Source = enum {
    /// SKILL.md was read as a file.
    read,
    /// The provider's own skill tool ran.
    call,
};

pub const Use = struct {
    /// Folder name for a read, the provider's skill name for a skill call.
    name: []const u8,
    /// Absolute path of SKILL.md, "" when a skill call did not say.
    path: []const u8,
    source: Source,
    /// `path` holds unquoted shell wildcards the host still has to expand.
    glob: bool = false,
};

/// Cheap test on raw text (JSON-encoded or not): false means the call cannot
/// hold a use, so nothing needs parsing.
pub fn mayMatch(title: []const u8, texts: []const []const u8) bool {
    if (titleNamesSkillTool(title)) return true;
    for (texts) |text| if (std.mem.indexOf(u8, text, FILE_NAME) != null) return true;
    return false;
}

/// The skills a finished call opened, without duplicates. Results live in
/// `arena`. Empty for a call that did not end successfully.
pub fn detect(arena: Allocator, call: Call, env: Env) Allocator.Error![]const Use {
    if (!std.mem.eql(u8, call.status orelse "", "completed")) return &.{};
    if (call.error_text) |text| if (trim(text).len > 0) return &.{};

    var uses: std.ArrayList(Use) = .empty;
    const kind = call.kind orelse "";
    const input = try parseJson(arena, call.input);
    if (try skillCall(arena, call, input, env)) |found| {
        if (found.name.len > 0) try uses.append(arena, found);
    } else if (std.mem.eql(u8, kind, "read")) {
        try readTool(arena, call, input, env, &uses);
    } else if (std.mem.eql(u8, kind, "execute")) {
        try shellTool(arena, call, input, env, &uses);
    }
    return if (uses.items.len > MAX_USES_PER_CALL) &.{} else uses.items;
}

// ---- provider skill tools ------------------------------------------------------------

/// Exact tool names: Claude `Skill`, OpenCode `skill`, Muse `read_skill`.
fn titleNamesSkillTool(title_raw: []const u8) bool {
    const title = trim(title_raw);
    // Verde's Claude bridge titles the row `Skill <name>`.
    if (std.mem.startsWith(u8, title, "Skill ")) return true;
    const names = [_][]const u8{ "skill", "read_skill", "load_skill", "use_skill", "activate_skill", "open_skill" };
    for (names) |name| if (std.ascii.eqlIgnoreCase(title, name)) return true;
    return false;
}

/// Null when the call is not a skill tool. A skill tool that did not open a
/// SKILL.md comes back without a name.
fn skillCall(arena: Allocator, call: Call, input: ?std.json.Value, env: Env) Allocator.Error!?Use {
    const none: Use = .{ .name = "", .path = "", .source = .call };
    const output = clipped(call.output orelse "", MAX_RESULT_SCAN_BYTES);
    // fx opens skills through a general tool: {"open":"skill:…","kind":"skill"}.
    const via_fx = blk: {
        const value = input orelse break :blk false;
        break :blk std.mem.eql(u8, textField(value, &.{"kind"}) orelse "", "skill") and
            std.mem.startsWith(u8, textField(value, &.{"open"}) orelse "", "skill:");
    };
    if (!via_fx) {
        if (!titleNamesSkillTool(call.title)) return null;
        // A task may be titled "Skill audit": the bridge always sends `skill`.
        if (std.mem.startsWith(u8, trim(call.title), "Skill ") and
            (input == null or textField(input.?, &.{"skill"}) == null)) return null;
    }

    const tag = resultTag(output);
    if (tag) |text| {
        if (attribute(text, "status")) |status| if (!std.mem.eql(u8, status, "ok")) return none;
        if (attribute(text, "resource")) |resource| if (!std.mem.eql(u8, baseName(resource), FILE_NAME)) return none;
    }
    // The tool also serves a skill's other files.
    if (input) |value| if (textField(value, &.{ "resource", "file", "file_path", "path" })) |file| {
        if (trim(file).len > 0 and !std.mem.eql(u8, baseName(file), FILE_NAME)) return none;
    };

    var name: []const u8 = "";
    if (!via_fx) name = if (input) |value| switch (value) {
        .string => |text| text,
        else => textField(value, &.{ "skill", "name", "skill_name", "skillName", "id", "command" }) orelse "",
    } else plainName(call.input orelse "");
    if (trim(name).len == 0) if (tag) |text| if (attribute(text, "name")) |value| {
        name = value;
    };
    name = std.mem.trimStart(u8, trim(name), "/");
    // Muse marks where a skill comes from, not part of its name.
    if (std.mem.startsWith(u8, name, "bundled:")) name = name["bundled:".len..];
    if (name.len == 0 or name.len > 128 or std.mem.indexOfAny(u8, name, "\r\n") != null) return none;

    const cwd = env.cwd;
    var path = (try locationPath(arena, call.locations, cwd, env.home)) orelse "";
    if (path.len == 0) if (try resultPath(arena, output, tag, cwd, env.home)) |found| {
        path = found;
        if (path.len > 0 and !isSkillFile(path)) return none;
    };
    return .{ .name = try arena.dupe(u8, name), .path = path, .source = .call };
}

/// `<skill_content …>` (OpenCode, fx) or `<read-skill-result …>` (Muse).
fn resultTag(output: []const u8) ?[]const u8 {
    for ([_][]const u8{ "<skill_content ", "<read-skill-result " }) |open| {
        const start = std.mem.indexOf(u8, output, open) orelse continue;
        const end = std.mem.indexOfScalarPos(u8, output, start, '>') orelse continue;
        return output[start..end];
    }
    return null;
}

/// `name="value"`, also when the result is still JSON-encoded.
fn attribute(tag: []const u8, comptime name: []const u8) ?[]const u8 {
    inline for (.{ " " ++ name ++ "=\"", " " ++ name ++ "=\\\"" }) |prefix| {
        if (std.mem.indexOf(u8, tag, prefix)) |start| {
            const rest = tag[start + prefix.len ..];
            const end = std.mem.indexOfAny(u8, rest, "\\\"") orelse return null;
            return rest[0..end];
        }
    }
    return null;
}

/// SKILL.md as a skill tool's result names it.
fn resultPath(arena: Allocator, output: []const u8, tag: ?[]const u8, cwd: []const u8, home: []const u8) Allocator.Error!?[]const u8 {
    if (tag) |text| if (attribute(text, "location")) |dir| return try fileIn(arena, dir, cwd, home);
    // Muse: a `path:` line in the metadata ahead of the skill's own text.
    if (std.mem.indexOf(u8, output, "<skill-body>")) |body| {
        if (lineValue(output[0..body], "path: ", .first)) |path| return try absolute(arena, path, cwd, home);
        return null;
    }
    // OpenCode puts the folder after the skill's text, Claude before it.
    const which: Occurrence = if (tag != null) .last else .first;
    if (lineValue(output, "Base directory for this skill: ", which)) |dir| return try fileIn(arena, dir, cwd, home);
    return null;
}

const Occurrence = enum { first, last };

fn lineValue(text: []const u8, prefix: []const u8, which: Occurrence) ?[]const u8 {
    var found: ?[]const u8 = null;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, prefix)) |start| {
        from = start + prefix.len;
        // Results can arrive JSON-encoded, where the line starts after `\n`.
        const at_start = start == 0 or text[start - 1] == '\n' or std.mem.endsWith(u8, text[0..start], "\\n") or text[start - 1] == '"';
        if (!at_start) continue;
        const rest = text[from..];
        var end = std.mem.indexOfAny(u8, rest, "\r\n\"") orelse rest.len;
        if (std.mem.indexOf(u8, rest[0..end], "\\n")) |escaped| end = escaped;
        found = trim(rest[0..end]);
        if (which == .first) break;
    }
    return found;
}

fn fileIn(arena: Allocator, dir_raw: []const u8, cwd: []const u8, home: []const u8) Allocator.Error!?[]const u8 {
    const dir = (try absolute(arena, dir_raw, cwd, home)) orelse return null;
    if (isSkillFile(dir)) return dir;
    return try std.mem.concat(arena, u8, &.{ std.mem.trimEnd(u8, dir, "/\\"), "/" ++ FILE_NAME });
}

/// A bare skill name, for tools whose input is not JSON.
fn plainName(input: []const u8) []const u8 {
    const text = trim(input);
    return if (std.mem.indexOfAny(u8, text, " \t{}[]") == null) text else "";
}

// ---- read tools ----------------------------------------------------------------------

const PATH_FIELDS = [_][]const u8{ "file_path", "path", "Path", "filePath", "target_file", "absolute_path", "AbsolutePath", "uri", "file", "filename" };
const CWD_FIELDS = [_][]const u8{ "cwd", "Cwd", "workdir", "working_directory", "workingDirectory", "dir_path" };

fn readTool(arena: Allocator, call: Call, input: ?std.json.Value, env: Env, uses: *std.ArrayList(Use)) Allocator.Error!void {
    if (outputReportsFailure(arena, call.output)) return;
    var cwd = env.cwd;
    if (input) |value| if (textField(value, &CWD_FIELDS)) |dir| {
        cwd = (try absolute(arena, dir, env.cwd, env.home)) orelse env.cwd;
    };
    // The input names the file; locations and the title are for providers that
    // leave it out.
    const named: ?[]const u8 = if (input) |value| switch (value) {
        .string => |text| text,
        else => textField(value, &PATH_FIELDS),
    } else blk: {
        const text = trim(call.input orelse "");
        break :blk if (text.len > 0 and std.mem.indexOfAny(u8, text, "\r\n") == null) text else null;
    };
    if (named) |text| {
        if (try absolute(arena, text, cwd, env.home)) |path| try addRead(arena, uses, path, false);
        return;
    }
    if (try locationPath(arena, call.locations, cwd, env.home)) |path| return try addRead(arena, uses, path, false);
    const title = trim(call.title);
    if (!std.ascii.startsWithIgnoreCase(title, "read ")) return;
    const quoted = std.mem.trim(u8, title["read ".len..], " `'\"");
    if (try absolute(arena, quoted, cwd, env.home)) |path| try addRead(arena, uses, path, false);
}

/// The one SKILL.md in a `[{"path":…}]` list.
fn locationPath(arena: Allocator, locations: ?[]const u8, cwd: []const u8, home: []const u8) Allocator.Error!?[]const u8 {
    const value = (try parseJson(arena, locations)) orelse return null;
    if (value != .array) return null;
    for (value.array.items) |item| {
        const text = switch (item) {
            .string => |text| text,
            else => textField(item, &PATH_FIELDS) orelse continue,
        };
        const path = (try absolute(arena, text, cwd, home)) orelse continue;
        if (isSkillFile(path)) return path;
    }
    return null;
}

fn addRead(arena: Allocator, uses: *std.ArrayList(Use), path: []const u8, glob: bool) Allocator.Error!void {
    if (!isSkillFile(path)) return;
    for (uses.items) |use| if (std.mem.eql(u8, use.path, path)) return;
    try uses.append(arena, .{ .name = folderName(path), .path = path, .source = .read, .glob = glob });
}

// ---- shell tools ---------------------------------------------------------------------

fn shellTool(arena: Allocator, call: Call, input: ?std.json.Value, env: Env, uses: *std.ArrayList(Use)) Allocator.Error!void {
    if (outputReportsFailure(arena, call.output)) return;
    var cwd: ?[]const u8 = if (env.cwd.len > 0) env.cwd else null;
    var command: []const u8 = "";
    var argv: []const std.json.Value = &.{};
    if (input) |value| switch (value) {
        .string => |text| command = text,
        .array => |items| argv = items.items,
        .object => |object| {
            if (textField(value, &CWD_FIELDS)) |dir| cwd = try absolute(arena, dir, cwd orelse "", env.home);
            for ([_][]const u8{ "command", "cmd", "CommandLine", "commandLine", "script" }) |key| {
                switch (object.get(key) orelse continue) {
                    .string => |text| command = text,
                    .array => |items| argv = items.items,
                    else => continue,
                }
                break;
            }
        },
        else => {},
    } else command = call.input orelse "";
    // ACP agents may put the command only in the title, in backticks.
    if (command.len == 0 and argv.len == 0 and call.input == null) {
        const title = trim(call.title);
        if (title.len > 2 and title[0] == '`' and title[title.len - 1] == '`') command = title[1 .. title.len - 1];
    }
    // Codex reports the folder the command ran in ahead of its output.
    if (call.output) |output| if (std.mem.startsWith(u8, output, "CWD: ")) {
        const end = std.mem.indexOfAny(u8, output, "\r\n") orelse output.len;
        if (try absolute(arena, output["CWD: ".len..end], "", "")) |dir| cwd = dir;
    };

    var shell: Shell = .{ .arena = arena, .home = env.home, .cwd = cwd, .uses = uses };
    if (argv.len > 0) {
        var words: std.ArrayList(Word) = .empty;
        for (argv) |item| {
            if (item != .string) return;
            try words.append(arena, .{ .text = item.string });
        }
        shell.evaluate(.{ .words = words.items }, true) catch |err| return discard(err, uses);
        return;
    }
    if (command.len == 0 or command.len > MAX_COMMAND_BYTES) return;
    shell.run(command) catch |err| return discard(err, uses);
}

fn discard(err: Shell.Error, uses: *std.ArrayList(Use)) Allocator.Error!void {
    uses.clearRetainingCapacity();
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unsupported => {},
    };
}

/// A "completed" row whose result still says the command failed.
fn outputReportsFailure(arena: Allocator, output: ?[]const u8) bool {
    const text = trim(output orelse return false);
    if (std.mem.startsWith(u8, text, "CWD: ")) {
        const header = "\nExit code: ";
        const start = std.mem.indexOf(u8, text[0..@min(text.len, 8192)], header) orelse return false;
        const rest = text[start + header.len ..];
        const end = std.mem.indexOfAny(u8, rest, "\r\n") orelse rest.len;
        return !std.mem.eql(u8, trim(rest[0..end]), "0");
    }
    if (text.len == 0 or text[0] != '{' or text.len > 4 * 1024 * 1024) return false;
    const value = (parseJson(arena, text) catch return false) orelse return false;
    if (value != .object) return false;
    for ([_][]const u8{ "exit_code", "exitCode", "exit_status", "exitStatus" }) |key| {
        const code = value.object.get(key) orelse continue;
        if (code == .integer and code.integer != 0) return true;
    }
    return false;
}

const Word = struct {
    text: []const u8,
    /// Holds something only the shell knows (`$x`, `$(…)`); `text` keeps the
    /// source so a nested shell can read it again.
    dynamic: bool = false,
    glob: bool = false,
    /// Any part was quoted, so the word is not a keyword.
    quoted: bool = false,
    /// `NAME=` prefix length when the word is an assignment, else 0.
    assign: usize = 0,
};

const Command = struct {
    words: []const Word = &.{},
    /// Files given with `<`.
    stdin_files: []const Word = &.{},
    /// Standard output goes to a file, so nothing was shown.
    stdout_redirected: bool = false,
};

/// Follows a POSIX-style command line far enough to know which files it
/// prints. `error.Unsupported` drops every use of the call.
const Shell = struct {
    arena: Allocator,
    home: []const u8,
    /// Null once a `cd` could not be followed.
    cwd: ?[]const u8,
    uses: *std.ArrayList(Use),
    depth: usize = 0,

    source: []const u8 = "",
    at: usize = 0,
    vars: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    heredocs: std.ArrayList(Heredoc) = .empty,
    groups: std.ArrayList(Group) = .empty,
    /// The next `{ … }` is a function's body, which is only defined here.
    defining: bool = false,

    const Error = Allocator.Error || error{Unsupported};
    const Heredoc = struct { delimiter: []const u8, strip_tabs: bool };
    const GroupKind = enum { paren, brace, loop, branch, choice };
    const Group = struct {
        kind: GroupKind,
        cwd: ?[]const u8,
        /// Not run, or not known to run: an `else` arm, a function body.
        muted: bool,
        /// State of the pipeline the group is part of. Uses inside a muted
        /// group are dropped as each command is read.
        pipeline_start: usize,
        after_or: bool,
        in_pipe: bool,
    };
    const Separator = enum { end, next, background, and_then, or_else, pipe, open_paren, close_paren };

    fn run(self: *Shell, source: []const u8) Error!void {
        self.source = source;
        self.at = 0;
        const base_uses = self.uses.items.len;
        var pipeline_start = base_uses;
        var after_or = false;
        var in_pipe = false;
        while (true) {
            var command, const separator = try self.readCommand();
            var closed: ?Group = null;

            // Keywords in front of a command.
            while (command.words.len > 0 and !command.words[0].quoted) {
                const word = command.words[0].text;
                if (isAny(word, &.{ "then", "do", "!", "time" })) {
                    command.words = command.words[1..];
                } else if (isAny(word, &.{ "if", "while", "until", "{" })) {
                    const kind: GroupKind = if (word[0] == 'i') .branch else if (word[0] == '{') .brace else .loop;
                    try self.open(kind, pipeline_start, after_or, in_pipe, word[0] == '{' and self.defining);
                    if (word[0] == '{') self.defining = false;
                    pipeline_start = self.uses.items.len;
                    after_or = false;
                    in_pipe = false;
                    command.words = command.words[1..];
                } else if (isAny(word, &.{ "for", "select", "case" })) {
                    try self.open(if (word[0] == 'c') .choice else .loop, pipeline_start, after_or, in_pipe, word[0] == 'c');
                    pipeline_start = self.uses.items.len;
                    after_or = false;
                    in_pipe = false;
                    command.words = &.{};
                } else if (isAny(word, &.{ "else", "elif" })) {
                    if (self.groups.items.len == 0 or self.top().kind != .branch) return error.Unsupported;
                    // The first arm is taken to be the one that ran.
                    self.top().muted = true;
                    command.words = command.words[1..];
                } else if (std.mem.eql(u8, word, "function")) {
                    self.defining = true;
                    command.words = if (command.words.len > 2) command.words[2..] else &.{};
                } else if (isAny(word, &.{ "fi", "done", "}", "esac" })) {
                    const group = self.groups.pop() orelse return error.Unsupported;
                    const expected: GroupKind = switch (word[0]) {
                        'f' => .branch,
                        'd' => .loop,
                        '}' => .brace,
                        else => .choice,
                    };
                    if (group.kind != expected) return error.Unsupported;
                    closed = group;
                    command.words = &.{};
                    break;
                } else break;
            }

            if (separator == .open_paren) {
                if (command.words.len == 1 and self.closesAtOnce()) {
                    // `name() …`: the body that follows is not run here.
                    self.defining = true;
                    continue;
                }
                if (command.words.len > 0) {
                    const last = command.words[command.words.len - 1];
                    if (last.assign == 0 or last.text.len != last.assign) return error.Unsupported;
                    // `list=(a b)`
                    self.at -= 1;
                    try self.skipParens();
                    try self.vars.put(self.arena, last.text[0 .. last.assign - 1], null);
                    continue;
                }
                try self.open(.paren, pipeline_start, after_or, in_pipe, self.defining);
                self.defining = false;
                pipeline_start = self.uses.items.len;
                after_or = false;
                in_pipe = false;
                continue;
            }

            if (closed) |group| {
                pipeline_start = group.pipeline_start;
                after_or = group.after_or;
                in_pipe = group.in_pipe;
            }
            const runs = !after_or and !self.muted();
            const piped = in_pipe or separator == .pipe;
            if (closed == null and command.words.len + command.stdin_files.len > 0) {
                if (in_pipe and !viewsInput(command)) self.uses.shrinkRetainingCapacity(pipeline_start);
                const cwd = self.cwd;
                const before = self.uses.items.len;
                try self.evaluate(command, false);
                if (!runs) self.uses.shrinkRetainingCapacity(before);
                // A pipeline's parts, and a job in the background, change only
                // their own folder.
                if (piped or separator == .background) self.cwd = cwd;
                if (!runs and !eqlOptional(cwd, self.cwd)) self.cwd = null;
            } else if (closed != null and in_pipe) {
                // `… | while read x; do …` does not print what it was given.
                self.uses.shrinkRetainingCapacity(pipeline_start);
            }
            if (command.stdout_redirected) self.uses.shrinkRetainingCapacity(pipeline_start);

            switch (separator) {
                .end => {
                    if (self.groups.items.len > 0) return error.Unsupported;
                    return;
                },
                .close_paren => {
                    if (self.groups.items.len == 0) return error.Unsupported;
                    // A pattern in `case … in a)`.
                    if (self.top().kind == .choice) continue;
                    if (self.top().kind != .paren) return error.Unsupported;
                    const group = self.groups.pop().?;
                    pipeline_start = group.pipeline_start;
                    after_or = group.after_or;
                    in_pipe = group.in_pipe;
                    self.cwd = group.cwd;
                    // Redirects and what follows belong to the whole group.
                    const tail, const next = try self.readCommand();
                    if (tail.words.len > 0 or next == .open_paren) return error.Unsupported;
                    if (tail.stdout_redirected or in_pipe) self.uses.shrinkRetainingCapacity(pipeline_start);
                    if (next == .close_paren) {
                        // `( ( … ) )`: hand the outer paren back to the loop.
                        self.at -= 1;
                        continue;
                    }
                    if (next == .end) {
                        if (self.groups.items.len > 0) return error.Unsupported;
                        return;
                    }
                    advance(next, &pipeline_start, &after_or, &in_pipe, self.uses.items.len);
                },
                .open_paren => unreachable,
                else => advance(separator, &pipeline_start, &after_or, &in_pipe, self.uses.items.len),
            }
        }
    }

    fn advance(separator: Separator, pipeline_start: *usize, after_or: *bool, in_pipe: *bool, uses_len: usize) void {
        in_pipe.* = separator == .pipe;
        if (separator == .pipe) return;
        pipeline_start.* = uses_len;
        // `a || b`: `b` ran only if `a` failed, which is not visible here.
        after_or.* = separator == .or_else;
    }

    fn open(self: *Shell, kind: GroupKind, pipeline_start: usize, after_or: bool, in_pipe: bool, muted_body: bool) Error!void {
        if (self.groups.items.len > 64) return error.Unsupported;
        try self.groups.append(self.arena, .{
            .kind = kind,
            .cwd = self.cwd,
            .muted = muted_body or after_or or self.muted(),
            .pipeline_start = pipeline_start,
            .after_or = after_or,
            .in_pipe = in_pipe,
        });
    }

    fn top(self: *Shell) *Group {
        return &self.groups.items[self.groups.items.len - 1];
    }

    fn muted(self: *Shell) bool {
        for (self.groups.items) |group| if (group.muted) return true;
        return false;
    }

    /// Right after `(`: skips `)` when the parens are empty.
    fn closesAtOnce(self: *Shell) bool {
        var i = self.at;
        while (i < self.source.len and (self.source[i] == ' ' or self.source[i] == '\t')) i += 1;
        if (i >= self.source.len or self.source[i] != ')') return false;
        self.at = i + 1;
        return true;
    }

    // -- commands --

    /// Records what one simple command prints. `argv` skips the assignment
    /// prefix, which only a shell understands.
    fn evaluate(self: *Shell, command: Command, argv: bool) Error!void {
        var words = command.words;
        if (!argv) {
            var prefix: usize = 0;
            while (prefix < words.len and words[prefix].assign > 0) prefix += 1;
            if (prefix == words.len) {
                for (words) |word| try self.assign(word);
                return;
            }
            words = words[prefix..];
            if (isAny(words[0].text, &.{ "export", "readonly", "declare", "typeset", "local" })) {
                for (words[1..]) |word| if (word.assign > 0) try self.assign(word);
                return;
            }
        }
        words = unwrap(words) orelse return;
        if (words.len == 0) return;
        const name = commandName(words[0]) orelse return;
        const args = words[1..];

        if (isAny(name, &.{ "cd", "pushd", "chdir" })) {
            self.cwd = try self.changedDir(args);
            return;
        }
        if (std.mem.eql(u8, name, "popd")) {
            self.cwd = null;
            return;
        }
        if (isAny(name, &.{ "bash", "sh", "zsh", "dash", "ksh", "ash", "fish" })) return try self.nested(args);
        if (!isAny(name, &READERS)) return;
        const files = (try self.readerFiles(name, args)) orelse return;
        for (files) |word| try self.record(word);
        for (command.stdin_files) |word| try self.record(word);
    }

    fn assign(self: *Shell, word: Word) Error!void {
        const name = word.text[0 .. word.assign - 1];
        const value = word.text[word.assign..];
        try self.vars.put(self.arena, name, if (word.dynamic or word.glob) null else value);
    }

    fn changedDir(self: *Shell, args: []const Word) Error!?[]const u8 {
        var target: ?Word = null;
        for (args) |word| {
            if (target == null and isAny(word.text, &.{ "-P", "-L", "-e", "--" })) continue;
            if (target != null) return null;
            target = word;
        }
        const word = target orelse return if (self.home.len > 0) self.home else null;
        if (word.dynamic or word.glob or word.text.len == 0 or word.text[0] == '-' or word.text[0] == '+') return null;
        return try absolute(self.arena, word.text, self.cwd orelse "", "");
    }

    /// `bash -lc '…'`.
    fn nested(self: *Shell, args: []const Word) Error!void {
        if (self.depth >= MAX_SHELL_DEPTH) return error.Unsupported;
        var has_command = false;
        var script: ?Word = null;
        for (args) |word| {
            if (word.text.len > 1 and (word.text[0] == '-' or word.text[0] == '+')) {
                if (word.text[1] != '-' and std.mem.indexOfScalar(u8, word.text, 'c') != null) has_command = true;
                continue;
            }
            script = word;
            break;
        }
        // A script file could do anything.
        if (!has_command) return;
        var inner: Shell = .{ .arena = self.arena, .home = self.home, .cwd = self.cwd, .uses = self.uses, .depth = self.depth + 1 };
        try inner.run((script orelse return).text);
    }

    fn record(self: *Shell, word: Word) Error!void {
        if (word.dynamic) return;
        const path = (try absolute(self.arena, word.text, self.cwd orelse "", "")) orelse return;
        try addRead(self.arena, self.uses, path, word.glob);
    }

    /// The file arguments of a printing command, null when it does not print.
    fn readerFiles(self: *Shell, name: []const u8, args: []const Word) Error!?[]const Word {
        const is_sed = isAny(name, &.{ "sed", "gsed" });
        const is_awk = isAny(name, &AWKS);
        var files: std.ArrayList(Word) = .empty;
        var script_seen = !(is_sed or is_awk);
        var options = true;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const text = args[i].text;
            if (options and std.mem.eql(u8, text, "--")) {
                options = false;
            } else if (options and text.len > 1 and text[0] == '-') {
                if (is_sed) {
                    if (sedEdits(text)) return null;
                    if (std.mem.startsWith(u8, text, "--expression") or std.mem.startsWith(u8, text, "--file")) {
                        script_seen = true;
                        if (std.mem.indexOfScalar(u8, text, '=') == null) i += 1;
                    } else if (text[1] != '-') if (std.mem.indexOfAny(u8, text, "ef")) |flag| {
                        script_seen = true;
                        if (flag == text.len - 1) i += 1;
                    };
                } else if (is_awk) {
                    if (std.mem.eql(u8, text, "-i") or std.mem.startsWith(u8, text, "--include")) return null;
                    if (std.mem.startsWith(u8, text, "-f")) script_seen = true;
                    if (isAny(text, &.{ "-f", "-v", "-F" })) i += 1;
                } else if (takesValue(name, text)) i += 1;
            } else if (!script_seen) {
                script_seen = true;
            } else try files.append(self.arena, args[i]);
        }
        return files.items;
    }

    // -- words --

    /// Reads up to and including the next separator.
    fn readCommand(self: *Shell) Error!struct { Command, Separator } {
        var words: std.ArrayList(Word) = .empty;
        var stdin_files: std.ArrayList(Word) = .empty;
        var redirected = false;
        const src = self.source;
        const separator: Separator = while (true) {
            while (self.at < src.len and (src[self.at] == ' ' or src[self.at] == '\t' or src[self.at] == '\r')) self.at += 1;
            if (self.at >= src.len) break .end;
            const c = src[self.at];
            const next: u8 = if (self.at + 1 < src.len) src[self.at + 1] else 0;
            switch (c) {
                '\\' => if (next == '\n') {
                    self.at += 2;
                    continue;
                },
                '#' => {
                    while (self.at < src.len and src[self.at] != '\n') self.at += 1;
                    continue;
                },
                '\n' => {
                    self.at += 1;
                    self.skipHeredocs();
                    break .next;
                },
                ';' => {
                    self.at += 1;
                    while (self.at < src.len and (src[self.at] == ';' or src[self.at] == '&')) self.at += 1;
                    break .next;
                },
                '&' => {
                    if (next == '&') {
                        self.at += 2;
                        self.skipNewlines();
                        break .and_then;
                    }
                    if (next == '>') {
                        self.at += 2;
                        if (self.at < src.len and src[self.at] == '>') self.at += 1;
                        self.skipBlanks();
                        _ = try self.readWord();
                        redirected = true;
                        continue;
                    }
                    self.at += 1;
                    break .background;
                },
                '|' => {
                    if (next == '|') {
                        self.at += 2;
                        self.skipNewlines();
                        break .or_else;
                    }
                    self.at += if (next == '&') 2 else 1;
                    self.skipNewlines();
                    break .pipe;
                },
                '(' => {
                    if (next == '(') return error.Unsupported;
                    self.at += 1;
                    break .open_paren;
                },
                ')' => {
                    self.at += 1;
                    break .close_paren;
                },
                else => {},
            }
            // `2>&1`, `>file`, `<<EOF`: digits only count right before one.
            var mark = self.at;
            while (mark < src.len and std.ascii.isDigit(src[mark])) mark += 1;
            if (mark < src.len and (src[mark] == '>' or src[mark] == '<')) {
                const fd = src[self.at..mark];
                self.at = mark;
                if (src[mark] == '>') {
                    if (try self.outputRedirect(fd)) redirected = true;
                } else if (try self.inputRedirect()) |file| try stdin_files.append(self.arena, file);
                continue;
            }
            try words.append(self.arena, try self.readWord());
        };
        return .{ .{ .words = words.items, .stdin_files = stdin_files.items, .stdout_redirected = redirected }, separator };
    }

    /// At `>`. True when standard output leaves the transcript.
    fn outputRedirect(self: *Shell, fd: []const u8) Error!bool {
        const src = self.source;
        self.at += 1;
        if (self.at < src.len and src[self.at] == '(') return error.Unsupported;
        if (self.at < src.len and (src[self.at] == '>' or src[self.at] == '|')) self.at += 1;
        const duplicates = self.at < src.len and src[self.at] == '&';
        if (duplicates) self.at += 1;
        self.skipBlanks();
        const target = try self.readWord();
        const is_stdout = fd.len == 0 or std.mem.eql(u8, fd, "1");
        if (!is_stdout) return false;
        // `>&2` still reaches the transcript.
        if (duplicates and (std.mem.eql(u8, target.text, "2") or std.mem.eql(u8, target.text, "1"))) return false;
        return !isAny(target.text, &.{ "/dev/stdout", "/dev/stderr", "/dev/tty" });
    }

    /// At `<`. The file it names, when it names one.
    fn inputRedirect(self: *Shell) Error!?Word {
        const src = self.source;
        self.at += 1;
        if (std.mem.startsWith(u8, src[self.at..], "<<")) {
            self.at += 2;
            self.skipBlanks();
            _ = try self.readWord();
            return null;
        }
        if (self.at < src.len and src[self.at] == '<') {
            self.at += 1;
            const strip = self.at < src.len and src[self.at] == '-';
            if (strip) self.at += 1;
            self.skipBlanks();
            const word = try self.readWord();
            if (word.text.len == 0) return error.Unsupported;
            try self.heredocs.append(self.arena, .{ .delimiter = word.text, .strip_tabs = strip });
            return null;
        }
        if (self.at < src.len and src[self.at] == '(') return error.Unsupported;
        if (self.at < src.len and src[self.at] == '&') {
            self.at += 1;
            _ = try self.readWord();
            return null;
        }
        self.skipBlanks();
        return try self.readWord();
    }

    fn skipBlanks(self: *Shell) void {
        while (self.at < self.source.len and (self.source[self.at] == ' ' or self.source[self.at] == '\t')) self.at += 1;
    }

    fn skipNewlines(self: *Shell) void {
        const had_heredocs = self.heredocs.items.len > 0;
        while (self.at < self.source.len and std.ascii.isWhitespace(self.source[self.at])) {
            const newline = self.source[self.at] == '\n';
            self.at += 1;
            if (newline and had_heredocs) self.skipHeredocs();
        }
    }

    /// Right after a newline: jumps over the bodies that start here.
    fn skipHeredocs(self: *Shell) void {
        for (self.heredocs.items) |doc| {
            while (self.at < self.source.len) {
                const end = std.mem.indexOfScalarPos(u8, self.source, self.at, '\n') orelse self.source.len;
                var line = std.mem.trimEnd(u8, self.source[self.at..end], "\r");
                if (doc.strip_tabs) line = std.mem.trimStart(u8, line, "\t");
                self.at = @min(end + 1, self.source.len);
                if (std.mem.eql(u8, line, doc.delimiter)) break;
            }
        }
        self.heredocs.clearRetainingCapacity();
    }

    fn readWord(self: *Shell) Error!Word {
        const src = self.source;
        var out: std.ArrayList(u8) = .empty;
        var word: Word = .{ .text = "" };
        const start = self.at;
        while (self.at < src.len) {
            const c = src[self.at];
            switch (c) {
                ' ', '\t', '\r', '\n', ';', '&', '|', '<', '>', '(', ')' => break,
                '\'' => {
                    word.quoted = true;
                    const end = std.mem.indexOfScalarPos(u8, src, self.at + 1, '\'') orelse return error.Unsupported;
                    try out.appendSlice(self.arena, src[self.at + 1 .. end]);
                    self.at = end + 1;
                },
                '"' => {
                    word.quoted = true;
                    self.at += 1;
                    while (true) {
                        if (self.at >= src.len) return error.Unsupported;
                        const inner = src[self.at];
                        if (inner == '"') break;
                        if (inner == '\\' and self.at + 1 < src.len) {
                            const escaped = src[self.at + 1];
                            switch (escaped) {
                                '\n' => {},
                                '"', '\\', '$', '`' => try out.append(self.arena, escaped),
                                else => try out.appendSlice(self.arena, src[self.at .. self.at + 2]),
                            }
                            self.at += 2;
                        } else if (inner == '$' or inner == '`') {
                            try self.expand(&out, &word);
                        } else {
                            try out.append(self.arena, inner);
                            self.at += 1;
                        }
                    }
                    self.at += 1;
                },
                '\\' => {
                    if (self.at + 1 >= src.len) return error.Unsupported;
                    word.quoted = true;
                    if (src[self.at + 1] != '\n') try out.append(self.arena, src[self.at + 1]);
                    self.at += 2;
                },
                '$', '`' => {
                    if (c == '$' and self.at + 1 < src.len and (src[self.at + 1] == '\'' or src[self.at + 1] == '"')) {
                        // `$'…'` escapes are not decoded.
                        word.dynamic = true;
                        self.at += 1;
                    } else try self.expand(&out, &word);
                },
                '~' => {
                    self.at += 1;
                    const next: u8 = if (self.at < src.len) src[self.at] else ' ';
                    const leads = out.items.len == 0 or word.assign > 0 and out.items.len == word.assign;
                    if (leads and !word.quoted) {
                        // `~other` is another account's home.
                        if ((next == '/' or isWordEnd(next)) and self.home.len > 0) {
                            try out.appendSlice(self.arena, self.home);
                            continue;
                        }
                        word.dynamic = true;
                    }
                    try out.append(self.arena, c);
                },
                '*', '?', '[' => {
                    word.glob = true;
                    try out.append(self.arena, c);
                    self.at += 1;
                },
                '{' => {
                    // `{a,b}` names several files.
                    const end = std.mem.indexOfAnyPos(u8, src, self.at, " \t\n;}") orelse src.len;
                    if (std.mem.indexOfScalar(u8, src[self.at..end], ',') != null or std.mem.indexOf(u8, src[self.at..end], "..") != null) word.dynamic = true;
                    try out.append(self.arena, c);
                    self.at += 1;
                },
                '=' => {
                    try out.append(self.arena, c);
                    self.at += 1;
                    if (word.assign == 0 and !word.quoted and !word.dynamic and isVariableName(out.items[0 .. out.items.len - 1])) word.assign = out.items.len;
                },
                else => {
                    try out.append(self.arena, c);
                    self.at += 1;
                },
            }
        }
        if (self.at == start) return error.Unsupported;
        word.text = out.items;
        return word;
    }

    /// At `$` or a backtick.
    fn expand(self: *Shell, out: *std.ArrayList(u8), word: *Word) Error!void {
        const src = self.source;
        const start = self.at;
        if (src[self.at] == '`') {
            self.at += 1;
            while (self.at < src.len and src[self.at] != '`') self.at += if (src[self.at] == '\\') 2 else 1;
            if (self.at >= src.len) return error.Unsupported;
            self.at += 1;
            word.dynamic = true;
            return try out.appendSlice(self.arena, src[start..self.at]);
        }
        self.at += 1;
        const next: u8 = if (self.at < src.len) src[self.at] else 0;
        if (next == '(') {
            try self.skipParens();
            word.dynamic = true;
            return try out.appendSlice(self.arena, src[start..self.at]);
        }
        var name: []const u8 = "";
        if (next == '{') {
            const end = std.mem.indexOfScalarPos(u8, src, self.at, '}') orelse return error.Unsupported;
            name = src[self.at + 1 .. end];
            self.at = end + 1;
        } else if (isNameStart(next)) {
            const from = self.at;
            while (self.at < src.len and (isNameStart(src[self.at]) or std.ascii.isDigit(src[self.at]))) self.at += 1;
            name = src[from..self.at];
        } else if (next == 0 or isWordEnd(next) or next == '"' or next == '/') {
            return try out.append(self.arena, '$');
        } else self.at += 1;
        if (self.vars.get(name)) |known| {
            if (known) |value| return try out.appendSlice(self.arena, value);
        } else if (std.mem.eql(u8, name, "HOME") and self.home.len > 0) {
            return try out.appendSlice(self.arena, self.home);
        } else if (std.mem.eql(u8, name, "PWD")) if (self.cwd) |cwd| {
            return try out.appendSlice(self.arena, cwd);
        };
        word.dynamic = true;
        try out.appendSlice(self.arena, src[start..self.at]);
    }

    /// At `(`: moves past the matching `)`, minding quotes.
    fn skipParens(self: *Shell) Error!void {
        const src = self.source;
        var level: usize = 0;
        while (self.at < src.len) {
            switch (src[self.at]) {
                '(' => level += 1,
                ')' => {
                    level -= 1;
                    if (level == 0) {
                        self.at += 1;
                        return;
                    }
                },
                '\'' => self.at = std.mem.indexOfScalarPos(u8, src, self.at + 1, '\'') orelse return error.Unsupported,
                '"' => {
                    self.at += 1;
                    while (self.at < src.len and src[self.at] != '"') self.at += if (src[self.at] == '\\') 2 else 1;
                },
                '\\' => self.at += 1,
                else => {},
            }
            self.at += 1;
        }
        return error.Unsupported;
    }
};

const AWKS = [_][]const u8{ "awk", "gawk", "mawk", "nawk" };
/// Commands that print the files they are given.
const READERS = [_][]const u8{ "cat", "tac", "bat", "batcat", "less", "more", "nl", "head", "tail", "sed", "gsed", "glow" } ++ AWKS;
/// Commands that show most of what is piped into them. Anything else (grep,
/// wc, tee, xargs …) means the skill's text was searched, counted or copied.
const FILTERS = READERS ++ [_][]const u8{ "cut", "fold", "fmt", "tr", "expand", "iconv", "col", "column" };

/// True when a command later in a pipe passes the text on to the transcript.
fn viewsInput(command: Command) bool {
    const words = unwrap(command.words) orelse return false;
    if (words.len == 0) return false;
    const name = commandName(words[0]) orelse return false;
    if (!isAny(name, &FILTERS)) return false;
    if (isAny(name, &.{ "sed", "gsed" })) for (words[1..]) |word| {
        if (sedEdits(word.text)) return false;
    };
    return true;
}

/// Drops `sudo`, `env A=b`, `timeout 5` and the like. Null when the wrapper's
/// options cannot be told apart from its command.
fn unwrap(all: []const Word) ?[]const Word {
    var words = all;
    while (words.len > 0) {
        if (words[0].assign > 0) {
            words = words[1..];
            continue;
        }
        const name = commandName(words[0]) orelse return words;
        if (isAny(name, &.{ "sudo", "command", "builtin", "nohup", "exec", "env", "nice" })) {
            words = words[1..];
            // `command -v cat` looks a command up; other options may take values.
            if (words.len > 0 and words[0].text.len > 0 and words[0].text[0] == '-') return null;
        } else if (std.mem.eql(u8, name, "timeout")) {
            words = words[1..];
            if (words.len == 0 or words[0].text.len == 0 or !std.ascii.isDigit(words[0].text[0])) return null;
            words = words[1..];
        } else return words;
    }
    return words;
}

fn commandName(word: Word) ?[]const u8 {
    if (word.dynamic or word.text.len == 0) return null;
    return baseName(word.text);
}

/// `-i`, `-i.bak`, `-ni`, `-Ei`, `--in-place`. In a cluster `e` and `f` start
/// a script, which may hold an `i` of its own.
fn sedEdits(option: []const u8) bool {
    if (option.len < 2 or option[0] != '-') return false;
    if (option[1] == '-') return std.mem.startsWith(u8, option, "--in-place");
    for (option[1..]) |flag| switch (flag) {
        'i', 'I' => return true,
        'e', 'f' => return false,
        else => {},
    };
    return false;
}

fn takesValue(name: []const u8, option: []const u8) bool {
    if (isAny(name, &.{ "head", "tail" })) return isAny(option, &.{ "-n", "-c", "--lines", "--bytes", "-s" });
    if (isAny(name, &.{ "bat", "batcat" })) return isAny(option, &.{ "-l", "--language", "-r", "--line-range", "-H", "--highlight-line", "--style", "--theme", "--file-name" });
    if (std.mem.eql(u8, name, "nl")) return isAny(option, &.{ "-b", "-s", "-w", "-v", "-n" });
    return false;
}

// ---- helpers -------------------------------------------------------------------------

/// `<name>/SKILL.md`, whatever the separator.
fn isSkillFile(path: []const u8) bool {
    return std.mem.eql(u8, baseName(path), FILE_NAME) and folderName(path).len > 0;
}

fn folderName(path: []const u8) []const u8 {
    const end = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return "";
    return baseName(path[0..end]);
}

fn baseName(path: []const u8) []const u8 {
    const start = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return path;
    return path[start + 1 ..];
}

/// `text` as an absolute path without `.` and `..`, or null when it is
/// relative to an unknown folder. Takes `~` and `file://` forms.
fn absolute(arena: Allocator, text_raw: []const u8, cwd: []const u8, home: []const u8) Allocator.Error!?[]const u8 {
    var text = trim(text_raw);
    if (text.len == 0 or std.mem.indexOfScalar(u8, text, 0) != null) return null;
    if (std.mem.startsWith(u8, text, "file://")) {
        const rest = text["file://".len..];
        text = std.Uri.percentDecodeInPlace(try arena.dupe(u8, if (std.mem.startsWith(u8, rest, "localhost/")) rest["localhost".len..] else rest));
        if (text.len == 0) return null;
    } else if (std.mem.indexOf(u8, text, "://") != null) return null;
    if (home.len > 0 and (std.mem.eql(u8, text, "~") or std.mem.startsWith(u8, text, "~/"))) {
        text = try std.mem.concat(arena, u8, &.{ home, text[1..] });
    }
    // Windows paths are kept as the provider wrote them.
    if (text.len > 2 and std.ascii.isAlphabetic(text[0]) and text[1] == ':' and (text[2] == '\\' or text[2] == '/')) return try arena.dupe(u8, text);
    if (text[0] != '/') {
        if (cwd.len == 0) return null;
        text = try std.mem.concat(arena, u8, &.{ cwd, "/", text });
        if (text[0] != '/') return null;
    }
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, text, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            out.shrinkRetainingCapacity(std.mem.lastIndexOfScalar(u8, out.items, '/') orelse 0);
            continue;
        }
        try out.append(arena, '/');
        try out.appendSlice(arena, part);
    }
    if (out.items.len == 0) try out.append(arena, '/');
    return out.items;
}

/// Null for anything that is not JSON.
fn parseJson(arena: Allocator, text_raw: ?[]const u8) Allocator.Error!?std.json.Value {
    const text = trim(text_raw orelse return null);
    if (text.len == 0 or std.mem.indexOfScalar(u8, "{[\"", text[0]) == null) return null;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// The first of `keys` that holds text.
fn textField(value: std.json.Value, keys: []const []const u8) ?[]const u8 {
    if (value != .object) return null;
    for (keys) |key| switch (value.object.get(key) orelse continue) {
        .string => |text| return text,
        else => {},
    };
    return null;
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, &std.ascii.whitespace);
}

fn clipped(text: []const u8, max: usize) []const u8 {
    return text[0..@min(text.len, max)];
}

fn isAny(text: []const u8, options: []const []const u8) bool {
    for (options) |option| if (std.mem.eql(u8, text, option)) return true;
    return false;
}

fn eqlOptional(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn isWordEnd(c: u8) bool {
    return std.ascii.isWhitespace(c) or std.mem.indexOfScalar(u8, ";&|<>()", c) != null;
}

fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isVariableName(text: []const u8) bool {
    if (text.len == 0 or !isNameStart(text[0])) return false;
    for (text[1..]) |c| if (!isNameStart(c) and !std.ascii.isDigit(c)) return false;
    return true;
}

// ---- tests ---------------------------------------------------------------------------

const testing = std.testing;
const HOME = "/home/u";
const CWD = "/work/app";

/// Expects exactly these paths, in order; a leading `*` marks a wildcard path.
fn expectUses(call: Call, expected: []const []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const uses = try detect(arena_state.allocator(), call, .{ .cwd = CWD, .home = HOME });
    errdefer {
        std.debug.print("title={s} input={s}\n", .{ call.title, call.input orelse "" });
        for (uses) |use| std.debug.print("  got {s} {s}\n", .{ use.name, use.path });
    }
    try testing.expectEqual(expected.len, uses.len);
    for (expected, uses) |want, got| {
        const glob = want[0] == '*';
        try testing.expectEqual(glob, got.glob);
        try testing.expectEqualStrings(if (glob) want[1..] else want, got.path);
    }
}

fn expectShell(command: []const u8, expected: []const []const u8) !void {
    try expectUses(.{ .kind = "execute", .status = "completed", .input = command }, expected);
}

fn expectCall(call: Call, name: []const u8, path: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const uses = try detect(arena_state.allocator(), call, .{ .cwd = CWD, .home = HOME });
    try testing.expectEqual(@as(usize, 1), uses.len);
    try testing.expectEqualStrings(name, uses[0].name);
    try testing.expectEqualStrings(path, uses[0].path);
    try testing.expectEqual(Source.call, uses[0].source);
}

const OMARCHY = "/home/u/.codex/skills/omarchy/SKILL.md";

test "shell reads of SKILL.md are uses" {
    const same = [_][]const u8{OMARCHY};
    // Codex wraps every command.
    for ([_][]const u8{
        "/usr/bin/bash -lc 'cat /home/u/.codex/skills/omarchy/SKILL.md'",
        "/usr/bin/bash -lc \"cat /home/u/.codex/skills/omarchy/SKILL.md\nls /home/u/.config | head\nrg --files /home/u | rg 'a|b' | head -25\"",
        "/usr/bin/bash -lc \"hyprctl -i 0 -j activewindow | jq '{class,size}'; sed -n '1,105p' /home/u/.codex/skills/omarchy/SKILL.md\"",
        "/usr/bin/bash -lc 'cat /home/u/.codex/skills/omarchy/SKILL.md; env SIG=\"$(hyprctl instances -j | jq -r '\"'.[0].instance')\\\" hyprctl activewindow -j\"",
        "bash -lc \"bash -c 'cat ~/.codex/skills/omarchy/SKILL.md'\"",
        "cat ~/.codex/skills/omarchy/SKILL.md",
        "cat $HOME/.codex/skills/omarchy/SKILL.md",
        "cat \"${HOME}/.codex/skills/omarchy/SKILL.md\"",
        "cd ~/.codex/skills && cat omarchy/SKILL.md",
        "cd ~/.codex/skills/omarchy\ncat ./SKILL.md | head -100",
        "cd /home/u/.codex/skills || exit 1; tail -n +3 omarchy/SKILL.md",
        "(cd ~/.codex/skills/omarchy && cat SKILL.md)",
        "{ cat ~/.codex/skills/omarchy/SKILL.md; }",
        "S=~/.codex/skills; cat \"$S/omarchy/SKILL.md\"",
        "if [ -f ~/.codex/skills/omarchy/SKILL.md ]; then cat ~/.codex/skills/omarchy/SKILL.md; else cat other/SKILL.md; fi",
        "test -f AGENTS.md && cat AGENTS.md; head -80 ~/.codex/skills/omarchy/SKILL.md 2>/dev/null",
        "cat ~/.codex/skills/omarchy/SKILL.md 2>&1 | sed -n '1,40p' | cut -c1-200",
        "less ~/.codex/skills/omarchy/SKILL.md",
        "bat -l md --style plain ~/.codex/skills/omarchy/SKILL.md",
        "nl -ba ~/.codex/skills/omarchy/SKILL.md",
        "awk 'NR<=40' ~/.codex/skills/omarchy/SKILL.md",
        "sudo cat ~/.codex/skills/omarchy/SKILL.md",
        "LC_ALL=C cat < ~/.codex/skills/omarchy/SKILL.md",
        "files=(a b); cat ~/.codex/skills/omarchy/SKILL.md # then ../verde/SKILL.md",
        "cat > notes.md <<'EOF'\ncat other/SKILL.md\nEOF\ncat ~/.codex/skills/omarchy/SKILL.md",
        // Several parts of one file are one use.
        "sed -n '1,50p' ~/.codex/skills/omarchy/SKILL.md; sed -n '51,99p' ~/.codex/skills/omarchy/SKILL.md",
        "cat ~/.codex/skills/omarchy/SKILL.md ~/.codex/skills/omarchy/capture.md",
    }) |command| try expectShell(command, &same);

    // Relative to the turn's folder, and more than one skill.
    try expectShell("cat skills/verde/SKILL.md", &.{"/work/app/skills/verde/SKILL.md"});
    try expectShell("cat skills/a/SKILL.md ../lib/skills/b/SKILL.md", &.{ "/work/app/skills/a/SKILL.md", "/work/lib/skills/b/SKILL.md" });
    try expectShell("cat 'my skills/deep work/SKILL.md'; cat my\\ skills/x/SKILL.md", &.{ "/work/app/my skills/deep work/SKILL.md", "/work/app/my skills/x/SKILL.md" });
    // A wildcard is left for the host to expand.
    try expectShell("cat ~/.codex/plugins/*/skills/video/SKILL.md|head -55", &.{"*/home/u/.codex/plugins/*/skills/video/SKILL.md"});
}

test "searches, listings, writes and mentions are not uses" {
    for ([_][]const u8{
        "/usr/bin/bash -lc \"pwd; rg --files -g AGENTS.md -g SKILL.md -g '\"'!vendor'\"' .\"",
        "rg -n name skills/verde/SKILL.md",
        "grep -n name skills/verde/SKILL.md",
        "find . -name SKILL.md",
        "find . -name SKILL.md | xargs cat",
        "find . -name SKILL.md -exec cat {} +",
        "ls -la skills/verde/SKILL.md",
        "git diff -- skills/verde/SKILL.md",
        "git show HEAD:skills/verde/SKILL.md",
        "git status --short; test ! -e skills/verde/SKILL.md",
        "wc -l skills/verde/SKILL.md",
        "stat skills/verde/SKILL.md; md5sum skills/verde/SKILL.md",
        "cat skills/verde/SKILL.md | grep -n name",
        "cat skills/verde/SKILL.md | wc -l",
        "cat skills/verde/SKILL.md | tee /tmp/copy.md",
        "cat skills/verde/SKILL.md >/tmp/skill-read",
        "cat skills/verde/SKILL.md &> /dev/null",
        "{ cat skills/verde/SKILL.md; } > /tmp/copy",
        "(cat skills/verde/SKILL.md) > /tmp/copy",
        "(cat skills/verde/SKILL.md) | grep name",
        "sed -i 's/a/b/' skills/verde/SKILL.md",
        "sed -i.bak -e 's/a/b/' skills/verde/SKILL.md",
        "sed -Ei 's/a/b/' skills/verde/SKILL.md",
        "sed --in-place 's/a/b/' skills/verde/SKILL.md",
        "sed 's#x#skills/verde/SKILL.md' notes.md",
        "awk -i inplace '{print}' skills/verde/SKILL.md",
        "cat > skills/verde/SKILL.md <<'EOF'\n---\nname: verde\n---\ncat other/SKILL.md\nEOF",
        "cat <<-EOF > skills/verde/SKILL.md\n\tcat other/SKILL.md\n\tEOF",
        "echo cat skills/verde/SKILL.md",
        "echo hi > skills/verde/SKILL.md",
        "printf x | tee skills/verde/SKILL.md",
        "cp skills/verde/SKILL.md /tmp; mv a/SKILL.md b/SKILL.md; rm c/SKILL.md",
        "python - <<'PY'\nprint(open('skills/verde/SKILL.md').read())\nPY",
        "text=$(cat skills/verde/SKILL.md)",
        "echo \"$(cat skills/verde/SKILL.md)\"",
        "ssh box 'cat skills/verde/SKILL.md'",
        "# cat skills/verde/SKILL.md",
        "command -v cat skills/verde/SKILL.md",
        // Not known to have run, or which file is not known.
        "make || cat skills/verde/SKILL.md",
        "case $x in a) cat skills/verde/SKILL.md;; esac",
        "show() { cat skills/verde/SKILL.md; }",
        "for s in a b; do cat skills/$s/SKILL.md; done",
        "cat $CODEX_HOME/skills/verde/SKILL.md",
        "cat ~other/skills/verde/SKILL.md",
        "cd \"$DIR\"; cat verde/SKILL.md",
        "cat skills/{a,b}/SKILL.md",
        "cat <(cat skills/verde/SKILL.md)",
        "cat 'skills/verde/SKILL.md",
        "cat /SKILL.md; cat skills/verde/SKILL.md.bak; cat skills/verde/skill.txt",
    }) |command| try expectShell(command, &.{});
}

test "only a call that succeeded is a use" {
    const command = "cat ~/.codex/skills/omarchy/SKILL.md";
    for ([_]?[]const u8{ "pending", "in_progress", "failed", "cancelled", "unknown", null }) |status| {
        try expectUses(.{ .kind = "execute", .status = status, .input = command }, &.{});
        try expectUses(.{ .kind = "read", .status = status, .input = "{\"path\":\"/s/a/SKILL.md\"}" }, &.{});
        try expectUses(.{ .kind = "read", .status = status, .title = "Skill", .input = "{\"skill\":\"a\"}" }, &.{});
    }
    try expectUses(.{ .kind = "execute", .status = "completed", .input = command, .output = "CWD: /work/app\nExit code: 1\nDuration ms: 0\n\nno such file" }, &.{});
    try expectUses(.{ .kind = "execute", .status = "completed", .input = command, .output = "{\"output\":\"no\",\"exit_code\":1}" }, &.{});
    try expectUses(.{ .kind = "read", .status = "completed", .input = "{\"path\":\"/s/a/SKILL.md\"}", .error_text = "denied" }, &.{});
    // The wrong kind of tool, whatever its input says.
    for ([_][]const u8{ "edit", "delete", "move", "search", "fetch", "mcp", "subagent", "think", "other" }) |kind| {
        try expectUses(.{ .kind = kind, .status = "completed", .title = "File a/SKILL.md", .input = "{\"path\":\"/s/a/SKILL.md\"}" }, &.{});
    }
}

test "input from an earlier event and the provider's own folder are used" {
    // Codex: the folder the command ran in heads the output.
    var call: Call = .{};
    call.merge(.{ .kind = "execute", .status = "in_progress", .input = "/usr/bin/bash -lc 'cat omarchy/SKILL.md'" });
    call.merge(.{ .status = "completed", .output = "CWD: /home/u/.codex/skills\nExit code: 0\nDuration ms: 3\n\n---\nname: omarchy" });
    try expectUses(call, &.{OMARCHY});
    // Antigravity and other JSON inputs carry it as a field.
    try expectUses(.{ .kind = "execute", .status = "completed", .title = "cat a/SKILL.md", .input = "{\"CommandLine\":\"cat a/SKILL.md\",\"Cwd\":\"/srv\"}", .output = "{\"output\":\"…\",\"exit_code\":0}" }, &.{"/srv/a/SKILL.md"});
    try expectUses(.{ .kind = "execute", .status = "completed", .title = "shell", .input = "{\"command\":\"cat a/SKILL.md\",\"workdir\":\"sub\"}" }, &.{"/work/app/sub/a/SKILL.md"});
    try expectUses(.{ .kind = "execute", .status = "completed", .input = "{\"command\":[\"bash\",\"-lc\",\"cat a/SKILL.md\"]}" }, &.{"/work/app/a/SKILL.md"});
    try expectUses(.{ .kind = "execute", .status = "completed", .title = "`cat a/SKILL.md`" }, &.{"/work/app/a/SKILL.md"});
}

test "read tools of each provider" {
    // Antigravity, read in parts.
    try expectUses(.{ .kind = "read", .status = "completed", .title = "File ../../.gemini/skills/guide/SKILL.md", .input = "{\"EndLine\":200,\"Path\":\"/home/u/.gemini/skills/guide/SKILL.md\",\"StartLine\":115}", .locations = "[{\"path\":\"/home/u/.gemini/skills/guide/SKILL.md\"}]" }, &.{"/home/u/.gemini/skills/guide/SKILL.md"});
    // Cursor.
    try expectUses(.{ .kind = "read", .status = "completed", .title = "Read .cursor/skills/tiny/SKILL.md", .input = "{\"path\":\"/work/app/.cursor/skills/tiny/SKILL.md\"}" }, &.{"/work/app/.cursor/skills/tiny/SKILL.md"});
    try expectUses(.{ .kind = "read", .status = "completed", .title = "Read .cursor/skills/tiny/SKILL.md" }, &.{"/work/app/.cursor/skills/tiny/SKILL.md"});
    // Grok: kind, title and locations arrive after the first event.
    var grok: Call = .{};
    grok.merge(.{ .title = "read_file", .input = "{\"target_file\":\"/home/u/.agents/skills/crash/SKILL.md\"}" });
    grok.merge(.{ .kind = "read", .title = "Read `/home/u/.agents/skills/crash/SKILL.md`", .input = "{\"variant\":\"ReadFile\",\"target_file\":\"/home/u/.agents/skills/crash/SKILL.md\"}", .locations = "[{\"path\":\"/home/u/.agents/skills/crash/SKILL.md\"}]" });
    try expectUses(grok, &.{});
    grok.merge(.{ .status = "completed", .output = "{\"type\":\"ReadFile\"}" });
    try expectUses(grok, &.{"/home/u/.agents/skills/crash/SKILL.md"});
    // Pi and Claude's Read, with spaces, `~`, a file URI and a relative path.
    try expectUses(.{ .kind = "read", .status = "completed", .title = "read", .input = "{\"path\":\"~/my skills/deep work/SKILL.md\"}" }, &.{"/home/u/my skills/deep work/SKILL.md"});
    try expectUses(.{ .kind = "read", .status = "completed", .input = "{\"file_path\":\"skills/a/./SKILL.md\",\"limit\":20}" }, &.{"/work/app/skills/a/SKILL.md"});
    try expectUses(.{ .kind = "read", .status = "completed", .input = "{\"uri\":\"file:///s/deep%20work/SKILL.md\"}" }, &.{"/s/deep work/SKILL.md"});
    // A file URI without a path names no file.
    try expectUses(.{ .kind = "read", .status = "completed", .input = "{\"uri\":\"file://\"}", .output = "a/SKILL.md" }, &.{});
    try expectUses(.{ .kind = "read", .status = "completed", .title = "read", .locations = "[{\"path\":\"file://  \"}]" }, &.{});
    // Other files, even next to one or mentioning one.
    try expectUses(.{ .kind = "read", .status = "completed", .title = "Read CompanionSkills.tsx", .input = "{\"Path\":\"/w/CompanionSkills.tsx\"}", .output = "opens a/SKILL.md" }, &.{});
    try expectUses(.{ .kind = "read", .status = "completed", .input = "{\"path\":\"/s/a/reference.md\"}", .locations = "[{\"path\":\"/s/a/SKILL.md\"}]" }, &.{});
    try expectUses(.{ .kind = "read", .status = "completed", .input = "{\"path\":\"/s/a\"}", .output = "SKILL.md" }, &.{});
}

test "provider skill tools" {
    // Claude through Verde's bridge, with and without the folder.
    try expectCall(.{ .kind = "read", .status = "completed", .title = "Skill game-council", .input = "{\"skill\":\"game-council\"}", .output = "Launching skill: game-council", .locations = "[{\"path\":\"/home/u/.claude/skills/game-council/SKILL.md\"}]" }, "game-council", "/home/u/.claude/skills/game-council/SKILL.md");
    try expectCall(.{ .kind = "read", .status = "completed", .title = "Skill docs:pdf", .input = "{\"skill\":\"docs:pdf\",\"args\":\"x\"}" }, "docs:pdf", "");
    // OpenCode files unknown tools under MCP; the folder follows the text.
    const opencode = "<skill_content name=\"tiny\">\n# Skill: tiny\n\nBase directory for this skill: /wrong\nmore\n\nBase directory for this skill: /work/app/.opencode/skills/tiny\nRelative paths…\n</skill_content>";
    try expectCall(.{ .kind = "mcp", .status = "completed", .title = "skill", .input = "{\"id\":\"tiny\"}", .output = opencode }, "tiny", "/work/app/.opencode/skills/tiny/SKILL.md");
    try expectCall(.{ .kind = "mcp", .status = "completed", .title = "skill", .output = opencode }, "tiny", "/work/app/.opencode/skills/tiny/SKILL.md");
    // Muse.
    const muse = "<read-skill-result name=\"bundled:git\" status=\"ok\">\n<metadata>\npath: /home/u/.local/share/muse/skills/git/SKILL.md\nlocator: file:///x\n</metadata>\n<skill-body>\npath: /wrong/SKILL.md\n</skill-body>\n</read-skill-result>";
    try expectCall(.{ .kind = "read", .status = "completed", .title = "read_skill", .input = "{\"name\":\"bundled:git\"}", .output = muse }, "git", "/home/u/.local/share/muse/skills/git/SKILL.md");
    try expectUses(.{ .kind = "read", .status = "completed", .title = "read_skill", .input = "{\"name\":\"bundled:gone\"}", .output = "<read-skill-result name=\"bundled:gone\" status=\"not_found\">" }, &.{});
    // fx: a general tool, its result JSON-encoded by the ACP layer.
    const fx_input = "{\"open\":\"skill:4bb0:0/tiny\",\"kind\":\"skill\"}";
    try expectCall(.{ .kind = "other", .status = "completed", .title = "Opening tiny", .input = fx_input, .output = "[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"<skill_content name=\\\"tiny\\\" location=\\\"/work/app/.fx/skills/tiny\\\" resource=\\\"SKILL.md\\\" complete=\\\"true\\\">\\n---\"}}]" }, "tiny", "/work/app/.fx/skills/tiny/SKILL.md");
    try expectUses(.{ .kind = "other", .status = "completed", .title = "Opening notes", .input = fx_input, .output = "<skill_content name=\"tiny\" location=\"/s/tiny\" resource=\"notes.md\">" }, &.{});
    // Titles that merely start with the word.
    try expectUses(.{ .kind = "subagent", .status = "completed", .title = "Skill audit", .input = "{\"prompt\":\"check SKILL.md\"}" }, &.{});
    try expectUses(.{ .kind = "mcp", .status = "completed", .title = "verde.create_skill", .input = "{\"name\":\"notes\"}" }, &.{});
}

test "ordinary calls are told apart without parsing" {
    try testing.expect(!mayMatch("Ran command", &.{ "zig build", "ok" }));
    try testing.expect(!mayMatch("verde.create_skill", &.{"{}"}));
    try testing.expect(mayMatch("", &.{"cat a/SKILL.md"}));
    try testing.expect(mayMatch("skill", &.{}));
    try testing.expect(mayMatch("Skill tiny", &.{}));
}

test "detector survives arbitrary command text" {
    var prng = std.Random.DefaultPrng.init(0x5111);
    const random = prng.random();
    const pieces = [_][]const u8{ "cat ", "a/SKILL.md", "'", "\"", "\\", "$(", ")", "(", "{", "}", "|", "||", "&&", ";", "\n", "<<EOF", ">", "<", "&", "$X", "`", "if ", "then ", "fi", "do ", "done", "case ", "esac", "for ", "cd ", "~", "=", "#", "bash -c ", " ", "else ", "2>&1" };
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for (0..20_000) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var command: std.ArrayList(u8) = .empty;
        for (0..random.uintLessThan(usize, 24)) |_| try command.appendSlice(arena, pieces[random.uintLessThan(usize, pieces.len)]);
        _ = try detect(arena, .{ .kind = "execute", .status = "completed", .input = command.items }, .{ .cwd = CWD, .home = HOME });
    }
}
