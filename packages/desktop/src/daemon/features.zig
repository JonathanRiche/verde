//! Optional session-daemon features the desktop gates on.
//!
//! A daemon advertises them in `core.capabilities.runtime_capabilities`. An
//! older daemon that a deferred upgrade keeps running (see
//! `daemon/client.zig` `pendingUpgrade`) lacks them, so the GUI hides or
//! disables their entry points instead of letting calls fail with
//! `method_not_found`. Pure decisions plus one process-wide snapshot that the
//! change-cursor loop publishes; GUI-safe (std and the headless contracts only).

const std = @import("std");
const headless = @import("headless");

const protocol = headless.protocol;

pub const Feature = enum {
    rewind,
    issues,
    pr_checks,
    usage,
    remote_hosts,
    questions,
    interrupted_resume,
    mid_task_reply,
    companion_skills,
    companion_files,
    message_search,
    companion_delegation,
    /// Machines & Usage: `machines.overview` and `usage.overview`.
    fleet,

    pub fn capabilityName(self: Feature) []const u8 {
        return switch (self) {
            .rewind => protocol.CHAT_REWIND_CAPABILITY,
            .issues => protocol.ISSUES_CAPABILITY,
            .pr_checks => protocol.PR_CHECKS_CAPABILITY,
            .usage => protocol.PROVIDERS_USAGE_CAPABILITY,
            .remote_hosts => protocol.COMPANION_REMOTE_HOSTS_CAPABILITY,
            .questions => protocol.CHAT_QUESTIONS_CAPABILITY,
            .interrupted_resume => protocol.CHAT_INTERRUPTED_RESUME_CAPABILITY,
            .mid_task_reply => protocol.CHAT_MID_TASK_REPLY_CAPABILITY,
            .companion_skills => protocol.COMPANION_SKILLS_CAPABILITY,
            .companion_files => protocol.COMPANION_FILES_CAPABILITY,
            .message_search => protocol.CHAT_MESSAGE_SEARCH_CAPABILITY,
            .companion_delegation => protocol.COMPANION_DELEGATION_CAPABILITY,
            .fleet => protocol.FLEET_OVERVIEW_CAPABILITY,
        };
    }

    /// Advertised only while the durable store is attached.
    fn storeBacked(self: Feature) bool {
        return self != .usage and self != .fleet;
    }
};

/// One line shown wherever a gated feature would have been offered, and in
/// place of a raw `method_not_found`. Points at the update notice.
pub const UPDATE_NEEDED_REASON = "Needs the updated background service. It restarts when your terminals and turns finish, or choose Restart now in the update notice.";

/// Present in every daemon's base capability list; its absence means the
/// list was not read (unknown), never "feature missing".
const BASE_MARKER = "core.snapshot.v1";
/// Store-backed marker: absent while the daemon's store is not attached, in
/// which case store-backed features fail for another reason and stay ungated.
const STORE_MARKER = "repositories.manifest.v1";

pub const Availability = struct {
    /// False until a capability list was read: everything is allowed and an
    /// unexpected `method_not_found` is mapped to UPDATE_NEEDED_REASON.
    known: bool = false,
    store: bool = false,
    rewind: bool = false,
    issues: bool = false,
    pr_checks: bool = false,
    usage: bool = false,
    remote_hosts: bool = false,
    questions: bool = false,
    interrupted_resume: bool = false,
    mid_task_reply: bool = false,
    companion_skills: bool = false,
    companion_files: bool = false,
    message_search: bool = false,
    companion_delegation: bool = false,
    fleet: bool = false,

    pub fn fromRuntimeCapabilities(names: []const []const u8) Availability {
        if (!contains(names, BASE_MARKER)) return .{};
        return .{
            .known = true,
            .store = contains(names, STORE_MARKER),
            .rewind = contains(names, Feature.rewind.capabilityName()),
            .issues = contains(names, Feature.issues.capabilityName()),
            .pr_checks = contains(names, Feature.pr_checks.capabilityName()),
            .usage = contains(names, Feature.usage.capabilityName()),
            .remote_hosts = contains(names, Feature.remote_hosts.capabilityName()),
            .questions = contains(names, Feature.questions.capabilityName()),
            .interrupted_resume = contains(names, Feature.interrupted_resume.capabilityName()),
            .mid_task_reply = contains(names, Feature.mid_task_reply.capabilityName()),
            .companion_skills = contains(names, Feature.companion_skills.capabilityName()),
            .companion_files = contains(names, Feature.companion_files.capabilityName()),
            .message_search = contains(names, Feature.message_search.capabilityName()),
            .companion_delegation = contains(names, Feature.companion_delegation.capabilityName()),
            .fleet = contains(names, Feature.fleet.capabilityName()),
        };
    }

    pub fn allows(self: Availability, feature: Feature) bool {
        if (!self.known) return true;
        if (feature.storeBacked() and !self.store) return true;
        return switch (feature) {
            .rewind => self.rewind,
            .issues => self.issues,
            .pr_checks => self.pr_checks,
            .usage => self.usage,
            .remote_hosts => self.remote_hosts,
            .questions => self.questions,
            .interrupted_resume => self.interrupted_resume,
            .mid_task_reply => self.mid_task_reply,
            .companion_skills => self.companion_skills,
            .companion_files => self.companion_files,
            .message_search => self.message_search,
            .companion_delegation => self.companion_delegation,
            .fleet => self.fleet,
        };
    }

    /// Null when the feature may be offered.
    pub fn unavailableReason(self: Availability, feature: Feature) ?[]const u8 {
        return if (self.allows(feature)) null else UPDATE_NEEDED_REASON;
    }

    fn pack(self: Availability) u16 {
        var bits: u16 = 0;
        if (self.known) bits |= 1 << 0;
        if (self.store) bits |= 1 << 1;
        if (self.rewind) bits |= 1 << 2;
        if (self.issues) bits |= 1 << 3;
        if (self.pr_checks) bits |= 1 << 4;
        if (self.usage) bits |= 1 << 5;
        if (self.remote_hosts) bits |= 1 << 6;
        if (self.questions) bits |= 1 << 8;
        if (self.interrupted_resume) bits |= 1 << 7;
        if (self.mid_task_reply) bits |= 1 << 9;
        if (self.companion_skills) bits |= 1 << 10;
        if (self.companion_files) bits |= 1 << 11;
        if (self.message_search) bits |= 1 << 12;
        if (self.companion_delegation) bits |= 1 << 13;
        if (self.fleet) bits |= 1 << 14;
        return bits;
    }

    fn unpack(bits: u16) Availability {
        return .{
            .known = bits & (1 << 0) != 0,
            .store = bits & (1 << 1) != 0,
            .rewind = bits & (1 << 2) != 0,
            .issues = bits & (1 << 3) != 0,
            .pr_checks = bits & (1 << 4) != 0,
            .usage = bits & (1 << 5) != 0,
            .remote_hosts = bits & (1 << 6) != 0,
            .questions = bits & (1 << 8) != 0,
            .interrupted_resume = bits & (1 << 7) != 0,
            .mid_task_reply = bits & (1 << 9) != 0,
            .companion_skills = bits & (1 << 10) != 0,
            .companion_files = bits & (1 << 11) != 0,
            .message_search = bits & (1 << 12) != 0,
            .companion_delegation = bits & (1 << 13) != 0,
            .fleet = bits & (1 << 14) != 0,
        };
    }
};

