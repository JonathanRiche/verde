import { describe, expect, test } from 'bun:test'
import { isSingleEmoji, parseReactions, reactToMessage, reactorsLabel, toggleMine } from './reactions'
import { annotationTargets, liveTurnPrefix } from './transcript_anchor'
import { mapTranscriptRows } from './store'

describe('reactions', () => {
  test('parse wire reactions, including companion reactors', () => {
    const list = parseReactions([
      { emoji: '👍', count: 2, mine: true, reactors: [{ kind: 'user' }, { kind: 'companion', companion_id: 'cmp_1', name: 'Juniper' }] },
      { emoji: '👍', count: 9 },
      { emoji: '' },
      'junk',
    ])
    expect(list).toEqual([{ emoji: '👍', count: 2, mine: true, reactors: [{ kind: 'user' }, { kind: 'companion', companion_id: 'cmp_1', name: 'Juniper' }] }])
    const rows = mapTranscriptRows({ messages: [{ message_id: 'm', role: 'user', body: 'hi', reactions: [{ emoji: '🎉', count: 1, mine: false, reactors: [{ kind: 'companion', companion_id: 'c' }] }] }] }, 't')
    expect(rows[0].reactions[0]).toMatchObject({ emoji: '🎉', mine: false })
  })

  test('toggling is idempotent and drops empty chips', () => {
    const start = parseReactions([{ emoji: '👍', count: 1, mine: false, reactors: [{ kind: 'companion', companion_id: 'c' }] }])
    const added = toggleMine(start, '👍', true)
    expect(added[0]).toMatchObject({ count: 2, mine: true })
    expect(toggleMine(added, '👍', true)).toEqual(added)
    const removed = toggleMine(added, '👍', false)
    expect(removed[0]).toMatchObject({ count: 1, mine: false })
    expect(toggleMine(removed, '👍', false)).toEqual(removed)
    expect(toggleMine(toggleMine([], '🔥', true), '🔥', false)).toEqual([])
  })

  test('labels and emoji validation', () => {
    const reaction = parseReactions([{ emoji: '👀', count: 2, reactors: [{ kind: 'user' }, { kind: 'companion', companion_id: 'c', name: 'Stored' }] }])[0]
    expect(reactorsLabel(reaction, (id) => (id === 'c' ? 'Otto' : undefined))).toBe('👀 You, Otto')
    expect(isSingleEmoji('👍')).toBe(true)
    expect(isSingleEmoji('❤️')).toBe(true)
    expect(isSingleEmoji('👍👍')).toBe(false)
    expect(isSingleEmoji('a')).toBe(false)
  })

  test('react call carries the target and surfaces older daemons', async () => {
    const calls = []
    await reactToMessage(async (method, params) => { calls.push({ method, params }); return { ok: true } }, { workspace_id: 'w', thread_id: 't', message_id: 'm' }, '👍', true)
    expect(calls).toEqual([{ method: 'chat.message.react', params: { workspace_id: 'w', thread_id: 't', message_id: 'm', emoji: '👍', on: true } }])
    await expect(reactToMessage(async () => ({ error: { code: 'unknown_method' } }), { workspace_id: 'w', thread_id: 't', message_id: 'm' }, '👍', false)).rejects.toThrow('newer Verde')
  })
})

describe('inline notice anchoring (R8)', () => {
  const row = (message_id) => ({ message_id, role: 'system', author: 'x', body: '' })
  test('chips stay with their row or group; folded live tools anchor to the live status row', () => {
    expect(annotationTargets({ kind: 'row', message: row('a') }, [])).toEqual([row('a')])
    expect(annotationTargets({ kind: 'group', items: [row('a'), row('b')] }, []).map((m) => m.message_id)).toEqual(['a', 'b'])
    expect(annotationTargets({ kind: 'row', message: row('turn1-stream') }, [row('turn1-tool-1')]).map((m) => m.message_id)).toEqual(['turn1-tool-1'])
    expect(annotationTargets({ kind: 'extra' }, [row('x')])).toEqual([])
  })

  test('live turn prefix comes from the streaming row', () => {
    expect(liveTurnPrefix([row('a'), row('turn9-tool-1'), row('turn9-stream')])).toBe('turn9-')
    expect(liveTurnPrefix([row('a')])).toBeNull()
  })
})
