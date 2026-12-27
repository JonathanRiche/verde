import { describe, expect, test } from 'bun:test'
import { parseCompanion } from './companion'
import {
  COMPANION_FILES_MAX_ROWS, SKILL_MAX_BYTES, acceptMention, attentionOf, canOpenCompanionFile, companionFileAriaLabel,
  companionFileMeta, companionFileTypeLabel, companionRoutines, companionsHere, crewByWorkspace, crewFromLinks, fetchActivity,
  fetchCompanionFiles, fetchCrewIndex, fetchSkills, fileMediaKind, formatFileSize, isMemoryConflict, loadCompanionFilesPage,
  mentionAtCaret, mentionCandidates, mergeCompanionFiles, nextUp, parseAsk, parseCompanionFiles, parseCrewEntries, parseMemory,
  parseNeedsCards, parseOpenedSkill, parseSkillRemoveResult, parseSkillWriteResult, parseSkills, readChatAttachmentImage,
  readSkill, rememberedEntries, removeSkill, saveSkillDraft, skillProblemLabel, skillReplyTarget, startedBy,
  stripMemoryMarkers, utf8ByteLength, workspacesWorkingIn, writeMemory, writeSkill,
} from './companion_r2'

const comp = (id, extra = {}) => parseCompanion({ id, name: id[0].toUpperCase() + id.slice(1), thread_id: `t-${id}`, workspace_id: 'verde-companions', ...extra })
const ok = (result) => ({ id: 1, ok: true, result })
const unknown = { id: 1, error: { code: 'unknown_method', message: 'unknown method' } }

describe('companion JSON R2 fields', () => {
  test('lead and needs_you parse with safe defaults; no budget (R4)', () => {
    const row = comp('juniper', { lead: true, budget: { used: 8, limit: 20 }, needs_you: 2 })
    expect(row.lead).toBe(true)
    expect(row.needs_you).toBe(2)
    expect('budget' in row).toBe(false)
    const bare = comp('otto')
    expect(bare.lead).toBe(false)
    expect(bare.needs_you).toBe(0)
  })
})

describe('crew', () => {
  const crew = parseCrewEntries({ crew: [
    { companion_id: 'juniper', workspace_id: 'verde', thread_id: 'a', title: 'Fix CI flake', status: 'waiting_approval', updated_at_ms: 3 },
    { companion_id: 'juniper', workspace_id: 'cloud', thread_id: 'b', title: 'Push relay', status: 'completed', updated_at_ms: 2 },
    { companion_id: 'juniper', workspace_id: 'site', thread_id: 'c', title: 'Release page', status: 'running', attention: 'working', updated_at_ms: 1 },
    { companion_id: 'otto', workspace_id: 'verde', thread_id: 'd', title: 'Profile', status: 'running', updated_at_ms: 1 },
    { companion_id: '', workspace_id: 'x', thread_id: 'y' },
  ] })

  test('daemon attention words map to the UI', () => {
    const rows = parseCrewEntries({ crew: ['approval', 'blocked', 'failed', 'running', 'done', 'idle'].map((attention, i) => ({ companion_id: 'j', workspace_id: 'w', thread_id: `t${i}`, attention })) })
    expect(rows.map((row) => row.attention)).toEqual(['needs_you', 'needs_you', 'failed', 'working', 'done', 'idle'])
  })

  test('entries parse and attention derives from status', () => {
    expect(crew).toHaveLength(4)
    expect(crew.map((row) => row.attention)).toEqual(['needs_you', 'done', 'working', 'working'])
    expect(attentionOf('failed')).toBe('failed')
  })

  test('working-in counts live crew only; groups by workspace', () => {
    expect(workspacesWorkingIn(crew, 'juniper').sort()).toEqual(['site', 'verde'])
    expect(crewByWorkspace(crew).map((group) => group.workspace_id)).toEqual(['verde', 'cloud', 'site'])
    expect(crewByWorkspace(crew)[0].rows.map((row) => row.thread_id)).toEqual(['a', 'd'])
  })

  test('started-by and companions-here', () => {
    expect(startedBy(crew, 'verde', 'a').companion_id).toBe('juniper')
    expect(startedBy(crew, 'verde', 'zzz')).toBeNull()
    const companions = [comp('juniper'), comp('otto'), comp('kai', { scope: 'selected', scope_workspace_ids: ['site'] })]
    const here = companionsHere(companions, crew, 'verde')
    expect(here.here.map((row) => [row.companion.id, row.chats])).toEqual([['juniper', 1], ['otto', 1]])
    expect(here.limited.map((row) => row.companion.id)).toEqual(['kai'])
  })

  test('falls back to chat.links when crew.list is unknown', async () => {
    expect((await fetchCrewIndex(async () => unknown)).status).toBe('unsupported')
    const rows = crewFromLinks('juniper', [{ link_id: 'l', workspace_id: 'verde', local_thread_id: 't', title: 'T', provider: 'claude', status: 'running', summary: '', updated_at_ms: 1 }])
    expect(rows[0]).toMatchObject({ companion_id: 'juniper', thread_id: 't', attention: 'working' })
  })
})

