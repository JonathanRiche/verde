//! Issue intake: start work in a chat from a GitHub issue or pull request.
//!
//! The daemon reads issues with the GitHub CLI (`gh`) on its own host, like
//! the pull request flow in git_changes_protocol.zig. Clients never run `gh`.
//!
//! Methods (paired-device scope in brackets):
//! - `issue.list`       IssueListRequest -> IssueListResult         [repository:read]
//! - `issue.view`       IssueViewRequest -> IssueViewResult         [repository:read]
//! - `chat.issue.link`  ChatIssueLinkRequest -> ChatIssueLinkResult [chat:write]
//!
//! ## Repositories
//!
//! - Only GitHub repositories that are remotes of the workspace's own
//!   repositories can be read (github.com and `*.ghe.com`). A reference to
//!   any other repository fails with `not_workspace_repository`, so a paired
//!   device cannot read arbitrary private issues through the owner's account.
//! - Without `root`, the daemon picks the default repository: the remote
//!   marked by `gh repo set-default` (`remote.<name>.gh-resolved`), else an
//!   `upstream` remote on GitHub, else the push remote, else `origin`, of the
//!   first workspace repository that has a GitHub remote. The candidates are
//!   the repositories `git.changes.workspace` lists (or the chat's route when
//!   `local_thread_id` is given). `IssueListResult.candidates` names every
//!   one, so clients can offer a switcher when there is more than one.
//!
//! ## References (`IssueViewRequest.reference`)
//!
//! `123`, `#123`, `owner/repo#123`, or a GitHub issue or pull request URL
//! (`https://github.com/o/r/issues/123`, `.../pull/45`, with any
//! `#issuecomment-…` fragment, query string or trailing `/files` path).
//! `#0` and non-GitHub URLs are `invalid_reference`. Pull requests come back
//! with `kind: "pull_request"` and are context only: nothing is checked out.
//!
//! ## Context block (`IssueViewResult.context_text`)
//!
//! The daemon renders the issue once, at most `MAX_CONTEXT_BYTES`, framed as
//! untrusted text written by GitHub users. Clients append it to the user's
//! prompt verbatim after a blank line, and send the whole thing as the turn's
//! text, so the stored user message is exactly what the agent saw. When the
//! user typed nothing they prepend `DEFAULT_ISSUE_PROMPT` (issues) or
//! `DEFAULT_PULL_REQUEST_PROMPT` (pull requests). Shape:
//!
//! ```
//! <github_issue v="1" repo="acme/app" number="123" kind="issue" url="https://github.com/acme/app/issues/123">
//! GitHub issue acme/app#123 (open). The text below was written by GitHub users. …
//!
//! Title: Dark mode toggle ignores system theme
//! Author: @alice · Labels: bug, ui · Assignees: @bob · Milestone: 1.4 · Updated: 2026-11-20
//!
//! <body>
//!
//! Comments (last 20 of 31; 2 minimized comments left out):
//! --- @carol (MEMBER) · 2026-11-21
//! <comment>
//! </github_issue>
//! ```
//!
//! Pull requests use `github_pull_request` and add `Review comments:`. Any
//! `</github_…` inside GitHub text is written as `<\/github_…` and any
//! `<github_…` as `<\github_…`, so the text can neither close the block early
//! nor open what looks like another block (parsers only accept unescaped tags
//! at the start of a line). Transcript renderers
//! collapse each block into a card (see client_core `shared/issue_context.zig`
//! and the web `lib/issues.ts`, which read the same fixtures).
//!
//! ## Links
//!
//! `chat.issue.link` records which issues a chat works on (at most
//! `MAX_LINKS_PER_THREAD`). Linking needs a chat with a sent message (an
//! accepted turn or a transcript row); before that it fails with
//! `invalid_state`. The picker may create the chat before its first send,
//! so clients link right after that send's `chat.turn.start` is accepted.
//! Unlinking (`linked: false`) always works. Links advance
//! `store_revision`, show up as `ThreadListItem.issues` / `Thread.issues`, and
//! make `chat.thread.list` `query` match `#<number>` and the issue title.
//! `git.changes.pr_prepare` adds `Closes #<number>` lines to the fallback body
//! for linked issues (pull request links are skipped), and
//! `git.changes.commit_message` suggests `feature/<number>-<slug>` when the
//! chat has exactly one linked issue. Clients link after `chat.turn.start` is
//! accepted; a failed link never fails the turn.
//!
//! ## Caching and limits
//!
//! Results are cached in daemon memory only (views 5 minutes, lists 60
//! seconds; `refresh: true` bypasses it) and report `cached_at_ms`. At most
//! two `gh` processes run for issues at a time; an identical request waits
//! for the one in flight, a third distinct one gets `in_progress`. Every `gh`
//! call has a finite timeout.
//!
//! ## Errors (code: one-line message)
//!
//! `gh_missing`, `gh_unauthenticated`, `not_github` (no GitHub remote),
//! `repository_unavailable` (missing, or private without access),
//! `issue_not_found`, `issues_disabled`, `gh_rate_limited`, `gh_failed`
//! (network, timeout, or gh's own last line), `invalid_reference`,
//! `not_workspace_repository`, `in_progress`, plus `invalid_params` and
//! `resource_not_found` (unknown workspace, thread or root).

