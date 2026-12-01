/**
 * GitHub issue intake (daemon `issue.list`, `issue.view`, `chat.issue.link`;
 * contract in headless issue_protocol.zig). The daemon runs `gh`; this module
 * holds the thin RPC wrappers, the composer chip state, the picker's list and
 * search state, and a port of client_core `shared/issue_context.zig` (context
 * block parsing for transcript cards, pasted URL detection, prompt
 * composition). The port reads the same fixtures as the Zig tests
 * (`issues.test.js`), so keep the two in step.
 */
import { createSignal } from 'solid-js'

import { unwrapResult } from './live'
import type { IssueRef, RpcEnvelope } from './types'

export type { IssueRef } from './types'

export const DEFAULT_ISSUE_PROMPT = 'Resolve this GitHub issue.'
export const DEFAULT_PULL_REQUEST_PROMPT = 'Address the review feedback on this pull request.'
export const MAX_ISSUES_PER_MESSAGE = 3
export const DEFAULT_LIST_LIMIT = 50
export const LIST_LIMIT_STEP = 50
export const MAX_LIST_LIMIT = 200
export const MAX_REFERENCE_BYTES = 512
export const SEARCH_DEBOUNCE_MS = 300
export const SEARCH_MIN_CHARS = 2
export const ISSUE_COMMAND_USAGE = 'Usage: /issue <number|owner/repo#n|url>'
export const ASSIGNED_FALLBACK_NOTE = 'Nothing is assigned to you here; showing open issues.'

// ---------------------------------------------------------------------------
// Wire types (issue_protocol.zig)

export type IssueKind = 'issue' | 'pull_request'
export type IssueFilter = 'assigned' | 'open' | 'created'

export interface IssueRepo { root: string; name: string; host: string; repository: string; remote: string }
export interface IssueLabel { name: string; color?: string }
export interface LinkedChat { local_thread_id: string; title?: string }

export interface IssueSummary {
  ref: IssueRef
  state: string
  labels?: IssueLabel[]
  assignees?: string[]
  author?: string
  updated_at?: string
  pinned?: boolean
  chats?: LinkedChat[]
}

export interface IssueListResult {
  repo: IssueRepo
  candidates?: IssueRepo[]
  issues: IssueSummary[]
  truncated?: boolean
  cached_at_ms?: number
}

export interface IssueViewResult {
  summary: IssueSummary
  state_reason?: string | null
  milestone?: string | null
  body_bytes?: number
  comments_total?: number
  comments_included?: number
  review_comments_included?: number
  image_links?: number
  context_text: string
  truncated?: boolean
  cached_at_ms?: number
}

export interface ChatIssueLinkResult { links?: IssueRef[]; store_revision?: number }

export interface IssueListParams {
  workspace_id: string
  root?: string | null
  local_thread_id?: string | null
  filter?: IssueFilter
  query?: string
  labels?: string[]
  state?: 'open' | 'closed' | 'all'
  limit?: number
  refresh?: boolean
}

export interface IssueViewParams {
  workspace_id: string
  reference: string
  root?: string | null
  local_thread_id?: string | null
  refresh?: boolean
}

export interface IssueError { code: string; message: string }
export type IssueOutcome<T> = { ok: true; value: T } | { ok: false; error: IssueError }

/// Codes the daemon uses when a pasted URL is simply not something this
/// workspace can read; a paste then stays plain text with no chip.
export const SILENT_PASTE_ERRORS: ReadonlySet<string> = new Set(['not_workspace_repository', 'invalid_reference'])

// ---------------------------------------------------------------------------
// RPC wrappers

type Call = (method: string, params: unknown) => Promise<RpcEnvelope>

const unsupported = (code: string | undefined) => code === 'method_not_found' || code === 'unsupported' || code === 'unknown_method'

/// The daemon's one-line message, verbatim; a fallback only when it sent none.
export function issueErrorText(code: string | undefined, message: string | undefined): string {
  if (unsupported(code)) return 'Restart Verde to use GitHub issues (the running daemon is older than this app).'
  const text = (message ?? '').split('\n').map((line) => line.trim()).find(Boolean)
  if (text) return text
  switch (code) {
    case 'gh_missing': return 'Install the GitHub CLI (gh) on the Verde host to read issues.'
    case 'gh_unauthenticated': return 'Sign in to the GitHub CLI on the Verde host (gh auth login).'
    case 'not_github': return 'This workspace has no GitHub remote.'
    case 'issue_not_found': return 'GitHub has no such issue or pull request.'
    case 'in_progress': return 'GitHub is still answering an earlier request. Try again in a moment.'
    default: return 'Could not read GitHub issues.'
  }
}

