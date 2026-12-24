//! Exercises the real operating system key store and the encrypted file, for a
//! person or CI to run by hand. Never installed or shipped.
//!
//! It uses its own service name, so it can't reach Verde's own key. It works
//! only in a folder it made itself, which it marks with a file, and refuses any
//! other, so it can't reach Verde's own files either. `clean` removes
//! everything it made.
//!
//!     connection-store-check all <new folder>       every check that needs one program
//!     connection-store-check save <folder>          save a made-up value and keep it
//!     connection-store-check state <folder> [want]  print the state; fail if it isn't `want`
//!     connection-store-check read <folder> [want]   the same, and compare the made-up value
//!     connection-store-check fresh <folder>         start fresh, setting the file aside
//!     connection-store-check restore <folder>       put the newest set-aside file back
//!     connection-store-check swap <folder>          the same, even if the current file has sign-ins
//!     connection-store-check forget <folder>        remove the made-up value from the set-aside files
//!     connection-store-check delete <folder>        delete the newest set-aside file and its key
//!     connection-store-check clean <folder>         remove the folder's key and files
//!
//! `want` is a state name such as `ready` or `key_from_other_build`.
//! `zig build connection-store-check` in `packages/daemon` builds it. It has no
//! dependencies, so from the repository root this works too:
//!
//!     zig build-exe packages/desktop/src/connection_store_check.zig -lc
//!
//! On a Mac add `-framework Security -framework CoreFoundation`. There, also
//! build a second copy with another `-O`, sign both with one `--identifier`,
//! and `read` with it what the first one saved: ad-hoc signing should give
//! `key_from_other_build`, a Developer ID `ready`. A copy signed under another
//! identifier must be refused, and over SSH the first copy should say
//! `store_locked`.

const std = @import("std");
const builtin = @import("builtin");
const key_store = @import("daemon/connection_key_store.zig");
const connection_vault = @import("daemon/connection_vault.zig");

const SERVICE = "dev.verdeai.connections-storage-check";
/// Only this program makes it, so a folder without it isn't ours to touch.
const MARKER = ".connection-store-check";
const CONNECTION = "check";
const VALUE = "made-up-value-not-a-real-sign-in";
const WRITERS = 4;
const ROUNDS = 6;

const Check = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    system: key_store.SystemStore,

    fn open(self: *Check) !connection_vault.Vault {
        return connection_vault.Vault.open(self.allocator, self.io, .{ .data_dir = self.dir, .keys = self.system.keyStore() });
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return usage();
    var check: Check = .{
        .allocator = init.gpa,
        .io = init.io,
        .dir = args[2],
        .system = .{ .allocator = init.gpa, .io = init.io, .service = SERVICE },
    };
    const action = args[1];
    const want: ?connection_vault.State = if (args.len > 3 and !std.mem.eql(u8, action, "write"))
        std.meta.stringToEnum(connection_vault.State, args[3]) orelse return usage()
    else
        null;
    const saving = std.mem.eql(u8, action, "save");
    switch (try folder(&check)) {
        .ours => {},
        .absent => if (saving) try mark(&check, true) else for ([_][]const u8{ "fresh", "restore", "swap", "forget", "delete", "clean", "write" }) |needs_folder| {
            if (!std.mem.eql(u8, action, needs_folder)) continue;
            std.debug.print("there is no folder {s}\n", .{check.dir});
            return 64;
        },
        .foreign => {
            std.debug.print("this program did not make {s}, so it is left alone\n", .{check.dir});
            return 64;
        },
    }
    if (saving) {
        var vault = try check.open();
        defer vault.close();
        const saved = vault.put(CONNECTION, .oauth, VALUE) catch |err| return refused("save", err);
        std.debug.print("{s}: {s}\n", .{ @tagName(saved), saved.message() });
        return 0;
    }
    if (std.mem.eql(u8, action, "fresh")) return startFresh(&check);
    if (std.mem.eql(u8, action, "restore")) return restore(&check, false);
    if (std.mem.eql(u8, action, "swap")) return restore(&check, true);
    if (std.mem.eql(u8, action, "forget")) return forget(&check);
    if (std.mem.eql(u8, action, "delete")) return delete(&check);
    if (std.mem.eql(u8, action, "state")) return expectState(&check, want, false);
    if (std.mem.eql(u8, action, "read")) return expectState(&check, want orelse .ready, true);
    if (std.mem.eql(u8, action, "clean")) return clean(&check);
    if (std.mem.eql(u8, action, "write") and args.len > 3) return write(&check, args[3]);
    if (std.mem.eql(u8, action, "all")) {
        mark(&check, false) catch |err| {
            std.debug.print("give a folder that doesn't exist yet: {s}\n", .{@errorName(err)});
            return 64;
        };
        const passed = all(&check, try std.process.executablePathAlloc(init.io, arena)) catch |err| failed: {
            std.debug.print("FAIL {s}\n", .{@errorName(err)});
            break :failed false;
        };
        const cleaned = try clean(&check) == 0;
        std.debug.print("{s}\n", .{if (passed and cleaned) "ALL PASSED" else "FAILED"});
        return if (passed and cleaned) 0 else 1;
    }
    return usage();
}

