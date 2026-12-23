//! Saved account sign-ins of this home, as one encrypted file whose random key
//! sits in the operating system's secure store (`connection_key_store.zig`).
//!
//! Every reason a sign-in can't be read or saved is a named `State`. Nothing is
//! ever written unencrypted, kept only in memory without the caller asking for
//! that, or replaced because its key can't be read. `startFresh` is the only
//! way past an unreadable file, and it sets that file aside.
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
    memory_only,
    store_locked,
    key_from_other_build,
    store_locked_or_key_from_other_build,
    key_missing,
    file_damaged,
    file_from_newer_version,
    file_unreadable,
    no_secure_store,
    store_failed,

    /// A sentence for the person using Verde.
    pub fn message(self: State) []const u8 {
        return self.messageFor(builtin.os.tag);
    }

    fn messageFor(self: State, os: std.Target.Os.Tag) []const u8 {
        return switch (self) {
            .ready => "Your sign-ins are kept encrypted on this computer.",
            .memory_only => "Your sign-ins are kept only until Verde's background service restarts.",
            .store_locked => switch (os) {
                .macos => "This Mac's keychain is locked for Verde's background service. Open Verde on the Mac itself while signed in, then try again.",
                .windows => "Verde's background service can't reach Windows' saved passwords from here. Open Verde on the PC itself while signed in, then try again.",
                else => "This computer's keyring is locked. Unlock it, then try again.",
            },
            .key_from_other_build => "This build of Verde can't open the key saved by another build. Use that build, or start fresh and connect your accounts again.",
            .store_locked_or_key_from_other_build => "This Mac's keychain won't give Verde its key. It may be locked for Verde's background service: open Verde on the Mac itself while signed in, then try again. If that doesn't help, another build of Verde saved the key: use that build, or start fresh and connect your accounts again.",
            .key_missing => "The key for your saved sign-ins is gone. Connect your accounts again.",
            .file_damaged => "The file with your saved sign-ins is damaged. Verde left it as it is. Start fresh to set it aside and connect your accounts again.",
            .file_from_newer_version => "Your sign-ins were saved by a newer version of Verde. Update Verde to use them.",
            .file_unreadable => "Verde can't read the file with your saved sign-ins. Check that you have access to it, then try again.",
            .no_secure_store => "This computer has no secure place to keep sign-ins. Verde can keep them until its background service restarts, if you choose that.",
            .store_failed => "This computer's secure store didn't work as expected. Try again.",
        };
    }
};

