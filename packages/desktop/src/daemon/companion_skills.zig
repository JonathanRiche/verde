//! A companion's private skills: `<pref>/companions/<id>/skills/<name>/SKILL.md`,
//! plus the older `<home>/.agents/skills/<name>/SKILL.md` some companions
//! wrote themselves. Nothing is migrated: edits and removal act on the file
//! where it lives, and the canonical folder wins when a name is in both.
//! Both the companion and the user edit these files, so every path component
//! below the companion's home is opened without following symlinks and a save
//! can carry the fingerprint it was based on.

const std = @import("std");
const companion_log = @import("companion_log.zig");

// User clients, addressed by companion `id`.
pub const METHOD_LIST = "companion.skill.list";
pub const METHOD_READ = "companion.skill.read";
pub const METHOD_WRITE = "companion.skill.write";
pub const METHOD_REMOVE = "companion.skill.remove";
// The companion's own tools, addressed only by a verified `caller_token`.
pub const METHOD_SELF_CREATE = "companion.self.create_skill";
pub const METHOD_SELF_UPDATE = "companion.self.update_skill";
pub const METHOD_SELF_REMOVE = "companion.self.remove_skill";

pub const READ_METHODS = [_][]const u8{ METHOD_LIST, METHOD_READ };
pub const MUTATING_METHODS = [_][]const u8{ METHOD_WRITE, METHOD_REMOVE } ++ SELF_METHODS;
pub const SELF_METHODS = [_][]const u8{ METHOD_SELF_CREATE, METHOD_SELF_UPDATE, METHOD_SELF_REMOVE };

pub const MAX_FILE_BYTES: usize = 64 * 1024;
/// Skills returned by one `list`.
pub const MAX_SKILLS: usize = 64;
pub const MAX_NAME_BYTES: usize = 64;
/// `other_files` stops counting here.
pub const MAX_COUNTED_FILES: usize = 1000;
const DIR_NAME = "companions";
const FILE_NAME = "SKILL.md";

/// Folders below the companion's home, in order of precedence.
const Location = enum {
    canonical,
    legacy,

    fn parts(self: Location) []const []const u8 {
        return switch (self) {
            .canonical => &.{"skills"},
            .legacy => &.{ ".agents", "skills" },
        };
    }

    /// Relative to the companion's home.
    fn relativeDir(self: Location) []const u8 {
        return switch (self) {
            .canonical => "skills",
            .legacy => ".agents/skills",
        };
    }
};

/// Why a listed skill needs fixing. It stays listed so the user can open it.
pub const Problem = enum { invalid_frontmatter, name_mismatch, too_large, invalid_utf8, unreadable };

pub const Skill = struct {
    /// The folder name, which is the skill's identity.
    name: []const u8,
    /// "" when the frontmatter has none or cannot be read.
    description: []const u8,
    /// Absolute path of SKILL.md.
    path: []const u8,
    /// Lives in `.agents/skills`.
    legacy: bool,
    /// Files in the skill folder besides SKILL.md, subfolders included.
    other_files: usize,
    /// Null when the content could not be read whole.
    fingerprint: ?[]const u8,
    problem: ?Problem,
};

pub const Listing = struct {
    /// Sorted by name.
    skills: []const Skill,
    /// All skills found, including those past the limit.
    total: usize,
};

pub const ListOptions = struct {
    limit: usize = MAX_SKILLS,
    /// Off for callers that do not need `other_files` (it walks each folder).
    count_files: bool = true,
};

pub const Content = struct {
    name: []const u8,
    path: []const u8,
    legacy: bool,
    content: []const u8,
    fingerprint: []const u8,
};

pub const CreateInput = struct {
    name: []const u8,
    description: []const u8,
    instructions: []const u8,
};

pub const WriteInput = struct {
    name: []const u8,
    /// The whole SKILL.md.
    content: []const u8,
    /// Fingerprint of the version this edit was based on; a different file on
    /// disk is `error.SkillConflict`. Null overwrites.
    expected_fingerprint: ?[]const u8 = null,
};

/// A create or write. `file`, `before` and `after` feed
/// `companion_changes.recordFile` as they are.
pub const Saved = struct {
    name: []const u8,
    path: []const u8,
    /// Path relative to the companion's home.
    file: []const u8,
    legacy: bool,
    fingerprint: []const u8,
    /// "" for a new skill or when the previous file could not be read whole.
    before: []const u8,
    after: []const u8,
};

pub const Removed = struct {
    name: []const u8,
    path: []const u8,
    file: []const u8,
    legacy: bool,
    /// "" when the file could not be read whole.
    before: []const u8,
    /// A `.agents/skills` copy with the same name was hidden behind the
    /// removed one and is now the companion's skill.
    legacy_remains: bool,
};

/// Serialises Verde's own check-then-replace, so of two saves based on the
/// same version the second one conflicts.
var write_mutex: std.Io.Mutex = .init;

/// A sentence for the user for this module's errors, else null.
pub fn errorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidSkillName => "Skill names use lowercase letters, digits and dashes, up to 64 characters.",
        error.SkillNotFound => "This companion has no skill with that name.",
        error.SkillExists => "This companion already has a skill or folder with that name.",
        error.SkillConflict => "The skill changed since you opened it. Reload it before saving.",
        error.SkillTooLarge => "SKILL.md is larger than 64 KB.",
        error.SkillInvalidUtf8 => "SKILL.md is not valid UTF-8 text.",
        error.SkillSymlink => "The skill is behind a symbolic link, which Verde does not follow.",
        error.InvalidFrontmatter => "SKILL.md must start with valid frontmatter between two --- lines.",
        error.SkillNameMismatch => "The name in the frontmatter must match the skill's folder name.",
        error.SkillDescriptionMissing => "A skill needs a description.",
        error.SkillInstructionsMissing => "A skill needs instructions.",
        error.CompanionHomeMissing => "This companion has no home folder.",
        else => null,
    };
}

/// The wire code for this module's errors (stable API), else null.
pub fn errorCode(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidSkillName => "skill_name_invalid",
        error.SkillNotFound, error.CompanionHomeMissing => "skill_not_found",
        error.SkillExists => "skill_exists",
        error.SkillConflict => "skill_conflict",
        error.SkillTooLarge => "skill_too_large",
        error.SkillInvalidUtf8,
        error.InvalidFrontmatter,
        error.SkillNameMismatch,
        error.SkillDescriptionMissing,
        error.SkillInstructionsMissing,
        => "skill_content_invalid",
        error.SkillSymlink => "skill_symlink",
        else => null,
    };
}

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > MAX_NAME_BYTES) return false;
    for (name) |byte| if (!(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '-')) return false;
    return true;
}

fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return false;
    return true;
}

// ---- operations ------------------------------------------------------------------

/// Every skill of one companion. Symlinked entries are skipped and a skill
/// that cannot be read is still listed, with its `problem`.
pub fn list(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8, options: ListOptions) !Listing {
    var home = openHome(io, arena, pref_path, id) catch |err| switch (err) {
        error.CompanionHomeMissing => return .{ .skills = &.{}, .total = 0 },
        else => return err,
    };
    defer home.close(io);

    const Found = struct { name: []const u8, location: Location };
    var found: std.ArrayList(Found) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (std.enums.values(Location)) |location| {
        var dir = (openLocation(io, home.dir, location) catch |err| switch (err) {
            error.SkillSymlink => continue,
            else => return err,
        }) orelse continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (!validName(entry.name) or seen.contains(entry.name)) continue;
            var skill_dir = (openSkill(io, dir, entry.name) catch continue) orelse continue;
            skill_dir.close(io);
            const name = try arena.dupe(u8, entry.name);
            try seen.put(arena, name, {});
            try found.append(arena, .{ .name = name, .location = location });
        }
    }
    std.mem.sort(Found, found.items, {}, struct {
        fn lessThan(_: void, a: Found, b: Found) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);

    var skills: std.ArrayList(Skill) = .empty;
    for (found.items[0..@min(found.items.len, options.limit)]) |item| {
        try skills.append(arena, try describe(io, arena, home, item.name, item.location, options.count_files));
    }
    return .{ .skills = skills.items, .total = found.items.len };
}

/// The full SKILL.md, whatever state its frontmatter is in. Never truncated:
/// an oversized file is `error.SkillTooLarge`.
pub fn read(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8, name: []const u8) !Content {
    if (!validName(name)) return error.InvalidSkillName;
    var home = try openHome(io, arena, pref_path, id);
    defer home.close(io);
    var located = try locate(io, home.dir, name);
    defer located.close(io);
    const content = try readContent(io, arena, located.dir);
    return .{
        .name = try arena.dupe(u8, name),
        .path = try home.skillPath(arena, located.location, name),
        .legacy = located.location == .legacy,
        .content = content,
        .fingerprint = try fingerprintAlloc(arena, content),
    };
}

/// Adds a skill to the canonical folder. The name must be free in both.
pub fn create(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8, input: CreateInput) !Saved {
    if (!validName(input.name)) return error.InvalidSkillName;
    const content = try composeAlloc(arena, input);
    try validateContent(arena, input.name, content);
    var home = try openHome(io, arena, pref_path, id);
    defer home.close(io);

    write_mutex.lockUncancelable(io);
    defer write_mutex.unlock(io);
    for (std.enums.values(Location)) |location| {
        var dir = (openLocation(io, home.dir, location) catch |err| switch (err) {
            // Nothing behind a linked legacy folder is ever listed.
            error.SkillSymlink => if (location == .legacy) continue else return err,
            else => return err,
        }) orelse continue;
        defer dir.close(io);
        _ = dir.statFile(io, input.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        return error.SkillExists;
    }
    home.dir.createDir(io, Location.canonical.relativeDir(), .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var skills_dir = (try openLocation(io, home.dir, .canonical)) orelse return error.SkillNotFound;
    defer skills_dir.close(io);

    // The folder appears under its name only once SKILL.md is complete. The
    // dot keeps a leftover from a crash out of every listing.
    var random: [8]u8 = undefined;
    io.random(&random);
    const staging = try std.fmt.allocPrint(arena, ".new-{s}", .{std.fmt.bytesToHex(random, .lower)});
    try skills_dir.createDir(io, staging, .default_dir);
    errdefer skills_dir.deleteTree(io, staging) catch {};
    {
        var skill_dir = try skills_dir.openDir(io, staging, .{ .follow_symlinks = false });
        defer skill_dir.close(io);
        try writeAtomic(io, skill_dir, content, .default_file);
    }
    try skills_dir.rename(staging, skills_dir, input.name, io);
    return try savedResult(arena, home, .canonical, input.name, "", content);
}

/// Replaces an existing skill's SKILL.md where it lives.
pub fn write(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8, input: WriteInput) !Saved {
    if (!validName(input.name)) return error.InvalidSkillName;
    try validateContent(arena, input.name, input.content);
    var home = try openHome(io, arena, pref_path, id);
    defer home.close(io);

    write_mutex.lockUncancelable(io);
    defer write_mutex.unlock(io);
    var located = try locate(io, home.dir, input.name);
    defer located.close(io);
    const before = try readOptional(io, arena, located.dir);
    if (input.expected_fingerprint) |expected| {
        const current = before orelse return error.SkillConflict;
        if (!std.mem.eql(u8, expected, &companion_log.fingerprint(current))) return error.SkillConflict;
    }
    try writeAtomic(io, located.dir, input.content, located.stat.permissions);
    return try savedResult(arena, home, located.location, input.name, before orelse "", input.content);
}

/// Deletes the skill's folder. Links inside it are removed, not followed.
pub fn remove(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8, name: []const u8) !Removed {
    if (!validName(name)) return error.InvalidSkillName;
    var home = try openHome(io, arena, pref_path, id);
    defer home.close(io);

    write_mutex.lockUncancelable(io);
    defer write_mutex.unlock(io);
    const location, const before = blk: {
        var located = try locate(io, home.dir, name);
        defer located.close(io);
        break :blk .{ located.location, (try readOptional(io, arena, located.dir)) orelse "" };
    };
    {
        var parent = (try openLocation(io, home.dir, location)) orelse return error.SkillNotFound;
        defer parent.close(io);
        try parent.deleteTree(io, name);
    }
    const legacy_remains = if (locate(io, home.dir, name)) |found| blk: {
        var remaining = found;
        remaining.close(io);
        break :blk true;
    } else |_| false;
    return .{
        .name = try arena.dupe(u8, name),
        .path = try home.skillPath(arena, location, name),
        .file = try relativeFile(arena, location, name),
        .legacy = location == .legacy,
        .before = before,
        .legacy_remains = legacy_remains,
    };
}

/// SKILL.md for a new skill: frontmatter quoted so no description can break
/// out of it, then the instructions.
pub fn composeAlloc(arena: std.mem.Allocator, input: CreateInput) ![]const u8 {
    const description = std.mem.trim(u8, input.description, " \t\r\n");
    const instructions = std.mem.trim(u8, input.instructions, " \t\r\n");
    if (description.len == 0) return error.SkillDescriptionMissing;
    if (instructions.len == 0) return error.SkillInstructionsMissing;
    if (description.len > MAX_FILE_BYTES or instructions.len > MAX_FILE_BYTES) return error.SkillTooLarge;
    if (!std.unicode.utf8ValidateSlice(description) or !std.unicode.utf8ValidateSlice(instructions)) return error.SkillInvalidUtf8;
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    // The name is quoted too: a bare `123` or `true` is not a YAML string.
    try w.writeAll("---\nname: ");
    try writeQuoted(w, input.name);
    try w.writeAll("\ndescription: ");
    try writeQuoted(w, description);
    try w.print("\n---\n\n{s}\n", .{instructions});
    return out.written();
}

/// What a saved SKILL.md must satisfy.
pub fn validateContent(arena: std.mem.Allocator, name: []const u8, content: []const u8) !void {
    if (content.len > MAX_FILE_BYTES) return error.SkillTooLarge;
    if (!std.unicode.utf8ValidateSlice(content)) return error.SkillInvalidUtf8;
    const frontmatter = try parseFrontmatter(arena, content);
    if (!std.mem.eql(u8, frontmatter.name orelse "", name)) return error.SkillNameMismatch;
    const description = frontmatter.description orelse return error.SkillDescriptionMissing;
    if (description.len == 0) return error.SkillDescriptionMissing;
}

// ---- files -----------------------------------------------------------------------

const Home = struct {
    dir: std.Io.Dir,
    path: []const u8,

    fn close(self: *Home, io: std.Io) void {
        self.dir.close(io);
    }

    fn skillPath(self: Home, arena: std.mem.Allocator, location: Location, name: []const u8) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.path, try relativeFile(arena, location, name) });
    }
};

