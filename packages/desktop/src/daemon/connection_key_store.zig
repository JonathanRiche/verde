//! Where the key for a home's saved account sign-ins lives: the login
//! keychain on macOS, Credential Manager on Windows, Secret Service on Linux.
//!
//! Only `verde-daemon` may use this. macOS ties an item to the program that
//! made it, so a second reader would be refused. Nothing here runs until a
//! caller asks for a key, and every refusal is a named `Outcome`; there is no
//! fallback. `connection_vault.zig` holds the logic on top of the seam.

const std = @import("std");
const builtin = @import("builtin");
const fair_mutex = @import("../platform/fair_mutex.zig");
const process = @import("../platform/process.zig");
const process_env = @import("../platform/env.zig");

const log = std.log.scoped(.connection_key_store);

pub const KEY_BYTES: usize = 32;
pub const Key = [KEY_BYTES]u8;
pub const MAX_NAME_BYTES: usize = 128;
/// Service name of the real items. Checks and experiments use another one.
pub const SERVICE: []const u8 = "dev.verdeai.connections";

const LABEL: []const u8 = "Verde connected accounts key";

pub const Outcome = enum {
    ok,
    /// The store is open and holds nothing under that name. It may still be
    /// another store than the one the key went into.
    missing,
    /// Nothing under that name shows, but whether the store is locked could not
    /// be found out.
    not_visible,
    /// Locked, or out of reach from this login session.
    locked,
    /// The item is there and the store is open, but it belongs to another
    /// program or another build of this one.
    other_build,
    /// macOS refused in a way that fits either of the two above.
    locked_or_other_build,
    /// No secure store answers: this computer has none, or this process can't
    /// reach the desktop session it belongs to.
    no_store,
    /// Linux without the program that talks to the store.
    no_tool,
    /// Anything else, including a value that isn't a key.
    failed,
};

/// The seam between storage logic and the operating system.
pub const KeyStore = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        load: *const fn (*anyopaque, name: []const u8, key: *Key) Outcome,
        save: *const fn (*anyopaque, name: []const u8, key: *const Key) Outcome,
        erase: *const fn (*anyopaque, name: []const u8) Outcome,
    };

    /// Fills `key` only on `.ok`.
    pub fn load(self: KeyStore, name: []const u8, key: *Key) Outcome {
        return self.vtable.load(self.context, name, key);
    }

    /// Adds a new item. Names are never reused, so nothing is replaced.
    pub fn save(self: KeyStore, name: []const u8, key: *const Key) Outcome {
        return self.vtable.save(self.context, name, key);
    }

    pub fn erase(self: KeyStore, name: []const u8) Outcome {
        return self.vtable.erase(self.context, name);
    }
};

/// The operating system's own store. Creating one touches nothing.
pub const SystemStore = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    service: []const u8 = SERVICE,
    /// Linux only. Tests point these at stand-ins.
    secret_tool: []const u8 = SECRET_TOOL,
    busctl: []const u8 = BUSCTL,
    timeout_ms: i64 = 10_000,

    const SECRET_TOOL = "secret-tool";
    const BUSCTL = "busctl";

    pub fn keyStore(self: *SystemStore) KeyStore {
        return .{ .context = self, .vtable = &.{ .load = loadKey, .save = saveKey, .erase = eraseKey } };
    }

    fn loadKey(context: *anyopaque, name: []const u8, key: *Key) Outcome {
        const self: *SystemStore = @ptrCast(@alignCast(context));
        if (!self.mayRun(name)) return .failed;
        const outcome = platform.load(self, name, key);
        if (outcome != .ok) std.crypto.secureZero(u8, key);
        return outcome;
    }

    fn saveKey(context: *anyopaque, name: []const u8, key: *const Key) Outcome {
        const self: *SystemStore = @ptrCast(@alignCast(context));
        return if (self.mayRun(name)) platform.save(self, name, key) else .failed;
    }

    fn eraseKey(context: *anyopaque, name: []const u8) Outcome {
        const self: *SystemStore = @ptrCast(@alignCast(context));
        return if (self.mayRun(name)) platform.erase(self, name) else .failed;
    }

    /// A test binary must never reach a person's real store.
    fn mayRun(self: *const SystemStore, name: []const u8) bool {
        if (name.len == 0 or name.len > MAX_NAME_BYTES) return false;
        for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
        return !builtin.is_test or (builtin.os.tag == .linux and !std.mem.eql(u8, self.secret_tool, SECRET_TOOL));
    }
};

