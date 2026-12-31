//! Gateway-owned, bounded store-client identities for authenticated pair sessions.
const std = @import("std");
pub const auth = @import("auth.zig");
const access = @import("headless").access_protocol;
const protocol = @import("headless").protocol;

pub const ACCESS_CAP_NOTICE = "This device is limited to approval-required access. The request was clamped to supervised mode; shell commands require explicit approval.";
/// Reserved params field owned by the gateway (`access.actor.v1`). Always
/// stripped from client input and stamped by the gateway.
pub const GATEWAY_ACTOR_FIELD = "_gateway_actor";

/// The calls that an older daemon knows the stamp on. A newer one takes it on
/// every call (`protocol.ACCESS_DEVICE_LIMIT_CAPABILITY`).
const isActorStampedChatMethod = access.readsDevice;

pub const Manager = struct {
    const Entry = struct {
        device_id: [32]u8 = @splat(0),
        deadline_ms: i64 = 0,
        target_digest: [32]u8 = @splat(0),
        runtime_id: [32]u8 = @splat(0),
        instance_id: [32]u8 = @splat(0),
        targeted: bool = false,
        client_id: [128]u8 = @splat(0),
        len: usize = 0,
    };
    mutex: std.Io.Mutex = .init,
    entries: [auth.MAX_ACCESS_TOKENS]Entry = @splat(.{}),

    pub const VerifiedPolicy = struct {
        max_access_mode: ?access.AccessMode = null,
        /// The daemon knows what a limited device may do, and takes the stamp
        /// on every call.
        daemon_limits: bool = true,
    };

    /// Re-read the durable device policy for every execution request. Tokens
    /// carry scopes, never a cached cap that could outlive a policy change.
    pub fn forward(self: *Manager, allocator: std.mem.Allocator, io: std.Io, claims: auth.PairClaims, raw: []const u8, daemon: anytype) ![]u8 {
        return self.forwardWithPolicy(allocator, io, claims, raw, daemon, null);
    }

    /// Forward an already-authorized paired RPC. When `verified` carries the
    /// policy just returned by `daemon.device.authorize` on this request, reuse
    /// it instead of executing a duplicate daemon IPC round-trip.
    pub fn forwardWithPolicy(
        self: *Manager,
        allocator: std.mem.Allocator,
        io: std.Io,
        claims: auth.PairClaims,
        raw: []const u8,
        daemon: anytype,
        verified: ?VerifiedPolicy,
    ) ![]u8 {
        if (verified) |policy| if (!policy.daemon_limits and policy.max_access_mode == .supervised) {
            const call = switch (try checkForOlderDaemon(allocator, raw, daemon)) {
                .answer => |answer| return answer,
                .call => |call| call,
            };
            defer allocator.free(call);
            return self.forwardCapped(allocator, io, claims, call, daemon, verified);
        };
        return self.forwardCapped(allocator, io, claims, raw, daemon, verified);
    }

    fn forwardCapped(self: *Manager, allocator: std.mem.Allocator, io: std.Io, claims: auth.PairClaims, raw: []const u8, daemon: anytype, verified: ?VerifiedPolicy) ![]u8 {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{ .allocate = .alloc_always });
        defer parsed.deinit();
        const root = &parsed.value.object;
        const method = root.get("method").?.string;
        const stamps_all = if (verified) |policy| policy.daemon_limits else true;
        const shell = std.mem.eql(u8, method, "chat.shell.run");
        const slash = std.mem.eql(u8, method, "provider.slash.run");
        if (!shell and !slash and !std.mem.eql(u8, method, "chat.turn.start"))
            return self.forwardUnchecked(allocator, io, claims, raw, daemon, stamps_all);
        const target: ?protocol.RequestTarget = if (root.get("target")) |value|
            protocol.parseRequestTarget(value) catch return self.forwardUnchecked(allocator, io, claims, raw, daemon, stamps_all)
        else
            null;
        const max_access_mode: ?access.AccessMode = if (verified) |v| v.max_access_mode else blk: {
            const required = access.requiredScopeMaskForRpc(method).?;
            const scopes = try access.scopeNamesAlloc(allocator, required);
            defer allocator.free(scopes);
            const query = try std.json.Stringify.valueAlloc(allocator, .{
                .id = root.get("id") orelse .null,
                .target = target,
                .method = access.METHOD_DAEMON_DEVICE_AUTHORIZE,
                .params = access.DeviceAuthorizeRequest{
                    .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
                    .device_id = &claims.device_id,
                    .required_scopes = scopes,
                },
            }, .{ .emit_null_optional_fields = false });
            defer allocator.free(query);
            const authorized = try daemon.callRaw(query);
            defer allocator.free(authorized.json);
            var response = try std.json.parseFromSlice(std.json.Value, allocator, authorized.json, .{});
            defer response.deinit();
            const result = response.value.object.get("result") orelse return allocator.dupe(u8, authorized.json);
            var policy = try std.json.parseFromValue(access.DeviceAuthorizationResult, allocator, result, .{});
            defer policy.deinit();
            if (policy.value.access_protocol_version != access.ACCESS_PROTOCOL_VERSION or
                !std.mem.eql(u8, policy.value.device_id, &claims.device_id) or
                try access.scopeMask(policy.value.scopes) != required) return error.InvalidDevicePolicy;
            break :blk policy.value.max_access_mode;
        };
        if (max_access_mode != .supervised)
            return self.forwardUnchecked(allocator, io, claims, raw, daemon, stamps_all);
        const params = root.getPtr("params") orelse return self.forwardUnchecked(allocator, io, claims, raw, daemon, stamps_all);
        if (params.* != .object) return self.forwardUnchecked(allocator, io, claims, raw, daemon, stamps_all);
        if (slash) {
            // An older app doesn't name the chat a notice would go to.
            try params.object.put(parsed.arena.allocator(), "access_mode", .{ .string = "supervised" });
            const lowered = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
            defer allocator.free(lowered);
            return self.forwardUnchecked(allocator, io, claims, lowered, daemon, stamps_all);
        }
        const requested = params.object.get("access_mode") orelse .null;
        // Missing, null and unrecognized values mean the chat's own level to the
        // daemon, which can be full_access.
        const clamped = shell or requested != .string or !std.mem.eql(u8, requested.string, "supervised");
        if (!clamped) return self.forwardUnchecked(allocator, io, claims, raw, daemon, stamps_all);
        if (!shell) try params.object.put(parsed.arena.allocator(), "access_mode", .{ .string = "supervised" });

        // A durable system row makes the policy visible to every client, including
        // reconnects. Its stable key prevents duplicate turn notices on retry.
        const workspace = params.object.get("workspace_id") orelse return error.InvalidCappedRequest;
        const thread = params.object.get("local_thread_id") orelse return error.InvalidCappedRequest;
        if (workspace != .string or thread != .string) return error.InvalidCappedRequest;
        const turn_id = params.object.get("turn_id") orelse .null;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(if (!shell and turn_id == .string) turn_id.string else raw, &digest, .{});
        const key = try std.fmt.allocPrint(allocator, "access-cap:{s}:{s}", .{ claims.device_id, std.fmt.bytesToHex(digest, .lower) });
        defer allocator.free(key);
        const notice = try std.json.Stringify.valueAlloc(allocator, .{
            .id = root.get("id") orelse .null,
            .target = target,
            .method = "chat.message.append",
            .params = .{
                .mutation = .{ .client_id = "gateway", .request_key = key },
                .workspace_id = workspace.string,
                .thread_id = thread.string,
                .message = .{
                    .message_id = key,
                    .role = "system",
                    .author = "Verde",
                    .body = ACCESS_CAP_NOTICE,
                },
            },
        }, .{ .emit_null_optional_fields = false });
        defer allocator.free(notice);
        // Start first so daemon-created threads exist. A retry of the same
        // turn ID is idempotent; if notice persistence fails, return that error
        // and the retry can repair the notice without starting another turn.
        const encoded = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
        defer allocator.free(encoded);
        const started = if (!shell) try self.forwardUnchecked(allocator, io, claims, encoded, daemon, stamps_all) else null;
        defer if (started) |value| allocator.free(value);
        if (started) |value| {
            var accepted = try std.json.parseFromSlice(std.json.Value, allocator, value, .{});
            defer accepted.deinit();
            if (accepted.value.object.contains("error")) return allocator.dupe(u8, value);
        }
        var appended = try self.forwardUnchecked(allocator, io, claims, notice, daemon, stamps_all);
        defer allocator.free(appended);
        // Acceptance stages a new thread on the daemon worker. Wait only for
        // that short race; all other persistence failures are returned intact.
        if (started != null) {
            var attempt: usize = 0;
            while (attempt < 40 and try missingNoticeThread(allocator, appended)) : (attempt += 1) {
                try std.Io.sleep(io, .fromMilliseconds(25), .awake);
                const retry = try self.forwardUnchecked(allocator, io, claims, notice, daemon, stamps_all);
                allocator.free(appended);
                appended = retry;
            }
        }
        var receipt = try std.json.parseFromSlice(std.json.Value, allocator, appended, .{});
        defer receipt.deinit();
        if (receipt.value.object.contains("error")) return allocator.dupe(u8, appended);
        if (!receipt.value.object.contains("result")) return error.InvalidNoticeReceipt;
        if (shell) {
            const confirmed = params.object.get("confirmed") orelse .null;
            if (confirmed != .bool or !confirmed.bool) return std.json.Stringify.valueAlloc(allocator, .{
                .jsonrpc = "2.0",
                .id = root.get("id") orelse .null,
                .@"error" = .{
                    .code = @import("headless").store_protocol.ERR_SHELL_CONFIRMATION_REQUIRED,
                    .message = ACCESS_CAP_NOTICE,
                },
            }, .{});
        }
        if (started) |value| return allocator.dupe(u8, value);
        return self.forwardUnchecked(allocator, io, claims, encoded, daemon, stamps_all);
    }

    const Checked = union(enum) { answer: []u8, call: []u8 };

    /// The daemon limits nothing itself: it is an older one that is still
    /// running. So here what can be told without it. What only it could check,
    /// such as folders, stays open until it restarts, and the rest goes on as it
    /// did before.
    fn checkForOlderDaemon(allocator: std.mem.Allocator, raw: []const u8, daemon: anytype) !Checked {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{ .allocate = .alloc_always });
        defer parsed.deinit();
        const arena = parsed.arena.allocator();
        const root = &parsed.value.object;
        const method = root.get("method").?.string;
        const id = root.get("id") orelse .null;
        if (access.refusedForLimited(method, root.get("params") orelse .null))
            return .{ .answer = try encodedError(allocator, id, access.LIMITED_REFUSAL_CODE, access.LIMITED_REFUSAL) };
        const params = root.getPtr("params") orelse return .{ .call = try allocator.dupe(u8, raw) };
        if (params.* != .object) return .{ .call = try allocator.dupe(u8, raw) };
        switch (try access.limitedCall(arena, method, params.object)) {
            .refused => |text| return .{ .answer = try encodedError(allocator, id, access.LIMITED_REFUSAL_CODE, text) },
            .passes => |kept| params.* = .{ .object = kept },
        }
        if (std.mem.eql(u8, method, "chat.thread.upsert") and try raisesChat(allocator, arena, root, daemon))
            return .{ .answer = try encodedError(allocator, id, access.LIMITED_REFUSAL_CODE, access.LIMITED_RAISE) };
        return .{ .call = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{}) };
    }

    /// Whether the call names full access for a chat that is supervised. One
    /// that names no level would raise it with an older daemon, so it gets the
    /// level the chat has.
    fn raisesChat(allocator: std.mem.Allocator, arena: std.mem.Allocator, root: *std.json.ObjectMap, daemon: anytype) !bool {
        const params = root.getPtr("params").?;
        const thread = params.object.getPtr("thread") orelse return false;
        if (thread.* != .object) return false;
        const named = thread.object.get("access_mode") orelse .null;
        if (named == .string and std.mem.eql(u8, named.string, "supervised")) return false;
        const workspace = params.object.get("workspace_id") orelse return false;
        const chat = thread.object.get("local_thread_id") orelse return false;
        if (workspace != .string or chat != .string) return false;
        const query = try std.json.Stringify.valueAlloc(allocator, .{
            .id = root.get("id") orelse .null,
            .target = root.get("target"),
            .method = "chat.thread.get",
            .params = .{ .workspace_id = workspace.string, .local_thread_id = chat.string, .message_limit = 0 },
        }, .{ .emit_null_optional_fields = false });
        defer allocator.free(query);
        const found = try daemon.callRaw(query);
        defer allocator.free(found.json);
        // A chat that can't be read, or isn't there yet, is saved as before.
        const reply = std.json.parseFromSliceLeaky(std.json.Value, arena, found.json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        const level = field(field(field(reply, "result"), "thread"), "access_mode");
        if (level != .string or !std.mem.eql(u8, level.string, "supervised")) return false;
        if (named != .null) return true;
        try thread.object.put(arena, "access_mode", .{ .string = "supervised" });
        return false;
    }

    fn field(value: std.json.Value, name: []const u8) std.json.Value {
        return if (value == .object) value.object.get(name) orelse .null else .null;
    }

    fn encodedError(allocator: std.mem.Allocator, id: std.json.Value, code: []const u8, message: []const u8) ![]u8 {
        return std.json.Stringify.valueAlloc(allocator, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } }, .{});
    }

    fn missingNoticeThread(allocator: std.mem.Allocator, raw: []const u8) !bool {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
        defer parsed.deinit();
        const err = parsed.value.object.get("error") orelse return false;
        if (err != .object) return false;
        const code = err.object.get("code") orelse return false;
        return code == .string and std.mem.eql(u8, code.string, protocol.ERR_RESOURCE_NOT_FOUND);
    }

    /// Called only after method scope and device authorization, for both transports.
    /// Registration parameters are gateway-owned; mutation identities cannot be
    /// borrowed from another session (including an owner browser).
    fn forwardUnchecked(self: *Manager, allocator: std.mem.Allocator, io: std.Io, claims: auth.PairClaims, raw: []const u8, daemon: anytype, stamps_all: bool) ![]u8 {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{ .allocate = .alloc_always });
        defer parsed.deinit();
        const root = &parsed.value.object;
        const method = root.get("method").?.string;
        const arena = parsed.arena.allocator();

        // Always strip client-supplied gateway actor field, and stamp the
        // authenticated device_id: the daemon limits a device by it.
        var actor_modified = false;
        if (root.getPtr("params")) |p| {
            if (p.* == .object) {
                if (p.object.swapRemove(GATEWAY_ACTOR_FIELD)) actor_modified = true;
            }
        }
        if (stamps_all or isActorStampedChatMethod(method)) {
            const given = root.get("params") orelse .null;
            // The phone apps send an empty list where a call has no params.
            if (given == .null or (given == .array and given.array.items.len == 0))
                try root.put(arena, "params", .{ .object = .empty });
            // Nothing else takes a list, and it can't say which device sent it.
            if (stamps_all and root.get("params").? != .object)
                return encodedError(allocator, root.get("id") orelse .null, protocol.ERR_INVALID_PARAMS, "params must be an object");
            if (root.getPtr("params")) |p| {
                if (p.* == .object) {
                    var actor_obj: std.json.ObjectMap = .empty;
                    try actor_obj.put(arena, "device_id", .{ .string = &claims.device_id });
                    try p.object.put(arena, GATEWAY_ACTOR_FIELD, .{ .object = actor_obj });
                    actor_modified = true;
                }
            }
        }

        if (std.mem.eql(u8, method, "device.push.register") or
            std.mem.eql(u8, method, "device.push.unregister") or
            std.mem.eql(u8, method, "device.push.test") or
            std.mem.eql(u8, method, access.METHOD_DEVICE_SELF_GET) or
            std.mem.eql(u8, method, access.METHOD_DEVICE_SELF_REVOKE) or
            std.mem.eql(u8, method, access.METHOD_DEVICE_CLIENT_INFO_REPORT) or
            std.mem.eql(u8, method, access.METHOD_PEER_INTRODUCE_STATUS) or
            std.mem.eql(u8, method, access.METHOD_PEER_INTRODUCE_GRANT) or
            std.mem.eql(u8, method, access.METHOD_PEER_INTRODUCE_ACCEPT))
        {
            // The private daemon trusts only the gateway's authenticated device
            // identity. Never allow a paired caller to select another phone.
            if (!root.contains("params") or root.get("params").? == .null)
                try root.put(arena, "params", .{ .object = .empty });
            const params = root.getPtr("params").?;
            if (params.* != .object) return (try daemon.callRaw(raw)).json;
            try params.object.put(arena, "device_id", .{ .string = &claims.device_id });
            const encoded = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
            defer allocator.free(encoded);
            return (try daemon.callRaw(encoded)).json;
        }
        // Unknown fields and object key order are not part of a runtime identity.
        // Let the daemon report malformed envelopes without creating a cache slot.
        const target: ?protocol.RequestTarget = if (root.get("target")) |value|
            protocol.parseRequestTarget(value) catch return (try daemon.callRaw(raw)).json
        else
            null;
        const target_json = try std.json.Stringify.valueAlloc(allocator, target, .{});
        defer allocator.free(target_json);
        var target_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(target_json, &target_digest, .{});
        const register = std.mem.eql(u8, method, "daemon.client.register");
        const writes = access.scopeBit(.chat_write) | access.scopeBit(.repository_write);
        const process_write = (access.requiredScopeMaskForRpc(method) orelse 0) & access.scopeBit(.process_write) != 0;
        // Extra params on a read must not turn read authority into registration.
        if (!register and !process_write and (access.requiredScopeMaskForRpc(method) orelse 0) & writes == 0) {
            if (!actor_modified) return (try daemon.callRaw(raw)).json;
            const encoded = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
            defer allocator.free(encoded);
            return (try daemon.callRaw(encoded)).json;
        }
        const params = root.getPtr("params");
        const mutation = if (params) |value| if (value.* == .object) value.object.getPtr("mutation") else null else null;
        // Process ownership lives at params.client_id, not params.mutation.
        if (process_write and (params == null or params.?.* != .object)) return (try daemon.callRaw(raw)).json;
        if (!register and !process_write and (mutation == null or mutation.?.* != .object)) {
            if (!actor_modified) return (try daemon.callRaw(raw)).json;
            const encoded = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
            defer allocator.free(encoded);
            return (try daemon.callRaw(encoded)).json;
        }

        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        var available: ?*Entry = null;
        var current: ?*Entry = null;
        const now = auth.nowMillis(io);
        for (&self.entries) |*entry| {
            if (entry.len != 0 and entry.deadline_ms <= now) closeEntry(allocator, entry, daemon) catch |err| {
                if (err == error.Canceled) return error.Canceled;
            };
            if (entry.len == 0) {
                available = entry;
            } else if (std.mem.eql(u8, &entry.device_id, &claims.device_id) and std.mem.eql(u8, &entry.target_digest, &target_digest) and
                (entry.deadline_ms == claims.deadline_ms or (claims.browser and entry.deadline_ms > now)))
            {
                current = entry;
                // A browser has one, whichever of its sessions asks: else each
                // session it ever had would keep a slot until its own end.
                if (claims.browser) entry.deadline_ms = @max(entry.deadline_ms, claims.deadline_ms);
            }
        }
        const entry = current orelse available orelse return error.TooManyPairedClients;
        if (current == null) {
            // Never forward caller-selected persistence or client identities.
            const registration_request = try std.json.Stringify.valueAlloc(allocator, .{
                .jsonrpc = "2.0",
                .id = root.get("id") orelse .null,
                .target = target,
                .method = "daemon.client.register",
                .params = .{ .persistent = false },
            }, .{ .emit_null_optional_fields = false });
            defer allocator.free(registration_request);
            const registration = try daemon.callRaw(registration_request);
            defer allocator.free(registration.json);
            var response = try std.json.parseFromSlice(std.json.Value, allocator, registration.json, .{ .allocate = .alloc_always });
            defer response.deinit();
            const result = response.value.object.get("result");
            const client = if (result) |value| if (value == .object) value.object.get("client_id") else null else null;
            if (response.value.object.contains("error") or client == null or client.? != .string or client.?.string.len == 0 or client.?.string.len > entry.client_id.len) {
                try response.value.object.put(response.arena.allocator(), "id", root.get("id") orelse .null);
                return std.json.Stringify.valueAlloc(allocator, response.value, .{});
            }
            entry.* = .{ .device_id = claims.device_id, .deadline_ms = claims.deadline_ms, .target_digest = target_digest, .len = client.?.string.len };
            @memcpy(entry.client_id[0..entry.len], client.?.string);
            if (target) |identity| {
                entry.targeted = true;
                @memcpy(&entry.runtime_id, identity.runtime_id);
                @memcpy(&entry.instance_id, identity.instance_id);
            }
        }
        const client_id = entry.client_id[0..entry.len];
        if (register) return std.json.Stringify.valueAlloc(allocator, .{
            .jsonrpc = "2.0",
            .id = root.get("id") orelse .null,
            .result = .{ .client_id = client_id, .persistent = false },
        }, .{});
        if (process_write) {
            try params.?.object.put(parsed.arena.allocator(), "client_id", .{ .string = client_id });
        } else {
            try mutation.?.object.put(parsed.arena.allocator(), "client_id", .{ .string = client_id });
        }
        const encoded = try std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
        defer allocator.free(encoded);
        return (try daemon.callRaw(encoded)).json;
    }

    /// Close expired identities, retaining failed closes for bounded retries.
    pub fn reap(self: *Manager, allocator: std.mem.Allocator, io: std.Io, daemon: anytype) !void {
        try self.closeMatching(allocator, io, daemon, null, false);
    }

    pub fn closeDevice(self: *Manager, allocator: std.mem.Allocator, io: std.Io, daemon: anytype, device_id: []const u8) !void {
        try self.closeMatching(allocator, io, daemon, device_id, false);
    }

    pub fn closeAll(self: *Manager, allocator: std.mem.Allocator, io: std.Io, daemon: anytype) !void {
        const previous = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(previous);
        const Cleanup = struct {
            fn run(manager: *Manager, alloc: std.mem.Allocator, task_io: std.Io, client: @TypeOf(daemon)) anyerror!void {
                return manager.closeMatching(alloc, task_io, client, null, true);
            }
            fn timeout(task_io: std.Io) void {
                std.Io.sleep(task_io, .fromMilliseconds(2_000), .awake) catch {};
            }
        };
        const Result = union(enum) { closed: anyerror!void, timeout: void };
        var results: [2]Result = undefined;
        var select = std.Io.Select(Result).init(io, &results);
        defer select.cancelDiscard();
        try select.concurrent(.timeout, Cleanup.timeout, .{io});
        try select.concurrent(.closed, Cleanup.run, .{ self, allocator, io, daemon });
        switch (try select.await()) {
            .closed => |result| try result,
            .timeout => return error.CloseTimedOut,
        }
    }

    fn closeMatching(self: *Manager, allocator: std.mem.Allocator, io: std.Io, daemon: anytype, device_id: ?[]const u8, all: bool) !void {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const now = auth.nowMillis(io);
        // Invalidate every selected identity before I/O: cancellation of one
        // close must not leave later identities eligible for reuse.
        for (&self.entries) |*entry| {
            if (entry.len != 0 and (all or entry.deadline_ms <= now or (if (device_id) |id| std.mem.eql(u8, &entry.device_id, id) else false))) entry.deadline_ms = 0;
        }
        var failed = false;
        for (&self.entries) |*entry| {
            if (entry.len == 0 or entry.deadline_ms != 0) continue;
            closeEntry(allocator, entry, daemon) catch |err| {
                // Io cancellation is delivered once; swallowing it could
                // block forever on the next close after the shutdown deadline.
                if (err == error.Canceled) return error.Canceled;
                failed = true;
            };
        }
        if (failed) return error.CloseRejected;
    }

    fn closeEntry(allocator: std.mem.Allocator, entry: *Entry, daemon: anytype) !void {
        const target: ?protocol.RequestTarget = if (entry.targeted) .{ .runtime_id = &entry.runtime_id, .instance_id = &entry.instance_id } else null;
        const request = try std.json.Stringify.valueAlloc(allocator, .{
            .jsonrpc = "2.0",
            .id = 0,
            .target = target,
            .method = "daemon.client.close",
            .params = .{ .client_id = entry.client_id[0..entry.len] },
        }, .{ .emit_null_optional_fields = false });
        defer allocator.free(request);
        const response = try daemon.callRaw(request);
        defer allocator.free(response.json);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, response.json, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidCloseResponse;
        if (parsed.value.object.get("error")) |err| {
            const code = if (err == .object) err.object.get("code") else null;
            if (code == null or code.? != .string) return error.InvalidCloseResponse;
            // A gone client or replaced daemon generation needs no further close.
            if (!std.mem.eql(u8, code.?.string, "resource_not_found") and
                !std.mem.eql(u8, code.?.string, protocol.ERR_RUNTIME_IDENTITY_MISMATCH)) return error.CloseRejected;
        } else if (!parsed.value.object.contains("result")) return error.InvalidCloseResponse;
        entry.* = .{};
    }
};

