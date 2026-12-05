/// Companions v2, Revision R9: standing rules (R9.1) and commitments (R9.3).
/// Wire parsing, scope labels, the inline "📌 Rule saved" chips and thin RPC
/// wrappers that take an injected `call`, so everything is unit-testable
/// without a daemon.
///
/// The methods are optional: a daemon that answers `method_not_found` /
/// `unknown_method` (older daemon) or `forbidden` (pairing without access)
/// yields `unsupported`, and the panel hides the sections instead of showing
/// an error.

import { unwrapResult } from './live'
import type { RpcEnvelope } from './types'

type Call = (method: string, params: unknown) => Promise<RpcEnvelope>

const UNSUPPORTED = new Set(['method_not_found', 'unknown_method', 'forbidden'])
const text = (value: unknown): string => (typeof value === 'string' ? value : '')
const num = (value: unknown): number => (typeof value === 'number' && Number.isFinite(value) ? value : 0)
const record = (value: unknown): Record<string, unknown> =>
  value && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : {}
const optional = (value: unknown): string | null => text(value) || null

/// True when the rules/commitments RPCs are unavailable here (hide, no banner).
export const isRulesUnsupported = (response: RpcEnvelope): boolean => UNSUPPORTED.has(response.error?.code ?? '')

export type RulesRead<T> = { status: 'ok'; value: T } | { status: 'unsupported' } | { status: 'error'; message: string }

async function read<T>(call: Call, method: string, params: unknown, parse: (result: unknown) => T): Promise<RulesRead<T>> {
  try {
    const response = await call(method, params)
    if (isRulesUnsupported(response)) return { status: 'unsupported' }
    if (response.error || response.ok === false) return { status: 'error', message: response.error?.message ?? 'Request failed' }
    return { status: 'ok', value: parse(unwrapResult<unknown>(response)) }
  } catch (error) {
    return { status: 'error', message: error instanceof Error ? error.message : 'Request failed' }
  }
}

async function write(call: Call, method: string, params: unknown, fallback: string): Promise<unknown> {
  const response = await call(method, params)
  if (isRulesUnsupported(response)) throw new Error('This needs a newer Verde. Update the app and try again.')
  if (response.error || response.ok === false) throw new Error(response.error?.message ?? fallback)
  return unwrapResult<unknown>(response)
}

// ---- Rules ------------------------------------------------------------------------

export type RuleScope = 'global' | 'workspace' | 'thread'

export interface Rule {
  id: string
  companion_id: string
  scope: RuleScope
  workspace_id: string | null
  thread_id: string | null
  text: string
  manual_only: boolean
  no_watch: boolean
  no_link: boolean
  source: { workspace_id: string | null; thread_id: string | null; message_id: string | null }
  created_by: string
  created_at_ms: number
  updated_at_ms: number
  /// The daemon's resolved label (fallback when the web can't resolve ids).
  scope_label: string
}

export const RULE_TEXT_MAX_BYTES = 500

const SCOPES: readonly RuleScope[] = ['global', 'workspace', 'thread']

export function parseRule(raw: unknown): Rule | null {
  const row = record(raw)
  const id = text(row.id)
  if (!id) return null
  const scope = SCOPES.includes(row.scope as RuleScope) ? (row.scope as RuleScope) : 'global'
  const source = record(row.source)
  return {
    id,
    companion_id: text(row.companion_id),
    scope,
    workspace_id: optional(row.workspace_id),
    thread_id: optional(row.thread_id),
    text: text(row.text),
    manual_only: row.manual_only === true,
    no_watch: row.no_watch === true,
    no_link: row.no_link === true,
    source: {
      workspace_id: optional(source.workspace_id) ?? optional(row.source_workspace_id),
      thread_id: optional(source.thread_id) ?? optional(row.source_thread_id),
      message_id: optional(source.message_id) ?? optional(row.source_message_id),
    },
    created_by: text(row.created_by) || 'user',
    created_at_ms: num(row.created_at_ms),
    updated_at_ms: num(row.updated_at_ms),
    scope_label: text(row.scope_label),
  }
}

