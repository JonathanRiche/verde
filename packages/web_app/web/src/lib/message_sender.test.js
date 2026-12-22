import { describe, expect, test } from 'bun:test'
import { attributeRow, parentSteer, parentSteerBody, parseSender, routineLabel, routinePrompt, tailUserRow } from './message_sender'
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

const ENVELOPE = '<verde_schedule id="sch-1" name="Morning check">This turn was started by a Verde scheduled task. Do the task and report the result briefly.</verde_schedule>'
const routineBody = `${ENVELOPE}\n\n<prompt>\nCheck CI and summarize.`

describe('routine senders', () => {
  test('parse with a name and after the schedule was deleted', () => {
    expect(parseSender({ kind: 'routine', schedule_id: 'sch-1', name: 'Morning check' })).toEqual({ kind: 'routine', schedule_id: 'sch-1', name: 'Morning check' })
    expect(parseSender({ kind: 'routine', schedule_id: 'sch-1', name: '' })).toEqual({ kind: 'routine', schedule_id: 'sch-1', name: '' })
    expect(parseSender({ kind: 'routine', schedule_id: 'sch-1' })).toEqual({ kind: 'routine', schedule_id: 'sch-1', name: '' })
    expect(routineLabel('Morning check')).toBe('Routine · Morning check')
    expect(routineLabel('')).toBe('Routine')
  })

  test('stored rows carry the routine sender; routine rows are not companions', () => {
    const rows = mapTranscriptRows({ messages: [
      { message_id: 'm1', role: 'user', body: routineBody, created_at_ms: 1700000000000, sender: { kind: 'routine', schedule_id: 'sch-1', name: 'Morning check' } },
    ] }, 't')
    expect(rows[0].sender).toEqual({ kind: 'routine', schedule_id: 'sch-1', name: 'Morning check' })
    const who = attributeRow(rows[0], roster)
    expect(who).toMatchObject({ who: 'routine', companion_id: '', name: 'Morning check', steered: false })
    expect(who.body).toBe('<prompt>\nCheck CI and summarize.')
    expect(attributeRow({ role: 'user', body: routineBody, sender: { kind: 'routine', schedule_id: 'sch-x', name: '' } }, roster))
      .toMatchObject({ who: 'routine', name: '' })
  })

  test('the envelope is stripped only for routine rows', () => {
    expect(routinePrompt(routineBody)).toBe('<prompt>\nCheck CI and summarize.')
    expect(routinePrompt('no envelope here')).toBe('no envelope here')
    expect(routinePrompt('<verde_schedule id="x">unterminated')).toBe('<verde_schedule id="x">unterminated')
    // A routine steered into a busy turn keeps steered and loses the envelope.
    expect(attributeRow({ message_id: 'turn:t1:steer:schedule:sch-1:5', role: 'user', body: routineBody, sender: { kind: 'routine', schedule_id: 'sch-1', name: 'M' } }, roster))
      .toMatchObject({ who: 'routine', steered: true, body: '<prompt>\nCheck CI and summarize.' })
  })

  test("the user's own literal markup without a sender stays verbatim", () => {
    const rows = mapTranscriptRows({ messages: [{ message_id: 'm1', role: 'user', body: routineBody }] }, 't')
    expect(rows[0].sender).toBeUndefined()
    expect(attributeRow(rows[0], roster)).toMatchObject({ who: 'you', name: 'You', body: routineBody })
  })

  test('live tail user_sender maps a routine prompt row', () => {
    const row = tailUserRow({ user_message_id: 'schedule:sch-1:9:user', user_prompt: routineBody, user_sender: { kind: 'routine', schedule_id: 'sch-1', name: 'Morning check' } }, 'schedule:sch-1:9')
    expect(row).toEqual({ message_id: 'schedule:sch-1:9:user', role: 'user', author: 'Routine · Morning check', body: routineBody, sender: { kind: 'routine', schedule_id: 'sch-1', name: 'Morning check' } })
    expect(row.created_at_ms).toBeUndefined()
    expect(attributeRow(row, roster)).toMatchObject({ who: 'routine', body: '<prompt>\nCheck CI and summarize.' })
    // Companion-sent turns map too; human turns (no sender) and missing prompts do not.
    expect(tailUserRow({ user_message_id: 'u', user_prompt: 'go', user_sender: { kind: 'companion', companion_id: 'cmp_1', name: 'J' } }, 't').sender.kind).toBe('companion')
    expect(tailUserRow({ user_message_id: 'u', user_prompt: routineBody }, 't')).toBeNull()
    expect(tailUserRow({ user_message_id: 'u', user_sender: { kind: 'routine', schedule_id: 's', name: '' } }, 't')).toBeNull()
    expect(tailUserRow({ user_prompt: 'x', user_sender: { kind: 'routine', schedule_id: 's', name: '' } }, 't9').message_id).toBe('t9-user')
  })
})

test('files a user attached are kept apart from images', () => {
  const rows = mapTranscriptRows({ messages: [{ message_id: 'm1', role: 'user', body: '', files: [
    { path: 'verde-attachment:0123456789abcdef0123456789abcdef', name: 'a.mp4', mime: 'video/mp4', byte_size: 3 }, { name: 'no path' }] }] }, 't')
  expect(rows[0].files).toEqual([{ path: 'verde-attachment:0123456789abcdef0123456789abcdef', name: 'a.mp4', mime: 'video/mp4' }])
  expect(rows[0].images).toBeUndefined()
})
