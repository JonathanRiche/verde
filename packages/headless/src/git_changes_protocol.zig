//! Per-chat git change review and user-initiated commits.
//!
//! The daemon attributes working-tree changes to the chat whose turn made
//! them. Clients show a per-chat summary chip, open a review, and commit the
//! ticked files/hunks. Nothing here ever commits automatically.
//!
//! Clients refresh `git.changes.summary` when a workspace's `chat.turn`
//! journal entries arrive and after their own commits; there is no dedicated
//! journal topic.
//!
//! Methods (paired-device scope in brackets):
//! - `git.changes.summary`        SummaryRequest -> SummaryResult        [repository:read]
//! - `git.changes.status`         StatusRequest -> StatusResult          [repository:read]
//! - `git.changes.review`         ReviewRequest -> ReviewResult          [repository:read]
//! - `git.changes.commit_message` CommitMessageRequest -> CommitMessageResult [repository:read]
//! - `git.changes.commit`         CommitRequest -> CommitResult          [chat:write + repository:read]
//! - `git.changes.push`           PushRequest -> PullPushResult          [chat:write + repository:read]
//! - `git.changes.pull_push`      PullPushRequest -> PullPushResult      [chat:write + repository:read]
//! - `git.changes.workspace`      WorkspaceRequest -> WorkspaceResult    [repository:read]
//! - `git.changes.file_patch`     FilePatchRequest -> FilePatchResult    [repository:read]
//! - `git.changes.pr_prepare`     PrPrepareRequest -> PrPrepareResult    [repository:read]
//! - `git.changes.pr_message`     PrMessageRequest -> PrMessageResult    [repository:read]
//! - `git.changes.pr_create`      PrCreateRequest -> PrCreateResult      [chat:write + repository:read]
//! - `git.changes.pr_status`      PrStatusRequest -> PrStatusResult      [repository:read]
//! - `git.changes.pr_merge`       PrMergeRequest -> PrMergeResult        [owner only for now, see below]
//! - `git.changes.pr_ready`       PrReadyRequest -> PrReadyResult        [chat:write + repository:read]
//! - `config.commit.set`         ConfigCommitSetRequest -> ConfigCommitSnapshot [owner only, like config.ui.set]
//!
//! Committing and pushing a chat's own changes is a chat action, so the Chat
//! pairing preset (chat:write + repository:read) may do it without general
//! repository:write. The Monitor preset has no chat:write and stays read-only.
//! Merging a pull request (`pr_merge`, including turning on auto-merge)
//! lands on the base branch, usually the default one, so it is owner-only
//! until the owner decides otherwise: paired sessions get `forbidden` with
//! "Merging is only available on the computer running Verde." The policy is
//! the single constant `access_protocol.PR_MERGE_PAIRED_SCOPE_MASK`.
//!
//! Reads run with `GIT_OPTIONAL_LOCKS=0` and never fetch. `push` and
//! `pull_push` only accept repositories the workspace already surfaced
//! through claims, `review`, or `status`.
//!
//! ## Workspace changes (`git.changes.workspace`, `git.changes.file_patch`)
//!
//! Client-agnostic read model behind the desktop side panel's Changes view
//! (also meant for the web and mobile clients). Baseline is the working tree
//! against HEAD; untracked files are listed as `added`.
//! - Repository id: `WorkspaceRepo.root`, an opaque string (the repository's
//!   absolute path on the daemon host). Clients echo it back verbatim in
//!   `FilePatchRequest.root`; `WorkspaceRepo.name` is the display name.
//! - File paths are repository-relative, `/`-separated, never `..`.
//! - Ownership is workspace-wide (`unassigned`, `mine` = one confident chat,
//!   `unclear`, `shared`); `owners` names the claiming chats; `title` is never empty
//!   (closed, untitled, and subagent chats read `Chat <last 6 id chars>`).
//! - Bounds: at most `MAX_WORKSPACE_FILES` files per response. A repository
//!   with more dirty paths than the daemon tracks, or that would exceed the
//!   remaining budget, comes back `too_many_files` with no files. Patches over
//!   `MAX_FILE_PATCH_BYTES` come back `truncated` with no text; binary files
//!   come back `binary` with no text.
//! - Patch format: plain git unified diff for one file (`diff --git` header,
//!   `---`/`+++`, `@@` hunks; new files diff from `/dev/null`), not
//!   VERDE_DIFF_V2. `context_lines` is git's `-U` (null: 3, capped at
//!   1_000_000 = whole file), so clients can expand collapsed context by
//!   refetching with a larger value.
//! - Errors: `invalid_params` (malformed request, or a path that is not
//!   repository-relative), `resource_not_found` (`root` is not one of the
//!   workspace's repositories), `capability_unavailable` (git missing or the
//!   repository unreadable). A path that is no longer dirty is not an error:
//!   it comes back `clean`.
//! - Not journaled: refresh on `chat.turn`/`chat.completion` activity, on
//!   open, and after commits, like `git.changes.summary`.
//!
//! ## Committed transcript row
//!
//! After a successful commit the daemon appends one UI-only transcript row to
//! the chat when its thread is idle (`CommitResult.transcript_message_id`
//! names it; null when the chat was busy or the write failed). It is not sent
//! to the chat's own provider as a turn. Chat handoffs in `full` and `recent`
//! context modes do embed system rows (including this one) as text in the new
//! chat's opening prompt; `summary` mode skips them. Exact shape:
//! - `message_id`: `git-commit-<unix_ms>-<nonce>`
//! - `role`: `"system"`, `author`: `"git"`
//! - `body`: `\n`-separated lines; only line 1 is required.
//!   - Line 1 (always, stable; clients may show it verbatim):
//!     `Committed <N> file<s>: <entries>` where N is `CommitResult.files`,
//!     `<s>` is empty when N == 1, and `<entries>` joins one entry per
//!     committed repository with `", "`. Each entry is the 7-character short
//!     sha, then ` (<repo basename>)` only when more than one repository
//!     committed, then ` · pushed` when that repository's push succeeded.
//!   - Line 2 (optional): the subject, i.e. the first line of the committed
//!     message. Positional: present, possibly empty, whenever line 3 follows.
//!   - Line 3 (optional): `branch <name>`, the first repository's branch
//!     (`RepoCommit.branch`); empty on a detached HEAD. Positional: present,
//!     possibly empty, whenever a line 4 follows.
//!   - Lines 4+ (optional): one line per entry, in entry order:
//!     - `remote <url>`: the commit's page on the forge
//!       (`https://<host>/<owner>/<repo>/commit/<full sha>`, derived from
//!       the push remote's URL). Written only for pushed entries, so the
//!       link always resolves.
//!     - `local`: the repository had no remote at all when it committed
//!       (clients show "Local only · no remote" and no Push).
//!     - bare `remote`: no link (not pushed yet, or the remote is not a
//!       recognisable forge).
//!     Trailing bare `remote` lines are omitted (`local` never is), so a row
//!     with no links and no local entries has no line 4.
//!   Rows written before lines 2-4 existed carry fewer lines, and rows
//!   written before `local` existed may carry a `remote <url>` for an
//!   unpushed entry: clients link an entry only when it is marked
//!   ` · pushed`. A missing entry line means "unknown" (treat as has remote).
//!   Examples:
//!   `Committed 3 files: 1a2b3c4 · pushed\nfix: trim input\nbranch main\nremote https://github.com/o/r/commit/1a2b3c4…`,
//!   `Committed 1 file: 1a2b3c4\nwip\nbranch main\nlocal`.
//!
//!   The row is rewritten in place (same `message_id`) when a later push from
//!   the chat (`git.changes.push`, `git.changes.pull_push` or a commit with
//!   `push`) publishes its commit: ` · pushed` is added to that entry, its
//!   `remote <url>` line filled, and any `local` line replaced. Only the
//!   chat's 20 most recent `git` rows are considered, and only while the
//!   chat is idle.
//!
//! ## Pull requests (`git.changes.pr_*`)
//!
//! Opens a GitHub pull request for a chat's pushed feature branch with the
//! GitHub CLI (`gh`) on the daemon host, then reports its checks and merges
//! it (see "Pull request status and merge" below).
//! - Flow: `pr_prepare` (local branch checks, `gh` installed and signed in,
//!   an already open PR for the branch, commits ahead and a fallback title
//!   and body from them), then optionally `pr_message` (title and body
//!   written by the commit-message model, same provider settings), then
//!   `pr_create` with the text the user confirmed.
//! - Eligibility (checked by `pr_prepare` and again by `pr_create`): a branch
//!   (not a detached HEAD) that is not the default branch, with an upstream
//!   it is fully pushed to (`ahead == 0`), at least one commit the default
//!   branch does not have, and a push remote on GitHub. Base is the remote
//!   default branch (`RepoStatus.default_branch`). The daemon never pushes
//!   here; clients offer Push first.
//! - An open PR for the branch is never an error: `pr_prepare` returns it as
//!   `existing` and `pr_create` returns it with `existing: true`.
//! - Errors (code: one-line message): `gh_missing`, `gh_unauthenticated`,
//!   `not_github`, `detached_head`, `on_default_branch`,
//!   `no_default_branch`, `nothing_ahead`, `not_pushed`, `gh_failed` (gh's
//!   first error line, never a command it suggests, or a timeout), plus `invalid_params` and
//!   `capability_unavailable` (git missing). Every `gh` call has a finite
//!   timeout.
//! - `pr_create` appends one UI-only transcript row to the chat (when given
//!   and idle), like the committed row: `role` `system`, `author` `git`,
//!   `message_id` `git-pr-<unix_ms>-<nonce>`, body
//!   `Opened pull request #<n>: <title>` (or `Opened draft pull request …`)
//!   then a second line with the PR URL. It is not a commit row.
//! - `RepoStatus.github` and `RepoStatus.ahead_of_default` (filled by
//!   `git.changes.status` only) let clients decide when to offer the action
//!   without a network call.
//!
//! ## Pull request status and merge (`pr_status`, `pr_merge`, `pr_ready`)
//!
//! - `pr_status` reads one PR: `number`, else the newest PR (any state) whose
//!   head is the repository's current branch. `root` as in `pr_create`, else
//!   the chat's route (first repository with a GitHub push remote). One
//!   `gh pr view --json` call, plus `gh pr checks --json` only when the PR
//!   has checks, so it is cheap enough to poll; `include_merge_options` adds
//!   one `gh api graphql` call (allowed methods, auto-merge), and
//!   `include_failure_logs` downloads failed Actions job logs (slow: only on
//!   an explicit user action, never while polling).
//! - Checks: gh's `bucket` per check (`pass`, `fail`, `pending`, `skipping`,
//!   `cancel`); `rollup` is `failing` when any check failed or was
//!   cancelled, else `pending` when any is running, else `passing` when any
//!   exists, else `none`. `items` lists failing, pending, passing, then
//!   skipped checks, at most `MAX_PR_CHECKS`; `omitted` counts the rest.
//! - `checks_expected` (only with `rollup` `none`): GitHub reports no check
//!   for the head, but checks are expected; `checks_expected_reason` says
//!   why. For an open PR without checks the daemon makes one more
//!   `gh api graphql` call asking where checks ran before: on one of this
//!   PR's last 10 commits (its earlier heads), or elsewhere in the
//!   repository (the head of one of the 5 most recently updated PRs, or the
//!   default branch's tip).
//!   - `recent_push`: for several seconds after a push GitHub lists no
//!     checks (and merge state `clean`). The PR's `updatedAt` is less than
//!     `PR_CHECKS_GRACE_MS` old (either way, for clock skew) and checks ran
//!     before, on this PR or elsewhere (if the call fails, they count as
//!     having run elsewhere). `updatedAt` is used because every push bumps
//!     it, while a commit's dates are author-controlled and can be far
//!     older than the push. Other PR activity also bumps it, which at worst
//!     holds a merge for one more grace period.
//!   - `earlier_commits`: after the grace period, earlier commits of this
//!     PR ran checks but its head has none (seen during a GitHub Actions
//!     outage: the workflow never started, merge state `clean`). This has
//!     no time limit; "Merge anyway" (`override_checks`) still merges, so it
//!     never blocks for good.
//!   Clients treat `checks_expected` like running checks. When checks ran
//!   only elsewhere in the repository (or nowhere), `none` just means no
//!   checks once the grace period is over, so a repository or PR without CI
//!   is never held up.
//! - `failure_summary` (only while `rollup` is `failing`): a message ready to
//!   draft into the chat composer for the user to send. It names each
//!   failing check with its link, frames all CI text as untrusted data, and
//!   with `include_failure_logs` adds up to `MAX_PR_FAILURE_LOGS` excerpts
//!   of the failed steps' logs (`gh run view --job --log-failed`), each at
//!   most `MAX_PR_LOG_EXCERPT_BYTES`. Columns, timestamps, ANSI escapes
//!   (real ESC bytes, and the caret-notation `^[[36;1m` gh prints for logs)
//!   and control bytes are stripped. The daemon never sends it anywhere.
//! - `pr_merge` re-reads the PR and refuses, before calling GitHub, when it
//!   is merged or closed (`pr_closed`), a draft (`pr_draft`; `pr_ready`
//!   marks it ready), conflicting or behind/blocked by branch rules
//!   (`not_mergeable`), or has failing checks (`checks_failing`). Without
//!   `auto` it also refuses running or expected checks (`checks_pending`).
//!   `override_checks` (the user's explicit "Merge anyway") lifts both
//!   checks refusals. It also refuses when `head_sha` no longer matches
//!   (`pr_head_changed`; GitHub enforces this too, via
//!   `--match-head-commit` / `expectedHeadOid`), when `method` is not
//!   allowed (`merge_method_not_allowed`), or when `auto` is asked for a
//!   repository without auto-merge (`auto_merge_unavailable`). `method`
//!   defaults to the viewer's default method when allowed, else the first
//!   allowed of squash, merge, rebase.
//! - Without `auto`, `pr_merge` merges now (`gh pr merge`, never `--auto`).
//! - With `auto`, `pr_merge` never merges at once. It turns on GitHub's
//!   auto-merge with the `enablePullRequestAutoMerge` GraphQL mutation,
//!   pinned to the head (`expectedHeadOid`). It never uses
//!   `gh pr merge --auto`, which merges immediately whenever GitHub could
//!   merge now. GitHub's auto-merge waits only for what the branch rules
//!   REQUIRE (required reviews and required status checks); checks that are
//!   not required do not hold it back. GitHub will not turn it on for a PR
//!   it could merge right now (merge state `clean`, `unstable` or
//!   `has_hooks`, for example running or failing checks that are not
//!   required). Verde refuses those first with `auto_merge_would_merge_now`
//!   ("GitHub would merge this now: its checks are not required. Use Merge
//!   (or Merge anyway) instead."), and maps GitHub's own refusal ("Pull
//!   request is in clean/unstable status") to the same code. Other merge
//!   states, including `unknown`, are left to GitHub.
//! - `delete_branch` deletes only the remote head branch, through the REST
//!   API after an immediate merge; the daemon never deletes local branches
//!   or switches the checkout (`gh pr merge --delete-branch` would do both,
//!   so it is not used). With `auto`, the repository's own "delete head
//!   branches" setting decides.
//! - `pr_merge` appends one UI-only transcript row like `pr_create`'s:
//!   `message_id` `git-pr-merge-<unix_ms>-<nonce>`, body
//!   `Merged pull request #<n>: <title>` (or `Turned on auto-merge for pull
//!   request #<n>: <title>`) then the PR URL.
//! - Errors add `no_pull_request` to the `pr_create` list; `gh_missing`,
//!   `gh_unauthenticated` and `gh_failed` mean the same. Every `gh` call has
//!   a finite timeout. When GitHub itself refuses (a race after the checks
//!   above), known refusals map to the same codes with Verde's own one-line
//!   message: a draft (`pr_draft`), conflicts, a branch that is behind, or
//!   branch rules (`not_mergeable`), a moved head (`pr_head_changed`), an
//!   already merged PR (`pr_closed`, even when gh exits 0), an unknown
//!   number (`no_pull_request`). For anything else, `gh_failed` carries gh's
//!   first error line, never one of the shell commands gh suggests.

