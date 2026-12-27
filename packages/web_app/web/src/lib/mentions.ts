/// Shared `@`-mention trigger detection, fuzzy search/ranking, canonical token
/// formatting/parsing, draft chip expansion, markdown link decoration, and
/// remote-host catalog loading for companions, agent chats, and workspace files.
///
/// Format, escaping, fuzzy scoring, ranking, and expansion rules match
/// `packages/client_core/src/shared/mentions.zig`.

import { parseCompanionList } from './companion'
import { COMPANIONS_WORKSPACE_ID } from './companion_ids'
import { connectionRpc, fetchConnections, type ChatConnection } from './connections'
import { unwrapList, unwrapResult } from './live'
import type { Thread, Workspace } from './types'

export { COMPANIONS_WORKSPACE_ID }
export const DEFAULT_EMPTY_MAX_COMPANIONS = 4
export const DEFAULT_EMPTY_MAX_CHATS = 5
export const DEFAULT_EMPTY_MAX_FILES = 6
export const DEFAULT_TOTAL_LIMIT = 16

export const MENTION_HREF_PREFIX = '#verde-mention='

export type MentionKind = 'companion' | 'chat' | 'file'
export type MentionRefKind = 'companion' | 'chat'

/// Canonical reference to a companion or agent chat, ready for both transcript
/// navigation and agent MCP calls (`read_chat_thread`, `send_chat_message`).
export interface MentionRef {
  kind: MentionRefKind
  title: string
  companion_id?: string | null
  workspace_id: string
  thread_id: string
  /// Canonical paired host identifier (`runtime_id`, or host label/id fallback)
  /// when targeting a host other than the active chat's host; `null` for same host.
  host?: string | null
}

export interface ParsedMention {
  start: number
  end: number
  ref: MentionRef
}

export interface MentionTrigger {
  at_start: number
  query_start: number
  end: number
  query: string
}

export interface DraftChip {
  placeholder: string
  ref: MentionRef
  /// Optional display metadata for rendering composer chips.
  subtitle?: string
  look?: string | null
  shape?: string | null
  color?: string | null
}

export interface CompanionCandidate {
  id: string
  title: string
  workspace_id?: string
  thread_id?: string
  host_id?: string
  host_runtime_id?: string | null
  host_label?: string
  look?: string | null
  shape?: string | null
  color?: string | null
  last_active_ms?: number
  online?: boolean
}

export interface ChatCandidate {
  workspace_id: string
  workspace_label?: string
  thread_id: string
  title: string
  host_id?: string
  host_runtime_id?: string | null
  host_label?: string
  last_active_ms?: number
  archived?: boolean
  committed?: boolean
}

export interface FileCandidate {
  /// Path inserted into the draft (repo-relative on web).
  path: string
  relative_path?: string
  file_name?: string
  score?: number
}

export interface SearchRequest {
  query?: string
  active_host_id?: string | null
  active_host_runtime_id?: string | null
  active_workspace_id?: string | null
  active_thread_id?: string | null
  show_host_labels?: boolean
  limit?: number
  companions?: readonly CompanionCandidate[]
  chats?: readonly ChatCandidate[]
  files?: readonly FileCandidate[]
}

export interface RankedItem {
  kind: MentionKind
  title: string
  subtitle: string
  score: number
  companion_id: string | null
  workspace_id: string | null
  thread_id: string | null
  host: string | null
  host_id: string | null
  host_label: string | null
  look: string | null
  shape: string | null
  color: string | null
  online: boolean
  path: string | null
  relative_path: string | null
  /// Short readable text inserted into the composer draft (e.g. `@Moss`, `@Fix pins`, `@src/main.zig`).
  placeholder: string
  /// Canonical agent-actionable token sent on submit (e.g. `@[Moss](companion:...)`).
  token: string
}

const utf8Encoder = new TextEncoder()
const utf8DecoderFatal = new TextDecoder('utf-8', { fatal: true })

/// Detects an active `@query` token ending at `caret` (UTF-16 offset).
/// Returns `null` inside email addresses (`a@b`) or completed `@[Title](...)` tokens.
export function detectTrigger(draft: string, caretPos: number): MentionTrigger | null {
  if (!Number.isFinite(caretPos) || caretPos <= 0) return null
  const caret = Math.min(Math.trunc(caretPos), draft.length)
  if (caret === 0) return null
  if (isWhitespace(draft.charCodeAt(caret - 1))) return null

  let start = caret
  while (start > 0 && !isWhitespace(draft.charCodeAt(start - 1))) start--

  // Also stop if an opening delimiter precedes `@` inside the word (e.g. `(@moss`).
  let at = start
  while (at < caret && draft.charCodeAt(at) !== 0x40 /* '@' */) {
    if (!isOpeningBoundary(draft.charCodeAt(at))) return null
    at++
  }
  if (at >= caret || draft.charCodeAt(at) !== 0x40) return null

  // Must sit at start of draft or immediately after whitespace/opening punctuation.
  if (at > 0 && !isWhitespace(draft.charCodeAt(at - 1)) && !isOpeningBoundary(draft.charCodeAt(at - 1))) {
    return null
  }

  const query = draft.slice(at + 1, caret)
  // Do not re-trigger on an already formatted `@[Title](...)` token.
  if (query.length > 0 && query.charCodeAt(0) === 0x5b /* '[' */) return null

  return {
    at_start: at,
    query_start: at + 1,
    end: caret,
    query,
  }
}

/// Replaces the detected `@query` trigger in `draft` with `insertion` followed by a space.
export function replaceTriggerInDraft(
  draft: string,
  trigger: MentionTrigger,
  insertion: string,
): { draft: string; caret: number } {
  const suffix = draft.slice(trigger.end)
  const needsSpace = !suffix.startsWith(' ')
  const replaced = insertion + (needsSpace ? ' ' : '')
  return {
    draft: draft.slice(0, trigger.at_start) + replaced + suffix,
    caret: trigger.at_start + replaced.length + (needsSpace ? 0 : 1),
  }
}

/// Formats the short inline draft placeholder (`@Title`) for a companion or chat.
export function formatPlaceholder(title: string): string {
  const clean = sanitizeTitle(title)
  return `@${clean.length > 0 ? clean : 'mention'}`
}

