import { describe, expect, test } from 'bun:test'
import {
  chatChoices, deleteRule, fetchCommitments, fetchRules, isRulesUnsupported, parseCommitments, parseRule, parseRules, ruleChipFromMessage,
  ruleFlags, ruleTextError, scopeLabel, sourceLabel, splitCommitments, updateCommitment, upsertParams, upsertRule,
} from './companion_rules'

const ok = (result) => ({ id: 1, ok: true, result })
const err = (code) => ({ id: 1, error: { code, message: code } })
const lookup = {
  workspaceLabel: (id) => ({ ws_rt: 'Richetech' })[id] ?? null,
  threadTitle: (ws, id) => (ws === 'ws_rt' && id === 't1' ? 'Release prep' : null),
}
const wire = (extra = {}) => ({
  id: 'rule_0123456789abcdef', companion_id: 'juniper', scope: 'workspace', workspace_id: 'ws_rt', text: 'manual checks only',
  manual_only: true, no_watch: false, no_link: true, source: { workspace_id: 'verde-companions', thread_id: 'ct', message_id: 'm9' },
  created_by: 'companion', created_at_ms: 10, updated_at_ms: 20, scope_label: 'Richetech', ...extra,
})

describe('R9 rules wire', () => {
  test('rules parse with safe defaults', () => {
    const [rule] = parseRules({ rules: [wire(), { text: 'no id' }] })
    expect(rule).toMatchObject({ id: 'rule_0123456789abcdef', scope: 'workspace', workspace_id: 'ws_rt', thread_id: null, manual_only: true, no_watch: false, no_link: true })
    expect(rule.source).toEqual({ workspace_id: 'verde-companions', thread_id: 'ct', message_id: 'm9' })
    expect(parseRules({}).length).toBe(0)
    expect(parseRule({ id: 'r', scope: 'weird' }).scope).toBe('global')
  })

  test('scope labels resolve from loaded ids, then the daemon label, then ids', () => {
    expect(scopeLabel({ scope: 'global' }, lookup)).toBe('Everywhere')
    expect(scopeLabel({ scope: 'workspace', workspace_id: 'ws_rt' }, lookup)).toBe('Richetech')
    expect(scopeLabel({ scope: 'workspace', workspace_id: 'ws_x', scope_label: 'Other' }, lookup)).toBe('Other')
    expect(scopeLabel({ scope: 'workspace', workspace_id: 'ws_x' }, lookup)).toBe('ws_x')
    expect(scopeLabel({ scope: 'thread', workspace_id: 'ws_rt', thread_id: 't1' }, lookup)).toBe('Release prep')
    expect(scopeLabel({ scope: 'thread', workspace_id: 'ws_rt', thread_id: 't2', scope_label: 'Richetech › Old' }, lookup)).toBe('Richetech › Old')
  })

  test('flags, validation, source and upsert params', () => {
    expect(ruleFlags({ manual_only: true, no_watch: true, no_link: true })).toEqual(['Manual only', 'No watch', 'No Crew link'])
    expect(ruleFlags({ manual_only: false, no_watch: false, no_link: false })).toEqual([])
    expect(ruleTextError('  ')).not.toBeNull()
    expect(ruleTextError('x'.repeat(501))).not.toBeNull()
    expect(ruleTextError('a\nb')).not.toBeNull()
    expect(ruleTextError('fine')).toBeNull()
    expect(sourceLabel(parseRule(wire()), '3m ago')).toBe('from your message · 3m ago')
    expect(sourceLabel(parseRule(wire({ source: {}, created_by: 'user' })), '')).toBe('added by you')
    const draft = { scope: 'global', workspace_id: 'ws_rt', thread_id: 't1', text: ' hi ', manual_only: false, no_watch: true, no_link: false }
    expect(upsertParams('juniper', draft)).toEqual({ companion_id: 'juniper', scope: 'global', text: 'hi', manual_only: false, no_watch: true, no_link: false })
    expect(upsertParams('juniper', { ...draft, id: 'r1', scope: 'thread' })).toMatchObject({ id: 'r1', workspace_id: 'ws_rt', thread_id: 't1' })
    expect(upsertParams('juniper', { ...draft, scope: 'workspace' })).not.toHaveProperty('thread_id')
  })

  test('RPC wrappers: unsupported codes hide, errors surface', async () => {
    for (const code of ['method_not_found', 'unknown_method', 'forbidden']) {
      expect(isRulesUnsupported(err(code))).toBe(true)
      expect(await fetchRules(async () => err(code), 'j')).toEqual({ status: 'unsupported' })
    }
    expect((await fetchRules(async () => err('internal'), 'j')).status).toBe('error')
    const seen = []
    const call = async (method, params) => { seen.push([method, params]); return ok(method === 'companion.rule.upsert' ? { rule: wire(), created: true } : { rules: [wire()], commitments: [] }) }
    expect((await fetchRules(call, 'j')).value.length).toBe(1)
    expect((await upsertRule(call, 'j', { scope: 'global', text: 'x', manual_only: false, no_watch: false, no_link: false })).id).toBe('rule_0123456789abcdef')
    await deleteRule(call, 'j', 'r1')
    await fetchCommitments(call, 'j')
    await updateCommitment(call, 'j', 'c1', { status: 'done' })
    expect(seen.map(([method]) => method)).toEqual(['companion.rule.list', 'companion.rule.upsert', 'companion.rule.delete', 'companion.commitment.list', 'companion.commitment.update'])
    expect(seen[3][1]).toEqual({ companion_id: 'j', include_resolved: true })
    expect(seen[4][1]).toEqual({ companion_id: 'j', id: 'c1', status: 'done' })
    await expect(deleteRule(async () => err('not_found'), 'j', 'r')).rejects.toThrow('not_found')
  })
})