pub const METHOD_SUMMARY: []const u8 = "git.changes.summary";
pub const METHOD_REVIEW: []const u8 = "git.changes.review";
pub const METHOD_COMMIT_MESSAGE: []const u8 = "git.changes.commit_message";
pub const METHOD_COMMIT: []const u8 = "git.changes.commit";
pub const METHOD_PULL_PUSH: []const u8 = "git.changes.pull_push";
/// Plain push of the current branch; sets the upstream when missing.
pub const METHOD_PUSH: []const u8 = "git.changes.push";
/// Branch/upstream facts for a chat's repositories (button labels).
pub const METHOD_STATUS: []const u8 = "git.changes.status";
/// Owner-only write of the `chat.commit_*` keys in verde.json.
pub const METHOD_CONFIG_COMMIT_SET: []const u8 = "config.commit.set";
/// Every uncommitted file across the workspace's repositories (the desktop
/// side panel's Changes view). Read-only; claims are never pruned here.
pub const METHOD_WORKSPACE: []const u8 = "git.changes.workspace";
/// One file's patch against HEAD, fetched lazily per expanded file.
pub const METHOD_FILE_PATCH: []const u8 = "git.changes.file_patch";
/// Pull request checks and fallback text for a chat's pushed branch.
pub const METHOD_PR_PREPARE: []const u8 = "git.changes.pr_prepare";
/// Pull request title and body written by the commit-message model.
pub const METHOD_PR_MESSAGE: []const u8 = "git.changes.pr_message";
/// `gh pr create` for the branch, or the PR already open for it.
pub const METHOD_PR_CREATE: []const u8 = "git.changes.pr_create";
/// State, checks and merge facts of one pull request; cheap enough to poll.
pub const METHOD_PR_STATUS: []const u8 = "git.changes.pr_status";
/// `gh pr merge` behind guard rails (draft, checks, mergeability).
pub const METHOD_PR_MERGE: []const u8 = "git.changes.pr_merge";
/// `gh pr ready`: marks a draft ready for review.
pub const METHOD_PR_READY: []const u8 = "git.changes.pr_ready";