test "paired registrations are nonpersistent cached and mutations use the authenticated session identity" {
    const FakeDaemon = struct {
        registrations: usize = 0,
        pub fn callRaw(self: *@This(), raw: []const u8) !@import("daemon.zig").CallResult {
            var request = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, raw, .{});
            defer request.deinit();
            if (std.mem.eql(u8, request.value.object.get("method").?.string, "daemon.client.register")) {
                try std.testing.expect(!request.value.object.get("params").?.object.get("persistent").?.bool);
                self.registrations += 1;
                return .{ .json = try std.fmt.allocPrint(std.testing.allocator, "{{\"result\":{{\"client_id\":\"registered-{d}\"}}}}", .{self.registrations}) };
            }
            return .{ .json = try std.testing.allocator.dupe(u8, raw) };
        }
    };
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var manager: Manager = .{};
    var daemon: FakeDaemon = .{};
    const claims: auth.PairClaims = .{ .device_id = @splat('a'), .scope_mask = 0xffff, .deadline_ms = auth.nowMillis(io) + 60_000 };
    const registered = try manager.forward(allocator, io, claims, "{\"id\":7,\"method\":\"daemon.client.register\",\"params\":{\"persistent\":true}}", &daemon);
    defer allocator.free(registered);
    try std.testing.expect(std.mem.indexOf(u8, registered, "registered-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, registered, "\"persistent\":false") != null);
    const raw = "{\"id\":8,\"method\":\"chat.thread.archive.set\",\"params\":{\"mutation\":{\"client_id\":\"someone-else\",\"request_key\":\"k\",\"expected_store_revision\":9}}}";
    const forwarded = try manager.forward(allocator, io, claims, raw, &daemon);
    defer allocator.free(forwarded);
    try std.testing.expect(std.mem.indexOf(u8, forwarded, "registered-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, forwarded, "someone-else") == null);
    try std.testing.expect(std.mem.indexOf(u8, forwarded, "\"expected_store_revision\":9") != null);
    var other = claims;
    other.device_id = @splat('b');
    const separate = try manager.forward(allocator, io, other, raw, &daemon);
    defer allocator.free(separate);
    try std.testing.expect(std.mem.indexOf(u8, separate, "registered-2") != null);
    try std.testing.expectEqual(@as(usize, 2), daemon.registrations);
    const read = try manager.forward(allocator, io, other, "{\"id\":9,\"method\":\"chat.thread.list\",\"params\":{\"mutation\":{\"client_id\":\"ignored\"}}}", &daemon);
    defer allocator.free(read);
    try std.testing.expect(std.mem.indexOf(u8, read, "ignored") != null);
    try std.testing.expectEqual(@as(usize, 2), daemon.registrations);
}

test "paired identities canonicalize targets and close on expiry revocation and shutdown" {
    const FakeDaemon = struct {
        registrations: usize = 0,
        closes: usize = 0,
        unavailable: bool = false,
        pub fn callRaw(self: *@This(), raw: []const u8) !@import("daemon.zig").CallResult {
            var request = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, raw, .{});
            defer request.deinit();
            const method = request.value.object.get("method").?.string;
            if (std.mem.eql(u8, method, "daemon.client.register")) {
                self.registrations += 1;
                return .{ .json = try std.fmt.allocPrint(std.testing.allocator, "{{\"result\":{{\"client_id\":\"registered-{d}\"}}}}", .{self.registrations}) };
            }
            try std.testing.expectEqualStrings("daemon.client.close", method);
            if (self.unavailable) return error.Unavailable;
            const target = try protocol.parseRequestTarget(request.value.object.get("target").?);
            try std.testing.expectEqualStrings(&@as([32]u8, @splat('a')), target.runtime_id);
            try std.testing.expectEqualStrings(&@as([32]u8, @splat('b')), target.instance_id);
            self.closes += 1;
            return .{ .json = try std.testing.allocator.dupe(u8, "{\"result\":{}}") };
        }
    };
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var manager: Manager = .{};
    var daemon: FakeDaemon = .{};
    const claims: auth.PairClaims = .{ .device_id = @splat('a'), .scope_mask = 0xffff, .deadline_ms = auth.nowMillis(io) + 60_000 };
    const requests = [_][]const u8{
        \\{"id":1,"method":"daemon.client.register","target":{"runtime_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","instance_id":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}
        ,
        \\{"id":2,"method":"daemon.client.register","target":{"extra":"ignored","instance_id":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","runtime_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
        ,
    };
    for (requests) |raw| {
        const response = try manager.forward(allocator, io, claims, raw, &daemon);
        allocator.free(response);
    }
    try std.testing.expectEqual(@as(usize, 1), daemon.registrations);
    for (&manager.entries) |*entry| if (entry.len != 0) {
        entry.deadline_ms = 0;
    };
    daemon.unavailable = true;
    try std.testing.expectError(error.CloseRejected, manager.reap(allocator, io, &daemon));
    var retained: usize = 0;
    for (manager.entries) |entry| {
        if (entry.len != 0) retained += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), retained);
    daemon.unavailable = false;
    try manager.reap(allocator, io, &daemon);
    try std.testing.expectEqual(@as(usize, 1), daemon.closes);
    for (0..2) |index| {
        const response = try manager.forward(allocator, io, claims, requests[0], &daemon);
        allocator.free(response);
        if (index == 0) {
            daemon.unavailable = true;
            try std.testing.expectError(error.CloseRejected, manager.closeDevice(allocator, io, &daemon, &claims.device_id));
            for (manager.entries) |entry| {
                if (entry.len != 0) try std.testing.expectEqual(@as(i64, 0), entry.deadline_ms);
            }
            daemon.unavailable = false;
            try manager.reap(allocator, io, &daemon);
        } else try manager.closeAll(allocator, io, &daemon);
    }
    try std.testing.expectEqual(@as(usize, 3), daemon.closes);
    for (manager.entries) |entry| try std.testing.expectEqual(@as(usize, 0), entry.len);
}

test "push RPC forwarding binds every operation to the authenticated device" {
    const FakeDaemon = struct {
        pub fn callRaw(_: *@This(), raw: []const u8) !struct { json: []u8 } {
            return .{ .json = try std.testing.allocator.dupe(u8, raw) };
        }
    };
    const a = std.testing.allocator;
    var manager: Manager = .{};
    var daemon: FakeDaemon = .{};
    const claims: auth.PairClaims = .{ .device_id = @splat('a'), .scope_mask = access.scopeBit(.device_write), .deadline_ms = auth.nowMillis(std.testing.io) + 60000 };
    for ([_][]const u8{ "device.push.register", "device.push.unregister", "device.push.test", access.METHOD_DEVICE_SELF_GET, access.METHOD_DEVICE_SELF_REVOKE, access.METHOD_DEVICE_CLIENT_INFO_REPORT, access.METHOD_PEER_INTRODUCE_STATUS, access.METHOD_PEER_INTRODUCE_GRANT, access.METHOD_PEER_INTRODUCE_ACCEPT }) |method| {
        const raw = try std.json.Stringify.valueAlloc(a, .{ .id = 1, .method = method, .params = .{ .device_id = "forged-other-phone", .platform = "android", .send_token = "fixture", .public_key = "fixture" } }, .{});
        defer a.free(raw);
        const forwarded = try manager.forward(a, std.testing.io, claims, raw, &daemon);
        defer a.free(forwarded);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, forwarded, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(&claims.device_id, parsed.value.object.get("params").?.object.get("device_id").?.string);
        try std.testing.expectEqualStrings(method, parsed.value.object.get("method").?.string);
    }
    const no_params = try manager.forward(a, std.testing.io, claims, "{\"id\":1,\"method\":\"device.push.unregister\"}", &daemon);
    defer a.free(no_params);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, no_params, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(&claims.device_id, parsed.value.object.get("params").?.object.get("device_id").?.string);
}

test "paired execution clamps defaults and elevated modes with durable notices and shell approval" {
    const FakeDaemon = struct {
        cap: ?access.AccessMode = .supervised,
        notices: usize = 0,
        executions: usize = 0,
        fail_notice: bool = false,
        missing_thread_once: bool = true,
        reject_device: bool = false,
        last_notice: [128]u8 = @splat(0),
        last_notice_len: usize = 0,
        pub fn callRaw(self: *@This(), raw: []const u8) !struct { json: []u8 } {
            const a = std.testing.allocator;
            var parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
            defer parsed.deinit();
            const root = parsed.value.object;
            const method = root.get("method").?.string;
            const params = root.get("params").?.object;
            if (std.mem.eql(u8, method, access.METHOD_DAEMON_DEVICE_AUTHORIZE)) {
                try std.testing.expectEqualStrings(&@as([32]u8, @splat('a')), params.get("device_id").?.string);
                if (self.reject_device) return .{ .json = try a.dupe(u8, "{\"error\":{\"code\":\"authentication_rejected\"}}") };
                return .{ .json = try std.json.Stringify.valueAlloc(a, .{ .result = .{ .access_protocol_version = 1, .device_id = &@as([32]u8, @splat('a')), .scopes = params.get("required_scopes").?, .max_access_mode = self.cap } }, .{}) };
            }
            if (std.mem.eql(u8, method, "daemon.client.register")) return .{ .json = try a.dupe(u8, "{\"result\":{\"client_id\":\"fixture\"}}") };
            if (std.mem.eql(u8, method, "chat.message.append")) {
                self.notices += 1;
                const key = params.get("message").?.object.get("message_id").?.string;
                self.last_notice_len = key.len;
                @memcpy(self.last_notice[0..key.len], key);
                if (self.missing_thread_once) {
                    self.missing_thread_once = false;
                    return .{ .json = try a.dupe(u8, "{\"error\":{\"code\":\"resource_not_found\"}}") };
                }
                try std.testing.expectEqualStrings("fixture", params.get("mutation").?.object.get("client_id").?.string);
                try std.testing.expectEqualStrings("system", params.get("message").?.object.get("role").?.string);
                try std.testing.expectEqualStrings(ACCESS_CAP_NOTICE, params.get("message").?.object.get("body").?.string);
                return .{ .json = try a.dupe(u8, if (self.fail_notice) "{\"error\":{\"code\":\"store_unavailable\"}}" else "{\"result\":{\"applied\":true}}") };
            }
            self.executions += 1;
            return .{ .json = try a.dupe(u8, raw) };
        }
    };
    const a = std.testing.allocator;
    const claims: auth.PairClaims = .{ .device_id = @splat('a'), .scope_mask = 0xffff, .deadline_ms = auth.nowMillis(std.testing.io) + 60000 };
    var manager: Manager = .{};
    var daemon: FakeDaemon = .{};
    for ([_][]const u8{ "", ",\"access_mode\":null", ",\"access_mode\":\"full_access\"", ",\"access_mode\":\"unknown\"", ",\"access_mode\":42", ",\"access_mode\":\"supervised\"" }, 0..) |mode, index| {
        const raw = try std.fmt.allocPrint(a, "{{\"id\":1,\"method\":\"chat.turn.start\",\"params\":{{\"workspace_id\":\"ws\",\"local_thread_id\":\"thread\",\"turn_id\":\"turn-{d}\"{s}}}}}", .{ index, mode });
        defer a.free(raw);
        const forwarded = try manager.forward(a, std.testing.io, claims, raw, &daemon);
        defer a.free(forwarded);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, forwarded, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("supervised", parsed.value.object.get("params").?.object.get("access_mode").?.string);
    }
    try std.testing.expectEqual(@as(usize, 6), daemon.notices);
    try std.testing.expectEqual(@as(usize, 6), daemon.executions);
    for ([_]bool{ false, true }) |confirmed| {
        const raw = try std.json.Stringify.valueAlloc(a, .{ .id = 2, .method = "chat.shell.run", .params = .{ .workspace_id = "ws", .local_thread_id = "thread", .command = "pwd", .confirmed = confirmed } }, .{});
        defer a.free(raw);
        const response = try manager.forward(a, std.testing.io, claims, raw, &daemon);
        defer a.free(response);
        if (!confirmed) try std.testing.expect(std.mem.indexOf(u8, response, "confirmation_required") != null);
    }
    try std.testing.expectEqual(@as(usize, 7), daemon.executions);
    const raw = "{\"id\":3,\"method\":\"chat.turn.start\",\"params\":{\"workspace_id\":\"ws\",\"local_thread_id\":\"thread\",\"turn_id\":\"last\",\"access_mode\":\"full_access\"}}";
    daemon.fail_notice = true;
    const failed = try manager.forward(a, std.testing.io, claims, raw, &daemon);
    defer a.free(failed);
    try std.testing.expect(std.mem.indexOf(u8, failed, "store_unavailable") != null);
    try std.testing.expectEqual(@as(usize, 8), daemon.executions);
    const failed_key = daemon.last_notice;
    const failed_key_len = daemon.last_notice_len;
    daemon.fail_notice = false;
    const repaired = try manager.forward(a, std.testing.io, claims, raw, &daemon);
    defer a.free(repaired);
    try std.testing.expectEqualStrings(failed_key[0..failed_key_len], daemon.last_notice[0..daemon.last_notice_len]);
    daemon.reject_device = true;
    const rejected = try manager.forward(a, std.testing.io, claims, raw, &daemon);
    defer a.free(rejected);
    try std.testing.expect(std.mem.indexOf(u8, rejected, "authentication_rejected") != null);
    try std.testing.expectEqual(@as(usize, 9), daemon.executions);
    daemon.reject_device = false;
    daemon.cap = null;
    const uncapped = try manager.forward(a, std.testing.io, claims, raw, &daemon);
    defer a.free(uncapped);
    var uncapped_parsed = try std.json.parseFromSlice(std.json.Value, a, uncapped, .{});
    defer uncapped_parsed.deinit();
    const uncapped_params = uncapped_parsed.value.object.get("params").?.object;
    try std.testing.expectEqualStrings("full_access", uncapped_params.get("access_mode").?.string);
    try std.testing.expectEqualStrings(&claims.device_id, uncapped_params.get(GATEWAY_ACTOR_FIELD).?.object.get("device_id").?.string);
    try std.testing.expectEqual(@as(usize, 10), daemon.executions);

    daemon.cap = .supervised;
    const notices = daemon.notices;
    for ([_][]const u8{ ",\"access_mode\":\"full_access\"", ",\"access_mode\":\"supervised\"", "" }) |mode| {
        const slash = try std.fmt.allocPrint(a, "{{\"id\":4,\"method\":\"provider.slash.run\",\"params\":{{\"provider\":\"codex\",\"command\":\"goal\"{s}}}}}", .{mode});
        defer a.free(slash);
        const forwarded = try manager.forward(a, std.testing.io, claims, slash, &daemon);
        defer a.free(forwarded);
        try std.testing.expect(std.mem.indexOf(u8, forwarded, "\"goal\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, forwarded, "\"access_mode\":\"supervised\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, forwarded, "full_access") == null);
    }
    try std.testing.expectEqual(@as(usize, 13), daemon.executions);
    try std.testing.expectEqual(notices, daemon.notices);
}

test "gateway stamps _gateway_actor on mutating chat RPCs and strips spoofed values" {
    const FakeDaemon = struct {
        pub fn callRaw(_: *@This(), raw: []const u8) !@import("daemon.zig").CallResult {
            var request = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, raw, .{});
            defer request.deinit();
            const method = request.value.object.get("method").?.string;
            if (std.mem.eql(u8, method, access.METHOD_DAEMON_DEVICE_AUTHORIZE)) {
                return .{ .json = try std.json.Stringify.valueAlloc(std.testing.allocator, .{
                    .result = access.DeviceAuthorizationResult{
                        .access_protocol_version = access.ACCESS_PROTOCOL_VERSION,
                        .device_id = request.value.object.get("params").?.object.get("device_id").?.string,
                        .scopes = &.{"chat:write"},
                        .max_access_mode = null,
                    },
                }, .{}) };
            }
            return .{ .json = try std.testing.allocator.dupe(u8, raw) };
        }
    };
    const a = std.testing.allocator;
    const claims: auth.PairClaims = .{ .device_id = @splat('d'), .scope_mask = 0xffff, .deadline_ms = auth.nowMillis(std.testing.io) + 60000 };
    var manager: Manager = .{};
    var daemon: FakeDaemon = .{};

    // Spoofed _gateway_actor on chat.turn.start is overwritten with authenticated device_id.
    const spoofed_start =
        \\{"id":1,"method":"chat.turn.start","params":{"workspace_id":"ws","local_thread_id":"t","turn_id":"x","_gateway_actor":{"device_id":"spoofed"}}}
    ;
    const out_start = try manager.forward(a, std.testing.io, claims, spoofed_start, &daemon);
    defer a.free(out_start);
    var parsed_start = try std.json.parseFromSlice(std.json.Value, a, out_start, .{});
    defer parsed_start.deinit();
    try std.testing.expectEqualStrings(
        &claims.device_id,
        parsed_start.value.object.get("params").?.object.get(GATEWAY_ACTOR_FIELD).?.object.get("device_id").?.string,
    );

    const answer =
        \\{"id":3,"method":"chat.question.answer","params":{"id":"card","answers":[{"id":"q","selected":["yes"]}]}}
    ;
    const out_answer = try manager.forward(a, std.testing.io, claims, answer, &daemon);
    defer a.free(out_answer);
    var parsed_answer = try std.json.parseFromSlice(std.json.Value, a, out_answer, .{});
    defer parsed_answer.deinit();
    const params = parsed_answer.value.object.get("params").?.object;
    try std.testing.expectEqualStrings(&claims.device_id, params.get(GATEWAY_ACTOR_FIELD).?.object.get("device_id").?.string);
    try std.testing.expectEqualStrings("card", params.get("id").?.string);

    const reply =
        \\{"id":4,"method":"chat.turn.mid_task_reply","params":{"turn_id":"x","prompt":"Status?","steer_id":"q","_gateway_actor":{"device_id":"spoofed"}}}
    ;
    const out_reply = try manager.forward(a, std.testing.io, claims, reply, &daemon);
    defer a.free(out_reply);
    var parsed_reply = try std.json.parseFromSlice(std.json.Value, a, out_reply, .{});
    defer parsed_reply.deinit();
    try std.testing.expectEqualStrings(&claims.device_id, parsed_reply.value.object.get("params").?.object.get(GATEWAY_ACTOR_FIELD).?.object.get("device_id").?.string);

    // On a read it is overwritten as well: a list may start an agent in a folder.
    const spoofed_read =
        \\{"id":2,"method":"workspace.list","params":{"_gateway_actor":{"device_id":"spoofed"}}}
    ;
    const out_read = try manager.forward(a, std.testing.io, claims, spoofed_read, &daemon);
    defer a.free(out_read);
    var parsed_read = try std.json.parseFromSlice(std.json.Value, a, out_read, .{});
    defer parsed_read.deinit();
    try std.testing.expectEqualStrings(&claims.device_id, parsed_read.value.object.get("params").?.object.get(GATEWAY_ACTOR_FIELD).?.object.get("device_id").?.string);
}

test "every forwarded call names its device, and an older daemon gets nothing the table refuses" {
    const Echo = struct {
        calls: usize = 0,
        pub fn callRaw(self: *@This(), raw: []const u8) !@import("daemon.zig").CallResult {
            self.calls += 1;
            if (std.mem.indexOf(u8, raw, "daemon.client.register") != null) return .{ .json = try std.testing.allocator.dupe(u8, "{\"result\":{\"client_id\":\"c\"}}") };
            // The gateway's own note that it lowered a message's level.
            if (std.mem.indexOf(u8, raw, "access-cap:") != null) return .{ .json = try std.testing.allocator.dupe(u8, "{\"result\":{}}") };
            return .{ .json = try std.testing.allocator.dupe(u8, raw) };
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const claims: auth.PairClaims = .{ .device_id = @splat('e'), .scope_mask = 0xffff, .deadline_ms = auth.nowMillis(std.testing.io) + 60000 };
    var manager: Manager = .{};
    var daemon: Echo = .{};
    for (access.PAIRED_RPC_METHODS) |entry| {
        errdefer std.debug.print("method: {s}\n", .{entry.method});
        // The gateway answers this one itself.
        if (std.mem.eql(u8, entry.method, "daemon.client.register")) continue;
        for ([_][]const u8{ "", ",\"params\":null", ",\"params\":[]", ",\"params\":{\"_gateway_actor\":{\"device_id\":\"spoofed\"}}" }) |params| {
            const raw = try std.fmt.allocPrint(arena, "{{\"id\":1,\"method\":\"{s}\"{s}}}", .{ entry.method, params });
            const sent = try manager.forwardWithPolicy(std.testing.allocator, std.testing.io, claims, raw, &daemon, .{});
            defer std.testing.allocator.free(sent);
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, sent, .{});
            try std.testing.expectEqualStrings(&claims.device_id, parsed.object.get("params").?.object.get(GATEWAY_ACTOR_FIELD).?.object.get("device_id").?.string);
        }
        const before = daemon.calls;
        const listed = try manager.forwardWithPolicy(std.testing.allocator, std.testing.io, claims, try std.fmt.allocPrint(arena, "{{\"id\":1,\"method\":\"{s}\",\"params\":[1]}}", .{entry.method}), &daemon, .{});
        defer std.testing.allocator.free(listed);
        try std.testing.expectEqual(before, daemon.calls);

        const old = try manager.forwardWithPolicy(std.testing.allocator, std.testing.io, claims, try std.fmt.allocPrint(arena, "{{\"id\":1,\"method\":\"{s}\",\"params\":{{\"workspace_id\":\"w\",\"local_thread_id\":\"t\"}}}}", .{entry.method}), &daemon, .{ .max_access_mode = .supervised, .daemon_limits = false });
        defer std.testing.allocator.free(old);
        const refused = access.refusedForLimited(entry.method, .null);
        try std.testing.expectEqual(refused, std.mem.indexOf(u8, old, access.LIMITED_REFUSAL) != null);
        // All else works: the old daemon may run on for days. A shell command
        // is asked about first, as ever.
        if (!std.mem.eql(u8, entry.method, "chat.shell.run")) try std.testing.expectEqual(refused, std.mem.indexOf(u8, old, "\"error\"") != null);
        try std.testing.expectEqual(refused, daemon.calls == before);
    }
}

test "in front of an older daemon the gateway checks what it can tell itself, and the rest works as before" {
    const Old = struct {
        /// The level of the chat asked for; null when it isn't there.
        level: ?[]const u8 = null,
        last: [2048]u8 = undefined,
        len: usize = 0,
        pub fn callRaw(self: *@This(), raw: []const u8) !@import("daemon.zig").CallResult {
            const a = std.testing.allocator;
            if (std.mem.indexOf(u8, raw, "daemon.client.register") != null) return .{ .json = try a.dupe(u8, "{\"result\":{\"client_id\":\"c\"}}") };
            if (std.mem.indexOf(u8, raw, "access-cap:") != null) return .{ .json = try a.dupe(u8, "{\"result\":{}}") };
            if (std.mem.indexOf(u8, raw, "\"chat.thread.get\"") != null) {
                try std.testing.expect(std.mem.indexOf(u8, raw, "\"local_thread_id\":\"written\"") != null);
                const level = self.level orelse return .{ .json = try a.dupe(u8, "{\"error\":{\"code\":\"resource_not_found\"}}") };
                return .{ .json = try std.fmt.allocPrint(a, "{{\"result\":{{\"thread\":{{\"access_mode\":{s}}}}}}}", .{level}) };
            }
            self.len = raw.len;
            @memcpy(self.last[0..raw.len], raw);
            return .{ .json = try a.dupe(u8, "{\"result\":{}}") };
        }
    };
    const a = std.testing.allocator;
    const claims: auth.PairClaims = .{ .device_id = @splat('f'), .scope_mask = 0xffff, .deadline_ms = auth.nowMillis(std.testing.io) + 60000 };
    var manager: Manager = .{};
    const Case = struct {
        method: []const u8,
        params: []const u8,
        level: ?[]const u8 = null,
        /// The refusal, or null when the call goes on.
        says: ?[]const u8 = null,
        /// What the daemon gets and what it doesn't.
        with: []const u8 = "",
        without: []const u8 = "\"nothing of the kind\"",
    };
    const full = "\"access_mode\":\"full_access\"";
    const supervised = "\"access_mode\":\"supervised\"";
    for ([_]Case{
        .{ .method = "chat.turn.start", .params = "{\"workspace_id\":\"w\",\"local_thread_id\":\"t\",\"turn_id\":\"x\",\"parent_thread_id\":\"boss\",\"access_mode\":\"full_access\"}", .with = supervised, .without = "boss" },
        .{ .method = "chat.turn.start", .params = "{\"workspace_id\":\"w\",\"local_thread_id\":\"t\",\"turn_id\":\"x\",\"_verde_delivery\":true,\"access_mode\":\"supervised\"}", .with = supervised, .without = "_verde_delivery" },
        .{ .method = "chat.turn.start", .params = "{\"workspace_id\":\"w\",\"local_thread_id\":\"t\",\"turn_id\":\"schedule:x\"}", .says = access.LIMITED_RESERVED_ID },
        .{ .method = "chat.turn.start", .params = "{\"workspace_id\":\"w\",\"local_thread_id\":\"t\",\"turn_id\":\"decision:x\"}", .with = supervised },
        .{ .method = "chat.followup", .params = "{\"steer_id\":\"child-event:x\"}", .says = access.LIMITED_RESERVED_ID },
        .{ .method = "chat.turn.steer", .params = "{\"turn_id\":\"x\",\"steer_id\":\"s\",\"automatic\":true}", .with = "\"steer_id\":\"s\"", .without = "automatic" },
        .{ .method = "provider.slash.run", .params = "{\"provider\":\"codex\",\"command\":\"goal\",\"access_mode\":\"full_access\"}", .with = supervised, .without = full },
        .{ .method = "provider.slash.run", .params = "{\"provider\":\"codex\",\"command\":\"shell\"}", .says = access.LIMITED_SHELL },
        // An agent that never asks, by its name in the call.
        .{ .method = "chat.turn.start", .params = "{\"workspace_id\":\"w\",\"local_thread_id\":\"t\",\"turn_id\":\"x\",\"provider\":\"pi\"}", .says = "Verde can't make Pi ask before it acts, so this device can't use it." },
        .{ .method = "chat.turn.start", .params = "{\"workspace_id\":\"w\",\"local_thread_id\":\"t\",\"turn_id\":\"x\",\"provider\":\"custom_acp\"}", .says = "Verde can't make this agent ask before it acts, so this device can't use it." },
        .{ .method = "chat.turn.start", .params = "{\"workspace_id\":\"w\",\"local_thread_id\":\"t\",\"turn_id\":\"x\",\"provider\":\"opencode\"}", .with = supervised },
        .{ .method = "provider.slash.run", .params = "{\"provider\":\"pi\",\"command\":\"compact\"}", .says = "Verde can't make Pi ask before it acts, so this device can't use it." },
        .{ .method = "chat.turn.approve", .params = "{\"turn_id\":\"x\",\"call_id\":\"c\",\"decision\":\"approve\"}", .with = "\"approve\"" },
        .{ .method = "chat.turn.approve", .params = "{\"turn_id\":\"x\",\"call_id\":\"c\",\"decision\":\"approve\",\"answered_by\":\"agent\"}", .says = access.LIMITED_AGENT_ANSWER },
        // An agent stays one, whatever becomes of its token.
        .{ .method = "chat.turn.approve", .params = "{\"turn_id\":\"x\",\"call_id\":\"c\",\"caller_token\":\"k\"}", .with = "\"via_agent\":true", .without = "caller_token" },
        .{ .method = "chat.turn.cancel", .params = "{\"turn_id\":\"x\"}", .with = "\"x\"" },
        // A turn that Verde started.
        .{ .method = "chat.turn.approve", .params = "{\"turn_id\":\"schedule:x\",\"call_id\":\"c\"}", .with = "schedule:x" },
        .{ .method = "chat.turn.cancel", .params = "{\"turn_id\":\"child-event:x\"}", .with = "child-event:x" },
        .{ .method = "chat.question.answer", .params = "{\"id\":\"q\",\"answers\":[]}", .with = "\"q\"" },
        .{ .method = "workspace.files.write", .params = "{\"workspace_id\":\"w\",\"root\":\"home\",\"path\":\"notes.md\",\"content\":\"y\"}", .with = "notes.md" },
        .{ .method = "git.changes.push", .params = "{\"workspace_id\":\"w\"}", .with = "\"w\"" },
        .{ .method = "schedule.update", .params = "{\"id\":\"s\",\"enabled\":true}", .says = access.LIMITED_REFUSAL },
        .{ .method = "schedule.update", .params = "{\"id\":\"s\",\"enabled\":false,\"prompt\":\"other\"}", .with = "\"enabled\":false", .without = "other" },
        // The chat that is written counts, not one named beside it.
        .{ .method = "chat.thread.upsert", .level = "\"supervised\"", .params = "{\"workspace_id\":\"w\",\"local_thread_id\":\"other\",\"thread\":{\"local_thread_id\":\"written\",\"access_mode\":\"full_access\"}}", .says = access.LIMITED_RAISE },
        .{ .method = "chat.thread.upsert", .level = "\"supervised\"", .params = "{\"workspace_id\":\"w\",\"thread\":{\"local_thread_id\":\"written\",\"title\":\"T\"}}", .with = supervised },
        .{ .method = "chat.thread.upsert", .level = "\"supervised\"", .params = "{\"workspace_id\":\"w\",\"thread\":{\"local_thread_id\":\"written\",\"access_mode\":\"supervised\"}}", .with = supervised },
        .{ .method = "chat.thread.upsert", .level = "\"full_access\"", .params = "{\"workspace_id\":\"w\",\"thread\":{\"local_thread_id\":\"written\",\"access_mode\":\"full_access\"}}", .with = full },
        .{ .method = "chat.thread.upsert", .level = "null", .params = "{\"workspace_id\":\"w\",\"thread\":{\"local_thread_id\":\"written\",\"title\":\"T\"}}", .with = "\"T\"", .without = supervised },
        .{ .method = "chat.thread.upsert", .params = "{\"workspace_id\":\"w\",\"thread\":{\"local_thread_id\":\"written\",\"access_mode\":\"full_access\"}}", .with = full },
    }, 0..) |case, index| {
        errdefer std.debug.print("case {d}: {s}\n", .{ index, case.method });
        var daemon: Old = .{ .level = case.level };
        const raw = try std.fmt.allocPrint(a, "{{\"id\":1,\"method\":\"{s}\",\"params\":{s}}}", .{ case.method, case.params });
        defer a.free(raw);
        const answer = try manager.forwardWithPolicy(a, std.testing.io, claims, raw, &daemon, .{ .max_access_mode = .supervised, .daemon_limits = false });
        defer a.free(answer);
        const got = daemon.last[0..daemon.len];
        if (case.says) |text| {
            try std.testing.expect(std.mem.indexOf(u8, answer, text) != null and std.mem.indexOf(u8, answer, access.LIMITED_REFUSAL_CODE) != null);
            try std.testing.expectEqual(@as(usize, 0), got.len);
            continue;
        }
        try std.testing.expect(std.mem.indexOf(u8, answer, "\"error\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, got, case.with) != null);
        try std.testing.expect(std.mem.indexOf(u8, got, case.without) == null);

        // A device without a limit is none of the gateway's business.
        const free = try manager.forwardWithPolicy(a, std.testing.io, claims, raw, &daemon, .{ .daemon_limits = false });
        defer a.free(free);
        try std.testing.expect(std.mem.indexOf(u8, free, "\"error\"") == null);
    }
}