export function parseRules(result: unknown): Rule[] {
  const rows = Array.isArray(record(result).rules) ? (record(result).rules as unknown[]) : []
  return rows.map(parseRule).filter((row): row is Rule => row !== null)
}

/// How the web resolves ids to names (loaded workspaces and threads).
export interface ScopeLookup {
  workspaceLabel: (workspace_id: string) => string | null | undefined
  threadTitle: (workspace_id: string, thread_id: string) => string | null | undefined
}

/// "Everywhere", the workspace label, or the chat title; the daemon's label,
/// then the raw id, when the web hasn't loaded them.
export function scopeLabel(
  rule: Pick<Rule, 'scope' | 'workspace_id' | 'thread_id'> & { scope_label?: string },
  lookup: ScopeLookup,
): string {
  if (rule.scope === 'global') return 'Everywhere'
  if (rule.scope === 'workspace') {
    return (rule.workspace_id && lookup.workspaceLabel(rule.workspace_id)) || rule.scope_label || rule.workspace_id || 'A workspace'
  }
  const title = rule.workspace_id && rule.thread_id ? lookup.threadTitle(rule.workspace_id, rule.thread_id) : null
  return title || rule.scope_label || rule.thread_id || 'A chat'
}

/// The flag pills, in display order. `manual_only` implies no watch, but the
/// stored flags are shown as set.
export function ruleFlags(rule: Pick<Rule, 'manual_only' | 'no_watch' | 'no_link'>): string[] {
  const out: string[] = []
  if (rule.manual_only) out.push('Manual only')
  if (rule.no_watch) out.push('No watch')
  if (rule.no_link) out.push('No Crew link')
  return out
}

/// Client-side validation matching the daemon (≤ 500 bytes, no control chars).
export function ruleTextError(value: string): string | null {
  const trimmed = value.trim()
  if (!trimmed) return 'Write the rule first.'
  if (new TextEncoder().encode(trimmed).length > RULE_TEXT_MAX_BYTES) return 'Too long: rules are capped at 500 bytes.'
  // eslint-disable-next-line no-control-regex
  if (/[\u0000-\u001f\u007f]/.test(trimmed)) return 'Rules are a single line without control characters.'
  return null
}

export interface RuleDraft {
  id?: string
  scope: RuleScope
  workspace_id?: string | null
  thread_id?: string | null
  text: string
  manual_only: boolean
  no_watch: boolean
  no_link: boolean
}

/// `companion.rule.upsert` params; ids only for the scopes that need them.
export function upsertParams(companion_id: string, draft: RuleDraft): Record<string, unknown> {
  const params: Record<string, unknown> = {
    companion_id,
    scope: draft.scope,
    text: draft.text.trim(),
    manual_only: draft.manual_only,
    no_watch: draft.no_watch,
    no_link: draft.no_link,
  }
  if (draft.id) params.id = draft.id
  if (draft.scope !== 'global' && draft.workspace_id) params.workspace_id = draft.workspace_id
  if (draft.scope === 'thread' && draft.thread_id) params.thread_id = draft.thread_id
  return params
}

export const fetchRules = (call: Call, companion_id: string) =>
  read(call, 'companion.rule.list', { companion_id }, parseRules)
export const upsertRule = async (call: Call, companion_id: string, draft: RuleDraft): Promise<Rule | null> =>
  parseRule(record(await write(call, 'companion.rule.upsert', upsertParams(companion_id, draft), 'Could not save the rule')).rule)
export const deleteRule = (call: Call, companion_id: string, id: string) =>
  write(call, 'companion.rule.delete', { companion_id, id }, 'Could not delete the rule')

// ---- Commitments ------------------------------------------------------------------

export type CommitmentStatus = 'open' | 'done' | 'dropped'

export interface Commitment {
  id: string
  companion_id: string
  text: string
  workspace_id: string | null
  thread_id: string | null
  status: CommitmentStatus
  source_message_id: string | null
  created_at_ms: number
  updated_at_ms: number
  resolved_at_ms: number
}

const STATUSES: readonly CommitmentStatus[] = ['open', 'done', 'dropped']