fn openHome(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8) !Home {
    if (!validId(id)) return error.InvalidParams;
    const path = try std.fs.path.join(arena, &.{ pref_path, DIR_NAME, id });
    const dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.CompanionHomeMissing,
        else => return err,
    };
    return .{ .dir = dir, .path = path };
}

fn relativeFile(arena: std.mem.Allocator, location: Location, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ location.relativeDir(), name, FILE_NAME });
}

/// One folder level, never through a symlink. Null when there is no folder.
fn openChild(io: std.Io, parent: std.Io.Dir, name: []const u8) !?std.Io.Dir {
    const stat = parent.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    switch (stat.kind) {
        .directory => {},
        .sym_link => return error.SkillSymlink,
        else => return null,
    }
    return parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        // Swapped for something else since the stat.
        error.NotDir, error.SymLinkLoop => error.SkillSymlink,
        else => err,
    };
}

fn openLocation(io: std.Io, home: std.Io.Dir, location: Location) !?std.Io.Dir {
    var current = home;
    for (location.parts(), 0..) |part, index| {
        const next = openChild(io, current, part);
        if (index > 0) current.close(io);
        current = (try next) orelse return null;
    }
    return current;
}

/// SKILL.md's stat when it is a regular file, null when there is none.
fn statSkillFile(io: std.Io, skill_dir: std.Io.Dir) !?std.Io.File.Stat {
    const stat = skill_dir.statFile(io, FILE_NAME, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return switch (stat.kind) {
        .file => stat,
        .sym_link => error.SkillSymlink,
        else => null,
    };
}

/// The folder `name` when it holds a SKILL.md.
fn openSkill(io: std.Io, skills_dir: std.Io.Dir, name: []const u8) !?std.Io.Dir {
    var dir = (try openChild(io, skills_dir, name)) orelse return null;
    errdefer dir.close(io);
    if (try statSkillFile(io, dir) == null) {
        dir.close(io);
        return null;
    }
    return dir;
}

const Located = struct {
    dir: std.Io.Dir,
    location: Location,
    stat: std.Io.File.Stat,

    fn close(self: *Located, io: std.Io) void {
        self.dir.close(io);
    }
};

/// Finds a skill the way `list` does: a location whose entry is a symlink is
/// passed over, and is an error only when no other location has the skill.
fn locate(io: std.Io, home: std.Io.Dir, name: []const u8) !Located {
    var linked = false;
    for (std.enums.values(Location)) |location| {
        return (locateIn(io, home, location, name) catch |err| switch (err) {
            error.SkillSymlink => {
                linked = true;
                continue;
            },
            else => return err,
        }) orelse continue;
    }
    return if (linked) error.SkillSymlink else error.SkillNotFound;
}

fn locateIn(io: std.Io, home: std.Io.Dir, location: Location, name: []const u8) !?Located {
    var parent = (try openLocation(io, home, location)) orelse return null;
    defer parent.close(io);
    var dir = (try openChild(io, parent, name)) orelse return null;
    errdefer dir.close(io);
    const stat = (try statSkillFile(io, dir)) orelse {
        dir.close(io);
        return null;
    };
    return .{ .dir = dir, .location = location, .stat = stat };
}

fn readContent(io: std.Io, arena: std.mem.Allocator, skill_dir: std.Io.Dir) ![]const u8 {
    if (try statSkillFile(io, skill_dir) == null) return error.SkillNotFound;
    var file = skill_dir.openFile(io, FILE_NAME, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => return error.SkillNotFound,
        error.SymLinkLoop => return error.SkillSymlink,
        else => return err,
    };
    defer file.close(io);
    var reader = file.reader(io, &.{});
    const content = reader.interface.allocRemaining(arena, .limited(MAX_FILE_BYTES)) catch |err| switch (err) {
        error.StreamTooLong => return error.SkillTooLarge,
        error.ReadFailed => return reader.err orelse error.Unexpected,
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (!std.unicode.utf8ValidateSlice(content)) return error.SkillInvalidUtf8;
    return content;
}

/// The content, or null when it is oversized or not text.
fn readOptional(io: std.Io, arena: std.mem.Allocator, skill_dir: std.Io.Dir) !?[]const u8 {
    return readContent(io, arena, skill_dir) catch |err| switch (err) {
        error.SkillTooLarge, error.SkillInvalidUtf8 => null,
        else => err,
    };
}

fn writeAtomic(io: std.Io, skill_dir: std.Io.Dir, content: []const u8, permissions: std.Io.File.Permissions) !void {
    var atomic = try skill_dir.createFileAtomic(io, FILE_NAME, .{ .replace = true, .permissions = permissions });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, content);
    try atomic.file.sync(io);
    try atomic.replace(io);
}

fn savedResult(arena: std.mem.Allocator, home: Home, location: Location, name: []const u8, before: []const u8, after: []const u8) !Saved {
    return .{
        .name = try arena.dupe(u8, name),
        .path = try home.skillPath(arena, location, name),
        .file = try relativeFile(arena, location, name),
        .legacy = location == .legacy,
        .fingerprint = try fingerprintAlloc(arena, after),
        .before = before,
        .after = after,
    };
}

fn fingerprintAlloc(arena: std.mem.Allocator, content: []const u8) ![]const u8 {
    return arena.dupe(u8, &companion_log.fingerprint(content));
}

fn describe(io: std.Io, arena: std.mem.Allocator, home: Home, name: []const u8, location: Location, count_files: bool) !Skill {
    var skill: Skill = .{
        .name = name,
        .description = "",
        .path = try home.skillPath(arena, location, name),
        .legacy = location == .legacy,
        .other_files = 0,
        .fingerprint = null,
        .problem = .unreadable,
    };
    var located = (locateIn(io, home.dir, location, name) catch return skill) orelse return skill;
    defer located.close(io);
    if (count_files) skill.other_files = countOtherFiles(io, arena, located.dir);
    const content = readContent(io, arena, located.dir) catch |err| {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SkillTooLarge => skill.problem = .too_large,
            error.SkillInvalidUtf8 => skill.problem = .invalid_utf8,
            else => {},
        }
        return skill;
    };
    skill.fingerprint = try fingerprintAlloc(arena, content);
    const frontmatter = parseFrontmatter(arena, content) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidFrontmatter => {
            skill.problem = .invalid_frontmatter;
            return skill;
        },
    };
    skill.description = frontmatter.description orelse "";
    skill.problem = if (frontmatter.name == null or skill.description.len == 0)
        .invalid_frontmatter
    else if (!std.mem.eql(u8, frontmatter.name.?, name))
        .name_mismatch
    else
        null;
    return skill;
}

