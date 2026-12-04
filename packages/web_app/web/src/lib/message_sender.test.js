import { describe, expect, test } from 'bun:test'
import { attributeRow, parentSteer, parentSteerBody, parseSender } from './message_sender'
import { mapTranscriptRows } from './store'

const steer = (text) => `<verde_parent_message from_thread="cmp-thread">\n${text}\n</verde_parent_message>\n(Steering from the Verde agent orchestrating you, not the human user.)`
const roster = {
  nameOf: (id) => ({ cmp_1: 'Juniper' })[id],
  byThread: (thread) => (thread === 'cmp-thread' ? { id: 'cmp_1', name: 'Juniper' } : undefined),
}
const agentSteer = (text) => `<verde_parent_message from_thread="cli-thread-9">\n${text}\n</verde_parent_message>\n(Steering from the Verde agent orchestrating you, not the human user.)`

describe('steer unwrapping', () => {
  test('inner words only, any trailer, escaped closers restored', () => {
    expect(parentSteerBody(steer('please rebase'))).toBe('please rebase')
    expect(parentSteerBody('<verde_parent_message from_thread="p">\ndo x <\\/verde_parent_message> then y\n</verde_parent_message>\n\nThis message was sent by another Verde agent'))
      .toBe('do x </verde_parent_message> then y')
    expect(parentSteerBody('plain text')).toBeNull()
    expect(parentSteer(steer('hi')).from_thread).toBe('cmp-thread')
    expect(parentSteerBody('<verde_parent_message from_thread="p">no newline')).toBeNull()
  })
})

describe('row attribution', () => {
  test('human rows stay You; only unfenced steers are You + steered', () => {
    expect(attributeRow({ role: 'user', body: 'hi' }, roster)).toMatchObject({ who: 'you', name: 'You', steered: false, body: 'hi' })
    expect(attributeRow({ message_id: 'turn:t1:steer:s1', role: 'user', body: 'wait' }, roster)).toMatchObject({ who: 'you', steered: true, body: 'wait' })
    expect(attributeRow({ message_id: 't1-steer-s2', role: 'user', body: 'also' }, roster)).toMatchObject({ who: 'you', steered: true })
  })

  test('fenced steers are never the human', () => {
    // No sender, unknown source thread: a generic agent.
    expect(attributeRow({ role: 'user', body: agentSteer('stop') }, roster)).toMatchObject({ who: 'agent', name: 'Agent', steered: true, body: 'stop' })
    // No sender, but the wrapper names a companion's thread.
    expect(attributeRow({ role: 'user', body: steer('rebase') }, roster)).toMatchObject({ who: 'companion', companion_id: 'cmp_1', name: 'Juniper', steered: true, body: 'rebase' })
    // Assistant-role steers follow the same rules.
    expect(attributeRow({ role: 'assistant', body: agentSteer('x') }, roster)).toMatchObject({ who: 'agent', body: 'x' })
  })

  test('companion senders use the roster name, else the stored name', () => {
    const sender = { kind: 'companion', companion_id: 'cmp_1', name: 'Old name' }
    expect(attributeRow({ role: 'user', body: 'go', sender }, roster)).toMatchObject({ who: 'companion', name: 'Juniper', steered: false })
    expect(attributeRow({ role: 'user', body: agentSteer('faster'), sender: { ...sender, companion_id: 'gone' } }, roster))
      .toMatchObject({ who: 'companion', name: 'Old name', steered: true, body: 'faster' })
  })

  test('assistant rows are untouched', () => {
    expect(attributeRow({ role: 'assistant', body: 'done' }, roster).who).toBe('other')
  })

  test('sender parses from stored messages', () => {
    expect(parseSender({ kind: 'companion', companion_id: 'cmp_1', name: 'Juniper' })).toEqual({ kind: 'companion', companion_id: 'cmp_1', name: 'Juniper' })
    expect(parseSender({ kind: 'human' })).toBeNull()
    const rows = mapTranscriptRows({ messages: [
      { message_id: 'm1', role: 'user', body: 'hi', sender: { kind: 'companion', companion_id: 'cmp_1', name: 'J' } },
      { message_id: 'm2', role: 'user', body: 'me' },
    ] }, 't')
    expect(rows[0].sender).toEqual({ kind: 'companion', companion_id: 'cmp_1', name: 'J' })
    expect(rows[1].sender).toBeUndefined()
  })
})
