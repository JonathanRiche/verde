//! Token-file verification and bounded browser-session authentication.

const builtin = @import("builtin");
const std = @import("std");

const Sha256 = std.crypto.hash.sha2.Sha256;
const Digest = [Sha256.digest_length]u8;

pub const TOKEN_MIN_BYTES: usize = 32;
pub const TOKEN_MAX_BYTES: usize = 4 * 1024;
pub const SESSION_ENTROPY_BYTES: usize = 32;
pub const SESSION_ID_BYTES: usize = SESSION_ENTROPY_BYTES * 2;
pub const MAX_SESSIONS: usize = 128;
pub const DEFAULT_MAX_SESSIONS: usize = 64;
/// Tabs that come back together each get one, and none may end another's.
pub const MAX_SESSIONS_PER_BROWSER: usize = 3;
pub const DEFAULT_SESSION_TTL_MS: i64 = 8 * 60 * 60 * 1000;
pub const SESSION_COOKIE_NAME = "verde_session";
pub const SESSION_COOKIE_ATTRIBUTES = "Path=/; HttpOnly; SameSite=Lax";

/// A fixed-size verifier. Raw token bytes are erased after initialization and
/// never retained in gateway configuration or authentication state.
pub const TokenVerifier = struct {
    digest: Digest,

    /// Opens a regular file without following its final symlink, validates its
    /// POSIX permissions, and derives the fixed token verifier.
    pub fn initFromFile(
        allocator: std.mem.Allocator,
        io: std.Io,
        token_file: []const u8,
    ) !TokenVerifier {
        return initFromDir(allocator, io, std.Io.Dir.cwd(), token_file);
    }

    pub fn deinit(self: *TokenVerifier) void {
        std.crypto.secureZero(u8, self.digest[0..]);
        self.* = undefined;
    }

    /// Hashes every bounded candidate and compares fixed-size digests in
    /// constant time. Candidate length is public HTTP framing information.
    pub fn verify(self: *const TokenVerifier, presented: []const u8) bool {
        if (presented.len > TOKEN_MAX_BYTES) return false;
        var candidate = digestSecret(presented);
        defer std.crypto.secureZero(u8, candidate[0..]);
        return std.crypto.timing_safe.eql(Digest, self.digest, candidate);
    }

    fn initFromDir(
        allocator: std.mem.Allocator,
        io: std.Io,
        dir: std.Io.Dir,
        token_file: []const u8,
    ) !TokenVerifier {
        if (token_file.len == 0) return error.TokenFileRequired;
        const file = dir.openFile(io, token_file, .{
            .mode = .read_only,
            .allow_directory = false,
            .follow_symlinks = false,
        }) catch |err| switch (err) {
            error.SymLinkLoop => return error.TokenFileSymlink,
            else => return err,
        };
        defer file.close(io);

        const stat = try file.stat(io);
        if (stat.kind != .file) return error.TokenFileNotRegular;
        if (comptime builtin.os.tag != .windows and std.posix.mode_t != u0) {
            const mode = stat.permissions.toMode();
            if (mode & 0o077 != 0) return error.InsecureTokenFilePermissions;
        }
        try validateTokenFileOwner(file);
        if (stat.size > TOKEN_MAX_BYTES) return error.TokenTooLong;

        var read_buffer: [1024]u8 = undefined;
        defer std.crypto.secureZero(u8, read_buffer[0..]);
        var reader = file.reader(io, &read_buffer);
        const raw = reader.interface.allocRemaining(
            allocator,
            .limited(TOKEN_MAX_BYTES + 1),
        ) catch |err| switch (err) {
            error.StreamTooLong => return error.TokenTooLong,
            else => return err,
        };
        defer {
            std.crypto.secureZero(u8, raw);
            allocator.free(raw);
        }

        const token = std.mem.trim(u8, raw, &std.ascii.whitespace);
        try validateToken(token);
        return .{ .digest = digestSecret(token) };
    }
};

fn validateTokenFileOwner(file: std.Io.File) !void {
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var native_stat: linux.Statx = undefined;
        const result = linux.statx(
            file.handle,
            "",
            linux.AT.EMPTY_PATH,
            .{ .UID = true },
            &native_stat,
        );
        if (linux.errno(result) != .SUCCESS or !native_stat.mask.UID) {
            return error.TokenFileOwnerCheckFailed;
        }
        if (native_stat.uid != linux.geteuid()) return error.TokenFileOwnerMismatch;
    } else if (comptime builtin.os.tag == .macos) {
        var native_stat: std.c.Stat = undefined;
        if (std.c.fstat(file.handle, &native_stat) != 0) {
            return error.TokenFileOwnerCheckFailed;
        }
        if (native_stat.uid != std.c.geteuid()) return error.TokenFileOwnerMismatch;
    }
}

/// The browser-visible bearer returned once when a session is created.
pub const IssuedSession = struct {
    id: [SESSION_ID_BYTES]u8,
    expires_at_ms: i64,
    max_age_seconds: u32,

    pub fn clear(self: *IssuedSession) void {
        std.crypto.secureZero(u8, self.id[0..]);
        self.expires_at_ms = 0;
        self.max_age_seconds = 0;
    }
};

pub const SessionOptions = struct {
    max_sessions: usize = DEFAULT_MAX_SESSIONS,
    ttl_ms: i64 = DEFAULT_SESSION_TTL_MS,
};

