//! Saved account sign-ins of this home, as one encrypted file whose random key
//! sits in the operating system's secure store (`connection_key_store.zig`).
//!
//! Every reason a sign-in can't be read or saved is a named `State`. Nothing is
//! ever written unencrypted, kept only in memory without the caller asking for
//! that, or replaced because its key can't be read. `startFresh` and `restore`
//! are the only ways past an unreadable file, and both set that file aside.
//! `restore` puts a set-aside file back once its key can be read again. Only
//! `deleteSetAside` ever deletes a file with sign-ins in it.
//!
//! `connections.vault`, integers little endian:
//!
//!     magic "VERDECNX" | version u16 | zero u16 | entry count u32 | key id 16
//!     per connection:  id length u8 | kind u8 | value length u32 | nonce 24 | tag 16 | id | value
//!     seal:            nonce 24 | tag 16
//!
//! Values are XChaCha20-Poly1305 with a fresh random nonce each time they are
//! saved. Their associated data is the version, key id, kind and connection id,
//! so a value opens only where it was put. The seal authenticates every byte
//! before it, which catches dropped, repeated and reordered entries. Putting
//! back a whole older copy of the file is not detected.
//!
//! Connection ids are readable without the key; don't put anything private in
//! one.

const std = @import("std");
const builtin = @import("builtin");
const fair_mutex = @import("../platform/fair_mutex.zig");
const key_store = @import("connection_key_store.zig");

const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const Key = key_store.Key;

pub const FILE_NAME: []const u8 = "connections.vault";
const TEMP_NAME: []const u8 = ".connections.vault.tmp";
const LOCK_NAME: []const u8 = ".connections.vault.lock";
/// Followed by the UTC time and a random part.
const SET_ASIDE_PREFIX: []const u8 = "connections.vault.set-aside-";

pub const FORMAT_VERSION: u16 = 1;
pub const MAX_CONNECTION_ID_BYTES: usize = 128;
pub const MAX_SECRET_BYTES: usize = 64 * 1024;
pub const MAX_CONNECTIONS: usize = 256;
pub const MAX_FILE_BYTES: usize = 4 * 1024 * 1024;
/// A writer may be waiting on the secure store, which has its own time limit.
const LOCK_WAIT_MS: i64 = 45_000;
const LOCK_POLL_MS: i64 = 10;
/// In a row, about a second. After that the data folder itself is gone.
const LOCK_MISSING_TRIES: usize = 100;
/// Each costs a question to the secure store, so only the newest that have
/// sign-ins in them count.
const MAX_SET_ASIDE_ASKED_ABOUT: usize = 8;

const MAGIC = "VERDECNX";
const KEY_ID_BYTES: usize = 16;
const HEADER_BYTES: usize = MAGIC.len + 2 + 2 + 4 + KEY_ID_BYTES;
const VERSION_END: usize = MAGIC.len + 2;
const ENTRY_HEADER_BYTES: usize = 1 + 1 + 4 + Aead.nonce_length + Aead.tag_length;
const SEAL_BYTES: usize = Aead.nonce_length + Aead.tag_length;
const ENTRY_DOMAIN = "verde-connections-entry";

const PRIVATE_PERMISSIONS: std.Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    @fromBackingInt(@intCast(0o600));

const KeyId = [KEY_ID_BYTES]u8;

/// What a saved value is. The number is stored, so never reuse one; a value
/// from a later release keeps its number.
pub const Kind = enum(u8) {
    /// Tokens from a browser sign-in, with what is needed to renew them.
    oauth = 1,
    api_key = 2,
    _,
};

pub const Storage = enum {
    secure,
    /// Only when the person chose it: values end with this process.
    memory_only,
};

/// Whether sign-ins can be read and saved right now, and if not, why.
pub const State = enum {
    ready,
    /// Like `ready`, but nothing is saved now and `restore` could bring back
    /// sign-ins that were set aside.
    ready_earlier_found,
    memory_only,
    store_locked,
    key_from_other_build,
    store_locked_or_key_from_other_build,
    key_missing,
    store_locked_or_key_missing,
    /// The current file is damaged or its key is gone, but `restore` could
    /// bring back sign-ins that were set aside. Any other trouble keeps its own
    /// state, which has better advice; show `listSetAside` next to it.
    earlier_found,
    file_damaged,
    file_from_newer_version,
    file_unreadable,
    /// Only while nothing is saved; with a saved file it is `store_locked`.
    no_secure_store,
    secret_tool_missing,
    store_failed,

    /// A sentence for the person using Verde.
    pub fn message(self: State) []const u8 {
        return self.messageFor(builtin.os.tag);
    }

    fn messageFor(self: State, os: std.Target.Os.Tag) []const u8 {
        return switch (self) {
            .ready => "Your sign-ins are kept encrypted on this computer.",
            .ready_earlier_found => "No accounts are connected, but Verde can open saved sign-ins it set aside earlier. Put them back, or connect your accounts again.",
            .memory_only => "Your sign-ins are kept only until Verde's background service restarts.",
            .store_locked => switch (os) {
                .macos => "This Mac's keychain is locked for Verde's background service. Open Verde on the Mac itself while signed in, then try again.",
                .windows => "Verde's background service can't reach Windows' saved passwords from here. Open Verde on the PC itself while signed in, then try again.",
                else => "This computer's keyring is locked, or Verde can't reach it. Unlock it, or open Verde from your desktop session, then try again.",
            },
            .key_from_other_build => "This build of Verde can't open the key saved by another build. Use that build, or start fresh and connect your accounts again.",
            .store_locked_or_key_from_other_build => "This Mac's keychain won't give Verde its key. It may be locked for Verde's background service: open Verde on the Mac itself while signed in, then try again. If that doesn't help, another build of Verde saved the key: use that build, or start fresh and connect your accounts again.",
            .key_missing => switch (os) {
                .macos, .windows => "Verde can't find the key for your saved sign-ins. Start fresh and connect your accounts again. Verde keeps the old file, in case the key comes back.",
                else => "Verde can't find the key for your saved sign-ins. If you use another desktop or keyring, open that one and try again. Or start fresh and connect your accounts again.",
            },
            .store_locked_or_key_missing => "Verde can't find the key for your saved sign-ins, and can't tell whether your keyring is locked. Unlock it, or open the desktop or keyring you used before, then try again. Or start fresh and connect your accounts again.",
            .earlier_found => "Verde can't open your latest saved sign-ins here, but it can open earlier ones it set aside. Put those back, or start fresh and connect your accounts again. Either way, Verde keeps the file it can't open.",
            .file_damaged => "The file with your saved sign-ins is damaged. Verde left it as it is. Start fresh to set it aside and connect your accounts again.",
            .file_from_newer_version => "Your sign-ins were saved by a newer version of Verde. Update Verde to use them.",
            .file_unreadable => "Verde can't read the file with your saved sign-ins. Check that you have access to it, then try again.",
            .no_secure_store => "This computer has no secure place to keep sign-ins. Verde can keep them until its background service restarts, if you choose that.",
            .secret_tool_missing => "Verde needs the program secret-tool to reach this computer's keyring, and it isn't installed. Install it (the package is usually called libsecret or libsecret-tools), then try again.",
            .store_failed => "This computer's secure store didn't work as expected. Try again.",
        };
    }
};

/// One error per blocking `State`; `stateOf` maps back. `earlier_found` has
/// none: only `state` looks for set-aside files.
pub const BlockedError = error{
    StoreLocked,
    KeyFromOtherBuild,
    StoreLockedOrKeyFromOtherBuild,
    KeyMissing,
    StoreLockedOrKeyMissing,
    FileDamaged,
    FileFromNewerVersion,
    FileUnreadable,
    NoSecureStore,
    SecretToolMissing,
    StoreFailed,
};

pub const Error = BlockedError || error{
    InvalidConnectionId,
    SecretTooLarge,
    TooManyConnections,
    FileTooLarge,
    /// Another writer kept the file for too long.
    Busy,
    /// Nothing was saved; what was there before still is.
    WriteFailed,
    /// Saved sign-ins are fine, or there are none, so nothing was set aside.
    StartFreshNotNeeded,
    /// No set-aside file has that name.
    NotSetAside,
    /// The current file opens and has sign-ins in it, and the caller did not
    /// name it as it is now, so nothing was put back.
    NewerSignInsExist,
    OutOfMemory,
} || (if (builtin.is_test) error{SimulatedCrash} else error{});

/// The state behind a refused call, or null when the refusal was about the
/// call itself.
pub fn stateOf(err: Error) ?State {
    return switch (err) {
        error.StoreLocked => .store_locked,
        error.KeyFromOtherBuild => .key_from_other_build,
        error.StoreLockedOrKeyFromOtherBuild => .store_locked_or_key_from_other_build,
        error.KeyMissing => .key_missing,
        error.StoreLockedOrKeyMissing => .store_locked_or_key_missing,
        error.FileDamaged => .file_damaged,
        error.FileFromNewerVersion => .file_from_newer_version,
        error.FileUnreadable => .file_unreadable,
        error.NoSecureStore => .no_secure_store,
        error.SecretToolMissing => .secret_tool_missing,
        error.StoreFailed => .store_failed,
        else => null,
    };
}

/// How a sign-in was saved. Anything but `saved` is worth telling the person.
pub const Saved = enum {
    saved,
    /// The key was gone from the open secure store, so Verde put it back.
    key_put_back,
    /// Encrypted with the key in memory, but the store did not confirm that it
    /// still has it: locked, out of reach, or not taking it back.
    key_not_confirmed,

    pub fn message(self: Saved) []const u8 {
        return switch (self) {
            .saved => "Saved.",
            .key_put_back => "Saved. The key for your saved sign-ins was missing from this computer's secure store, so Verde put it back. If you use more than one keyring, it is now in the one that is open.",
            .key_not_confirmed => "Saved, but Verde couldn't check that this computer's secure store still has the key. If it doesn't, you will have to connect your accounts again after Verde's background service restarts.",
        };
    }
};

/// How a set-aside file was deleted. The file is gone either way.
pub const Deleted = enum {
    /// With its key, unless another connections file here still needs that key.
    deleted,
    /// The store did not confirm that it deleted the key: locked, out of reach,
    /// or no such key in the keyring that is open.
    key_not_confirmed,

    pub fn message(self: Deleted) []const u8 {
        return switch (self) {
            .deleted => "Deleted.",
            .key_not_confirmed => "Deleted. Verde couldn't check that its key is gone from this computer's secure store too, but there is nothing left for that key to open.",
        };
    }
};

/// A decrypted value. `deinit` wipes it.
pub const Secret = struct {
    kind: Kind,
    bytes: []u8,

    pub fn deinit(self: *Secret, allocator: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.bytes);
        allocator.free(self.bytes);
        self.* = undefined;
    }
};

pub const Listed = struct { id: []u8, kind: Kind };

pub fn freeList(allocator: std.mem.Allocator, items: []Listed) void {
    for (items) |item| allocator.free(item.id);
    allocator.free(items);
}

/// A file `startFresh` or `restore` moved out of the way.
pub const SetAside = struct {
    /// In the data folder; ends in the UTC time and a random part.
    name: []u8,
    /// `ready` when `restore` can use it now, otherwise why not.
    state: State,
    /// Unverified unless `ready`.
    connections: u32,
};

pub fn freeSetAside(allocator: std.mem.Allocator, items: []SetAside) void {
    for (items) |item| allocator.free(item.name);
    allocator.free(items);
}

/// What `removeFromSetAside` did.
pub const Cleared = struct {
    /// How many files the connection was removed from.
    files: usize,
    /// The files that still have it, or may have it because their contents
    /// can't be told, and why. Newest first.
    left: []SetAside,

    pub fn deinit(self: *Cleared, allocator: std.mem.Allocator) void {
        freeSetAside(allocator, self.left);
        self.* = undefined;
    }
};

/// Names one exact version of the current file; every save makes another.
pub const FileId = [Aead.nonce_length * 2]u8;

pub const Options = struct {
    /// The daemon's data folder, which must exist.
    data_dir: []const u8,
    keys: key_store.KeyStore,
    storage: Storage = .secure,
};

