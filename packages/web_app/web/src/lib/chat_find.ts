import { delegationEvent, delegationLabel } from './delegation_event'
import type { Message } from './types'

export const CHAT_SEARCH_CAPABILITY = 'chat.message.search.v1'
export const MAX_RENDERED_HITS = 64
export const MAX_MESSAGE_HITS = 256
const MAX_QUERY_BYTES = 256

export interface SearchOptions { query: string; caseSensitive: boolean; includeTools: boolean }
export interface SearchHit { message_id: string; sort_index?: number; match_count: number }
export interface SearchResult {
  matches: Array<SearchHit & { role: string; author: string }>
  capped: boolean
}
export interface FindPosition { id: string; occurrence: number }

export function searchQuery(value: string): string {
  const query = value.trim()
  return new TextEncoder().encode(query).length <= MAX_QUERY_BYTES ? query : ''
}

// Match the daemon's ASCII case folding and keep UTF-16 offsets usable by DOM Ranges.
const fold = (value: string) => value.replace(/[A-Z]/g, char => char.toLowerCase())

export function* occurrences(text: string, options: Pick<SearchOptions, 'query' | 'caseSensitive'>, limit = MAX_MESSAGE_HITS) {
  if (!options.query) return
  const query = options.caseSensitive ? options.query : fold(options.query)
  const body = options.caseSensitive ? text : fold(text)
  let start = 0
  for (let index = 0; index < limit; index++) {
    const offset = body.indexOf(query, start)
    if (offset < 0) return
    yield offset
    start = offset + query.length
  }
}

const QUIET_ASSISTANT_MARKERS = new Set(['<no_reply/>', '<no_reply />', '[no_reply]', '<silent/>', '<silent />', 'no_reply'])
const TRAILING_QUIET_MARKERS = new Set(['<no_reply/>', '<no_reply />', '[no_reply]', '<silent/>', '<silent />'])
const HIDDEN_SYSTEM_AUTHORS = new Set([
  'Background command',
  'Backgrounded command',
  'Background task completed',
  'Background task failed',
  'Background task stopped',
])
const DECISION_RESOLVED_PREFIX = '[Verde decision resolved: '
const DECISION_RESOLVED_INTROS = [
  'The user answered this pending decision:',
  'The companion decided this delegated item:',
]
const DECISION_RESOLVED_FOOTER = 'Continue the waiting work using this decision.'

export function visibleSearchText(row: Pick<Message, 'role' | 'body'> & Partial<Pick<Message, 'message_id' | 'system_event'>>): string {
  // Never the instructions behind a delegation, whoever asks for the text.
  const event = delegationEvent({ message_id: row.message_id ?? '', body: row.body, system_event: row.system_event })
  if (event) return delegationLabel(event)
  let body = row.body
  if (row.role === 'assistant') {
    const lines = body.split(/\r?\n/)
    let end = lines.length
    while (end > 0) {
      const trimmed = lines[end - 1].trim()
      if (!trimmed) { end--; continue }
      if (TRAILING_QUIET_MARKERS.has(trimmed.toLowerCase())) { end--; continue }
      break
    }
    body = lines.slice(0, end).join('\n')
  }
  const trimmed = body.trim()
  if (trimmed.startsWith(DECISION_RESOLVED_PREFIX)) {
    const nl = trimmed.indexOf('\n')
    if (nl < 0) return ''
    let rest = trimmed.slice(nl + 1).trim()
    for (const intro of DECISION_RESOLVED_INTROS) {
      if (rest.startsWith(intro)) {
        rest = rest.slice(intro.length).trim()
        break
      }
    }
    if (rest.endsWith(DECISION_RESOLVED_FOOTER)) {
      rest = rest.slice(0, rest.length - DECISION_RESOLVED_FOOTER.length).trim()
    }
    return rest
  }
  const transcriptAt = body.indexOf('\nTranscript:\n')
  if (transcriptAt >= 0) body = body.slice(0, transcriptAt)
  return body
}

export function visibleSearchMessage(row: Pick<Message, 'role' | 'author' | 'message_id' | 'system_event'>, includeTools: boolean, body = ''): boolean {
  if (row.author.startsWith('__verde_') || (row.message_id.endsWith('-stream') && row.author === 'Thinking' && !includeTools)) return false
  if (row.role === 'assistant' && QUIET_ASSISTANT_MARKERS.has(body.trim().toLowerCase())) return false
  if (row.role === 'system' && HIDDEN_SYSTEM_AUTHORS.has(row.author)) return false
  if (!includeTools && (row.role === 'system' || row.role === 'tool')) return false
  // Verde's own delegation messages; the hit of an old daemon has only the ID.
  if (delegationEvent({ message_id: row.message_id, body, system_event: row.system_event })) return false
  if (/^turn:child-event:question:(review|delegate):.*:user$/.test(row.message_id)) return false
  return !['[Verde] A crew question is ready for your review.', '[Verde] The user asked you to decide.'].includes(body.trim())
}

