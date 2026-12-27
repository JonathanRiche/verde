/// Companions v2, Revision R10: what exactly a self-change chip changed.
///
/// Every self-modifying companion tool (`update_soul`, `update_user`,
/// `remember`, `forget`, `update_profile`, `set_autonomy`, `set_scope`,
/// `add_rule`/`update_rule`/`remove_rule`) records its change at event time;
/// the tool result carries `change_id`. Tapping the chip loads that record
/// (`companion.change.get`), or for results that predate `change_id`, looks it
/// up by tool call (`companion.change.for_tool`). Older daemons and pre-R10
/// events show an honest legacy note plus the call's own input, never a
/// reconstructed diff. Pure helpers plus an injected `call`, so it is all
/// unit-testable without a daemon.

import { unwrapResult } from './live'
import type { RpcEnvelope } from './types'

type Call = (method: string, params: unknown) => Promise<RpcEnvelope>

const text = (value: unknown): string => (typeof value === 'string' ? value : '')
const num = (value: unknown): number => (typeof value === 'number' && Number.isFinite(value) ? value : 0)
const record = (value: unknown): Record<string, unknown> =>
  value && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : {}

export const LEGACY_TEXT = "Details weren't recorded for this change (it happened before Verde kept change history)."
export const REDACTED_TEXT = 'This was later forgotten, so its text is no longer shown.'
export const FORGET_TEXT = "Forgotten text isn't shown again."
export const EXPIRED_TEXT = 'This change is too old to show; Verde only keeps the most recent changes.'

// ---- Tool rows ---------------------------------------------------------------------

/// Parses JSON, unwrapping an MCP `{content:[{type:"text", text:"<json>"}]}`
/// envelope (the first text item that parses as an object).
function parseSection(raw: string | undefined): Record<string, unknown> {
  if (!raw) return {}
  let value: unknown
  try { value = JSON.parse(raw.trim()) } catch { return {} }
  const root = record(value)
  const content = Array.isArray(root.content) ? root.content : null
  if (content) {
    for (const item of content) {
      const body = text(record(item).text)
      if (!body) continue
      try {
        const inner = record(JSON.parse(body))
        if (Object.keys(inner).length) return { ...root, ...inner }
      } catch { /* plain text content */ }
    }
  }
  return root
}

/// The JSON objects after `Input:` and `Output:` in a tool row body.
export function toolSections(body: string): { input: Record<string, unknown>; output: Record<string, unknown> } {
  const match = /^\s*Input:\s*\n([\s\S]*?)(?:\n\s*Output:\s*\n([\s\S]*))?$/.exec(body)
  if (match) return { input: parseSection(match[1]), output: parseSection(match[2]) }
  return { input: parseSection(body), output: {} }
}

/// True when Verde refused a finished call (`{"ok":false,"error":...}`): nothing changed.
export function toolRefused(message: { body: string }): boolean {
  const { output } = toolSections(message.body)
  return output.ok === false || Boolean(output.error)
}

const CHANGE_ID = /\\?"change_id\\?"\s*:\s*\\?"([A-Za-z0-9_-]{1,64})\\?"/

/// The `change_id` a self-tool result carries (top level, nested in MCP text
/// content, or anywhere in an unparsable body); '' when it has none.
export function changeIdFromMessage(message: { body: string }): string {
  const { output } = toolSections(message.body)
  const direct = text(output.change_id) || text(record(output.result).change_id)
  if (direct) return direct
  const outputStart = message.body.search(/\n\s*Output:\s*\n/)
  if (outputStart < 0 && /^\s*Input:\s*\n/.test(message.body)) return ''
  const tail = outputStart >= 0 ? message.body.slice(outputStart) : message.body
  return CHANGE_ID.exec(tail)?.[1] ?? ''
}

// ---- Self-change chips without an earlier R5/R9 chip ---------------------------------

export type ExtraChipKind = 'forget' | 'autonomy' | 'scope' | 'skill'

const EXTRA_TOOLS: ReadonlyArray<[string, ExtraChipKind]> = [
  ['forget', 'forget'],
  ['set_autonomy', 'autonomy'],
  ['set_scope', 'scope'],
  ['create_skill', 'skill'],
  ['update_skill', 'skill'],
  ['remove_skill', 'skill'],
]