/// Safe to share between threads, and between processes that open the same
/// folder.
pub const Vault = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    data_dir: []u8,
    keys: key_store.KeyStore,
    storage: Storage,
    mutex: fair_mutex.Mutex = .{},
    /// Kept while open so work doesn't stop when a keychain locks itself, and
    /// wiped by `close`. A refusal is never remembered.
    cached: ?struct { id: KeyId, key: Key } = null,
    memory: std.StringArrayHashMapUnmanaged(Secret) = .empty,
    fault: if (builtin.is_test) ?Fault else void = if (builtin.is_test) null else {},

    /// Reads and creates nothing; the first other call does.
    pub fn open(allocator: std.mem.Allocator, io: std.Io, options: Options) error{OutOfMemory}!Vault {
        return .{
            .allocator = allocator,
            .io = io,
            .data_dir = try allocator.dupe(u8, options.data_dir),
            .keys = options.keys,
            .storage = options.storage,
        };
    }

    pub fn close(self: *Vault) void {
        self.forgetKey();
        for (self.memory.keys(), self.memory.values()) |id, *secret| {
            self.allocator.free(id);
            secret.deinit(self.allocator);
        }
        self.memory.deinit(self.allocator);
        self.allocator.free(self.data_dir);
        self.* = undefined;
    }

    /// Asks again each time, so a keychain unlocked meanwhile needs no restart.
    pub fn state(self: *Vault) error{OutOfMemory}!State {
        if (self.storage == .memory_only) return .memory_only;
        self.mutex.lock();
        defer self.mutex.unlock();
        const empty = self.checkLocked() catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const lost = err == error.KeyMissing or err == error.FileDamaged;
            if (lost and try self.findEarlier()) return .earlier_found;
            return stateOf(err) orelse .store_failed;
        };
        return if (empty and try self.findEarlier()) .ready_earlier_found else .ready;
    }

    /// Saves `secret` for a connection, replacing what it had. The caller
    /// still owns `secret` and should wipe it.
    ///
    /// Goes on with the key in memory if the store has locked itself since:
    /// refusing would lose a renewed sign-in for certain. The result says so.
    /// The store is only asked once the sign-in is on disk, because it may take
    /// long to answer, and without the file lock, so other writers don't wait.
    pub fn put(self: *Vault, id: []const u8, kind: Kind, secret: []const u8) Error!Saved {
        try validateId(id);
        if (secret.len > MAX_SECRET_BYTES) return error.SecretTooLarge;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.storage == .memory_only) {
            try self.putInMemory(id, kind, secret);
            return .saved;
        }

        const new: Change = .{ .put = .{ .id = id, .kind = kind, .secret = secret } };
        const key_id = existing: {
            var guard = try self.lockFile();
            defer guard.release(self.io);
            const bytes = try self.readFile(guard.dir) orelse {
                const key_id = try self.createKey();
                // Nothing refers to the new key until the file is in place.
                errdefer self.discardKey(key_id);
                try self.reach(.key_saved);
                const empty: Body = .{ .key_id = key_id, .count = 0, .entries = &.{} };
                try self.rewrite(guard.dir, FILE_NAME, empty, &self.cached.?.key, new);
                return .saved;
            };
            defer self.allocator.free(bytes);
            const body = try parse(bytes);
            const from_memory = self.holdsKey(body.key_id);
            const key = try self.keyFor(body.key_id);
            try verifySeal(bytes, key);
            try self.rewrite(guard.dir, FILE_NAME, body, key, new);
            if (!from_memory) return .saved;
            break :existing body.key_id;
        };
        return self.confirmKey(key_id, &self.cached.?.key);
    }

    /// Null when nothing is saved for the connection. The caller wipes the
    /// result with `Secret.deinit`.
    pub fn get(self: *Vault, allocator: std.mem.Allocator, id: []const u8) Error!?Secret {
        try validateId(id);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.storage == .memory_only) {
            const held = self.memory.get(id) orelse return null;
            return .{ .kind = held.kind, .bytes = try allocator.dupe(u8, held.bytes) };
        }
        const bytes = try self.readFileUnlocked() orelse return null;
        defer self.allocator.free(bytes);
        const body = try parse(bytes);
        const key = try self.keyFor(body.key_id);
        try verifySeal(bytes, key);
        var entries = body.iterate();
        while (entries.next() catch unreachable) |entry| {
            if (std.mem.eql(u8, entry.id, id)) return try entry.open(allocator, body.key_id, key);
        }
        return null;
    }

    /// Returns whether the connection had anything saved.
    pub fn remove(self: *Vault, id: []const u8) Error!bool {
        try validateId(id);
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.storage == .memory_only) {
            var held = self.memory.fetchOrderedRemove(id) orelse return false;
            self.allocator.free(held.key);
            held.value.deinit(self.allocator);
            return true;
        }
        var guard = try self.lockFile();
        defer guard.release(self.io);
        const bytes = try self.readFile(guard.dir) orelse return false;
        defer self.allocator.free(bytes);
        const body = try parse(bytes);
        const key = try self.keyFor(body.key_id);
        try verifySeal(bytes, key);
        if (!body.has(id)) return false;
        try self.rewrite(guard.dir, FILE_NAME, body, key, .{ .remove = id });
        return true;
    }

    /// Which connections have something saved. Never asks for the key, so it
    /// also works while the key can't be read; the ids are then unverified.
    pub fn list(self: *Vault, allocator: std.mem.Allocator) Error![]Listed {
        self.mutex.lock();
        defer self.mutex.unlock();
        var items: std.ArrayList(Listed) = .empty;
        errdefer {
            for (items.items) |item| allocator.free(item.id);
            items.deinit(allocator);
        }
        if (self.storage == .memory_only) {
            for (self.memory.keys(), self.memory.values()) |id, secret| try appendListed(allocator, &items, id, secret.kind);
        } else if (try self.readFileUnlocked()) |bytes| {
            defer self.allocator.free(bytes);
            var entries = (try parse(bytes)).iterate();
            while (entries.next() catch unreachable) |entry| try appendListed(allocator, &items, entry.id, entry.kind);
        }
        return items.toOwnedSlice(allocator);
    }

    /// For a file that can't be opened again: sets it aside unchanged and
    /// begins an empty one under a new key. Returns the name it was given, in
    /// the data folder; the caller owns it. The old key stays where it is, so
    /// the build that made it can still use the set-aside file.
    ///
    /// Refused while the saved sign-ins are fine, so two people pressing the
    /// button at once can't set aside what the first one just saved; while the
    /// secure store is locked or absent, because waiting may fix that; and for
    /// a file from a newer Verde, because updating does.
    pub fn startFresh(self: *Vault, allocator: std.mem.Allocator) Error![]u8 {
        if (self.storage == .memory_only) return error.StartFreshNotNeeded;
        self.mutex.lock();
        defer self.mutex.unlock();
        var guard = try self.lockFile();
        defer guard.release(self.io);
        const bytes = try self.readFile(guard.dir) orelse return error.StartFreshNotNeeded;
        defer self.allocator.free(bytes);
        if (self.checkBytes(bytes)) |_| {
            return error.StartFreshNotNeeded;
        } else |err| if (!canSetAside(err)) return err;

        const aside = try self.setAsideName(allocator);
        errdefer allocator.free(aside);
        const key_id = try self.createKey();
        errdefer self.discardKey(key_id);
        try self.reach(.key_saved);
        const fresh = try self.encode(.{ .key_id = key_id, .count = 0, .entries = &.{} }, &self.cached.?.key, .nothing);
        defer self.allocator.free(fresh);
        try self.writeTemp(guard.dir, fresh);
        errdefer if (!self.crashed()) guard.dir.deleteFile(self.io, TEMP_NAME) catch {};
        guard.dir.renamePreserve(FILE_NAME, guard.dir, aside, self.io) catch return error.WriteFailed;
        errdefer if (!self.crashed()) guard.dir.renamePreserve(aside, guard.dir, FILE_NAME, self.io) catch
            note(.err, "could not put the connections file back after a failed start fresh", .{});
        try self.reach(.set_aside);
        guard.dir.rename(TEMP_NAME, guard.dir, FILE_NAME, self.io) catch return error.WriteFailed;
        self.syncDir(guard.dir);
        note(.info, "connections file set aside", .{});
        return aside;
    }

    /// The files set aside in this home, newest first, and whether each could be
    /// put back. The caller releases them with `freeSetAside`. Files without
    /// sign-ins are left out, and so is everything older than the newest eight
    /// that have some.
    pub fn listSetAside(self: *Vault, allocator: std.mem.Allocator) Error![]SetAside {
        if (self.storage == .memory_only) return &.{};
        self.mutex.lock();
        defer self.mutex.unlock();
        var dir = self.openDir() catch |err| return if (err == error.FileNotFound) &.{} else error.FileUnreadable;
        defer dir.close(self.io);
        return self.lookAtSetAside(allocator, dir, .all);
    }

    /// Names the current file as it is now, for `restore`; null when there is
    /// none. Ask before showing the person what is in it: if that changes in
    /// between, the name no longer fits.
    pub fn currentFile(self: *Vault) Error!?FileId {
        if (self.storage == .memory_only) return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        const bytes = try self.readFileUnlocked() orelse return null;
        defer self.allocator.free(bytes);
        _ = try parse(bytes);
        return fileId(bytes);
    }

    /// Puts a set-aside file back, once its key can be read again. The current
    /// file is never merged into it or deleted:
    ///
    /// - It opens and has sign-ins in it: `NewerSignInsExist`, unless
    ///   `replacing` is what `currentFile` says now. Pass that only after the
    ///   person chose to swap the two; the current file is then set aside.
    /// - It is damaged or can't be opened here: it is set aside.
    /// - It is empty: it is replaced.
    ///
    /// A file that was set aside can come back the same way. The result is its
    /// new name, which the caller owns, or null when there was nothing to keep.
    pub fn restore(self: *Vault, allocator: std.mem.Allocator, name: []const u8, replacing: ?[]const u8) Error!?[]u8 {
        if (self.storage == .memory_only or !isSetAsideName(name)) return error.NotSetAside;
        self.mutex.lock();
        defer self.mutex.unlock();
        var guard = try self.lockFile();
        defer guard.release(self.io);
        {
            const earlier = try self.readNamed(guard.dir, name) orelse return error.NotSetAside;
            defer self.allocator.free(earlier);
            var key: Key = undefined;
            defer std.crypto.secureZero(u8, &key);
            var refusal: ?BlockedError = null;
            try self.openApart(earlier, try parse(earlier), &key, &refusal);
        }

        var aside: ?[]u8 = null;
        errdefer if (aside) |owned| allocator.free(owned);
        if (try self.readFile(guard.dir)) |bytes| {
            defer self.allocator.free(bytes);
            const keep = if (self.checkBytes(bytes)) |count| keep: {
                // Nothing in it, so it may go: the rename below replaces it.
                if (count == 0) break :keep false;
                const confirmed = replacing orelse return error.NewerSignInsExist;
                if (!std.mem.eql(u8, confirmed, &fileId(bytes))) return error.NewerSignInsExist;
                break :keep true;
            } else |err| if (canSetAside(err)) true else return err;
            if (keep) aside = try self.setAsideName(allocator);
        }
        if (aside) |new_name| {
            guard.dir.renamePreserve(FILE_NAME, guard.dir, new_name, self.io) catch return error.WriteFailed;
        }
        errdefer if (aside) |new_name| {
            if (!self.crashed()) guard.dir.renamePreserve(new_name, guard.dir, FILE_NAME, self.io) catch
                note(.err, "could not put the connections file back after a failed restore", .{});
        };
        try self.reach(.set_aside);
        guard.dir.rename(name, guard.dir, FILE_NAME, self.io) catch return error.WriteFailed;
        self.syncDir(guard.dir);
        note(.info, "set-aside connections file put back", .{});
        return aside;
    }

    /// Removes a connection from every set-aside file that opens, so `restore`
    /// can't bring it back, and reports the files it could not look into or
    /// change. Those stay as they are: only `deleteSetAside` deletes one. Never
    /// touches the current file, for which there is `remove`, and never deletes
    /// a file that ends up empty.
    ///
    /// After an error some files may be done already; call it again.
    pub fn removeFromSetAside(self: *Vault, allocator: std.mem.Allocator, id: []const u8) Error!Cleared {
        try validateId(id);
        if (self.storage == .memory_only) return .{ .files = 0, .left = &.{} };
        self.mutex.lock();
        defer self.mutex.unlock();
        var guard = try self.lockFile();
        defer guard.release(self.io);
        var names = try self.setAsideNames(guard.dir);
        defer names.deinit(self.allocator);
        var left: std.ArrayList(SetAside) = .empty;
        errdefer freeSetAsideList(allocator, &left);
        var files: usize = 0;
        var refusal: ?BlockedError = null;
        for (names.items) |*name| {
            self.removeFrom(guard.dir, name, id, &refusal) catch |err| {
                const why = switch (err) {
                    error.NotThere => continue,
                    else => |other| stateOf(other) orelse return other,
                };
                try appendSetAside(allocator, &left, name, why, 0);
                continue;
            };
            files += 1;
        }
        return .{ .files = files, .left = try left.toOwnedSlice(allocator) };
    }

    fn removeFrom(self: *Vault, dir: std.Io.Dir, name: []const u8, id: []const u8, refusal: *?BlockedError) (Error || error{NotThere})!void {
        const bytes = try self.readNamed(dir, name) orelse return error.NotThere;
        defer self.allocator.free(bytes);
        const body = try parse(bytes);
        if (!body.has(id)) return error.NotThere;
        var key: Key = undefined;
        defer std.crypto.secureZero(u8, &key);
        try self.openApart(bytes, body, &key, refusal);
        try self.rewrite(dir, name, body, &key, .{ .remove = id });
    }

    /// Deletes one set-aside file for good, whether or not it opens, and then
    /// its key. Only for a person who asked for exactly that. Going without the
    /// key is no reason to keep the file: often it is there because its key
    /// can't be reached.
    pub fn deleteSetAside(self: *Vault, name: []const u8) Error!Deleted {
        if (self.storage == .memory_only or !isSetAsideName(name)) return error.NotSetAside;
        self.mutex.lock();
        defer self.mutex.unlock();
        var guard = try self.lockFile();
        defer guard.release(self.io);
        const key_id = key: {
            const bytes = try self.readNamed(guard.dir, name) orelse return error.NotSetAside;
            defer self.allocator.free(bytes);
            break :key keyIdOf(bytes);
        };
        guard.dir.deleteFile(self.io, name) catch return error.WriteFailed;
        self.syncDir(guard.dir);
        note(.info, "set-aside connections file deleted", .{});
        const id = key_id orelse return .key_not_confirmed;
        if (self.keyInUse(guard.dir, id) catch return .key_not_confirmed) return .deleted;
        if (self.holdsKey(id)) self.forgetKey();
        var buffer: NameBuffer = undefined;
        const outcome = self.keys.erase(keyName(&buffer, id));
        if (outcome == .ok) return .deleted;
        note(.warn, "the key of a deleted connections file is not confirmed gone: {s}", .{@tagName(outcome)});
        return .key_not_confirmed;
    }

    /// Whether any other connections file here, a copy made by hand included,
    /// has this key id in it. Looks at the raw bytes, so a damaged file or one
    /// from a newer version counts too.
    fn keyInUse(self: *Vault, dir: std.Io.Dir, id: KeyId) !bool {
        var entries = dir.iterate();
        while (try entries.next(self.io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, FILE_NAME)) continue;
            const bytes = try self.readNamed(dir, entry.name) orelse continue;
            defer self.allocator.free(bytes);
            if (std.mem.indexOf(u8, bytes, &id) != null) return true;
        }
        return false;
    }

    /// Whether a set-aside file has sign-ins that could be put back now.
    fn findEarlier(self: *Vault) error{OutOfMemory}!bool {
        var dir = self.openDir() catch return false;
        defer dir.close(self.io);
        const items = self.lookAtSetAside(self.allocator, dir, .until_ready) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else false;
        defer freeSetAside(self.allocator, items);
        return items.len > 0 and items[items.len - 1].state == .ready;
    }

    fn lookAtSetAside(self: *Vault, allocator: std.mem.Allocator, dir: std.Io.Dir, extent: enum { all, until_ready }) error{ OutOfMemory, FileUnreadable }![]SetAside {
        var names = try self.setAsideNames(dir);
        defer names.deinit(self.allocator);
        var items: std.ArrayList(SetAside) = .empty;
        errdefer freeSetAsideList(allocator, &items);
        var key: Key = undefined;
        defer std.crypto.secureZero(u8, &key);
        var refusal: ?BlockedError = null;
        var with_sign_ins: usize = 0;
        for (names.items) |*name| {
            if (with_sign_ins == MAX_SET_ASIDE_ASKED_ABOUT) break;
            const found = self.readNamed(dir, name) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try appendSetAside(allocator, &items, name, .file_unreadable, 0);
                continue;
            };
            // Put back or deleted since the names were read.
            const bytes = found orelse continue;
            defer self.allocator.free(bytes);
            const body = parse(bytes) catch |err| {
                try appendSetAside(allocator, &items, name, stateOf(err).?, 0);
                continue;
            };
            if (body.count == 0) continue;
            with_sign_ins += 1;
            const state_now: State = if (self.openApart(bytes, body, &key, &refusal)) .ready else |err| stateOf(err).?;
            try appendSetAside(allocator, &items, name, state_now, body.count);
            if (extent == .until_ready and state_now == .ready) break;
        }
        return items.toOwnedSlice(allocator);
    }

    /// Checks a file with its own key, leaving alone the key in memory, which
    /// belongs to the current file. `refusal` is shared by the files of one
    /// call: a store that is locked, out of reach or failing would only make
    /// the caller wait again for the same answer.
    fn openApart(self: *Vault, bytes: []const u8, body: Body, key: *Key, refusal: *?BlockedError) BlockedError!void {
        if (refusal.*) |err| return err;
        self.loadFileKey(body.key_id, key) catch |err| {
            switch (err) {
                error.StoreLocked, error.SecretToolMissing, error.StoreFailed => refusal.* = err,
                else => {},
            }
            return err;
        };
        try verifySeal(bytes, key);
    }

    /// Newest first.
    fn setAsideNames(self: *Vault, dir: std.Io.Dir) error{ OutOfMemory, FileUnreadable }!std.ArrayList(SetAsideName) {
        var names: std.ArrayList(SetAsideName) = .empty;
        errdefer names.deinit(self.allocator);
        var entries = dir.iterate();
        while (entries.next(self.io) catch return error.FileUnreadable) |entry| {
            if (isSetAsideName(entry.name)) try names.append(self.allocator, entry.name[0..SET_ASIDE_NAME_BYTES].*);
        }
        std.mem.sort(SetAsideName, names.items, {}, newerName);
        return names;
    }

    /// The names sort by time.
    fn newerName(_: void, a: SetAsideName, b: SetAsideName) bool {
        return std.mem.order(u8, &a, &b) == .gt;
    }

    fn putInMemory(self: *Vault, id: []const u8, kind: Kind, secret: []const u8) Error!void {
        if (!self.memory.contains(id) and self.memory.count() >= MAX_CONNECTIONS) return error.TooManyConnections;
        const bytes = try self.allocator.dupe(u8, secret);
        var held: Secret = .{ .kind = kind, .bytes = bytes };
        errdefer held.deinit(self.allocator);
        if (self.memory.getPtr(id)) |existing| {
            existing.deinit(self.allocator);
            existing.* = held;
            return;
        }
        const owned_id = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(owned_id);
        try self.memory.put(self.allocator, owned_id, held);
    }

    /// Whether nothing is saved.
    fn checkLocked(self: *Vault) Error!bool {
        if (try self.readFileUnlocked()) |bytes| {
            defer self.allocator.free(bytes);
            return try self.checkBytes(bytes) == 0;
        }
        // Nothing saved yet. Looking for a key that can't exist shows whether
        // the store answers.
        var probe: Key = undefined;
        defer std.crypto.secureZero(u8, &probe);
        var id: KeyId = undefined;
        self.io.randomSecure(&id) catch return error.StoreFailed;
        loadKey(self.keys, id, &probe) catch |err| switch (err) {
            error.KeyMissing, error.StoreLockedOrKeyMissing => {},
            else => return err,
        };
        return true;
    }

    /// Returns how many sign-ins the file has.
    fn checkBytes(self: *Vault, bytes: []const u8) Error!u32 {
        const body = try parse(bytes);
        try verifySeal(bytes, try self.keyFor(body.key_id));
        return body.count;
    }

    fn holdsKey(self: *const Vault, id: KeyId) bool {
        const cached = self.cached orelse return false;
        return std.mem.eql(u8, &cached.id, &id);
    }

    fn keyFor(self: *Vault, id: KeyId) BlockedError!*const Key {
        if (self.holdsKey(id)) return &self.cached.?.key;
        var key: Key = undefined;
        defer std.crypto.secureZero(u8, &key);
        self.loadFileKey(id, &key) catch |err| {
            note(.warn, "connections key is not available: {s}", .{@errorName(err)});
            return err;
        };
        return self.remember(id, &key);
    }

    /// The key of a file that exists. A store that held its key exists too, so
    /// "none here" means out of reach, not that memory is the only choice.
    fn loadFileKey(self: *Vault, id: KeyId, key: *Key) BlockedError!void {
        loadKey(self.keys, id, key) catch |err| return if (err == error.NoSecureStore) error.StoreLocked else err;
    }

    /// Looks whether the store still has the key in memory, and puts it back if
    /// it is gone. Only for a key the current file was just checked with. A
    /// store that is locked, or may be, is never written to.
    fn confirmKey(self: *Vault, id: KeyId, key: *const Key) Saved {
        var found: Key = undefined;
        defer std.crypto.secureZero(u8, &found);
        var buffer: NameBuffer = undefined;
        const name = keyName(&buffer, id);
        var outcome = self.keys.load(name, &found);
        const gone = outcome == .missing;
        if (gone) {
            outcome = self.keys.save(name, key);
            if (outcome == .ok) outcome = self.keys.load(name, &found);
        }
        if (outcome != .ok or !std.crypto.timing_safe.eql(Key, key.*, found)) {
            note(.warn, "the secure store did not confirm the connections key: {s}", .{@tagName(outcome)});
            return .key_not_confirmed;
        }
        if (!gone) return .saved;
        note(.warn, "the connections key was gone from the secure store and was put back", .{});
        return .key_put_back;
    }

    fn remember(self: *Vault, id: KeyId, key: *const Key) *const Key {
        self.forgetKey();
        self.cached = .{ .id = id, .key = key.* };
        return &self.cached.?.key;
    }

    fn forgetKey(self: *Vault) void {
        if (self.cached) |*cached| std.crypto.secureZero(u8, &cached.key);
        self.cached = null;
    }

    /// Makes a key under a new id and proves it can be read back before
    /// anything depends on it.
    fn createKey(self: *Vault) BlockedError!KeyId {
        var id: KeyId = undefined;
        var key: Key = undefined;
        defer std.crypto.secureZero(u8, &key);
        self.io.randomSecure(&id) catch return error.StoreFailed;
        self.io.randomSecure(&key) catch return error.StoreFailed;
        var buffer: NameBuffer = undefined;
        const name = keyName(&buffer, id);
        try blockedBy(self.keys.save(name, &key));
        var back: Key = undefined;
        defer std.crypto.secureZero(u8, &back);
        const outcome = self.keys.load(name, &back);
        if (outcome != .ok or !std.crypto.timing_safe.eql(Key, key, back)) {
            _ = self.keys.erase(name);
            note(.warn, "a new connections key could not be read back: {s}", .{@tagName(outcome)});
            blockedBy(outcome) catch |err| switch (err) {
                error.KeyMissing, error.StoreLockedOrKeyMissing => {},
                else => return err,
            };
            return error.StoreFailed;
        }
        _ = self.remember(id, &key);
        return id;
    }

    fn discardKey(self: *Vault, id: KeyId) void {
        if (self.crashed()) return;
        self.forgetKey();
        var buffer: NameBuffer = undefined;
        _ = self.keys.erase(keyName(&buffer, id));
    }

    const Change = union(enum) {
        nothing,
        put: struct { id: []const u8, kind: Kind, secret: []const u8 },
        remove: []const u8,

        fn replaces(self: Change, id: []const u8) bool {
            return switch (self) {
                .nothing => false,
                .put => |new| std.mem.eql(u8, new.id, id),
                .remove => |removed| std.mem.eql(u8, removed, id),
            };
        }
    };

    fn rewrite(self: *Vault, dir: std.Io.Dir, name: []const u8, body: Body, key: *const Key, change: Change) Error!void {
        const bytes = try self.encode(body, key, change);
        defer self.allocator.free(bytes);
        try self.writeTemp(dir, bytes);
        dir.rename(TEMP_NAME, dir, name, self.io) catch {
            dir.deleteFile(self.io, TEMP_NAME) catch {};
            return error.WriteFailed;
        };
        self.syncDir(dir);
    }

    /// The new file: untouched entries are carried over as they are, and a
    /// changed one is encrypted straight into place.
    fn encode(self: *Vault, body: Body, key: *const Key, change: Change) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        try out.appendSlice(self.allocator, MAGIC);
        try appendInt(self.allocator, &out, u16, FORMAT_VERSION);
        try appendInt(self.allocator, &out, u16, 0);
        try appendInt(self.allocator, &out, u32, 0);
        try out.appendSlice(self.allocator, &body.key_id);
        var count: u32 = 0;
        var entries = body.iterate();
        while (entries.next() catch unreachable) |entry| {
            if (change.replaces(entry.id)) continue;
            try out.appendSlice(self.allocator, entry.raw);
            count += 1;
        }
        switch (change) {
            .put => |new| {
                if (count >= MAX_CONNECTIONS) return error.TooManyConnections;
                try out.append(self.allocator, @intCast(new.id.len));
                try out.append(self.allocator, @backingInt(new.kind));
                try appendInt(self.allocator, &out, u32, @intCast(new.secret.len));
                const nonce = try self.freshNonce();
                try out.appendSlice(self.allocator, &nonce);
                const tag_at = out.items.len;
                try out.appendNTimes(self.allocator, 0, Aead.tag_length);
                try out.appendSlice(self.allocator, new.id);
                const value = try out.addManyAsSlice(self.allocator, new.secret.len);
                var buffer: AssociatedData = undefined;
                const tag = out.items[tag_at..][0..Aead.tag_length];
                Aead.encrypt(value, tag, new.secret, associatedData(&buffer, body.key_id, new.kind, new.id), nonce, key.*);
                count += 1;
            },
            else => {},
        }
        std.mem.writeInt(u32, out.items[MAGIC.len + 4 ..][0..4], count, .little);
        const nonce = try self.freshNonce();
        var tag: [Aead.tag_length]u8 = undefined;
        Aead.encrypt(&.{}, &tag, &.{}, out.items, nonce, key.*);
        try out.appendSlice(self.allocator, &nonce);
        try out.appendSlice(self.allocator, &tag);
        if (out.items.len > MAX_FILE_BYTES) return error.FileTooLarge;
        return out.toOwnedSlice(self.allocator);
    }

    fn freshNonce(self: *Vault) error{WriteFailed}![Aead.nonce_length]u8 {
        var nonce: [Aead.nonce_length]u8 = undefined;
        self.io.randomSecure(&nonce) catch return error.WriteFailed;
        return nonce;
    }

    /// Leaves a complete, synced temporary file, or none. Its fixed name is
    /// safe under the file lock and means a crash can't pile up leftovers.
    fn writeTemp(self: *Vault, dir: std.Io.Dir, bytes: []const u8) Error!void {
        const io = self.io;
        dir.deleteFile(io, TEMP_NAME) catch |err| if (err != error.FileNotFound) return error.WriteFailed;
        var file = dir.createFile(io, TEMP_NAME, .{
            .exclusive = true,
            .permissions = PRIVATE_PERMISSIONS,
            .resolve_beneath = true,
        }) catch return error.WriteFailed;
        errdefer if (!self.crashed()) dir.deleteFile(io, TEMP_NAME) catch {};
        defer file.close(io);
        if (builtin.os.tag != .windows) file.setPermissions(io, PRIVATE_PERMISSIONS) catch return error.WriteFailed;
        try self.reach(.temp_created);
        const half = bytes.len / 2;
        file.writeStreamingAll(io, bytes[0..half]) catch return error.WriteFailed;
        try self.reach(.temp_half_written);
        file.writeStreamingAll(io, bytes[half..]) catch return error.WriteFailed;
        file.sync(io) catch return error.WriteFailed;
        try self.reach(.temp_synced);
    }

    /// The rename already happened, so a failure here can't undo the save.
    fn syncDir(self: *Vault, dir: std.Io.Dir) void {
        if (builtin.os.tag == .windows) return;
        const file: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
        file.sync(self.io) catch |err| note(.warn, "could not sync the data folder after saving connections: {s}", .{@errorName(err)});
    }

    const Guard = struct {
        dir: std.Io.Dir,
        file: std.Io.File,

        fn release(self: *Guard, io: std.Io) void {
            self.file.close(io);
            self.dir.close(io);
        }
    };

    /// Held across read, change and replace, so writers in any process take
    /// turns. The lock file stays: a writer that finds it replaced starts over.
    fn lockFile(self: *Vault) Error!Guard {
        const io = self.io;
        var dir = self.openDir() catch return error.WriteFailed;
        errdefer dir.close(io);
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + LOCK_WAIT_MS;
        var times_missing: usize = 0;
        while (true) {
            switch (try self.tryLockFile(dir)) {
                .locked => |file| return .{ .dir = dir, .file = file },
                .taken => times_missing = 0,
                .missing => {
                    times_missing += 1;
                    if (times_missing >= LOCK_MISSING_TRIES) return error.WriteFailed;
                },
            }
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.Busy;
            io.sleep(.fromMilliseconds(LOCK_POLL_MS), .awake) catch return error.Busy;
        }
    }

    const LockTry = union(enum) {
        locked: std.Io.File,
        /// Another writer has it, or put another file in its place.
        taken,
        missing,
    };

    fn tryLockFile(self: *Vault, dir: std.Io.Dir) Error!LockTry {
        const io = self.io;
        // macOS can answer "not found" when several writers create one file at
        // the same moment. It is there on a later try, unless the folder is gone.
        var file = dir.createFile(io, LOCK_NAME, .{
            .read = true,
            .truncate = false,
            .permissions = PRIVATE_PERMISSIONS,
            .resolve_beneath = true,
        }) catch |err| return if (err == error.FileNotFound) .missing else error.WriteFailed;
        var keep = false;
        defer if (!keep) file.close(io);
        if (!(file.tryLock(io, .exclusive) catch return error.WriteFailed)) return .taken;
        // Writers only keep each other out while they lock the same file.
        if (!(isStillNamed(io, dir, file, LOCK_NAME) catch return error.WriteFailed)) return .taken;
        keep = true;
        return .{ .locked = file };
    }

    fn openDir(self: *Vault) !std.Io.Dir {
        return std.Io.Dir.cwd().openDir(self.io, self.data_dir, .{ .iterate = true });
    }

    /// Replacement is atomic, so readers need no lock.
    fn readFileUnlocked(self: *Vault) Error!?[]u8 {
        var dir = self.openDir() catch |err| return if (err == error.FileNotFound) null else error.FileUnreadable;
        defer dir.close(self.io);
        return self.readFile(dir);
    }

    fn readFile(self: *Vault, dir: std.Io.Dir) Error!?[]u8 {
        return self.readNamed(dir, FILE_NAME);
    }

    fn readNamed(self: *Vault, dir: std.Io.Dir, name: []const u8) Error!?[]u8 {
        const io = self.io;
        var file = openForReading(io, dir, name) catch |err|
            return if (err == error.FileNotFound) null else error.FileUnreadable;
        defer file.close(io);
        const stat = file.stat(io) catch return error.FileUnreadable;
        if (stat.kind != .file) return error.FileUnreadable;
        if (builtin.os.tag != .windows and stat.permissions.toMode() & 0o077 != 0) {
            file.setPermissions(io, PRIVATE_PERMISSIONS) catch {};
        }
        // An oversized file is still looked at, since a newer version may allow it.
        const size: usize = @intCast(@min(stat.size, MAX_FILE_BYTES + 1));
        const bytes = try self.allocator.alloc(u8, size);
        errdefer self.allocator.free(bytes);
        const count = file.readPositionalAll(io, bytes, 0) catch return error.FileUnreadable;
        if (count != size) return error.FileUnreadable;
        return bytes;
    }

    fn setAsideName(self: *Vault, allocator: std.mem.Allocator) Error![]u8 {
        var random: [4]u8 = undefined;
        self.io.randomSecure(&random) catch return error.WriteFailed;
        const now = std.Io.Clock.real.now(self.io).toSeconds();
        const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(now, 0)) };
        const day = seconds.getEpochDay().calculateYearDay();
        const month = day.calculateMonthDay();
        const time = seconds.getDaySeconds();
        return std.fmt.allocPrint(allocator, "{s}{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}-{s}", .{
            SET_ASIDE_PREFIX,            day.year,                            month.month.numeric(),
            month.day_index + 1,         time.getHoursIntoDay(),              time.getMinutesIntoHour(),
            time.getSecondsIntoMinute(), &std.fmt.bytesToHex(random, .lower),
        });
    }

    fn reach(self: *Vault, step: Step) Error!void {
        if (!builtin.is_test) return;
        if (self.fault) |*fault| if (fault.at == step) {
            fault.reached = true;
            return if (fault.crash) error.SimulatedCrash else error.WriteFailed;
        };
    }

    /// A process that died cleans nothing up.
    fn crashed(self: *const Vault) bool {
        if (!builtin.is_test) return false;
        const fault = self.fault orelse return false;
        return fault.crash and fault.reached;
    }
};

