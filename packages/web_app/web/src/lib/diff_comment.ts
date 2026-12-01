/**
 * Composer drafts that comment on a diff ("About your edit to @path …").
 * Port of the Zig formatter in `diff_comment.zig` (desktop
 * `packages/desktop/src/state/diff_comment.zig`, shared with mobile as
 * `packages/client_core/src/shared/diff_comment.zig`); the output must stay
 * byte-identical (diff_comment.test.js mirrors the Zig tests one for one, so
 * change both together). Two entry points share one format:
 * - a whole file (transcript diff cards): `+A/-D` plus the edited line
 *   ranges taken from the patch's hunk headers, then the cursor;
 * - picked lines (the Changes panel): `+A/-D`, the exact line range, and the
 *   picked diff lines quoted in a fenced `diff` block, capped so a large
 *   selection cannot bury the note.
 * Limits count UTF-8 bytes, like the Zig original. Pure string building.
 */
import { type DiffItem, type DiffLine, type DiffLineSelection, lineNumberOn } from './diff_lines'

/// Quoted diff lines beyond these limits are dropped (whole lines) and
/// summarized as "… N more lines"; the agent can open the file for more.
export const MAX_SNIPPET_LINES = 40
export const MAX_SNIPPET_BYTES = 4 * 1024

export type Side = 'new' | 'old'

/// 1-based inclusive line range on one side of a diff.
export interface LineRange { side: Side; first: number; last: number }

export interface Counts { additions: number; deletions: number }

export interface DiffCommentRequest {
  /// Mention path (already relativized; see `mentionPath`).
  path: string
  additions: number
  deletions: number
  /// Whole-file form: "lines 12-18, 40" from `lineSummary`.
  line_summary?: string | null
  /// Picked-lines form: the exact range and the `-`/`+`/` ` lines.
  lines?: LineRange | null
  snippet?: string | null
}

const encoder = new TextEncoder()
const decoder = new TextDecoder()

const trimEndChars = (value: string, chars: string): string => {
  let end = value.length
  while (end > 0 && chars.includes(value[end - 1])) end -= 1
  return value.slice(0, end)
}
const trimChars = (value: string, chars: string): string => {
  let start = 0
  while (start < value.length && chars.includes(value[start])) start += 1
  return trimEndChars(value.slice(start), chars)
}

/// Project-relative path for an @-mention when `path` lies inside
/// `project_path`, else `path` unchanged (absolute paths stay exact).
export function mentionPath(path: string, project_path: string): string {
  const base = trimEndChars(project_path, '/')
  if (base.length === 0 || !path.startsWith('/') || !path.startsWith(base)) return path
  const rest = path.slice(base.length)
  if (rest.length > 1 && rest[0] === '/') return rest.slice(1)
  return path
}

/// `+`/`-` line counts of a quoted diff snippet.
export function snippetCounts(snippet: string): Counts {
  const counts: Counts = { additions: 0, deletions: 0 }
  for (const line of snippet.split('\n')) {
    if (line[0] === '+') counts.additions += 1
    else if (line[0] === '-') counts.deletions += 1
  }
  return counts
}

/// Returns `draft` with the comment prefix appended (on a new line when the
/// draft already has text). Ends where the user types.
export function formatDraft(draft: string, request: DiffCommentRequest): string {
  const lines = request.lines ?? null
  const summary = request.line_summary ?? null
  let out = draft
  if (draft.length > 0 && !draft.endsWith('\n')) out += '\n'
  out += `About your edit to @${request.path} (`
  if (request.additions > 0 || request.deletions > 0 || lines === null) {
    out += `+${request.additions}/-${request.deletions}`
    if (lines !== null || summary !== null) out += ', '
  }
  if (lines !== null) out += rangeText(lines)
  else if (summary !== null) out += summary
  const snippet = request.snippet ?? ''
  if (lines === null || trimChars(snippet, '\r\n').length === 0) return `${out}): `
  return `${out}):\n${quotedSnippet(snippet)}`
}