fn usage() u8 {
    std.debug.print("usage: connection-store-check all|save|state|read|fresh|restore|swap|forget|delete|clean <folder> [state]\n", .{});
    return 64;
}

fn folder(check: *Check) !enum { ours, absent, foreign } {
    var dir = std.Io.Dir.cwd().openDir(check.io, check.dir, .{}) catch |err|
        return if (err == error.FileNotFound) .absent else err;
    defer dir.close(check.io);
    const stat = dir.statFile(check.io, MARKER, .{ .follow_symlinks = false }) catch |err|
        return if (err == error.FileNotFound) .foreign else err;
    return if (stat.kind == .file) .ours else .foreign;
}

/// Makes the folder, which must be new, and marks it as this program's.
fn mark(check: *Check, parents: bool) !void {
    const cwd = std.Io.Dir.cwd();
    if (parents) if (std.fs.path.dirname(check.dir)) |parent| try cwd.createDirPath(check.io, parent);
    try cwd.createDir(check.io, check.dir, .default_dir);
    var dir = try cwd.openDir(check.io, check.dir, .{});
    defer dir.close(check.io);
    var file = try dir.createFile(check.io, MARKER, .{ .exclusive = true });
    file.close(check.io);
}

/// Verde leaves the key of an empty file it replaces where it is. Here nothing
/// would remember it for `clean`, so it goes now.
fn putBack(check: *Check, vault: *connection_vault.Vault, name: []const u8, replacing: ?[]const u8) (connection_vault.Error || error{KeyNotDeleted})!?[]u8 {
    var buffer: connection_vault.NameBuffer = undefined;
    const replaced = currentKeyName(check, &buffer) catch null;
    const newer = try vault.restore(check.allocator, name, replacing);
    if (newer == null) if (replaced) |key_name| switch (check.system.keyStore().erase(key_name)) {
        .ok, .missing, .not_visible => {},
        else => return error.KeyNotDeleted,
    };
    return newer;
}

fn startFresh(check: *Check) !u8 {
    var vault = try check.open();
    defer vault.close();
    const aside = vault.startFresh(check.allocator) catch |err| return refused("fresh", err);
    defer check.allocator.free(aside);
    std.debug.print("set aside as {s}\n", .{aside});
    return 0;
}

