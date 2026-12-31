import { expect, test } from 'bun:test'
import { fetchTranscriptPage } from './store'
import { SearchAccessDeniedError } from './chat_find'
import { createTranscriptHistory, mergeTranscriptPage, reconcileOptimisticMessages } from './transcript_history'
const message = (id, body = id) => ({ message_id: id, role: 'assistant', author: 'Codex', body })
const page = (ids, cursor = null) => ({ messages: ids.map(id => message(id)), cursor })
function fixture(fetch) {
  let messages = [], identity = 'a'
  const api = createTranscriptHistory({ read: () => messages, write: (_, value) => { messages = value } })
  const context = (id = identity) => ({ key: 'pane', identity: id, current: () => identity === id, fetch })
  return { api, context, messages: () => messages, setMessages: value => { messages = value }, route: value => { identity = value }, state: () => api.state('pane', identity) }
}
const deferred = () => { let resolve; const promise = new Promise(done => { resolve = done }); return { promise, resolve } }

test('initial load publishes only recent messages; older history is explicitly requested and retains objects', async () => {
  const calls = []
  const f = fixture(async cursor => { calls.push(cursor); return cursor ? page(['old', 'recent']) : page(['recent'], 'older') })
  await f.api.load(f.context())
  expect(calls).toEqual([undefined])
  expect(f.state()).toMatchObject({ loaded: true, hasOlder: true, loading: false })
  const recent = f.messages()[0]
  await f.api.loadOlder(f.context())
  expect(calls).toEqual([undefined, 'older'])
  expect(f.messages().map(row => row.message_id)).toEqual(['old', 'recent'])
  expect(f.messages()[1]).toBe(recent)
  expect(f.state().hasOlder).toBe(false)
})

test('failed older request preserves the cursor and loaded history for retry', async () => {
  let failing = true
  const f = fixture(async cursor => { if (cursor && failing) throw new Error('offline'); return cursor ? page(['old']) : page(['new'], 'older') })
  await f.api.load(f.context())
  await f.api.loadOlder(f.context())
  expect(f.state()).toMatchObject({ hasOlder: true, loadingOlder: false, olderError: 'offline' })
  expect(f.messages().map(row => row.message_id)).toEqual(['new'])
  failing = false
  await f.api.loadOlder(f.context())
  expect(f.state()).toMatchObject({ hasOlder: false, olderError: null })
  expect(f.messages().map(row => row.message_id)).toEqual(['old', 'new'])
})

test('refresh preserves expanded history and its oldest cursor', async () => {
  let refreshed = false
  const calls = []
  const f = fixture(async cursor => {
    calls.push(cursor)
    if (cursor === 'oldest') return page(['oldest'])
    if (cursor) return page(['older'], 'oldest')
    return refreshed ? page(['recent', 'latest'], 'wrong-new-cursor') : page(['recent'], 'older')
  })
  await f.api.load(f.context()); await f.api.loadOlder(f.context())
  refreshed = true
  await f.api.load(f.context()); await f.api.loadOlder(f.context())
  expect(calls.at(-1)).toBe('oldest')
  expect(f.messages().map(row => row.message_id)).toEqual(['oldest', 'older', 'recent', 'latest'])
})

test('refresh bridges new-page gaps to the cached tail without losing older history', async () => {
  let refreshing = false
  const f = fixture(async cursor => !refreshing ? page(['m0'], 'older')
    : cursor === 'gap' ? page(['m0', 'm1'], 'older') : page(['m2'], 'gap'))
  await f.api.load(f.context())
  refreshing = true
  await f.api.load(f.context())
  expect(f.messages().map(row => row.message_id)).toEqual(['m0', 'm1', 'm2'])
  expect(f.state().hasOlder).toBe(true)
})

test('failed gap catch-up leaves the cache intact and retries the whole refresh', async () => {
  let refreshing = false, failing = true
  const f = fixture(async cursor => {
    if (!refreshing) return page(['m0'])
    if (cursor && failing) throw new Error('offline')
    return cursor ? page(['m0', 'm1']) : page(['m2'], 'gap')
  })
  await f.api.load(f.context()); refreshing = true
  await f.api.load(f.context())
  expect(f.messages().map(row => row.message_id)).toEqual(['m0'])
  expect(f.state().error).toBe('offline')
  failing = false
  await f.api.load(f.context())
  expect(f.messages().map(row => row.message_id)).toEqual(['m0', 'm1', 'm2'])
})

test('a previously empty transcript acquires a cursor when a long turn commits', async () => {
  let initial = true
  const f = fixture(async () => initial ? page([]) : page(['tail'], 'older'))
  await f.api.load(f.context()); initial = false; await f.api.load(f.context())
  expect(f.state().hasOlder).toBe(true)
})

