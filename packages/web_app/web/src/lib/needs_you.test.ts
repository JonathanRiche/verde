import { describe, expect, test } from 'bun:test'

import { parseNeedsCards } from './companion_r2'
import { auditLabel, fetchAudit, labelError, parseDelegations, saveDelegation, typeLabel, upsertParams, type AuditEntry } from './companion_delegations'
import type { ChatConnection } from './connections'
import { createRemoteHosts, optionalRead, readHost } from './needs_hosts'
import { EMPTY_CUE, countBadge, cueText, freshCue, mergeNeeds, needsCount, needsLabel, type NeedsHost } from './needs_you'
import { parseQuestionCard, type QuestionCard } from './questions'
import type { RpcEnvelope } from './types'

const raw = (id: string, extra: Record<string, unknown> = {}) => ({
  id, thread_id: 't', workspace_id: 'ws', turn_id: 'turn', title: `Title ${id}`, status: 'open', companion_id: 'moss', companion_name: 'Moss',
  questions: [{ id: 'q', kind: 'text', question: 'What?' }], ...extra,
})
const question = (id: string, extra: Record<string, unknown> = {}): QuestionCard => ({ ...parseQuestionCard(raw(id, extra))!, ...(extra.runtime_id ? { runtime_id: String(extra.runtime_id) } : {}) })
const cards = (...rows: Array<Record<string, unknown>>) => parseNeedsCards({ cards: rows })
const approval = (id: string, extra: Record<string, unknown> = {}) => cards({ kind: 'approval', id, turn_id: `turn-${id}`, call_id: 'call', workspace_id: 'ws', thread_id: `thread-${id}`, ...extra })[0]!
const host = (extra: Partial<NeedsHost> = {}): NeedsHost => ({
  runtime_id: 'local', label: '', remote: false, status: 'ok', questions: 'ok', question_cards: [], needs: 'ok', needs_cards: [], companions: [], ...extra,
})
const paired = (extra: Partial<NeedsHost> = {}) => host({ runtime_id: 'studio', label: 'Studio', remote: true, ...extra })