/// Fixed-capacity, synchronized browser sessions. Only SHA-256 digests of
/// session IDs are retained after `create` returns.
pub const SessionManager = struct {
    const Entry = struct {
        active: bool = false,
        digest: Digest = @splat(0),
        expires_at_ms: i64 = 0,
        /// The browser a person approved; null after a sign-in with the host token.
        browser: ?PairClaims = null,
    };

    /// Whose session a cookie names.
    pub const Holder = union(enum) { owner, browser: PairClaims };

    mutex: std.Io.Mutex = .init,
    entries: [MAX_SESSIONS]Entry = @as([MAX_SESSIONS]Entry, @splat(.{})),
    max_sessions: usize,
    ttl_ms: i64,

    pub fn init(options: SessionOptions) !SessionManager {
        if (options.max_sessions == 0 or options.max_sessions > MAX_SESSIONS) {
            return error.InvalidSessionLimit;
        }
        if (options.ttl_ms <= 0) return error.InvalidSessionTtl;
        return .{
            .max_sessions = options.max_sessions,
            .ttl_ms = options.ttl_ms,
        };
    }

    pub fn deinit(self: *SessionManager) void {
        std.crypto.secureZero(Entry, self.entries[0..]);
    }

    pub fn create(self: *SessionManager, io: std.Io, now_ms: i64) !IssuedSession {
        return self.createFor(io, null, now_ms);
    }

    /// A session for an approved browser. The daemon is still asked about the
    /// device on every use.
    pub fn createForBrowser(self: *SessionManager, io: std.Io, device_id: *const [32]u8, scope_mask: u16, now_ms: i64) !IssuedSession {
        if (scope_mask == 0) return error.InvalidPairClaims;
        return self.createFor(io, .{ .device_id = device_id.*, .scope_mask = scope_mask, .deadline_ms = saturatingAdd(now_ms, self.ttl_ms), .browser = true }, now_ms);
    }

    fn createFor(self: *SessionManager, io: std.Io, browser: ?PairClaims, now_ms: i64) !IssuedSession {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);

        _ = self.pruneLocked(now_ms);
        if (browser) |claims| self.makeRoomLocked(&claims.device_id);
        const slot = self.availableSlot() orelse return error.TooManySessions;

        var entropy: [SESSION_ENTROPY_BYTES]u8 = undefined;
        defer std.crypto.secureZero(u8, entropy[0..]);
        var issued: IssuedSession = undefined;
        var attempt: u8 = 0;
        while (attempt < 4) : (attempt += 1) {
            try std.Io.randomSecure(io, entropy[0..]);
            issued.id = std.fmt.bytesToHex(entropy, .lower);
            const candidate = digestSecret(issued.id[0..]);
            if (!self.containsDigest(candidate)) {
                const expires_at_ms = saturatingAdd(now_ms, self.ttl_ms);
                const ttl_seconds: i64 = @max(1, @divTrunc(self.ttl_ms, 1000));
                issued.expires_at_ms = expires_at_ms;
                issued.max_age_seconds = @intCast(@min(ttl_seconds, std.math.maxInt(u32)));
                self.entries[slot] = .{
                    .active = true,
                    .digest = candidate,
                    .expires_at_ms = expires_at_ms,
                    .browser = browser,
                };
                return issued;
            }
        }
        return error.RandomCollision;
    }

    pub fn validate(
        self: *SessionManager,
        io: std.Io,
        presented_id: []const u8,
        now_ms: i64,
    ) !bool {
        return (try self.identify(io, presented_id, now_ms)) != null;
    }

    /// Whose live session this is.
    pub fn identify(self: *SessionManager, io: std.Io, presented_id: []const u8, now_ms: i64) !?Holder {
        if (presented_id.len != SESSION_ID_BYTES) return null;
        var candidate = digestSecret(presented_id);
        defer std.crypto.secureZero(u8, candidate[0..]);

        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        _ = self.pruneLocked(now_ms);
        var found: ?Holder = null;
        for (self.entries[0..self.max_sessions]) |entry| {
            if (entry.active and std.crypto.timing_safe.eql(Digest, entry.digest, candidate))
                found = if (entry.browser) |claims| .{ .browser = claims } else .owner;
        }
        return found;
    }

    /// Ends the sessions of an approved browser.
    pub fn clearDevice(self: *SessionManager, io: std.Io, device_id: []const u8) !void {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.clearDeviceLocked(device_id);
    }

    /// Ends the oldest sessions of a device that has as many as it may.
    fn makeRoomLocked(self: *SessionManager, device_id: []const u8) void {
        while (true) {
            var held: usize = 0;
            var oldest: ?*Entry = null;
            for (self.entries[0..self.max_sessions]) |*entry| {
                const claims = entry.browser orelse continue;
                if (!entry.active or !std.mem.eql(u8, &claims.device_id, device_id)) continue;
                held += 1;
                if (oldest == null or entry.expires_at_ms < oldest.?.expires_at_ms) oldest = entry;
            }
            if (held < MAX_SESSIONS_PER_BROWSER) return;
            clearEntry(oldest.?);
        }
    }

    fn clearDeviceLocked(self: *SessionManager, device_id: []const u8) void {
        for (self.entries[0..self.max_sessions]) |*entry| {
            const claims = entry.browser orelse continue;
            if (std.mem.eql(u8, &claims.device_id, device_id)) clearEntry(entry);
        }
    }

    pub fn revoke(
        self: *SessionManager,
        io: std.Io,
        presented_id: []const u8,
    ) !bool {
        if (presented_id.len != SESSION_ID_BYTES) return false;
        var candidate = digestSecret(presented_id);
        defer std.crypto.secureZero(u8, candidate[0..]);

        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        var revoked = false;
        for (self.entries[0..self.max_sessions]) |*entry| {
            if (entry.active and std.crypto.timing_safe.eql(Digest, entry.digest, candidate)) {
                clearEntry(entry);
                revoked = true;
            }
        }
        return revoked;
    }

    pub fn prune(self: *SessionManager, io: std.Io, now_ms: i64) !usize {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        return self.pruneLocked(now_ms);
    }

    pub fn count(self: *SessionManager, io: std.Io, now_ms: i64) !usize {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        _ = self.pruneLocked(now_ms);
        var active: usize = 0;
        for (self.entries[0..self.max_sessions]) |entry| {
            if (entry.active) active += 1;
        }
        return active;
    }

    fn availableSlot(self: *SessionManager) ?usize {
        for (self.entries[0..self.max_sessions], 0..) |entry, index| {
            if (!entry.active) return index;
        }
        return null;
    }

    fn containsDigest(self: *const SessionManager, candidate: Digest) bool {
        var found = false;
        for (self.entries[0..self.max_sessions]) |entry| {
            if (entry.active) {
                found = std.crypto.timing_safe.eql(Digest, entry.digest, candidate) or found;
            }
        }
        return found;
    }

    fn pruneLocked(self: *SessionManager, now_ms: i64) usize {
        var pruned: usize = 0;
        for (self.entries[0..self.max_sessions]) |*entry| {
            if (entry.active and entry.expires_at_ms <= now_ms) {
                clearEntry(entry);
                pruned += 1;
            }
        }
        return pruned;
    }
};

pub const MAX_RATE_LIMIT_CLIENTS: usize = 64;
pub const DEFAULT_LOGIN_FAILURES: u8 = 5;
pub const DEFAULT_LOGIN_WINDOW_MS: i64 = 60 * 1000;
pub const DEFAULT_LOGIN_BLOCK_MS: i64 = 5 * 60 * 1000;

pub const RateLimitDecision = enum { allowed, rate_limited };

/// Approval-pairing submissions are unauthenticated, so every submission
/// counts against its tailnet node: at most three per five minutes, then a
/// ten-minute block. The daemon also bounds the pending queue.
pub const PAIR_REQUEST_RATE_LIMIT: RateLimitOptions = .{
    .max_failures = 3,
    .window_ms = 5 * 60 * 1000,
    .block_ms = 10 * 60 * 1000,
};

/// Sign-ins a browser asks a person to approve. Every one counts, as each can
/// raise a prompt: five in five minutes, then a five-minute block.
pub const SIGN_IN_RATE_LIMIT: RateLimitOptions = .{
    .max_failures = 5,
    .window_ms = 5 * 60 * 1000,
    .block_ms = 5 * 60 * 1000,
};

pub const RateLimitOptions = struct {
    max_clients: usize = MAX_RATE_LIMIT_CLIENTS,
    max_failures: u8 = DEFAULT_LOGIN_FAILURES,
    window_ms: i64 = DEFAULT_LOGIN_WINDOW_MS,
    block_ms: i64 = DEFAULT_LOGIN_BLOCK_MS,
};

/// Bounded per-client failed-login limiter. Once its client table is full it
/// fails closed for unseen clients until an expired bucket can be pruned.
pub const LoginRateLimiter = struct {
    const Bucket = struct {
        active: bool = false,
        client_digest: Digest = @splat(0),
        window_started_ms: i64 = 0,
        blocked_until_ms: i64 = 0,
        failures: u8 = 0,
    };

    mutex: std.Io.Mutex = .init,
    buckets: [MAX_RATE_LIMIT_CLIENTS]Bucket = @as([MAX_RATE_LIMIT_CLIENTS]Bucket, @splat(.{})),
    options: RateLimitOptions,

    pub fn init(options: RateLimitOptions) !LoginRateLimiter {
        if (options.max_clients == 0 or options.max_clients > MAX_RATE_LIMIT_CLIENTS) {
            return error.InvalidRateLimitCapacity;
        }
        if (options.max_failures == 0 or options.window_ms <= 0 or options.block_ms <= 0) {
            return error.InvalidRateLimitPolicy;
        }
        return .{ .options = options };
    }

    pub fn deinit(self: *LoginRateLimiter) void {
        std.crypto.secureZero(Bucket, self.buckets[0..]);
    }

    /// Reject an already blocked client before an expensive credential check.
    /// A full table also fails closed for an unseen client.
    pub fn preflight(
        self: *LoginRateLimiter,
        io: std.Io,
        client_key: []const u8,
        now_ms: i64,
    ) !RateLimitDecision {
        var client_digest = digestSecret(client_key);
        defer std.crypto.secureZero(u8, client_digest[0..]);

        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.pruneLocked(now_ms);
        if (self.findBucket(client_digest)) |bucket| {
            return if (bucket.blocked_until_ms > now_ms) .rate_limited else .allowed;
        }
        return if (self.availableBucket() == null) .rate_limited else .allowed;
    }

    /// Records one token comparison result. A successful credential clears a
    /// non-blocked bucket; a credential cannot bypass an existing block.
    pub fn recordAttempt(
        self: *LoginRateLimiter,
        io: std.Io,
        client_key: []const u8,
        credential_valid: bool,
        now_ms: i64,
    ) !RateLimitDecision {
        var client_digest = digestSecret(client_key);
        defer std.crypto.secureZero(u8, client_digest[0..]);

        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.pruneLocked(now_ms);

        if (self.findBucket(client_digest)) |bucket| {
            if (bucket.blocked_until_ms > now_ms) return .rate_limited;
            if (credential_valid) {
                clearBucket(bucket);
                return .allowed;
            }
            if (now_ms >= saturatingAdd(bucket.window_started_ms, self.options.window_ms)) {
                bucket.window_started_ms = now_ms;
                bucket.failures = 0;
            }
            bucket.failures +|= 1;
            if (bucket.failures >= self.options.max_failures) {
                bucket.blocked_until_ms = saturatingAdd(now_ms, self.options.block_ms);
            }
            return .allowed;
        }

        if (credential_valid) return .allowed;
        const bucket = self.availableBucket() orelse return .rate_limited;
        bucket.* = .{
            .active = true,
            .client_digest = client_digest,
            .window_started_ms = now_ms,
            .failures = 1,
        };
        if (self.options.max_failures == 1) {
            bucket.blocked_until_ms = saturatingAdd(now_ms, self.options.block_ms);
        }
        return .allowed;
    }

    fn findBucket(self: *LoginRateLimiter, client_digest: Digest) ?*Bucket {
        for (self.buckets[0..self.options.max_clients]) |*bucket| {
            if (bucket.active and
                std.crypto.timing_safe.eql(Digest, bucket.client_digest, client_digest))
            {
                return bucket;
            }
        }
        return null;
    }

    fn availableBucket(self: *LoginRateLimiter) ?*Bucket {
        for (self.buckets[0..self.options.max_clients]) |*bucket| {
            if (!bucket.active) return bucket;
        }
        return null;
    }

    fn pruneLocked(self: *LoginRateLimiter, now_ms: i64) void {
        for (self.buckets[0..self.options.max_clients]) |*bucket| {
            if (!bucket.active) continue;
            const retention_end = saturatingAdd(
                @max(bucket.window_started_ms, bucket.blocked_until_ms),
                self.options.window_ms,
            );
            if (retention_end <= now_ms) clearBucket(bucket);
        }
    }
};