/// `forget` / `set_autonomy` / `set_scope` / skill calls → their chip. Failed calls get none.
export function extraChangeChip(message: { role: string; author: string; body: string; tool_call_status?: string | null }):
  { kind: ExtraChipKind; label: string } | null {
  if (message.role !== 'system' || message.tool_call_status === 'failed') return null
  const header = `${message.author}\n${message.body.slice(0, 240)}`.toLowerCase()
  const tool = EXTRA_TOOLS.find(([name]) => new RegExp(`(^|[^a-z])${name}(?![a-z_])`).test(header))
  if (!tool) return null
  const { input, output } = toolSections(message.body)
  if (output.error || output.ok === false) return null
  const [name, kind] = tool
  if (kind === 'forget') {
    const what = text(output.text) || text(input.text) || text(input.topic) || text(output.topic)
    return { kind, label: what ? `🧹 Forgot: ${what}` : '🧹 Forgot a note' }
  }
  if (kind === 'autonomy') {
    const level = text(output.autonomy) || text(input.autonomy) || text(input.level)
    return { kind, label: level ? `✏️ Autonomy set to ${level.charAt(0).toUpperCase()}${level.slice(1)}` : '✏️ Changed autonomy' }
  }
  if (kind === 'skill') {
    const verb = name === 'create_skill' ? 'Created' : name === 'update_skill' ? 'Updated' : 'Removed'
    const skill = text(record(output.result).name) || text(output.name) || text(input.name)
    return { kind, label: skill ? `${verb} skill: ${skill}` : `${verb} a skill` }
  }
  return { kind, label: '✏️ Changed where it works' }
}

// ---- Change records ----------------------------------------------------------------

export type HunkKind = 'add' | 'remove' | 'context'

export interface ChangeRecord {
  id: string
  tool: string
  target: string
  op: string
  created_at_ms: number
  /// The daemon's one-line summary ("Added 3 lines to SOUL.md"); '' if absent.
  summary: string
  /// Field changes still waiting for the user's approval.
  pending: boolean
  hunks: Array<{ kind: HunkKind; text: string }>
  fields: Array<{ name: string; before: string | null; after: string | null }>
  truncated: boolean
  unavailable: 'redacted' | 'expired' | null
}

const fieldValue = (value: unknown): string | null =>
  value === undefined || value === null ? null : typeof value === 'string' ? value : JSON.stringify(value)

/// `{change:{…}}` (or the bare change) → a record; null when it has no id.
export function parseChange(result: unknown): ChangeRecord | null {
  const root = record(result)
  const row = Object.keys(record(root.change)).length ? record(root.change) : root
  const id = text(row.id)
  if (!id) return null
  let detail: unknown = row.detail ?? row.detail_json
  if (typeof detail === 'string') {
    try { detail = JSON.parse(detail) } catch { detail = {} }
  }
  const body = record(detail)
  const hunks = (Array.isArray(body.hunks) ? body.hunks : []).flatMap((raw) => {
    const hunk = record(raw)
    const kind: HunkKind = hunk.kind === 'add' || hunk.kind === 'remove' ? hunk.kind : 'context'
    return text(hunk.text).split('\n').map((line) => ({ kind, text: line }))
  })
  const fields = (Array.isArray(body.fields) ? body.fields : []).map((raw) => {
    const field = record(raw)
    return { name: text(field.name), before: fieldValue(field.before), after: fieldValue(field.after) }
  }).filter((field) => field.name)
  const unavailable = row.unavailable === 'redacted' || row.unavailable === 'expired' ? row.unavailable
    : row.redacted_at_ms || row.redaction ? 'redacted' : null
  return {
    id,
    tool: text(row.tool),
    target: text(row.target),
    op: text(row.op),
    created_at_ms: num(row.created_at_ms),
    summary: text(row.summary),
    pending: body.state === 'pending',
    hunks: unavailable ? [] : hunks,
    fields: unavailable ? [] : fields,
    truncated: body.truncated === true,
    unavailable,
  }
}

export interface ChangeLine {
  kind: HunkKind
  /// '+', '−' (U+2212) or ' '.
  sign: string
  text: string
}

const SIGN: Record<HunkKind, string> = { add: '+', remove: '−', context: ' ' }

/// The lines to draw: file hunks as-is (a replacement arrives as remove+add),
/// fields as a "− name: before" / "+ name: after" pair.
export function changeLines(change: Pick<ChangeRecord, 'hunks' | 'fields'>): ChangeLine[] {
  const lines: ChangeLine[] = change.hunks.map((hunk) => ({ kind: hunk.kind, sign: SIGN[hunk.kind], text: hunk.text }))
  for (const field of change.fields) {
    if (field.before !== null) lines.push({ kind: 'remove', sign: SIGN.remove, text: `${field.name}: ${field.before}` })
    if (field.after !== null) lines.push({ kind: 'add', sign: SIGN.add, text: `${field.name}: ${field.after}` })
  }
  return lines
}

/// Plain text for copying the whole change ("+ line" / "− line").
export const changeCopyText = (lines: readonly ChangeLine[]) => lines.map((line) => `${line.sign} ${line.text}`).join('\n')

const TARGET_LABEL: Record<string, string> = {
  soul: 'Personality', user: 'What it knows about you', memory: 'Memory', journal: 'Journal',
  profile: 'Profile', autonomy: 'Autonomy', scope: 'Where it works', rule: 'Rule', skill: 'Skill',
}
const OP_LABEL: Record<string, string> = {
  append: 'added to', replace: 'rewritten', add: 'added', remove: 'removed', update: 'updated',
}