fn restore(check: *Check, swap: bool) !u8 {
    var vault = try check.open();
    defer vault.close();
    const items = try vault.listSetAside(check.allocator);
    defer connection_vault.freeSetAside(check.allocator, items);
    if (items.len == 0) {
        std.debug.print("nothing is set aside\n", .{});
        return 1;
    }
    const current: ?connection_vault.FileId = if (swap) vault.currentFile() catch |err| return refused("swap", err) else null;
    const newer = putBack(check, &vault, items[0].name, if (current) |*id| id else null) catch |err| switch (err) {
        error.KeyNotDeleted => return err,
        else => |refusal| return refused("restore", refusal),
    };
    if (newer) |name| {
        defer check.allocator.free(name);
        std.debug.print("put back; the newer file is set aside as {s}\n", .{name});
    } else std.debug.print("put back\n", .{});
    return 0;
}

fn forget(check: *Check) !u8 {
    var vault = try check.open();
    defer vault.close();
    var cleared = vault.removeFromSetAside(check.allocator, CONNECTION) catch |err| return refused("forget", err);
    defer cleared.deinit(check.allocator);
    std.debug.print("removed from {d} file(s)\n", .{cleared.files});
    for (cleared.left) |item| std.debug.print("may still be in {s}: {s}\n", .{ item.name, @tagName(item.state) });
    return if (cleared.left.len == 0) 0 else 1;
}

fn delete(check: *Check) !u8 {
    var vault = try check.open();
    defer vault.close();
    const items = try vault.listSetAside(check.allocator);
    defer connection_vault.freeSetAside(check.allocator, items);
    if (items.len == 0) {
        std.debug.print("nothing is set aside\n", .{});
        return 1;
    }
    const deleted = vault.deleteSetAside(items[0].name) catch |err| return refused("delete", err);
    std.debug.print("{s}: {s}\n", .{ @tagName(deleted), deleted.message() });
    return 0;
}

fn refused(action: []const u8, err: connection_vault.Error) u8 {
    std.debug.print("{s} refused: {s}\n", .{ action, @errorName(err) });
    if (connection_vault.stateOf(err)) |state| std.debug.print("{s}: {s}\n", .{ @tagName(state), state.message() });
    return 1;
}

fn expectState(check: *Check, want: ?connection_vault.State, read: bool) !u8 {
    var vault = try check.open();
    defer vault.close();
    const state = try vault.state();
    std.debug.print("{s}: {s}\n", .{ @tagName(state), state.message() });
    if (want) |expected| if (state != expected) {
        std.debug.print("FAIL wanted {s}\n", .{@tagName(expected)});
        return 1;
    };
    if (read and state == .ready) try expectValue(&vault, CONNECTION, VALUE);
    return 0;
}