/// Formats the new-file line ranges touched by a unified-diff patch, e.g.
/// "lines 12-18, 40", so a diff comment names the exact edit. Lists at most
/// four hunks and rolls the rest up as "+N more". Null when the patch has no
/// parseable `@@` hunk headers.
export function lineSummary(patch: string): string | null {
  // Beyond this many ranges the prefix stops reading as a pointer and starts
  // crowding out the user's actual comment.
  const MAX_LISTED_HUNKS = 4
  let out = ''
  let hunk_count = 0
  for (const line of patch.split('\n')) {
    if (!line.startsWith('@@')) continue
    // The first '+' in a valid header starts the new-side "+start,count".
    const plus = line.indexOf('+')
    if (plus < 0) continue
    const rest = line.slice(plus + 1)
    const digits = /^[0-9]*/.exec(rest)![0]
    if (digits.length === 0) continue
    const start = parseU32(digits)
    if (start === null) continue
    let count = 1
    if (rest[digits.length] === ',') count = parseU32(/^[0-9]*/.exec(rest.slice(digits.length + 1))![0]) ?? 1
    hunk_count += 1
    if (hunk_count > MAX_LISTED_HUNKS) continue
    const lead = hunk_count === 1 ? 'lines ' : ', '
    out += count <= 1 ? `${lead}${start}` : `${lead}${start}-${start + count - 1}`
  }
  if (hunk_count === 0 || out.length === 0) return null
  if (hunk_count > MAX_LISTED_HUNKS) out += `, +${hunk_count - MAX_LISTED_HUNKS} more`
  return out
}

/// Zig `parseInt(u32, ...)`: null when empty or out of range.
function parseU32(digits: string): number | null {
  if (digits.length === 0) return null
  const value = Number(digits)
  return Number.isSafeInteger(value) && value <= 0xffff_ffff ? value : null
}

function rangeText(range: LineRange): string {
  const side = range.side === 'old' ? 'old ' : ''
  const last = Math.max(range.last, range.first)
  return last === range.first ? `${side}line ${range.first}` : `${side}lines ${range.first}-${last}`
}

/// The kept part of `snippet`: whole lines within both caps (a lone
/// oversized first line is cut at a UTF-8 boundary), plus the number of
/// lines dropped.
export function capSnippet(snippet: string): { text: string; omitted: number } {
  const body = encoder.encode(trimEndChars(snippet, '\r\n'))
  let end = 0
  let kept = 0
  let total = 0
  let full = false
  let line_start = 0
  while (line_start <= body.length) {
    let line_end = body.indexOf(0x0a, line_start)
    if (line_end < 0) line_end = body.length
    const line_len = line_end - line_start
    total += 1
    if (!full) {
      const next_end = kept === 0 ? line_len : end + 1 + line_len
      if (kept === MAX_SNIPPET_LINES || next_end > MAX_SNIPPET_BYTES) {
        full = true
        if (kept === 0) {
          // One huge line: keep a valid UTF-8 prefix of it.
          let cut = Math.min(line_len, MAX_SNIPPET_BYTES)
          while (cut > 0 && cut < line_len && (body[line_start + cut] & 0xc0) === 0x80) cut -= 1
          end = cut
          kept = 1
        }
      } else {
        end = next_end
        kept += 1
      }
    }
    line_start = line_end + 1
  }
  return { text: decoder.decode(body.subarray(0, end)), omitted: total - kept }
}

function quotedSnippet(snippet: string): string {
  const kept = capSnippet(snippet)
  // A quoted line containing a fence gets a longer one so it cannot close early.
  let ticks = 3
  let run = 0
  for (const char of kept.text) {
    run = char === '`' ? run + 1 : 0
    ticks = Math.max(ticks, run + 1)
  }
  const fence = '`'.repeat(ticks)
  let out = `${fence}diff\n`
  for (const line of kept.text.split('\n')) out += `${trimEndChars(line, '\r')}\n`
  out += `${fence}\n`
  if (kept.omitted > 0) out += `(… ${kept.omitted} more line${kept.omitted === 1 ? '' : 's'} not shown)\n`
  return out
}

