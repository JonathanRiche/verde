import { describe, expect, test } from 'bun:test'
import { modelOptionsFor } from './models'
import {
  COMPANION_HARNESSES, defaultHarness, defaultModel, activeCompanion, applyCompanion, applyDelete, changesTouchCompanions, createCompanion, createParams, diffPatch,
  companionErrorText, newConversation, parseCompanion, parseCompanionList, suggestName, updateCompanion,
} from './companion'

const row = (id, extra = {}) => ({
  id, name: id.toUpperCase(), look: 'moss', shape: 'cube', color: 'auto', scope: 'all', scope_workspace_ids: [],
  autonomy: 'steady', provider: 'claude', model: 'opus', thread_id: `t-${id}`, orders: '', sort_index: 0,
  created_at_ms: 1, updated_at_ms: 1, ...extra,
})
const ok = (result) => ({ id: 1, ok: true, result })

describe('parseCompanion', () => {
  test('unknown values from a newer peer fall back to the defaults', () => {
    const parsed = parseCompanion(row('a', { look: 'dragon', color: 'teal', autonomy: 'wild', scope: 'some' }))
    expect(parsed.look).toBe('cubby')
    expect(parsed.shape).toBe('cube')
    expect(parsed.color).toBe('auto')
    expect(parsed.autonomy).toBe('steady')
    expect(parsed.scope).toBe('all')
  })

  test('the shape only applies to Cubby, and unknown shapes become cube', () => {
    expect(parseCompanion(row('a', { look: 'cubby', shape: 'heart' })).shape).toBe('heart')
    expect(parseCompanion(row('a', { look: 'cubby', shape: 'star' })).shape).toBe('cube')
    expect(parseCompanion(row('a', { look: 'leo', shape: 'heart' })).shape).toBe('cube')
  })

  test('hex colors are normalized to lowercase; rows without an id are dropped', () => {
    expect(parseCompanion(row('a', { color: '#FF3B3B' })).color).toBe('#ff3b3b')
    expect(parseCompanion({ name: 'x' })).toBeNull()
  })
})

describe('companion.list', () => {
  test('sorts by sort_index and resolves the active companion', () => {
    const snapshot = parseCompanionList(ok({ revision: 4, active_id: 'b', companions: [row('b', { sort_index: 2 }), row('a', { sort_index: 1 })] }))
    expect(snapshot.revision).toBe(4)
    expect(snapshot.companions.map((r) => r.id)).toEqual(['a', 'b'])
    expect(activeCompanion(snapshot).id).toBe('b')
    expect(activeCompanion({ ...snapshot, active_id: 'gone' }).id).toBe('a')
  })

  test('a failed call is null', () => {
    expect(parseCompanionList({ id: 1, error: { code: 'unknown_method', message: 'no' } })).toBeNull()
  })
})

