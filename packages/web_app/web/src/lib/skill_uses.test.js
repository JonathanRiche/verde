import { describe, expect, test } from 'bun:test'

import { SKILL_UNREACHABLE, loadSkillPreview, parseSkillUses, skillReadProblem, splitSkillHeader, updatedSkillUses } from './skill_uses'
import { mapTranscriptRows } from './store'
import { mergeTranscriptPage } from './transcript_history'

const council = { name: 'game-council', path: '/h/skills/game-council/SKILL.md', companion_id: '', open: 'file' }
const own = { name: 'deploy', path: '/p/companions/cmp_a/skills/deploy/SKILL.md', companion_id: 'cmp_a', open: 'companion' }

describe('skill uses', () => {
  test('keep every entry in order, without deduping', () => {
    expect(parseSkillUses([council, own, council])).toEqual([council, own, council])
    expect(parseSkillUses([{ name: 'x', open: 'none' }])).toEqual([{ name: 'x', path: '', companion_id: '', open: 'none' }])
  })

  test('malformed or missing data yields no chip', () => {
    for (const raw of [undefined, null, 'x', {}, 3]) expect(parseSkillUses(raw)).toEqual([])
    expect(parseSkillUses([null, 'x', [], { open: 'file' }, { name: ' ', open: 'file' }, { name: 'x' }, { name: 'x', open: 'run' }, { name: 'x', open: 'companion' }])).toEqual([])
  })

  test('stored rows carry the field only when it has entries', () => {
    const [a, b, c] = mapTranscriptRows({ messages: [
      { message_id: 'a', role: 'system', body: '', tool_call_id: 'c1', skill_uses: [council] },
      { message_id: 'b', role: 'system', body: 'cat /x/SKILL.md' },
      { message_id: 'c', role: 'system', body: '', skill_uses: 'bad' },
    ] }, 't')
    expect(a.skill_uses).toEqual([council])
    expect('skill_uses' in b).toBe(false)
    expect('skill_uses' in c).toBe(false)
  })

  test('a later event for the same call keeps the uses it does not repeat', () => {
    expect(updatedSkillUses(undefined, [council])).toEqual([council])
    expect(updatedSkillUses([], [council])).toEqual([council])
    expect(updatedSkillUses([own], [council])).toEqual([own])
    expect(updatedSkillUses(undefined, undefined)).toEqual([])
  })

  test('a cached row that gains the field is replaced; an equal one is kept', () => {
    const row = { message_id: 'a', role: 'system', author: 'Ran command', body: 'x' }
    const gained = { ...row, skill_uses: [council] }
    expect(mergeTranscriptPage([row], [gained])[0]).toBe(gained)
    expect(mergeTranscriptPage([gained], [{ ...row, skill_uses: [{ ...council }] }])[0]).toBe(gained)
  })
})

describe('SKILL.md header', () => {
  test('splits a leading closed block and leaves the body unchanged', () => {
    expect(splitSkillHeader('---\nname: x\ndescription: <b>y</b>\n---\n\n# X\n')).toEqual({ header: 'name: x\ndescription: <b>y</b>', body: '\n# X\n' })
    expect(splitSkillHeader('---\nname: x\n---')).toEqual({ header: 'name: x', body: '' })
  })

  test('accepts CRLF', () => {
    expect(splitSkillHeader('---\r\nname: x\r\ndescription: y\r\n---\r\n# X\r\n')).toEqual({ header: 'name: x\ndescription: y', body: '# X\r\n' })
  })

  test('stops at the first closing line, so a later rule stays in the body', () => {
    expect(splitSkillHeader('---\nname: a --- b\n---\none\n\n---\n\ntwo')).toEqual({ header: 'name: a --- b', body: 'one\n\n---\n\ntwo' })
  })

  test('leaves text without a closed leading block alone', () => {
    for (const source of ['', '# X', '# X\n\n---\n\nmore\n---\n', '\n---\nname: x\n---\n', '---\nname: x\n# X', '---\nname: x\n----\n', '--- name\n---\n']) {
      expect(splitSkillHeader(source)).toBeNull()
    }
  })
})

describe('chat.skill.read', () => {
  const target = { workspace_id: 'w', local_thread_id: 't', tool_call_id: 'c1', name: 'game-council' }

  test('names the recorded use, never a path, and shows Markdown', async () => {
    const calls = []
    const preview = await loadSkillPreview(async (method, params) => {
      calls.push({ method, params })
      return { result: { name: 'game-council', path: council.path, content: '# Council' } }
    }, target)
    expect(calls).toEqual([{ method: 'chat.skill.read', params: target }])
    expect(preview).toEqual({ kind: 'markdown', text: '# Council' })
  })

  test('an empty skill still opens', async () => {
    expect(await loadSkillPreview(async () => ({ result: { content: '' } }), target)).toEqual({ kind: 'markdown', text: '' })
  })

  test('each failure says what happened', async () => {
    const reasons = []
    for (const code of ['not_found', 'skill_too_large', 'skill_unreadable', 'forbidden', 'unknown_method', 'odd']) {
      const preview = await loadSkillPreview(async () => ({ error: { code, message: 'raw daemon text' } }), target)
      expect(preview).toEqual({ kind: 'none', reason: skillReadProblem(code) })
      reasons.push(preview.reason)
    }
    expect(new Set(reasons).size).toBe(reasons.length)
    const unreachable = { kind: 'none', reason: SKILL_UNREACHABLE }
    expect(await loadSkillPreview(async () => { throw new Error('Failed to fetch') }, target)).toEqual(unreachable)
    expect(await loadSkillPreview(async () => ({ ok: false, error: 'daemon_unavailable' }), target)).toEqual(unreachable)
    expect(await loadSkillPreview(async () => ({ ok: false, error: { message: 'RemoteConnectionFailed' } }), target)).toEqual(unreachable)
    expect((await loadSkillPreview(async () => ({ result: {} }), target)).kind).toBe('none')
  })
})