describe('@mentions', () => {
  const companions = [comp('otto'), comp('juniper'), comp('kai', { scope: 'selected', scope_workspace_ids: ['site'] })]

  test('token at caret', () => {
    expect(mentionAtCaret('@O', 2)).toEqual({ start: 0, end: 2, query: 'O' })
    expect(mentionAtCaret('hi @ju', 6)).toEqual({ start: 3, end: 6, query: 'ju' })
    expect(mentionAtCaret('mail@x', 6)).toBeNull()
  })

  test('candidates: started-this-chat first, out-of-scope greyed last', () => {
    const rows = mentionCandidates(companions, '', { workspace_id: 'verde', started_by: 'juniper' })
    expect(rows.map((row) => [row.companion.id, row.note, row.disabled])).toEqual([
      ['juniper', 'started this chat', false],
      ['otto', 'All workspaces', false],
      ['kai', 'not in this workspace', true],
    ])
    expect(mentionCandidates(companions, 'o', { workspace_id: 'verde' }).map((row) => row.companion.id)).toEqual(['otto'])
  })

  test('accept and parse an ask', () => {
    expect(acceptMention('@O', { start: 0, end: 2, query: 'O' }, 'Otto')).toEqual({ draft: '@Otto ', caret: 6 })
    expect(parseAsk('@Otto can you check startup?', companions)).toMatchObject({ text: 'can you check startup?' })
    expect(parseAsk('@otto, check it', companions).companion.id).toBe('otto')
    expect(parseAsk('@Ottoman hi', companions)).toBeNull()
    expect(parseAsk('@Otto', companions)).toBeNull()
    expect(parseAsk('hello @Otto', companions)).toBeNull()
  })
})

