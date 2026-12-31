/// Machine-wide Companions (v2) for the web client.
///
/// The daemon owns the companions (`companion.list/create/update/delete/
/// set_active`, rows in its state.sqlite) and appends a companion's persona to
/// every turn on its thread, so the web client only edits companions and sends
/// ordinary chat turns. Every mutation bumps a revision and is published on
/// the `companions` change-journal topic, which the web receives through
/// `core.changes`. Everything here is pure or takes an injected `call`, so it
/// is unit-testable without a daemon.

import {
  DEFAULT_LOOK, DEFAULT_SHAPE, parseColor, parseLook, parseShape,
  type CompanionLook, type CompanionState, type CubbyShape,
} from './companionLooks'
import { COMPANIONS_WORKSPACE_ID } from './companion_ids'
import { parseChatHost, type ChatHost } from './connections'
import { unwrapResult } from './live'
import { effortLabel, effortOptionsIn, modelOptionsFor, modelSupportsFast, type ModelOption } from './models'
import type { RpcEnvelope } from './types'

/// Real harnesses a companion can run on (no "new-chat default": a companion
/// always has an explicit provider and model, contract Revision R1).
export const COMPANION_HARNESSES = ['claude', 'codex', 'cursor', 'opencode', 'pi', 'fx', 'grok', 'antigravity', 'muse'] as const
export const FALLBACK_HARNESS = 'claude'

export const isHarness = (value: unknown): value is string =>
  typeof value === 'string' && (COMPANION_HARNESSES as readonly string[]).includes(value)

/// The preselected harness: the user's default new-chat provider when it is a
/// real harness, else Claude.
export const defaultHarness = (preferred: string | null | undefined): string =>
  (isHarness(preferred) ? preferred : FALLBACK_HARNESS)

/// The model the composer would pick for a harness: the first catalog entry
/// (`catalog` is the live `provider.models.list` result when loaded).
export function defaultModel(provider: string, catalog?: ReadonlyArray<{ value: string }> | null): string {
  return (catalog && catalog.length > 0 ? catalog : modelOptionsFor(provider))[0]?.value ?? ''
}

/// The composer's Effort and Fast pickers for a harness + model, from the same
/// catalog (`catalog` is the live list when loaded, else the static one).
export function brainExtras(provider: string, model: string, catalog?: ModelOption[] | null): {
  efforts: Array<{ value: string; label: string }>
  fast: boolean
} {
  const options = catalog && catalog.length > 0 ? catalog : modelOptionsFor(provider)
  const efforts = effortOptionsIn(options, model)
    .map((row) => ({ value: row.value ?? '', label: row.value ? row.label || effortLabel(row.value) : 'Default' }))
  if (efforts.length > 0 && !efforts.some((row) => row.value === '')) efforts.unshift({ value: '', label: 'Default' })
  const option = options.find((row) => row.value === model) ?? options[0]
  return { efforts, fast: modelSupportsFast(provider, option) }
}

/// Keeps an effort / speed only when the model still offers it ('' otherwise).
export function normalizeBrainExtras(effort: string, speed: string, extras: ReturnType<typeof brainExtras>): { effort: string; speed: string } {
  return {
    effort: extras.efforts.some((row) => row.value === effort) ? effort : '',
    speed: extras.fast && speed === 'fast' ? 'fast' : '',
  }
}

/// A thread's composer settings as a companion brain patch (only the brain
/// fields; '' effort is the harness default, `fast_mode` maps to speed).
export function companionBrainFromPane(pane: {
  provider?: string | null; model?: string | null; reasoning_effort?: string | null; fast_mode?: boolean | null
}): { provider?: string; model?: string; effort: string; speed: string } {
  return {
    ...(pane.provider ? { provider: pane.provider } : {}),
    ...(pane.model ? { model: pane.model } : {}),
    effort: pane.reasoning_effort ?? '',
    speed: pane.fast_mode === true ? 'fast' : '',
  }
}

export type CompanionAutonomy = 'careful' | 'steady' | 'autonomous'
export type CompanionScope = 'all' | 'selected'

export const COMPANION_AUTONOMY: readonly CompanionAutonomy[] = ['careful', 'steady', 'autonomous']
export const DEFAULT_AUTONOMY: CompanionAutonomy = 'steady'