pub const LoginResult = union(enum) {
    session: IssuedSession,
    invalid_credentials,
    rate_limited,
};

pub const PAIR_TOKEN_ENTROPY_BYTES: usize = 32;
pub const PAIR_TOKEN_BYTES: usize = PAIR_TOKEN_ENTROPY_BYTES * 2;
pub const MAX_ACCESS_TOKENS: usize = 256;
pub const DEFAULT_MAX_ACCESS_TOKENS_PER_DEVICE: usize = 4;
pub const MAX_WEBSOCKET_TICKETS: usize = 256;
pub const DEFAULT_ACCESS_TOKEN_TTL_MS: i64 = 15 * 60 * 1000;
pub const DEFAULT_WEBSOCKET_TICKET_TTL_MS: i64 = 30 * 1000;

/// One pass reads one version of one file for up to an hour, long enough for a
/// phone's system downloader on a slow link. Its clock is `bootMillis`.
pub const FILE_PASS_TTL_MS: i64 = 60 * 60 * 1000;
pub const MAX_FILE_PASSES: usize = 128;
pub const MAX_FILE_PASSES_PER_DEVICE: usize = 8;

pub const PairClaims = struct {
    device_id: [32]u8,
    scope_mask: u16,
    deadline_ms: i64,
    /// An approved browser, known by its session cookie instead of a bearer.
    browser: bool = false,

    pub fn clear(self: *PairClaims) void {
        std.crypto.secureZero(u8, self.device_id[0..]);
        self.* = undefined;
    }
};

pub const IssuedPairCredential = struct {
    value: [PAIR_TOKEN_BYTES]u8,
    /// Unix timestamp returned on the wire. Validation uses the separate
    /// monotonic deadline retained only in the verifier entry.
    expires_at_ms: i64,

    pub fn clear(self: *IssuedPairCredential) void {
        std.crypto.secureZero(u8, self.value[0..]);
        self.* = undefined;
    }
};

pub const PairCredentialOptions = struct {
    max_access_tokens: usize = MAX_ACCESS_TOKENS,
    max_access_tokens_per_device: usize = DEFAULT_MAX_ACCESS_TOKENS_PER_DEVICE,
    max_websocket_tickets: usize = MAX_WEBSOCKET_TICKETS,
    access_token_ttl_ms: i64 = DEFAULT_ACCESS_TOKEN_TTL_MS,
    websocket_ticket_ttl_ms: i64 = DEFAULT_WEBSOCKET_TICKET_TTL_MS,
};