describe('needs, activity, memory, routines, budget', () => {
  test('needs cards keep known kinds only (no budget cards, R4)', () => {
    const cards = parseNeedsCards({ cards: [
      { kind: 'workspace_request', companion_id: 'juniper', request_id: 'r1', workspace_id: 'mobile', reason: 'bump version' },
      { kind: 'routine_proposal', companion_id: 'juniper', schedule_id: 's1', title: 'Nightly', prompt: 'run tests' },
      { kind: 'budget', companion_id: 'juniper', id: 'b1', used: 17, limit: 20, paused: false },
      { kind: 'approval', id: 'a1', turn_id: 'tu', call_id: 'ca', workspace_id: 'verde', thread_id: 'x', summary: 'Run tests' },
      { kind: 'mystery' },
    ] })
    expect(cards.map((card) => [card.kind, card.key, card.meta || card.body])).toEqual([
      ['workspace_request', 'r1', 'bump version'], ['routine_proposal', 's1', 'run tests'],
      ['approval', 'a1', 'Run tests'],
    ])
    expect(cards[2]).toMatchObject({ turn_id: 'tu', call_id: 'ca' })
  })

  test('activity is newest first; unsupported daemons say so', async () => {
    const result = await fetchActivity(async () => ok({ events: [{ ts_ms: 1, kind: 'wake', summary: 'a' }, { ts_ms: 5, kind: 'routine_run', summary: 'b' }] }), 'j')
    expect(result.value.map((row) => row.summary)).toEqual(['b', 'a'])
    expect((await fetchActivity(async () => unknown, 'j')).status).toBe('unsupported')
  })

  test('memory parses files, topics and journal', () => {
    const memory = parseMemory({ soul: 'S', user: 'U', memory: 'M', topics: [{ name: 'release', body: 'x' }, { body: 'no name' }], journal: [{ date: '2026-12-02', body: 'j' }] })
    expect(memory.topics).toEqual([{ name: 'release', body: 'x', fingerprint: '' }])
    expect(memory.fingerprints).toEqual({ soul: '', user: '', memory: '' })
    expect(memory.journal[0].date).toBe('2026-12-02')
  })

  test('routines are the companion\'s schedules; next up is the soonest enabled', () => {
    const juniper = comp('juniper')
    const list = companionRoutines({ schedules: [
      { id: '1', name: 'Nightly', enabled: true, next_run_ms: 50, parent_thread_id: 't-juniper', repeat: { kind: 'daily', time: '02:00' } },
      { id: '2', name: 'Other', enabled: true, next_run_ms: 10, parent_thread_id: 'someone-else' },
      { id: '3', name: 'Hourly', enabled: true, next_run_ms: 20, target: { kind: 'thread', thread_id: 't-juniper' }, repeat: { kind: 'interval', every_minutes: 60 } },
      { id: '4', name: 'Proposed', enabled: true, next_run_ms: 5, state: 'proposed', companion_id: 'juniper' },
    ] }, juniper)
    expect(list.map((row) => row.id)).toEqual(['1', '3', '4'])
    expect(list[0].repeat).toBe('Daily at 02:00')
    expect(list[1].repeat).toBe('Every hour')
    expect(nextUp(list).id).toBe('3')
  })

  test('memory saves name the version they started from', async () => {
    const sent = []
    const call = async (method, params) => { sent.push(params); return { id: 1, error: { code: 'memory_conflict', message: 'changed' } } }
    const refused = await writeMemory(call, 'j', 'memory', 'mine', 'm1').catch((error) => error)
    expect(isMemoryConflict(refused)).toBe(true)
    expect(sent[0]).toEqual({ id: 'j', file: 'memory', body: 'mine', expected_fingerprint: 'm1' })
    // A daemon without fingerprints still saves.
    await writeMemory(call, 'j', 'memory', 'mine', '').catch(() => {})
    expect('expected_fingerprint' in sent[1]).toBe(false)
  })

  test('remembered entries carry their memory ids', () => {
    const body = '# Memory\n- 0.4 ships from release/0.4 <!-- mem:0123456789abcdef -->\n- plain note'
    expect(rememberedEntries(body)).toEqual([{ memory_id: '0123456789abcdef', text: '0.4 ships from release/0.4' }])
    expect(stripMemoryMarkers(body)).not.toContain('mem:')
  })

})

describe('inline transcript items', () => {
  test('extras land before the first newer item; untimed rows stay with their turn', async () => {
    const { interleaveByTime } = await import('./companion_r2')
    const items = [{ id: 'u', t: 100 }, { id: 'a', t: 200 }, { id: 'stream', t: null }, { id: 'later', t: 400 }]
    const merged = interleaveByTime(items, [{ key: 'crew2', ts_ms: 300 }, { key: 'crew1', ts_ms: 150 }, { key: 'last', ts_ms: 900 }], (row) => row.t)
    expect(merged.map((entry) => ('item' in entry ? entry.item.id : entry.extra.key))).toEqual(['u', 'crew1', 'a', 'stream', 'crew2', 'later', 'last'])
    expect(interleaveByTime([], [{ ts_ms: 1 }], () => 0)).toHaveLength(1)
  })

  test('crew cards use chat_opened, then created, then updated time', async () => {
    const { crewStartedAt } = await import('./companion_r2')
    const entry = { companion_id: 'j', workspace_id: 'verde', thread_id: 'a', title: 'T', status: 'running', attention: 'working', updated_at_ms: 900, created_at_ms: 0 }
    expect(crewStartedAt(entry, [{ kind: 'chat_opened', thread_id: 'a', workspace_id: 'verde', ts_ms: 120, summary: '', outcome: '' }])).toBe(120)
    expect(crewStartedAt({ ...entry, created_at_ms: 300 }, [])).toBe(300)
    expect(crewStartedAt(entry, [])).toBe(900)
  })

  test('remember tool calls become Remembered chips', async () => {
    const { rememberedFromMessage } = await import('./companion_r2')
    const row = {
      role: 'system', author: 'verde.remember', tool_call_status: 'completed',
      body: 'Input:\n{"thread_id":"t","text":"0.4 ships from release/0.4","topic":"release"}\n\nOutput:\n{"companion_id":"j","memory_id":"0123456789ABCDEF","file":"topics/release"}',
    }
    expect(rememberedFromMessage(row)).toEqual({ memory_id: '0123456789abcdef', text: '0.4 ships from release/0.4', topic: 'release' })
    expect(rememberedFromMessage({ ...row, tool_call_status: 'failed' })).toBeNull()
    expect(rememberedFromMessage({ ...row, author: 'Ran command', body: 'echo "memory_id":"0123456789abcdef"' })).toBeNull()
    expect(rememberedFromMessage({ ...row, role: 'assistant' })).toBeNull()
  })
})