const platform = switch (builtin.os.tag) {
    .macos => macos,
    .windows => credential_manager,
    .linux => secret_service,
    else => struct {
        fn load(_: *SystemStore, _: []const u8, _: *Key) Outcome {
            return .no_store;
        }
        fn save(_: *SystemStore, _: []const u8, _: *const Key) Outcome {
            return .no_store;
        }
        fn erase(_: *SystemStore, _: []const u8) Outcome {
            return .no_store;
        }
    },
};

/// Login keychain through SecItem.
///
/// Every call runs with keychain dialogs switched off, because a background
/// program must not wait on one. That switch belongs to the whole process, so
/// it is flipped under a lock, only around the calls, and put back. Nothing
/// else in the daemon uses Security.framework; code that starts to must take
/// `interaction_lock` too.
const macos = struct {
    const Ref = *const anyopaque;
    const Status = i32;

    const errSecSuccess: Status = 0;
    const errSecUserCanceled: Status = -128;
    const errSecNotAvailable: Status = -25291;
    const errSecAuthFailed: Status = -25293;
    const errSecItemNotFound: Status = -25300;
    const errSecNoDefaultKeychain: Status = -25307;
    const errSecInteractionNotAllowed: Status = -25308;
    const errSecInteractionRequired: Status = -25315;

    const UNLOCKED: u32 = 1;
    const UTF8: u32 = 0x08000100;
    const CALLER_SESSION: u32 = std.math.maxInt(u32);
    const SESSION_HAS_GRAPHIC_ACCESS: u32 = 0x0010;

    const KeyCallBacks = extern struct { version: isize, functions: [5]?*const anyopaque };
    const ValueCallBacks = extern struct { version: isize, functions: [4]?*const anyopaque };

    extern "c" const kCFAllocatorNull: Ref;
    extern "c" const kCFBooleanTrue: Ref;
    extern "c" const kCFTypeDictionaryKeyCallBacks: KeyCallBacks;
    extern "c" const kCFTypeDictionaryValueCallBacks: ValueCallBacks;
    extern "c" fn CFRelease(value: Ref) void;
    extern "c" fn CFDictionaryCreateMutable(allocator: ?Ref, capacity: isize, keys: *const KeyCallBacks, values: *const ValueCallBacks) ?Ref;
    extern "c" fn CFDictionarySetValue(dictionary: Ref, key: Ref, value: Ref) void;
    extern "c" fn CFStringCreateWithBytes(allocator: ?Ref, bytes: [*]const u8, len: isize, encoding: u32, external: u8) ?Ref;
    extern "c" fn CFDataCreateWithBytesNoCopy(allocator: ?Ref, bytes: [*]const u8, len: isize, deallocator: Ref) ?Ref;
    extern "c" fn CFDataGetLength(data: Ref) isize;
    extern "c" fn CFDataGetBytePtr(data: Ref) ?[*]const u8;

    extern "c" const kSecClass: Ref;
    extern "c" const kSecClassGenericPassword: Ref;
    extern "c" const kSecAttrService: Ref;
    extern "c" const kSecAttrAccount: Ref;
    extern "c" const kSecAttrLabel: Ref;
    extern "c" const kSecValueData: Ref;
    extern "c" const kSecReturnData: Ref;
    extern "c" const kSecReturnRef: Ref;
    extern "c" const kSecUseKeychain: Ref;
    extern "c" fn SecItemAdd(attributes: Ref, result: ?*?Ref) Status;
    extern "c" fn SecItemCopyMatching(query: Ref, result: ?*?Ref) Status;
    extern "c" fn SecItemDelete(query: Ref) Status;
    extern "c" fn SecKeychainGetUserInteractionAllowed(allowed: *u8) Status;
    extern "c" fn SecKeychainSetUserInteractionAllowed(allowed: u8) Status;
    extern "c" fn SecKeychainCopyDefault(keychain: *?Ref) Status;
    extern "c" fn SecKeychainGetStatus(keychain: Ref, status: *u32) Status;
    extern "c" fn SecKeychainItemCopyKeychain(item: Ref, keychain: *?Ref) Status;
    extern "c" fn SessionGetInfo(session: u32, id: *u32, attributes: *u32) Status;

    var interaction_lock: fair_mutex.Mutex = .{};

    const Quiet = struct {
        previous: u8,

        fn begin() ?Quiet {
            interaction_lock.lock();
            var previous: u8 = 1;
            if (SecKeychainGetUserInteractionAllowed(&previous) != errSecSuccess or
                SecKeychainSetUserInteractionAllowed(0) != errSecSuccess)
            {
                interaction_lock.unlock();
                return null;
            }
            return .{ .previous = previous };
        }

        fn end(self: Quiet) void {
            const status = SecKeychainSetUserInteractionAllowed(self.previous);
            if (status != errSecSuccess) log.err("could not restore the keychain dialog setting: {d}", .{status});
            interaction_lock.unlock();
        }
    };

    fn load(self: *SystemStore, name: []const u8, key: *Key) Outcome {
        const quiet = Quiet.begin() orelse return .failed;
        defer quiet.end();
        const first = read(self, name, key);
        return switch (first) {
            errSecSuccess => .ok,
            errSecItemNotFound => afterNotFound(),
            errSecAuthFailed, errSecInteractionNotAllowed, errSecInteractionRequired, errSecUserCanceled => refused(self, name, key, first),
            else => other("read", first),
        };
    }

    fn save(self: *SystemStore, name: []const u8, key: *const Key) Outcome {
        const quiet = Quiet.begin() orelse return .failed;
        defer quiet.end();
        var keychain: ?Ref = null;
        const opened = SecKeychainCopyDefault(&keychain);
        if (opened != errSecSuccess) return other("open", opened);
        const default = keychain orelse return .failed;
        defer CFRelease(default);
        const attributes = query(self, name) orelse return .failed;
        defer CFRelease(attributes);
        const value = CFDataCreateWithBytesNoCopy(null, key, key.len, kCFAllocatorNull) orelse return .failed;
        defer CFRelease(value);
        const label = string(LABEL) orelse return .failed;
        defer CFRelease(label);
        CFDictionarySetValue(attributes, kSecValueData, value);
        CFDictionarySetValue(attributes, kSecAttrLabel, label);
        CFDictionarySetValue(attributes, kSecUseKeychain, default);
        const status = SecItemAdd(attributes, null);
        if (status == errSecSuccess) return .ok;
        const outcome = other("save", status);
        // A new item can't belong to another build, so a refusal while the
        // keychain says it is open is unexplained rather than "locked".
        return if (outcome == .failed and (lockState(default) == .locked or !hasScreen())) .locked else outcome;
    }

    fn erase(self: *SystemStore, name: []const u8) Outcome {
        const quiet = Quiet.begin() orelse return .failed;
        defer quiet.end();
        const attributes = query(self, name) orelse return .failed;
        defer CFRelease(attributes);
        return switch (SecItemDelete(attributes)) {
            errSecSuccess => .ok,
            errSecItemNotFound => .missing,
            else => |status| other("delete", status),
        };
    }

    fn read(self: *SystemStore, name: []const u8, key: *Key) Status {
        const attributes = query(self, name) orelse return errSecNotAvailable;
        defer CFRelease(attributes);
        CFDictionarySetValue(attributes, kSecReturnData, kCFBooleanTrue);
        var result: ?Ref = null;
        const status = SecItemCopyMatching(attributes, &result);
        const data = result orelse return if (status == errSecSuccess) errSecNotAvailable else status;
        defer CFRelease(data);
        if (status != errSecSuccess) return status;
        const len: usize = @intCast(CFDataGetLength(data));
        const bytes = (CFDataGetBytePtr(data) orelse return errSecNotAvailable)[0..len];
        // The keychain made this copy for us alone.
        defer std.crypto.secureZero(u8, @constCast(bytes));
        if (len != key.len) return errSecNotAvailable;
        @memcpy(key, bytes);
        return errSecSuccess;
    }

    /// -25293 means "locked", "no desktop session" and "made by another
    /// program" alike. Only the lock status of the keychain that holds the
    /// item separates them, and it is believed only from a session with a
    /// screen: what it says over SSH was never tested.
    fn refused(self: *SystemStore, name: []const u8, key: *Key, first: Status) Outcome {
        log.warn("keychain refused to read the connections key: {d}", .{first});
        const lookup = query(self, name) orelse return .failed;
        defer CFRelease(lookup);
        CFDictionarySetValue(lookup, kSecReturnRef, kCFBooleanTrue);
        var item: ?Ref = null;
        if (SecItemCopyMatching(lookup, &item) != errSecSuccess) return .locked_or_other_build;
        const found = item orelse return .locked_or_other_build;
        defer CFRelease(found);
        var keychain: ?Ref = null;
        if (SecKeychainItemCopyKeychain(found, &keychain) != errSecSuccess) return .locked_or_other_build;
        const holder = keychain orelse return .locked_or_other_build;
        defer CFRelease(holder);
        switch (lockState(holder)) {
            .locked => return .locked,
            .unknown => return .locked_or_other_build,
            .unlocked => {},
        }
        // It may have been unlocked since the first try.
        const second = read(self, name, key);
        if (second == errSecSuccess) return .ok;
        if (lockState(holder) != .unlocked or !hasScreen()) return .locked_or_other_build;
        return switch (second) {
            errSecAuthFailed, errSecInteractionNotAllowed => .other_build,
            else => .locked_or_other_build,
        };
    }

    /// "Not found" is believed only from an open keychain and a session with a
    /// screen, as in `refused`.
    fn afterNotFound() Outcome {
        var keychain: ?Ref = null;
        const status = SecKeychainCopyDefault(&keychain);
        if (status != errSecSuccess) return other("open", status);
        const default = keychain orelse return .failed;
        defer CFRelease(default);
        return if (lockState(default) == .unlocked and hasScreen()) .missing else .locked;
    }

    fn lockState(keychain: Ref) enum { locked, unlocked, unknown } {
        var bits: u32 = 0;
        const status = SecKeychainGetStatus(keychain, &bits);
        if (status != errSecSuccess) {
            log.warn("keychain lock status is unavailable: {d}", .{status});
            return .unknown;
        }
        return if (bits & UNLOCKED != 0) .unlocked else .locked;
    }

    fn hasScreen() bool {
        var id: u32 = 0;
        var attributes: u32 = 0;
        return SessionGetInfo(CALLER_SESSION, &id, &attributes) == errSecSuccess and
            attributes & SESSION_HAS_GRAPHIC_ACCESS != 0;
    }

    fn other(action: []const u8, status: Status) Outcome {
        log.warn("keychain could not {s} the connections key: {d}", .{ action, status });
        return if (status == errSecNoDefaultKeychain) .no_store else .failed;
    }

    fn query(self: *SystemStore, name: []const u8) ?Ref {
        const service = string(self.service) orelse return null;
        defer CFRelease(service);
        const account = string(name) orelse return null;
        defer CFRelease(account);
        const attributes = CFDictionaryCreateMutable(null, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks) orelse return null;
        CFDictionarySetValue(attributes, kSecClass, kSecClassGenericPassword);
        CFDictionarySetValue(attributes, kSecAttrService, service);
        CFDictionarySetValue(attributes, kSecAttrAccount, account);
        return attributes;
    }

    fn string(bytes: []const u8) ?Ref {
        return CFStringCreateWithBytes(null, bytes.ptr, @intCast(bytes.len), UTF8, 0);
    }
};