/// Daemon limits (contract section 2).
export const MAX_COMPANIONS = 8
export const NAME_MAX_BYTES = 32
export const ORDERS_MAX_BYTES = 1024
/// The change-journal topic every companion mutation is published on.
export { COMPANIONS_WORKSPACE_ID }
export const COMPANIONS_TOPIC = 'companions'

export interface Companion {
  id: string
  name: string
  look: CompanionLook
  shape: CubbyShape
  /// 'auto' | 'original' | '#rrggbb'.
  color: string
  scope: CompanionScope
  scope_workspace_ids: string[]
  autonomy: CompanionAutonomy
  provider: string
  model: string
  /// Reasoning effort; '' is the harness default.
  effort: string
  /// Speed / fast mode ('fast' or ''); '' is the harness default.
  speed: string
  /// The companion's conversation thread, in the Companions workspace.
  thread_id: string
  /// Workspace holding `thread_id` (the Companions workspace).
  workspace_id: string
  orders: string
  sort_index: number
  /// At most one lead companion (★).
  lead: boolean
  /// Pending needs-you cards for this companion (approvals on its thread and
  /// crew, routine proposals and workspace requests).
  needs_you: number
  /// Open question forms, which `needs_you` leaves out; 0 on older daemons.
  questions_open: number
  /// "May create routines freely" (skip the proposal step).
  routines_freely: boolean
  /// First-run onboarding (Revision R5): 'pending' until the companion calls
  /// `finish_setup` (or the user skips).
  setup_state: 'pending' | 'done'
  created_at_ms: number
  updated_at_ms: number
}

export interface CompanionsSnapshot {
  revision: number
  active_id: string
  companions: Companion[]
}

export const AUTONOMY_INFO: Record<CompanionAutonomy, { label: string; detail: string }> = {
  careful: { label: 'Careful', detail: 'Asks before commands and routines' },
  steady: { label: 'Steady', detail: 'Reads and drafts freely; asks before commands' },
  autonomous: { label: 'Autonomous', detail: 'A reviewer approves routine work' },
}

export const COMPANION_SUGGESTIONS = [
  "What's running across my workspaces right now?",
  'Check every workspace for chats that need me.',
  'Start the dev servers for this workspace and watch them.',
] as const

/// Name ideas for the create flow's "Suggest a name" button.
export const NAME_SUGGESTIONS = [
  'Juniper', 'Otto', 'Kai', 'Pip', 'Nova', 'Basil', 'Hazel', 'Milo', 'Fern', 'Rowan', 'Sage', 'Wren', 'Olive', 'Moss', 'Ivy', 'Rook',
] as const

const ERROR_TEXT: Record<string, string> = {
  invalid_name: 'Give your companion a name (up to 32 bytes).',
  duplicate_name: 'Another companion already has that name.',
  too_many_companions: `You can have up to ${MAX_COMPANIONS} companions.`,
  invalid_look: 'That look is not available.',
  invalid_shape: 'That shape is not available.',
  invalid_color: 'That color is not valid.',
  invalid_scope: 'Pick at least one workspace, or choose All workspaces.',
  not_found: 'This companion no longer exists.',
  stale_revision: 'Companions changed elsewhere; try again.',
  invalid_params: 'Verde could not accept that change.',
  companion_busy: 'Your companion is still working. Stop the current turn and try again.',
}

type Call = (method: string, params: unknown) => Promise<RpcEnvelope>

const encoder = new TextEncoder()

/// Longest prefix of `value` within `max` UTF-8 bytes, never splitting a code point.
export function clipUtf8(value: string, max: number): string {
  if (encoder.encode(value).length <= max) return value
  let out = ''
  let used = 0
  for (const char of value) {
    const size = encoder.encode(char).length
    if (used + size > max) break
    out += char
    used += size
  }
  return out
}

/// Trim, drop control characters, clip to the daemon's capacity.
export function cleanCompanionName(raw: string): string {
  // eslint-disable-next-line no-control-regex
  const stripped = raw.replace(/[\u0000-\u001f\u007f]/g, '').trim()
  return clipUtf8(stripped, NAME_MAX_BYTES).trim()
}

export const parseAutonomy = (value: unknown): CompanionAutonomy =>
  COMPANION_AUTONOMY.includes(value as CompanionAutonomy) ? (value as CompanionAutonomy) : DEFAULT_AUTONOMY

