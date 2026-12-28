import { describe, expect, test } from 'bun:test'

import { exchangeAgentName, exchangeLabel, exchangeTime, groupExchanges, isExchangeGroup } from './crew_exchange.ts'
import { attributeRow, tailUserRow } from './message_sender.ts'
import { notificationStatus } from './notify.ts'
import { mapTranscriptRows } from './store.ts'
import { mergeTranscriptPage } from './transcript_history.ts'

const mark = { id: 't1', name: 'Connections crew', thread_id: 'crew-1' }
const stored = (marked = true) => mapTranscriptRows({ messages: [
  { message_id: 'h1', role: 'user', author: 'You', body: 'Hi' },
  { message_id: 'turn:t1:user', role: 'user', author: 'Agent · Connections crew', body: 'Which port?', created_at_ms: 10, crew_exchange: marked ? mark : undefined },
  { message_id: 'turn:t1:msg:1', role: 'assistant', author: 'Claude', body: 'Jonathan: the login is broken.' },
  { message_id: 'turn:t1:msg:2', role: 'system', author: 'Read', body: 'x', tool_call_kind: 'read', crew_exchange: marked ? mark : undefined },
  { message_id: 'turn:t1:msg:3', role: 'assistant', author: 'Claude', body: 'Use 6783.', created_at_ms: 30, crew_exchange: marked ? mark : undefined },
] }, 'thread')

const live = { turn_id: 't2', user_message_id: 'turn:t2:user', exchange: { id: 't2', name: '', thread_id: '' } }
const liveRows = [
  { message_id: 'h1', role: 'user', author: 'You', body: 'Hi' },
  tailUserRow({ user_message_id: 'turn:t2:user', user_prompt: 'Which port?', user_author: 'Agent' }, 't2'),
  { message_id: 't2-part-0', role: 'assistant', author: 'Claude', body: 'Looking.' },
  { message_id: 't2-tool-c1', role: 'system', author: 'Read', body: 'x', tool_call_kind: 'read' },
  { message_id: 't2-part-2', role: 'system', author: 'Decision', body: 'Pick one' },
  { message_id: 't2-steer-s1', role: 'user', author: 'Agent', body: 'Background task completed' },
  { message_id: 't2-stream', role: 'assistant', author: 'Working', body: 'Use' },
]

describe('crew exchanges', () => {
  test('a marked exchange is one row; the unmarked reply stays', () => {
    const rows = stored()
    const out = groupExchanges(rows, null)
    expect(out.map((row) => (isExchangeGroup(row) ? row.items.length : row.message_id))).toEqual(['h1', 3, 'turn:t1:msg:1'])
    expect(out[2]).toBe(rows[2])
    expect(exchangeLabel(out[1], 'Juniper')).toBe('Juniper → Connections crew')
    expect(exchangeTime(out[1])).toBe(30)
  })

  test('without a reply the other chat is the sender', () => {
    const [group] = groupExchanges(stored().slice(1, 2), null)
    expect(exchangeLabel(group, 'Juniper')).toBe('Connections crew → Juniper')
    expect(exchangeTime(group)).toBe(10)
    const unnamed = { ...group, exchange: { ...mark, name: '' } }
    expect(exchangeLabel(unnamed, 'Juniper')).toBe('another chat → Juniper')
    expect([exchangeAgentName(group), exchangeAgentName(unnamed)]).toEqual(['Agent · Connections crew', 'Agent'])
  })

  test('a running exchange folds and unfolds completely when the live field disappears', () => {
    const folded = groupExchanges(liveRows, live)
    expect(folded.map((row) => (isExchangeGroup(row) ? row.items.map((item) => item.message_id) : row.message_id)))
      .toEqual(['h1', ['turn:t2:user', 't2-part-0', 't2-tool-c1', 't2-stream'], 't2-part-2', 't2-steer-s1'])
    expect(folded[1].live).toBe(true)
    expect(groupExchanges(liveRows, null)).toEqual(liveRows)
  })

  test('tools the human acts on stay visible while the turn runs', () => {
    const tool = (n, author, body) => ({ message_id: `t2-tool-${n}`, role: 'system', author, body, tool_call_kind: 'other' })
    const rows = [
      tool('a', 'MCP tool', 'Tool:\nverde.ask_user\n\nInput:\n{}'),
      tool('b', 'other', 'Input:\nverde.report_chat_blocked\nreason: x'),
      tool('c', 'MCP Tool record_decision', 'Input:\n{}'),
      tool('d', 'mcp__verde__propose_routine', 'Input:\n{}'),
      tool('e', 'MCP tool', 'Input:\nverde.commit\nmessage: ask_user'),
      tool('f', 'Ran command', 'rg -n ask_user src'),
    ]
    const out = groupExchanges([...liveRows.slice(0, 2), ...rows], live)
    expect(out.map((row) => (isExchangeGroup(row) ? row.items.map((item) => item.message_id) : row.message_id)))
      .toEqual(['h1', ['turn:t2:user', 't2-tool-e', 't2-tool-f'], 't2-tool-a', 't2-tool-b', 't2-tool-c', 't2-tool-d'])
  })

  test('stored rows replace the live ones without showing both', () => {
    const rows = liveRows.map((row) => ({ ...row, message_id: row.message_id.replaceAll('t2', 't1') }))
    const [, group] = groupExchanges([...stored(), ...rows.slice(2)], { ...live, turn_id: 't1', exchange: mark })
    expect(group.live).toBe(false)
    expect(group.items.map((row) => row.message_id)).toEqual(['turn:t1:user', 'turn:t1:msg:2', 'turn:t1:msg:3'])
  })

  test('a changed mark replaces the cached row', () => {
    const merged = mergeTranscriptPage(stored(false), stored())
    expect(merged[1].crew_exchange).toEqual(mark)
    expect(mergeTranscriptPage(merged, stored())[1]).toBe(merged[1])
  })

  test('an agent prompt is never attributed to the human', () => {
    const roster = { nameOf: () => undefined, byThread: () => undefined }
    expect(attributeRow(liveRows[1], roster)).toMatchObject({ who: 'agent', name: 'Agent' })
    expect(attributeRow(stored(false)[1], roster)).toMatchObject({ who: 'agent', name: 'Agent · Connections crew' })
  })

  test('a turn that only answered another chat is not a ready reply', () => {
    const pane = { kind: 'chat' }
    expect(notificationStatus(pane, { status: 'completed', quiet: true })).toBe('idle')
    expect(notificationStatus(pane, { status: 'completed' })).toBe('done')
    expect(notificationStatus(pane, { status: 'failed', quiet: true })).toBe('error')
    expect(notificationStatus(pane, { status: 'completed', quiet: true }, true)).toBe('waiting')
  })
})