/// Formats the destination URI inside `@[Title](<href>)`.
export function formatHref(ref: MentionRef): string {
  if (ref.kind === 'companion') {
    let out = `companion:${encodeUriComponent(ref.companion_id ?? '')}`
    const ws = ref.workspace_id.length > 0 ? ref.workspace_id : COMPANIONS_WORKSPACE_ID
    let hasQuery = false
    if (ws.length > 0) {
      out += `${hasQuery ? '&' : '?'}workspace_id=${encodeUriComponent(ws)}`
      hasQuery = true
    }
    if (ref.thread_id.length > 0) {
      out += `${hasQuery ? '&' : '?'}local_thread_id=${encodeUriComponent(ref.thread_id)}`
      hasQuery = true
    }
    if (nonEmpty(ref.host)) {
      out += `${hasQuery ? '&' : '?'}host=${encodeUriComponent(ref.host!)}`
    }
    return out
  }
  let out = `chat:${encodeUriComponent(ref.workspace_id)}/${encodeUriComponent(ref.thread_id)}`
  if (nonEmpty(ref.host)) {
    out += `?host=${encodeUriComponent(ref.host!)}`
  }
  return out
}

/// Formats a canonical agent-actionable mention token:
/// - Companion: `@[Moss](companion:cmp_xxx?workspace_id=verde-companions&local_thread_id=companion-thread-...[&host=...])`
/// - Chat:      `@[Fix pins](chat:<workspace_id>/<local_thread_id>[?host=...])`
export function formatToken(ref: MentionRef): string {
  const clean = sanitizeTitle(ref.title)
  const display = clean.length > 0
    ? clean
    : ref.kind === 'companion'
      ? (ref.companion_id ?? ref.thread_id)
      : ref.thread_id
  return `@[${escapeLabel(display)}](${formatHref(ref)})`
}

/// Parses and validates a mention destination URI (`companion:...` or `chat:...`).
/// Percent-decodes URI components and unescapes `rawTitle` when provided.
export function parseHref(href: string, rawTitle = ''): MentionRef | null {
  if (href.length === 0) return null
  for (let i = 0; i < href.length; i++) {
    const c = href.charCodeAt(i)
    if (c <= 0x20 || c === 0x7f) return null
  }

  let kind: MentionRefKind
  let rawCompanionId: string | null = null
  let rawWs = COMPANIONS_WORKSPACE_ID
  let rawTid = ''
  let rawHost: string | null = null

  if (href.startsWith('companion:')) {
    kind = 'companion'
    const rest = href.slice('companion:'.length)
    const qmark = rest.indexOf('?')
    const id = qmark >= 0 ? rest.slice(0, qmark) : rest
    if (!isValidRawId(id)) return null
    rawCompanionId = id

    if (qmark >= 0) {
      for (const pair of rest.slice(qmark + 1).split('&')) {
        if (pair.length === 0) continue
        const eq = pair.indexOf('=')
        if (eq < 0) continue
        const key = pair.slice(0, eq)
        const val = pair.slice(eq + 1)
        if (val.length === 0) continue
        if (key === 'workspace_id' || key === 'workspace') {
          rawWs = val
        } else if (key === 'local_thread_id' || key === 'thread') {
          rawTid = val
        } else if (key === 'host') {
          rawHost = val
        }
      }
    }
    if (!isValidRawId(rawWs)) return null
    if (rawTid.length > 0 && !isValidRawId(rawTid)) return null
    if (rawHost !== null && !isValidRawId(rawHost)) return null
  } else if (href.startsWith('chat:')) {
    kind = 'chat'
    const rest = href.slice('chat:'.length)
    const qmark = rest.indexOf('?')
    const pathPart = qmark >= 0 ? rest.slice(0, qmark) : rest
    const slash = pathPart.indexOf('/')
    if (slash < 0) return null
    rawWs = pathPart.slice(0, slash)
    rawTid = pathPart.slice(slash + 1)
    if (!isValidRawId(rawWs) || !isValidRawId(rawTid)) return null
    if (rawTid.includes('/')) return null

    if (qmark >= 0) {
      for (const pair of rest.slice(qmark + 1).split('&')) {
        if (pair.length === 0) continue
        const eq = pair.indexOf('=')
        if (eq < 0) continue
        const key = pair.slice(0, eq)
        const val = pair.slice(eq + 1)
        if (val.length === 0) continue
        if (key === 'host') rawHost = val
      }
    }
    if (rawHost !== null && !isValidRawId(rawHost)) return null
  } else {
    return null
  }

  const decodedWs = percentDecode(rawWs)
  if (decodedWs === null || !isValidDecodedId(decodedWs)) return null

  const decodedTid = percentDecode(rawTid)
  if (decodedTid === null) return null
  if (decodedTid.length > 0 && !isValidDecodedId(decodedTid)) return null

  let decodedCid: string | null = null
  if (rawCompanionId !== null) {
    decodedCid = percentDecode(rawCompanionId)
    if (decodedCid === null || !isValidDecodedId(decodedCid)) return null
  }

  let decodedHost: string | null = null
  if (rawHost !== null) {
    decodedHost = percentDecode(rawHost)
    if (decodedHost === null || !isValidDecodedHost(decodedHost)) return null
  }

  const unescaped = unescapeLabel(rawTitle)
  const title = unescaped.length > 0 ? unescaped : (decodedCid ?? decodedTid)

  return {
    kind,
    title,
    companion_id: decodedCid,
    workspace_id: decodedWs,
    thread_id: decodedTid,
    host: decodedHost,
  }
}