fn all(check: *Check, self_path: []const u8) !bool {
    var vault = try check.open();
    defer vault.close();
    const state = try vault.state();
    std.debug.print("{s}: {s}\n", .{ @tagName(state), state.message() });
    if (state != .ready) return false;
    step("the store answers");

    try put(&vault, VALUE, .saved);
    try expectValue(&vault, CONNECTION, VALUE);
    step("save and read back");

    try put(&vault, "second", .saved);
    var again = try check.open();
    defer again.close();
    try expectValue(&again, CONNECTION, "second");
    step("replace, and read with a key fetched again");

    var children: [WRITERS]std.process.Child = undefined;
    var started: usize = 0;
    defer for (children[0..started]) |*child| child.kill(check.io);
    for (&children, 0..) |*child, index| {
        var name: [1]u8 = .{'0' + @as(u8, @intCast(index))};
        child.* = try std.process.spawn(check.io, .{ .argv = &.{ self_path, "write", check.dir, &name } });
        started += 1;
    }
    for (&children) |*child| {
        const term = try child.wait(check.io);
        if (term != .exited or term.exited != 0) return error.WriterFailed;
    }
    started = 0;
    const items = try vault.list(check.allocator);
    defer connection_vault.freeList(check.allocator, items);
    if (items.len != 1 + WRITERS * ROUNDS) return error.LostWrites;
    for (items) |item| if (!std.mem.eql(u8, item.id, CONNECTION)) try expectValue(&vault, item.id, item.id);
    step("several processes saving at once");

    if (!try vault.remove(CONNECTION)) return error.NothingRemoved;
    if (try vault.get(check.allocator, CONNECTION) != null) return error.StillThere;
    step("remove");

    // A key deleted behind the back of a running Verde.
    if (try eraseKeys(check) != 1) return error.UnexpectedKeyCount;
    try put(&vault, VALUE, .key_put_back);
    var restarted = try check.open();
    defer restarted.close();
    try expectValue(&restarted, CONNECTION, VALUE);
    step("a deleted key is put back by the next save");

    // The real store's own "not found", and what follows from it.
    var key: key_store.Key = undefined;
    defer std.crypto.secureZero(u8, &key);
    var buffer: connection_vault.NameBuffer = undefined;
    const name = try currentKeyName(check, &buffer);
    if (check.system.keyStore().load(name, &key) != .ok) return error.KeyNotRead;
    if (try eraseKeys(check) != 1) return error.UnexpectedKeyCount;
    var orphaned = try check.open();
    defer orphaned.close();
    if (try orphaned.state() != .key_missing) return error.MissingKeyNotNoticed;
    step("a lost key is noticed");
    const aside = try orphaned.startFresh(check.allocator);
    defer check.allocator.free(aside);
    try put(&orphaned, "newer", .saved);
    try expectValue(&orphaned, CONNECTION, "newer");
    step("start fresh");

    // The old key turns up again, as after going back to another keyring.
    if (check.system.keyStore().save(name, &key) != .ok) return error.KeyNotSaved;
    if (orphaned.restore(check.allocator, aside, null)) |_| return error.NewerSignInsReplaced else |err| if (err != error.NewerSignInsExist) return err;
    const newer = try swapWith(check, &orphaned, aside);
    defer check.allocator.free(newer);
    try expectValue(&orphaned, CONNECTION, VALUE);
    const older = try swapWith(check, &orphaned, newer);
    defer check.allocator.free(older);
    try expectValue(&orphaned, CONNECTION, "newer");
    step("swap two files with sign-ins, and back");

    if (!try orphaned.remove(CONNECTION)) return error.NothingRemoved;
    if (try orphaned.state() != .ready_earlier_found) return error.EarlierFileNotOffered;
    if (try putBack(check, &orphaned, older, null) != null) return error.EmptyFileKept;
    try expectValue(&orphaned, CONNECTION, VALUE);
    step("put the old file back once its key can be read");

    if (try eraseKeys(check) != 1) return error.UnexpectedKeyCount;
    var last = try check.open();
    defer last.close();
    const lost = try last.startFresh(check.allocator);
    defer check.allocator.free(lost);
    try expectForgotten(check, &last, 0, 1);
    if (check.system.keyStore().save(name, &key) != .ok) return error.KeyNotSaved;
    if (try last.state() != .ready_earlier_found) return error.EarlierFileNotOffered;
    try expectForgotten(check, &last, 1, 0);
    // The other accounts in it stay.
    const kept = try last.listSetAside(check.allocator);
    defer connection_vault.freeSetAside(check.allocator, kept);
    if (kept.len != 1 or kept[0].state != .ready or kept[0].connections != WRITERS * ROUNDS) return error.UnexpectedSetAsideFiles;
    step("remove an account from a set-aside file");
    if (try last.deleteSetAside(lost) != .deleted) return error.KeyNotDeleted;
    var gone: key_store.Key = undefined;
    defer std.crypto.secureZero(u8, &gone);
    if (check.system.keyStore().load(name, &gone) == .ok) return error.KeyNotDeleted;
    if (try last.state() != .ready) return error.CurrentFileHarmed;
    step("delete a set-aside file and its key");
    return true;
}

fn put(vault: *connection_vault.Vault, value: []const u8, expected: connection_vault.Saved) !void {
    const saved = try vault.put(CONNECTION, .oauth, value);
    if (saved != expected) return error.UnexpectedSaveResult;
}

