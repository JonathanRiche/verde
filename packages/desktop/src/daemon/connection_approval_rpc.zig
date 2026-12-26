//! The wire side of `connection_approvals.zig`: list, open and decide, for the
//! person at this computer only.
//!
//! No MCP tool, CLI command, live control route, remote-host or web allow
//! list, or paired-device scope may reach these methods. Three things hold:
//!
//! - a request may carry nothing but the fields listed here. An agent mark, a
//!   caller token, a chat key, a gateway's `target` or `_gateway_actor`, and
//!   any mark added later is refused for being there, whatever its value.
//!   Gateways since v0.1.113 name a `target`, so one that does not know this
//!   family yet is refused too. Up to v0.1.112 they forward a request as it
//!   comes, which cannot be told from the desktop app: such a gateway must not
//!   run next to a daemon that has connections;
//! - the gateway blocks the whole method prefix before forwarding;
//! - a test below reads the source tree and fails when another file names the
//!   methods or starts to forward requests as they come.
//!
//! What this cannot stop: a program on the local socket that leaves all marks
//! out looks exactly like the desktop app. Release 1 keeps agents that use
//! Verde's tools away from approvals, not a program that poses as the app.

const std = @import("std");
const headless = @import("headless");
const approvals_mod = @import("connection_approvals.zig");

const protocol = headless.protocol;
const Value = std.json.Value;

pub const wire = headless.connection_approval_protocol;
pub const isMethod = wire.isMethod;

pub const ERR_ACCESS_DENIED: []const u8 = "access_denied";
pub const REFUSAL: []const u8 = "Connection approvals can only be read or answered by the user, in Verde on this computer.";

const ENVELOPE_FIELDS = [_][]const u8{ "id", "method", "params" };

pub const Refused = struct { code: []const u8, message: []const u8 };

pub const Reply = union(enum) {
    list: struct { items: []const approvals_mod.Item },
    card: approvals_mod.Card,
    decided: struct { id: []const u8, state: approvals_mod.State },
    refused: Refused,
};

/// Answers one request envelope. `arena` holds the reply's strings.
pub fn answer(approvals: approvals_mod.Approvals, arena: std.mem.Allocator, envelope: Value) Reply {
    const denied: Reply = .{ .refused = .{ .code = ERR_ACCESS_DENIED, .message = REFUSAL } };
    if (envelope != .object or !onlyFields(envelope.object, &ENVELOPE_FIELDS)) return denied;
    const method = textField(envelope.object, "method") orelse return denied;
    const params = envelope.object.get("params") orelse Value.null;
    if (std.mem.eql(u8, method, wire.METHOD_LIST)) {
        const empty = switch (params) {
            .null => true,
            // Zig's empty tuple encodes as [].
            .array => |items| items.items.len == 0,
            .object => |object| object.count() == 0,
            else => false,
        };
        if (!empty) return denied;
        const items = approvals.list(arena) catch |err| return refusal(err);
        return .{ .list = .{ .items = items } };
    }
    if (params != .object) return denied;
    const fields = params.object;
    if (std.mem.eql(u8, method, wire.METHOD_GET)) {
        if (!onlyFields(fields, &.{"id"})) return denied;
        const id = textField(fields, "id") orelse return malformed();
        return .{ .card = approvals.get(arena, id) catch |err| return refusal(err) };
    }
    if (std.mem.eql(u8, method, wire.METHOD_DECIDE)) {
        if (!onlyFields(fields, &.{ "id", "digest", "decision" })) return denied;
        const id = textField(fields, "id") orelse return malformed();
        const digest = textField(fields, "digest") orelse return malformed();
        const decision = std.meta.stringToEnum(approvals_mod.Decision, textField(fields, "decision") orelse return malformed()) orelse return malformed();
        const state = approvals.decide(id, digest, decision) catch |err| return refusal(err);
        return .{ .decided = .{ .id = id, .state = state } };
    }
    return .{ .refused = .{ .code = "method_not_found", .message = "unknown method" } };
}

fn onlyFields(object: std.json.ObjectMap, allowed: []const []const u8) bool {
    for (object.keys()) |key| {
        for (allowed) |name| {
            if (std.mem.eql(u8, key, name)) break;
        } else return false;
    }
    return true;
}

fn textField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn malformed() Reply {
    return .{ .refused = .{ .code = protocol.ERR_INVALID_PARAMS, .message = "invalid approval params" } };
}

fn refusal(err: approvals_mod.Error) Reply {
    return .{ .refused = .{
        .code = switch (err) {
            error.InvalidRequest, error.RequestTooLarge => protocol.ERR_INVALID_PARAMS,
            error.NotFound => "resource_not_found",
            error.DigestMismatch => "digest_mismatch",
            error.StoreUnavailable, error.OutOfMemory => "store_unavailable",
            error.TooManyWaiting,
            error.TooManyRequests,
            error.DeniedBefore,
            error.NotPending,
            error.NotApproved,
            error.NoLongerAllowed,
            error.CheckFailed,
            error.NotRunning,
            => protocol.ERR_INVALID_STATE,
        },
        .message = approvals_mod.describe(err),
    } };
}

const testing = std.testing;

test "allow lists of remote hosts and the web runtime leave approvals out" {
    for (wire.METHODS) |method| {
        try testing.expect(!@import("remote_hosts.zig").isAllowedRpc(method));
        try testing.expect(!@import("../web_runtime.zig").allowedMethod(method));
        try testing.expectEqual(null, headless.access_protocol.requiredScopeMaskForRpc(method));
    }
}