/// `items` cap in `PrChecks`.
pub const MAX_PR_CHECKS: usize = 30;
/// Failed jobs whose log excerpt `failure_summary` includes.
pub const MAX_PR_FAILURE_LOGS: usize = 3;
pub const MAX_PR_LOG_EXCERPT_BYTES: usize = 3 * 1024;
/// How long after a PR's `updatedAt` a missing check rollup still counts as
/// "not reported yet" (`PrStatusResult.checks_expected`). GitHub registers
/// checks within about 7 to 14 s of a push; this leaves room for queues.
pub const PR_CHECKS_GRACE_MS: i64 = 90_000;
/// `PrStatusResult.checks_expected_reason` values.
pub const PR_CHECKS_EXPECTED_RECENT_PUSH: []const u8 = "recent_push";
pub const PR_CHECKS_EXPECTED_EARLIER_COMMITS: []const u8 = "earlier_commits";

/// Pull request errors (see "Pull requests").
pub const ERR_GH_MISSING: []const u8 = "gh_missing";
pub const ERR_GH_UNAUTHENTICATED: []const u8 = "gh_unauthenticated";
pub const ERR_NOT_GITHUB: []const u8 = "not_github";
pub const ERR_DETACHED_HEAD: []const u8 = "detached_head";
pub const ERR_ON_DEFAULT_BRANCH: []const u8 = "on_default_branch";
pub const ERR_NO_DEFAULT_BRANCH: []const u8 = "no_default_branch";
pub const ERR_NOTHING_AHEAD: []const u8 = "nothing_ahead";
pub const ERR_NOT_PUSHED: []const u8 = "not_pushed";
pub const ERR_GH_FAILED: []const u8 = "gh_failed";
/// Pull request status and merge errors (see "Pull request status and merge").
pub const ERR_NO_PULL_REQUEST: []const u8 = "no_pull_request";
pub const ERR_PR_CLOSED: []const u8 = "pr_closed";
pub const ERR_PR_DRAFT: []const u8 = "pr_draft";
pub const ERR_CHECKS_FAILING: []const u8 = "checks_failing";
pub const ERR_CHECKS_PENDING: []const u8 = "checks_pending";
pub const ERR_NOT_MERGEABLE: []const u8 = "not_mergeable";
pub const ERR_PR_HEAD_CHANGED: []const u8 = "pr_head_changed";
pub const ERR_MERGE_METHOD_NOT_ALLOWED: []const u8 = "merge_method_not_allowed";
pub const ERR_AUTO_MERGE_UNAVAILABLE: []const u8 = "auto_merge_unavailable";
/// `auto` on a PR GitHub could merge right now (nothing it requires is left
/// to wait for): auto-merge would merge at once, so it is refused.
pub const ERR_AUTO_MERGE_WOULD_MERGE_NOW: []const u8 = "auto_merge_would_merge_now";