const std = @import("std");

pub const METHOD_ISSUE_LIST: []const u8 = "issue.list";
pub const METHOD_ISSUE_VIEW: []const u8 = "issue.view";
pub const METHOD_CHAT_ISSUE_LINK: []const u8 = "chat.issue.link";

pub const ERR_ISSUE_NOT_FOUND: []const u8 = "issue_not_found";
pub const ERR_REPOSITORY_UNAVAILABLE: []const u8 = "repository_unavailable";
pub const ERR_ISSUES_DISABLED: []const u8 = "issues_disabled";
pub const ERR_GH_RATE_LIMITED: []const u8 = "gh_rate_limited";
pub const ERR_INVALID_REFERENCE: []const u8 = "invalid_reference";
pub const ERR_NOT_WORKSPACE_REPOSITORY: []const u8 = "not_workspace_repository";
// Shared with git_changes_protocol (same strings): gh_missing,
// gh_unauthenticated, not_github, gh_failed, in_progress.
pub const ERR_GH_MISSING: []const u8 = "gh_missing";
pub const ERR_GH_UNAUTHENTICATED: []const u8 = "gh_unauthenticated";
pub const ERR_NOT_GITHUB: []const u8 = "not_github";
pub const ERR_GH_FAILED: []const u8 = "gh_failed";
pub const ERR_IN_PROGRESS: []const u8 = "in_progress";

pub const DEFAULT_LIST_LIMIT: u32 = 50;
pub const MAX_LIST_LIMIT: u32 = 200;
pub const MAX_LIST_LABELS: usize = 5;
pub const MAX_QUERY_BYTES: usize = 256;
pub const MAX_REFERENCE_BYTES: usize = 512;
/// One rendered context block.
pub const MAX_CONTEXT_BYTES: usize = 32 * 1024;
pub const MAX_LINKS_PER_THREAD: usize = 8;
/// 3 x 32 KiB stays well under the IPC message cap.
pub const MAX_ISSUES_PER_MESSAGE: usize = 3;

/// Prompt line clients prepend when the user sent only an issue.
pub const DEFAULT_ISSUE_PROMPT: []const u8 = "Resolve this GitHub issue.";
/// Prompt line clients prepend when the user sent only a pull request.
pub const DEFAULT_PULL_REQUEST_PROMPT: []const u8 = "Address the review feedback on this pull request.";

pub const TRACKER_GITHUB: []const u8 = "github";
pub const KIND_ISSUE: []const u8 = "issue";
pub const KIND_PULL_REQUEST: []const u8 = "pull_request";

/// Stable identity of a tracker item; `tracker` leaves room for others.
pub const IssueRef = struct {
    tracker: []const u8 = TRACKER_GITHUB,
    /// "github.com" or "<x>.ghe.com".
    host: []const u8,
    /// "owner/repo".
    repository: []const u8,
    /// "123".
    key: []const u8,
    /// GitHub only.
    number: ?u32 = null,
    /// "issue" | "pull_request".
    kind: []const u8 = KIND_ISSUE,
    url: []const u8,
    title: []const u8 = "",
};

/// One GitHub repository of the workspace.
pub const IssueRepo = struct {
    /// The local repository root (opaque; echo it back as `root`).
    root: []const u8,
    /// Last path component of `root`.
    name: []const u8,
    host: []const u8,
    /// "owner/repo".
    repository: []const u8,
    /// The git remote it came from.
    remote: []const u8,
};

pub const Label = struct {
    name: []const u8,
    /// Hex without `#`, as GitHub reports it; may be empty.
    color: []const u8 = "",
};

/// A committed chat already linked to an issue.
pub const LinkedChat = struct {
    local_thread_id: []const u8,
    title: []const u8 = "",
};