describe('the inbox', () => {
  test('counts the union, never the larger list', () => {
    const local = host({
      question_cards: [question('q1'), question('q2')],
      needs_cards: [approval('a1'), ...cards({ kind: 'workspace_request', id: 'w1', request_id: 'r' })],
      companions: [{ needs_you: 2, questions_open: 2 }],
      approvals: [{ card: { ...approval('snapshot'), thread_id: 'thread-a1' }, owned: true }, { card: approval('plain'), owned: false }],
    })
    // Two questions, one approval listed twice, one of an ordinary chat, one request.
    expect(needsCount([local])).toBe(5)
    expect(needsCount([local, paired({ question_cards: [question('q1', { runtime_id: 'studio' })] })])).toBe(6)
    expect(needsCount([])).toBe(0)
  })

  test('leaves out settled questions, blocked and budget cards, and doubled decisions', () => {
    const needs_cards = cards({ kind: 'blocked', id: 'b' }, { kind: 'budget', id: 'g' }, { kind: 'decision', id: 'dec', decision_id: 'dec' })
    expect(needsCount([host({ question_cards: [question('dec'), question('s', { status: 'snoozed' }), question('d', { status: 'delegated' })], needs_cards })])).toBe(1)
    // Without structured questions the prose decision is all there is.
    const old = mergeNeeds([host({ questions: 'unsupported', needs_cards })])
    expect([old.total, old.decisions.length, old.questions.length]).toEqual([1, 1, 0])
  })

  test('approvals come first in their own group; questions oldest first', () => {
    const inbox = mergeNeeds([
      host({
        question_cards: [question('new', { created_at_ms: 30 }), question('undated'), question('old', { created_at_ms: 10 })],
        needs_cards: [...cards({ kind: 'self_change', id: 'c', created_at_ms: 1 }), approval('late', { created_at_ms: 9 }), approval('early', { created_at_ms: 2 })],
      }),
      paired({ question_cards: [question('mid', { created_at_ms: 20, runtime_id: 'studio' })] }),
    ])
    expect(inbox.approvals.map((item) => item.card.key)).toEqual(['early', 'late', 'c'])
    expect(inbox.questions.map((item) => item.card.id)).toEqual(['old', 'mid', 'new', 'undated'])
    expect(inbox.questions[1]).toMatchObject({ runtime_id: 'studio', host_label: 'Studio', stale: false })
  })

  test('one machine reached twice counts once, and never as remote when it is this one', () => {
    const here = host({ question_cards: [question('q')] })
    const there = paired({ question_cards: [question('r', { runtime_id: 'studio' })] })
    expect(needsCount([here, there, { ...there, label: 'Studio over VPN' }, { ...here, remote: true, label: 'Myself' }])).toBe(2)
    expect(mergeNeeds([paired({ status: 'offline' }), there]).questions).toHaveLength(1)
  })

  test('before the lists arrive the companions\' own counts stand in', () => {
    const early = host({ questions: 'loading', needs: 'loading', companions: [{ needs_you: 2, questions_open: 3 }, { needs_you: 1, questions_open: 0 }],
      approvals: [{ card: approval('crew'), owned: true }, { card: approval('plain'), owned: false }] })
    expect(needsCount([early])).toBe(7)
    expect(needsCount([{ ...early, questions: 'ok', needs: 'ok' }])).toBe(2)
  })

  test('an old paired machine gives a number and "Open on host"', () => {
    const inbox = mergeNeeds([host(), paired({ questions: 'unsupported', needs: 'unsupported', companions: [{ needs_you: 2, questions_open: 0 }] })])
    expect(inbox.on_host).toEqual([{ runtime_id: 'studio', host_label: 'Studio', count: 2, stale: false }])
    expect(inbox.total).toBe(2)
    expect(mergeNeeds([paired({ questions: 'unsupported', needs: 'unsupported' })]).on_host).toEqual([])
  })

  test('a failed read keeps the cards and marks them', () => {
    const inbox = mergeNeeds([paired({ status: 'stale', question_cards: [question('q', { runtime_id: 'studio' })] })])
    expect(inbox.questions[0]!.stale).toBeTrue()
    expect(inbox.unreachable).toEqual([{ runtime_id: 'studio', host_label: 'Studio', status: 'stale', remote: true }])
    expect(inbox.total).toBe(1)
  })

  test('badge and label', () => {
    expect([countBadge(3), countBadge(120)]).toEqual(['3', '99+'])
    expect([needsLabel(0), needsLabel(2)]).toEqual(['Needs you, nothing waiting', 'Needs you, 2 waiting'])
  })
})