/// Returned when a commit's frozen patch no longer applies. Re-open review.
pub const ERR_CHANGED_SINCE_REVIEW: []const u8 = "changed_since_review";
/// Returned when HEAD moved during the commit; nothing was written.
pub const ERR_HEAD_MOVED: []const u8 = "head_moved";
/// Returned for an expired or unknown review id.
pub const ERR_REVIEW_EXPIRED: []const u8 = "review_expired";
/// git has no user.name/user.email for this repository.
pub const ERR_MISSING_IDENTITY: []const u8 = "missing_git_identity";
/// Pull & push refused while chats are running in the repository.
pub const ERR_TURNS_RUNNING: []const u8 = "turns_running";
/// A requested new branch could not be created; nothing was committed.
pub const ERR_BRANCH_CREATE_FAILED: []const u8 = "branch_create_failed";
/// The same review is being committed (or the same push `request_id` is
/// running) by another request. Retry after it finishes to get its result.
pub const ERR_IN_PROGRESS: []const u8 = "in_progress";

/// `feature/<slug>` names are sanitized to `[a-z0-9/-]`, at most this many
/// bytes after the prefix; the fallback name is `feature/update`.
pub const BRANCH_PREFIX: []const u8 = "feature/";
pub const BRANCH_FALLBACK: []const u8 = "feature/update";
pub const MAX_BRANCH_SLUG_BYTES: usize = 64;