const text = (value: unknown): string => (typeof value === 'string' ? value : '')
const int = (value: unknown): number => (typeof value === 'number' && Number.isSafeInteger(value) ? value : 0)

/// One `Companion` JSON row; unknown enum values from a newer peer fall back
/// to the defaults so the client never crashes. Null for rows without an id.
export function parseCompanion(raw: unknown): Companion | null {
  if (!raw || typeof raw !== 'object') return null
  const row = raw as Record<string, unknown>
  const id = text(row.id)
  if (!id) return null
  const look = parseLook(row.look)
  const ids = Array.isArray(row.scope_workspace_ids)
    ? row.scope_workspace_ids.filter((value): value is string => typeof value === 'string' && value.length > 0)
    : []
  return {
    id,
    name: cleanCompanionName(text(row.name)) || 'Companion',
    look,
    shape: look === 'cubby' ? parseShape(row.shape) : DEFAULT_SHAPE,
    color: parseColor(row.color),
    scope: row.scope === 'selected' ? 'selected' : 'all',
    scope_workspace_ids: ids,
    autonomy: parseAutonomy(row.autonomy),
    provider: text(row.provider),
    model: text(row.model),
    effort: text(row.effort),
    speed: text(row.speed),
    thread_id: text(row.thread_id),
    workspace_id: text(row.workspace_id),
    orders: text(row.orders),
    sort_index: int(row.sort_index),
    lead: row.lead === true,
    needs_you: Math.max(0, int(row.needs_you)),
    questions_open: Math.max(0, int(row.questions_open)),
    routines_freely: row.routines_freely === true,
    setup_state: row.setup_state === 'pending' ? 'pending' : 'done',
    created_at_ms: int(row.created_at_ms),
    updated_at_ms: int(row.updated_at_ms),
  }
}

const failed = (response: RpcEnvelope) => Boolean(response.error) || response.ok === false

/// Human text for a companion RPC failure.
export function companionErrorText(response: RpcEnvelope, fallback: string): string {
  const code = response.error?.code ?? ''
  return ERROR_TEXT[code] ?? response.error?.message ?? fallback
}

/// `companion.list` envelope → snapshot sorted by `sort_index`; null on failure.
export function parseCompanionList(response: RpcEnvelope): CompanionsSnapshot | null {
  if (failed(response)) return null
  const result = unwrapResult<{ revision?: unknown; active_id?: unknown; companions?: unknown }>(response)
  if (!result || typeof result !== 'object') return null
  const rows = Array.isArray(result.companions) ? result.companions : []
  const companions: Companion[] = []
  for (const row of rows) {
    const parsed = parseCompanion(row)
    if (parsed && !companions.some((other) => other.id === parsed.id)) companions.push(parsed)
  }
  companions.sort((left, right) => left.sort_index - right.sort_index)
  return { revision: int(result.revision), active_id: text(result.active_id), companions }
}

/// The active companion: `active_id` when it still exists, else the first.
export function activeCompanion(snapshot: CompanionsSnapshot | null): Companion | null {
  if (!snapshot) return null
  return snapshot.companions.find((row) => row.id === snapshot.active_id) ?? snapshot.companions[0] ?? null
}

/// True when a `core.changes` payload carries a `companions` topic entry.
export function changesTouchCompanions(params: unknown): boolean {
  const root = params && typeof params === 'object' ? (params as Record<string, unknown>) : {}
  const result = root.result && typeof root.result === 'object' ? (root.result as Record<string, unknown>) : root
  const entries = Array.isArray(result.entries) ? result.entries : []
  return entries.some((entry) => Boolean(entry) && typeof entry === 'object' && (entry as { topic?: unknown }).topic === COMPANIONS_TOPIC)
}

export class CompanionError extends Error {
  readonly code: string
  constructor(code: string, message: string) {
    super(message)
    this.code = code
  }
}

function expectOk<T>(response: RpcEnvelope, fallback: string): T {
  if (failed(response)) throw new CompanionError(response.error?.code ?? '', companionErrorText(response, fallback))
  const result = unwrapResult<T>(response)
  if (!result) throw new CompanionError('', fallback)
  return result
}