export async function callIssue<T>(call: Call, method: string, params: unknown): Promise<IssueOutcome<T>> {
  let response: RpcEnvelope
  try {
    response = await call(method, params)
  } catch (error) {
    return { ok: false, error: { code: 'transport', message: error instanceof Error && error.message ? error.message : 'Could not reach Verde.' } }
  }
  if (response.error || response.ok === false) {
    const raw = response.error as { code?: string; message?: string } | string | undefined
    const code = typeof raw === 'string' ? raw : raw?.code
    const message = typeof raw === 'string' ? undefined : raw?.message
    return { ok: false, error: { code: code ?? 'failed', message: issueErrorText(code, message) } }
  }
  const value = unwrapResult<T>(response)
  if (!value || typeof value !== 'object') return { ok: false, error: { code: 'invalid_response', message: 'Verde sent an unreadable issue response.' } }
  return { ok: true, value }
}

const asArray = <T>(value: unknown): T[] => Array.isArray(value) ? value as T[] : []

function normalizeSummary(summary: IssueSummary): IssueSummary {
  return { ...summary, labels: asArray(summary.labels), assignees: asArray(summary.assignees), chats: asArray(summary.chats) }
}

export function normalizeListResult(value: IssueListResult): IssueListResult | null {
  if (!value.repo || typeof value.repo !== 'object') return null
  return {
    ...value,
    candidates: asArray(value.candidates),
    issues: asArray<IssueSummary>(value.issues).filter((row) => row?.ref && typeof row.ref.key === 'string').map(normalizeSummary),
  }
}

export function normalizeViewResult(value: IssueViewResult): IssueViewResult | null {
  if (!value.summary?.ref || typeof value.context_text !== 'string') return null
  return { ...value, summary: normalizeSummary(value.summary) }
}

export function createIssueApi(call: Call) {
  return {
    async list(params: IssueListParams): Promise<IssueOutcome<IssueListResult>> {
      const outcome = await callIssue<IssueListResult>(call, 'issue.list', withoutNulls(params))
      if (!outcome.ok) return outcome
      const value = normalizeListResult(outcome.value)
      return value ? { ok: true, value } : { ok: false, error: { code: 'invalid_response', message: 'Verde sent an unreadable issue list.' } }
    },
    async view(params: IssueViewParams): Promise<IssueOutcome<IssueViewResult>> {
      const outcome = await callIssue<IssueViewResult>(call, 'issue.view', withoutNulls(params))
      if (!outcome.ok) return outcome
      const value = normalizeViewResult(outcome.value)
      return value ? { ok: true, value } : { ok: false, error: { code: 'invalid_response', message: 'Verde sent an unreadable issue.' } }
    },
    async link(params: { workspace_id: string; local_thread_id: string; ref: IssueRef; linked?: boolean }): Promise<IssueOutcome<ChatIssueLinkResult>> {
      return callIssue<ChatIssueLinkResult>(call, 'chat.issue.link', { ...params, linked: params.linked ?? true })
    },
  }
}

function withoutNulls<T extends object>(params: T): Partial<T> {
  return Object.fromEntries(Object.entries(params).filter(([, value]) => value !== null && value !== undefined)) as Partial<T>
}

// ---------------------------------------------------------------------------
// Context blocks (port of client_core shared/issue_context.zig)

const TAGS: ReadonlyArray<{ kind: IssueKind; tag: string }> = [
  { kind: 'issue', tag: 'github_issue' },
  { kind: 'pull_request', tag: 'github_pull_request' },
]

export interface IssueBlock {
  kind: IssueKind
  repository: string
  number: number
  url: string
  title: string
  state: string
  /// Text between the opening and closing tag lines.
  content: string
  /// UTF-16 range of the whole block, tags included.
  start: number
  end: number
}

export type IssueSegment = { kind: 'text'; text: string } | { kind: 'block'; block: IssueBlock }

/// `std.mem.trim` over an ASCII set.
function trimSet(text: string, set: string): string {
  let start = 0, end = text.length
  while (start < end && set.includes(text[start])) start++
  while (end > start && set.includes(text[end - 1])) end--
  return text.slice(start, end)
}
const trimEndSet = (text: string, set: string) => {
  let end = text.length
  while (end > 0 && set.includes(text[end - 1])) end--
  return text.slice(0, end)
}
const WHITESPACE = ' \t\r\n'