export function loadedHits(rows: Message[], options: SearchOptions, bodyFor: (message: Message) => string = visibleSearchText, cache?: WeakMap<Message, SearchHit>): SearchHit[] {
  return rows.filter(row => visibleSearchMessage(row, options.includeTools, row.body)).map(row => {
    const cached = cache?.get(row)
    if (cached) return cached
    let match_count = 0
    for (const _ of occurrences(bodyFor(row), options)) match_count++
    const hit = { message_id: row.message_id, sort_index: row.sort_index, match_count }
    cache?.set(row, hit)
    return hit
  })
}

export function mergeSearchHits(local: SearchHit[], durable: SearchResult | null, includeTools: boolean) {
  const byId = new Map<string, SearchHit>()
  for (const hit of durable?.matches ?? []) {
    if (visibleSearchMessage(hit, includeTools) && Number.isSafeInteger(hit.match_count) && hit.match_count > 0)
      byId.set(hit.message_id, hit)
  }
  for (const hit of local) {
    // A loaded row may have a newer body or a projection of structured data.
    const persisted = byId.get(hit.message_id)
    byId.set(hit.message_id, { ...hit, sort_index: hit.sort_index ?? persisted?.sort_index })
  }
  let count = 0
  const hits = [...byId.values()].filter(hit => hit.match_count > 0)
    .sort((a, b) => (a.sort_index ?? Infinity) - (b.sort_index ?? Infinity))
    .map(hit => {
      const start = count
      count += hit.match_count
      return { ...hit, start }
    })
  return { hits, count, capped: durable?.capped ?? false }
}
export type SearchIndex = ReturnType<typeof mergeSearchHits>

export function matchOrdinal(index: SearchIndex, active: FindPosition | undefined): number {
  const hit = index.hits.find(row => row.message_id === active?.id)
  return hit && active ? hit.start + Math.min(active.occurrence, hit.match_count - 1) + 1 : 0
}

export function stepMatch(index: SearchIndex, active: FindPosition | undefined, direction: -1 | 1): FindPosition | undefined {
  if (!index.count) return undefined
  const ordinal = matchOrdinal(index, active)
  const offset = ordinal ? (ordinal - 1 + direction + index.count) % index.count : index.count - 1
  const hit = index.hits.findLast(row => row.start <= offset)!
  return { id: hit.message_id, occurrence: offset - hit.start }
}

const ACCESS_DENIED_CODES = new Set([
  'access_denied',
  'permission_denied',
  'forbidden',
  'insufficient_scope',
  'scope_denied',
  'paired_privacy_unavailable',
])

export class SearchAccessDeniedError extends Error {
  constructor(message = 'Search is not available for this chat.') {
    super(message)
    this.name = 'SearchAccessDeniedError'
  }
}

export function isAccessDeniedRpc(response: { error?: { code?: string; message?: string } | string } | null | undefined): boolean {
  const err = response?.error
  const code = typeof err === 'string' ? err : err?.code
  return typeof code === 'string' && ACCESS_DENIED_CODES.has(code)
}

/** Replacing or clearing a request invalidates both its timer and any response already in flight. */
export function createSearchRequest(
  result: (result: SearchResult | null, failed: boolean, denied?: boolean) => void,
  schedule = (run: () => void, ms: number) => setTimeout(run, ms),
  unschedule = (timer: ReturnType<typeof setTimeout>) => clearTimeout(timer),
) {
  let sequence = 0
  let timer: ReturnType<typeof setTimeout> | undefined
  const cancel = () => { sequence++; if (timer !== undefined) unschedule(timer); timer = undefined }
  const run = (remote: boolean, search: (current: () => boolean) => Promise<SearchResult | null>) => {
    cancel()
    const request = sequence
    const current = () => request === sequence
    timer = schedule(async () => {
      timer = undefined
      try {
        const value = await search(current)
        if (current()) result(value, false, false)
      } catch (error) {
        if (current()) result(null, true, error instanceof SearchAccessDeniedError)
      }
    }, remote ? 200 : 150)
  }
  return { run, cancel }
}