/// Credential Manager, kept on this machine (never roamed).
const credential_manager = struct {
    const windows = std.os.windows;

    const CRED_TYPE_GENERIC: u32 = 1;
    const CRED_PERSIST_LOCAL_MACHINE: u32 = 2;
    const ERROR_NOT_FOUND: u32 = 1168;
    const ERROR_NO_SUCH_LOGON_SESSION: u32 = 1312;

    const Credential = extern struct {
        flags: u32 = 0,
        type: u32 = CRED_TYPE_GENERIC,
        target_name: [*:0]const u16,
        comment: ?[*:0]const u16 = null,
        last_written: extern struct { low: u32 = 0, high: u32 = 0 } = .{},
        blob_size: u32,
        blob: ?[*]u8,
        persist: u32 = CRED_PERSIST_LOCAL_MACHINE,
        attribute_count: u32 = 0,
        attributes: ?*anyopaque = null,
        target_alias: ?[*:0]const u16 = null,
        user_name: ?[*:0]const u16,
    };

    extern "advapi32" fn CredWriteW(credential: *const Credential, flags: u32) callconv(.winapi) i32;
    extern "advapi32" fn CredReadW(target: [*:0]const u16, type: u32, flags: u32, credential: *?*Credential) callconv(.winapi) i32;
    extern "advapi32" fn CredDeleteW(target: [*:0]const u16, type: u32, flags: u32) callconv(.winapi) i32;
    extern "advapi32" fn CredFree(buffer: *anyopaque) callconv(.winapi) void;

    const Target = [256:0]u16;

    fn load(self: *SystemStore, name: []const u8, key: *Key) Outcome {
        var buffer: Target = undefined;
        const target = targetName(self, name, &buffer) orelse return .failed;
        var result: ?*Credential = null;
        if (CredReadW(target, CRED_TYPE_GENERIC, 0, &result) == 0) return lastError("read");
        const credential = result orelse return .failed;
        defer CredFree(credential);
        const bytes = (credential.blob orelse return .failed)[0..credential.blob_size];
        defer std.crypto.secureZero(u8, bytes);
        if (bytes.len != key.len) return .failed;
        @memcpy(key, bytes);
        return .ok;
    }

    fn save(self: *SystemStore, name: []const u8, key: *const Key) Outcome {
        var buffer: Target = undefined;
        const target = targetName(self, name, &buffer) orelse return .failed;
        const credential: Credential = .{
            .target_name = target,
            .blob_size = key.len,
            .blob = @constCast(key),
            .user_name = std.unicode.utf8ToUtf16LeStringLiteral("Verde"),
        };
        return if (CredWriteW(&credential, 0) == 0) lastError("save") else .ok;
    }

    fn erase(self: *SystemStore, name: []const u8) Outcome {
        var buffer: Target = undefined;
        const target = targetName(self, name, &buffer) orelse return .failed;
        return if (CredDeleteW(target, CRED_TYPE_GENERIC, 0) == 0) lastError("delete") else .ok;
    }

    fn targetName(self: *SystemStore, name: []const u8, buffer: *Target) ?[:0]const u16 {
        if (self.service.len + 1 + name.len > buffer.len) return null;
        // Both parts are ASCII.
        var len: usize = 0;
        for ([_][]const u8{ self.service, "/", name }) |part| {
            for (part) |byte| {
                buffer[len] = byte;
                len += 1;
            }
        }
        buffer[len] = 0;
        return buffer[0..len :0];
    }

    fn lastError(action: []const u8) Outcome {
        const code: u32 = @intCast(@backingInt(windows.GetLastError()));
        if (code == ERROR_NOT_FOUND) return .missing;
        log.warn("Credential Manager could not {s} the connections key: {d}", .{ action, code });
        // This logon has no credential set: typical for an SSH or service logon.
        return if (code == ERROR_NO_SUCH_LOGON_SESSION) .locked else .failed;
    }
};