describe('Revision R5: onboarding and self tools', () => {
  test('setup_state is pending only when the daemon says so', () => {
    expect(comp('pip', { setup_state: 'pending' }).setup_state).toBe('pending')
    expect(comp('pip').setup_state).toBe('done')
    expect(comp('pip', { setup_state: 'weird' }).setup_state).toBe('done')
  })

  test('self tool calls become chips', async () => {
    const { selfToolChip } = await import('./companion_r2')
    const call = (author, input, status = 'completed') => ({ role: 'system', author, tool_call_status: status, body: `Input:\n${input}\n\nOutput:\n{"ok":true}` })
    expect(selfToolChip(call('mcp__verde__update_soul', '{"append":"Be concise"}'))).toEqual({ kind: 'personality', label: '✏️ Updated personality' })
    expect(selfToolChip(call('verde.update_user', '{"body":"x"}')).label).toBe('✏️ Updated what it knows about you')
    expect(selfToolChip(call('verde.update_user', '{"body":"x"}'), 'Juniper').label).toBe('✏️ Updated what Juniper knows about you')
    expect(selfToolChip(call('verde: update_profile', '{"name":"Juniper"}')).label).toBe('✏️ Renamed to Juniper')
    expect(selfToolChip(call('update_profile', '{"look":"leo"}')).label).toBe('✏️ Changed look')
    expect(selfToolChip(call('verde.finish_setup', '{"summary":"ok"}'))).toEqual({ kind: 'setup_done', label: '✅ Setup done' })
    expect(selfToolChip(call('verde.finish_setup', '{}', 'failed'))).toBeNull()
    expect(selfToolChip({ role: 'system', author: 'verde.update_soul', tool_call_status: 'completed', body: 'Input:\n{}\n\nOutput:\n{"ok":false,"error":{"code":"not_companion_thread"}}' })).toBeNull()
    expect(selfToolChip(call('Ran command', 'echo hi'))).toBeNull()
    expect(selfToolChip({ role: 'assistant', author: 'update_soul', body: '' })).toBeNull()
  })

  test('self_change needs-you cards parse', () => {
    const cards = parseNeedsCards({ cards: [{ kind: 'self_change', id: 'c1', companion_id: 'juniper', request_id: 'r9', title: 'Raise autonomy', summary: 'Steady → Autonomous', reason: 'routine work' }] })
    expect(cards[0]).toMatchObject({ kind: 'self_change', request_id: 'r9', body: 'Steady → Autonomous', meta: 'routine work' })
  })

  test('decision needs-you cards parse and update via companion.decision.update', async () => {
    const { updateDecision } = await import('./companion_r2')
    const cards = parseNeedsCards({
      cards: [{
        kind: 'decision', id: 'dec_0011223344556677', decision_id: 'dec_0011223344556677',
        companion_id: 'juniper', title: 'Cut Play internal release', summary: 'Publish v1.4 now?',
        waiting_on: 'Release chat paused', relevance: 'Review takes 2h', workspace_id: 'ws1', thread_id: 't1',
      }],
    })
    expect(cards[0]).toMatchObject({
      kind: 'decision', key: 'dec_0011223344556677', decision_id: 'dec_0011223344556677',
      title: 'Cut Play internal release', body: 'Publish v1.4 now?', meta: 'Waiting: Release chat paused',
      waiting_on: 'Release chat paused', relevance: 'Review takes 2h',
    })
    const calls = []
    await updateDecision(async (method, params) => { calls.push([method, params]); return { ok: true, result: {} } }, 'juniper', 'dec_0011223344556677', 'snooze', 7200000)
    expect(calls).toEqual([['companion.decision.update', { companion_id: 'juniper', id: 'dec_0011223344556677', action: 'snooze', snooze_ms: 7200000 }]])
  })
})

