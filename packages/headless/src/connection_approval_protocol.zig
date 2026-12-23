//! Method names for the connection approval path, shared by the daemon that
//! answers them and the gateway that must never carry them.
//!
//! These methods are for the person at this computer. Do not add them to an
//! MCP tool, a CLI command, a live control route, a remote-host or web allow
//! list, a paired-device scope or a preset: a source scan in
//! `daemon/connection_approval_rpc.zig` fails when another file names them.

const std = @import("std");

/// Everything under this prefix is off limits to gateways, including methods
/// added later.
pub const METHOD_PREFIX: []const u8 = "connection.approval.";
pub const METHOD_LIST: []const u8 = METHOD_PREFIX ++ "list";
pub const METHOD_GET: []const u8 = METHOD_PREFIX ++ "get";
pub const METHOD_DECIDE: []const u8 = METHOD_PREFIX ++ "decide";

pub const METHODS = [_][]const u8{ METHOD_LIST, METHOD_GET, METHOD_DECIDE };

pub fn isMethod(method: []const u8) bool {
    return std.mem.startsWith(u8, method, METHOD_PREFIX);
}

test "the whole family is recognised, known or not" {
    for (METHODS) |method| try std.testing.expect(isMethod(method));
    try std.testing.expect(isMethod("connection.approval.added_later"));
    try std.testing.expect(!isMethod("connection.approval"));
    try std.testing.expect(!isMethod("chat.turn.approve"));
}

test "no paired device scope or preset reaches an approval method" {
    const access = @import("access_protocol.zig");
    for (METHODS) |method| {
        try std.testing.expectEqual(null, access.requiredScopeMaskForRpc(method));
        for (access.PAIRED_RPC_METHODS) |entry| try std.testing.expect(!std.mem.eql(u8, entry.method, method));
    }
    for (access.PAIRED_RPC_METHODS) |entry| try std.testing.expect(!isMethod(entry.method));
    // `full` hands out every scope, so an "approve" scope would reach phones
    // the moment it exists. It has to come with its own preset rule.
    try std.testing.expectEqual(access.ALL_SCOPE_NAMES.len, access.PairingPreset.full.scopes().len);
    for (access.ALL_SCOPE_NAMES) |name| try std.testing.expect(std.mem.indexOf(u8, name, "approv") == null);
}