test('route changes discard stale responses and scope errors/loading independently', async () => {
  const old = deferred()
  const f = fixture(async () => old.promise)
  const pending = f.api.load(f.context())
  f.route('b')
  await f.api.load({ ...f.context(), fetch: async () => page(['route-b']) })
  old.resolve(page(['route-a'], 'old-cursor')); await pending
  expect(f.messages().map(row => row.message_id)).toEqual(['route-b'])
  expect(f.state()).toMatchObject({ loading: false, hasOlder: false, error: null })
})

test('forced terminal refresh waits for an in-flight initial fetch then requests committed rows', async () => {
  const first = deferred()
  let calls = 0
  const f = fixture(async () => ++calls === 1 ? first.promise : page(['before', 'committed']))
  const initial = f.api.load(f.context())
  const terminal = f.api.load(f.context(), true)
  first.resolve(page(['before']))
  await Promise.all([initial, terminal])
  expect(calls).toBe(2)
  expect(f.messages().map(row => row.message_id)).toEqual(['before', 'committed'])
})

test('durable refresh reconciles only captured optimistic sends confirmed by new user rows', () => {
  const optimistic = { message_id: 'local-user-one', role: 'user', body: 'same', created_at_ms: 5000 }
  const newer = { ...optimistic, message_id: 'local-user-two' }
  const durable = { ...optimistic, message_id: 'durable' }
  expect(reconcileOptimisticMessages([optimistic, newer], [durable], [optimistic])).toEqual([newer])
  expect(reconcileOptimisticMessages([optimistic], [{ ...durable, created_at_ms: 100 }], [optimistic])).toEqual([optimistic])
})

test('identical bodies at different IDs survive prepend without borrowing the wrong identity', () => {
  const newer = message('new', 'same')
  const merged = mergeTranscriptPage([newer], [message('old', 'same')], 'new')
  expect(merged.map(row => row.message_id)).toEqual(['old', 'new'])
  expect(merged[1]).toBe(newer)
})

test('mergeTranscriptPage refreshes cached rows when files, sender, or reactions change', () => {
  const base = {
    ...message('m1', 'hello'),
    files: [{ path: '/a.txt', name: 'a.txt' }],
    sender: { kind: 'user', label: 'Alice' },
    reactions: [{ emoji: '👍', count: 1 }],
  }
  expect(mergeTranscriptPage([base], [{ ...base }])[0]).toBe(base)

  const withReaction = { ...base, reactions: [{ emoji: '👍', count: 2 }] }
  expect(mergeTranscriptPage([base], [withReaction])[0]).toBe(withReaction)

  const withFile = { ...base, files: [{ path: '/b.txt', name: 'b.txt' }] }
  expect(mergeTranscriptPage([base], [withFile])[0]).toBe(withFile)

  const withSender = { ...base, sender: { kind: 'companion', label: 'Moss' } }
  expect(mergeTranscriptPage([base], [withSender])[0]).toBe(withSender)
})

test('load waits for in-flight loadOlder and then fetches latest messages', async () => {
  const older = deferred()
  let hasLatest = false
  const f = fixture(async cursor => {
    if (cursor === 'older') return older.promise
    return hasLatest ? page(['m2', 'm3'], 'older') : page(['m2'], 'older')
  })
  await f.api.load(f.context())
  const olderReq = f.api.loadOlder(f.context())
  hasLatest = true
  const refreshReq = f.api.load(f.context())
  older.resolve(page(['m1']))
  await Promise.all([olderReq, refreshReq])
  expect(f.messages().map(row => row.message_id)).toEqual(['m1', 'm2', 'm3'])
})

const indexedPage = (indices, cursor = null, newerCursor = null) => ({
  messages: indices.map(index => ({ ...message(`m${index}`), sort_index: index })), cursor, newerCursor,
})

test('centered jump keeps live refreshes offscreen and pages in both directions to the latest tail', async () => {
  let refreshed = false
  const f = fixture(async (cursor, options) => {
    if (options?.around === 4) return indexedPage([4, 5], 'before', 'after')
    if (cursor === 'before') return indexedPage([2, 3], 'first')
    if (cursor === 'after' && options?.direction === 'forward') return indexedPage([6], 'final')
    if (cursor === 'final' && options?.direction === 'forward') return indexedPage([7, 8])
    return refreshed ? indexedPage([7, 8, 9], 'tail') : indexedPage([7, 8], 'tail')
  })
  const context = f.context()
  const ids = () => f.api.windowMessages('pane', 'a')?.map(row => row.sort_index)
  await f.api.load(context)
  expect(await f.api.jump(context, 4, 'm4', () => true)).toBeTrue()
  expect(f.state()).toMatchObject({ detached: true, hasOlder: true })
  expect(ids()).toEqual([4, 5])
  refreshed = true
  await f.api.load(context, true)
  expect(ids()).toEqual([4, 5])
  expect(f.messages().map(row => row.sort_index)).toEqual([7, 8, 9])
  await f.api.loadOlder(context)
  expect(ids()).toEqual([2, 3, 4, 5])
  await f.api.loadNewer(context)
  expect(ids()).toEqual([2, 3, 4, 5, 6])
  await f.api.loadNewer(context)
  expect(ids()).toBeUndefined()
  expect(f.state()).toMatchObject({ detached: false, hasOlder: true })
  expect(f.messages().map(row => row.sort_index)).toEqual([2, 3, 4, 5, 6, 7, 8, 9])
})