/// Best effort: a folder that cannot be walked counts what was seen.
fn countOtherFiles(io: std.Io, arena: std.mem.Allocator, skill_dir: std.Io.Dir) usize {
    var walker = skill_dir.walk(arena) catch return 0;
    defer walker.deinit();
    var count: usize = 0;
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file or std.mem.eql(u8, entry.path, FILE_NAME)) continue;
        count += 1;
        if (count == MAX_COUNTED_FILES) break;
    }
    return count;
}

// ---- frontmatter -----------------------------------------------------------------

pub const Frontmatter = struct {
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

const ParseError = error{ InvalidFrontmatter, OutOfMemory };

/// Reads `name` and `description` from the YAML block at the top of a
/// SKILL.md: plain, quoted and `|` / `>` block values. Other keys are skipped.
/// Lenient where real skills are (a plain value may contain `: `).
pub fn parseFrontmatter(arena: std.mem.Allocator, content_raw: []const u8) ParseError!Frontmatter {
    const content = if (std.mem.startsWith(u8, content_raw, "\u{FEFF}")) content_raw["\u{FEFF}".len..] else content_raw;
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, content, '\n');
    if (!isFence(it.first())) return error.InvalidFrontmatter;
    while (it.next()) |raw| {
        if (isFence(raw)) break;
        try lines.append(arena, std.mem.trimEnd(u8, raw, "\r"));
    } else return error.InvalidFrontmatter;

    var out: Frontmatter = .{};
    var in_key = false;
    var index: usize = 0;
    while (index < lines.items.len) {
        const line = lines.items[index];
        if (isBlank(line) or line[0] == '#') {
            index += 1;
            continue;
        }
        // Nested values and lists of a key that is not read here.
        if (isIndented(line) or std.mem.eql(u8, line, "-") or std.mem.startsWith(u8, line, "- ")) {
            if (!in_key) return error.InvalidFrontmatter;
            index += 1;
            continue;
        }
        const key, const rest = splitKey(line) orelse return error.InvalidFrontmatter;
        in_key = true;
        const slot = if (std.mem.eql(u8, key, "name"))
            &out.name
        else if (std.mem.eql(u8, key, "description"))
            &out.description
        else {
            index += 1;
            continue;
        };
        if (slot.* != null) return error.InvalidFrontmatter;
        const value = try parseValue(arena, lines.items, index, rest);
        slot.* = std.mem.trim(u8, value.text, " \t\r\n");
        index = value.next;
    }
    return out;
}

fn isFence(line: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, line, " \t\r"), "---");
}

fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t").len == 0;
}

fn isIndented(line: []const u8) bool {
    return line.len > 0 and (line[0] == ' ' or line[0] == '\t');
}

fn splitKey(line: []const u8) ?struct { []const u8, []const u8 } {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, line, from, ':')) |colon| : (from = colon + 1) {
        if (colon + 1 < line.len and line[colon + 1] != ' ' and line[colon + 1] != '\t') continue;
        var key = std.mem.trimEnd(u8, line[0..colon], " \t");
        if (key.len >= 2 and (key[0] == '"' or key[0] == '\'') and key[key.len - 1] == key[0]) key = key[1 .. key.len - 1];
        if (key.len == 0) return null;
        return .{ key, line[colon + 1 ..] };
    }
    return null;
}

const Value = struct {
    text: []const u8,
    /// First line after the value.
    next: usize,
};

fn parseValue(arena: std.mem.Allocator, lines: []const []const u8, key_index: usize, rest: []const u8) ParseError!Value {
    var index = key_index;
    var text = std.mem.trim(u8, rest, " \t");
    if (text.len == 0 or text[0] == '#') {
        // The value may start on a following indented line.
        index += 1;
        while (index < lines.len and isBlank(lines[index])) index += 1;
        if (index == lines.len or !isIndented(lines[index])) return .{ .text = "", .next = index };
        text = std.mem.trim(u8, lines[index], " \t");
    }
    return switch (text[0]) {
        '"', '\'' => parseQuoted(arena, lines, index, text),
        '|', '>' => parseBlock(arena, lines, index, text),
        // Collections, anchors, tags and reserved characters: not a string.
        '[', ']', '{', '}', '&', '*', '!', '%', '@', '`' => error.InvalidFrontmatter,
        else => parsePlain(arena, lines, index, text),
    };
}

fn parsePlain(arena: std.mem.Allocator, lines: []const []const u8, start: usize, first: []const u8) ParseError!Value {
    var out: std.ArrayList(u8) = .empty;
    var index = start + 1;
    var piece = first;
    var blanks: usize = 0;
    while (true) {
        const kept = stripComment(piece);
        if (kept.len > 0) {
            if (out.items.len > 0) try appendFold(arena, &out, blanks);
            try out.appendSlice(arena, kept);
        }
        // A comment ends the value.
        if (kept.len < piece.len) break;
        blanks = 0;
        while (index < lines.len and isBlank(lines[index])) : (index += 1) blanks += 1;
        if (index == lines.len or !isIndented(lines[index])) break;
        piece = std.mem.trim(u8, lines[index], " \t");
        index += 1;
    }
    const is_null = std.mem.eql(u8, out.items, "~") or std.mem.eql(u8, out.items, "null");
    return .{ .text = if (is_null) "" else out.items, .next = index };
}

