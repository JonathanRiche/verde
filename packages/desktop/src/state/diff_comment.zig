//! Desktop compatibility exports for the shared diff-comment formatter
//! (`verde_remote.diff_comment`, also used by the mobile and web clients):
//! composer drafts that comment on a diff ("About your edit to @path …").
//! `AppState.beginDiffCommentDraft` and `beginDiffLinesCommentDraft` apply
//! the result to the composer.

const remote = @import("verde_remote").diff_comment;

pub const MAX_SNIPPET_LINES = remote.MAX_SNIPPET_LINES;
pub const MAX_SNIPPET_BYTES = remote.MAX_SNIPPET_BYTES;
pub const Side = remote.Side;
pub const LineRange = remote.LineRange;
pub const Counts = remote.Counts;
pub const Request = remote.Request;
pub const mentionPath = remote.mentionPath;
pub const snippetCounts = remote.snippetCounts;
pub const formatDraft = remote.formatDraft;
pub const lineSummary = remote.lineSummary;

test {
    _ = remote;
}