/// Whether `name` leads to the open `file`. Both are in `dir`, so on one file
/// system, and an open file's number isn't given to another one.
fn isStillNamed(io: std.Io, dir: std.Io.Dir, file: std.Io.File, name: []const u8) !bool {
    const opened = try file.stat(io);
    const named = dir.statFile(io, name, .{}) catch |err| return if (err == error.FileNotFound) false else err;
    return opened.inode == named.inode;
}

/// Opens without following a link, and without waiting for a writer when the
/// name turns out to be a pipe: the caller refuses that by its type.
fn openForReading(io: std.Io, dir: std.Io.Dir, name: []const u8) !std.Io.File {
    if (builtin.os.tag == .windows) return dir.openFile(io, name, .{ .follow_symlinks = false });
    const fd = try std.posix.openat(dir.handle, name, .{
        .ACCMODE = .RDONLY,
        .NOFOLLOW = true,
        .NONBLOCK = true,
        .NOCTTY = true,
        .CLOEXEC = true,
    }, 0);
    return .{ .handle = fd, .flags = .{ .nonblocking = true } };
}

/// Trouble with the current file that moving it out of the way gets past.
/// While the store is locked or failing, waiting may fix it instead, and a file
/// from a newer version is fine: this Verde needs an update.
fn canSetAside(err: Error) bool {
    return switch (err) {
        error.KeyFromOtherBuild,
        error.StoreLockedOrKeyFromOtherBuild,
        error.KeyMissing,
        error.StoreLockedOrKeyMissing,
        error.FileDamaged,
        => true,
        else => false,
    };
}