/// Secret Service through `secret-tool`, as `runtime/credential_store.zig`
/// does it: the value travels on stdin and never in an argument.
///
/// Reading uses `search`, which unlike `lookup` never opens an unlock window
/// and shows a locked item as locked. Saving into a locked keyring may open
/// the desktop's unlock window, for `timeout_ms` at most.
const secret_service = struct {
    const Hex = [KEY_BYTES * 2]u8;
    const SECRET_LINE = "secret = ";

    fn load(self: *SystemStore, name: []const u8, key: *Key) Outcome {
        var out: [2048]u8 = undefined;
        defer std.crypto.secureZero(u8, &out);
        var err: [2048]u8 = undefined;
        const run = runTool(self, &.{ self.secret_tool, "search", "service", self.service, "name", name }, null, &out, &err);
        if (run.outcome != .ok) return run.outcome;
        if (run.exit_code != 0) return classifyError(run.stderr);
        if (std.mem.trim(u8, run.stdout, &std.ascii.whitespace).len == 0) {
            // Some keyrings hide the items of a locked collection.
            return switch (collectionLock(self)) {
                .locked => .locked,
                .unlocked => .missing,
                .unknown => .not_visible,
            };
        }
        var lines = std.mem.splitScalar(u8, run.stdout, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, SECRET_LINE)) continue;
            const text = line[SECRET_LINE.len..];
            if (text.len != KEY_BYTES * 2) return .failed;
            _ = std.fmt.hexToBytes(key, text) catch return .failed;
            return .ok;
        }
        return if (std.mem.indexOf(u8, run.stderr, "locked") != null) .locked else .failed;
    }

    fn save(self: *SystemStore, name: []const u8, key: *const Key) Outcome {
        var hex: Hex = std.fmt.bytesToHex(key, .lower);
        defer std.crypto.secureZero(u8, &hex);
        var out: [256]u8 = undefined;
        var err: [2048]u8 = undefined;
        const run = runTool(self, &.{ self.secret_tool, "store", "--label=" ++ LABEL, "service", self.service, "name", name }, &hex, &out, &err);
        if (run.outcome != .ok) return run.outcome;
        return if (run.exit_code == 0) .ok else classifyError(run.stderr);
    }

    fn erase(self: *SystemStore, name: []const u8) Outcome {
        var out: [256]u8 = undefined;
        var err: [2048]u8 = undefined;
        const run = runTool(self, &.{ self.secret_tool, "clear", "service", self.service, "name", name }, null, &out, &err);
        if (run.outcome != .ok) return run.outcome;
        if (run.exit_code == 0) return .ok;
        if (run.stderr.len != 0) return classifyError(run.stderr);
        // Said for a locked item as well as for none.
        var key: Key = undefined;
        defer std.crypto.secureZero(u8, &key);
        const found = load(self, name, &key);
        return if (found == .ok) .failed else found;
    }

    fn collectionLock(self: *SystemStore) enum { locked, unlocked, unknown } {
        if (builtin.is_test and std.mem.eql(u8, self.busctl, SystemStore.BUSCTL)) return .unknown;
        var out: [64]u8 = undefined;
        var err: [512]u8 = undefined;
        const run = runTool(self, &.{ self.busctl, "--user", "get-property", "org.freedesktop.secrets", "/org/freedesktop/secrets/aliases/default", "org.freedesktop.Secret.Collection", "Locked" }, null, &out, &err);
        if (run.outcome != .ok or run.exit_code != 0) return .unknown;
        const answer = std.mem.trim(u8, run.stdout, &std.ascii.whitespace);
        if (std.mem.eql(u8, answer, "b true")) return .locked;
        return if (std.mem.eql(u8, answer, "b false")) .unlocked else .unknown;
    }

    /// `secret-tool` has one exit code for everything; the text comes from
    /// GLib, in English because `runTool` fixes the locale.
    fn classifyError(stderr: []const u8) Outcome {
        const text = std.mem.trim(u8, stderr, &std.ascii.whitespace);
        const outcome: Outcome = for ([_][]const u8{
            "not provided by any .service",
            "ServiceUnknown",
            "Cannot autolaunch D-Bus",
            "Could not connect",
        }) |sign| {
            if (std.mem.indexOf(u8, text, sign) != null) break .no_store;
        } else if (std.mem.indexOf(u8, text, "locked") != null) .locked else .failed;
        // The tool never prints a value here, but its text isn't ours to log.
        log.warn("Secret Service request failed: {s}", .{@tagName(outcome)});
        return outcome;
    }

    const Run = struct {
        /// `.ok` when the tool ran to its end, whatever its exit code.
        outcome: Outcome,
        exit_code: u8 = 0,
        stdout: []const u8 = "",
        stderr: []const u8 = "",
    };

    fn runTool(self: *SystemStore, argv: []const []const u8, input: ?[]const u8, stdout: []u8, stderr: []u8) Run {
        const io = self.io;
        var environment = process_env.buildAugmentedEnvMap(self.allocator) catch return .{ .outcome = .failed };
        defer environment.deinit();
        environment.put("LC_ALL", "C") catch return .{ .outcome = .failed };
        environment.put("LANGUAGE", "C") catch return .{ .outcome = .failed };
        var child = process.spawn(self.allocator, io, .{
            .argv = argv,
            .environ_map = &environment,
            .stdin = if (input == null) .ignore else .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |err| return .{ .outcome = if (err == error.FileNotFound) .no_tool else .failed };
        defer if (child.child.id != null) child.kill(io);
        const deadline = nowMs(io) + self.timeout_ms;

        if (input) |bytes| {
            const stdin = child.child.stdin.?;
            // Far below a pipe's buffer, so this can't block on a stuck tool.
            stdin.writeStreamingAll(io, bytes) catch return .{ .outcome = .failed };
            stdin.close(io);
            child.child.stdin = null;
        }

        var streams = [_]Stream{
            .{ .fd = child.child.stdout.?.handle, .buffer = stdout },
            .{ .fd = child.child.stderr.?.handle, .buffer = stderr },
        };
        while (streams[0].open or streams[1].open) {
            var fds: [2]std.posix.pollfd = undefined;
            for (&fds, streams) |*fd, stream| fd.* = .{ .fd = if (stream.open) stream.fd else -1, .events = std.posix.POLL.IN, .revents = 0 };
            const left = deadline - nowMs(io);
            if (left <= 0) return timedOut();
            const ready = std.posix.poll(&fds, @intCast(left)) catch return .{ .outcome = .failed };
            if (ready == 0) return timedOut();
            for (&streams, fds) |*stream, fd| {
                if (stream.open and fd.revents != 0 and !stream.readSome()) return .{ .outcome = .failed };
            }
        }
        while (true) {
            if (child.poll(io) catch return .{ .outcome = .failed }) |term| {
                if (term != .exited) return .{ .outcome = .failed };
                return .{
                    .outcome = .ok,
                    .exit_code = term.exited,
                    .stdout = stdout[0..streams[0].len],
                    .stderr = stderr[0..streams[1].len],
                };
            }
            if (nowMs(io) >= deadline) return timedOut();
            io.sleep(.fromMilliseconds(2), .awake) catch return .{ .outcome = .failed };
        }
    }

    const Stream = struct {
        fd: std.posix.fd_t,
        buffer: []u8,
        len: usize = 0,
        open: bool = true,

        /// False when the read failed or the answer is longer than any real one.
        fn readSome(self: *Stream) bool {
            if (self.len == self.buffer.len) return false;
            const count = std.posix.read(self.fd, self.buffer[self.len..]) catch return false;
            if (count == 0) self.open = false;
            self.len += count;
            return true;
        }
    };

    /// The usual reason for no answer is an unlock window nobody answered.
    fn timedOut() Run {
        log.warn("Secret Service did not answer in time", .{});
        return .{ .outcome = .locked };
    }

    fn nowMs(io: std.Io) i64 {
        return std.Io.Clock.awake.now(io).toMilliseconds();
    }
};

const testing = std.testing;

/// Stands in for `secret-tool`: notes its arguments and input, then runs `body`.
const FakeTool = struct {
    tmp: std.testing.TmpDir,
    path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    dir_len: usize = 0,
    path: []u8 = &.{},

    fn init(self: *FakeTool, body: []const u8) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}) };
        errdefer self.tmp.cleanup();
        self.dir_len = try self.tmp.dir.realPath(testing.io, &self.path_buffer);
        const dir = self.path_buffer[0..self.dir_len];
        self.path = try std.fs.path.join(testing.allocator, &.{ dir, "fake-tool" });
        errdefer testing.allocator.free(self.path);
        const script = try std.fmt.allocPrint(testing.allocator,
            \\#!/bin/sh
            \\printf '%s\n' "$*" >> '{s}/args'
            \\{s}
            \\
        , .{ dir, body });
        defer testing.allocator.free(script);
        try self.tmp.dir.writeFile(testing.io, .{
            .sub_path = "fake-tool",
            .data = script,
            .flags = .{ .permissions = @fromBackingInt(@intCast(0o700)) },
        });
    }

    fn deinit(self: *FakeTool) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn store(self: *FakeTool) SystemStore {
        // One stand-in for both: only `busctl` is asked with `--user` first.
        return .{ .allocator = testing.allocator, .io = testing.io, .secret_tool = self.path, .busctl = self.path, .timeout_ms = 5_000 };
    }

    fn load(body: []const u8, key: *Key) !Outcome {
        var tool: FakeTool = undefined;
        try tool.init(body);
        defer tool.deinit();
        var system = tool.store();
        return system.keyStore().load("key-1", key);
    }
};