/// `std.fmt.parseInt(u32, text, 10)`: optional sign, `_` separators between
/// digits, overflow and negatives other than zero rejected.
export function parseU32(text: string): number | null {
  let digits = text
  let negative = false
  if (digits.startsWith('+')) digits = digits.slice(1)
  else if (digits.startsWith('-')) { digits = digits.slice(1); negative = true }
  if (!digits || digits[0] === '_' || digits.at(-1) === '_') return null
  let value = 0
  for (const char of digits) {
    if (char === '_') continue
    if (char < '0' || char > '9') return null
    const digit = char.charCodeAt(0) - 48
    if (negative) { if (digit !== 0) return null; continue }
    value = value * 10 + digit
    if (value > 0xffff_ffff) return null
  }
  return value
}

function findOpen(body: string, from: number): { start: number; kind: IssueKind } | null {
  let index = from
  for (;;) {
    const lt = body.indexOf('<', index)
    if (lt < 0) return null
    index = lt + 1
    if (lt > 0 && body[lt - 1] !== '\n') continue
    for (const { kind, tag } of TAGS) {
      if (body.startsWith(`<${tag} v="1"`, lt)) return { start: lt, kind }
    }
  }
}

function attribute(line: string, name: string): string | null {
  const needle = ` ${name}="`
  const at = line.indexOf(needle)
  if (at < 0) return null
  const start = at + needle.length
  const end = line.indexOf('"', start)
  return end < 0 ? null : line.slice(start, end)
}

function parseAt(body: string, start: number, kind: IssueKind): IssueBlock | null {
  const lineEnd = body.indexOf('\n', start)
  if (lineEnd < 0) return null
  const openLine = trimEndSet(body.slice(start, lineEnd), '\r')
  if (!openLine.endsWith('>')) return null
  const repository = attribute(openLine, 'repo')
  const numberText = attribute(openLine, 'number')
  if (repository === null || numberText === null) return null
  const number = parseU32(numberText)
  if (number === null) return null
  const url = attribute(openLine, 'url') ?? ''
  const tag = TAGS.find((row) => row.kind === kind)!.tag
  const close = `\n</${tag}>`
  const closeAt = body.indexOf(close, lineEnd)
  if (closeAt < 0) return null
  let end = closeAt + close.length
  if (end < body.length && body[end] !== '\n' && body[end] !== '\r') return null
  // An empty block (closing tag right after the opening line) has no content.
  const content = closeAt > lineEnd ? body.slice(lineEnd + 1, closeAt) : ''
  if (end < body.length && body[end] === '\r') end += 1

  let title = '', state = ''
  const lines = content.split('\n')
  const first = trimEndSet(lines[0] ?? '', '\r')
  const paren = first.indexOf('(')
  if (paren >= 0) {
    const tail = first.slice(paren + 1)
    const stops = [tail.indexOf(')'), tail.indexOf(',')].filter((at) => at >= 0)
    state = trimSet(tail.slice(0, stops.length ? Math.min(...stops) : tail.length), ' ')
  }
  for (const raw of lines.slice(1)) {
    const line = trimEndSet(raw, '\r')
    if (line.startsWith('Title: ')) { title = trimSet(line.slice('Title: '.length), ' '); break }
  }
  return { kind, repository, number, url, title, state, content, start, end }
}

/// The first well-formed block at or after `from`, or null.
export function nextIssueBlock(body: string, from = 0): IssueBlock | null {
  let search = from
  while (search < body.length) {
    const open = findOpen(body, search)
    if (!open) return null
    const block = parseAt(body, open.start, open.kind)
    if (block) return block
    search = open.start + 1
  }
  return null
}

export const hasIssueBlock = (body: string): boolean => nextIssueBlock(body, 0) !== null

/// A body as alternating user text and blocks; text is trimmed of the blank
/// lines around blocks and empty text is skipped (Zig `Segments`).
export function issueSegments(body: string): IssueSegment[] {
  const out: IssueSegment[] = []
  let index = 0
  while (index < body.length) {
    const found = nextIssueBlock(body, index)
    const textEnd = found ? found.start : body.length
    const text = trimSet(body.slice(index, textEnd), WHITESPACE)
    if (text) out.push({ kind: 'text', text })
    if (!found) break
    out.push({ kind: 'block', block: found })
    index = found.end
  }
  return out
}