// ---- Web diff views → request ------------------------------------------------

/// What a comment on picked diff lines quotes: the `-`/`+`/` ` lines and the
/// range desktop's `DiffSelection.promptLines` would cite for them (the new
/// side whenever a line has a new-side number, else the old side).
export interface PickedLines { lines: LineRange; snippet: string }

const PREFIX: Partial<Record<DiffLine['kind'], string>> = { add: '+', del: '-', ctx: ' ' }

/// Quotes `picked` code lines (context, additions, deletions) in order.
export function pickedLines(picked: DiffLine[]): PickedLines | null {
  let old_range: [number, number] | null = null
  let new_range: [number, number] | null = null
  const out: string[] = []
  for (const line of picked) {
    const prefix = PREFIX[line.kind]
    if (!prefix) continue
    out.push(`${prefix}${line.text}`)
    if (line.old_no != null) old_range = old_range ? [Math.min(old_range[0], line.old_no), Math.max(old_range[1], line.old_no)] : [line.old_no, line.old_no]
    if (line.new_no != null) new_range = new_range ? [Math.min(new_range[0], line.new_no), Math.max(new_range[1], line.new_no)] : [line.new_no, line.new_no]
  }
  const range = new_range ? { side: 'new' as const, first: new_range[0], last: new_range[1] }
    : old_range ? { side: 'old' as const, first: old_range[0], last: old_range[1] } : null
  if (!range || out.length === 0) return null
  return { lines: range, snippet: `${out.join('\n')}\n` }
}

/// The lines a Changes-panel line selection highlights (numbers on its side
/// within the range), quoted for a comment.
export function selectionComment(lines: DiffLine[], selection: DiffLineSelection): PickedLines | null {
  return pickedLines(lines.filter((line) => {
    const number = lineNumberOn(line, selection.side)
    return number != null && number >= selection.start && number <= selection.end
  }))
}

/// A run of code lines with at least one change between collapsed-context
/// rows (desktop `diff_render.ChangeBlock`): what a per-hunk Comment covers.
/// `anchor` is the fold row above the run (its key), or null for the run at
/// the top of the diff, where the desktop draws the hunk header.
export interface ChangeBlock { anchor: number | null; lines: DiffLine[] }

export function changeBlocks(items: DiffItem[]): ChangeBlock[] {
  const blocks: ChangeBlock[] = []
  let anchor: number | null = null
  let run: DiffLine[] = []
  const finish = () => {
    if (run.some((line) => line.kind === 'add' || line.kind === 'del')) blocks.push({ anchor, lines: run })
    run = []
  }
  for (const item of items) {
    if (item.kind === 'fold') { finish(); anchor = item.fold.key; continue }
    if (item.line.kind === 'add' || item.line.kind === 'del' || item.line.kind === 'ctx') run.push(item.line)
  }
  finish()
  return blocks
}

// ---- Target chat ---------------------------------------------------------------

/// Chat a comment on `file` belongs to (desktop `commentTargetThreadId`): the
/// chat the view is filtered to, else the file's one confident claimant.
/// Null when attribution is ambiguous (unassigned, shared, or a guessed
/// claim); the caller then uses the focused chat.
export function commentTargetThreadId(
  filter: string,
  file: { owners: ReadonlyArray<{ local_thread_id: string; unclear: boolean }> } | null | undefined,
): string | null {
  if (filter !== 'all' && filter !== 'unassigned' && filter.length > 0) return filter
  if (!file || file.owners.length !== 1 || file.owners[0].unclear) return null
  return file.owners[0].local_thread_id || null
}