describe('R9 commitments', () => {
  test('parse and split open / resolved', () => {
    const rows = parseCommitments({ commitments: [
      { id: 'c1', text: 'old', status: 'open', created_at_ms: 1 },
      { id: 'c2', text: 'new', status: 'open', created_at_ms: 5 },
      { id: 'c3', text: 'did', status: 'done', created_at_ms: 2, resolved_at_ms: 9 },
      { id: 'c4', text: 'drop', status: 'dropped', created_at_ms: 3, resolved_at_ms: 4 },
      { id: 'c5', text: 'odd', status: 'weird' },
      { text: 'no id' },
    ] })
    expect(rows.length).toBe(5)
    expect(rows[4].status).toBe('open')
    const { open, resolved } = splitCommitments(rows)
    expect(open.map((row) => row.id)).toEqual(['c2', 'c1', 'c5'])
    expect(resolved.map((row) => row.id)).toEqual(['c3', 'c4'])
  })
})

describe('R9 inline rule chips', () => {
  const row = (author, input, output, status = 'completed') =>
    ({ role: 'system', author, tool_call_status: status, body: `Input:\n${JSON.stringify(input)}\n\nOutput:\n${JSON.stringify(output)}` })

  test('add_rule / update_rule / remove_rule become chips with scope and text', () => {
    const add = ruleChipFromMessage(row('mcp__verde__add_rule', { scope: 'workspace', workspace_id: 'ws_rt', text: 'manual checks only' }, { rule: wire(), created: true }), lookup)
    expect(add).toEqual({ kind: 'saved', rule_id: 'rule_0123456789abcdef', label: '📌 Rule saved · Richetech — manual checks only' })
    const update = ruleChipFromMessage(row('verde.update_rule', { id: 'rule_0123456789abcdef', text: 'changed' }, { rule: wire({ scope: 'global', workspace_id: null, text: 'changed' }) }), lookup)
    expect(update.label).toBe('📌 Rule updated · Everywhere — changed')
    const known = (id) => (id === 'rule_0123456789abcdef' ? parseRule(wire({ scope: 'thread', thread_id: 't1' })) : null)
    const remove = ruleChipFromMessage(row('verde: remove_rule', { id: 'rule_0123456789abcdef' }, { deleted: true }), lookup, known)
    expect(remove).toEqual({ kind: 'removed', rule_id: 'rule_0123456789abcdef', label: '📌 Rule removed · Release prep — manual checks only' })
    expect(ruleChipFromMessage(row('remove_rule', { id: 'rule_x' }, { deleted: true }), lookup).label).toBe('📌 Rule removed')
    // A newer daemon's result names the removed rule, even when nothing else knows it.
    const named = ruleChipFromMessage(row('remove_rule', { id: 'rule_y' }, { deleted: true, removed: { id: 'rule_y', scope: 'workspace', workspace_id: 'ws_gone', text: 'no crew links', scope_label: 'Old project' } }), lookup)
    expect(named).toEqual({ kind: 'removed', rule_id: 'rule_y', label: '📌 Rule removed · Old project — no crew links' })
  })

  test('failed or unrelated rows get no chip', () => {
    expect(ruleChipFromMessage(row('add_rule', { scope: 'global', text: 'x' }, {}, 'failed'), lookup)).toBeNull()
    expect(ruleChipFromMessage(row('remove_rule', { id: 'r' }, { deleted: false }), lookup)).toBeNull()
    expect(ruleChipFromMessage(row('Ran command', { cmd: 'echo add_rules' }, {}), lookup)).toBeNull()
    expect(ruleChipFromMessage(row('verde.remember', { text: 'x' }, {}), lookup)).toBeNull()
    expect(ruleChipFromMessage({ role: 'assistant', author: 'add_rule', body: '' }, lookup)).toBeNull()
    // Input without a parsable Output still yields a chip from the input.
    expect(ruleChipFromMessage({ role: 'system', author: 'add_rule', body: 'Input:\n{"scope":"global","text":"be brief"}' }, lookup).label)
      .toBe('📌 Rule saved · Everywhere — be brief')
  })
})