export function parseCommitments(result: unknown): Commitment[] {
  const rows = Array.isArray(record(result).commitments) ? (record(result).commitments as unknown[]) : []
  const out: Commitment[] = []
  for (const raw of rows) {
    const row = record(raw)
    const id = text(row.id)
    if (!id) continue
    out.push({
      id,
      companion_id: text(row.companion_id),
      text: text(row.text),
      workspace_id: optional(row.workspace_id),
      thread_id: optional(row.thread_id),
      status: STATUSES.includes(row.status as CommitmentStatus) ? (row.status as CommitmentStatus) : 'open',
      source_message_id: optional(row.source_message_id),
      created_at_ms: num(row.created_at_ms),
      updated_at_ms: num(row.updated_at_ms),
      resolved_at_ms: num(row.resolved_at_ms),
    })
  }
  return out
}

/// Open items newest first; resolved items most recently resolved first.
export function splitCommitments(rows: readonly Commitment[]): { open: Commitment[]; resolved: Commitment[] } {
  const open = rows.filter((row) => row.status === 'open').sort((a, b) => b.created_at_ms - a.created_at_ms)
  const resolved = rows.filter((row) => row.status !== 'open')
    .sort((a, b) => (b.resolved_at_ms || b.updated_at_ms) - (a.resolved_at_ms || a.updated_at_ms))
  return { open, resolved }
}

export const fetchCommitments = (call: Call, companion_id: string) =>
  read(call, 'companion.commitment.list', { companion_id, include_resolved: true }, parseCommitments)
export const updateCommitment = (call: Call, companion_id: string, id: string, patch: { status?: CommitmentStatus; text?: string }) =>
  write(call, 'companion.commitment.update', { companion_id, id, ...patch }, 'Could not update the commitment')

// ---- Inline chips -----------------------------------------------------------------

export type RuleChipKind = 'saved' | 'updated' | 'removed'

export interface RuleChip {
  kind: RuleChipKind
  rule_id: string
  /// "📌 Rule saved · <scope label> — <text>"
  label: string
}

const RULE_TOOLS: ReadonlyArray<[string, RuleChipKind]> = [['add_rule', 'saved'], ['update_rule', 'updated'], ['remove_rule', 'removed']]

/// The JSON objects after `Input:` and `Output:` in a tool row body.
function toolSections(body: string): { input: Record<string, unknown>; output: Record<string, unknown> } {
  const parse = (raw: string | undefined) => {
    if (!raw) return {}
    try { return record(JSON.parse(raw.trim())) } catch { return {} }
  }
  const match = /^\s*Input:\s*\n([\s\S]*?)(?:\n\s*Output:\s*\n([\s\S]*))?$/.exec(body)
  if (match) return { input: parse(match[1]), output: parse(match[2]) }
  return { input: parse(body), output: {} }
}

/// An `add_rule` / `update_rule` / `remove_rule` call in the transcript → its
/// chip. Failed calls get none. A removed rule is named from the result's
/// `removed` (newer daemons), else `known` (rules seen earlier this session).
export function ruleChipFromMessage(
  message: { role: string; author: string; body: string; tool_call_status?: string | null },
  lookup: ScopeLookup,
  known: (id: string) => Rule | null | undefined = () => null,
): RuleChip | null {
  if (message.role !== 'system' || message.tool_call_status === 'failed') return null
  const header = `${message.author}\n${message.body.slice(0, 240)}`.toLowerCase()
  const tool = RULE_TOOLS.find(([name]) => new RegExp(`(^|[^a-z])${name}(?![a-z_])`).test(header))
  if (!tool) return null
  const [, kind] = tool
  const { input, output } = toolSections(message.body)
  if (output.error || output.ok === false || (kind === 'removed' && output.deleted === false)) return null
  const removed = record(output.removed)
  const result = parseRule(output.rule) ?? (text(removed.id) ? parseRule({ ...removed }) : null)
  const id = result?.id || text(input.id)
  const prior = id ? known(id) : null
  const merged = {
    scope: result?.scope ?? (SCOPES.includes(input.scope as RuleScope) ? input.scope as RuleScope : prior?.scope ?? 'global'),
    workspace_id: result?.workspace_id ?? optional(input.workspace_id) ?? prior?.workspace_id ?? null,
    thread_id: result?.thread_id ?? optional(input.thread_id) ?? prior?.thread_id ?? null,
    scope_label: result?.scope_label || prior?.scope_label || '',
  }
  const ruleText = result?.text || text(input.text) || prior?.text || ''
  const hasScope = Boolean(result || input.scope || prior)
  const verb = kind === 'saved' ? 'Rule saved' : kind === 'updated' ? 'Rule updated' : 'Rule removed'
  const parts = [`📌 ${verb}`]
  if (hasScope) parts.push(` · ${scopeLabel(merged, lookup)}`)
  if (ruleText) parts.push(` — ${ruleText}`)
  return { kind, rule_id: id, label: parts.join('') }
}