fn stripComment(text: []const u8) []const u8 {
    for (text, 0..) |byte, index| {
        if (byte == '#' and (index == 0 or text[index - 1] == ' ' or text[index - 1] == '\t')) return std.mem.trimEnd(u8, text[0..index], " \t");
    }
    return text;
}

/// A line break inside a folded value: a space, or one newline per blank line.
fn appendFold(arena: std.mem.Allocator, out: *std.ArrayList(u8), blanks: usize) !void {
    if (blanks == 0) return out.append(arena, ' ');
    try out.appendNTimes(arena, '\n', blanks);
}

fn parseQuoted(arena: std.mem.Allocator, lines: []const []const u8, start: usize, first: []const u8) ParseError!Value {
    const quote = first[0];
    var out: std.ArrayList(u8) = .empty;
    // Trailing spaces before a line break are dropped, escaped ones are not.
    var literal_from: usize = 0;
    var index = start;
    var line = first[1..];
    while (true) {
        var joined = false;
        var pos: usize = 0;
        while (pos < line.len) {
            const byte = line[pos];
            pos += 1;
            if (byte == quote) {
                if (quote == '\'' and pos < line.len and line[pos] == '\'') {
                    try out.append(arena, '\'');
                    pos += 1;
                    continue;
                }
                const tail = line[pos..];
                if (!isBlank(tail) and (!isIndented(tail) or !isBlank(stripComment(tail)))) return error.InvalidFrontmatter;
                return .{ .text = out.items, .next = index + 1 };
            }
            if (byte == '\\' and quote == '"') {
                if (pos == line.len) {
                    joined = true;
                } else {
                    pos = try appendEscape(arena, &out, line, pos);
                }
                literal_from = out.items.len;
                continue;
            }
            try out.append(arena, byte);
        }
        if (!joined) {
            while (out.items.len > literal_from and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t')) out.items.len -= 1;
        }
        var blanks: usize = 0;
        index += 1;
        while (index < lines.len and isBlank(lines[index])) : (index += 1) blanks += 1;
        if (index == lines.len or !isIndented(lines[index])) return error.InvalidFrontmatter;
        if (!joined or blanks > 0) try appendFold(arena, &out, blanks);
        line = std.mem.trimStart(u8, lines[index], " \t");
    }
}

/// Decodes the escape whose letter is at `pos`; returns the position after it.
fn appendEscape(arena: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8, pos: usize) ParseError!usize {
    const digits: usize = switch (line[pos]) {
        'x' => 2,
        'u' => 4,
        'U' => 8,
        else => 0,
    };
    if (pos + 1 + digits > line.len) return error.InvalidFrontmatter;
    const codepoint: u32 = switch (line[pos]) {
        '0' => 0,
        'a' => 0x07,
        'b' => 0x08,
        't', '\t' => '\t',
        'n' => '\n',
        'v' => 0x0B,
        'f' => 0x0C,
        'r' => '\r',
        'e' => 0x1B,
        ' ', '"', '/', '\\' => line[pos],
        'N' => 0x85,
        '_' => 0xA0,
        'L' => 0x2028,
        'P' => 0x2029,
        'x', 'u', 'U' => std.fmt.parseInt(u32, line[pos + 1 ..][0..digits], 16) catch return error.InvalidFrontmatter,
        else => return error.InvalidFrontmatter,
    };
    var buffer: [4]u8 = undefined;
    const scalar = std.math.cast(u21, codepoint) orelse return error.InvalidFrontmatter;
    const len = std.unicode.utf8Encode(scalar, &buffer) catch return error.InvalidFrontmatter;
    try out.appendSlice(arena, buffer[0..len]);
    return pos + 1 + digits;
}

fn parseBlock(arena: std.mem.Allocator, lines: []const []const u8, start: usize, header: []const u8) ParseError!Value {
    const folded = header[0] == '>';
    var indent: usize = 0;
    // Chomping (+/-) only affects trailing newlines, which are trimmed anyway.
    for (stripComment(header)[1..]) |byte| switch (byte) {
        '+', '-' => {},
        '1'...'9' => indent = byte - '0',
        else => return error.InvalidFrontmatter,
    };
    var out: std.ArrayList(u8) = .empty;
    var blanks: usize = 0;
    var previous_deeper = false;
    var index = start + 1;
    while (index < lines.len) : (index += 1) {
        const line = lines[index];
        if (isBlank(line)) {
            blanks += 1;
            continue;
        }
        const leading = line.len - std.mem.trimStart(u8, line, " ").len;
        if (indent == 0) indent = leading;
        if (leading == 0 or leading < indent) break;
        const text = line[indent..];
        const deeper = isIndented(text);
        if (out.items.len > 0) {
            if (folded and !deeper and !previous_deeper) {
                try appendFold(arena, &out, blanks);
            } else try out.appendNTimes(arena, '\n', blanks + 1);
        }
        try out.appendSlice(arena, text);
        blanks = 0;
        previous_deeper = deeper;
    }
    return .{ .text = out.items, .next = index };
}

/// A YAML double-quoted string on one line.
fn writeQuoted(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    var it = (std.unicode.Utf8View.initUnchecked(text)).iterator();
    while (it.nextCodepointSlice()) |slice| {
        const codepoint = std.unicode.utf8Decode(slice) catch unreachable;
        switch (codepoint) {
            '"', '\\' => try w.print("\\{s}", .{slice}),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F...0x9F => try w.print("\\x{x:0>2}", .{codepoint}),
            // YAML 1.1 readers take these as line breaks or drop them.
            0x2028, 0x2029, 0xFEFF, 0xFFFE, 0xFFFF => try w.print("\\u{x:0>4}", .{codepoint}),
            else => try w.writeAll(slice),
        }
    }
    try w.writeByte('"');
}

// ---- tests ----------------------------------------------------------------------

const TestHome = struct {
    tmp: std.testing.TmpDir,
    pref_buf: [std.Io.Dir.max_path_bytes]u8,
    pref: []const u8,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *TestHome) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.pref = self.pref_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.pref_buf)];
        try self.tmp.dir.createDirPath(std.testing.io, "companions/cmp_a");
        try self.tmp.dir.createDirPath(std.testing.io, "companions/cmp_b");
        self.arena_state = .init(std.testing.allocator);
    }

    fn deinit(self: *TestHome) void {
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn arena(self: *TestHome) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    /// Writes `path` below cmp_a's home.
    fn put(self: *TestHome, path: []const u8, data: []const u8) !void {
        const full = try std.fmt.allocPrint(self.arena(), "companions/cmp_a/{s}", .{path});
        try self.tmp.dir.createDirPath(std.testing.io, std.fs.path.dirname(full).?);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = full, .data = data });
    }

    fn get(self: *TestHome, path: []const u8) ![]const u8 {
        const full = try std.fmt.allocPrint(self.arena(), "companions/cmp_a/{s}", .{path});
        return self.tmp.dir.readFileAlloc(std.testing.io, full, self.arena(), .unlimited);
    }

    fn link(self: *TestHome, target: []const u8, path: []const u8) !void {
        const full = try std.fmt.allocPrint(self.arena(), "companions/cmp_a/{s}", .{path});
        try self.tmp.dir.createDirPath(std.testing.io, std.fs.path.dirname(full).?);
        self.tmp.dir.symLink(std.testing.io, target, full, .{ .is_directory = true }) catch return error.SkipZigTest;
    }

    fn listAll(self: *TestHome) !Listing {
        return list(std.testing.io, self.arena(), self.pref, "cmp_a", .{});
    }
};

