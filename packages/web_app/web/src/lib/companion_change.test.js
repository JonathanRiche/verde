import { describe, expect, test } from 'bun:test'
import {
  LEGACY_TEXT, changeCopyText, changeIdFromMessage, changeLines, changeTitle, classifyChangeError, createChangeCache,
  extraChangeChip, fetchChange, parseChange, requestedChange,
} from './companion_change'

const ok = (result) => ({ id: 1, ok: true, result })
const err = (code) => ({ id: 1, error: { code, message: `boom ${code}` } })
const row = (author, input, output, status = 'completed') => ({
  role: 'system', author, tool_call_status: status, tool_call_id: 'call_1', message_id: 'm1',
  body: `Input:\n${JSON.stringify(input)}${output === undefined ? '' : `\n\nOutput:\n${JSON.stringify(output)}`}`,
})

describe('R10 change id', () => {
  test('reads change_id from the result, MCP text content, or raw text', () => {
    expect(changeIdFromMessage(row('update_soul', { append: 'x' }, { ok: true, change_id: 'chg_0123456789abcdef' }))).toBe('chg_0123456789abcdef')
    const mcp = { content: [{ type: 'text', text: JSON.stringify({ ok: true, change_id: 'chg_aaaa' }) }] }
    expect(changeIdFromMessage(row('update_user', { append: 'x' }, mcp))).toBe('chg_aaaa')
    expect(changeIdFromMessage({ body: 'Input:\n{"a":1}\n\nOutput:\nnot json "change_id": "chg_bbbb" tail' })).toBe('chg_bbbb')
    expect(changeIdFromMessage(row('update_soul', { append: 'x' }, { ok: true }))).toBe('')
    // An input that mentions change_id is not a result.
    expect(changeIdFromMessage(row('update_soul', { append: '"change_id":"chg_fake"' }, { ok: true }))).toBe('')
    // An in-progress call with no Output section yet must not read change_id from Input.
    expect(changeIdFromMessage(row('update_soul', { append: '"change_id":"chg_fake"' }, undefined, 'running'))).toBe('')
  })
})

describe('R10 extra chips', () => {
  test('forget, autonomy, scope and skills get chips; failures do not', () => {
    expect(extraChangeChip(row('verde.forget', { topic: 'release' }, { ok: true }))).toEqual({ kind: 'forget', label: '🧹 Forgot: release' })
    expect(extraChangeChip(row('mcp__verde__set_autonomy', { autonomy: 'steady' }, { ok: true })).label).toBe('✏️ Autonomy set to Steady')
    expect(extraChangeChip(row('set_scope', { workspace_ids: ['a'] }, { ok: true })).label).toBe('✏️ Changed where it works')
    expect(extraChangeChip(row('verde.create_skill', { name: 'triage' }, { ok: true }))).toEqual({ kind: 'skill', label: 'Created skill: triage' })
    expect(extraChangeChip(row('mcp__verde__update_skill', { name: 'triage' }, { ok: true }))).toEqual({ kind: 'skill', label: 'Updated skill: triage' })
    expect(extraChangeChip(row('remove_skill', { name: 'triage' }, { ok: true }))).toEqual({ kind: 'skill', label: 'Removed skill: triage' })
    expect(extraChangeChip(row('create_skill', {}, {}, 'failed'))).toBeNull()
    expect(extraChangeChip(row('forget', {}, {}, 'failed'))).toBeNull()
    expect(extraChangeChip(row('set_scope', {}, { error: 'nope' }))).toBeNull()
    expect(extraChangeChip(row('remember', { text: 'x' }, { ok: true }))).toBeNull()
    expect(extraChangeChip({ role: 'assistant', author: 'forget', body: '' })).toBeNull()
  })
})

