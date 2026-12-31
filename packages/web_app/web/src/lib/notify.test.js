import { describe, expect, test } from 'bun:test'
import { advanceAttention } from './notify.ts'
import { isHumanInitiatedThread } from './types.ts'

const empty = () => ({ previous: new Map(), attention: new Set() })
const row = (status, key = 'ws:1', extra = {}) => ({ key, status, ...extra })
const working = (extra = {}) => advanceAttention(empty(), [row('working', 'ws:1', extra)], null)

describe('notification attention transitions', () => {
  for (const status of ['done', 'waiting', 'error']) {
    test(`working -> ${status} alerts once and remains unacknowledged`, () => {
      const next = advanceAttention(working(), [row(status)], null)
      expect(next.notifications).toEqual(['ws:1'])
      expect(next.attention.size).toBe(1)
      const repeat = advanceAttention(next, [row(status)], null)
      expect(repeat.notifications).toEqual([])
      expect(repeat.attention.size).toBe(1)
    })
  }
  test('focus acknowledges without notifying again on blur', () => {
    const done = advanceAttention(working(), [row('done')], null)
    const acknowledged = advanceAttention(done, [row('done')], 'ws:1')
    expect(acknowledged.attention.size).toBe(0)
    expect(advanceAttention(acknowledged, [row('done')], null).notifications).toEqual([])
  })
  test('resume, abort and removal clear attention', () => {
    const done = advanceAttention(working(), [row('waiting')], null)
    for (const rows of [[], [row('working')], [row('idle')]]) {
      expect(advanceAttention(done, rows, null).attention.size).toBe(0)
    }
    const resumed = advanceAttention(done, [row('working')], null)
    expect(advanceAttention(resumed, [row('done')], null).notifications).toEqual(['ws:1'])
  })
  test('non-human-initiated chats never raise done/review badges while preserving approvals', () => {
    const mixed = advanceAttention(
      empty(),
      [
        row('working', 'ws:human', { humanInitiated: true }),
        row('working', 'ws:agent', { humanInitiated: false }),
        row('working', 'ws:agent-approval', { humanInitiated: false }),
      ],
      null,
    )
    const next = advanceAttention(
      mixed,
      [
        row('done', 'ws:human', { humanInitiated: true }),
        row('done', 'ws:agent', { humanInitiated: false }),
        row('waiting', 'ws:agent-approval', { humanInitiated: false }),
      ],
      null,
    )
    expect(next.notifications).toEqual(['ws:human', 'ws:agent-approval'])
    expect([...next.attention].sort()).toEqual(['ws:agent-approval', 'ws:human'])
    // Stale attention for a chat later discovered automated clears on refresh.
    const cleared = advanceAttention(
      { previous: new Map([['ws:agent', 'done']]), attention: new Set(['ws:agent']) },
      [row('done', 'ws:agent', { humanInitiated: false })],
      null,
    )
    expect(cleared.attention.size).toBe(0)
  })
  test('isHumanInitiatedThread respects explicit daemon flag and legacy prefix fallback', () => {
    expect(isHumanInitiatedThread('ws', 'chat-1', undefined)).toBe(true)
    expect(isHumanInitiatedThread('ws', 'web-thread-1', undefined)).toBe(true)
    expect(isHumanInitiatedThread('ws', 'cli-thread-1', undefined)).toBe(false)
    expect(isHumanInitiatedThread('ws', 'remote-thread-1', undefined)).toBe(false)
    expect(isHumanInitiatedThread('ws', 'schedule-thread-1', undefined)).toBe(false)
    expect(isHumanInitiatedThread('verde-companions', 'companion-thread-1', undefined)).toBe(false)
    expect(isHumanInitiatedThread('ws', 'chat-1', false)).toBe(false)
    expect(isHumanInitiatedThread('ws', 'cli-thread-1', true)).toBe(true)
  })
})