/// Bounded verifier-only storage for short-lived access tokens and one-use
/// WebSocket tickets. Raw bearer values exist only in the returned structs.
pub const PairCredentialManager = struct {
    const AccessEntry = struct {
        active: bool = false,
        digest: Digest = @splat(0),
        // Tickets must be redeemed promptly, but an accepted socket retains
        // the access token's authority deadline, not this redemption deadline.
        ticket_deadline_ms: ?i64 = null,
        claims: PairClaims = .{
            .device_id = @splat(0),
            .scope_mask = 0,
            .deadline_ms = 0,
        },
    };
    const TicketEntry = AccessEntry;
    /// Only digests: neither the pass nor the path or version it opens is kept.
    const FilePassEntry = struct {
        active: bool = false,
        digest: Digest = @splat(0),
        path_digest: Digest = @splat(0),
        version_digest: Digest = @splat(0),
        device_id: [32]u8 = @splat(0),
        deadline_ms: i64 = 0,
    };

    pub const FilePass = struct {
        /// Names the pass while a request waits, without keeping the pass.
        digest: Digest,
        device_id: [32]u8,
        version_digest: Digest,

        /// Whether the pass was issued for the version of the file `version` names.
        pub fn covers(self: FilePass, version: []const u8) bool {
            return std.crypto.timing_safe.eql(Digest, self.version_digest, digestSecret(version));
        }
    };

    mutex: std.Io.Mutex = .init,
    access_entries: [MAX_ACCESS_TOKENS]AccessEntry = @as([MAX_ACCESS_TOKENS]AccessEntry, @splat(.{})),
    ticket_entries: [MAX_WEBSOCKET_TICKETS]TicketEntry = @as([MAX_WEBSOCKET_TICKETS]TicketEntry, @splat(.{})),
    file_passes: [MAX_FILE_PASSES]FilePassEntry = @as([MAX_FILE_PASSES]FilePassEntry, @splat(.{})),
    options: PairCredentialOptions,

    pub fn init(options: PairCredentialOptions) !PairCredentialManager {
        if (options.max_access_tokens == 0 or options.max_access_tokens > MAX_ACCESS_TOKENS or
            options.max_access_tokens_per_device == 0 or
            options.max_websocket_tickets == 0 or options.max_websocket_tickets > MAX_WEBSOCKET_TICKETS)
        {
            return error.InvalidPairCredentialLimit;
        }
        if (options.access_token_ttl_ms <= 0 or options.websocket_ticket_ttl_ms <= 0) {
            return error.InvalidPairCredentialTtl;
        }
        return .{ .options = options };
    }

    pub fn deinit(self: *PairCredentialManager) void {
        std.crypto.secureZero(AccessEntry, self.access_entries[0..]);
        std.crypto.secureZero(TicketEntry, self.ticket_entries[0..]);
        std.crypto.secureZero(FilePassEntry, self.file_passes[0..]);
    }

    pub fn issueAccessToken(
        self: *PairCredentialManager,
        io: std.Io,
        device_id: []const u8,
        scope_mask: u16,
        now_ms: i64,
        unix_now_ms: i64,
    ) !IssuedPairCredential {
        if (device_id.len != 32 or scope_mask == 0 or now_ms < 0 or unix_now_ms < 0) {
            return error.InvalidPairClaims;
        }
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.pruneLocked(now_ms);
        const entries = self.access_entries[0..self.options.max_access_tokens];
        const slot = selectAccessSlotForDevice(entries, device_id, self.options.max_access_tokens_per_device) orelse
            return error.TooManyAccessTokens;
        const deadline_ms = saturatingAdd(now_ms, self.options.access_token_ttl_ms);
        const expires_at_ms = saturatingAdd(unix_now_ms, self.options.access_token_ttl_ms);
        return self.issueLocked(io, slot, device_id, scope_mask, deadline_ms, expires_at_ms);
    }

    pub fn validateAccessToken(
        self: *PairCredentialManager,
        io: std.Io,
        presented: []const u8,
        now_ms: i64,
    ) !?PairClaims {
        if (presented.len != PAIR_TOKEN_BYTES or now_ms < 0) return null;
        var candidate = digestSecret(presented);
        defer std.crypto.secureZero(u8, candidate[0..]);
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.pruneLocked(now_ms);
        return findClaims(self.access_entries[0..self.options.max_access_tokens], candidate);
    }

    pub fn issueWebSocketTicket(
        self: *PairCredentialManager,
        io: std.Io,
        claims: PairClaims,
        now_ms: i64,
        unix_now_ms: i64,
    ) !IssuedPairCredential {
        if (claims.scope_mask == 0 or claims.deadline_ms <= now_ms or now_ms < 0 or unix_now_ms < 0) {
            return error.InvalidPairClaims;
        }
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.pruneLocked(now_ms);
        const entries = self.ticket_entries[0..self.options.max_websocket_tickets];
        const slot = entryForDevice(entries, claims.device_id[0..]) orelse availableEntry(entries) orelse
            return error.TooManyWebSocketTickets;
        const ticket_deadline = @min(
            claims.deadline_ms,
            saturatingAdd(now_ms, self.options.websocket_ticket_ttl_ms),
        );
        const expires_at_ms = saturatingAdd(unix_now_ms, ticket_deadline - now_ms);
        const issued = try self.issueLocked(
            io,
            slot,
            claims.device_id[0..],
            claims.scope_mask,
            claims.deadline_ms,
            expires_at_ms,
        );
        slot.ticket_deadline_ms = ticket_deadline;
        return issued;
    }

    /// Atomically validate and erase a WebSocket ticket. Concurrent callers
    /// cannot both observe the same ticket as active.
    pub fn consumeWebSocketTicket(
        self: *PairCredentialManager,
        io: std.Io,
        presented: []const u8,
        now_ms: i64,
    ) !?PairClaims {
        if (presented.len != PAIR_TOKEN_BYTES or now_ms < 0) return null;
        var candidate = digestSecret(presented);
        defer std.crypto.secureZero(u8, candidate[0..]);
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.pruneLocked(now_ms);
        for (self.ticket_entries[0..self.options.max_websocket_tickets]) |*entry| {
            if (!entry.active or !std.crypto.timing_safe.eql(Digest, entry.digest, candidate)) continue;
            const claims = entry.claims;
            clearPairEntry(entry);
            return claims;
        }
        return null;
    }

    /// Issue a read-only pass for exactly `path` while it is `version` (the
    /// file's entity tag). It outlives the access token
    /// that asked for it, but not `clearDeviceCredentials`; the caller also
    /// re-authorizes the device on every use. A device at its limit loses its
    /// oldest pass, never another device's.
    pub fn issueFilePass(
        self: *PairCredentialManager,
        io: std.Io,
        device_id: *const [32]u8,
        path: []const u8,
        version: []const u8,
        boot_ms: i64,
    ) ![PAIR_TOKEN_BYTES]u8 {
        var entropy: [PAIR_TOKEN_ENTROPY_BYTES]u8 = undefined;
        defer std.crypto.secureZero(u8, entropy[0..]);
        try std.Io.randomSecure(io, entropy[0..]);
        const value = std.fmt.bytesToHex(entropy, .lower);
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.prunePassesLocked(boot_ms);
        var held: usize = 0;
        var free: ?*FilePassEntry = null;
        var oldest: ?*FilePassEntry = null;
        for (&self.file_passes) |*entry| {
            if (!entry.active) {
                if (free == null) free = entry;
            } else if (std.mem.eql(u8, &entry.device_id, device_id)) {
                held += 1;
                if (oldest == null or entry.deadline_ms < oldest.?.deadline_ms) oldest = entry;
            }
        }
        const slot = (if (held >= MAX_FILE_PASSES_PER_DEVICE) oldest else free orelse oldest) orelse return error.TooManyFilePasses;
        slot.* = .{
            .active = true,
            .digest = digestSecret(&value),
            .path_digest = digestSecret(path),
            .version_digest = digestSecret(version),
            .device_id = device_id.*,
            .deadline_ms = saturatingAdd(boot_ms, FILE_PASS_TTL_MS),
        };
        return value;
    }

    /// The device and version a live pass for exactly `path` was issued to.
    pub fn validateFilePass(
        self: *PairCredentialManager,
        io: std.Io,
        presented: []const u8,
        path: []const u8,
        boot_ms: i64,
    ) !?FilePass {
        if (presented.len != PAIR_TOKEN_BYTES) return null;
        return self.findFilePass(io, digestSecret(presented), path, boot_ms);
    }

    /// `validateFilePass` for a pass that was presented before: whether it is
    /// still live.
    pub fn findFilePass(
        self: *PairCredentialManager,
        io: std.Io,
        candidate: Digest,
        path: []const u8,
        boot_ms: i64,
    ) !?FilePass {
        if (boot_ms < 0) return null;
        const wanted = digestSecret(path);
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        self.prunePassesLocked(boot_ms);
        for (&self.file_passes) |*entry| {
            if (!entry.active or !std.crypto.timing_safe.eql(Digest, entry.digest, candidate)) continue;
            return if (std.crypto.timing_safe.eql(Digest, entry.path_digest, wanted)) .{ .digest = entry.digest, .device_id = entry.device_id, .version_digest = entry.version_digest } else null;
        }
        return null;
    }

    /// Erase every short-lived credential for a device after durable
    /// authorization reports that the device is no longer accepted.
    pub fn clearDeviceCredentials(
        self: *PairCredentialManager,
        io: std.Io,
        device_id: []const u8,
    ) !void {
        if (device_id.len != 32) return error.InvalidPairClaims;
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        clearDeviceEntries(self.access_entries[0..self.options.max_access_tokens], device_id);
        clearDeviceEntries(self.ticket_entries[0..self.options.max_websocket_tickets], device_id);
        for (&self.file_passes) |*entry| {
            if (entry.active and std.mem.eql(u8, &entry.device_id, device_id)) entry.* = .{};
        }
    }

    fn issueLocked(
        self: *PairCredentialManager,
        io: std.Io,
        slot: *AccessEntry,
        device_id: []const u8,
        scope_mask: u16,
        deadline_ms: i64,
        expires_at_ms: i64,
    ) !IssuedPairCredential {
        var entropy: [PAIR_TOKEN_ENTROPY_BYTES]u8 = undefined;
        defer std.crypto.secureZero(u8, entropy[0..]);
        var attempt: u8 = 0;
        while (attempt < 4) : (attempt += 1) {
            try std.Io.randomSecure(io, entropy[0..]);
            var issued: IssuedPairCredential = .{
                .value = std.fmt.bytesToHex(entropy, .lower),
                .expires_at_ms = expires_at_ms,
            };
            const candidate = digestSecret(issued.value[0..]);
            if (findClaims(self.access_entries[0..self.options.max_access_tokens], candidate) != null or
                findClaims(self.ticket_entries[0..self.options.max_websocket_tickets], candidate) != null)
            {
                issued.clear();
                continue;
            }
            var copied_id: [32]u8 = undefined;
            @memcpy(copied_id[0..], device_id);
            slot.* = .{
                .active = true,
                .digest = candidate,
                .claims = .{
                    .device_id = copied_id,
                    .scope_mask = scope_mask,
                    .deadline_ms = deadline_ms,
                },
            };
            return issued;
        }
        return error.RandomCollision;
    }

    fn pruneLocked(self: *PairCredentialManager, now_ms: i64) void {
        for (self.access_entries[0..self.options.max_access_tokens]) |*entry| {
            if (entry.active and entry.claims.deadline_ms <= now_ms) clearPairEntry(entry);
        }
        for (self.ticket_entries[0..self.options.max_websocket_tickets]) |*entry| {
            if (entry.active and (entry.ticket_deadline_ms orelse entry.claims.deadline_ms) <= now_ms) clearPairEntry(entry);
        }
    }

    /// Separate from `pruneLocked`: passes run on another clock.
    fn prunePassesLocked(self: *PairCredentialManager, boot_ms: i64) void {
        for (&self.file_passes) |*entry| {
            if (entry.active and entry.deadline_ms <= boot_ms) entry.* = .{};
        }
    }
};

