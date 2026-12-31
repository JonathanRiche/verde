import { describe, expect, test } from 'bun:test'
import { parseNeedsCards } from './companion_r2'
import {
  actionLabel, actionParams, answerSummary, answeredLabel, belongsTo, cardKey, cardAnswers, choose, companionQuestions, draftAnswer, expectedStatus,
  initialDraft, keepCards, listQuestions, maybeAnswered, offers, parseQuestionCard, parseQuestionList, questionPlace, rememberScope, scopeChanged, sendQuestion, showPrompt,
  supportsDelegation, supportsQuestions,
} from './questions'

const ok = (result) => ({ id: 1, ok: true, result })

// The desktop fixture from state/questions.zig.
const form = {
  id: 'card', thread_id: 'thread', workspace_id: 'ws', turn_id: 'turn', title: 'Setup', status: 'open', questions: [
    { id: 'go', question: 'Continue?', kind: 'yes_no', options: [{ id: 'yes', label: 'Yes', recommended: true }, { id: 'no', label: 'No' }], default: ['no'] },
    { id: 'color', question: 'Colors?', kind: 'multi', allow_other: true, options: [{ id: 'r', label: 'Red' }, { id: 'b', label: 'Blue' }] },
    { id: 'name', question: 'Name?', kind: 'text', options: [] },
  ],
}
const decision = {
  id: 'dec', thread_id: 'home', workspace_id: 'verde-companions', turn_id: 't', title: 'Review the plan', ask: 'Which day?',
  why: 'We need to schedule delivery.', companion_id: 'cmp', companion_name: 'Mia', companion_thread_id: 'home', context_message_id: 'm',
  actions: ['delegate', 'snooze', 'dismiss'], questions: [{ id: 'answer', kind: 'text', question: 'Which day?' }], status: 'open',
}

describe('question cards', () => {
  test('parse the list shape and skip malformed cards', () => {
    const cards = parseQuestionList({ items: [form, decision, { id: 'bad', status: 'open', questions: [] }, { id: 'x', status: 'weird', questions: form.questions }] })
    expect(cards.map((card) => card.id)).toEqual(['card', 'dec'])
    expect(cards[0].questions[0]).toMatchObject({ kind: 'yes_no', default: ['no'] })
    expect(cards[0].questions[0].options[0].recommended).toBe(true)
    expect(cards[1]).toMatchObject({ companion_name: 'Mia', context_message_id: 'm', actions: ['delegate', 'snooze', 'dismiss'] })
    // A yes/no without normalized options still renders Yes/No.
    expect(parseQuestionCard({ ...form, questions: [{ id: 'q', kind: 'yes_no', question: 'Go?' }] }).questions[0].options.map((o) => o.id)).toEqual(['yes', 'no'])
  })

  test('capability, ownership and actions', () => {
    expect(supportsQuestions({ runtime_capabilities: ['rpc.target.v1', 'chat.questions.v1'] })).toBe(true)
    expect(supportsQuestions({ runtime_capabilities: ['rpc.target.v1'] })).toBe(false)
    expect(supportsQuestions(null)).toBe(false)
    const card = parseQuestionCard(decision)
    expect(belongsTo(card, 'verde-companions', 'home')).toBe(true)
    expect(belongsTo(card, 'ws', 'home')).toBe(false)
    expect(companionQuestions([card, parseQuestionCard(form)], { id: 'cmp', thread_id: 'home' }).map((c) => c.id)).toEqual(['dec'])
    expect(companionQuestions([card], { id: 'cmp', thread_id: 'other' })).toEqual([])
    expect(offers(card, 'delegate')).toBe(true)
    expect(offers({ ...card, status: 'resolved' }, 'delegate')).toBe(false)
    expect(offers(parseQuestionCard(form), 'snooze')).toBe(false)
    expect(actionLabel('delegate', 'Mia')).toBe('Let Mia decide')
    expect(actionLabel('delegate', '')).toBe('Let your companion decide')
    expect(expectedStatus()).toBe('resolved')
    expect(expectedStatus('snooze')).toBe('snoozed')
    expect(actionParams('dec', 'dismiss')).toEqual({ id: 'dec', answers: [], action: 'dismiss' })
    // The ask replaces a lone prompt that repeats it.
    expect(showPrompt(card, card.questions[0])).toBe(false)
    expect(showPrompt(parseQuestionCard(form), parseQuestionCard(form).questions[0])).toBe(true)
  })
})