fn testSkill(comptime name: []const u8, comptime description: []const u8) []const u8 {
    return "---\nname: " ++ name ++ "\ndescription: " ++ description ++ "\n---\n\nBody of " ++ name ++ ".\n";
}

test "companion skills: both locations are listed by name and the canonical copy wins" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    try std.testing.expectEqual(@as(usize, 0), (try t.listAll()).total);
    try std.testing.expectEqual(@as(usize, 0), (try list(std.testing.io, t.arena(), t.pref, "cmp_missing", .{})).total);

    try t.put(".agents/skills/zeta/SKILL.md", testSkill("zeta", "Old place"));
    try t.put(".agents/skills/both/SKILL.md", testSkill("both", "Legacy copy"));
    try t.put("skills/both/SKILL.md", testSkill("both", "Canonical copy"));
    try t.put("skills/both/scripts/run.sh", "echo hi\n");
    try t.put("skills/both/notes.md", "n\n");
    try t.put("skills/alpha/SKILL.md", testSkill("alpha", "First"));
    // Not skills: no SKILL.md, an invalid name, a loose file.
    try t.put("skills/empty/readme.md", "x");
    try t.put("skills/Bad_Name/SKILL.md", testSkill("bad", "x"));
    try t.put("skills/loose", "x");

    const listing = try t.listAll();
    try std.testing.expectEqual(@as(usize, 3), listing.total);
    try std.testing.expectEqualStrings("alpha", listing.skills[0].name);
    try std.testing.expectEqualStrings("both", listing.skills[1].name);
    try std.testing.expectEqualStrings("Canonical copy", listing.skills[1].description);
    try std.testing.expectEqual(@as(usize, 2), listing.skills[1].other_files);
    try std.testing.expect(!listing.skills[1].legacy);
    try std.testing.expectEqualStrings("zeta", listing.skills[2].name);
    try std.testing.expect(listing.skills[2].legacy);
    try std.testing.expectEqual(@as(?Problem, null), listing.skills[2].problem);
    const zeta_path = try std.fs.path.join(t.arena(), &.{ t.pref, "companions/cmp_a/.agents/skills/zeta/SKILL.md" });
    try std.testing.expectEqualStrings(zeta_path, listing.skills[2].path);
    const content = try read(std.testing.io, t.arena(), t.pref, "cmp_a", "both");
    try std.testing.expect(std.mem.indexOf(u8, content.content, "Canonical copy") != null);
    try std.testing.expectEqualStrings(listing.skills[1].fingerprint.?, content.fingerprint);
    // Another companion sees none of it.
    try std.testing.expectEqual(@as(usize, 0), (try list(std.testing.io, t.arena(), t.pref, "cmp_b", .{})).total);
    try std.testing.expectError(error.SkillNotFound, read(std.testing.io, t.arena(), t.pref, "cmp_b", "both"));

    // The list is capped but the total is not.
    for (0..MAX_SKILLS) |index| {
        try t.put(try std.fmt.allocPrint(t.arena(), "skills/n-{d:0>3}/SKILL.md", .{index}), "x");
    }
    const capped = try t.listAll();
    try std.testing.expectEqual(MAX_SKILLS, capped.skills.len);
    try std.testing.expectEqual(MAX_SKILLS + 3, capped.total);
}

test "companion skills: every method is paired with the right scope and mutations drain" {
    const headless = @import("headless");
    const access = headless.access_protocol;
    for (READ_METHODS) |method| {
        try std.testing.expectEqual(access.scopeBit(.chat_read), access.requiredScopeMaskForRpc(method) orelse return error.PairedMethodUnreachable);
        try std.testing.expect(!headless.isMutatingMethod(method));
    }
    for (MUTATING_METHODS) |method| {
        try std.testing.expectEqual(access.scopeBit(.chat_write), access.requiredScopeMaskForRpc(method) orelse return error.PairedMethodUnreachable);
        try std.testing.expect(headless.isMutatingMethod(method));
    }
}

test "companion skills: every module error has a code and a sentence" {
    const errors = [_]anyerror{
        error.InvalidSkillName, error.SkillNotFound,      error.SkillExists,       error.SkillConflict,           error.SkillTooLarge,            error.SkillInvalidUtf8,
        error.SkillSymlink,     error.InvalidFrontmatter, error.SkillNameMismatch, error.SkillDescriptionMissing, error.SkillInstructionsMissing, error.CompanionHomeMissing,
    };
    for (errors) |err| {
        try std.testing.expect(errorCode(err) != null);
        try std.testing.expect(errorMessage(err) != null);
    }
    try std.testing.expect(errorCode(error.AccessDenied) == null);
}

test "companion skills: names, ids and traversal are refused everywhere" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const io = std.testing.io;
    const arena = t.arena();
    const long: [MAX_NAME_BYTES + 1]u8 = @splat('a');
    for ([_][]const u8{ "", "..", ".", "a/b", "../cmp_b", "Upper", "under_score", "sp ace", "a.b", "a\x00", &long }) |name| {
        try std.testing.expectError(error.InvalidSkillName, read(io, arena, t.pref, "cmp_a", name));
        try std.testing.expectError(error.InvalidSkillName, remove(io, arena, t.pref, "cmp_a", name));
        try std.testing.expectError(error.InvalidSkillName, write(io, arena, t.pref, "cmp_a", .{ .name = name, .content = "x" }));
        try std.testing.expectError(error.InvalidSkillName, create(io, arena, t.pref, "cmp_a", .{ .name = name, .description = "d", .instructions = "i" }));
    }
    try std.testing.expect(validName(long[0..MAX_NAME_BYTES]));
    for ([_][]const u8{ "", "..", "cmp_a/../cmp_b", "/etc" }) |id| {
        try std.testing.expectError(error.InvalidParams, list(io, arena, t.pref, id, .{}));
        try std.testing.expectError(error.InvalidParams, read(io, arena, t.pref, id, "x"));
    }
    try std.testing.expectError(error.CompanionHomeMissing, create(io, arena, t.pref, "cmp_missing", .{ .name = "x", .description = "d", .instructions = "i" }));
}