/// The user's own text: everything outside blocks, joined by blank lines.
export function issueUserText(body: string): string {
  return issueSegments(body).flatMap((segment) => segment.kind === 'text' ? [segment.text] : []).join('\n\n')
}

/// "Issue #123 · Title · open" (title and state left out when empty).
export function issueCardLabel(block: Pick<IssueBlock, 'kind' | 'number' | 'title' | 'state'>): string {
  let label = `${block.kind === 'pull_request' ? 'Pull request' : 'Issue'} #${block.number}`
  if (block.title) label += ` · ${block.title}`
  if (block.state) label += ` · ${block.state}`
  return label
}

export const issueKind = (name: string | null | undefined): IssueKind => name === 'pull_request' ? 'pull_request' : 'issue'

export const defaultIssuePrompt = (kind: IssueKind): string => kind === 'pull_request' ? DEFAULT_PULL_REQUEST_PROMPT : DEFAULT_ISSUE_PROMPT

/// The text a client sends: the draft (or the default line for the first
/// attachment's kind when the draft is blank), then each context block after
/// a blank line.
export function composeIssuePrompt(draft: string, firstKind: IssueKind, contexts: readonly string[]): string {
  const trimmed = trimSet(draft, WHITESPACE)
  let out = trimmed || contexts.length === 0 ? trimmed : defaultIssuePrompt(firstKind)
  for (const context of contexts) {
    if (out) out += '\n\n'
    out += trimSet(context, '\r\n')
  }
  return out
}

export interface IssueUrl { host: string; owner: string; repo: string; number: number; kind: IssueKind }

const lowerAscii = (text: string) => text.replace(/[A-Z]/g, (char) => char.toLowerCase())
const isAlnum = (char: string) => /^[A-Za-z0-9]$/.test(char)

function isGithubHost(host: string): boolean {
  const lower = lowerAscii(host)
  if (lower === 'github.com' || lower === 'www.github.com') return true
  if (host.length <= '.ghe.com'.length || !lower.endsWith('.ghe.com')) return false
  return [...host].every((char) => isAlnum(char) || char === '.' || char === '-')
}

const validRepoPart = (part: string) =>
  part.length > 0 && part.length <= 100 && [...part].every((char) => isAlnum(char) || char === '-' || char === '_' || char === '.')