/// "from your message · <time>" when the rule came from a message; "added by
/// you" / "added by companion" otherwise.
export function sourceLabel(rule: Pick<Rule, 'source' | 'created_by'>, time: string): string {
  const who = rule.source.message_id ? 'from your message' : rule.created_by === 'user' ? 'added by you' : 'added by companion'
  return time ? `${who} · ${time}` : who
}

// ---- Chat picker (thread-scoped rules) -----------------------------------------------

export interface ChatChoice {
  workspace_id: string
  thread_id: string
  title: string
  /// Workspace label ('' when unknown).
  where: string
  /// One of the companion's crew chats.
  crew: boolean
}

export const CHAT_CHOICES_MAX = 8

/// What a thread-scoped rule can name: the companion's crew chats first, then
/// recent chats in `workspace_id` (every workspace when null), newest first,
/// filtered by `query` (title or workspace, case-insensitive). The
/// Companions workspace, archived chats and subagent panes are skipped.
export function chatChoices(input: {
  crew: ReadonlyArray<{ workspace_id: string; thread_id: string; title: string }>
  workspaces: ReadonlyArray<{ workspace_id: string; label: string; archived?: boolean; threads?: ReadonlyArray<{ local_thread_id: string; title: string; archived?: boolean; last_activity_at?: number | null }> }>
  workspace_id: string | null
  query: string
  exclude_workspace_id: string
  limit?: number
}): ChatChoice[] {
  const limit = input.limit ?? CHAT_CHOICES_MAX
  const query = input.query.trim().toLowerCase()
  const matches = (title: string, where: string) => !query || title.toLowerCase().includes(query) || where.toLowerCase().includes(query)
  const label = (id: string) => input.workspaces.find((row) => row.workspace_id === id)?.label ?? ''
  const titleOf = (ws: string, thread: string) =>
    input.workspaces.find((row) => row.workspace_id === ws)?.threads?.find((row) => row.local_thread_id === thread)?.title
  const out: ChatChoice[] = []
  const seen = new Set<string>()
  const add = (choice: ChatChoice) => {
    const key = `${choice.workspace_id}\u0000${choice.thread_id}`
    if (seen.has(key) || out.length >= limit) return
    seen.add(key)
    out.push(choice)
  }
  for (const row of input.crew) {
    if (!row.thread_id || row.workspace_id === input.exclude_workspace_id) continue
    const title = titleOf(row.workspace_id, row.thread_id) || row.title || 'Untitled chat'
    const where = label(row.workspace_id)
    if (matches(title, where)) add({ workspace_id: row.workspace_id, thread_id: row.thread_id, title, where, crew: true })
  }
  const recent: Array<ChatChoice & { at: number }> = []
  for (const workspace of input.workspaces) {
    if (workspace.archived || workspace.workspace_id === input.exclude_workspace_id) continue
    if (input.workspace_id && workspace.workspace_id !== input.workspace_id) continue
    for (const thread of workspace.threads ?? []) {
      if (thread.archived || thread.local_thread_id.startsWith('subagent:')) continue
      const title = thread.title || 'Untitled chat'
      if (!matches(title, workspace.label)) continue
      recent.push({ workspace_id: workspace.workspace_id, thread_id: thread.local_thread_id, title, where: workspace.label, crew: false, at: thread.last_activity_at ?? 0 })
    }
  }
  recent.sort((a, b) => b.at - a.at)
  for (const row of recent) add({ workspace_id: row.workspace_id, thread_id: row.thread_id, title: row.title, where: row.where, crew: false })
  return out
}