/// The daemon answered that it does not know the method: it predates it.
pub fn isUnknownMethodCode(code: ?[]const u8) bool {
    const value = code orelse return false;
    return std.mem.eql(u8, value, "method_not_found") or
        std.mem.eql(u8, value, "unknown_method") or
        std.mem.eql(u8, value, "unsupported");
}

var published: std.atomic.Value(u16) = .init(0);

/// Called by the change-cursor loop after reading `core.capabilities`.
/// Returns true when the snapshot changed (the frame should redraw).
pub fn publish(availability: Availability) bool {
    return published.swap(availability.pack(), .acq_rel) != availability.pack();
}

/// Snapshot for the frame thread and controllers.
pub fn current() Availability {
    return Availability.unpack(published.load(.acquire));
}

/// Test isolation for the process-wide snapshot.
pub fn resetForTesting() void {
    published.store(0, .release);
}

fn contains(names: []const []const u8, wanted: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, wanted)) return true;
    return false;
}

test "unknown capabilities allow everything" {
    const unknown: Availability = .{};
    inline for (@typeInfo(Feature).@"enum".field_values) |field_value| {
        try std.testing.expect(unknown.allows(@fromBackingInt(@intCast(field_value))));
    }
    // An empty or unrelated list is "not read", not "nothing supported".
    try std.testing.expect(!Availability.fromRuntimeCapabilities(&.{}).known);
}

test "a protocol 28 daemon lacks rewind, issues, PR checks and usage" {
    // The exact store-attached list v0.1.130 advertises.
    const v0_1_130 = [_][]const u8{
        "rpc.target.v1",       "core.snapshot.v1",          "core.changes.v1",          "chat.turns.v1",
        "pty.raw.v1",          "workspaces.page.v1",        "threads.page.v1",          "messages.page.v1",
        "providers.status.v1", "repositories.compat.v1",    "repositories.manifest.v1", "chat.repository_route.v1",
        "chat.attachments.v1", "chat.attachments.files.v1", "access.pair.v1",           "workspace.directory.v1",
        "device.push.v1",      "access.pair.idempotent.v1", "workspace.attach.v1",
    };
    const old = Availability.fromRuntimeCapabilities(&v0_1_130);
    try std.testing.expect(old.known);
    inline for (@typeInfo(Feature).@"enum".field_values) |field_value| {
        const feature: Feature = @fromBackingInt(@intCast(field_value));
        try std.testing.expect(!old.allows(feature));
        try std.testing.expectEqualStrings(UPDATE_NEEDED_REASON, old.unavailableReason(feature).?);
    }
}

test "the current daemon offers every gated feature" {
    const now = Availability.fromRuntimeCapabilities(&protocol.RUNTIME_CAPABILITY_NAMES);
    inline for (@typeInfo(Feature).@"enum".field_values) |field_value| {
        try std.testing.expect(now.allows(@fromBackingInt(@intCast(field_value))));
    }
    // Without the store only the usage and fleet reads are advertised;
    // store-backed features are
    // not blamed on the daemon version.
    const store_less = Availability.fromRuntimeCapabilities(&protocol.RUNTIME_CAPABILITY_NAMES_BASE);
    try std.testing.expect(store_less.allows(.usage));
    try std.testing.expect(store_less.allows(.fleet));
    try std.testing.expect(store_less.allows(.rewind));
    try std.testing.expect(store_less.allows(.issues));
}

test "published snapshot round-trips and reports changes" {
    resetForTesting();
    defer resetForTesting();
    const now = Availability.fromRuntimeCapabilities(&protocol.RUNTIME_CAPABILITY_NAMES);
    try std.testing.expect(publish(now));
    try std.testing.expect(!publish(now));
    try std.testing.expectEqual(now, current());
}

test "unknown-method codes" {
    try std.testing.expect(isUnknownMethodCode("method_not_found"));
    try std.testing.expect(isUnknownMethodCode("unknown_method"));
    try std.testing.expect(!isUnknownMethodCode("invalid_params"));
    try std.testing.expect(!isUnknownMethodCode(null));
}