function expectCompanion(response: RpcEnvelope, fallback: string): { revision: number; companion: Companion } {
  const result = expectOk<{ revision?: unknown; companion?: unknown }>(response, fallback)
  const companion = parseCompanion(result.companion)
  if (!companion) throw new CompanionError('', fallback)
  return { revision: int(result.revision), companion }
}

export async function fetchCompanions(call: Call): Promise<CompanionsSnapshot> {
  const response = await call('companion.list', {})
  const snapshot = parseCompanionList(response)
  if (!snapshot) throw new CompanionError(response.error?.code ?? '', companionErrorText(response, 'Could not load companions'))
  return snapshot
}

export interface CreateCompanionInput {
  name: string
  look?: CompanionLook
  shape?: CubbyShape
  color?: string
  autonomy?: CompanionAutonomy
  provider?: string
  model?: string
  effort?: string
  speed?: string
  orders?: string
}

/// `companion.create` params: a cleaned name, the shape only for Cubby, and
/// an explicit harness and model. Scope is never sent: a new companion always
/// works across all workspaces.
export function createParams(input: CreateCompanionInput): Record<string, string> {
  const look = parseLook(input.look ?? DEFAULT_LOOK)
  const params: Record<string, string> = { name: cleanCompanionName(input.name), look }
  if (look === 'cubby') params.shape = parseShape(input.shape)
  params.color = parseColor(input.color ?? 'auto')
  params.autonomy = parseAutonomy(input.autonomy)
  // Always explicit: the daemon rejects an empty provider or model.
  params.provider = defaultHarness(input.provider)
  params.model = (params.provider === input.provider && input.model) || defaultModel(params.provider)
  // Only explicit choices; '' keeps the harness default.
  if (params.provider === input.provider && input.effort) params.effort = input.effort
  if (params.provider === input.provider && input.speed) params.speed = input.speed
  const orders = clipUtf8((input.orders ?? '').trim(), ORDERS_MAX_BYTES)
  if (orders) params.orders = orders
  return params
}

export async function createCompanion(call: Call, input: CreateCompanionInput) {
  return expectCompanion(await call('companion.create', createParams(input)), 'Could not create the companion')
}

export interface CompanionPatch {
  name?: string
  look?: CompanionLook
  shape?: CubbyShape
  color?: string
  scope?: CompanionScope
  scope_workspace_ids?: string[]
  autonomy?: CompanionAutonomy
  provider?: string
  model?: string
  effort?: string
  speed?: string
  orders?: string
  sort_index?: number
  lead?: boolean
  routines_freely?: boolean
}

/// Only the fields that differ from `current` (normalized the daemon's way);
/// null when nothing changed.
export function diffPatch(current: Companion, next: CompanionPatch): CompanionPatch | null {
  const patch: CompanionPatch = {}
  if (next.name !== undefined) {
    const name = cleanCompanionName(next.name)
    if (name !== current.name) patch.name = name
  }
  if (next.look !== undefined && next.look !== current.look) patch.look = next.look
  if (next.shape !== undefined && next.shape !== current.shape) patch.shape = next.shape
  if (next.color !== undefined && parseColor(next.color) !== current.color) patch.color = parseColor(next.color)
  if (next.scope !== undefined) {
    const ids = next.scope === 'selected' ? [...new Set(next.scope_workspace_ids ?? [])].sort() : []
    const before = current.scope === 'selected' ? [...current.scope_workspace_ids].sort() : []
    if (next.scope !== current.scope || ids.join('\u0000') !== before.join('\u0000')) {
      patch.scope = next.scope
      patch.scope_workspace_ids = ids
    }
  }
  if (next.autonomy !== undefined && next.autonomy !== current.autonomy) patch.autonomy = next.autonomy
  if (next.provider !== undefined && next.provider !== current.provider) patch.provider = next.provider
  if (next.model !== undefined && next.model !== current.model) patch.model = next.model
  if (next.effort !== undefined && next.effort !== current.effort) patch.effort = next.effort
  if (next.speed !== undefined && next.speed !== current.speed) patch.speed = next.speed
  if (next.orders !== undefined) {
    const orders = clipUtf8(next.orders.trim(), ORDERS_MAX_BYTES)
    if (orders !== current.orders) patch.orders = orders
  }
  if (next.sort_index !== undefined && next.sort_index !== current.sort_index) patch.sort_index = next.sort_index
  if (next.lead !== undefined && next.lead !== current.lead) patch.lead = next.lead
  if (next.routines_freely !== undefined && next.routines_freely !== current.routines_freely) patch.routines_freely = next.routines_freely
  return Object.keys(patch).length > 0 ? patch : null
}