/// Scans `text` for all `@[Title](companion:...)` and `@[Title](chat:...)` tokens.
export function parseMentions(text: string): ParsedMention[] {
  const out: ParsedMention[] = []
  let i = 0
  while (i + 5 < text.length) {
    if (text.charCodeAt(i) !== 0x40 /* '@' */ || text.charCodeAt(i + 1) !== 0x5b /* '[' */) {
      i++
      continue
    }
    // Find matching unescaped `]`.
    let j = i + 2
    let foundClose = -1
    while (j < text.length) {
      const ch = text.charCodeAt(j)
      if (ch === 0x0a || ch === 0x0d) break
      if (ch === 0x5c /* '\\' */ && j + 1 < text.length) {
        j += 2
        continue
      }
      if (ch === 0x5d /* ']' */) {
        foundClose = j
        break
      }
      j++
    }
    if (foundClose < 0) {
      i += 2
      continue
    }
    if (foundClose + 2 >= text.length || text.charCodeAt(foundClose + 1) !== 0x28 /* '(' */) {
      i = foundClose + 1
      continue
    }
    const destStart = foundClose + 2
    let k = destStart
    let foundParen = -1
    while (k < text.length) {
      const ch = text.charCodeAt(k)
      if (ch <= 0x20) break
      if (ch === 0x29 /* ')' */) {
        foundParen = k
        break
      }
      k++
    }
    if (foundParen < 0) {
      i = destStart
      continue
    }

    const rawLabel = text.slice(i + 2, foundClose)
    const dest = text.slice(destStart, foundParen)
    const ref = parseHref(dest, rawLabel)
    if (ref) {
      out.push({ start: i, end: foundParen + 1, ref })
    }
    i = foundParen + 1
  }
  return out
}

/// Expands draft mention chips (`@Title` placeholders) into canonical `@[Title](...)`
/// tokens right before sending. Any chip whose placeholder is no longer present in
/// `draft` is prepended so the agent still receives every attached reference.
export function expandDraftMentions(draft: string, chips: readonly DraftChip[]): string {
  if (chips.length === 0) return draft

  const tokens = chips.map((chip) => formatToken(chip.ref))
  const replacements: Array<{ start: number; end: number; chipIdx: number }> = []
  const matched = new Array<boolean>(chips.length).fill(false)

  // Match each chip's placeholder to the earliest unclaimed occurrence in `draft`.
  for (let idx = 0; idx < chips.length; idx++) {
    const placeholder = chips[idx]!.placeholder
    if (placeholder.length === 0) continue
    let searchPos = 0
    while (searchPos <= draft.length) {
      const pos = draft.indexOf(placeholder, searchPos)
      if (pos < 0) break
      const end = pos + placeholder.length
      const validStart = pos === 0 || isWhitespace(draft.charCodeAt(pos - 1)) || isOpeningBoundary(draft.charCodeAt(pos - 1))
      const validEnd = end === draft.length || isPlaceholderTrailingBoundary(draft.charCodeAt(end))
      const overlaps = replacements.some((r) => pos < r.end && end > r.start)
      if (validStart && validEnd && !overlaps) {
        replacements.push({ start: pos, end, chipIdx: idx })
        matched[idx] = true
        break
      }
      searchPos = pos + 1
    }
  }

  replacements.sort((a, b) => a.start - b.start)

  let out = ''
  let prepended = false
  for (let idx = 0; idx < chips.length; idx++) {
    if (matched[idx]) continue
    if (prepended) out += ' '
    out += tokens[idx]!
    prepended = true
  }
  if (prepended && draft.length > 0 && !isWhitespace(draft.charCodeAt(0))) {
    out += ' '
  }

  let cursor = 0
  for (const r of replacements) {
    out += draft.slice(cursor, r.start)
    out += tokens[r.chipIdx]!
    cursor = r.end
  }
  out += draft.slice(cursor)
  return out
}

/// Fuzzy-matches `query` against primary `title` and secondary `subtitle`.
/// Returns `null` when `query` does not match either text; higher scores rank better.
/// An empty query matches everything with score `0`.
export function fuzzyScore(query: string, title: string, subtitle = ''): number | null {
  const trimmed = trimAsciiWhitespace(query)
  if (trimmed.length === 0) return 0

  const titleScore = scoreField(trimmed, title)
  const subScore = subtitle.length > 0 ? scoreField(trimmed, subtitle) : null

  if (titleScore !== null) {
    if (subScore !== null) return Math.max(titleScore, Math.trunc(subScore / 2))
    return titleScore
  }
  if (subScore !== null) return Math.trunc(subScore / 2)
  return null
}

