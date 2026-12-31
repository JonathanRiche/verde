import { batch, createSignal } from 'solid-js'
import { SearchAccessDeniedError } from './chat_find'
import type { Message } from './types'

export interface TranscriptPage { messages: Message[]; cursor: string | null; newerCursor?: string | null }
export interface TranscriptPageOptions { direction?: 'forward'; around?: number }
export interface TranscriptState {
  loaded: boolean
  loading: boolean
  loadingOlder: boolean
  hasOlder: boolean
  error: string | null
  olderError: string | null
  detached: boolean
  loadingNewer: boolean
  newerError: string | null
  latestEpoch: number
  accessDenied: boolean
}
interface History extends TranscriptState { identity: string; cursor: string | null; window?: TranscriptPage }
export interface TranscriptContext {
  key: string
  identity: string
  current: () => boolean
  fetch: (cursor?: string, options?: TranscriptPageOptions) => Promise<TranscriptPage>
}
const EMPTY: TranscriptState = {
  loaded: false, loading: false, loadingOlder: false, hasOlder: false, error: null, olderError: null,
  detached: false, loadingNewer: false, newerError: null, latestEpoch: 0, accessDenied: false,
}

/// Inserts an older page ahead of a known newer boundary, keeping cached row
/// objects (and their mounted UI) when the page overlaps existing history.
export function mergeTranscriptPage(existing: Message[], page: Message[], before?: string): Message[] {
  if (!page.length) return existing
  const ids = new Set(page.map(row => row.message_id))
  const boundary = before ? existing.findIndex(row => row.message_id === before) : existing.length
  const index = boundary < 0 ? existing.length : boundary
  const old = new Map(existing.map(row => [row.message_id, row]))
  const rows = page.map(row => {
    const cached = old.get(row.message_id)
    return cached && cached.sort_index === row.sort_index && cached.role === row.role && cached.author === row.author && cached.body === row.body &&
      cached.created_at_ms === row.created_at_ms && cached.tool_call_id === row.tool_call_id &&
      cached.tool_call_kind === row.tool_call_kind && cached.tool_call_status === row.tool_call_status &&
      JSON.stringify(cached.images ?? []) === JSON.stringify(row.images ?? []) &&
      JSON.stringify(cached.files ?? []) === JSON.stringify(row.files ?? []) &&
      JSON.stringify(cached.sender ?? null) === JSON.stringify(row.sender ?? null) &&
      JSON.stringify(cached.crew_exchange ?? null) === JSON.stringify(row.crew_exchange ?? null) &&
      JSON.stringify(cached.reactions ?? []) === JSON.stringify(row.reactions ?? []) &&
      JSON.stringify(cached.system_event ?? null) === JSON.stringify(row.system_event ?? null) &&
      JSON.stringify(cached.skill_uses ?? []) === JSON.stringify(row.skill_uses ?? []) ? cached : row
  })
  return [...existing.slice(0, index).filter(row => !ids.has(row.message_id)), ...rows, ...existing.slice(index).filter(row => !ids.has(row.message_id))]
}

export function reconcileOptimisticMessages(existing: Message[], received: Message[], started: Message[]): Message[] {
  const known = new Set(started.filter(row => !row.message_id.startsWith('local-user-')).map(row => row.message_id))
  const confirmed = received.filter(row => row.role === 'user' && !row.message_id.startsWith('local-user-'))
  const images = (row: Message) => JSON.stringify((row.images ?? []).map(image => [image.path, image.mime, image.byte_size]))
  const remove = new Set<string>()
  for (const row of started) {
    if (!row.message_id.startsWith('local-user-')) continue
    const match = confirmed.findIndex(candidate => candidate.body === row.body && images(candidate) === images(row) &&
      (!known.has(candidate.message_id) || started.findIndex(item => item.message_id === candidate.message_id) > started.indexOf(row)) &&
      (candidate.created_at_ms == null || row.created_at_ms == null || candidate.created_at_ms >= row.created_at_ms - 1000))
    if (match < 0) continue
    confirmed.splice(match, 1)
    remove.add(row.message_id)
  }
  return existing.filter(row => !remove.has(row.message_id))
}