/// One whole pasted GitHub issue or pull request URL, else null (so ordinary
/// pastes are left alone). The daemon decides whether the repository belongs
/// to the workspace.
export function parseIssueUrl(raw: string): IssueUrl | null {
  const text = trimSet(raw, ' \t\r\n<>')
  if (!text || new TextEncoder().encode(text).length > MAX_REFERENCE_BYTES) return null
  if (/[ \t\r\n]/.test(text)) return null
  const lower = lowerAscii(text)
  const rest = lower.startsWith('https://') ? text.slice('https://'.length) : lower.startsWith('http://') ? text.slice('http://'.length) : null
  if (rest === null) return null
  const hostEnd = rest.indexOf('/')
  if (hostEnd < 0) return null
  const host = rest.slice(0, hostEnd)
  if (!isGithubHost(host)) return null
  let path = rest.slice(hostEnd + 1)
  const cut = path.search(/[?#]/)
  if (cut >= 0) path = path.slice(0, cut)
  const [owner, repo, section, digits] = path.split('/')
  if (owner === undefined || repo === undefined || section === undefined || digits === undefined) return null
  if (!validRepoPart(owner) || !validRepoPart(repo)) return null
  const kind: IssueKind | null = section === 'issues' ? 'issue' : section === 'pull' ? 'pull_request' : null
  if (!kind) return null
  const number = parseU32(digits)
  if (!number) return null
  return { host, owner, repo, number, kind }
}

/// The reference to fetch for a composer paste that is exactly one GitHub
/// issue or pull request URL (canonical form, fragment and query dropped).
export function pastedIssueReference(text: string): string | null {
  const url = parseIssueUrl(text)
  return url ? `https://${url.host}/${url.owner}/${url.repo}/${url.kind === 'pull_request' ? 'pull' : 'issues'}/${url.number}` : null
}

/// `/issue` arguments: one reference (`123`, `#123`, `owner/repo#123`, URL).
/// The daemon validates it; this only rejects empty or multi-word input.
export function issueCommandReference(args: string): string | null {
  const text = trimSet(args, WHITESPACE)
  if (!text || /\s/.test(text) || new TextEncoder().encode(text).length > MAX_REFERENCE_BYTES) return null
  return text
}

/// `#123` for the given repository, `owner/repo#123` otherwise.
export function issueShortLabel(ref: Pick<IssueRef, 'repository' | 'key'>, ownRepository?: string | null): string {
  const same = !ownRepository || lowerAscii(ownRepository) === lowerAscii(ref.repository)
  return same ? `#${ref.key}` : `${ref.repository}#${ref.key}`
}

export const sameIssueRef = (a: Pick<IssueRef, 'host' | 'repository' | 'key'>, b: Pick<IssueRef, 'host' | 'repository' | 'key'>) =>
  lowerAscii(a.host) === lowerAscii(b.host) && lowerAscii(a.repository) === lowerAscii(b.repository) && a.key === b.key

/// Only http(s) links open in a new tab.
export function issueWebUrl(ref: Pick<IssueRef, 'url'>): string | null {
  return /^https?:\/\//i.test(ref.url ?? '') ? ref.url : null
}

// ---------------------------------------------------------------------------
// Composer chips

export type IssueChipSource = 'paste' | 'command' | 'picker' | 'badge'

export interface IssueChip {
  id: string
  reference: string
  source: IssueChipSource
  status: 'loading' | 'ready' | 'error'
  view?: IssueViewResult
  error?: IssueError
}

export type AttachOutcome = 'attached' | 'duplicate' | 'limit'

/// The chip's own label: "#123 Title" once loaded, the reference before.
export function issueChipLabel(chip: IssueChip): string {
  const ref = chip.view?.summary.ref
  if (!ref) return chip.reference
  return ref.title ? `#${ref.key} ${ref.title}` : `#${ref.key}`
}

export function issueChipImagesNote(chip: IssueChip): string | null {
  const count = chip.view?.image_links ?? 0
  return count > 0 ? `${count} ${count === 1 ? 'image' : 'images'} not attached` : null
}

function referenceMatches(chip: IssueChip, reference: string): boolean {
  if (chip.reference === reference) return true
  const ref = chip.view?.summary.ref
  const url = parseIssueUrl(reference)
  return Boolean(ref && url && sameIssueRef(ref, { host: url.host, repository: `${url.owner}/${url.repo}`, key: String(url.number) }))
}

/// What a send carries: the composed text and the refs to link afterwards,
/// or why it must wait.
export function issueSendPlan(draft: string, chips: readonly IssueChip[]): { text: string; refs: IssueRef[] } | { error: string } {
  if (chips.some((chip) => chip.status === 'loading')) return { error: 'Wait for the attached issue to finish loading.' }
  if (chips.some((chip) => chip.status === 'error')) return { error: 'Retry or remove the issue that could not be loaded.' }
  const views = chips.flatMap((chip) => chip.view ? [chip.view] : [])
  return {
    text: composeIssuePrompt(draft, issueKind(views[0]?.summary.ref.kind), views.map((view) => view.context_text)),
    refs: views.map((view) => view.summary.ref),
  }
}

/// A chat title for a message that is only issue chips: "#123 Title".
export function issueTitleHint(chips: readonly IssueChip[]): string {
  const ref = chips.find((chip) => chip.view)?.view?.summary.ref
  return ref ? `#${ref.key}${ref.title ? ` ${ref.title}` : ''}` : ''
}

/// Per-composer chips keyed by pane key. `view` runs `issue.view` for one
/// reference; a pasted URL the daemon refuses as foreign or unparseable
/// disappears silently, every other failure stays on the chip with retry.
export function createIssueChips(deps: {
  view: (key: string, reference: string) => Promise<IssueOutcome<IssueViewResult>>
  id?: () => string
}) {
  const [chips, setChips] = createSignal<Record<string, IssueChip[]>>({})
  let counter = 0
  const mint = deps.id ?? (() => `issue-chip-${++counter}`)
  const loads = new Map<string, number>()
  const list = (key: string): IssueChip[] => chips()[key] ?? []
  const write = (key: string, update: (rows: IssueChip[]) => IssueChip[]) =>
    setChips((previous) => ({ ...previous, [key]: update(previous[key] ?? []) }))
  const patch = (key: string, id: string, change: Partial<IssueChip> | null) =>
    write(key, (rows) => change === null ? rows.filter((row) => row.id !== id) : rows.map((row) => row.id === id ? { ...row, ...change } : row))

  const load = async (key: string, id: string) => {
    const generation = (loads.get(id) ?? 0) + 1
    loads.set(id, generation)
    const chip = list(key).find((row) => row.id === id)
    if (!chip) return
    let outcome: IssueOutcome<IssueViewResult>
    try { outcome = await deps.view(key, chip.reference) } catch (error) {
      outcome = { ok: false, error: { code: 'transport', message: error instanceof Error && error.message ? error.message : 'Could not reach Verde.' } }
    }
    if (loads.get(id) !== generation) return
    const current = list(key).find((row) => row.id === id)
    if (!current) return
    if (!outcome.ok) {
      if (current.source === 'paste' && SILENT_PASTE_ERRORS.has(outcome.error.code)) patch(key, id, null)
      else patch(key, id, { status: 'error', error: outcome.error, view: undefined })
      return
    }
    const ref = outcome.value.summary.ref
    // Two references to one issue (`#7` and its URL) keep the first chip.
    if (list(key).some((row) => row.id !== id && row.view && sameIssueRef(row.view.summary.ref, ref))) { patch(key, id, null); return }
    patch(key, id, { status: 'ready', view: outcome.value, error: undefined })
  }

  return {
    list,
    count: (key: string) => list(key).length,
    attach(key: string, reference: string, source: IssueChipSource): AttachOutcome {
      const rows = list(key)
      if (rows.some((row) => referenceMatches(row, reference))) return 'duplicate'
      if (rows.length >= MAX_ISSUES_PER_MESSAGE) return 'limit'
      const id = mint()
      write(key, (current) => [...current, { id, reference, source, status: 'loading' }])
      void load(key, id)
      return 'attached'
    },
    retry(key: string, id: string) {
      if (!list(key).some((row) => row.id === id)) return
      patch(key, id, { status: 'loading', error: undefined })
      void load(key, id)
    },
    remove(key: string, id: string) {
      loads.delete(id)
      patch(key, id, null)
    },
    /// Removes and returns every chip (send); `restore` puts them back.
    take(key: string): IssueChip[] {
      const rows = list(key)
      if (rows.length) write(key, () => [])
      return rows
    },
    restore(key: string, rows: IssueChip[]) {
      if (!rows.length) return
      write(key, (current) => [...rows, ...current.filter((row) => !rows.some((old) => old.id === row.id))].slice(0, MAX_ISSUES_PER_MESSAGE))
    },
  }
}

export type IssueChips = ReturnType<typeof createIssueChips>

export function attachOutcomeNotice(outcome: AttachOutcome): string | null {
  if (outcome === 'limit') return `A message can carry at most ${MAX_ISSUES_PER_MESSAGE} issues.`
  if (outcome === 'duplicate') return 'That issue is already attached.'
  return null
}

// ---------------------------------------------------------------------------
// Picker: local filtering, debounced server search, list state

export interface Timers {
  set: (callback: () => void, ms: number) => unknown
  clear: (handle: unknown) => void
}
const realTimers: Timers = {
  set: (callback, ms) => setTimeout(callback, ms),
  clear: (handle) => clearTimeout(handle as ReturnType<typeof setTimeout>),
}

/// Local match over the fetched list: every word must appear in
/// `#number title labels author assignees`. `label:x` matches label names;
/// other `key:value` GitHub qualifiers are left to the server search.
export function filterIssues(issues: readonly IssueSummary[], query: string): IssueSummary[] {
  const words = lowerAscii(query.trim()).split(/\s+/).filter(Boolean)
  if (!words.length) return [...issues]
  return issues.filter((issue) => {
    const labels = (issue.labels ?? []).map((label) => lowerAscii(label.name))
    const hay = lowerAscii([`#${issue.ref.key}`, issue.ref.title ?? '', ...labels, issue.author ?? '', ...(issue.assignees ?? [])].join(' '))
    return words.every((word) => {
      const colon = word.indexOf(':')
      if (colon > 0) {
        if (word.slice(0, colon) !== 'label') return true
        const name = word.slice(colon + 1).replace(/^"|"$/g, '')
        return !name || labels.some((label) => label.includes(name))
      }
      return hay.includes(word)
    })
  })
}

/// Debounced, latest-wins server search (`git_changes_controller.zig` jobs):
/// queries shorter than `minChars` never reach the server; a newer query or
/// `cancel` makes every older reply stale.
export function createLatestSearch<T>(options: {
  run: (query: string, refresh: boolean) => Promise<T>
  deliver: (query: string, value: T) => void
  delayMs?: number
  minChars?: number
  timers?: Timers
}) {
  const timers = options.timers ?? realTimers
  const delay = options.delayMs ?? SEARCH_DEBOUNCE_MS
  const minChars = options.minChars ?? SEARCH_MIN_CHARS
  let generation = 0
  let timer: unknown = null
  let pending: string | null = null
  const cancel = () => {
    generation += 1
    pending = null
    if (timer !== null) timers.clear(timer)
    timer = null
  }
  const start = async (query: string, refresh: boolean, mine: number) => {
    let value: T
    try { value = await options.run(query, refresh) } catch { return }
    if (mine !== generation) return
    pending = null
    options.deliver(query, value)
  }
  return {
    /// Schedules a search; true when one will run.
    update(raw: string): boolean {
      cancel()
      const query = raw.trim()
      if (query.length < minChars) return false
      const mine = generation
      pending = query
      timer = timers.set(() => { timer = null; void start(query, false, mine) }, delay)
      return true
    },
    /// Runs at once (Retry, Refresh, Load more).
    now(raw: string, refresh = false): boolean {
      cancel()
      const query = raw.trim()
      if (query.length < minChars) return false
      pending = query
      void start(query, refresh, generation)
      return true
    },
    cancel,
    pending: () => pending,
  }
}

export interface IssueListState {
  status: 'idle' | 'loading' | 'ready' | 'error'
  result: IssueListResult | null
  error: IssueError | null
  received_at_ms: number
}

const IDLE: IssueListState = { status: 'idle', result: null, error: null, received_at_ms: 0 }

/// Whether an empty "Assigned to me" list should turn into "Open" (once,
/// before the user picks a filter themselves).
export function shouldFallbackToOpen(filter: IssueFilter, query: string, result: Pick<IssueListResult, 'issues'>, allowed: boolean): boolean {
  return allowed && filter === 'assigned' && !query.trim() && result.issues.length === 0
}

export const ISSUE_FILTERS: ReadonlyArray<{ id: IssueFilter; label: string }> = [
  { id: 'assigned', label: 'Assigned to me' },
  { id: 'open', label: 'Open' },
  { id: 'created', label: 'Created by me' },
]

/// Picker state: the base list for the filter, local filtering while typing,
/// then a debounced server search for 2+ characters (latest wins).
export function createIssuePicker(deps: {
  list: (params: Omit<IssueListParams, 'workspace_id'>) => Promise<IssueOutcome<IssueListResult>>
  timers?: Timers
  now?: () => number
}) {
  const now = deps.now ?? Date.now
  const [filter, setFilterSignal] = createSignal<IssueFilter>('assigned')
  const [query, setQuerySignal] = createSignal('')
  const [limit, setLimit] = createSignal(DEFAULT_LIST_LIMIT)
  const [root, setRootSignal] = createSignal<string | null>(null)
  const [note, setNote] = createSignal<string | null>(null)
  const [base, setBase] = createSignal<IssueListState>(IDLE)
  const [found, setFound] = createSignal<{ query: string; state: IssueListState } | null>(null)
  const [searching, setSearching] = createSignal<string | null>(null)
  let generation = 0
  let fallbackAllowed = true

  const request = (q: string, refresh: boolean) => ({ filter: filter(), query: q, limit: limit(), refresh, ...(root() ? { root: root()! } : {}) })
  const toState = (outcome: IssueOutcome<IssueListResult>): IssueListState => outcome.ok
    ? { status: 'ready', result: outcome.value, error: null, received_at_ms: now() }
    : { status: 'error', result: null, error: outcome.error, received_at_ms: now() }

  const search = createLatestSearch<IssueOutcome<IssueListResult>>({
    run: (q, refresh) => deps.list(request(q, refresh)),
    deliver: (q, outcome) => { setSearching(null); setFound({ query: q, state: toState(outcome) }) },
    timers: deps.timers,
  })
  const runSearch = (immediate: boolean, refresh = false) => {
    const q = query()
    const started = immediate ? search.now(q, refresh) : search.update(q)
    setSearching(started ? q.trim() : null)
    if (!started) setFound(null)
  }

  /// `keep` leaves the current rows up while the same list reloads (Refresh,
  /// Load more); a new filter or repository clears them.
  const load = async (refresh = false, keep = true) => {
    const mine = ++generation
    setBase((previous) => keep ? { ...previous, status: 'loading', error: null } : { ...IDLE, status: 'loading' })
    const outcome = await deps.list(request('', refresh))
    if (mine !== generation) return
    if (outcome.ok && shouldFallbackToOpen(filter(), '', outcome.value, fallbackAllowed)) {
      fallbackAllowed = false
      setFilterSignal('open')
      setNote(ASSIGNED_FALLBACK_NOTE)
      await load(refresh, false)
      return
    }
    if (outcome.ok) fallbackAllowed = false
    setBase(toState(outcome))
  }

  /// Rows on screen: the server's answer for the current query once it has
  /// one, else the base list filtered locally. Plain derivations (callers
  /// memoize): bun tests run Solid's server build, where memos never rerun.
  const rows = (): IssueSummary[] => {
    const q = query().trim()
    const answer = found()
    if (q && answer?.query === q && answer.state.result) return answer.state.result.issues
    const current = base().result
    return current ? filterIssues(current.issues, q) : []
  }
  /// The list the rows came from (for "Updated …", truncation, candidates).
  const shown = (): IssueListState => {
    const q = query().trim()
    const answer = found()
    return q && answer?.query === q && answer.state.status === 'ready' ? answer.state : base()
  }
  const searchError = () => {
    const answer = found()
    return answer && answer.query === query().trim() && answer.state.status === 'error' ? answer.state.error : null
  }
  const reloadAll = (refresh = false, keep = true) => {
    void load(refresh, keep)
    if (query().trim().length >= SEARCH_MIN_CHARS) runSearch(true, refresh)
  }

  return {
    filter, query, limit, root, note, base, rows, shown, searchError,
    searching: () => searching() !== null && searching() === query().trim(),
    load: () => load(),
    setFilter(next: IssueFilter) {
      fallbackAllowed = false
      setNote(null)
      if (next === filter()) return
      setFilterSignal(next)
      setLimit(DEFAULT_LIST_LIMIT)
      setFound(null)
      reloadAll(false, false)
    },
    setQuery(next: string) {
      setQuerySignal(next)
      runSearch(false)
    },
    setRoot(next: string | null) {
      if (next === root()) return
      setRootSignal(next)
      setLimit(DEFAULT_LIST_LIMIT)
      setFound(null)
      reloadAll(false, false)
    },
    refresh: () => reloadAll(true),
    retry: () => { if (base().status === 'error') void load(); if (searchError()) runSearch(true) },
    canLoadMore: () => Boolean(shown().result?.truncated) && limit() < MAX_LIST_LIMIT,
    loadMore() {
      if (limit() >= MAX_LIST_LIMIT) return
      setLimit(Math.min(MAX_LIST_LIMIT, limit() + LIST_LIMIT_STEP))
      reloadAll()
    },
    dispose: () => { generation += 1; search.cancel() },
  }
}

// ---------------------------------------------------------------------------
// Labels

/// "now", "5m", "3h", "2d", or a short date for an ISO time.
export function issueAge(iso: string | undefined, nowMs: number): string {
  const at = iso ? Date.parse(iso) : NaN
  if (!Number.isFinite(at)) return ''
  const seconds = Math.max(0, Math.floor((nowMs - at) / 1000))
  if (seconds < 60) return 'now'
  if (seconds < 3600) return `${Math.floor(seconds / 60)}m`
  if (seconds < 86400) return `${Math.floor(seconds / 3600)}h`
  if (seconds < 30 * 86400) return `${Math.floor(seconds / 86400)}d`
  return new Date(at).toLocaleDateString(undefined, { month: 'short', day: 'numeric' })
}

/// "assigned @bob · 2d" (or "by @alice · 2d" when nobody is assigned).
export function issueRowMeta(issue: IssueSummary, nowMs: number): string {
  const assignees = issue.assignees ?? []
  const who = assignees.length ? `assigned ${assignees.map((name) => `@${name}`).join(', ')}` : issue.author ? `by @${issue.author}` : ''
  return [who, issueAge(issue.updated_at, nowMs)].filter(Boolean).join(' · ')
}

/// "Updated just now" / "Updated 4 min ago" / "Updated 2 h ago".
export function updatedLabel(atMs: number, nowMs: number): string {
  if (!atMs) return ''
  const minutes = Math.max(0, Math.floor((nowMs - atMs) / 60000))
  if (minutes < 1) return 'Updated just now'
  if (minutes < 60) return `Updated ${minutes} min ago`
  return `Updated ${Math.floor(minutes / 60)} h ago`
}

/// GitHub label colours are 6-digit hex without `#`.
export const labelColor = (color: string | undefined): string | null => color && /^[0-9a-f]{6}$/i.test(color) ? `#${color}` : null