test('sidebar Needs you row: shown only with a count', async () => {
  const { needsYouTotal, showNeedsYouRow } = await import('./companion_r2')
  expect(needsYouTotal(0, [{ needs_you: 0 }])).toBe(0)
  expect(showNeedsYouRow(needsYouTotal(0, []))).toBe(false)
  expect(needsYouTotal(1, [{ needs_you: 2 }, { needs_you: 1 }])).toBe(3)
  expect(needsYouTotal(4, [{ needs_you: 1 }])).toBe(4)
  expect(showNeedsYouRow(3)).toBe(true)
})

describe('companion skills', () => {
  test('parses skill list, opened skill, write/remove results, and problem labels', () => {
    const parsed = parseSkills({
      skills: [
        { name: 'triage', description: 'Triage bugs', path: 'skills/triage/SKILL.md', legacy: false, other_files: 2, fingerprint: 'fp1', problem: null },
        { name: 'broken', description: '', path: 'skills/broken/SKILL.md', legacy: true, other_files: 0, fingerprint: null, problem: 'invalid_frontmatter' },
        { name: '' },
      ],
      total: 3,
    })
    expect(parsed.total).toBe(3)
    expect(parsed.skills).toHaveLength(2)
    expect(parsed.skills[0]).toEqual({
      name: 'triage', description: 'Triage bugs', path: 'skills/triage/SKILL.md', legacy: false, other_files: 2, fingerprint: 'fp1', problem: null,
    })
    expect(parsed.skills[1]).toMatchObject({ name: 'broken', legacy: true, fingerprint: null, problem: 'invalid_frontmatter' })

    expect(parseOpenedSkill({ name: 'triage', path: 'skills/triage/SKILL.md', legacy: false, content: '---\nname: triage\n---', fingerprint: 'fp1' })).toEqual({
      name: 'triage', path: 'skills/triage/SKILL.md', legacy: false, content: '---\nname: triage\n---', fingerprint: 'fp1',
    })
    expect(parseSkillWriteResult({ revision: 7, name: 'triage', fingerprint: 'fp2' })).toEqual({ revision: 7, name: 'triage', fingerprint: 'fp2' })
    expect(parseSkillRemoveResult({ revision: 8, name: 'triage', legacy_remains: true })).toEqual({ revision: 8, name: 'triage', legacy_remains: true })

    expect(skillProblemLabel(null)).toBeNull()
    expect(skillProblemLabel('invalid_frontmatter')).toBe('Its header needs fixing')
    expect(skillProblemLabel('name_mismatch')).toBe("Its name doesn't match its folder")
    expect(skillProblemLabel('too_large')).toBe('Too large to open')
    expect(skillProblemLabel('invalid_utf8')).toBe("Can't be read")
    expect(skillProblemLabel('unreadable')).toBe("Can't be read")
  })

  test('unsupported host returns unsupported for fetchSkills and readSkill', async () => {
    expect((await fetchSkills(async () => unknown, 'moss')).status).toBe('unsupported')
    expect((await readSkill(async () => unknown, 'moss', 'triage')).status).toBe('unsupported')
  })

  test('saveSkillDraft enforces 64 KB UTF-8 byte limit without calling RPC', async () => {
    let called = false
    const call = async () => { called = true; return ok({ revision: 1, name: 'triage', fingerprint: 'fp2' }) }
    // 20,000 4-byte emoji = 80,000 UTF-8 bytes (> 65,536) even though JS length is 40,000.
    const multibyteOver = '😀'.repeat(20_000)
    expect(multibyteOver.length).toBeLessThan(SKILL_MAX_BYTES)
    expect(utf8ByteLength(multibyteOver)).toBeGreaterThan(SKILL_MAX_BYTES)
    const outcome = await saveSkillDraft(call, 'moss', 'triage', multibyteOver, 'fp1')
    expect(outcome.status).toBe('too_large')
    expect(called).toBe(false)

    // Exactly 64 KB ASCII passes.
    const exact = 'a'.repeat(SKILL_MAX_BYTES)
    expect(utf8ByteLength(exact)).toBe(SKILL_MAX_BYTES)
    const saved = await saveSkillDraft(call, 'moss', 'triage', exact, 'fp1')
    expect(saved.status).toBe('saved')
    expect(called).toBe(true)
  })

  test('skill_conflict preserves draft and reports conflict; expected_fingerprint is sent', async () => {
    const sent = []
    let draft = '---\nname: triage\ndescription: mine\n---\nmy draft'
    const call = async (method, params) => {
      sent.push([method, params])
      return { id: 1, error: { code: 'skill_conflict', message: 'skill changed on disk' } }
    }
    const outcome = await saveSkillDraft(call, 'moss', 'triage', draft, 'fp-open')
    expect(outcome).toEqual({ status: 'conflict', message: 'This skill changed since you opened it.' })
    expect(draft).toBe('---\nname: triage\ndescription: mine\n---\nmy draft')
    expect(sent).toEqual([['companion.skill.write', { id: 'moss', name: 'triage', content: draft, expected_fingerprint: 'fp-open' }]])

    // writeSkill itself preserves the error code on RpcError.
    let caught = null
    try { await writeSkill(call, 'moss', 'triage', draft, 'fp-open') } catch (error) { caught = error }
    expect(caught?.code).toBe('skill_conflict')
  })

  test('removeSkill parses legacy_remains', async () => {
    const result = await removeSkill(async () => ok({ revision: 9, name: 'triage', legacy_remains: true }), 'moss', 'triage')
    expect(result).toEqual({ revision: 9, name: 'triage', legacy_remains: true })
  })

  test('skillReplyTarget routes late replies safely across skill/companion changes', () => {
    expect(skillReplyTarget({ companionId: 'moss', skillName: 'triage' }, { companionId: 'moss', skillName: 'triage' })).toBe('active')
    expect(skillReplyTarget({ companionId: 'moss', skillName: 'triage' }, { companionId: 'moss', skillName: 'other' })).toBe('same_companion')
    expect(skillReplyTarget({ companionId: 'moss', skillName: 'triage' }, { companionId: 'moss', skillName: null })).toBe('same_companion')
    expect(skillReplyTarget({ companionId: 'moss', skillName: 'triage' }, { companionId: 'juniper', skillName: 'triage' })).toBe('stale')
  })
})