const SET_ASIDE_PATTERN = SET_ASIDE_PREFIX ++ "dddddddd-dddddd-xxxxxxxx";
const SET_ASIDE_NAME_BYTES = SET_ASIDE_PATTERN.len;
const SetAsideName = [SET_ASIDE_NAME_BYTES]u8;

/// Exactly what `setAsideName` makes, so a name can't lead to another file.
fn isSetAsideName(name: []const u8) bool {
    if (name.len != SET_ASIDE_NAME_BYTES or !std.mem.startsWith(u8, name, SET_ASIDE_PREFIX)) return false;
    for (name[SET_ASIDE_PREFIX.len..], SET_ASIDE_PATTERN[SET_ASIDE_PREFIX.len..]) |byte, wanted| {
        const fits = switch (wanted) {
            'd' => std.ascii.isDigit(byte),
            'x' => std.ascii.isDigit(byte) or (byte >= 'a' and byte <= 'f'),
            else => byte == wanted,
        };
        if (!fits) return false;
    }
    return true;
}

/// Points where tests stop a save, as a failure that is cleaned up after or as
/// a crash that isn't.
const Step = enum { key_saved, temp_created, temp_half_written, temp_synced, set_aside };
const Fault = struct { at: Step, crash: bool, reached: bool = false };

/// A parsed file. Slices point into its bytes.
const Body = struct {
    key_id: KeyId,
    count: u32,
    entries: []const u8,

    fn iterate(self: Body) EntryIterator {
        return .{ .rest = self.entries };
    }

    fn has(self: Body, id: []const u8) bool {
        var entries = self.iterate();
        while (entries.next() catch unreachable) |entry| if (std.mem.eql(u8, entry.id, id)) return true;
        return false;
    }
};

const Entry = struct {
    raw: []const u8,
    kind: Kind,
    nonce: [Aead.nonce_length]u8,
    tag: [Aead.tag_length]u8,
    id: []const u8,
    value: []const u8,

    fn open(self: Entry, allocator: std.mem.Allocator, key_id: KeyId, key: *const Key) Error!Secret {
        const bytes = try allocator.alloc(u8, self.value.len);
        errdefer {
            std.crypto.secureZero(u8, bytes);
            allocator.free(bytes);
        }
        var buffer: AssociatedData = undefined;
        Aead.decrypt(bytes, self.value, self.tag, associatedData(&buffer, key_id, self.kind, self.id), self.nonce, key.*) catch
            return error.FileDamaged;
        return .{ .kind = self.kind, .bytes = bytes };
    }
};

const EntryIterator = struct {
    rest: []const u8,

    fn next(self: *EntryIterator) error{FileDamaged}!?Entry {
        if (self.rest.len == 0) return null;
        if (self.rest.len < ENTRY_HEADER_BYTES) return error.FileDamaged;
        const id_len: usize = self.rest[0];
        const value_len: usize = std.mem.readInt(u32, self.rest[2..6], .little);
        if (value_len > MAX_SECRET_BYTES) return error.FileDamaged;
        const total = ENTRY_HEADER_BYTES + id_len + value_len;
        if (self.rest.len < total) return error.FileDamaged;
        const raw = self.rest[0..total];
        self.rest = self.rest[total..];
        const id = raw[ENTRY_HEADER_BYTES..][0..id_len];
        validateId(id) catch return error.FileDamaged;
        return .{
            .raw = raw,
            .kind = @fromBackingInt(raw[1]),
            .nonce = raw[6..][0..Aead.nonce_length].*,
            .tag = raw[6 + Aead.nonce_length ..][0..Aead.tag_length].*,
            .id = id,
            .value = raw[ENTRY_HEADER_BYTES + id_len ..],
        };
    }
};

/// Checks the structure only, so walking the result's entries can't fail. The
/// version is read first: nothing after it is assumed about a newer file.
fn parse(bytes: []const u8) error{ FileDamaged, FileFromNewerVersion }!Body {
    if (bytes.len < VERSION_END or !std.mem.eql(u8, bytes[0..MAGIC.len], MAGIC)) return error.FileDamaged;
    const version = std.mem.readInt(u16, bytes[MAGIC.len..][0..2], .little);
    if (version > FORMAT_VERSION) return error.FileFromNewerVersion;
    // Version 1 is the first; an older one gets its own reader here.
    if (version != FORMAT_VERSION) return error.FileDamaged;
    if (bytes.len < HEADER_BYTES + SEAL_BYTES or bytes.len > MAX_FILE_BYTES) return error.FileDamaged;
    const body: Body = .{
        .key_id = bytes[HEADER_BYTES - KEY_ID_BYTES ..][0..KEY_ID_BYTES].*,
        .count = std.mem.readInt(u32, bytes[MAGIC.len + 4 ..][0..4], .little),
        .entries = bytes[HEADER_BYTES .. bytes.len - SEAL_BYTES],
    };
    if (body.count > MAX_CONNECTIONS) return error.FileDamaged;
    var count: u32 = 0;
    var entries = body.iterate();
    while (try entries.next()) |_| count += 1;
    if (count != body.count) return error.FileDamaged;
    return body;
}

fn verifySeal(bytes: []const u8, key: *const Key) error{FileDamaged}!void {
    const covered = bytes[0 .. bytes.len - SEAL_BYTES];
    const seal = bytes[covered.len..];
    Aead.decrypt(
        &.{},
        &.{},
        seal[Aead.nonce_length..][0..Aead.tag_length].*,
        covered,
        seal[0..Aead.nonce_length].*,
        key.*,
    ) catch return error.FileDamaged;
}

const AssociatedData = [ENTRY_DOMAIN.len + 2 + KEY_ID_BYTES + 1 + 1 + MAX_CONNECTION_ID_BYTES]u8;

fn associatedData(buffer: *AssociatedData, key_id: KeyId, kind: Kind, id: []const u8) []const u8 {
    var version: [2]u8 = undefined;
    std.mem.writeInt(u16, &version, FORMAT_VERSION, .little);
    var len: usize = 0;
    for ([_][]const u8{ ENTRY_DOMAIN, &version, &key_id, &.{ @backingInt(kind), @intCast(id.len) }, id }) |part| {
        @memcpy(buffer[len..][0..part.len], part);
        len += part.len;
    }
    return buffer[0..len];
}

const KEY_NAME_PREFIX = "home-key-";
pub const NameBuffer = [KEY_NAME_PREFIX.len + KEY_ID_BYTES * 2]u8;

fn keyName(buffer: *NameBuffer, id: KeyId) []const u8 {
    buffer.* = (KEY_NAME_PREFIX ++ @as([KEY_ID_BYTES * 2]u8, @splat('0'))).*;
    buffer[KEY_NAME_PREFIX.len..].* = std.fmt.bytesToHex(id, .lower);
    return buffer;
}

/// The key store name behind the start of a connections file, for cleaning up
/// after a check.
pub fn keyNameOf(bytes: []const u8, buffer: *NameBuffer) ?[]const u8 {
    return keyName(buffer, keyIdOf(bytes) orelse return null);
}

/// Null when the header isn't one this version knows.
fn keyIdOf(bytes: []const u8) ?KeyId {
    if (bytes.len < HEADER_BYTES or !std.mem.eql(u8, bytes[0..MAGIC.len], MAGIC)) return null;
    if (std.mem.readInt(u16, bytes[MAGIC.len..][0..2], .little) != FORMAT_VERSION) return null;
    return bytes[HEADER_BYTES - KEY_ID_BYTES ..][0..KEY_ID_BYTES].*;
}

/// The nonce of the seal: random, new with each save, and covered by the seal.
fn fileId(bytes: []const u8) FileId {
    return std.fmt.bytesToHex(bytes[bytes.len - SEAL_BYTES ..][0..Aead.nonce_length].*, .lower);
}

fn loadKey(keys: key_store.KeyStore, id: KeyId, key: *Key) BlockedError!void {
    var buffer: NameBuffer = undefined;
    return blockedBy(keys.load(keyName(&buffer, id), key));
}

fn blockedBy(outcome: key_store.Outcome) BlockedError!void {
    return switch (outcome) {
        .ok => {},
        .missing => error.KeyMissing,
        .not_visible => error.StoreLockedOrKeyMissing,
        .locked => error.StoreLocked,
        .other_build => error.KeyFromOtherBuild,
        .locked_or_other_build => error.StoreLockedOrKeyFromOtherBuild,
        .no_store => error.NoSecureStore,
        .no_tool => error.SecretToolMissing,
        .failed => error.StoreFailed,
    };
}

fn validateId(id: []const u8) error{InvalidConnectionId}!void {
    if (id.len == 0 or id.len > MAX_CONNECTION_ID_BYTES) return error.InvalidConnectionId;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "-_.:", byte) == null) return error.InvalidConnectionId;
    }
}

fn appendListed(allocator: std.mem.Allocator, items: *std.ArrayList(Listed), id: []const u8, kind: Kind) error{OutOfMemory}!void {
    const owned = try allocator.dupe(u8, id);
    errdefer allocator.free(owned);
    try items.append(allocator, .{ .id = owned, .kind = kind });
}

fn appendSetAside(allocator: std.mem.Allocator, items: *std.ArrayList(SetAside), name: []const u8, state: State, connections: u32) error{OutOfMemory}!void {
    const owned = try allocator.dupe(u8, name);
    errdefer allocator.free(owned);
    try items.append(allocator, .{ .name = owned, .state = state, .connections = connections });
}

fn freeSetAsideList(allocator: std.mem.Allocator, items: *std.ArrayList(SetAside)) void {
    for (items.items) |item| allocator.free(item.name);
    items.deinit(allocator);
}

fn appendInt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) error{OutOfMemory}!void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(allocator, &bytes);
}

/// Only fixed text and error or state names go through here; tests read it all.
fn note(comptime level: std.log.Level, comptime format: []const u8, args: anytype) void {
    if (builtin.is_test) {
        test_log.add(format, args);
        return;
    }
    const log = std.log.scoped(.connection_vault);
    switch (level) {
        .err => log.err(format, args),
        .warn => log.warn(format, args),
        .info => log.info(format, args),
        .debug => log.debug(format, args),
    }
}

const test_log = struct {
    var mutex: fair_mutex.Mutex = .{};
    var buffer: [16 * 1024]u8 = undefined;
    var len: usize = 0;

    fn add(comptime format: []const u8, args: anytype) void {
        mutex.lock();
        defer mutex.unlock();
        const line = std.fmt.bufPrint(buffer[len..], format ++ "\n", args) catch return;
        len += line.len;
    }
};

const testing = std.testing;

/// A key store in memory that can be told to misbehave. Several vaults may
/// share one, like processes share a keychain.
const FakeStore = struct {
    mutex: fair_mutex.Mutex = .{},
    items: std.StringArrayHashMapUnmanaged(Key) = .empty,
    loading: key_store.Outcome = .ok,
    saving: key_store.Outcome = .ok,
    erasing: key_store.Outcome = .ok,
    /// Reads answer with a different key than was saved.
    garbles: bool = false,
    calls: usize = 0,

    fn deinit(self: *FakeStore) void {
        for (self.items.keys()) |name| testing.allocator.free(name);
        self.items.deinit(testing.allocator);
    }

    fn keyStore(self: *FakeStore) key_store.KeyStore {
        return .{ .context = self, .vtable = &.{ .load = load, .save = save, .erase = erase } };
    }

    fn load(context: *anyopaque, name: []const u8, key: *Key) key_store.Outcome {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.calls += 1;
        if (self.loading != .ok) return self.loading;
        key.* = self.items.get(name) orelse return .missing;
        if (self.garbles) key[0] ^= 1;
        return .ok;
    }

    fn save(context: *anyopaque, name: []const u8, key: *const Key) key_store.Outcome {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.calls += 1;
        if (self.saving != .ok) return self.saving;
        const owned = testing.allocator.dupe(u8, name) catch return .failed;
        self.items.put(testing.allocator, owned, key.*) catch {
            testing.allocator.free(owned);
            return .failed;
        };
        return .ok;
    }

    fn erase(context: *anyopaque, name: []const u8) key_store.Outcome {
        const self: *FakeStore = @ptrCast(@alignCast(context));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.calls += 1;
        if (self.erasing != .ok) return self.erasing;
        const removed = self.items.fetchOrderedRemove(name) orelse return .missing;
        testing.allocator.free(removed.key);
        return .ok;
    }
};

const Home = struct {
    tmp: std.testing.TmpDir,
    store: FakeStore = .{},
    path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,

    fn init(self: *Home) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{ .iterate = true }) };
        errdefer self.tmp.cleanup();
        self.path_len = try self.tmp.dir.realPath(testing.io, &self.path_buffer);
    }

    fn deinit(self: *Home) void {
        self.store.deinit();
        self.tmp.cleanup();
    }

    /// Like another process, or this one after a restart.
    fn open(self: *Home) !Vault {
        return Vault.open(testing.allocator, testing.io, .{
            .data_dir = self.path_buffer[0..self.path_len],
            .keys = self.store.keyStore(),
        });
    }

    fn read(self: *Home) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, FILE_NAME, testing.allocator, .limited(MAX_FILE_BYTES + 1));
    }

    fn readNamed(self: *Home, name: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(MAX_FILE_BYTES + 1));
    }

    /// Newer than anything set aside for real, in the order of `day`.
    fn setAside(self: *Home, day: usize, bytes: []const u8) !void {
        var buffer: [SET_ASIDE_NAME_BYTES]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, SET_ASIDE_PREFIX ++ "209901{d:0>2}-000000-00000000", .{day});
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
    }

    fn write(self: *Home, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = FILE_NAME, .data = bytes });
    }

    fn state(self: *Home) !State {
        var vault = try self.open();
        defer vault.close();
        return vault.state();
    }

    fn names(self: *Home, prefix: []const u8) !usize {
        var count: usize = 0;
        var entries = self.tmp.dir.iterate();
        while (try entries.next(testing.io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, prefix)) count += 1;
        }
        return count;
    }
};

fn expectSecret(vault: *Vault, id: []const u8, expected: []const u8) !void {
    var secret = (try vault.get(testing.allocator, id)) orelse return error.TestExpectedSecret;
    defer secret.deinit(testing.allocator);
    try testing.expectEqualStrings(expected, secret.bytes);
}

fn expectIds(vault: *Vault, expected: []const []const u8) !void {
    const items = try vault.list(testing.allocator);
    defer freeList(testing.allocator, items);
    try testing.expectEqual(expected.len, items.len);
    for (expected, items) |id, item| try testing.expectEqualStrings(id, item.id);
}

test "sign-ins survive a restart and can be replaced, listed and removed" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    {
        var vault = try home.open();
        defer vault.close();
        // Opening, listing and looking into an empty home asks the store nothing.
        try expectIds(&vault, &.{});
        try testing.expectEqual(null, try vault.get(testing.allocator, "linear"));
        try testing.expect(!try vault.remove("linear"));
        try testing.expectEqual(0, home.store.calls);
        try testing.expectEqual(State.ready, try vault.state());
        try testing.expectEqual(0, try home.names(FILE_NAME));

        _ = try vault.put("linear", .oauth, "first");
        _ = try vault.put("notion", .api_key, "");
        _ = try vault.put("linear", .oauth, "second");
    }
    var vault = try home.open();
    defer vault.close();
    const before = home.store.calls;
    try expectIds(&vault, &.{ "notion", "linear" });
    try testing.expectEqual(before, home.store.calls);
    try expectSecret(&vault, "linear", "second");
    var empty = (try vault.get(testing.allocator, "notion")).?;
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(Kind.api_key, empty.kind);
    try testing.expectEqual(0, empty.bytes.len);
    try testing.expect(try vault.remove("notion"));
    try testing.expect(!try vault.remove("notion"));
    try testing.expectEqual(null, try vault.get(testing.allocator, "notion"));
    try testing.expectEqual(1, home.store.items.count());
    if (builtin.os.tag != .windows) {
        for ([_][]const u8{ FILE_NAME, LOCK_NAME }) |name| {
            const stat = try home.tmp.dir.statFile(testing.io, name, .{});
            try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
        }
    }
}