test('jump to latest restores the current cache immediately and cancels an in-flight page', async () => {
  const pending = deferred()
  const f = fixture(async (cursor, options) => {
    if (options?.around === 4) return indexedPage([4, 5], 'before', 'after')
    if (cursor === 'after') return pending.promise
    return indexedPage([9, 10], 'tail')
  })
  const context = f.context()
  await f.api.load(context)
  expect(await f.api.jump(context, 4, 'm4', () => true)).toBeTrue()
  const paging = f.api.loadNewer(context)
  f.api.latest(context)
  pending.resolve(indexedPage([6, 7], 'after-2'))
  await paging
  expect(f.state()).toMatchObject({ detached: false, loadingNewer: false, latestEpoch: 1 })
  expect(f.messages().map(row => row.sort_index)).toEqual([9, 10])
})


test('centered and forward requests preserve the gateway cursors and legacy row IDs', async () => {
  const args = { workspace_id: 'ws', local_thread_id: 'thread' }
  const centered = await fetchTranscriptPage(async (method, params) => {
    expect(method).toBe('chat.message.list')
    expect(params).toEqual({ ...args, direction: 'backward', limit: 40, around_sort_index: 0 })
    return { result: { messages: [{ message_id: '', sort_index: 0, body: 'first' }], older_cursor: null, newer_cursor: 'f:0' } }
  }, args, undefined, { around: 0 })
  expect(centered).toMatchObject({ messages: [{ message_id: 'thread-0', sort_index: 0 }], cursor: null, newerCursor: 'f:0' })
  const newer = await fetchTranscriptPage(async (method, params) => {
    expect(method).toBe('chat.message.list')
    expect(params).toEqual({ ...args, direction: 'forward', limit: 40, cursor: 'f:0' })
    return { result: { messages: [{ sort_index: 1, body: 'next' }], next_cursor: 'f:1' } }
  }, args, centered.newerCursor, { direction: 'forward' })
  expect(newer).toMatchObject({ messages: [{ message_id: 'thread-1', sort_index: 1 }], cursor: 'f:1' })
})

test('access denial on centered history jump short-circuits and propagates SearchAccessDeniedError', async () => {
  const args = { workspace_id: 'ws', local_thread_id: 'thread' }
  let calls = 0
  await expect(fetchTranscriptPage(async () => {
    calls++
    return { error: { code: 'access_denied', message: 'private chat' } }
  }, args, undefined, { around: 5 })).rejects.toBeInstanceOf(SearchAccessDeniedError)
  expect(calls).toBe(1)

  // Plain string gateway error uses history-specific copy rather than search-only copy.
  await expect(fetchTranscriptPage(async () => ({ ok: false, error: 'insufficient_scope' }), args, 'opaque-1'))
    .rejects.toThrow('You do not have access to this chat.')

  const f = fixture(async () => { throw new SearchAccessDeniedError('private chat') })
  await expect(f.api.jump(f.context(), 5, 'm-5', () => true)).rejects.toBeInstanceOf(SearchAccessDeniedError)
})

test('access denial on loadOlder and detached loadNewer marks history accessDenied until a fresh load succeeds', async () => {
  let deny = false
  const f = fixture(async (cursor, options) => {
    if (deny) throw new SearchAccessDeniedError('You do not have access to this chat.')
    if (options?.around != null) return { messages: [message('m-5', 'five')], cursor: 'opaque-b-5', newerCursor: 'opaque-f-5' }
    if (!cursor) return { messages: [message('m-9', 'nine')], cursor: 'opaque-b-9' }
    return { messages: [message('m-1', 'one')], cursor: null }
  })
  await f.api.load(f.context())
  expect(f.state().accessDenied).toBeFalse()

  deny = true
  await f.api.loadOlder(f.context())
  expect(f.state()).toMatchObject({ accessDenied: true, olderError: 'You do not have access to this chat.' })

  deny = false
  await f.api.load(f.context(), true)
  expect(f.state().accessDenied).toBeFalse()
  expect(await f.api.jump(f.context(), 5, 'm-5', () => true)).toBeTrue()
  expect(f.state()).toMatchObject({ detached: true, accessDenied: false })

  deny = true
  await f.api.loadNewer(f.context())
  expect(f.state()).toMatchObject({ accessDenied: true, newerError: 'You do not have access to this chat.' })
})