/// Filters and ranks companions, agent chats, and files according to Verde's
/// shared `@`-mention rules:
/// 1. Fuzzy match against title and workspace/host/path subtitle.
/// 2. Recently active companions first, then recent agent chats, then files.
/// 3. Each row carries its title, workspace/host subtitle, placeholder, and canonical token.
export function searchAndRank(req: SearchRequest): RankedItem[] {
  const query = trimAsciiWhitespace(req.query ?? '')
  const emptyQuery = query.length === 0
  const rawLimit = req.limit ?? DEFAULT_TOTAL_LIMIT
  const totalLimit = rawLimit <= 0 ? DEFAULT_TOTAL_LIMIT : Math.min(Math.trunc(rawLimit), 64)
  const companions = req.companions ?? []
  const chats = req.chats ?? []
  const files = req.files ?? []

  interface ScoredRow {
    sourceIndex: number
    score: number
    lastActiveMs: number
    title: string
  }

  const companionRows: ScoredRow[] = []
  const chatRows: ScoredRow[] = []
  const fileRows: ScoredRow[] = []

  // 1. Companions across all paired hosts.
  for (let idx = 0; idx < companions.length; idx++) {
    const c = companions[idx]!
    if (!c.id || !c.title) continue
    const sameHost = isSameHost(req.active_host_id, req.active_host_runtime_id, c.host_id ?? '', c.host_runtime_id)
    if (sameHost && nonEmpty(req.active_thread_id) && c.thread_id && c.thread_id === req.active_thread_id) {
      continue
    }
    const subtitle = c.host_label || 'Companion'
    const score = fuzzyScore(query, c.title, subtitle)
    if (score === null) continue
    companionRows.push({
      sourceIndex: idx,
      score,
      lastActiveMs: c.last_active_ms ?? 0,
      title: c.title,
    })
  }
  companionRows.sort(compareScoredByRecency)

  // 2. Agent chats across all workspaces and paired hosts.
  for (let idx = 0; idx < chats.length; idx++) {
    const ch = chats[idx]!
    if (!ch.workspace_id || !ch.thread_id) continue
    if (ch.archived || ch.committed === false) continue
    if (ch.workspace_id === COMPANIONS_WORKSPACE_ID) continue
    if (ch.thread_id.startsWith('subagent:')) continue
    if (isCompanionThread(companions, ch.host_id ?? '', ch.host_runtime_id, ch.thread_id)) continue

    const sameHost = isSameHost(req.active_host_id, req.active_host_runtime_id, ch.host_id ?? '', ch.host_runtime_id)
    if (sameHost && nonEmpty(req.active_thread_id) && ch.thread_id === req.active_thread_id) {
      continue
    }

    const title = ch.title || 'New chat'
    const subtitle = formatChatSubtitle(ch, Boolean(req.show_host_labels) || !sameHost)
    const score = fuzzyScore(query, title, subtitle)
    if (score === null) continue
    chatRows.push({
      sourceIndex: idx,
      score,
      lastActiveMs: ch.last_active_ms ?? 0,
      title,
    })
  }
  chatRows.sort(compareScoredByRecency)

  // 3. Files in active workspace.
  for (let idx = 0; idx < files.length; idx++) {
    const f = files[idx]!
    if (!f.path) continue
    const rel = f.relative_path || f.path
    const fname = f.file_name || basename(rel)
    const dir = parentDir(rel)
    // Match against file name AND full relative path so `@src/ui/chat` scores cleanly.
    const score = fuzzyScore(query, fname, rel)
    if (score === null) continue
    fileRows.push({
      sourceIndex: idx,
      score: score + Math.trunc((f.score ?? 0) / 64),
      lastActiveMs: 0,
      title: fname || dir,
    })
  }
  fileRows.sort((a, b) => (a.score !== b.score ? b.score - a.score : a.sourceIndex - b.sourceIndex))

  // Cap per section when query is empty so companions, chats, and files are all visible.
  const maxCompanions = emptyQuery ? Math.min(companionRows.length, DEFAULT_EMPTY_MAX_COMPANIONS) : companionRows.length
  const maxChats = emptyQuery ? Math.min(chatRows.length, DEFAULT_EMPTY_MAX_CHATS) : chatRows.length
  const maxFiles = emptyQuery ? Math.min(fileRows.length, DEFAULT_EMPTY_MAX_FILES) : fileRows.length

  const items: RankedItem[] = []

  for (let i = 0; i < maxCompanions && items.length < totalLimit; i++) {
    const row = companionRows[i]!
    const c = companions[row.sourceIndex]!
    const sameHost = isSameHost(req.active_host_id, req.active_host_runtime_id, c.host_id ?? '', c.host_runtime_id)
    const tokenHost = sameHost ? null : canonicalHostToken(c.host_runtime_id, c.host_label ?? '', c.host_id ?? '')
    const ws = c.workspace_id || COMPANIONS_WORKSPACE_ID
    const threadId = c.thread_id ?? ''
    const ref: MentionRef = {
      kind: 'companion',
      title: c.title,
      companion_id: c.id,
      workspace_id: ws,
      thread_id: threadId,
      host: tokenHost,
    }
    items.push({
      kind: 'companion',
      title: c.title,
      subtitle: c.host_label || 'Companion',
      score: row.score,
      companion_id: c.id,
      workspace_id: ws,
      thread_id: threadId || null,
      host: tokenHost,
      host_id: c.host_id || null,
      host_label: c.host_label || null,
      look: c.look ?? null,
      shape: c.shape ?? null,
      color: c.color ?? null,
      online: c.online ?? true,
      path: null,
      relative_path: null,
      placeholder: formatPlaceholder(c.title),
      token: formatToken(ref),
    })
  }

  for (let i = 0; i < maxChats && items.length < totalLimit; i++) {
    const row = chatRows[i]!
    const ch = chats[row.sourceIndex]!
    const sameHost = isSameHost(req.active_host_id, req.active_host_runtime_id, ch.host_id ?? '', ch.host_runtime_id)
    const tokenHost = sameHost ? null : canonicalHostToken(ch.host_runtime_id, ch.host_label ?? '', ch.host_id ?? '')
    const title = ch.title || 'New chat'
    const ref: MentionRef = {
      kind: 'chat',
      title,
      companion_id: null,
      workspace_id: ch.workspace_id,
      thread_id: ch.thread_id,
      host: tokenHost,
    }
    items.push({
      kind: 'chat',
      title,
      subtitle: formatChatSubtitle(ch, Boolean(req.show_host_labels) || !sameHost),
      score: row.score,
      companion_id: null,
      workspace_id: ch.workspace_id,
      thread_id: ch.thread_id,
      host: tokenHost,
      host_id: ch.host_id || null,
      host_label: ch.host_label || null,
      look: null,
      shape: null,
      color: null,
      online: true,
      path: null,
      relative_path: null,
      placeholder: formatPlaceholder(title),
      token: formatToken(ref),
    })
  }

  for (let i = 0; i < maxFiles && items.length < totalLimit; i++) {
    const row = fileRows[i]!
    const f = files[row.sourceIndex]!
    const rel = f.relative_path || f.path
    const fname = f.file_name || basename(rel)
    const dir = parentDir(rel)
    const fileRef = `@${f.path}`
    items.push({
      kind: 'file',
      title: fname,
      subtitle: dir,
      score: row.score,
      companion_id: null,
      workspace_id: null,
      thread_id: null,
      host: null,
      host_id: null,
      host_label: null,
      look: null,
      shape: null,
      color: null,
      online: true,
      path: f.path,
      relative_path: rel,
      placeholder: fileRef,
      token: fileRef,
    })
  }

  return items
}

/// Stable deduplication key for a companion or chat `MentionRef`.
export function mentionRefKey(ref: MentionRef): string {
  return `${ref.kind}\u0000${ref.host ?? ''}\u0000${ref.companion_id ?? ''}\u0000${ref.workspace_id}\u0000${ref.thread_id}`
}

/// Builds a `MentionRef` from a companion or chat `RankedItem`.
export function mentionRefFromRankedItem(item: RankedItem): MentionRef | null {
  if (item.kind === 'companion' && item.companion_id) {
    return {
      kind: 'companion',
      title: item.title,
      companion_id: item.companion_id,
      workspace_id: item.workspace_id || COMPANIONS_WORKSPACE_ID,
      thread_id: item.thread_id ?? '',
      host: item.host,
    }
  }
  if (item.kind === 'chat' && item.workspace_id && item.thread_id) {
    return {
      kind: 'chat',
      title: item.title,
      companion_id: null,
      workspace_id: item.workspace_id,
      thread_id: item.thread_id,
      host: item.host,
    }
  }
  return null
}