test "each key store answer is its own state and leaves the file alone" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    {
        var vault = try home.open();
        defer vault.close();
        _ = try vault.put("linear", .oauth, "kept");
    }
    const original = try home.read();
    defer testing.allocator.free(original);

    const Case = struct { answer: key_store.Outcome, state: State, err: Error };
    for ([_]Case{
        .{ .answer = .locked, .state = .store_locked, .err = error.StoreLocked },
        .{ .answer = .other_build, .state = .key_from_other_build, .err = error.KeyFromOtherBuild },
        .{ .answer = .locked_or_other_build, .state = .store_locked_or_key_from_other_build, .err = error.StoreLockedOrKeyFromOtherBuild },
        .{ .answer = .missing, .state = .key_missing, .err = error.KeyMissing },
        .{ .answer = .not_visible, .state = .store_locked_or_key_missing, .err = error.StoreLockedOrKeyMissing },
        // The store that held the key exists, so it is out of reach.
        .{ .answer = .no_store, .state = .store_locked, .err = error.StoreLocked },
        .{ .answer = .no_tool, .state = .secret_tool_missing, .err = error.SecretToolMissing },
        .{ .answer = .failed, .state = .store_failed, .err = error.StoreFailed },
    }) |case| {
        var vault = try home.open();
        defer vault.close();
        home.store.loading = case.answer;
        try testing.expectEqual(case.state, try vault.state());
        try testing.expectEqual(case.state, stateOf(case.err).?);
        try testing.expectError(case.err, vault.get(testing.allocator, "linear"));
        try testing.expectError(case.err, vault.put("linear", .oauth, "lost?"));
        try testing.expectError(case.err, vault.put("other", .oauth, "lost?"));
        try testing.expectError(case.err, vault.remove("linear"));
        try expectIds(&vault, &.{"linear"});
        const now = try home.read();
        defer testing.allocator.free(now);
        try testing.expectEqualSlices(u8, original, now);

        // The same vault works once the store does; no restart.
        home.store.loading = .ok;
        try testing.expectEqual(State.ready, try vault.state());
        try expectSecret(&vault, "linear", "kept");
        // And keeps working if the store locks itself later.
        home.store.loading = .locked;
        try expectSecret(&vault, "linear", "kept");
        home.store.loading = .ok;
    }
}

test "every blocking state has its own message on every system" {
    for ([_]std.Target.Os.Tag{ .linux, .macos, .windows }) |os| {
        const states = std.enums.values(State);
        for (states, 0..) |state, index| {
            const message = state.messageFor(os);
            try testing.expect(message.len > 0);
            for (states[index + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, message, other.messageFor(os)));
        }
    }
}

test "each way of saving and deleting has its own message" {
    inline for (.{ Saved, Deleted }) |Result| {
        const results = std.enums.values(Result);
        for (results, 0..) |result, index| {
            for (results[index + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, result.message(), other.message()));
        }
    }
}

test "a first save that the store refuses writes no file" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    var vault = try home.open();
    defer vault.close();
    home.store.saving = .locked;
    try testing.expectError(error.StoreLocked, vault.put("linear", .oauth, "secret"));
    home.store.saving = .no_store;
    try testing.expectError(error.NoSecureStore, vault.put("linear", .oauth, "secret"));
    home.store.saving = .ok;
    // A key that doesn't come back the same is not trusted, nor left behind.
    home.store.garbles = true;
    try testing.expectError(error.StoreFailed, vault.put("linear", .oauth, "secret"));
    home.store.garbles = false;
    try testing.expectEqual(0, try home.names(FILE_NAME));
    try testing.expectEqual(0, home.store.items.count());
    _ = try vault.put("linear", .oauth, "secret");
    try expectSecret(&vault, "linear", "secret");
}

test "memory only is a separate choice and touches neither store nor disk" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    home.store.loading = .no_store;
    home.store.saving = .no_store;
    {
        var vault = try home.open();
        defer vault.close();
        try testing.expectEqual(State.no_secure_store, try vault.state());
        try testing.expectError(error.NoSecureStore, vault.put("linear", .oauth, "secret"));
        try testing.expectEqual(null, try vault.get(testing.allocator, "linear"));
    }
    const calls = home.store.calls;
    const files = try home.names("");
    var vault = try home.open();
    defer vault.close();
    vault.storage = .memory_only;
    try testing.expectEqual(State.memory_only, try vault.state());
    _ = try vault.put("linear", .oauth, "one");
    _ = try vault.put("linear", .api_key, "two");
    _ = try vault.put("notion", .oauth, "three");
    try expectSecret(&vault, "linear", "two");
    try expectIds(&vault, &.{ "linear", "notion" });
    try testing.expect(try vault.remove("notion"));
    try testing.expect(!try vault.remove("notion"));
    try testing.expectError(error.StartFreshNotNeeded, vault.startFresh(testing.allocator));
    try testing.expectEqual(calls, home.store.calls);
    try testing.expectEqual(files, try home.names(""));
}

test "a changed or shortened file is reported and never overwritten" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    {
        var vault = try home.open();
        defer vault.close();
        _ = try vault.put("linear", .oauth, "alpha");
        _ = try vault.put("notion", .oauth, "bravo");
    }
    const original = try home.read();
    defer testing.allocator.free(original);
    const changed = try testing.allocator.dupe(u8, original);
    defer testing.allocator.free(changed);

    // Every single byte is covered. A flipped key id names another key, and a
    // raised version is a newer file, so those have their own states.
    for (0..original.len) |index| {
        changed[index] ^= 1;
        defer changed[index] = original[index];
        try home.write(changed);
        const expected: State = switch (index) {
            0...MAGIC.len - 1, MAGIC.len => .file_damaged,
            MAGIC.len + 1 => .file_from_newer_version,
            HEADER_BYTES - KEY_ID_BYTES...HEADER_BYTES - 1 => .key_missing,
            else => .file_damaged,
        };
        try testing.expectEqual(expected, try home.state());
    }
    for (0..original.len) |len| {
        try home.write(original[0..len]);
        try testing.expectEqual(State.file_damaged, try home.state());
    }

    changed[original.len - 1] ^= 1;
    try home.write(changed);
    var vault = try home.open();
    defer vault.close();
    try testing.expectError(error.FileDamaged, vault.put("linear", .oauth, "new"));
    try testing.expectError(error.FileDamaged, vault.remove("linear"));
    try testing.expectError(error.FileDamaged, vault.get(testing.allocator, "linear"));
    const after = try home.read();
    defer testing.allocator.free(after);
    try testing.expectEqualSlices(u8, changed, after);
}

test "an entry opens only for its own connection, kind and home" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    var vault = try home.open();
    defer vault.close();
    _ = try vault.put("aaaa", .oauth, "alpha");
    _ = try vault.put("bbbb", .oauth, "bravo");
    const bytes = try home.read();
    defer testing.allocator.free(bytes);
    const key = &vault.cached.?.key;
    const entry_len = ENTRY_HEADER_BYTES + "aaaa".len + "alpha".len;
    const first = bytes[HEADER_BYTES..][0..entry_len];
    const second = bytes[HEADER_BYTES + entry_len ..][0..entry_len];

    // Swapped without the key: the seal catches it.
    const id_at = ENTRY_HEADER_BYTES;
    std.mem.swap([4]u8, first[id_at..][0..4], second[id_at..][0..4]);
    try home.write(bytes);
    try testing.expectError(error.FileDamaged, vault.get(testing.allocator, "aaaa"));

    // Even a file sealed again with the right key doesn't make them valid.
    reseal(bytes, key);
    try home.write(bytes);
    try testing.expectEqual(State.ready, try vault.state());
    try testing.expectError(error.FileDamaged, vault.get(testing.allocator, "aaaa"));
    try testing.expectError(error.FileDamaged, vault.get(testing.allocator, "bbbb"));
    std.mem.swap([4]u8, first[id_at..][0..4], second[id_at..][0..4]);
    first[1] = @backingInt(Kind.api_key);
    reseal(bytes, key);
    try home.write(bytes);
    try testing.expectError(error.FileDamaged, vault.get(testing.allocator, "aaaa"));
    try expectSecret(&vault, "bbbb", "bravo");

    // An entry from another home's file, with the same connection id.
    var other: Home = undefined;
    try other.init();
    defer other.deinit();
    var other_vault = try other.open();
    defer other_vault.close();
    _ = try other_vault.put("bbbb", .oauth, "other");
    const foreign = try other.read();
    defer testing.allocator.free(foreign);
    @memcpy(second, foreign[HEADER_BYTES..][0..entry_len]);
    reseal(bytes, key);
    try home.write(bytes);
    try testing.expectError(error.FileDamaged, vault.get(testing.allocator, "bbbb"));

    // The same with one key for both homes: the key id still tells them apart.
    var secret = (try other_vault.get(testing.allocator, "bbbb")).?;
    defer secret.deinit(testing.allocator);
    const body = try parse(foreign);
    var entries = body.iterate();
    const entry = (try entries.next()).?;
    try testing.expectError(error.FileDamaged, entry.open(testing.allocator, vault.cached.?.id, &other_vault.cached.?.key));
}

fn reseal(bytes: []u8, key: *const Key) void {
    const covered = bytes[0 .. bytes.len - SEAL_BYTES];
    const seal = bytes[covered.len..];
    Aead.encrypt(&.{}, seal[Aead.nonce_length..][0..Aead.tag_length], &.{}, covered, seal[0..Aead.nonce_length].*, key.*);
}

test "every save uses a new nonce" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    var vault = try home.open();
    defer vault.close();
    var seen: [2][]u8 = undefined;
    for (&seen) |*bytes| {
        _ = try vault.put("linear", .oauth, "same");
        bytes.* = try home.read();
    }
    defer for (seen) |bytes| testing.allocator.free(bytes);
    const nonce_at = HEADER_BYTES + 6;
    try testing.expect(!std.mem.eql(u8, seen[0][nonce_at..][0..Aead.nonce_length], seen[1][nonce_at..][0..Aead.nonce_length]));
    const seal_at = seen[0].len - SEAL_BYTES;
    try testing.expect(!std.mem.eql(u8, seen[0][seal_at..][0..Aead.nonce_length], seen[1][seal_at..][0..Aead.nonce_length]));
}

test "a file from a newer version is refused untouched, whatever it holds" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    const newer = try testing.allocator.alloc(u8, MAX_FILE_BYTES + 10);
    defer testing.allocator.free(newer);
    @memset(newer, 0xee);
    @memcpy(newer[0..MAGIC.len], MAGIC);
    std.mem.writeInt(u16, newer[MAGIC.len..][0..2], FORMAT_VERSION + 1, .little);
    for ([_][]const u8{ newer[0..VERSION_END], newer[0..300], newer }) |bytes| {
        try home.write(bytes);
        var vault = try home.open();
        defer vault.close();
        try testing.expectEqual(State.file_from_newer_version, try vault.state());
        try testing.expectError(error.FileFromNewerVersion, vault.put("linear", .oauth, "x"));
        try testing.expectError(error.FileFromNewerVersion, vault.remove("linear"));
        try testing.expectError(error.FileFromNewerVersion, vault.list(testing.allocator));
        try testing.expectError(error.FileFromNewerVersion, vault.currentFile());
        // An update fixes this, so nobody is led away from the file.
        try testing.expectError(error.FileFromNewerVersion, vault.startFresh(testing.allocator));
        const after = try home.tmp.dir.readFileAlloc(testing.io, FILE_NAME, testing.allocator, .unlimited);
        defer testing.allocator.free(after);
        try testing.expectEqualSlices(u8, bytes, after);
    }
    // There is no version before 1.
    std.mem.writeInt(u16, newer[MAGIC.len..][0..2], 0, .little);
    try home.write(newer[0..300]);
    try testing.expectEqual(State.file_damaged, try home.state());
    try testing.expectEqual(0, home.store.calls);
}

test "a file that can't be read is not mistaken for an empty home" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    try home.tmp.dir.symLink(testing.io, "elsewhere", FILE_NAME, .{});
    var vault = try home.open();
    defer vault.close();
    try testing.expectEqual(State.file_unreadable, try vault.state());
    try testing.expectError(error.FileUnreadable, vault.put("linear", .oauth, "x"));
    try testing.expectError(error.FileUnreadable, vault.startFresh(testing.allocator));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

fn makePipe(home: *Home, name: []const u8) !void {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buffer, "{s}/{s}", .{ home.path_buffer[0..home.path_len], name }, 0);
    try testing.expectEqual(0, mkfifo(path, 0o600));
}

test "a named pipe or folder in place of a file is refused at once" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    try makePipe(&home, FILE_NAME);
    const aside = SET_ASIDE_PREFIX ++ "20260102-030405-0123abcd";
    try makePipe(&home, aside);
    // Opening a pipe the ordinary way would wait here for a writer.
    var vault = try home.open();
    defer vault.close();
    try testing.expectEqual(State.file_unreadable, try vault.state());
    try testing.expectError(error.FileUnreadable, vault.put("linear", .oauth, "x"));
    try testing.expectError(error.FileUnreadable, vault.get(testing.allocator, "linear"));
    try testing.expectError(error.FileUnreadable, vault.startFresh(testing.allocator));
    try testing.expectError(error.FileUnreadable, vault.restore(testing.allocator, aside, null));
    const items = try vault.listSetAside(testing.allocator);
    defer freeSetAside(testing.allocator, items);
    try testing.expectEqual(State.file_unreadable, items[0].state);
    try home.tmp.dir.deleteFile(testing.io, FILE_NAME);
    try home.tmp.dir.createDir(testing.io, FILE_NAME, .default_dir);
    try testing.expectEqual(State.file_unreadable, try vault.state());
}

test "a save that fails or crashes at any step keeps the previous value" {
    for ([_]Step{ .temp_created, .temp_half_written, .temp_synced }) |step| {
        for ([_]bool{ false, true }) |crash| {
            var home: Home = undefined;
            try home.init();
            defer home.deinit();
            {
                var vault = try home.open();
                defer vault.close();
                _ = try vault.put("linear", .oauth, "before");
                vault.fault = .{ .at = step, .crash = crash };
                const expected: Error = if (crash) error.SimulatedCrash else error.WriteFailed;
                try testing.expectError(expected, vault.put("linear", .oauth, "after"));
                try testing.expectError(expected, vault.remove("linear"));
                try testing.expectEqual(@as(usize, if (crash) 1 else 0), try home.names(TEMP_NAME));
            }
            var vault = try home.open();
            defer vault.close();
            try testing.expectEqual(State.ready, try vault.state());
            try expectSecret(&vault, "linear", "before");
            // A leftover doesn't get in the way of the next save.
            _ = try vault.put("linear", .oauth, "after");
            try expectSecret(&vault, "linear", "after");
            try testing.expectEqual(0, try home.names(TEMP_NAME));
        }
    }
}

test "a first save that crashes leaves a home that can still be set up" {
    for ([_]Step{ .key_saved, .temp_created, .temp_half_written, .temp_synced }) |step| {
        for ([_]bool{ false, true }) |crash| {
            var home: Home = undefined;
            try home.init();
            defer home.deinit();
            {
                var vault = try home.open();
                defer vault.close();
                vault.fault = .{ .at = step, .crash = crash };
                try testing.expectError(if (crash) error.SimulatedCrash else error.WriteFailed, vault.put("linear", .oauth, "x"));
                // A failure takes its key back; a crash can't, and that key protects nothing.
                try testing.expectEqual(@as(usize, if (crash) 1 else 0), home.store.items.count());
            }
            var vault = try home.open();
            defer vault.close();
            try testing.expectEqual(State.ready, try vault.state());
            try expectIds(&vault, &.{});
            _ = try vault.put("linear", .oauth, "y");
            try expectSecret(&vault, "linear", "y");
        }
    }
}

