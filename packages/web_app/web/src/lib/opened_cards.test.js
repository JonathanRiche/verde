import { describe, expect, test } from 'bun:test'

import { cardKey, cardOpen, cardRowId, groupCardKey, setCardOpen } from './opened_cards'

let chats = 0
const chat = () => ({ workspace_id: 'ws', thread_id: `t${++chats}` })
const saved = (turn, n, call, status = 'completed') => ({
  message_id: `turn:${turn}:msg:${n}`, role: 'system', author: status === 'failed' ? 'Command failed' : 'Ran command', body: 'x', tool_call_id: call, tool_call_status: status,
})
const live = (turn, call) => ({ ...saved(turn, 0, call), message_id: `${turn}-tool-${call}` })
const row = (where, message) => cardKey(where, 'cmd', cardRowId(message))

describe('opened cards', () => {
  test('a chat opens with every card collapsed, failures too', () => {
    const a = chat()
    const rows = [saved('t', 1, 'c1'), saved('t', 2, 'c2', 'failed')]
    expect(cardOpen(groupCardKey(a, 'tool', rows))).toBe(false)
    for (const message of rows) expect(cardOpen(row(a, message))).toBe(false)
  })

  test('one opened card survives a return, and touches no other card or chat', () => {
    const [a, b] = [chat(), chat()]
    // Imported chats number their rows the same way, so ids repeat between chats.
    const rows = [{ ...saved('t', 1, 'c1'), message_id: 'snap-msg-1' }, { ...saved('t', 2, 'c2'), message_id: 'snap-msg-2' }]
    setCardOpen(row(a, rows[0]), true)
    expect(cardOpen(row(a, rows[0]))).toBe(true)
    expect(cardOpen(row(a, rows[1]))).toBe(false)
    expect(cardOpen(groupCardKey(a, 'tool', rows))).toBe(false)
    expect(cardOpen(row(b, rows[0]))).toBe(false)
    setCardOpen(row(a, rows[0]), false)
    expect(cardOpen(row(a, rows[0]))).toBe(false)
  })

  test('a call opened while it runs is still open once its turn is saved', () => {
    const a = chat()
    setCardOpen(row(a, live('cli-turn-1', 'call_a')), true)
    expect(cardOpen(row(a, saved('cli-turn-1', 4, 'call_a')))).toBe(true)
    // The same call id in a later turn is another card.
    expect(cardOpen(row(a, saved('cli-turn-2', 9, 'call_a')))).toBe(false)
  })

  test('an opened group stays open when earlier history or new calls extend it', () => {
    const a = chat()
    const [older, first, second, newer] = [1, 2, 3, 4].map((n) => saved('t', n, `c${n}`))
    setCardOpen(groupCardKey(a, 'tool', [first, second]), true)
    expect(cardOpen(groupCardKey(a, 'tool', [older, first, second, newer]))).toBe(true)
    expect(cardOpen(groupCardKey(a, 'subagent', [first, second]))).toBe(false)
    setCardOpen(groupCardKey(a, 'tool', [older, first, second, newer]), false)
    expect(cardOpen(groupCardKey(a, 'tool', [older, first, second, newer]))).toBe(false)
  })
})