describe('the cue', () => {
  const on = { enabled: true, onScreen: () => false }
  const read = (...rows: QuestionCard[]) => [host({ question_cards: rows })]

  test('primes on the first list, then announces each card once, across reconnects', () => {
    const primed = freshCue(EMPTY_CUE, read(question('a')), on)
    expect(primed.cue).toBeNull()
    const next = freshCue(primed.state, read(question('a'), question('b')), on)
    expect(next.cue!.text).toBe('Moss asks: Title b')
    // Offline reads neither prime nor announce.
    const lost = freshCue(next.state, [host({ status: 'offline', question_cards: [question('z')] })], on)
    expect(lost).toEqual({ state: next.state, cue: null })
    expect(freshCue(lost.state, read(), on).cue).toBeNull()
    expect(freshCue(lost.state, read(question('a'), question('b')), on).cue).toBeNull()
    expect(freshCue(lost.state, read(question('c')), on).cue!.cards.map((card) => card.id)).toEqual(['c'])
  })

  test('each machine primes on its own, and equal IDs stay apart', () => {
    const first = freshCue(EMPTY_CUE, [...read(question('a')), paired({ questions: 'loading' })], on)
    const there = paired({ question_cards: [question('a', { runtime_id: 'studio' })] })
    const second = freshCue(first.state, [...read(question('a')), there], on)
    expect(second.cue).toBeNull()
    const more = paired({ question_cards: [question('a', { runtime_id: 'studio' }), question('b', { runtime_id: 'studio' })] })
    expect(freshCue(second.state, [...read(question('a')), more], on).cue!.cards).toHaveLength(1)
  })

  test('several at once become one line', () => {
    const primed = freshCue(EMPTY_CUE, read(), on)
    expect(freshCue(primed.state, read(question('a'), question('b'), question('c')), on).cue!.text).toBe('3 new questions need you')
    expect(cueText([question('x', { companion_name: '', source: { title: 'Fix login', thread_id: 't' } })])).toBe('Fix login asks: Title x')
  })

  test('quiet, switched off or already on screen: silent, and not announced later', () => {
    const primed = freshCue(EMPTY_CUE, read(), on)
    for (const [card, options] of [
      [question('a', { quiet: true }), on], [question('a'), { ...on, enabled: false }], [question('a'), { ...on, onScreen: () => true }],
    ] as const) {
      const silent = freshCue(primed.state, read(card), options)
      expect(silent.cue).toBeNull()
      expect(freshCue(silent.state, read(question('a')), on).cue).toBeNull()
      expect(needsCount(read(card))).toBe(1)
    }
  })
})

describe('paired machines', () => {
  const ok = (result: unknown): RpcEnvelope => ({ id: 1, ok: true, result }) as RpcEnvelope
  const error = (value: { code?: string; message?: string }): RpcEnvelope => ({ id: 1, ok: false, error: value }) as RpcEnvelope
  const connection = (extra: Partial<ChatConnection> = {}): ChatConnection => ({ profile_id: 'p', label: 'Studio', phase: 'ready', ready: true, runtime_id: 'studio', failure: null, ...extra })
  const answers = (over: Record<string, RpcEnvelope> = {}) => async (method: string) => over[method] ?? ok({
    'companion.list': { companions: [{ id: 'moss', name: 'Moss', needs_you: 1, questions_open: 2 }] },
    'chat.question.list': { items: [raw('q')] }, 'companion.needs_you.list': { cards: [] },
  }[method])
  const settle = () => new Promise((resolve) => setTimeout(resolve, 0))

  test('an old gateway or a limited session means "not supported", other errors mean "failed"', async () => {
    for (const refusal of [{ code: 'unknown_method' }, { code: 'forbidden' }, { message: 'UnsupportedRemoteMethod' }]) {
      const read = await readHost(answers({ 'chat.question.list': error(refusal) }))
      expect(read).toMatchObject({ questions: 'unsupported', companions: [{ needs_you: 1, questions_open: 2 }] })
    }
    expect(await readHost(answers({ 'chat.question.list': error({ code: 'internal' }) }))).toBeNull()
    expect(await readHost(answers({ 'companion.needs_you.list': error({ code: 'internal' }) }))).toBeNull()
    expect(await readHost(async () => { throw new Error('offline') })).toBeNull()
    expect((await optionalRead(async () => error({ code: 'internal' }))('m', {})).error?.code).toBe('internal')
  })

  test('cards carry their machine, answers go back to it, and removal drops them', async () => {
    const seen: string[] = []
    let over: Record<string, RpcEnvelope> = {}
    const remote = createRemoteHosts(async (_connection, runtime_id, method) => { seen.push(`${runtime_id}:${method}`); return answers(over)(method) }, () => {})
    remote.sync([connection()], '')
    expect(remote.hosts()).toEqual([])
    remote.sync([connection(), connection({ profile_id: 'p2' }), connection({ profile_id: 'me', runtime_id: 'local' })], 'local')
    expect(remote.hosts().map((row) => [row.runtime_id, row.questions])).toEqual([['studio', 'loading']])
    await remote.refresh(); await settle()
    expect(remote.hosts()[0]).toMatchObject({ status: 'ok', question_cards: [{ id: 'q', runtime_id: 'studio', host_label: 'Studio' }] })
    await remote.call('studio')('chat.question.answer', {})
    expect(seen.at(-1)).toBe('studio:chat.question.answer')
    await expect(remote.call('gone')('chat.question.answer', {})).rejects.toThrow('no longer connected')

    // A failed read keeps the card; a lost connection (gateway sends runtime_id: null) too, until it is removed.
    over = { 'chat.question.list': error({ code: 'internal' }) }
    await remote.refresh(); await settle()
    expect(remote.hosts()[0]).toMatchObject({ status: 'stale', question_cards: [{ id: 'q' }] })
    remote.sync([connection({ ready: false, runtime_id: null })], 'local')
    expect(remote.hosts()[0]).toMatchObject({ status: 'offline', question_cards: [{ id: 'q' }] })
    remote.sync([], 'local')
    expect(remote.hosts()).toEqual([])
  })

  test('a list read before an answer landed does not bring the card back', async () => {
    let release: (value: RpcEnvelope) => void = () => {}
    let slow = false
    let items: unknown[] = [raw('q')]
    const remote = createRemoteHosts(async (_connection, _id, method) => {
      if (method === 'chat.question.list' && slow) { slow = false; return new Promise((resolve) => { release = resolve }) }
      return method === 'chat.question.list' ? ok({ items }) : answers()(method)
    }, () => {})
    remote.sync([connection()], 'local')
    await remote.refresh(); await settle()
    slow = true
    const stale = remote.read('studio')
    await settle()
    items = []
    remote.retire('studio', 'question', 'q')
    release(ok({ items: [raw('q')] }))
    await stale; await settle()
    expect(remote.hosts()[0]!.question_cards).toEqual([])
  })
})