test "starting fresh sets the old file aside under a new key" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    {
        var vault = try home.open();
        defer vault.close();
        try testing.expectError(error.StartFreshNotNeeded, vault.startFresh(testing.allocator));
        _ = try vault.put("linear", .oauth, "old");
        try testing.expectError(error.StartFreshNotNeeded, vault.startFresh(testing.allocator));
    }
    const original = try home.read();
    defer testing.allocator.free(original);

    // Waiting can fix these, so they don't cost anyone their sign-ins.
    for ([_]key_store.Outcome{ .locked, .no_store, .no_tool, .failed }) |answer| {
        var vault = try home.open();
        defer vault.close();
        home.store.loading = answer;
        try testing.expect(std.meta.isError(vault.startFresh(testing.allocator)));
        home.store.loading = .ok;
    }
    try testing.expectEqual(0, try home.names(SET_ASIDE_PREFIX));

    // The key is there but this build may not open it.
    const old_name = home.store.items.keys()[0];
    const old_key = home.store.items.values()[0];
    home.store.items.values()[0] = @splat(0);
    var vault = try home.open();
    defer vault.close();
    try testing.expectEqual(State.file_damaged, try vault.state());

    // Failures on the way put everything back.
    for ([_]Step{ .key_saved, .temp_synced, .set_aside }) |step| {
        vault.fault = .{ .at = step, .crash = false };
        try testing.expectError(error.WriteFailed, vault.startFresh(testing.allocator));
        const now = try home.read();
        defer testing.allocator.free(now);
        try testing.expectEqualSlices(u8, original, now);
        try testing.expectEqual(1, home.store.items.count());
        try testing.expectEqual(0, try home.names(SET_ASIDE_PREFIX));
        try testing.expectEqual(0, try home.names(TEMP_NAME));
    }
    vault.fault = null;

    const aside = try vault.startFresh(testing.allocator);
    defer testing.allocator.free(aside);
    const kept = try home.tmp.dir.readFileAlloc(testing.io, aside, testing.allocator, .limited(MAX_FILE_BYTES));
    defer testing.allocator.free(kept);
    try testing.expectEqualSlices(u8, original, kept);
    try testing.expectEqual(State.ready, try vault.state());
    try expectIds(&vault, &.{});
    _ = try vault.put("linear", .oauth, "new");
    try expectSecret(&vault, "linear", "new");
    // A second press finds nothing wrong.
    try testing.expectError(error.StartFreshNotNeeded, vault.startFresh(testing.allocator));

    // The build that owns the old key can still open the old file.
    try testing.expectEqual(2, home.store.items.count());
    try home.store.items.put(testing.allocator, old_name, old_key);
    try home.write(kept);
    var old_build = try home.open();
    defer old_build.close();
    try expectSecret(&old_build, "linear", "old");
}

/// A home whose sign-ins are under a key in `first`, opened while another
/// keyring answers, and started fresh there.
const TwoKeyrings = struct {
    home: Home,
    second: FakeStore = .{},
    aside: []u8 = &.{},

    fn init(self: *TwoKeyrings, answer: key_store.Outcome) !void {
        self.* = .{ .home = undefined };
        try self.home.init();
        errdefer self.home.deinit();
        {
            var vault = try self.home.open();
            defer vault.close();
            _ = try vault.put("linear", .oauth, "old");
        }
        self.swap();
        var vault = try self.home.open();
        defer vault.close();
        self.home.store.loading = answer;
        const state = try vault.state();
        try testing.expectEqual(@as(State, if (answer == .ok) .key_missing else .store_locked_or_key_missing), state);
        self.home.store.loading = .ok;
        self.aside = try vault.startFresh(testing.allocator);
    }

    /// The other keyring answers from now on.
    fn swap(self: *TwoKeyrings) void {
        std.mem.swap(FakeStore, &self.home.store, &self.second);
    }

    /// The keyring that answers now gets the other one's keys too.
    fn shareKeys(self: *TwoKeyrings) !void {
        for (self.second.items.keys(), self.second.items.values()) |name, *key| {
            try testing.expectEqual(key_store.Outcome.ok, self.home.store.keyStore().save(name, key));
        }
    }

    fn deinit(self: *TwoKeyrings) void {
        testing.allocator.free(self.aside);
        self.second.deinit();
        self.home.deinit();
    }

    fn files(self: *TwoKeyrings) !usize {
        return self.home.names(FILE_NAME);
    }
};

test "a set-aside file comes back when its keyring does" {
    for ([_]bool{ false, true }) |newer_sign_ins| {
        var both: TwoKeyrings = undefined;
        try both.init(if (newer_sign_ins) .not_visible else .ok);
        defer both.deinit();
        const home = &both.home;
        var vault = try home.open();
        defer vault.close();
        // Here the old key can't be read, so there is nothing to offer.
        try testing.expectEqual(State.ready, try vault.state());
        try testing.expectError(error.KeyMissing, vault.restore(testing.allocator, both.aside, null));
        if (newer_sign_ins) _ = try vault.put("notion", .oauth, "new");

        both.swap();
        var back = try home.open();
        defer back.close();
        try testing.expectError(error.KeyMissing, back.get(testing.allocator, "notion"));
        try testing.expectEqual(State.earlier_found, try back.state());
        {
            const items = try back.listSetAside(testing.allocator);
            defer freeSetAside(testing.allocator, items);
            try testing.expectEqual(1, items.len);
            try testing.expectEqualStrings(both.aside, items[0].name);
            try testing.expectEqual(State.ready, items[0].state);
            try testing.expectEqual(1, items[0].connections);
        }
        const newer = (try back.restore(testing.allocator, both.aside, null)).?;
        defer testing.allocator.free(newer);
        try testing.expectEqual(State.ready, try back.state());
        try expectSecret(&back, "linear", "old");
        try testing.expectEqual(2, try both.files());

        // The newer file was kept too, and comes back the same way.
        both.swap();
        var again = try home.open();
        defer again.close();
        try testing.expectEqual(@as(State, if (newer_sign_ins) .earlier_found else .key_missing), try again.state());
        const older = (try again.restore(testing.allocator, newer, null)).?;
        defer testing.allocator.free(older);
        if (newer_sign_ins) try expectSecret(&again, "notion", "new") else try expectIds(&again, &.{});
        try testing.expectEqual(2, try both.files());
    }
}

test "a set-aside file never replaces newer sign-ins" {
    var both: TwoKeyrings = undefined;
    try both.init(.ok);
    defer both.deinit();
    const home = &both.home;
    // Both keys can be read, as when a key was only gone for a while.
    try both.shareKeys();
    var vault = try home.open();
    defer vault.close();
    try testing.expectEqual(State.ready_earlier_found, try vault.state());
    _ = try vault.put("notion", .oauth, "new");
    try testing.expectEqual(State.ready, try vault.state());
    const before = try home.read();
    defer testing.allocator.free(before);
    try testing.expectError(error.NewerSignInsExist, vault.restore(testing.allocator, both.aside, null));
    {
        const after = try home.read();
        defer testing.allocator.free(after);
        try testing.expectEqualSlices(u8, before, after);
    }
    // While the store can't answer for the current file, it isn't moved either.
    vault.forgetKey();
    home.store.loading = .locked;
    try testing.expectError(error.StoreLocked, vault.restore(testing.allocator, both.aside, null));
    home.store.loading = .ok;
    try testing.expectEqual(2, try both.files());

    // Nothing connected any more: the empty file gives way.
    try testing.expect(try vault.remove("notion"));
    try testing.expectEqual(State.ready_earlier_found, try vault.state());
    try testing.expectEqual(null, try vault.restore(testing.allocator, both.aside, null));
    try expectSecret(&vault, "linear", "old");
    try testing.expectEqual(1, try both.files());
    try testing.expectError(error.NotSetAside, vault.restore(testing.allocator, both.aside, null));
}

test "restoring checks the name and the file, and undoes a failure" {
    var both: TwoKeyrings = undefined;
    try both.init(.ok);
    defer both.deinit();
    const home = &both.home;
    both.swap();
    var vault = try home.open();
    defer vault.close();
    for ([_][]const u8{
        "",
        FILE_NAME,
        LOCK_NAME,
        SET_ASIDE_PREFIX ++ "../../../etc/passwd...x",
        SET_ASIDE_PREFIX ++ "20260102-030405-0123ABCD",
        SET_ASIDE_PREFIX ++ "20260102-030405-0123abcd",
        SET_ASIDE_PREFIX ++ "20260102-030405-0123abcd0",
    }) |name| try testing.expectError(error.NotSetAside, vault.restore(testing.allocator, name, null));

    const newer = try home.read();
    defer testing.allocator.free(newer);
    const kept = try home.tmp.dir.readFileAlloc(testing.io, both.aside, testing.allocator, .limited(MAX_FILE_BYTES));
    defer testing.allocator.free(kept);
    kept[kept.len - 1] ^= 1;
    try home.tmp.dir.writeFile(testing.io, .{ .sub_path = both.aside, .data = kept });
    try testing.expectError(error.FileDamaged, vault.restore(testing.allocator, both.aside, null));
    try testing.expectEqual(State.key_missing, try vault.state());
    kept[kept.len - 1] ^= 1;
    try home.tmp.dir.writeFile(testing.io, .{ .sub_path = both.aside, .data = kept });

    vault.fault = .{ .at = .set_aside, .crash = false };
    try testing.expectError(error.WriteFailed, vault.restore(testing.allocator, both.aside, null));
    {
        const now = try home.read();
        defer testing.allocator.free(now);
        try testing.expectEqualSlices(u8, newer, now);
    }
    try testing.expectEqual(2, try both.files());
    // Killed between the two renames: both files are still there to choose.
    vault.fault = .{ .at = .set_aside, .crash = true };
    try testing.expectError(error.SimulatedCrash, vault.restore(testing.allocator, both.aside, null));
    try testing.expectEqual(2, try home.names(SET_ASIDE_PREFIX));
    var after = try home.open();
    defer after.close();
    try testing.expectEqual(State.ready_earlier_found, try after.state());
    try testing.expectEqual(null, try after.restore(testing.allocator, both.aside, null));
    try expectSecret(&after, "linear", "old");
}

test "the newest eight set-aside files with sign-ins are looked at" {
    var both: TwoKeyrings = undefined;
    try both.init(.ok);
    defer both.deinit();
    const home = &both.home;
    both.swap();
    const empty = try home.read();
    defer testing.allocator.free(empty);
    const with_sign_in = try home.readNamed(both.aside);
    defer testing.allocator.free(with_sign_in);
    // Files with nothing to put back don't hide an older one that has.
    for (1..12) |day| try home.setAside(day, empty);
    try home.setAside(12, "not a vault");
    try home.tmp.dir.writeFile(testing.io, .{ .sub_path = SET_ASIDE_PREFIX ++ "copy", .data = with_sign_in });
    var vault = try home.open();
    defer vault.close();
    home.store.calls = 0;
    try testing.expectEqual(State.earlier_found, try vault.state());
    // The current file's key and the one that opens; not the empty ones.
    try testing.expectEqual(2, home.store.calls);
    {
        const items = try vault.listSetAside(testing.allocator);
        defer freeSetAside(testing.allocator, items);
        try testing.expectEqual(2, items.len);
        try testing.expectEqual(State.file_damaged, items[0].state);
        try testing.expectEqualStrings(both.aside, items[1].name);
        try testing.expectEqual(State.ready, items[1].state);
    }

    for (13..13 + MAX_SET_ASIDE_ASKED_ABOUT) |day| try home.setAside(day, with_sign_in);
    home.store.calls = 0;
    const items = try vault.listSetAside(testing.allocator);
    defer freeSetAside(testing.allocator, items);
    try testing.expectEqual(MAX_SET_ASIDE_ASKED_ABOUT, items.len);
    try testing.expectEqual(MAX_SET_ASIDE_ASKED_ABOUT, home.store.calls);
    try testing.expectEqualStrings(SET_ASIDE_PREFIX ++ "20990120-000000-00000000", items[0].name);
}

test "one refusal is enough: a store that can't answer isn't asked again" {
    for ([_]struct { answer: key_store.Outcome, state: State, asks: usize }{
        .{ .answer = .locked, .state = .store_locked, .asks = 1 },
        .{ .answer = .no_store, .state = .store_locked, .asks = 1 },
        .{ .answer = .no_tool, .state = .secret_tool_missing, .asks = 1 },
        .{ .answer = .failed, .state = .store_failed, .asks = 1 },
        // These are about one key. Another may still be there.
        .{ .answer = .missing, .state = .key_missing, .asks = 5 },
        .{ .answer = .other_build, .state = .key_from_other_build, .asks = 5 },
        .{ .answer = .not_visible, .state = .store_locked_or_key_missing, .asks = 5 },
    }) |case| {
        var home: Home = undefined;
        try home.init();
        defer home.deinit();
        var vault = try home.open();
        defer vault.close();
        _ = try vault.put("linear", .oauth, "one");
        const bytes = try home.read();
        defer testing.allocator.free(bytes);
        _ = try vault.remove("linear");
        for (1..6) |day| try home.setAside(day, bytes);

        home.store.loading = case.answer;
        home.store.calls = 0;
        try testing.expectEqual(State.ready, try vault.state());
        try testing.expectEqual(case.asks, home.store.calls);
        home.store.calls = 0;
        const items = try vault.listSetAside(testing.allocator);
        defer freeSetAside(testing.allocator, items);
        try testing.expectEqual(5, items.len);
        for (items) |item| try testing.expectEqual(case.state, item.state);
        try testing.expectEqual(case.asks, home.store.calls);
        home.store.calls = 0;
        var cleared = try vault.removeFromSetAside(testing.allocator, "linear");
        defer cleared.deinit(testing.allocator);
        try testing.expectEqual(0, cleared.files);
        try testing.expectEqual(5, cleared.left.len);
        for (cleared.left) |item| try testing.expectEqual(case.state, item.state);
        try testing.expectEqual(case.asks, home.store.calls);
    }
}

test "only a lost key or a damaged file points to earlier sign-ins" {
    var both: TwoKeyrings = undefined;
    try both.init(.ok);
    defer both.deinit();
    const home = &both.home;
    both.swap();
    // The old key opens whatever happens to the current one.
    var picky: PickyStore = .{ .inner = home.store.keyStore(), .open_name = home.store.items.keys()[0] };
    const original = try home.read();
    defer testing.allocator.free(original);
    var vault = try Vault.open(testing.allocator, testing.io, .{ .data_dir = home.path_buffer[0..home.path_len], .keys = picky.keyStore() });
    defer vault.close();
    for ([_]struct { answer: key_store.Outcome, state: State }{
        .{ .answer = .missing, .state = .earlier_found },
        .{ .answer = .not_visible, .state = .store_locked_or_key_missing },
        .{ .answer = .other_build, .state = .key_from_other_build },
        .{ .answer = .locked_or_other_build, .state = .store_locked_or_key_from_other_build },
        .{ .answer = .locked, .state = .store_locked },
        .{ .answer = .no_tool, .state = .secret_tool_missing },
        .{ .answer = .failed, .state = .store_failed },
    }) |case| {
        picky.others = case.answer;
        try testing.expectEqual(case.state, try vault.state());
        // The caller can still offer it next to that advice.
        const items = try vault.listSetAside(testing.allocator);
        defer freeSetAside(testing.allocator, items);
        try testing.expectEqual(State.ready, items[0].state);
    }
    const changed = try testing.allocator.dupe(u8, original);
    defer testing.allocator.free(changed);
    changed[0] ^= 1;
    try home.write(changed);
    try testing.expectEqual(State.earlier_found, try vault.state());
    changed[0] ^= 1;
    std.mem.writeInt(u16, changed[MAGIC.len..][0..2], FORMAT_VERSION + 1, .little);
    try home.write(changed);
    try testing.expectEqual(State.file_from_newer_version, try vault.state());
    // Neither way past it is open, and nothing moved.
    try testing.expectError(error.FileFromNewerVersion, vault.startFresh(testing.allocator));
    for ([_]?[]const u8{ null, &fileId(changed) }) |replacing| {
        try testing.expectError(error.FileFromNewerVersion, vault.restore(testing.allocator, both.aside, replacing));
    }
    const after = try home.read();
    defer testing.allocator.free(after);
    try testing.expectEqualSlices(u8, changed, after);
    try testing.expectEqual(2, try both.files());
}