test "a test binary can never reach the real key store" {
    var system: SystemStore = .{ .allocator = testing.allocator, .io = testing.io };
    var key: Key = @splat(7);
    try testing.expectEqual(Outcome.failed, system.keyStore().load("key-1", &key));
    try testing.expectEqual(Outcome.failed, system.keyStore().save("key-1", &key));
    try testing.expectEqual(Outcome.failed, system.keyStore().erase("key-1"));
}

test "Secret Service answers map to distinct outcomes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const AB_HEX = comptime std.fmt.bytesToHex(@as(Key, @splat(0xab)), .lower);
    var key: Key = @splat(0);
    // Captured from secret-tool 0.21.8 against a throwaway gnome-keyring.
    try testing.expectEqual(Outcome.ok, try FakeTool.load(
        "echo '[/1]'; echo 'label = L'; echo 'secret = " ++ AB_HEX ++ "'; echo 'attribute.name = key-1' >&2",
        &key,
    ));
    try testing.expectEqual(@as(Key, @splat(0xab)), key);
    try testing.expectEqual(Outcome.locked, try FakeTool.load(
        "echo '[/1]'; echo 'label = L'; echo 'secret-tool: Cannot get secret of a locked object' >&2",
        &key,
    ));
    try testing.expectEqual(@as(Key, @splat(0)), key);
    try testing.expectEqual(Outcome.no_store, try FakeTool.load(
        "echo 'secret-tool: The name org.freedesktop.secrets was not provided by any .service files' >&2; exit 1",
        &key,
    ));
    try testing.expectEqual(Outcome.no_store, try FakeTool.load(
        "echo 'secret-tool: Cannot autolaunch D-Bus without X11 $DISPLAY' >&2; exit 1",
        &key,
    ));
    try testing.expectEqual(Outcome.failed, try FakeTool.load("echo 'secret-tool: out of cheese' >&2; exit 1", &key));
    try testing.expectEqual(Outcome.failed, try FakeTool.load("echo '[/1]'; echo 'secret = short'", &key));
    try testing.expectEqual(Outcome.failed, try FakeTool.load("head -c 5000 /dev/zero", &key));

    var absent: SystemStore = .{ .allocator = testing.allocator, .io = testing.io, .secret_tool = "/nonexistent/secret-tool" };
    try testing.expectEqual(Outcome.no_tool, absent.keyStore().load("key-1", &key));
}