describe('remembered decisions', () => {
  const row = parseDelegations({ items: [
    { id: 'd1', companion_id: 'moss', runtime_id: 'rt', workspace_id: 'ws', workspace_label: 'Shovel', decision_type: 'gameplay-defaults', label: '', enabled: true, revision: 4 },
    { id: '', decision_type: 'x' },
  ] })[0]!

  test('an edit sends the whole row with its revision', async () => {
    expect(typeLabel(row)).toBe('gameplay defaults')
    expect(upsertParams(row, { enabled: false })).toEqual({ id: 'd1', companion_id: 'moss', runtime_id: 'rt', workspace_id: 'ws', decision_type: 'gameplay-defaults', label: '', enabled: false, revision: 4 })
    await expect(saveDelegation(async () => ({ id: 1, error: { code: 'conflict', message: 'raw' } }) as RpcEnvelope, row, { label: 'x' })).rejects.toThrow('changed elsewhere')
    expect([labelError(' '), labelError('ok'), labelError('ö'.repeat(41))]).toEqual(['Give it a name.', null, 'Use a shorter name.'])
  })

  test('the log pages by its last entry', async () => {
    const calls: unknown[] = []
    const call = async (_method: string, params: unknown) => { calls.push(params); return { id: 1, ok: true, result: { items: [{ id: 'e', event: 'decided_by_preference', created_at_ms: 7 }], has_more: true } } as RpcEnvelope }
    const first = await fetchAudit(call, 'moss')
    expect(first).toMatchObject({ status: 'ok', value: { has_more: true } })
    await fetchAudit(call, 'moss', (first as { value: { items: AuditEntry[] } }).value.items[0])
    expect(calls).toEqual([{ companion_id: 'moss', limit: 30 }, { companion_id: 'moss', limit: 30, before_ms: 7, before_id: 'e' }])
    expect(auditLabel('decided_by_preference', 'Moss')).toBe('Moss decided, as you prefer')
    expect((await fetchAudit(async () => ({ id: 1, error: { code: 'unknown_method', message: '' } }) as RpcEnvelope, 'moss')).status).toBe('unsupported')
  })
})