describe('question drafts', () => {
  const card = parseQuestionCard(form)
  const [go, color, name] = card.questions

  test('encode complete grouped answers by stable ids', () => {
    expect(initialDraft(go)).toEqual({ selected: ['no'], other: false, input: '' })
    const drafts = { go: choose(initialDraft(go), go, 'yes') }
    drafts.color = choose(choose(choose(initialDraft(color), color, 'b'), color, 'r'), color, null)
    expect(drafts.color).toMatchObject({ selected: ['r', 'b'], other: true })
    expect(cardAnswers(card, drafts)).toBeNull()
    drafts.color = { ...drafts.color, input: ' Green ' }
    drafts.name = { ...initialDraft(name), input: 'Brook' }
    expect(cardAnswers(card, drafts)).toEqual([
      { id: 'go', selected: ['yes'] },
      { id: 'color', selected: ['r', 'b'], other: 'Green' },
      { id: 'name', selected: [], text: 'Brook' },
    ])
  })

  test('radio groups replace the choice; Other is exclusive there and needs text', () => {
    const single = { id: 's', question: 'Pick', kind: 'single', allow_other: true, default: [], options: [{ id: 'a', label: 'A' }, { id: 'b', label: 'B' }] }
    let draft = choose(choose(initialDraft(single), single, 'a'), single, 'b')
    expect(draft.selected).toEqual(['b'])
    draft = choose(draft, single, null)
    expect(draft).toMatchObject({ selected: [], other: true })
    expect(draftAnswer(draft, single)).toBeNull()
    expect(draftAnswer({ ...draft, input: 'C' }, single)).toEqual({ id: 's', selected: [], other: 'C' })
    expect(choose(initialDraft(single), single, 'missing').selected).toEqual([])
    expect(choose(initialDraft(go), go, null)).toEqual(initialDraft(go))
    expect(draftAnswer({ selected: [], other: false, input: '' }, single)).toBeNull()
  })

  test('text answers are bounded to 1600 bytes', () => {
    expect(draftAnswer({ selected: [], other: false, input: '   ' }, name)).toBeNull()
    expect(draftAnswer({ selected: [], other: false, input: 'é'.repeat(801) }, name)).toBeNull()
    expect(draftAnswer({ selected: [], other: false, input: 'é'.repeat(800) }, name)).not.toBeNull()
  })

  test('answered cards collapse to one summary line', () => {
    const resolved = parseQuestionCard({ ...form, status: 'resolved', answers: [
      { id: 'go', selected: ['yes'] }, { id: 'color', selected: ['r'], other: 'Green' }, { id: 'name', selected: [], text: 'Brook\nSmith' },
    ] })
    expect(answerSummary(resolved)).toBe('Yes · Red, Green · Brook Smith')
  })
})

describe('question RPCs', () => {
  test('list reads all open cards, or one chat with its history', async () => {
    const calls = []
    const call = async (method, params) => { calls.push([method, params]); return ok({ items: [form] }) }
    expect((await listQuestions(call)).cards.map((c) => c.id)).toEqual(['card'])
    await listQuestions(call, 'thread')
    expect(calls).toEqual([['chat.question.list', {}], ['chat.question.list', { thread_id: 'thread' }]])
    expect((await listQuestions(async () => ({ id: 1, error: { code: 'unknown_method', message: 'x' } }))).status).toBe('unsupported')
  })

  test('answers and actions must come back with the expected status', async () => {
    const card = parseQuestionCard(decision)
    const calls = []
    const reply = (status) => async (method, params) => { calls.push([method, params]); return ok({ ...decision, status }) }
    expect((await sendQuestion(reply('resolved'), card, { answers: [{ id: 'answer', selected: [], text: 'Friday' }] })).status).toBe('resolved')
    expect((await sendQuestion(reply('snoozed'), card, { action: 'snooze' })).status).toBe('snoozed')
    expect(calls).toEqual([
      ['chat.question.answer', { id: 'dec', answers: [{ id: 'answer', selected: [], text: 'Friday' }] }],
      ['chat.question.answer', { id: 'dec', answers: [], action: 'snooze' }],
    ])
    await expect(sendQuestion(reply('open'), card, { action: 'dismiss' })).rejects.toThrow()
    await expect(sendQuestion(async () => ({ id: 1, error: { code: 'invalid_state', message: 'Gone' } }), card, { action: 'dismiss' })).rejects.toThrow('Gone')
    await expect(sendQuestion(reply('snoozed'), parseQuestionCard(form), { action: 'snooze' })).rejects.toThrow()
  })
})