export async function updateCompanion(call: Call, id: string, patch: CompanionPatch) {
  return expectCompanion(await call('companion.update', { id, ...patch }), 'Could not save the companion')
}

/// Archives the companion's thread and starts a fresh one.
export async function newConversation(call: Call, id: string) {
  return expectCompanion(await call('companion.new_conversation', { id }), 'Could not start a new conversation')
}

export async function deleteCompanion(call: Call, id: string): Promise<{ revision: number }> {
  const result = expectOk<{ revision?: unknown }>(await call('companion.delete', { id }), 'Could not remove the companion')
  return { revision: int(result.revision) }
}

export async function setActiveCompanion(call: Call, id: string): Promise<{ revision: number; active_id: string }> {
  const result = expectOk<{ revision?: unknown; active_id?: unknown }>(await call('companion.set_active', { id }), 'Could not switch companions')
  return { revision: int(result.revision), active_id: text(result.active_id) || id }
}

/// Applies a mutation result locally so the UI updates before the
/// `companions` topic round-trip. Older revisions never overwrite newer ones.
export function applyCompanion(snapshot: CompanionsSnapshot, revision: number, companion: Companion): CompanionsSnapshot {
  if (revision && revision < snapshot.revision) return snapshot
  const exists = snapshot.companions.some((row) => row.id === companion.id)
  const companions = (exists
    ? snapshot.companions.map((row) => (row.id === companion.id ? companion : row))
    : [...snapshot.companions, companion])
    // At most one lead: a new lead clears the others.
    .map((row) => (companion.lead && row.id !== companion.id && row.lead ? { ...row, lead: false } : row))
  companions.sort((left, right) => left.sort_index - right.sort_index)
  return { ...snapshot, revision: Math.max(revision, snapshot.revision), companions }
}

export function applyDelete(snapshot: CompanionsSnapshot, revision: number, id: string): CompanionsSnapshot {
  if (revision && revision < snapshot.revision) return snapshot
  const companions = snapshot.companions.filter((row) => row.id !== id)
  const active_id = snapshot.active_id === id ? (companions[0]?.id ?? '') : snapshot.active_id
  return { revision: Math.max(revision, snapshot.revision), active_id, companions }
}

/// A free suggested name: the first unused idea after `seed`, case-insensitively.
export function suggestName(taken: readonly string[], seed = 0): string {
  const used = new Set(taken.map((name) => name.toLowerCase()))
  for (let step = 0; step < NAME_SUGGESTIONS.length; step += 1) {
    const candidate = NAME_SUGGESTIONS[(seed + step) % NAME_SUGGESTIONS.length]!
    if (!used.has(candidate.toLowerCase())) return candidate
  }
  return NAME_SUGGESTIONS[seed % NAME_SUGGESTIONS.length]!
}

/// One-line reach summary, e.g. "All workspaces" or "2 workspaces".
export function scopeSummary(companion: Pick<Companion, 'scope' | 'scope_workspace_ids'>, labelOf: (id: string) => string | undefined): string {
  if (companion.scope !== 'selected') return 'All workspaces'
  const ids = companion.scope_workspace_ids
  if (ids.length === 1) return `Only ${labelOf(ids[0]!) ?? '1 workspace'}`
  return `${ids.length} workspaces`
}

// ---- Entry points -----------------------------------------------------------

/// Workspace rows for the sidebar switcher. The `verde-companions` workspace
/// never gets its own row: the pinned "Companions" entry represents it, and
/// hiding that entry hides the workspace too.
export function withoutCompanionsWorkspace<T extends { workspace: { workspace_id: string } }>(rows: readonly T[]): T[] {
  return rows.filter((row) => row.workspace.workspace_id !== COMPANIONS_WORKSPACE_ID)
}

export type CompanionPaletteCommand = 'companion.new' | 'companion.open'