/// Opens one key and gives the same answer about every other.
const PickyStore = struct {
    inner: key_store.KeyStore,
    open_name: []const u8,
    others: key_store.Outcome = .ok,

    fn keyStore(self: *PickyStore) key_store.KeyStore {
        return .{ .context = self, .vtable = &.{ .load = load, .save = save, .erase = erase } };
    }

    fn load(context: *anyopaque, name: []const u8, key: *Key) key_store.Outcome {
        const self: *PickyStore = @ptrCast(@alignCast(context));
        return if (std.mem.eql(u8, name, self.open_name)) self.inner.load(name, key) else self.others;
    }

    fn save(context: *anyopaque, name: []const u8, key: *const Key) key_store.Outcome {
        const self: *PickyStore = @ptrCast(@alignCast(context));
        return self.inner.save(name, key);
    }

    fn erase(context: *anyopaque, name: []const u8) key_store.Outcome {
        const self: *PickyStore = @ptrCast(@alignCast(context));
        return self.inner.erase(name);
    }
};

test "two files with sign-ins are swapped only when the caller names the current one" {
    var both: TwoKeyrings = undefined;
    try both.init(.ok);
    defer both.deinit();
    const home = &both.home;
    var vault = try home.open();
    defer vault.close();
    _ = try vault.put("notion", .oauth, "newest");
    // Only the old key is readable: the person puts the old file back.
    both.swap();
    vault.forgetKey();
    try testing.expectEqual(State.earlier_found, try vault.state());
    const newest = (try vault.restore(testing.allocator, both.aside, null)).?;
    defer testing.allocator.free(newest);
    // Now the newest file's key is readable too.
    try both.shareKeys();
    try testing.expectEqual(State.ready, try vault.state());

    const stale = (try vault.currentFile()).?;
    _ = try vault.put("linear", .oauth, "renewed");
    const before = try home.read();
    defer testing.allocator.free(before);
    for ([_]?[]const u8{ null, "", FILE_NAME, &stale }) |replacing| {
        try testing.expectError(error.NewerSignInsExist, vault.restore(testing.allocator, newest, replacing));
    }
    const current = (try vault.currentFile()).?;
    vault.fault = .{ .at = .set_aside, .crash = false };
    try testing.expectError(error.WriteFailed, vault.restore(testing.allocator, newest, &current));
    vault.fault = null;
    {
        const after = try home.read();
        defer testing.allocator.free(after);
        try testing.expectEqualSlices(u8, before, after);
        try testing.expectEqual(2, try both.files());
    }

    const older = (try vault.restore(testing.allocator, newest, &current)).?;
    defer testing.allocator.free(older);
    try expectSecret(&vault, "notion", "newest");
    try expectIds(&vault, &.{"notion"});
    {
        const items = try vault.listSetAside(testing.allocator);
        defer freeSetAside(testing.allocator, items);
        try testing.expectEqual(1, items.len);
        try testing.expectEqualStrings(older, items[0].name);
        try testing.expectEqual(State.ready, items[0].state);
    }
    // And back again.
    const again = (try vault.restore(testing.allocator, older, &(try vault.currentFile()).?)).?;
    defer testing.allocator.free(again);
    try expectSecret(&vault, "linear", "renewed");

    // Killed between the two renames: neither file is lost.
    vault.fault = .{ .at = .set_aside, .crash = true };
    try testing.expectError(error.SimulatedCrash, vault.restore(testing.allocator, again, &(try vault.currentFile()).?));
    var after = try home.open();
    defer after.close();
    try testing.expectEqual(State.ready_earlier_found, try after.state());
    const items = try after.listSetAside(testing.allocator);
    defer freeSetAside(testing.allocator, items);
    try testing.expectEqual(2, items.len);
    for (items) |item| try testing.expectEqual(State.ready, item.state);
}

test "odd things in place of a set-aside file are refused and nothing moves" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var both: TwoKeyrings = undefined;
    try both.init(.ok);
    defer both.deinit();
    const home = &both.home;
    both.swap();
    try home.tmp.dir.rename(both.aside, home.tmp.dir, "elsewhere", testing.io);
    const before = try home.read();
    defer testing.allocator.free(before);
    var vault = try home.open();
    defer vault.close();
    const link = SET_ASIDE_PREFIX ++ "20260101-000000-00000001";
    const folder = SET_ASIDE_PREFIX ++ "20260101-000000-00000002";
    const pipe = SET_ASIDE_PREFIX ++ "20260101-000000-00000003";
    try home.tmp.dir.symLink(testing.io, "elsewhere", link, .{});
    try home.tmp.dir.createDir(testing.io, folder, .default_dir);
    try makePipe(home, pipe);
    for ([_][]const u8{ link, folder, pipe }) |name| {
        try testing.expectError(error.FileUnreadable, vault.restore(testing.allocator, name, null));
        try testing.expectError(error.FileUnreadable, vault.deleteSetAside(name));
        const after = try home.read();
        defer testing.allocator.free(after);
        try testing.expectEqualSlices(u8, before, after);
    }
    var cleared = try vault.removeFromSetAside(testing.allocator, "linear");
    defer cleared.deinit(testing.allocator);
    try testing.expectEqual(0, cleared.files);
    try testing.expectEqual(3, cleared.left.len);
    for (cleared.left) |item| try testing.expectEqual(State.file_unreadable, item.state);
    try testing.expectEqual(4, try both.files());
    try testing.expectEqual(1, try home.names("elsewhere"));
    try testing.expectEqual(State.key_missing, try vault.state());
}

test "a disconnected account leaves the set-aside files that open" {
    var both: TwoKeyrings = undefined;
    try both.init(.ok);
    defer both.deinit();
    const home = &both.home;
    try both.shareKeys();
    var vault = try home.open();
    defer vault.close();
    _ = try vault.put("linear", .oauth, "new");
    _ = try vault.put("notion", .oauth, "kept");
    {
        // The set-aside file gets a second account, so something stays in it.
        const older = (try vault.restore(testing.allocator, both.aside, &(try vault.currentFile()).?)).?;
        defer testing.allocator.free(older);
        _ = try vault.put("github", .api_key, "stays");
        testing.allocator.free(both.aside);
        both.aside = &.{};
        both.aside = (try vault.restore(testing.allocator, older, &(try vault.currentFile()).?)).?;
    }
    const current = try home.read();
    defer testing.allocator.free(current);
    const old = try home.readNamed(both.aside);
    defer testing.allocator.free(old);

    // A save that fails or crashes leaves the set-aside file as it was.
    for ([_]bool{ false, true }) |crash| {
        vault.fault = .{ .at = .temp_synced, .crash = crash };
        try testing.expectError(if (crash) error.SimulatedCrash else error.WriteFailed, vault.removeFromSetAside(testing.allocator, "linear"));
        const now = try home.readNamed(both.aside);
        defer testing.allocator.free(now);
        try testing.expectEqualSlices(u8, old, now);
    }
    vault.fault = null;

    for ([_]usize{ 1, 0 }) |files| {
        var cleared = try vault.removeFromSetAside(testing.allocator, "linear");
        defer cleared.deinit(testing.allocator);
        try testing.expectEqual(files, cleared.files);
        try testing.expectEqual(0, cleared.left.len);
    }
    // The current file is `remove`'s business.
    {
        const now = try home.read();
        defer testing.allocator.free(now);
        try testing.expectEqualSlices(u8, current, now);
    }
    try testing.expect(try vault.remove("linear"));
    try testing.expect(try vault.remove("notion"));
    try testing.expectEqual(State.ready_earlier_found, try vault.state());
    // What remains is still sound, and without the account.
    try testing.expectEqual(null, try vault.restore(testing.allocator, both.aside, null));
    try expectIds(&vault, &.{"github"});
    try expectSecret(&vault, "github", "stays");
}

test "removing the last account empties a set-aside file but deletes nothing" {
    var both: TwoKeyrings = undefined;
    try both.init(.ok);
    defer both.deinit();
    const home = &both.home;
    try both.shareKeys();
    var vault = try home.open();
    defer vault.close();
    _ = try vault.put("linear", .oauth, "new");
    try testing.expect(try vault.remove("linear"));
    try testing.expectEqual(State.ready_earlier_found, try vault.state());
    var cleared = try vault.removeFromSetAside(testing.allocator, "linear");
    defer cleared.deinit(testing.allocator);
    // Not offered again, though its file and key are still there.
    try testing.expectEqual(State.ready, try vault.state());
    try testing.expectEqual(2, try both.files());
    try testing.expectEqual(2, home.store.items.count());
}

test "set-aside files that may still hold an account are reported" {
    var both: TwoKeyrings = undefined;
    try both.init(.ok);
    defer both.deinit();
    const home = &both.home;
    // The old key is in the other keyring. More than eight, to see that all count.
    const old = try home.readNamed(both.aside);
    defer testing.allocator.free(old);
    for (1..10) |day| try home.setAside(day, old);
    try home.setAside(10, "not a vault");
    const newer = try testing.allocator.dupe(u8, old);
    defer testing.allocator.free(newer);
    std.mem.writeInt(u16, newer[MAGIC.len..][0..2], FORMAT_VERSION + 1, .little);
    try home.setAside(11, newer);
    var vault = try home.open();
    defer vault.close();
    {
        var cleared = try vault.removeFromSetAside(testing.allocator, "linear");
        defer cleared.deinit(testing.allocator);
        try testing.expectEqual(0, cleared.files);
        try testing.expectEqual(12, cleared.left.len);
        try testing.expectEqual(State.file_from_newer_version, cleared.left[0].state);
        try testing.expectEqual(State.file_damaged, cleared.left[1].state);
        for (cleared.left[2..]) |item| try testing.expectEqual(State.key_missing, item.state);
        try testing.expectEqualStrings(both.aside, cleared.left[11].name);
    }
    {
        // The others don't name this one, which is readable without a key.
        var cleared = try vault.removeFromSetAside(testing.allocator, "notion");
        defer cleared.deinit(testing.allocator);
        try testing.expectEqual(2, cleared.left.len);
    }
    try testing.expectError(error.InvalidConnectionId, vault.removeFromSetAside(testing.allocator, "a b"));
    try testing.expectEqual(13, try both.files());
    const now = try home.readNamed(both.aside);
    defer testing.allocator.free(now);
    try testing.expectEqualSlices(u8, old, now);
}

test "deleting a set-aside file takes its key along, and only that" {
    var both: TwoKeyrings = undefined;
    try both.init(.ok);
    defer both.deinit();
    const home = &both.home;
    try both.shareKeys();
    var vault = try home.open();
    defer vault.close();
    _ = try vault.put("notion", .oauth, "current");
    for ([_][]const u8{ "", FILE_NAME, LOCK_NAME, SET_ASIDE_PREFIX ++ "../../../etc/passwd...x", SET_ASIDE_PREFIX ++ "20260102-030405-0123abcd" }) |name| {
        try testing.expectError(error.NotSetAside, vault.deleteSetAside(name));
    }
    const old = try home.readNamed(both.aside);
    defer testing.allocator.free(old);
    const current = try home.read();
    defer testing.allocator.free(current);

    // Copies share a key, which stays until the last one is gone. The current
    // file's key stays in any case.
    try home.setAside(1, old);
    try home.setAside(2, current);
    try testing.expectEqual(Deleted.deleted, try vault.deleteSetAside(both.aside));
    try testing.expectEqual(Deleted.deleted, try vault.deleteSetAside(SET_ASIDE_PREFIX ++ "20990102-000000-00000000"));
    try testing.expectEqual(2, home.store.items.count());
    try testing.expectEqual(Deleted.deleted, try vault.deleteSetAside(SET_ASIDE_PREFIX ++ "20990101-000000-00000000"));
    try testing.expectEqual(1, home.store.items.count());
    try testing.expectError(error.NotSetAside, vault.deleteSetAside(both.aside));
    try testing.expectEqual(1, try both.files());
    var restarted = try home.open();
    defer restarted.close();
    try expectSecret(&restarted, "notion", "current");

    // The person can be rid of a file whose key can't be reached or known, and
    // is told that the key may be left.
    home.store.loading = .locked;
    home.store.erasing = .locked;
    const newer = try testing.allocator.dupe(u8, old);
    defer testing.allocator.free(newer);
    std.mem.writeInt(u16, newer[MAGIC.len..][0..2], FORMAT_VERSION + 1, .little);
    for ([_][]const u8{ old, "not a vault", newer }) |bytes| {
        try home.setAside(3, bytes);
        try testing.expectEqual(Deleted.key_not_confirmed, try vault.deleteSetAside(SET_ASIDE_PREFIX ++ "20990103-000000-00000000"));
    }
    home.store.erasing = .ok;
    // Its key is not in this keyring; it may be in another.
    try home.setAside(3, old);
    try testing.expectEqual(Deleted.key_not_confirmed, try vault.deleteSetAside(SET_ASIDE_PREFIX ++ "20990103-000000-00000000"));
    try testing.expectEqual(1, try both.files());
    try testing.expectEqual(1, home.store.items.count());
}

test "a key is left alone while a file that may need it can't be read" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var both: TwoKeyrings = undefined;
    try both.init(.ok);
    defer both.deinit();
    const home = &both.home;
    try both.shareKeys();
    try home.tmp.dir.symLink(testing.io, "elsewhere", SET_ASIDE_PREFIX ++ "20260101-000000-00000001", .{});
    var vault = try home.open();
    defer vault.close();
    try testing.expectEqual(Deleted.key_not_confirmed, try vault.deleteSetAside(both.aside));
    try testing.expectEqual(2, home.store.items.count());
}

const Racer = struct {
    fn go(home: *Home, aside: []const u8, what: usize, saved: *std.atomic.Value(u32)) void {
        var vault = home.open() catch return;
        defer vault.close();
        switch (what) {
            0 => if (vault.restore(testing.allocator, aside, null) catch null) |name| testing.allocator.free(name),
            1 => {
                const current = (vault.currentFile() catch return) orelse return;
                if (vault.restore(testing.allocator, aside, &current) catch null) |name| testing.allocator.free(name);
            },
            2 => if (vault.startFresh(testing.allocator)) |name| testing.allocator.free(name) else |_| {},
            3 => {
                var cleared = vault.removeFromSetAside(testing.allocator, "absent") catch return;
                cleared.deinit(testing.allocator);
            },
            else => if (vault.put("notion", .oauth, "new")) |_| {
                _ = saved.fetchAdd(1, .monotonic);
            } else |_| {},
        }
    }
};