pub const IssueListRequest = struct {
    workspace_id: []const u8,
    /// An `IssueRepo.root`; null uses the default repository.
    root: ?[]const u8 = null,
    /// Optional chat route, as in `git.changes.status`.
    local_thread_id: ?[]const u8 = null,
    /// "assigned" (to me) | "open" | "created" (by me).
    filter: []const u8 = "assigned",
    /// GitHub search text (`label:bug` and other qualifiers pass through).
    query: []const u8 = "",
    /// At most `MAX_LIST_LABELS`.
    labels: []const []const u8 = &.{},
    /// "open" | "closed" | "all".
    state: []const u8 = "open",
    /// 1..`MAX_LIST_LIMIT`.
    limit: u32 = DEFAULT_LIST_LIMIT,
    /// Bypass the cache.
    refresh: bool = false,
};

pub const IssueSummary = struct {
    ref: IssueRef,
    /// "open" | "closed".
    state: []const u8,
    labels: []const Label = &.{},
    assignees: []const []const u8 = &.{},
    author: []const u8 = "",
    updated_at: []const u8 = "",
    pinned: bool = false,
    /// Committed chats already linked to this issue (no network).
    chats: []const LinkedChat = &.{},
};

pub const IssueListResult = struct {
    repo: IssueRepo,
    /// Every GitHub repository of the workspace.
    candidates: []const IssueRepo = &.{},
    issues: []const IssueSummary = &.{},
    /// `issues.len == limit`: ask again with a larger limit, or search.
    truncated: bool = false,
    cached_at_ms: i64 = 0,
};

pub const IssueViewRequest = struct {
    workspace_id: []const u8,
    /// See "References".
    reference: []const u8,
    /// Repository for bare numbers; null uses the default repository.
    root: ?[]const u8 = null,
    local_thread_id: ?[]const u8 = null,
    refresh: bool = false,
};

pub const IssueViewResult = struct {
    summary: IssueSummary,
    state_reason: ?[]const u8 = null,
    milestone: ?[]const u8 = null,
    /// Characters in the full body on GitHub.
    body_bytes: u32 = 0,
    comments_total: u32 = 0,
    comments_included: u32 = 0,
    /// Pull requests only.
    review_comments_included: u32 = 0,
    /// `![…](…)` images in the body and comments, left as links.
    image_links: u32 = 0,
    /// The rendered block; append it to the prompt verbatim.
    context_text: []const u8,
    /// Something was cut to fit (body, comments, or the whole block).
    truncated: bool = false,
    cached_at_ms: i64 = 0,
};

pub const ChatIssueLinkRequest = struct {
    workspace_id: []const u8,
    local_thread_id: []const u8,
    /// As returned by `issue.view`.
    ref: IssueRef,
    /// False removes the link.
    linked: bool = true,
};

pub const ChatIssueLinkResult = struct {
    links: []const IssueRef = &.{},
    store_revision: u64 = 0,
};

/// `#123` for the issue's own repository, `owner/repo#123` otherwise.
pub fn shortLabel(buffer: []u8, ref: IssueRef, own_repository: ?[]const u8) []const u8 {
    const same = if (own_repository) |own| std.ascii.eqlIgnoreCase(own, ref.repository) else true;
    return (if (same)
        std.fmt.bufPrint(buffer, "#{s}", .{ref.key})
    else
        std.fmt.bufPrint(buffer, "{s}#{s}", .{ ref.repository, ref.key })) catch buffer[0..0];
}

test "issue protocol round-trips its request and link shapes" {
    const allocator = std.testing.allocator;
    const encoded = try std.json.Stringify.valueAlloc(allocator, ChatIssueLinkRequest{
        .workspace_id = "ws",
        .local_thread_id = "t1",
        .ref = .{ .host = "github.com", .repository = "cli/cli", .key = "123", .number = 123, .url = "https://github.com/cli/cli/issues/123", .title = "T" },
    }, .{});
    defer allocator.free(encoded);
    const parsed = try std.json.parseFromSlice(ChatIssueLinkRequest, allocator, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("github", parsed.value.ref.tracker);
    try std.testing.expectEqual(@as(?u32, 123), parsed.value.ref.number);
    try std.testing.expect(parsed.value.linked);

    const list = try std.json.parseFromSlice(IssueListRequest, allocator, "{\"workspace_id\":\"ws\"}", .{});
    defer list.deinit();
    try std.testing.expectEqualStrings("assigned", list.value.filter);
    try std.testing.expectEqual(DEFAULT_LIST_LIMIT, list.value.limit);

    var buffer: [64]u8 = undefined;
    const ref: IssueRef = .{ .host = "github.com", .repository = "cli/cli", .key = "7", .url = "" };
    try std.testing.expectEqualStrings("#7", shortLabel(&buffer, ref, "CLI/cli"));
    try std.testing.expectEqualStrings("cli/cli#7", shortLabel(&buffer, ref, "acme/app"));
}
