/// Standing "let this companion decide" preferences and the log of what was
/// decided without the user (`companion.delegation.*`,
/// `companion.decision.audit.list`), on daemons with `companion.delegation.v1`.
/// Parsing, labels and thin RPC wrappers that take an injected `call`.

import { RpcError, isUnknownMethod, type R2Read } from './companion_r2'
import { unwrapResult } from './live'
import { byteLength } from './questions'
import type { RpcEnvelope } from './types'

type Call = (method: string, params: unknown) => Promise<RpcEnvelope>

export const AUDIT_PAGE = 30
export const MAX_LABEL_BYTES = 80
export const DELEGATIONS_UNSUPPORTED = 'Remembered decisions need a newer Verde on this machine. You can still let a companion decide one question at a time.'

const text = (value: unknown): string => (typeof value === 'string' ? value : '')
const num = (value: unknown): number => (typeof value === 'number' && Number.isFinite(value) ? value : 0)
const record = (value: unknown): Record<string, unknown> =>
  value && typeof value === 'object' && !Array.isArray(value) ? (value as Record<string, unknown>) : {}
const items = (result: unknown): unknown[] => { const rows = record(result).items; return Array.isArray(rows) ? rows : [] }

export interface Delegation {
  id: string
  companion_id: string
  runtime_id: string
  workspace_id: string
  workspace_label: string
  decision_type: string
  label: string
  enabled: boolean
  revision: number
  created_at_ms: number
  updated_at_ms: number
}

export interface AuditEntry {
  id: string
  companion_id: string
  event: string
  workspace_id: string
  workspace_label: string
  decision_type: string
  title: string
  summary: string
  reason: string
  created_at_ms: number
}
export interface AuditPage { items: AuditEntry[]; has_more: boolean }

export function parseDelegation(raw: unknown): Delegation | null {
  const row = record(raw)
  const id = text(row.id)
  if (!id || !text(row.decision_type)) return null
  return {
    id, companion_id: text(row.companion_id), runtime_id: text(row.runtime_id), workspace_id: text(row.workspace_id),
    workspace_label: text(row.workspace_label), decision_type: text(row.decision_type), label: text(row.label),
    enabled: row.enabled !== false, revision: num(row.revision), created_at_ms: num(row.created_at_ms), updated_at_ms: num(row.updated_at_ms),
  }
}
export const parseDelegations = (result: unknown): Delegation[] => items(result).map(parseDelegation).filter((row): row is Delegation => row !== null)

export function parseAudit(result: unknown): AuditPage {
  return {
    items: items(result).flatMap((raw): AuditEntry[] => {
      const row = record(raw)
      if (!text(row.id)) return []
      return [{
        id: text(row.id), companion_id: text(row.companion_id), event: text(row.event), workspace_id: text(row.workspace_id),
        workspace_label: text(row.workspace_label), decision_type: text(row.decision_type), title: text(row.title),
        summary: text(row.summary), reason: text(row.reason), created_at_ms: num(row.created_at_ms),
      }]
    }),
    has_more: record(result).has_more === true,
  }
}

/// "gameplay-defaults" → "gameplay defaults".
export const typeLabel = (row: { label?: string; decision_type: string }) => row.label || row.decision_type.replace(/-/g, ' ')

const EVENTS: Record<string, (name: string) => string> = {
  delegated_once: (name) => `You let ${name} decide`,
  decided_delegated: (name) => `${name} decided for you`,
  decided_by_preference: (name) => `${name} decided, as you prefer`,
  decided_autonomy: (name) => `${name} decided on its own`,
  resolved_by_companion: (name) => `${name} answered`,
  escalated: (name) => `${name} asked you`,
  escalation_refused: (name) => `${name} was told to decide itself`,
  returned: (name) => `${name} gave it back to you`,
  review_stalled: (name) => `${name} did not get to it`,
  preference_created: () => 'Preference added',
  preference_changed: () => 'Preference changed',
  preference_revoked: () => 'Preference removed',
}
export const auditLabel = (event: string, name: string) => EVENTS[event]?.(name) ?? (event ? event.replace(/_/g, ' ') : 'Event')

const REASONS: Record<string, string> = {
  user_fact: 'Only you know this', explicit_rule: 'A rule says to ask you', irreversible: 'It could not be undone',
  external_effect: 'It affects something outside Verde', required_approval: 'It needs your approval', not_permitted: 'It may not decide this',
  user_asked: 'You wanted to be asked', material_tradeoff: 'A real trade-off', uncertain: 'It was not sure',
}
export const reasonLabel = (reason: string) => REASONS[reason] ?? reason

async function read<T>(call: Call, method: string, params: unknown, parse: (result: unknown) => T): Promise<R2Read<T>> {
  try {
    const response = await call(method, params)
    if (isUnknownMethod(response) || ['forbidden', 'capability_unavailable'].includes(response.error?.code ?? '')) return { status: 'unsupported' }
    if (response.error || response.ok === false) return { status: 'error', message: response.error?.message ?? 'Request failed' }
    return { status: 'ok', value: parse(unwrapResult<unknown>(response)) }
  } catch (error) {
    return { status: 'error', message: error instanceof Error ? error.message : 'Request failed' }
  }
}

async function write(call: Call, method: string, params: unknown, fallback: string): Promise<unknown> {
  const response = await call(method, params)
  if (response.error || response.ok === false) {
    const code = response.error?.code ?? 'rpc_error'
    throw new RpcError(code, code === 'conflict' ? 'This changed elsewhere, or that workspace already has the same preference. Check it and try again.' : response.error?.message ?? fallback)
  }
  return unwrapResult<unknown>(response)
}

export const fetchDelegations = (call: Call, companion_id: string) => read(call, 'companion.delegation.list', { companion_id }, parseDelegations)

/// Older entries follow the last one shown.
export const fetchAudit = (call: Call, companion_id: string, after?: AuditEntry) =>
  read(call, 'companion.decision.audit.list', { companion_id, limit: AUDIT_PAGE, ...(after ? { before_ms: after.created_at_ms, before_id: after.id } : {}) }, parseAudit)

export type DelegationPatch = Partial<Pick<Delegation, 'label' | 'enabled' | 'workspace_id' | 'runtime_id'>>

/// The whole row plus its revision, so an edit made elsewhere is refused
/// instead of overwritten.
export const upsertParams = (row: Delegation, patch: DelegationPatch) => {
  const next = { ...row, ...patch }
  return {
    id: row.id, companion_id: row.companion_id, ...(next.runtime_id ? { runtime_id: next.runtime_id } : {}), workspace_id: next.workspace_id,
    decision_type: row.decision_type, label: next.label.trim(), enabled: next.enabled, revision: row.revision,
  }
}
export const saveDelegation = (call: Call, row: Delegation, patch: DelegationPatch) =>
  write(call, 'companion.delegation.upsert', upsertParams(row, patch), 'Could not save the preference')
export const deleteDelegation = (call: Call, row: Delegation) =>
  write(call, 'companion.delegation.delete', { companion_id: row.companion_id, id: row.id }, 'Could not remove the preference')

export function labelError(label: string): string | null {
  if (!label.trim()) return 'Give it a name.'
  return byteLength(label.trim()) > MAX_LABEL_BYTES ? 'Use a shorter name.' : null
}