/// Thread-safe authentication facade intended for the HTTP gateway owner.
pub const Service = struct {
    token: TokenVerifier,
    sessions: SessionManager,
    rate_limiter: LoginRateLimiter,
    pair_rate_limiter: LoginRateLimiter,
    connect_rate_limiter: LoginRateLimiter,
    device_rate_limiter: LoginRateLimiter,
    ticket_rate_limiter: LoginRateLimiter,
    /// Approval-pairing submissions (every one counts) and polls with an
    /// unknown request id (failures only).
    pair_request_rate_limiter: LoginRateLimiter = .{ .options = PAIR_REQUEST_RATE_LIMIT },
    pair_poll_rate_limiter: LoginRateLimiter = .{ .options = .{} },
    /// Sign-ins to approve (every one counts), and polls and kept browsers that
    /// weren't known (failures only).
    sign_in_rate_limiter: LoginRateLimiter = .{ .options = SIGN_IN_RATE_LIMIT },
    sign_in_miss_rate_limiter: LoginRateLimiter = .{ .options = .{} },
    pair_credentials: PairCredentialManager,
    paired_clients: @import("paired_clients.zig").Manager = .{},

    pub fn initFromTokenFile(
        allocator: std.mem.Allocator,
        io: std.Io,
        token_file: []const u8,
        session_options: SessionOptions,
        rate_limit_options: RateLimitOptions,
    ) !Service {
        var token = try TokenVerifier.initFromFile(allocator, io, token_file);
        errdefer token.deinit();
        var sessions = try SessionManager.init(session_options);
        errdefer sessions.deinit();
        return .{
            .token = token,
            .sessions = sessions,
            .rate_limiter = try LoginRateLimiter.init(rate_limit_options),
            .pair_rate_limiter = try LoginRateLimiter.init(rate_limit_options),
            .connect_rate_limiter = try LoginRateLimiter.init(rate_limit_options),
            .device_rate_limiter = try LoginRateLimiter.init(rate_limit_options),
            .ticket_rate_limiter = try LoginRateLimiter.init(rate_limit_options),
            .pair_credentials = try PairCredentialManager.init(.{}),
        };
    }

    pub fn deinit(self: *Service) void {
        self.pair_credentials.deinit();
        self.sign_in_miss_rate_limiter.deinit();
        self.sign_in_rate_limiter.deinit();
        self.pair_poll_rate_limiter.deinit();
        self.pair_request_rate_limiter.deinit();
        self.ticket_rate_limiter.deinit();
        self.device_rate_limiter.deinit();
        self.connect_rate_limiter.deinit();
        self.pair_rate_limiter.deinit();
        self.rate_limiter.deinit();
        self.sessions.deinit();
        self.token.deinit();
    }

    pub fn verifyBearer(self: *const Service, bearer: []const u8) bool {
        return self.token.verify(bearer);
    }

    pub fn login(
        self: *Service,
        io: std.Io,
        client_key: []const u8,
        presented_token: []const u8,
        now_ms: i64,
    ) !LoginResult {
        const valid = self.token.verify(presented_token);
        const decision = try self.rate_limiter.recordAttempt(io, client_key, valid, now_ms);
        if (decision == .rate_limited) return .rate_limited;
        if (!valid) return .invalid_credentials;
        return .{ .session = try self.sessions.create(io, now_ms) };
    }

    /// Whether this is a session signed in with the host token. An approved
    /// browser is never one: it is a paired device.
    pub fn verifySession(
        self: *Service,
        io: std.Io,
        session_id: []const u8,
        now_ms: i64,
    ) !bool {
        return (try self.sessions.identify(io, session_id, now_ms) orelse return false) == .owner;
    }

    /// Forget everything a device holds here, once the daemon no longer accepts it.
    pub fn clearDevice(self: *Service, io: std.Io, device_id: []const u8) !void {
        try self.sessions.clearDevice(io, device_id);
        try self.pair_credentials.clearDeviceCredentials(io, device_id);
    }

    pub fn logout(self: *Service, io: std.Io, session_id: []const u8) !bool {
        return self.sessions.revoke(io, session_id);
    }

    pub fn pairPreflight(self: *Service, io: std.Io, client_key: []const u8, now_ms: i64) !RateLimitDecision {
        return self.pair_rate_limiter.preflight(io, client_key, now_ms);
    }

    pub fn recordPairAttempt(
        self: *Service,
        io: std.Io,
        client_key: []const u8,
        credential_valid: bool,
        now_ms: i64,
    ) !RateLimitDecision {
        return self.pair_rate_limiter.recordAttempt(io, client_key, credential_valid, now_ms);
    }

    pub fn connectPreflight(self: *Service, io: std.Io, client_key: []const u8, now_ms: i64) !RateLimitDecision {
        return self.connect_rate_limiter.preflight(io, client_key, now_ms);
    }

    pub fn recordConnectAttempt(
        self: *Service,
        io: std.Io,
        client_key: []const u8,
        credential_valid: bool,
        now_ms: i64,
    ) !RateLimitDecision {
        return self.connect_rate_limiter.recordAttempt(io, client_key, credential_valid, now_ms);
    }

    pub fn devicePreflight(self: *Service, io: std.Io, client_key: []const u8, now_ms: i64) !RateLimitDecision {
        return self.device_rate_limiter.preflight(io, client_key, now_ms);
    }

    pub fn recordDeviceAttempt(
        self: *Service,
        io: std.Io,
        client_key: []const u8,
        credential_valid: bool,
        now_ms: i64,
    ) !RateLimitDecision {
        return self.device_rate_limiter.recordAttempt(io, client_key, credential_valid, now_ms);
    }

    pub fn pairRequestPreflight(self: *Service, io: std.Io, client_key: []const u8, now_ms: i64) !RateLimitDecision {
        return self.pair_request_rate_limiter.preflight(io, client_key, now_ms);
    }

    /// Count one approval-pairing submission. Successful submissions count
    /// too: nothing about a request proves the sender is legitimate.
    pub fn recordPairRequest(self: *Service, io: std.Io, client_key: []const u8, now_ms: i64) !RateLimitDecision {
        return self.pair_request_rate_limiter.recordAttempt(io, client_key, false, now_ms);
    }

    pub fn pairPollPreflight(self: *Service, io: std.Io, client_key: []const u8, now_ms: i64) !RateLimitDecision {
        return self.pair_poll_rate_limiter.preflight(io, client_key, now_ms);
    }

    pub fn recordPairPollMiss(self: *Service, io: std.Io, client_key: []const u8, now_ms: i64) !RateLimitDecision {
        return self.pair_poll_rate_limiter.recordAttempt(io, client_key, false, now_ms);
    }

    pub fn ticketPreflight(self: *Service, io: std.Io, client_key: []const u8, now_ms: i64) !RateLimitDecision {
        return self.ticket_rate_limiter.preflight(io, client_key, now_ms);
    }

    pub fn recordTicketAttempt(
        self: *Service,
        io: std.Io,
        client_key: []const u8,
        credential_valid: bool,
        now_ms: i64,
    ) !RateLimitDecision {
        return self.ticket_rate_limiter.recordAttempt(io, client_key, credential_valid, now_ms);
    }
};

/// Formats cookie metadata for either an HTTP SSH forward or the configured
/// HTTPS proxy. HttpOnly and SameSite=Lax remain mandatory in both modes.
pub fn formatSessionCookie(buffer: []u8, issued: *const IssuedSession, secure: bool) ![]const u8 {
    return std.fmt.bufPrint(
        buffer,
        SESSION_COOKIE_NAME ++ "={s}; " ++ SESSION_COOKIE_ATTRIBUTES ++ "; Max-Age={d}{s}",
        .{ issued.id[0..], issued.max_age_seconds, if (secure) "; Secure" else "" },
    );
}

/// The browser's side of a sign-in that waits for approval: `<request>.<secret>`.
pub const SIGN_IN_COOKIE_NAME = "verde_signin";
/// What a kept browser comes back with: `<device>.<credential>`.
pub const BROWSER_COOKIE_NAME = "verde_browser";
const SIGN_IN_COOKIE_ATTRIBUTES = "Path=/auth/signin; HttpOnly; Secure; SameSite=Strict";
const BROWSER_COOKIE_ATTRIBUTES = "Path=/auth; HttpOnly; Secure; SameSite=Strict";
pub const COOKIE_PAIR_BYTES: usize = 32 + 1 + PAIR_TOKEN_BYTES;
pub const CLEAR_SIGN_IN_COOKIE = SIGN_IN_COOKIE_NAME ++ "=; " ++ SIGN_IN_COOKIE_ATTRIBUTES ++ "; Max-Age=0";
pub const CLEAR_BROWSER_COOKIE = BROWSER_COOKIE_NAME ++ "=; " ++ BROWSER_COOKIE_ATTRIBUTES ++ "; Max-Age=0";

pub const CookiePair = struct { id: *const [32]u8, secret: *const [PAIR_TOKEN_BYTES]u8 };

pub fn formatSignInCookie(buffer: []u8, pair: CookiePair, max_age_seconds: i64) ![]const u8 {
    return std.fmt.bufPrint(buffer, SIGN_IN_COOKIE_NAME ++ "={s}.{s}; " ++ SIGN_IN_COOKIE_ATTRIBUTES ++ "; Max-Age={d}", .{ pair.id, pair.secret, max_age_seconds });
}

pub fn formatBrowserCookie(buffer: []u8, pair: CookiePair, max_age_seconds: i64) ![]const u8 {
    return std.fmt.bufPrint(buffer, BROWSER_COOKIE_NAME ++ "={s}.{s}; " ++ BROWSER_COOKIE_ATTRIBUTES ++ "; Max-Age={d}", .{ pair.id, pair.secret, max_age_seconds });
}

