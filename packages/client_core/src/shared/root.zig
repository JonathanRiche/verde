//! Shared, transport-neutral remote client logic. Platform adapters own IO.

pub const connection = @import("connection.zig");
pub const pin_controller = @import("pin_controller.zig");
pub const thread_binding = @import("thread_binding.zig");
pub const transcript_apply = @import("transcript_apply.zig");
pub const profile = @import("profile.zig");
pub const pair_client = @import("pair_client.zig");
pub const threads = @import("threads.zig");
pub const slash_commands = @import("slash_commands.zig");
pub const selection_prompt = @import("selection_prompt.zig");
pub const diff_comment = @import("diff_comment.zig");
pub const repo_identity = @import("repo_identity.zig");
pub const issue_context = @import("issue_context.zig");
pub const file_citation = @import("file_citation.zig");
pub const mentions = @import("mentions.zig");
pub const skill_use = @import("skill_use.zig");

test {
    _ = connection;
    _ = pin_controller;
    _ = thread_binding;
    _ = transcript_apply;
    _ = profile;
    _ = pair_client;
    _ = threads;
    _ = slash_commands;
    _ = selection_prompt;
    _ = diff_comment;
    _ = repo_identity;
    _ = issue_context;
    _ = file_citation;
    _ = mentions;
    _ = skill_use;
}