/// The daemon's summary, else "Personality · added to" from target and op.
export function changeTitle(change: Pick<ChangeRecord, 'target' | 'op' | 'tool'> & { summary?: string }): string {
  if (change.summary) return change.summary
  const what = TARGET_LABEL[change.target] ?? (change.target || change.tool || 'Change')
  const how = OP_LABEL[change.op] ?? change.op
  return how ? `${what} · ${how}` : what
}

// ---- Legacy: the call's own input ----------------------------------------------------

const SKIP_INPUT = new Set(['caller_token', 'companion_id'])

/// The tool call's own input, as "Requested change" lines, for events that
/// have no record. Never a diff: just what the companion asked for.
export function requestedChange(message: { body: string }): Array<{ name: string; value: string }> {
  const { input } = toolSections(message.body)
  const out: Array<{ name: string; value: string }> = []
  for (const [name, raw] of Object.entries(input)) {
    if (SKIP_INPUT.has(name) || raw === null || raw === undefined || raw === '') continue
    const value = typeof raw === 'string' ? raw : JSON.stringify(raw)
    out.push({ name, value: value.length > 4000 ? `${value.slice(0, 4000)}…` : value })
  }
  return out
}

// ---- Loading -----------------------------------------------------------------------

export type ChangeState =
  | { state: 'loading' }
  | { state: 'ready'; change: ChangeRecord }
  | { state: 'unavailable'; change: ChangeRecord | null; reason: 'redacted' | 'expired' }
  | { state: 'legacy' }
  | { state: 'error'; message: string }

export interface ChangeQuery {
  companion_id: string
  change_id?: string
  workspace_id?: string
  thread_id?: string
  tool_call_id?: string | null
}

const UNSUPPORTED = new Set(['method_not_found', 'unknown_method', 'forbidden'])

/// How a failed lookup reads: an unknown method (older daemon) and an unknown
/// tool call (pre-R10 event) are legacy; an unknown change id is expired
/// (rows past the daemon's retention are deleted).
export function classifyChangeError(code: string, byTool: boolean): 'legacy' | 'expired' | 'error' {
  if (UNSUPPORTED.has(code)) return 'legacy'
  if (code === 'not_found') return byTool ? 'legacy' : 'expired'
  return 'error'
}

export async function fetchChange(call: Call, query: ChangeQuery): Promise<ChangeState> {
  const byTool = !query.change_id
  if (byTool && !(query.tool_call_id && query.workspace_id && query.thread_id)) return { state: 'legacy' }
  const [method, params] = byTool
    ? ['companion.change.for_tool', { companion_id: query.companion_id, workspace_id: query.workspace_id, thread_id: query.thread_id, tool_call_id: query.tool_call_id }]
    : ['companion.change.get', { companion_id: query.companion_id, change_id: query.change_id }]
  try {
    const response = await call(method, params)
    if (response.error || response.ok === false) {
      const kind = classifyChangeError(response.error?.code ?? '', byTool)
      if (kind === 'legacy') return { state: 'legacy' }
      if (kind === 'expired') return { state: 'unavailable', change: null, reason: 'expired' }
      return { state: 'error', message: response.error?.message || 'Could not load this change' }
    }
    const result = record(unwrapResult<unknown>(response))
    if (byTool && (result.change === null || result.change === undefined)) return { state: 'legacy' }
    const change = parseChange(result)
    if (!change) return byTool ? { state: 'legacy' } : { state: 'error', message: 'Could not read this change' }
    if (change.unavailable) return { state: 'unavailable', change, reason: change.unavailable }
    return { state: 'ready', change }
  } catch (error) {
    return { state: 'error', message: error instanceof Error ? error.message : 'Could not load this change' }
  }
}

export const changeCacheKey = (query: ChangeQuery) => query.change_id
  ? `${query.companion_id}\u0000id\u0000${query.change_id}`
  : `${query.companion_id}\u0000tool\u0000${query.workspace_id ?? ''}\u0000${query.thread_id ?? ''}\u0000${query.tool_call_id ?? ''}`

/// Caches settled lookups by change id (or tool call); errors are dropped so
/// Retry asks again. Records are immutable, so a hit never goes stale, except
/// that a later forget can redact it: `forget` clears the companion's entries.
export function createChangeCache(call: Call) {
  const entries = new Map<string, Promise<ChangeState>>()
  return {
    load(query: ChangeQuery): Promise<ChangeState> {
      const key = changeCacheKey(query)
      const hit = entries.get(key)
      if (hit) return hit
      const pending = fetchChange(call, query).then((result) => {
        if (result.state === 'error') entries.delete(key)
        return result
      })
      entries.set(key, pending)
      return pending
    },
    forgetCompanion(companion_id: string) {
      for (const key of [...entries.keys()]) if (key.startsWith(`${companion_id}\u0000`)) entries.delete(key)
    },
    get size() { return entries.size },
  }
}