/// Both halves of a cookie written above, or null when it is anything else.
pub fn parseCookiePair(value: []const u8) ?CookiePair {
    if (value.len != COOKIE_PAIR_BYTES or value[32] != '.') return null;
    for (value, 0..) |byte, at| if (at != 32 and !std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return null;
    return .{ .id = value[0..32], .secret = value[33..COOKIE_PAIR_BYTES] };
}

/// SHA-256 in hex, how the daemon knows a sign-in's browser.
pub fn secretDigestHex(secret: []const u8) [Sha256.digest_length * 2]u8 {
    return std.fmt.bytesToHex(digestSecret(secret), .lower);
}

pub fn formatClearSessionCookie(buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(
        buffer,
        SESSION_COOKIE_NAME ++ "=; " ++ SESSION_COOKIE_ATTRIBUTES ++ "; Max-Age=0",
        .{},
    );
}

pub fn nowMillis(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

/// Keeps counting while the computer sleeps, so an hour is an hour.
pub fn bootMillis(io: std.Io) i64 {
    return std.Io.Clock.boot.now(io).toMilliseconds();
}

pub fn unixNowMillis(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toMilliseconds();
}

fn validateToken(token: []const u8) !void {
    if (token.len < TOKEN_MIN_BYTES) return error.WeakToken;
    if (token.len > TOKEN_MAX_BYTES) return error.TokenTooLong;
    for (token) |byte| {
        if (byte < 0x21 or byte > 0x7e) return error.InvalidTokenEncoding;
    }
}

fn digestSecret(secret: []const u8) Digest {
    var digest: Digest = undefined;
    Sha256.hash(secret, &digest, .{});
    return digest;
}

fn clearEntry(entry: *SessionManager.Entry) void {
    std.crypto.secureZero(u8, entry.digest[0..]);
    entry.* = .{};
}

fn clearBucket(bucket: *LoginRateLimiter.Bucket) void {
    std.crypto.secureZero(u8, bucket.client_digest[0..]);
    bucket.* = .{};
}

fn availableEntry(entries: []PairCredentialManager.AccessEntry) ?*PairCredentialManager.AccessEntry {
    for (entries) |*entry| if (!entry.active) return entry;
    return null;
}

/// Pick a free access-token slot for `device_id` up to `per_device_limit`
/// concurrent active tokens (so co-resident desktop GUI + daemon clients on
/// one machine do not evict each other). Once `device_id` reaches its limit
/// (or the global table has no free slot), reuse only that device's oldest
/// slot so one device can never starve other devices.
fn selectAccessSlotForDevice(
    entries: []PairCredentialManager.AccessEntry,
    device_id: []const u8,
    per_device_limit: usize,
) ?*PairCredentialManager.AccessEntry {
    var count: usize = 0;
    var oldest: ?*PairCredentialManager.AccessEntry = null;
    for (entries) |*entry| {
        if (entry.active and std.mem.eql(u8, entry.claims.device_id[0..], device_id)) {
            count += 1;
            if (oldest == null or entry.claims.deadline_ms < oldest.?.claims.deadline_ms) {
                oldest = entry;
            }
        }
    }
    if (count >= per_device_limit) return oldest;
    return availableEntry(entries) orelse oldest;
}

fn entryForDevice(
    entries: []PairCredentialManager.AccessEntry,
    device_id: []const u8,
) ?*PairCredentialManager.AccessEntry {
    for (entries) |*entry| {
        if (entry.active and std.mem.eql(u8, entry.claims.device_id[0..], device_id)) return entry;
    }
    return null;
}

fn clearDeviceEntries(entries: []PairCredentialManager.AccessEntry, device_id: []const u8) void {
    for (entries) |*entry| {
        if (entry.active and std.mem.eql(u8, entry.claims.device_id[0..], device_id)) {
            clearPairEntry(entry);
        }
    }
}

fn findClaims(
    entries: []const PairCredentialManager.AccessEntry,
    candidate: Digest,
) ?PairClaims {
    var result: ?PairClaims = null;
    for (entries) |entry| {
        if (entry.active and std.crypto.timing_safe.eql(Digest, entry.digest, candidate)) {
            result = entry.claims;
        }
    }
    return result;
}

fn clearPairEntry(entry: *PairCredentialManager.AccessEntry) void {
    std.crypto.secureZero(u8, entry.digest[0..]);
    entry.claims.clear();
    entry.* = .{};
}

fn saturatingAdd(left: i64, right: i64) i64 {
    const result = @addWithOverflow(left, right);
    return if (result[1] == 0) result[0] else std.math.maxInt(i64);
}

const TEST_TOKEN = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGH";

fn writeTestToken(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    contents: []const u8,
    permissions: u16,
) !void {
    try dir.writeFile(io, .{
        .sub_path = name,
        .data = contents,
        .flags = .{ .permissions = @fromBackingInt(@intCast(permissions)) },
    });
    if (comptime builtin.os.tag != .windows and std.posix.mode_t != u0) {
        try dir.setFilePermissions(
            io,
            name,
            @fromBackingInt(@intCast(permissions)),
            .{ .follow_symlinks = false },
        );
    }
}

test "token file must exist and be owner-only" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try std.testing.expectError(
        error.FileNotFound,
        TokenVerifier.initFromDir(std.testing.allocator, std.testing.io, tmp.dir, "missing"),
    );

    try writeTestToken(std.testing.io, tmp.dir, "token", TEST_TOKEN ++ "\n", 0o644);
    if (comptime builtin.os.tag != .windows and std.posix.mode_t != u0) {
        try std.testing.expectError(
            error.InsecureTokenFilePermissions,
            TokenVerifier.initFromDir(std.testing.allocator, std.testing.io, tmp.dir, "token"),
        );
        try tmp.dir.setFilePermissions(
            std.testing.io,
            "token",
            @fromBackingInt(@intCast(0o400)),
            .{ .follow_symlinks = false },
        );
        var verifier = try TokenVerifier.initFromDir(
            std.testing.allocator,
            std.testing.io,
            tmp.dir,
            "token",
        );
        verifier.deinit();
    }
}

test "token file symlink is rejected" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestToken(std.testing.io, tmp.dir, "token", TEST_TOKEN, 0o600);
    try tmp.dir.symLink(std.testing.io, "token", "token-link", .{});
    try std.testing.expectError(
        error.TokenFileSymlink,
        TokenVerifier.initFromDir(std.testing.allocator, std.testing.io, tmp.dir, "token-link"),
    );
}

test "token verifier accepts only the exact token" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestToken(std.testing.io, tmp.dir, "token", "  " ++ TEST_TOKEN ++ "\n", 0o600);

    var verifier = try TokenVerifier.initFromDir(
        std.testing.allocator,
        std.testing.io,
        tmp.dir,
        "token",
    );
    defer verifier.deinit();
    try std.testing.expect(verifier.verify(TEST_TOKEN));
    try std.testing.expect(!verifier.verify("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGX"));
    try std.testing.expect(!verifier.verify(""));
}

test "browser sessions expire and enforce their cap" {
    var sessions = try SessionManager.init(.{ .max_sessions = 2, .ttl_ms = 100 });
    defer sessions.deinit();

    var first = try sessions.create(std.testing.io, 1_000);
    defer first.clear();
    var second = try sessions.create(std.testing.io, 1_001);
    defer second.clear();
    try std.testing.expect(try sessions.validate(std.testing.io, first.id[0..], 1_099));
    try std.testing.expectEqual(@as(usize, 2), try sessions.count(std.testing.io, 1_099));
    try std.testing.expectError(
        error.TooManySessions,
        sessions.create(std.testing.io, 1_099),
    );

    try std.testing.expect(!try sessions.validate(std.testing.io, first.id[0..], 1_100));
    try std.testing.expectEqual(@as(usize, 1), try sessions.count(std.testing.io, 1_100));
    var replacement = try sessions.create(std.testing.io, 1_100);
    defer replacement.clear();
    try std.testing.expect(try sessions.validate(std.testing.io, replacement.id[0..], 1_100));
}