fn swapWith(check: *Check, vault: *connection_vault.Vault, name: []const u8) ![]u8 {
    const current = try vault.currentFile() orelse return error.NoCurrentFile;
    return try vault.restore(check.allocator, name, &current) orelse error.CurrentFileNotKept;
}

fn expectForgotten(check: *Check, vault: *connection_vault.Vault, files: usize, left: usize) !void {
    var cleared = try vault.removeFromSetAside(check.allocator, CONNECTION);
    defer cleared.deinit(check.allocator);
    if (cleared.files != files or cleared.left.len != left) return error.UnexpectedSetAsideFiles;
}

fn currentKeyName(check: *Check, buffer: *connection_vault.NameBuffer) ![]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(check.io, check.dir, .{});
    defer dir.close(check.io);
    var header: [64]u8 = undefined;
    return connection_vault.keyNameOf(try dir.readFile(check.io, connection_vault.FILE_NAME, &header), buffer) orelse error.NoKeyName;
}

fn step(name: []const u8) void {
    std.debug.print("ok   {s}\n", .{name});
}

fn write(check: *Check, writer: []const u8) !u8 {
    var vault = try check.open();
    defer vault.close();
    var buffer: [64]u8 = undefined;
    for (0..ROUNDS) |round| {
        const id = try std.fmt.bufPrint(&buffer, "writer{s}-{d}", .{ writer, round });
        _ = vault.put(id, .oauth, id) catch |err| return refused("write", err);
    }
    return 0;
}

fn expectValue(vault: *connection_vault.Vault, id: []const u8, expected: []const u8) !void {
    var secret = (try vault.get(vault.allocator, id)) orelse return error.ValueMissing;
    defer secret.deinit(vault.allocator);
    if (!std.mem.eql(u8, secret.bytes, expected)) return error.WrongValue;
}

/// Deletes the key of every connections file in the folder, set aside or not.
fn eraseKeys(check: *Check) !usize {
    var dir = try std.Io.Dir.cwd().openDir(check.io, check.dir, .{ .iterate = true });
    defer dir.close(check.io);
    var erased: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(check.io)) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, connection_vault.FILE_NAME)) continue;
        var header: [64]u8 = undefined;
        const bytes = try dir.readFile(check.io, entry.name, &header);
        var buffer: connection_vault.NameBuffer = undefined;
        const name = connection_vault.keyNameOf(bytes, &buffer) orelse continue;
        switch (check.system.keyStore().erase(name)) {
            .ok => erased += 1,
            .missing => {},
            .not_visible => std.debug.print("no test key {s} shows, but the keyring may be locked\n", .{name}),
            else => |outcome| {
                std.debug.print("FAIL could not delete the test key {s} of {s}: {s}\n", .{ name, SERVICE, @tagName(outcome) });
                return error.KeyNotDeleted;
            },
        }
    }
    return erased;
}

fn clean(check: *Check) !u8 {
    const erased = eraseKeys(check) catch |err| {
        std.debug.print("the folder is kept so clean can be tried again: {s}\n", .{@errorName(err)});
        return 1;
    };
    var dir = try std.Io.Dir.cwd().openDir(check.io, check.dir, .{ .iterate = true });
    defer dir.close(check.io);
    // Only files this program makes, and the marker last, so a clean that
    // stops halfway can be tried again.
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| check.allocator.free(name);
        names.deinit(check.allocator);
    }
    var entries = dir.iterate();
    while (try entries.next(check.io)) |entry| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, entry.name, "."), connection_vault.FILE_NAME)) {
            try names.append(check.allocator, try check.allocator.dupe(u8, entry.name));
        }
    }
    for (names.items) |name| try dir.deleteFile(check.io, name);
    try dir.deleteFile(check.io, MARKER);
    std.Io.Dir.cwd().deleteDir(check.io, check.dir) catch {};
    std.debug.print("cleaned up {d} key(s) and {d} file(s)\n", .{ erased, names.items.len });
    return 0;
}