test "companion skills: symlinks are skipped in lists and refused for read, write and remove" {
    const io = std.testing.io;
    const outside = "companions/cmp_b/skills/secret/SKILL.md";
    const content = testSkill("secret", "Not yours");
    const Case = struct { target: []const u8, path: []const u8 };
    for ([_]Case{
        .{ .target = "../cmp_b/skills", .path = "skills" },
        .{ .target = "../cmp_b", .path = ".agents" },
        .{ .target = "../../cmp_b/skills", .path = ".agents/skills" },
        .{ .target = "../../cmp_b/skills/secret", .path = "skills/secret" },
        .{ .target = "../../../cmp_b/skills/secret/SKILL.md", .path = "skills/secret/SKILL.md" },
        .{ .target = "../../../../cmp_b/skills/secret/SKILL.md", .path = ".agents/skills/secret/SKILL.md" },
    }) |case| {
        var t: TestHome = undefined;
        try t.init();
        defer t.deinit();
        const arena = t.arena();
        try t.tmp.dir.createDirPath(io, std.fs.path.dirname(outside).?);
        try t.tmp.dir.writeFile(io, .{ .sub_path = outside, .data = content });
        try t.link(case.target, case.path);
        try std.testing.expectEqual(@as(usize, 0), (try t.listAll()).total);
        try std.testing.expectError(error.SkillSymlink, read(io, arena, t.pref, "cmp_a", "secret"));
        try std.testing.expectError(error.SkillSymlink, write(io, arena, t.pref, "cmp_a", .{ .name = "secret", .content = content }));
        try std.testing.expectError(error.SkillSymlink, remove(io, arena, t.pref, "cmp_a", "secret"));
        try std.testing.expectEqualStrings(content, try t.tmp.dir.readFileAlloc(io, outside, arena, .unlimited));
    }
    // New skills are not created through a linked folder either.
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    try t.link("../cmp_b", "skills");
    try std.testing.expectError(error.SkillSymlink, create(io, t.arena(), t.pref, "cmp_a", .{ .name = "x", .description = "d", .instructions = "i" }));
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.access(io, "companions/cmp_b/x", .{}));
}

test "companion skills: frontmatter variants" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { yaml: []const u8, description: []const u8 };
    for ([_]Case{
        .{ .yaml = "description: Plain text: with a colon", .description = "Plain text: with a colon" },
        .{ .yaml = "description: Issue#12 # a comment", .description = "Issue#12" },
        .{ .yaml = "description: First line\n  second line\n\n  after a blank", .description = "First line second line\nafter a blank" },
        .{ .yaml = "description:\n  On the next line", .description = "On the next line" },
        .{ .yaml = "description: \"A \\\"quoted\\\" \\u2014 value: yes\" # note", .description = "A \"quoted\" \u{2014} value: yes" },
        .{ .yaml = "description: \"wraps  \n  here\\n\\\n  joined\"", .description = "wraps here\njoined" },
        .{ .yaml = "description: 'It''s #1'", .description = "It's #1" },
        .{ .yaml = "description: >\n  Folded\n  text\n\n  second", .description = "Folded text\nsecond" },
        .{ .yaml = "description: >-\n  Folded\n    deeper\n  back", .description = "Folded\n  deeper\nback" },
        .{ .yaml = "description: |\n  Line one\n  Line two\n", .description = "Line one\nLine two" },
        .{ .yaml = "description: |2-\n    kept\n  base", .description = "kept\nbase" },
        .{ .yaml = "# comment\nallowed-tools:\n- Bash\nmetadata:\n  description: nested\n\"description\": Real", .description = "Real" },
        .{ .yaml = "description: ~", .description = "" },
        .{ .yaml = "description:", .description = "" },
    }) |case| {
        for ([_][]const u8{ "\n", "\r\n" }) |newline| {
            const text = try std.mem.replaceOwned(u8, arena, try std.fmt.allocPrint(arena, "---\n{s}\nname: demo\n---\nBody\n", .{case.yaml}), "\n", newline);
            const parsed = try parseFrontmatter(arena, text);
            try std.testing.expectEqualStrings("demo", parsed.name.?);
            try std.testing.expectEqualStrings(case.description, parsed.description.?);
        }
    }
    for ([_][]const u8{
        "",
        "# Just markdown\n",
        "---\nname: x\ndescription: never closed\n",
        "---\nname: x\nno colon here\n---\n",
        "---\n  indented: first\n---\n",
        "---\ndescription: \"open\nname: x\n---\n",
        "---\ndescription: \"bad \\q\"\n---\n",
        "---\ndescription: \"a\" b\n---\n",
        "---\ndescription: [a, b]\n---\n",
        "---\ndescription: a\ndescription: b\n---\n",
    }) |text| try std.testing.expectError(error.InvalidFrontmatter, parseFrontmatter(arena, text));
}