test "browser sessions can be revoked and emit strict cookie metadata" {
    var sessions = try SessionManager.init(.{ .max_sessions = 1, .ttl_ms = 60_000 });
    defer sessions.deinit();
    var issued = try sessions.create(std.testing.io, 2_000);
    defer issued.clear();

    var buffer: [256]u8 = undefined;
    const cookie = try formatSessionCookie(&buffer, &issued, false);
    try std.testing.expect(std.mem.startsWith(u8, cookie, SESSION_COOKIE_NAME ++ "="));
    try std.testing.expect(std.mem.indexOf(u8, cookie, "HttpOnly") != null);
    try std.testing.expect(std.mem.indexOf(u8, cookie, "SameSite=Lax") != null);
    try std.testing.expect(try sessions.revoke(std.testing.io, issued.id[0..]));
    try std.testing.expect(!try sessions.validate(std.testing.io, issued.id[0..], 2_001));
}

test "failed logins are rate limited for a bounded window" {
    var limiter = try LoginRateLimiter.init(.{
        .max_clients = 2,
        .max_failures = 2,
        .window_ms = 100,
        .block_ms = 500,
    });
    defer limiter.deinit();

    try std.testing.expectEqual(
        RateLimitDecision.allowed,
        try limiter.recordAttempt(std.testing.io, "client-a", false, 1_000),
    );
    try std.testing.expectEqual(
        RateLimitDecision.allowed,
        try limiter.recordAttempt(std.testing.io, "client-a", false, 1_001),
    );
    try std.testing.expectEqual(
        RateLimitDecision.rate_limited,
        try limiter.recordAttempt(std.testing.io, "client-a", true, 1_002),
    );
    try std.testing.expectEqual(
        RateLimitDecision.allowed,
        try limiter.recordAttempt(std.testing.io, "client-a", true, 1_501),
    );
}

test "pair access tokens expire and WebSocket tickets are one use" {
    var manager = try PairCredentialManager.init(.{
        .max_access_tokens = 2,
        .max_websocket_tickets = 2,
        .access_token_ttl_ms = 100,
        .websocket_ticket_ttl_ms = 10,
    });
    defer manager.deinit();
    const device_id = "0123456789abcdef0123456789abcdef";
    var access_token = try manager.issueAccessToken(std.testing.io, device_id, 5, 1_000, 10_000);
    defer access_token.clear();
    try std.testing.expectEqual(@as(usize, PAIR_TOKEN_BYTES), access_token.value.len);
    try std.testing.expectEqual(@as(i64, 10_100), access_token.expires_at_ms);
    var claims = (try manager.validateAccessToken(
        std.testing.io,
        access_token.value[0..],
        1_099,
    )).?;
    defer claims.clear();
    try std.testing.expectEqualStrings(device_id, claims.device_id[0..]);
    try std.testing.expectEqual(@as(u16, 5), claims.scope_mask);
    try std.testing.expect((try manager.validateAccessToken(
        std.testing.io,
        access_token.value[0..],
        1_100,
    )) == null);

    claims.deadline_ms = 1_200;
    var ticket = try manager.issueWebSocketTicket(std.testing.io, claims, 1_100, 10_100);
    defer ticket.clear();
    try std.testing.expectEqual(@as(i64, 10_110), ticket.expires_at_ms);
    var consumed = (try manager.consumeWebSocketTicket(
        std.testing.io,
        ticket.value[0..],
        1_109,
    )).?;
    defer consumed.clear();
    try std.testing.expect((try manager.consumeWebSocketTicket(
        std.testing.io,
        ticket.value[0..],
        1_109,
    )) == null);
}

test "Pair credentials replace per device without consuming another device capacity" {
    var manager = try PairCredentialManager.init(.{
        .max_access_tokens = 2,
        .max_access_tokens_per_device = 1,
        .max_websocket_tickets = 2,
        .access_token_ttl_ms = 1_000,
        .websocket_ticket_ttl_ms = 100,
    });
    defer manager.deinit();
    const device_a = "0123456789abcdef0123456789abcdef";
    const device_b = "fedcba9876543210fedcba9876543210";

    var access_a1 = try manager.issueAccessToken(std.testing.io, device_a, 1, 1_000, 10_000);
    defer access_a1.clear();
    var access_a2 = try manager.issueAccessToken(std.testing.io, device_a, 1, 1_001, 10_001);
    defer access_a2.clear();
    var access_a3 = try manager.issueAccessToken(std.testing.io, device_a, 1, 1_002, 10_002);
    defer access_a3.clear();
    try std.testing.expect((try manager.validateAccessToken(std.testing.io, access_a1.value[0..], 1_003)) == null);
    try std.testing.expect((try manager.validateAccessToken(std.testing.io, access_a2.value[0..], 1_003)) == null);
    var claims_a = (try manager.validateAccessToken(std.testing.io, access_a3.value[0..], 1_003)).?;
    defer claims_a.clear();

    var access_b = try manager.issueAccessToken(std.testing.io, device_b, 2, 1_003, 10_003);
    defer access_b.clear();
    var claims_b = (try manager.validateAccessToken(std.testing.io, access_b.value[0..], 1_004)).?;
    defer claims_b.clear();

    var ticket_a1 = try manager.issueWebSocketTicket(std.testing.io, claims_a, 1_004, 10_004);
    defer ticket_a1.clear();
    var ticket_a2 = try manager.issueWebSocketTicket(std.testing.io, claims_a, 1_005, 10_005);
    defer ticket_a2.clear();
    var ticket_a3 = try manager.issueWebSocketTicket(std.testing.io, claims_a, 1_006, 10_006);
    defer ticket_a3.clear();
    try std.testing.expect((try manager.consumeWebSocketTicket(std.testing.io, ticket_a1.value[0..], 1_007)) == null);
    try std.testing.expect((try manager.consumeWebSocketTicket(std.testing.io, ticket_a2.value[0..], 1_007)) == null);

    var ticket_b = try manager.issueWebSocketTicket(std.testing.io, claims_b, 1_007, 10_007);
    defer ticket_b.clear();
    try manager.clearDeviceCredentials(std.testing.io, device_a);
    try std.testing.expect((try manager.validateAccessToken(std.testing.io, access_a3.value[0..], 1_008)) == null);
    try std.testing.expect((try manager.consumeWebSocketTicket(std.testing.io, ticket_a3.value[0..], 1_008)) == null);

    var surviving_b = (try manager.validateAccessToken(std.testing.io, access_b.value[0..], 1_008)).?;
    defer surviving_b.clear();
    try std.testing.expectEqualStrings(device_b, surviving_b.device_id[0..]);
    var consumed_b = (try manager.consumeWebSocketTicket(std.testing.io, ticket_b.value[0..], 1_008)).?;
    defer consumed_b.clear();
    try std.testing.expectEqualStrings(device_b, consumed_b.device_id[0..]);
}

test "Pair access tokens allow bounded concurrent local sessions and clear all on revoke" {
    var manager = try PairCredentialManager.init(.{
        .max_access_tokens = 8,
        .max_access_tokens_per_device = 4,
        .max_websocket_tickets = 4,
        .access_token_ttl_ms = 10_000,
        .websocket_ticket_ttl_ms = 1_000,
    });
    defer manager.deinit();
    const device_a = "0123456789abcdef0123456789abcdef";
    const device_b = "fedcba9876543210fedcba9876543210";

    var t1 = try manager.issueAccessToken(std.testing.io, device_a, 1, 1_000, 10_000);
    defer t1.clear();
    var t2 = try manager.issueAccessToken(std.testing.io, device_a, 1, 1_001, 10_001);
    defer t2.clear();
    var t3 = try manager.issueAccessToken(std.testing.io, device_a, 1, 1_002, 10_002);
    defer t3.clear();
    var t4 = try manager.issueAccessToken(std.testing.io, device_a, 1, 1_003, 10_003);
    defer t4.clear();

    // Co-resident processes (e.g. desktop GUI + daemon) stay valid concurrently.
    for ([_][]const u8{ t1.value[0..], t2.value[0..], t3.value[0..], t4.value[0..] }) |tok| {
        var claims = (try manager.validateAccessToken(std.testing.io, tok, 1_004)).?;
        claims.clear();
    }

    // 5th mint evicts only the oldest token (t1) for device_a, keeping t2..t4 valid.
    var t5 = try manager.issueAccessToken(std.testing.io, device_a, 1, 1_004, 10_004);
    defer t5.clear();
    try std.testing.expect((try manager.validateAccessToken(std.testing.io, t1.value[0..], 1_005)) == null);
    for ([_][]const u8{ t2.value[0..], t3.value[0..], t4.value[0..], t5.value[0..] }) |tok| {
        var claims = (try manager.validateAccessToken(std.testing.io, tok, 1_005)).?;
        claims.clear();
    }

    // Other device stays unaffected, and revoking device_a wipes ALL of its tokens at once.
    var tb = try manager.issueAccessToken(std.testing.io, device_b, 2, 1_005, 10_005);
    defer tb.clear();
    try manager.clearDeviceCredentials(std.testing.io, device_a);
    for ([_][]const u8{ t2.value[0..], t3.value[0..], t4.value[0..], t5.value[0..] }) |tok| {
        try std.testing.expect((try manager.validateAccessToken(std.testing.io, tok, 1_006)) == null);
    }
    var surviving_b = (try manager.validateAccessToken(std.testing.io, tb.value[0..], 1_006)).?;
    defer surviving_b.clear();
    try std.testing.expectEqualStrings(device_b, surviving_b.device_id[0..]);
}