/// Default and maximum total hunk text in one `git.changes.review` response.
pub const DEFAULT_REVIEW_HUNK_BUDGET_BYTES: u64 = 512 * 1024;
pub const MAX_REVIEW_HUNK_BUDGET_BYTES: u64 = 3 * 1024 * 1024;

pub const SummaryRequest = struct {
    workspace_id: []const u8,
};

pub const ThreadSummary = struct {
    local_thread_id: []const u8,
    files: u32,
    additions: u32,
    deletions: u32,
    /// Files shared with another chat or with an unclear owner.
    attention: u32,
};

pub const SummaryResult = struct {
    workspace_id: []const u8,
    /// Bumps whenever attribution changes; equal revisions mean equal data.
    revision: u64,
    threads: []const ThreadSummary = &.{},
};

pub const ReviewRequest = struct {
    workspace_id: []const u8,
    local_thread_id: []const u8,
    /// Optional route (as for `workspace.files.search`) so a chat's own
    /// repository is inspected even before any change was attributed.
    repository_id: ?[]const u8 = null,
    relative_cwd: ?[]const u8 = null,
    project_path: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    include_unassigned: bool = true,
    /// Total hunk text budget across all files (clamped to
    /// 0..MAX_REVIEW_HUNK_BUDGET_BYTES; default 512 KiB). Files are filled in
    /// response order; once one does not fit, it and every later file get
    /// `preview_truncated: true`, `hunk_selectable: false` and no hunks.
    /// Such files can still be committed whole.
    hunk_budget_bytes: ?u64 = null,
};

pub const StatusRequest = struct {
    workspace_id: []const u8,
    local_thread_id: []const u8,
    /// Optional route, exactly as in `ReviewRequest`.
    repository_id: ?[]const u8 = null,
    relative_cwd: ?[]const u8 = null,
    project_path: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
};

/// Branch facts shared by `RepoStatus` and `ReviewRepo`. Computed without
/// fetching, so `ahead`/`behind` are relative to the last fetched upstream.
pub const RepoStatus = struct {
    root: []const u8,
    /// Last path component of `root`.
    name: []const u8,
    /// Null when HEAD is detached.
    branch: ?[]const u8 = null,
    /// `origin/HEAD`'s target, else `main` or `master` if present, else null.
    default_branch: ?[]const u8 = null,
    is_default_branch: bool = false,
    /// e.g. `origin/feature/x`; null when the branch has no upstream yet
    /// (a push sets it).
    upstream: ?[]const u8 = null,
    /// Commits on HEAD not on the upstream. Without an upstream (and with a
    /// remote), commits not on any remote-tracking ref, so an unpublished
    /// branch still reports work to push.
    ahead: u32 = 0,
    /// Commits on the upstream not on HEAD (0 without an upstream).
    behind: u32 = 0,
    has_remote: bool = false,
    /// The push remote is on GitHub (`git.changes.status` only; false on a
    /// detached HEAD or without a remote).
    github: bool = false,
    /// Commits on HEAD the remote default branch does not have
    /// (`git.changes.status` only, as for `github`; null when unknown).
    ahead_of_default: ?u32 = null,
};

/// Repositories relevant to the chat: those holding its claims plus its own
/// route repository.
pub const StatusResult = struct {
    workspace_id: []const u8,
    local_thread_id: []const u8,
    repos: []const RepoStatus = &.{},
};

pub const OtherThread = struct {
    local_thread_id: []const u8,
    title: []const u8,
};

pub const ReviewHunk = struct {
    index: u32,
    /// `@@ -a,b +c,d @@ ...` line.
    header: []const u8,
    /// Full hunk text including the header line.
    text: []const u8,
};

pub const ReviewFile = struct {
    path: []const u8,
    /// `modified`, `added`, or `deleted`.
    status: []const u8,
    /// `mine`, `shared`, `unclear`, or `unassigned`.
    ownership: []const u8,
    other_threads: []const OtherThread = &.{},
    additions: u32,
    deletions: u32,
    binary: bool,
    /// Individual hunks may be ticked; otherwise only the whole file.
    hunk_selectable: bool,
    /// Hunks were omitted from the response (large file); whole file only.
    preview_truncated: bool,
    /// Why there are none, as a sentence to show, when it isn't the size.
    /// `preview_truncated` is true then, too.
    preview_note: ?[]const u8 = null,
    hunks: []const ReviewHunk = &.{},
};

pub const ReviewRepo = struct {
    root: []const u8,
    /// Last path component of `root`, for grouping headers.
    name: []const u8,
    branch: ?[]const u8 = null,
    head: ?[]const u8 = null,
    /// Same meaning as the `RepoStatus` fields.
    default_branch: ?[]const u8 = null,
    is_default_branch: bool = false,
    upstream: ?[]const u8 = null,
    ahead: u32 = 0,
    behind: u32 = 0,
    has_remote: bool = false,
    files: []const ReviewFile = &.{},
};

pub const ReviewResult = struct {
    review_id: []const u8,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    /// The chat has a running turn; the review is a frozen point-in-time view.
    turn_running: bool,
    /// `commit` or `commit_and_push` from settings.
    default_action: []const u8,
    repos: []const ReviewRepo = &.{},
};

pub const FileSelection = struct {
    path: []const u8,
    /// Omitted/null selects the whole file.
    hunks: ?[]const u32 = null,
};

pub const RepoSelection = struct {
    root: []const u8,
    files: []const FileSelection,
};