/// Palette rows for companions; none when the pref is off. "New companion…"
/// is disabled at the companion limit.
export function companionPaletteCommands(enabled: boolean, count: number): Array<{ id: CompanionPaletteCommand; title: string; disabled: boolean }> {
  if (!enabled) return []
  return [
    { id: 'companion.new', title: 'New companion…', disabled: count >= MAX_COMPANIONS },
    { id: 'companion.open', title: 'Open companions', disabled: false },
  ]
}

// ---- Crew ---------------------------------------------------------------

export type CrewStatus =
  | 'running' | 'waiting_approval' | 'blocked' | 'completed' | 'failed' | 'aborted' | 'interrupted' | 'idle'

export interface CrewLink {
  link_id: string
  workspace_id: string
  local_thread_id: string
  title: string
  provider: string
  status: string
  summary: string
  updated_at_ms: number
  created_at_ms: number
  /// Set only when the chat lives on another machine.
  host?: ChatHost | null
}

export type PillTone = 'accent' | 'warning' | 'danger' | 'muted' | 'done'

export interface CrewPill {
  label: string
  tone: PillTone
  /// Lower sorts first: what needs the user, then live work, then history.
  rank: number
  live: boolean
}

const CREW_PILLS: Record<CrewStatus, CrewPill> = {
  waiting_approval: { label: 'Needs approval', tone: 'warning', rank: 0, live: true },
  blocked: { label: 'Blocked', tone: 'warning', rank: 1, live: true },
  running: { label: 'Running', tone: 'accent', rank: 2, live: true },
  failed: { label: 'Failed', tone: 'danger', rank: 3, live: false },
  interrupted: { label: 'Interrupted', tone: 'danger', rank: 4, live: false },
  completed: { label: 'Done', tone: 'done', rank: 5, live: false },
  aborted: { label: 'Stopped', tone: 'muted', rank: 6, live: false },
  idle: { label: 'Idle', tone: 'muted', rank: 7, live: false },
}

export function crewStatusPill(status: string | null | undefined): CrewPill {
  const known = CREW_PILLS[(status ?? '') as CrewStatus]
  if (known) return known
  const label = (status ?? '').replace(/_/g, ' ').trim()
  return { label: label ? label[0]!.toUpperCase() + label.slice(1) : 'Unknown', tone: 'muted', rank: 8, live: false }
}

/// `chat.links.list` envelope → visible child links, most urgent first.
export function parseCrewLinks(response: RpcEnvelope): CrewLink[] {
  if (failed(response)) return []
  const result = unwrapResult<{ links?: unknown }>(response)
  const rows = Array.isArray(result?.links) ? result!.links as unknown[] : []
  const links: CrewLink[] = []
  for (const raw of rows) {
    if (!raw || typeof raw !== 'object') continue
    const row = raw as Record<string, unknown>
    if (row.hidden === true) continue
    const local_thread_id = text(row.local_thread_id)
    const workspace_id = text(row.workspace_id)
    if (!local_thread_id || !workspace_id) continue
    links.push({
      link_id: text(row.link_id) || `${workspace_id}:${local_thread_id}`,
      workspace_id,
      local_thread_id,
      title: text(row.title) || 'Chat',
      provider: text(row.provider),
      status: text(row.status) || 'idle',
      summary: text(row.summary),
      updated_at_ms: typeof row.updated_at_ms === 'number' ? row.updated_at_ms : 0,
      created_at_ms: typeof row.created_at_ms === 'number' ? row.created_at_ms : 0,
      host: parseChatHost(row),
    })
  }
  return links.sort((left, right) =>
    crewStatusPill(left.status).rank - crewStatusPill(right.status).rank || right.updated_at_ms - left.updated_at_ms)
}

// ---- Presence -------------------------------------------------------------

const plural = (count: number, one: string, many: string) => `${count} ${count === 1 ? one : many}`

/// One-line dock status from real machine state.
export function companionStatusLine(state: { needs: number; running: number }): string {
  if (state.needs > 0) return `${plural(state.needs, 'thing needs', 'things need')} you`
  if (state.running > 0) return `${plural(state.running, 'chat', 'chats')} running`
  return 'Ready when you are'
}

/// Avatar state from real state only: an offline daemon is blocked,
/// approvals wait on you, live turns work.
export function companionState(state: { connected: boolean; needs: number; working: boolean }): CompanionState {
  if (!state.connected) return 'blocked'
  if (state.needs > 0) return 'waiting'
  if (state.working) return 'working'
  return 'idle'
}