test "an empty answer means a missing key only when the keyring says it is open" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var key: Key = @splat(0);
    for ([_]struct { lock: []const u8, outcome: Outcome }{
        .{ .lock = "echo 'b false'", .outcome = .missing },
        .{ .lock = "echo 'b true'", .outcome = .locked },
        // busctl fails, says something else, or the keyring has no default.
        .{ .lock = "exit 1", .outcome = .not_visible },
        .{ .lock = "echo 'b false'; exit 1", .outcome = .not_visible },
        .{ .lock = "echo 's \"b false\"'", .outcome = .not_visible },
        .{ .lock = "echo 'Unknown object' >&2; exit 1", .outcome = .not_visible },
        .{ .lock = "", .outcome = .not_visible },
    }) |case| {
        const body = try std.fmt.allocPrint(testing.allocator, "if [ \"$1\" = --user ]; then {s}; fi", .{if (case.lock.len == 0) ":" else case.lock});
        defer testing.allocator.free(body);
        try testing.expectEqual(case.outcome, try FakeTool.load(body, &key));
    }

    var tool: FakeTool = undefined;
    try tool.init("[ \"$1\" = --user ] && sleep 30; exit 0");
    defer tool.deinit();
    var system = tool.store();
    system.timeout_ms = 200;
    try testing.expectEqual(Outcome.not_visible, system.keyStore().load("key-1", &key));
    // Not installed, as on systems without systemd.
    system.busctl = "/nonexistent/busctl";
    try testing.expectEqual(Outcome.not_visible, system.keyStore().load("key-1", &key));
}