pub const CommitMessageRequest = struct {
    review_id: []const u8,
    /// Limit the message to these selections; omitted uses every file the
    /// chat owns (mine/shared/unclear).
    selections: ?[]const RepoSelection = null,
};

pub const CommitMessageResult = struct {
    message: []const u8,
    /// Suggested `feature/<slug>` branch from the same model call (falls back
    /// to a slug of the subject); `feature/<number>-<slug>` when the chat is
    /// linked to exactly one issue. Pass it as `CommitRequest.branch_name`.
    branch: ?[]const u8 = null,
    provider: []const u8,
    model: []const u8,
};

/// Idempotent per review: repeating a commit for a `review_id` that already
/// committed returns the stored `CommitResult` (even if the request body
/// differs) until the review expires (1 hour, or evicted after 16 newer
/// reviews). A repeat while the first is still running gets `in_progress`.
pub const CommitRequest = struct {
    review_id: []const u8,
    message: []const u8,
    selections: []const RepoSelection,
    /// Push after committing; sets the upstream (`push -u <remote> HEAD`)
    /// when the branch has none.
    push: bool = false,
    /// Create a branch at the current HEAD in each committed repository and
    /// commit onto it. The working tree and index are untouched. When a
    /// branch cannot be created that repository commits nothing and the
    /// request fails with `branch_create_failed`.
    new_branch: bool = false,
    /// Preferred name for `new_branch` (sanitized, `feature/` prefixed);
    /// null derives one from the message subject. `-2`, `-3`... are appended
    /// on collision with local branches.
    branch_name: ?[]const u8 = null,
};

pub const RepoCommit = struct {
    root: []const u8,
    commit: []const u8,
    short_commit: []const u8,
    subject: []const u8,
    files: u32,
    /// Branch the commit landed on; null for a detached HEAD.
    branch: ?[]const u8 = null,
    /// `branch` was created by this commit (`new_branch`).
    branch_created: bool = false,
    /// `not_requested`, `pushed`, `rejected`, or `failed`.
    push: []const u8,
    push_message: ?[]const u8 = null,
    /// The user's staging area for the committed paths was reset rather than
    /// advanced exactly.
    index_reset: bool = false,
};

/// A committed transcript row the daemon rewrote in place (see "Committed
/// transcript row"); clients holding the row swap in `body`.
pub const UpdatedRow = struct {
    message_id: []const u8,
    body: []const u8,
};

pub const CommitResult = struct {
    workspace_id: []const u8,
    local_thread_id: []const u8,
    files: u32,
    repos: []const RepoCommit = &.{},
    /// Earlier rows of this chat that this commit's push published.
    updated_rows: []const UpdatedRow = &.{},
    /// UI-only transcript row id; null when the chat was busy.
    transcript_message_id: ?[]const u8 = null,
};

/// `git pull --rebase --autostash`, then push. Refused with `turns_running`
/// while a chat works in the repository.
pub const PullPushRequest = struct {
    workspace_id: []const u8,
    root: []const u8,
    /// Chat whose committed transcript rows are marked pushed afterwards.
    local_thread_id: ?[]const u8 = null,
};

/// Push the current branch of `root`; never touches the working tree, so it
/// is allowed while chats run. Without an upstream it runs
/// `push -u <origin or first remote> HEAD`.
pub const PushRequest = struct {
    workspace_id: []const u8,
    root: []const u8,
    /// Chat whose committed transcript rows are marked pushed afterwards.
    local_thread_id: ?[]const u8 = null,
    /// Optional client idempotency key. A repeat with the same key (same
    /// workspace) within 10 minutes returns the first result; a repeat while
    /// it runs gets `in_progress`. At most 16 keys are remembered.
    request_id: ?[]const u8 = null,
};

/// Result of `git.changes.push` and `git.changes.pull_push`.
pub const PullPushResult = struct {
    root: []const u8,
    /// `pushed`, `rejected` (remote has commits you don't), or `failed`.
    push: []const u8,
    push_message: ?[]const u8 = null,
    /// Rows of the request's `local_thread_id` marked pushed by this push.
    updated_rows: []const UpdatedRow = &.{},
    // What a `pushed` result published (null otherwise, and from older
    // daemons):
    /// Commits the upstream had not seen (for a first publish: commits on no
    /// remote-tracking ref).
    commits: ?u32 = null,
    /// Short sha and subject of the pushed HEAD.
    head: ?[]const u8 = null,
    subject: ?[]const u8 = null,
    /// Upstream after the push, e.g. `origin/main`.
    upstream: ?[]const u8 = null,
    /// Web page of the pushed HEAD on the forge
    /// (`https://<host>/<owner>/<repo>/commit/<full sha>`), derived from the
    /// push remote's URL like the transcript row's `remote` line.
    remote_url: ?[]const u8 = null,
};

pub const WorkspaceRequest = struct {
    workspace_id: []const u8,
};

pub const WorkspaceOwner = struct {
    local_thread_id: []const u8,
    /// Never empty; falls back to `Chat <last 6 id chars>`.
    title: []const u8,
    /// The claim is a guess (overlapping turns without edit evidence).
    unclear: bool = false,
};

pub const WorkspaceFile = struct {
    /// Repository-relative path.
    path: []const u8,
    /// `modified`, `added`, or `deleted` (untracked files are `added`).
    status: []const u8,
    untracked: bool = false,
    /// Workspace-wide, not relative to one chat: `unassigned` (no chat
    /// claimed it), `mine` (one chat), `unclear` (one uncertain claim), or
    /// `shared` (several chats).
    ownership: []const u8,
    owners: []const WorkspaceOwner = &.{},
    additions: u32 = 0,
    deletions: u32 = 0,
    binary: bool = false,
};