describe('companion files', () => {
  const fileRow = (overrides = {}) => ({
    key: '/work/demo.png',
    kind: 'path',
    name: 'demo.png',
    path: '/work/demo.png',
    mime: 'image/png',
    size: 2048,
    shared_by: 'companion',
    sender_name: '',
    shared_at_ms: 1_700_000_000_000,
    earlier: false,
    workspace_id: 'ws-1',
    local_thread_id: 't-1',
    message_id: 'm-1',
    image_index: null,
    attachment_id: '',
    state: 'available',
    ...overrides,
  })

  test('parseCompanionFiles tolerates missing, null and unknown fields', () => {
    const parsed = parseCompanionFiles({
      files: [
        { ...fileRow(), future_flag: true, nested: { a: 1 } },
        { key: 'minimal-path', path: '/tmp/notes.md', state: 'available' },
        { key: 'unknown-values', kind: 'hologram', shared_by: 'alien', state: 'quantum', size: -5, shared_at_ms: 'nope' },
        { key: '' },
        null,
      ],
      next_cursor: 'cur-2',
      extra_root: 123,
    })

    expect(parsed.next_cursor).toBe('cur-2')
    expect(parsed.files).toHaveLength(3)
    expect(parsed.files[0]).toMatchObject({ key: '/work/demo.png', kind: 'path', name: 'demo.png', size: 2048, state: 'available' })
    expect(parsed.files[1]).toMatchObject({
      key: 'minimal-path', kind: 'path', name: 'notes.md', path: '/tmp/notes.md', shared_by: 'other', size: null, shared_at_ms: null, state: 'available',
    })
    expect(parsed.files[2]).toMatchObject({
      key: 'unknown-values', kind: 'attachment', name: 'File', shared_by: 'other', size: null, shared_at_ms: null, state: 'missing',
    })
    expect(parseCompanionFiles(null)).toEqual({ files: [], next_cursor: null })
  })

  test('fetchCompanionFiles sends filter/cursor/limit and handles unsupported hosts', async () => {
    const sent = []
    const call = async (method, params) => {
      sent.push([method, params])
      return ok({ files: [fileRow()], next_cursor: null })
    }
    const res = await fetchCompanionFiles(call, 'hazel', { shared_by: 'user', cursor: 'c1', limit: 25 })
    expect(res.status).toBe('ok')
    expect(sent).toEqual([['companion.file.list', { id: 'hazel', shared_by: 'user', cursor: 'c1', limit: 25 }]])

    sent.length = 0
    await fetchCompanionFiles(call, 'hazel', { shared_by: '' })
    expect(sent).toEqual([['companion.file.list', { id: 'hazel' }]])

    expect((await fetchCompanionFiles(async () => unknown, 'hazel')).status).toBe('unsupported')
  })

  test('mergeCompanionFiles hides elsewhere rows, deduplicates by key, and enforces row cap', () => {
    const a1 = fileRow({ key: 'k1', name: 'newer.png' })
    const a2 = fileRow({ key: 'k1', name: 'older.png' })
    const remote = fileRow({ key: 'k2', name: 'other-host.png', state: 'elsewhere' })
    const b = fileRow({ key: 'k3', name: 'report.pdf', mime: 'application/pdf' })
    const c = fileRow({ key: 'k4', name: 'extra.txt', mime: 'text/plain' })

    const first = mergeCompanionFiles([], [a1, remote, a2, b])
    expect(first.added).toBe(2)
    expect(first.files.map((row) => [row.key, row.name])).toEqual([['k1', 'newer.png'], ['k3', 'report.pdf']])

    const capped = mergeCompanionFiles(first.files, [c], 2)
    expect(capped.added).toBe(0)
    expect(capped.files.map((row) => row.key)).toEqual(['k1', 'k3'])
    expect(COMPANION_FILES_MAX_ROWS).toBe(1000)
  })

  test('loadCompanionFilesPage auto-advances past pages with only hidden elsewhere rows', async () => {
    const cursors = []
    const pages = {
      '': { files: [fileRow({ key: 'e1', state: 'elsewhere' }), fileRow({ key: 'e2', state: 'elsewhere' })], next_cursor: 'p2' },
      p2: { files: [fileRow({ key: 'e3', state: 'elsewhere' })], next_cursor: 'p3' },
      p3: { files: [fileRow({ key: 'v1', name: 'clip.mp4', mime: 'video/mp4' })], next_cursor: 'p4' },
    }
    const call = async (_method, params) => {
      cursors.push(params.cursor ?? '')
      return ok(pages[params.cursor ?? ''])
    }
    const result = await loadCompanionFilesPage(call, { id: 'hazel', shared_by: '', cursor: null }, [], () => true)
    expect(cursors).toEqual(['', 'p2', 'p3'])
    expect(result).toMatchObject({ status: 'ok', next_cursor: 'p4' })
    expect(result.files.map((row) => row.key)).toEqual(['v1'])
  })

  test('loadCompanionFilesPage stops on repeated cursor and drops late replies', async () => {
    // Repeated cursor guard prevents an infinite loop.
    let calls = 0
    const looping = await loadCompanionFilesPage(
      async () => {
        calls += 1
        return ok({ files: [fileRow({ key: `e-${calls}`, state: 'elsewhere' })], next_cursor: 'same' })
      },
      { id: 'hazel', shared_by: '', cursor: 'same' },
      [],
      () => true,
    )
    expect(calls).toBe(1)
    expect(looping).toEqual({ status: 'ok', files: [], next_cursor: null })

    // Late reply for another companion or filter is dropped mid-flight.
    let active = true
    let fetched = 0
    const stale = await loadCompanionFilesPage(
      async () => {
        fetched += 1
        active = false
        return ok({ files: [fileRow({ key: 'e1', state: 'elsewhere' })], next_cursor: 'p2' })
      },
      { id: 'hazel', shared_by: 'companion', cursor: null },
      [],
      () => active,
    )
    expect(fetched).toBe(1)
    expect(stale).toEqual({ status: 'stale' })
  })

  test('labels, formatting, accessibility text, and openability match the contract', () => {
    const now = 1_700_000_000_000
    const twoHoursAgo = now - 2 * 3_600_000
    const img = fileRow({ name: 'x.png', path: '/work/x.png', mime: 'image/png', size: 1_536_000, shared_by: 'companion', shared_at_ms: twoHoursAgo })
    expect(companionFileTypeLabel(img)).toBe('PNG')
    expect(formatFileSize(img.size)).toBe('1.5 MB')
    expect(companionFileMeta(img, 'Hazel', now)).toBe('Hazel · PNG · 1.5 MB · 2h ago')
    expect(companionFileAriaLabel(img, 'Hazel', now)).toBe('Image x.png, from Hazel, 2 hours ago')
    expect(canOpenCompanionFile(img)).toBe(true)

    const earlierDoc = fileRow({
      key: '/work/spec.pdf', name: 'spec.pdf', path: '/work/spec.pdf', mime: 'application/pdf',
      size: null, shared_by: 'user', shared_at_ms: null, earlier: true,
    })
    expect(companionFileMeta(earlierDoc, 'Hazel', now)).toBe('You · PDF · Earlier conversation')
    expect(companionFileAriaLabel(earlierDoc, 'Hazel', now)).toBe('File spec.pdf, from you, earlier conversation')
    expect(fileMediaKind(earlierDoc)).toBeNull()

    const missing = fileRow({
      key: 'gone', name: 'old.docx', path: '/work/old.docx', mime: '', size: null,
      shared_by: 'other', sender_name: 'Otto', state: 'missing',
    })
    expect(companionFileMeta(missing, 'Hazel', now)).toBe('Otto · No longer available')
    expect(companionFileAriaLabel(missing, 'Hazel', now)).toBe('File old.docx, from Otto, no longer available')
    expect(canOpenCompanionFile(missing)).toBe(false)

    const video = fileRow({
      key: 'att-v', kind: 'attachment', name: 'walkthrough.mp4', path: '', mime: 'video/mp4',
      attachment_id: '0123456789abcdef0123456789abcdef', state: 'available',
    })
    expect(fileMediaKind(video)).toBe('video')
    expect(canOpenCompanionFile(video)).toBe(true)

    const nonVideoAttachment = fileRow({
      key: 'att-zip', kind: 'attachment', name: 'archive.zip', path: '', mime: 'application/zip',
      attachment_id: '0123456789abcdef0123456789abcdef', state: 'available',
    })
    expect(canOpenCompanionFile(nonVideoAttachment)).toBe(false)
  })

  test('readChatAttachmentImage assembles chunks and enforces maxBytes', async () => {
    const chunk1 = btoa('hello ')
    const chunk2 = btoa('world')
    const calls = []
    const res = await readChatAttachmentImage(async (method, params) => {
      calls.push([method, params.offset, params.index])
      if (params.offset === 0) return ok({ mime: 'image/png', total_bytes: 11, offset: 0, data: chunk1 })
      return ok({ mime: 'image/png', total_bytes: 11, offset: 6, data: chunk2 })
    }, { workspace_id: 'ws', local_thread_id: 't1', message_id: 'm1', index: 2 })

    expect(calls).toEqual([['chat.attachment.read', 0, 2], ['chat.attachment.read', 6, 2]])
    expect(res.status).toBe('ok')
    expect(res.bytes).toBe(11)
    expect(await res.blob.text()).toBe('hello world')

    const tooBig = await readChatAttachmentImage(
      async () => ok({ mime: 'image/png', total_bytes: 5_000_000, offset: 0, data: chunk1 }),
      { workspace_id: 'ws', local_thread_id: 't1', message_id: 'm1', index: 0 },
      1024,
    )
    expect(tooBig).toEqual({ status: 'too_large' })
  })
})