/// Files that may name the approval methods or modules. Every other mention is
/// a possible route for an agent: read the module doc before adding one.
const MAY_NAME = [_][]const u8{
    "headless/src/connection_approval_protocol.zig",
    "headless/src/root.zig",
    "web_app/src/http.zig", // blocks them
    "desktop/src/daemon_main.zig", // test registration
    "desktop/src/daemon/store.zig", // creates the tables
    "desktop/src/daemon/connection_approvals.zig",
    "desktop/src/daemon/connection_approvals_test.zig",
    "desktop/src/daemon/connection_approval_rpc.zig",
    "desktop/src/daemon/connection_approval_text.zig",
    "desktop/src/daemon/chat_origins.zig", // says who asks, in their types
    "desktop/src/terminal/sessionizer.zig", // answers them
};
const NAMES = [_][]const u8{ "connection.approval", "connection_approval", "connectionApproval", "ConnectionApproval" };

/// Files that send request bytes to a daemon without choosing the method.
const MAY_FORWARD = [_][]const u8{
    "desktop/src/client_info_it.zig",
    "desktop/src/daemon/client.zig",
    "desktop/src/daemon/connection_approval_rpc.zig", // this list
    "desktop/src/remote_hosts_it.zig",
    "desktop/src/terminal/sessionizer.zig",
    "web_app/src/daemon.zig",
    "web_app/src/http.zig",
    "web_app/src/paired_clients.zig", // only after the paired policy
};
const FORWARDERS = [_][]const u8{ "callRaw(", "sendRequestJsonAlloc" };
/// How a command or tool would take a method name from its caller.
const METHOD_INPUTS = [_][]const u8{ "arg(arguments, \"method\")", "\"--method\"", "\"--rpc\"" };
const AGENT_FACING = [_][]const u8{ "desktop/src/cli/", "desktop/src/mcp/", "desktop/src/ipc/" };

const SOURCE_EXTENSIONS = [_][]const u8{ ".zig", ".ts", ".tsx", ".js", ".mjs", ".kt", ".swift", ".rs", ".sh" };
const SKIPPED_DIRS = [_][]const u8{ "node_modules", "zig-pkg", "zig-out", "build", "dist", "target", "vendor", "Pods" };

test "no other source file names the approval methods or forwards raw requests" {
    const io = testing.io;
    const allocator = testing.allocator;
    var packages = try openPackages(io);
    defer packages.close(io);
    var walker = try packages.walkSelectively(allocator);
    defer walker.deinit();
    var seen: usize = 0;
    var named: usize = 0;
    var failed = false;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (entry.basename[0] != '.' and !contains(&SKIPPED_DIRS, entry.basename)) try walker.enter(io, entry);
            continue;
        }
        if (entry.kind != .file or !contains(&SOURCE_EXTENSIONS, std.fs.path.extension(entry.basename))) continue;
        const source = try packages.readFileAlloc(io, entry.path, allocator, .limited(16 * 1024 * 1024));
        defer allocator.free(source);
        const path = try allocator.dupe(u8, entry.path);
        defer allocator.free(path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        seen += 1;
        // The module that marks hidden characters serves every approval and
        // reaches no method.
        const names = try std.mem.replaceOwned(u8, allocator, source, "connection_approval_text", "");
        defer allocator.free(names);
        if (mentions(names, &NAMES)) {
            named += 1;
            if (!contains(&MAY_NAME, path)) {
                std.debug.print("\n{s} names a connection approval method; agents must not reach them\n", .{path});
                failed = true;
            }
        }
        if (mentions(source, &FORWARDERS) and !contains(&MAY_FORWARD, path)) {
            std.debug.print("\n{s} forwards raw daemon requests; check that it cannot carry a connection approval\n", .{path});
            failed = true;
        }
        if (mentions(source, &METHOD_INPUTS) and agentFacing(path)) {
            std.debug.print("\n{s} takes a method name from its caller; check that it cannot carry a connection approval\n", .{path});
            failed = true;
        }
        if (std.mem.eql(u8, path, "web_app/src/http.zig")) {
            // The gateway's two generic doors, HTTP and WebSocket. A third one
            // needs its own block.
            try testing.expectEqual(2, std.mem.count(u8, source, "daemon.callRaw(trimmed)"));
            try testing.expectEqual(2, std.mem.count(u8, source, "if (blockedRpcMethod(parsed.request.method))"));
        }
    }
    try testing.expect(!failed);
    // The scan really read the tree.
    try testing.expect(seen > 300);
    try testing.expect(named >= 8);
}

fn mentions(source: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| if (std.mem.indexOf(u8, source, needle) != null) return true;
    return false;
}

fn agentFacing(path: []const u8) bool {
    for (AGENT_FACING) |prefix| if (std.mem.startsWith(u8, path, prefix)) return true;
    return false;
}

fn contains(items: []const []const u8, wanted: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, wanted)) return true;
    return false;
}

/// Tests start somewhere below the repository root.
fn openPackages(io: std.Io) !std.Io.Dir {
    var path: []const u8 = "packages";
    const up = [_][]const u8{ "packages", "../packages", "../../packages", "../../../packages", "../../../../packages" };
    for (up) |candidate| {
        path = candidate;
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch continue;
        dir.access(io, "desktop/src/daemon_main.zig", .{}) catch {
            dir.close(io);
            continue;
        };
        return dir;
    }
    return error.SourceTreeNotFound;
}