test "a locked key is not reported as deleted or gone" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const search = "if [ $1 = clear ]; then exit 1; fi; if [ \"$1\" = --user ]; then echo 'b false'; exit; fi; ";
    for ([_]struct { body: []const u8, outcome: Outcome }{
        .{ .body = search ++ "echo '[/1]'; echo 'secret-tool: Cannot get secret of a locked object' >&2", .outcome = .locked },
        .{ .body = search, .outcome = .missing },
        .{ .body = "exit 0", .outcome = .ok },
    }) |case| {
        var tool: FakeTool = undefined;
        try tool.init(case.body);
        defer tool.deinit();
        var system = tool.store();
        try testing.expectEqual(case.outcome, system.keyStore().erase("key-1"));
    }
}

test "a keyring that never answers is given up on" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tool: FakeTool = undefined;
    try tool.init("sleep 30");
    defer tool.deinit();
    var system = tool.store();
    system.timeout_ms = 100;
    var key: Key = @splat(0);
    const started = secret_service.nowMs(testing.io);
    try testing.expectEqual(Outcome.locked, system.keyStore().load("key-1", &key));
    try testing.expect(secret_service.nowMs(testing.io) - started < 5_000);
}

test "a key goes to secret-tool on stdin and never in its arguments" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tool: FakeTool = undefined;
    try tool.init("cat > \"$0.stdin\"");
    defer tool.deinit();
    var system = tool.store();
    const key: Key = @splat(0xc3);
    try testing.expectEqual(Outcome.ok, system.keyStore().save("key-1", &key));
    var buffer: [512]u8 = undefined;
    const hex = &std.fmt.bytesToHex(key, .lower);
    try testing.expectEqualStrings(hex, try tool.tmp.dir.readFile(testing.io, "fake-tool.stdin", &buffer));
    const args = try tool.tmp.dir.readFile(testing.io, "args", &buffer);
    try testing.expect(std.mem.startsWith(u8, args, "store --label="));
    try testing.expect(std.mem.indexOf(u8, args, "c3c3") == null);
}