test "restore, swap, start fresh and save at once lose nothing" {
    for (0..60) |round| {
        var both: TwoKeyrings = undefined;
        try both.init(.ok);
        defer both.deinit();
        const home = &both.home;
        // Half the rounds: the current file can't be opened; else it is open and empty.
        if (round % 2 == 0) both.swap() else try both.shareKeys();
        var saved: std.atomic.Value(u32) = .init(0);
        var threads: [6]std.Thread = undefined;
        var started: usize = 0;
        {
            defer for (threads[0..started]) |thread| thread.join();
            for (&threads, 0..) |*thread, index| {
                thread.* = try std.Thread.spawn(.{}, Racer.go, .{ home, both.aside, (index + round) % 5, &saved });
                started += 1;
            }
        }
        var linear: usize = 0;
        var notion: usize = 0;
        var entries = home.tmp.dir.iterate();
        while (try entries.next(testing.io)) |entry| {
            if (!std.mem.eql(u8, entry.name, FILE_NAME) and !isSetAsideName(entry.name)) continue;
            const bytes = try home.readNamed(entry.name);
            defer testing.allocator.free(bytes);
            const body = try parse(bytes);
            if (body.has("linear")) linear += 1;
            if (body.has("notion")) notion += 1;
        }
        try testing.expectEqual(1, linear);
        // Two saves can land in two files when a swap comes between them.
        const saves = saved.load(.monotonic);
        try testing.expect(if (saves == 0) notion == 0 else notion >= 1 and notion <= saves);
    }
}

/// Notes, at each question, whether the save under way is on disk already and
/// whether another writer could take its turn.
const WatchingStore = struct {
    home: *Home,
    before: []const u8 = "",
    asked: usize = 0,
    asked_before_write: bool = false,
    asked_under_lock: bool = false,

    fn keyStore(self: *WatchingStore) key_store.KeyStore {
        return .{ .context = self, .vtable = &.{ .load = load, .save = save, .erase = erase } };
    }

    fn look(self: *WatchingStore) void {
        if (self.before.len == 0) return;
        self.asked += 1;
        const now = self.home.read() catch return;
        defer testing.allocator.free(now);
        if (std.mem.eql(u8, now, self.before)) self.asked_before_write = true;
        var file = self.home.tmp.dir.openFile(testing.io, LOCK_NAME, .{ .mode = .read_write }) catch return;
        defer file.close(testing.io);
        if (!(file.tryLock(testing.io, .exclusive) catch false)) self.asked_under_lock = true;
    }

    fn load(context: *anyopaque, name: []const u8, key: *Key) key_store.Outcome {
        const self: *WatchingStore = @ptrCast(@alignCast(context));
        self.look();
        return self.home.store.keyStore().load(name, key);
    }

    fn save(context: *anyopaque, name: []const u8, key: *const Key) key_store.Outcome {
        const self: *WatchingStore = @ptrCast(@alignCast(context));
        self.look();
        return self.home.store.keyStore().save(name, key);
    }

    fn erase(context: *anyopaque, name: []const u8) key_store.Outcome {
        const self: *WatchingStore = @ptrCast(@alignCast(context));
        return self.home.store.keyStore().erase(name);
    }
};

test "a renewed sign-in is on disk before the store is asked" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    var watching: WatchingStore = .{ .home = &home };
    var vault = try Vault.open(testing.allocator, testing.io, .{ .data_dir = home.path_buffer[0..home.path_len], .keys = watching.keyStore() });
    defer vault.close();
    _ = try vault.put("linear", .oauth, "one");
    var name_buffer: NameBuffer = undefined;
    const name = keyName(&name_buffer, vault.cached.?.id);
    for ([_]Saved{ .saved, .key_put_back }) |expected| {
        const before = try home.read();
        defer testing.allocator.free(before);
        watching.before = before;
        watching.asked = 0;
        if (expected == .key_put_back) _ = home.store.keyStore().erase(name);
        try testing.expectEqual(expected, try vault.put("linear", .oauth, "renewed"));
        // Once, or: gone, saved, read back.
        try testing.expectEqual(@as(usize, if (expected == .saved) 1 else 3), watching.asked);
        try testing.expect(!watching.asked_before_write);
        try testing.expect(!watching.asked_under_lock);
    }
}

test "a key put back is told even when the save before failed" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    var vault = try home.open();
    defer vault.close();
    _ = try vault.put("linear", .oauth, "one");
    var buffer: NameBuffer = undefined;
    _ = home.store.keyStore().erase(keyName(&buffer, vault.cached.?.id));
    vault.fault = .{ .at = .temp_synced, .crash = false };
    try testing.expectError(error.WriteFailed, vault.put("linear", .oauth, "two"));
    vault.fault = null;
    try testing.expectEqual(0, home.store.items.count());
    try testing.expectEqual(Saved.key_put_back, try vault.put("linear", .oauth, "three"));
}

test "a key deleted while Verde runs is put back by the next save" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    var vault = try home.open();
    defer vault.close();
    try testing.expectEqual(Saved.saved, try vault.put("linear", .oauth, "one"));
    try testing.expectEqual(Saved.saved, try vault.put("linear", .oauth, "two"));
    const key = home.store.items.values()[0];
    var name_buffer: NameBuffer = undefined;
    const name = keyName(&name_buffer, vault.cached.?.id);
    try testing.expectEqual(key_store.Outcome.ok, home.store.keyStore().erase(name));
    try testing.expectEqual(Saved.key_put_back, try vault.put("linear", .oauth, "three"));
    try testing.expectEqual(key, home.store.items.get(name).?);
    try testing.expectEqual(Saved.saved, try vault.put("linear", .oauth, "four"));
    var restarted = try home.open();
    defer restarted.close();
    try expectSecret(&restarted, "linear", "four");
}

test "a key is never written into a store that is locked or may be" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    var vault = try home.open();
    defer vault.close();
    _ = try vault.put("linear", .oauth, "one");
    var name_buffer: NameBuffer = undefined;
    const name = keyName(&name_buffer, vault.cached.?.id);
    _ = home.store.keyStore().erase(name);
    for ([_]key_store.Outcome{ .locked, .not_visible, .no_store, .no_tool, .other_build, .locked_or_other_build, .failed }) |answer| {
        home.store.loading = answer;
        // The renewed sign-in is saved all the same, and the result says so.
        try testing.expectEqual(Saved.key_not_confirmed, try vault.put("linear", .oauth, @tagName(answer)));
        try expectSecret(&vault, "linear", @tagName(answer));
        try testing.expectEqual(0, home.store.items.count());
    }
    home.store.loading = .ok;
    home.store.saving = .locked;
    try testing.expectEqual(Saved.key_not_confirmed, try vault.put("linear", .oauth, "refused"));
    home.store.saving = .ok;

    // Another key under that name is not replaced.
    const other: Key = @splat(9);
    _ = home.store.keyStore().save(name, &other);
    try testing.expectEqual(Saved.key_not_confirmed, try vault.put("linear", .oauth, "other key"));
    try testing.expectEqual(other, home.store.items.get(name).?);
    _ = home.store.keyStore().erase(name);

    // Nor does a key go back for a file it doesn't open.
    const bytes = try home.read();
    defer testing.allocator.free(bytes);
    bytes[bytes.len - 1] ^= 1;
    try home.write(bytes);
    try testing.expectError(error.FileDamaged, vault.put("linear", .oauth, "damaged"));
    try testing.expectEqual(0, home.store.items.count());
}

test "starting fresh interrupted between its two renames loses no file" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    try home.write("not a vault");
    {
        var vault = try home.open();
        defer vault.close();
        vault.fault = .{ .at = .set_aside, .crash = true };
        try testing.expectError(error.SimulatedCrash, vault.startFresh(testing.allocator));
    }
    try testing.expectEqual(1, try home.names(SET_ASIDE_PREFIX));
    var vault = try home.open();
    defer vault.close();
    try testing.expectEqual(State.ready, try vault.state());
    _ = try vault.put("linear", .oauth, "x");
    try expectSecret(&vault, "linear", "x");
}

test "sizes are bounded and a refused save changes nothing" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    var vault = try home.open();
    defer vault.close();
    const big = try testing.allocator.alloc(u8, MAX_SECRET_BYTES + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try testing.expectError(error.SecretTooLarge, vault.put("linear", .oauth, big));
    for ([_][]const u8{ "", "a b", "a/b", "a\nb", &@as([MAX_CONNECTION_ID_BYTES + 1]u8, @splat('a')) }) |id| {
        try testing.expectError(error.InvalidConnectionId, vault.put(id, .oauth, "x"));
        try testing.expectError(error.InvalidConnectionId, vault.get(testing.allocator, id));
        try testing.expectError(error.InvalidConnectionId, vault.remove(id));
    }
    try testing.expectEqual(0, home.store.calls);

    const largest = big[0..MAX_SECRET_BYTES];
    var buffer: [16]u8 = undefined;
    var saved: usize = 0;
    while (true) : (saved += 1) {
        _ = vault.put(try std.fmt.bufPrint(&buffer, "c{d}", .{saved}), .oauth, largest) catch |err| {
            try testing.expectEqual(error.FileTooLarge, err);
            break;
        };
    }
    try testing.expectEqual(MAX_FILE_BYTES / (MAX_SECRET_BYTES + 256), saved);
    try expectSecret(&vault, "c0", largest);
    const items = try vault.list(testing.allocator);
    defer freeList(testing.allocator, items);
    try testing.expectEqual(saved, items.len);
}

test "the number of connections is bounded" {
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    var vault = try home.open();
    defer vault.close();
    var buffer: [16]u8 = undefined;
    for (0..MAX_CONNECTIONS) |index| _ = try vault.put(try std.fmt.bufPrint(&buffer, "c{d}", .{index}), .oauth, "x");
    try testing.expectError(error.TooManyConnections, vault.put("one-more", .oauth, "x"));
    _ = try vault.put("c0", .oauth, "replaced");
    try expectSecret(&vault, "c0", "replaced");
}

test "writers don't lose each other's sign-ins" {
    const Writer = struct {
        fn run(home: *Home, shared: ?*Vault, index: usize, failed: *std.atomic.Value(bool)) void {
            work(home, shared, index) catch failed.store(true, .release);
        }

        fn work(home: *Home, shared: ?*Vault, index: usize) !void {
            var own = try home.open();
            defer own.close();
            const vault = shared orelse &own;
            var buffer: [32]u8 = undefined;
            for (0..12) |round| {
                const id = try std.fmt.bufPrint(&buffer, "w{d}-{d}", .{ index, round });
                _ = try vault.put(id, .oauth, id);
                try expectSecret(vault, id, id);
                if (round % 3 == 0) try testing.expect(try vault.remove(id));
            }
        }
    };
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    var shared = try home.open();
    defer shared.close();
    var failed: std.atomic.Value(bool) = .init(false);
    // Half share one vault like threads of a daemon. The others open their own
    // and meet only at the file lock, as separate processes do. All of them
    // race to create the key.
    var threads: [6]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (&threads, 0..) |*thread, index| {
        thread.* = try std.Thread.spawn(.{}, Writer.run, .{ &home, if (index % 2 == 0) &shared else null, index, &failed });
        started += 1;
    }
    for (threads[0..started]) |thread| thread.join();
    started = 0;
    try testing.expect(!failed.load(.acquire));

    const items = try shared.list(testing.allocator);
    defer freeList(testing.allocator, items);
    try testing.expectEqual(threads.len * 8, items.len);
    for (items) |item| try expectSecret(&shared, item.id, item.id);
    try testing.expectEqual(1, home.store.items.count());
}

test "one writer at a time holds the lock, also when its file is new or replaced" {
    const Writers = struct {
        home: *Home,
        /// Makes the next writer meet a new lock file.
        removes: bool,
        ready: std.atomic.Value(u32) = .init(0),
        inside: std.atomic.Value(u32) = .init(0),
        together: std.atomic.Value(u32) = .init(0),
        failed: std.atomic.Value(u32) = .init(0),

        fn run(self: *@This(), turns: usize) void {
            self.work(turns) catch {
                _ = self.failed.fetchAdd(1, .monotonic);
            };
        }

        /// Without the wait between two tries, so that writers often open a
        /// file that is replaced before they lock it.
        fn lockAtOnce(vault: *Vault) !Vault.Guard {
            var dir = try vault.openDir();
            errdefer dir.close(testing.io);
            while (true) switch (try vault.tryLockFile(dir)) {
                .locked => |file| return .{ .dir = dir, .file = file },
                .taken, .missing => std.atomic.spinLoopHint(),
            };
        }

        fn work(self: *@This(), turns: usize) !void {
            var vault = self.home.open();
            defer if (vault) |*open| open.close() else |_| {};
            _ = self.ready.fetchAdd(1, .acq_rel);
            while (self.ready.load(.acquire) < 6) std.atomic.spinLoopHint();
            const own = if (vault) |*open| open else |err| return err;
            for (0..turns) |_| {
                var guard = if (self.removes) try lockAtOnce(own) else try own.lockFile();
                defer guard.release(testing.io);
                if (self.inside.fetchAdd(1, .acq_rel) != 0) _ = self.together.fetchAdd(1, .monotonic);
                try testing.io.sleep(.fromMicroseconds(50), .awake);
                _ = self.inside.fetchSub(1, .acq_rel);
                if (self.removes) try guard.dir.deleteFile(testing.io, LOCK_NAME);
            }
        }
    };
    // Windows keeps the name of an open file that was deleted.
    const replaced_rounds: usize = if (builtin.os.tag == .windows) 0 else 1;
    for (0..40 + replaced_rounds) |round| {
        var home: Home = undefined;
        try home.init();
        defer home.deinit();
        const removes = round >= 40;
        var writers: Writers = .{ .home = &home, .removes = removes };
        var threads: [6]std.Thread = undefined;
        for (&threads) |*thread| {
            thread.* = std.Thread.spawn(.{}, Writers.run, .{ &writers, if (removes) @as(usize, 500) else 2 }) catch @panic("no thread");
        }
        for (threads) |thread| thread.join();
        try testing.expectEqual(0, writers.failed.load(.monotonic));
        try testing.expectEqual(0, writers.together.load(.monotonic));
    }
}

test "neither secrets nor the key reach any file or log line" {
    const planted = "PLANTED-refresh-token-7f3a91";
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    test_log.len = 0;
    var vault = try home.open();
    defer vault.close();
    _ = try vault.put("linear", .oauth, planted);
    for ([_]Step{ .temp_created, .temp_half_written, .temp_synced }) |step| {
        vault.fault = .{ .at = step, .crash = true };
        try testing.expectError(error.SimulatedCrash, vault.put("linear", .oauth, planted));
        try expectAbsent(&home, planted);
    }
    vault.fault = null;
    const key = vault.cached.?.key;
    try expectAbsent(&home, &key);
    try expectAbsent(&home, &std.fmt.bytesToHex(key, .lower));

    vault.forgetKey();
    for ([_]key_store.Outcome{ .locked, .other_build, .failed, .missing, .not_visible }) |answer| {
        home.store.loading = answer;
        try testing.expect(std.meta.isError(vault.put("linear", .oauth, planted)));
    }
    home.store.loading = .ok;
    home.store.items.values()[0][0] ^= 1;
    const aside = try vault.startFresh(testing.allocator);
    defer testing.allocator.free(aside);
    _ = try vault.put("linear", .oauth, planted);
    try expectAbsent(&home, planted);
    try expectAbsent(&home, &vault.cached.?.key);

    const logged = test_log.buffer[0..test_log.len];
    try testing.expect(logged.len > 0);
    for ([_][]const u8{ planted, &key, &std.fmt.bytesToHex(key, .lower), "linear" }) |needle| {
        try testing.expect(std.mem.indexOf(u8, logged, needle) == null);
    }
}

fn expectAbsent(home: *Home, needle: []const u8) !void {
    var encoded_buffer: [256]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&encoded_buffer, needle);
    var checked: usize = 0;
    var entries = home.tmp.dir.iterate();
    while (try entries.next(testing.io)) |entry| {
        const bytes = try home.tmp.dir.readFileAlloc(testing.io, entry.name, testing.allocator, .limited(MAX_FILE_BYTES));
        defer testing.allocator.free(bytes);
        try testing.expect(std.mem.indexOf(u8, bytes, needle) == null);
        try testing.expect(std.mem.indexOf(u8, bytes, encoded) == null);
        checked += 1;
    }
    try testing.expect(checked >= 2);
}