export function createTranscriptHistory(options: {
  read: (key: string) => Message[]
  write: (key: string, messages: Message[]) => void
}) {
  const [histories, setHistories] = createSignal<Record<string, History>>({})
  const pending = new Map<string, { kind: 'load' | 'older'; promise: Promise<void> }>()
  const windows = new Map<string, object>()
  const requestKey = (context: TranscriptContext) => JSON.stringify([context.key, context.identity])
  const get = (key: string, identity: string) => {
    const history = histories()[key]
    return history?.identity === identity ? history : undefined
  }
  const state = (key: string, identity: string): TranscriptState => {
    const history = get(key, identity)
    return history?.window ? { ...history, hasOlder: !!history.window.cursor } : history ?? EMPTY
  }
  const valid = (context: TranscriptContext) => context.current() && histories()[context.key]?.identity === context.identity
  const update = (context: TranscriptContext, patch: Partial<History>) => {
    if (!valid(context)) return
    setHistories(previous => ({ ...previous, [context.key]: { ...previous[context.key]!, ...patch } }))
  }
  const prepare = (context: TranscriptContext) => {
    const old = histories()[context.key]
    if (old?.identity === context.identity) return
    // Initial snapshots/optimistic rows may predate the first fetch. Only a
    // known route change invalidates them.
    if (old) options.write(context.key, [])
    setHistories(previous => ({ ...previous, [context.key]: { ...EMPTY, identity: context.identity, cursor: null } }))
  }
  async function load(context: TranscriptContext, force = false): Promise<void> {
    const key = requestKey(context)
    const active = pending.get(key)
    if (active) {
      await active.promise
      if ((force || active.kind === 'older') && context.current()) return load(context)
      return
    }
    if (!context.current()) return
    prepare(context)
    update(context, { loading: true, error: null })
    const job = (async () => {
      try {
        const previous = options.read(context.key)
        const previousIds = new Set(previous.filter(row => !row.message_id.startsWith('local-user-')).map(row => row.message_id))
        const hadHistory = histories()[context.key]!.loaded && previousIds.size > 0
        const olderCursor = histories()[context.key]!.cursor
        let page = await context.fetch()
        if (!valid(context)) return
        let received = page.messages
        let overlaps = page.messages.some(row => previousIds.has(row.message_id))
        // A refresh can contain more new rows than fit in one page. Bridge to
        // the cached tail before dropping a finished turn's live overlay.
        const seen = new Set<string>()
        while (hadHistory && previous.length && !overlaps && page.cursor) {
          if (seen.has(page.cursor)) throw new Error('Transcript pagination did not advance.')
          seen.add(page.cursor)
          page = await context.fetch(page.cursor)
          if (!valid(context)) return
          overlaps = page.messages.some(row => previousIds.has(row.message_id))
          received = mergeTranscriptPage(received, page.messages, received[0]?.message_id)
        }
        options.write(context.key, mergeTranscriptPage(reconcileOptimisticMessages(options.read(context.key), received, previous), received))
        update(context, { loaded: true, accessDenied: false, cursor: hadHistory ? olderCursor : page.cursor, hasOlder: hadHistory ? !!olderCursor : !!page.cursor })
        if (hadHistory && previous.length && !overlaps && !page.cursor) update(context, { cursor: null, hasOlder: false })
      } catch (error) {
        update(context, {
          error: error instanceof Error ? error.message : 'Could not load messages.',
          ...(error instanceof SearchAccessDeniedError ? { accessDenied: true } : {}),
        })
      } finally { update(context, { loading: false }) }
    })()
    const entry = { kind: 'load' as const, promise: job }
    pending.set(key, entry)
    try { await job } finally { if (pending.get(key) === entry) pending.delete(key) }
  }
  async function loadOlder(context: TranscriptContext): Promise<void> {
    if (get(context.key, context.identity)?.window) return pageWindow(context, 'older')
    const key = requestKey(context)
    if (!context.current() || pending.has(key)) return
    const history = histories()[context.key]
    if (history?.identity !== context.identity || !history.cursor) return
    const cursor = history.cursor
    update(context, { loadingOlder: true, olderError: null })
    const job = (async () => {
      try {
        const page = await context.fetch(cursor)
        if (!valid(context)) return
        if (page.cursor === cursor) throw new Error('Transcript pagination did not advance.')
        const existing = options.read(context.key)
        options.write(context.key, mergeTranscriptPage(existing, page.messages, existing[0]?.message_id))
        update(context, { cursor: page.cursor, hasOlder: !!page.cursor, accessDenied: false })
      } catch (error) {
        update(context, {
          olderError: error instanceof Error ? error.message : 'Could not load older messages.',
          ...(error instanceof SearchAccessDeniedError ? { accessDenied: true } : {}),
        })
      } finally { update(context, { loadingOlder: false }) }
    })()
    const entry = { kind: 'older' as const, promise: job }
    pending.set(key, entry)
    try { await job } finally { if (pending.get(key) === entry) pending.delete(key) }
  }
  // The live cache keeps receiving committed turns while the user reads a
  // separate window. A pending jump cannot replace it or survive a trip to latest.
  async function jump(context: TranscriptContext, sortIndex: number, messageId: string, current: () => boolean): Promise<boolean> {
    if (!context.current()) return false
    prepare(context)
    const key = requestKey(context)
    const request = {}
    windows.set(key, request)
    update(context, { loadingOlder: false, loadingNewer: false })
    try {
      const page = await context.fetch(undefined, { around: sortIndex })
      if (!valid(context) || windows.get(key) !== request || !current()) return false
      if (!page.messages.some(row => row.message_id === messageId)) return false
      publishWindow(context, page)
      return true
    } catch (error) {
      if (error instanceof SearchAccessDeniedError) throw error
      return false
    } finally {
      if (windows.get(key) === request) windows.delete(key)
    }
  }

  function publishWindow(context: TranscriptContext, page: TranscriptPage) {
    batch(() => {
      if (page.newerCursor) {
        update(context, { window: page, detached: true, accessDenied: false, loadingOlder: false, loadingNewer: false, olderError: null, newerError: null })
      } else {
        const tail = options.read(context.key)
        const ids = new Set(page.messages.map(row => row.message_id))
        const lastOverlap = tail.findLastIndex(row => ids.has(row.message_id))
        // A live refresh may have already added messages past this response.
        const end = page.messages.at(-1)?.sort_index
        const newer = tail.slice(lastOverlap + 1).filter(row =>
          row.sort_index == null ? row.message_id.startsWith('local-user-') : end != null && row.sort_index > end)
        options.write(context.key, [...page.messages, ...newer])
        update(context, { window: undefined, detached: false, accessDenied: false, loaded: true, cursor: page.cursor, hasOlder: !!page.cursor,
          loadingOlder: false, loadingNewer: false, olderError: null, newerError: null, error: null })
      }
    })
  }

  async function pageWindow(context: TranscriptContext, direction: 'older' | 'newer') {
    const key = requestKey(context)
    const window = get(context.key, context.identity)?.window
    const older = direction === 'older'
    const cursor = older ? window?.cursor : window?.newerCursor
    if (!window || !cursor || !valid(context) || windows.has(key)) return
    const request = {}
    windows.set(key, request)
    const current = () => valid(context) && windows.get(key) === request
    update(context, older ? { loadingOlder: true, olderError: null } : { loadingNewer: true, newerError: null })
    try {
      const page = await context.fetch(cursor, older ? undefined : { direction: 'forward' })
      if (!current()) return
      if (page.cursor === cursor) throw new Error('Transcript pagination did not advance.')
      publishWindow(context, {
        messages: mergeTranscriptPage(window.messages, page.messages, older ? window.messages[0]?.message_id : undefined),
        cursor: older ? page.cursor : window.cursor,
        newerCursor: older ? window.newerCursor : page.cursor,
      })
    } catch (error) {
      if (current()) {
        const denied = error instanceof SearchAccessDeniedError
        const message = denied ? error.message : (older ? 'Could not load earlier messages.' : 'Could not load newer messages.')
        update(context, {
          ...(older ? { olderError: message } : { newerError: message }),
          ...(denied ? { accessDenied: true } : {}),
        })
      }
    } finally {
      if (current()) update(context, older ? { loadingOlder: false } : { loadingNewer: false })
      if (windows.get(key) === request) windows.delete(key)
    }
  }

  function latest(context: TranscriptContext, snap = true) {
    const history = get(context.key, context.identity)
    const cancelled = windows.delete(requestKey(context))
    if (!history || (!history.window && !cancelled)) return
    update(context, { window: undefined, detached: false, latestEpoch: history.latestEpoch + Number(snap),
      loadingOlder: false, loadingNewer: false, olderError: null, newerError: null })
  }

  const windowMessages = (key: string, identity: string) => get(key, identity)?.window?.messages
  const matches = (key: string, identity: string) => !histories()[key] || histories()[key]!.identity === identity
  return { state, load, loadOlder, loadNewer: (context: TranscriptContext) => pageWindow(context, 'newer'), jump, latest, windowMessages, matches }
}