pub const WorkspaceRepo = struct {
    root: []const u8,
    /// Last path component of `root`.
    name: []const u8,
    head: ?[]const u8 = null,
    /// Same meaning as the `RepoStatus` fields.
    branch: ?[]const u8 = null,
    default_branch: ?[]const u8 = null,
    is_default_branch: bool = false,
    upstream: ?[]const u8 = null,
    ahead: u32 = 0,
    behind: u32 = 0,
    has_remote: bool = false,
    /// Too many dirty paths to list (or over the response's
    /// `MAX_WORKSPACE_FILES` budget); `files` is empty.
    too_many_files: bool = false,
    /// Sorted by path; empty for a clean repository.
    files: []const WorkspaceFile = &.{},
};

/// Repositories reachable from the workspace (its folder, configured extra
/// folders, and any repository holding the workspace's claims), each with its
/// uncommitted changes against HEAD.
pub const WorkspaceResult = struct {
    workspace_id: []const u8,
    /// Claims revision, as in `SummaryResult`.
    revision: u64 = 0,
    repos: []const WorkspaceRepo = &.{},
};

/// Files listed across all repositories of one `git.changes.workspace`
/// response (keeps it under the 1 MiB remote-runtime message limit).
pub const MAX_WORKSPACE_FILES: usize = 2000;

/// Patches larger than this come back `truncated` with no text.
pub const MAX_FILE_PATCH_BYTES: u64 = 256 * 1024;

pub const FilePatchRequest = struct {
    workspace_id: []const u8,
    /// A `WorkspaceRepo.root` of this workspace; others are refused.
    root: []const u8,
    path: []const u8,
    /// Unchanged lines around each change (`git diff -U`); null means 3.
    /// The view asks for a large value to expand collapsed context.
    context_lines: ?u32 = null,
};

pub const FilePatchResult = struct {
    root: []const u8,
    path: []const u8,
    /// The file is no longer dirty; the other fields are empty.
    clean: bool = false,
    status: []const u8 = "modified",
    binary: bool = false,
    truncated: bool = false,
    /// Why there is no patch, as a sentence to show, when it isn't the size.
    /// `truncated` is true then, too.
    preview_note: ?[]const u8 = null,
    additions: u32 = 0,
    deletions: u32 = 0,
    /// Echo of the request's `context_lines`.
    context_lines: ?u32 = null,
    /// Unified diff (`diff --git` header and hunks); null when clean,
    /// binary, or truncated.
    patch: ?[]const u8 = null,
};

/// Which repository: `root` when the client knows it (a `RepoStatus.root` or
/// a pushed `PullPushResult.root`), else the chat's route, exactly as in
/// `StatusRequest`; the daemon then picks the first eligible repository.
pub const PrPrepareRequest = struct {
    workspace_id: []const u8,
    local_thread_id: []const u8,
    root: ?[]const u8 = null,
    repository_id: ?[]const u8 = null,
    relative_cwd: ?[]const u8 = null,
    project_path: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
};

pub const PullRequest = struct {
    number: u32,
    /// `https://github.com/<owner>/<repo>/pull/<number>`.
    url: []const u8,
    title: []const u8 = "",
    draft: bool = false,
};

pub const PrPrepareResult = struct {
    root: []const u8,
    /// Last path component of `root`.
    name: []const u8,
    branch: []const u8,
    /// Base branch the PR targets (the remote default branch).
    base: []const u8,
    /// `owner/repo` on GitHub.
    repository: []const u8,
    /// Commits on `branch` that `base` does not have.
    commits: u32,
    /// Their subjects, oldest first (at most 50).
    subjects: []const []const u8 = &.{},
    /// Text built from the commits, used when the model is unavailable:
    /// one commit gives its subject and body; several give a title from the
    /// branch name and a list of subjects.
    title: []const u8,
    body: []const u8 = "",
    /// The PR already open for `branch`; clients show it instead of creating.
    existing: ?PullRequest = null,
    /// Issues the chat is linked to (`chat.issue.link`); `body` already ends
    /// with a `Closes #N` line for each linked issue it did not close.
    issues: []const @import("issue_protocol.zig").IssueRef = &.{},
};

pub const PrMessageRequest = struct {
    workspace_id: []const u8,
    /// A `PrPrepareResult.root`.
    root: []const u8,
    local_thread_id: ?[]const u8 = null,
};

pub const PrMessageResult = struct {
    title: []const u8,
    body: []const u8,
    provider: []const u8,
    model: []const u8,
};

pub const PrCreateRequest = struct {
    workspace_id: []const u8,
    /// A `PrPrepareResult.root`.
    root: []const u8,
    /// Chat that receives the transcript row.
    local_thread_id: ?[]const u8 = null,
    /// Single line, at most 256 bytes after trimming; required.
    title: []const u8,
    /// Markdown; at most 60 KiB.
    body: []const u8 = "",
    draft: bool = false,
};

pub const PrCreateResult = struct {
    root: []const u8,
    branch: []const u8,
    base: []const u8,
    pull_request: PullRequest,
    /// The PR was already open; nothing was created.
    existing: bool = false,
    /// UI-only transcript row id; null when none was written.
    transcript_message_id: ?[]const u8 = null,
};

/// Which pull request: `number` in `root` (a `PrPrepareResult.root` or
/// `PrStatusResult.root`), else the current branch's newest PR. Without
/// `root` the chat's route picks the repository, as in `PrPrepareRequest`.
pub const PrStatusRequest = struct {
    workspace_id: []const u8,
    local_thread_id: ?[]const u8 = null,
    root: ?[]const u8 = null,
    repository_id: ?[]const u8 = null,
    relative_cwd: ?[]const u8 = null,
    project_path: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    number: ?u32 = null,
    /// Fill `merge_options` (one more gh call).
    include_merge_options: bool = false,
    /// Add failed job log excerpts to `failure_summary` (slow; user action only).
    include_failure_logs: bool = false,
};