test "approval pairing submissions are limited even when every request is well formed" {
    var limiter: LoginRateLimiter = .{ .options = PAIR_REQUEST_RATE_LIMIT };
    defer limiter.deinit();
    const io = std.testing.io;
    for (0..PAIR_REQUEST_RATE_LIMIT.max_failures) |index| {
        const now: i64 = @intCast(1_000 + index);
        try std.testing.expectEqual(RateLimitDecision.allowed, try limiter.preflight(io, "100.64.0.7", now));
        _ = try limiter.recordAttempt(io, "100.64.0.7", false, now);
    }
    try std.testing.expectEqual(RateLimitDecision.rate_limited, try limiter.preflight(io, "100.64.0.7", 2_000));
    // Other tailnet nodes are unaffected; the block lifts after block_ms.
    try std.testing.expectEqual(RateLimitDecision.allowed, try limiter.preflight(io, "100.64.0.8", 2_000));
    try std.testing.expectEqual(RateLimitDecision.allowed, try limiter.preflight(io, "100.64.0.7", 1_002 + PAIR_REQUEST_RATE_LIMIT.block_ms));
}

test "file passes open one path for an hour, stay bounded and end with their device" {
    const t = std.testing;
    const io = t.io;
    var manager = try PairCredentialManager.init(.{ .access_token_ttl_ms = 1_000 });
    defer manager.deinit();
    const phone: [32]u8 = @splat('a');
    const tablet: [32]u8 = @splat('b');
    var token = try manager.issueAccessToken(io, &phone, 1, 0, 0);
    defer token.clear();
    const pass = try manager.issueFilePass(io, &phone, "/w/app.apk", "v1", 10);
    // The table holds digests only.
    try t.expect(std.mem.indexOf(u8, std.mem.asBytes(&manager.file_passes), &pass) == null);
    try t.expect(std.mem.indexOf(u8, std.mem.asBytes(&manager.file_passes), "/w/app.apk") == null);
    const grant = (try manager.validateFilePass(io, &pass, "/w/app.apk", 11)).?;
    try t.expectEqualStrings(&phone, &grant.device_id);
    try t.expect(grant.covers("v1") and !grant.covers("v2") and !grant.covers(""));
    try t.expect((try manager.validateFilePass(io, &pass, "/w/other.apk", 11)) == null);
    try t.expect((try manager.validateFilePass(io, pass[0..63], "/w/app.apk", 11)) == null);
    try t.expect((try manager.validateFilePass(io, &token.value, "/w/app.apk", 11)) == null);
    // A pass is no access token, and outlives the token that asked for it.
    try t.expect((try manager.validateAccessToken(io, &pass, 11)) == null);
    try t.expect((try manager.validateAccessToken(io, &token.value, 5_000)) == null);
    try t.expect((try manager.validateFilePass(io, &pass, "/w/app.apk", 9 + FILE_PASS_TTL_MS)) != null);
    try t.expect((try manager.validateFilePass(io, &pass, "/w/app.apk", 10 + FILE_PASS_TTL_MS)) == null);

    const other = try manager.issueFilePass(io, &tablet, "/w/app.apk", "v1", 20);
    const first = try manager.issueFilePass(io, &phone, "/w/0", "v1", 20);
    for (1..MAX_FILE_PASSES_PER_DEVICE) |i| _ = try manager.issueFilePass(io, &phone, "/w/n", "v1", 20 + @as(i64, @intCast(i)));
    try t.expect((try manager.validateFilePass(io, &first, "/w/0", 40)) != null);
    const last = try manager.issueFilePass(io, &phone, "/w/last", "v1", 40);
    try t.expect((try manager.validateFilePass(io, &first, "/w/0", 41)) == null);
    try manager.clearDeviceCredentials(io, &phone);
    try t.expect((try manager.validateFilePass(io, &last, "/w/last", 41)) == null);
    try t.expect((try manager.validateFilePass(io, &other, "/w/app.apk", 41)) != null);

    // Full of other devices: refused, never at their expense.
    var id: [32]u8 = @splat('c');
    var filled: usize = 1;
    while (filled < MAX_FILE_PASSES) : (filled += 1) {
        id[0] = @intCast('d' + filled / MAX_FILE_PASSES_PER_DEVICE);
        _ = try manager.issueFilePass(io, &id, "/w/x", "v1", 50);
    }
    try t.expectError(error.TooManyFilePasses, manager.issueFilePass(io, &phone, "/w/app.apk", "v1", 51));
    try t.expect((try manager.validateFilePass(io, &other, "/w/app.apk", 51)) != null);
}

test "an approved browser's sessions are a device's, few at a time, and end with the device" {
    const t = std.testing;
    const io = t.io;
    var sessions = try SessionManager.init(.{});
    defer sessions.deinit();
    const browser: [32]u8 = @splat('a');
    const other: [32]u8 = @splat('b');
    var owner = try sessions.create(io, 1000);
    defer owner.clear();
    var first = try sessions.createForBrowser(io, &browser, 5, 1000);
    defer first.clear();
    var second = try sessions.createForBrowser(io, &browser, 5, 1000);
    defer second.clear();
    var elsewhere = try sessions.createForBrowser(io, &other, 5, 1000);
    defer elsewhere.clear();
    try t.expect((try sessions.identify(io, &first.id, 1001)) != null);
    for (2..5) |later| {
        var more = try sessions.createForBrowser(io, &browser, 5, @intCast(1000 + later));
        more.clear();
    }
    try t.expect((try sessions.identify(io, &first.id, 1005)) == null);
    try t.expect((try sessions.identify(io, &second.id, 1005)) == null);
    second = try sessions.createForBrowser(io, &browser, 5, 1005);
    const claims = (try sessions.identify(io, &second.id, 1001)).?.browser;
    try t.expect(claims.browser);
    try t.expectEqual(browser, claims.device_id);
    try t.expectEqual(@as(u16, 5), claims.scope_mask);
    try t.expect((try sessions.identify(io, &owner.id, 1001)).? == .owner);
    try sessions.clearDevice(io, &browser);
    try t.expect((try sessions.identify(io, &second.id, 1001)) == null);
    try t.expect((try sessions.identify(io, &elsewhere.id, 1001)) != null);
    try t.expect((try sessions.identify(io, &owner.id, 1001)) != null);
    try t.expect((try sessions.identify(io, &elsewhere.id, 1000 + DEFAULT_SESSION_TTL_MS)) == null);
}

test "sign-in cookies keep to their paths and are read back exactly" {
    const id: [32]u8 = @splat('a');
    const secret: [PAIR_TOKEN_BYTES]u8 = @splat('0');
    var buffer: [256]u8 = undefined;
    const waiting = try formatSignInCookie(&buffer, .{ .id = &id, .secret = &secret }, 180);
    try std.testing.expectEqualStrings("verde_signin=" ++ @as([32]u8, @splat('a')) ++ "." ++ @as([64]u8, @splat('0')) ++ "; Path=/auth/signin; HttpOnly; Secure; SameSite=Strict; Max-Age=180", waiting);
    const kept = try formatBrowserCookie(&buffer, .{ .id = &id, .secret = &secret }, 60);
    try std.testing.expect(std.mem.endsWith(u8, kept, "; Path=/auth; HttpOnly; Secure; SameSite=Strict; Max-Age=60"));
    const value = kept["verde_browser=".len..][0..COOKIE_PAIR_BYTES];
    const pair = parseCookiePair(value).?;
    try std.testing.expectEqualStrings(&id, pair.id);
    try std.testing.expectEqualStrings(&secret, pair.secret);
    for ([_][]const u8{ "", value[1..], @as([32]u8, @splat('a')) ++ "-" ++ @as([64]u8, @splat('0')), @as([32]u8, @splat('A')) ++ "." ++ @as([64]u8, @splat('0')) }) |bad|
        try std.testing.expect(parseCookiePair(bad) == null);
}