/// Splits plain text into alternating literal text and validated mention segments.
export type MentionSegment =
  | { kind: 'text'; text: string }
  | { kind: 'mention'; ref: MentionRef; raw: string }

export function splitMentionSegments(text: string): MentionSegment[] {
  if (!text.includes('@[')) return text.length > 0 ? [{ kind: 'text', text }] : []
  const matches = parseMentions(text)
  if (matches.length === 0) return [{ kind: 'text', text }]
  const out: MentionSegment[] = []
  let cursor = 0
  for (const m of matches) {
    if (m.start > cursor) out.push({ kind: 'text', text: text.slice(cursor, m.start) })
    out.push({ kind: 'mention', ref: m.ref, raw: text.slice(m.start, m.end) })
    cursor = m.end
  }
  if (cursor < text.length) out.push({ kind: 'text', text: text.slice(cursor) })
  return out
}

// ---------------------------------------------------------------------------
// Safe Markdown mention decoration & fragment href parsing
// ---------------------------------------------------------------------------

/// Builds a safe same-origin fragment href (`#verde-mention=...`) for a mention.
/// Passes strict DOMPurify (`ALLOW_UNKNOWN_PROTOCOLS: false`) without weakening rules.
export function mentionFragmentHref(ref: MentionRef): string {
  return `${MENTION_HREF_PREFIX}${encodeURIComponent(formatHref(ref))}`
}

/// Decodes and validates a `#verde-mention=...` anchor href.
export function parseMentionFragmentHref(href: string | null | undefined, fallbackTitle = ''): MentionRef | null {
  if (!href) return null
  const hashIndex = href.indexOf(MENTION_HREF_PREFIX)
  if (hashIndex < 0) return null
  // Reject non-fragment URLs (e.g. external origin links carrying our fragment).
  if (hashIndex > 0) {
    const prefix = href.slice(0, hashIndex)
    if (prefix !== '/' && prefix !== '') {
      if (typeof location === 'undefined') return null
      try {
        const parsed = new URL(href, location.origin)
        if (parsed.origin === 'null' || parsed.origin !== location.origin) return null
      } catch {
        return null
      }
    }
  }
  const encoded = href.slice(hashIndex + MENTION_HREF_PREFIX.length)
  if (!encoded) return null
  let decoded: string
  try {
    decoded = decodeURIComponent(encoded)
  } catch {
    return null
  }
  const cleanTitle = fallbackTitle.startsWith('@') ? fallbackTitle.slice(1) : fallbackTitle
  return parseHref(decoded, cleanTitle)
}

/// Human-readable tooltip for a mention link.
export function mentionTooltip(ref: MentionRef): string {
  const noun = ref.kind === 'companion' ? 'companion' : 'chat'
  return ref.host ? `Open ${noun} ${ref.title} (${ref.host})` : `Open ${noun} ${ref.title}`
}

/// Pre-transforms validated `@[Title](companion:...)` and `@[Title](chat:...)` tokens
/// into safe `<a class="mention-link" href="#verde-mention=...">@Title</a>` anchors
/// before Markdown parsing, skipping fenced code blocks and inline code spans.
/// Output still runs through strict DOMPurify afterwards.
export function decorateMentionTokens(body: string): string {
  if (!body.includes('@[')) return body
  const lines = body.split('\n')
  const out: string[] = []
  let fenceChar = ''
  let fenceLen = 0

  for (const line of lines) {
    const fence = /^\s{0,3}(`{3,}|~{3,})/.exec(line)
    if (fence) {
      const marker = fence[1]!
      if (!fenceChar) {
        fenceChar = marker[0]!
        fenceLen = marker.length
        out.push(line)
        continue
      }
      if (marker[0] === fenceChar && marker.length >= fenceLen && /^\s{0,3}(`{3,}|~{3,})\s*$/.test(line)) {
        fenceChar = ''
        fenceLen = 0
        out.push(line)
        continue
      }
    }
    if (fenceChar || !line.includes('@[')) {
      out.push(line)
      continue
    }
    out.push(decorateLineOutsideInlineCode(line))
  }
  return out.join('\n')
}

function decorateLineOutsideInlineCode(line: string): string {
  if (!line.includes('`')) return replaceMentionsInPlainMarkdown(line)
  let out = ''
  let cursor = 0
  let i = 0
  while (i < line.length) {
    if (line.charCodeAt(i) !== 0x60 /* '`' */) {
      i++
      continue
    }
    let ticks = 0
    while (i + ticks < line.length && line.charCodeAt(i + ticks) === 0x60) ticks++
    const closeStart = findClosingBackticks(line, i + ticks, ticks)
    if (closeStart < 0) {
      i += ticks
      continue
    }
    if (i > cursor) out += replaceMentionsInPlainMarkdown(line.slice(cursor, i))
    out += line.slice(i, closeStart + ticks)
    i = closeStart + ticks
    cursor = i
  }
  if (cursor < line.length) out += replaceMentionsInPlainMarkdown(line.slice(cursor))
  return out
}

function findClosingBackticks(line: string, from: number, count: number): number {
  let i = from
  while (i < line.length) {
    if (line.charCodeAt(i) !== 0x60) {
      i++
      continue
    }
    let run = 0
    while (i + run < line.length && line.charCodeAt(i + run) === 0x60) run++
    if (run === count) return i
    i += run
  }
  return -1
}

function replaceMentionsInPlainMarkdown(segment: string): string {
  const matches = parseMentions(segment)
  if (matches.length === 0) return segment
  let out = ''
  let cursor = 0
  for (const m of matches) {
    out += segment.slice(cursor, m.start)
    const href = mentionFragmentHref(m.ref)
    const titleAttr = escapeInline(mentionTooltip(m.ref))
    const label = escapeInline(m.ref.title)
    out += `<a class="mention-link mention-link-${m.ref.kind}" href="${escapeInline(href)}" title="${titleAttr}">@${label}</a>`
    cursor = m.end
  }
  out += segment.slice(cursor)
  return out
}

