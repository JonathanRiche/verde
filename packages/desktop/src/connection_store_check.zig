//! Exercises the real operating system key store and the encrypted file, for a
//! person or CI to run by hand. Never installed or shipped.
//!
//! It uses its own service name and a folder you choose, so it can't reach
//! Verde's own key or files, and `clean` removes everything it made.
//!
//!     connection-store-check all <new folder>       every check that needs one program
//!     connection-store-check save <folder>          save a made-up value and keep it
//!     connection-store-check state <folder> [want]  print the state; fail if it isn't `want`
//!     connection-store-check read <folder> [want]   the same, and compare the made-up value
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
    if (std.mem.eql(u8, action, "save")) {
        try std.Io.Dir.cwd().createDirPath(check.io, check.dir);
        var vault = try check.open();
        defer vault.close();
        vault.put(CONNECTION, .oauth, VALUE) catch |err| return refused("save", err);
        std.debug.print("saved\n", .{});
        return 0;
    }
    if (std.mem.eql(u8, action, "state")) return expectState(&check, want, false);
    if (std.mem.eql(u8, action, "read")) return expectState(&check, want orelse .ready, true);
    if (std.mem.eql(u8, action, "clean")) return clean(&check);
    if (std.mem.eql(u8, action, "write") and args.len > 3) return write(&check, args[3]);
    if (std.mem.eql(u8, action, "all")) {
        std.Io.Dir.cwd().createDir(check.io, check.dir, .default_dir) catch |err| {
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
    std.debug.print("usage: connection-store-check all|save|state|read|clean <folder> [state]\n", .{});
    return 64;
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

    try vault.put(CONNECTION, .oauth, VALUE);
    try expectValue(&vault, CONNECTION, VALUE);
    step("save and read back");

    try vault.put(CONNECTION, .oauth, "second");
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

    // The real store's own "not found", and what follows from it.
    if (try eraseKeys(check) != 1) return error.UnexpectedKeyCount;
    var orphaned = try check.open();
    defer orphaned.close();
    if (try orphaned.state() != .key_missing) return error.MissingKeyNotNoticed;
    step("a lost key is noticed");
    const aside = try orphaned.startFresh(check.allocator);
    defer check.allocator.free(aside);
    try orphaned.put(CONNECTION, .oauth, VALUE);
    try expectValue(&orphaned, CONNECTION, VALUE);
    step("start fresh");
    return true;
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
        vault.put(id, .oauth, id) catch |err| return refused("write", err);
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
        if (!std.mem.startsWith(u8, entry.name, connection_vault.FILE_NAME)) continue;
        var header: [64]u8 = undefined;
        const bytes = try dir.readFile(check.io, entry.name, &header);
        var buffer: connection_vault.NameBuffer = undefined;
        const name = connection_vault.keyNameOf(bytes, &buffer) orelse continue;
        switch (check.system.keyStore().erase(name)) {
            .ok => erased += 1,
            .missing => {},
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
    // Only files this program made; the folder may have been a bad choice.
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
    std.Io.Dir.cwd().deleteDir(check.io, check.dir) catch {};
    std.debug.print("cleaned up {d} key(s) and {d} file(s)\n", .{ erased, names.items.len });
    return 0;
}