describe('R9 chat picker', () => {
  const workspaces = [
    { workspace_id: 'verde-companions', label: 'Companions', threads: [{ local_thread_id: 'ct', title: 'Juniper', last_activity_at: 99 }] },
    { workspace_id: 'ws_rt', label: 'Richetech', threads: [
      { local_thread_id: 't1', title: 'Release prep', last_activity_at: 5 },
      { local_thread_id: 't2', title: 'Android build', last_activity_at: 9 },
      { local_thread_id: 't3', title: 'Old', archived: true, last_activity_at: 50 },
      { local_thread_id: 'subagent:t2:1', title: 'helper', last_activity_at: 60 },
    ] },
    { workspace_id: 'ws_other', label: 'Other', threads: [{ local_thread_id: 'o1', title: 'Docs', last_activity_at: 7 }] },
  ]
  const crew = [{ workspace_id: 'ws_other', thread_id: 'o1', title: 'Docs (crew)' }, { workspace_id: 'verde-companions', thread_id: 'ct', title: 'x' }]
  const base = { crew, workspaces, exclude_workspace_id: 'verde-companions' }

  test('crew first, then recent chats in the chosen workspace; archived, subagents and Companions skipped', () => {
    const rows = chatChoices({ ...base, workspace_id: 'ws_rt', query: '' })
    expect(rows.map((row) => [row.thread_id, row.crew])).toEqual([['o1', true], ['t2', false], ['t1', false]])
    expect(rows[0]).toMatchObject({ title: 'Docs', where: 'Other' })
  })

  test('every workspace without a choice; the query matches title or workspace; no duplicates', () => {
    expect(chatChoices({ ...base, workspace_id: null, query: '' }).map((row) => row.thread_id)).toEqual(['o1', 't2', 't1'])
    expect(chatChoices({ ...base, workspace_id: null, query: 'ANDROID' }).map((row) => row.thread_id)).toEqual(['t2'])
    expect(chatChoices({ ...base, workspace_id: null, query: 'richetech' }).map((row) => row.thread_id)).toEqual(['t2', 't1'])
    expect(chatChoices({ ...base, workspace_id: null, query: '', limit: 2 }).length).toBe(2)
  })
})