pub const PrCheck = struct {
    name: []const u8,
    /// Actions workflow name; empty for commit statuses and external apps.
    workflow: []const u8 = "",
    /// `pass`, `fail`, `pending`, `skipping` or `cancel`.
    state: []const u8,
    /// Details page (an Actions job, or a status's target URL); may be empty.
    link: []const u8 = "",
};

pub const PrChecks = struct {
    /// `none`, `pending`, `passing` or `failing`.
    rollup: []const u8,
    passed: u32 = 0,
    /// Failed and cancelled checks.
    failed: u32 = 0,
    pending: u32 = 0,
    skipped: u32 = 0,
    /// Failing, pending, passing, then skipped; at most `MAX_PR_CHECKS`.
    items: []const PrCheck = &.{},
    /// Checks left out of `items` by the cap.
    omitted: u32 = 0,
};

pub const PrMergeOptions = struct {
    /// Allowed methods in display order, from `squash`, `merge`, `rebase`.
    methods: []const []const u8 = &.{},
    /// What `pr_merge` uses when `method` is null.
    default_method: []const u8 = "squash",
    /// The repository allows auto-merge (`pr_merge` with `auto`).
    auto_merge_allowed: bool = false,
    /// GitHub deletes head branches after a merge on its own.
    delete_branch_on_merge: bool = false,
};

pub const PrStatusResult = struct {
    root: []const u8,
    /// `owner/repo` on GitHub.
    repository: []const u8,
    pull_request: PullRequest,
    /// `open`, `draft`, `merged` or `closed`.
    state: []const u8,
    head: []const u8,
    base: []const u8,
    /// Head commit the checks ran on; echo it as `PrMergeRequest.head_sha`.
    head_sha: []const u8 = "",
    /// `mergeable`, `conflicting` or `unknown` (GitHub is still computing).
    mergeable: []const u8 = "unknown",
    /// GitHub's mergeStateStatus, lowercased (`clean`, `blocked`, `behind`,
    /// `dirty`, `draft`, `has_hooks`, `unstable`, `unknown`).
    merge_state: []const u8 = "unknown",
    /// `approved`, `changes_requested`, `review_required`, or null.
    review_decision: ?[]const u8 = null,
    auto_merge_enabled: bool = false,
    checks: PrChecks,
    /// `checks.rollup` is `none`, but checks are expected (see "Pull request
    /// status and merge").
    checks_expected: bool = false,
    /// With `checks_expected`: `PR_CHECKS_EXPECTED_RECENT_PUSH` (GitHub has
    /// not reported a fresh push's checks yet) or
    /// `PR_CHECKS_EXPECTED_EARLIER_COMMITS` (this PR's earlier commits ran
    /// checks, its head has none; no time limit). Null from older daemons.
    checks_expected_reason: ?[]const u8 = null,
    /// With `include_merge_options` (null if GitHub did not answer).
    merge_options: ?PrMergeOptions = null,
    /// Draft chat message about the failing checks (`rollup` `failing` only).
    failure_summary: ?[]const u8 = null,
};

pub const PrMergeRequest = struct {
    workspace_id: []const u8,
    /// A `PrStatusResult.root`.
    root: []const u8,
    number: u32,
    /// Chat that receives the transcript row.
    local_thread_id: ?[]const u8 = null,
    /// `merge`, `squash` or `rebase`; null for `PrMergeOptions.default_method`.
    method: ?[]const u8 = null,
    /// Delete the remote head branch after an immediate merge.
    delete_branch: bool = false,
    /// Turn on GitHub's auto-merge: merge once the REQUIRED reviews and
    /// checks pass. Never merges at once (`auto_merge_would_merge_now`).
    auto: bool = false,
    /// The user chose "Merge anyway" over failing or running checks.
    override_checks: bool = false,
    /// The `PrStatusResult.head_sha` the user saw.
    head_sha: ?[]const u8 = null,
};

pub const PrMergeResult = struct {
    root: []const u8,
    pull_request: PullRequest,
    method: []const u8,
    /// `merged` or `auto_merge_enabled`.
    outcome: []const u8,
    /// The remote head branch is gone (deleted here or by GitHub).
    branch_deleted: bool = false,
    /// Why `delete_branch` did not delete it; the merge itself succeeded.
    branch_delete_error: ?[]const u8 = null,
    /// UI-only transcript row id; null when none was written.
    transcript_message_id: ?[]const u8 = null,
};

pub const PrReadyRequest = struct {
    workspace_id: []const u8,
    /// A `PrStatusResult.root`.
    root: []const u8,
    number: u32,
    local_thread_id: ?[]const u8 = null,
};

pub const PrReadyResult = struct {
    root: []const u8,
    pull_request: PullRequest,
};

pub const ConfigCommitSetRequest = struct {
    /// `auto`, `codex`, `claude`, `cursor`, or `opencode`.
    commit_message_provider: ?[]const u8 = null,
    /// Empty string clears back to the provider default.
    commit_message_model: ?[]const u8 = null,
    /// `commit` or `commit_and_push`.
    commit_default_action: ?[]const u8 = null,
};

pub const ConfigCommitSnapshot = struct {
    commit_message_provider: []const u8 = "auto",
    /// Explicit model for a fixed provider; null uses the provider default.
    commit_message_model: ?[]const u8 = null,
    commit_default_action: []const u8 = "commit",
};