test "companion skills: bad files stay listed and never come back truncated" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const io = std.testing.io;
    const arena = t.arena();
    const head = "---\nname: big\ndescription: Big\n---\n";
    const big = try arena.alloc(u8, MAX_FILE_BYTES + 1);
    @memset(big, 'x');
    @memcpy(big[0..head.len], head);
    try t.put("skills/big/SKILL.md", big);
    try t.put("skills/binary/SKILL.md", "---\nname: binary\n\xff\xfe");
    try t.put("skills/good/SKILL.md", testSkill("good", "Works"));
    try t.put("skills/none/SKILL.md", "# No frontmatter\n");
    try t.put("skills/other/SKILL.md", testSkill("different", "Named differently"));

    const skills = (try t.listAll()).skills;
    try std.testing.expectEqual(@as(usize, 5), skills.len);
    const problems = [_]?Problem{ .too_large, .invalid_utf8, null, .invalid_frontmatter, .name_mismatch };
    for (skills, problems) |skill, problem| try std.testing.expectEqual(problem, skill.problem);
    try std.testing.expectEqualStrings("", skills[0].description);
    try std.testing.expectEqual(@as(?[]const u8, null), skills[0].fingerprint);
    try std.testing.expectEqualStrings("", skills[3].description);
    try std.testing.expectError(error.SkillTooLarge, read(io, arena, t.pref, "cmp_a", "big"));
    try std.testing.expectError(error.SkillInvalidUtf8, read(io, arena, t.pref, "cmp_a", "binary"));
    try std.testing.expectEqualStrings("# No frontmatter\n", (try read(io, arena, t.pref, "cmp_a", "none")).content);

    // Exactly at the cap is complete; saves over it are refused.
    try t.put("skills/big/SKILL.md", big[0..MAX_FILE_BYTES]);
    try std.testing.expectEqual(MAX_FILE_BYTES, (try read(io, arena, t.pref, "cmp_a", "big")).content.len);
    try std.testing.expectError(error.SkillTooLarge, write(io, arena, t.pref, "cmp_a", .{ .name = "big", .content = big }));
    // A file that cannot be read whole can still be replaced, but never by
    // an edit that claims to know its version.
    const fixed = testSkill("binary", "Fixed");
    try std.testing.expectError(error.SkillConflict, write(io, arena, t.pref, "cmp_a", .{ .name = "binary", .content = fixed, .expected_fingerprint = "0123456789abcdef" }));
    _ = try write(io, arena, t.pref, "cmp_a", .{ .name = "binary", .content = fixed });
    try std.testing.expectEqualStrings(fixed, try t.get("skills/binary/SKILL.md"));
}

test "companion skills: create, write, conflict and remove" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    const io = std.testing.io;
    const arena = t.arena();

    // A description cannot break out of the frontmatter.
    const hostile = "Says \"hi\" \\ back\n---\nname: evil # \u{2028}x\x01";
    const created = try create(io, arena, t.pref, "cmp_a", .{ .name = "123", .description = hostile, .instructions = "# Do it\n\nStep one.\n\n" });
    try std.testing.expect(!created.legacy);
    try std.testing.expectEqualStrings("skills/123/SKILL.md", created.file);
    try std.testing.expectEqualStrings("", created.before);
    try std.testing.expect(std.mem.endsWith(u8, created.after, "\n---\n\n# Do it\n\nStep one.\n"));
    try std.testing.expectEqualStrings(created.after, try t.get("skills/123/SKILL.md"));
    const listing = try t.listAll();
    try std.testing.expectEqual(@as(usize, 1), listing.total);
    try std.testing.expectEqualStrings(hostile, listing.skills[0].description);
    try std.testing.expectEqual(@as(?Problem, null), listing.skills[0].problem);
    try std.testing.expectEqual(@as(usize, 0), listing.skills[0].other_files);
    try std.testing.expectEqualStrings(created.fingerprint, listing.skills[0].fingerprint.?);

    // Taken names fail in either location; incomplete input never lands.
    try t.put(".agents/skills/old/SKILL.md", testSkill("old", "Legacy"));
    try t.put(".agents/skills/old/data.txt", "keep");
    try t.put(".agents/skills/sibling/SKILL.md", testSkill("sibling", "Stays"));
    for ([_][]const u8{ "123", "old" }) |name| {
        try std.testing.expectError(error.SkillExists, create(io, arena, t.pref, "cmp_a", .{ .name = name, .description = "d", .instructions = "i" }));
    }
    try std.testing.expectError(error.SkillDescriptionMissing, create(io, arena, t.pref, "cmp_a", .{ .name = "x", .description = " \n", .instructions = "i" }));
    try std.testing.expectError(error.SkillInstructionsMissing, create(io, arena, t.pref, "cmp_a", .{ .name = "x", .description = "d", .instructions = "" }));

    // Writes land where the skill lives and need matching frontmatter.
    const opened = try read(io, arena, t.pref, "cmp_a", "old");
    const edit = testSkill("old", "Edited by the companion");
    const saved = try write(io, arena, t.pref, "cmp_a", .{ .name = "old", .content = edit, .expected_fingerprint = opened.fingerprint });
    try std.testing.expect(saved.legacy);
    try std.testing.expectEqualStrings(".agents/skills/old/SKILL.md", saved.file);
    try std.testing.expectEqualStrings(opened.content, saved.before);
    try std.testing.expectEqualStrings(edit, try t.get(".agents/skills/old/SKILL.md"));
    try std.testing.expectError(error.FileNotFound, t.get("skills/old/SKILL.md"));
    try std.testing.expectError(error.SkillConflict, write(io, arena, t.pref, "cmp_a", .{ .name = "old", .content = testSkill("old", "Stale UI save"), .expected_fingerprint = opened.fingerprint }));
    try std.testing.expectError(error.SkillNameMismatch, write(io, arena, t.pref, "cmp_a", .{ .name = "old", .content = testSkill("new", "x") }));
    try std.testing.expectError(error.SkillDescriptionMissing, write(io, arena, t.pref, "cmp_a", .{ .name = "old", .content = "---\nname: old\n---\nBody" }));
    try std.testing.expectError(error.InvalidFrontmatter, write(io, arena, t.pref, "cmp_a", .{ .name = "old", .content = "Body" }));
    try std.testing.expectError(error.SkillNotFound, write(io, arena, t.pref, "cmp_a", .{ .name = "ghost", .content = testSkill("ghost", "x") }));
    try std.testing.expectEqualStrings(edit, try t.get(".agents/skills/old/SKILL.md"));
    try std.testing.expectEqual(@as(usize, 1), (try t.listAll()).skills[1].other_files);

    // Removing deletes the folder, leaves siblings and does not follow links.
    try t.put("precious/file.txt", "safe");
    try t.link("../../../precious", ".agents/skills/old/linked");
    const removed = try remove(io, arena, t.pref, "cmp_a", "old");
    try std.testing.expect(removed.legacy and !removed.legacy_remains);
    try std.testing.expectEqualStrings(edit, removed.before);
    try std.testing.expectError(error.FileNotFound, t.get(".agents/skills/old/data.txt"));
    try std.testing.expectEqualStrings("safe", try t.get("precious/file.txt"));
    try std.testing.expectEqualStrings(testSkill("sibling", "Stays"), try t.get(".agents/skills/sibling/SKILL.md"));
    try std.testing.expectError(error.SkillNotFound, remove(io, arena, t.pref, "cmp_a", "old"));

    // Removing a canonical skill reports the legacy copy it was hiding.
    try t.put("skills/sibling/SKILL.md", testSkill("sibling", "Canonical"));
    const shadowing = try remove(io, arena, t.pref, "cmp_a", "sibling");
    try std.testing.expect(!shadowing.legacy and shadowing.legacy_remains);
    try std.testing.expectEqualStrings("Stays", (try t.listAll()).skills[1].description);
}
