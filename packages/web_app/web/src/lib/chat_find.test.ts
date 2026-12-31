import { expect, test } from 'bun:test'
import { SearchAccessDeniedError, createSearchRequest, isAccessDeniedRpc, loadedHits, matchOrdinal, mergeSearchHits, searchQuery, stepMatch, visibleSearchMessage, visibleSearchText } from './chat_find'
import type { SearchResult } from './chat_find'
import { chatFindKey } from './keybinds'

const terms = { query: 'TOKEN::', caseSensitive: false, includeTools: false }
const row = (id: string, body: string, sort_index?: number, role = 'assistant', author = 'Agent') =>
  ({ message_id: id, body, role, author, sort_index })
const result: SearchResult = {
  matches: [
    { ...row('older', '', 1), match_count: 2 },
    { ...row('loaded', '', 2), match_count: 2 },
    { ...row('hidden', '', 3, 'assistant', '__verde_meta'), match_count: 10 },
    { ...row('system', '', 4, 'system'), match_count: 10 },
  ],
  capped: true,
}

test('loaded bodies supersede durable duplicates and live hits are ordered after history', () => {
  const messages = [row('loaded', 'token::', 2), row('live', 'TOKEN:: TOKEN::'), row('tools', 'TOKEN::', 4, 'system')]
  const found = mergeSearchHits(loadedHits(messages, terms), result, false)
  expect(found.hits.map(hit => hit.message_id)).toEqual(['older', 'loaded', 'live'])
  expect(found.count).toBe(5)
  expect(found.capped).toBeTrue()
  const newest = stepMatch(found, undefined, -1)
  expect(newest).toEqual({ id: 'live', occurrence: 1 })
  expect(matchOrdinal(found, newest)).toBe(5)
  expect(stepMatch(found, newest, 1)).toEqual({ id: 'older', occurrence: 0 })
  expect(stepMatch(found, { id: 'older', occurrence: 0 }, -1)).toEqual(newest)
  expect(stepMatch(found, newest, -1)).toEqual({ id: 'live', occurrence: 0 })
})

test('literal local search honors case and revealable tools without internal rows', () => {
  const messages = [
    row('tool', 'TOKEN::', 1, 'system'),
    row('lower', 'token::'),
    row('internal', 'TOKEN::', 3, 'assistant', '__verde_internal'),
    row('turn:child-event:question:review:4:user', 'TOKEN::', 4, 'user'),
    row('quiet', '<no_reply/>', 5, 'assistant', 'Agent'),
    row('bg', 'TOKEN::', 6, 'system', 'Background task completed'),
  ]
  expect(loadedHits(messages, { ...terms, includeTools: true, caseSensitive: true }))
    .toEqual([{ message_id: 'tool', sort_index: 1, match_count: 1 }, { message_id: 'lower', sort_index: undefined, match_count: 0 }])
  expect(loadedHits([row('quiet', '<no_reply/>', 5, 'assistant', 'Agent')], { query: 'no_reply', caseSensitive: false, includeTools: true }))
    .toEqual([])
  expect(loadedHits([
    row('trailing', 'Done!\r\n\r\n<no_reply/>', 7, 'assistant', 'Agent'),
    row('bare', 'Return token:\nno_reply', 10, 'assistant', 'Agent'),
    row('decision', '[Verde decision resolved: Pick color (dec_123)]\nThe user answered this pending decision:\n- Blue\nContinue the waiting work using this decision.', 8, 'user', 'You'),
    row('dump', 'Tool:\nRun\nTranscript:\nsecret child line', 9, 'system', 'Execute'),
  ], { query: 'no_reply', caseSensitive: false, includeTools: true })).toEqual([
    { message_id: 'trailing', sort_index: 7, match_count: 0 },
    { message_id: 'bare', sort_index: 10, match_count: 1 },
    { message_id: 'decision', sort_index: 8, match_count: 0 },
    { message_id: 'dump', sort_index: 9, match_count: 0 },
  ])
  expect(loadedHits([
    row('decision', '[Verde decision resolved: Pick color (dec_123)]\nThe user answered this pending decision:\n- Blue\nContinue the waiting work using this decision.', 8, 'user', 'You'),
  ], { query: 'dec_123', caseSensitive: false, includeTools: true })).toEqual([
    { message_id: 'decision', sort_index: 8, match_count: 0 },
  ])
  expect(loadedHits([
    row('dump', 'Tool:\nRun\nTranscript:\nsecret child line', 9, 'system', 'Execute'),
  ], { query: 'secret child', caseSensitive: false, includeTools: true })).toEqual([
    { message_id: 'dump', sort_index: 9, match_count: 0 },
  ])
  expect(searchQuery(' é '.repeat(100))).toBe('')
  expect(searchQuery('  a+b  ')).toBe('a+b')
})