// Numeric entities keep the label inert through marked's inline pass.
function escapeInline(value: string): string {
  return value.replace(/[&<>"'_*~`]/g, (ch) => `&#${ch.charCodeAt(0)};`)
}

// ---------------------------------------------------------------------------
// Remote paired-host catalog loader (owner sessions only; silent on 403/offline)
// ---------------------------------------------------------------------------

export interface RemoteHostCatalogSnapshot {
  companions: CompanionCandidate[]
  chats: ChatCandidate[]
  hostCount: number
}

interface HostEntry {
  companions: CompanionCandidate[]
  chats: ChatCandidate[]
  fetchedAt: number
}

export interface RemoteCatalogDeps {
  fetchConnections: () => Promise<{ connections: ChatConnection[] }>
  connectionRpc: typeof connectionRpc
  now?: () => number
  ttlMs?: number
}

const REMOTE_CATALOG_TTL_MS = 30_000
const REMOTE_WORKSPACE_LIMIT = 12
const REMOTE_THREAD_LIMIT = 20

export function createRemoteMentionCatalog(deps: RemoteCatalogDeps = { fetchConnections, connectionRpc }) {
  const now = deps.now ?? (() => Date.now())
  const ttlMs = deps.ttlMs ?? REMOTE_CATALOG_TTL_MS
  const cache = new Map<string, HostEntry>()
  const inflight = new Map<string, Promise<void>>()
  const listeners = new Set<() => void>()
  let connectionsFetchedAt = 0
  let knownConnections: ChatConnection[] = []
  let connectionsInflight: Promise<ChatConnection[]> | null = null

  const notify = () => {
    for (const listener of listeners) listener()
  }

  const snapshot = (): RemoteHostCatalogSnapshot => {
    const companions: CompanionCandidate[] = []
    const chats: ChatCandidate[] = []
    for (const entry of cache.values()) {
      companions.push(...entry.companions)
      chats.push(...entry.chats)
    }
    const hostCount = knownConnections.filter((c) => c.profile_id !== 'local').length
    return { companions, chats, hostCount }
  }

  const refreshHost = async (conn: ChatConnection): Promise<void> => {
    if (!conn.ready || !conn.runtime_id || conn.profile_id === 'local') return
    const cached = cache.get(conn.profile_id)
    if (cached && now() - cached.fetchedAt < ttlMs) return
    const existing = inflight.get(conn.profile_id)
    if (existing) return existing

    const job = (async () => {
      try {
        const [compRes, wsRes] = await Promise.all([
          deps.connectionRpc(conn, conn.runtime_id, 'companion.list', {}).catch(() => null),
          deps.connectionRpc(conn, conn.runtime_id, 'workspace.list', { limit: 50 }).catch(() => null),
        ])

        const parsedCompanions = compRes ? parseCompanionList(compRes)?.companions ?? [] : []
        const rawWsRoot = wsRes && !wsRes.error && wsRes.ok !== false
          ? unwrapResult<Record<string, unknown>>(wsRes)
          : null
        const rawWorkspaces = unwrapList<Workspace>(rawWsRoot, 'workspaces')
        const userWorkspaces = rawWorkspaces
          .filter((ws) => ws && typeof ws.workspace_id === 'string' && ws.workspace_id && !ws.archived && ws.workspace_id !== COMPANIONS_WORKSPACE_ID)
          .slice(0, REMOTE_WORKSPACE_LIMIT)

        // Also query companion thread activity if companions exist.
        const companionActivity = new Map<string, number>()
        if (parsedCompanions.length > 0) {
          const compThreadsRes = await deps
            .connectionRpc(conn, conn.runtime_id, 'chat.thread.list', { workspace_id: COMPANIONS_WORKSPACE_ID, limit: 32 })
            .catch(() => null)
          if (compThreadsRes && !compThreadsRes.error && compThreadsRes.ok !== false) {
            const root = unwrapResult<Record<string, unknown>>(compThreadsRes)
            for (const t of unwrapList<Thread>(root, 'threads')) {
              if (t?.local_thread_id && typeof t.last_activity_at === 'number') {
                companionActivity.set(t.local_thread_id, t.last_activity_at)
              }
            }
          }
        }

        const companions: CompanionCandidate[] = parsedCompanions.map((c) => ({
          id: c.id,
          title: c.name,
          workspace_id: c.workspace_id || COMPANIONS_WORKSPACE_ID,
          thread_id: c.thread_id,
          host_id: conn.profile_id,
          host_runtime_id: conn.runtime_id,
          host_label: conn.label,
          look: c.look,
          shape: c.shape,
          color: c.color,
          last_active_ms: Math.max(c.updated_at_ms || 0, companionActivity.get(c.thread_id) ?? 0),
          online: conn.ready,
        }))

        const chatLists = await Promise.all(
          userWorkspaces.map(async (ws): Promise<ChatCandidate[]> => {
            try {
              const res = await deps.connectionRpc(conn, conn.runtime_id, 'chat.thread.list', {
                workspace_id: ws.workspace_id,
                limit: REMOTE_THREAD_LIMIT,
              })
              if (res.error || res.ok === false) return []
              const root = unwrapResult<Record<string, unknown>>(res)
              const threads = unwrapList<Thread>(root, 'threads')
              return threads.map((t) => ({
                workspace_id: ws.workspace_id,
                workspace_label: ws.label || ws.workspace_id,
                thread_id: t.local_thread_id,
                title: t.title || 'New chat',
                host_id: conn.profile_id,
                host_runtime_id: conn.runtime_id,
                host_label: conn.label,
                last_active_ms: typeof t.last_activity_at === 'number' ? t.last_activity_at : 0,
                archived: Boolean(t.archived),
                committed: t.committed !== false,
              }))
            } catch {
              return []
            }
          }),
        )

        cache.set(conn.profile_id, {
          companions,
          chats: chatLists.flat(),
          fetchedAt: now(),
        })
        notify()
      } catch {
        // Silently degrade when a remote host is offline or rejects RPCs.
      } finally {
        inflight.delete(conn.profile_id)
      }
    })()

    inflight.set(conn.profile_id, job)
    return job
  }

  const refresh = async (connections?: readonly ChatConnection[] | null): Promise<RemoteHostCatalogSnapshot> => {
    let list: ChatConnection[]
    if (connections) {
      list = [...connections]
      knownConnections = list
    } else if (now() - connectionsFetchedAt < ttlMs && knownConnections.length > 0) {
      list = knownConnections
    } else {
      connectionsInflight ??= deps.fetchConnections()
        .then((res) => {
          knownConnections = res.connections ?? []
          connectionsFetchedAt = now()
          return knownConnections
        })
        .catch(() => [])
        .finally(() => { connectionsInflight = null })
      list = await connectionsInflight
    }

    const readyRemote = list.filter((c) => c.profile_id !== 'local' && c.ready && c.runtime_id)
    // Prune removed connections from cache.
    const activeIds = new Set(list.map((c) => c.profile_id))
    let pruned = false
    for (const id of cache.keys()) {
      if (!activeIds.has(id)) {
        cache.delete(id)
        pruned = true
      }
    }
    if (pruned) notify()

    await Promise.all(readyRemote.map((conn) => refreshHost(conn)))
    return snapshot()
  }

  const subscribe = (listener: () => void): (() => void) => {
    listeners.add(listener)
    return () => { listeners.delete(listener) }
  }

  const clear = () => {
    cache.clear()
    knownConnections = []
    connectionsFetchedAt = 0
  }

  return { refresh, snapshot, subscribe, clear }
}

export const remoteMentionCatalog = createRemoteMentionCatalog()

// ---------------------------------------------------------------------------
// Internal helpers (exact parity with client_core/src/shared/mentions.zig)
// ---------------------------------------------------------------------------

function compareScoredByRecency(
  lhs: { score: number; lastActiveMs: number; title: string },
  rhs: { score: number; lastActiveMs: number; title: string },
): number {
  if (lhs.score !== rhs.score) return rhs.score - lhs.score
  if (lhs.lastActiveMs !== rhs.lastActiveMs) return rhs.lastActiveMs - lhs.lastActiveMs
  return compareAsciiIgnoreCase(lhs.title, rhs.title)
}

function compareAsciiIgnoreCase(a: string, b: string): number {
  const len = Math.min(a.length, b.length)
  for (let i = 0; i < len; i++) {
    const ac = asciiLower(a.charCodeAt(i))
    const bc = asciiLower(b.charCodeAt(i))
    if (ac !== bc) return ac - bc
  }
  return a.length - b.length
}

function scoreField(query: string, target: string): number | null {
  if (target.length === 0) return null
  const qLower = query.toLowerCase()
  const tLower = target.toLowerCase()

  if (qLower === tLower) return 1000
  if (tLower.startsWith(qLower)) {
    const lenPenalty = Math.min(target.length - query.length, 120)
    return 750 - lenPenalty
  }

  const pos = tLower.indexOf(qLower)
  if (pos >= 0) {
    const boundaryBonus = pos === 0 || isWordBoundary(target, pos) ? 180 : 0
    const posPenalty = Math.min(pos * 2, 160)
    const lenPenalty = Math.min(target.length - query.length, 120)
    return 420 + boundaryBonus - posPenalty - lenPenalty
  }

  // Subsequence fuzzy match (ignoring spaces in query against target).
  let qi = 0
  let ti = 0
  let score = 120
  let prevMatch: number | null = null
  let streak = 0

  while (qi < query.length) {
    const qc = asciiLower(query.charCodeAt(qi))
    if (qc === 0x20) {
      qi++
      continue
    }
    let found = -1
    while (ti < target.length) {
      if (asciiLower(target.charCodeAt(ti)) === qc) {
        found = ti
        ti++
        break
      }
      ti++
    }
    if (found < 0) return null

    if (prevMatch !== null) {
      if (found === prevMatch + 1) {
        streak += 1
        score += 24 + Math.min(streak * 6, 36)
      } else {
        streak = 0
        const gap = Math.min(found - prevMatch - 1, 20)
        score -= gap * 3
      }
    } else if (found === 0) {
      score += 48
    } else {
      score -= Math.min(found * 2, 40)
    }

    if (isWordBoundary(target, found)) score += 32
    prevMatch = found
    qi++
  }

  const lenPenalty = Math.min(target.length, 80)
  return Math.max(score - lenPenalty, 1)
}

function isWordBoundary(text: string, index: number): boolean {
  if (index === 0) return true
  const prev = text.charCodeAt(index - 1)
  const curr = text.charCodeAt(index)
  if (
    prev === 0x20 /* ' ' */ ||
    prev === 0x2d /* '-' */ ||
    prev === 0x5f /* '_' */ ||
    prev === 0x2f /* '/' */ ||
    prev === 0x2e /* '.' */ ||
    prev === 0x3a /* ':' */ ||
    prev === 0x28 /* '(' */
  ) {
    return true
  }
  return prev >= 0x61 && prev <= 0x7a && curr >= 0x41 && curr <= 0x5a
}

function isSameHost(
  activeHostId: string | null | undefined,
  activeRuntimeId: string | null | undefined,
  candHostId: string,
  candRuntimeId: string | null | undefined,
): boolean {
  const ar = nonEmpty(activeRuntimeId)
  const cr = nonEmpty(candRuntimeId)
  if (ar && cr) return ar === cr
  const ah = nonEmpty(activeHostId) ?? 'local'
  const ch = candHostId.length > 0 ? candHostId : 'local'
  return ah === ch
}

function canonicalHostToken(
  runtimeId: string | null | undefined,
  hostLabel: string,
  hostId: string,
): string | null {
  const rt = nonEmpty(runtimeId)
  if (rt) return rt
  if (hostLabel.length > 0) return hostLabel
  if (hostId.length > 0 && hostId !== 'local') return hostId
  return null
}

function isCompanionThread(
  companions: readonly CompanionCandidate[],
  hostId: string,
  hostRuntimeId: string | null | undefined,
  threadId: string,
): boolean {
  for (const c of companions) {
    if (!c.thread_id) continue
    if (c.thread_id !== threadId) continue
    if (isSameHost(hostId || null, hostRuntimeId, c.host_id ?? '', c.host_runtime_id)) return true
  }
  return false
}

function formatChatSubtitle(ch: ChatCandidate, includeHost: boolean): string {
  const ws = ch.workspace_label || ch.workspace_id
  const host = ch.host_label ?? ''
  if (includeHost && host.length > 0) {
    return ws.length > 0 ? `${ws} · ${host}` : host
  }
  if (ws.length > 0) return ws
  if (host.length > 0) return host
  return ''
}

function basename(path: string): string {
  const trimmed = path.replace(/\/+$/, '')
  const idx = trimmed.lastIndexOf('/')
  return idx >= 0 ? trimmed.slice(idx + 1) : trimmed
}

function parentDir(path: string): string {
  const trimmed = path.replace(/\/+$/, '')
  const idx = trimmed.lastIndexOf('/')
  if (idx <= 0) return ''
  const dir = trimmed.slice(0, idx)
  return dir === '.' ? '' : dir
}

function sanitizeTitle(raw: string): string {
  let out = ''
  let prevSpace = true
  for (let i = 0; i < raw.length; i++) {
    const c = raw.charCodeAt(i)
    if (c === 0x0d || c === 0x0a || c === 0x09 || c === 0x20) {
      if (!prevSpace) {
        out += ' '
        prevSpace = true
      }
      continue
    }
    if (c < 0x20 || c === 0x7f) continue
    out += raw[i]!
    prevSpace = false
  }
  return out.endsWith(' ') ? out.slice(0, -1) : out
}

function escapeLabel(label: string): string {
  let out = ''
  for (let i = 0; i < label.length; i++) {
    const ch = label[i]!
    if (ch === '\\' || ch === '[' || ch === ']') out += '\\'
    out += ch
  }
  return out
}

function unescapeLabel(raw: string): string {
  let out = ''
  for (let i = 0; i < raw.length; i++) {
    if (raw[i] === '\\' && i + 1 < raw.length && (raw[i + 1] === '\\' || raw[i + 1] === '[' || raw[i + 1] === ']')) {
      i++
    }
    out += raw[i]!
  }
  return out
}

const HEX = '0123456789ABCDEF'

function encodeUriComponent(value: string): string {
  const bytes = utf8Encoder.encode(value)
  let out = ''
  for (let i = 0; i < bytes.length; i++) {
    const c = bytes[i]!
    const isAlnum = (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a)
    if (isAlnum || c === 0x2d /* '-' */ || c === 0x5f /* '_' */ || c === 0x2e /* '.' */ || c === 0x7e /* '~' */ || c === 0x3a /* ':' */) {
      out += String.fromCharCode(c)
    } else {
      out += `%${HEX[c >> 4]}${HEX[c & 0x0f]}`
    }
  }
  return out
}

function hexVal(code: number): number {
  if (code >= 0x30 && code <= 0x39) return code - 0x30
  if (code >= 0x41 && code <= 0x46) return code - 0x41 + 10
  if (code >= 0x61 && code <= 0x66) return code - 0x61 + 10
  return -1
}

function percentDecode(value: string): string | null {
  const rawBytes = utf8Encoder.encode(value)
  const out = new Uint8Array(rawBytes.length)
  let w = 0
  for (let i = 0; i < rawBytes.length; i++) {
    if (rawBytes[i] === 0x25 /* '%' */ && i + 2 < rawBytes.length) {
      const hi = hexVal(rawBytes[i + 1]!)
      const lo = hexVal(rawBytes[i + 2]!)
      if (hi >= 0 && lo >= 0) {
        out[w++] = (hi << 4) | lo
        i += 2
        continue
      }
    }
    out[w++] = rawBytes[i]!
  }
  try {
    return utf8DecoderFatal.decode(out.subarray(0, w))
  } catch {
    return null
  }
}

function isValidRawId(value: string): boolean {
  const byteLen = utf8Encoder.encode(value).length
  if (byteLen === 0 || byteLen > 256) return false
  if (value.includes('..')) return false
  for (let i = 0; i < value.length; i++) {
    const c = value.charCodeAt(i)
    if (c <= 0x20 || c === 0x7f) return false
  }
  return true
}

function isValidDecodedId(value: string): boolean {
  const byteLen = utf8Encoder.encode(value).length
  if (byteLen === 0 || byteLen > 256) return false
  if (value.includes('..')) return false
  for (let i = 0; i < value.length; i++) {
    const c = value.charCodeAt(i)
    if (c <= 0x20 || c === 0x7f) return false
  }
  return true
}

function isValidDecodedHost(value: string): boolean {
  const byteLen = utf8Encoder.encode(value).length
  if (byteLen === 0 || byteLen > 256) return false
  for (let i = 0; i < value.length; i++) {
    const c = value.charCodeAt(i)
    if (c < 0x20 || c === 0x7f) return false
  }
  return true
}

function nonEmpty(value: string | null | undefined): string | null {
  return value && value.length > 0 ? value : null
}

function trimAsciiWhitespace(value: string): string {
  return value.replace(/^[ \t\r\n]+|[ \t\r\n]+$/g, '')
}

function asciiLower(code: number): number {
  return code >= 0x41 && code <= 0x5a ? code + 32 : code
}

function isWhitespace(c: number): boolean {
  return c === 0x20 || c === 0x09 || c === 0x0a || c === 0x0d
}

function isOpeningBoundary(c: number): boolean {
  return (
    c === 0x28 /* '(' */ ||
    c === 0x5b /* '[' */ ||
    c === 0x7b /* '{' */ ||
    c === 0x22 /* '"' */ ||
    c === 0x27 /* '\'' */ ||
    c === 0x2c /* ',' */ ||
    c === 0x3a /* ':' */
  )
}

function isPlaceholderTrailingBoundary(c: number): boolean {
  return (
    isWhitespace(c) ||
    c === 0x2c /* ',' */ ||
    c === 0x2e /* '.' */ ||
    c === 0x3a /* ':' */ ||
    c === 0x3b /* ';' */ ||
    c === 0x21 /* '!' */ ||
    c === 0x3f /* '?' */ ||
    c === 0x29 /* ')' */ ||
    c === 0x5d /* ']' */ ||
    c === 0x7d /* '}' */ ||
    c === 0x22 /* '"' */ ||
    c === 0x27 /* '\'' */
  )
}