describe('mutations', () => {
  test('create never sends a scope, and sends the shape only for Cubby', async () => {
    const claudeDefault = modelOptionsFor('claude')[0].value
    expect(createParams({ name: '  Juniper ', look: 'leo', shape: 'heart', provider: 'claude', model: 'opus' }))
      .toEqual({ name: 'Juniper', look: 'leo', color: 'auto', autonomy: 'steady', provider: 'claude', model: 'opus' })
    expect(createParams({ name: 'Otto' }))
      .toEqual({ name: 'Otto', look: 'cubby', shape: 'cube', color: 'auto', autonomy: 'steady', provider: 'claude', model: claudeDefault })
    const calls = []
    const call = async (method, params) => { calls.push({ method, params }); return ok({ revision: 2, companion: row('n', params) }) }
    const created = await createCompanion(call, { name: 'Kai', look: 'wren', provider: 'codex', model: 'gpt' })
    expect(calls[0].method).toBe('companion.create')
    expect('scope' in calls[0].params).toBe(false)
    expect(created.companion.look).toBe('wren')
  })

  test('create always sends a real harness and a model (Revision R1)', () => {
    expect(createParams({ name: 'A', provider: '' }).provider).toBe('claude')
    expect(createParams({ name: 'A', provider: 'nope', model: 'x' })).toMatchObject({ provider: 'claude', model: modelOptionsFor('claude')[0].value })
    const codex = createParams({ name: 'A', provider: 'codex' })
    expect(codex.provider).toBe('codex')
    expect(codex.model).toBe(modelOptionsFor('codex')[0].value)
    expect(codex.model.length).toBeGreaterThan(0)
  })

  test('effort and speed: sent only when chosen; offered per the composer catalog', async () => {
    const { brainExtras, normalizeBrainExtras, companionBrainFromPane } = await import('./companion')
    expect(createParams({ name: 'A', provider: 'codex', effort: 'high', speed: 'fast' })).toMatchObject({ provider: 'codex', effort: 'high', speed: 'fast' })
    expect('effort' in createParams({ name: 'A', provider: 'codex' })).toBe(false)
    // A choice for another harness never leaks into the default one.
    expect('effort' in createParams({ name: 'A', provider: '', effort: 'high' })).toBe(false)
    const codexModel = modelOptionsFor('codex')[0].value
    const codex = brainExtras('codex', codexModel)
    expect(codex.fast).toBe(true)
    expect(codex.efforts[0]).toEqual({ value: '', label: 'Default' })
    expect(brainExtras('claude', modelOptionsFor('claude')[0].value).fast).toBe(false)
    expect(normalizeBrainExtras('nope', 'fast', { efforts: [{ value: '', label: 'Default' }], fast: false })).toEqual({ effort: '', speed: '' })
    expect(companionBrainFromPane({ provider: 'codex', model: 'm', reasoning_effort: 'high', fast_mode: true }))
      .toEqual({ provider: 'codex', model: 'm', effort: 'high', speed: 'fast' })
    const current = parseCompanion(row('a', { provider: 'codex', model: 'm', effort: '', speed: '' }))
    expect(diffPatch(current, { effort: 'high', speed: 'fast' })).toEqual({ effort: 'high', speed: 'fast' })
  })

  test('default harness prefers the new-chat provider, else Claude; default model follows the catalog', () => {
    expect(defaultHarness('codex')).toBe('codex')
    expect(defaultHarness(undefined)).toBe('claude')
    expect(defaultHarness('')).toBe('claude')
    expect(defaultModel('codex', [{ value: 'live-first' }])).toBe('live-first')
    expect(defaultModel('codex', [])).toBe(modelOptionsFor('codex')[0].value)
    for (const harness of COMPANION_HARNESSES) expect(defaultModel(harness).length).toBeGreaterThan(0)
  })

  test('daemon error codes surface as readable messages', async () => {
    const call = async () => ({ id: 1, error: { code: 'duplicate_name', message: 'duplicate_name' } })
    await expect(updateCompanion(call, 'a', { name: 'B' })).rejects.toThrow('Another companion already has that name.')
  })

  test('new conversation returns the companion with its fresh thread', async () => {
    const calls = []
    const call = async (method, params) => { calls.push({ method, params }); return ok({ revision: 9, companion: row('a', { thread_id: 't-new', workspace_id: 'verde-companions' }) }) }
    const result = await newConversation(call, 'a')
    expect(calls).toEqual([{ method: 'companion.new_conversation', params: { id: 'a' } }])
    expect(result.companion.thread_id).toBe('t-new')
    expect(result.companion.workspace_id).toBe('verde-companions')
  })

  test('busy and invalid-params errors are readable', () => {
    expect(companionErrorText({ id: 1, error: { code: 'companion_busy', message: 'companion_busy' } }, 'x')).toContain('still working')
    expect(companionErrorText({ id: 1, error: { code: 'invalid_params', message: 'invalid_params' } }, 'x')).toBe('Verde could not accept that change.')
  })

  test('diffPatch sends only changed fields', () => {
    const current = parseCompanion(row('a', { look: 'cubby', scope: 'selected', scope_workspace_ids: ['w2', 'w1'] }))
    expect(diffPatch(current, { name: 'A', look: 'cubby', color: 'auto', scope: 'selected', scope_workspace_ids: ['w1', 'w2'] })).toBeNull()
    expect(diffPatch(current, { color: '#0A84FF', scope: 'all' })).toEqual({ color: '#0a84ff', scope: 'all', scope_workspace_ids: [] })
  })

  test('a new lead clears the others locally', () => {
    const snapshot = { revision: 1, active_id: 'a', companions: [parseCompanion(row('a', { lead: true })), parseCompanion(row('b', { sort_index: 1 }))] }
    const next = applyCompanion(snapshot, 2, parseCompanion(row('b', { sort_index: 1, lead: true })))
    expect(next.companions.map((r) => [r.id, r.lead])).toEqual([['a', false], ['b', true]])
  })

  test('local apply ignores stale revisions', () => {
    const snapshot = { revision: 5, active_id: 'a', companions: [parseCompanion(row('a'))] }
    expect(applyCompanion(snapshot, 4, parseCompanion(row('a', { name: 'Old' })))).toBe(snapshot)
    const next = applyCompanion(snapshot, 6, parseCompanion(row('b', { sort_index: 1 })))
    expect(next.companions.map((r) => r.id)).toEqual(['a', 'b'])
    expect(applyDelete(next, 7, 'a')).toEqual({ revision: 7, active_id: 'b', companions: [next.companions[1]] })
  })
})

test('core.changes entries on the companions topic are detected', () => {
  expect(changesTouchCompanions({ result: { entries: [{ topic: 'chat.turn' }, { topic: 'companions' }] } })).toBe(true)
  expect(changesTouchCompanions({ entries: [{ topic: 'workspace' }] })).toBe(false)
  expect(changesTouchCompanions(null)).toBe(false)
})

test('suggestName skips names already taken', () => {
  expect(suggestName(['Juniper'], 0)).toBe('Otto')
  expect(suggestName([], 1)).toBe('Otto')
})