/// One error per blocking `State`; `stateOf` maps back.
pub const BlockedError = error{
    StoreLocked,
    KeyFromOtherBuild,
    StoreLockedOrKeyFromOtherBuild,
    KeyMissing,
    FileDamaged,
    FileFromNewerVersion,
    FileUnreadable,
    NoSecureStore,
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
        error.FileDamaged => .file_damaged,
        error.FileFromNewerVersion => .file_from_newer_version,
        error.FileUnreadable => .file_unreadable,
        error.NoSecureStore => .no_secure_store,
        error.StoreFailed => .store_failed,
        else => null,
    };
}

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
        self.checkLocked() catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return stateOf(err) orelse .store_failed;
        };
        return .ready;
    }

    /// Saves `secret` for a connection, replacing what it had. The caller
    /// still owns `secret` and should wipe it.
    pub fn put(self: *Vault, id: []const u8, kind: Kind, secret: []const u8) Error!void {
        try validateId(id);
        if (secret.len > MAX_SECRET_BYTES) return error.SecretTooLarge;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.storage == .memory_only) return self.putInMemory(id, kind, secret);

        var guard = try self.lockFile();
        defer guard.release(self.io);
        const bytes = try self.readFile(guard.dir);
        defer if (bytes) |existing| self.allocator.free(existing);
        if (bytes) |existing| {
            const body = try parse(existing);
            const key = try self.keyFor(body.key_id);
            try verifySeal(existing, key);
            return self.rewrite(guard.dir, body, key, .{ .put = .{ .id = id, .kind = kind, .secret = secret } });
        }
        const key_id = try self.createKey();
        // Nothing refers to the new key until the file is in place.
        errdefer self.discardKey(key_id);
        try self.reach(.key_saved);
        const empty: Body = .{ .key_id = key_id, .count = 0, .entries = &.{} };
        try self.rewrite(guard.dir, empty, &self.cached.?.key, .{ .put = .{ .id = id, .kind = kind, .secret = secret } });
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
        try self.rewrite(guard.dir, body, key, .{ .remove = id });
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
    /// button at once can't set aside what the first one just saved, and while
    /// the secure store is locked or absent, because waiting may fix that.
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
        } else |err| switch (err) {
            error.KeyFromOtherBuild,
            error.StoreLockedOrKeyFromOtherBuild,
            error.KeyMissing,
            error.FileDamaged,
            error.FileFromNewerVersion,
            => {},
            else => return err,
        }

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

    fn checkLocked(self: *Vault) Error!void {
        if (try self.readFileUnlocked()) |bytes| {
            defer self.allocator.free(bytes);
            return self.checkBytes(bytes);
        }
        // Nothing saved yet. Looking for a key that can't exist shows whether
        // the store answers.
        var probe: Key = undefined;
        defer std.crypto.secureZero(u8, &probe);
        var id: KeyId = undefined;
        self.io.randomSecure(&id) catch return error.StoreFailed;
        loadKey(self.keys, id, &probe) catch |err| if (err != error.KeyMissing) return err;
    }

    fn checkBytes(self: *Vault, bytes: []const u8) Error!void {
        const body = try parse(bytes);
        try verifySeal(bytes, try self.keyFor(body.key_id));
    }

    fn keyFor(self: *Vault, id: KeyId) BlockedError!*const Key {
        if (self.cached) |*cached| if (std.mem.eql(u8, &cached.id, &id)) return &cached.key;
        var key: Key = undefined;
        defer std.crypto.secureZero(u8, &key);
        loadKey(self.keys, id, &key) catch |err| {
            note(.warn, "connections key is not available: {s}", .{@errorName(err)});
            return err;
        };
        return self.remember(id, &key);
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
            blockedBy(outcome) catch |err| if (err != error.KeyMissing) return err;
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

    fn rewrite(self: *Vault, dir: std.Io.Dir, body: Body, key: *const Key, change: Change) Error!void {
        const bytes = try self.encode(body, key, change);
        defer self.allocator.free(bytes);
        try self.writeTemp(dir, bytes);
        dir.rename(TEMP_NAME, dir, FILE_NAME, self.io) catch {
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
    /// turns. The lock file stays: deleting it would let two writers in.
    fn lockFile(self: *Vault) Error!Guard {
        const io = self.io;
        var dir = self.openDir() catch return error.WriteFailed;
        errdefer dir.close(io);
        var file = dir.createFile(io, LOCK_NAME, .{
            .read = true,
            .truncate = false,
            .permissions = PRIVATE_PERMISSIONS,
            .resolve_beneath = true,
        }) catch return error.WriteFailed;
        errdefer file.close(io);
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + LOCK_WAIT_MS;
        while (!(file.tryLock(io, .exclusive) catch return error.WriteFailed)) {
            if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.Busy;
            io.sleep(.fromMilliseconds(LOCK_POLL_MS), .awake) catch return error.Busy;
        }
        return .{ .dir = dir, .file = file };
    }

    fn openDir(self: *Vault) !std.Io.Dir {
        return std.Io.Dir.cwd().openDir(self.io, self.data_dir, .{ .iterate = builtin.os.tag != .windows });
    }

    /// Replacement is atomic, so readers need no lock.
    fn readFileUnlocked(self: *Vault) Error!?[]u8 {
        var dir = self.openDir() catch |err| return if (err == error.FileNotFound) null else error.FileUnreadable;
        defer dir.close(self.io);
        return self.readFile(dir);
    }

    fn readFile(self: *Vault, dir: std.Io.Dir) Error!?[]u8 {
        const io = self.io;
        var file = dir.openFile(io, FILE_NAME, .{ .follow_symlinks = false }) catch |err|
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
    if (bytes.len < HEADER_BYTES or !std.mem.eql(u8, bytes[0..MAGIC.len], MAGIC)) return null;
    return keyName(buffer, bytes[HEADER_BYTES - KEY_ID_BYTES ..][0..KEY_ID_BYTES].*);
}

fn loadKey(keys: key_store.KeyStore, id: KeyId, key: *Key) BlockedError!void {
    var buffer: NameBuffer = undefined;
    return blockedBy(keys.load(keyName(&buffer, id), key));
}

fn blockedBy(outcome: key_store.Outcome) BlockedError!void {
    return switch (outcome) {
        .ok => {},
        .missing => error.KeyMissing,
        .locked => error.StoreLocked,
        .other_build => error.KeyFromOtherBuild,
        .locked_or_other_build => error.StoreLockedOrKeyFromOtherBuild,
        .no_store => error.NoSecureStore,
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

        try vault.put("linear", .oauth, "first");
        try vault.put("notion", .api_key, "");
        try vault.put("linear", .oauth, "second");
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
        try vault.put("linear", .oauth, "kept");
    }
    const original = try home.read();
    defer testing.allocator.free(original);

    const Case = struct { answer: key_store.Outcome, state: State, err: Error };
    for ([_]Case{
        .{ .answer = .locked, .state = .store_locked, .err = error.StoreLocked },
        .{ .answer = .other_build, .state = .key_from_other_build, .err = error.KeyFromOtherBuild },
        .{ .answer = .locked_or_other_build, .state = .store_locked_or_key_from_other_build, .err = error.StoreLockedOrKeyFromOtherBuild },
        .{ .answer = .missing, .state = .key_missing, .err = error.KeyMissing },
        .{ .answer = .no_store, .state = .no_secure_store, .err = error.NoSecureStore },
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
    try vault.put("linear", .oauth, "secret");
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
    try vault.put("linear", .oauth, "one");
    try vault.put("linear", .api_key, "two");
    try vault.put("notion", .oauth, "three");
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
        try vault.put("linear", .oauth, "alpha");
        try vault.put("notion", .oauth, "bravo");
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
    try vault.put("aaaa", .oauth, "alpha");
    try vault.put("bbbb", .oauth, "bravo");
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
    try other_vault.put("bbbb", .oauth, "other");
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
        try vault.put("linear", .oauth, "same");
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

test "a save that fails or crashes at any step keeps the previous value" {
    for ([_]Step{ .temp_created, .temp_half_written, .temp_synced }) |step| {
        for ([_]bool{ false, true }) |crash| {
            var home: Home = undefined;
            try home.init();
            defer home.deinit();
            {
                var vault = try home.open();
                defer vault.close();
                try vault.put("linear", .oauth, "before");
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
            try vault.put("linear", .oauth, "after");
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
            try vault.put("linear", .oauth, "y");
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
        try vault.put("linear", .oauth, "old");
        try testing.expectError(error.StartFreshNotNeeded, vault.startFresh(testing.allocator));
    }
    const original = try home.read();
    defer testing.allocator.free(original);

    // Waiting can fix these, so they don't cost anyone their sign-ins.
    for ([_]key_store.Outcome{ .locked, .no_store, .failed }) |answer| {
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
    try vault.put("linear", .oauth, "new");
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
    try vault.put("linear", .oauth, "x");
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
        vault.put(try std.fmt.bufPrint(&buffer, "c{d}", .{saved}), .oauth, largest) catch |err| {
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
    for (0..MAX_CONNECTIONS) |index| try vault.put(try std.fmt.bufPrint(&buffer, "c{d}", .{index}), .oauth, "x");
    try testing.expectError(error.TooManyConnections, vault.put("one-more", .oauth, "x"));
    try vault.put("c0", .oauth, "replaced");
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
                try vault.put(id, .oauth, id);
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

test "neither secrets nor the key reach any file or log line" {
    const planted = "PLANTED-refresh-token-7f3a91";
    var home: Home = undefined;
    try home.init();
    defer home.deinit();
    test_log.len = 0;
    var vault = try home.open();
    defer vault.close();
    try vault.put("linear", .oauth, planted);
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
    for ([_]key_store.Outcome{ .locked, .other_build, .failed, .missing }) |answer| {
        home.store.loading = answer;
        try testing.expect(std.meta.isError(vault.put("linear", .oauth, planted)));
    }
    home.store.loading = .ok;
    home.store.items.values()[0][0] ^= 1;
    const aside = try vault.startFresh(testing.allocator);
    defer testing.allocator.free(aside);
    try vault.put("linear", .oauth, planted);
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