describe('R10 change records', () => {
  test('append renders added lines', () => {
    const change = parseChange({ change: { id: 'chg_1', tool: 'update_soul', target: 'soul', op: 'append', created_at_ms: 5,
      detail: { hunks: [{ kind: 'context', text: '# Soul' }, { kind: 'add', text: 'Talk like a teammate.\nKeep it casual.' }], before_bytes: 6, after_bytes: 40, truncated: false } } })
    expect(changeTitle(change)).toBe('Personality · added to')
    expect(changeTitle(parseChange({ change: { id: 'c', target: 'soul', summary: 'Added 2 lines to SOUL.md' } }))).toBe('Added 2 lines to SOUL.md')
    const lines = changeLines(change)
    expect(lines.map((line) => `${line.sign}${line.text}`)).toEqual([' # Soul', '+Talk like a teammate.', '+Keep it casual.'])
    expect(changeCopyText(lines)).toBe('  # Soul\n+ Talk like a teammate.\n+ Keep it casual.')
  })

  test('replace is a remove/add pair; fields too; detail_json strings parse', () => {
    const change = parseChange({ change: { id: 'chg_2', target: 'user', op: 'replace',
      detail_json: JSON.stringify({ hunks: [{ kind: 'remove', text: 'Formal' }, { kind: 'add', text: 'Casual' }], truncated: true }) } })
    expect(changeLines(change).map((line) => [line.kind, line.sign, line.text])).toEqual([['remove', '−', 'Formal'], ['add', '+', 'Casual']])
    expect(change.truncated).toBe(true)
    const fields = parseChange({ change: { id: 'chg_3', target: 'autonomy', op: 'update', detail: { fields: [{ name: 'autonomy', before: 'steady', after: 'autonomous' }, { name: 'name', after: 'Juniper' }] } } })
    expect(fields.pending).toBe(false)
    expect(parseChange({ change: { id: 'p', detail: { fields: [], state: 'pending' } } }).pending).toBe(true)
    expect(changeLines(fields).map((line) => `${line.sign} ${line.text}`)).toEqual(['− autonomy: steady', '+ autonomy: autonomous', '+ name: Juniper'])
  })

  test('redacted and expired records carry no text', () => {
    const redacted = parseChange({ change: { id: 'chg_4', unavailable: 'redacted', detail: { hunks: [{ kind: 'add', text: 'secret' }] } } })
    expect(redacted.unavailable).toBe('redacted')
    expect(changeLines(redacted)).toEqual([])
    expect(parseChange({ change: { id: 'chg_5', redaction: 'forgotten' } }).unavailable).toBe('redacted')
    expect(parseChange({})).toBeNull()
  })
})

describe('R10 loading', () => {
  const query = { companion_id: 'juniper', change_id: 'chg_1' }
  test('classifies errors', () => {
    expect(classifyChangeError('method_not_found', false)).toBe('legacy')
    expect(classifyChangeError('unknown_method', true)).toBe('legacy')
    expect(classifyChangeError('not_found', true)).toBe('legacy')
    expect(classifyChangeError('not_found', false)).toBe('expired')
    expect(classifyChangeError('forbidden', false)).toBe('legacy')
    expect(classifyChangeError('internal', false)).toBe('error')
  })

  test('get, for_tool, unsupported and legacy', async () => {
    const calls = []
    const call = (method, params) => {
      calls.push([method, params])
      if (method === 'companion.change.get') return Promise.resolve(ok({ change: { id: 'chg_1', target: 'soul', op: 'append', detail: { hunks: [{ kind: 'add', text: 'hi' }] } } }))
      return Promise.resolve(err('not_found'))
    }
    expect((await fetchChange(call, query)).state).toBe('ready')
    expect(calls[0]).toEqual(['companion.change.get', { companion_id: 'juniper', change_id: 'chg_1' }])
    const byTool = await fetchChange(call, { companion_id: 'juniper', workspace_id: 'verde-companions', thread_id: 't', tool_call_id: 'call_1' })
    expect(byTool).toEqual({ state: 'legacy' })
    expect(calls[1]).toEqual(['companion.change.for_tool', { companion_id: 'juniper', workspace_id: 'verde-companions', thread_id: 't', tool_call_id: 'call_1' }])
    expect(await fetchChange(call, { companion_id: 'juniper' })).toEqual({ state: 'legacy' })
    expect(calls.length).toBe(2)
    expect(await fetchChange(() => Promise.resolve(err('method_not_found')), query)).toEqual({ state: 'legacy' })
    expect(await fetchChange(() => Promise.resolve(err('not_found')), query)).toEqual({ state: 'unavailable', change: null, reason: 'expired' })
    const redacted = await fetchChange(() => Promise.resolve(ok({ change: { id: 'chg_1', unavailable: 'redacted' } })), query)
    expect(redacted.state).toBe('unavailable')
    expect(redacted.reason).toBe('redacted')
    expect(await fetchChange(() => Promise.resolve(err('internal')), query)).toEqual({ state: 'error', message: 'boom internal' })
    expect((await fetchChange(() => Promise.reject(new Error('offline')), query)).state).toBe('error')
  })

  test('cache keeps settled results by id and retries errors', async () => {
    let count = 0
    let fail = true
    const call = () => {
      count += 1
      return Promise.resolve(fail ? err('internal') : ok({ change: { id: 'chg_1', detail: {} } }))
    }
    const cache = createChangeCache(call)
    expect((await cache.load(query)).state).toBe('error')
    fail = false
    expect((await cache.load(query)).state).toBe('ready')
    await cache.load(query)
    expect(count).toBe(2)
    cache.forgetCompanion('juniper')
    await cache.load(query)
    expect(count).toBe(3)
  })
})

describe('R10 legacy', () => {
  test('requested change lists the call input, without tokens', () => {
    expect(LEGACY_TEXT).toBe("Details weren't recorded for this change (it happened before Verde kept change history).")
    const lines = requestedChange(row('update_soul', { caller_token: 'secret', append: 'Be a teammate', mode: 'append', n: 2 }, { ok: true }))
    expect(lines).toEqual([{ name: 'append', value: 'Be a teammate' }, { name: 'mode', value: 'append' }, { name: 'n', value: '2' }])
    expect(requestedChange({ body: 'Output:\nnothing' })).toEqual([])
  })
})