describe('card metadata and "Remember"', () => {
  const offer = {
    companion_id: 'cmp', runtime_id: 'rt', workspace_id: 'ws', workspace_label: 'Shovel Builder', decision_type: 'gameplay-defaults',
    label: 'gameplay defaults', preview: 'Mia · Shovel Builder · gameplay defaults',
  }
  const full = {
    ...decision, created_at_ms: 5, updated_at_ms: 6, origin: 'crew', decision_type: 'gameplay-defaults', escalation_reason: 'material_tradeoff',
    quiet: true, decided_by: 'companion', remember: offer,
    source: { workspace_id: 'ws', workspace_label: 'Shovel Builder', thread_id: 'crew', title: 'Level design' },
  }

  test('new fields parse, and an older daemon leaves them empty', () => {
    const card = parseQuestionCard(full)
    expect(card).toMatchObject({ created_at_ms: 5, updated_at_ms: 6, origin: 'crew', quiet: true, decided_by: 'companion', remember: offer, escalation_reason: 'material_tradeoff' })
    expect(questionPlace(card)).toBe('Shovel Builder · Level design')
    expect(answeredLabel(card)).toBe('Mia decided')
    const old = parseQuestionCard(decision)
    expect(old).toMatchObject({ created_at_ms: 0, quiet: false, remember: null, source: null, decided_by: '' })
    expect(questionPlace(old, { workspace: 'Verde', chat: 'Plan' })).toBe('Verde · Plan')
    expect(answeredLabel(old)).toBe('Answered')
    // An offer the user could not read is no offer; empty runtime_id means this machine.
    expect(parseQuestionCard({ ...decision, remember: { ...offer, preview: '' } }).remember).toBeNull()
    expect(parseQuestionCard({ ...decision, remember: { ...offer, runtime_id: '' } }).remember).toMatchObject({ runtime_id: '', workspace_id: 'ws', decision_type: 'gameplay-defaults' })
  })

  test('remember goes out only when ticked, and only when delegating', async () => {
    const calls = []
    const call = async (method, params) => { calls.push(params); return ok({ ...full, status: 'delegated' }) }
    const card = parseQuestionCard(full)
    await sendQuestion(call, card, { action: 'delegate' })
    await sendQuestion(call, card, { action: 'delegate', remember: rememberScope(card.remember) })
    expect(calls).toEqual([
      { id: 'dec', answers: [], action: 'delegate' },
      { id: 'dec', answers: [], action: 'delegate', remember: { runtime_id: 'rt', workspace_id: 'ws', decision_type: 'gameplay-defaults' } },
    ])
    expect(actionParams('dec', 'dismiss', rememberScope(card.remember))).toEqual({ id: 'dec', answers: [], action: 'dismiss' })
  })

  test('a moved scope and an answered card are told apart from other failures', async () => {
    const fail = async (code) => sendQuestion(async () => ({ id: 1, error: { code, message: 'raw' } }), parseQuestionCard(full), { action: 'delegate' }).catch((error) => error)
    const moved = await fail('scope_changed')
    expect(scopeChanged(moved)).toBe(true)
    expect(moved.message).toContain('Nothing was sent')
    expect(maybeAnswered(moved)).toBe(false)
    expect(maybeAnswered(await fail('invalid_state'))).toBe(true)
    expect(maybeAnswered(await fail('internal'))).toBe(false)
  })

  test('support, identity and unchanged cards', async () => {
    expect(supportsDelegation({ runtime_capabilities: ['companion.delegation.v1'] })).toBe(true)
    expect(supportsDelegation({ runtime_capabilities: ['chat.questions.v1'] })).toBe(false)
    expect((await listQuestions(async () => ({ id: 1, error: { code: 'forbidden', message: 'x' } }))).status).toBe('unsupported')
    const card = parseQuestionCard(full)
    expect(cardKey({ ...card, runtime_id: 'other' })).not.toBe(cardKey(card))
    const next = keepCards([card], [parseQuestionCard(full), parseQuestionCard({ ...full, id: 'new' })])
    expect(next[0]).toBe(card)
    expect(keepCards([card], [parseQuestionCard({ ...full, title: 'Changed' })])[0]).not.toBe(card)
    // A paired machine's card never lands in the local companion with the same ID.
    expect(companionQuestions([{ ...card, runtime_id: 'other' }], { id: 'cmp', thread_id: 'home' })).toEqual([])
  })
})

describe('legacy Needs-you cards', () => {
  test('blocked and budget cards are dropped', () => {
    const cards = parseNeedsCards({ cards: [
      { kind: 'budget', id: 'b0', companion_id: 'juniper', title: 'Spent' },
      { kind: 'blocked', id: 'b1', companion_id: 'juniper', title: 'Stuck' },
      { kind: 'decision', id: 'd1', companion_id: 'juniper', title: 'Ship?' },
      { kind: 'workspace_request', id: 'w1', companion_id: 'juniper', request_id: 'r1' },
    ] })
    expect(cards.map((card) => card.kind)).toEqual(['decision', 'workspace_request'])
  })
})