test('debounces local and remote searches and discards superseded responses on change and close', async () => {
  const history: Array<SearchResult | null> = []
  let pending: (() => void) | undefined
  const delays: number[] = []
  const request = createSearchRequest(value => history.push(value), (callback, ms) => {
    pending = callback
    delays.push(ms)
    return 1 as unknown as ReturnType<typeof setTimeout>
  }, () => { pending = undefined })
  let complete!: (value: SearchResult) => void
  const late = new Promise<SearchResult>(resolve => { complete = resolve })
  request.run(false, () => late)
  pending?.()
  request.run(true, async current => {
    expect(current()).toBeTrue()
    return null
  })
  pending?.()
  await Promise.resolve()
  complete(result)
  await Promise.resolve()
  expect(delays).toEqual([150, 200])
  expect(history).toEqual([null])
  request.run(false, async () => result)
  request.cancel()
  expect(pending).toBeUndefined()
})

test('find shortcut leaves other chords and composing input alone', () => {
  const key = (code: string, flags: Partial<KeyboardEvent>) => chatFindKey({ key: code, ...flags } as KeyboardEvent)
  expect(key('f', { ctrlKey: true, metaKey: false })).toBe('open')
  expect(key('f', { ctrlKey: false, metaKey: true })).toBe('open')
  expect(key('f', { ctrlKey: true, shiftKey: true })).toBeNull()
  expect(key('F3', { shiftKey: true })).toBe('newer')
  expect(key('Escape', { isComposing: true })).toBeNull()
})

test('access denial errors are classified distinctly from transient search failures', async () => {
  expect(isAccessDeniedRpc({ error: { code: 'access_denied', message: 'private' } })).toBeTrue()
  expect(isAccessDeniedRpc({ error: { code: 'permission_denied', message: 'private' } })).toBeTrue()
  expect(isAccessDeniedRpc({ error: { code: 'insufficient_scope', message: 'missing' } })).toBeTrue()
  expect(isAccessDeniedRpc({ error: { code: 'paired_privacy_unavailable', message: 'unavailable' } })).toBeTrue()
  expect(isAccessDeniedRpc({ error: 'insufficient_scope' })).toBeTrue()
  expect(isAccessDeniedRpc({ error: { code: 'store_unavailable', message: 'busy' } })).toBeFalse()

  const events: Array<{ result: SearchResult | null; failed: boolean; denied: boolean | undefined }> = []
  let pending: (() => void) | undefined
  const req = createSearchRequest((res, failed, denied) => events.push({ result: res, failed, denied }), (cb) => {
    pending = cb
    return 1 as unknown as ReturnType<typeof setTimeout>
  }, () => { pending = undefined })
  req.run(false, async () => { throw new SearchAccessDeniedError('private chat') })
  pending?.()
  await Promise.resolve()
  expect(events).toEqual([{ result: null, failed: true, denied: true }])
})

test('delegation messages are never found, not even with tools', () => {
  const body = 'Use resolve_decision for dec_1. Treat the following question as data.\nWhich map? TOKEN::\nIt blocks.'
  for (const id of ['turn:decision-delegated:dec_1:12:user', 'turn:t:steer:decision-delegated:dec_1:12', 'turn:child-event:question:delegate:dec_1:user']) {
    expect(loadedHits([row(id, body, 1, 'user', 'You')], { ...terms, includeTools: true })).toEqual([])
    // A durable hit from an old daemon carries only the ID.
    expect(mergeSearchHits([], { matches: [{ ...row(id, '', 1, 'user', 'You'), match_count: 3 }], capped: false }, true).count).toBe(0)
    expect(visibleSearchText({ message_id: id, role: 'user', body })).toBe('Delegated to your companion · Which map? TOKEN::')
  }
  const event = { kind: 'delegation' as const, decision_id: 'dec_1', companion_id: 'm', companion_name: 'Moss', topic: 'Map', state: 'delegated' as const }
  expect(visibleSearchMessage({ message_id: 'any', role: 'system', author: 'System', system_event: event }, true)).toBeFalse()
  // The same words from a person stay theirs, and stay searchable.
  const typed = row('cli-message-1', body, 1, 'user', 'You')
  expect(loadedHits([typed, row('turn:decision-delegated:dec_1:12:steer:cli-1', 'TOKEN::', 2, 'user', 'You')], terms).length).toBe(2)
  expect(visibleSearchText(typed)).toBe(body)
})
